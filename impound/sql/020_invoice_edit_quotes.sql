-- =====================================================================
-- تعديل فاتورة الإيواء + عروض الأسعار الموجّهة
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 019. آمن لإعادة التنفيذ.
--
-- 1) المحاسب (والمدير) يعدّل الفاتورة بعد السداد: اسم العميل وجواله، والبنود
--    ومبالغها (الإجمالي = مجموع البنود)، وطريقة الدفع والملاحظة. سبب التعديل إلزامي،
--    وتُحفظ القيم القديمة كاملة في سجل التدقيق imp_audit. رقم الفاتورة لا يتغيّر.
-- 2) عروض الأسعار: المحاسب يصدر عرض سعر موجّهاً لجهة أو شخص باسمه (السادة / …)،
--    بالبنود والكمية والسعر، ومدة الصلاحية والشروط. رقم مستقل QT-سنة-تسلسل.
--    يُطبع أو يُرسل واتساب، ومعه الختم والتوقيع عند الطلب (من 019).
-- =====================================================================

-- ---------- 1) تعديل الفاتورة ----------
alter table public.imp_releases add column if not exists items      jsonb;        -- [{desc, amount}] ؛ فارغ = بند «أجور إيواء» واحد
alter table public.imp_releases add column if not exists edited_by  text;
alter table public.imp_releases add column if not exists edited_at  timestamptz;
alter table public.imp_releases add column if not exists edit_count int not null default 0;

-- الفاتورة كما تعرضها الواجهة (نسخة 010 + البنود ومن عدّلها)
create or replace function public.imp_release_json(r public.imp_releases) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(r) || jsonb_build_object(
    'invoice_label', case when r.nq_invoice_no is not null then r.nq_invoice_no
                          when r.invoice_no is null then null
                          else 'IMP-'||lpad(r.invoice_no::text,6,'0') end,
    'items', coalesce(r.items, jsonb_build_array(jsonb_build_object('desc','أجور إيواء','amount',r.amount))),
    'exit_valid', r.exit_expires_at is not null and r.exit_expires_at > now(),
    'requested_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.requested_by), r.requested_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.paid_by), r.paid_by),
    'exit_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_issued_by), r.exit_issued_by),
    'edited_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.edited_by), r.edited_by),
    'vehicle', (select jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
                  'make_model',v.make_model,'color',v.color,'site',v.site,'site_name',st.name,'status',v.status,
                  'entry_at',v.entry_at,'days',greatest(0, floor(extract(epoch from (now()-v.entry_at))/86400))::int)
                from imp_vehicles v join imp_sites st on st.code=v.site where v.id=r.vehicle_id))
$$;
revoke all on function public.imp_release_json(public.imp_releases) from public, anon, authenticated;

-- p_items: [{desc, amount}] — بند واحد على الأقل، وكل مبلغ أكبر من صفر
create or replace function public.imp_release_edit(p_token text, p_release bigint,
    p_customer_name text, p_customer_phone text, p_items jsonb, p_method text,
    p_note text default '', p_reason text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; old jsonb; it jsonb; v_items jsonb := '[]'; v_total numeric := 0;
        d text; a numeric; why text := btrim(coalesce(p_reason,''));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if why = '' then raise exception 'اكتب سبب التعديل'; end if;
  if p_method not in ('cash','card','transfer') then raise exception 'اختر طريقة الدفع'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'أضف بنداً واحداً على الأقل'; end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'عدد البنود كبير'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    d := btrim(coalesce(it->>'desc',''));
    a := round(nullif(btrim(coalesce(it->>'amount','')),'')::numeric, 2);
    if d = '' then raise exception 'اكتب وصف كل بند'; end if;
    if a is null or a <= 0 then raise exception 'مبلغ البند «%» غير صالح', d; end if;
    v_items := v_items || jsonb_build_array(jsonb_build_object('desc', d, 'amount', a));
    v_total := v_total + a;
  end loop;
  if v_total > 1000000 then raise exception 'الإجمالي كبير جداً'; end if;

  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  if r.state not in ('paid','exit_issued') or r.invoice_no is null then raise exception 'لا تُعدّل إلا فاتورة مسددة'; end if;

  old := jsonb_build_object('customer_name',r.customer_name,'customer_phone',r.customer_phone,'amount',r.amount,
           'items',coalesce(r.items, jsonb_build_array(jsonb_build_object('desc','أجور إيواء','amount',r.amount))),
           'pay_method',r.pay_method,'pay_note',r.pay_note);
  update imp_releases set customer_name=btrim(coalesce(p_customer_name,'')), customer_phone=btrim(coalesce(p_customer_phone,'')),
         items=v_items, amount=v_total, pay_method=p_method, pay_note=btrim(coalesce(p_note,'')),
         edited_by=s.username, edited_at=now(), edit_count=edit_count+1
  where id=r.id returning * into r;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id, s.username, 'invoice_edit', jsonb_build_object('release',r.id,
          'invoice',coalesce(r.nq_invoice_no,'IMP-'||lpad(r.invoice_no::text,6,'0')),'reason',why,'old',old,
          'new',jsonb_build_object('customer_name',r.customer_name,'customer_phone',r.customer_phone,'amount',r.amount,
                 'items',r.items,'pay_method',r.pay_method,'pay_note',r.pay_note)));
  return public.imp_release_json(r) || jsonb_build_object('edit_reason', why);
