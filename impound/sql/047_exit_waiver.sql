-- =====================================================================
-- إقرار استلام المركبة (إخلاء مسؤولية الحجز) يوافق عليه العميل برابط الواتساب
-- يُنفَّذ في Supabase → SQL Editor بعد 017 و 023 و 025 و 026. آمن لإعادة التنفيذ.
-- إذا أعدت تنفيذ 023 أو 025 لاحقاً فأعد تنفيذ هذا الملف بعده.
--
-- 1) عند إصدار أمر الخروج (من الاستقبال أو المحاسب أو المباشر) يُنشأ للأمر رابط إقرار
--    waiver.html?t=... يُرسل للعميل في رسالة الواتساب مع أمر الخروج.
-- 2) العميل يتأكد من حالة المركبة في الحجز، ثم يفتح الرابط ويكتب اسمه وجنسيته ورقم هويته وجواله
--    ويوقّع بإصبعه ويوافق: «استلمت المركبة التابعة لي من الحجز دون أدنى مسؤولية على الحجز».
-- 3) الحارس يرى الإقرار الموقّع في «خروج مركبة» (الاسم والهوية والتوقيع)، ولا يُؤكَّد الخروج قبل الموافقة.
--    أوامر الخروج الصادرة قبل هذا الملف لا تحتاج إقراراً.
-- =====================================================================

alter table public.imp_releases add column if not exists waiver_token       uuid;
alter table public.imp_releases add column if not exists waiver_required    boolean not null default false;
alter table public.imp_releases add column if not exists waiver_name        text not null default '';
alter table public.imp_releases add column if not exists waiver_nationality text not null default '';
alter table public.imp_releases add column if not exists waiver_id_no       text not null default '';
alter table public.imp_releases add column if not exists waiver_phone       text not null default '';
alter table public.imp_releases add column if not exists waiver_sig         text;
alter table public.imp_releases add column if not exists waiver_at          timestamptz;
create unique index if not exists imp_releases_waiver_token on public.imp_releases(waiver_token);

-- أوامر الخروج السارية قبل هذا الملف: لها رابط (اختياري) لكن الإقرار غير مطلوب للخروج
update public.imp_releases set waiver_token = gen_random_uuid()
where state = 'exit_issued' and waiver_token is null;

-- عند إصدار أمر خروج جديد: رابط إقرار، والإقرار مطلوب قبل الخروج
create or replace function public.imp_releases_waiver_trg() returns trigger
language plpgsql as $$
begin
  if new.state = 'exit_issued' and (tg_op = 'INSERT' or old.state is distinct from 'exit_issued') then
    if new.waiver_token is null then new.waiver_token := gen_random_uuid(); end if;
    new.waiver_required := true;
  end if;
  return new;
end $$;
drop trigger if exists imp_releases_waiver on public.imp_releases;
create trigger imp_releases_waiver before insert or update of state on public.imp_releases
  for each row execute function public.imp_releases_waiver_trg();

-- ---------- صف الطلب: نفس 023 بدون صورة التوقيع، مع حالة الإقرار ----------
create or replace function public.imp_release_json(r public.imp_releases) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(r) - 'waiver_sig' || jsonb_build_object(
    'invoice_label', case when r.nq_invoice_no is not null then r.nq_invoice_no
                          when r.invoice_no is null then null
                          else 'IMP-'||lpad(r.invoice_no::text,6,'0') end,
    'items', coalesce(r.items, jsonb_build_array(jsonb_build_object('desc','أجور إيواء','amount',r.amount))),
    'exit_valid', r.exit_expires_at is not null and r.exit_expires_at > now(),
    'waiver_signed', r.waiver_sig is not null,
    'requested_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.requested_by), r.requested_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.paid_by), r.paid_by),
    'exit_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_issued_by), r.exit_issued_by),
    'edited_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.edited_by), r.edited_by),
    'prep_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.prep_by), r.prep_by),
    'vehicle', (select jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
                  'make_model',v.make_model,'color',v.color,'site',v.site,'site_name',st.name,'status',v.status,
                  'bay',nullif(v.legacy->>'bay',''),
                  'entry_at',v.entry_at,'days',greatest(0, floor(extract(epoch from (now()-v.entry_at))/86400))::int)
                from imp_vehicles v join imp_sites st on st.code=v.site where v.id=r.vehicle_id))
$$;
revoke all on function public.imp_release_json(public.imp_releases) from public, anon, authenticated;

