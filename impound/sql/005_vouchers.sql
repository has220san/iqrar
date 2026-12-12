-- =====================================================================
-- نظام إيواء المركبات — أوامر الصرف وسندات القبض
-- يُنفَّذ بعد 001_impound_phase1.sql في Supabase → SQL Editor. آمن لإعادة التنفيذ.
--
-- أمر الصرف (payment): يصدره المحاسب أو المدير بمبلغ وجهة مستفيدة وبيان،
--   حالته «صادر» حتى يُنفَّذ الصرف فيصبح «مصروف»، أو يُلغى بسبب مكتوب.
-- سند القبض (receipt): يصدره المحاسب أو المدير أو الاستقبال أو موظف ذهبان
--   عند استلام مبلغ، حالته «مقبوض» أو «ملغى» بسبب مكتوب.
-- لكل نوع ترقيم مستقل متسلسل، ولكل سند خانة ملاحظات تبقى قابلة للتعديل.
-- يمكن ربط السند بملف مركبة وبسائق. لا يُحذف أي سند، وكل تعديل يُسجَّل في imp_audit.
-- =====================================================================

create sequence if not exists public.imp_voucher_payment_seq;
create sequence if not exists public.imp_voucher_receipt_seq;

create table if not exists public.imp_vouchers (
  id            bigserial primary key,
  client_ref    uuid unique,                       -- يمنع التكرار إذا ضُغط الحفظ مرتين
  kind          text not null check (kind in ('payment','receipt')),
  serial        bigint not null,
  voucher_date  date not null default current_date,
  amount        numeric(12,2) not null check (amount > 0),
  party_name    text not null,                     -- المستفيد (صرف) أو المستلم منه (قبض)
  party_phone   text not null default '',
  method        text not null default 'cash' check (method in ('cash','transfer','card','cheque')),
  reference     text not null default '',          -- رقم الحوالة أو الشيك أو العملية
  category      text not null default '',          -- التصنيف: أجرة نقل، رسوم إيواء، تشغيل…
  purpose       text not null,                     -- البيان
  vehicle_id    bigint references public.imp_vehicles(id),
  driver_id     bigint references public.imp_drivers(id),
  notes         text not null default '',
  status        text not null check (status in ('issued','paid','received','cancelled')),
  created_by    text,
  created_at    timestamptz not null default now(),
  paid_by       text,
  paid_at       timestamptz,
  cancelled_by  text,
  cancelled_at  timestamptz,
  cancel_reason text not null default '',
  unique (kind, serial)
);
create index if not exists imp_vouchers_date on public.imp_vouchers(voucher_date desc, id desc);
create index if not exists imp_vouchers_vehicle on public.imp_vouchers(vehicle_id) where vehicle_id is not null;
create index if not exists imp_vouchers_driver on public.imp_vouchers(driver_id) where driver_id is not null;
alter table public.imp_vouchers enable row level security;

alter table public.imp_audit add column if not exists voucher_id bigint;
create index if not exists imp_audit_voucher on public.imp_audit(voucher_id) where voucher_id is not null;

-- من يصدر كل نوع
create or replace function public.imp_voucher_can_issue(s public.imp_staff, p_kind text) returns boolean
language sql immutable as $$
  select s.role in ('manager','accountant') or (p_kind = 'receipt' and s.role in ('reception','dhahban'))
$$;

-- من يرى السند: المدير والمحاسب يرون الكل، والبقية يرون ما أصدروه
create or replace function public.imp_voucher_can_see(s public.imp_staff, v public.imp_vouchers) returns boolean
language sql immutable as $$
  select s.role in ('manager','accountant') or v.created_by = s.username
$$;

