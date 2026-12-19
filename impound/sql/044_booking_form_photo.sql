-- =====================================================================
-- صورة «نموذج الحجز» الاختيارية مع ورقة الإيواء
-- يُنفَّذ في Supabase → SQL Editor بعد 043. آمن لإعادة التنفيذ.
--
-- عند التصوير (السائق أو الحارس) تظهر خانة ثانية بعد ورقة الإيواء: «نموذج الحجز»،
-- وهي اختيارية. تُحفظ بنوع booking_form وتظهر في ملف المركبة بعد ورقة الإيواء،
-- ويمكن إضافتها أو إعادة تصويرها من «تعديل الصور» أو مطابقة الحارس.
-- =====================================================================

-- 1) نوع الصورة booking_form: نضيفه إلى القائمة الحالية كما هي (نفس طريقة 038)
do $$
declare cname text; def text;
begin
  select c.conname, pg_get_constraintdef(c.oid) into cname, def
  from pg_constraint c
  where c.conrelid = 'public.imp_photos'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%kind%'
  limit 1;
  if cname is not null and def not like '%''booking_form''%' then
    execute format('alter table public.imp_photos drop constraint %I', cname);
    execute 'alter table public.imp_photos add constraint ' || quote_ident(cname) || ' '
         || regexp_replace(def, 'ARRAY\[', 'ARRAY[''booking_form''::text, ');
  end if;
end $$;

-- 2) قراءة التسجيل للتعديل (نفس 039) + نموذج الحجز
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
                and ph.kind in ('police_doc','booking_form','front','back','right','left','vin','parking','extra','belongings')));
end $$;

-- 3) تطبيق التعديل/المطابقة (نفس 040) + نموذج الحجز (إضافته أو استبداله)
create or replace function public.imp_intake_apply(s public.imp_staff, v public.imp_vehicles, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare n public.imp_vehicles; diff jsonb; rep text[]; nx int; nb int;
        has_vin boolean := p_data ? 'vin'; has_pl boolean := p_data ? 'plate';
        pl text; vn text; ino text := btrim(coalesce(p_data->>'impound_no',''));
begin
  pl := case when has_pl then public.imp_norm_plate(p_data->>'plate') else public.imp_norm_plate(v.plate) end;
  vn := case when has_vin then public.imp_norm_vin(p_data->>'vin') else coalesce(v.vin,'') end;
  if has_vin then
    if pl = '' and vn = '' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
    if ino <> '' and exists (select 1 from imp_vehicles where impound_no = ino and id <> v.id) then
      raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
    end if;
  end if;
  select array_agg(distinct x->>'kind') into rep from jsonb_array_elements(coalesce(p_photos,'[]')) x
  where x->>'kind' in ('police_doc','booking_form','front','back','right','left','vin');
  if rep is not null then
    update imp_photos set replaced = true where vehicle_id = v.id and movement_id is null and kind = any(rep) and not replaced;
  end if;
  select count(*) filter (where x->>'kind' = 'extra'), count(*) filter (where x->>'kind' = 'belongings') into nx, nb
  from jsonb_array_elements(coalesce(p_photos,'[]')) x;
  perform public.imp_add_photos(v.id, null,
    (select jsonb_agg(x) from jsonb_array_elements(coalesce(p_photos,'[]')) x
     where x->>'kind' in ('parking','police_doc','booking_form','front','back','right','left','vin','extra','belongings')), s.username);

  update imp_vehicles set
    plate = case when has_pl then btrim(coalesce(p_data->>'plate','')) else plate end,
    plate_key = case when not (has_pl or has_vin) then plate_key
                     when pl <> '' then pl
                     when vn <> '' then 'VIN:'||vn
                     when plate_key like 'NEW:%' then plate_key
                     else 'NEW:'||coalesce(client_ref::text, id::text) end,
    vin = case when has_vin then vn else vin end,
    impound_no = case when has_vin then ino else impound_no end,
    source_place = coalesce(nullif(btrim(p_data->>'source_place'),''), source_place),
    driver2_id = case when p_data ? 'driver2_id' or p_data ? 'driver2_name' then public.imp_driver2_from(p_data, v.driver_id) else driver2_id end,
    has_belongings = has_belongings or nb > 0,
    updated_by = s.username, updated_at = now()
  where id = v.id returning * into n;

  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key in ('plate','vin','impound_no','source_place','driver2_id');
  return coalesce(diff,'{}') || jsonb_build_object('replaced_photos', coalesce(to_jsonb(rep),'[]'), 'extra_photos', nx, 'belongings_photos', nb);
end $$;
revoke all on function public.imp_intake_apply(public.imp_staff, public.imp_vehicles, jsonb, jsonb) from public, anon, authenticated;
