-- =====================================================================
-- الجرد: مركبة بلا لوحة، ومركبة مجهولة (بلا لوحة ورقم هيكلها غير مقروء)
-- يُنفَّذ في Supabase → SQL Editor بعد 075. آمن لإعادة التنفيذ. لا يغيّر أي بيانات عند تنفيذه.
-- إذا أعدت تنفيذ 074 لاحقاً فأعد تنفيذ هذا الملف بعده (يعيد تعريف imp_inv_count و imp_inv_report و imp_inv_recent).
--
-- - ترتيب التعريف: رقم اللوحة، ثم رقم الهيكل، ثم رقم الإيواء، ثم رقم الملصق (التسلسل الجديد).
--   فالملصق لا يُطلب إلا للمركبة التي ليس لها أي رقم من الثلاثة.
-- - ملصقات مطبوعة مسبقاً بتسلسل مستقل: S-0001 وS-0002 … على كل ملصق رمز QR فيه الرقم نفسه.
--   الرقم يُحفظ في imp_vehicles.tag_no، ولا يتكرر حتى بعد خروج المركبة.
-- - البحث بالنوع واللون والمربع بين مركبات الحوش التي لم تُجرد، أو برقم الإيواء، أو برقم الملصق.
-- - المجهولة تُسجَّل بملف «بانتظار المراجعة» وصورة محفوظة إلزامية، ومعها رقم الإيواء أو رقم الملصق.
-- - رقم الملصق (S-0001) يُبحث به في كل شاشات البحث.
-- =====================================================================

alter table public.imp_vehicles add column if not exists tag_no int;
create unique index if not exists imp_vehicles_tag_no on public.imp_vehicles(tag_no) where tag_no is not null;

-- S-0001 أو s1 أو ١ ← 1
create or replace function public.imp_tag_num(p text) returns int
language sql immutable as $$
  select nullif(substring(translate(upper(btrim(coalesce(p,''))),'٠١٢٣٤٥٦٧٨٩','0123456789') from '^S?-?0*([0-9]{1,6})$'),'')::int
$$;
create or replace function public.imp_tag_label(n int) returns text
language sql immutable as $$ select 'S-'||lpad(n::text, greatest(4,length(n::text)), '0') $$;

-- توحيد الكتابة للبحث: الهمزات والتاء المربوطة والأرقام العربية
create or replace function public.imp_inv_norm(p text) returns text
language sql immutable as $$
  select btrim(regexp_replace(translate(lower(coalesce(p,'')),'أإآةى٠١٢٣٤٥٦٧٨٩','اااهي0123456789'),'\s+',' ','g'))
$$;

-- رقم الإيواء كما يُكتب: أرقام عربية أو إنجليزية بلا مسافات
create or replace function public.imp_inv_impno(p text) returns text
language sql immutable as $$ select upper(regexp_replace(translate(coalesce(p,''),'٠١٢٣٤٥٦٧٨٩','0123456789'),'\s','','g')) $$;

-- يعيد نفس شكل imp_inv_find. p_tag: رقم الملصق. p_impound: رقم الإيواء (في كل المواقع)
create or replace function public.imp_inv_find_desc(p_token text, p_inv bigint, p_make text, p_color text, p_bay text, p_tag text default '', p_impound text default '') returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; mk text := public.imp_inv_norm(p_make); co text := public.imp_inv_norm(p_color);
        ba text := public.imp_inv_norm(p_bay); tg int := public.imp_tag_num(p_tag); im text := public.imp_inv_impno(p_impound);
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if btrim(coalesce(p_tag,'')) <> '' and tg is null then raise exception 'رقم الملصق غير صحيح. مثال: S-0001'; end if;
  if im = '' and tg is null and mk = '' and (co = '' or ba = '') then raise exception 'اكتب النوع، أو اللون مع المربع'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'level',2,'plate',x.plate,'vin',x.vin,'tag_no',x.tag_no,'impound_no',x.impound_no,
        'make_model',x.make_model,'color',x.color,'model_year',x.model_year,'vehicle_class',x.vehicle_class,
        'status',x.status,'site',x.site,'site_name',(select name from imp_sites where code=x.site),'same_site',x.site=i.site,
        'bay',coalesce(x.legacy->>'bay',''),'entry_at',x.entry_at,'exit_at',x.exit_at,'missing',public.imp_inv_missing(x),
        'counted',(select jsonb_build_object('at',t.counted_at,'by',public.imp_inv_staff_name(t.counted_by))
                   from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=x.id))
        order by im <> '' and x.site <> i.site, public.imp_norm_plate(x.plate) <> '', public.imp_inv_norm(x.legacy->>'bay') <> ba or ba = '', x.id desc),'[]')
    from (select v.* from imp_vehicles v
          where case when im <> '' then v.impound_no = im when tg is not null then v.tag_no = tg
            else v.site = i.site and public.imp_counted(v.status)
              and not exists (select 1 from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=v.id)
              -- المربع المسجل قد يكون قديماً: يرتّب النتائج، ولا يستبعد إلا إذا لم يُكتب النوع
              -- كل كلمة مكتوبة في النوع يجب أن توجد في نوع المركبة
              and not exists (select 1 from regexp_split_to_table(mk,' ') w where w <> '' and position(w in public.imp_inv_norm(v.make_model)) = 0)
              and (co = '' or btrim(v.color) = '' or position(co in public.imp_inv_norm(v.color)) > 0)
              and (mk <> '' or public.imp_inv_norm(v.legacy->>'bay') = ba) end
          -- التي بلا لوحة مسجلة أولاً، ثم المسجل لها المربع نفسه
          order by im <> '' and v.site <> i.site, public.imp_norm_plate(v.plate) <> '', public.imp_inv_norm(v.legacy->>'bay') <> ba or ba = '', v.id desc limit 30) x);
