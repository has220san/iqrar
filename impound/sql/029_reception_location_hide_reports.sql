-- =====================================================================
-- الاستقبال: إخفاء التقارير والسائقين، وإظهار موقع المركبة
-- يُنفَّذ في Supabase → SQL Editor بعد 023. آمن لإعادة التنفيذ.
--
-- - تقرير المركبات لم يعد متاحاً للاستقبال (المدير والمحاسب ومدخل البيانات فقط).
-- - ملف المركبة وقائمة المركبات: يصل للاستقبال موقع المركبة (الموقع + المربع
--   + إحداثيات آخر صورة وقوف/استلام) دون الصور نفسها.
-- =====================================================================

-- موقع المركبة: آخر إحداثيات من صورة الوقوف أو الاستلام بعد النقل + المربع من الإكسل
create or replace function public.imp_vehicle_location(p_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'bay', (select nullif(v.legacy->>'bay','') from imp_vehicles v where v.id = p_id),
    'lat', ph.lat, 'lng', ph.lng, 'accuracy', ph.accuracy, 'at', ph.created_at))
  from (select 1) one
  left join lateral (select lat, lng, accuracy, created_at from imp_photos
                     where vehicle_id = p_id and lat is not null and kind in ('parking','transfer_in')
                     order by id desc limit 1) ph on true
$$;
revoke all on function public.imp_vehicle_location(bigint) from public, anon, authenticated;

-- ملف المركبة (نفس 023) + الموقع للاستقبال
create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_vehicle_base(p_token, p_id);
  if s.role = 'reception' then res := res || jsonb_build_object('location', public.imp_vehicle_location(p_id)); end if;
  return res;
end $$;

-- القوائم والبحث (نفس 023) + الموقع في كل صف للاستقبال
create or replace function public.imp_list(p_token text, p_site text default '', p_status int default 0,
                                           p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  res := public.imp_list_base(p_token, p_site, p_status, p_q, p_limit, p_offset);
  if s.role <> 'reception' then return res; end if;
  return (select coalesce(jsonb_agg(x || jsonb_build_object('location', public.imp_vehicle_location((x->>'id')::bigint)) order by i), '[]')
          from jsonb_array_elements(res) with ordinality t(x, i)
          where not public.imp_rec_blocked(s, (x->>'id')::bigint));
end $$;

-- تقرير المركبات: بدون الاستقبال
do $$
begin
  if to_regprocedure('public.imp_report_vehicles_base(text, date, date)') is null then
    alter function public.imp_report_vehicles(text, date, date) rename to imp_report_vehicles_base;
  end if;
  revoke all on function public.imp_report_vehicles_base(text, date, date) from public, anon, authenticated;
end $$;

create or replace function public.imp_report_vehicles(p_token text, p_from date, p_to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant', 'data_entry');
  return public.imp_report_vehicles_base(p_token, p_from, p_to);
end $$;
grant execute on function public.imp_report_vehicles(text, date, date) to anon, authenticated;
