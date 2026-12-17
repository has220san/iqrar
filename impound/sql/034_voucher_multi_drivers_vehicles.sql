-- =====================================================================
-- السند: أكثر من سائق وأكثر من مركبة، والسائق الخارجي كتابة يدوية
-- يُنفَّذ في Supabase → SQL Editor بعد 033. آمن لإعادة التنفيذ.
--
-- - imp_vouchers.drivers: قائمة السائقين في السند [{id, kind, name, phone}].
--   سائق المؤسسة يُختار من القائمة (id)، والسائق الخارجي يُكتب اسمه وجواله يدوياً (id فارغ)
--   ولا يُنشأ له سجل في imp_drivers.
-- - imp_voucher_vehicles: مركبات السند (واحدة أو أكثر). vehicle_id يبقى = أول مركبة
--   (للتوافق مع السجل والتقارير القديمة)، و driver_id = أول سائق من المؤسسة.
-- - تقرير «المصروف على المركبات»: مبلغ الأمر المحمّل على أكثر من مركبة يُقسَم بالتساوي بينها.
-- - حذف السائق الخارجي «عدنان» من قائمة السائقين (في آخر الملف).
-- =====================================================================

alter table public.imp_vouchers add column if not exists drivers jsonb not null default '[]'::jsonb;

create table if not exists public.imp_voucher_vehicles (
  voucher_id bigint not null references public.imp_vouchers(id),
  vehicle_id bigint not null references public.imp_vehicles(id),
  pos        int not null default 0,
  primary key (voucher_id, vehicle_id)
);
create index if not exists imp_voucher_vehicles_vehicle on public.imp_voucher_vehicles(vehicle_id);
alter table public.imp_voucher_vehicles enable row level security;

-- نقل السندات السابقة: مركبتها وسائقها إلى الصيغة الجديدة
insert into public.imp_voucher_vehicles(voucher_id, vehicle_id, pos)
select id, vehicle_id, 0 from public.imp_vouchers where vehicle_id is not null
on conflict do nothing;
update public.imp_vouchers v set drivers = jsonb_build_array(jsonb_build_object('id',d.id,'kind',d.kind,'name',d.name,'phone',d.phone))
from public.imp_drivers d where d.id = v.driver_id and v.drivers = '[]'::jsonb;

-- ---------- صف السند ----------
create or replace function public.imp_voucher_json(v public.imp_vouchers) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(v) - 'party_sig' - 'staff_sig' || jsonb_build_object(
    'no', case v.kind when 'payment' then 'ص-' else 'ق-' end || lpad(v.serial::text, 5, '0'),
    'party_signed', v.party_sig is not null,
    'staff_signed', v.staff_sig is not null,
    'vehicle', (select jsonb_build_object('id',x.id,'plate',x.plate,'vin',x.vin,'impound_no',x.impound_no,'make_model',x.make_model)
                  from imp_vehicles x where x.id = v.vehicle_id),
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'plate',x.plate,'vin',x.vin,'impound_no',x.impound_no,'make_model',x.make_model)
                  order by vv.pos, vv.vehicle_id), '[]')
                  from imp_voucher_vehicles vv join imp_vehicles x on x.id = vv.vehicle_id where vv.voucher_id = v.id),
    'driver',  (select jsonb_build_object('id',d.id,'name',d.name,'phone',d.phone,'kind',d.kind)
                  from imp_drivers d where d.id = v.driver_id),
    'created_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.created_by), v.created_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.paid_by), v.paid_by),
    'staff_signed_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.staff_signed_by), v.staff_signed_by))
$$;
revoke all on function public.imp_voucher_json(public.imp_vouchers) from public, anon, authenticated;

