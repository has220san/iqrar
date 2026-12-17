-- =====================================================================
-- السائق يصوّر المركبة ويسجّل دخولها، والحارس يطابق ويصوّر مكانها في الحوش
-- يُنفَّذ في Supabase → SQL Editor بعد 035. آمن لإعادة التنفيذ.
--
-- 1) السائق (حساب مربوط بسجل سائق) يسجّل المركبة بنفس خطوات الحارس:
--    ورقة الإيواء + 4 جهات + رقم الهيكل + البيانات. تُسجّل باسمه تلقائياً
--    فتظهر في «استعلام مركبة» عنده. لا يُطلب منه تصوير مكانها في الحوش.
-- 2) المركبة تبقى «بانتظار مطابقة الحارس». الحارس (أو موظف ذهبان) في نفس الموقع:
--    يطابق اللوحة والهيكل ورقم الإيواء ويصححها إن لزم، ويعيد تصوير أي صورة
--    غير واضحة (القديمة تُحفظ ولا تُحذف)، ويصوّر المركبة في مكانها في الحوش
--    مع الإحداثيات (إلزامي، دقة 10 أمتار) ثم يؤكد المطابقة.
-- 3) ما يسجّله الحارس بنفسه كما هو بلا تغيير.
-- =====================================================================

alter table public.imp_vehicles add column if not exists driver_intake    boolean not null default false;
alter table public.imp_vehicles add column if not exists guard_checked_by text;
alter table public.imp_vehicles add column if not exists guard_checked_at timestamptz;
alter table public.imp_photos   add column if not exists replaced boolean not null default false;  -- استبدلها الحارس بصورة أوضح

create index if not exists imp_vehicles_guard_pending on public.imp_vehicles(site)
  where driver_intake and guard_checked_at is null;

-- ---------- تسجيل دخول مركبة: الحارس / موظف ذهبان / السائق ----------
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
    -- صورة المكان في الحوش يلتقطها الحارس عند المطابقة
    ph := coalesce((select jsonb_agg(x) from jsonb_array_elements(ph) x where x->>'kind' <> 'parking'), '[]');
  else
    perform public.imp_need(s,'guard','dhahban');
    if not public.imp_can_site(s, site) then raise exception 'ليس لديك صلاحية على هذا الموقع'; end if;
  end if;

  -- إعادة الإرسال من صندوق الانتظار: نعيد نفس الملف بلا تكرار
  select * into v from imp_vehicles where client_ref = (p_data->>'client_ref')::uuid;
  if found then return jsonb_build_object('id',v.id,'duplicate',true); end if;

  if pl = '' and vn = '' then raise exception 'رقم اللوحة إلزامي، أو رقم الهيكل إذا لم تكن للمركبة لوحة'; end if;
  foreach k in array array['police_doc','front','back','right','left','vin'] || case when is_drv then '{}'::text[] else array['parking'] end loop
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

  insert into imp_vehicles(client_ref,impound_no,plate,plate_key,vin,make_model,color,source_place,driver_id,
                           site,status,has_belongings,notes,entry_at,created_by,driver_intake)
  values ((p_data->>'client_ref')::uuid, ino, btrim(coalesce(p_data->>'plate','')),
          case when pl<>'' then pl else 'VIN:'||vn end, vn,
          coalesce(p_data->>'make_model',''), coalesce(p_data->>'color',''), coalesce(p_data->>'source_place',''),
          did, site, 1,
          exists (select 1 from jsonb_array_elements(ph) x where x->>'kind'='belongings'),
          coalesce(p_data->>'notes',''), coalesce(nullif(p_data->>'taken_at','')::timestamptz, now()), s.username, is_drv)
  returning * into v;
  perform public.imp_add_photos(v.id, null, ph, s.username);
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, case when is_drv then 'intake_driver' else 'intake' end, (p_data - 'photos') || jsonb_build_object('driver_id', did));
  return jsonb_build_object('id',v.id,'driver_intake',is_drv);
end $$;

