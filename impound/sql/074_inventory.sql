-- =====================================================================
-- جرد الأحواش: الحارس يصوّر اللوحة، فتظهر بيانات المركبة ويؤكد وجودها
-- يُنفَّذ في Supabase → SQL Editor بعد 063. آمن لإعادة التنفيذ. لا يغيّر أي بيانات عند تنفيذه.
--
-- - المدير يفتح جرداً لحوش واحد ويختار الحراس المكلّفين. تُحفظ عندها قائمة
--   المركبات المفترض وجودها في الحوش (imp_inv_expected).
-- - صورة اللوحة تُقرأ داخل جوال الحارس ولا تُرسل ولا تُحفظ. ما يصل هنا هو الرقم فقط.
-- - المركبة المكتملة تُسجَّل «تم الجرد». والناقصة يعبّئ الحارس حقولها الفارغة فقط
--   (لا يغيّر قيمة مسجلة). وغير المسجلة يُنشأ لها ملف «بانتظار المراجعة».
-- - عند الانتهاء من الحوش تظهر قائمة منفصلة بالمركبات المسجلة فيه ولم تُجرد،
--   ويُكتب أمام كل مركبة: نُقلت إلى حوش آخر، أو خرجت، أو لم يُعرف مكانها.
-- - لا يُنقل موقع ولا يُسجَّل خروج تلقائياً: الفروقات تظهر للمدير ليقرر.
-- =====================================================================

create table if not exists public.imp_inv (
  id        bigserial primary key,
  site      text not null references public.imp_sites(code),
  staff     text[] not null default '{}',          -- أسماء دخول الحراس المكلّفين
  opened_by text not null, opened_at timestamptz not null default now(),
  finished_by text,        finished_at timestamptz, -- الحارس ضغط «تم الانتهاء من جرد الحوش»
  closed_by text,          closed_at timestamptz
);
-- جرد مفتوح واحد لكل حوش
create unique index if not exists imp_inv_open_site on public.imp_inv(site) where closed_at is null;

create table if not exists public.imp_inv_expected (
  inv_id     bigint not null references public.imp_inv(id) on delete cascade,
  vehicle_id bigint not null references public.imp_vehicles(id) on delete cascade,
  primary key (inv_id, vehicle_id)
);
create index if not exists imp_inv_expected_vehicle on public.imp_inv_expected(vehicle_id);

create table if not exists public.imp_inv_items (
  id         bigserial primary key,
  inv_id     bigint not null references public.imp_inv(id) on delete cascade,
  vehicle_id bigint not null references public.imp_vehicles(id) on delete cascade,
  client_ref uuid not null unique,                 -- يمنع التكرار عند إعادة الإرسال
  result     text not null check (result in ('ok','other_site','transit','exited','new')),
  from_site  text not null default '',             -- الموقع المسجل وقت الجرد
  bay        text not null default '',
  read_plate text not null default '',             -- ما قرأه البرنامج من الصورة
  typed      boolean not null default false,       -- الحارس كتب الرقم أو صحّحه
  vin_unread boolean not null default false,
  no_plate   boolean not null default false,
  filled     jsonb not null default '{}',          -- الحقول التي عبّأها الحارس
  note       text not null default '',
  counted_by text not null,
  counted_at timestamptz not null default now(),
  unique (inv_id, vehicle_id)
);
create index if not exists imp_inv_items_vehicle on public.imp_inv_items(vehicle_id);

-- التحقق من المركبات التي لم تُجرد بعد الانتهاء من الحوش
create table if not exists public.imp_inv_checks (
  inv_id     bigint not null references public.imp_inv(id) on delete cascade,
  vehicle_id bigint not null references public.imp_vehicles(id) on delete cascade,
  answer     text not null check (answer in ('moved','exited','unknown')),
  to_site    text references public.imp_sites(code),
  note       text not null default '',
  checked_by text not null,
  checked_at timestamptz not null default now(),
  primary key (inv_id, vehicle_id)
);
create index if not exists imp_inv_checks_vehicle on public.imp_inv_checks(vehicle_id);

