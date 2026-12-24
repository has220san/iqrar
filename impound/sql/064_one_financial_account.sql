-- =====================================================================
-- حساب مالي واحد للموظف صاحب الوظيفتين (محمد عدنان: سائق + موظف ذهبان)
--
-- الحساب المالي (المشاوير والفواتير والدفعات والرصيد) مرتبط بالشخص لا بالوظيفة:
-- - يفتح «حسابي» ويسجّل مشاويره وفواتيره وهو في وضع السائق أو وضع ذهبان، والكشف والرصيد نفسهما.
-- - ما يسجّله ينتظر المراجعة في الوضعين، ولا يعتمد لنفسه شيئاً.
-- - في أمر الصرف يظهر اسمه مرة واحدة بلا مسمى وظيفي، و«سنداتي» واحدة في الوضعين.
-- لا يغيّر أي مبلغ أو قيد، ولا يتأثر به أي موظف له وظيفة واحدة.
--
-- يُنفَّذ في Supabase → SQL Editor. آمن لإعادة التنفيذ.
-- يشمل محتوى 059 كاملاً، فلا يلزم تنفيذ 059 قبله (ولا يضر إن نُفّذ).
-- =====================================================================

-- ---------- 1) الدوران لحساب واحد (من 059) ----------
alter table public.imp_staff add column if not exists alt_role  text;
alter table public.imp_staff add column if not exists alt_sites text[] not null default '{}';

