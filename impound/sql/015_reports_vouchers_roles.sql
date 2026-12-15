-- =====================================================================
-- نظام إيواء المركبات — التقارير، وتوسيع أوامر الصرف، والصلاحيات
-- يُنفَّذ في Supabase → SQL Editor بعد 005_vouchers.sql (وبعد 008 و 009 و 010).
-- آمن لإعادة التنفيذ. إذا أعدت تنفيذ 001 أو 005 فنفّذ هذا الملف بعدهما
-- (يعيد تعريف imp_vehicle و imp_list و imp_voucher_save).
--
-- 1) التقارير: تقرير المركبات (المكتب) وتقرير مالي (المحاسب والمدير فقط).
--    أرشيف المركبات التي خرجت يظهر للمحاسب والمدير فقط.
-- 2) أمر الصرف: المستفيد داخلي (موظف من القائمة) أو خارجي (اسم يُكتب)،
--    والتحمّل على مركبة (تُختار) أو على المنشأة.
-- 3) الاستعلام الشامل للمحاسب والمدير: مركبات + سندات + فواتير الصندوق + سائقون.
-- 4) الاستقبال: يرى المركبات الموجودة داخل الحجز فقط، وبدون صور
--    (يُمنع في الخادم، ودالة الصور impound-files ترفض طلب العرض من الاستقبال).
-- =====================================================================

-- ---------- 2) أعمدة أمر الصرف الجديدة ----------
alter table public.imp_vouchers add column if not exists beneficiary_type  text not null default 'external';
alter table public.imp_vouchers add column if not exists beneficiary_staff text references public.imp_staff(username);
alter table public.imp_vouchers add column if not exists cost_bearer       text;
alter table public.imp_vouchers drop constraint if exists imp_vouchers_beneficiary_type_check;
alter table public.imp_vouchers add constraint imp_vouchers_beneficiary_type_check check (beneficiary_type in ('internal','external'));
alter table public.imp_vouchers drop constraint if exists imp_vouchers_cost_bearer_check;
alter table public.imp_vouchers add constraint imp_vouchers_cost_bearer_check check (cost_bearer is null or cost_bearer in ('vehicle','establishment'));

-- أوامر الصرف السابقة: على المركبة إن كانت مربوطة بمركبة، وإلا على المنشأة
update public.imp_vouchers set cost_bearer = case when vehicle_id is not null then 'vehicle' else 'establishment' end
 where kind = 'payment' and cost_bearer is null;

-- قائمة الموظفين لاختيار المستفيد الداخلي (المحاسب والمدير)
create or replace function public.imp_staff_pick(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return (select coalesce(jsonb_agg(jsonb_build_object('username', username,
            'name', coalesce(nullif(display_name,''), username), 'role', role)
            order by coalesce(nullif(display_name,''), username)), '[]')
          from imp_staff where active);
end $$;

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

-- ---------- إصدار سند (يعيد تعريف دالة 005) ----------
-- p_data: kind, client_ref, voucher_date, amount, party_name, party_phone, method, reference,
--         category, purpose, vehicle_id, driver_id, notes, paid_now،
--         ولأمر الصرف: beneficiary_type (internal|external), beneficiary_staff (اسم دخول الموظف),
--                      cost_bearer (vehicle|establishment)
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
      bstaff := lower(btrim(coalesce(p_data->>'beneficiary_staff','')));
      select * into st from imp_staff where username = bstaff and active;
      if not found then raise exception 'اختر الموظف المستفيد من القائمة'; end if;
      pname := coalesce(nullif(st.display_name,''), st.username);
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

-- ---------- 4) ملف المركبة: الاستقبال يرى الموجودة فقط وبدون صور ----------
create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; nophotos boolean;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vehicles where id=p_id;
  if not found then raise exception 'الملف غير موجود'; end if;
  if s.role in ('guard','dhahban') and not public.imp_can_site(s,v.site)
     and not exists (select 1 from imp_movements m where m.vehicle_id=v.id and m.state='in_transit' and public.imp_can_site(s,m.to_site)) then
    raise exception 'NOT_ALLOWED';
  end if;
  if s.role = 'reception' and (v.status = 7 or v.site = 'archive') then
    raise exception 'هذه المركبة ليست داخل الحجز';
  end if;
  nophotos := s.role = 'reception';
  return to_jsonb(v) - 'legacy' || jsonb_build_object(
    'legacy_notes', case when v.legacy is null then null else jsonb_strip_nulls(jsonb_build_object(
        'سبب الحجز',nullif(v.legacy->>'impound_reason',''),'الجهة',nullif(v.legacy->>'authority',''),
        'القسم',nullif(v.legacy->>'department',''),'رقم القضية',nullif(v.legacy->>'case_no',''),
        'المربع',nullif(v.legacy->>'bay',''),'ملاحظات',nullif(v.legacy->>'notes',''),
        'المالك',nullif(v.legacy->>'owner_name',''),'جوال المالك',nullif(v.legacy->>'owner_phone',''),
        'المفتاح',nullif(v.legacy->>'has_key',''),'سائق الونش',nullif(v.legacy->>'tow_driver',''),
        'ملاحظات الاستيراد',nullif(v.legacy->>'issues',''))) end,
    'site_name',(select name from imp_sites where code=v.site),
    'driver',(select to_jsonb(d) from (select id,kind,name,phone from imp_drivers where id=v.driver_id) d),
    'photos_hidden', nophotos,
    'photos', case when nophotos then '[]'::jsonb else
              (select coalesce(jsonb_agg(to_jsonb(ph) - 'vehicle_id' order by ph.id),'[]')
               from imp_photos ph where ph.vehicle_id=v.id) end,
    'movements',(select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'from',f.name,'to',t.name,'to_site',m.to_site,'state',m.state,
               'sent_by',m.sent_by,'sent_at',m.sent_at,'received_by',m.received_by,'received_at',m.received_at,
               'driver',(select name from imp_drivers where id=m.driver_id)) order by m.id),'[]')
              from imp_movements m join imp_sites f on f.code=m.from_site join imp_sites t on t.code=m.to_site where m.vehicle_id=v.id),
    -- مرات الدخول السابقة تشمل ملفات خرجت، فلا تُعرض للاستقبال
    'history', case when s.role = 'reception' then '[]'::jsonb else
              (select coalesce(jsonb_agg(jsonb_build_object('id',id,'entry_at',entry_at,'exit_at',exit_at,'status',status,'site',site) order by id desc),'[]')
               from imp_vehicles where plate_key=v.plate_key and id<>v.id and v.plate_key not like 'LEGACY:%') end,
    'audit',(select coalesce(jsonb_agg(jsonb_build_object('username',username,'action',action,'changes',changes,'at',at) order by id),'[]')
              from imp_audit where vehicle_id=v.id));
