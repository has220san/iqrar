-- =====================================================================
-- نظام إيواء المركبات — السائق يطلب أجرة المركبة مرة واحدة فقط
-- يُنفَّذ في Supabase → SQL Editor بعد 009 و 021. آمن لإعادة التنفيذ، ولا يغيّر أي قيد مسجّل.
-- لا يهم ترتيبه مع 064: المنع على الجدول نفسه، وليس داخل imp_da_submit.
--
-- 1) إذا كان للسائق مشوار مسجّل للمركبة (بانتظار المراجعة أو معتمد، سجّله هو أو المحاسب) يُرفض طلبه الثاني.
-- 2) المشوار المرفوض أو المحذوف لا يُحسب، فيستطيع السائق إعادة الطلب بعد التصحيح.
-- 3) إذا خرجت المركبة ثم دخلت الحجز من جديد (ملف إيواء جديد) فلها طلب جديد.
-- 4) المنع لكل سائق على حدة: سائق آخر نقل المركبة نفسها يطلب أجرته.
-- 5) المحاسب والمدير لا يشملهما المنع: يسجّلان مشواراً إضافياً مستحقاً من كشف السائق.
-- =====================================================================

-- اللوحة للمقارنة: الحروف ثم الأرقام، بلا مسافات ولا اختلاف في الترتيب أو نوع الأرقام
-- («ر و ا 4071» = «روا4071» = «٤٠٧١ ر و ا»). بلا أرقام = '' (لا تُقارن)
create or replace function public.imp_trip_key(p_plate text) returns text
language sql immutable set search_path = public as $$
  select case when k ~ '[0-9]' then regexp_replace(k, '[0-9]', '', 'g') || regexp_replace(k, '[^0-9]', '', 'g') else '' end
  from (select regexp_replace(translate(upper(public.imp_norm_plate(p_plate)), '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'),
                              '[^0-9A-Zء-غف-ي]', '', 'g') k) t
$$;

create index if not exists imp_vehicles_trip_key on public.imp_vehicles (public.imp_trip_key(plate_key));

-- المشوار السابق لهذا السائق على المركبة نفسها (إن وُجد)
create or replace function public.imp_da_trip_prior(p_driver bigint, p_plate text) returns public.imp_da_entries
language plpgsql stable security definer set search_path = public as $$
declare k text := public.imp_trip_key(p_plate); digits_only boolean; v public.imp_vehicles; d0 date; e public.imp_da_entries;
begin
  if k = '' then return null; end if;
  digits_only := k ~ '^[0-9]+$';
  -- آخر دخول للمركبة: ما قبله إيواء سابق لا يمنع
  select * into v from imp_vehicles where imp_trip_key(plate_key) = k order by id desc limit 1;
  d0 := (v.entry_at at time zone 'Asia/Riyadh')::date - 3;  -- المشوار قد يُسجَّل قبل تسجيل الدخول بأيام

  select x.* into e from imp_da_entries x
   where x.driver_id = p_driver and x.kind = 'trip' and x.status <> 'rejected' and x.plate <> ''
     and (imp_trip_key(x.plate) = k
          -- كُتبت الأرقام وحدها، والسائق طلب من قبل لوحة بالأرقام نفسها
          or (digits_only and regexp_replace(imp_trip_key(x.plate), '[^0-9]', '', 'g') = k))
     and (d0 is null
          or (x.source = 'app' and x.vehicle_id = v.id)
          or case when x.source = 'app' then greatest(x.entry_date, (x.created_at at time zone 'Asia/Riyadh')::date)
                  else x.entry_date end >= d0)
   order by x.id desc limit 1;
  return e;
end $$;
revoke all on function public.imp_da_trip_prior(bigint, text) from public, anon, authenticated;

create or replace function public.imp_da_trip_prior_msg(e public.imp_da_entries, p_plate text) returns text
language sql stable set search_path = public as $$
  select case when public.imp_trip_key(p_plate) = public.imp_trip_key(e.plate)
              then 'أجرة هذه المركبة مسجّلة لك من قبل، والطلب مرة واحدة فقط'
              else 'سبق أن طلبت أجرة مركبة بالأرقام نفسها. إذا كانت مركبة أخرى فاكتب اللوحة كاملة بالحروف' end
      || ' (قيد رقم ' || e.id || '، لوحة ' || e.plate || '، بتاريخ ' || to_char(e.entry_date, 'YYYY-MM-DD') || '، '
      || case e.status when 'pending' then 'بانتظار المراجعة' else 'معتمد' end || ')'
$$;
revoke all on function public.imp_da_trip_prior_msg(public.imp_da_entries, text) from public, anon, authenticated;

-- ---------- المنع عند التسجيل ----------
-- طلب السائق يدخل بحالة pending، وما يسجّله المحاسب أو المدير يدخل معتمداً فلا يشمله المنع
create or replace function public.imp_da_trip_once() returns trigger
language plpgsql security definer set search_path = public as $$
declare e public.imp_da_entries;
begin
  if imp_trip_key(new.plate) = '' then return new; end if;
  -- طلبان في اللحظة نفسها من السائق: الثاني ينتظر الأول ثم يُرفض
  perform pg_advisory_xact_lock(hashtext('imp_da_trip_once'), new.driver_id::int);
  e := imp_da_trip_prior(new.driver_id, new.plate);
  if e.id is not null then raise exception '%', imp_da_trip_prior_msg(e, new.plate); end if;
  return new;
end $$;
revoke all on function public.imp_da_trip_once() from public, anon, authenticated;

drop trigger if exists imp_da_trip_once on public.imp_da_entries;
create trigger imp_da_trip_once before insert on public.imp_da_entries
  for each row when (new.kind = 'trip' and new.status = 'pending' and new.source = 'app')
  execute function public.imp_da_trip_once();

-- ---------- تنبيه السائق فور كتابة اللوحة، قبل الحفظ ----------
create or replace function public.imp_da_trip_check(p_token text, p_plate text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries;
begin
  s := public.imp_me_any(p_token);
  if s.role in ('manager','accountant') then return jsonb_build_object('message', ''); end if;
  e := public.imp_da_trip_prior(public.imp_da_driver_for(s, null), p_plate);
  return jsonb_build_object('message', case when e.id is null then '' else public.imp_da_trip_prior_msg(e, p_plate) end);
end $$;

-- ---------- النتيجة: طلبات مكررة سابقة ما زالت بانتظار المراجعة (للاطلاع، لم يُغيَّر شيء) ----------
select d.name as "السائق", max(e.plate) as "اللوحة", count(*) as "عدد المشاوير",
       count(*) filter (where e.status = 'pending') as "بانتظار المراجعة",
       string_agg(e.id || ' (' || e.entry_date || ')', '، ' order by e.id) as "أرقام القيود"
from public.imp_da_entries e join public.imp_drivers d on d.id = e.driver_id
where e.kind = 'trip' and e.status <> 'rejected' and public.imp_trip_key(e.plate) <> ''
group by d.id, d.name, public.imp_trip_key(e.plate)
having count(*) > 1 and count(*) filter (where e.status = 'pending') > 0
order by d.name;
