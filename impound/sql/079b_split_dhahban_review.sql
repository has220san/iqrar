-- قائمة المراجعة بعد 079: مركبات في «حجز الإدارة ذهبان» لا يُعرف أي الموقعين موقعها.
-- قراءة فقط. من النتيجة: Export → CSV.
-- يصحَّح الموقع من ملف المركبة (المحاسب أو المدير ← تعديل الموقع).
select v.id as "رقم الملف", v.impound_no as "رقم الإيواء", v.plate as "اللوحة", v.vin as "الهيكل",
       v.make_model as "السيارة", v.color as "اللون", v.entry_at::date as "الدخول",
       coalesce(v.legacy->>'receiver', v.legacy->>'المستلم', v.created_by) as "المستلم أو المُسجِّل",
       case when public.imp_placed_in_dhahban(v.id) then 'نُقلت إلى ذهبان من داخل النظام'
            when public.imp_excel_branch(v.legacy) = 'حجز ذهبان' then 'فرعها في الإكسل «حجز ذهبان» فقط'
            when public.imp_excel_branch(v.legacy) = '' then 'سُجّلت من داخل النظام'
            else 'فرعها في الإكسل: ' || public.imp_excel_branch(v.legacy) end as "السبب"
  from public.imp_vehicles v
 where v.site = 'dhahban' and v.status <> 7
   and (public.imp_excel_branch(v.legacy) <> 'حجز الادارة ذهبان' or public.imp_placed_in_dhahban(v.id))
union all
select v.id, v.impound_no, v.plate, v.vin, v.make_model, v.color, v.entry_at::date, m.sent_by,
       'في الطريق إلى ذهبان، تأكد من موقع الاستلام'
  from public.imp_movements m join public.imp_vehicles v on v.id = m.vehicle_id
 where m.state = 'in_transit' and m.to_site = 'dhahban'
 order by 9, 7;
