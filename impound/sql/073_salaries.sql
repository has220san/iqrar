-- =====================================================================
-- نظام إيواء المركبات — الرواتب في الصندوق
-- يُنفَّذ في Supabase → SQL Editor بعد 034 و035. آمن لإعادة التنفيذ، ولا يغيّر أي سند سابق.
--
-- الراتب يُصرف على دفعات. كل دفعة = أمر صرف عادي (تصنيف «رواتب»، على المنشأة، مصروف)، فتدخل
-- في السندات والتقرير المالي و«سنداتي» وتوقيع الموظف كما هي، ومعها الشهر الذي تخصّه.
--
-- salary_month: شهر الراتب «YYYY-MM»، وقد يختلف عن تاريخ الصرف (راتب نوفمبر يُصرف في ديسمبر).
-- أوامر الصرف السابقة المصنّفة «رواتب» (أو لموظف وفي بيانها «راتب») تُحسب على شهر تاريخها
-- حتى يغيّره المحاسب بزر «تغيير الشهر».
-- =====================================================================

alter table public.imp_vouchers add column if not exists salary_month text;
alter table public.imp_vouchers drop constraint if exists imp_vouchers_salary_month_check;
alter table public.imp_vouchers add constraint imp_vouchers_salary_month_check
  check (salary_month is null or salary_month ~ '^\d{4}-(0[1-9]|1[0-2])$');

-- ---------- دفعات الرواتب (داخلية): الشهر وصاحب الراتب لكل أمر صرف غير ملغى ----------
-- emp: اسم الدخول، أو '~' ثم الاسم لمن كُتب اسمه يدوياً. الاسم اليدوي المطابق لموظف واحد يُحسب له.
create or replace function public.imp_salary_rows()
returns table(id bigint, month text, emp text, name text, amount numeric, status text)
language sql stable security definer set search_path = public as $$
  select v.id, coalesce(v.salary_month, to_char(v.voucher_date,'YYYY-MM')),
         coalesce(v.beneficiary_staff, m.username, '~' || lower(btrim(v.party_name))),
         btrim(v.party_name), v.amount, v.status
    from imp_vouchers v
    left join lateral (select min(t.username) username from imp_staff t
                        where v.beneficiary_staff is null
                          and lower(btrim(t.display_name)) = lower(btrim(v.party_name))
                       having count(*) = 1) m on true
   where v.kind = 'payment' and v.status in ('paid','issued')
     and (v.salary_month is not null
          or v.category ~ '(راتب|رواتب)'
          or (v.beneficiary_type = 'internal' and v.purpose ~ '(راتب|رواتب)'))
$$;
revoke all on function public.imp_salary_rows() from public, anon, authenticated;

