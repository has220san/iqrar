-- =====================================================================
-- مدخل البيانات: قوائم منسدلة مع إمكانية الإضافة
--   النوع، اللون، التصنيف، الفرع، القسم، المركز (وسبب الحجز للاقتراحات)
-- يُنفَّذ في Supabase → SQL Editor بعد 045. آمن لإعادة التنفيذ.
--
-- - imp_entry_values (جديد): قيم كل قائمة. تُعبّأ أول مرة من القيم المستعملة
--   في الملفات (ما تكرر مرتين على الأقل، وللنوع ثلاث مرات، حتى لا تدخل الأخطاء الإملائية).
-- - imp_vehicle_save (نفس 045) + كل قيمة تُحفظ تُضاف للقائمة، فالقيمة الجديدة
--   التي يضيفها مدخل البيانات تظهر للجميع بعد الحفظ.
-- - imp_entry_options: القوائم مرتبة بالأكثر استعمالاً.
-- =====================================================================

create table if not exists public.imp_entry_values(
  kind     text not null check (kind in ('make_model','color','vehicle_class','branch','department','center','impound_reason')),
  value    text not null check (btrim(value) <> ''),
  added_by text,
  added_at timestamptz not null default now(),
  primary key (kind, value)
);
alter table public.imp_entry_values enable row level security;
revoke all on public.imp_entry_values from anon, authenticated;

-- ---------- التعبئة الأولى من الملفات ----------
insert into public.imp_entry_values(kind, value, added_by)
select k, x, 'seed' from (
  select 'make_model' k, btrim(make_model) x, count(*) c from imp_vehicles group by 2 having count(*) >= 3
  union all select 'color', btrim(color), count(*) from imp_vehicles group by 2 having count(*) >= 2
  union all select 'vehicle_class', btrim(vehicle_class), count(*) from imp_vehicles group by 2 having count(*) >= 2
  union all select 'branch', btrim(branch), count(*) from imp_vehicles group by 2 having count(*) >= 2
  union all select 'department', btrim(department), count(*) from imp_vehicles group by 2 having count(*) >= 2
  union all select 'center', btrim(center), count(*) from imp_vehicles group by 2 having count(*) >= 2
  union all select 'impound_reason', btrim(impound_reason), count(*) from imp_vehicles group by 2 having count(*) >= 2
) t where x <> ''
on conflict do nothing;

-- ---------- كل قيمة تُحفظ في الملف تُضاف لقائمتها ----------
create or replace function public.imp_entry_remember(n public.imp_vehicles) returns void
language sql security definer set search_path = public as $$
  insert into imp_entry_values(kind, value, added_by)
  select k, btrim(x), n.updated_by from (values
    ('make_model', n.make_model), ('color', n.color), ('vehicle_class', n.vehicle_class), ('branch', n.branch),
    ('department', n.department), ('center', n.center), ('impound_reason', n.impound_reason)) t(k, x)
  where btrim(coalesce(x,'')) <> ''
  on conflict do nothing
$$;
revoke all on function public.imp_entry_remember(public.imp_vehicles) from public, anon, authenticated;

