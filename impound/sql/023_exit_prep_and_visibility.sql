-- =====================================================================
-- نظام إيواء المركبات — تجهيز المركبة عند أمر الخروج، وتقييد الرؤية
-- يُنفَّذ في Supabase → SQL Editor بعد 008 و 015 و 017 و 018 و 020 و 021. آمن لإعادة التنفيذ.
-- إذا أعدت تنفيذ أحد تلك الملفات لاحقاً فأعد تنفيذ هذا الملف بعده.
--
-- 1) عند إصدار أمر الخروج يظهر لجميع حراس موقع المركبة في «خروج مركبة» ← «بانتظار التجهيز»
--    (مع عدّاد على التبويب وتنبيه صوتي في التطبيق). الحارس يتحقق من مكان المركبة ويجهّزها،
--    ثم يضغط «جاهزة في الموقع» أو «مشكلة» بملاحظة. تظهر الحالة للاستقبال وعند البوابة.
-- 2) الاستقبال: المركبة التي يتابعها موظف استقبال (رفع نموذج التسليم خلال 24 ساعة،
--    أو أرسل مبلغها للصندوق، أو أصدر أمر خروجها) لا تظهر لموظف الاستقبال الآخر.
--    كل موظف يرى طلباته فقط. المدير والمحاسب يرون الكل.
-- 3) السائق: «استعلام مركبة» يعرض فقط المركبات التي دخلت باسمه
--    (سائق الإيواء في النظام، أو «سواق الونش» في الكشف القديم بنفس الاسم أو أحد أسمائه البديلة).
--
-- 4) «المتابعة» (أعداد المواقع) للمحاسب والمدير فقط.
--
-- القيود في قاعدة البيانات نفسها: الدوال القديمة تُعاد تسميتها إلى *_base وتُغلق،
-- والدالة بالاسم الأصلي تتحقق ثم تستدعيها. الواجهة لا تحتاج تغيير الأسماء.
-- =====================================================================

-- ---------- 1) أعمدة التجهيز ----------
alter table public.imp_releases add column if not exists prep_state text check (prep_state in ('ready','problem'));
alter table public.imp_releases add column if not exists prep_by    text;
alter table public.imp_releases add column if not exists prep_at    timestamptz;
alter table public.imp_releases add column if not exists prep_note  text not null default '';
create index if not exists imp_releases_prep on public.imp_releases(exit_issued_at)
  where state = 'exit_issued' and exit_used_at is null;

-- الأسماء البديلة للسائق كما تُكتب في الكشف (مثل «احمدين» لأحمد موسى)
alter table public.imp_drivers add column if not exists aliases text[] not null default '{}';

-- ---------- صف الطلب: نفس 020 مع اسم الحارس الذي جهّز ----------
create or replace function public.imp_release_json(r public.imp_releases) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(r) || jsonb_build_object(
    'invoice_label', case when r.nq_invoice_no is not null then r.nq_invoice_no
                          when r.invoice_no is null then null
                          else 'IMP-'||lpad(r.invoice_no::text,6,'0') end,
    'items', coalesce(r.items, jsonb_build_array(jsonb_build_object('desc','أجور إيواء','amount',r.amount))),
    'exit_valid', r.exit_expires_at is not null and r.exit_expires_at > now(),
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

-- ---------- الحراس: أوامر الخروج بانتظار التجهيز في مواقعهم ----------
create or replace function public.imp_exit_prep_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban');
  return (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.prep_state is not null, r.exit_issued_at), '[]')
          from imp_releases r join imp_vehicles v on v.id = r.vehicle_id
          where r.state = 'exit_issued' and r.exit_used_at is null and v.status <> 7
            and r.exit_expires_at > now() and public.imp_can_site(s, v.site));
end $$;

-- ---------- الحارس: «جاهزة في الموقع» أو «مشكلة» ----------
create or replace function public.imp_exit_prep(p_token text, p_release bigint, p_state text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; v public.imp_vehicles;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban');
  if p_state not in ('ready','problem') then raise exception 'اختر: جاهزة أو مشكلة'; end if;
  if p_state = 'problem' and btrim(coalesce(p_note,'')) = '' then raise exception 'اكتب المشكلة (مثلاً: المركبة ليست في مكانها)'; end if;
  select * into r from imp_releases where id = p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id;
  if not public.imp_can_site(s, v.site) then raise exception 'المركبة ليست في موقعك'; end if;
  if r.state <> 'exit_issued' then raise exception 'أمر الخروج غير صالح (أُلغي)'; end if;
  if r.exit_used_at is not null or v.status = 7 then raise exception 'خرجت المركبة'; end if;
  update imp_releases set prep_state = p_state, prep_by = s.username, prep_at = now(), prep_note = btrim(coalesce(p_note,''))
  where id = r.id returning * into r;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (r.vehicle_id, s.username, 'exit_prep', jsonb_build_object('release', r.id, 'state', p_state, 'note', r.prep_note));
  return public.imp_release_json(r);
end $$;

-- =====================================================================
-- 2) الاستقبال: كل موظف يرى المركبات التي يتابعها هو فقط
-- =====================================================================

