-- =====================================================================
-- المحاسب (والمدير) في «أمر الخروج»: يرى كل الطلبات، ويُصدر أمر الخروج، ويُخرج المركبة من البوابة
-- يُنفَّذ في Supabase → SQL Editor بعد 023. آمن لإعادة التنفيذ.
-- وتضيف قائمة «أوامر خروج سارية لم تخرج بعد» (كل الأيام) مع حالة تجهيز الحارس.
-- موظف الاستقبال يبقى يرى طلباته فقط ويُصدر أمر الخروج لطلباته فقط.
-- المحاسب يُصدر أمر الخروج لأي طلب مسدَّد، ويمسح الباركود ويؤكد الخروج في «خروج مركبة» مثل الحارس.
-- =====================================================================
create or replace function public.imp_release_queue(p_token text, p_view text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb; today timestamptz := date_trunc('day', now() at time zone 'Asia/Riyadh') at time zone 'Asia/Riyadh';
begin
  s := public.imp_me(p_token);
  if p_view = 'cashier' then return public.imp_release_queue_base(p_token, p_view); end if;
  perform public.imp_need(s, 'reception', 'accountant');
  res := jsonb_build_object(
    'open', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.state='paid' desc, r.requested_at),'[]')
             from imp_releases r where r.state in ('awaiting_payment','paid')),
    'done', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.exit_issued_at desc),'[]')
             from imp_releases r where r.state='exit_issued' and r.exit_issued_at >= today),
    'active', (select coalesce(jsonb_agg(public.imp_release_json(r) order by r.exit_issued_at desc),'[]')
             from imp_releases r join imp_vehicles v on v.id = r.vehicle_id
             where r.state='exit_issued' and r.exit_used_at is null and v.status <> 7));
  if s.role <> 'reception' then return res; end if;
  return jsonb_build_object(
    'open', (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res->'open') with ordinality t(x, i)
             where x->>'requested_by' = s.username),
    'done', (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res->'done') with ordinality t(x, i)
             where x->>'requested_by' = s.username or x->>'exit_issued_by' = s.username),
    'active', (select coalesce(jsonb_agg(x order by i), '[]') from jsonb_array_elements(res->'active') with ordinality t(x, i)
             where x->>'requested_by' = s.username or x->>'exit_issued_by' = s.username));
end $$;

-- ---------- أمر الخروج بعد السداد: الاستقبال (لطلبه) أو المحاسب ----------
create or replace function public.imp_release_exit(p_token text, p_release bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; c text; i int := 0;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'reception', 'accountant');
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if s.role = 'reception' and r.requested_by <> s.username then raise exception 'هذا الطلب لموظف استقبال آخر'; end if;
  if r.state = 'awaiting_payment' then raise exception 'لم يُسدَّد المبلغ في الصندوق بعد'; end if;
  if r.state = 'cancelled' then raise exception 'أُلغي هذا الطلب'; end if;
  if r.state = 'exit_issued' then return public.imp_release_json(r); end if;   -- ضغطة مكررة
  loop
    c := lpad((floor(random()*1000000))::int::text, 6, '0');
    exit when not exists (select 1 from imp_releases where exit_code=c);
    i := i + 1; if i > 50 then raise exception 'تعذّر توليد رمز، حاول مرة أخرى'; end if;
  end loop;
  update imp_releases set state='exit_issued', exit_code=c, exit_issued_by=s.username, exit_issued_at=now(),
         exit_expires_at=now() + interval '7 days'
  where id=r.id returning * into r;
  update imp_vehicles set status=5, updated_by=s.username, updated_at=now() where id=r.vehicle_id;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'exit_order',jsonb_build_object('release',r.id,'invoice_no',r.invoice_no,'expires',r.exit_expires_at));
  return public.imp_release_json(r);
end $$;

-- ---------- البوابة: المحاسب يتحقق ويؤكد الخروج مثل الحارس (كل المواقع) ----------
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
  end if;
  return public.imp_release_json(r) || jsonb_build_object('gate_ok', problem is null, 'gate_problem', problem,
           'used_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_used_by), r.exit_used_by));
end $$;

create or replace function public.imp_exit_confirm(p_token text, p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; chk jsonb; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'guard', 'dhahban', 'accountant');
  chk := public.imp_exit_check(p_token, p_code);
  select * into r from imp_releases where id = (chk->>'id')::bigint for update;
  if r.exit_used_at is not null and r.exit_used_by = s.username then return chk; end if;
  if not (chk->>'gate_ok')::boolean then raise exception '%', chk->>'gate_problem'; end if;
  update imp_releases set exit_used_by = s.username, exit_used_at = now() where id = r.id returning * into r;
  update imp_vehicles set status = 7, exit_at = now(), updated_by = s.username, updated_at = now() where id = r.vehicle_id;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (r.vehicle_id, s.username, 'gate_exit', jsonb_build_object('release', r.id, 'exit_code', r.exit_code));
  return public.imp_exit_check(p_token, p_code);
end $$;
