-- =====================================================================
-- حسابات سائقي المؤسسة (كشف الإنتاجية): المشاوير، فواتير المصروف، الدفعات
-- يُنفَّذ بعد 001 في Supabase → SQL Editor. آمن لإعادة التنفيذ.
-- إذا أعدت تنفيذ 001 فنفّذ هذا الملف بعده (يعيد تعريف imp_me و imp_session).
--
-- الحساب مثل كشف الإكسل تماماً:
--   دائن (له)  = أجرة المشوار، فاتورة دفعها السائق من جيبه (ديزل، بنشر…)
--   مدين (عليه) = دفعة صُرفت له (نقداً أو تحويل)، خصم أو مخالفة
--   الرصيد = مجموع الدائن − مجموع المدين. موجب = للسائق، سالب = على السائق.
-- ما يسجّله السائق يبقى «بانتظار المراجعة» ولا يدخل الرصيد حتى يعتمده المحاسب.
-- =====================================================================

-- ---------- دور «سائق» وربط حساب الدخول بسجل السائق ----------
do $$
declare cname text; def text;
begin
  select c.conname, pg_get_constraintdef(c.oid) into cname, def
  from pg_constraint c
  where c.conrelid = 'public.imp_staff'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%role%'
  limit 1;
  -- نضيف driver إلى القائمة الحالية كما هي (لا نحذف أدواراً أضافتها ملفات أخرى)
  if cname is not null and def not like '%''driver''%' then
    execute format('alter table public.imp_staff drop constraint %I', cname);
    execute 'alter table public.imp_staff add constraint ' || quote_ident(cname) || ' '
         || regexp_replace(def, 'ARRAY\[', 'ARRAY[''driver''::text, ');
  end if;
end $$;

alter table public.imp_staff add column if not exists driver_id bigint references public.imp_drivers(id);
create unique index if not exists imp_staff_driver on public.imp_staff(driver_id) where driver_id is not null;

-- ---------- قيود الحساب ----------
create table if not exists public.imp_da_entries (
  id           bigserial primary key,
  client_ref   uuid unique,                    -- يمنع التكرار عند ضعف الشبكة
  driver_id    bigint not null references public.imp_drivers(id),
  entry_date   date not null default (now() at time zone 'Asia/Riyadh')::date,
  kind         text not null check (kind in ('opening','trip','expense','payment','deduction','adjust','other')),
  description  text not null default '',
  debit        numeric(12,2) not null default 0 check (debit  >= 0),   -- مدين: عليه
  credit       numeric(12,2) not null default 0 check (credit >= 0),   -- دائن: له
  status       text not null default 'approved' check (status in ('pending','approved','rejected')),
  -- المشوار
  plate        text not null default '',
  vehicle_id   bigint references public.imp_vehicles(id),
  from_place   text not null default '',
  to_place     text not null default '',
  -- الفاتورة
  entry_mode   text not null default '' check (entry_mode in ('','scan','manual')),
  invoice_no   text not null default '',
  vendor       text not null default '',
  vat_no       text not null default '',
  invoice_at   timestamptz,
  vat_amount   numeric(12,2),
  qr_raw       text not null default '',
  photos       text[] not null default '{}',   -- مسارات الصور في مخزن impound
  notes        text not null default '',
  requested    numeric(12,2),                  -- المبلغ الذي طلبه السائق قبل تعديل المحاسب
  needs_review boolean not null default false, -- قيود الاستيراد التي تحتاج تدقيقاً
  source       text not null default 'app' check (source in ('app','import')),
  import_ref   text unique,                    -- الورقة:الصف في ملف الإكسل
  created_by   text,
  created_at   timestamptz not null default now(),
  reviewed_by  text,
  reviewed_at  timestamptz,
  review_note  text not null default ''
);
create index if not exists imp_da_driver_date on public.imp_da_entries(driver_id, entry_date, id);
create index if not exists imp_da_pending on public.imp_da_entries(status) where status='pending';
-- الفاتورة لا تُسجّل مرتين (نفس رمز QR، أو نفس الرقم الضريبي ورقم الفاتورة)
create unique index if not exists imp_da_qr_once on public.imp_da_entries(md5(qr_raw))
  where qr_raw <> '' and status <> 'rejected';
