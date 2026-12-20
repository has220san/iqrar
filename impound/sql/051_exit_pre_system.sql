-- =====================================================================
-- تسجيل خروج مركبة خرجت قبل النظام بأمر خروج سابق (بدون الصندوق وبدون إقرار العميل)
-- يُنفَّذ في Supabase → SQL Editor بعد 024 و 026 و 047. آمن لإعادة التنفيذ.
--
-- مركبة صدر لها أمر خروج ورقي قبل النظام وخرجت فعلاً من الحجز، وما زالت في النظام «داخل الحجز».
-- المحاسب أو المدير يفتح ملفها ← «أمر الخروج» ← «خرجت قبل النظام»، ويكتب تاريخ الخروج
-- ورقم أمر الخروج السابق أو ملاحظة، فتصبح المركبة «خرجت» مباشرة:
--   - لا يمر الطلب على الصندوق، ولا يُطلب إقرار العميل، ولا يظهر للحراس للتجهيز.
--   - إن كان للمركبة طلب بانتظار السداد يُلغى، وإن كان لها طلب مسدَّد أو أمر خروج يُسجَّل عليه الخروج.
--   - يُسجَّل في سجل التعديلات باسم من سجّله، ويُتراجع عنه من «إلغاء الطلب والفاتورة» عند الخطأ.
-- =====================================================================

alter table public.imp_releases add column if not exists pre_exit_ref text not null default '';
alter table public.imp_releases add column if not exists pre_exit_by  text;
alter table public.imp_releases add column if not exists pre_exit_at  timestamptz;

do $$
begin
  if exists (select 1 from pg_constraint where conrelid = 'public.imp_releases'::regclass and conname = 'imp_releases_kind_check') then
    alter table public.imp_releases drop constraint imp_releases_kind_check;
  end if;
  alter table public.imp_releases add constraint imp_releases_kind_check
    check (release_kind in ('normal','nq_direct','no_invoice','pre_system'));
  if exists (select 1 from pg_constraint where conrelid = 'public.imp_releases'::regclass and conname = 'imp_releases_amount_kind') then
    alter table public.imp_releases drop constraint imp_releases_amount_kind;
  end if;
  alter table public.imp_releases add constraint imp_releases_amount_kind
    check (amount > 0 or (release_kind in ('no_invoice','pre_system') and amount = 0));
end $$;

-- p_data: {exit_date: 'YYYY-MM-DD', ref: رقم أمر الخروج السابق, note: ملاحظة, customer_name, customer_phone}
create or replace function public.imp_exit_pre_system(p_token text, p_vehicle bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; r public.imp_releases; d date; t timestamptz;
        ref  text := btrim(coalesce(p_data->>'ref',''));
        memo text := btrim(coalesce(p_data->>'note',''));
        nm   text := btrim(coalesce(p_data->>'customer_name',''));
        ph   text := regexp_replace(translate(coalesce(p_data->>'customer_phone',''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g');
        txt  text; prev int;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  begin d := nullif(btrim(coalesce(p_data->>'exit_date','')), '')::date;
  exception when others then raise exception 'تاريخ الخروج غير صالح'; end;
  if d is null then raise exception 'اكتب تاريخ خروج المركبة'; end if;
  if d > (now() at time zone 'Asia/Riyadh')::date then raise exception 'تاريخ الخروج بعد اليوم'; end if;
  if ref = '' and memo = '' then raise exception 'اكتب رقم أمر الخروج السابق أو ملاحظة'; end if;

  select * into v from imp_vehicles where id = p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'المركبة مسجّلة «خرجت» من قبل'; end if;
  if v.status = 3 then raise exception 'المركبة في النقل، تُستلم أولاً'; end if;
  if v.entry_at is not null and d < (v.entry_at at time zone 'Asia/Riyadh')::date then
    raise exception 'تاريخ الخروج قبل تاريخ دخول المركبة (%)', to_char(v.entry_at at time zone 'Asia/Riyadh', 'YYYY-MM-DD');
  end if;

  prev := v.status;
  -- منتصف يوم الخروج بتوقيت الرياض
  t := (d::timestamp + time '12:00') at time zone 'Asia/Riyadh';
  txt := 'خرجت قبل النظام' || case when ref <> '' then ' — أمر خروج سابق ' || ref else '' end
                           || case when memo <> '' then ' — ' || memo else '' end;

  select * into r from imp_releases where vehicle_id = v.id and state in ('awaiting_payment','paid','exit_issued')
  order by id desc limit 1 for update;

  if found and r.state = 'awaiting_payment' then
    update imp_releases set state = 'cancelled', cancelled_by = s.username, cancelled_at = now(),
                            cancel_reason = 'المركبة خرجت قبل النظام بأمر خروج سابق'
    where id = r.id;
    insert into imp_audit(vehicle_id, username, action, changes)
    values (v.id, s.username, 'release_cancel', jsonb_build_object('release', r.id, 'reason', 'خرجت قبل النظام'));
    prev := r.prev_status;
    r := null;
  end if;

  if r.id is not null then
    -- طلب مسدَّد أو أمر خروج قائم: يُسجَّل عليه الخروج
    update imp_releases set state = 'exit_issued',
        exit_issued_by = coalesce(exit_issued_by, s.username), exit_issued_at = coalesce(exit_issued_at, t),
        exit_expires_at = coalesce(exit_expires_at, t),
        exit_used_by = s.username, exit_used_at = t,
        pre_exit_ref = ref, pre_exit_by = s.username, pre_exit_at = now(),
        note = btrim(imp_releases.note || case when imp_releases.note <> '' then ' — ' else '' end || txt)
    where id = r.id;
  else
    insert into imp_releases(vehicle_id, prev_status, amount, customer_name, customer_phone, note, state, requested_by, requested_at,
        release_kind, direct_reason, exit_issued_by, exit_issued_at, exit_expires_at, exit_used_by, exit_used_at,
        pre_exit_ref, pre_exit_by, pre_exit_at)
    values (v.id, prev, 0, nm, ph, txt, 'exit_issued', s.username, now(),
        'pre_system', coalesce(nullif(memo,''), 'أمر خروج سابق ' || ref), s.username, t, t, s.username, t,
        ref, s.username, now())
    returning * into r;
  end if;
  -- الإقرار غير مطلوب (المُشغِّل في 047 يجعله مطلوباً عند تغيير الحالة، فيُعاد هنا)
  update imp_releases set waiver_required = false where id = r.id returning * into r;

  update imp_vehicles set status = 7, exit_at = t, updated_by = s.username, updated_at = now() where id = v.id;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (v.id, s.username, 'exit_pre_system',
          jsonb_build_object('release', r.id, 'exit_date', d, 'ref', ref, 'note', memo, 'prev_status', v.status));
  return public.imp_release_json(r);
end $$;
revoke all on function public.imp_exit_pre_system(text, bigint, jsonb) from public;
grant execute on function public.imp_exit_pre_system(text, bigint, jsonb) to anon, authenticated;
