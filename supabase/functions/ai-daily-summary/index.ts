// =====================================================================
// Supabase Edge Function：ai-daily-summary  ·  FEEDO AI 營運主管（每日／每週摘要）
//
// 由 Apps Script 在微碧報表匯入成功後呼叫（約隔日上午 10:30），或老闆在 ERP 手動按。
// 做什麼：
//   1. 驗身分：Header x-ai-service-token 必須等於 secret AI_SERVICE_TOKEN（Apps Script 用），
//      或帶老闆的 JWT（ERP 手動重跑）
//   2. 用 service_role 讀 ai_context_bundle('daily')、ai_daily_facts、ai_alerts_pending、
//      （週一多讀 ai_weekly_facts）—— 全部唯讀
//   3. 把事實 JSON 交給模型寫摘要（不開工具；數字只能來自這份 JSON）
//   4. 驗證摘要裡的數字都出現在事實裡；寫 ai.reports(kind=daily／weekly)
//   5. 回 {ok, summary, verified}；寄信由 Apps Script 用 Gmail 做
//
// Secrets：ANTHROPIC_API_KEY、AI_SERVICE_TOKEN（自己產生的長隨機字串）、
//          選填 AI_MODEL（預設 claude-opus-5）、AI_EFFORT（預設 medium）
//          SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY / SUPABASE_ANON_KEY 自動注入
// 部署：Dashboard → Edge Functions → Deploy → 名稱 ai-daily-summary → 貼上。
//       這支要把「Verify JWT」**關掉**（Apps Script 沒有使用者 JWT，用 service token 驗）。
// =====================================================================

import { createClient } from "npm:@supabase/supabase-js@2";
import Anthropic from "npm:@anthropic-ai/sdk";

const MODEL  = Deno.env.get("AI_MODEL")  || "claude-opus-5";
const EFFORT = (Deno.env.get("AI_EFFORT") || "medium") as "low" | "medium" | "high";
const SERVICE_TOKEN = Deno.env.get("AI_SERVICE_TOKEN") || "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY  = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON_KEY     = Deno.env.get("SUPABASE_ANON_KEY")!;
const PRICE: Record<string, { inp: number; out: number; cw: number; cr: number }> = {
  "claude-opus-5": { inp: 5, out: 25, cw: 6.25, cr: 0.5 }, "claude-sonnet-5": { inp: 2, out: 10, cw: 2.5, cr: 0.2 }, "claude-haiku-4-5": { inp: 1, out: 5, cw: 1.25, cr: 0.1 },
};
const ALLOW = new Set(["https://erp.feedomuseum.com", "http://localhost:8126", "http://127.0.0.1:8126"]);
const cors = (o: string | null) => ({
  "Access-Control-Allow-Origin": o && ALLOW.has(o) ? o : "https://erp.feedomuseum.com",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-ai-service-token",
  "Access-Control-Allow-Methods": "POST, OPTIONS", "Vary": "Origin",
});