-- ---------- الشهور: إجمالي المستلم في كل شهر ----------
create or replace function public.imp_salary_months(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; cur date := date_trunc('month', now() at time zone 'Asia/Riyadh')::date;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return (with r as (select * from public.imp_salary_rows()),
               m as (select distinct month from r
                     union select to_char(cur,'YYYY-MM')
                     union select to_char(cur - interval '1 month','YYYY-MM'))
    select jsonb_agg(jsonb_build_object('month', m.month,
             'total',   (select coalesce(sum(amount),0) from r where r.month = m.month and status = 'paid'),
             'people',  (select count(distinct emp)     from r where r.month = m.month and status = 'paid'),
             'count',   (select count(*)                from r where r.month = m.month and status = 'paid'),
             'pending', (select coalesce(sum(amount),0) from r where r.month = m.month and status = 'issued'))
           order by m.month desc) from m);
end $$;

-- ---------- شهر واحد: الموظفون، وإجمالي ما استلمه كل موظف، ودفعاته ----------
-- يظهر كل موظف نشط ولو لم يستلم شيئاً، ومن كُتب اسمه يدوياً واستلم راتباً خلال سنة قبل هذا الشهر.
create or replace function public.imp_salary_month(p_token text, p_month text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; m0 date;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if coalesce(p_month,'') !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'الشهر غير صحيح'; end if;
  m0 := (p_month || '-01')::date;
  return (with r as (select * from public.imp_salary_rows()),
      p as (select x.emp, v.id, v.voucher_date, x.amount, x.status, v.method, v.reference, v.purpose, v.notes,
                   'ص-' || lpad(v.serial::text, 5, '0') no, v.party_sig is not null signed
              from r x join imp_vouchers v on v.id = x.id where x.month = p_month),
      e as (select username emp, coalesce(nullif(display_name,''), username) name, role, active, false manual
              from imp_staff where active or username in (select emp from p)
            union all
            select emp, max(name), null, true, true from r
             where left(emp,1) = '~' and month <= p_month and month >= to_char(m0 - interval '12 months','YYYY-MM')
             group by emp)
    select jsonb_build_object('month', p_month,
      'total',   (select coalesce(sum(amount),0) from p where status = 'paid'),
      'pending', (select coalesce(sum(amount),0) from p where status = 'issued'),
      'people',  (select count(distinct emp) from p where status = 'paid'),
      'staff', (select coalesce(jsonb_agg(jsonb_build_object('key', e.emp, 'name', e.name, 'role', e.role,
                  'active', e.active, 'manual', e.manual,
                  'total',   (select coalesce(sum(amount),0) from p where p.emp = e.emp and status = 'paid'),
                  'pending', (select coalesce(sum(amount),0) from p where p.emp = e.emp and status = 'issued'),
                  'payments', (select coalesce(jsonb_agg(to_jsonb(p) - 'emp' order by p.voucher_date, p.id), '[]')
                                 from p where p.emp = e.emp)) order by e.name), '[]') from e)));
end $$;

-- بيان الدفعة: «دفعة من راتب شهر ديسمبر 2026»
create or replace function public.imp_salary_purpose(p_month text) returns text
language sql immutable as $$
  select 'دفعة من راتب شهر ' || (array['يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'])[right(p_month,2)::int]
         || ' ' || left(p_month,4)
$$;

-- ---------- صرف دفعة ----------
-- p_data: client_ref, amount, voucher_date, method, reference, notes، و staff (اسم الدخول) أو name (كتابة يدوية)
create or replace function public.imp_salary_pay(p_token text, p_month text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if coalesce(p_month,'') !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'الشهر غير صحيح'; end if;
  r := public.imp_voucher_save(p_token, jsonb_build_object(
         'kind','payment', 'client_ref', p_data->>'client_ref', 'amount', p_data->>'amount',
         'voucher_date', coalesce(nullif(p_data->>'voucher_date',''), (now() at time zone 'Asia/Riyadh')::date::text),
         'method', coalesce(nullif(p_data->>'method',''),'cash'), 'reference', p_data->>'reference',
         'notes', p_data->>'notes', 'category','رواتب',
         'purpose', public.imp_salary_purpose(p_month),
         'beneficiary_type','internal', 'beneficiary_staff', p_data->>'staff', 'party_name', p_data->>'name',
         'cost_bearer','establishment', 'paid_now', true));
  -- الضغط مرتين يعيد السند نفسه، فلا تُسجَّل الدفعة مرتين
  if coalesce((r->>'duplicate')::boolean, false) then return r; end if;
  update imp_vouchers set salary_month = p_month where id = (r->>'id')::bigint;
  return r || jsonb_build_object('salary_month', p_month);
end $$;

-- ---------- نقل دفعة إلى شهر آخر ----------
-- الشهر مكتوب في بيان الدفعة المصروفة من هذه الشاشة، فيتغيّر معه، ولا يتغيّر بعد توقيع الموظف عليه.
create or replace function public.imp_salary_set_month(p_token text, p_id bigint, p_month text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; old text; v public.imp_vouchers;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if coalesce(p_month,'') !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'الشهر غير صحيح'; end if;
  select * into v from imp_vouchers where id = p_id for update;
  select month into old from public.imp_salary_rows() where id = p_id;
  if not found then raise exception 'هذا السند ليس دفعة راتب'; end if;
  if v.purpose = public.imp_salary_purpose(old) then
    if v.party_sig is not null then raise exception 'وقّع الموظف على هذه الدفعة لشهرها الحالي. ألغِ السند وأصدر دفعة جديدة للشهر الصحيح'; end if;
    v.purpose := public.imp_salary_purpose(p_month);
  end if;
  update imp_vouchers set salary_month = p_month, purpose = v.purpose where id = p_id;
  insert into imp_audit(voucher_id, username, action, changes)
  values (p_id, s.username, 'salary_month', jsonb_build_object('old', old, 'new', p_month));
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.imp_salary_months(text) to anon, authenticated;
grant execute on function public.imp_salary_month(text, text) to anon, authenticated;
grant execute on function public.imp_salary_pay(text, text, jsonb) to anon, authenticated;
grant execute on function public.imp_salary_set_month(text, bigint, text) to anon, authenticated;

-- النتيجة: الرواتب المسجّلة سابقاً في السندات، لكل شهر
select month as "الشهر", count(distinct emp) as "الموظفون", count(*) as "الدفعات", sum(amount) as "المستلم"
  from public.imp_salary_rows() where status = 'paid' group by 1 order by 1 desc;
