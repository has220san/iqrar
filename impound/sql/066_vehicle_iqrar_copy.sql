-- =====================================================================
-- نسخة إقرار التنازل في ملف المركبة
-- يُنفَّذ في Supabase → SQL Editor بعد 062. آمن لإعادة التنفيذ.
-- لا يغيّر أي إقرار ولا أي ملف مركبة، ويضيف جدولاً للنسخ فقط.
--
-- - عند حفظ إقرار التنازل (أو تعديله أو موافقة المُقِر عليه) تُحفظ نسخة منه بتواقيعها
--   في ملف المركبة المطابقة: برقم الهيكل، وإلا برقم اللوحة (حروفها وأرقامها معاً).
-- - إن كان للمركبة أكثر من دخول: الملف الذي كانت فيه يوم حُرّر الإقرار.
-- - التعديل يضيف نسخة جديدة والسابقة تبقى. وحذف الإقرار من الأرشيف لا يحذف نسخته من الملف.
-- - إقرار حُفظ قبل تسجيل المركبة تُضاف نسخته عند فتح ملفها.
-- - يراها المدير وأمين الصندوق والاستقبال فقط (فيها أرقام هويات وقيمة البيع).
-- =====================================================================

create table if not exists public.imp_vehicle_iqrars (
  id          bigserial primary key,
  vehicle_id  bigint references public.imp_vehicles(id) on delete set null,
  iqrar_id    text not null,                    -- معرّف الإقرار في iqrarat
  version     int  not null,
  data        jsonb not null,                   -- الإقرار كاملاً كما حُفظ
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz,                      -- حُذف الأصل من الأرشيف
  unique (iqrar_id, version)
);
create index if not exists imp_vehicle_iqrars_vehicle on public.imp_vehicle_iqrars(vehicle_id);
alter table public.imp_vehicle_iqrars enable row level security;   -- بلا سياسات: لا قراءة مباشرة
revoke all on public.imp_vehicle_iqrars from anon, authenticated;

-- مفتاح اللوحة: الأرقام والحروف معاً، بأي ترتيب كُتبا، أو فارغ إن نقص أحدهما
create or replace function public.imp_iqrar_plate_key(p text) returns text
language sql immutable set search_path = public as $$
  select case when public.imp_plate_digits(p) = '' or public.imp_plate_letters(p) = '' then ''
              else public.imp_plate_digits(p) || '|' || public.imp_plate_letters(p) end
$$;
-- رقم الهيكل للمطابقة: القصير لا يُعتمد عليه
create or replace function public.imp_iqrar_vin_key(p text) returns text
language sql immutable set search_path = public as $$
  select case when length(public.imp_norm_vin(p)) >= 8 then public.imp_norm_vin(p) else '' end
$$;
create index if not exists imp_vehicles_iqrar_plate on public.imp_vehicles(public.imp_iqrar_plate_key(plate));

-- ملف المركبة المطابق للإقرار (بحثان عبر الفهارس، وليس فحص جدول المركبات كاملاً لكل إقرار)
create or replace function public.imp_iqrar_match(p_data jsonb) returns bigint
language plpgsql stable security definer set search_path = public as $$
declare pk text := imp_iqrar_plate_key(p_data->>'car_plate'); vk text := imp_iqrar_vin_key(p_data->>'car_vin');
        at timestamptz := coalesce(nullif(p_data->>'created_at','')::timestamptz, now()); ids bigint[] := '{}'; res bigint;
begin
  if vk <> '' then ids := array(select id from imp_vehicles where vin = vk); end if;
  if pk <> '' then ids := ids || array(select id from imp_vehicles where imp_iqrar_plate_key(plate) = pk); end if;
  if cardinality(ids) = 0 then return null; end if;
  select v.id into res from imp_vehicles v where v.id = any(ids)
  order by (vk <> '' and v.vin = vk) desc,
           (pk <> '' and imp_iqrar_plate_key(v.plate) = pk) desc,
           -- الدخول السابق للإقرار أولاً وأحدثه، ثم أقرب دخول بعده، ثم ما ليس له تاريخ
           case when v.entry_at is null then 2 when v.entry_at <= at + interval '1 day' then 0 else 1 end,
           abs(extract(epoch from (at - v.entry_at))), v.id desc
  limit 1;
  return res;
end $$;