-- موظف الاستقبال الذي يتابع المركبة الآن (أو null)
create or replace function public.imp_rec_owner(p_vehicle bigint) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select r.requested_by from imp_releases r
      where r.vehicle_id = p_vehicle and r.state in ('awaiting_payment','paid','exit_issued')
      order by r.id desc limit 1),
    (select h.uploaded_by from imp_handover_forms h join imp_staff st on st.username = h.uploaded_by and st.role = 'reception'
      where h.vehicle_id = p_vehicle and h.uploaded_at > now() - interval '24 hours'
        and not exists (select 1 from imp_releases x where x.handover_id = h.id)
      order by h.id desc limit 1))
$$;

-- true = المركبة يتابعها موظف استقبال آخر، فلا تظهر لهذا الموظف
create or replace function public.imp_rec_blocked(s public.imp_staff, p_vehicle bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select s.role = 'reception' and coalesce(public.imp_rec_owner(p_vehicle) <> s.username, false)
$$;
revoke all on function public.imp_rec_owner(bigint) from public, anon, authenticated;
revoke all on function public.imp_rec_blocked(public.imp_staff, bigint) from public, anon, authenticated;

-- إعادة تسمية الدالة القديمة إلى *_base (مرة واحدة) وإغلاقها، حتى لا تُستدعى إلا من الدالة الجديدة
create or replace function public.imp_wrap_base(p_name text, p_args text) returns void
language plpgsql as $$
begin
  if to_regprocedure(format('public.%s_base(%s)', p_name, p_args)) is null then
    execute format('alter function public.%I(%s) rename to %I', p_name, p_args, p_name || '_base');
  end if;
  execute format('revoke all on function public.%I(%s) from public, anon, authenticated', p_name || '_base', p_args);
end $$;

select public.imp_wrap_base('imp_list', 'text, text, integer, text, integer, integer');
select public.imp_wrap_base('imp_vehicle', 'text, bigint');
select public.imp_wrap_base('imp_release_get', 'text, bigint');
select public.imp_wrap_base('imp_release_queue', 'text, text');
select public.imp_wrap_base('imp_release_request', 'text, bigint, numeric, text, text, text');
select public.imp_wrap_base('imp_release_cancel', 'text, bigint, text');
select public.imp_wrap_base('imp_release_exit', 'text, bigint');
select public.imp_wrap_base('imp_handover_list', 'text, bigint');
select public.imp_wrap_base('imp_handover_save', 'text, bigint, text, text, text, text');
select public.imp_wrap_base('imp_counts', 'text');
drop function public.imp_wrap_base(text, text);

-- القوائم والبحث: تُحذف مركبات الموظف الآخر
create or replace function public.imp_list(p_token text, p_site text default '', p_status int default 0,
                                           p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  res := public.imp_list_base(p_token, p_site, p_status, p_q, p_limit, p_offset);
  if s.role <> 'reception' then return res; end if;
  return (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res) with ordinality t(x, i)
          where not public.imp_rec_blocked(s, (x->>'id')::bigint));
end $$;

create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  return public.imp_vehicle_base(p_token, p_id);
end $$;

-- طلبات المركبة: موظف الاستقبال يرى طلباته فقط
create or replace function public.imp_release_get(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_release_get_base(p_token, p_vehicle);
  if s.role <> 'reception' then return res; end if;
  return (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res) with ordinality t(x, i)
          where x->>'requested_by' = s.username);
end $$;

-- شاشة «أمر الخروج»: موظف الاستقبال يرى طلباته وأوامره فقط
create or replace function public.imp_release_queue(p_token text, p_view text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  res := public.imp_release_queue_base(p_token, p_view);
  if p_view = 'cashier' or s.role <> 'reception' then return res; end if;
  return jsonb_build_object(
    'open', (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res->'open') with ordinality t(x, i)
             where x->>'requested_by' = s.username),
    'done', (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res->'done') with ordinality t(x, i)
             where x->>'requested_by' = s.username or x->>'exit_issued_by' = s.username));
end $$;

