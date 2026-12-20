-- =====================================================================
-- نظام إيواء المركبات — فواتير صيانة السائقين: اعتماد أولي ثم أمين الصندوق، ونسبة تحمّل السائق
-- يُنفَّذ في Supabase → SQL Editor بعد 009 و 016 و 021. آمن لإعادة التنفيذ.
--
-- 1) فاتورة الصيانة التي يرفعها السائق (صيانة، زيت وفلتر، بنشر / كفرات، قطع غيار، ورشة…)
--    تذهب أولاً إلى «مراجع فواتير الصيانة» (محمد الشريف) للاعتماد الأولي أو الرفض بسبب.
--    بعد اعتماده تصل إلى أمين الصندوق (المحاسب) للاعتماد النهائي. لا يعتمدها المحاسب قبل ذلك.
--    المدير يستطيع الاعتماد الأولي والنهائي.
--    المراجع يُحدَّد من «الموظفون» (المدير) بخانة «مراجع فواتير الصيانة»، أياً كان دوره.
-- 2) نسبة التحمّل: أمين الصندوق يحدد نسبة يتحمّلها السائق من الفاتورة عند الاعتماد النهائي.
--    للسائق نسبة افتراضية (يغيّرها المحاسب من كشف السائق) تُقترح تلقائياً لفواتير الصيانة،
--    ويمكن تغييرها لكل فاتورة. ما يدخل رصيد السائق (له) = قيمة الفاتورة × (100 − النسبة) ÷ 100.
--    تُحفظ قيمة الفاتورة الكاملة والنسبة على القيد وتظهر في الكشف.
-- الفواتير المرفوعة قبل هذا الملف لا تتغيّر (تبقى عند المحاسب مباشرة).
-- =====================================================================

-- ---------- الأعمدة ----------
alter table public.imp_staff add column if not exists maint_reviewer boolean not null default false;

alter table public.imp_drivers add column if not exists bear_pct numeric(5,2) not null default 0;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'imp_drivers_bear_pct_chk') then
    alter table public.imp_drivers add constraint imp_drivers_bear_pct_chk check (bear_pct between 0 and 100);
  end if;
end $$;

alter table public.imp_da_entries add column if not exists is_maint boolean not null default false; -- فاتورة صيانة تمر بالاعتماد الأولي
alter table public.imp_da_entries add column if not exists pre_by   text;                           -- من اعتمدها (أو رفضها) أولياً
alter table public.imp_da_entries add column if not exists pre_at   timestamptz;
alter table public.imp_da_entries add column if not exists pre_note text not null default '';
alter table public.imp_da_entries add column if not exists gross    numeric(12,2);                  -- قيمة الفاتورة كاملة
alter table public.imp_da_entries add column if not exists bear_pct numeric(5,2);                   -- نسبة تحمّل السائق
create index if not exists imp_da_maint_wait on public.imp_da_entries(created_at)
  where is_maint and status = 'pending' and pre_at is null;

-- ---------- هل الفاتورة فاتورة صيانة؟ (من البيان أو اسم المورد) ----------
create or replace function public.imp_da_is_maint(p_text text) returns boolean
language sql immutable as $$
  select coalesce(p_text,'') ~ '(صيان|زيت|فلتر|فلاتر|بنشر|كفر|إطار|اطار|قطع غيار|قطعة غيار|ميكانيك|سمكر|بطاري|ورشة|ورشه|كهرباء سيارات|فحمات|قير|رديتر)';
$$;

-- كل فاتورة جديدة يرفعها السائق (بانتظار المراجعة) تُعلَّم إن كانت صيانة
create or replace function public.imp_da_mark_maint() returns trigger
language plpgsql as $$
begin
  if new.kind = 'expense' and new.status = 'pending' then
    new.is_maint := public.imp_da_is_maint(coalesce(new.description,'') || ' ' || coalesce(new.vendor,''));
  end if;
  return new;
end $$;
drop trigger if exists imp_da_mark_maint on public.imp_da_entries;
create trigger imp_da_mark_maint before insert on public.imp_da_entries
  for each row execute function public.imp_da_mark_maint();

