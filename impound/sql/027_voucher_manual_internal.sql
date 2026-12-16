-- =====================================================================
-- أمر الصرف: المستفيد الداخلي بإدخال يدوي
-- يُنفَّذ في Supabase → SQL Editor بعد 026. آمن لإعادة التنفيذ.
--
-- - المستفيد الداخلي يُختار من قائمة الموظفين كما هو، أو يُكتب اسمه وجواله يدوياً
--   (لشخص ليس في قائمة الموظفين). في اليدوي: beneficiary_staff فارغ والاسم في party_name.
-- - الجوال المحفوظ يظهر تلقائياً في خانة إرسال رابط التوقيع بالواتساب.
-- - تقرير «المصروف للموظفين» يجمع اليدوي حسب الاسم بدل جمعه كله في سطر واحد.
-- =====================================================================

create or replace function public.imp_voucher_save(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers; k text := p_data->>'kind';
        amt numeric; vid bigint; did bigint; ref uuid; paid boolean;
        btype text; bstaff text; bearer text; pname text; st public.imp_staff;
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

  vid := nullif(p_data->>'vehicle_id','')::bigint;
  if vid is not null and not exists (select 1 from imp_vehicles where id = vid) then raise exception 'ملف المركبة غير موجود'; end if;
  did := nullif(p_data->>'driver_id','')::bigint;
  if did is not null and not exists (select 1 from imp_drivers where id = did) then raise exception 'السائق غير موجود'; end if;

  pname := btrim(coalesce(p_data->>'party_name',''));
  btype := 'external';
  if k = 'payment' then
    btype := coalesce(nullif(p_data->>'beneficiary_type',''), 'external');
    if btype not in ('internal','external') then raise exception 'نوع المستفيد غير معروف'; end if;
    if btype = 'internal' then
      bstaff := nullif(lower(btrim(coalesce(p_data->>'beneficiary_staff',''))), '');
      if bstaff is not null then
        -- من قائمة الموظفين
        select * into st from imp_staff where username = bstaff and active;
        if not found then raise exception 'اختر الموظف المستفيد من القائمة'; end if;
        pname := coalesce(nullif(st.display_name,''), st.username);
      elsif pname = '' then
        -- إدخال يدوي: الاسم مكتوب في party_name (والجوال في party_phone)
        raise exception 'اختر الموظف من القائمة أو اكتب اسم المستفيد الداخلي';
      end if;
    end if;
    bearer := coalesce(nullif(p_data->>'cost_bearer',''), 'establishment');
    if bearer not in ('vehicle','establishment') then raise exception 'جهة التحمّل غير معروفة'; end if;
    if bearer = 'vehicle' and vid is null then raise exception 'اختر المركبة التي يُحمَّل عليها المبلغ'; end if;
    if bearer = 'establishment' then vid := null; end if;
  end if;
  if pname = '' then
    raise exception '%', case k when 'payment' then 'اسم المستفيد مطلوب' else 'اسم المستلم منه مطلوب' end;
  end if;
  if btrim(coalesce(p_data->>'purpose','')) = '' then raise exception 'البيان مطلوب'; end if;
  paid := k = 'payment' and coalesce((p_data->>'paid_now')::boolean, false);

  insert into imp_vouchers(client_ref,kind,serial,voucher_date,amount,party_name,party_phone,method,reference,
                           category,purpose,vehicle_id,driver_id,notes,status,created_by,paid_by,paid_at,
                           beneficiary_type,beneficiary_staff,cost_bearer)
  values (ref, k,
          nextval(case k when 'payment' then 'public.imp_voucher_payment_seq' else 'public.imp_voucher_receipt_seq' end::regclass),
          coalesce(nullif(p_data->>'voucher_date','')::date, current_date), amt,
          pname, regexp_replace(coalesce(p_data->>'party_phone',''),'\D','','g'),
          coalesce(p_data->>'method','cash'), btrim(coalesce(p_data->>'reference','')),
          btrim(coalesce(p_data->>'category','')), btrim(p_data->>'purpose'), vid, did,
          btrim(coalesce(p_data->>'notes','')),
          case when k = 'receipt' then 'received' when paid then 'paid' else 'issued' end,
          s.username,
          case when paid then s.username end, case when paid then now() end,
          btype, bstaff, bearer)
  returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_'||k,
          jsonb_build_object('no', v.serial, 'amount', v.amount, 'party', v.party_name, 'status', v.status,
                             'beneficiary', v.beneficiary_type, 'bearer', v.cost_bearer));
  return public.imp_voucher_json(v);
end $$;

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
          select x.id, max(x.plate) plate, max(x.vin) vin, max(x.impound_no) impound_no, count(*) n, sum(v.amount) total
          from imp_vouchers v join imp_vehicles x on x.id = v.vehicle_id
          where v.kind='payment' and v.status='paid' and v.cost_bearer='vehicle' and v.voucher_date between f and t
          group by x.id order by sum(v.amount) desc limit 30) x)),
    'drivers', (select coalesce(jsonb_agg(x order by x.kind), '[]') from (
          select kind, count(*) n, sum(credit) credit, sum(debit) debit from imp_da_entries
          where status='approved' and entry_date between f and t group by kind) x),
    'net', cash + rec - paid);
end $$;
