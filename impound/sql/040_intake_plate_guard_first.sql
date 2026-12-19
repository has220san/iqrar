-- =====================================================================
-- رقم اللوحة عند التسجيل، والحارس قبل مدخل البيانات
-- يُنفَّذ في Supabase → SQL Editor بعد 039. آمن لإعادة التنفيذ.
--
-- 1) السائق والحارس يكتبان رقم اللوحة (اختياري) في بداية التسجيل، ويعدّلانه عند المطابقة
--    أو تعديل الصور. (imp_intake يحفظ اللوحة من قبل، والتعديل هنا لا يمسح الهيكل ورقم الإيواء.)
-- 2) ما سجّله السائق لا يظهر لمدخل البيانات في «المراجعة» ولا يُحسب «بانتظار المراجعة»
--    حتى يطابقه الحارس، والخادم يرفض مراجعته قبل المطابقة.
-- 3) السائق الثاني من خارج المؤسسة دائماً: يُكتب اسمه (driver2_name) بدل الاختيار من القائمة.
--    يُربط بسائق خارجي بنفس الاسم إن وُجد، وإلا يُضاف سائق خارجي جديد.
-- =====================================================================

-- ---------- السائق الثاني بالاسم المكتوب (ويبقى driver2_id للتوافق مع العمليات المحفوظة على الأجهزة) ----------
create or replace function public.imp_driver2_from(p_data jsonb, p_driver1 bigint) returns bigint
language plpgsql security definer set search_path = public as $$
declare d bigint; nm text := regexp_replace(btrim(coalesce(p_data->>'driver2_name','')), '\s+', ' ', 'g');
begin
  if p_data ? 'driver2_name' then
    if nm = '' then return null; end if;
    select id into d from imp_drivers where active and kind = 'external' and lower(name) = lower(nm) order by id limit 1;
    if d is null then
      insert into imp_drivers(kind, name) values ('external', nm) returning id into d;
    end if;
    if d is not distinct from p_driver1 then return null; end if;
    return d;
  end if;
  d := nullif(p_data->>'driver2_id','')::bigint;
  if d is null or d is not distinct from p_driver1 then return null; end if;
  if not exists (select 1 from imp_drivers where id = d and active) then raise exception 'السائق الثاني غير موجود'; end if;
  return d;
end $$;
revoke all on function public.imp_driver2_from(jsonb, bigint) from public, anon, authenticated;

-- هل المركبة بانتظار مطابقة الحارس؟
create or replace function public.imp_wait_guard(v public.imp_vehicles) returns boolean
language sql stable as $$ select v.driver_intake and v.guard_checked_at is null and v.status = 1 $$;

-- ---------- تطبيق التعديل (نفس 039): اللوحة وحدها لا تمسح الهيكل ورقم الإيواء ----------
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

-- ---------- القوائم (نفس 029): «بانتظار المراجعة» بدون ما ينتظر مطابقة الحارس ----------
create or replace function public.imp_list(p_token text, p_site text default '', p_status int default 0,
                                           p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  res := public.imp_list_base(p_token, p_site, p_status, p_q, p_limit, p_offset);
  if p_status = 1 then
    res := (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res) with ordinality t(x, i)
            join imp_vehicles v on v.id = (x->>'id')::bigint
            where not public.imp_wait_guard(v));
  end if;
  if s.role <> 'reception' then return res; end if;
  return (select coalesce(jsonb_agg(x || jsonb_build_object('location', public.imp_vehicle_location((x->>'id')::bigint)) order by i), '[]')
          from jsonb_array_elements(res) with ordinality t(x, i)
          where not public.imp_rec_blocked(s, (x->>'id')::bigint));
end $$;

-- ---------- المتابعة (نفس 023): العدد بدون ما ينتظر مطابقة الحارس ----------
create or replace function public.imp_counts(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return public.imp_counts_base(p_token)
    || jsonb_build_object('pending_review', (select count(*) from imp_vehicles v where v.status = 1 and not public.imp_wait_guard(v)),
                          'pending_guard', (select count(*) from imp_vehicles v where public.imp_wait_guard(v)));
end $$;

-- ---------- مراجعة مدخل البيانات (نفس 039) + لا مراجعة قبل مطابقة الحارس ----------
create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry');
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
