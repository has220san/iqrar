-- =====================================================================
-- نظام إيواء المركبات — تقرير المركبة عند اعتماد فواتير السائقين
-- يُنفَّذ في Supabase → SQL Editor بعد 050. آمن لإعادة التنفيذ، ولا يغيّر أي بيانات.
--
-- عند مراجعة فاتورة (صيانة، ديزل، بنزين) يرى المراجع (محمد الشريف وصديق) لمركبة السائق:
--   آخر فواتير الصيانة، آخر تعبئات الديزل أو البنزين، وإجمالي التكاليف حتى تاريخ آخر فاتورة.
-- الفاتورة لا تحمل رقم السطحة، فالتقرير حسب السائق (كل سائق ومركبته).
-- تُحسب قيمة الفاتورة كاملة قبل نسبة التحمّل، للفواتير المعتمدة نهائياً أو أولياً.
-- المرفوضة، والتي لم تُراجع بعد، والفاتورة المعروضة نفسها لا تُحسب.
-- =====================================================================

-- ---------- نوع الفاتورة من البيان: fuel وقود، maint صيانة، mixed الاثنان معاً، other غير ذلك ----------
create or replace function public.imp_da_cat_text(p_text text) returns text
language plpgsql immutable as $$
declare t text := translate(coalesce(p_text,''), 'أإآىة', 'ااايه'); f boolean; m boolean;
begin
  f := t ~ '(ديزل|بنزين|وقود|محروقات)';
  m := t ~ '(صيان|زيت|زيوت|فلتر|فلاتر|بنشر|كفر|اطار|لستيك|قطع غيار|قطعه غيار|ميكانيك|سمكر|بطاري|بطايات|ورشه|كهرباء|فحم|قماش|دسك|قير|ردي?تر|رداتير|راتير|فرامل|هيدرول|هيدورل|كلتش|سلف|ديمنو|دينمو|مكيف|فريون|لحام|لمب|شمعه|اصطلب|مكين|مكني|طرمب|طبلون|دركسون|دروكسون|دفرنس|مخرطه|تنجيد|واير|اصلاح|اصلاخ|تغير|تغيير|غيار|تركيب|(^|\s|و)سير(\s|$))';
  if t ~ '(مرحل|تامين الصيانه)' then return 'other'; end if;  -- رصيد مرحّل، ليس فاتورة صيانة
  return case when f and m then 'mixed' when f then 'fuel' when m then 'maint' else 'other' end;
end $$;

-- البيان أولاً، وإن لم يدل على شيء فاسم المحل (مثل: محطة …)
create or replace function public.imp_da_cat(p_desc text, p_vendor text) returns text
language sql immutable as $$
  select case when public.imp_da_cat_text(p_desc) <> 'other' then public.imp_da_cat_text(p_desc)
              when public.imp_da_cat_text(p_vendor) <> 'other' then public.imp_da_cat_text(p_vendor)
              when btrim(coalesce(p_desc,'')) = '' and coalesce(p_vendor,'') ~ '(محطة|محطه|الدريس|ساسكو|نفط)' then 'fuel'
              else 'other' end;
$$;

-- ---------- تقرير سائق واحد، بدون الفاتورة التي تُراجع الآن ----------
create or replace function public.imp_da_truck_report_one(p_driver bigint, p_except bigint) returns jsonb
language sql stable set search_path = public as $$
  with x as (
    select e.id, e.entry_date, btrim(e.description) as description, e.vendor, coalesce(e.gross, e.credit) as amount,
           e.status, public.imp_da_cat(e.description, e.vendor) as cat
    from imp_da_entries e
    where e.driver_id = p_driver and e.id <> p_except and e.kind = 'expense' and e.debit = 0
      and (e.status = 'approved' or (e.status = 'pending' and e.pre_at is not null))
  ), r as (
    select x.*, jsonb_build_object('date', entry_date, 'description', description, 'vendor', vendor, 'amount', amount,
                                   'cat', cat, 'status', status) as j,
           row_number() over (partition by cat in ('maint','mixed') order by entry_date desc, id desc) as nm,
           row_number() over (partition by cat in ('fuel','mixed')  order by entry_date desc, id desc) as nf
    from x
  )
  select jsonb_build_object(
    'maint', coalesce(jsonb_agg(j order by nm) filter (where cat in ('maint','mixed') and nm <= 5), '[]'),
    'fuel',  coalesce(jsonb_agg(j order by nf) filter (where cat in ('fuel','mixed')  and nf <= 5), '[]'),
    'maint_total', coalesce(sum(amount) filter (where cat = 'maint'), 0), 'maint_count', count(*) filter (where cat = 'maint'),
    'fuel_total',  coalesce(sum(amount) filter (where cat = 'fuel'),  0), 'fuel_count',  count(*) filter (where cat = 'fuel'),
    'mixed_total', coalesce(sum(amount) filter (where cat = 'mixed'), 0), 'mixed_count', count(*) filter (where cat = 'mixed'),
    'other_total', coalesce(sum(amount) filter (where cat = 'other'), 0), 'other_count', count(*) filter (where cat = 'other'),
    'first_date', min(entry_date), 'last_date', max(entry_date))
  from r;
$$;

-- ---------- تقارير كل الفواتير المعلّقة: {رقم الفاتورة: التقرير} (مراجع الصيانة والمدير) ----------
create or replace function public.imp_da_truck_reports(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_object_agg(e.id::text, public.imp_da_truck_report_one(e.driver_id, e.id)), '{}')
          from imp_da_entries e where e.kind = 'expense' and e.status = 'pending' and e.debit = 0);
end $$;

revoke all on function public.imp_da_cat_text(text) from public, anon, authenticated;
revoke all on function public.imp_da_cat(text, text) from public, anon, authenticated;
revoke all on function public.imp_da_truck_report_one(bigint, bigint) from public, anon, authenticated;

-- النتيجة: كيف صُنّفت فواتير كل سائق
select d.name as "السائق",
       coalesce(sum(coalesce(e.gross, e.credit)) filter (where public.imp_da_cat(e.description, e.vendor) = 'maint'), 0) as "صيانة",
       coalesce(sum(coalesce(e.gross, e.credit)) filter (where public.imp_da_cat(e.description, e.vendor) = 'fuel'), 0)  as "ديزل وبنزين",
       coalesce(sum(coalesce(e.gross, e.credit)) filter (where public.imp_da_cat(e.description, e.vendor) = 'mixed'), 0) as "ديزل مع صيانة",
       coalesce(sum(coalesce(e.gross, e.credit)) filter (where public.imp_da_cat(e.description, e.vendor) = 'other'), 0) as "أخرى",
       max(e.entry_date) as "آخر فاتورة"
from public.imp_da_entries e join public.imp_drivers d on d.id = e.driver_id
where e.kind = 'expense' and e.debit = 0 and (e.status = 'approved' or (e.status = 'pending' and e.pre_at is not null))
group by d.name order by d.name;
