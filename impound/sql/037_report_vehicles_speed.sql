-- =====================================================================
-- نظام إيواء المركبات — تسريع «تقرير المركبات» (التقارير → المركبات)
-- يُنفَّذ في Supabase → SQL Editor بعد 029. آمن لإعادة التنفيذ.
--
-- المشكلة: التقرير كان يمرّ على جدول المركبات كاملاً (ومعه آلاف مركبات الأرشيف
-- القديم) أكثر من ٢٠ مرة: مرة لكل رقم، و٤ مرات لكل موقع، بلا فهارس على تاريخ
-- الدخول أو الخروج، فيتجاوز مهلة الاستعلام (canceling statement due to statement timeout).
-- الحل: فهارس على تاريخ الدخول والخروج والمركبات غير المُخرَجة، وتُقرأ كل مجموعة
-- مرة واحدة فقط (الموجودة حالياً / الداخلة في الفترة / الخارجة في الفترة) ثم تُجمَّع منها
-- كل الأرقام. النتيجة نفسها كما في 015 (نفس الحقول ونفس القواعد ونفس الترتيب).
-- صلاحيات التقرير كما في 029 (المدير والمحاسب ومدخل البيانات).
-- =====================================================================

-- فهارس: الدخول حسب التاريخ، الخروج حسب التاريخ، والمركبات التي لم تخرج بعد
create index if not exists imp_vehicles_entry_at on public.imp_vehicles(entry_at) where entry_at is not null;
create index if not exists imp_vehicles_exited_at on public.imp_vehicles(exit_at) where status = 7;
create index if not exists imp_vehicles_not_exited on public.imp_vehicles(site, entry_at) where status <> 7;
create index if not exists imp_releases_vehicle on public.imp_releases(vehicle_id);
analyze public.imp_vehicles;
analyze public.imp_releases;

-- التقرير نفسه (تستدعيه imp_report_vehicles من 029 بعد التحقق من الصلاحية)
create or replace function public.imp_report_vehicles_base(p_token text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; arc boolean; res jsonb;
        d1 timestamptz := (coalesce(p_from, current_date)::timestamp) at time zone 'Asia/Riyadh';
        d2 timestamptz := ((coalesce(p_to, current_date) + 1)::timestamp) at time zone 'Asia/Riyadh';
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant', 'data_entry', 'reception');
  arc := s.role in ('manager','accountant');

  with
  -- المركبات التي لم تخرج (الحالات ١–٦) خارج الأرشيف
  cur as materialized (
    select id, site, status, entry_at from imp_vehicles where status <> 7 and site <> 'archive'),
  -- الداخلة في الفترة
  ent as materialized (
    select site, entry_at from imp_vehicles where entry_at >= d1 and entry_at < d2),
  -- الخارجة في الفترة (المحاسب والمدير فقط)
  ext as materialized (
    select id, site, entry_at, exit_at from imp_vehicles
    where arc and status = 7 and exit_at >= d1 and exit_at < d2),
  per_site as (
    select st.sort, st.code, st.name, st.active,
      coalesce(c.inside, 0) inside, coalesce(c.over30, 0) over30,
      coalesce(e.entered, 0) entered,
      case when arc then coalesce(x.exited, 0) end exited
    from imp_sites st
    left join (select site, count(*) filter (where public.imp_counted(status)) inside,
                      count(*) filter (where public.imp_counted(status) and entry_at < now() - interval '30 days') over30
               from cur group by site) c on c.site = st.code
    left join (select site, count(*) entered from ent group by site) e on e.site = st.code
    left join (select site, count(*) exited from ext group by site) x on x.site = st.code
    where st.code <> 'archive' and (st.active or coalesce(c.inside, 0) > 0))
  select jsonb_build_object(
    'archive_access', arc,
    'inside', (select count(*) from cur where public.imp_counted(status)),
    'in_transit', (select count(*) from imp_vehicles where status = 3),
    'entered', (select count(*) from ent where site <> 'archive'),
    'exited', case when arc then (select count(*) from ext) end,
    'avg_stay', case when arc then (select round(avg(extract(epoch from (exit_at - entry_at))/86400)::numeric, 1)
                  from ext where entry_at is not null) end,
    'sites', (select coalesce(jsonb_agg(x order by x.sort), '[]') from per_site x),
    'by_status', (select coalesce(jsonb_object_agg(status, n), '{}') from (
        select status, count(*) n from cur group by status
        union all
        select 7, count(*) from ext where site <> 'archive' having count(*) > 0) x),
    'by_day', (select coalesce(jsonb_agg(x order by x.day), '[]') from (
        select u.day, sum(e)::int entered, case when arc then sum(o)::int end exited from (
          select (entry_at at time zone 'Asia/Riyadh')::date as day, 1 e, 0 o from ent where site <> 'archive'
          union all
          select (exit_at at time zone 'Asia/Riyadh')::date, 0, 1 from ext) u group by u.day) x),
    'oldest', (select coalesce(jsonb_agg(x), '[]') from (
        select v.id, v.plate, v.vin, v.impound_no, v.make_model, st.name site_name, v.entry_at,
               floor(extract(epoch from (now() - v.entry_at))/86400)::int days
        from (select id from cur where public.imp_counted(status) and entry_at is not null
              order by entry_at limit 20) o
        join imp_vehicles v on v.id = o.id
        join imp_sites st on st.code = v.site
        order by v.entry_at) x),
    'archive', case when arc then jsonb_build_object(
        'total_exited', (select count(*) from imp_vehicles where status = 7),
        'old_archive', (select count(*) from imp_vehicles where site = 'archive'),
        'exits', (select coalesce(jsonb_agg(x order by x.exit_at desc), '[]') from (
            select v.id, v.plate, v.vin, v.impound_no, v.make_model, st.name site_name, v.entry_at, v.exit_at,
                   case when v.entry_at is not null then floor(extract(epoch from (v.exit_at - v.entry_at))/86400)::int end days,
                   (select r.amount from imp_releases r where r.vehicle_id = v.id and r.state <> 'cancelled' and r.paid_at is not null
                     order by r.id desc limit 1) paid
            from (select id from ext order by exit_at desc limit 300) o
            join imp_vehicles v on v.id = o.id
            join imp_sites st on st.code = v.site
            order by v.exit_at desc) x)) end)
  into res;
  return res;
end $$;
revoke all on function public.imp_report_vehicles_base(text, date, date) from public, anon, authenticated;
