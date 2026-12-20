-- =====================================================================
-- نظام إيواء المركبات — تسريع «الاستعلام الشامل» وبحث السندات
-- يُنفَّذ في Supabase → SQL Editor بعد 053. آمن لإعادة التنفيذ ولا يغيّر أي بيانات.
--
-- المشكلة: البحث برقم (مثل 8052) في الاستعلام الشامل يتوقف برسالة
-- canceling statement due to statement timeout.
-- السبب: بحث السندات (imp_voucher_list من 034) كان يفحص لكل سند جدول المركبات كاملاً
-- (بما فيه آلاف مركبات الأرشيف) ليعرف هل مركبة السند تطابق اللوحة أو رقم الإيواء،
-- لأن الشرط «مركبة السند أو إحدى مركباته» يمنع استخدام الفهرس.
-- أي: عدد السندات × عدد المركبات، فيتجاوز مهلة الاستعلام.
-- الحل: تُستخرج المركبات المطابقة مرة واحدة، ثم السندات المرتبطة بها عبر الفهارس،
-- ويُطابَق كل سند بقائمة جاهزة. النتيجة نفسها تماماً كما في 034 (نفس الحقول والقواعد والترتيب).
-- (تجربة على ٣٠ ألف مركبة و٣ آلاف سند: من ٦٫٥ ثانية إلى ٦ أجزاء من الثانية.)
-- =====================================================================

create index if not exists imp_voucher_vehicles_vehicle on public.imp_voucher_vehicles(vehicle_id);
create index if not exists imp_vouchers_vehicle on public.imp_vouchers(vehicle_id) where vehicle_id is not null;
analyze public.imp_vouchers;
analyze public.imp_voucher_vehicles;

create or replace function public.imp_voucher_list(p_token text, p_kind text default '', p_status text default '',
    p_from date default null, p_to date default null, p_q text default '',
    p_vehicle bigint default null, p_driver bigint default null, p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qp text := public.imp_norm_plate(p_q);
        qn text := regexp_replace(btrim(coalesce(p_q,'')), '^[^0-9]*0*', '');
        qk text := case when btrim(coalesce(p_q,'')) ~ '^ص' then 'payment' when btrim(coalesce(p_q,'')) ~ '^ق' then 'receipt' end;
        mv bigint[] := '{}';   -- السندات المرتبطة بمركبة تطابق اللوحة أو رقم الإيواء
begin
  s := public.imp_me(p_token);

  -- المركبات المطابقة مرة واحدة، ثم سنداتها (المركبة الأساسية أو ضمن مركبات السند)
  if q <> '' then
    with x as (select id from imp_vehicles
               where (qp <> '' and plate_key like '%'||qp||'%') or impound_no = q)
    select coalesce(array_agg(distinct t.id), '{}') into mv from (
      select v.id from imp_vouchers v where v.vehicle_id in (select id from x)
      union
      select vv.voucher_id from imp_voucher_vehicles vv where vv.vehicle_id in (select id from x)) t;
  end if;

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
        and (q = '' or v.id = any(mv)
             or v.party_name ilike '%'||q||'%' or v.purpose ilike '%'||q||'%' or v.category ilike '%'||q||'%'
             or v.notes ilike '%'||q||'%' or v.reference = q
             or (qn <> '' and qn ~ '^\d+$' and v.serial::text = qn and (qk is null or v.kind = qk))
             or (q ~ '^\d{5,}$' and v.party_phone like '%'||q||'%')
             or exists (select 1 from jsonb_array_elements(v.drivers) y
                         where y->>'name' ilike '%'||q||'%' or (q ~ '^\d{5,}$' and y->>'phone' like '%'||q||'%'))))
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