-- صف السند كما تعرضه الواجهة
create or replace function public.imp_voucher_json(v public.imp_vouchers) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(v) || jsonb_build_object(
    'no', case v.kind when 'payment' then 'ص-' else 'ق-' end || lpad(v.serial::text, 5, '0'),
    'vehicle', (select jsonb_build_object('id',x.id,'plate',x.plate,'vin',x.vin,'impound_no',x.impound_no,'make_model',x.make_model)
                  from imp_vehicles x where x.id = v.vehicle_id),
    'driver',  (select jsonb_build_object('id',d.id,'name',d.name,'phone',d.phone,'kind',d.kind)
                  from imp_drivers d where d.id = v.driver_id),
    'created_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.created_by), v.created_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.paid_by), v.paid_by))
$$;
revoke all on function public.imp_voucher_json(public.imp_vouchers) from public, anon, authenticated;

-- ---------- إصدار سند ----------
-- p_data: kind, client_ref, voucher_date, amount, party_name, party_phone, method, reference,
--         category, purpose, vehicle_id, driver_id, notes, paid_now (لأمر الصرف: صُرف فوراً)
create or replace function public.imp_voucher_save(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers; k text := p_data->>'kind';
        amt numeric; vid bigint; did bigint; ref uuid; paid boolean;
begin
  s := public.imp_me(p_token);
  if k not in ('payment','receipt') then raise exception 'نوع السند غير معروف'; end if;
  if not public.imp_voucher_can_issue(s, k) then raise exception 'NOT_ALLOWED'; end if;

  ref := nullif(p_data->>'client_ref','')::uuid;
  if ref is not null then
    select * into v from imp_vouchers where client_ref = ref;
    if found then return public.imp_voucher_json(v) || '{"duplicate":true}'; end if;
  end if;

  begin amt := round(nullif(btrim(p_data->>'amount'),'')::numeric, 2);
  exception when others then raise exception 'المبلغ غير صحيح'; end;
  if amt is null or amt <= 0 then raise exception 'المبلغ يجب أن يكون أكبر من صفر'; end if;
  if amt >= 10000000000 then raise exception 'المبلغ كبير جداً'; end if;
  if btrim(coalesce(p_data->>'party_name','')) = '' then
    raise exception '%', case k when 'payment' then 'اسم المستفيد مطلوب' else 'اسم المستلم منه مطلوب' end;
  end if;
  if btrim(coalesce(p_data->>'purpose','')) = '' then raise exception 'البيان مطلوب'; end if;
  if coalesce(p_data->>'method','cash') not in ('cash','transfer','card','cheque') then raise exception 'طريقة الدفع غير معروفة'; end if;

  vid := nullif(p_data->>'vehicle_id','')::bigint;
  if vid is not null and not exists (select 1 from imp_vehicles where id = vid) then raise exception 'ملف المركبة غير موجود'; end if;
  did := nullif(p_data->>'driver_id','')::bigint;
  if did is not null and not exists (select 1 from imp_drivers where id = did) then raise exception 'السائق غير موجود'; end if;
  paid := k = 'payment' and coalesce((p_data->>'paid_now')::boolean, false);

  insert into imp_vouchers(client_ref,kind,serial,voucher_date,amount,party_name,party_phone,method,reference,
                           category,purpose,vehicle_id,driver_id,notes,status,created_by,paid_by,paid_at)
  values (ref, k,
          nextval(case k when 'payment' then 'public.imp_voucher_payment_seq' else 'public.imp_voucher_receipt_seq' end::regclass),
          coalesce(nullif(p_data->>'voucher_date','')::date, current_date), amt,
          btrim(p_data->>'party_name'), regexp_replace(coalesce(p_data->>'party_phone',''),'\D','','g'),
          coalesce(p_data->>'method','cash'), btrim(coalesce(p_data->>'reference','')),
          btrim(coalesce(p_data->>'category','')), btrim(p_data->>'purpose'), vid, did,
          btrim(coalesce(p_data->>'notes','')),
          case when k = 'receipt' then 'received' when paid then 'paid' else 'issued' end,
          s.username,
          case when paid then s.username end, case when paid then now() end)
  returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_'||k,
          jsonb_build_object('no', v.serial, 'amount', v.amount, 'party', v.party_name, 'status', v.status));
  return public.imp_voucher_json(v);
end $$;

-- ---------- تنفيذ صرف أمر صادر ----------
create or replace function public.imp_voucher_pay(p_token text, p_id bigint, p_method text default null, p_reference text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  select * into v from imp_vouchers where id = p_id for update;
  if not found or v.kind <> 'payment' then raise exception 'أمر الصرف غير موجود'; end if;
  if v.status <> 'issued' then raise exception 'أمر الصرف ليس بانتظار الصرف'; end if;
  if p_method is not null and p_method not in ('cash','transfer','card','cheque') then raise exception 'طريقة الدفع غير معروفة'; end if;
  update imp_vouchers set status='paid', paid_by=s.username, paid_at=now(),
         method=coalesce(nullif(p_method,''), method), reference=coalesce(nullif(btrim(p_reference),''), reference)
   where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_pay', jsonb_build_object('method', v.method, 'reference', v.reference));
  return public.imp_voucher_json(v);
end $$;

-- ---------- إلغاء سند (بسبب مكتوب، ولا يُحذف) ----------
create or replace function public.imp_voucher_cancel(p_token text, p_id bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الإلغاء'; end if;
  select * into v from imp_vouchers where id = p_id for update;
  if not found then raise exception 'السند غير موجود'; end if;
  if v.status = 'cancelled' then raise exception 'السند ملغى من قبل'; end if;
  update imp_vouchers set status='cancelled', cancelled_by=s.username, cancelled_at=now(), cancel_reason=btrim(p_reason)
   where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_cancel', jsonb_build_object('reason', v.cancel_reason));
  return public.imp_voucher_json(v);
end $$;

-- ---------- تعديل الملاحظات (المصدر أو المحاسب أو المدير) ----------
create or replace function public.imp_voucher_notes(p_token text, p_id bigint, p_notes text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers; old text;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vouchers where id = p_id for update;
  if not found or not public.imp_voucher_can_see(s, v) then raise exception 'NOT_ALLOWED'; end if;
  old := v.notes;
  update imp_vouchers set notes = btrim(coalesce(p_notes,'')) where id = v.id returning * into v;
  if old is distinct from v.notes then
    insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
    values (v.vehicle_id, v.id, s.username, 'voucher_notes', jsonb_build_object('notes', jsonb_build_array(old, v.notes)));
  end if;
  return public.imp_voucher_json(v);
end $$;

-- ---------- قراءة سند ----------
create or replace function public.imp_voucher(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vouchers where id = p_id;
  if not found or not public.imp_voucher_can_see(s, v) then raise exception 'NOT_ALLOWED'; end if;
  return public.imp_voucher_json(v) || jsonb_build_object('audit',
    (select coalesce(jsonb_agg(jsonb_build_object('username',username,'action',action,'changes',changes,'at',at) order by id),'[]')
       from imp_audit where voucher_id = v.id));
end $$;

-- ---------- القائمة والمجاميع ----------
-- p_kind: '' للكل أو payment أو receipt. p_status: '' للكل غير الملغى، 'all' للكل، أو حالة محددة.
-- p_q: رقم السند أو اسم الجهة أو الجوال أو البيان أو اللوحة. p_vehicle / p_driver: سندات مركبة أو سائق.
create or replace function public.imp_voucher_list(p_token text, p_kind text default '', p_status text default '',
    p_from date default null, p_to date default null, p_q text default '',
    p_vehicle bigint default null, p_driver bigint default null, p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qp text := public.imp_norm_plate(p_q);
        qn text := regexp_replace(btrim(coalesce(p_q,'')), '^[^0-9]*0*', '');
        qk text := case when btrim(coalesce(p_q,'')) ~ '^ص' then 'payment' when btrim(coalesce(p_q,'')) ~ '^ق' then 'receipt' end;
begin
  s := public.imp_me(p_token);
  return (with f as (
      select v.* from imp_vouchers v
      left join imp_vehicles x on x.id = v.vehicle_id
      where public.imp_voucher_can_see(s, v)
        and (coalesce(p_kind,'') = '' or v.kind = p_kind)
        and (case coalesce(p_status,'') when '' then v.status <> 'cancelled' when 'all' then true else v.status = p_status end)
        and (p_from is null or v.voucher_date >= p_from)
        and (p_to is null or v.voucher_date <= p_to)
        and (p_vehicle is null or v.vehicle_id = p_vehicle)
        and (p_driver is null or v.driver_id = p_driver)
        and (q = '' or v.party_name ilike '%'||q||'%' or v.purpose ilike '%'||q||'%' or v.category ilike '%'||q||'%'
             or v.notes ilike '%'||q||'%' or v.reference = q
             or (qn <> '' and qn ~ '^\d+$' and v.serial::text = qn and (qk is null or v.kind = qk))
             or (q ~ '^\d{5,}$' and v.party_phone like '%'||q||'%')
             or (qp <> '' and x.plate_key like '%'||qp||'%') or x.impound_no = q))
    select jsonb_build_object(
      'rows', (select coalesce(jsonb_agg(public.imp_voucher_json(r) order by r.voucher_date desc, r.id desc),'[]') from (
                 select * from f order by voucher_date desc, id desc
                 limit least(greatest(p_limit,1),300) offset greatest(p_offset,0)) r),
      'totals', jsonb_build_object(
        'count', (select count(*) from f),
        'receipts', (select coalesce(sum(amount),0) from f where kind='receipt' and status='received'),
        'paid', (select coalesce(sum(amount),0) from f where kind='payment' and status='paid'),
        'issued', (select coalesce(sum(amount),0) from f where kind='payment' and status='issued'),
        'issued_count', (select count(*) from f where kind='payment' and status='issued'))));
end $$;

-- عدد أوامر الصرف بانتظار التنفيذ (شارة في التبويب)
create or replace function public.imp_voucher_pending(p_token text) returns int
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if s.role not in ('manager','accountant') then return 0; end if;
  return (select count(*) from imp_vouchers where kind='payment' and status='issued');
end $$;
