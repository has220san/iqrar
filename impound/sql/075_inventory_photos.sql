-- =====================================================================
-- الجرد: عرض صور المركبة المحفوظة، وإضافة الناقص منها
-- يُنفَّذ في Supabase → SQL Editor بعد 074. آمن لإعادة التنفيذ. لا يغيّر أي بيانات عند تنفيذه.
--
-- - الحارس المكلّف بالجرد يرى صور المركبة التي أمامه، ويضيف الصور الأساسية الناقصة
--   (الأمام، الخلف، الجانبان، رقم الهيكل) أو صورة إضافية. الإضافة اختيارية.
-- - لا يستطيع حذف صورة محفوظة ولا استبدالها.
-- - صورة اللوحة المستخدمة لقراءة الرقم لا تُحفظ كما كانت.
-- - إذا بلغت مساحة الصور 800 ميجا تتوقف الإضافة من الجرد وحده، حتى يبقى ما يكفي
--   من المساحة المجانية (1 جيجا) لصور الإيواء الجديد.
-- =====================================================================

create or replace function public.imp_inv_storage_full() returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  return (select coalesce(sum((metadata->>'size')::bigint),0) from storage.objects where bucket_id='impound') > 800 * 1024 * 1024::bigint;
exception when insufficient_privilege or undefined_table or undefined_column then return false;
end $$;

create or replace function public.imp_inv_photos(p_token text, p_inv bigint, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles;
begin
  s := public.imp_me(p_token);
  perform public.imp_inv_for(s, p_inv);
  select * into v from imp_vehicles where id=p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;
  return jsonb_build_object(
    'photos',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'kind',kind,'path',path,'note',note,'created_at',created_at) order by id),'[]')
              from imp_photos where vehicle_id=v.id and not replaced and path like 'v/%'),
    'archive',(select count(*) from imp_photos where vehicle_id=v.id and drive_id is not null),
    'missing',(select coalesce(jsonb_agg(k order by n),'[]') from unnest(array['front','back','right','left','vin']) with ordinality u(k,n)
               where not exists (select 1 from imp_photos p where p.vehicle_id=v.id and p.kind=k and not p.replaced)),
    'can_add', v.status <> 7,
    'full', public.imp_inv_storage_full());
end $$;

create or replace function public.imp_inv_photo_add(p_token text, p_inv bigint, p_vehicle bigint, p_kind text, p_path text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; i public.imp_inv; v public.imp_vehicles; pid bigint;
begin
  s := public.imp_me(p_token);
  i := public.imp_inv_for(s, p_inv);
  if p_kind not in ('front','back','right','left','vin','extra') then raise exception 'نوع الصورة غير صحيح'; end if;
  if coalesce(p_path,'') !~ '^v/[A-Za-z0-9/_-]+\.jpg$' then raise exception 'مسار الصورة غير صحيح'; end if;
  select * into v from imp_vehicles where id=p_vehicle for update;
  if not found then raise exception 'الملف غير موجود'; end if;
  if v.status = 7 then raise exception 'المركبة مسجلة أنها خرجت، لا تُضاف لها صور'; end if;
  -- إعادة إرسال الصورة نفسها
  select id into pid from imp_photos where path=p_path and vehicle_id=v.id;
  if found then return jsonb_build_object('id',pid,'duplicate',true); end if;
  if exists (select 1 from imp_photos where path=p_path) then raise exception 'الصورة مستخدمة في ملف آخر'; end if;
  if p_kind <> 'extra' and exists (select 1 from imp_photos where vehicle_id=v.id and kind=p_kind and not replaced) then
    raise exception 'هذه الصورة موجودة في الملف'; end if;
  insert into imp_photos(vehicle_id,kind,path,note,taken_by)
  values (v.id,p_kind,p_path,case when p_kind='extra' then 'من الجرد' else '' end,s.username) returning id into pid;
  insert into imp_audit(vehicle_id,username,action,changes) values (v.id,s.username,'inv_photo',jsonb_build_object('inv',i.id,'kind',p_kind));
  return jsonb_build_object('id',pid);
end $$;

revoke all on function public.imp_inv_storage_full() from public, anon, authenticated;
notify pgrst, 'reload schema';
