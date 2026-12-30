-- =====================================================================
-- أرشيف فواتير النقليات السابقة داخل نظام الإيواء (081)
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor. آمن لإعادة التنفيذ.
--
-- الفواتير نفسها لا تُكتب هنا: يسحبها المدير من تبويب «الفواتير» ← «سحب الفواتير السابقة»،
-- فيقرأها Apps Script من جدول «نظام فواتير النقليات» ويحفظها هنا. إعادة السحب تحدّث ولا تكرر.
--
-- الربط بملف السيارة: بأمر الخروج المسجّل عليه رقم الفاتورة، وإلا باللوحة (بلا فرق مسافات أو همزات).
-- إذا دخلت السيارة أكثر من مرة تُربط الفاتورة بآخر دخول قبل تاريخها.
-- لا يتغيّر أي جدول قائم.
-- =====================================================================

create table if not exists public.imp_nq_invoices (
  number         text primary key,
  invoice_at     timestamptz,
  plate          text not null default '',
  plate_key      text not null default '',
  make_model     text not null default '',
  model_year     text not null default '',
  origin         text not null default '',      -- «فرع الشحن» في نظام النقليات
  customer_name  text not null default '',
  customer_phone text not null default '',
  total          numeric(12,2) not null default 0,
  pay            text not null default '',
  notes          text not null default '',
  issued_by      text not null default '',
  cancelled      boolean not null default false,
  cancel_reason  text not null default '',
  items          jsonb not null default '[]',   -- [{desc, amount}]
  synced_at      timestamptz not null default now()
);
create index if not exists imp_nq_invoices_key on public.imp_nq_invoices(plate_key) where plate_key <> '';
create index if not exists imp_nq_invoices_at  on public.imp_nq_invoices(invoice_at desc);
alter table public.imp_nq_invoices enable row level security;   -- بلا سياسات: لا قراءة مباشرة

-- بيانات المؤسسة المطبوعة على الفاتورة (من ورقة «الإعدادات»)
create table if not exists public.imp_invoice_org (
  id   int primary key default 1 check (id = 1),
  data jsonb not null
);
alter table public.imp_invoice_org enable row level security;
revoke all on public.imp_nq_invoices, public.imp_invoice_org from public, anon, authenticated;

-- ---------- مفتاح مطابقة اللوحة: لا بد من حروف وأرقام ----------
create or replace function public.imp_plate_key(p text) returns text
language sql immutable set search_path = public as $$
  select case when k ~ '\d' and k ~ '\D' and length(k) >= 3 then k else '' end
  from (select upper(regexp_replace(translate(public.imp_norm_plate(p),'٠١٢٣٤٥٦٧٨٩ـ','0123456789'),'\s','','g')) k) x
$$;
create index if not exists imp_vehicles_inv_key on public.imp_vehicles(public.imp_plate_key(plate));

create or replace function public.imp_nq_vehicle(i public.imp_nq_invoices) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select r.vehicle_id from imp_releases r where r.nq_invoice_no = i.number order by (r.state = 'cancelled'), r.id desc limit 1),
    (select v.id from imp_vehicles v where i.plate_key <> '' and public.imp_plate_key(v.plate) = i.plate_key
      order by (v.site = 'archive'), (v.entry_at is null), (v.entry_at > i.invoice_at + interval '1 day'),
               case when v.entry_at <= i.invoice_at + interval '1 day' then v.entry_at end desc nulls last,
               v.entry_at, v.id desc limit 1))
$$;

-- ---------- السحب (المدير): دفعات من Apps Script ----------
create or replace function public.imp_nq_import(p_token text, p_rows jsonb, p_org jsonb default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; n int;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'manager');
  if p_org is not null then
    insert into imp_invoice_org(id, data) values (1, p_org) on conflict (id) do update set data = excluded.data;
  end if;
  insert into imp_nq_invoices(number, invoice_at, plate, plate_key, make_model, model_year, origin, customer_name,
         customer_phone, total, pay, notes, issued_by, cancelled, cancel_reason, items, synced_at)
  select distinct on (x->>'number') x->>'number', nullif(x->>'at','')::timestamptz, coalesce(x->>'plate',''), public.imp_plate_key(x->>'plate'),
         coalesce(x->>'make_model',''), coalesce(x->>'model_year',''), coalesce(x->>'origin',''), coalesce(x->>'customer_name',''),
         coalesce(x->>'customer_phone',''), coalesce(nullif(x->>'total','')::numeric,0), coalesce(x->>'pay',''), coalesce(x->>'notes',''),
         coalesce(x->>'issued_by',''), coalesce((x->>'cancelled')::boolean,false), coalesce(x->>'cancel_reason',''),
         coalesce(x->'items','[]'), now()
  from jsonb_array_elements(coalesce(p_rows,'[]')) x where btrim(coalesce(x->>'number','')) <> ''
  on conflict (number) do update set invoice_at=excluded.invoice_at, plate=excluded.plate, plate_key=excluded.plate_key,
         make_model=excluded.make_model, model_year=excluded.model_year, origin=excluded.origin, customer_name=excluded.customer_name,
         customer_phone=excluded.customer_phone, total=excluded.total, pay=excluded.pay, notes=excluded.notes, issued_by=excluded.issued_by,
         cancelled=excluded.cancelled, cancel_reason=excluded.cancel_reason, items=excluded.items, synced_at=excluded.synced_at;
  get diagnostics n = row_count;
  return jsonb_build_object('saved', n, 'total', (select count(*) from imp_nq_invoices));
end $$;