alter table public.imp_inv_checks   enable row level security;
alter table public.imp_inv          enable row level security;
alter table public.imp_inv_expected enable row level security;
alter table public.imp_inv_items    enable row level security;
revoke all on public.imp_inv, public.imp_inv_expected, public.imp_inv_items, public.imp_inv_checks from anon, authenticated;

-- البحث بأرقام اللوحة وحدها (الأرشيف كبير)
create index if not exists imp_vehicles_plate_digits on public.imp_vehicles(public.imp_plate_digits(plate));

-- ---------- مساعدة ----------
-- الجرد المفتوح إن كان المستخدم مكلّفاً به أو مديراً
create or replace function public.imp_inv_for(s public.imp_staff, p_inv bigint) returns public.imp_inv
language plpgsql stable security definer set search_path = public as $$
declare i public.imp_inv;
begin
  select * into i from imp_inv where id = p_inv;
  if not found then raise exception 'الجرد غير موجود'; end if;
  if s.role <> 'manager' and not (s.username = any(i.staff)) then raise exception 'NOT_ALLOWED'; end if;
  if i.closed_at is not null then raise exception 'أُغلق هذا الجرد'; end if;
  return i;
end $$;

create or replace function public.imp_inv_staff_name(p_user text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(display_name,'') from imp_staff where username = p_user), p_user)
$$;

-- الحقول الأساسية الناقصة في الملف
create or replace function public.imp_inv_missing(v public.imp_vehicles) returns text[]
language sql immutable as $$
  select array_remove(array[
    case when public.imp_norm_plate(v.plate) = '' then 'plate' end,
    case when v.vin = '' then 'vin' end,
    case when btrim(v.make_model) = '' then 'make_model' end,
    case when btrim(v.color) = '' then 'color' end], null)
$$;

-- ---------- قائمة الجرد ----------
-- المدير والمحاسب: كل الجرود. غيرهما: المفتوح المكلّف به فقط
create or replace function public.imp_inv_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; allv boolean;
begin
  s := public.imp_me(p_token);
  allv := s.role in ('manager','accountant');
  return jsonb_build_object(
    'invs', (select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'site',i.site,'site_name',st.name,
        'opened_at',i.opened_at,'opened_by',public.imp_inv_staff_name(i.opened_by),'closed_at',i.closed_at,
        'finished_at',i.finished_at,'finished_by',public.imp_inv_staff_name(i.finished_by),
        'can_count', i.closed_at is null and (s.role='manager' or s.username = any(i.staff)),
        'staff',(select coalesce(jsonb_agg(jsonb_build_object('username',u,'name',public.imp_inv_staff_name(u))),'[]') from unnest(i.staff) u),
        'expected',(select count(*) from imp_inv_expected e where e.inv_id=i.id),
        'expected_done',(select count(*) from imp_inv_expected e join imp_inv_items t on t.inv_id=e.inv_id and t.vehicle_id=e.vehicle_id where e.inv_id=i.id),
        'done',(select count(*) from imp_inv_items t where t.inv_id=i.id),
        'mine',(select count(*) from imp_inv_items t where t.inv_id=i.id and t.counted_by=s.username))
        order by i.closed_at is not null, i.id desc),'[]')
      from imp_inv i join imp_sites st on st.code=i.site
      where allv or (i.closed_at is null and s.username = any(i.staff))),
    'people', case when s.role='manager' then
      (select coalesce(jsonb_agg(jsonb_build_object('username',username,'name',coalesce(nullif(display_name,''),username),'role',role,'sites',sites)
                order by role not in ('guard','dhahban'), display_name),'[]')
       from imp_staff where active and role not in ('driver','manager')) end);
end $$;

-- ---------- فتح الجرد، تعديل المكلّفين، الإغلاق ----------
create or replace function public.imp_inv_staff_clean(p_staff text[]) returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(username order by username),'{}') from imp_staff
  where active and role <> 'driver' and username = any(coalesce(p_staff,'{}'))