end $$;

-- ---------- تسجيل المركبة في الجرد (نفس 074) + المجهولة ----------
-- p_data.photo: مسار صورة المجهولة بعد رفعها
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
        unk boolean := false; photo text := btrim(coalesce(p_data->>'photo',''));
        tg int := public.imp_tag_num(p_data->>'tag'); im text := public.imp_inv_impno(p_data->>'impound');
begin
  s := public.imp_me(p_token);
  if ref is null then raise exception 'طلب غير مكتمل'; end if;
  -- إعادة إرسال الطلب نفسه
  select * into t from imp_inv_items where client_ref = ref;
  if found then return jsonb_build_object('item',t.id,'vehicle_id',t.vehicle_id,'result',t.result,'duplicate',true,
    'unknown',t.result='new' and t.no_plate and t.vin_unread,
    'tag_no',(select tag_no from imp_vehicles where id=t.vehicle_id),'impound_no',(select impound_no from imp_vehicles where id=t.vehicle_id)); end if;
  i := public.imp_inv_for(s, p_inv);
  if yr is not null and yr not between 1950 and 2100 then raise exception 'سنة الصنع غير صحيحة'; end if;
  if vn <> '' and not public.imp_vin_ok(vn) and not odd then
    raise exception 'رقم الهيكل يجب أن يكون 17 خانة بلا الحروف I و O و Q'; end if;

  if btrim(coalesce(p_data->>'tag','')) <> '' then
    if coalesce(tg,0) = 0 then raise exception 'رقم الملصق غير صحيح. مثال: S-0001'; end if;
    select x.id, x.make_model name into dup from imp_vehicles x where x.tag_no = tg and x.id is distinct from nullif(p_data->>'vehicle_id','')::bigint;
    if found then raise exception 'الملصق % مستخدم لمركبة أخرى (% — ملف %)', public.imp_tag_label(tg), dup.name, dup.id; end if;
  end if;

  if length(im) > 20 then raise exception 'رقم الإيواء غير صحيح'; end if;

  if nullif(p_data->>'vehicle_id','') is not null then
    select * into v from imp_vehicles where id = (p_data->>'vehicle_id')::bigint for update;
    if not found then raise exception 'الملف غير موجود'; end if;
    select * into t from imp_inv_items where inv_id=i.id and vehicle_id=v.id;
    if found then raise exception 'سبق جرد هذه المركبة: % ', public.imp_inv_staff_name(t.counted_by); end if;
    -- لا يُقبل من الحارس إلا ما هو فارغ في الملف
    if v.tag_no is not null and tg is not null and v.tag_no <> tg then raise exception 'على هذه المركبة ملصق سابق: %', public.imp_tag_label(v.tag_no); end if;
    if public.imp_norm_plate(v.plate) <> '' then pl := ''; end if;
    if v.vin <> '' then vn := ''; end if;
    if v.impound_no <> '' then im := ''; end if;
    if btrim(v.make_model) <> '' then mk := ''; end if;
    if btrim(v.color) <> '' then co := ''; end if;
    if btrim(v.vehicle_class) <> '' then cl := ''; end if;
    if v.model_year is not null then yr := null; end if;
    res := case when v.status = 7 then 'exited' when v.status = 3 then 'transit' when v.site <> i.site then 'other_site' else 'ok' end;
    if res = 'exited' then pl:=''; vn:=''; mk:=''; co:=''; cl:=''; yr:=null; tg:=null; im:=''; end if;
  else
    res := 'new';
    if pl = '' and vn = '' then
      -- مجهولة: بلا لوحة ورقم هيكلها غير مقروء. تُقبل بصورة محفوظة ليراجعها المدير
      if not (unread and nopl) then raise exception 'اكتب رقم اللوحة، أو رقم الهيكل إذا لم تكن للمركبة لوحة'; end if;
      if photo !~ '^v/[A-Za-z0-9/_-]+\.jpg$' or exists (select 1 from imp_photos where path=photo) then raise exception 'صوّر المركبة المجهولة أولاً'; end if;
      if im = '' and tg is null then raise exception 'اكتب رقم الإيواء، وإن لم يوجد فألصق ملصقاً واكتب رقمه'; end if;
      unk := true;
    end if;
  end if;

  if pl <> '' or vn <> '' then
    select x.id, st.name into dup from imp_vehicles x join imp_sites st on st.code=x.site
      where x.status <> 7 and x.id is distinct from v.id
        and ((pl <> '' and x.plate_key = pl) or (vn <> '' and x.vin = vn)) limit 1;
    if found then raise exception 'المركبة مسجلة في ملف آخر (% — %). ابحث عنها برقمها واخترها', dup.id, dup.name; end if;
  end if;

  if im <> '' then
    select x.id, st.name into dup from imp_vehicles x join imp_sites st on st.code=x.site
      where x.impound_no = im and x.status <> 7 and x.id is distinct from v.id limit 1;
    if found then raise exception 'رقم الإيواء % مسجل في ملف آخر (% — %). ابحث به واختر المركبة', im, dup.id, dup.name; end if;
  end if;

  if res = 'new' then
    if mk = '' or co = '' then raise exception 'اكتب نوع المركبة ولونها'; end if;
    if vn = '' and not unread then raise exception 'اكتب رقم الهيكل أو علّم أنه غير مقروء'; end if;
    insert into imp_vehicles(client_ref,plate,plate_key,vin,vin_nonstandard,make_model,color,model_year,vehicle_class,site,status,notes,legacy,tag_no,impound_no,created_by)
    values (ref, btrim(coalesce(f->>'plate','')), case when pl<>'' then pl when vn<>'' then 'VIN:'||vn else 'UNKNOWN:'||ref end, vn, vn<>'' and not public.imp_vin_ok(vn),
            mk, co, yr, cl, i.site, 1, case when unk then 'مجهولة من الجرد: بلا لوحة ورقم الهيكل غير مقروء' else 'سُجّلت من الجرد' end, case when bay<>'' then jsonb_build_object('bay',bay) end, tg, im, s.username)
    returning * into v;
    from_s := '';
    if unk then insert into imp_photos(vehicle_id,kind,path,note,taken_by) values (v.id,'front',photo,'مجهولة، من الجرد',s.username); end if;
    insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,'inv_new',jsonb_strip_nulls(f||jsonb_build_object('tag_no',tg,'impound_no',nullif(im,'')))||jsonb_build_object('inv',i.id));
  else
    from_s := v.site;
    old_bay := coalesce(v.legacy->>'bay','');
    done := jsonb_strip_nulls(jsonb_build_object('plate',case when pl<>'' then btrim(f->>'plate') end,'vin',nullif(vn,''),'make_model',nullif(mk,''),
              'color',nullif(co,''),'vehicle_class',nullif(cl,''),'model_year',yr,
              'tag_no',case when v.tag_no is null then tg end,'impound_no',nullif(im,'')));
    -- المربع يُحدَّث مباشرة إن كانت في حوشها، وإلا يبقى في سطر الجرد حتى يقرر المدير النقل
    if bay <> '' and bay <> old_bay and res = 'ok' then done := done || jsonb_build_object('bay',bay); end if;
    if done <> '{}' then
      update imp_vehicles set
        plate=case when pl<>'' then btrim(f->>'plate') else plate end,
        vin=case when vn<>'' then vn else vin end,
        vin_nonstandard=case when vn<>'' then not public.imp_vin_ok(vn) else vin_nonstandard end,
        plate_key=case when pl<>'' then pl when vn<>'' and public.imp_norm_plate(plate)='' then 'VIN:'||vn else plate_key end,
        make_model=case when mk<>'' then mk else make_model end, color=case when co<>'' then co else color end,
        vehicle_class=case when cl<>'' then cl else vehicle_class end, model_year=coalesce(yr,model_year), tag_no=coalesce(tag_no,tg), impound_no=case when im<>'' then im else impound_no end,
        legacy=case when done ? 'bay' then coalesce(legacy,'{}'::jsonb)||jsonb_build_object('bay',bay) else legacy end,
        updated_by=s.username, updated_at=now()
      where id=v.id returning * into v;
    end if;
    if res <> 'exited' then
      miss := public.imp_inv_missing(v);
      if 'make_model' = any(miss) or 'color' = any(miss) then raise exception 'اكتب نوع المركبة ولونها'; end if;
      if 'vin' = any(miss) and not unread then raise exception 'اكتب رقم الهيكل أو علّم أنه غير مقروء'; end if;
      if 'plate' = any(miss) and not nopl then raise exception 'اكتب رقم اللوحة أو علّم أن المركبة بلا لوحة'; end if;
      if public.imp_norm_plate(v.plate) = '' and v.vin = '' and v.impound_no = '' and v.tag_no is null then
        raise exception 'اكتب رقم الإيواء، وإن لم يوجد فألصق ملصقاً واكتب رقمه'; end if;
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
  return jsonb_build_object('item',t.id,'vehicle_id',v.id,'result',res,'unknown',unk,'tag_no',v.tag_no,'impound_no',v.impound_no);
