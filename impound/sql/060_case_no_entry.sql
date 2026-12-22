-- =====================================================================
-- رقم القضية: يدخله مدخل البيانات (اختياري) ويطابقه الاستقبال
-- يُنفَّذ في Supabase → SQL Editor بعد 059. آمن لإعادة التنفيذ.
--
-- 1. عمود case_no في imp_vehicles. مدخل البيانات يكتبه من الصور إن وُجد،
--    وإن تُرك فارغاً لا يمنع الحفظ. يُسجَّل في سجل التعديلات مثل بقية الحقول.
-- 2. الاستقبال: عند رفع نموذج «تسليم مركبة» يكتب رقم القضية كما هو في النموذج
--    دون أن يرى الرقم المسجل، فيطابقه النظام مع ما أدخله مدخل البيانات:
--      - إن أدخل مدخل البيانات رقم قضية: كتابته في النموذج إلزامية، وعدم المطابقة
--        يمنع التسعير مثل اللوحة (ويبقى للمدير «اعتماد رغم عدم المطابقة»).
--      - إن لم يُدخل: يبقى كما كان (اختياري، ويُقارن بسجل الإكسل للمعلومية فقط).
-- 3. الرقم المسجل لا يُرسل للاستقبال في ملف المركبة، بل case_required فقط.
-- 4. imp_case_no (خطاب المكافحة): رقم مدخل البيانات أولاً، ثم نموذج التسليم، ثم الإكسل.
-- =====================================================================

alter table public.imp_vehicles add column if not exists case_no text not null default '';
alter table public.imp_handover_forms add column if not exists case_checked boolean not null default false;  -- قورن برقم مدخل البيانات

-- ---------- حفظ البيانات (نفس 046) + رقم القضية ----------
create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb; pc int;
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
  perform public.imp_entry_remember(n);
  return jsonb_build_object('id',v.id,'status',n.status);
end $$;

-- ---------- ملف المركبة (نفس 044): الاستقبال لا يرى الرقم، بل يعرف أنه مطلوب ----------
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
  res := res || jsonb_build_object('case_required', coalesce(res->>'case_no','') <> '');
  if s.role = 'reception' then
    res := res - 'case_no';
    if jsonb_typeof(res->'legacy_notes') = 'object' then res := jsonb_set(res, '{legacy_notes}', (res->'legacy_notes') - 'رقم القضية'); end if;
  end if;
  return res || jsonb_build_object('driver2', (select jsonb_build_object('id',d.id,'name',d.name) from imp_vehicles v
                                               join imp_drivers d on d.id = v.driver2_id where v.id = p_id));
end $$;

-- ---------- صف النموذج: عدم مطابقة رقم القضية (المسجل من مدخل البيانات) يمنع التسعير ----------
create or replace function public.imp_handover_json(h public.imp_handover_forms) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(h) || jsonb_build_object(
    'ok', (h.result in ('match','reversed') and not (h.case_checked and h.case_result <> 'match')) or h.override_at is not null,
    'uploaded_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.uploaded_by), h.uploaded_by),
    'override_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.override_by), h.override_by),
    'used', exists (select 1 from imp_releases r where r.handover_id=h.id and r.state <> 'cancelled'))
$$;
revoke all on function public.imp_handover_json(public.imp_handover_forms) from public, anon, authenticated;

-- ---------- الاستقبال: حفظ النموذج (نفس 017) + مطابقة رقم القضية مع مدخل البيانات ----------
-- imp_handover_save (023) يتحقق من موظف الاستقبال ثم يستدعي هذه.
create or replace function public.imp_handover_save_base(p_token text, p_vehicle bigint, p_path text,
    p_letters text, p_digits text, p_case_no text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; h public.imp_handover_forms;
        res text; cres text := 'unknown'; vcase text; fcase text; chk boolean;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception');
  select * into v from imp_vehicles where id=p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 or v.site = 'archive' then raise exception 'هذه المركبة ليست داخل الحجز'; end if;
  if coalesce(p_path,'') not like 'v/%'
     or not exists (select 1 from storage.objects o where o.bucket_id='impound' and o.name=p_path) then
    raise exception 'صوّر نموذج التسليم أولاً';
  end if;
  if public.imp_plate_letters(p_letters) = '' or public.imp_plate_digits(p_digits) = '' then
    raise exception 'اكتب حروف اللوحة وأرقامها كما هي في النموذج';
  end if;
  chk := public.imp_plate_digits(v.case_no) <> '';
  fcase := public.imp_plate_digits(p_case_no);
  if chk and fcase = '' then raise exception 'اكتب رقم القضية كما هو في النموذج'; end if;
  select * into h from imp_handover_forms where path=p_path;
  if found then
    if h.vehicle_id <> v.id then raise exception 'هذه الصورة مرفوعة على مركبة أخرى'; end if;
    return public.imp_handover_json(h);                       -- إرسال مكرر
  end if;

  res := public.imp_plate_compare(v.plate, p_letters, p_digits);
  vcase := case when chk then public.imp_plate_digits(v.case_no) else public.imp_plate_digits(v.legacy->>'case_no') end;
  if vcase <> '' and fcase <> '' then cres := case when vcase = fcase then 'match' else 'mismatch' end; end if;

  insert into imp_handover_forms(vehicle_id,path,extracted,plate_letters,plate_digits,vehicle_plate,case_no,result,case_result,case_checked,uploaded_by)
  values (v.id, p_path, jsonb_build_object('letters',p_letters,'digits',p_digits,'case_no',p_case_no),
          public.imp_plate_letters(p_letters), public.imp_plate_digits(p_digits),
          v.plate, btrim(coalesce(p_case_no,'')), res, cres, chk, s.username)
  returning * into h;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'handover_upload', jsonb_build_object('form',h.id,'result',res,
          'plate',btrim(h.plate_letters||' '||h.plate_digits),'case_no',h.case_no,'case_result',cres));
  return public.imp_handover_json(h);
end $$;
revoke all on function public.imp_handover_save_base(text,bigint,text,text,text,text) from public, anon, authenticated;

-- ---------- رقم القضية لخطاب المكافحة: مدخل البيانات أولاً ----------
create or replace function public.imp_case_no(v public.imp_vehicles) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    nullif(btrim(v.case_no),''),
    (select nullif(btrim(h.case_no),'') from imp_handover_forms h where h.vehicle_id = v.id and btrim(h.case_no) <> ''
      order by h.id desc limit 1),
    nullif(btrim(v.legacy->>'case_no'),''), '');
$$;
revoke all on function public.imp_case_no(public.imp_vehicles) from public, anon, authenticated;

-- تحقق سريع
select count(*) filter (where case_no <> '') as with_case_no, count(*) as total from public.imp_vehicles;