$$;

create or replace function public.imp_inv_open(p_token text, p_site text, p_staff text[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i bigint; n int; st text[] := public.imp_inv_staff_clean(p_staff);
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  if not exists (select 1 from imp_sites where code=p_site and active) then raise exception 'اختر الحوش'; end if;
  if st = '{}' then raise exception 'اختر حارساً واحداً على الأقل'; end if;
  if exists (select 1 from imp_inv where site=p_site and closed_at is null) then raise exception 'يوجد جرد مفتوح لهذا الحوش'; end if;
  insert into imp_inv(site,staff,opened_by) values (p_site,st,s.username) returning id into i;
  insert into imp_inv_expected(inv_id,vehicle_id)
    select i, v.id from imp_vehicles v where v.site=p_site and public.imp_counted(v.status);
  get diagnostics n = row_count;
  insert into imp_audit(username,action,changes) values (s.username,'inv_open',jsonb_build_object('inv',i,'site',p_site,'staff',st,'expected',n));
  return jsonb_build_object('id',i,'expected',n);
end $$;

create or replace function public.imp_inv_set_staff(p_token text, p_inv bigint, p_staff text[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; st text[] := public.imp_inv_staff_clean(p_staff);
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  if st = '{}' then raise exception 'اختر حارساً واحداً على الأقل'; end if;
  update imp_inv set staff=st where id=p_inv and closed_at is null;
  if not found then raise exception 'الجرد غير موجود أو مغلق'; end if;
  insert into imp_audit(username,action,changes) values (s.username,'inv_staff',jsonb_build_object('inv',p_inv,'staff',st));
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.imp_inv_close(p_token text, p_inv bigint, p_reopen boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, variadic '{}'::text[]);
  select * into i from imp_inv where id=p_inv for update;
  if not found then raise exception 'الجرد غير موجود'; end if;
  if p_reopen then
    if exists (select 1 from imp_inv where site=i.site and closed_at is null and id<>i.id) then raise exception 'يوجد جرد مفتوح لهذا الحوش'; end if;
    update imp_inv set closed_at=null, closed_by=null where id=i.id;
  else
    update imp_inv set closed_at=coalesce(closed_at,now()), closed_by=coalesce(closed_by,s.username) where id=i.id;
  end if;
  insert into imp_audit(username,action,changes) values (s.username,case when p_reopen then 'inv_reopen' else 'inv_close' end,jsonb_build_object('inv',i.id,'site',i.site));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- البحث عن المركبة المصوّرة ----------
-- level: 3 مطابقة (أرقام وحروف، ولو بترتيب حروف معكوس، أو رقم هيكل كامل)
--        2 الأرقام مطابقة، والحروف غير معروفة أو اختلف منها حرف واحد   1 قريبة (رقم واحد أو الحروف مختلفة)
create or replace function public.imp_inv_find(p_token text, p_inv bigint, p_plate text, p_vin text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; d text := public.imp_plate_digits(p_plate); l text := public.imp_plate_letters(p_plate);
        vn text := public.imp_norm_vin(p_vin); near text[] := '{}';
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if d = '' and vn = '' then raise exception 'اكتب أرقام اللوحة أو رقم الهيكل'; end if;
  -- قراءة أخطأت في رقم واحد: لا تُقبل إلا إذا طابقت الحروف
  if d <> '' and length(l) = 3 then
    select array_agg(distinct public.imp_plate_digits(overlay(d placing c::text from p for 1))) into near
    from generate_series(1,length(d)) p, generate_series(0,9) c;
    near := array_remove(near, d);
  end if;
  return (with m as (
      select v.*, public.imp_plate_letters(v.plate) vl, public.imp_plate_digits(v.plate) vd
      from imp_vehicles v where d <> '' and public.imp_plate_digits(v.plate) = any(near || d)
      union
      select v.*, public.imp_plate_letters(v.plate), public.imp_plate_digits(v.plate)
      from imp_vehicles v where vn <> '' and v.vin <> '' and (v.vin = vn or (length(vn) >= 5 and v.status <> 7 and right(v.vin,length(vn)) = vn))),
    r as (select m.*, case
        when vn <> '' and m.vin = vn then 3
        when d <> '' and vd = d and l <> '' and vl in (l, reverse(l)) then 3
        when d <> '' and vd = d and (l = '' or vl = '') then 2
        -- الأرقام مطابقة وحرف واحد من الثلاثة مختلف: غالباً خطأ قراءة
        when d <> '' and vd = d and length(l) = 3 and length(vl) = 3 and
          (select max(h) from (select count(*) filter (where substr(l,k,1) = substr(o,k,1)) h
             from (values (vl),(reverse(vl))) z(o), generate_series(1,3) k group by o) q) = 2 then 2
        when vn <> '' and m.vin <> '' and right(m.vin,length(vn)) = vn then 2
        when d <> '' and vd = d then 1
        when vl <> '' and vl in (l, reverse(l)) then 1
        else 0 end lvl from m),
    -- من الأرشيف: المطابقة التامة فقط، وآخر خروج فقط
    x as (select r.* from r where lvl > 0 and status <> 7
          union all
          (select r.* from r where lvl = 3 and status = 7 order by exit_at desc nulls last, id desc limit 1))
    select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'level',x.lvl,'plate',x.plate,'vin',x.vin,'impound_no',x.impound_no,
        'make_model',x.make_model,'color',x.color,'model_year',x.model_year,'vehicle_class',x.vehicle_class,
        'status',x.status,'site',x.site,'site_name',(select name from imp_sites where code=x.site),'same_site',x.site=i.site,
        'bay',coalesce(x.legacy->>'bay',''),'entry_at',x.entry_at,'exit_at',x.exit_at,'missing',public.imp_inv_missing(row_to_v.v),
        'counted',(select jsonb_build_object('at',t.counted_at,'by',public.imp_inv_staff_name(t.counted_by))
                   from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=x.id))
        order by x.lvl desc, x.status = 7, x.site <> i.site, x.id desc),'[]')
    from (select * from x order by lvl desc, status = 7, site <> i.site, id desc limit 10) x
    join lateral (select v from imp_vehicles v where v.id=x.id) row_to_v on true);
end $$;

-- ---------- اقتراحات النوع واللون والتصنيف ----------
create or replace function public.imp_inv_options(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  return (select coalesce(jsonb_object_agg(k,x),'{}') from (
    select k, jsonb_agg(x order by c desc) x from (
      select k, btrim(x) x, count(*) c, row_number() over (partition by k order by count(*) desc) n
      from imp_vehicles v cross join lateral (values ('make_model',v.make_model),('color',v.color),('vehicle_class',v.vehicle_class)) f(k,x)
      where v.status <> 7 and btrim(x) <> '' group by 1,2) g
    where n <= 200 group by k) o);
end $$;

-- ---------- تسجيل المركبة في الجرد ----------
-- p_data: client_ref, vehicle_id (فارغ = غير مسجلة), bay, note, read_plate, typed, vin_unread, no_plate,
--         fields {plate, vin, vin_nonstandard, make_model, color, model_year, vehicle_class}
create or replace function public.imp_inv_count(p_token text, p_inv bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; v public.imp_vehicles; t public.imp_inv_items;
        ref uuid := (p_data->>'client_ref')::uuid; f jsonb := coalesce(p_data->'fields','{}'); done jsonb := '{}'; res text;
        pl text := public.imp_norm_plate(f->>'plate'); vn text := public.imp_norm_vin(f->>'vin');
        mk text := btrim(coalesce(f->>'make_model','')); co text := btrim(coalesce(f->>'color','')); cl text := btrim(coalesce(f->>'vehicle_class',''));
        yr int := nullif(regexp_replace(translate(coalesce(f->>'model_year',''),'٠١٢٣٤٥٦٧٨٩','0123456789'),'\D','','g'),'')::int;
        bay text := translate(btrim(coalesce(p_data->>'bay','')),'٠١٢٣٤٥٦٧٨٩','0123456789'); old_bay text;
        unread boolean := coalesce((p_data->>'vin_unread')::boolean,false); nopl boolean := coalesce((p_data->>'no_plate')::boolean,false);
        odd boolean := coalesce((f->>'vin_nonstandard')::boolean,false); dup record; miss text[]; from_s text;
begin
  s := public.imp_me(p_token);
  if ref is null then raise exception 'طلب غير مكتمل'; end if;
  -- إعادة إرسال الطلب نفسه
  select * into t from imp_inv_items where client_ref = ref;
  if found then return jsonb_build_object('item',t.id,'vehicle_id',t.vehicle_id,'result',t.result,'duplicate',true); end if;
  i := public.imp_inv_for(s, p_inv);
  if yr is not null and yr not between 1950 and 2100 then raise exception 'سنة الصنع غير صحيحة'; end if;
  if vn <> '' and not public.imp_vin_ok(vn) and not odd then
    raise exception 'رقم الهيكل يجب أن يكون 17 خانة بلا الحروف I و O و Q'; end if;

  if nullif(p_data->>'vehicle_id','') is not null then
    select * into v from imp_vehicles where id = (p_data->>'vehicle_id')::bigint for update;
    if not found then raise exception 'الملف غير موجود'; end if;
    select * into t from imp_inv_items where inv_id=i.id and vehicle_id=v.id;
    if found then raise exception 'سبق جرد هذه المركبة: % ', public.imp_inv_staff_name(t.counted_by); end if;
    -- لا يُقبل من الحارس إلا ما هو فارغ في الملف
    if public.imp_norm_plate(v.plate) <> '' then pl := ''; end if;
    if v.vin <> '' then vn := ''; end if;
    if btrim(v.make_model) <> '' then mk := ''; end if;
    if btrim(v.color) <> '' then co := ''; end if;
    if btrim(v.vehicle_class) <> '' then cl := ''; end if;
    if v.model_year is not null then yr := null; end if;
    res := case when v.status = 7 then 'exited' when v.status = 3 then 'transit' when v.site <> i.site then 'other_site' else 'ok' end;
    if res = 'exited' then pl:=''; vn:=''; mk:=''; co:=''; cl:=''; yr:=null; end if;
  else
    res := 'new';
    if pl = '' and vn = '' then raise exception 'اكتب رقم اللوحة، أو رقم الهيكل إذا لم تكن للمركبة لوحة'; end if;
  end if;

  if pl <> '' or vn <> '' then
    select x.id, st.name into dup from imp_vehicles x join imp_sites st on st.code=x.site
      where x.status <> 7 and x.id is distinct from v.id
        and ((pl <> '' and x.plate_key = pl) or (vn <> '' and x.vin = vn)) limit 1;
    if found then raise exception 'المركبة مسجلة في ملف آخر (% — %). ابحث عنها برقمها واخترها', dup.id, dup.name; end if;
  end if;

  if res = 'new' then
    if mk = '' or co = '' then raise exception 'اكتب نوع المركبة ولونها'; end if;
    if vn = '' and not unread then raise exception 'اكتب رقم الهيكل أو علّم أنه غير مقروء'; end if;
    insert into imp_vehicles(client_ref,plate,plate_key,vin,vin_nonstandard,make_model,color,model_year,vehicle_class,site,status,notes,legacy,created_by)
    values (ref, btrim(coalesce(f->>'plate','')), case when pl<>'' then pl else 'VIN:'||vn end, vn, vn<>'' and not public.imp_vin_ok(vn),
            mk, co, yr, cl, i.site, 1, 'سُجّلت من الجرد', case when bay<>'' then jsonb_build_object('bay',bay) end, s.username)
    returning * into v;
    from_s := '';
    insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,'inv_new',jsonb_strip_nulls(f)||jsonb_build_object('inv',i.id));
  else
    from_s := v.site;
    old_bay := coalesce(v.legacy->>'bay','');
    done := jsonb_strip_nulls(jsonb_build_object('plate',case when pl<>'' then btrim(f->>'plate') end,'vin',nullif(vn,''),'make_model',nullif(mk,''),
              'color',nullif(co,''),'vehicle_class',nullif(cl,''),'model_year',yr));
    -- المربع يُحدَّث مباشرة إن كانت في حوشها، وإلا يبقى في سطر الجرد حتى يقرر المدير النقل
    if bay <> '' and bay <> old_bay and res = 'ok' then done := done || jsonb_build_object('bay',bay); end if;
    if done <> '{}' then
      update imp_vehicles set
        plate=case when pl<>'' then btrim(f->>'plate') else plate end,
        vin=case when vn<>'' then vn else vin end,
        vin_nonstandard=case when vn<>'' then not public.imp_vin_ok(vn) else vin_nonstandard end,
        plate_key=case when pl<>'' then pl when vn<>'' and public.imp_norm_plate(plate)='' then 'VIN:'||vn else plate_key end,
        make_model=case when mk<>'' then mk else make_model end, color=case when co<>'' then co else color end,
        vehicle_class=case when cl<>'' then cl else vehicle_class end, model_year=coalesce(yr,model_year),
        legacy=case when done ? 'bay' then coalesce(legacy,'{}'::jsonb)||jsonb_build_object('bay',bay) else legacy end,
        updated_by=s.username, updated_at=now()
      where id=v.id returning * into v;
    end if;
    if res <> 'exited' then
      miss := public.imp_inv_missing(v);
      if 'make_model' = any(miss) or 'color' = any(miss) then raise exception 'اكتب نوع المركبة ولونها'; end if;
      if 'vin' = any(miss) and not unread then raise exception 'اكتب رقم الهيكل أو علّم أنه غير مقروء'; end if;
      if 'plate' = any(miss) and not nopl then raise exception 'اكتب رقم اللوحة أو علّم أن المركبة بلا لوحة'; end if;
    end if;
    insert into imp_audit(vehicle_id,username,action,changes)
    values (v.id,s.username,'inv_count',
      (select coalesce(jsonb_object_agg(case k when 'bay' then 'المربع' else k end, jsonb_build_array(case k when 'bay' then nullif(old_bay,'') end, x)),'{}')
       from jsonb_each_text(done) e(k,x)));
  end if;

  insert into imp_inv_items(inv_id,vehicle_id,client_ref,result,from_site,bay,read_plate,typed,vin_unread,no_plate,filled,note,counted_by)
  values (i.id,v.id,ref,res,from_s,bay,left(coalesce(p_data->>'read_plate',''),20),coalesce((p_data->>'typed')::boolean,false),
          unread and v.vin='', nopl and public.imp_norm_plate(v.plate)='', done, left(btrim(coalesce(p_data->>'note','')),500), s.username)
  returning * into t;
  return jsonb_build_object('item',t.id,'vehicle_id',v.id,'result',res);
end $$;

-- ---------- آخر ما جرده المستخدم، والتراجع عن سطر ----------
create or replace function public.imp_inv_recent(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  return (select coalesce(jsonb_agg(to_jsonb(r) order by r.id desc),'[]') from (
    select t.id, t.vehicle_id, t.result, t.bay, t.counted_at, v.plate, v.vin, v.make_model, v.color
    from imp_inv_items t join imp_vehicles v on v.id=t.vehicle_id
    where t.inv_id=i.id and t.counted_by=s.username order by t.id desc limit 15) r);
end $$;

create or replace function public.imp_inv_undo(p_token text, p_item bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; t public.imp_inv_items;
begin
  s := public.imp_me(p_token);
  select * into t from imp_inv_items where id=p_item for update;
  if not found then return jsonb_build_object('ok',true); end if;
  perform public.imp_inv_for(s, t.inv_id);
  if s.role <> 'manager' and t.counted_by <> s.username then raise exception 'NOT_ALLOWED'; end if;
  if t.result = 'new' then raise exception 'أُنشئ لهذه المركبة ملف جديد. احذف الملف من صفحته إن سُجّل بالخطأ'; end if;
  delete from imp_inv_items where id=t.id;
  insert into imp_audit(vehicle_id,username,action,changes) values (t.vehicle_id,s.username,'inv_undo',jsonb_build_object('inv',t.inv_id));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- الانتهاء من الحوش، والمركبات التي لم تُجرد ----------
-- المركبات المسجلة في الحوش وقت فتح الجرد، وما زالت مسجلة فيه الآن، ولم يجردها أحد
create or replace function public.imp_inv_uncounted(i public.imp_inv) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
      'make_model',v.make_model,'color',v.color,'status',v.status,'entry_at',v.entry_at,'bay',coalesce(v.legacy->>'bay',''),
      'found_in',f.name,'found_site',f.site,
      'check',case when c.answer is not null then jsonb_build_object('answer',c.answer,'to_site',c.to_site,
          'to_name',(select name from imp_sites where code=c.to_site),'note',c.note,'by',public.imp_inv_staff_name(c.checked_by),'at',c.checked_at) end)
      order by v.legacy->>'bay' nulls last, v.plate, v.id),'[]')
  from imp_inv_expected e join imp_vehicles v on v.id=e.vehicle_id
  left join imp_inv_checks c on c.inv_id=e.inv_id and c.vehicle_id=v.id
  -- وُجدت في جرد حوش آخر
  left join lateral (select st.name, o.site from imp_inv_items t join imp_inv o on o.id=t.inv_id join imp_sites st on st.code=o.site
      where t.vehicle_id=v.id and o.site<>i.site and t.counted_at > i.opened_at - interval '90 days' order by t.id desc limit 1) f on true
  where e.inv_id=i.id and v.site=i.site and public.imp_counted(v.status)
    and not exists (select 1 from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=v.id)
$$;

create or replace function public.imp_inv_finish(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if not exists (select 1 from imp_inv_items where inv_id=i.id) then raise exception 'لم تُجرد أي مركبة في هذا الحوش بعد'; end if;
  update imp_inv set finished_at=now(), finished_by=s.username where id=i.id and finished_at is null;
  if found then
    insert into imp_audit(username,action,changes) values (s.username,'inv_finish',jsonb_build_object('inv',i.id,'site',i.site));
  end if;
  return jsonb_build_object('left',jsonb_array_length(public.imp_inv_uncounted(i)));
end $$;

-- القائمة تظهر بعد الضغط على «تم الانتهاء» فقط، حتى يبقى الجرد من الواقع لا من القائمة
create or replace function public.imp_inv_left(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if i.finished_at is null then raise exception 'اضغط «تم الانتهاء من جرد حوش» أولاً'; end if;
  return jsonb_build_object('id',i.id,'site',i.site,'site_name',(select name from imp_sites where code=i.site),
    'finished_at',i.finished_at,'finished_by',public.imp_inv_staff_name(i.finished_by),'rows',public.imp_inv_uncounted(i));
end $$;

-- إفادة عن مركبة لم تُجرد. لا تغيّر ملف المركبة: النقل أو الخروج يعتمده المدير أو المحاسب
create or replace function public.imp_inv_check(p_token text, p_inv bigint, p_vehicle bigint, p_answer text, p_to text default '', p_note text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; dest text := nullif(btrim(coalesce(p_to,'')),'');
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if not exists (select 1 from imp_inv_expected where inv_id=i.id and vehicle_id=p_vehicle) then raise exception 'المركبة ليست في قائمة هذا الجرد'; end if;
  if exists (select 1 from imp_inv_items where inv_id=i.id and vehicle_id=p_vehicle) then raise exception 'جُردت هذه المركبة. حدّث القائمة'; end if;
  if coalesce(p_answer,'') = '' then
    delete from imp_inv_checks where inv_id=i.id and vehicle_id=p_vehicle;
  else
    if p_answer not in ('moved','exited','unknown') then raise exception 'اختر نُقلت أو خرجت أو غير معروفة'; end if;
    if p_answer = 'moved' and (dest is null or dest = i.site or not exists (select 1 from imp_sites where code=dest and active)) then
      raise exception 'اختر الحوش الذي نُقلت إليه'; end if;
    insert into imp_inv_checks(inv_id,vehicle_id,answer,to_site,note,checked_by)
    values (i.id,p_vehicle,p_answer,case when p_answer='moved' then dest end,left(btrim(coalesce(p_note,'')),500),s.username)
    on conflict (inv_id,vehicle_id) do update set answer=excluded.answer,to_site=excluded.to_site,note=excluded.note,checked_by=excluded.checked_by,checked_at=now();
  end if;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (p_vehicle,s.username,'inv_check',jsonb_build_object('inv',i.id,'answer',p_answer,'to',case when p_answer='moved' then dest end,'note',btrim(coalesce(p_note,''))));
  return jsonb_build_object('ok',true);
end $$;

-- ---------- نتيجة الجرد (المدير والمحاسب) ----------
create or replace function public.imp_inv_report(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  select * into i from imp_inv where id=p_inv;
  if not found then raise exception 'الجرد غير موجود'; end if;
  return jsonb_build_object('id',i.id,'site',i.site,'site_name',(select name from imp_sites where code=i.site),
    'opened_at',i.opened_at,'closed_at',i.closed_at,'staff',to_jsonb(i.staff),
    'expected',(select count(*) from imp_inv_expected where inv_id=i.id),
    'counts',(select coalesce(jsonb_object_agg(result,n),'{}') from (select result,count(*) n from imp_inv_items where inv_id=i.id group by 1) c),
    'by_staff',(select coalesce(jsonb_agg(jsonb_build_object('name',public.imp_inv_staff_name(counted_by),'n',n,'typed',ty,'filled',fi) order by n desc),'[]')
        from (select counted_by,count(*) n,count(*) filter (where typed) ty,count(*) filter (where filled - 'bay' <> '{}') fi from imp_inv_items where inv_id=i.id group by 1) c),
    'finished_at',i.finished_at,'finished_by',public.imp_inv_staff_name(i.finished_by),
    -- خرجت أو نُقلت بعد فتح الجرد فلا تُعد ناقصة
    'left',(select count(*) from imp_inv_expected e join imp_vehicles v on v.id=e.vehicle_id
        where e.inv_id=i.id and not (v.site=i.site and public.imp_counted(v.status))
          and not exists (select 1 from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=v.id)),
    'missing',public.imp_inv_uncounted(i),
    'items',(select coalesce(jsonb_agg(jsonb_build_object('item',t.id,'id',v.id,'result',t.result,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
          'make_model',v.make_model,'color',v.color,'status',v.status,'exit_at',v.exit_at,'bay',t.bay,'old_bay',coalesce(v.legacy->>'bay',''),
          'from_name',(select name from imp_sites where code=t.from_site),'here_now',v.site=i.site,
          'note',t.note,'vin_unread',t.vin_unread,'no_plate',t.no_plate,'filled',t.filled,'typed',t.typed,
          'by',public.imp_inv_staff_name(t.counted_by),'at',t.counted_at) order by t.id desc),'[]')
        from imp_inv_items t join imp_vehicles v on v.id=t.vehicle_id where t.inv_id=i.id));
end $$;

revoke all on function public.imp_inv_for(public.imp_staff,bigint)  from public, anon, authenticated;
revoke all on function public.imp_inv_uncounted(public.imp_inv)     from public, anon, authenticated;
revoke all on function public.imp_inv_staff_name(text)              from public, anon, authenticated;
revoke all on function public.imp_inv_staff_clean(text[])           from public, anon, authenticated;
notify pgrst, 'reload schema';
