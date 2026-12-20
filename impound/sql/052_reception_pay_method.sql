-- =====================================================================
-- طريقة الدفع يحددها الاستقبال
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor. آمن لإعادة التنفيذ.
--
-- 1) موظف الاستقبال يختار طريقة الدفع مع المبلغ عند الإرسال للصندوق:
--    نقدي، مدى، تحويل، تابي، تمارا، آجل.
-- 2) أمين الصندوق يرى الطريقة المحددة ولا يغيّرها. إذا أراد العميل طريقة أخرى
--    يُرجع الطلب للاستقبال كما في الاعتراض على المبلغ.
-- 3) الطلبات المرسلة قبل هذا التحديث (بلا طريقة) يختار لها الصندوق الطريقة كما كان.
-- 4) تعديل الفاتورة وأمر الخروج المباشر من فاتورة NQ يقبلان الطرق الجديدة.
-- =====================================================================

-- ---------- الطرق المسموحة ----------
create or replace function public.imp_pay_ok(p text) returns boolean
language sql immutable as $$ select coalesce(p,'') in ('cash','card','transfer','tabby','tamara','credit') $$;

do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.imp_releases'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%pay_method%' loop
    execute format('alter table public.imp_releases drop constraint %I', c);
  end loop;
  alter table public.imp_releases add constraint imp_releases_pay_method_check
    check (pay_method is null or pay_method in ('cash','card','transfer','tabby','tamara','credit'));
end $$;

-- ---------- الاستقبال: المبلغ وطريقة الدفع إلى الصندوق ----------
drop function if exists public.imp_release_request(text, bigint, numeric, text, text, text);
create or replace function public.imp_release_request(p_token text, p_vehicle bigint, p_amount numeric,
    p_customer_name text default '', p_customer_phone text default '', p_note text default '', p_method text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb; r public.imp_releases;
begin
  s := public.imp_me(p_token);
  if not public.imp_pay_ok(p_method) then raise exception 'اختر طريقة الدفع'; end if;
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_release_request_base(p_token, p_vehicle, p_amount, p_customer_name, p_customer_phone, p_note);
  update imp_releases set pay_method = p_method where id = (res->>'id')::bigint returning * into r;
  update imp_audit set changes = changes || jsonb_build_object('method', p_method)
  where id = (select max(id) from imp_audit where vehicle_id = r.vehicle_id and action = 'release_request');
  return public.imp_release_json(r);
end $$;

-- ---------- الصندوق: القبض بالطريقة التي حددها الاستقبال ----------
create or replace function public.imp_release_pay(p_token text, p_release bigint, p_method text,
    p_note text default '', p_nq_no text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; nq text := nullif(btrim(coalesce(p_nq_no,'')),''); m text;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if nq is not null and nq !~ '^[A-Z]{1,6}-\d{4}-\d{3,}$' then raise exception 'رقم فاتورة غير صالح: %', nq; end if;
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state = 'cancelled' then raise exception 'أُلغي هذا الطلب من الاستقبال'; end if;
  if r.state <> 'awaiting_payment' then
    -- إعادة إرسال نفس الفاتورة بعد انقطاع الشبكة: ليست خطأ
    if nq is not null and r.nq_invoice_no = nq then return public.imp_release_json(r); end if;
    raise exception 'تم سداد هذا الطلب من قبل (فاتورة %)',
      coalesce(r.nq_invoice_no, 'IMP-'||lpad(r.invoice_no::text,6,'0'));
  end if;
  -- الطريقة التي حددها الاستقبال هي المعتمدة؛ الطلبات القديمة بلا طريقة يختارها الصندوق
  m := coalesce(r.pay_method, p_method);
  if not public.imp_pay_ok(m) then raise exception 'اختر طريقة الدفع'; end if;
  update imp_releases set state='paid', invoice_no=nextval('public.imp_invoice_seq'), nq_invoice_no=nq,
         pay_method=m, pay_note=btrim(coalesce(p_note,'')), paid_by=s.username, paid_at=now()
  where id=r.id returning * into r;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'payment',jsonb_build_object('release',r.id,'invoice_no',r.invoice_no,
          'nq_invoice_no',r.nq_invoice_no,'amount',r.amount,'method',m));
  return public.imp_release_json(r);
end $$;

-- ---------- تعديل الفاتورة: الطرق الجديدة ----------
create or replace function public.imp_release_edit(p_token text, p_release bigint,
    p_customer_name text, p_customer_phone text, p_items jsonb, p_method text,
    p_note text default '', p_reason text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; old jsonb; it jsonb; v_items jsonb := '[]'; v_total numeric := 0;
        d text; a numeric; why text := btrim(coalesce(p_reason,''));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if why = '' then raise exception 'اكتب سبب التعديل'; end if;
  if not public.imp_pay_ok(p_method) then raise exception 'اختر طريقة الدفع'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'أضف بنداً واحداً على الأقل'; end if;
  if jsonb_array_length(p_items) > 30 then raise exception 'عدد البنود كبير'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    d := btrim(coalesce(it->>'desc',''));
    a := round(nullif(btrim(coalesce(it->>'amount','')),'')::numeric, 2);
    if d = '' then raise exception 'اكتب وصف كل بند'; end if;
    if a is null or a <= 0 then raise exception 'مبلغ البند «%» غير صالح', d; end if;
    v_items := v_items || jsonb_build_array(jsonb_build_object('desc', d, 'amount', a));
    v_total := v_total + a;
  end loop;
  if v_total > 1000000 then raise exception 'الإجمالي كبير جداً'; end if;

  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  if r.state not in ('paid','exit_issued') or r.invoice_no is null then raise exception 'لا تُعدّل إلا فاتورة مسددة'; end if;

  old := jsonb_build_object('customer_name',r.customer_name,'customer_phone',r.customer_phone,'amount',r.amount,
           'items',coalesce(r.items, jsonb_build_array(jsonb_build_object('desc','أجور إيواء','amount',r.amount))),
           'pay_method',r.pay_method,'pay_note',r.pay_note);
  update imp_releases set customer_name=btrim(coalesce(p_customer_name,'')), customer_phone=btrim(coalesce(p_customer_phone,'')),
         items=v_items, amount=v_total, pay_method=p_method, pay_note=btrim(coalesce(p_note,'')),
         edited_by=s.username, edited_at=now(), edit_count=edit_count+1
  where id=r.id returning * into r;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id, s.username, 'invoice_edit', jsonb_build_object('release',r.id,
          'invoice',coalesce(r.nq_invoice_no,'IMP-'||lpad(r.invoice_no::text,6,'0')),'reason',why,'old',old,
          'new',jsonb_build_object('customer_name',r.customer_name,'customer_phone',r.customer_phone,'amount',r.amount,
                 'items',r.items,'pay_method',r.pay_method,'pay_note',r.pay_note)));
  return public.imp_release_json(r) || jsonb_build_object('edit_reason', why);
end $$;

-- ---------- أمر الخروج المباشر من فاتورة NQ: تمييز تابي وتمارا والآجل ----------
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
    meth := case when pay ~* '(تابي|tabby)' then 'tabby' when pay ~* '(تمارا|tamara)' then 'tamara'
                 when pay ~* '(آجل|اجل|credit)' then 'credit'
                 when pay ~* '(نقد|cash)' then 'cash' when pay ~* '(مدى|mada|شبكة|card)' then 'card'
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

-- فحص سريع: يجب أن تظهر true ثم false
select public.imp_pay_ok('tabby') as tabby_ok, public.imp_pay_ok('cheque') as cheque_ok;
