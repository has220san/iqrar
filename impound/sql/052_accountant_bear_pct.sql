-- =====================================================================
-- نظام إيواء المركبات — أمين الصندوق يعدّل نسبة تحمّل السائق أي وقت
-- يُنفَّذ في Supabase → SQL Editor بعد 050. آمن لإعادة التنفيذ.
-- يحددها مراجع الصيانة (محمد الشريف) من «فواتير الصيانة»، ويعدّلها أمين الصندوق من كشف السائق، والمدير.
-- كل تعديل يُسجَّل في imp_audit (da_bear_pct) باسم من عدّل والنسبة قبل وبعد.
-- =====================================================================
create or replace function public.imp_da_set_bear_pct(p_token text, p_driver bigint, p_pct numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; old numeric;
begin
  s := public.imp_me_any(p_token);
  if not (s.role in ('manager','accountant') or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  if p_pct is null or p_pct < 0 or p_pct > 100 then raise exception 'نسبة التحمّل بين 0 و 100'; end if;
  select bear_pct into old from imp_drivers where id = p_driver and kind = 'internal' for update;
  if not found then raise exception 'السائق غير موجود'; end if;
  update imp_drivers set bear_pct = round(p_pct, 2) where id = p_driver;
  insert into imp_audit(username, action, changes)
  values (s.username, 'da_bear_pct', jsonb_build_object('driver', p_driver, 'from', old, 'to', round(p_pct, 2)));
  return jsonb_build_object('ok', true);
end $$;