create unique index if not exists imp_da_invoice_once on public.imp_da_entries(vat_no, invoice_no)
  where vat_no <> '' and invoice_no <> '' and status <> 'rejected';

alter table public.imp_da_entries enable row level security;

-- =====================================================================
-- الجلسة: السائق يدخل بحساب البوابة، لكنه لا يصل إلا إلى حسابه
-- =====================================================================

-- نفس imp_me في 001، ويُستخدم لكل دوال الحساب (يسمح للسائق)
create or replace function public.imp_me_any(p_token text) returns public.imp_staff
language plpgsql security definer set search_path = public as $$
declare v jsonb; s public.imp_staff; tok uuid;
begin
  begin tok := p_token::uuid; exception when others then raise exception 'SESSION_EXPIRED'; end;
  v := to_jsonb(public.app_verify(tok));
  if v is null or coalesce((v->>'ok')::boolean,false) is not true then
    raise exception 'SESSION_EXPIRED';
  end if;
  select * into s from public.imp_staff where username = lower(v->>'username') and active;
  if not found then raise exception 'NO_ACCESS'; end if;
  if s.display_name = '' then s.display_name := coalesce(v->>'name', s.username); end if;
  return s;
end $$;

-- كل دوال الإيواء الأخرى تمر بـ imp_me، فالسائق لا يرى المركبات ولا غيرها
create or replace function public.imp_me(p_token text) returns public.imp_staff
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.role = 'driver' then raise exception 'NOT_ALLOWED'; end if;
  return s;
end $$;

revoke all on function public.imp_me_any(text) from public, anon, authenticated;
revoke all on function public.imp_me(text) from public, anon, authenticated;

create or replace function public.imp_session(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return jsonb_build_object('username',s.username,'name',s.display_name,'role',s.role,'driver_id',s.driver_id,
    'sites', case when s.role='manager' then (select coalesce(jsonb_agg(code order by sort),'[]') from imp_sites where active)
                  when s.role='driver' then '[]'::jsonb
                  else to_jsonb(s.sites) end,
    'all_sites', (select jsonb_agg(jsonb_build_object('code',code,'name',name,'active',active) order by sort) from imp_sites));
end $$;

-- السائق = حسابه فقط. المحاسب والمدير = أي سائق
create or replace function public.imp_da_driver_for(s public.imp_staff, p_driver bigint) returns bigint
language plpgsql stable as $$
begin
  if s.role = 'driver' then
    if s.driver_id is null then raise exception 'حسابك غير مربوط بسجل سائق. اطلب من المدير ربطه'; end if;
    return s.driver_id;
  end if;
  if not (s.role in ('manager','accountant')) then raise exception 'NOT_ALLOWED'; end if;
  if p_driver is null then raise exception 'اختر السائق'; end if;
  return p_driver;
end $$;

-- =====================================================================
-- الدوال العامة
-- =====================================================================

-- ---------- ملخص كل السائقين (المحاسب والمدير) ----------
create or replace function public.imp_da_summary(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(r order by r.name),'[]') from (
    select d.id, d.name, d.phone,
      (select username from imp_staff st where st.driver_id=d.id) as username,
      coalesce(sum(e.credit - e.debit) filter (where e.status='approved'),0) as balance,
      count(*) filter (where e.status='pending') as pending,
      coalesce(sum(e.credit - e.debit) filter (where e.status='pending'),0) as pending_amount,
      count(*) filter (where e.needs_review and e.status<>'rejected') as needs_review,
      max(e.entry_date) as last_date
    from imp_drivers d left join imp_da_entries e on e.driver_id=d.id
    where d.kind='internal' and d.active
    group by d.id) r);
end $$;

