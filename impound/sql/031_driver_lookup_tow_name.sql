-- =====================================================================
-- نظام إيواء المركبات — «استعلام مركبة» للسائق: مركبات تحديث الإكسل 2026-12-15
-- يُنفَّذ في Supabase → SQL Editor بعد 030. آمن لإعادة التنفيذ.
--
-- المشكلة: المركبات التي أُضيفت من تحديث الإكسل (013) حُفظ فيها اسم السائق
-- تحت «سواق الونش او السطحة» فقط، بدون الحقل tow_driver الذي يقرأ منه النظام.
-- لذلك لم تظهر للسائق (مثل د ل ب 9995 باسم احمدين)، ولا يظهر «سائق الونش» في ملفها.
-- الحل: نسخ الاسم إلى tow_driver لكل مركبة ينقصها. لا يغيّر شيئاً آخر.
-- =====================================================================

-- قبل: عدد المركبات التي ينقصها الحقل
select count(*) as "مركبات ينقصها اسم سائق الونش"
from public.imp_vehicles
where coalesce(btrim(legacy->>'tow_driver'), '') = ''
  and coalesce(btrim(legacy->>'سواق الونش او السطحة'), '') <> '';

update public.imp_vehicles
   set legacy = legacy || jsonb_build_object('tow_driver', btrim(legacy->>'سواق الونش او السطحة'))
 where coalesce(btrim(legacy->>'tow_driver'), '') = ''
   and coalesce(btrim(legacy->>'سواق الونش او السطحة'), '') <> '';

analyze public.imp_vehicles;

-- فحص: المركبة د ل ب 9995 (إيواء 92260) وسائقها
select id as "ملف", plate as "اللوحة", impound_no as "الإيواء", legacy->>'tow_driver' as "سائق الونش"
from public.imp_vehicles where impound_no = '92260';

-- فحص: عدد المركبات لكل سائق له حساب دخول (بعد الإصلاح)
select s.username as "اسم الدخول", d.name as "السائق",
       (select count(*) from (
          select id from public.imp_vehicles where driver_id = d.id
          union
          select id from public.imp_vehicles where driver_id is null
            and public.imp_name_key(legacy->>'tow_driver') = any(public.imp_driver_keys(d))) t) as "مركباته"
from public.imp_staff s join public.imp_drivers d on d.id = s.driver_id
where s.role = 'driver' order by 3 desc;