end $$;

-- ---------- القوائم والبحث: الاستقبال لا يرى ما خرج ولا الأرشيف ----------
create or replace function public.imp_list(p_token text, p_site text default '', p_status int default 0,
                                           p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qp text := public.imp_norm_plate(p_q); qv text := public.imp_norm_vin(p_q);
begin
  s := public.imp_me(p_token);
  return (select coalesce(jsonb_agg(r),'[]') from (
    select v.id, v.impound_no, v.plate, v.vin, v.make_model, v.color, v.status, v.site, st.name site_name,
           v.entry_at, v.exit_at, v.officer_name, v.has_belongings, v.legacy_row,
           (v.legacy->>'needs_review') = 'true' as legacy_review
    from imp_vehicles v join imp_sites st on st.code=v.site
    where (p_site = '' or v.site = p_site)
      and (s.role not in ('guard','dhahban') or public.imp_can_site(s,v.site))
      and (s.role <> 'reception' or (v.status <> 7 and v.site <> 'archive'))
      and (case when p_status = 0 then public.imp_counted(v.status) when p_status = -1 then true else v.status = p_status end)
      and (q = '' or v.impound_no = q or (qp<>'' and v.plate_key like '%'||qp||'%') or (qv<>'' and v.vin like '%'||qv||'%')
           or v.officer_name ilike '%'||q||'%' or v.id::text = q)
    order by v.status=1 desc, v.id desc
    limit least(greatest(p_limit,1),300) offset greatest(p_offset,0)) r);
end $$;

-- ---------- 1) تقرير المركبات ----------
-- للمدير والمحاسب ومدخل البيانات والاستقبال. أرقام الخروج والأرشيف للمحاسب والمدير فقط.
create or replace function public.imp_report_vehicles(p_token text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; arc boolean;
        d1 timestamptz := (coalesce(p_from, current_date)::timestamp) at time zone 'Asia/Riyadh';
        d2 timestamptz := ((coalesce(p_to, current_date) + 1)::timestamp) at time zone 'Asia/Riyadh';
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant', 'data_entry', 'reception');
  arc := s.role in ('manager','accountant');
  return jsonb_build_object(
    'archive_access', arc,
    'inside', (select count(*) from imp_vehicles where public.imp_counted(status) and site <> 'archive'),
    'in_transit', (select count(*) from imp_vehicles where status = 3),
    'entered', (select count(*) from imp_vehicles where entry_at >= d1 and entry_at < d2 and site <> 'archive'),
    'exited', case when arc then (select count(*) from imp_vehicles where status = 7 and exit_at >= d1 and exit_at < d2) end,
    'avg_stay', case when arc then (select round(avg(extract(epoch from (exit_at - entry_at))/86400)::numeric, 1)
                  from imp_vehicles where status = 7 and exit_at >= d1 and exit_at < d2 and entry_at is not null) end,
    'sites', (select coalesce(jsonb_agg(x order by x.sort), '[]') from (
        select st.sort, st.code, st.name, st.active,
          (select count(*) from imp_vehicles v where v.site=st.code and public.imp_counted(v.status)) inside,
          (select count(*) from imp_vehicles v where v.site=st.code and public.imp_counted(v.status) and v.entry_at < now() - interval '30 days') over30,
          (select count(*) from imp_vehicles v where v.site=st.code and v.entry_at >= d1 and v.entry_at < d2) entered,
          case when arc then (select count(*) from imp_vehicles v where v.site=st.code and v.status=7 and v.exit_at >= d1 and v.exit_at < d2) end exited
        from imp_sites st where st.code <> 'archive'
          and (st.active or exists (select 1 from imp_vehicles v where v.site=st.code and public.imp_counted(v.status)))) x),
    'by_status', (select coalesce(jsonb_object_agg(status, n), '{}') from (
        select status, count(*) n from imp_vehicles
        where site <> 'archive' and (status <> 7 or (arc and exit_at >= d1 and exit_at < d2)) group by status) x),
    'by_day', (select coalesce(jsonb_agg(x order by x.day), '[]') from (
        select u.day, sum(e)::int entered, case when arc then sum(o)::int end exited from (
          select (entry_at at time zone 'Asia/Riyadh')::date as day, 1 e, 0 o from imp_vehicles
           where entry_at >= d1 and entry_at < d2 and site <> 'archive'
          union all
          select (exit_at at time zone 'Asia/Riyadh')::date, 0, 1 from imp_vehicles
           where arc and status = 7 and exit_at >= d1 and exit_at < d2) u group by u.day) x),
    'oldest', (select coalesce(jsonb_agg(x), '[]') from (
        select v.id, v.plate, v.vin, v.impound_no, v.make_model, st.name site_name, v.entry_at,
               floor(extract(epoch from (now() - v.entry_at))/86400)::int days
        from imp_vehicles v join imp_sites st on st.code = v.site
        where public.imp_counted(v.status) and v.entry_at is not null and v.site <> 'archive'
        order by v.entry_at limit 20) x),
    'archive', case when arc then jsonb_build_object(
        'total_exited', (select count(*) from imp_vehicles where status = 7),
        'old_archive', (select count(*) from imp_vehicles where site = 'archive'),
        'exits', (select coalesce(jsonb_agg(x order by x.exit_at desc), '[]') from (
            select v.id, v.plate, v.vin, v.impound_no, v.make_model, st.name site_name, v.entry_at, v.exit_at,
                   case when v.entry_at is not null then floor(extract(epoch from (v.exit_at - v.entry_at))/86400)::int end days,
                   (select r.amount from imp_releases r where r.vehicle_id = v.id and r.state <> 'cancelled' and r.paid_at is not null
                     order by r.id desc limit 1) paid
            from imp_vehicles v join imp_sites st on st.code = v.site
            where v.status = 7 and v.exit_at >= d1 and v.exit_at < d2
            order by v.exit_at desc limit 300) x)) end);
end $$;

-- ---------- 1) التقرير المالي (المحاسب والمدير فقط) ----------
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
          select v.beneficiary_staff username, max(v.party_name) name, count(*) n, sum(v.amount) total from imp_vouchers v
          where v.kind='payment' and v.status='paid' and v.beneficiary_type='internal' and v.voucher_date between f and t
          group by v.beneficiary_staff) x),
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