-- ---------- كشف حساب سائق لشهر (p_month = 'YYYY-MM'، أو '' لكل الحركات) ----------
create or replace function public.imp_da_statement(p_token text, p_driver bigint default null, p_month text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; m0 date; m1 date;
begin
  s := public.imp_me_any(p_token);
  did := public.imp_da_driver_for(s, p_driver);
  if coalesce(p_month,'') ~ '^\d{4}-\d{2}$' then
    m0 := (p_month || '-01')::date; m1 := (m0 + interval '1 month')::date;
  end if;
  return jsonb_build_object(
    'driver',(select jsonb_build_object('id',id,'name',name,'phone',phone) from imp_drivers where id=did),
    'balance',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved'),
    'pending_amount',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='pending'),
    'month',coalesce(to_char(m0,'YYYY-MM'),''),
    'opening',case when m0 is null then 0 else
       (select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved' and entry_date < m0) end,
    'months',(select coalesce(jsonb_agg(x order by x desc),'[]') from
       (select distinct to_char(entry_date,'YYYY-MM') x from imp_da_entries where driver_id=did) q),
    'entries',(select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'driver_id' - 'client_ref' order by e.entry_date, e.id),'[]')
       from imp_da_entries e where e.driver_id=did
         and (m0 is null or (e.entry_date >= m0 and e.entry_date < m1))));
end $$;

