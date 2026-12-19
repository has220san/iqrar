-- =====================================================================
-- أمين الصندوق (المحاسب): تعديل بيانات المركبة كاملة + تعديل موقع المركبة
-- يُنفَّذ في Supabase → SQL Editor بعد 043. آمن لإعادة التنفيذ.
--
-- - imp_vehicle_save: المحاسب يعدّل كل بيانات المركبة مثل مدخل البيانات.
-- - imp_vehicle_set_location (جديدة): المحاسب والمدير يغيّرون الموقع (الحوش)
--   والمربع والإحداثيات. كل تغيير يُسجّل في سجل التعديلات.
-- - ملف المركبة يُرجع «موقع المركبة» للمحاسب والمدير أيضاً (كان للاستقبال فقط).
-- =====================================================================

alter table public.imp_vehicles add column if not exists loc_lat float8;
alter table public.imp_vehicles add column if not exists loc_lng float8;
alter table public.imp_vehicles add column if not exists loc_at  timestamptz;
alter table public.imp_vehicles add column if not exists loc_by  text;

-- ---------- موقع المركبة (نفس 029) + الإحداثيات المعدّلة يدوياً ----------
-- الأحدث يغلب: إن صوّر الحارس مكانها بعد التعديل اليدوي تُعتمد صورته.
create or replace function public.imp_vehicle_location(p_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'bay', nullif(v.legacy->>'bay',''),
    'lat', case when mm.m then v.loc_lat else ph.lat end,
    'lng', case when mm.m then v.loc_lng else ph.lng end,
    'accuracy', case when mm.m then null else ph.accuracy end,
    'at', case when mm.m then v.loc_at else ph.created_at end,
    'manual_by', case when mm.m then coalesce((select nullif(display_name,'') from imp_staff where username = v.loc_by), v.loc_by) end))
  from (select 1) one
  left join imp_vehicles v on v.id = p_id
  left join lateral (select lat, lng, accuracy, created_at from imp_photos
                     where vehicle_id = p_id and lat is not null and kind in ('parking','transfer_in')
                     order by id desc limit 1) ph on true
  cross join lateral (select v.loc_lat is not null and (ph.created_at is null or v.loc_at >= ph.created_at) as m) mm
$$;
revoke all on function public.imp_vehicle_location(bigint) from public, anon, authenticated;

-- ---------- ملف المركبة (نفس 038) + الموقع للمحاسب والمدير ----------
create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_vehicle_base(p_token, p_id);
  if s.role in ('reception','accountant','manager') then
    res := res || jsonb_build_object('location', public.imp_vehicle_location(p_id));
  end if;
  return res || jsonb_build_object('driver2', (select jsonb_build_object('id',d.id,'name',d.name) from imp_vehicles v
                                               join imp_drivers d on d.id = v.driver2_id where v.id = p_id));
end $$;

-- ---------- حفظ البيانات (نفس 040) + المحاسب ----------
create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry','accountant');
  select * into v from imp_vehicles where id=p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'الملف مؤرشف'; end if;
  if public.imp_wait_guard(v) then raise exception 'سجّلها السائق وهي بانتظار مطابقة الحارس. راجعها بعد المطابقة'; end if;
  vn := public.imp_norm_vin(p_data->>'vin');
  pl := public.imp_norm_plate(p_data->>'plate');
  ino := btrim(coalesce(p_data->>'impound_no',''));
  if pl='' and vn='' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
  if vn<>'' and not public.imp_vin_ok(vn) and coalesce((p_data->>'vin_nonstandard')::boolean,false) is not true then
    raise exception 'رقم الهيكل يجب أن يكون 17 خانة بلا الحروف I و O و Q';
  end if;
  if ino<>'' and exists (select 1 from imp_vehicles where impound_no=ino and id<>v.id) then
    raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
  end if;
  update imp_vehicles set
    impound_no=ino, plate=btrim(coalesce(p_data->>'plate','')),
    plate_key=case when pl<>'' then pl when vn<>'' then 'VIN:'||vn else plate_key end,
    vin=vn, vin_nonstandard=coalesce((p_data->>'vin_nonstandard')::boolean,false),
    make_model=coalesce(p_data->>'make_model',''), color=coalesce(p_data->>'color',''),
    model_year=nullif(regexp_replace(coalesce(p_data->>'model_year',''),'\D','','g'),'')::int,
    vehicle_class=coalesce(p_data->>'vehicle_class',''), officer_name=coalesce(p_data->>'officer_name',''),
    source_place=coalesce(p_data->>'source_place',source_place), notes=coalesce(p_data->>'notes',notes),
    driver_id=coalesce(nullif(p_data->>'driver_id','')::bigint, driver_id),
    driver2_id=case when p_data ? 'driver2_id' or p_data ? 'driver2_name'
                    then public.imp_driver2_from(p_data, coalesce(nullif(p_data->>'driver_id','')::bigint, driver_id)) else driver2_id end,
    status=case when status=1 then 2 else status end,
    reviewed_by=case when status=1 then s.username else reviewed_by end,
    reviewed_at=case when status=1 then now() else reviewed_at end,
    updated_by=s.username, updated_at=now()
  where id=v.id returning * into n;
  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key not in ('updated_at','updated_by','reviewed_at','reviewed_by');
  insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,case when v.status=1 then 'review' else 'edit' end,diff);
  return jsonb_build_object('id',v.id,'status',n.status);
