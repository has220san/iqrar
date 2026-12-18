-- =====================================================================
-- تسجيل المركبة: التعديل بعد الإرسال، وصور إضافية، وسائق ثانٍ شارك في النقل
-- يُنفَّذ في Supabase → SQL Editor بعد 036. آمن لإعادة التنفيذ.
--
-- 1) سائق ثانٍ (driver2_id): يُختار عند التسجيل أو التعديل أو مطابقة الحارس.
--    المركبة تظهر في «استعلام مركبة» عند السائقين الاثنين.
-- 2) نوع صورة جديد «صورة إضافية» (extra) مع ملاحظة، يضيفه السائق أو الحارس.
-- 3) تعديل التسجيل بعد الإرسال (اللوحة، الهيكل، رقم الإيواء، من أين أتت،
--    السائق الثاني، صورة أوضح بدل صورة، صور إضافية):
--    - السائق: ما سجّله هو. الحارس وموظف ذهبان: مركبات موقعهم.
--    - التعديل متاح ما دامت المركبة «بانتظار المراجعة». بعد مراجعة مدخل البيانات يتوقف.
--    الصورة المستبدلة تبقى في الملف ولا تُحذف، وكل تعديل في سجل التعديلات.
-- =====================================================================

alter table public.imp_vehicles add column if not exists driver2_id bigint references public.imp_drivers(id);
create index if not exists imp_vehicles_driver2 on public.imp_vehicles(driver2_id) where driver2_id is not null;

-- نوع الصورة extra: نضيفه إلى القائمة الحالية كما هي
do $$
declare cname text; def text;
begin
  select c.conname, pg_get_constraintdef(c.oid) into cname, def
  from pg_constraint c
  where c.conrelid = 'public.imp_photos'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%kind%'
  limit 1;
  if cname is not null and def not like '%''extra''%' then
    execute format('alter table public.imp_photos drop constraint %I', cname);
    execute 'alter table public.imp_photos add constraint ' || quote_ident(cname) || ' '
         || regexp_replace(def, 'ARRAY\[', 'ARRAY[''extra''::text, ');
  end if;
end $$;