-- ---------- 3) الاستعلام الشامل (المحاسب والمدير) ----------
create or replace function public.imp_search_all(p_token text, p_q text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qd text := regexp_replace(coalesce(p_q,''),'\D','','g');
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if q = '' then return jsonb_build_object('vehicles','[]'::jsonb,'vouchers','[]'::jsonb,'invoices','[]'::jsonb,'drivers','[]'::jsonb); end if;
  return jsonb_build_object(
    'vehicles', public.imp_list(p_token, '', -1, q, 50, 0),
    'vouchers', public.imp_voucher_list(p_token, '', 'all', null, null, q, null, null, 50, 0)->'rows',
    'invoices', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.id desc), '[]') from (
        select * from imp_releases r
        where r.nq_invoice_no ilike '%'||q||'%' or r.customer_name ilike '%'||q||'%'
           or (length(qd) >= 5 and r.customer_phone like '%'||qd||'%')
           or r.exit_code = q
           or (qd <> '' and q ~* '^(imp-?)?\d+$' and r.invoice_no::text = ltrim(qd,'0'))
        order by r.id desc limit 30) r),
    'drivers', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'phone',phone,'kind',kind) order by name), '[]') from (
        select * from imp_drivers where name ilike '%'||q||'%' or (length(qd) >= 5 and phone like '%'||qd||'%') limit 20) d));
end $$;
