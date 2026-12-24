-- =====================================================================
-- تغيير نموذج تسليم المركبة بعد رفعه
-- يُنفَّذ في Supabase → SQL Editor بعد 062. آمن لإعادة التنفيذ. لا يغيّر أي بيانات.
--
-- - زر «تغيير النموذج» في بطاقة أمر الخروج: صورة جديدة، أو تصحيح اللوحة ورقم القضية، أو كلاهما.
-- - من يغيّر: المدير، والمحاسب، وموظف الاستقبال الذي يتابع المركبة. وذلك حتى تخرج المركبة.
-- - يُعدَّل النموذج نفسه، فيبقى طلب أمر الخروج والمبلغ والفاتورة كما هي.
-- - اللوحة تُطابق من جديد. غير المطابق لا يُحفظ إلا من المدير بسبب مكتوب.
-- - النسخة السابقة (الصورة والبيانات ومن رفعها) تبقى في history وفي سجل التعديلات.
-- =====================================================================

alter table public.imp_handover_forms add column if not exists history    jsonb not null default '[]';
alter table public.imp_handover_forms add column if not exists changed_by text;
alter table public.imp_handover_forms add column if not exists changed_at timestamptz;

create or replace function public.imp_handover_json(h public.imp_handover_forms) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(h) || jsonb_build_object(
    'ok', (h.result in ('match','reversed') and not (h.case_checked and h.case_result <> 'match')) or h.override_at is not null,
    'uploaded_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.uploaded_by), h.uploaded_by),
    'changed_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.changed_by), h.changed_by),
    'override_name', coalesce((select nullif(display_name,'') from imp_staff where username=h.override_by), h.override_by),
    'used', exists (select 1 from imp_releases r where r.handover_id=h.id and r.state <> 'cancelled'))
$$;
revoke all on function public.imp_handover_json(public.imp_handover_forms) from public, anon, authenticated;

-- p_path فارغ = تبقى الصورة الحالية. p_reason: سبب المدير إن لم تطابق اللوحة
create or replace function public.imp_handover_change(p_token text, p_form bigint, p_path text,
    p_letters text, p_digits text, p_case_no text default '', p_reason text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; h public.imp_handover_forms;
        npath text; nl text := public.imp_plate_letters(p_letters); nd text := public.imp_plate_digits(p_digits);
        ncase text := btrim(coalesce(p_case_no,'')); why text := btrim(coalesce(p_reason,''));
        res text; good boolean; cres text := 'unknown'; vcase text; fcase text; old jsonb;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'reception','accountant');
  select * into h from imp_handover_forms where id=p_form for update;
  if not found then raise exception 'النموذج غير موجود'; end if;
  if public.imp_rec_blocked(s, h.vehicle_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  select * into v from imp_vehicles where id=h.vehicle_id;
  if v.status = 7 or v.site = 'archive' then raise exception 'خرجت المركبة، لا يمكن تغيير النموذج'; end if;
  if nl = '' or nd = '' then raise exception 'اكتب حروف اللوحة وأرقامها كما هي في النموذج'; end if;

  npath := coalesce(nullif(btrim(coalesce(p_path,'')),''), h.path);
  if npath = h.path and nl = h.plate_letters and nd = h.plate_digits and ncase = h.case_no then
    return public.imp_handover_json(h);                       -- لا تغيير، أو إرسال مكرر
  end if;
  if npath <> h.path then
    if npath not like 'v/%' or not exists (select 1 from storage.objects o where o.bucket_id='impound' and o.name=npath) then
      raise exception 'لم تصل صورة النموذج، أعد اختيارها';
    end if;
    if exists (select 1 from imp_handover_forms where path=npath) then raise exception 'هذه الصورة مستخدمة في نموذج آخر'; end if;
  end if;

  res := public.imp_plate_compare(v.plate, p_letters, p_digits);
  good := res in ('match','reversed');
  if not good then
    if s.role <> 'manager' then raise exception 'لوحة النموذج لا تطابق لوحة المركبة (%). لم يتغير النموذج', v.plate; end if;
    if why = '' then raise exception 'لوحة النموذج لا تطابق لوحة المركبة (%). اكتب سبب الاعتماد', v.plate; end if;
  end if;
  vcase := public.imp_plate_digits(coalesce(nullif(btrim(v.case_no),''), v.legacy->>'case_no'));
  fcase := public.imp_plate_digits(ncase);
  if vcase <> '' and fcase <> '' then cres := case when vcase = fcase then 'match' else 'mismatch' end; end if;

  old := jsonb_build_object('path',h.path,'plate_letters',h.plate_letters,'plate_digits',h.plate_digits,
           'vehicle_plate',h.vehicle_plate,'case_no',h.case_no,'result',h.result,'case_result',h.case_result,
           'by',coalesce(h.changed_by,h.uploaded_by),'at',coalesce(h.changed_at,h.uploaded_at),
           'by_name',coalesce((select nullif(display_name,'') from imp_staff where username=coalesce(h.changed_by,h.uploaded_by)),
                              h.changed_by, h.uploaded_by),
           'override_by',h.override_by,'override_at',h.override_at,'override_reason',h.override_reason);

  -- uploaded_by لا يتغير: عليه يعتمد تحديد موظف الاستقبال الذي يتابع المركبة (023)
  update imp_handover_forms set path=npath,
      extracted=jsonb_build_object('letters',p_letters,'digits',p_digits,'case_no',p_case_no),
      plate_letters=nl, plate_digits=nd, vehicle_plate=v.plate, case_no=ncase, result=res, case_result=cres, case_checked=false,
      override_by = case when good then null else s.username end,
      override_at = case when good then null else now() end,
      override_reason = case when good then '' else why end,
      changed_by=s.username, changed_at=now(), history = history || jsonb_build_array(old)
  where id=h.id returning * into h;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (h.vehicle_id, s.username, 'handover_change', jsonb_build_object('form',h.id,'result',res,'photo',npath <> old->>'path',
          'plate',jsonb_build_array(btrim((old->>'plate_letters')||' '||(old->>'plate_digits')), btrim(nl||' '||nd)),
          'case_no',jsonb_build_array(old->>'case_no', ncase),'reason',h.override_reason,'before',old));
  return public.imp_handover_json(h);
end $$;
revoke all on function public.imp_handover_change(text,bigint,text,text,text,text,text) from public;
grant execute on function public.imp_handover_change(text,bigint,text,text,text,text,text) to anon, authenticated;

notify pgrst, 'reload schema';

-- تحقق سريع: يجب أن تظهر true
select to_regprocedure('public.imp_handover_change(text,bigint,text,text,text,text,text)') is not null as "جاهز";