-- ---------- القوائم: الأكثر استعمالاً أولاً ----------
create or replace function public.imp_entry_options(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; res jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry','accountant');
  with u as (
    select 'make_model' k, make_model x, count(*) c from imp_vehicles group by 2
    union all select 'color', color, count(*) from imp_vehicles group by 2
    union all select 'vehicle_class', vehicle_class, count(*) from imp_vehicles group by 2
    union all select 'branch', branch, count(*) from imp_vehicles group by 2
    union all select 'department', department, count(*) from imp_vehicles group by 2
    union all select 'center', center, count(*) from imp_vehicles group by 2
    union all select 'impound_reason', impound_reason, count(*) from imp_vehicles group by 2)
  select jsonb_object_agg(k, vals) into res from (
    select e.kind k, jsonb_agg(e.value order by coalesce(u.c,0) desc, e.value) vals
    from imp_entry_values e left join u on u.k = e.kind and u.x = e.value
    group by e.kind) t;
  return coalesce(res, '{}'::jsonb);
end $$;
revoke all on function public.imp_entry_options(text) from public;
grant execute on function public.imp_entry_options(text) to anon, authenticated;

-- ---------- حفظ البيانات (نفس 045) + إضافة القيم للقوائم ----------
create or replace function public.imp_vehicle_save(p_token text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; n public.imp_vehicles; vn text; pl text; ino text; diff jsonb; pc int;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry','accountant');
  select * into v from imp_vehicles where id=p_id for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'الملف مؤرشف'; end if;
  if public.imp_wait_guard(v) then raise exception 'سجّلها السائق وهي بانتظار مطابقة الحارس. راجعها بعد المطابقة'; end if;
  vn := public.imp_norm_vin(p_data->>'vin');
  pl := public.imp_norm_plate(p_data->>'plate');
  ino := btrim(coalesce(p_data->>'impound_no',''));
  if pl='' and vn='' then raise exception 'رقم اللوحة أو رقم الهيكل مطلوب'; end if;
  if vn<>'' and not public.imp_vin_ok(vn) and coalesce((p_data->>'vin_nonstandard')::boolean,false) is not true then
    raise exception 'رقم الهيكل يجب أن يكون 17 خانة بلا الحروف I و O و Q';
  end if;
  if ino<>'' and exists (select 1 from imp_vehicles where impound_no=ino and id<>v.id) then
    raise exception 'رقم الإيواء % مسجل لملف آخر', ino;
  end if;
  pc := nullif(regexp_replace(coalesce(p_data->>'plates_count',''),'\D','','g'),'')::int;
  if pc > 9 then raise exception 'عدد اللوحات غير صحيح'; end if;
  update imp_vehicles set
    impound_no=ino, plate=btrim(coalesce(p_data->>'plate','')),
    plate_key=case when pl<>'' then pl when vn<>'' then 'VIN:'||vn else plate_key end,
    vin=vn, vin_nonstandard=coalesce((p_data->>'vin_nonstandard')::boolean,false),
    make_model=coalesce(p_data->>'make_model',''), color=coalesce(p_data->>'color',''),
    model_year=nullif(regexp_replace(coalesce(p_data->>'model_year',''),'\D','','g'),'')::int,
    vehicle_class=coalesce(p_data->>'vehicle_class',''), officer_name=coalesce(p_data->>'officer_name',''),
    source_place=coalesce(p_data->>'source_place',source_place), notes=coalesce(p_data->>'notes',notes),
    plates_count  =case when p_data ? 'plates_count' then pc else plates_count end,
    impound_reason=coalesce(btrim(p_data->>'impound_reason'), impound_reason),
    branch        =coalesce(btrim(p_data->>'branch'), branch),
    department    =coalesce(btrim(p_data->>'department'), department),
    center        =coalesce(btrim(p_data->>'center'), center),
    has_key       =case when p_data ? 'has_key' then public.imp_yes_no(p_data->>'has_key') else has_key end,
    has_recorder  =case when p_data ? 'has_recorder' then public.imp_yes_no(p_data->>'has_recorder') else has_recorder end,
    driver_id=coalesce(nullif(p_data->>'driver_id','')::bigint, driver_id),
    driver2_id=case when p_data ? 'driver2_id' or p_data ? 'driver2_name'
                    then public.imp_driver2_from(p_data, coalesce(nullif(p_data->>'driver_id','')::bigint, driver_id)) else driver2_id end,
    status=case when status=1 then 2 else status end,
    reviewed_by=case when status=1 then s.username else reviewed_by end,
    reviewed_at=case when status=1 then now() else reviewed_at end,
    updated_by=s.username, updated_at=now()
  where id=v.id returning * into n;
  select jsonb_object_agg(a.key, jsonb_build_array(b.value, a.value)) into diff
  from jsonb_each(to_jsonb(n)) a join jsonb_each(to_jsonb(v)) b using (key)
  where a.value is distinct from b.value and a.key not in ('updated_at','updated_by','reviewed_at','reviewed_by');
  insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,case when v.status=1 then 'review' else 'edit' end,diff);
  perform public.imp_entry_remember(n);
  return jsonb_build_object('id',v.id,'status',n.status);
end $$;

-- تحقق سريع: عدد القيم في كل قائمة
select kind, count(*) from public.imp_entry_values group by kind order by kind;