-- حفظ النسخة أو تحديثها. يعيد رقم ملف المركبة أو null إن لم توجد مطابقة
create or replace function public.imp_iqrar_capture(p_data jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare iid text := p_data->>'id'; l public.imp_vehicle_iqrars; veh bigint; ver int;
        -- حقول الموافقة لا تُعد تعديلاً على مضمون الإقرار
        appr text[] := array['buyer_approved','buyer_approved_at','buyer_sig_approve','status','updated_at'];
begin
  if coalesce(iid,'') = '' then return null; end if;
  perform pg_advisory_xact_lock(hashtextextended('imp_iqrar:'||iid, 0));
  select * into l from imp_vehicle_iqrars where iqrar_id = iid order by version desc limit 1;

  -- يبقى في ملفه ما دام رقم الهيكل واللوحة في الإقرار كما هما، وإلا يُبحث عن الملف الصحيح
  if l.vehicle_id is not null and (l.data->>'car_plate') is not distinct from (p_data->>'car_plate')
     and (l.data->>'car_vin') is not distinct from (p_data->>'car_vin') then
    veh := l.vehicle_id;
  else
    veh := public.imp_iqrar_match(p_data);
  end if;
  if l.id is null and veh is null then return null; end if;

  if l.id is not null and l.vehicle_id is distinct from veh then
    update imp_vehicle_iqrars set vehicle_id = veh where iqrar_id = iid;
  end if;
  if l.id is not null and l.data = p_data then return veh; end if;

  if l.id is not null and (l.data - appr) = (p_data - appr)
     and coalesce((l.data->>'buyer_approved')::boolean, false) is not true then
    update imp_vehicle_iqrars set data = p_data, updated_at = now() where id = l.id;
    ver := l.version;
  else
    ver := coalesce(l.version, 0) + 1;
    insert into imp_vehicle_iqrars(vehicle_id, iqrar_id, version, data) values (veh, iid, ver, p_data);
  end if;
  if veh is not null then
    insert into imp_audit(vehicle_id, username, action, changes)
    values (veh, 'التنازلات', 'iqrar_copy', jsonb_build_object('snd', p_data->>'snd', 'version', ver,
            'approved', coalesce((p_data->>'buyer_approved')::boolean, false)));
  end if;
  return veh;
end $$;

-- يعمل مع كل حفظ أو تعديل أو موافقة أو حذف. أي خطأ هنا لا يوقف حفظ الإقرار نفسه
create or replace function public.imp_iqrar_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if tg_op = 'DELETE' then
      update imp_vehicle_iqrars set deleted_at = now() where iqrar_id = to_jsonb(old)->>'id' and deleted_at is null;
    else
      perform public.imp_iqrar_capture(to_jsonb(new));
    end if;
  exception when others then raise warning 'imp_iqrar_trg: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists imp_iqrar_copy on public.iqrarat;
create trigger imp_iqrar_copy after insert or update or delete on public.iqrarat
  for each row execute function public.imp_iqrar_trg();

-- ---------- للواجهة ----------
-- نسخ التنازل في ملف المركبة (بلا تواقيع). يضيف أولاً ما حُفظ قبل تسجيل المركبة أو تصحيح لوحتها
create or replace function public.imp_vehicle_iqrar_list(p_token text, p_vehicle bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; v public.imp_vehicles; pk text; vk text; q record;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'reception', 'accountant');
  if public.imp_rec_blocked(s, p_vehicle) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  select * into v from imp_vehicles where id = p_vehicle;
  if not found then raise exception 'الملف غير موجود'; end if;
  pk := public.imp_iqrar_plate_key(v.plate); vk := public.imp_iqrar_vin_key(v.vin);
  for q in select to_jsonb(i) j from iqrarat i
            where ((vk <> '' and public.imp_iqrar_vin_key(i.car_vin) = vk) or (pk <> '' and public.imp_iqrar_plate_key(i.car_plate) = pk))
              and not exists (select 1 from imp_vehicle_iqrars c where c.iqrar_id = i.id::text and c.vehicle_id is not null)
  loop perform public.imp_iqrar_capture(q.j); end loop;

  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'iqrar_id', c.iqrar_id, 'version', c.version, 'saved_at', c.updated_at, 'deleted_at', c.deleted_at,
      'snd', c.data->>'snd', 'date', c.data->>'date', 'm_name', c.data->>'m_name', 'b_name', c.data->>'b_name',
      'car_plate', c.data->>'car_plate', 'car_vin', c.data->>'car_vin', 'user_name', c.data->>'user_name',
      'approved', coalesce((c.data->>'buyer_approved')::boolean, false),
      'plate_ok', pk = '' or public.imp_iqrar_plate_key(c.data->>'car_plate') in ('', pk),
      'vin_ok', vk = '' or public.imp_iqrar_vin_key(c.data->>'car_vin') in ('', vk))
      order by c.data->>'created_at' desc, c.iqrar_id, c.version desc), '[]'::jsonb)
    from imp_vehicle_iqrars c where c.vehicle_id = p_vehicle);
end $$;

-- نسخة واحدة كاملة بتواقيعها، للعرض والطباعة
create or replace function public.imp_vehicle_iqrar_get(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; c public.imp_vehicle_iqrars;
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s, 'reception', 'accountant');
  select * into c from imp_vehicle_iqrars where id = p_id and vehicle_id is not null;
  if not found then raise exception 'النسخة غير موجودة'; end if;
  if public.imp_rec_blocked(s, c.vehicle_id) then raise exception 'هذه المركبة يتابعها موظف استقبال آخر'; end if;
  return to_jsonb(c) || jsonb_build_object('last_version', (select max(version) from imp_vehicle_iqrars where iqrar_id = c.iqrar_id));
end $$;

revoke all on function public.imp_iqrar_match(jsonb)   from public, anon, authenticated;
revoke all on function public.imp_iqrar_capture(jsonb) from public, anon, authenticated;
revoke all on function public.imp_iqrar_trg()          from public, anon, authenticated;
revoke all on function public.imp_vehicle_iqrar_list(text,bigint) from public;
revoke all on function public.imp_vehicle_iqrar_get(text,bigint)  from public;
grant execute on function public.imp_vehicle_iqrar_list(text,bigint) to anon, authenticated;
grant execute on function public.imp_vehicle_iqrar_get(text,bigint)  to anon, authenticated;

-- ---------- التنازلات المحفوظة سابقاً ----------
do $m$
declare q record;
begin
  for q in select to_jsonb(i) j from public.iqrarat i loop perform public.imp_iqrar_capture(q.j); end loop;
end $m$;

notify pgrst, 'reload schema';

-- النتيجة: أرسل صورة هذا الجدول
select count(*) as "كل التنازلات",
       count(c.vehicle_id) as "حُفظت في ملف مركبتها",
       count(*) - count(c.vehicle_id) as "بلا مركبة مطابقة في الإيواء"
from public.iqrarat i
left join public.imp_vehicle_iqrars c on c.iqrar_id = i.id::text
     and c.version = (select max(version) from public.imp_vehicle_iqrars x where x.iqrar_id = c.iqrar_id);
