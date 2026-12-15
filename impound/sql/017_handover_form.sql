-- =====================================================================
-- نموذج «تسليم مركبة» قبل أمر الخروج (قبل التسعير)
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 008 و010. آمن لإعادة التنفيذ.
--
-- 1. الاستقبال يصوّر نموذج تسليم المركبة الصادر من الجهة (مكافحة المخدرات، المرور…)
--    ويرفعه من بطاقة «أمر الخروج» في ملف المركبة.
-- 2. دالة الخادم impound-files تقرأ النموذج آلياً (حروف اللوحة وأرقامها، رقم القضية،
--    النوع، اللون، المالك…) ثم تحفظه هنا عبر imp_handover_save، فيقارن الخادم
--    لوحة النموذج بلوحة المركبة. الواجهة لا تستطيع كتابة نتيجة القراءة بنفسها.
-- 3. لا يُرسل المبلغ للصندوق (imp_release_request) إلا بنموذج مطابق،
--    أو بنموذج غير مطابق وافق عليه المدير بسبب مكتوب.
--
-- ترتيب حروف اللوحة يُكتب أحياناً معكوساً (ر م ط / ط م ر)، فيُقبل الترتيبان
-- إذا تطابقت الأرقام، ويظهر ذلك في النتيجة. الأرقام الهندية تُحوَّل، والأصفار
-- في أول الرقم تُهمل، وحروف اللوحة الإنجليزية تُحوَّل إلى مقابلها العربي.
-- =====================================================================

create table if not exists public.imp_handover_forms (
  id              bigserial primary key,
  vehicle_id      bigint not null references public.imp_vehicles(id),
  path            text not null unique,            -- صورة النموذج في مخزن impound الخاص
  extracted       jsonb not null default '{}',     -- ما قرأه النظام من النموذج كما هو
  plate_letters   text not null default '',        -- حروف لوحة النموذج بعد التوحيد
  plate_digits    text not null default '',
  vehicle_plate   text not null default '',        -- لوحة المركبة وقت المقارنة
  case_no         text not null default '',
  result          text not null check (result in ('match','reversed','mismatch','unreadable','no_vehicle_plate','not_form')),
  case_result     text not null default 'unknown' check (case_result in ('match','mismatch','unknown')),
  uploaded_by     text not null,
  uploaded_at     timestamptz not null default now(),
  override_by     text,
  override_at     timestamptz,
  override_reason text not null default ''
);
create index if not exists imp_handover_vehicle on public.imp_handover_forms(vehicle_id);
alter table public.imp_handover_forms enable row level security;

alter table public.imp_releases add column if not exists handover_id bigint references public.imp_handover_forms(id);