end $$;

-- ---------- تعديل موقع المركبة: الحوش والمربع والإحداثيات ----------
-- p_lat و p_lng فارغان = تبقى الإحداثيات كما هي. p_clear_coords = حذف الإحداثيات اليدوية.
create or replace function public.imp_vehicle_set_location(p_token text, p_id bigint, p_site text, p_bay text,
                                                           p_lat float8 default null, p_lng float8 default null,
                                                           p_clear_coords boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; st public.imp_sites; bay text; old_bay text; ch jsonb := '{}';
        old_loc jsonb; new_loc jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  select * into v from imp_vehicles where id=p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'المركبة خرجت، لا يمكن تعديل موقعها'; end if;
  select * into st from imp_sites where code = coalesce(nullif(btrim(p_site),''), v.site);
  if not found then raise exception 'الموقع غير موجود'; end if;
  if st.code <> v.site then
    if v.status = 3 then raise exception 'المركبة في النقل الآن. غيّر الموقع بعد استلامها'; end if;
    if not st.active then raise exception 'اختر موقعاً فعّالاً'; end if;
  end if;
  if (p_lat is null) <> (p_lng is null) then raise exception 'اكتب خط العرض وخط الطول معاً'; end if;
  if p_lat is not null and (p_lat not between -90 and 90 or p_lng not between -180 and 180) then
    raise exception 'الإحداثيات غير صحيحة';
  end if;
  bay := btrim(coalesce(p_bay,''));
  old_bay := coalesce(v.legacy->>'bay','');
  old_loc := public.imp_vehicle_location(v.id);

  update imp_vehicles set
    site = st.code,
    legacy = case when bay = old_bay then legacy
                  when bay = '' then coalesce(legacy,'{}'::jsonb) - 'bay'
                  else coalesce(legacy,'{}'::jsonb) || jsonb_build_object('bay', bay) end,
    loc_lat = case when p_clear_coords then null when p_lat is not null then p_lat else loc_lat end,
    loc_lng = case when p_clear_coords then null when p_lat is not null then p_lng else loc_lng end,
    loc_at  = case when p_clear_coords then null when p_lat is not null then now() else loc_at end,
    loc_by  = case when p_clear_coords then null when p_lat is not null then s.username else loc_by end,
    updated_by = s.username, updated_at = now()
  where id = v.id;

  new_loc := public.imp_vehicle_location(v.id);
  if st.code <> v.site then
    ch := ch || jsonb_build_object('الموقع', jsonb_build_array((select name from imp_sites where code=v.site), st.name));
  end if;
  if bay <> old_bay then ch := ch || jsonb_build_object('المربع', jsonb_build_array(nullif(old_bay,''), nullif(bay,''))); end if;
  if (old_loc->>'lat', old_loc->>'lng') is distinct from (new_loc->>'lat', new_loc->>'lng') then
    ch := ch || jsonb_build_object('الإحداثيات', jsonb_build_array(
      case when old_loc ? 'lat' then (old_loc->>'lat')||', '||(old_loc->>'lng') end,
      case when new_loc ? 'lat' then (new_loc->>'lat')||', '||(new_loc->>'lng') end));
  end if;
  if ch <> '{}'::jsonb then
    insert into imp_audit(vehicle_id,username,action,changes) values (v.id, s.username, 'location_edit', ch);
  end if;
  return jsonb_build_object('id', v.id, 'site', st.code, 'changed', ch <> '{}'::jsonb);
end $$;
revoke all on function public.imp_vehicle_set_location(text,bigint,text,text,float8,float8,boolean) from public;
grant execute on function public.imp_vehicle_set_location(text,bigint,text,text,float8,float8,boolean) to anon, authenticated;
