-- =====================================================================
-- نظام إيواء المركبات — حذف القيود، مشوار بدون أجرة، واستعلام السائق عن المركبات
-- يُنفَّذ في Supabase → SQL Editor بعد 009 و 016. آمن لإعادة التنفيذ.
--
-- 1) المحاسب والمدير يحذفان أي قيد من كشف السائق نهائياً، بسبب مكتوب.
--    يُحفظ القيد كاملاً في imp_audit (da_delete) قبل حذفه.
-- 2) السائق يسجّل مشواراً بدون أجرة إذا كانت المركبة قد خرجت (صدر لها أمر خروج وخرجت).
--    يبقى بانتظار المراجعة، والمحاسب يكتب الأجرة عند الاعتماد.
-- 3) السائق يستعلم عن المركبات الموجودة في الحجز والتي خرجت: اللوحة، النوع، اللون، الموقع، الحالة، تاريخ الدخول والخروج.
--    بدون صور ولا بيانات المالك.
-- =====================================================================

-- ---------- 1) حذف قيد (المحاسب والمدير) ----------
create or replace function public.imp_da_delete(p_token text, p_id bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الحذف'; end if;
  select * into e from imp_da_entries where id = p_id for update;
  if not found then raise exception 'القيد غير موجود أو حُذف من قبل'; end if;
  insert into imp_audit(username, action, changes)
  values (s.username, 'da_delete', jsonb_build_object('entry', e.id, 'driver', e.driver_id, 'reason', btrim(p_reason), 'row', to_jsonb(e)));
  delete from imp_da_entries where id = e.id;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- 2) تسجيل قيد: مثل 009، مع مشوار بدون أجرة للمركبة التي خرجت ----------