-- ---------- إصدار السند ----------
-- p_data كما في 027، ويُضاف:
--   drivers:  [{id} لسائق المؤسسة، أو {name, phone} لسائق خارجي يُكتب يدوياً]
--   vehicles: [معرّفات ملفات المركبات]  (يُقبل vehicle_id و driver_id القديمان أيضاً)
create or replace function public.imp_voucher_save(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers; k text := p_data->>'kind';
        amt numeric; vid bigint; did bigint; ref uuid; paid boolean;
        btype text; bstaff text; bearer text; pname text; st public.imp_staff;
        vids bigint[] := '{}'; drv jsonb := '[]'::jsonb; e jsonb; d public.imp_drivers; x bigint; i int := 0;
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
  if coalesce(p_data->>'method','cash') not in ('cash','transfer','card','cheque') then raise exception 'طريقة الدفع غير معروفة'; end if;

  -- المركبات (بدون تكرار، بالترتيب)
  if jsonb_typeof(p_data->'vehicles') = 'array' then
    for e in select * from jsonb_array_elements(p_data->'vehicles') loop
      x := nullif(btrim(e #>> '{}'),'')::bigint;
      if x is not null and not (x = any(vids)) then
        if not exists (select 1 from imp_vehicles where id = x) then raise exception 'ملف المركبة غير موجود'; end if;
        vids := vids || x;
      end if;
    end loop;
  end if;
  if cardinality(vids) = 0 and nullif(p_data->>'vehicle_id','') is not null then
    x := (p_data->>'vehicle_id')::bigint;
    if not exists (select 1 from imp_vehicles where id = x) then raise exception 'ملف المركبة غير موجود'; end if;
    vids := array[x];
  end if;
  if cardinality(vids) > 50 then raise exception 'عدد المركبات كبير جداً'; end if;

  -- السائقون: من المؤسسة بالمعرّف، والخارجي بالاسم والجوال كتابةً
  if jsonb_typeof(p_data->'drivers') = 'array' then
    for e in select * from jsonb_array_elements(p_data->'drivers') loop
      if nullif(e->>'id','') is not null then
        select * into d from imp_drivers where id = (e->>'id')::bigint;
        if not found then raise exception 'السائق غير موجود'; end if;
        if not exists (select 1 from jsonb_array_elements(drv) y where (y->>'id')::bigint = d.id) then
          drv := drv || jsonb_build_object('id',d.id,'kind',d.kind,'name',d.name,'phone',d.phone);
        end if;
      elsif btrim(coalesce(e->>'name','')) <> '' then
        drv := drv || jsonb_build_object('id',null,'kind','external','name',btrim(e->>'name'),
                                         'phone',regexp_replace(coalesce(e->>'phone',''),'\D','','g'));
      elsif regexp_replace(coalesce(e->>'phone',''),'\D','','g') <> '' then
        raise exception 'اكتب اسم السائق الخارجي';
      end if;
    end loop;
  elsif nullif(p_data->>'driver_id','') is not null then
    select * into d from imp_drivers where id = (p_data->>'driver_id')::bigint;
    if not found then raise exception 'السائق غير موجود'; end if;
    drv := jsonb_build_array(jsonb_build_object('id',d.id,'kind',d.kind,'name',d.name,'phone',d.phone));
  end if;
  if jsonb_array_length(drv) > 50 then raise exception 'عدد السائقين كبير جداً'; end if;
  select (y->>'id')::bigint into did from jsonb_array_elements(drv) with ordinality t(y, n)
   where nullif(y->>'id','') is not null order by n limit 1;

  pname := btrim(coalesce(p_data->>'party_name',''));
  btype := 'external';
  if k = 'payment' then
    btype := coalesce(nullif(p_data->>'beneficiary_type',''), 'external');
    if btype not in ('internal','external') then raise exception 'نوع المستفيد غير معروف'; end if;
    if btype = 'internal' then
      bstaff := nullif(lower(btrim(coalesce(p_data->>'beneficiary_staff',''))), '');
      if bstaff is not null then
        select * into st from imp_staff where username = bstaff and active;
        if not found then raise exception 'اختر الموظف المستفيد من القائمة'; end if;
        pname := coalesce(nullif(st.display_name,''), st.username);
      elsif pname = '' then
        raise exception 'اختر الموظف من القائمة أو اكتب اسم المستفيد الداخلي';
      end if;
    end if;
    bearer := coalesce(nullif(p_data->>'cost_bearer',''), 'establishment');
    if bearer not in ('vehicle','establishment') then raise exception 'جهة التحمّل غير معروفة'; end if;
    if bearer = 'vehicle' and cardinality(vids) = 0 then raise exception 'اختر المركبة التي يُحمَّل عليها المبلغ'; end if;
    if bearer = 'establishment' then vids := '{}'; end if;
  end if;
  vid := vids[1];
  if pname = '' then
    raise exception '%', case k when 'payment' then 'اسم المستفيد مطلوب' else 'اسم المستلم منه مطلوب' end;
  end if;
  if btrim(coalesce(p_data->>'purpose','')) = '' then raise exception 'البيان مطلوب'; end if;
  paid := k = 'payment' and coalesce((p_data->>'paid_now')::boolean, false);

  insert into imp_vouchers(client_ref,kind,serial,voucher_date,amount,party_name,party_phone,method,reference,
                           category,purpose,vehicle_id,driver_id,drivers,notes,status,created_by,paid_by,paid_at,
                           beneficiary_type,beneficiary_staff,cost_bearer)
  values (ref, k,
          nextval(case k when 'payment' then 'public.imp_voucher_payment_seq' else 'public.imp_voucher_receipt_seq' end::regclass),
          coalesce(nullif(p_data->>'voucher_date','')::date, current_date), amt,
          pname, regexp_replace(coalesce(p_data->>'party_phone',''),'\D','','g'),
          coalesce(p_data->>'method','cash'), btrim(coalesce(p_data->>'reference','')),
          btrim(coalesce(p_data->>'category','')), btrim(p_data->>'purpose'), vid, did, drv,
          btrim(coalesce(p_data->>'notes','')),
          case when k = 'receipt' then 'received' when paid then 'paid' else 'issued' end,
          s.username,
          case when paid then s.username end, case when paid then now() end,
          btype, bstaff, bearer)
  returning * into v;
  foreach x in array vids loop
    insert into imp_voucher_vehicles(voucher_id, vehicle_id, pos) values (v.id, x, i);
    i := i + 1;
  end loop;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_'||k,
          jsonb_build_object('no', v.serial, 'amount', v.amount, 'party', v.party_name, 'status', v.status,
                             'beneficiary', v.beneficiary_type, 'bearer', v.cost_bearer,
                             'vehicles', to_jsonb(vids), 'drivers', jsonb_array_length(drv)));
  return public.imp_voucher_json(v);
end $$;

-- ---------- القائمة: سندات المركبة تشمل كل مركبات السند، والبحث يشمل أسماء السائقين ----------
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
      where public.imp_voucher_can_see(s, v)
        and (coalesce(p_kind,'') = '' or v.kind = p_kind)
        and (case coalesce(p_status,'') when '' then v.status <> 'cancelled' when 'all' then true else v.status = p_status end)
        and (p_from is null or v.voucher_date >= p_from)
        and (p_to is null or v.voucher_date <= p_to)
        and (p_vehicle is null or v.vehicle_id = p_vehicle
             or exists (select 1 from imp_voucher_vehicles vv where vv.voucher_id = v.id and vv.vehicle_id = p_vehicle))
        and (p_driver is null or v.driver_id = p_driver or v.drivers @> jsonb_build_array(jsonb_build_object('id', p_driver)))
        and (q = '' or v.party_name ilike '%'||q||'%' or v.purpose ilike '%'||q||'%' or v.category ilike '%'||q||'%'
             or v.notes ilike '%'||q||'%' or v.reference = q
             or (qn <> '' and qn ~ '^\d+$' and v.serial::text = qn and (qk is null or v.kind = qk))
             or (q ~ '^\d{5,}$' and v.party_phone like '%'||q||'%')
             or exists (select 1 from jsonb_array_elements(v.drivers) y
                         where y->>'name' ilike '%'||q||'%' or (q ~ '^\d{5,}$' and y->>'phone' like '%'||q||'%'))
             or exists (select 1 from imp_vehicles x
                         where (x.id = v.vehicle_id or x.id in (select vehicle_id from imp_voucher_vehicles where voucher_id = v.id))
                           and ((qp <> '' and x.plate_key like '%'||qp||'%') or x.impound_no = q))))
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

-- ---------- صفحة توقيع الطرف الآخر: كل المركبات وكل السائقين ----------
create or replace function public.imp_voucher_public(p_sign text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.imp_vouchers; t uuid;
begin
  begin t := p_sign::uuid; exception when others then raise exception 'رابط غير صالح'; end;
  select * into v from imp_vouchers where sign_token = t;
  if not found then raise exception 'رابط غير صالح'; end if;
  return jsonb_build_object(
    'kind', v.kind,
    'no', case v.kind when 'payment' then 'ص-' else 'ق-' end || lpad(v.serial::text, 5, '0'),
    'date', v.voucher_date, 'amount', v.amount, 'party_name', v.party_name,
    'purpose', v.purpose, 'method', v.method, 'reference', v.reference, 'notes', v.notes,
    'status', v.status,
    'vehicle', coalesce(
        (select string_agg(coalesce(nullif(x.plate,''), nullif(x.vin,''), 'ملف '||x.id), '، ' order by vv.pos, vv.vehicle_id)
           from imp_voucher_vehicles vv join imp_vehicles x on x.id = vv.vehicle_id where vv.voucher_id = v.id),
        (select coalesce(nullif(x.plate,''), nullif(x.vin,''), 'ملف '||x.id) from imp_vehicles x where x.id = v.vehicle_id)),
    'drivers', (select string_agg(y->>'name', '، ' order by n) from jsonb_array_elements(v.drivers) with ordinality t2(y, n)),
    'staff_name', coalesce((select nullif(display_name,'') from imp_staff where username = coalesce(v.staff_signed_by, v.paid_by, v.created_by)),
                           coalesce(v.staff_signed_by, v.paid_by, v.created_by)),
    'party_signed', v.party_sig is not null, 'party_signed_at', v.party_signed_at);
end $$;
grant execute on function public.imp_voucher_public(text) to anon, authenticated;

-- ---------- التقرير المالي ----------
create or replace function public.imp_report_finance(p_token text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
        f date := coalesce(p_from, current_date); t date := coalesce(p_to, current_date);
        d1 timestamptz := (coalesce(p_from, current_date)::timestamp) at time zone 'Asia/Riyadh';
        d2 timestamptz := ((coalesce(p_to, current_date) + 1)::timestamp) at time zone 'Asia/Riyadh';
        cash numeric; rec numeric; paid numeric;
begin
  s := public.imp_me(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;

  select coalesce(sum(amount),0) into cash from imp_releases where paid_at >= d1 and paid_at < d2 and state <> 'cancelled';
  select coalesce(sum(amount),0) into rec from imp_vouchers where kind='receipt' and status='received' and voucher_date between f and t;
  select coalesce(sum(amount),0) into paid from imp_vouchers where kind='payment' and status='paid' and voucher_date between f and t;

  return jsonb_build_object(
    'cashier', jsonb_build_object(
      'total', cash,
      'count', (select count(*) from imp_releases where paid_at >= d1 and paid_at < d2 and state <> 'cancelled'),
      'by_method', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select pay_method method, count(*) n, sum(amount) total from imp_releases
          where paid_at >= d1 and paid_at < d2 and state <> 'cancelled' group by pay_method) x),
      'by_day', (select coalesce(jsonb_agg(x order by x.day), '[]') from (
          select (paid_at at time zone 'Asia/Riyadh')::date as day, count(*) n, sum(amount) total from imp_releases
          where paid_at >= d1 and paid_at < d2 and state <> 'cancelled' group by 1) x)),
    'receipts', jsonb_build_object('total', rec,
      'count', (select count(*) from imp_vouchers where kind='receipt' and status='received' and voucher_date between f and t),
      'by_category', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select nullif(category,'') category, count(*) n, sum(amount) total from imp_vouchers
          where kind='receipt' and status='received' and voucher_date between f and t group by 1) x)),
    'payments', jsonb_build_object('total', paid,
      'count', (select count(*) from imp_vouchers where kind='payment' and status='paid' and voucher_date between f and t),
      'issued_total', (select coalesce(sum(amount),0) from imp_vouchers where kind='payment' and status='issued' and voucher_date between f and t),
      'issued_count', (select count(*) from imp_vouchers where kind='payment' and status='issued' and voucher_date between f and t),
      'by_category', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select nullif(category,'') category, count(*) n, sum(amount) total from imp_vouchers
          where kind='payment' and status='paid' and voucher_date between f and t group by 1) x),
      'by_bearer', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select coalesce(cost_bearer,'establishment') bearer, count(*) n, sum(amount) total from imp_vouchers
          where kind='payment' and status='paid' and voucher_date between f and t group by 1) x),
      'by_beneficiary', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select beneficiary_type btype, count(*) n, sum(amount) total from imp_vouchers
          where kind='payment' and status='paid' and voucher_date between f and t group by 1) x),
      'by_method', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select method, count(*) n, sum(amount) total from imp_vouchers
          where kind='payment' and status='paid' and voucher_date between f and t group by 1) x),
      'staff', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          select max(v.beneficiary_staff) username, max(v.party_name) name, bool_and(v.beneficiary_staff is null) manual,
                 count(*) n, sum(v.amount) total from imp_vouchers v
          where v.kind='payment' and v.status='paid' and v.beneficiary_type='internal' and v.voucher_date between f and t
          group by coalesce(v.beneficiary_staff, '~' || lower(btrim(v.party_name)))) x),
      'vehicles', (select coalesce(jsonb_agg(x order by x.total desc), '[]') from (
          -- الأمر المحمّل على أكثر من مركبة يُقسَم مبلغه بالتساوي بينها
          select x.id, max(x.plate) plate, max(x.vin) vin, max(x.impound_no) impound_no, count(*) n,
                 round(sum(v.amount / greatest((select count(*) from imp_voucher_vehicles c where c.voucher_id = v.id), 1)), 2) total
          from imp_vouchers v
          join imp_vehicles x on x.id in (select vv.vehicle_id from imp_voucher_vehicles vv where vv.voucher_id = v.id)
                              or (x.id = v.vehicle_id and not exists (select 1 from imp_voucher_vehicles vv where vv.voucher_id = v.id))
          where v.kind='payment' and v.status='paid' and v.cost_bearer='vehicle' and v.voucher_date between f and t
          group by x.id order by 6 desc limit 30) x)),
    'drivers', (select coalesce(jsonb_agg(x order by x.kind), '[]') from (
          select kind, count(*) n, sum(credit) credit, sum(debit) debit from imp_da_entries
          where status='approved' and entry_date between f and t group by kind) x),
    'net', cash + rec - paid);
