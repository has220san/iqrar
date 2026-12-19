-- =====================================================================
-- مدخل البيانات: حقول جديدة مثل أعمدة الإكسل
--   عدد اللوحات، سبب الحجز، الفرع، القسم، المركز، مفتاح، مسجل
-- (رقم الإيواء موجود من قبل.)
-- يُنفَّذ في Supabase → SQL Editor بعد 044. آمن لإعادة التنفيذ.
--
-- - أعمدة جديدة في imp_vehicles، وتُعبّأ من بيانات الإكسل المستوردة (legacy)
--   للملفات التي فيها هذه القيم، فلا يعيد مدخل البيانات كتابتها.
--   التعبئة لا تغيّر قيمة كتبها مدخل البيانات.
-- - imp_vehicle_save (نفس 044) + حفظ الحقول الجديدة وتسجيلها في سجل التعديلات.
-- - imp_entry_options (جديدة): أكثر القيم استخداماً لسبب الحجز والفرع والقسم
--   والمركز، تظهر اقتراحات أثناء الكتابة حتى تتوحد الكتابة.
-- ملف المركبة يُرجع الأعمدة الجديدة تلقائياً (to_jsonb للصف).
-- =====================================================================

alter table public.imp_vehicles add column if not exists plates_count   smallint;
alter table public.imp_vehicles add column if not exists impound_reason text not null default '';
alter table public.imp_vehicles add column if not exists branch         text not null default '';
alter table public.imp_vehicles add column if not exists department     text not null default '';
alter table public.imp_vehicles add column if not exists center         text not null default '';
alter table public.imp_vehicles add column if not exists has_key        boolean;   -- null = لم يُحدد
alter table public.imp_vehicles add column if not exists has_recorder   boolean;   -- مسجل. null = لم يُحدد

do $$ begin
  alter table public.imp_vehicles add constraint imp_vehicles_plates_count_chk check (plates_count between 0 and 9);
exception when duplicate_object then null; end $$;

-- «يوجد / لا يوجد» و true / false من الإكسل → نعم / لا
create or replace function public.imp_yes_no(t text) returns boolean
language sql immutable as $$
  select case when btrim(coalesce(t,'')) in ('true','يوجد','نعم','موجود','1') then true
              when btrim(coalesce(t,'')) in ('false','لا يوجد','لا','غير موجود','0') then false end
$$;

-- ---------- تعبئة من الإكسل ----------
-- الاستيراد الأول يستعمل مفاتيح إنجليزية (plates_count, site_raw…)، وتحديثات الشيت مفاتيح عربية.
update public.imp_vehicles v set
  plates_count   = coalesce(v.plates_count, x.pc),
  impound_reason = case when v.impound_reason = '' then x.reason else v.impound_reason end,
  branch         = case when v.branch = ''         then x.branch else v.branch end,
  department     = case when v.department = ''     then x.dept   else v.department end,
  center         = case when v.center = ''         then x.center else v.center end,
  has_key        = coalesce(v.has_key, x.hk),
  has_recorder   = coalesce(v.has_recorder, x.hr)
from (
  select id,
    least(nullif(regexp_replace(coalesce(nullif(legacy->>'plates_count',''), legacy->>'اللوحات',''),'\D','','g'),'')::int, 9) as pc,
    btrim(coalesce(nullif(legacy->>'impound_reason',''), legacy->>'سبب الحجز','')) as reason,
    btrim(coalesce(nullif(legacy->>'الفرع',''), legacy->>'site_raw','')) as branch,
    btrim(coalesce(nullif(legacy->>'department',''), legacy->>'القسم','')) as dept,
    btrim(coalesce(nullif(legacy->>'المركز',''), legacy->>'authority','')) as center,
    public.imp_yes_no(coalesce(nullif(legacy->>'has_key',''), legacy->>'مفتاح')) as hk,
    public.imp_yes_no(coalesce(nullif(legacy->>'is_registered',''), legacy->>'مسجل')) as hr
  from public.imp_vehicles where legacy is not null
) x
where x.id = v.id
  and ((v.plates_count is null and x.pc is not null) or (v.impound_reason = '' and x.reason <> '')
    or (v.branch = '' and x.branch <> '') or (v.department = '' and x.dept <> '') or (v.center = '' and x.center <> '')
    or (v.has_key is null and x.hk is not null) or (v.has_recorder is null and x.hr is not null));

-- ---------- حفظ البيانات (نفس 044) + الحقول الجديدة ----------
-- الحقل الذي لا يُرسل يبقى كما هو.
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
  return jsonb_build_object('id',v.id,'status',n.status);
end $$;

-- ---------- اقتراحات الكتابة: أكثر القيم استخداماً ----------
create or replace function public.imp_entry_options(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'data_entry','accountant');
  return jsonb_build_object(
    'impound_reason', (select coalesce(jsonb_agg(x order by c desc, x), '[]') from (select impound_reason x, count(*) c from imp_vehicles where impound_reason<>'' group by 1 order by 2 desc limit 60) t),
    'branch',         (select coalesce(jsonb_agg(x order by c desc, x), '[]') from (select branch x, count(*) c from imp_vehicles where branch<>'' group by 1 order by 2 desc limit 30) t),
    'department',     (select coalesce(jsonb_agg(x order by c desc, x), '[]') from (select department x, count(*) c from imp_vehicles where department<>'' group by 1 order by 2 desc limit 60) t),
    'center',         (select coalesce(jsonb_agg(x order by c desc, x), '[]') from (select center x, count(*) c from imp_vehicles where center<>'' group by 1 order by 2 desc limit 40) t));
end $$;
revoke all on function public.imp_entry_options(text) from public;
grant execute on function public.imp_entry_options(text) to anon, authenticated;

-- تحقق سريع
select count(*) filter (where plates_count is not null) as plates_count, count(*) filter (where impound_reason<>'') as reason,
       count(*) filter (where branch<>'') as branch, count(*) filter (where department<>'') as department,
       count(*) filter (where center<>'') as center, count(*) filter (where has_key is not null) as has_key,
       count(*) filter (where has_recorder is not null) as has_recorder, count(*) as total
from public.imp_vehicles;