-- ---------- توحيد اللوحة: حروف وأرقام ----------
-- حروف اللوحة الإنجليزية ومقابلها: A ا، B ب، J ح، D د، R ر، S س، X ص، T ط، E ع،
-- G ق، K ك، L ل، Z م، N ن، H ه، U و، V ى
create or replace function public.imp_plate_digits(p text) returns text
language sql immutable as $$
  select coalesce(nullif(ltrim(regexp_replace(
           translate(coalesce(p,''), '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
           '\D', '', 'g'), '0'), ''), '')
$$;

create or replace function public.imp_plate_letters(p text) returns text
language sql immutable as $$
  select regexp_replace(
           translate(
             replace(upper(coalesce(p,'')), 'هـ', 'ه'),
             'أإآيئةABJDRSXTEGKLZNHUV', 'اااىىهابحدرسصطعقكلمنهوى'),
           '[^ابحدرسصطعقكلمنهوى]', '', 'g')
$$;

-- النتيجة: match مطابقة، reversed مطابقة بترتيب حروف معكوس، mismatch غير مطابقة،
-- unreadable لم تُقرأ لوحة النموذج، no_vehicle_plate المركبة بلا لوحة مسجلة
create or replace function public.imp_plate_compare(p_vehicle_plate text, p_letters text, p_digits text) returns text
language plpgsql immutable as $$
declare vl text := public.imp_plate_letters(p_vehicle_plate); vd text := public.imp_plate_digits(p_vehicle_plate);
        fl text := public.imp_plate_letters(p_letters);       fd text := public.imp_plate_digits(p_digits);
begin
  if fl = '' or fd = '' then return 'unreadable'; end if;
  if vl = '' or vd = '' then return 'no_vehicle_plate'; end if;
  if fd <> vd then return 'mismatch'; end if;
  if fl = vl then return 'match'; end if;
  if fl = reverse(vl) then return 'reversed'; end if;
  return 'mismatch';
end $$;

-- ---------- صف النموذج كما تعرضه الواجهة ----------
create or replace function public.imp_handover_json(h public.imp_handover_forms) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(h) || jsonb_build_object(
    'ok', h.result in ('match','reversed') or h.override_at is not null,
    'uploaded_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.uploaded_by), h.uploaded_by),
    'override_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.override_by), h.override_by),
    'used', exists (select 1 from imp_releases r where r.handover_id=h.id and r.state <> 'cancelled'))
$$;
revoke all on function public.imp_handover_json(public.imp_handover_forms) from public, anon, authenticated;

-- ---------- الحفظ: تستدعيه دالة الخادم impound-files فقط (مفتاح الخدمة) ----------
create or replace function public.imp_handover_save(p_token text, p_vehicle bigint, p_path text, p_extracted jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; h public.imp_handover_forms;
        e jsonb := coalesce(p_extracted, '{}'); res text; cres text := 'unknown';
        vcase text; fcase text;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception');
  select * into v from imp_vehicles where id=p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 or v.site = 'archive' then raise exception 'هذه المركبة ليست داخل الحجز'; end if;
  if coalesce(p_path,'') not like 'v/%' then raise exception 'مسار الصورة غير صالح'; end if;
  select * into h from imp_handover_forms where path=p_path;
  if found then
    if h.vehicle_id <> v.id then raise exception 'هذه الصورة مرفوعة على مركبة أخرى'; end if;
    return public.imp_handover_json(h);                       -- إرسال مكرر
  end if;

  if coalesce((e->>'is_handover_form')::boolean, true) is false then
    res := 'not_form';
  else
    res := public.imp_plate_compare(v.plate, e->>'plate_letters', e->>'plate_digits');
  end if;

  vcase := public.imp_plate_digits(v.legacy->>'case_no');
  fcase := public.imp_plate_digits(e->>'case_no');
  if vcase <> '' and fcase <> '' then cres := case when vcase = fcase then 'match' else 'mismatch' end; end if;

  insert into imp_handover_forms(vehicle_id,path,extracted,plate_letters,plate_digits,vehicle_plate,case_no,result,case_result,uploaded_by)
  values (v.id, p_path, e, public.imp_plate_letters(e->>'plate_letters'), public.imp_plate_digits(e->>'plate_digits'),
          v.plate, btrim(coalesce(e->>'case_no','')), res, cres, s.username)
  returning * into h;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id, s.username, 'handover_upload', jsonb_build_object('form',h.id,'result',res,
          'plate',btrim(h.plate_letters||' '||h.plate_digits),'case_no',h.case_no));
  return public.imp_handover_json(h);
end $$;
revoke all on function public.imp_handover_save(text,bigint,text,jsonb) from public, anon, authenticated;
grant execute on function public.imp_handover_save(text,bigint,text,jsonb) to service_role;

-- ---------- النماذج المرفوعة لمركبة ----------
create or replace function public.imp_handover_list(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception','accountant','data_entry');
  return (select coalesce(jsonb_agg(public.imp_handover_json(h) order by h.id desc),'[]')
          from imp_handover_forms h where h.vehicle_id=p_vehicle);
end $$;

-- ---------- المدير: اعتماد نموذج غير مطابق بسبب مكتوب ----------
create or replace function public.imp_handover_override(p_token text, p_form bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; h public.imp_handover_forms;
begin
  s := public.imp_me(p_token);
  if s.role <> 'manager' then raise exception 'NOT_ALLOWED'; end if;
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الاعتماد'; end if;
  select * into h from imp_handover_forms where id=p_form for update;
  if not found then raise exception 'النموذج غير موجود'; end if;
  if h.result in ('match','reversed') then return public.imp_handover_json(h); end if;
  update imp_handover_forms set override_by=s.username, override_at=now(), override_reason=btrim(p_reason)
  where id=h.id returning * into h;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (h.vehicle_id, s.username, 'handover_override', jsonb_build_object('form',h.id,'result',h.result,'reason',h.override_reason));
  return public.imp_handover_json(h);
end $$;

-- ---------- الاستقبال: إرسال المبلغ للصندوق (يتطلب نموذج تسليم مقبولاً) ----------
create or replace function public.imp_release_request(p_token text, p_vehicle bigint, p_amount numeric,
    p_customer_name text default '', p_customer_phone text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; r public.imp_releases; hid bigint;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception');
  select * into v from imp_vehicles where id=p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status not in (1,2) then
    raise exception 'لا يمكن طلب أمر خروج لمركبة حالتها: %',
      case v.status when 3 then 'في النقل' when 4 then 'طلب أمر خروج قائم' when 5 then 'مدفوعة' when 7 then 'خرجت' else v.status::text end;
  end if;
  if coalesce(p_amount,0) <= 0 then raise exception 'اكتب المبلغ المتفق عليه'; end if;
  if exists (select 1 from imp_releases where vehicle_id=v.id and state in ('awaiting_payment','paid','exit_issued')) then
    raise exception 'يوجد طلب أمر خروج مفتوح لهذه المركبة';
  end if;
  -- آخر نموذج تسليم مقبول لم يُستخدم في طلب قائم
  select h.id into hid from imp_handover_forms h
  where h.vehicle_id=v.id and (h.result in ('match','reversed') or h.override_at is not null)
    and not exists (select 1 from imp_releases x where x.handover_id=h.id and x.state <> 'cancelled')
  order by h.id desc limit 1;
  if hid is null then raise exception 'ارفع نموذج تسليم المركبة المطابق للوحة قبل التسعير'; end if;

  insert into imp_releases(vehicle_id,prev_status,amount,customer_name,customer_phone,note,requested_by,handover_id)
  values (v.id, v.status, round(p_amount,2), btrim(coalesce(p_customer_name,'')),
          regexp_replace(coalesce(p_customer_phone,''),'\D','','g'), btrim(coalesce(p_note,'')), s.username, hid)
  returning * into r;
  update imp_vehicles set status=4, updated_by=s.username, updated_at=now() where id=v.id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id,s.username,'release_request',jsonb_build_object('release',r.id,'amount',r.amount,'customer',r.customer_name,'handover',hid));
  return public.imp_release_json(r);
end $$;

-- فحص سريع بعد التنفيذ (يجب أن تظهر: match, reversed, mismatch, unreadable)
select public.imp_plate_compare('ر م ط 2332', 'ر م ط', '٢٣٣٢') as same,
       public.imp_plate_compare('ر م ط 2332', 'ط م ر', '2332') as reversed,
       public.imp_plate_compare('ر م ط 2332', 'ر م ط', '2333') as other,
       public.imp_plate_compare('ر م ط 2332', '', '')          as unread;
