-- =====================================================================
-- ربط فاتورة الإيواء بنظام فواتير النقليات (ترقيم NQ الموحّد)
-- يُنفَّذ مرة واحدة في Supabase → SQL Editor بعد 008. آمن لإعادة التنفيذ.
--
-- عند القبض تطلب شاشة الصندوق من نظام الفواتير (Apps Script) إصدار الفاتورة،
-- فيصدرها برقم NQ-سنة-تسلسل في ورقة «الفواتير» نفسها، ثم يسجّل السداد هنا
-- ومعه رقم NQ. يظهر رقم NQ في ملف المركبة والفاتورة المطبوعة وأمر الخروج.
--
-- إذا لم يُرسل رقم NQ (الربط غير مفعّل) يبقى الترقيم الداخلي IMP-xxxxxx كما كان.
-- =====================================================================

alter table public.imp_releases add column if not exists nq_invoice_no text;
create unique index if not exists imp_releases_nq on public.imp_releases(nq_invoice_no)
  where nq_invoice_no is not null;

-- ---------- رقم الفاتورة المعروض: NQ إن وُجد، وإلا IMP ----------
create or replace function public.imp_release_json(r public.imp_releases) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(r) || jsonb_build_object(
    'invoice_label', case when r.nq_invoice_no is not null then r.nq_invoice_no
                          when r.invoice_no is null then null
                          else 'IMP-'||lpad(r.invoice_no::text,6,'0') end,
    'exit_valid', r.exit_expires_at is not null and r.exit_expires_at > now(),
    'requested_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.requested_by), r.requested_by),
    'paid_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.paid_by), r.paid_by),
    'exit_name', coalesce((select nullif(display_name,'') from imp_staff where username=r.exit_issued_by), r.exit_issued_by),
    'vehicle', (select jsonb_build_object('id',v.id,'plate',v.plate,'vin',v.vin,'impound_no',v.impound_no,
                  'make_model',v.make_model,'color',v.color,'site',v.site,'site_name',st.name,'status',v.status,
                  'entry_at',v.entry_at,'days',greatest(0, floor(extract(epoch from (now()-v.entry_at))/86400))::int)
                from imp_vehicles v join imp_sites st on st.code=v.site where v.id=r.vehicle_id))
$$;
revoke all on function public.imp_release_json(public.imp_releases) from public, anon, authenticated;

-- ---------- الصندوق: القبض (مع رقم فاتورة NQ اختياري) ----------
drop function if exists public.imp_release_pay(text, bigint, text, text);
create or replace function public.imp_release_pay(p_token text, p_release bigint, p_method text,
    p_note text default '', p_nq_no text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.imp_staff; r public.imp_releases; nq text := nullif(btrim(coalesce(p_nq_no,'')),'');
begin
  s := public.imp_me(p_token);
  perform public.imp_need(s,'accountant');
  if nq is not null and nq !~ '^[A-Z]{1,6}-\d{4}-\d{3,}$' then raise exception 'رقم فاتورة غير صالح: %', nq; end if;
  select * into r from imp_releases where id=p_release for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if r.state = 'cancelled' then raise exception 'أُلغي هذا الطلب من الاستقبال'; end if;
  if r.state <> 'awaiting_payment' then
    -- إعادة إرسال نفس الفاتورة بعد انقطاع الشبكة: ليست خطأ
    if nq is not null and r.nq_invoice_no = nq then return public.imp_release_json(r); end if;
    raise exception 'تم سداد هذا الطلب من قبل (فاتورة %)',
      coalesce(r.nq_invoice_no, 'IMP-'||lpad(r.invoice_no::text,6,'0'));
  end if;
  if p_method not in ('cash','card','transfer') then raise exception 'اختر طريقة الدفع'; end if;
  update imp_releases set state='paid', invoice_no=nextval('public.imp_invoice_seq'), nq_invoice_no=nq,
         pay_method=p_method, pay_note=btrim(coalesce(p_note,'')), paid_by=s.username, paid_at=now()
  where id=r.id returning * into r;
  insert into imp_audit(vehicle_id,username,action,changes)
  values (r.vehicle_id,s.username,'payment',jsonb_build_object('release',r.id,'invoice_no',r.invoice_no,
          'nq_invoice_no',r.nq_invoice_no,'amount',r.amount,'method',p_method));
  return public.imp_release_json(r);
end $$;