end $$;

-- ---------- النتيجة وآخر ما جُرد (نفس 074) + رقم الملصق ----------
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
        from (select counted_by,count(*) n,count(*) filter (where typed) ty,count(*) filter (where filled - 'bay' - 'tag_no' <> '{}') fi from imp_inv_items where inv_id=i.id group by 1) c),
    'finished_at',i.finished_at,'finished_by',public.imp_inv_staff_name(i.finished_by),
    -- خرجت أو نُقلت بعد فتح الجرد فلا تُعد ناقصة
    'left',(select count(*) from imp_inv_expected e join imp_vehicles v on v.id=e.vehicle_id
        where e.inv_id=i.id and not (v.site=i.site and public.imp_counted(v.status))
          and not exists (select 1 from imp_inv_items t where t.inv_id=i.id and t.vehicle_id=v.id)),
    'missing',public.imp_inv_uncounted(i),
    'items',(select coalesce(jsonb_agg(jsonb_build_object('item',t.id,'id',v.id,'result',t.result,'plate',v.plate,'vin',v.vin,'tag_no',v.tag_no,'impound_no',v.impound_no,
          'make_model',v.make_model,'color',v.color,'status',v.status,'exit_at',v.exit_at,'bay',t.bay,'old_bay',coalesce(v.legacy->>'bay',''),
          'from_name',(select name from imp_sites where code=t.from_site),'here_now',v.site=i.site,
          'note',t.note,'vin_unread',t.vin_unread,'no_plate',t.no_plate,'filled',t.filled,'typed',t.typed,
          'by',public.imp_inv_staff_name(t.counted_by),'at',t.counted_at) order by t.id desc),'[]')
        from imp_inv_items t join imp_vehicles v on v.id=t.vehicle_id where t.inv_id=i.id));
