-- =====================================================================
-- نظام إيواء المركبات — توقيع الطرفين على السندات إلكترونياً (مثل إقرار التنازل)
-- يُنفَّذ في Supabase → SQL Editor بعد 005 و 015. آمن لإعادة التنفيذ.
--
-- لكل سند طرفان يوقّعان:
--   - الموظف (المحاسب / الصندوق): يوقّع بإصبعه داخل النظام من صفحة السند.
--   - الطرف الآخر (المستفيد في أمر الصرف، الدافع في سند القبض): يصله رابط بالواتس
--     voucher-sign.html?t=… فيرى بيانات السند ويوقّع. الرابط سري لكل سند (رمز عشوائي)،
--     ولا يكشف إلا بيانات هذا السند، ولا يُقبل التوقيع على سند ملغى أو موقّع من قبل.
-- التوقيعات تُحفظ صورةً (PNG) مع الوقت، وتظهر في السند المطبوع.
-- =====================================================================

alter table public.imp_vouchers add column if not exists sign_token      uuid not null default gen_random_uuid();
alter table public.imp_vouchers add column if not exists party_sig       text;
alter table public.imp_vouchers add column if not exists party_signed_at timestamptz;
alter table public.imp_vouchers add column if not exists staff_sig       text;
alter table public.imp_vouchers add column if not exists staff_signed_by text;
alter table public.imp_vouchers add column if not exists staff_signed_at timestamptz;
create unique index if not exists imp_vouchers_sign_token on public.imp_vouchers(sign_token);

-- صف السند للقوائم: بدون صور التوقيع (ثقيلة) — تُضاف في imp_voucher لسند واحد
create or replace function public.imp_voucher_json(v public.imp_vouchers) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(v) - 'party_sig' - 'staff_sig' || jsonb_build_object(
    'no', case v.kind when 'payment' then 'ص-' else 'ق-' end || lpad(v.serial::text, 5, '0'),
    'party_signed', v.party_sig is not null,
    'staff_signed', v.staff_sig is not null,
    'vehicle', (select jsonb_build_object('id',x.id,'plate',x.plate,'vin',x.vin,'impound_no',x.impound_no,'make_model',x.make_model)
                  from imp_vehicles x where x.id = v.vehicle_id),
    'driver',  (select jsonb_build_object('id',d.id,'name',d.name,'phone',d.phone,'kind',d.kind)
                  from imp_drivers d where d.id = v.driver_id),
    'created_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.created_by), v.created_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.paid_by), v.paid_by),
    'staff_signed_name', coalesce((select nullif(display_name,'') from imp_staff where username = v.staff_signed_by), v.staff_signed_by))
$$;
revoke all on function public.imp_voucher_json(public.imp_vouchers) from public, anon, authenticated;

