-- =====================================================================
-- حماية أرشيف التنازلات — الخطوة 1 من 2: دوال الخادم
-- يُنفَّذ في Supabase → SQL Editor قبل دمج الصفحات. آمن لإعادة التنفيذ.
-- يضيف دوال فقط: لا يغيّر أي تنازل، ولا يؤثر في الصفحة الحالية.
-- الإغلاق نفسه في 069 بعد الدمج.
--
-- - الموظف: القراءة والحفظ والحذف بجلسة البوابة (app_verify)، وحساب «الإيواء فقط» مرفوض.
-- - العميل: رابط الموافقة يقرأ إقراره وحده، ولا يكتب إلا موافقته وتوقيعه ومرة واحدة.
-- - نسخة التنازل في ملف المركبة (066) تبقى تعمل: المُحفّز على الجدول نفسه.
-- =====================================================================

-- الموظف صاحب الجلسة، أو خطأ
create or replace function public.iq_me(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb; tok uuid;
begin
  begin tok := p_token::uuid; exception when others then raise exception 'SESSION_EXPIRED'; end;
  v := to_jsonb(public.app_verify(tok));
  if v is null or coalesce((v->>'ok')::boolean, false) is not true then raise exception 'SESSION_EXPIRED'; end if;
  if coalesce(v->>'role', 'impound') = 'impound' then raise exception 'NO_ACCESS'; end if;
  return v;
end $$;

create or replace function public.iq_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.iq_me(p_token);
  return (select coalesce(jsonb_agg(to_jsonb(i) order by i.created_at desc), '[]'::jsonb) from iqrarat i);
end $$;

-- حفظ إقرار جديد (p_id فارغ) أو تعديل محفوظ. صاحب الإقرار من الجلسة، ولا يتغير عند التعديل.
-- حقول موافقة العميل لا تُكتب من هنا
create or replace function public.iq_save(p_token text, p_id text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me jsonb; d jsonb; cols text; res text;
        allowed text[] := array['snd','date','m_name','m_nat','m_id','m_iddate','m_src','m_mob',
          'car_type','car_model','car_color','car_plate','car_vin','amount_type','amount_num','amount_words',
          'b_name','b_nat','b_id','b_iddate','b_src','b_mob','purpose',
          's_m_name','s_m_mob','s_b_name','s_b_mob','sig1','sig2','est_role','notes'];
begin
  me := public.iq_me(p_token);
  select jsonb_object_agg(key, value) into d from jsonb_each(p_data) where key = any(allowed);
  if d is null then raise exception 'لا توجد بيانات للحفظ'; end if;
  if coalesce(p_id,'') = '' then
    d := d || jsonb_build_object('user_id', me->>'username', 'user_name', me->>'name');
  end if;
  select string_agg(quote_ident(k), ',') into cols from jsonb_object_keys(d) k;

  if coalesce(p_id,'') = '' then
    execute format('insert into public.iqrarat (%1$s) select %1$s from jsonb_populate_record(null::public.iqrarat, $1) returning id::text', cols)
      into res using d;
  else
    execute format('update public.iqrarat set (%1$s) = (select %1$s from jsonb_populate_record(null::public.iqrarat, $1)) where id::text = $2 returning id::text', cols)
      into res using d, p_id;
    if res is null then raise exception 'الإقرار غير موجود في الأرشيف'; end if;
  end if;
  return jsonb_build_object('ok', true, 'id', res);
end $$;

create or replace function public.iq_delete(p_token text, p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.iq_me(p_token);
  delete from iqrarat where id::text = p_id;
  if not found then raise exception 'الإقرار غير موجود في الأرشيف'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------- رابط موافقة العميل (بلا حساب) ----------
-- ما تعرضه صفحة الموافقة فقط، بلا تواقيع. وبعد الموافقة: رقم السند ووقتها فقط
create or replace function public.iq_public_get(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when coalesce(i.buyer_approved, false) then
    jsonb_build_object('id', i.id, 'snd', i.snd, 'buyer_approved', true, 'buyer_approved_at', i.buyer_approved_at)
  else
    jsonb_build_object('id', i.id, 'snd', i.snd, 'date', i.date, 'm_name', i.m_name, 'm_id', i.m_id, 'm_mob', i.m_mob,
      'car_type', i.car_type, 'car_model', i.car_model, 'car_color', i.car_color, 'car_plate', i.car_plate, 'car_vin', i.car_vin,
      'amount_type', i.amount_type, 'amount_num', i.amount_num, 'amount_words', i.amount_words,
      'b_name', i.b_name, 'b_id', i.b_id, 'b_mob', i.b_mob, 'purpose', i.purpose, 'notes', i.notes, 'buyer_approved', false)
  end
  from public.iqrarat i where i.id::text = p_id
$$;

create or replace function public.iq_public_approve(p_id text, p_sig text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if p_sig is null or length(p_sig) > 2000000 or p_sig !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' then
    raise exception 'التوقيع غير صالح';
  end if;
  update iqrarat set (buyer_approved, buyer_approved_at, buyer_sig_approve, status) =
    (select r.buyer_approved, r.buyer_approved_at, r.buyer_sig_approve, r.status
       from jsonb_populate_record(null::public.iqrarat, jsonb_build_object(
         'buyer_approved', true, 'buyer_approved_at', now(), 'buyer_sig_approve', p_sig, 'status', 'approved')) r)
   where id::text = p_id and coalesce(buyer_approved, false) is not true;
  if found then return jsonb_build_object('ok', true); end if;
  if exists (select 1 from iqrarat where id::text = p_id) then
    return jsonb_build_object('ok', false, 'already', true);
  end if;
  raise exception 'الإقرار غير موجود';
end $$;

revoke all on function public.iq_me(text)                  from public, anon, authenticated;
revoke all on function public.iq_list(text)                from public;
revoke all on function public.iq_save(text,text,jsonb)     from public;
revoke all on function public.iq_delete(text,text)         from public;
revoke all on function public.iq_public_get(text)          from public;
revoke all on function public.iq_public_approve(text,text) from public;
grant execute on function public.iq_list(text), public.iq_save(text,text,jsonb), public.iq_delete(text,text),
  public.iq_public_get(text), public.iq_public_approve(text,text) to anon, authenticated;

notify pgrst, 'reload schema';

-- النتيجة: يجب أن يكون نوع المعرّف uuid حتى لا يمكن تخمين روابط الموافقة
select (select count(*) from public.iqrarat) as "عدد التنازلات",
       (select data_type from information_schema.columns
         where table_schema='public' and table_name='iqrarat' and column_name='id') as "نوع المعرّف",
       (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname='public' and p.proname in ('iq_list','iq_save','iq_delete','iq_public_get','iq_public_approve')) as "الدوال (5)";