-- ---------- فحص قبل التسجيل: يُسمح للسائق أيضاً ----------
create or replace function public.imp_check(p_token text, p_plate text, p_vin text, p_impound_no text, p_exclude bigint default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; pk text := public.imp_norm_plate(p_plate); vn text := public.imp_norm_vin(p_vin);
        w jsonb := '[]'; r record;
begin
  s := public.imp_me_any(p_token);
  for r in select v.id, v.site, v.status, st.name sname from imp_vehicles v join imp_sites st on st.code=v.site
           where v.status <> 7 and (v.id is distinct from p_exclude)
             and ((pk<>'' and v.plate_key = pk) or (vn<>'' and v.vin = vn)) limit 5 loop
    w := w || jsonb_build_object('type','active','id',r.id,'site',r.sname,
           'msg','المركبة نفسها مسجلة حالياً داخل '||r.sname|| case when s.role='driver' then '' else ' (ملف '||r.id||')' end);
  end loop;
  if btrim(coalesce(p_impound_no,'')) <> '' and exists (select 1 from imp_vehicles where impound_no = btrim(p_impound_no) and id is distinct from p_exclude) then
    w := w || jsonb_build_object('type','impound_no','msg','رقم الإيواء '||btrim(p_impound_no)||' مسجل من قبل','block',true);
  end if;
  return jsonb_build_object('warnings',w,'history',
    case when s.role = 'driver' then '[]'::jsonb else
    (select coalesce(jsonb_agg(jsonb_build_object('id',id,'entry_at',entry_at,'exit_at',exit_at,'status',status) order by id desc),'[]')
       from imp_vehicles where pk<>'' and plate_key=pk and id is distinct from p_exclude) end);
end $$;

-- ---------- قائمة الحارس: مركبات سجّلها السائقون في موقعه بانتظار المطابقة ----------
create or replace function public.imp_guard_checks(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'guard','dhahban');
  return (select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
            'source_place',v.source_place,'site',v.site,'site_name',st.name,'entry_at',v.entry_at,
            'driver',(select name from imp_drivers where id=v.driver_id)) order by v.id),'[]')
          from imp_vehicles v join imp_sites st on st.code=v.site
          where v.driver_intake and v.guard_checked_at is null and v.status <> 7 and public.imp_can_site(s, v.site));
end $$;

-- ---------- مطابقة الحارس ----------
-- p_data: plate, vin, impound_no, source_place (تصحيح ما كتبه السائق)
-- p_photos: صورة المكان في الحوش (parking، إلزامية بدقة 10 م) + أي صورة بديلة لصورة غير واضحة
create or replace function public.imp_guard_check(p_token text, p_id bigint, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; diff jsonb; rep text[];
        pl text := public.imp_norm_plate(p_data->>'plate'); vn text := public.imp_norm_vin(p_data->>'vin');
        ino text := btrim(coalesce(p_data->>'impound_no',''));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'guard','dhahban');
  select * into v from imp_vehicles where id=p_id for update;
  if not found or not public.imp_can_site(s, v.site) then raise exception 'NOT_ALLOWED'; end if;
  if not v.driver_intake then raise exception 'هذه المركبة لم يسجّلها سائق'; end if;
  if v.guard_checked_at is not null then raise exception 'تمت مطابقة هذه المركبة من قبل (%)', v.guard_checked_by; end if;
  if pl = '' and vn = '' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
  if ino <> '' and exists (select 1 from imp_vehicles where impound_no = ino and id <> v.id) then
    raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
  end if;
  if not exists (select 1 from jsonb_array_elements(coalesce(p_photos,'[]')) x where x->>'kind'='parking'
                 and nullif(x->>'accuracy','') is not null and (x->>'accuracy')::real <= 10) then
    raise exception 'صوّر المركبة في مكانها في الحوش بدقة موقع 10 أمتار أو أفضل';
  end if;

  -- الصور البديلة: القديمة من نفس النوع تُعلَّم «مستبدلة» ولا تُحذف
  select array_agg(distinct x->>'kind') into rep from jsonb_array_elements(coalesce(p_photos,'[]')) x
  where x->>'kind' in ('police_doc','front','back','right','left','vin');
  if rep is not null then
    update imp_photos set replaced = true where vehicle_id = v.id and movement_id is null and kind = any(rep) and not replaced;
  end if;
  perform public.imp_add_photos(v.id, null,
    (select jsonb_agg(x) from jsonb_array_elements(p_photos) x
     where x->>'kind' in ('parking','police_doc','front','back','right','left','vin')), s.username);

  update imp_vehicles set
    plate = btrim(coalesce(p_data->>'plate','')),
    plate_key = case when pl<>'' then pl else 'VIN:'||vn end,
    vin = vn, impound_no = ino,
    source_place = coalesce(nullif(btrim(p_data->>'source_place'),''), source_place),
    guard_checked_by = s.username, guard_checked_at = now(),
    updated_by = s.username, updated_at = now()
  where id = v.id returning * into n;

  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key in ('plate','vin','impound_no','source_place');
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'guard_check', coalesce(diff,'{}') || jsonb_build_object('replaced_photos', coalesce(to_jsonb(rep),'[]'),
          'note', coalesce(p_data->>'note','')));
  return jsonb_build_object('id', v.id, 'ok', true);
end $$;


-- فحص: مركبات السائقين بانتظار مطابقة الحارس
select v.id as "ملف", v.plate as "اللوحة", st.name as "الموقع", d.name as "السائق", v.entry_at as "الدخول"
from public.imp_vehicles v join public.imp_sites st on st.code = v.site left join public.imp_drivers d on d.id = v.driver_id
where v.driver_intake and v.guard_checked_at is null order by v.id;
