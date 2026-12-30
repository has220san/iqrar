-- =====================================================================
-- منح سعد ديرية (0563164802) صلاحية «إيواء جديد»
--
-- يبقى دوره وصلاحياته الحالية كما هي، ويُضاف له تبويب «إيواء جديد» فقط:
-- يصوّر المركبة ويختار أي موقع فعّال، ويعدّل صور ما سجّله قبل المراجعة.
-- لا تُضاف له «قادمة إليك» ولا «خروج مركبة»، ولا يتأثر أي موظف آخر.
--
-- يُنفَّذ في Supabase → SQL Editor بعد 064. آمن لإعادة التنفيذ.
-- للإلغاء: update public.imp_staff set can_intake = false where username = '0563164802';
-- =====================================================================
begin;

alter table public.imp_staff add column if not exists can_intake boolean not null default false;

-- ---------- الجلسة (نفس 064) + can_intake ----------
create or replace function public.imp_session(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return jsonb_build_object('username',s.username,'name',s.display_name,'role',s.role,'driver_id',s.driver_id,
    'alt_role', s.alt_role, 'can_intake', s.can_intake,
    'sites', case when s.role='manager' then (select coalesce(jsonb_agg(code order by sort),'[]') from imp_sites where active)
                  when s.role='driver' then '[]'::jsonb
                  else to_jsonb(s.sites) end,
    'all_sites', (select jsonb_agg(jsonb_build_object('code',code,'name',name,'active',active) order by sort) from imp_sites));
end $$;

-- ---------- تسجيل دخول مركبة (نفس 039) + من مُنح الصلاحية ----------
create or replace function public.imp_intake(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; site text := p_data->>'site';
        pl text := public.imp_norm_plate(p_data->>'plate'); vn text := public.imp_norm_vin(p_data->>'vin');
        ph jsonb := coalesce(p_data->'photos','[]'); k text; ino text := btrim(coalesce(p_data->>'impound_no',''));
        is_drv boolean; did bigint := nullif(p_data->>'driver_id','')::bigint;
begin
  s := public.imp_me_any(p_token);
  is_drv := s.role = 'driver';
  if is_drv then
    if s.driver_id is null then raise exception 'حسابك غير مربوط بسجل سائق. اطلب من المدير ربطه'; end if;
    if not exists (select 1 from imp_sites where code = site and active) then raise exception 'اختر الموقع الذي أنزلت فيه المركبة'; end if;
    did := s.driver_id;
    -- صورة المكان في الحوش للحارس فقط
    ph := coalesce((select jsonb_agg(x) from jsonb_array_elements(ph) x where x->>'kind' <> 'parking'), '[]');
  elsif s.can_intake and s.role not in ('guard','dhahban','manager') then
    -- صلاحية ممنوحة لموظف بعينه: أي موقع فعّال
    if not exists (select 1 from imp_sites where code = site and active) then raise exception 'اختر الموقع'; end if;
  else
    perform public.imp_need(s,'guard','dhahban');
    if not public.imp_can_site(s, site) then raise exception 'ليس لديك صلاحية على هذا الموقع'; end if;
  end if;

  select * into v from imp_vehicles where client_ref = (p_data->>'client_ref')::uuid;
  if found then return jsonb_build_object('id',v.id,'duplicate',true); end if;

  foreach k in array array['police_doc','front','back','right','left','vin'] loop
    if not exists (select 1 from jsonb_array_elements(ph) x where x->>'kind'=k) then
      raise exception 'صورة ناقصة: %', k;
    end if;
  end loop;
  if exists (select 1 from jsonb_array_elements(ph) x where x->>'kind'='parking'
             and (nullif(x->>'accuracy','') is null or (x->>'accuracy')::real > 10)) then
    raise exception 'صورة المكان تحتاج دقة موقع 10 أمتار أو أفضل';
  end if;
  if ino <> '' and exists (select 1 from imp_vehicles where impound_no = ino) then
    raise exception 'رقم الإيواء % مسجل من قبل', ino;
  end if;

  insert into imp_vehicles(client_ref,impound_no,plate,plate_key,vin,make_model,color,source_place,driver_id,driver2_id,
                           site,status,has_belongings,notes,entry_at,created_by,driver_intake)
  values ((p_data->>'client_ref')::uuid, ino, btrim(coalesce(p_data->>'plate','')),
          -- بلا لوحة ولا هيكل بعد: مفتاح مؤقت فريد حتى يكتب مدخل البيانات اللوحة
          case when pl<>'' then pl when vn<>'' then 'VIN:'||vn else 'NEW:'||(p_data->>'client_ref') end, vn,
          coalesce(p_data->>'make_model',''), coalesce(p_data->>'color',''), coalesce(p_data->>'source_place',''),
          did, public.imp_driver2_from(p_data, did), site, 1,
          exists (select 1 from jsonb_array_elements(ph) x where x->>'kind'='belongings'),
          coalesce(p_data->>'notes',''), coalesce(nullif(p_data->>'taken_at','')::timestamptz, now()), s.username, is_drv)
  returning * into v;
  perform public.imp_add_photos(v.id, null, ph, s.username);
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, case when is_drv then 'intake_driver' else 'intake' end, (p_data - 'photos') || jsonb_build_object('driver_id', did));
  return jsonb_build_object('id',v.id,'driver_intake',is_drv);
end $$;

-- ---------- من يعدّل التسجيل (نفس 058) + من مُنح الصلاحية لما سجّله هو قبل المراجعة ----------
create or replace function public.imp_intake_can_edit(s public.imp_staff, v public.imp_vehicles) returns boolean
language sql stable as $$
  select case
    when s.role = 'driver' then v.driver_intake and v.created_by = s.username and v.status = 1
    when s.role in ('accountant','manager') then v.status <> 7 and v.site <> 'archive'
    when s.role in ('guard','dhahban') then public.imp_can_site(s, v.site) and v.status = 1
    when s.can_intake then v.created_by = s.username and v.status = 1 and not v.driver_intake
    else false end
$$;

-- ---------- منح سعد ----------
do $m$
declare u text := '0563164802'; s public.imp_staff;
begin
  select * into s from public.imp_staff where username = u;
  if not found then raise exception 'لم أجد حساب سعد (%) في الإيواء. لم يتغير شيء.', u; end if;
  if s.display_name not like '%سعد%' then raise exception 'الحساب % باسم «%» وليس سعد. لم يتغير شيء.', u, s.display_name; end if;
  if not s.can_intake then
    update public.imp_staff set can_intake = true where username = u;
    insert into public.imp_audit(username, action, changes)
    values ('import', 'staff_can_intake', jsonb_build_object('user', u, 'role', s.role));
  end if;
end $m$;

commit;

-- النتيجة
select username as "اسم الدخول", display_name as "الاسم", role as "الدور", active as "فعّال", can_intake as "إيواء جديد"
from public.imp_staff where can_intake or display_name like '%سعد%';
