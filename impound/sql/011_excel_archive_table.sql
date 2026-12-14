-- =====================================================================
-- جدول مؤقت لاستيراد الأرشيف القديم من «ارشيف حجز الصميل.xlsx»
-- (أوراق: ارشفة المعتمد، جميع الاحواش، ارشيف البرنامج)
-- الخطوات:
--   1) نفّذ هذا الملف في SQL Editor
--   2) Table Editor ← excel_archive_import ← Insert ← Import data from CSV
--      واستورد ملفات archive_*.csv واحداً بعد الآخر
--   3) نفّذ 012_import_excel_archive.sql
-- كل الأعمدة نصية حتى يقبل الاستيراد الخلايا الفارغة. التواريخ الهجرية حُوّلت مسبقاً إلى ميلادي.
-- =====================================================================
create table if not exists public.excel_archive_import (
  legacy_row     text primary key,   -- 1,000,000+الصف = ارشفة المعتمد، 2,000,000+ = جميع الاحواش، 3,000,000+ = ارشيف البرنامج
  impound_no     text,
  plate          text,
  vin            text,
  make_model     text,
  color          text,
  model_year     text,
  vehicle_class  text,
  officer_name   text,
  source_place   text,
  notes          text,
  entry_date     text,
  exit_date      text,
  raw            text                -- الصف الأصلي كاملاً (JSON)
);
alter table public.excel_archive_import enable row level security;
