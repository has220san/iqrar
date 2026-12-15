-- =====================================================================
-- نظام إيواء المركبات — تعديل قيود كشوف السائقين (المحاسب والمدير)
-- يُنفَّذ في Supabase → SQL Editor بعد 009_driver_accounts.sql. آمن لإعادة التنفيذ.
--
-- المحاسب والمدير يعدّلان أي قيد غير ملغى في كشف السائق: التاريخ، النوع، البيان،
-- المبلغ، اللوحة، من/إلى، المورد، رقم الفاتورة، الملاحظات. الحالة لا تتغيّر
-- (المعتمد يبقى معتمداً، وما ينتظر المراجعة يبقى كذلك).
-- كل تعديل يُحفظ في imp_audit بالقيم قبل وبعد، ويظهر على القيد «عُدّل» واسم من عدّله.
-- =====================================================================

alter table public.imp_da_entries add column if not exists edited_by text;
alter table public.imp_da_entries add column if not exists edited_at timestamptz;

create or replace function public.imp_da_edit(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries; n public.imp_da_entries; k text; amt numeric; pk text;
        diff jsonb := '{}'::jsonb; col text;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  select * into e from imp_da_entries where id = p_id for update;
  if not found then raise exception 'القيد غير موجود'; end if;
  if e.status = 'rejected' then raise exception 'القيد ملغى، لا يمكن تعديله'; end if;

  k := coalesce(nullif(p_data->>'kind',''), e.kind);
  if k not in ('opening','trip','expense','payment','deduction','adjust','other') then raise exception 'نوع القيد غير معروف'; end if;

  if p_data ? 'amount' then
    begin amt := round(nullif(regexp_replace(coalesce(p_data->>'amount',''),'[^0-9.\-]','','g'),'')::numeric, 2);
    exception when others then raise exception 'المبلغ غير صحيح'; end;
  else
    amt := case when e.credit > 0 then e.credit else -e.debit end;
    if e.kind in ('payment','deduction') then amt := e.debit; end if;
  end if;
  if amt is null or amt = 0 then raise exception 'اكتب المبلغ'; end if;
  if amt < 0 and k not in ('opening','adjust') then raise exception 'المبلغ يجب أن يكون موجباً'; end if;

  n := e;
  n.kind        := k;
  n.entry_date  := coalesce(nullif(p_data->>'entry_date','')::date, e.entry_date);
  n.description := case when p_data ? 'description' then btrim(coalesce(p_data->>'description','')) else e.description end;
  n.debit       := case when k in ('payment','deduction') then amt when amt < 0 then -amt else 0 end;
  n.credit      := case when k in ('payment','deduction') then 0 when amt > 0 then amt else 0 end;
  n.plate       := case when p_data ? 'plate' then btrim(coalesce(p_data->>'plate','')) else e.plate end;
  n.from_place  := case when p_data ? 'from_place' then btrim(coalesce(p_data->>'from_place','')) else e.from_place end;
  n.to_place    := case when p_data ? 'to_place' then btrim(coalesce(p_data->>'to_place','')) else e.to_place end;
  n.vendor      := case when p_data ? 'vendor' then btrim(coalesce(p_data->>'vendor','')) else e.vendor end;
  n.invoice_no  := case when p_data ? 'invoice_no' then btrim(coalesce(p_data->>'invoice_no','')) else e.invoice_no end;
  n.notes       := case when p_data ? 'notes' then btrim(coalesce(p_data->>'notes','')) else e.notes end;

  if n.plate is distinct from e.plate then
    pk := public.imp_norm_plate(n.plate);
    n.vehicle_id := case when pk <> '' then (select id from imp_vehicles where plate_key = pk order by id desc limit 1) end;
  end if;

  foreach col in array array['kind','entry_date','description','debit','credit','plate','from_place','to_place','vendor','invoice_no','notes'] loop
    if (to_jsonb(e)->col) is distinct from (to_jsonb(n)->col) then
      diff := diff || jsonb_build_object(col, jsonb_build_array(to_jsonb(e)->col, to_jsonb(n)->col));
    end if;
  end loop;
  if diff = '{}'::jsonb then return jsonb_build_object('ok', true, 'changed', false); end if;

  update imp_da_entries set kind=n.kind, entry_date=n.entry_date, description=n.description, debit=n.debit, credit=n.credit,
         plate=n.plate, vehicle_id=n.vehicle_id, from_place=n.from_place, to_place=n.to_place, vendor=n.vendor,
         invoice_no=n.invoice_no, notes=n.notes, edited_by=s.username, edited_at=now()
   where id = e.id;
  insert into imp_audit(username,action,changes)
  values (s.username, 'da_edit', jsonb_build_object('entry', e.id, 'driver', e.driver_id, 'diff', diff));
  return jsonb_build_object('ok', true, 'changed', true);
end $$;

-- سجل تعديلات قيد واحد (المحاسب والمدير)
create or replace function public.imp_da_history(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('username',a.username,'action',a.action,'changes',a.changes,'at',a.at) order by a.id), '[]')
          from imp_audit a where a.action like 'da\_%' and (a.changes->>'entry')::bigint = p_id);
end $$;
