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