end $$;

create or replace function public.imp_inv_recent(p_token text, p_inv bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  return (select coalesce(jsonb_agg(to_jsonb(r) order by r.id desc),'[]') from (
    select t.id, t.vehicle_id, t.result, t.bay, t.counted_at, v.plate, v.vin, v.tag_no, v.impound_no, v.make_model, v.color
    from imp_inv_items t join imp_vehicles v on v.id=t.vehicle_id
    where t.inv_id=i.id and t.counted_by=s.username order by t.id desc limit 15) r);
end $$;

-- ---------- القوائم والبحث (نفس 040) + رقم الملصق ----------
CREATE OR REPLACE FUNCTION public.imp_list_base(p_token text, p_site text DEFAULT ''::text, p_status integer DEFAULT 0, p_q text DEFAULT ''::text, p_limit integer DEFAULT 100, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare s public.imp_staff; q text := btrim(coalesce(p_q,'')); qp text := public.imp_norm_plate(p_q); qv text := public.imp_norm_vin(p_q);
        tg int := case when btrim(coalesce(p_q,'')) ~* '^S-?[0-9٠-٩]' then public.imp_tag_num(p_q) end;  -- رقم ملصق: S-0001
begin
  s := public.imp_me(p_token);
  return (select coalesce(jsonb_agg(r),'[]') from (
    select v.id, v.impound_no, v.plate, v.vin, v.make_model, v.color, v.status, v.site, st.name site_name,
           v.entry_at, v.exit_at, v.officer_name, v.has_belongings, v.legacy_row, v.tag_no,
           (v.legacy->>'needs_review') = 'true' as legacy_review
    from imp_vehicles v join imp_sites st on st.code=v.site
    where (p_site = '' or v.site = p_site)
      and (s.role not in ('guard','dhahban') or public.imp_can_site(s,v.site))
      and (s.role <> 'reception' or (v.status <> 7 and v.site <> 'archive'))
      and (case when p_status = 0 then public.imp_counted(v.status) when p_status = -1 then true else v.status = p_status end)
      and (q = '' or v.impound_no = q or (qp<>'' and v.plate_key like '%'||qp||'%') or (qv<>'' and v.vin like '%'||qv||'%')
           or v.officer_name ilike '%'||q||'%' or v.id::text = q
           or v.tag_no = tg)
    order by v.status=1 desc, v.id desc
    limit least(greatest(p_limit,1),300) offset greatest(p_offset,0)) r);
end $function$;

notify pgrst, 'reload schema';
