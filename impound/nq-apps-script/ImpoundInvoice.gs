/**
 * فواتير الإيواء — تُصدر من نظام فواتير النقليات بترقيم NQ نفسه
 *
 * يُضاف هذا الملف كما هو إلى مشروع Apps Script لنظام الفواتير (ملف جديد بجانب Code.gs)،
 * ولا يحتاج Code.gs أي تعديل: يستخدم دواله (requireAuth_ و nextInvoiceNumber_ و replaceItems_ …).
 *
 * المسار: شاشة الصندوق في نظام الإيواء ترسل POST إلى رابط النظام (/exec) بـ:
 *   { action: 'impound_invoice', token, release, method, note }
 * فيقرأ الطلب من قاعدة الإيواء (المبلغ واللوحة والعميل من الخادم، لا من المتصفح)،
 * ويصدر فاتورة NQ في ورقة «الفواتير» ببند «أجور إيواء»، ثم يسجّل السداد في قاعدة الإيواء
 * ومعه رقم الفاتورة. تكرار الطلب نفسه (انقطاع شبكة) يعيد الرقم نفسه ولا يصدر فاتورة ثانية.
 */

const IMP_ITEM = 'أجور إيواء';
const IMP_PAY  = { cash: 'نقدي Cash', card: 'مدى mada', transfer: 'تحويل Transfer' };

function doPost(e) {
  let out;
  try {
    const body = JSON.parse((e && e.postData && e.postData.contents) || '{}');
    if (body.action === 'impound_invoice') out = issueImpoundInvoice_(body);
    else throw new Error('عملية غير معروفة');
    out.ok = true;
  } catch (err) {
    out = { ok: false, error: String((err && err.message) || err) };
  }
  return ContentService.createTextOutput(JSON.stringify(out))
                       .setMimeType(ContentService.MimeType.JSON);
}

/** نداء دالة في قاعدة الإيواء (Supabase) مع إعادة رسالة الخطأ كما هي */
function impRpc_(fn, args) {
  const res = UrlFetchApp.fetch(AUTH_URL + '/rest/v1/rpc/' + fn, {
    method: 'post',
    contentType: 'application/json',
    headers: { 'apikey': AUTH_KEY, 'Authorization': 'Bearer ' + AUTH_KEY },
    payload: JSON.stringify(args),
    muteHttpExceptions: true
  });
  const code = res.getResponseCode();
  let j = null;
  try { j = JSON.parse(res.getContentText()); } catch (x) {}
  if (code !== 200) {
    throw new Error((j && (j.message || j.hint)) || ('تعذّر الاتصال بقاعدة الإيواء (' + code + ')'));
  }
  return j;
}

function issueImpoundInvoice_(b) {
  const token  = String(b.token || '');
  const relId  = Number(b.release) || 0;
  const method = String(b.method || '');
  const note   = String(b.note || '').trim();
  if (!relId) throw new Error('رقم الطلب مفقود');
  if (!IMP_PAY[method]) throw new Error('اختر طريقة الدفع');

  const me = requireAuth_(token, false);
  const props = PropertiesService.getScriptProperties();
  const key = 'IMP_REL_' + relId;

  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  try {
    ensureDatabase_();
    let number = props.getProperty(key);

    if (!number) {
      // الطلب من قائمة الصندوق (تتحقق قاعدة الإيواء أن المستخدم محاسب أو مدير)
      const q = impRpc_('imp_release_queue', { p_token: token, p_view: 'cashier' });
      const r = (q.waiting || []).filter(x => Number(x.id) === relId)[0];
      if (!r) throw new Error('الطلب ليس بانتظار السداد (سُدّد أو أُرجع للاستقبال)');

      const v      = r.vehicle || {};
      const amount = Number(r.amount) || 0;
      if (amount <= 0) throw new Error('مبلغ الطلب غير صالح');

      const plate = String(v.plate || v.vin || ('إيواء ' + (v.impound_no || relId))).trim();
      const notes = ['إيواء رقم ' + (v.impound_no || '—'), 'طلب أمر خروج ' + relId, note]
                      .filter(Boolean).join(' — ');

      number = nextInvoiceNumber_();
      const when = normalizeDateTime_('');
      SpreadsheetApp.getActiveSpreadsheet().getSheetByName(SH_INVOICES).appendRow([
        number, when, plate,
        String(v.make_model || '').trim(),
        '',
        'إيواء' + (v.site_name ? ' — ' + v.site_name : ''),
        String(r.customer_name || '').trim() || 'عميل إيواء',
        String(r.customer_phone || '').trim(),
        amount,
        IMP_PAY[method],
        notes,
        stamp_(),
        me.name,
        ST_ACTIVE, '', ''
      ]);
      replaceItems_(number, [{
        to: IMP_ITEM + (v.days != null ? ' — ' + v.days + ' يوم' : ''),
        fare: amount
      }]);
      writeLog_(number, 'إصدار',
        'إيواء — اللوحة: ' + plate + ' — الإجمالي: ' + amount + ' — الدفع: ' + IMP_PAY[method] +
        ' — طلب ' + relId, me.name);
      props.setProperty(key, number);
      SpreadsheetApp.flush();
    }

    // تسجيل السداد في قاعدة الإيواء مع رقم الفاتورة
    let rel;
    try {
      rel = impRpc_('imp_release_pay', {
        p_token: token, p_release: relId, p_method: method, p_note: note, p_nq_no: number
      });
    } catch (err) {
      // أُلغي الطلب بين القراءة والسداد: تُلغى الفاتورة حتى لا تبقى معلّقة
      if (/أُلغي/.test(String(err.message))) {
        cancelImpoundNq_(number, 'أُلغي طلب أمر الخروج في نظام الإيواء', me.name);
        props.deleteProperty(key);
      }
      throw err;
    }
    return { number: number, release: rel };
  } finally {
    lock.releaseLock();
  }
}

function cancelImpoundNq_(number, reason, who) {
  const sh  = SpreadsheetApp.getActiveSpreadsheet().getSheetByName(SH_INVOICES);
  const row = findInvoiceRow_(sh, number);
  if (row < 0) return;
  sh.getRange(row, C_STATUS).setValue(ST_CANCELLED);
  sh.getRange(row, C_EDITED).setValue(stamp_());
  sh.getRange(row, C_REASON).setValue(reason);
  sh.getRange(row, 1, 1, INV_HEADERS.length).setFontColor('#a32d20');
  writeLog_(number, 'إلغاء', reason, who);
}