-- ---------- تسجيل قيد: مشوار أو فاتورة (السائق)، أو أي قيد (المحاسب) ----------
-- p_data: client_ref, driver_id, kind, entry_date, description, amount, plate, from_place, to_place,
--         entry_mode, invoice_no, vendor, vat_no, invoice_at, vat_amount, qr_raw, photos[], notes
create or replace function public.imp_da_submit(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; e public.imp_da_entries; k text := coalesce(p_data->>'kind','');
        amt numeric := nullif(regexp_replace(coalesce(p_data->>'amount',''),'[^0-9.\-]','','g'),'')::numeric;
        is_driver boolean; pk text; vid bigint; qr text := btrim(coalesce(p_data->>'qr_raw',''));
        inv text := btrim(coalesce(p_data->>'invoice_no','')); vat text := regexp_replace(coalesce(p_data->>'vat_no',''),'\D','','g');
        dup bigint; ph text[];
begin
  s := public.imp_me_any(p_token);
  is_driver := s.role = 'driver';
  did := public.imp_da_driver_for(s, nullif(p_data->>'driver_id','')::bigint);

  if (p_data->>'client_ref') is not null then
    select * into e from imp_da_entries where client_ref = (p_data->>'client_ref')::uuid;
    if found then return jsonb_build_object('id',e.id,'duplicate',true); end if;
  end if;

  if is_driver and k not in ('trip','expense') then raise exception 'NOT_ALLOWED'; end if;
  if k not in ('opening','trip','expense','payment','deduction','adjust','other') then raise exception 'نوع القيد غير معروف'; end if;
  if amt is null or amt = 0 then raise exception 'اكتب المبلغ'; end if;
  if amt < 0 and k not in ('opening','adjust') then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
  if k = 'trip' and btrim(coalesce(p_data->>'plate','')) = '' and btrim(coalesce(p_data->>'description','')) = '' then
    raise exception 'اكتب رقم لوحة المركبة المنقولة أو وصف المشوار';
  end if;
  if k = 'expense' and btrim(coalesce(p_data->>'description','')) = '' and btrim(coalesce(p_data->>'vendor','')) = '' then
    raise exception 'اكتب بيان المصروف (مثلاً: ديزل)';
  end if;
  ph := array(select x from jsonb_array_elements_text(coalesce(p_data->'photos','[]')) x where x like 'v/%');
  if is_driver and k = 'expense' and coalesce(array_length(ph,1),0) = 0 then
    raise exception 'أرفق صورة الفاتورة';
  end if;

  -- الفاتورة مسجلة من قبل؟
  select id into dup from imp_da_entries
   where status <> 'rejected' and ((qr <> '' and md5(qr_raw) = md5(qr)) or (vat <> '' and inv <> '' and vat_no = vat and invoice_no = inv))
   limit 1;
  if dup is not null then raise exception 'هذه الفاتورة مسجلة من قبل (قيد رقم %)', dup; end if;

  pk := public.imp_norm_plate(p_data->>'plate');
  if pk <> '' then
    select id into vid from imp_vehicles where plate_key = pk order by id desc limit 1;
  end if;

  insert into imp_da_entries(client_ref, driver_id, entry_date, kind, description, debit, credit, status,
      plate, vehicle_id, from_place, to_place, entry_mode, invoice_no, vendor, vat_no, invoice_at, vat_amount, qr_raw,
      photos, notes, requested, created_by, reviewed_by, reviewed_at)
  values (nullif(p_data->>'client_ref','')::uuid, did,
      coalesce(nullif(p_data->>'entry_date','')::date, (now() at time zone 'Asia/Riyadh')::date), k,
      btrim(coalesce(p_data->>'description','')),
      case when k in ('payment','deduction') then amt when amt < 0 then -amt else 0 end,
      case when k in ('payment','deduction') then 0 when amt > 0 then amt else 0 end,
      case when is_driver then 'pending' else 'approved' end,
      btrim(coalesce(p_data->>'plate','')), vid, btrim(coalesce(p_data->>'from_place','')), btrim(coalesce(p_data->>'to_place','')),
      case when k='expense' then coalesce(nullif(p_data->>'entry_mode',''),'manual') else '' end,
      inv, btrim(coalesce(p_data->>'vendor','')), vat, nullif(p_data->>'invoice_at','')::timestamptz,
      nullif(regexp_replace(coalesce(p_data->>'vat_amount',''),'[^0-9.]','','g'),'')::numeric, qr,
      ph, btrim(coalesce(p_data->>'notes','')), case when is_driver then amt end, s.username,
      case when is_driver then null else s.username end, case when is_driver then null else now() end)
  returning * into e;
  insert into imp_audit(username,action,changes) values (s.username,'da_submit',jsonb_build_object('entry',e.id,'driver',did,'kind',k,'amount',amt));
  return jsonb_build_object('id',e.id,'status',e.status);
end $$;

-- ---------- مراجعة المحاسب: اعتماد (بمبلغ نهائي) أو رفض/إلغاء بسبب ----------
create or replace function public.imp_da_review(p_token text, p_id bigint, p_action text, p_amount numeric default null, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  select * into e from imp_da_entries where id=p_id for update;
  if not found then raise exception 'القيد غير موجود'; end if;
  if p_action = 'approve' then
    if e.status <> 'pending' then raise exception 'القيد ليس بانتظار المراجعة'; end if;
    if p_amount is not null and p_amount <= 0 then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
    update imp_da_entries set status='approved',
      credit = case when credit > 0 and p_amount is not null then p_amount else credit end,
      debit  = case when debit  > 0 and p_amount is not null then p_amount else debit end,
      reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(p_note,'')
    where id=e.id;
  elsif p_action = 'reject' then
    if e.status = 'rejected' then raise exception 'القيد ملغى من قبل'; end if;
    if btrim(coalesce(p_note,'')) = '' then raise exception 'اكتب سبب الرفض أو الإلغاء'; end if;
    update imp_da_entries set status='rejected', reviewed_by=s.username, reviewed_at=now(), review_note=btrim(p_note) where id=e.id;
  elsif p_action = 'checked' then
    update imp_da_entries set needs_review=false, reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(nullif(btrim(p_note),''),review_note) where id=e.id;
  else
    raise exception 'إجراء غير معروف';
  end if;
  insert into imp_audit(username,action,changes) values (s.username,'da_'||p_action,
    jsonb_build_object('entry',e.id,'driver',e.driver_id,'amount',p_amount,'note',p_note,'before',jsonb_build_object('debit',e.debit,'credit',e.credit,'status',e.status)));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- كل ما ينتظر المراجعة (المحاسب) ----------
create or replace function public.imp_da_pending(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'client_ref' || jsonb_build_object('driver_name',d.name) order by e.created_at),'[]')
          from imp_da_entries e join imp_drivers d on d.id=e.driver_id
          where e.status='pending' or (e.needs_review and e.status<>'rejected'));
end $$;

-- ---------- ربط حساب دخول بسجل سائق (المدير) ----------
create or replace function public.imp_staff_link_driver(p_token text, p_username text, p_driver bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; u text := lower(btrim(coalesce(p_username,'')));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  if p_driver is not null and not exists (select 1 from imp_drivers where id=p_driver and kind='internal') then
    raise exception 'اختر سائقاً من سائقي المؤسسة';
  end if;
  update imp_staff set driver_id = null where driver_id = p_driver and username <> u;
  update imp_staff set driver_id = p_driver where username = u;
  if not found then raise exception 'احفظ الموظف أولاً'; end if;
  insert into imp_audit(username,action,changes) values (s.username,'staff_link_driver',jsonb_build_object('user',u,'driver',p_driver));
  return jsonb_build_object('ok',true);
end $$;
