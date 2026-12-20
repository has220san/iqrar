-- =====================================================================
-- نظام إيواء المركبات — مراجع فواتير الصيانة يرى صور الفواتير
-- يُنفَّذ في Supabase → SQL Editor بعد 048. آمن لإعادة التنفيذ.
-- ثم حدّث دالة الخادم impound-files (Edge Functions) من supabase/functions/impound-files/index.ts.
--
-- الاستقبال لا يرى الصور عادةً. مراجع فواتير الصيانة (وإن كان دوره الاستقبال، مثل محمد الشريف)
-- يُسمح له بصور فواتير الصيانة فقط، لا صور المركبات.
-- =====================================================================
create or replace function public.imp_maint_can_view(p_token text, p_paths text[]) returns boolean
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then return false; end if;
  if coalesce(array_length(p_paths, 1), 0) = 0 then return false; end if;
  -- كل الصور المطلوبة يجب أن تكون من صور فواتير صيانة
  return not exists (
    select 1 from unnest(p_paths) p
    where not exists (select 1 from imp_da_entries e where e.is_maint and p = any(e.photos)));
end $$;