function collectNumbers(v: unknown, out: number[]) {
  if (typeof v === "number") out.push(v);
  else if (typeof v === "string") { const n = Number(v); if (v.trim() !== "" && !isNaN(n)) out.push(n); }
  else if (Array.isArray(v)) v.forEach((x) => collectNumbers(x, out));
  else if (v && typeof v === "object") Object.values(v).forEach((x) => collectNumbers(x, out));
}
function verify(text: string, nums: number[]) {
  const tokens = text.replace(/〔[^〕]*〕/g, "").match(/\d[\d,]*\.?\d*/g) || [];
  const unverified: string[] = []; let checked = 0;
  for (const t of tokens) {
    const raw = t.replace(/,/g, ""); if (/^\d{4}$/.test(raw) && +raw >= 2020 && +raw <= 2100) continue; if (/^\d{1,2}$/.test(raw)) continue;
    const n = Number(raw); if (isNaN(n)) continue; checked++;
    const tol = Math.max(0.5, Math.abs(n) * 0.006);
    const ok = nums.some((v) => Math.abs(v - n) <= tol) || nums.some((v) => Math.abs(Math.round(v / 1000) - n) <= 0.5) || nums.some((v) => Math.abs(Math.round(v / 10000) - n) <= 0.5);
    if (!ok) unverified.push(t);
  }
  return { checked, unverified: [...new Set(unverified)].slice(0, 20) };
}
async function sha256(s: string) {
  const b = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  const C = cors(req.headers.get("origin"));
  if (req.method === "OPTIONS") return new Response("ok", { headers: C });
  if (req.method !== "POST") return new Response("POST only", { status: 405, headers: C });
  const J = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...C, "content-type": "application/json" } });

  // 身分：service token（排程）或 owner JWT（手動）
  let authorized = false;
  const st = req.headers.get("x-ai-service-token");
  if (SERVICE_TOKEN && st && st === SERVICE_TOKEN) authorized = true;
  const auth = req.headers.get("authorization") || "";
  if (!authorized && auth.startsWith("Bearer ")) {
    const userDb = createClient(SUPABASE_URL, ANON_KEY, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
    const { error } = await userDb.rpc("ai_rules_list", { p_all: false });   // owner only，非 owner 會 42501
    authorized = !error;
  }
  if (!authorized) return J({ error: "unauthorized" }, 401);

  let body: { date?: string; force?: boolean } = {};
  try { body = await req.json(); } catch { /* 空 body 也可以 */ }

  const db = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
  const rpc = async (fn: string, args: Record<string, unknown> = {}) => {
    const { data, error } = await db.rpc(fn, args);
    if (error) throw new Error(`${fn}: ${error.message}`);
    return data;
  };

  const ctx = await rpc("ai_context_bundle", { p_scope: "daily" });
  const daily = await rpc("ai_daily_facts", { p_date: body.date ?? null });
  const alerts = await rpc("ai_alerts_pending", {});
  const d = String(daily.date);
  const isMonday = new Date(d + "T00:00:00+08:00").getDay() === 1 || new Date().getDay() === 1;
  const weekly = isMonday ? await rpc("ai_weekly_facts", { p_week_start: null }) : null;

  // 同一天已經做過就不重做（除非 force）
  if (!body.force) {
    const prev = await rpc("ai_report_list", { p_kind: "daily", p_limit: 3 }).catch(() => []);
    const dup = (prev as Array<{ period_to: string; status: string }>).find((r) => String(r.period_to) === d && r.status === "ok");
    if (dup) return J({ ok: true, skipped: "already_done", date: d });
  }

  const facts = { daily, alerts, weekly, freshness: ctx.freshness, reserve: ctx.reserve };
  const nums: number[] = []; collectNumbers(facts, nums);
  const rules = ((ctx.rules as Array<{ title: string; body: string }>) || []).map((r) => `【${r.title}】${r.body}`).join("\n");
  const knowledge = ((ctx.knowledge as Array<{ topic: string; body: string }>) || []).map((k) => `- ${k.topic}：${k.body}`).join("\n");

  const system = `你是 FEEDO 的 AI 營運主管，每天早上給創辦人一份營運摘要。繁體中文、短句、不客套。
只能使用使用者訊息裡的 JSON 數字；JSON 裡沒有的數字一律不得出現。金額是 null 就不要提。
格式（固定）：
### 昨日
- 營收／單數／杯數，與近四週同星期平均比較（高或低幾 %），各附來源 〔daily_facts · 日期〕
- 前三名品項、周邊件數
### 異常與提醒
- 對帳、匯入、負庫存、該叫貨；沒有就寫「無」
- 準備金一行：用 reserve.verdict（insufficient_data 就寫「尚無現金資料，準備金算不出來」）
### 本月至今
- 營收、天數、日均
${weekly ? "### 上週\n- 上週合計與前四週週均的比較、前三名品項、物料成本與損耗\n" : ""}### 今天建議看一件事
- 一句話，附要驗證的數字與日期
全部不超過 14 行。最後一行：資料截至 ${ctx.freshness?.last_pos_day}；物料成本與損益 ${ctx.freshness?.cost_complete_from} 起完整。

## 憲章（節錄）
${rules}
## 營運常識
${knowledge}`;

  const client = new Anthropic();
  const started = Date.now();
  try {
    const msg = await client.messages.create({
      model: MODEL, max_tokens: 3000, output_config: { effort: EFFORT },
      system: [{ type: "text", text: system, cache_control: { type: "ephemeral" } }],
      messages: [{ role: "user", content: `事實 JSON（${d}）：\n${JSON.stringify(facts)}` }],
    });
    const text = msg.content.filter((b): b is Anthropic.TextBlock => b.type === "text").map((b) => b.text).join("\n").trim();
    const verified = verify(text, nums);
    const u = msg.usage as unknown as Record<string, number>; const p = PRICE[MODEL];
    const usd = p ? +(((u.input_tokens || 0) * p.inp + (u.output_tokens || 0) * p.out + (u.cache_creation_input_tokens || 0) * p.cw + (u.cache_read_input_tokens || 0) * p.cr) / 1e6).toFixed(5) : null;
    const saved = await rpc("ai_report_save", { p_row: {
      kind: weekly ? "weekly" : "daily", period_from: weekly ? weekly.week_start : d, period_to: d,
      input_hash: await sha256(JSON.stringify(facts)), input: facts, output: { text },
      summary: text, verified, model: MODEL, tokens_in: (u.input_tokens || 0) + (u.cache_creation_input_tokens || 0) + (u.cache_read_input_tokens || 0),
      tokens_out: u.output_tokens || 0, cost_usd: usd, status: msg.stop_reason === "refusal" ? "failed" : "ok",
      error: msg.stop_reason === "refusal" ? "refusal" : null,
    } });
    if (weekly) {
      await rpc("ai_report_save", { p_row: { kind: "daily", period_from: d, period_to: d, summary: text, output: { see: saved?.id }, verified, model: MODEL, status: "ok" } }).catch(() => null);
    }
    return J({ ok: true, date: d, kind: weekly ? "weekly" : "daily", summary: text, verified, cost_usd: usd, ms: Date.now() - started, report_id: saved?.id ?? null });
  } catch (e) {
    await rpc("ai_report_save", { p_row: { kind: "daily", period_from: d, period_to: d, summary: "", status: "failed", error: String(e), model: MODEL } }).catch(() => null);
    return J({ ok: false, error: e instanceof Anthropic.APIError ? `model ${e.status}: ${e.message}` : String(e) }, 500);
  }
});
