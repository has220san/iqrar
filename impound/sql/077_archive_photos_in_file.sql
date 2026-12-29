-- =====================================================================
-- صور أرشيف الدرايف تظهر داخل ملف المركبة الحالية (كانت في ملف «أرشيف قديم» منفصل فقط)
-- يُنفَّذ مرة واحدة بعد 067. آمن لإعادة التنفيذ. قراءة فقط: لا ينقل صورة ولا يغيّر أي ملف.
-- لا يوسّع الصلاحيات: يعمل لمن يقدر أصلاً على فتح ملف الأرشيف (مدخل البيانات والمحاسب والمدير).
-- =====================================================================
create or replace function public.imp_vehicle_archive_photos(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; pk text; vn text;
begin
  s := public.imp_me(p_token);
  if s.role not in ('data_entry','accountant','manager') then return '[]'::jsonb; end if;
  select * into v from imp_vehicles where id = p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;

  -- اللوحة لا بد أن يكون فيها حروف وأرقام، حتى لا تُطابق لوحة ناقصة مركبات أخرى
  pk := case when v.plate_key like 'VIN:%' or v.plate_key like 'LEGACY:%' then '' else public.imp_trip_key(v.plate_key) end;
  if pk !~ '[0-9]' or pk !~ '[^0-9]' then pk := ''; end if;
  vn := public.imp_norm_vin(v.vin);
  if length(vn) < 11 then vn := ''; end if;

  return (select coalesce(jsonb_agg(jsonb_build_object(
            'id', ph.id, 'kind', ph.kind, 'drive_id', ph.drive_id, 'doc_type', ph.doc_type, 'source_name', ph.source_name,
            'note', ph.note, 'created_at', ph.created_at, 'file_id', ph.vehicle_id) order by ph.created_at desc, ph.source_name, ph.id), '[]'::jsonb)
          from imp_photos ph
          where ph.drive_id is not null and ph.vehicle_id <> v.id
            and ph.vehicle_id in (
              select a.id from imp_vehicles a where pk <> '' and public.imp_trip_key(a.plate_key) = pk
              union
              select a.id from imp_vehicles a where vn <> '' and a.vin <> '' and a.vin = vn));
end $$;
revoke all on function public.imp_vehicle_archive_photos(text,bigint) from public;
grant execute on function public.imp_vehicle_archive_photos(text,bigint) to anon, authenticated;

notify pgrst, 'reload schema';

-- النتيجة: أرسل صورة هذا الجدول
with a as (select distinct public.imp_trip_key(v.plate_key) k from public.imp_vehicles v
           join public.imp_photos ph on ph.vehicle_id = v.id and ph.drive_id is not null
           where v.plate_key not like 'VIN:%' and v.plate_key not like 'LEGACY:%')
select count(*) as "مركبات داخل الحجز",
       count(*) filter (where public.imp_trip_key(v.plate_key) in (select k from a where k ~ '[0-9]' and k ~ '[^0-9]')) as "لها صور في الدرايف"
from public.imp_vehicles v
where v.status <> 7 and v.site <> 'archive' and v.plate_key not like 'VIN:%' and v.plate_key not like 'LEGACY:%';
