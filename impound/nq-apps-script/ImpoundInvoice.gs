/**
 * فواتير الإيواء — تُصدر من نظام فواتير النقليات بترقيم NQ نفسه
 *
 * يُضاف هذا الملف كما هو إلى مشروع Apps Script لنظام الفواتير (ملف جديد بجانب Code.gs)،
 * ولا يحتاج Code.gs أي تعديل: يستخدم دواله (requireAuth_ و nextInvoiceNumber_ و replaceItems_ …).
 *
 * المسار: شاشة الصندوق في نظام الإيواء ترسل POST إلى رابط النظام (/exec) بـ:
 *   { action: 'impound_invoice', token, release, method, note }
 * فيقرأ الطلب من قاعدة الإيواء (المبلغ واللوحة والعميل من الخادم، لا من المتصفح)،
 * ويصدر فاتورة NQ في ورقة «الفواتير» ببند «أجور إيواء ونقل»، ثم يسجّل السداد في قاعدة الإيواء
 * ومعه رقم الفاتورة. تكرار الطلب نفسه (انقطاع شبكة) يعيد الرقم نفسه ولا يصدر فاتورة ثانية.
 *
 * تعديل الفاتورة (المحاسب): { action: 'impound_invoice_edit', token, release, customer_name,
 *   customer_phone, items: [{desc, amount}], method, note, reason }
 * يُحفظ التعديل أولاً في قاعدة الإيواء (هي التي تتحقق من الصلاحية والمبالغ)، ثم يُحدَّث
 * صف الفاتورة NQ نفسه في ورقة «الفواتير» وبنودها، ويُسجَّل «تعديل» في السجل. الرقم لا يتغيّر.
 *
 * البحث عن فاتورة مركبة (المحاسب والمدير، لأمر خروج مباشر): { action: 'impound_invoice_lookup', token, q }
 * q = رقم الفاتورة أو اللوحة (أو أرقامها). يعيد آخر 20 فاتورة مطابقة: الرقم، التاريخ، اللوحة،
 * العميل، الإجمالي، طريقة الدفع، والحالة. لا يغيّر شيئاً.
 *
 * سحب الفواتير السابقة إلى أرشيف الإيواء (المدير): { action: 'impound_archive_sync', token }
 * يقرأ أوراق «الفواتير» و«بنود الفواتير» و«الإعدادات» ويحفظها في قاعدة الإيواء (081).
 * لا يغيّر شيئاً في الجدول، وإعادته تحدّث الأرشيف ولا تكرر.
 */

const IMP_ITEM = 'أجور إيواء ونقل';
const IMP_PAY  = { cash: 'نقدي Cash', card: 'مدى mada', transfer: 'تحويل Transfer',
                   tabby: 'تابي Tabby', tamara: 'تمارا Tamara', credit: 'آجل Credit' };