-- ---------- قائمة السائقين: السائق يرى سائقي المؤسسة فقط (بلا جوالات) لاختيار السائق الثاني ----------
create or replace function public.imp_drivers_list(p_token text, p_q text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return (select coalesce(jsonb_agg(to_jsonb(d) order by d.kind, d.name),'[]') from (
    select id, kind, name, case when s.role = 'driver' then '' else phone end phone from imp_drivers
    where active and (s.role <> 'driver' or kind = 'internal')
      and (p_q = '' or name ilike '%'||p_q||'%' or phone like '%'||p_q||'%')
    order by kind, name limit 300) d);
end $$;

-- ---------- السائق الثاني من بيانات الطلب (يُتجاهل إن كان هو نفس السائق الأول) ----------
create or replace function public.imp_driver2_from(p_data jsonb, p_driver1 bigint) returns bigint
language plpgsql stable set search_path = public as $$
declare d bigint := nullif(p_data->>'driver2_id','')::bigint;
begin
  if d is null or d is not distinct from p_driver1 then return null; end if;
  if not exists (select 1 from imp_drivers where id = d and active) then raise exception 'السائق الثاني غير موجود'; end if;
  return d;
end $$;

-- ---------- تسجيل دخول مركبة (نفس 036) + السائق الثاني ----------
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
    ph := coalesce((select jsonb_agg(x) from jsonb_array_elements(ph) x where x->>'kind' <> 'parking'), '[]');
  else
    perform public.imp_need(s,'guard','dhahban');
    if not public.imp_can_site(s, site) then raise exception 'ليس لديك صلاحية على هذا الموقع'; end if;
  end if;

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

  insert into imp_vehicles(client_ref,impound_no,plate,plate_key,vin,make_model,color,source_place,driver_id,driver2_id,
                           site,status,has_belongings,notes,entry_at,created_by,driver_intake)
  values ((p_data->>'client_ref')::uuid, ino, btrim(coalesce(p_data->>'plate','')),
          case when pl<>'' then pl else 'VIN:'||vn end, vn,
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

-- ---------- من يحق له تعديل التسجيل ----------
create or replace function public.imp_intake_can_edit(s public.imp_staff, v public.imp_vehicles) returns boolean
language sql stable as $$
  select case
    when s.role = 'driver' then v.driver_intake and v.created_by = s.username and v.status = 1
    when s.role in ('guard','dhahban','manager') then public.imp_can_site(s, v.site) and v.status = 1
    else false end
$$;

-- ---------- قراءة التسجيل للتعديل (يعمل للسائق أيضاً) ----------
create or replace function public.imp_intake_get(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles;
begin
  s := public.imp_me_any(p_token);
  select * into v from imp_vehicles where id = p_id;
  if not found then raise exception 'الملف غير موجود'; end if;
  if not (public.imp_intake_can_edit(s, v)
          or (s.role in ('guard','dhahban','manager') and public.imp_can_site(s, v.site) and v.driver_intake and v.guard_checked_at is null)) then
    raise exception 'لا يمكن تعديل هذا التسجيل الآن';
  end if;
  return jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,'source_place',v.source_place,
    'site',v.site,'site_name',(select name from imp_sites where code=v.site),'status',v.status,'entry_at',v.entry_at,
    'driver_intake',v.driver_intake,'guard_checked_at',v.guard_checked_at,'guard_checked_by',v.guard_checked_by,
    'driver_id',v.driver_id,'driver2_id',v.driver2_id,
    'driver',(select jsonb_build_object('id',id,'name',name) from imp_drivers where id=v.driver_id),
    'driver2',(select jsonb_build_object('id',id,'name',name) from imp_drivers where id=v.driver2_id),
    'can_edit', public.imp_intake_can_edit(s, v),
    'photos',(select coalesce(jsonb_agg(jsonb_build_object('id',ph.id,'kind',ph.kind,'path',ph.path,'note',ph.note,'replaced',ph.replaced,
                'taken_by',ph.taken_by,'created_at',ph.created_at) order by ph.id),'[]')
              from imp_photos ph where ph.vehicle_id=v.id and ph.movement_id is null
                and ph.kind in ('police_doc','front','back','right','left','vin','parking','extra')));
end $$;

-- ---------- تطبيق التعديل (مشترك بين التعديل ومطابقة الحارس) ----------
create or replace function public.imp_intake_apply(s public.imp_staff, v public.imp_vehicles, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare n public.imp_vehicles; diff jsonb; rep text[]; nx int;
        pl text := public.imp_norm_plate(p_data->>'plate'); vn text := public.imp_norm_vin(p_data->>'vin');
        ino text := btrim(coalesce(p_data->>'impound_no',''));
begin
  if pl = '' and vn = '' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
  if ino <> '' and exists (select 1 from imp_vehicles where impound_no = ino and id <> v.id) then
    raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
  end if;
  -- الصور البديلة: القديمة من نفس النوع تُعلَّم «مستبدلة» ولا تُحذف
  select array_agg(distinct x->>'kind') into rep from jsonb_array_elements(coalesce(p_photos,'[]')) x
  where x->>'kind' in ('police_doc','front','back','right','left','vin');
  if rep is not null then
    update imp_photos set replaced = true where vehicle_id = v.id and movement_id is null and kind = any(rep) and not replaced;
  end if;
  select count(*) into nx from jsonb_array_elements(coalesce(p_photos,'[]')) x where x->>'kind' = 'extra';
  perform public.imp_add_photos(v.id, null,
    (select jsonb_agg(x) from jsonb_array_elements(coalesce(p_photos,'[]')) x
     where x->>'kind' in ('parking','police_doc','front','back','right','left','vin','extra')), s.username);

  update imp_vehicles set
    plate = btrim(coalesce(p_data->>'plate','')),
    plate_key = case when pl<>'' then pl else 'VIN:'||vn end,
    vin = vn, impound_no = ino,
    source_place = coalesce(nullif(btrim(p_data->>'source_place'),''), source_place),
    driver2_id = case when p_data ? 'driver2_id' then public.imp_driver2_from(p_data, v.driver_id) else driver2_id end,
    updated_by = s.username, updated_at = now()
  where id = v.id returning * into n;

  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key in ('plate','vin','impound_no','source_place','driver2_id');
  return coalesce(diff,'{}') || jsonb_build_object('replaced_photos', coalesce(to_jsonb(rep),'[]'), 'extra_photos', nx);
end $$;
revoke all on function public.imp_intake_apply(public.imp_staff, public.imp_vehicles, jsonb, jsonb) from public, anon, authenticated;

-- ---------- تعديل التسجيل ----------
create or replace function public.imp_intake_edit(p_token text, p_id bigint, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; ch jsonb;
begin
  s := public.imp_me_any(p_token);
  select * into v from imp_vehicles where id = p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if not public.imp_intake_can_edit(s, v) then
    raise exception '%', case when v.status <> 1
      then 'تمت مراجعة هذه المركبة، ولا يمكن تعديل التسجيل بعد المراجعة' else 'لا يمكن تعديل هذا التسجيل' end;
  end if;
  ch := public.imp_intake_apply(s, v, p_data, p_photos);
  insert into imp_audit(vehicle_id,username,action,changes) values (v.id, s.username, 'intake_edit', ch);
  return jsonb_build_object('id', v.id, 'ok', true);
end $$;

-- ---------- مطابقة الحارس (نفس 036) + السائق الثاني والصور الإضافية ----------
create or replace function public.imp_guard_check(p_token text, p_id bigint, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; ch jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'guard','dhahban');
  select * into v from imp_vehicles where id=p_id for update;
  if not found or not public.imp_can_site(s, v.site) then raise exception 'NOT_ALLOWED'; end if;
  if not v.driver_intake then raise exception 'هذه المركبة لم يسجّلها سائق'; end if;
  if v.guard_checked_at is not null then raise exception 'تمت مطابقة هذه المركبة من قبل (%)', v.guard_checked_by; end if;
  if not exists (select 1 from jsonb_array_elements(coalesce(p_photos,'[]')) x where x->>'kind'='parking'
                 and nullif(x->>'accuracy','') is not null and (x->>'accuracy')::real <= 10) then
    raise exception 'صوّر المركبة في مكانها في الحوش بدقة موقع 10 أمتار أو أفضل';
  end if;
  ch := public.imp_intake_apply(s, v, p_data, p_photos);
  update imp_vehicles set guard_checked_by = s.username, guard_checked_at = now() where id = v.id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'guard_check', ch || jsonb_build_object('note', coalesce(p_data->>'note','')));
  return jsonb_build_object('id', v.id, 'ok', true);
end $$;

-- ---------- تسجيلاتي: آخر ما سجّله الموظف أو السائق، مع إمكانية التعديل ----------
create or replace function public.imp_my_intakes(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return (select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
            'site_name',st.name,'entry_at',v.entry_at,'status',v.status,'driver_intake',v.driver_intake,
            'guard_checked_at',v.guard_checked_at,'can_edit',public.imp_intake_can_edit(s, v),
            'driver2',(select name from imp_drivers where id=v.driver2_id)) order by v.id desc),'[]')
          from (select * from imp_vehicles where created_by = s.username and created_at > now() - interval '7 days'
                order by id desc limit 20) v
          join imp_sites st on st.code = v.site);
end $$;

-- ---------- ملف المركبة (نفس 029) + اسم السائق الثاني ----------
create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_vehicle_base(p_token, p_id);
  if s.role = 'reception' then res := res || jsonb_build_object('location', public.imp_vehicle_location(p_id)); end if;
  return res || jsonb_build_object('driver2', (select jsonb_build_object('id',d.id,'name',d.name) from imp_vehicles v
                                               join imp_drivers d on d.id = v.driver2_id where v.id = p_id));
end $$;

-- ---------- قائمة الحارس (نفس 036) + السائق الثاني ----------
create or replace function public.imp_guard_checks(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'guard','dhahban');
  return (select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
            'source_place',v.source_place,'site',v.site,'site_name',st.name,'entry_at',v.entry_at,
            'driver',(select name from imp_drivers where id=v.driver_id),
            'driver2',(select name from imp_drivers where id=v.driver2_id)) order by v.id),'[]')
          from imp_vehicles v join imp_sites st on st.code=v.site
          where v.driver_intake and v.guard_checked_at is null and v.status <> 7 and public.imp_can_site(s, v.site));