-- الجلسة: تُرجع الدور الثاني حتى يظهر زر التبديل
create or replace function public.imp_session(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  return jsonb_build_object('username',s.username,'name',s.display_name,'role',s.role,'driver_id',s.driver_id,
    'alt_role', s.alt_role,
    'sites', case when s.role='manager' then (select coalesce(jsonb_agg(code order by sort),'[]') from imp_sites where active)
                  when s.role='driver' then '[]'::jsonb
                  else to_jsonb(s.sites) end,
    'all_sites', (select jsonb_agg(jsonb_build_object('code',code,'name',name,'active',active) order by sort) from imp_sites));
end $$;

-- التبديل بين الدورين: يتبادل الدور ومواقعه مع الدور الثاني
create or replace function public.imp_switch_role(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me_any(p_token);
  if s.alt_role is null or s.alt_role = s.role then raise exception 'ليس لحسابك دور ثانٍ'; end if;
  update public.imp_staff
     set role = s.alt_role, sites = coalesce(s.alt_sites, '{}'),
         alt_role = s.role, alt_sites = coalesce(s.sites, '{}')
   where username = s.username;
  insert into public.imp_audit(username, action, changes)
  values (s.username, 'switch_role', jsonb_build_object('from', s.role, 'to', s.alt_role));
  return public.imp_session(p_token);
end $$;


-- محمد عدنان: يبقى سائقاً (مربوطاً بسجله)، ودوره الثاني موظف ذهبان على موقع ذهبان
do $m$
declare u text := '0535604988'; s public.imp_staff;
begin
  select * into s from public.imp_staff where username = u;
  if not found then raise exception 'لم أجد حساب محمد عدنان (%) في الإيواء', u; end if;
  if s.role = 'dhahban' then
    -- مبدَّل مسبقاً إلى ذهبان: نصحّح الدور الثاني فقط
    update public.imp_staff set alt_role = 'driver', alt_sites = '{}', sites = array['dhahban'], active = true where username = u;
  else
    update public.imp_staff set role = 'driver', sites = '{}', alt_role = 'dhahban', alt_sites = array['dhahban'], active = true where username = u;
  end if;
  insert into public.imp_audit(username, action, changes)
  values ('import', 'staff_dual_role', jsonb_build_object('user', u, 'roles', array['driver','dhahban'], 'old_role', s.role));
end $m$;

-- ---------- 2) الحساب المالي لصاحبه بأي وظيفة كان ----------
-- السائق، أو من دوره الثاني سائق = حسابه فقط. المحاسب والمدير = أي سائق
create or replace function public.imp_da_driver_for(s public.imp_staff, p_driver bigint) returns bigint
language plpgsql stable as $$
begin
  if s.role in ('manager','accountant') then
    if p_driver is null then raise exception 'اختر السائق'; end if;
    return p_driver;
  end if;
  if s.role = 'driver' or s.alt_role = 'driver' then
    if s.driver_id is null then raise exception 'حسابك غير مربوط بسجل سائق. اطلب من المدير ربطه'; end if;
    return s.driver_id;
  end if;
  raise exception 'NOT_ALLOWED';
end $$;

-- تسجيل قيد: نفس 021، والفرق أن صاحب الوظيفتين يُعامل كسائق في حسابه حتى في وضع ذهبان
create or replace function public.imp_da_submit(p_token text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; did bigint; e public.imp_da_entries; k text := coalesce(p_data->>'kind','');
        amt numeric := nullif(regexp_replace(coalesce(p_data->>'amount',''),'[^0-9.\-]','','g'),'')::numeric;
        is_driver boolean; pk text; vid bigint; qr text := btrim(coalesce(p_data->>'qr_raw',''));
        inv text := btrim(coalesce(p_data->>'invoice_no','')); vat text := regexp_replace(coalesce(p_data->>'vat_no',''),'\D','','g');
        dup bigint; ph text[]; vst smallint; no_amt boolean := false;
begin
  s := public.imp_me_any(p_token);
  is_driver := s.role not in ('manager','accountant');  -- صاحب الحساب نفسه، بأي وظيفة كان
  did := public.imp_da_driver_for(s, nullif(p_data->>'driver_id','')::bigint);

  if (p_data->>'client_ref') is not null then
    select * into e from imp_da_entries where client_ref = (p_data->>'client_ref')::uuid;
    if found then return jsonb_build_object('id',e.id,'duplicate',true); end if;
  end if;

  if is_driver and k not in ('trip','expense') then raise exception 'NOT_ALLOWED'; end if;
  if k not in ('opening','trip','expense','payment','deduction','adjust','other') then raise exception 'نوع القيد غير معروف'; end if;
  pk := public.imp_norm_plate(p_data->>'plate');
  if pk <> '' then
    select id, status into vid, vst from imp_vehicles where plate_key = pk order by id desc limit 1;
  end if;
  -- مشوار بدون أجرة: للسائق فقط، وللمركبة التي صدر لها أمر خروج وخرجت. المحاسب يحدد الأجرة عند الاعتماد
  if (amt is null or amt = 0) and k = 'trip' and is_driver then
    if vid is null then raise exception 'اكتب الأجرة، أو اكتب لوحة مركبة مسجّلة في الحجز'; end if;
    if vst <> 7 then raise exception 'هذه المركبة لم تخرج بعد، فاكتب الأجرة'; end if;
    no_amt := true; amt := 0;
  end if;
  if not no_amt and (amt is null or amt = 0) then raise exception 'اكتب المبلغ'; end if;
  if amt < 0 and k not in ('opening','adjust') then raise exception 'المبلغ يجب أن يكون موجباً'; end if;
  if k = 'trip' and btrim(coalesce(p_data->>'plate','')) = '' and btrim(coalesce(p_data->>'description','')) = '' then
    raise exception 'اكتب رقم لوحة المركبة المنقولة أو وصف المشوار';
  end if;
  if k = 'expense' and btrim(coalesce(p_data->>'description','')) = '' and btrim(coalesce(p_data->>'vendor','')) = '' then
    raise exception 'اكتب بيان المصروف (مثلاً: ديزل)';
  end if;
  ph := array(select x from jsonb_array_elements_text(coalesce(p_data->'photos','[]')) x where x like 'v/%');
  if is_driver and k = 'expense' and coalesce(array_length(ph,1),0) = 0 then
    raise exception 'أرفق صورة الفاتورة';
  end if;

  -- الفاتورة مسجلة من قبل؟
  select id into dup from imp_da_entries
   where status <> 'rejected' and ((qr <> '' and md5(qr_raw) = md5(qr)) or (vat <> '' and inv <> '' and vat_no = vat and invoice_no = inv))
   limit 1;
  if dup is not null then raise exception 'هذه الفاتورة مسجلة من قبل (قيد رقم %)', dup; end if;

  insert into imp_da_entries(client_ref, driver_id, entry_date, kind, description, debit, credit, status,
      plate, vehicle_id, from_place, to_place, entry_mode, invoice_no, vendor, vat_no, invoice_at, vat_amount, qr_raw,
      photos, notes, requested, created_by, reviewed_by, reviewed_at)
  values (nullif(p_data->>'client_ref','')::uuid, did,
      coalesce(nullif(p_data->>'entry_date','')::date, (now() at time zone 'Asia/Riyadh')::date), k,
      btrim(coalesce(p_data->>'description','')),
      case when k in ('payment','deduction') then amt when amt < 0 then -amt else 0 end,
      case when k in ('payment','deduction') then 0 when amt > 0 then amt else 0 end,
      case when is_driver then 'pending' else 'approved' end,
      btrim(coalesce(p_data->>'plate','')), vid, btrim(coalesce(p_data->>'from_place','')), btrim(coalesce(p_data->>'to_place','')),
      case when k='expense' then coalesce(nullif(p_data->>'entry_mode',''),'manual') else '' end,
      inv, btrim(coalesce(p_data->>'vendor','')), vat, nullif(p_data->>'invoice_at','')::timestamptz,
      nullif(regexp_replace(coalesce(p_data->>'vat_amount',''),'[^0-9.]','','g'),'')::numeric, qr,
      ph, btrim(coalesce(p_data->>'notes','')), case when is_driver and not no_amt then amt end, s.username,
      case when is_driver then null else s.username end, case when is_driver then null else now() end)
  returning * into e;
  insert into imp_audit(username,action,changes) values (s.username,'da_submit',jsonb_build_object('entry',e.id,'driver',did,'kind',k,'amount',amt));
  return jsonb_build_object('id',e.id,'status',e.status);
end $$;

-- ---------- 3) قائمة المستفيدين في أمر الصرف: صاحب الوظيفتين بلا مسمى وظيفي ----------
create or replace function public.imp_staff_pick(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'accountant');
  return (select coalesce(jsonb_agg(jsonb_build_object('username', username,
            'name', coalesce(nullif(display_name,''), username), 'role', role, 'dual', alt_role is not null)
            order by coalesce(nullif(display_name,''), username)), '[]')
          from imp_staff where active);
end $$;

-- ---------- النتيجة: يجب أن يظهر سطر واحد، والسائق المربوط «محمد عدنان» ----------
select s.username as "اسم الدخول", s.display_name as "الاسم", s.role as "الدور الحالي", s.alt_role as "الدور الثاني",
       d.name as "الحساب المالي",
       (select count(*) from public.imp_da_entries e where e.driver_id = s.driver_id) as "عدد القيود",
       (select coalesce(sum(credit - debit), 0) from public.imp_da_entries e where e.driver_id = s.driver_id and e.status = 'approved') as "الرصيد"
from public.imp_staff s left join public.imp_drivers d on d.id = s.driver_id
where s.username = '0535604988' or s.display_name like '%محمد%عدنان%';