-- كل الفواتير: السابقة من الأرشيف + فواتير الصندوق. فاتورة الصندوق لا تتكرر إن سُحبت من الجدول أيضاً
create or replace function public.imp_invoices_all() returns table(
  number text, at timestamptz, plate text, plate_key text, make_model text, customer_name text, customer_phone text,
  total numeric, pay text, cancelled boolean, vehicle_id bigint, release_id bigint)
language sql stable security definer set search_path = public as $$
  select i.number, i.invoice_at, i.plate, i.plate_key, i.make_model, i.customer_name, i.customer_phone, i.total, i.pay, i.cancelled,
         public.imp_nq_vehicle(i), null::bigint
  from imp_nq_invoices i
  where not exists (select 1 from imp_releases r where r.nq_invoice_no = i.number and r.invoice_no is not null)
  union all
  select coalesce(r.nq_invoice_no, 'IMP-'||lpad(r.invoice_no::text,6,'0')), r.paid_at, coalesce(v.plate,''), public.imp_plate_key(v.plate),
         coalesce(v.make_model,''), coalesce(r.customer_name,''), coalesce(r.customer_phone,''), r.amount, coalesce(r.pay_method,''),
         r.state = 'cancelled', r.vehicle_id, r.id
  from imp_releases r join imp_vehicles v on v.id = r.vehicle_id where r.invoice_no is not null
$$;

-- ---------- تبويب «الفواتير» (المحاسب والمدير) ----------
create or replace function public.imp_invoices(p_token text, p_q text default '', p_from date default null, p_to date default null,
    p_limit int default 100, p_offset int default 0) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); k text; kp text; res jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  k := '%'||replace(replace(replace(q,'\','\\'),'%','\%'),'_','\_')||'%';
  kp := regexp_replace(translate(public.imp_norm_plate(q),'٠١٢٣٤٥٦٧٨٩ـ','0123456789'),'\s','','g');
  with f as materialized (
    select * from public.imp_invoices_all() a
    where (q = '' or a.number ilike k or a.customer_name ilike k or a.customer_phone ilike k
           or (kp <> '' and position(upper(kp) in a.plate_key) > 0))
      and (p_from is null or (a.at at time zone 'Asia/Riyadh')::date >= p_from)
      and (p_to   is null or (a.at at time zone 'Asia/Riyadh')::date <= p_to)),
  pg as (select * from f order by at desc nulls last, number desc
         limit least(greatest(coalesce(p_limit,100),1),200) offset greatest(coalesce(p_offset,0),0))
  select jsonb_build_object(
    'rows', (select coalesce(jsonb_agg(to_jsonb(pg) - 'plate_key' order by at desc nulls last, number desc),'[]') from pg),
    'count', (select count(*) from f), 'sum', (select coalesce(sum(total) filter (where not cancelled),0) from f),
    'unlinked', (select count(*) from f where vehicle_id is null),
    'last_sync', (select max(synced_at) from imp_nq_invoices)) into res;
  return res;
end $$;

-- ---------- الفواتير السابقة في ملف السيارة (المحاسب والمدير) ----------
create or replace function public.imp_vehicle_invoices(p_token text, p_vehicle bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.imp_staff; k text;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  select public.imp_plate_key(plate) into k from imp_vehicles where id = p_vehicle;
  return (select coalesce(jsonb_agg(jsonb_build_object('number',i.number,'at',i.invoice_at,'customer_name',i.customer_name,
            'total',i.total,'pay',i.pay,'cancelled',i.cancelled) order by i.invoice_at desc nulls last),'[]')
    from imp_nq_invoices i
    where ((k <> '' and i.plate_key = k) or i.number in (select r.nq_invoice_no from imp_releases r where r.vehicle_id = p_vehicle))
      and public.imp_nq_vehicle(i) = p_vehicle
      and not exists (select 1 from imp_releases r where r.nq_invoice_no = i.number and r.invoice_no is not null));
end $$;

-- ---------- فاتورة سابقة واحدة للطباعة، ومعها بيانات مركبتها ----------
create or replace function public.imp_nq_invoice(p_token text, p_number text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_nq_invoices;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  select * into i from imp_nq_invoices where number = p_number;
  if not found then raise exception 'الفاتورة غير موجودة في الأرشيف. اسحب الفواتير السابقة أولاً'; end if;
  return to_jsonb(i) - 'plate_key' || jsonb_build_object('vehicle',
    (select jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,'make_model',v.make_model,
            'model_year',v.model_year,'color',v.color,'site_name',st.name,'entry_at',v.entry_at)
     from imp_vehicles v join imp_sites st on st.code = v.site where v.id = public.imp_nq_vehicle(i)));
end $$;

-- ---------- ترويسة الفاتورة وبيانات السداد (كل من يفتح فاتورة) ----------
create or replace function public.imp_invoice_head(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.imp_me(p_token);
  return coalesce((select data from imp_invoice_org where id = 1), '{}');
end $$;

revoke all on function public.imp_nq_vehicle(public.imp_nq_invoices) from public, anon, authenticated;
revoke all on function public.imp_invoices_all() from public, anon, authenticated;
grant execute on function public.imp_nq_import(text,jsonb,jsonb), public.imp_invoices(text,text,date,date,int,int),
  public.imp_vehicle_invoices(text,bigint), public.imp_nq_invoice(text,text), public.imp_invoice_head(text) to anon, authenticated;

select 'جاهز. افتح تبويب «الفواتير» واضغط «سحب الفواتير السابقة»' as "النتيجة";
