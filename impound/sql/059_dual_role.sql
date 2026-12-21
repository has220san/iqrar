-- =====================================================================
-- دوران لحساب واحد: «سائق» و«موظف ذهبان» لمحمد عدنان (0535604988)
--
-- لكل حساب دور واحد في الإيواء، وكل دوال النظام تقرأ هذا الدور.
-- فنضيف «دوراً ثانياً» محفوظاً (alt_role ومواقعه alt_sites)، وزر
-- «التبديل» أعلى الشاشة يبدّل بين الدورين بضغطة واحدة بلا خروج ولا كلمة
-- مرور جديدة. في وضع السائق يرى حسابه وسنداته ويصوّر المركبات كسائق،
-- وفي وضع ذهبان يعمل كحارس موقع ذهبان (إيواء جديد، قادمة إليك، خروج مركبة).
-- ربطه بسجل السائق يبقى كما هو في الوضعين.
--
-- يُنفَّذ في Supabase → SQL Editor. آمن لإعادة التنفيذ.
-- =====================================================================

alter table public.imp_staff add column if not exists alt_role  text;
alter table public.imp_staff add column if not exists alt_sites text[] not null default '{}';

-- الجلسة: تُرجع الدور الثاني حتى يظهر زر التبديل
create or replace function public.imp_session(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return jsonb_build_object('username',s.username,'name',s.display_name,'role',s.role,'driver_id',s.driver_id,
    'alt_role', s.alt_role,
    'sites', case when s.role='manager' then (select coalesce(jsonb_agg(code order by sort),'[]') from imp_sites where active)
                  when s.role='driver' then '[]'::jsonb
                  else to_jsonb(s.sites) end,
    'all_sites', (select jsonb_agg(jsonb_build_object('code',code,'name',name,'active',active) order by sort) from imp_sites));
end $$;

-- التبديل بين الدورين: يتبادل الدور ومواقعه مع الدور الثاني
create or replace function public.imp_switch_role(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.alt_role is null or s.alt_role = s.role then raise exception 'ليس لحسابك دور ثانٍ'; end if;
  update public.imp_staff
     set role = s.alt_role, sites = coalesce(s.alt_sites, '{}'),
         alt_role = s.role, alt_sites = coalesce(s.sites, '{}')
   where username = s.username;
  insert into public.imp_audit(username, action, changes)
  values (s.username, 'switch_role', jsonb_build_object('from', s.role, 'to', s.alt_role));
  return public.imp_session(p_token);
end $$;


-- محمد عدنان: يبقى سائقاً (مربوطاً بسجله)، ودوره الثاني موظف ذهبان على موقع ذهبان
do $m$
declare u text := '0535604988'; s public.imp_staff;
begin
  select * into s from public.imp_staff where username = u;
  if not found then raise exception 'لم أجد حساب محمد عدنان (%) في الإيواء', u; end if;
  if s.role = 'dhahban' then
    -- مبدَّل مسبقاً إلى ذهبان: نصحّح الدور الثاني فقط
    update public.imp_staff set alt_role = 'driver', alt_sites = '{}', sites = array['dhahban'], active = true where username = u;
  else
    update public.imp_staff set role = 'driver', sites = '{}', alt_role = 'dhahban', alt_sites = array['dhahban'], active = true where username = u;
  end if;
  insert into public.imp_audit(username, action, changes)
  values ('import', 'staff_dual_role', jsonb_build_object('user', u, 'roles', array['driver','dhahban'], 'old_role', s.role));
end $m$;

-- النتيجة
select s.username as "اسم الدخول", s.display_name as "الاسم", s.role as "الدور الحالي",
       s.alt_role as "الدور الثاني", array_to_string(coalesce(nullif(s.sites,'{}'), s.alt_sites), '، ') as "الموقع",
       (select d.name from public.imp_drivers d where d.id = s.driver_id) as "السائق المربوط"
from public.imp_staff s where s.username = '0535604988';
