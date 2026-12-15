// دالة الخادم لصور نظام الإيواء (مخزن impound الخاص)
// - upload: تعطي روابط رفع مؤقتة لصور جديدة
// - view:   تعطي روابط عرض مؤقتة (ساعة) للصور (لا تُعطى للاستقبال)
// - handover_read: تقرأ صورة نموذج «تسليم مركبة» بالذكاء الاصطناعي (Claude) وتحفظ ما قرأته
//                  عبر imp_handover_save، فيقارن الخادم لوحة النموذج بلوحة المركبة.
//                  يحتاج السر ANTHROPIC_API_KEY في Edge Functions → Secrets.
// كل طلب يتحقق أولاً من جلسة المستخدم وصلاحيته عبر imp_session.
// النشر: Supabase → Edge Functions → Deploy a new function → Via Editor
//        الاسم impound-files، والصق هذا الملف، وأوقف خيار "Verify JWT".
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import Anthropic from "npm:@anthropic-ai/sdk";

const BUCKET = "impound";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  let body: { token?: string; action?: string; count?: number; paths?: string[]; vehicle?: number; path?: string };
  try { body = await req.json(); } catch { return json({ error: "bad json" }, 400); }

  const { data: me, error: authErr } = await admin.rpc("imp_session", { p_token: body.token ?? "" });
  if (authErr || !me) return json({ error: authErr?.message || "SESSION_EXPIRED" }, 401);

  if (body.action === "upload") {
    const n = Math.min(Math.max(Number(body.count) || 1, 1), 30);
    const d = new Date();
    const prefix = `v/${d.getUTCFullYear()}/${String(d.getUTCMonth() + 1).padStart(2, "0")}`;
    const out = [];
    for (let i = 0; i < n; i++) {
      const path = `${prefix}/${crypto.randomUUID()}.jpg`;
      const { data, error } = await admin.storage.from(BUCKET).createSignedUploadUrl(path);
      if (error) return json({ error: error.message }, 500);
      out.push({ path, url: data.signedUrl });
    }
    return json({ uploads: out });
  }

  if (body.action === "view") {
    // الاستقبال يطّلع على بيانات المركبات الموجودة فقط، بدون صور
    if ((me as { role?: string }).role === "reception") return json({ error: "NOT_ALLOWED" }, 403);
    const paths = (body.paths ?? []).filter((p) => typeof p === "string" && p.startsWith("v/")).slice(0, 100);
    if (!paths.length) return json({ urls: {} });
    const { data, error } = await admin.storage.from(BUCKET).createSignedUrls(paths, 3600);
    if (error) return json({ error: error.message }, 500);
    const urls: Record<string, string> = {};
    for (const r of data ?? []) if (r.signedUrl && r.path) urls[r.path] = r.signedUrl;
    return json({ urls });
  }

  if (body.action === "handover_read") {
    const role = (me as { role?: string }).role;
    if (role !== "reception" && role !== "manager") return json({ error: "NOT_ALLOWED" }, 403);
    const path = String(body.path ?? "");
    const vehicle = Number(body.vehicle);
    if (!path.startsWith("v/") || !vehicle) return json({ error: "bad request" }, 400);

    let extracted: Record<string, unknown>;
    try {
      extracted = await readHandoverForm(path);
    } catch (e) {
      // تعذّرت القراءة: يُحفظ النموذج «غير مقروء» ويحتاج صورة أوضح أو اعتماد المدير
      extracted = { error: String((e as Error)?.message ?? e).slice(0, 300) };
    }
    const { data, error } = await admin.rpc("imp_handover_save", {
      p_token: body.token ?? "", p_vehicle: vehicle, p_path: path, p_extracted: extracted,
    });
    if (error) return json({ error: error.message }, 400);
    return json({ form: data });
  }

  return json({ error: "unknown action" }, 400);
});

