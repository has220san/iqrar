-- قائمة المراجعة بعد 083: مركبات في «عسفان» لا يُعرف هل هي في مربع 1 أم في الغولاء (مربع 2).
-- قراءة فقط. من النتيجة: Export → CSV.
-- يصحَّح الموقع من ملف المركبة (المحاسب أو المدير ← تعديل الموقع).
select v.id as "رقم الملف", v.impound_no as "رقم الإيواء", v.plate as "اللوحة", v.vin as "الهيكل",
       v.make_model as "السيارة", v.color as "اللون", v.entry_at::date as "الدخول",
       coalesce(v.legacy->>'المستلم', v.created_by) as "المستلم أو المُسجِّل",
       case when public.imp_placed_in_usfan(v.id) then 'نُقلت إلى عسفان من داخل النظام'
            when public.imp_usfan_bay(v.legacy) = '' then 'بلا رقم مربع'
            else 'مربعها: ' || public.imp_usfan_bay(v.legacy) end as "السبب"
  from public.imp_vehicles v
 where v.site = 'usfan' and v.status <> 7
   and (public.imp_usfan_bay(v.legacy) <> '1' or public.imp_placed_in_usfan(v.id))
union all
select v.id, v.impound_no, v.plate, v.vin, v.make_model, v.color, v.entry_at::date, m.sent_by,
       'في الطريق إلى عسفان، تأكد من موقع الاستلام'
  from public.imp_movements m join public.imp_vehicles v on v.id = m.vehicle_id
 where m.state = 'in_transit' and m.to_site = 'usfan'
 order by 9, 7;