end $$;

-- ---------- حذف السائق الخارجي «عدنان» ----------
-- يُحذف السجل نهائياً إن لم يكن مربوطاً بشيء. السندات المربوطة به يبقى اسمه فيها مكتوباً
-- (في drivers) ويُفك ربطها. إن كان مربوطاً بمركبة أو نقل أو حساب سائق أو مستخدم، فلا يُحذف
-- (حتى لا تضيع تلك البيانات) بل يُعطَّل فيختفي من كل قوائم السائقين.
do $$
declare d record; refs int;
begin
  for d in select * from public.imp_drivers where kind = 'external' and btrim(name) like '%عدنان%' loop
    update public.imp_vouchers v
       set drivers = case when v.drivers @> jsonb_build_array(jsonb_build_object('id', d.id))
                          then (select coalesce(jsonb_agg(case when (y->>'id')::bigint = d.id then y || '{"id":null}'::jsonb else y end order by n), '[]')
                                  from jsonb_array_elements(v.drivers) with ordinality t(y, n))
                          else v.drivers || jsonb_build_array(jsonb_build_object('id',null,'kind','external','name',d.name,'phone',d.phone)) end,
           driver_id = null
     where v.driver_id = d.id or v.drivers @> jsonb_build_array(jsonb_build_object('id', d.id));
    select (select count(*) from public.imp_vehicles where driver_id = d.id)
         + (select count(*) from public.imp_movements where driver_id = d.id)
         + (select count(*) from public.imp_staff where driver_id = d.id)
         + (select count(*) from public.imp_da_entries where driver_id = d.id) into refs;
    if refs = 0 then
      delete from public.imp_drivers where id = d.id;
      raise notice 'حُذف السائق الخارجي % (رقم %)', d.name, d.id;
    else
      update public.imp_drivers set active = false where id = d.id;
      raise notice 'السائق % (رقم %) مربوط بـ % سجل (مركبات/نقل/حسابات)، فعُطِّل وأُخفي من القوائم بدل الحذف', d.name, d.id, refs;
    end if;
  end loop;
end $$;

-- للتحقق: لا يظهر «عدنان» هنا إلا إذا عُطِّل بدل الحذف (active = false)
select id, kind, name, phone, active from public.imp_drivers where name like '%عدنان%';