// ---------- قراءة نموذج «تسليم مركبة» ----------
const HANDOVER_SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["is_handover_form", "plate_letters", "plate_digits", "case_no", "doc_no", "doc_date", "issuer",
             "vehicle_type", "make_model", "model_year", "color", "owner_name", "accused_name", "id_number", "notes"],
  properties: {
    is_handover_form: { type: "boolean", description: "هل الصورة نموذج تسليم/إطلاق مركبة رسمي" },
    plate_letters: { type: "string", description: "حروف اللوحة العربية كما في خانة «الأحرف»، مفصولة بمسافات. فارغ إذا لم تُقرأ" },
    plate_digits: { type: "string", description: "أرقام اللوحة كما في خانة «الأرقام» بأرقام إنجليزية. فارغ إذا لم تُقرأ" },
    case_no: { type: "string" },
    doc_no: { type: "string", description: "رقم الخطاب/النموذج" },
    doc_date: { type: "string", description: "التاريخ كما هو مكتوب" },
    issuer: { type: "string", description: "الجهة المصدرة" },
    vehicle_type: { type: "string", description: "نوع السيارة: خاصة، نقل، أجرة…" },
    make_model: { type: "string", description: "الطراز/الماركة" },
    model_year: { type: "string" },
    color: { type: "string" },
    owner_name: { type: "string", description: "مالك المركبة" },
    accused_name: { type: "string", description: "المتهم أو المستلم" },
    id_number: { type: "string", description: "رقم الهوية" },
    notes: { type: "string", description: "أي شك في القراءة، مثل حرف غير واضح أو كشط أو تعديل باليد" },
  },
};

const HANDOVER_PROMPT = `هذه صورة مستند يقدّمه عميل لاستلام مركبة من حجز المركبات، والمتوقع أن يكون نموذج «تسليم مركبة» أو «إطلاق مركبة» صادراً من جهة حكومية سعودية.
اقرأ البيانات كما هي مكتوبة في المستند، ولا تخمّن. إذا كانت خانة غير واضحة أو غير موجودة فاتركها فارغة واذكر السبب في notes.
- plate_letters: حروف اللوحة العربية فقط من خانة «الأحرف»، بالترتيب الذي تُقرأ به من اليمين إلى اليسار، بينها مسافات (مثل: ر م ط). إن كانت اللوحة مكتوبة بالحروف الإنجليزية فاكتبها كما هي.
- plate_digits: أرقام اللوحة من خانة «الأرقام» بالأرقام الإنجليزية (٢٣٣٢ تُكتب 2332).
- حوّل كل الأرقام الهندية إلى أرقام إنجليزية في كل الخانات.
- is_handover_form: false إذا لم يكن المستند نموذج تسليم أو إطلاق مركبة.`;

async function readHandoverForm(path: string): Promise<Record<string, unknown>> {
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) throw new Error("القراءة الآلية غير مفعّلة (ANTHROPIC_API_KEY)");
  const { data: file, error } = await admin.storage.from(BUCKET).download(path);
  if (error || !file) throw new Error(error?.message || "الصورة غير موجودة");
  const bytes = new Uint8Array(await file.arrayBuffer());
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  const b64 = btoa(bin);

  const client = new Anthropic({ apiKey: key });
  const msg = await client.beta.messages.create({
    model: "claude-opus-5-5",
    max_tokens: 4000,
    betas: ["server-side-fallback-2026-07-01"],
    fallbacks: "default",
    output_config: { effort: "medium", format: { type: "json_schema", schema: HANDOVER_SCHEMA } },
    messages: [{
      role: "user",
      content: [
        { type: "image", source: { type: "base64", media_type: "image/jpeg", data: b64 } },
        { type: "text", text: HANDOVER_PROMPT },
      ],
    }],
  // deno-lint-ignore no-explicit-any
  } as any);
  if (msg.stop_reason === "refusal") throw new Error("رُفضت القراءة");
  const text = msg.content.map((b: { type: string; text?: string }) => (b.type === "text" ? b.text : "")).join("");
  const out = JSON.parse(text) as Record<string, unknown>;
  out.model = msg.model;
  return out;
}
