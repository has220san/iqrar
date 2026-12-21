-- =====================================================================
-- المحاسب (أمين الصندوق) والمدير: تعديل صور المركبة في أي وقت
-- يُنفَّذ في Supabase → SQL Editor بعد 044. آمن لإعادة التنفيذ.
--
-- قبل: «تعديل الصور» متاح فقط قبل مراجعة مدخل البيانات (للحارس والسائق والمدير).
-- الآن: المحاسب والمدير يفتحون «تعديل الصور» من ملف المركبة في أي حالة ما عدا
--       «خرجت»، فيعيدون تصوير أي صورة أساسية، ويضيفون صوراً، ويحذفون صورة خاطئة.
--       الصورة المحذوفة أو المستبدلة لا تُمسح: تنتقل إلى «صور مستبدلة أو محذوفة» في الملف.
--       كل تعديل يُسجَّل باسم صاحبه في سجل التعديلات.
-- =====================================================================

-- ---------- من يحق له تعديل التسجيل (نفس 038) + المحاسب والمدير في أي حالة قبل الخروج ----------
create or replace function public.imp_intake_can_edit(s public.imp_staff, v public.imp_vehicles) returns boolean
language sql stable as $$
  select case
    when s.role = 'driver' then v.driver_intake and v.created_by = s.username and v.status = 1
    when s.role in ('accountant','manager') then v.status <> 7 and v.site <> 'archive'
    when s.role in ('guard','dhahban') then public.imp_can_site(s, v.site) and v.status = 1
    else false end
$$;

-- ---------- تعديل التسجيل (نفس 038) + حذف صور للمحاسب والمدير ----------
-- p_data.remove_photos: أرقام الصور المراد حذفها (تُعلَّم مستبدلة ولا تُمسح)
create or replace function public.imp_intake_edit(p_token text, p_id bigint, p_data jsonb, p_photos jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; ch jsonb; rm bigint[]; done jsonb;
begin
  s := public.imp_me_any(p_token);
  select * into v from imp_vehicles where id = p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if not public.imp_intake_can_edit(s, v) then
    raise exception '%', case when v.status = 7 then 'المركبة خرجت، لا يمكن تعديل صورها'
                              when v.status <> 1 then 'تمت مراجعة هذه المركبة، ولا يمكن تعديل التسجيل بعد المراجعة'
                              else 'لا يمكن تعديل هذا التسجيل' end;
  end if;
  ch := public.imp_intake_apply(s, v, p_data - 'remove_photos', p_photos);

  if s.role in ('accountant','manager') and jsonb_typeof(p_data->'remove_photos') = 'array' then
    select array_agg((x #>> '{}')::bigint) into rm
    from jsonb_array_elements(p_data->'remove_photos') x where (x #>> '{}') ~ '^\d+$';
    if rm is not null then
      with u as (
        update imp_photos set replaced = true
        where vehicle_id = v.id and id = any(rm) and movement_id is null and not replaced
          and kind in ('police_doc','booking_form','front','back','right','left','vin','parking','extra','belongings')
        returning id, kind)
      select jsonb_agg(jsonb_build_object('id', id, 'kind', kind)) into done from u;
      if done is not null then ch := ch || jsonb_build_object('removed_photos', done); end if;
    end if;
  end if;

  insert into imp_audit(vehicle_id,username,action,changes) values (v.id, s.username, 'intake_edit', ch);
  return jsonb_build_object('id', v.id, 'ok', true);
end $$;


-- تحقق: يجب أن يظهر true
select pg_get_functiondef('public.imp_intake_can_edit(public.imp_staff, public.imp_vehicles)'::regprocedure) like '%accountant%' as "تم التحديث";
