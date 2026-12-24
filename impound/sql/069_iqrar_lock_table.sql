-- =====================================================================
-- حماية أرشيف التنازلات — الخطوة 2 من 2: إغلاق الجدول
-- يُنفَّذ في Supabase → SQL Editor بعد تنفيذ 068 ودمج الصفحات والتأكد من فتح الأرشيف.
-- لا يغيّر ولا يحذف أي تنازل. يمنع القراءة والكتابة المباشرة بالمفتاح العام،
-- فلا يُفتح الأرشيف إلا بدوال 068. آمن لإعادة التنفيذ.
-- =====================================================================
do $m$
declare p record;
begin
  if to_regprocedure('public.iq_list(text)') is null or to_regprocedure('public.iq_public_approve(text,text)') is null then
    raise exception 'نفّذ ملف 068 وادمج الصفحات أولاً';
  end if;
  for p in select policyname from pg_policies where schemaname='public' and tablename='iqrarat' loop
    execute format('drop policy %I on public.iqrarat', p.policyname);
  end loop;
end $m$;
alter table public.iqrarat enable row level security;
alter table public.iqrarat no force row level security;   -- دوال الخادم ونسخة ملف المركبة (066) تبقى تعمل
revoke all on public.iqrarat from public, anon, authenticated;

-- النتيجة: «مغلق»، ولا توجد عروض (views) تكشف الجدول
select (select count(*) from public.iqrarat) as "عدد التنازلات",
       case when has_table_privilege('anon','public.iqrarat','select')
              or has_table_privilege('anon','public.iqrarat','insert')
              or has_table_privilege('anon','public.iqrarat','update')
              or has_table_privilege('anon','public.iqrarat','delete') then 'مفتوح!' else 'مغلق' end as "الوصول المباشر",
       (select coalesce(string_agg(distinct v.relname, '، '), 'لا يوجد')
          from pg_depend d join pg_rewrite r on r.oid = d.objid join pg_class v on v.oid = r.ev_class
         where d.refobjid = 'public.iqrarat'::regclass and d.classid = 'pg_rewrite'::regclass
           and (has_table_privilege('anon', v.oid, 'select') or has_table_privilege('authenticated', v.oid, 'select'))) as "عروض مكشوفة";
