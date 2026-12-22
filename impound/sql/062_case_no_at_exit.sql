-- =====================================================================
-- رقم القضية عند أمر الخروج (يحل محل المطابقة المخفية في 060)
-- يُنفَّذ في Supabase → SQL Editor بعد 061. آمن لإعادة التنفيذ.
--
-- - مدخل البيانات يكتب رقم القضية (اختياري) تحت اسم الضابط الموقّع (الواجهة).
-- - الاستقبال عند أمر الخروج:
--     إن سُجّل رقم القضية: يظهر له في خطوة التسعير.
--     إن لم يُسجّل: يُطلب منه كتابته قبل إرسال المبلغ للصندوق، ويُحفظ في ملف المركبة.
-- - imp_vehicle (نفس 061) لكن الاستقبال يرى رقم القضية الآن.
-- - imp_case_set (جديدة): الاستقبال يسجل رقم القضية إن كان فارغاً فقط.
-- - إيقاف منع التسعير بسبب عدم مطابقة رقم القضية في نموذج التسليم (من 060).
-- =====================================================================

-- ---------- ملف المركبة (نفس 061) بلا إخفاء رقم القضية ----------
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

-- ---------- الاستقبال: تسجيل رقم القضية عند أمر الخروج إن لم يُسجّل ----------
create or replace function public.imp_case_set(p_token text, p_vehicle bigint, p_case_no text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; c text := btrim(coalesce(p_case_no,''));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception','accountant');
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  select * into v from imp_vehicles where id=p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 or v.site = 'archive' then raise exception 'هذه المركبة ليست داخل الحجز'; end if;
  if c = '' then raise exception 'اكتب رقم القضية'; end if;
  if btrim(v.case_no) <> '' then
    if btrim(v.case_no) = c then return jsonb_build_object('case_no', v.case_no); end if;   -- إرسال مكرر
    raise exception 'رقم القضية مسجل من قبل: %', v.case_no;
  end if;
  update imp_vehicles set case_no=c, updated_by=s.username, updated_at=now() where id=v.id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'edit', jsonb_build_object('case_no', jsonb_build_array('', c)));
  return jsonb_build_object('case_no', c);
end $$;
revoke all on function public.imp_case_set(text,bigint,text) from public;
grant execute on function public.imp_case_set(text,bigint,text) to anon, authenticated;

-- ---------- نموذج التسليم: لا يُمنع التسعير بسبب رقم القضية ----------
update public.imp_handover_forms set case_checked = false where case_checked;

create or replace function public.imp_handover_save_base(p_token text, p_vehicle bigint, p_path text,
    p_letters text, p_digits text, p_case_no text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; h public.imp_handover_forms;
        res text; cres text := 'unknown'; vcase text; fcase text;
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
  select * into h from imp_handover_forms where path=p_path;
  if found then
    if h.vehicle_id <> v.id then raise exception 'هذه الصورة مرفوعة على مركبة أخرى'; end if;
    return public.imp_handover_json(h);                       -- إرسال مكرر
  end if;

  res := public.imp_plate_compare(v.plate, p_letters, p_digits);
  vcase := public.imp_plate_digits(coalesce(nullif(btrim(v.case_no),''), v.legacy->>'case_no'));
  fcase := public.imp_plate_digits(p_case_no);
  if vcase <> '' and fcase <> '' then cres := case when vcase = fcase then 'match' else 'mismatch' end; end if;

  insert into imp_handover_forms(vehicle_id,path,extracted,plate_letters,plate_digits,vehicle_plate,case_no,result,case_result,case_checked,uploaded_by)
  values (v.id, p_path, jsonb_build_object('letters',p_letters,'digits',p_digits,'case_no',p_case_no),
          public.imp_plate_letters(p_letters), public.imp_plate_digits(p_digits),
          v.plate, btrim(coalesce(p_case_no,'')), res, cres, false, s.username)
  returning * into h;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'handover_upload', jsonb_build_object('form',h.id,'result',res,
          'plate',btrim(h.plate_letters||' '||h.plate_digits),'case_no',h.case_no));
  return public.imp_handover_json(h);
end $$;
revoke all on function public.imp_handover_save_base(text,bigint,text,text,text,text) from public, anon, authenticated;

-- تحقق سريع
select count(*) filter (where case_no <> '') as with_case_no, count(*) as total from public.imp_vehicles;
