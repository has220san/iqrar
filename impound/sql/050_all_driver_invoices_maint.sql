-- =====================================================================
-- نظام إيواء المركبات — كل فواتير السائقين تُعامل فاتورة صيانة
-- يُنفَّذ في Supabase → SQL Editor بعد 048 و 049. آمن لإعادة التنفيذ.
--
-- أي فاتورة يرفعها السائق (صيانة، ديزل، بنزين، غسيل…) تذهب أولاً إلى مراجع الصيانة (محمد الشريف)
-- للاعتماد الأولي، ثم إلى أمين الصندوق، وتُطبَّق عليها نسبة تحمّل السائق.
-- وتُحوَّل الفواتير المعلّقة الآن (التي لم يعتمدها أمين الصندوق) إلى المراجع.
-- =====================================================================
create or replace function public.imp_da_is_maint(p_text text) returns boolean
language sql immutable as $$ select true $$;

update public.imp_da_entries
   set is_maint = true
 where kind = 'expense' and status = 'pending' and not is_maint and pre_at is null;

-- النتيجة: الفواتير التي عند محمد الشريف الآن
select e.id as "رقم", d.name as "السائق", e.entry_date as "التاريخ", e.description as "البيان", e.credit as "المبلغ"
from public.imp_da_entries e join public.imp_drivers d on d.id = e.driver_id
where e.is_maint and e.status = 'pending' and e.pre_at is null
order by e.created_at;

-- =====================================================================
-- نسبة تحمّل السائقين يحددها مراجع الصيانة (محمد الشريف) من تبويب «فواتير الصيانة».
-- أمين الصندوق يراها في كشف السائق ولا يغيّرها. المدير يستطيع.
-- =====================================================================
create or replace function public.imp_maint_drivers(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'bear_pct', bear_pct) order by name), '[]')
          from imp_drivers where kind = 'internal' and active);
end $$;

create or replace function public.imp_da_set_bear_pct(p_token text, p_driver bigint, p_pct numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; old numeric;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  if p_pct is null or p_pct < 0 or p_pct > 100 then raise exception 'نسبة التحمّل بين 0 و 100'; end if;
  select bear_pct into old from imp_drivers where id = p_driver and kind = 'internal' for update;
  if not found then raise exception 'السائق غير موجود'; end if;
  update imp_drivers set bear_pct = round(p_pct, 2) where id = p_driver;
  insert into imp_audit(username, action, changes)
  values (s.username, 'da_bear_pct', jsonb_build_object('driver', p_driver, 'from', old, 'to', round(p_pct, 2)));
  return jsonb_build_object('ok', true);
end $$;