-- ---------- البوابة: نفس 025 مع شرط الإقرار، وتعرض الإقرار الموقّع للحارس ----------
create or replace function public.imp_exit_check(p_token text, p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; v public.imp_vehicles;
        c text := regexp_replace(translate(coalesce(p_code,''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g');
        problem text := null;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban', 'reception', 'accountant');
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
  elsif r.waiver_required and r.waiver_sig is null then
    problem := 'بانتظار موافقة العميل على إقرار الاستلام';
  end if;
  return public.imp_release_json(r) || jsonb_build_object('gate_ok', problem is null, 'gate_problem', problem,
           'waiver_sig', r.waiver_sig,
           'used_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_used_by), r.exit_used_by));
end $$;

-- ---------- الموظفون: الإقرار الموقّع كاملاً (للعرض والطباعة) ----------
create or replace function public.imp_waiver_get(p_token text, p_release bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; v public.imp_vehicles;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban', 'reception', 'accountant');
  select * into r from imp_releases where id = p_release;
  if not found then raise exception 'الطلب غير موجود'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id;
  if s.role in ('guard','dhahban') and not public.imp_can_site(s, v.site) then raise exception 'المركبة ليست في موقعك'; end if;
  return public.imp_release_json(r) || jsonb_build_object('waiver_sig', r.waiver_sig);
end $$;

-- ---------- صفحة العميل (بدون دخول): بيانات الإقرار ----------
create or replace function public.imp_waiver_public(p_t text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.imp_releases; v public.imp_vehicles; t uuid; st text;
begin
  begin t := p_t::uuid; exception when others then raise exception 'رابط غير صالح'; end;
  select * into r from imp_releases where waiver_token = t;
  if not found then raise exception 'رابط غير صالح'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id;
  st := case when r.waiver_sig is not null then 'signed'
             when r.state = 'cancelled' or r.state <> 'exit_issued' then 'cancelled'
             when r.exit_used_at is not null or v.status = 7 then 'used'
             when r.exit_expires_at is null or r.exit_expires_at <= now() then 'expired'
             else 'open' end;
  return jsonb_build_object('status', st,
    'make_model', v.make_model, 'plate', v.plate, 'color', v.color, 'impound_no', v.impound_no,
    'site_name', (select name from imp_sites where code = v.site),
    'customer_name', r.customer_name, 'customer_phone', r.customer_phone,
    'name', r.waiver_name, 'nationality', r.waiver_nationality, 'id_no', r.waiver_id_no,
    'phone', r.waiver_phone, 'signed_at', r.waiver_at, 'today', (now() at time zone 'Asia/Riyadh')::date);
end $$;

-- ---------- صفحة العميل: الموافقة والتوقيع ----------
-- p_data: {name, nationality, id_no, phone, sig, agree}
create or replace function public.imp_waiver_sign(p_t text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.imp_releases; v public.imp_vehicles; t uuid;
        nm text := btrim(coalesce(p_data->>'name',''));
        nat text := btrim(coalesce(p_data->>'nationality',''));
        idn text := regexp_replace(translate(coalesce(p_data->>'id_no',''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\s', '', 'g');
        ph text := regexp_replace(translate(coalesce(p_data->>'phone',''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g');
        sig text := p_data->>'sig';
begin
  begin t := p_t::uuid; exception when others then raise exception 'رابط غير صالح'; end;
  select * into r from imp_releases where waiver_token = t for update;
  if not found then raise exception 'رابط غير صالح'; end if;
  if r.waiver_sig is not null then raise exception 'تمت الموافقة على هذا الإقرار من قبل'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id;
  if r.state <> 'exit_issued' then raise exception 'أمر الخروج غير صالح (أُلغي) — راجع الاستقبال'; end if;
  if r.exit_used_at is not null or v.status = 7 then raise exception 'خرجت المركبة'; end if;
  if r.exit_expires_at is null or r.exit_expires_at <= now() then raise exception 'انتهت صلاحية أمر الخروج — راجع الاستقبال'; end if;
  if coalesce((p_data->>'agree')::boolean, false) is not true then raise exception 'أكّد أنك تأكدت من حالة المركبة'; end if;
  if length(nm) < 3 then raise exception 'اكتب اسمك'; end if;
  if nat = '' then raise exception 'اكتب الجنسية'; end if;
  if length(idn) < 5 then raise exception 'اكتب رقم الهوية أو الإقامة'; end if;
  if ph !~ '^\d{9,15}$' then raise exception 'اكتب رقم الجوال'; end if;
  if not public.imp_sig_ok(sig) then raise exception 'التوقيع غير صالح، وقّع مرة أخرى'; end if;
  update imp_releases set waiver_name = left(nm, 120), waiver_nationality = left(nat, 60), waiver_id_no = left(idn, 30),
         waiver_phone = ph, waiver_sig = sig, waiver_at = now()
  where id = r.id returning * into r;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (r.vehicle_id, null, 'exit_waiver', jsonb_build_object('release', r.id, 'name', r.waiver_name,
          'nationality', r.waiver_nationality, 'id_no', r.waiver_id_no, 'phone', r.waiver_phone));
  return jsonb_build_object('ok', true, 'at', r.waiver_at);
end $$;

revoke all on function public.imp_waiver_get(text, bigint) from public;
grant execute on function public.imp_waiver_get(text, bigint) to anon, authenticated;
grant execute on function public.imp_waiver_public(text) to anon, authenticated;
grant execute on function public.imp_waiver_sign(text, jsonb) to anon, authenticated;