-- ---------- هل هذا الموظف مراجع الصيانة؟ وكم فاتورة تنتظره ----------
create or replace function public.imp_maint_me(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; ok boolean;
begin
  s := public.imp_me_any(p_token);
  ok := s.role = 'manager' or coalesce(s.maint_reviewer, false);
  return jsonb_build_object('reviewer', ok,
    'pending', case when ok then (select count(*) from imp_da_entries where is_maint and status='pending' and pre_at is null) else 0 end);
end $$;

-- ---------- قائمة المراجع: ما ينتظره، وآخر ما رُوجع ----------
create or replace function public.imp_da_maint_queue(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  return jsonb_build_object(
    'pending', (select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'client_ref'
                   || jsonb_build_object('driver_name', d.name) order by e.created_at), '[]')
                from imp_da_entries e join imp_drivers d on d.id = e.driver_id
                where e.is_maint and e.status = 'pending' and e.pre_at is null),
    'done', (select coalesce(jsonb_agg(x order by x->>'pre_at' desc), '[]') from (
               select to_jsonb(e) - 'qr_raw' - 'client_ref'
                   || jsonb_build_object('driver_name', d.name,
                        'pre_name', coalesce((select display_name from imp_staff where username = e.pre_by), e.pre_by),
                        'reviewed_name', coalesce((select display_name from imp_staff where username = e.reviewed_by), e.reviewed_by)) as x
               from imp_da_entries e join imp_drivers d on d.id = e.driver_id
               where e.is_maint and e.pre_at is not null and e.pre_at > now() - interval '30 days'
               order by e.pre_at desc limit 60) q));
end $$;

-- ---------- الاعتماد الأولي أو الرفض (مراجع الصيانة أو المدير) ----------
create or replace function public.imp_da_pre_review(p_token text, p_id bigint, p_action text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries;
begin
  s := public.imp_me_any(p_token);
  if not (s.role = 'manager' or coalesce(s.maint_reviewer, false)) then raise exception 'NOT_ALLOWED'; end if;
  select * into e from imp_da_entries where id = p_id for update;
  if not found then raise exception 'الفاتورة غير موجودة'; end if;
  if not e.is_maint or e.status <> 'pending' or e.pre_at is not null then
    raise exception 'الفاتورة ليست بانتظار الاعتماد الأولي';
  end if;
  if p_action = 'approve' then
    update imp_da_entries set pre_by = s.username, pre_at = now(), pre_note = btrim(coalesce(p_note,'')) where id = e.id;
  elsif p_action = 'reject' then
    if btrim(coalesce(p_note,'')) = '' then raise exception 'اكتب سبب الرفض'; end if;
    update imp_da_entries set pre_by = s.username, pre_at = now(), pre_note = btrim(p_note),
           status = 'rejected', reviewed_by = s.username, reviewed_at = now(), review_note = 'رُفضت في الاعتماد الأولي: ' || btrim(p_note)
     where id = e.id;
  else
    raise exception 'إجراء غير معروف';
  end if;
  insert into imp_audit(username, action, changes)
  values (s.username, 'da_pre_' || p_action, jsonb_build_object('entry', e.id, 'driver', e.driver_id, 'note', p_note));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- اعتماد أمين الصندوق: مثل 021، مع نسبة التحمّل وشرط الاعتماد الأولي ----------
-- p_amount: للفاتورة = قيمتها كاملة، وللمشوار = الأجرة. p_pct: نسبة تحمّل السائق من الفاتورة (0–100)
drop function if exists public.imp_da_review(text, bigint, text, numeric, text);
create or replace function public.imp_da_review(p_token text, p_id bigint, p_action text, p_amount numeric default null,
                                                p_note text default '', p_pct numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; e public.imp_da_entries; is_debit boolean; g numeric; pct numeric;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  select * into e from imp_da_entries where id=p_id for update;
  if not found then raise exception 'القيد غير موجود'; end if;
  is_debit := e.debit > 0 or (e.credit = 0 and e.kind in ('payment','deduction'));
  if p_action = 'approve' then
    if e.status <> 'pending' then raise exception 'القيد ليس بانتظار المراجعة'; end if;
    if e.is_maint and e.pre_at is null and s.role <> 'manager' then
      raise exception 'فاتورة الصيانة بانتظار الاعتماد الأولي من مراجع الصيانة';
    end if;
    if p_amount is not null and p_amount <= 0 then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
    if e.kind = 'expense' and not is_debit then
      g := coalesce(p_amount, e.credit);
      if g is null or g <= 0 then raise exception 'اكتب قيمة الفاتورة قبل الاعتماد'; end if;
      pct := coalesce(p_pct, case when e.is_maint then (select bear_pct from imp_drivers where id = e.driver_id) end, 0);
      if pct < 0 or pct > 100 then raise exception 'نسبة التحمّل بين 0 و 100'; end if;
      update imp_da_entries set status='approved', gross = round(g, 2), bear_pct = round(pct, 2),
        credit = round(g * (100 - pct) / 100, 2), debit = 0,
        reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(p_note,'')
      where id=e.id;
    else
      if p_amount is null and e.debit = 0 and e.credit = 0 then raise exception 'اكتب الأجرة قبل الاعتماد'; end if;
      update imp_da_entries set status='approved',
        credit = case when not is_debit and p_amount is not null then p_amount else credit end,
        debit  = case when is_debit and p_amount is not null then p_amount else debit end,
        reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(p_note,'')
      where id=e.id;
    end if;
  elsif p_action = 'reject' then
    if e.status = 'rejected' then raise exception 'القيد ملغى من قبل'; end if;
    if btrim(coalesce(p_note,'')) = '' then raise exception 'اكتب سبب الرفض أو الإلغاء'; end if;
    update imp_da_entries set status='rejected', reviewed_by=s.username, reviewed_at=now(), review_note=btrim(p_note) where id=e.id;
  elsif p_action = 'checked' then
    update imp_da_entries set needs_review=false, reviewed_by=s.username, reviewed_at=now(), review_note=coalesce(nullif(btrim(p_note),''),review_note) where id=e.id;
  else
    raise exception 'إجراء غير معروف';
  end if;
  insert into imp_audit(username,action,changes) values (s.username,'da_'||p_action,
    jsonb_build_object('entry',e.id,'driver',e.driver_id,'amount',p_amount,'pct',pct,'note',p_note,
      'before',jsonb_build_object('debit',e.debit,'credit',e.credit,'status',e.status)));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- ما ينتظر المحاسب: مثل 009، مع اسم المعتمد الأولي ونسبة السائق الافتراضية ----------
create or replace function public.imp_da_pending(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'client_ref' || jsonb_build_object('driver_name',d.name,
            'driver_bear_pct', d.bear_pct,
            'pre_name', coalesce((select display_name from imp_staff where username = e.pre_by), e.pre_by)) order by e.created_at),'[]')
          from imp_da_entries e join imp_drivers d on d.id=e.driver_id
          where e.status='pending' or (e.needs_review and e.status<>'rejected'));
