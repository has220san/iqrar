-- =====================================================================
-- الختم والتوقيع عند الطلب + بيان المكافحة الدوري بكليشة إدارة المضبوطات
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 015 و 017. آمن لإعادة التنفيذ.
--
-- 1) صور الختم والتوقيع وشعار الكليشة تُحفظ في جدول خاص داخل القاعدة (لا في المستودع
--    لأنه عام). لا يقرؤها إلا المدير والمحاسب، وتظهر في المستند فقط إذا اختار
--    «إضافة التوقيع والختم» وقت الطباعة.
--    الصور نفسها تُرفع بملف منفصل (019b_seal_images.sql) خارج المستودع.
-- 2) imp_report_mukafaha: بيان بالسيارات المحجوزة والمسلّمة في فترة، بأعمدة
--    خطاب المكافحة (نوع السيارة، اللوحة، رقم القضية، موقع الحجز، الإجراء).
-- =====================================================================

create table if not exists public.imp_brand_assets (
  key        text primary key check (key in ('stamp','signature','mk_logo')),
  data       text not null check (data like 'data:image/%'),
  updated_at timestamptz not null default now()
);
alter table public.imp_brand_assets enable row level security;   -- بلا سياسات: لا قراءة مباشرة

-- ---------- صور الختم والتوقيع والشعار (المدير والمحاسب فقط) ----------
create or replace function public.imp_brand(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return coalesce((select jsonb_object_agg(key, data) from imp_brand_assets), '{}');
end $$;

-- ---------- رقم القضية: من نموذج التسليم الأحدث، وإلا من سجل الإكسل ----------
create or replace function public.imp_case_no(v public.imp_vehicles) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select nullif(btrim(h.case_no),'') from imp_handover_forms h where h.vehicle_id = v.id and btrim(h.case_no) <> ''
      order by h.id desc limit 1),
    nullif(btrim(v.legacy->>'case_no'),''), '');
$$;
revoke all on function public.imp_case_no(public.imp_vehicles) from public, anon, authenticated;

-- مركبة تخص المكافحة: الجهة أو القسم أو سبب الحجز أو «من أين أتت» فيها مخدرات/مكافحة
create or replace function public.imp_is_mukafaha(v public.imp_vehicles) returns boolean
language sql immutable as $$
  select concat_ws(' ', v.source_place, v.officer_name, v.legacy->>'authority', v.legacy->>'department', v.legacy->>'impound_reason')
         ~ '(مخدر|مخدار|مكافح|ترويج|حيازة|تهريب)';
$$;

-- ---------- بيان المكافحة ----------
-- p_all = false: مركبات المكافحة فقط (الافتراضي). true: كل المركبات.
create or replace function public.imp_report_mukafaha(p_token text, p_from date, p_to date, p_all boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
        d1 timestamptz := (coalesce(p_from, current_date)::timestamp) at time zone 'Asia/Riyadh';
        d2 timestamptz := ((coalesce(p_to, current_date) + 1)::timestamp) at time zone 'Asia/Riyadh';
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return jsonb_build_object(
    'impounded', (select coalesce(jsonb_agg(x order by x.at, x.id), '[]') from (
        select v.id, v.make_model, v.plate, v.vin, v.impound_no, v.site, public.imp_case_no(v) case_no, v.entry_at at
        from imp_vehicles v
        where v.entry_at >= d1 and v.entry_at < d2 and v.site <> 'archive'
          and (coalesce(p_all,false) or public.imp_is_mukafaha(v))) x),
    'delivered', (select coalesce(jsonb_agg(x order by x.at, x.id), '[]') from (
        select v.id, v.make_model, v.plate, v.vin, v.impound_no, v.site, public.imp_case_no(v) case_no, v.exit_at at
        from imp_vehicles v
        where v.status = 7 and v.exit_at >= d1 and v.exit_at < d2
          and (coalesce(p_all,false) or public.imp_is_mukafaha(v))) x));
end $$;
