-- =====================================================================
-- فصل «الغولاء» (مربع 2) عن «عسفان» (مربع 1، الحوش الأساسي)
-- يُنفَّذ في Supabase → SQL Editor بعد 079. آمن لإعادة التنفيذ.
--
-- كشف عسفان (041) وضع الحوشين تحت موقع واحد (usfan)، ورقم المربع محفوظ مع كل مركبة:
--   - usfan  = عسفان، مربع 1 (نفس الرمز والاسم)
--   - ghoula = الغولاء، مربع 2 (موقع جديد)
-- المربع المعتمد: ما عُدّل في البرنامج إن وُجد، وإلا المكتوب في الكشف.
-- ما لا يُعرف مربعه يبقى في عسفان ويظهر في قائمة المراجعة (083b):
--   بلا مربع 1 أو 2، أو نُقل إلى عسفان من داخل النظام (مربعه قد يكون لحوش سابق).
-- تُنقل المركبات الخارجة أيضاً حتى تصح تقارير الخروج. كل نقل يُسجَّل في imp_split_usfan وفي سجل التعديلات.
-- للتراجع: 083c_split_usfan_undo.sql
-- =====================================================================
begin;

create table if not exists public.imp_split_usfan (
  vehicle_id bigint primary key references public.imp_vehicles(id) on delete cascade,
  from_site  text not null,
  to_site    text not null,
  bay        text not null default '',
  moved_at   timestamptz not null default now()
);
alter table public.imp_split_usfan enable row level security;
revoke all on public.imp_split_usfan from public;

-- رقم المربع أرقاماً فقط: «٢» و«مربع 2» و«2» كلها 2
create or replace function public.imp_usfan_bay(p_legacy jsonb) returns text
language sql immutable as $$
  select regexp_replace(translate(coalesce(nullif(btrim(p_legacy->>'bay'),''), p_legacy->>'مربع', ''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '[^0-9]', '', 'g');
$$;
revoke all on function public.imp_usfan_bay(jsonb) from public;

-- هل وُضعت المركبة في «عسفان» من داخل النظام (نقل مستلم أو تعديل موقع)؟
create or replace function public.imp_placed_in_usfan(p_id bigint) returns boolean
language sql stable set search_path = public as $$
  select exists (select 1 from imp_movements m where m.vehicle_id = p_id and m.to_site = 'usfan' and m.state = 'received')
      or exists (select 1 from imp_audit a where a.vehicle_id = p_id and a.action = 'location_edit'
                   and a.changes->'الموقع'->>1 = 'عسفان');
$$;
revoke all on function public.imp_placed_in_usfan(bigint) from public;

do $m$
declare first_run boolean;
begin
  if not exists (select 1 from public.imp_sites where code = 'usfan') then
    raise exception 'موقع عسفان غير موجود. نفّذ كشف عسفان (041) أولاً. لم يتغير شيء.';
  end if;
  first_run := not exists (select 1 from public.imp_sites where code = 'ghoula');

  -- الجرد المفتوح لعسفان قائمته تجمع الحوشين، فيُغلق قبل الفصل
  if first_run and to_regclass('public.imp_inv') is not null
     and exists (select 1 from public.imp_inv where site = 'usfan' and closed_at is null) then
    raise exception 'يوجد جرد مفتوح لموقع عسفان. أغلقه من شاشة الجرد ثم أعد تنفيذ الملف. لم يتغير شيء.';
  end if;

  if first_run then
    insert into public.imp_sites(code, name, active, sort) values ('ghoula', 'الغولاء', true, 6);

    -- من كان يعمل على «عسفان» كان يعمل على الحوشين معاً، فلا يفقد أحد صلاحيته.
    -- يضيّقها المدير بعد ذلك من شاشة الموظفين.
    update public.imp_staff set sites = array_append(sites, 'ghoula')
     where 'usfan' = any(sites) and not 'ghoula' = any(sites);
    if exists (select 1 from information_schema.columns
                where table_schema='public' and table_name='imp_staff' and column_name='alt_sites') then
      update public.imp_staff set alt_sites = array_append(alt_sites, 'ghoula')
       where 'usfan' = any(alt_sites) and not 'ghoula' = any(alt_sites);
    end if;
  end if;
end $m$;

with pick as (
  select v.id, public.imp_usfan_bay(v.legacy) as bay
    from public.imp_vehicles v
   where v.site = 'usfan'
     and public.imp_usfan_bay(v.legacy) = '2'
     and not public.imp_placed_in_usfan(v.id)
     and not exists (select 1 from public.imp_split_usfan d where d.vehicle_id = v.id)
),
log as (
  insert into public.imp_split_usfan(vehicle_id, from_site, to_site, bay)
  select id, 'usfan', 'ghoula', bay from pick
  returning vehicle_id
),
mv as (
  update public.imp_vehicles v set site = 'ghoula' from log where v.id = log.vehicle_id returning v.id
),
tr as (
  -- نقل لم يُستلم بعد: مصدره الموقع الصحيح
  update public.imp_movements m set from_site = 'ghoula' from log
   where m.vehicle_id = log.vehicle_id and m.state = 'in_transit' and m.from_site = 'usfan'
  returning m.id
)
insert into public.imp_audit(vehicle_id, username, action, changes)
select vehicle_id, 'import', 'location_edit',
       jsonb_build_object('الموقع', jsonb_build_array('عسفان', 'الغولاء')) from log;

commit;

-- النتيجة
select st.name as "الموقع",
       count(v.id) filter (where v.status <> 7) as "لم تخرج",
       count(v.id) filter (where v.status = 7)  as "خرجت",
       count(v.id) filter (where v.status <> 7 and v.site = 'usfan'
                          and (public.imp_usfan_bay(v.legacy) <> '1' or public.imp_placed_in_usfan(v.id))) as "تحتاج مراجعة"
  from public.imp_sites st left join public.imp_vehicles v on v.site = st.code
 where st.code in ('usfan', 'ghoula')
 group by st.name, st.sort order by st.sort;
