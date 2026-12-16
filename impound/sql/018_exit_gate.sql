-- =====================================================================
-- بوابة الخروج: الحارس يمسح باركود أمر الخروج (أو يكتب الرمز) ثم يُخرج المركبة
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 008 و 010. آمن لإعادة التنفيذ.
--
-- أمر الخروج المطبوع أو المرسل بالواتساب يحمل باركود QR فيه رمز الخروج.
-- يتحقق النظام أن الأمر: موجود، ومسدد، وسارٍ، ولموقع الحارس، ولم يُستخدم.
-- عند «تأكيد الخروج» تصبح المركبة «خرجت» (7) ويُسجَّل الحارس والوقت، ولا يُقبل الرمز مرة ثانية.
-- =====================================================================

alter table public.imp_releases add column if not exists exit_used_by text;
alter table public.imp_releases add column if not exists exit_used_at timestamptz;

-- ---------- قراءة أمر الخروج بالرمز (بدون تغيير شيء) ----------
create or replace function public.imp_exit_check(p_token text, p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; v public.imp_vehicles;
        c text := regexp_replace(translate(coalesce(p_code,''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g');
        problem text := null;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban', 'reception');
  if c !~ '^\d{6}$' then raise exception 'رمز الخروج من 6 أرقام'; end if;
  select * into r from imp_releases where exit_code = c;
  if not found then raise exception 'لا يوجد أمر خروج بهذا الرمز'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id;
  if s.role in ('guard','dhahban') and not public.imp_can_site(s, v.site) then
    problem := 'المركبة ليست في موقعك';
  elsif r.exit_used_at is not null or v.status = 7 then
    problem := 'استُخدم هذا الأمر — خرجت المركبة';
  elsif r.state <> 'exit_issued' then
    problem := 'أمر الخروج غير صالح (أُلغي)';
  elsif r.exit_expires_at is null or r.exit_expires_at <= now() then
    problem := 'انتهت صلاحية أمر الخروج — يراجع العميل الاستقبال';
  end if;
  return public.imp_release_json(r) || jsonb_build_object('gate_ok', problem is null, 'gate_problem', problem,
           'used_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_used_by), r.exit_used_by));
end $$;

-- ---------- تأكيد خروج المركبة من البوابة ----------
create or replace function public.imp_exit_confirm(p_token text, p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; chk jsonb; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban');
  chk := public.imp_exit_check(p_token, p_code);
  select * into r from imp_releases where id = (chk->>'id')::bigint for update;
  -- ضغطة مكررة من الحارس نفسه: ليست خطأ
  if r.exit_used_at is not null and r.exit_used_by = s.username then return chk; end if;
  if not (chk->>'gate_ok')::boolean then raise exception '%', chk->>'gate_problem'; end if;
  update imp_releases set exit_used_by = s.username, exit_used_at = now() where id = r.id returning * into r;
  update imp_vehicles set status = 7, exit_at = now(), updated_by = s.username, updated_at = now() where id = r.vehicle_id;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (r.vehicle_id, s.username, 'gate_exit', jsonb_build_object('release', r.id, 'exit_code', r.exit_code));
  return public.imp_exit_check(p_token, p_code);
end $$;

