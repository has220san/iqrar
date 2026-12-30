-- التراجع عن نقل 079: يعيد إلى «ذهبان» المركبات التي نقلها الملف وما زالت في الإيواء الذكي.
-- يبقى الموقعان والأسماء والصلاحيات كما هي. لا يُنفَّذ إلا عند الحاجة.
begin;
with back as (
  update public.imp_vehicles v set site = d.from_site
    from public.imp_split_dhahban d
   where d.vehicle_id = v.id and v.site = d.to_site
  returning v.id
),
tr as (
  update public.imp_movements m set from_site = 'dhahban' from back
   where m.vehicle_id = back.id and m.state = 'in_transit' and m.from_site = 'smart'
  returning m.id
),
del as (delete from public.imp_split_dhahban d using back where d.vehicle_id = back.id returning 1)
insert into public.imp_audit(vehicle_id, username, action, changes)
select id, 'import', 'split_undo', jsonb_build_object('from', 'smart', 'to', 'dhahban') from back;
commit;