-- ---------- قراءة سند واحد (مع التوقيعات) ----------
create or replace function public.imp_voucher(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vouchers where id = p_id;
  if not found or not public.imp_voucher_can_see(s, v) then raise exception 'NOT_ALLOWED'; end if;
  return public.imp_voucher_json(v) || jsonb_build_object(
    'party_sig', v.party_sig, 'staff_sig', v.staff_sig,
    'can_staff_sign', s.role in ('manager','accountant') or v.created_by = s.username,
    'audit', (select coalesce(jsonb_agg(jsonb_build_object('username',username,'action',action,'changes',changes,'at',at) order by id),'[]')
                from imp_audit where voucher_id = v.id));
end $$;

-- مساعد: التحقق من صورة التوقيع
create or replace function public.imp_sig_ok(p text) returns boolean
language sql immutable as $$ select p like 'data:image/png;base64,%' and length(p) between 200 and 400000 $$;

-- ---------- توقيع الموظف من داخل النظام ----------
create or replace function public.imp_voucher_staff_sign(p_token text, p_id bigint, p_sig text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vouchers where id = p_id for update;
  if not found or not public.imp_voucher_can_see(s, v) then raise exception 'NOT_ALLOWED'; end if;
  if not (s.role in ('manager','accountant') or v.created_by = s.username) then raise exception 'NOT_ALLOWED'; end if;
  if v.status = 'cancelled' then raise exception 'السند ملغى'; end if;
  if v.staff_sig is not null then raise exception 'وقّع الموظف على هذا السند من قبل'; end if;
  if not public.imp_sig_ok(p_sig) then raise exception 'التوقيع غير صالح، وقّع مرة أخرى'; end if;
  update imp_vouchers set staff_sig = p_sig, staff_signed_by = s.username, staff_signed_at = now()
   where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_staff_sign', '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- صفحة توقيع الطرف الآخر (برابط الواتس، بدون دخول) ----------
create or replace function public.imp_voucher_public(p_sign text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.imp_vouchers; t uuid;
begin
  begin t := p_sign::uuid; exception when others then raise exception 'رابط غير صالح'; end;
  select * into v from imp_vouchers where sign_token = t;
  if not found then raise exception 'رابط غير صالح'; end if;
  return jsonb_build_object(
    'kind', v.kind,
    'no', case v.kind when 'payment' then 'ص-' else 'ق-' end || lpad(v.serial::text, 5, '0'),
    'date', v.voucher_date, 'amount', v.amount, 'party_name', v.party_name,
    'purpose', v.purpose, 'method', v.method, 'reference', v.reference, 'notes', v.notes,
    'status', v.status,
    'vehicle', (select coalesce(nullif(x.plate,''), nullif(x.vin,''), 'ملف '||x.id) from imp_vehicles x where x.id = v.vehicle_id),
    'staff_name', coalesce((select nullif(display_name,'') from imp_staff where username = coalesce(v.staff_signed_by, v.paid_by, v.created_by)),
                           coalesce(v.staff_signed_by, v.paid_by, v.created_by)),
    'party_signed', v.party_sig is not null, 'party_signed_at', v.party_signed_at);
end $$;

create or replace function public.imp_voucher_party_sign(p_sign text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v public.imp_vouchers; t uuid;
begin
  begin t := p_sign::uuid; exception when others then raise exception 'رابط غير صالح'; end;
  select * into v from imp_vouchers where sign_token = t for update;
  if not found then raise exception 'رابط غير صالح'; end if;
  if v.status = 'cancelled' then raise exception 'هذا السند ملغى'; end if;
  if v.party_sig is not null then raise exception 'تم التوقيع على هذا السند من قبل'; end if;
  if not public.imp_sig_ok(p_sig) then raise exception 'التوقيع غير صالح، وقّع مرة أخرى'; end if;
  update imp_vouchers set party_sig = p_sig, party_signed_at = now() where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, null, 'voucher_party_sign', jsonb_build_object('name', v.party_name));
  return jsonb_build_object('ok', true, 'at', v.party_signed_at);
end $$;
grant execute on function public.imp_voucher_public(text) to anon, authenticated;
grant execute on function public.imp_voucher_party_sign(text, text) to anon, authenticated;

-- ---------- توقيع الطرف الآخر على جهاز المؤسسة (أمام الموظف) ----------
create or replace function public.imp_voucher_party_sign_here(p_token text, p_id bigint, p_sig text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  select * into v from imp_vouchers where id = p_id for update;
  if not found or not public.imp_voucher_can_see(s, v) then raise exception 'NOT_ALLOWED'; end if;
  if v.status = 'cancelled' then raise exception 'السند ملغى'; end if;
  if v.party_sig is not null then raise exception 'تم التوقيع على هذا السند من قبل'; end if;
  if not public.imp_sig_ok(p_sig) then raise exception 'التوقيع غير صالح، وقّع مرة أخرى'; end if;
  update imp_vouchers set party_sig = p_sig, party_signed_at = now() where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_party_sign', jsonb_build_object('name', v.party_name, 'on_device', true));
  return jsonb_build_object('ok', true, 'at', v.party_signed_at);
end $$;
