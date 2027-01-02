-- التراجع عن نقل 083: يعيد إلى «عسفان» المركبات التي نقلها الملف وما زالت في الغولاء.
-- يبقى الموقعان والصلاحيات كما هي. لا يُنفَّذ إلا عند الحاجة.
begin;
with back as (
  update public.imp_vehicles v set site = d.from_site
    from public.imp_split_usfan d
   where d.vehicle_id = v.id and v.site = d.to_site
  returning v.id
),
tr as (
  update public.imp_movements m set from_site = 'usfan' from back
   where m.vehicle_id = back.id and m.state = 'in_transit' and m.from_site = 'ghoula'
  returning m.id
),
del as (delete from public.imp_split_usfan d using back where d.vehicle_id = back.id returning 1)
insert into public.imp_audit(vehicle_id, username, action, changes)
select id, 'import', 'split_undo', jsonb_build_object('from', 'ghoula', 'to', 'usfan') from back;
commit;