create or replace function public.imp_da_submit(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; e public.imp_da_entries; k text := coalesce(p_data->>'kind','');
        amt numeric := nullif(regexp_replace(coalesce(p_data->>'amount',''),'[^0-9.\-]','','g'),'')::numeric;
        is_driver boolean; pk text; vid bigint; qr text := btrim(coalesce(p_data->>'qr_raw',''));
        inv text := btrim(coalesce(p_data->>'invoice_no','')); vat text := regexp_replace(coalesce(p_data->>'vat_no',''),'\D','','g');
        dup bigint; ph text[]; vst smallint; no_amt boolean := false;
begin
  s := public.imp_me_any(p_token);
  is_driver := s.role = 'driver';
  did := public.imp_da_driver_for(s, nullif(p_data->>'driver_id','')::bigint);

  if (p_data->>'client_ref') is not null then
    select * into e from imp_da_entries where client_ref = (p_data->>'client_ref')::uuid;
    if found then return jsonb_build_object('id',e.id,'duplicate',true); end if;
  end if;

  if is_driver and k not in ('trip','expense') then raise exception 'NOT_ALLOWED'; end if;
  if k not in ('opening','trip','expense','payment','deduction','adjust','other') then raise exception 'نوع القيد غير معروف'; end if;
  pk := public.imp_norm_plate(p_data->>'plate');
  if pk <> '' then
    select id, status into vid, vst from imp_vehicles where plate_key = pk order by id desc limit 1;
  end if;
  -- مشوار بدون أجرة: للسائق فقط، وللمركبة التي صدر لها أمر خروج وخرجت. المحاسب يحدد الأجرة عند الاعتماد
  if (amt is null or amt = 0) and k = 'trip' and is_driver then
    if vid is null then raise exception 'اكتب الأجرة، أو اكتب لوحة مركبة مسجّلة في الحجز'; end if;
    if vst <> 7 then raise exception 'هذه المركبة لم تخرج بعد، فاكتب الأجرة'; end if;
    no_amt := true; amt := 0;
  end if;
  if not no_amt and (amt is null or amt = 0) then raise exception 'اكتب المبلغ'; end if;
  if amt < 0 and k not in ('opening','adjust') then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
  if k = 'trip' and btrim(coalesce(p_data->>'plate','')) = '' and btrim(coalesce(p_data->>'description','')) = '' then
    raise exception 'اكتب رقم لوحة المركبة المنقولة أو وصف المشوار';
  end if;
  if k = 'expense' and btrim(coalesce(p_data->>'description','')) = '' and btrim(coalesce(p_data->>'vendor','')) = '' then
    raise exception 'اكتب بيان المصروف (مثلاً: ديزل)';
  end if;
  ph := array(select x from jsonb_array_elements_text(coalesce(p_data->'photos','[]')) x where x like 'v/%');
  if is_driver and k = 'expense' and coalesce(array_length(ph,1),0) = 0 then
    raise exception 'أرفق صورة الفاتورة';
  end if;

  -- الفاتورة مسجلة من قبل؟
  select id into dup from imp_da_entries
   where status <> 'rejected' and ((qr <> '' and md5(qr_raw) = md5(qr)) or (vat <> '' and inv <> '' and vat_no = vat and invoice_no = inv))
   limit 1;
  if dup is not null then raise exception 'هذه الفاتورة مسجلة من قبل (قيد رقم %)', dup; end if;

  insert into imp_da_entries(client_ref, driver_id, entry_date, kind, description, debit, credit, status,
      plate, vehicle_id, from_place, to_place, entry_mode, invoice_no, vendor, vat_no, invoice_at, vat_amount, qr_raw,
      photos, notes, requested, created_by, reviewed_by, reviewed_at)
  values (nullif(p_data->>'client_ref','')::uuid, did,
      coalesce(nullif(p_data->>'entry_date','')::date, (now() at time zone 'Asia/Riyadh')::date), k,
      btrim(coalesce(p_data->>'description','')),
      case when k in ('payment','deduction') then amt when amt < 0 then -amt else 0 end,
      case when k in ('payment','deduction') then 0 when amt > 0 then amt else 0 end,
      case when is_driver then 'pending' else 'approved' end,
      btrim(coalesce(p_data->>'plate','')), vid, btrim(coalesce(p_data->>'from_place','')), btrim(coalesce(p_data->>'to_place','')),
      case when k='expense' then coalesce(nullif(p_data->>'entry_mode',''),'manual') else '' end,
      inv, btrim(coalesce(p_data->>'vendor','')), vat, nullif(p_data->>'invoice_at','')::timestamptz,
      nullif(regexp_replace(coalesce(p_data->>'vat_amount',''),'[^0-9.]','','g'),'')::numeric, qr,
      ph, btrim(coalesce(p_data->>'notes','')), case when is_driver and not no_amt then amt end, s.username,
      case when is_driver then null else s.username end, case when is_driver then null else now() end)
  returning * into e;
  insert into imp_audit(username,action,changes) values (s.username,'da_submit',jsonb_build_object('entry',e.id,'driver',did,'kind',k,'amount',amt));
  return jsonb_build_object('id',e.id,'status',e.status);
end $$;


-- ---------- اعتماد المحاسب: يكتب الأجرة للمشوار الذي سُجّل بدونها ----------
create or replace function public.imp_da_review(p_token text, p_id bigint, p_action text, p_amount numeric default null, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries; is_debit boolean;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  select * into e from imp_da_entries where id=p_id for update;
  if not found then raise exception 'القيد غير موجود'; end if;
  is_debit := e.debit > 0 or (e.credit = 0 and e.kind in ('payment','deduction'));
  if p_action = 'approve' then
    if e.status <> 'pending' then raise exception 'القيد ليس بانتظار المراجعة'; end if;
    if p_amount is not null and p_amount <= 0 then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
    if p_amount is null and e.debit = 0 and e.credit = 0 then raise exception 'اكتب الأجرة قبل الاعتماد'; end if;
    update imp_da_entries set status='approved',
      credit = case when not is_debit and p_amount is not null then p_amount else credit end,
      debit  = case when is_debit and p_amount is not null then p_amount else debit end,
      reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(p_note,'')
    where id=e.id;
  elsif p_action = 'reject' then
    if e.status = 'rejected' then raise exception 'القيد ملغى من قبل'; end if;
    if btrim(coalesce(p_note,'')) = '' then raise exception 'اكتب سبب الرفض أو الإلغاء'; end if;
    update imp_da_entries set status='rejected', reviewed_by=s.username, reviewed_at=now(), review_note=btrim(p_note) where id=e.id;
  elsif p_action = 'checked' then
    update imp_da_entries set needs_review=false, reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(nullif(btrim(p_note),''),review_note) where id=e.id;
  else
    raise exception 'إجراء غير معروف';
  end if;
  insert into imp_audit(username,action,changes) values (s.username,'da_'||p_action,
    jsonb_build_object('entry',e.id,'driver',e.driver_id,'amount',p_amount,'note',p_note,'before',jsonb_build_object('debit',e.debit,'credit',e.credit,'status',e.status)));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- 3) استعلام السائق عن المركبات (بدون صور ولا بيانات المالك) ----------
-- p_q: جزء من اللوحة أو رقم الإيواء. فارغ = آخر المركبات التي خرجت.
create or replace function public.imp_driver_vehicle_lookup(p_token text, p_q text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := public.imp_norm_plate(p_q); qd text := regexp_replace(coalesce(p_q,''),'\D','','g');
begin
  s := public.imp_me_any(p_token);
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'impound_no', v.impound_no, 'plate', v.plate, 'make_model', v.make_model, 'color', v.color,
      'site', coalesce(st.name, v.site), 'status', v.status, 'entry_at', v.entry_at, 'exit_at', v.exit_at) order by x.ord, x.t desc nulls last), '[]')
    from (select v.id, coalesce(v.exit_at, v.entry_at, v.created_at) t, 0 ord from imp_vehicles v
          where case when q = '' then v.status = 7 and v.exit_at is not null
                     else v.plate_key like '%'||q||'%' or replace(v.plate_key,' ','') like '%'||replace(q,' ','')||'%'
                          or (length(qd) >= 3 and v.impound_no = coalesce(nullif(btrim(p_q),''),'-')) end
          order by coalesce(v.exit_at, v.entry_at, v.created_at) desc nulls last limit 30) x
    join imp_vehicles v on v.id = x.id left join imp_sites st on st.code = v.site);
end $$;
