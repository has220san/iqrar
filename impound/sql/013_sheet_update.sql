-- =====================================================================
-- تحديث النظام من ملف الإكسل الحالي «استعلام حجز الصميل.xlsx» (ورقة «استعلام معتمد الصميل»)
-- يُنفّذ مرتين في SQL Editor:
--   الخطوة 1: نفّذ الجزء (أ) فقط ← ينشئ جدول sheet_update_import
--   الخطوة 2: Table Editor ← sheet_update_import ← Insert ← Import data from CSV ← sheet_update.csv
--   الخطوة 3: نفّذ الجزء (ب)
-- ماذا يفعل (ب):
--   • يضيف السيارات الجديدة غير الموجودة في النظام (يتخطى أي سيارة موجودة داخل الحجز بنفس اللوحة/الشاص،
--     أو مسجلة بنفس تاريخ الدخول)
--   • يُغلق السيارات التي صار لها تاريخ خروج في الإكسل، فقط إن كانت من استيراد الإكسل السابق
--     وما زالت داخل الحجز في النظام وليس لها خروج مسجّل
--   • لا يحذف شيئاً ولا يلمس سيارة أُدخلت أو أُطلقت من النظام نفسه. آمن لإعادة التنفيذ.
-- =====================================================================

-- ---------- (أ) ----------
create table if not exists public.sheet_update_import (
  kind text, sheet_row text primary key, impound_no text, plate text, vin text, make_model text, color text,
  model_year text, vehicle_class text, officer_name text, source_place text, notes text, site text,
  entry_date text, exit_date text, raw text
);
alter table public.sheet_update_import enable row level security;

-- ---------- (ب) ----------
with src as (
  select a.*,
         coalesce(nullif(public.imp_norm_plate(a.plate),''),
                  case when public.imp_norm_vin(a.vin) <> '' then 'VIN:' || public.imp_norm_vin(a.vin) end,
                  'SHEET:' || a.sheet_row) as pkey,
         public.imp_norm_vin(a.vin) as vn,
         public.imp_norm_vin(a.vin) ~ '^[A-Z0-9]{8,}$' as vin_usable,     -- «غيرواضح» وأمثالها لا تُستخدم للمطابقة
         public.imp_norm_plate(a.plate) = '' as no_plate,
         nullif(a.entry_date,'')::date as en,
         nullif(a.exit_date,'')::date  as ex
  from public.sheet_update_import a
),
new_rows as (
  select distinct on (s.pkey) s.* from src s
  where s.kind = 'new'
    and not exists (select 1 from public.imp_vehicles v
                    where (v.plate_key = s.pkey or (s.no_plate and s.vin_usable and v.vin = s.vn))
                      and (v.status <> 7 or v.entry_at::date = s.en))
  order by s.pkey, s.en desc nulls last
),
ins as (
  insert into public.imp_vehicles(
    impound_no, plate, plate_key, vin, vin_nonstandard, make_model, color, model_year, vehicle_class,
    officer_name, source_place, site, status, notes, entry_at, exit_at, created_by, reviewed_by, reviewed_at, legacy)
  select coalesce(n.impound_no,''), coalesce(n.plate,''), n.pkey, n.vn, n.vn <> '' and not public.imp_vin_ok(n.vn),
         coalesce(n.make_model,''), coalesce(n.color,''), nullif(n.model_year,'')::int, coalesce(n.vehicle_class,''),
         coalesce(n.officer_name,''), coalesce(n.source_place,''),
         case when n.site in ('khumra','harazat','dhahban','smart','closed') then n.site else 'unassigned' end,
         case when n.ex is not null then 7 else 2 end,
         coalesce(n.notes,''), n.en, n.ex, 'excel-update', 'excel-update', now(),
         n.raw::jsonb || jsonb_build_object('source','excel-update',
           'needs_review', (n.site not in ('khumra','harazat','dhahban','smart','closed') or n.en is null or n.pkey like 'SHEET:%')::text)
  from new_rows n
  returning 1
),
upd as (
  update public.imp_vehicles v
     set status = 7, exit_at = s.ex, updated_by = 'excel-update', updated_at = now(),
         notes = btrim(v.notes || ' | خروج من الإكسل ' || s.ex::text, ' |')
    from src s
   where s.kind = 'exit' and s.ex is not null
     and (v.plate_key = s.pkey or (s.no_plate and s.vin_usable and v.vin = s.vn))
     and v.legacy_row between 1 and 999999      -- من استيراد الإكسل السابق فقط
     and v.status <> 7 and v.exit_at is null
  returning 1
)
select (select count(*) from public.sheet_update_import) as rows_in_csv,
       (select count(*) from ins) as vehicles_added,
       (select count(*) from upd) as vehicles_closed;
-- بعد التأكد من النتيجة يمكن حذف الجدول المؤقت:
-- drop table public.sheet_update_import;
