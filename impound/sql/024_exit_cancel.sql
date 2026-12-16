-- =====================================================================
-- إلغاء أمر خروج صدر (المدير والمحاسب فقط، بسبب مكتوب)
-- يُنفَّذ في Supabase → SQL Editor بعد 023. آمن لإعادة التنفيذ.
--
-- p_mode = 'exit' : يُلغى أمر الخروج فقط ويبقى السداد. الطلب يرجع «تم السداد»،
--                   والرمز القديم والباركود لا يعملان، والاستقبال يُصدر أمراً جديداً عند الحاجة.
-- p_mode = 'all'  : يُلغى الطلب كاملاً (أمر الخروج والفاتورة). المركبة ترجع لحالتها قبل الطلب،
--                   والفاتورة تُستبعد من تقارير الصندوق. إعادة المبلغ للعميل تُسجَّل بأمر صرف.
-- إذا كان الحارس قد سجّل خروج المركبة، يُلغى الخروج وترجع المركبة داخل الحجز في موقعها.
-- كل شيء يُحفظ في سجل التعديلات (الرمز القديم، والحارس، والسبب).
-- =====================================================================

alter table public.imp_releases add column if not exists exit_void_by     text;
alter table public.imp_releases add column if not exists exit_void_at     timestamptz;
alter table public.imp_releases add column if not exists exit_void_reason text not null default '';

create or replace function public.imp_exit_cancel(p_token text, p_release bigint, p_mode text, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; v public.imp_vehicles; why text := btrim(coalesce(p_reason,''));
        old jsonb; was_out boolean;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  if p_mode not in ('exit','all') then raise exception 'اختر نوع الإلغاء'; end if;
  if why = '' then raise exception 'اكتب سبب الإلغاء'; end if;
  select * into r from imp_releases where id = p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state = 'cancelled' then raise exception 'الطلب ملغى من قبل'; end if;
  if p_mode = 'exit' and r.state <> 'exit_issued' then raise exception 'لا يوجد أمر خروج صادر لهذا الطلب'; end if;
  if r.state = 'awaiting_payment' then raise exception 'الطلب لم يُسدَّد بعد، يُلغى من زر «إلغاء الطلب»'; end if;
  select * into v from imp_vehicles where id = r.vehicle_id for update;
  was_out := r.exit_used_at is not null or v.status = 7;
  if was_out and exists (select 1 from imp_vehicles x where x.plate_key = v.plate_key and x.id > v.id and v.plate_key not like 'LEGACY:%') then
    raise exception 'سُجّل للمركبة دخول جديد بعد خروجها، راجع الملف';
  end if;
  old := jsonb_build_object('state', r.state, 'exit_code', r.exit_code, 'exit_issued_by', r.exit_issued_by,
           'exit_used_by', r.exit_used_by, 'exit_used_at', r.exit_used_at, 'prep_state', r.prep_state, 'prep_by', r.prep_by,
           'vehicle_status', v.status, 'exit_at', v.exit_at);

  update imp_releases set
      state            = case when p_mode = 'all' then 'cancelled' else 'paid' end,
      exit_code        = null, exit_issued_by = null, exit_issued_at = null, exit_expires_at = null,
      exit_used_by     = null, exit_used_at = null,
      prep_state       = null, prep_by = null, prep_at = null, prep_note = '',
      exit_void_by     = s.username, exit_void_at = now(), exit_void_reason = why,
      cancelled_by     = case when p_mode = 'all' then s.username else cancelled_by end,
      cancelled_at     = case when p_mode = 'all' then now() else cancelled_at end,
      cancel_reason    = case when p_mode = 'all' then why else cancel_reason end
  where id = r.id returning * into r;

  update imp_vehicles set
      status = case when p_mode = 'all' then r.prev_status else 4 end,
      exit_at = case when was_out then null else exit_at end,
      updated_by = s.username, updated_at = now()
  where id = v.id;

  insert into imp_audit(vehicle_id, username, action, changes)
  values (v.id, s.username, case when p_mode = 'all' then 'release_void' else 'exit_void' end,
          jsonb_build_object('release', r.id, 'reason', why, 'undo_gate_exit', was_out, 'before', old));
  return public.imp_release_json(r);
end $$;
