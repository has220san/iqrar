-- =====================================================================
-- نظام إيواء المركبات — حذف ملف المركبة عند المراجعة
-- يُنفَّذ في Supabase → SQL Editor بعد 040. آمن لإعادة التنفيذ.
--
-- مدخل البيانات والمدير (ومعهم الحارس وموظف ذهبان في موقعهم) يحذفون ملف مركبة
-- ما دام «بانتظار المراجعة» (الحالة 1)، مثل التسجيل المكرر أو المدخل بالخطأ، بسبب مكتوب.
-- - يُحفظ الملف كاملاً مع صوره في imp_audit (vehicle_delete) قبل حذفه، والصور تبقى في المخزن.
-- - يُرفض الحذف إذا كان للملف تنقلات أو طلب خروج أو سندات أو نموذج تسليم.
-- - قيود السائقين المرتبطة بالمركبة تبقى، ويُفك ربطها بالملف فقط.
-- =====================================================================

create or replace function public.imp_vehicle_delete(p_token text, p_id bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; ph jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'data_entry', 'guard', 'dhahban');
  if btrim(coalesce(p_reason,'')) = '' then raise exception 'اكتب سبب الحذف'; end if;
  select * into v from imp_vehicles where id = p_id for update;
  if not found then raise exception 'الملف غير موجود أو حُذف من قبل'; end if;
  if v.status <> 1 then raise exception 'الحذف متاح فقط للمركبة بانتظار المراجعة'; end if;
  if s.role in ('guard','dhahban') and not public.imp_can_site(s, v.site) then raise exception 'NOT_ALLOWED'; end if;

  if exists (select 1 from imp_movements where vehicle_id = v.id) then raise exception 'لا يمكن الحذف: للمركبة سجل نقل'; end if;
  if exists (select 1 from imp_releases where vehicle_id = v.id) then raise exception 'لا يمكن الحذف: للمركبة طلب أمر خروج'; end if;
  if exists (select 1 from imp_vouchers where vehicle_id = v.id)
     or exists (select 1 from imp_voucher_vehicles where vehicle_id = v.id) then raise exception 'لا يمكن الحذف: المركبة مرتبطة بسند'; end if;
  if exists (select 1 from imp_handover_forms where vehicle_id = v.id) then raise exception 'لا يمكن الحذف: للمركبة نموذج تسليم'; end if;

  select coalesce(jsonb_agg(to_jsonb(p) order by p.id), '[]'::jsonb) into ph from imp_photos p where p.vehicle_id = v.id;
  insert into imp_audit(vehicle_id, username, action, changes)
  values (v.id, s.username, 'vehicle_delete', jsonb_build_object('reason', btrim(p_reason), 'row', to_jsonb(v), 'photos', ph));

  update imp_da_entries set vehicle_id = null where vehicle_id = v.id;
  delete from imp_photos where vehicle_id = v.id;
  delete from imp_vehicles where id = v.id;
  return jsonb_build_object('ok', true, 'id', v.id);
end $$;
