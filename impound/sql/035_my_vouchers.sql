-- =====================================================================
-- «سنداتي»: كل موظف يرى أوامر الصرف التي صدرت له (مستفيد داخلي) ويوقّع عليها من حسابه
-- يُنفَّذ في Supabase → SQL Editor بعد 034. آمن لإعادة التنفيذ.
--
-- - السند يخص الموظف إذا كان هو المستفيد الداخلي المختار من القائمة (beneficiary_staff).
-- - يرى الموظف سنداته فقط: الموقّعة منه، وبانتظار توقيعه، والملغاة.
-- - يوقّع باستلام المبلغ من حسابه (يُحفظ في توقيع المستلم party_sig كما في رابط الواتساب).
-- - تعمل لكل الأدوار بما فيها السائق (imp_me_any).
-- =====================================================================

create index if not exists imp_vouchers_beneficiary on public.imp_vouchers(beneficiary_staff) where beneficiary_staff is not null;

-- قائمة سنداتي مع المجاميع
create or replace function public.imp_my_vouchers(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return (with f as (select * from imp_vouchers where beneficiary_staff = s.username)
    select jsonb_build_object(
      'rows', (select coalesce(jsonb_agg(public.imp_voucher_json(r) order by r.voucher_date desc, r.id desc), '[]')
                 from (select * from f order by voucher_date desc, id desc limit 300) r),
      'totals', jsonb_build_object(
        'count',   (select count(*) from f where status <> 'cancelled'),
        'amount',  (select coalesce(sum(amount),0) from f where status <> 'cancelled'),
        'signed',  (select count(*) from f where status <> 'cancelled' and party_sig is not null),
        'signed_amount', (select coalesce(sum(amount),0) from f where status <> 'cancelled' and party_sig is not null),
        'pending', (select count(*) from f where status <> 'cancelled' and party_sig is null),
        'pending_amount', (select coalesce(sum(amount),0) from f where status <> 'cancelled' and party_sig is null))));
end $$;

-- سند واحد من سنداتي (مع صور التوقيع)
create or replace function public.imp_my_voucher(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me_any(p_token);
  select * into v from imp_vouchers where id = p_id;
  if not found or v.beneficiary_staff is distinct from s.username then raise exception 'NOT_ALLOWED'; end if;
  return public.imp_voucher_json(v) || jsonb_build_object('party_sig', v.party_sig, 'staff_sig', v.staff_sig);
end $$;

-- توقيع الموظف المستفيد باستلام المبلغ من حسابه
create or replace function public.imp_my_voucher_sign(p_token text, p_id bigint, p_sig text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vouchers;
begin
  s := public.imp_me_any(p_token);
  select * into v from imp_vouchers where id = p_id for update;
  if not found or v.beneficiary_staff is distinct from s.username then raise exception 'NOT_ALLOWED'; end if;
  if v.status = 'cancelled' then raise exception 'السند ملغى'; end if;
  if v.party_sig is not null then raise exception 'تم التوقيع على هذا السند من قبل'; end if;
  if not public.imp_sig_ok(p_sig) then raise exception 'التوقيع غير صالح، وقّع مرة أخرى'; end if;
  update imp_vouchers set party_sig = p_sig, party_signed_at = now() where id = v.id returning * into v;
  insert into imp_audit(vehicle_id,voucher_id,username,action,changes)
  values (v.vehicle_id, v.id, s.username, 'voucher_party_sign', jsonb_build_object('name', v.party_name, 'own_account', true));
  return jsonb_build_object('ok', true, 'at', v.party_signed_at);
end $$;

-- عدد سنداتي بانتظار توقيعي (شارة التبويب)
create or replace function public.imp_my_vouchers_pending(p_token text) returns int
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return (select count(*) from imp_vouchers where beneficiary_staff = s.username and status <> 'cancelled' and party_sig is null);
end $$;