end $$;

-- ---------- كشف السائق: مثل 009، مع نسبة التحمّل الافتراضية واسم المعتمد الأولي ----------
create or replace function public.imp_da_statement(p_token text, p_driver bigint default null, p_month text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; m0 date; m1 date;
begin
  s := public.imp_me_any(p_token);
  did := public.imp_da_driver_for(s, p_driver);
  if coalesce(p_month,'') ~ '^\d{4}-\d{2}$' then
    m0 := (p_month || '-01')::date; m1 := (m0 + interval '1 month')::date;
  end if;
  return jsonb_build_object(
    'driver',(select jsonb_build_object('id',id,'name',name,'phone',phone,'bear_pct',bear_pct) from imp_drivers where id=did),
    'balance',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved'),
    'pending_amount',(select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='pending'),
    'month',coalesce(to_char(m0,'YYYY-MM'),''),
    'opening',case when m0 is null then 0 else
       (select coalesce(sum(credit-debit),0) from imp_da_entries where driver_id=did and status='approved' and entry_date < m0) end,
    'months',(select coalesce(jsonb_agg(x order by x desc),'[]') from
       (select distinct to_char(entry_date,'YYYY-MM') x from imp_da_entries where driver_id=did) q),
    'entries',(select coalesce(jsonb_agg(to_jsonb(e) - 'qr_raw' - 'driver_id' - 'client_ref'
         || jsonb_build_object('pre_name', coalesce((select display_name from imp_staff where username = e.pre_by), e.pre_by))
         order by e.entry_date, e.id),'[]')
       from imp_da_entries e where e.driver_id=did
         and (m0 is null or (e.entry_date >= m0 and e.entry_date < m1))));
end $$;

-- ---------- نسبة التحمّل الافتراضية للسائق (المحاسب والمدير) ----------
create or replace function public.imp_da_set_bear_pct(p_token text, p_driver bigint, p_pct numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; old numeric;
begin
  s := public.imp_me_any(p_token);
  if s.role not in ('manager','accountant') then raise exception 'NOT_ALLOWED'; end if;
  if p_pct is null or p_pct < 0 or p_pct > 100 then raise exception 'نسبة التحمّل بين 0 و 100'; end if;
  select bear_pct into old from imp_drivers where id = p_driver and kind = 'internal' for update;
  if not found then raise exception 'السائق غير موجود'; end if;
  update imp_drivers set bear_pct = round(p_pct, 2) where id = p_driver;
  insert into imp_audit(username, action, changes)
  values (s.username, 'da_bear_pct', jsonb_build_object('driver', p_driver, 'from', old, 'to', round(p_pct, 2)));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- تعيين مراجع فواتير الصيانة (المدير) ----------
create or replace function public.imp_staff_set_maint(p_token text, p_username text, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; u text := lower(btrim(coalesce(p_username,'')));
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  update imp_staff set maint_reviewer = coalesce(p_on, false) where username = u;
  if not found then raise exception 'احفظ الموظف أولاً'; end if;
  insert into imp_audit(username, action, changes) values (s.username, 'staff_maint_reviewer', jsonb_build_object('user', u, 'on', coalesce(p_on, false)));
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.imp_da_is_maint(text) from public, anon, authenticated;
revoke all on function public.imp_da_mark_maint() from public, anon, authenticated;