function doPost(e) {
  let out;
  try {
    const body = JSON.parse((e && e.postData && e.postData.contents) || '{}');
    if (body.action === 'impound_invoice') out = issueImpoundInvoice_(body);
    else if (body.action === 'impound_invoice_edit') out = editImpoundInvoice_(body);
    else if (body.action === 'impound_invoice_lookup') out = lookupImpoundInvoices_(body);
    else if (body.action === 'impound_archive_sync') out = syncImpoundArchive_(body);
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

/**
 * تجهيز الأوراق (ensureDatabase_) مرة كل 6 ساعات بدل كل فاتورة.
 * يُعاد فوراً إن كانت ورقة «الفواتير» غير موجودة.
 */
function impEnsureDb_() {
  const cache = CacheService.getScriptCache();
  if (cache.get('IMP_DB_OK') && SpreadsheetApp.getActiveSpreadsheet().getSheetByName(SH_INVOICES)) return;
  ensureDatabase_();
  cache.put('IMP_DB_OK', '1', 21600);
}

/** زمن كل خطوة بالملي ثانية: يظهر في Apps Script → Executions */
function impTimer_() {
  const t0 = Date.now(), steps = [];
  let last = t0;
  return {
    step: function (name) { const n = Date.now(); steps.push(name + '=' + (n - last)); last = n; },
    log: function (label) { console.log(label + ' total=' + (Date.now() - t0) + ' ' + steps.join(' ')); }
  };
}

function issueImpoundInvoice_(b) {
  const tm = impTimer_();
  const token  = String(b.token || '');
  const relId  = Number(b.release) || 0;
  const method = String(b.method || '');
  const note   = String(b.note || '').trim();
  if (!relId) throw new Error('رقم الطلب مفقود');
  if (!IMP_PAY[method]) throw new Error('اختر طريقة الدفع');

  const me = requireAuth_(token, false);
  tm.step('auth');
  const props = PropertiesService.getScriptProperties();
  const key = 'IMP_REL_' + relId;

  const lock = LockService.getScriptLock();
  lock.waitLock(20000);
  tm.step('lock');
  try {
    impEnsureDb_();
    tm.step('ensure');
    let number = props.getProperty(key);

    if (!number) {
      // الطلب من قائمة الصندوق (تتحقق قاعدة الإيواء أن المستخدم محاسب أو مدير)
      const q = impRpc_('imp_release_queue', { p_token: token, p_view: 'cashier' });
      const r = (q.waiting || []).filter(x => Number(x.id) === relId)[0];
      tm.step('queue');
      if (!r) throw new Error('الطلب ليس بانتظار السداد (سُدّد أو أُرجع للاستقبال)');

      const v      = r.vehicle || {};
      const amount = Number(r.amount) || 0;
      if (amount <= 0) throw new Error('مبلغ الطلب غير صالح');

      const plate = String(v.plate || v.vin || ('إيواء ' + (v.impound_no || relId))).trim();
      const notes = ['إيواء رقم ' + (v.impound_no || '—'), 'طلب أمر خروج ' + relId, note]
                      .filter(Boolean).join(' — ');

      number = nextInvoiceNumber_();
      tm.step('number');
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
      tm.step('row');
      replaceItems_(number, [{
        to: IMP_ITEM + (v.days != null ? ' — ' + v.days + ' يوم' : ''),
        fare: amount
      }]);
      tm.step('items');
      writeLog_(number, 'إصدار',
        'إيواء — اللوحة: ' + plate + ' — الإجمالي: ' + amount + ' — الدفع: ' + IMP_PAY[method] +
        ' — طلب ' + relId, me.name);
      props.setProperty(key, number);
      SpreadsheetApp.flush();
      tm.step('save');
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
    tm.step('pay');
    return { number: number, release: rel };
  } finally {
    tm.log('impound_invoice ' + relId);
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

// أعمدة ورقة «الفواتير» كما يكتبها issueImpoundInvoice_ أعلاه (1 = العمود A)
const IMP_COL = { customer: 7, phone: 8, total: 9, pay: 10 };

function editImpoundInvoice_(b) {
  const token = String(b.token || '');
  const relId = Number(b.release) || 0;
  if (!relId) throw new Error('رقم الفاتورة مفقود');
  const me = requireAuth_(token, false);

  // قاعدة الإيواء تتحقق أن المستخدم محاسب أو مدير، وتحسب الإجمالي من البنود
  const rel = impRpc_('imp_release_edit', {
    p_token: token, p_release: relId,
    p_customer_name: String(b.customer_name || ''), p_customer_phone: String(b.customer_phone || ''),
    p_items: b.items || [], p_method: String(b.method || ''),
    p_note: String(b.note || ''), p_reason: String(b.reason || '')
  });

  const number = rel.nq_invoice_no;
  let sheet_updated = false;
  if (number) {
    const lock = LockService.getScriptLock();
    lock.waitLock(20000);
    try {
      const sh  = SpreadsheetApp.getActiveSpreadsheet().getSheetByName(SH_INVOICES);
      const row = findInvoiceRow_(sh, number);
      if (row > 0) {
        sh.getRange(row, IMP_COL.customer).setValue(String(rel.customer_name || '').trim() || 'عميل إيواء');
        sh.getRange(row, IMP_COL.phone).setValue(String(rel.customer_phone || '').trim());
        sh.getRange(row, IMP_COL.total).setValue(Number(rel.amount) || 0);
        sh.getRange(row, IMP_COL.pay).setValue(IMP_PAY[rel.pay_method] || '');
        sh.getRange(row, C_EDITED).setValue(stamp_());
        replaceItems_(number, (rel.items || []).map(function (x) {
          return { to: String(x.desc || IMP_ITEM), fare: Number(x.amount) || 0 };
        }));
        writeLog_(number, 'تعديل',
          'إيواء — الإجمالي: ' + rel.amount + ' — الدفع: ' + (IMP_PAY[rel.pay_method] || '') +
          ' — السبب: ' + String(b.reason || '').trim(), me.name);
        SpreadsheetApp.flush();
        sheet_updated = true;
      }
    } finally {
      lock.releaseLock();
    }
  }
  return { number: number || null, release: rel, sheet_updated: sheet_updated };
}

// ---------- البحث عن فاتورة مركبة في ورقة «الفواتير» ----------
function impNormPlate_(p) {
  return String(p || '')
    .replace(/[٠-٩]/g, function (d) { return '٠١٢٣٤٥٦٧٨٩'.indexOf(d); })
    .replace(/[أإآ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي').replace(/ـ/g, '')
    .replace(/\s+/g, '').toUpperCase();
}

function lookupImpoundInvoices_(b) {
  const token = String(b.token || '');
  requireAuth_(token, false);
  const me = impRpc_('imp_session', { p_token: token });
  if (['accountant', 'manager'].indexOf(me.role) < 0) throw new Error('NOT_ALLOWED');
  const q = String(b.q || '').trim();
  if (!q) throw new Error('اكتب رقم الفاتورة أو اللوحة');
  const key = impNormPlate_(q), digits = key.replace(/\D/g, ''), onlyDigits = /^\d+$/.test(key);

  const sh = SpreadsheetApp.getActiveSpreadsheet().getSheetByName(SH_INVOICES);
  const rows = sh.getDataRange().getValues();
  const out = [];
  for (let i = rows.length - 1; i >= 1 && out.length < 20; i--) {
    const r = rows[i];
    const num = String(r[0] || '').trim();
    if (!num) continue;
    const plate = impNormPlate_(r[2]);
    const hit = num.toUpperCase() === q.toUpperCase()
      || (key.length >= 3 && plate.indexOf(key) >= 0)
      || (onlyDigits && digits.length >= 3 && plate.replace(/\D/g, '') === digits);
    if (!hit) continue;
    const when = r[1] instanceof Date ? r[1].toISOString() : String(r[1] || '');
    const status = String(r[C_STATUS - 1] || '');
    out.push({
      number: num, date: when, plate: String(r[2] || ''), make_model: String(r[3] || ''),
      desc: String(r[5] || ''), customer: String(r[IMP_COL.customer - 1] || ''), phone: String(r[IMP_COL.phone - 1] || ''),
      total: Number(r[IMP_COL.total - 1]) || 0, pay: String(r[IMP_COL.pay - 1] || ''), notes: String(r[10] || ''),
      status: status, cancelled: status === ST_CANCELLED
    });
  }
  return { rows: out };
}

// ---------- سحب الفواتير السابقة إلى أرشيف نظام الإيواء ----------
function impArchiveDate_(v) {
  if (v instanceof Date) return isNaN(v) ? '' : v.toISOString();
  const m = String(v || '').trim().match(/^(\d{4})[-\/](\d{1,2})[-\/](\d{1,2})(?:[ T]+(\d{1,2}):(\d{2}))?/);
  if (!m) return '';
  const p = function (x) { return ('0' + (x || '0')).slice(-2); };
  return m[1] + '-' + p(m[2]) + '-' + p(m[3]) + 'T' + p(m[4] || '0') + ':' + p(m[5] || '0') + ':00+03:00';
}
function impArchiveText_(v) { return v === null || v === undefined || v === 0 ? '' : String(v).trim(); }
function impArchivePhone_(v) {           // الجدول يحذف الصفر الأول من الجوال
  const t = impArchiveText_(v);
  return /^5\d{8}$/.test(t) ? '0' + t : t;
}

function syncImpoundArchive_(b) {
  const token = String(b.token || '');
  requireAuth_(token, false);
  const me = impRpc_('imp_session', { p_token: token });
  if (me.role !== 'manager') throw new Error('سحب الفواتير للمدير فقط');

  const ss = SpreadsheetApp.getActiveSpreadsheet();
  const sheet = function (name) {
    const sh = ss.getSheetByName(name);
    if (!sh) throw new Error('لم أجد ورقة «' + name + '»');
    return sh.getDataRange().getValues();
  };
  const cfg = {};
  sheet('الإعدادات').forEach(function (r) { cfg[String(r[0]).trim()] = impArchiveText_(r[1]); });
  const org = { name: cfg['اسم المنشأة'], address: cfg['العنوان'], pobox: cfg['صندوق البريد'], cr: cfg['السجل التجاري'],
                phone: impArchivePhone_(cfg['الجوال']), bank: cfg['اسم البنك'], bank_name: cfg['اسم الحساب'],
                iban: cfg['الآيبان'], preparer: cfg['معد الفاتورة'] };

  const items = {};
  sheet('بنود الفواتير').slice(1).forEach(function (r) {
    const n = String(r[0] || '').trim();
    if (n) (items[n] = items[n] || []).push({ desc: impArchiveText_(r[1]), amount: Number(r[2]) || 0 });
  });

  const rows = sheet(SH_INVOICES).slice(1).filter(function (r) { return String(r[0] || '').trim(); }).map(function (r) {
    const n = String(r[0]).trim();
    const dead = r.slice(C_STATUS - 1).some(function (x) { return String(x).trim() === ST_CANCELLED; });
    return {
      number: n, at: impArchiveDate_(r[1]), plate: impArchiveText_(r[2]), make_model: impArchiveText_(r[3]),
      model_year: impArchiveText_(r[4]), origin: impArchiveText_(r[5]),
      customer_name: impArchiveText_(r[IMP_COL.customer - 1]), customer_phone: impArchivePhone_(r[IMP_COL.phone - 1]),
      total: Number(r[IMP_COL.total - 1]) || 0, pay: impArchiveText_(r[IMP_COL.pay - 1]), notes: impArchiveText_(r[10]),
      issued_by: impArchiveText_(r[12]), cancelled: dead, cancel_reason: dead ? impArchiveText_(r[C_REASON - 1]) : '',
      items: items[n] || []
    };
  });

  let saved = 0, last = {};
  for (let i = 0; i < rows.length || i === 0; i += 400) {
    last = impRpc_('imp_nq_import', { p_token: token, p_rows: rows.slice(i, i + 400), p_org: i === 0 ? org : null });
    saved += last.saved;
  }
  return { saved: saved, total: last.total };
}
