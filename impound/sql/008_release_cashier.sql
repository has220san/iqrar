-- =====================================================================
-- الإطلاق: الاستقبال ← الصندوق ← أمر الخروج
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 001. آمن لإعادة التنفيذ.
--
-- 1. الاستقبال يستعلم عن المركبة ويتفق مع العميل، فيكتب المبلغ المتفق عليه
--    ويرسله إلى الصندوق. تصبح المركبة «طلب إطلاق».
-- 2. أمين الصندوق (دور المحاسب) يرى الطلب، يقبض المبلغ ويُصدر فاتورة الإيواء
--    برقم مستقل لا يتكرر. لا يستطيع تغيير المبلغ، وإذا اعترض العميل يرجعه للاستقبال.
-- 3. يعود العميل للاستقبال فيظهر «تم السداد»، فيُصدر الموظف أمر الخروج
--    برمز من 6 أرقام صالح أسبوعاً. تصبح المركبة «مدفوعة».
--
-- لا يغيّر أي دالة سابقة. كل الجداول مغلقة بـ RLS والوصول عبر الدوال فقط.
-- =====================================================================

create sequence if not exists public.imp_invoice_seq start 1;

create table if not exists public.imp_releases (
  id              bigserial primary key,
  vehicle_id      bigint not null references public.imp_vehicles(id),
  prev_status     smallint not null,              -- تُعاد إليها المركبة إذا أُلغي الطلب
  amount          numeric(10,2) not null check (amount > 0),
  customer_name   text not null default '',
  customer_phone  text not null default '',
  note            text not null default '',       -- ملاحظة الاستقبال للصندوق
  state           text not null default 'awaiting_payment'
                  check (state in ('awaiting_payment','paid','exit_issued','cancelled')),
  requested_by    text not null,
  requested_at    timestamptz not null default now(),
  -- الصندوق
  invoice_no      bigint unique,
  pay_method      text check (pay_method in ('cash','card','transfer')),
  pay_note        text not null default '',
  paid_by         text,
  paid_at         timestamptz,
  -- أمر الخروج
  exit_code       text,
  exit_issued_by  text,
  exit_issued_at  timestamptz,
  exit_expires_at timestamptz,
  -- الإلغاء أو الإرجاع من الصندوق
  cancelled_by    text,
  cancelled_at    timestamptz,
  cancel_reason   text not null default ''
);
-- طلب واحد مفتوح فقط لكل مركبة
create unique index if not exists imp_releases_open on public.imp_releases(vehicle_id)
  where state in ('awaiting_payment','paid','exit_issued');
create index if not exists imp_releases_state on public.imp_releases(state);
create unique index if not exists imp_releases_code on public.imp_releases(exit_code) where exit_code is not null;
alter table public.imp_releases enable row level security;

-- ---------- مساعد: صف الطلب كما تعرضه الواجهة ----------
create or replace function public.imp_release_json(r public.imp_releases) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(r) || jsonb_build_object(
    'invoice_label', case when r.invoice_no is null then null else 'IMP-'||lpad(r.invoice_no::text,6,'0') end,
    'exit_valid', r.exit_expires_at is not null and r.exit_expires_at > now(),
    'requested_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.requested_by), r.requested_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.paid_by), r.paid_by),
    'exit_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_issued_by), r.exit_issued_by),
    'vehicle', (select jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
                  'make_model',v.make_model,'color',v.color,'site',v.site,'site_name',st.name,'status',v.status,
                  'entry_at',v.entry_at,'days',greatest(0, floor(extract(epoch from (now()-v.entry_at))/86400))::int)
                from imp_vehicles v join imp_sites st on st.code=v.site where v.id=r.vehicle_id))
$$;
revoke all on function public.imp_release_json(public.imp_releases) from public, anon, authenticated;

