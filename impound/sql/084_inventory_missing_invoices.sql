-- =====================================================================
-- الجرد: فواتير المركبات التي لم تُجرد، وإفادة واحدة للباقي
-- يُنفَّذ في Supabase → SQL Editor بعد 076 و081. آمن لإعادة التنفيذ. لا يغيّر أي بيانات عند تنفيذه.
--
-- - نتيجة الجرد تفصل المركبات التي لم تُجرد: التي لها فاتورة (الأرجح أنها خرجت ولم يُسجَّل خروجها)
--   والتي بلا فاتورة. المطابقة بأمر الخروج في النظام، ثم باللوحة في أرشيف فواتير النقليات.
--   الفاتورة قبل دخول المركبة لا تُحسب، لأنها لدخول سابق.
-- - بعد «تم الانتهاء» يستطيع الحارس الإجابة عن كل الباقي مرة واحدة: «ليست في الحوش».
-- - لا يُسجَّل خروج أي مركبة تلقائياً.
-- =====================================================================
do $m$ begin
  if to_regprocedure('public.imp_inv_find_desc(text,bigint,text,text,text,text,text)') is null then
    raise exception 'نفّذ ملفات الجرد أولاً بالترتيب: 074 ثم 075 ثم 076. لم يتغير شيء.'; end if;
  if to_regclass('public.imp_nq_invoices') is null then
    raise exception 'نفّذ الملف 081 أولاً (أرشيف الفواتير). لم يتغير شيء.'; end if;
end $m$;

-- أحدث فاتورة سارية لكل مركبة لم تُجرد (المحاسب والمدير)
create or replace function public.imp_inv_invoices(p_token text, p_inv bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  select * into i from imp_inv where id=p_inv;
  if not found then raise exception 'الجرد غير موجود'; end if;
  return (select coalesce(jsonb_object_agg(v.id, jsonb_build_object('number',f.number,'at',f.at,'customer',f.customer,'total',f.total,
            'state',f.state,'no_entry',v.entry_at is null)),'{}')
    from imp_inv_expected e join imp_vehicles v on v.id=e.vehicle_id
    cross join lateral (
      select * from (
        select coalesce(nullif(r.nq_invoice_no,''), 'IMP-'||lpad(r.invoice_no::text,6,'0'), '') number,
               coalesce(r.paid_at, r.nq_invoice_at, r.exit_issued_at, r.requested_at) at, r.customer_name customer, r.amount total, r.state, 0 o
          from imp_releases r where r.vehicle_id=v.id and r.state in ('paid','exit_issued')
        union all
        select n.number, n.invoice_at, n.customer_name, n.total, 'archive', 1
          from imp_nq_invoices n
         where public.imp_plate_key(v.plate) <> '' and n.plate_key = public.imp_plate_key(v.plate) and not n.cancelled
           and (v.entry_at is null or n.invoice_at is null or n.invoice_at >= v.entry_at - interval '1 day')
      ) q order by q.o, q.at desc nulls last limit 1) f
    where e.inv_id=i.id and v.site=i.site and public.imp_counted(v.status)
      and not exists (select 1 from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=v.id));
end $$;

-- إفادة واحدة لكل ما لم يُجب عنه: ليست في الحوش ولا يُعرف مكانها
create or replace function public.imp_inv_check_rest(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; n int;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if i.finished_at is null then raise exception 'اضغط «تم الانتهاء من جرد حوش» أولاً'; end if;
  insert into imp_inv_checks(inv_id,vehicle_id,answer,note,checked_by)
    select i.id, (x->>'id')::bigint, 'unknown', 'ليست في الحوش', s.username
      from jsonb_array_elements(public.imp_inv_uncounted(i)) x where x->'check' = 'null'::jsonb
  on conflict (inv_id,vehicle_id) do nothing;
  get diagnostics n = row_count;
  insert into imp_audit(username,action,changes) values (s.username,'inv_check_rest',jsonb_build_object('inv',i.id,'site',i.site,'count',n));
  return jsonb_build_object('count',n);
end $$;

notify pgrst, 'reload schema';
