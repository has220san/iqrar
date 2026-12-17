-- =====================================================================
-- نظام إيواء المركبات — تسريع «استعلام مركبة» للسائق
-- يُنفَّذ في Supabase → SQL Editor بعد 023. آمن لإعادة التنفيذ.
--
-- المشكلة: البحث كان يمرّ على كل مركبات النظام، ولكل مركبة يحسب اسم «سواق الونش»
-- ويقارنه بأسماء السائق من جديد، فيتجاوز مهلة الاستعلام (statement timeout).
-- الحل: تُحسب أسماء السائق مرة واحدة، وتُجلب مركباته من فهارس مباشرة
-- (سائق الإيواء في النظام + اسم سواق الونش في الكشف القديم)، ثم يُطبَّق البحث عليها فقط.
-- النتيجة نفسها كما في 023 (نفس القاعدة ونفس الأعمدة ونفس الترتيب).
-- =====================================================================

-- فهارس: مركبات السائق في النظام، واسم سواق الونش الموحّد في الكشف القديم، وآخر المركبات
create index if not exists imp_vehicles_driver on public.imp_vehicles(driver_id) where driver_id is not null;
create index if not exists imp_vehicles_tow_key on public.imp_vehicles(public.imp_name_key(legacy->>'tow_driver'))
  where driver_id is null;
create index if not exists imp_vehicles_recent on public.imp_vehicles((coalesce(exit_at, entry_at, created_at)) desc nulls last);
analyze public.imp_vehicles;

-- أسماء السائق الموحّدة (اسمه + أسماؤه البديلة)
create or replace function public.imp_driver_keys(d public.imp_drivers) returns text[]
language sql stable as $$
  select coalesce(array_agg(distinct k), '{}')
  from (select public.imp_name_key(n) k from unnest(array_append(d.aliases, d.name)) n) t
  where k <> ''
$$;

-- نفس القاعدة في 023، بصيغة تستفيد من الفهارس
create or replace function public.imp_vehicle_by_driver(v public.imp_vehicles, d public.imp_drivers) returns boolean
language sql stable as $$
  select v.driver_id = d.id
      or (v.driver_id is null and public.imp_name_key(v.legacy->>'tow_driver') = any(public.imp_driver_keys(d)))
$$;

-- p_q: جزء من اللوحة أو رقم الإيواء. فارغ = آخر مركباته.
create or replace function public.imp_driver_vehicle_lookup(p_token text, p_q text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; d public.imp_drivers; keys text[];
        q text := public.imp_norm_plate(p_q); qd text := regexp_replace(coalesce(p_q,''),'\D','','g');
        ids bigint[];
begin
  s := public.imp_me_any(p_token);
  if s.role = 'driver' then
    select * into d from imp_drivers where id = s.driver_id;
    if not found then raise exception 'حسابك غير مربوط بسجل سائق. راجع المدير'; end if;
    keys := public.imp_driver_keys(d);
    -- مركبات السائق فقط (من الفهرسين)، ثم البحث فيها
    select array_agg(id) into ids from (
      select id from imp_vehicles where driver_id = d.id
      union
      select id from imp_vehicles where driver_id is null and public.imp_name_key(legacy->>'tow_driver') = any(keys)) t;
    ids := coalesce(ids, '{}');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'impound_no', v.impound_no, 'plate', v.plate, 'make_model', v.make_model, 'color', v.color,
      'site', coalesce(st.name, v.site), 'status', v.status, 'entry_at', v.entry_at, 'exit_at', v.exit_at)
      order by x.t desc nulls last), '[]')
    from (select v.id, coalesce(v.exit_at, v.entry_at, v.created_at) t from imp_vehicles v
          where (s.role <> 'driver' or v.id = any(ids))
            and (q = '' or v.plate_key like '%'||q||'%' or replace(v.plate_key,' ','') like '%'||replace(q,' ','')||'%'
                 or (length(qd) >= 3 and v.impound_no = btrim(p_q)))
          order by coalesce(v.exit_at, v.entry_at, v.created_at) desc nulls last limit 30) x
    join imp_vehicles v on v.id = x.id left join imp_sites st on st.code = v.site);
end $$;

-- فحص: عدد المركبات لكل سائق له حساب دخول (يجب أن يظهر فوراً)
select s.username as "اسم الدخول", d.name as "السائق", d.aliases as "أسماء بديلة",
       (select count(*) from (
          select id from public.imp_vehicles where driver_id = d.id
          union
          select id from public.imp_vehicles where driver_id is null
            and public.imp_name_key(legacy->>'tow_driver') = any(public.imp_driver_keys(d))) t) as "مركباته"
from public.imp_staff s join public.imp_drivers d on d.id = s.driver_id
where s.role = 'driver' order by 4 desc;