end $$;

-- ---------- 2) عروض الأسعار ----------
create sequence if not exists public.imp_quote_seq start 1;

create table if not exists public.imp_quotes (
  id          bigserial primary key,
  no          text not null unique,                       -- QT-2026-0001
  quote_date  date not null default (now() at time zone 'Asia/Riyadh')::date,
  to_name     text not null,                              -- الموجّه إليه: السادة / …
  to_attn     text not null default '',                   -- عناية: …
  to_phone    text not null default '',
  subject     text not null default '',
  intro       text not null default '',
  items       jsonb not null,                             -- [{desc, qty, price}]
  total       numeric(12,2) not null,
  valid_days  int not null default 15 check (valid_days between 1 and 365),
  terms       text not null default '',
  status      text not null default 'active' check (status in ('active','cancelled')),
  cancel_reason text not null default '',
  created_by  text not null,
  created_at  timestamptz not null default now(),
  updated_by  text,
  updated_at  timestamptz
);
create index if not exists imp_quotes_date on public.imp_quotes(quote_date desc, id desc);
alter table public.imp_quotes enable row level security;   -- بلا سياسات: الوصول عبر الدوال فقط

create or replace function public.imp_quote_json(q public.imp_quotes) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(q) || jsonb_build_object(
    'created_name', coalesce((select nullif(display_name,'') from imp_staff where username=q.created_by), q.created_by),
    'updated_name', coalesce((select nullif(display_name,'') from imp_staff where username=q.updated_by), q.updated_by))
$$;
revoke all on function public.imp_quote_json(public.imp_quotes) from public, anon, authenticated;

