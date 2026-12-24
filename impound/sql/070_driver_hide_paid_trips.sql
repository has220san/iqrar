-- =====================================================================
-- نظام إيواء المركبات — المشوار المدفوع يختفي من حساب السائق
-- يُنفَّذ في Supabase → SQL Editor بعد 048. آمن لإعادة التنفيذ، ولا يغيّر أي قيد ولا رصيد.
--
-- الدفعات تُسجَّل مبالغ عامة غير مربوطة بمركبة، فتُوزَّع على المستحقات بالأقدم أولاً:
-- المشوار «مدفوع» إذا غطّى مجموع المدين (دفعات وخصومات) كل ما للسائق حتى هذا المشوار.
-- المشوار المغطّى جزئياً أو بانتظار المراجعة يبقى ظاهراً.
-- الكشف يعيد العلامة paid مع كل قيد، والشاشة تخفي المدفوع عن السائق وتُظهره للمحاسب والمدير.
-- =====================================================================

create or replace function public.imp_da_statement(p_token text, p_driver bigint default null, p_month text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; m0 date; m1 date; tot_debit numeric;
begin
  s := public.imp_me_any(p_token);
  did := public.imp_da_driver_for(s, p_driver);
  if coalesce(p_month,'') ~ '^\d{4}-\d{2}$' then
    m0 := (p_month || '-01')::date; m1 := (m0 + interval '1 month')::date;
  end if;
  select coalesce(sum(debit),0) into tot_debit from imp_da_entries where driver_id=did and status='approved';
  return jsonb_build_object(
    'driver',(select jsonb_build_object('id',id,'name',name,'phone',phone,'bear_pct',bear_pct) from imp_drivers where id=did),
    'balance',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved'),
    'pending_amount',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='pending'),
    'month',coalesce(to_char(m0,'YYYY-MM'),''),
    'opening',case when m0 is null then 0 else
       (select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved' and entry_date < m0) end,
    'months',(select coalesce(jsonb_agg(x order by x desc),'[]') from
       (select distinct to_char(entry_date,'YYYY-MM') x from imp_da_entries where driver_id=did) q),
    'entries',(select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'driver_id' - 'client_ref'
         || jsonb_build_object('pre_name', coalesce((select display_name from imp_staff where username = e.pre_by), e.pre_by),
              -- مشوار معتمد غطّته الدفعات كاملاً (الأقدم أولاً)
              'paid', e.kind = 'trip' and e.status = 'approved' and e.credit > 0 and coalesce(c.upto <= tot_debit, false))
         order by e.entry_date, e.id),'[]')
       from imp_da_entries e
       left join (select id, sum(credit) over (order by entry_date, id) upto
                    from imp_da_entries where driver_id=did and status='approved' and credit > 0) c on c.id = e.id
       where e.driver_id=did
         and (m0 is null or (e.entry_date >= m0 and e.entry_date < m1))));
end $$;