end $$;

-- ---------- «استعلام مركبة» (نفس 032): تظهر للسائق الثاني أيضاً ----------
create or replace function public.imp_vehicle_by_driver(v public.imp_vehicles, d public.imp_drivers) returns boolean
language sql stable as $$
  select v.driver_id = d.id or v.driver2_id = d.id
      or (v.driver_id is null and public.imp_tow_keys(v.legacy, v.notes) && public.imp_driver_keys(d))
$$;

create or replace function public.imp_driver_vehicle_lookup(p_token text, p_q text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; d public.imp_drivers; keys text[];
        q text := public.imp_norm_plate(p_q); qd text := regexp_replace(coalesce(p_q,''),'\D','','g');
        ids bigint[];
begin
  s := public.imp_me_any(p_token);
  if s.role = 'driver' then
    select * into d from imp_drivers where id = s.driver_id;
    if not found then raise exception 'حسابك غير مربوط بسجل سائق. راجع المدير'; end if;
    keys := public.imp_driver_keys(d);
    select array_agg(id) into ids from (
      select id from imp_vehicles where driver_id = d.id
      union
      select id from imp_vehicles where driver2_id = d.id
      union
      select id from imp_vehicles where driver_id is null and public.imp_tow_keys(legacy, notes) && keys) t;
    ids := coalesce(ids, '{}');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'impound_no', v.impound_no, 'plate', v.plate, 'make_model', v.make_model, 'color', v.color,
      'site', coalesce(st.name, v.site), 'status', v.status, 'entry_at', v.entry_at, 'exit_at', v.exit_at,
      'drivers', case when v.driver_id is null then to_jsonb(public.imp_tow_parts(v.legacy, v.notes))
                      when v.driver2_id is not null then (select coalesce(jsonb_agg(name order by id = v.driver2_id), '[]')
                                                          from imp_drivers where id in (v.driver_id, v.driver2_id))
                      else '[]'::jsonb end)
      order by x.t desc nulls last), '[]')
    from (select v.id, coalesce(v.exit_at, v.entry_at, v.created_at) t from imp_vehicles v
          where (s.role <> 'driver' or v.id = any(ids))
            and (q = '' or v.plate_key like '%'||q||'%' or replace(v.plate_key,' ','') like '%'||replace(q,' ','')||'%'
                 or (length(qd) >= 3 and v.impound_no = btrim(p_q)))
          order by coalesce(v.exit_at, v.entry_at, v.created_at) desc nulls last limit 30) x
    join imp_vehicles v on v.id = x.id left join imp_sites st on st.code = v.site);
end $$;

-- فحص: المركبات التي لها سائق ثانٍ
select v.id as "ملف", v.plate as "اللوحة", d1.name as "السائق", d2.name as "السائق الثاني"
from public.imp_vehicles v left join public.imp_drivers d1 on d1.id = v.driver_id join public.imp_drivers d2 on d2.id = v.driver2_id
order by v.id desc limit 50;