-- p_id فارغ = عرض جديد، وإلا تعديل العرض نفسه (يبقى رقمه)
create or replace function public.imp_quote_save(p_token text, p_id bigint, p_data jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q public.imp_quotes; it jsonb; v_items jsonb := '[]'; v_total numeric := 0;
        d text; n numeric; pr numeric; dt date; vd int;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if btrim(coalesce(p_data->>'to_name','')) = '' then raise exception 'اكتب اسم الجهة أو الشخص الموجّه إليه العرض'; end if;
  if jsonb_typeof(p_data->'items') <> 'array' or jsonb_array_length(p_data->'items') = 0 then raise exception 'أضف بنداً واحداً على الأقل'; end if;
  if jsonb_array_length(p_data->'items') > 50 then raise exception 'عدد البنود كبير'; end if;
  for it in select * from jsonb_array_elements(p_data->'items') loop
    d  := btrim(coalesce(it->>'desc',''));
    n  := coalesce(nullif(btrim(coalesce(it->>'qty','')),'')::numeric, 1);
    pr := round(nullif(btrim(coalesce(it->>'price','')),'')::numeric, 2);
    if d = '' then raise exception 'اكتب وصف كل بند'; end if;
    if n <= 0 then raise exception 'كمية البند «%» غير صالحة', d; end if;
    if pr is null or pr < 0 then raise exception 'سعر البند «%» غير صالح', d; end if;
    v_items := v_items || jsonb_build_array(jsonb_build_object('desc', d, 'qty', n, 'price', pr));
    v_total := v_total + round(n * pr, 2);
  end loop;
  if v_total <= 0 then raise exception 'إجمالي العرض صفر'; end if;
  dt := coalesce(nullif(p_data->>'quote_date','')::date, (now() at time zone 'Asia/Riyadh')::date);
  vd := coalesce(nullif(p_data->>'valid_days','')::int, 15);

  if p_id is null then
    insert into imp_quotes(no, quote_date, to_name, to_attn, to_phone, subject, intro, items, total, valid_days, terms, created_by)
    values ('QT-'||extract(year from dt)::int||'-'||lpad(nextval('public.imp_quote_seq')::text,4,'0'), dt,
            btrim(p_data->>'to_name'), btrim(coalesce(p_data->>'to_attn','')), btrim(coalesce(p_data->>'to_phone','')),
            btrim(coalesce(p_data->>'subject','')), btrim(coalesce(p_data->>'intro','')), v_items, v_total, vd,
            btrim(coalesce(p_data->>'terms','')), s.username)
    returning * into q;
    insert into imp_audit(vehicle_id,username,action,changes) values (null, s.username, 'quote_new', jsonb_build_object('quote',q.id,'no',q.no,'total',q.total));
  else
    select * into q from imp_quotes where id=p_id for update;
    if not found then raise exception 'العرض غير موجود'; end if;
    if q.status = 'cancelled' then raise exception 'العرض ملغى'; end if;
    insert into imp_audit(vehicle_id,username,action,changes) values (null, s.username, 'quote_edit', jsonb_build_object('quote',q.id,'no',q.no,'old',to_jsonb(q)));
    update imp_quotes set quote_date=dt, to_name=btrim(p_data->>'to_name'), to_attn=btrim(coalesce(p_data->>'to_attn','')),
           to_phone=btrim(coalesce(p_data->>'to_phone','')), subject=btrim(coalesce(p_data->>'subject','')),
           intro=btrim(coalesce(p_data->>'intro','')), items=v_items, total=v_total, valid_days=vd,
           terms=btrim(coalesce(p_data->>'terms','')), updated_by=s.username, updated_at=now()
    where id=q.id returning * into q;
  end if;
  return public.imp_quote_json(q);
end $$;

create or replace function public.imp_quote_get(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q public.imp_quotes;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  select * into q from imp_quotes where id=p_id;
  if not found then raise exception 'العرض غير موجود'; end if;
  return public.imp_quote_json(q);
end $$;

create or replace function public.imp_quote_list(p_token text, p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; k text := '%'||btrim(coalesce(p_q,''))||'%';
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  return (select coalesce(jsonb_agg(public.imp_quote_json(x) order by x.quote_date desc, x.id desc),'[]') from (
    select * from imp_quotes q
    where btrim(coalesce(p_q,'')) = '' or q.no ilike k or q.to_name ilike k or q.to_attn ilike k or q.to_phone ilike k or q.subject ilike k
    order by q.quote_date desc, q.id desc
    limit least(greatest(coalesce(p_limit,100),1),200) offset greatest(coalesce(p_offset,0),0)) x);
end $$;

create or replace function public.imp_quote_cancel(p_token text, p_id bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q public.imp_quotes;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الإلغاء'; end if;
  update imp_quotes set status='cancelled', cancel_reason=btrim(p_reason), updated_by=s.username, updated_at=now()
  where id=p_id and status='active' returning * into q;
  if not found then raise exception 'العرض غير موجود أو ملغى من قبل'; end if;
  insert into imp_audit(vehicle_id,username,action,changes) values (null, s.username, 'quote_cancel', jsonb_build_object('quote',q.id,'no',q.no,'reason',q.cancel_reason));
  return public.imp_quote_json(q);
end $$;
