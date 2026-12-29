-- =====================================================================
-- نظام إيواء المركبات — تسريع جزء «المركبات» في الاستعلام الشامل وقائمة المركبات
-- يُنفَّذ في Supabase → SQL Editor بعد 054. آمن لإعادة التنفيذ ولا يغيّر أي بيانات.
--
-- المشكلة: البحث عن «ا ح ك 4510» في الاستعلام الشامل يتوقف برسالة
-- canceling statement due to statement timeout.
-- الفحص (diag_search_all.sql) أظهر أن جزء المركبات وحده يأخذ 5.2 ثانية، وباقي الأجزاء أقل من ثلث ثانية.
-- السبب: البحث «داخل» اللوحة والشاص واسم الضابط (يحتوي على …) لا يستفيد من الفهارس العادية،
-- فيُقرأ جدول المركبات كاملاً (مع الأرشيف) في كل بحث، وشرط «رقم الملف» كان يُقارن نصاً فيمنع أي فهرس.
-- الحل: فهارس «ثلاثيات الحروف» (pg_trgm) على اللوحة والشاص واسم الضابط، فيجد البحث المطابق
-- مباشرة دون المرور على كل المركبات، وشرط رقم الملف يُقارن رقماً.
-- النتيجة نفسها كما في 015 (نفس الحقول ونفس القواعد ونفس الترتيب). يُسرّع أيضاً بحث السندات بالمركبة (054).
-- =====================================================================

create extension if not exists pg_trgm with schema extensions;

-- الفهارس (تُبنى بمخطط الإضافة أينما كانت مثبّتة)
do $$
declare sch text := (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pg_trgm');
begin
  execute format('create index if not exists imp_vehicles_plate_trgm on public.imp_vehicles using gin (plate_key %I.gin_trgm_ops)', sch);
  execute format('create index if not exists imp_vehicles_vin_trgm on public.imp_vehicles using gin (vin %I.gin_trgm_ops) where vin <> %L', sch, '');
  execute format('create index if not exists imp_vehicles_officer_trgm on public.imp_vehicles using gin (officer_name %I.gin_trgm_ops)', sch);
end $$;
analyze public.imp_vehicles;

-- البحث نفسه (تستدعيه imp_list من 040 بعد التحقق من الجلسة)
create or replace function public.imp_list_base(p_token text, p_site text default '', p_status int default 0,
                                                p_q text default '', p_limit int default 100, p_offset int default 0)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qp text := public.imp_norm_plate(p_q); qv text := public.imp_norm_vin(p_q);
        qi bigint := case when btrim(coalesce(p_q,'')) ~ '^[1-9][0-9]{0,17}$' then btrim(p_q)::bigint end;
begin
  s := public.imp_me(p_token);
  return (select coalesce(jsonb_agg(r),'[]') from (
    select v.id, v.impound_no, v.plate, v.vin, v.make_model, v.color, v.status, v.site, st.name site_name,
           v.entry_at, v.exit_at, v.officer_name, v.has_belongings, v.legacy_row,
           (v.legacy->>'needs_review') = 'true' as legacy_review
    from imp_vehicles v join imp_sites st on st.code=v.site
    where (p_site = '' or v.site = p_site)
      and (s.role not in ('guard','dhahban') or public.imp_can_site(s,v.site))
      and (s.role <> 'reception' or (v.status <> 7 and v.site <> 'archive'))
      and (case when p_status = 0 then public.imp_counted(v.status) when p_status = -1 then true else v.status = p_status end)
      and (q = '' or v.impound_no = q or (qp<>'' and v.plate_key like '%'||qp||'%') or (qv<>'' and v.vin <> '' and v.vin like '%'||qv||'%')
           or v.officer_name ilike '%'||q||'%' or v.id = qi)
    order by v.status=1 desc, v.id desc
    limit least(greatest(p_limit,1),300) offset greatest(p_offset,0)) r);
end $$;
revoke all on function public.imp_list_base(text, text, integer, text, integer, integer) from public, anon, authenticated;
