-- =====================================================================
-- نظام إيواء المركبات — «استعلام مركبة» للسائق: اسم السائق من الملاحظات، وأكثر من سائق
-- يُنفَّذ في Supabase → SQL Editor بعد 030 و 031. آمن لإعادة التنفيذ.
--
-- 1) يُقرأ اسم السائق أيضاً من الملاحظات («| السائق: ...»)، إضافة إلى «سواق الونش» في الكشف.
-- 2) إذا كُتب أكثر من سائق (مثل «احمدين + سلمان» أو «علي/محمد») تظهر المركبة لكل واحد منهم،
--    وتُعلَّم في القائمة «مسجلة لسائقين: احمدين + سلمان».
-- المطابقة كما في 023: اسم السائق أو أحد أسمائه البديلة، وفقط للمركبات التي ليس لها سائق في النظام.
-- =====================================================================

-- أسماء السائقين في المركبة (بنصها الأصلي، بلا تكرار): سواق الونش + الملاحظات، مفصولة بـ + / ، ,
create or replace function public.imp_tow_parts(p_legacy jsonb, p_notes text) returns text[]
language sql immutable as $$
  select coalesce(array_agg(p order by o), '{}') from (
    select distinct on (public.imp_name_key(p)) p, o from (
      select btrim(p) p, row_number() over () o
      from unnest(array[p_legacy->>'tow_driver', p_legacy->>'سواق الونش او السطحة',
                        substring(coalesce(p_notes,'') from 'السائق\s*:\s*([^|]+)')]) src,
           regexp_split_to_table(coalesce(src,''), '\s*[+/،,]\s*') p
    ) a where p <> '' order by public.imp_name_key(p), o) b
$$;

-- نفس الأسماء بالصيغة الموحّدة للمطابقة
create or replace function public.imp_tow_keys(p_legacy jsonb, p_notes text) returns text[]
language sql immutable as $$
  select coalesce(array_agg(public.imp_name_key(p)), '{}') from unnest(public.imp_tow_parts(p_legacy, p_notes)) p
$$;

drop index if exists public.imp_vehicles_tow_key;
create index if not exists imp_vehicles_tow_keys on public.imp_vehicles using gin (public.imp_tow_keys(legacy, notes))
  where driver_id is null;
analyze public.imp_vehicles;

create or replace function public.imp_vehicle_by_driver(v public.imp_vehicles, d public.imp_drivers) returns boolean
language sql stable as $$
  select v.driver_id = d.id
      or (v.driver_id is null and public.imp_tow_keys(v.legacy, v.notes) && public.imp_driver_keys(d))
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
    select array_agg(id) into ids from (
      select id from imp_vehicles where driver_id = d.id
      union
      select id from imp_vehicles where driver_id is null and public.imp_tow_keys(legacy, notes) && keys) t;
    ids := coalesce(ids, '{}');
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'impound_no', v.impound_no, 'plate', v.plate, 'make_model', v.make_model, 'color', v.color,
      'site', coalesce(st.name, v.site), 'status', v.status, 'entry_at', v.entry_at, 'exit_at', v.exit_at,
      'drivers', case when v.driver_id is null then to_jsonb(public.imp_tow_parts(v.legacy, v.notes)) else '[]'::jsonb end)
      order by x.t desc nulls last), '[]')
    from (select v.id, coalesce(v.exit_at, v.entry_at, v.created_at) t from imp_vehicles v
          where (s.role <> 'driver' or v.id = any(ids))
            and (q = '' or v.plate_key like '%'||q||'%' or replace(v.plate_key,' ','') like '%'||replace(q,' ','')||'%'
                 or (length(qd) >= 3 and v.impound_no = btrim(p_q)))
          order by coalesce(v.exit_at, v.entry_at, v.created_at) desc nulls last limit 30) x
    join imp_vehicles v on v.id = x.id left join imp_sites st on st.code = v.site);
end $$;

-- فحص 1: المركبات المسجلة لأكثر من سائق (أول 50)
select id as "ملف", plate as "اللوحة", impound_no as "الإيواء",
       array_to_string(public.imp_tow_parts(legacy, notes), ' + ') as "السائقون"
from public.imp_vehicles
where driver_id is null and cardinality(public.imp_tow_parts(legacy, notes)) > 1
order by id desc limit 50;

-- فحص 2: عدد المركبات لكل سائق له حساب دخول
select s.username as "اسم الدخول", d.name as "السائق",
       (select count(*) from (
          select id from public.imp_vehicles where driver_id = d.id
          union
          select id from public.imp_vehicles where driver_id is null
            and public.imp_tow_keys(legacy, notes) && public.imp_driver_keys(d)) t) as "مركباته"
from public.imp_staff s join public.imp_drivers d on d.id = s.driver_id
where s.role = 'driver' order by 3 desc;
