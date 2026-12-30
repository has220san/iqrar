-- =====================================================================
-- فصل «الإيواء الذكي ذهبان» عن «حجز الإدارة ذهبان»
-- يُنفَّذ في Supabase → SQL Editor بعد 078. آمن لإعادة التنفيذ.
--
-- الاستيراد من الإكسل وضع ثلاثة فروع تحت موقع واحد (dhahban):
--   «حجز الادارة ذهبان» و«الايواء الذكي ذهبان» و«حجز ذهبان».
-- اسم الفرع الأصلي محفوظ مع كل مركبة (legacy)، ومنه يُعاد الفصل:
--   - smart   = الإيواء الذكي ذهبان (موقع جديد)
--   - dhahban = حجز الإدارة ذهبان (نفس الرمز القديم باسم أوضح)
-- ما لا يُعرف موقعه يبقى في حجز الإدارة ويظهر في قائمة المراجعة (079b):
--   فرعه «حجز ذهبان» فقط، أو سُجّل من داخل النظام، أو نُقل إلى ذهبان من داخل النظام.
-- كل مركبة نُقلت تُسجَّل في imp_split_dhahban وفي سجل تعديلاتها.
-- للتراجع: 079c_split_dhahban_undo.sql
-- =====================================================================
begin;

create table if not exists public.imp_split_dhahban (
  vehicle_id bigint primary key references public.imp_vehicles(id) on delete cascade,
  from_site  text not null,
  to_site    text not null,
  branch     text not null default '',
  moved_at   timestamptz not null default now()
);
alter table public.imp_split_dhahban enable row level security;
revoke all on public.imp_split_dhahban from public;

-- الفرع كما كُتب في الإكسل، بعد توحيد الهمزات والمسافات
create or replace function public.imp_excel_branch(p_legacy jsonb) returns text
language sql immutable as $$
  select btrim(regexp_replace(translate(coalesce(nullif(p_legacy->>'site_raw',''), p_legacy->>'الفرع', ''), 'أإآ', 'ااا'), '\s+', ' ', 'g'));
$$;
revoke all on function public.imp_excel_branch(jsonb) from public;

-- هل وُضعت المركبة في «ذهبان» من داخل النظام (نقل مستلم أو تعديل موقع)؟ عندها فرع الإكسل لم يعد دليلاً
create or replace function public.imp_placed_in_dhahban(p_id bigint) returns boolean
language sql stable set search_path = public as $$
  select exists (select 1 from imp_movements m where m.vehicle_id = p_id and m.to_site = 'dhahban' and m.state = 'received')
      or exists (select 1 from imp_audit a where a.vehicle_id = p_id and a.action = 'location_edit'
                   and a.changes->'الموقع'->>1 in ('ذهبان','حجز الإدارة ذهبان'));
$$;
revoke all on function public.imp_placed_in_dhahban(bigint) from public;

do $m$
declare first_run boolean;
begin
  first_run := not exists (select 1 from public.imp_sites where code = 'smart');

  -- الجرد المفتوح لذهبان قائمته تجمع الموقعين، فيُغلق قبل الفصل
  if first_run and to_regclass('public.imp_inv') is not null
     and exists (select 1 from public.imp_inv where site = 'dhahban' and closed_at is null) then
    raise exception 'يوجد جرد مفتوح لموقع ذهبان. أغلقه من شاشة الجرد ثم أعد تنفيذ الملف. لم يتغير شيء.';
  end if;

  if first_run then
    update public.imp_sites set sort = 5 where code = 'usfan' and sort = 4;
    insert into public.imp_sites(code, name, active, sort) values ('smart', 'الإيواء الذكي ذهبان', true, 4);
    update public.imp_sites set name = 'حجز الإدارة ذهبان' where code = 'dhahban';

    -- من كان يعمل على «ذهبان» كان يعمل على الموقعين معاً، فلا يفقد أحد صلاحيته.
    -- يضيّقها المدير بعد ذلك من شاشة الموظفين.
    update public.imp_staff set sites = array_append(sites, 'smart')
     where 'dhahban' = any(sites) and not 'smart' = any(sites);
    if exists (select 1 from information_schema.columns
                where table_schema='public' and table_name='imp_staff' and column_name='alt_sites') then
      update public.imp_staff set alt_sites = array_append(alt_sites, 'smart')
       where 'dhahban' = any(alt_sites) and not 'smart' = any(alt_sites);
    end if;
  end if;
end $m$;

with pick as (
  select v.id, public.imp_excel_branch(v.legacy) as branch
    from public.imp_vehicles v
   where v.site = 'dhahban'
     and public.imp_excel_branch(v.legacy) = 'الايواء الذكي ذهبان'
     and not public.imp_placed_in_dhahban(v.id)
     and not exists (select 1 from public.imp_split_dhahban d where d.vehicle_id = v.id)
),
log as (
  insert into public.imp_split_dhahban(vehicle_id, from_site, to_site, branch)
  select id, 'dhahban', 'smart', branch from pick
  returning vehicle_id
),
mv as (
  update public.imp_vehicles v set site = 'smart' from log where v.id = log.vehicle_id returning v.id
),
tr as (
  -- نقل لم يُستلم بعد: مصدره الموقع الصحيح
  update public.imp_movements m set from_site = 'smart' from log
   where m.vehicle_id = log.vehicle_id and m.state = 'in_transit' and m.from_site = 'dhahban'
  returning m.id
)
insert into public.imp_audit(vehicle_id, username, action, changes)
select vehicle_id, 'import', 'location_edit',
       jsonb_build_object('الموقع', jsonb_build_array('ذهبان', 'الإيواء الذكي ذهبان')) from log;

commit;

-- النتيجة
select st.name as "الموقع",
       count(*) filter (where v.status <> 7) as "لم تخرج",
       count(*) filter (where v.status = 7)  as "خرجت",
       count(*) filter (where v.status <> 7 and v.site = 'dhahban'
                          and (public.imp_excel_branch(v.legacy) <> 'حجز الادارة ذهبان' or public.imp_placed_in_dhahban(v.id))) as "تحتاج مراجعة"
  from public.imp_sites st left join public.imp_vehicles v on v.site = st.code
 where st.code in ('dhahban', 'smart')
 group by st.name, st.sort order by st.sort;
