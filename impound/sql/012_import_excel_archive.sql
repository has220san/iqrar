-- =====================================================================
-- يضيف الأرشيف القديم (سيارات خرجت سابقاً) إلى النظام كملفات «أرشيف قديم» مغلقة (الحالة 7).
-- لا يعدّل أي سيارة موجودة. آمن لإعادة التنفيذ:
--   - لا يكرر صفاً سبق استيراده (legacy_row)
--   - يتخطى أي سيارة موجودة في النظام بنفس اللوحة (أو الشاص) ونفس تاريخ الدخول
-- قبل التنفيذ: 011_excel_archive_table.sql ثم استيراد ملفات CSV.
-- =====================================================================
with src as (
  select a.*,
         coalesce(nullif(public.imp_norm_plate(a.plate),''),
                  case when public.imp_norm_vin(a.vin) <> '' then 'VIN:' || public.imp_norm_vin(a.vin) end,
                  'ARCHIVE:' || a.legacy_row) as pkey,
         public.imp_norm_vin(a.vin) as vn,
         nullif(a.entry_date,'')::date as en,
         nullif(a.exit_date,'')::date  as ex
  from public.excel_archive_import a
)
insert into public.imp_vehicles(
  impound_no, plate, plate_key, vin, vin_nonstandard, make_model, color, model_year, vehicle_class,
  officer_name, source_place, site, status, notes, entry_at, exit_at, created_by, reviewed_by, reviewed_at,
  legacy_row, legacy)
select
  coalesce(s.impound_no,''), coalesce(s.plate,''), s.pkey, s.vn,
  s.vn <> '' and not public.imp_vin_ok(s.vn),
  coalesce(s.make_model,''), coalesce(s.color,''), nullif(s.model_year,'')::int, coalesce(s.vehicle_class,''),
  coalesce(s.officer_name,''), coalesce(s.source_place,''),
  'archive', 7, coalesce(s.notes,''), s.en, s.ex,
  'excel-archive', 'excel-archive', now(),
  s.legacy_row::int,
  s.raw::jsonb || jsonb_build_object('source','excel-archive')
from src s
where not exists (select 1 from public.imp_vehicles v where v.legacy_row = s.legacy_row::int)
  and not exists (select 1 from public.imp_vehicles v
                  where v.plate_key = s.pkey and s.en is not null and v.entry_at::date = s.en);

-- النتيجة
select (select count(*) from public.excel_archive_import) as rows_in_csv,
       (select count(*) from public.imp_vehicles where created_by = 'excel-archive') as archive_added,
       (select count(*) from public.excel_archive_import a
          where not exists (select 1 from public.imp_vehicles v where v.legacy_row = a.legacy_row::int)) as skipped_already_in_system;
-- بعد التأكد من النتيجة يمكن حذف الجدول المؤقت:
-- drop table public.excel_archive_import;