create or replace function public.imp_release_request(p_token text, p_vehicle bigint, p_amount numeric,
    p_customer_name text default '', p_customer_phone text default '', p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  return public.imp_release_request_base(p_token, p_vehicle, p_amount, p_customer_name, p_customer_phone, p_note);
end $$;

-- الإلغاء: موظف الاستقبال يلغي طلبه فقط (المحاسب يُرجع أي طلب كما كان)
create or replace function public.imp_release_cancel(p_token text, p_release bigint, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if s.role = 'reception' and not exists (select 1 from imp_releases where id = p_release and requested_by = s.username) then
    raise exception 'هذا الطلب لموظف استقبال آخر';
  end if;
  return public.imp_release_cancel_base(p_token, p_release, p_reason);
end $$;

-- أمر الخروج: يصدره موظف الاستقبال صاحب الطلب
create or replace function public.imp_release_exit(p_token text, p_release bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if s.role = 'reception' and not exists (select 1 from imp_releases where id = p_release and requested_by = s.username) then
    raise exception 'هذا الطلب لموظف استقبال آخر';
  end if;
  return public.imp_release_exit_base(p_token, p_release);
end $$;

create or replace function public.imp_handover_list(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  return public.imp_handover_list_base(p_token, p_vehicle);
end $$;

create or replace function public.imp_handover_save(p_token text, p_vehicle bigint, p_path text,
    p_letters text, p_digits text, p_case_no text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  return public.imp_handover_save_base(p_token, p_vehicle, p_path, p_letters, p_digits, p_case_no);
end $$;

-- ---------- 4) المتابعة: للمحاسب والمدير فقط ----------
create or replace function public.imp_counts(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return public.imp_counts_base(p_token);
end $$;

-- =====================================================================
-- 3) السائق: يستعلم عن المركبات التي دخلت باسمه فقط
-- =====================================================================
create or replace function public.imp_name_key(p text) returns text
language sql immutable as $$
  select regexp_replace(translate(coalesce(p,''), 'أإآىةـ', 'ااايه'), '\s+', '', 'g')
$$;

-- هل دخلت المركبة باسم هذا السائق؟
create or replace function public.imp_vehicle_by_driver(v public.imp_vehicles, d public.imp_drivers) returns boolean
language sql stable as $$
  select v.driver_id = d.id
      or (v.driver_id is null and public.imp_name_key(v.legacy->>'tow_driver') <> ''
          and public.imp_name_key(v.legacy->>'tow_driver') in
              (select public.imp_name_key(n) from unnest(array_append(d.aliases, d.name)) n where btrim(n) <> ''))
$$;

-- p_q: جزء من اللوحة أو رقم الإيواء. فارغ = آخر مركباته.
create or replace function public.imp_driver_vehicle_lookup(p_token text, p_q text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; d public.imp_drivers;
        q text := public.imp_norm_plate(p_q); qd text := regexp_replace(coalesce(p_q,''),'\D','','g');
begin
  s := public.imp_me_any(p_token);
  if s.role = 'driver' then
    select * into d from imp_drivers where id = s.driver_id;
    if not found then raise exception 'حسابك غير مربوط بسجل سائق. راجع المدير'; end if;
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'impound_no', v.impound_no, 'plate', v.plate, 'make_model', v.make_model, 'color', v.color,
      'site', coalesce(st.name, v.site), 'status', v.status, 'entry_at', v.entry_at, 'exit_at', v.exit_at)
      order by x.t desc nulls last), '[]')
    from (select v.id, coalesce(v.exit_at, v.entry_at, v.created_at) t from imp_vehicles v
          where (s.role <> 'driver' or public.imp_vehicle_by_driver(v, d))
            and (q = '' or v.plate_key like '%'||q||'%' or replace(v.plate_key,' ','') like '%'||replace(q,' ','')||'%'
                 or (length(qd) >= 3 and v.impound_no = btrim(p_q)))
          order by coalesce(v.exit_at, v.entry_at, v.created_at) desc nulls last limit 30) x
    join imp_vehicles v on v.id = x.id left join imp_sites st on st.code = v.site);
end $$;

-- «احمدين» في الكشف = أحمد موسى (مربوط بسجل «احمدين» من قبل؛ هذا للاحتياط)
update public.imp_drivers set aliases = array['احمد موسى']
 where kind = 'internal' and btrim(name) = 'احمدين' and not ('احمد موسى' = any(aliases));

-- فحص: عدد المركبات لكل سائق له حساب دخول
select s.username as "اسم الدخول", d.name as "السائق", d.aliases as "أسماء بديلة",
       (select count(*) from public.imp_vehicles v where public.imp_vehicle_by_driver(v, d)) as "مركباته"
from public.imp_staff s join public.imp_drivers d on d.id = s.driver_id
where s.role = 'driver' order by 4 desc;
