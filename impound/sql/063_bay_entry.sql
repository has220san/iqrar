-- =====================================================================
-- رقم المربع: يدخله مدخل البيانات لتحديد مكان المركبة في الحوش (اختياري)
-- يُنفَّذ في Supabase → SQL Editor بعد 060. آمن لإعادة التنفيذ. لا يغيّر أي بيانات.
--
-- - يُحفظ في نفس خانة «المربع» المستوردة من الإكسل والتي يعدّلها المحاسب من
--   «تعديل الموقع»، فتظهر القيمة نفسها في ملف المركبة والقائمة وأمر الخروج للحارس.
-- - تغييره يُسجَّل في سجل التعديلات.
-- - الدالة هي نفسها في 060 (ومنها رقم القضية) مع إضافة المربع فقط.
-- =====================================================================

create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb; pc int; bay text; old_bay text;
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
  pc := nullif(regexp_replace(coalesce(p_data->>'plates_count',''),'\D','','g'),'')::int;
  if pc > 9 then raise exception 'عدد اللوحات غير صحيح'; end if;
  -- المربع: إن لم يُرسل يبقى كما هو. الأرقام العربية تُحوَّل حتى لا يُسجَّل المربع نفسه بشكلين
  old_bay := coalesce(v.legacy->>'bay','');
  bay := case when p_data ? 'bay' then translate(btrim(coalesce(p_data->>'bay','')),'٠١٢٣٤٥٦٧٨٩','0123456789') else old_bay end;
  update imp_vehicles set
    impound_no=ino, plate=btrim(coalesce(p_data->>'plate','')),
    plate_key=case when pl<>'' then pl when vn<>'' then 'VIN:'||vn else plate_key end,
    vin=vn, vin_nonstandard=coalesce((p_data->>'vin_nonstandard')::boolean,false),
    make_model=coalesce(p_data->>'make_model',''), color=coalesce(p_data->>'color',''),
    model_year=nullif(regexp_replace(coalesce(p_data->>'model_year',''),'\D','','g'),'')::int,
    vehicle_class=coalesce(p_data->>'vehicle_class',''), officer_name=coalesce(p_data->>'officer_name',''),
    source_place=coalesce(p_data->>'source_place',source_place), notes=coalesce(p_data->>'notes',notes),
    case_no       =coalesce(btrim(p_data->>'case_no'), case_no),
    plates_count  =case when p_data ? 'plates_count' then pc else plates_count end,
    impound_reason=coalesce(btrim(p_data->>'impound_reason'), impound_reason),
    branch        =coalesce(btrim(p_data->>'branch'), branch),
    department    =coalesce(btrim(p_data->>'department'), department),
    center        =coalesce(btrim(p_data->>'center'), center),
    has_key       =case when p_data ? 'has_key' then public.imp_yes_no(p_data->>'has_key') else has_key end,
    has_recorder  =case when p_data ? 'has_recorder' then public.imp_yes_no(p_data->>'has_recorder') else has_recorder end,
    legacy        =case when bay = old_bay then legacy
                        when bay = '' then coalesce(legacy,'{}'::jsonb) - 'bay'
                        else coalesce(legacy,'{}'::jsonb) || jsonb_build_object('bay', bay) end,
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
  where a.value is distinct from b.value and a.key not in ('updated_at','updated_by','reviewed_at','reviewed_by','legacy');
  if bay <> old_bay then diff := coalesce(diff,'{}'::jsonb) || jsonb_build_object('المربع', jsonb_build_array(nullif(old_bay,''), nullif(bay,''))); end if;
  insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,case when v.status=1 then 'review' else 'edit' end,diff);
  perform public.imp_entry_remember(n);
  return jsonb_build_object('id',v.id,'status',n.status);
end $$;
