-- =====================================================================
-- تعيين كلمة المرور عند أول دخول
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor. آمن لإعادة التنفيذ.
--
-- المدير يضيف الموظف من شاشة «الموظفون» باسم الدخول فقط. إذا لم يكن له
-- حساب في البوابة يُنشأ له حساب بلا كلمة مرور معروفة، وعند أول دخول يكتب
-- اسم المستخدم فتطلب منه البوابة اختيار كلمة المرور التي تناسبه.
-- المدير يستطيع أيضاً «إعادة تعيين كلمة المرور» لموظف نسيها.
--
-- لا يغيّر app_login ولا app_verify ولا كلمات المرور الحالية.
-- =====================================================================

-- الحساب ينتظر تعيين كلمة المرور ما دام هذا التاريخ لم يمض (7 أيام)
alter table public.app_users add column if not exists pw_setup_until timestamptz;

-- ---------- البوابة (يستدعيها home.html بالمفتاح العام) ----------

-- هل هذا الحساب ينتظر تعيين كلمة المرور؟ لا يكشف هل الاسم موجود أصلاً
create or replace function public.app_first_login_check(p_username text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('setup', exists(
    select 1 from public.app_users
    where username = lower(btrim(coalesce(p_username,''))) and pw_setup_until > now()));
$$;

-- يحفظ كلمة المرور الأولى ثم يسجّل الدخول بها (نفس نتيجة app_login)
create or replace function public.app_set_first_password(p_username text, p_password text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u text := lower(btrim(coalesce(p_username,'')));
begin
  if length(coalesce(p_password,'')) < 6 then
    return jsonb_build_object('ok',false,'error','كلمة المرور 6 أحرف على الأقل');
  end if;
  update public.app_users
     set pass_hash = extensions.crypt(p_password, extensions.gen_salt('bf')),
         pw_setup_until = null
   where username = u and pw_setup_until > now();
  if not found then
    return jsonb_build_object('ok',false,'error','هذا الحساب لا ينتظر تعيين كلمة مرور. ادخل بكلمة مرورك، أو اطلب من المدير إعادة تعيينها.');
  end if;
  return to_jsonb(public.app_login(u, p_password));
end $$;

revoke all on function public.app_first_login_check(text) from public;
revoke all on function public.app_set_first_password(text,text) from public;
grant execute on function public.app_first_login_check(text) to anon, authenticated;
grant execute on function public.app_set_first_password(text,text) to anon, authenticated;

-- ---------- داخلي: حساب البوابة للموظف ----------

-- كلمة مرور عشوائية لا يعرفها أحد، فلا يدخل الحساب إلا بعد تعيين كلمة المرور
create or replace function public.imp_portal_pending(p_username text, p_name text) returns boolean
language plpgsql security definer set search_path = public as $$
declare u text := lower(btrim(p_username));
begin
  if exists(select 1 from public.app_users where username = u) then return false; end if;
  insert into public.app_users(username, pass_hash, full_name, role, pw_setup_until)
  values (u, extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf')),
          coalesce(nullif(btrim(p_name),''), u), 'impound', now() + interval '7 days');
  return true;
end $$;
revoke all on function public.imp_portal_pending(text,text) from public, anon, authenticated;

-- ---------- إدارة الموظفين (المدير) ----------
create or replace function public.imp_staff_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object(
            'portal', a.username is not null,
            'pw_pending', a.pw_setup_until > now(),
            'pw_expired', a.pw_setup_until <= now())
          order by x.role, x.username),'[]')
          from imp_staff x left join app_users a on a.username = x.username);
end $$;

create or replace function public.imp_staff_save(p_token text, p_username text, p_name text, p_role text, p_sites text[], p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; u text := lower(btrim(coalesce(p_username,''))); created boolean;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  if u !~ '^[a-z0-9._-]{2,40}$' then
    raise exception 'اسم المستخدم بالإنجليزية والأرقام فقط، بلا مسافات';
  end if;
  if u = s.username and (p_role <> 'manager' or not p_active) then
    raise exception 'لا يمكنك إزالة صلاحية المدير عن نفسك';
  end if;
  insert into imp_staff(username,display_name,role,sites,active)
  values (u,coalesce(p_name,''),p_role,coalesce(p_sites,'{}'),coalesce(p_active,true))
  on conflict (username) do update set display_name=excluded.display_name, role=excluded.role, sites=excluded.sites, active=excluded.active;
  created := public.imp_portal_pending(u, p_name);
  insert into imp_audit(username,action,changes) values (s.username,'staff_save',jsonb_build_object('user',u,'role',p_role,'sites',p_sites,'active',p_active,'portal_created',created));
  return jsonb_build_object('ok',true,'created',created);
end $$;

-- يمسح كلمة المرور الحالية، فيختار الموظف كلمة جديدة عند دخوله التالي
create or replace function public.imp_staff_reset_password(p_token text, p_username text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; u text := lower(btrim(coalesce(p_username,'')));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  if u = s.username then raise exception 'لا يمكنك إعادة تعيين كلمة مرورك من هنا'; end if;
  if not exists(select 1 from imp_staff where username = u) then raise exception 'هذا المستخدم ليس من موظفي الإيواء'; end if;
  update app_users
     set pass_hash = extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf')),
         pw_setup_until = now() + interval '7 days'
   where username = u;
  if not found then raise exception 'لا يوجد حساب بوابة بهذا الاسم'; end if;
  insert into imp_audit(username,action,changes) values (s.username,'staff_reset_password',jsonb_build_object('user',u));
  return jsonb_build_object('ok',true);
end $$;
