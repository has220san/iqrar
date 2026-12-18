-- =====================================================================
-- التسجيل بالتصوير فقط: السائق والحارس يصوّرون، ومدخل البيانات يكتب البيانات
-- يُنفَّذ في Supabase → SQL Editor بعد 038. آمن لإعادة التنفيذ.
--
-- 1) السائق والحارس: صفحة تصوير واحدة (ورقة الإيواء، الأمام، الخلف، الجانبان،
--    رقم الهيكل) + صور إضافية (داخل المركبة/أغراضها، خارجية، أخرى).
--    لا تُطلب اللوحة ولا أي بيانات مكتوبة عند التسجيل.
-- 2) تصوير المركبة في مكانها في الحوش: للحارس فقط واختياري (عند التسجيل أو المطابقة).
-- 3) مدخل البيانات يكتب كل البيانات عند المراجعة، ومعها السائق والسائق الثاني.
--    المركبة بلا لوحة بعد تُعرض «بانتظار البيانات».
-- =====================================================================

-- ---------- تسجيل دخول مركبة: صور فقط ----------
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

-- ---------- قراءة التسجيل للتعديل (نفس 038) + صور المقتنيات ----------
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
                and ph.kind in ('police_doc','front','back','right','left','vin','parking','extra','belongings')));
end $$;

-- ---------- تطبيق التعديل: الصور والسائق الثاني. البيانات المكتوبة فقط إن أُرسلت ----------
create or replace function public.imp_intake_apply(s public.imp_staff, v public.imp_vehicles, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare n public.imp_vehicles; diff jsonb; rep text[]; nx int; nb int; has_txt boolean := p_data ? 'plate' or p_data ? 'vin';
        pl text := public.imp_norm_plate(p_data->>'plate'); vn text := public.imp_norm_vin(p_data->>'vin');
        ino text := btrim(coalesce(p_data->>'impound_no',''));
begin
  if has_txt then
    if pl = '' and vn = '' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
    if ino <> '' and exists (select 1 from imp_vehicles where impound_no = ino and id <> v.id) then
      raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
    end if;
  end if;
  select array_agg(distinct x->>'kind') into rep from jsonb_array_elements(coalesce(p_photos,'[]')) x
  where x->>'kind' in ('police_doc','front','back','right','left','vin');
  if rep is not null then
    update imp_photos set replaced = true where vehicle_id = v.id and movement_id is null and kind = any(rep) and not replaced;
  end if;
  select count(*) filter (where x->>'kind' = 'extra'), count(*) filter (where x->>'kind' = 'belongings') into nx, nb
  from jsonb_array_elements(coalesce(p_photos,'[]')) x;
  perform public.imp_add_photos(v.id, null,
    (select jsonb_agg(x) from jsonb_array_elements(coalesce(p_photos,'[]')) x
     where x->>'kind' in ('parking','police_doc','front','back','right','left','vin','extra','belongings')), s.username);

  update imp_vehicles set
    plate = case when has_txt then btrim(coalesce(p_data->>'plate','')) else plate end,
    plate_key = case when not has_txt then plate_key when pl<>'' then pl else 'VIN:'||vn end,
    vin = case when has_txt then vn else vin end,
    impound_no = case when has_txt then ino else impound_no end,
    source_place = coalesce(nullif(btrim(p_data->>'source_place'),''), source_place),
    driver2_id = case when p_data ? 'driver2_id' then public.imp_driver2_from(p_data, v.driver_id) else driver2_id end,
    has_belongings = has_belongings or nb > 0,
    updated_by = s.username, updated_at = now()
  where id = v.id returning * into n;

  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key in ('plate','vin','impound_no','source_place','driver2_id');
  return coalesce(diff,'{}') || jsonb_build_object('replaced_photos', coalesce(to_jsonb(rep),'[]'), 'extra_photos', nx, 'belongings_photos', nb);
end $$;
revoke all on function public.imp_intake_apply(public.imp_staff, public.imp_vehicles, jsonb, jsonb) from public, anon, authenticated;

-- ---------- مطابقة الحارس: صورة الحوش اختيارية ----------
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
  if exists (select 1 from jsonb_array_elements(coalesce(p_photos,'[]')) x where x->>'kind'='parking'
             and (nullif(x->>'accuracy','') is null or (x->>'accuracy')::real > 10)) then
    raise exception 'صورة المكان تحتاج دقة موقع 10 أمتار أو أفضل';
  end if;
  ch := public.imp_intake_apply(s, v, p_data, p_photos);
  update imp_vehicles set guard_checked_by = s.username, guard_checked_at = now() where id = v.id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'guard_check', ch || jsonb_build_object('note', coalesce(p_data->>'note','')));
  return jsonb_build_object('id', v.id, 'ok', true);
end $$;

-- ---------- مراجعة مدخل البيانات (نفس 001) + السائق الثاني ----------
create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry');
  select * into v from imp_vehicles where id=p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'الملف مؤرشف'; end if;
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
    driver2_id=case when p_data ? 'driver2_id'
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
