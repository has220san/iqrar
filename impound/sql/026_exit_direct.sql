-- =====================================================================
-- أمر خروج مباشر من المحاسب أو المدير (بدون طلب من الاستقبال)
-- يُنفَّذ في Supabase → SQL Editor بعد 025. آمن لإعادة التنفيذ.
--
-- 1) بفاتورة من نظام الفواتير (NQ): يبحث المحاسب في ملف المركبة عن فاتورتها في نظام الفواتير
--    (باللوحة أو رقم الفاتورة)، فيظهر المبلغ المستلم وطريقة الدفع، ويُصدر أمر الخروج مباشرة.
--    الفاتورة الواحدة لا تُستخدم لأكثر من أمر خروج.
-- 2) بدون فاتورة: للمدير والمحاسب فقط، بسبب مكتوب. لا يُسجَّل مبلغ.
-- الأمر يصدر برمز وباركود صالح 7 أيام مثل العادي، ويصل للحراس للتجهيز، ويُلغى من 024 عند الحاجة.
-- =====================================================================

alter table public.imp_releases add column if not exists release_kind text not null default 'normal';
alter table public.imp_releases add column if not exists direct_reason text not null default '';
alter table public.imp_releases add column if not exists nq_invoice_at timestamptz;

do $$
declare c text;
begin
  -- نوع الطلب
  if not exists (select 1 from pg_constraint where conrelid = 'public.imp_releases'::regclass and conname = 'imp_releases_kind_check') then
    alter table public.imp_releases add constraint imp_releases_kind_check check (release_kind in ('normal','nq_direct','no_invoice'));
  end if;
  -- المبلغ: صفر مسموح لأمر الخروج بدون فاتورة فقط
  for c in select conname from pg_constraint
           where conrelid = 'public.imp_releases'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%amount > %' loop
    execute format('alter table public.imp_releases drop constraint %I', c);
  end loop;
  if not exists (select 1 from pg_constraint where conrelid = 'public.imp_releases'::regclass and conname = 'imp_releases_amount_kind') then
    alter table public.imp_releases add constraint imp_releases_amount_kind
      check (amount > 0 or (release_kind = 'no_invoice' and amount = 0));
  end if;
end $$;

-- p_mode: 'invoice' أو 'no_invoice'
-- p_data للفاتورة: {nq_no, amount, customer_name, customer_phone, pay, invoice_at}
--        بدون فاتورة: {reason, customer_name, customer_phone}
create or replace function public.imp_exit_direct(p_token text, p_vehicle bigint, p_mode text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; r public.imp_releases; c text; i int := 0;
        nq text := upper(btrim(coalesce(p_data->>'nq_no','')));
        amt numeric := nullif(regexp_replace(coalesce(p_data->>'amount',''),'[^0-9.]','','g'),'')::numeric;
        why text := btrim(coalesce(p_data->>'reason',''));
        pay text := coalesce(p_data->>'pay','');
        meth text;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if p_mode not in ('invoice','no_invoice') then raise exception 'اختر: بفاتورة أو بدون فاتورة'; end if;
  select * into v from imp_vehicles where id = p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status not in (1,2) then
    raise exception 'لا يمكن إصدار أمر خروج لمركبة حالتها: %',
      case v.status when 3 then 'في النقل' when 4 then 'طلب أمر خروج قائم' when 5 then 'صدر لها أمر خروج' when 7 then 'خرجت' else v.status::text end;
  end if;
  if exists (select 1 from imp_releases where vehicle_id = v.id and state in ('awaiting_payment','paid','exit_issued')) then
    raise exception 'يوجد طلب أمر خروج مفتوح لهذه المركبة';
  end if;

  if p_mode = 'invoice' then
    if nq = '' then raise exception 'اختر الفاتورة من نظام الفواتير'; end if;
    if amt is null or amt <= 0 then raise exception 'مبلغ الفاتورة غير صالح'; end if;
    if exists (select 1 from imp_releases where upper(nq_invoice_no) = nq) then
      raise exception 'الفاتورة % استُخدمت لأمر خروج سابق', nq;
    end if;
    meth := case when pay ~* '(نقد|cash)' then 'cash' when pay ~* '(مدى|mada|شبكة|card)' then 'card'
                 when pay ~* '(تحويل|transfer)' then 'transfer' end;
  else
    if why = '' then raise exception 'اكتب سبب أمر الخروج بدون فاتورة'; end if;
  end if;

  loop
    c := lpad((floor(random()*1000000))::int::text, 6, '0');
    exit when not exists (select 1 from imp_releases where exit_code = c);
    i := i + 1; if i > 50 then raise exception 'تعذّر توليد رمز، حاول مرة أخرى'; end if;
  end loop;

  insert into imp_releases(vehicle_id, prev_status, amount, customer_name, customer_phone, note, state, requested_by,
      release_kind, direct_reason, nq_invoice_no, nq_invoice_at, pay_method, paid_by, paid_at,
      exit_code, exit_issued_by, exit_issued_at, exit_expires_at)
  values (v.id, v.status, case when p_mode = 'invoice' then round(amt, 2) else 0 end,
      btrim(coalesce(p_data->>'customer_name','')), regexp_replace(coalesce(p_data->>'customer_phone',''),'\D','','g'),
      case when p_mode = 'invoice' then 'من فاتورة نظام الفواتير ' || nq else 'بدون فاتورة: ' || why end,
      'exit_issued', s.username,
      case when p_mode = 'invoice' then 'nq_direct' else 'no_invoice' end, why,
      case when p_mode = 'invoice' then nq end, case when p_mode = 'invoice' then nullif(p_data->>'invoice_at','')::timestamptz end,
      meth, case when p_mode = 'invoice' then s.username end, case when p_mode = 'invoice' then now() end,
      c, s.username, now(), now() + interval '7 days')
  returning * into r;
  update imp_vehicles set status = 5, updated_by = s.username, updated_at = now() where id = v.id;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (v.id, s.username, case when p_mode = 'invoice' then 'exit_direct_invoice' else 'exit_no_invoice' end,
          jsonb_build_object('release', r.id, 'nq', r.nq_invoice_no, 'amount', r.amount, 'pay', pay, 'reason', why));
  return public.imp_release_json(r);
end $$;
