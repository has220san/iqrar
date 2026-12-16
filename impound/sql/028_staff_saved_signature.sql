-- =====================================================================
-- توقيع محفوظ للموظف (مثل المحاسب صديق المعافا) يُوضع تلقائياً على السندات التي يصدرها
-- يُنفَّذ في Supabase → SQL Editor بعد 017 و 027. آمن لإعادة التنفيذ.
--
-- - صورة التوقيع تُحفظ في جدول imp_staff_sigs داخل القاعدة، لا في المستودع (المستودع عام).
--   الصورة نفسها تُرفع بملف منفصل خارج المستودع (028b_sadiq_signature.sql).
-- - عند إصدار سند (أمر صرف أو سند قبض) من موظف له توقيع محفوظ، يُعتمد توقيعه
--   في خانة «المُسلِّم (المحاسب)» تلقائياً بوقت الإصدار.
-- - للسندات القديمة غير الموقّعة: imp_voucher_staff_sign_saved يعتمد التوقيع المحفوظ بضغطة زر.
-- =====================================================================

create table if not exists public.imp_staff_sigs (
  username   text primary key references public.imp_staff(username) on delete cascade,
  data       text not null check (public.imp_sig_ok(data)),
  updated_at timestamptz not null default now()
);
alter table public.imp_staff_sigs enable row level security;   -- بلا سياسات: لا قراءة مباشرة

-- ---------- التوقيع التلقائي عند الإصدار ----------
create or replace function public.imp_voucher_auto_sign() returns trigger
language plpgsql security definer set search_path = public as $$
declare sg text;
begin
  if new.staff_sig is null and new.created_by is not null then
    select data into sg from imp_staff_sigs where username = new.created_by;
    if sg is not null then
      new.staff_sig := sg; new.staff_signed_by := new.created_by; new.staff_signed_at := now();
    end if;
  end if;
  return new;
end $$;
revoke all on function public.imp_voucher_auto_sign() from public, anon, authenticated;

drop trigger if exists imp_vouchers_auto_sign on public.imp_vouchers;
create trigger imp_vouchers_auto_sign before insert on public.imp_vouchers
  for each row execute function public.imp_voucher_auto_sign();

-- ---------- هل للموظف الحالي توقيع محفوظ؟ (لزر الاعتماد في السندات القديمة) ----------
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
    'has_saved_sig', exists (select 1 from imp_staff_sigs where username = s.username),
    'audit', (select coalesce(jsonb_agg(jsonb_build_object('username',username,'action',action,'changes',changes,'at',at) order by id),'[]')
                from imp_audit where voucher_id = v.id));
end $$;

-- ---------- اعتماد التوقيع المحفوظ على سند غير موقّع ----------
create or replace function public.imp_voucher_staff_sign_saved(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; sg text;
begin
  s := public.imp_me(p_token);
  select data into sg from imp_staff_sigs where username = s.username;
  if sg is null then raise exception 'لا يوجد توقيع محفوظ لك'; end if;
  return public.imp_voucher_staff_sign(p_token, p_id, sg);
end $$;
grant execute on function public.imp_voucher_staff_sign_saved(text, bigint) to anon, authenticated;
