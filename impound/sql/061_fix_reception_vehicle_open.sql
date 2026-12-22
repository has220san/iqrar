-- =====================================================================
-- إصلاح: ملف المركبة لا يفتح عند موظف الاستقبال ويظهر «cannot delete from scalar»
-- يُنفَّذ في Supabase → SQL Editor بعد 060. آمن لإعادة التنفيذ.
--
-- السبب (من 060): المركبات المسجلة داخل النظام ليس لها ملاحظات إكسل، فتكون
-- legacy_notes بقيمة JSON null، والحذف منها يوقف الدالة. الآن لا يُحذف إلا من كائن.
-- الدالة هي نفسها في 060 ما عدا هذا الشرط، ولا تتغير أي بيانات.
-- =====================================================================

create or replace function public.imp_vehicle(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  if public.imp_rec_blocked(s, p_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  res := public.imp_vehicle_base(p_token, p_id);
  if s.role in ('reception','accountant','manager') then
    res := res || jsonb_build_object('location', public.imp_vehicle_location(p_id));
  end if;
  res := res || jsonb_build_object('case_required', coalesce(res->>'case_no','') <> '');
  if s.role = 'reception' then
    res := res - 'case_no';
    if jsonb_typeof(res->'legacy_notes') = 'object' then res := jsonb_set(res, '{legacy_notes}', (res->'legacy_notes') - 'رقم القضية'); end if;
  end if;
  return res || jsonb_build_object('driver2', (select jsonb_build_object('id',d.id,'name',d.name) from imp_vehicles v
                                               join imp_drivers d on d.id = v.driver2_id where v.id = p_id));
end $$;
