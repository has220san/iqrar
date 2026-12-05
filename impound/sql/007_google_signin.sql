-- =====================================================================
-- الدخول بحساب Google
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor. آمن لإعادة التنفيذ.
--
-- المدير يضيف بريد Gmail للموظف من شاشة «الموظفون» في نظام الإيواء.
-- الموظف يضغط «الدخول بحساب Google» في البوابة، فيتحقق Supabase من حسابه،
-- ثم تبحث الدالة app_login_google عن بريده في app_users وتفتح له نفس جلسة
-- البوابة المعتادة (sml_session)، فتعمل كل الصفحات كما هي.
-- من يدخل ببريد غير مضاف يُرفض، ومن أوقفه المدير يُرفض.
--
-- الدخول باسم المستخدم وكلمة المرور يبقى كما هو.
-- لا يغيّر app_login ولا app_verify ولا أي كلمة مرور.
-- =====================================================================

alter table public.app_users add column if not exists google_email text;
create unique index if not exists app_users_google_email_uq
  on public.app_users (lower(google_email)) where google_email is not null;

-- ---------- البوابة: تحويل دخول Google إلى جلسة البوابة ----------
-- تُستدعى بجلسة Supabase Auth للمستخدم (الدور authenticated) لا بالمفتاح العام وحده.
create or replace function public.app_login_google() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  em  text;
  u   public.app_users;
  st  public.imp_staff;
  old text;
  tmp text;
  r   jsonb;
begin
  select lower(email) into em from auth.users
   where id = auth.uid() and email_confirmed_at is not null;
  if em is null then
    return jsonb_build_object('ok',false,'error','تعذّر التحقق من حساب Google. حاول مرة أخرى.');
  end if;

  select * into u from public.app_users where lower(google_email) = em for update;
  if not found then
    return jsonb_build_object('ok',false,'email',em,
      'error','البريد ' || em || ' غير مضاف في النظام. اطلب من المدير إضافته.');
  end if;
  if coalesce((to_jsonb(u)->>'active')::boolean, true) is not true then
    return jsonb_build_object('ok',false,'error','هذا الحساب موقوف. راجع المدير.');
  end if;
  select * into st from public.imp_staff where username = u.username;
  if found and not st.active then
    return jsonb_build_object('ok',false,'error','هذا الحساب موقوف. راجع المدير.');
  end if;

  -- الجلسة تُنشأ بنفس دالة البوابة app_login حتى تبقى متوافقة مع app_verify.
  -- نضع كلمة مرور مؤقتة عشوائية داخل هذه العملية ثم نعيد الأصلية فوراً،
  -- فلا تتغير كلمة مرور الموظف ولا يراها أحد.
  old := u.pass_hash;
  tmp := encode(extensions.gen_random_bytes(24), 'hex');
  update public.app_users set pass_hash = extensions.crypt(tmp, extensions.gen_salt('bf'))
   where username = u.username;
  r := to_jsonb(public.app_login(u.username, tmp));
  update public.app_users set pass_hash = old where username = u.username;

  if r is null or coalesce((r->>'ok')::boolean,false) is not true then
    return jsonb_build_object('ok',false,'error',coalesce(r->>'error','تعذّر فتح الجلسة'));
  end if;
  return r;
end $$;

revoke all on function public.app_login_google() from public, anon;
grant execute on function public.app_login_google() to authenticated;

-- ---------- إدارة الموظفين (المدير): البريد ----------
create or replace function public.imp_staff_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object(
            'portal', a.username is not null,
            'google_email', coalesce(a.google_email,''))
          order by x.role, x.username),'[]')
          from imp_staff x left join app_users a on a.username = x.username);
end $$;

-- p_email: بريد Gmail (فارغ = بلا دخول Google). p_username فارغ = يُشتق من البريد.
-- إذا لم يكن للموظف حساب في البوابة يُنشأ له حساب بدور impound (يرى الإيواء فقط)
-- بكلمة مرور عشوائية لا يعرفها أحد، فيدخل بحساب Google فقط.
create or replace function public.imp_staff_save_v2(p_token text, p_username text, p_name text, p_role text,
                                                    p_sites text[], p_active boolean, p_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s  public.imp_staff;
  em text := lower(btrim(coalesce(p_email,'')));
  u  text := lower(btrim(coalesce(p_username,'')));
  created boolean := false;
  other text;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);

  if em <> '' and em !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$' then
    raise exception 'البريد غير صحيح';
  end if;
  if u = '' and em <> '' then
    u := left(regexp_replace(split_part(em,'@',1), '[^a-z0-9._-]', '', 'g'), 40);
    -- إن كان الاسم مأخوذاً لشخص آخر نضيف رقماً
    if exists(select 1 from app_users where username = u and lower(coalesce(google_email,'')) <> em) then
      u := left(u, 34) || '.' || (floor(random()*9000)+1000)::int;
    end if;
  end if;
  if u !~ '^[a-z0-9._-]{2,40}$' then
    raise exception 'اسم المستخدم بالإنجليزية والأرقام فقط، بلا مسافات (أو اتركه فارغاً واكتب البريد)';
  end if;
  if u = s.username and (p_role <> 'manager' or not p_active) then
    raise exception 'لا يمكنك إزالة صلاحية المدير عن نفسك';
  end if;
  if em <> '' then
    select username into other from app_users where lower(google_email) = em and username <> u;
    if found then raise exception 'هذا البريد مضاف من قبل للمستخدم %', other; end if;
  end if;

  insert into imp_staff(username,display_name,role,sites,active)
  values (u,coalesce(p_name,''),p_role,coalesce(p_sites,'{}'),coalesce(p_active,true))
  on conflict (username) do update set display_name=excluded.display_name, role=excluded.role,
                                       sites=excluded.sites, active=excluded.active;

  if not exists(select 1 from app_users where username = u) then
    if em = '' then
      raise exception 'لا يوجد حساب في البوابة بهذا الاسم. اكتب بريد Gmail للموظف ليدخل بحساب Google.';
    end if;
    insert into app_users(username, pass_hash, full_name, role, active)
    values (u, extensions.crypt(encode(extensions.gen_random_bytes(24),'hex'), extensions.gen_salt('bf')),
            coalesce(nullif(btrim(p_name),''), u), 'impound', true);
    created := true;
  end if;

  update app_users set google_email = nullif(em,'') where username = u;
  -- الحسابات الخاصة بالإيواء فقط تُوقف من هنا أيضاً (لا نمس حسابات الإقرارات والفواتير)
  update app_users set active = coalesce(p_active,true) where username = u and role = 'impound';

  insert into imp_audit(username,action,changes)
  values (s.username,'staff_save',jsonb_build_object('user',u,'role',p_role,'sites',p_sites,
          'active',p_active,'google_email',nullif(em,''),'portal_created',created));
  return jsonb_build_object('ok',true,'username',u,'created',created);
end $$;

revoke all on function public.imp_staff_save_v2(text,text,text,text,text[],boolean,text) from public;
grant execute on function public.imp_staff_save_v2(text,text,text,text,text[],boolean,text) to anon, authenticated;
revoke all on function public.imp_staff_list(text) from public;
grant execute on function public.imp_staff_list(text) to anon, authenticated;

-- =====================================================================
-- بريدك أنت (المدير): ضع اسم دخولك وبريدك ثم نفّذ السطر وحده،
-- حتى تستطيع أنت أيضاً الدخول بحساب Google.
-- =====================================================================
-- update public.app_users set google_email = lower('YOUR_GMAIL@gmail.com') where username = lower('YOUR_USERNAME');