-- ---------- الاستقبال: إرسال المبلغ المتفق عليه إلى الصندوق ----------
create or replace function public.imp_release_request(p_token text, p_vehicle bigint, p_amount numeric,
    p_customer_name text default '', p_customer_phone text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception');
  select * into v from imp_vehicles where id=p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status not in (1,2) then
    raise exception 'لا يمكن طلب إطلاق لمركبة حالتها: %',
      case v.status when 3 then 'في النقل' when 4 then 'طلب إطلاق قائم' when 5 then 'مدفوعة' when 7 then 'خرجت' else v.status::text end;
  end if;
  if coalesce(p_amount,0) <= 0 then raise exception 'اكتب المبلغ المتفق عليه'; end if;
  if exists (select 1 from imp_releases where vehicle_id=v.id and state in ('awaiting_payment','paid','exit_issued')) then
    raise exception 'يوجد طلب إطلاق مفتوح لهذه المركبة';
  end if;
  insert into imp_releases(vehicle_id,prev_status,amount,customer_name,customer_phone,note,requested_by)
  values (v.id, v.status, round(p_amount,2), btrim(coalesce(p_customer_name,'')),
          regexp_replace(coalesce(p_customer_phone,''),'\D','','g'), btrim(coalesce(p_note,'')), s.username)
  returning * into r;
  update imp_vehicles set status=4, updated_by=s.username, updated_at=now() where id=v.id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (v.id,s.username,'release_request',jsonb_build_object('release',r.id,'amount',r.amount,'customer',r.customer_name));
  return public.imp_release_json(r);
end $$;

-- ---------- إلغاء الطلب قبل السداد (الاستقبال) أو إرجاعه من الصندوق ----------
create or replace function public.imp_release_cancel(p_token text, p_release bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception','accountant');
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state <> 'awaiting_payment' then raise exception 'لا يُلغى الطلب بعد السداد. راجع المدير'; end if;
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الإلغاء أو الإرجاع'; end if;
  update imp_releases set state='cancelled', cancelled_by=s.username, cancelled_at=now(), cancel_reason=btrim(p_reason)
  where id=r.id returning * into r;
  update imp_vehicles set status=r.prev_status, updated_by=s.username, updated_at=now() where id=r.vehicle_id and status=4;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'release_cancel',jsonb_build_object('release',r.id,'reason',r.cancel_reason,'by_role',s.role));
  return public.imp_release_json(r);
end $$;

-- ---------- الصندوق: القبض وإصدار الفاتورة ----------
create or replace function public.imp_release_pay(p_token text, p_release bigint, p_method text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state = 'cancelled' then raise exception 'أُلغي هذا الطلب من الاستقبال'; end if;
  if r.state <> 'awaiting_payment' then raise exception 'تم سداد هذا الطلب من قبل (فاتورة %)', 'IMP-'||lpad(r.invoice_no::text,6,'0'); end if;
  if p_method not in ('cash','card','transfer') then raise exception 'اختر طريقة الدفع'; end if;
  update imp_releases set state='paid', invoice_no=nextval('public.imp_invoice_seq'), pay_method=p_method,
         pay_note=btrim(coalesce(p_note,'')), paid_by=s.username, paid_at=now()
  where id=r.id returning * into r;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'payment',jsonb_build_object('release',r.id,'invoice_no',r.invoice_no,'amount',r.amount,'method',p_method));
  return public.imp_release_json(r);
end $$;

-- ---------- الاستقبال: أمر الخروج بعد السداد ----------
create or replace function public.imp_release_exit(p_token text, p_release bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; c text; i int := 0;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception');
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state = 'awaiting_payment' then raise exception 'لم يُسدَّد المبلغ في الصندوق بعد'; end if;
  if r.state = 'cancelled' then raise exception 'أُلغي هذا الطلب'; end if;
  if r.state = 'exit_issued' then return public.imp_release_json(r); end if;   -- ضغطة مكررة
  loop
    c := lpad((floor(random()*1000000))::int::text, 6, '0');
    exit when not exists (select 1 from imp_releases where exit_code=c);
    i := i + 1; if i > 50 then raise exception 'تعذّر توليد رمز، حاول مرة أخرى'; end if;
  end loop;
  update imp_releases set state='exit_issued', exit_code=c, exit_issued_by=s.username, exit_issued_at=now(),
         exit_expires_at=now() + interval '7 days'
  where id=r.id returning * into r;
  update imp_vehicles set status=5, updated_by=s.username, updated_at=now() where id=r.vehicle_id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'exit_order',jsonb_build_object('release',r.id,'invoice_no',r.invoice_no,'expires',r.exit_expires_at));
  return public.imp_release_json(r);
end $$;

-- ---------- طلبات مركبة واحدة (ملف المركبة) ----------
create or replace function public.imp_release_get(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vehicles where id=p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;
  if s.role in ('guard','dhahban') and not public.imp_can_site(s,v.site) then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.id desc),'[]')
          from imp_releases r where r.vehicle_id=v.id);
end $$;

-- ---------- القوائم: الصندوق والاستقبال ----------
-- p_view: 'cashier' = بانتظار السداد + ما سُدّد اليوم
--         'reception' = الطلبات المفتوحة (بانتظار السداد / سُدّد) + أوامر الخروج اليوم
create or replace function public.imp_release_queue(p_token text, p_view text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; today timestamptz := date_trunc('day', now() at time zone 'Asia/Riyadh') at time zone 'Asia/Riyadh';
begin
  s := public.imp_me(p_token);
  if p_view = 'cashier' then
    perform public.imp_need(s,'accountant');
    return jsonb_build_object(
      'waiting', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.requested_at),'[]')
                  from imp_releases r where r.state='awaiting_payment'),
      'done',    (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.paid_at desc),'[]')
                  from imp_releases r where r.paid_at >= today),
      'total_today', (select coalesce(sum(amount),0) from imp_releases where paid_at >= today));
  end if;
  perform public.imp_need(s,'reception');
  return jsonb_build_object(
    'open', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.state='paid' desc, r.requested_at),'[]')
             from imp_releases r where r.state in ('awaiting_payment','paid')),
    'done', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.exit_issued_at desc),'[]')
             from imp_releases r where r.state='exit_issued' and r.exit_issued_at >= today));
end $$;
