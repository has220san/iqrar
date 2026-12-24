-- =====================================================================
-- فتح الفواتير والتنازلات لحساب Hussein في البوابة
-- إذا كان دور الحساب «إيواء فقط» (impound) يصير «موظف»، وهو الدور الذي
-- كان يفتح به صديق الفواتير والتنازلات. غير ذلك لا يتغير شيء:
-- لا كلمة المرور، ولا دوره في الإيواء، ولا أي حساب آخر.
-- يُنفَّذ في Supabase → SQL Editor. آمن لإعادة التنفيذ.
-- =====================================================================
do $m$
declare n int; u text;
begin
  select count(*), min(username) into n, u from public.app_users
   where lower(btrim(username)) = 'hussein';
  if n = 1 then
    update public.app_users set role = 'موظف' where username = u and role = 'impound';
    if found then
      insert into public.imp_audit(username, action, changes)
      values ('import', 'portal_role', jsonb_build_object('user', u, 'old_role', 'impound', 'new_role', 'موظف'));
    end if;
  end if;
end $m$;

-- النتيجة: أرسل صورة هذا الجدول
with f as (
  select a.username, a.full_name, a.role, a.pw_setup_until, s.role as imp_role, s.active,
         lower(btrim(a.username)) = 'hussein' as exact
    from public.app_users a
    left join public.imp_staff s on s.username = lower(btrim(a.username))
   where a.username ilike '%huss%' or a.username ilike '%husain%'
      or a.full_name ilike '%huss%' or a.full_name like '%حسين%' or lower(a.username) = 'ali'
)
select username as "اسم الدخول", full_name as "الاسم", role as "دور البوابة",
       imp_role as "دور الإيواء", active as "فعّال في الإيواء",
       case when pw_setup_until > now() then 'بانتظار تعيين كلمة المرور'
            when pw_setup_until is not null then 'انتهت مهلة تعيين كلمة المرور'
            else 'له كلمة مرور' end as "كلمة المرور"
from f
union all
select 'hussein', 'لا يوجد حساب بهذا الاسم في البوابة', null, null, null, null
where not exists (select 1 from f where exact);
