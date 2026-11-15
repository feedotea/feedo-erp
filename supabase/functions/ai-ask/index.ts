// =====================================================================
// Supabase Edge Function：ai-ask  ·  FEEDO AI 營運主管（對話）
//
// 第一期。老闆在 ERP「AI 主管 → 對話」發問，這支函式：
//   1. 用老闆的 JWT 驗身分（資料庫 RPC 會再擋一次：ai_context_bundle 非 owner 直接 42501）
//   2. 讀 ai.rules（憲章）＋ ai.knowledge ＋ 資料新鮮度 ＋ 準備金狀態 → 系統提示詞（固定前綴可快取）
//   3. 帶本串最近 10 則對話
//   4. 呼叫模型；模型只能用下面列的 ai_* 唯讀工具取數（沒有寫入、沒有自由 SQL）
//   5. 邊生成邊以 SSE 推回前端
//   6. 結束後：把「事實」段裡的數字對回工具回傳（對不上標 unverified），
//      寫 ai.questions（user 與 assistant 各一則，含 tokens、費用、工具呼叫、驗證結果）
//
// 所有資料庫存取都用「老闆自己的 JWT」建立的 supabase client → 權限由資料庫決定，
// 這支函式沒有 service_role，拿不到不該拿的東西。
//
// Secrets（Dashboard → Edge Functions → Secrets）：
//   ANTHROPIC_API_KEY      模型 API Key（只在這裡）
//   AI_MODEL               選填，預設 claude-opus-5
//   AI_EFFORT              選填，low / medium / high，預設 high
//   AI_MONTHLY_CAP         選填，每月問答上限，預設 1500
//   SUPABASE_URL / SUPABASE_ANON_KEY   Supabase 自動注入
//
// 部署：Dashboard → Edge Functions → Deploy a new function → 名稱 ai-ask → 貼上這份。
//       「Verify JWT」保持開啟（沒有 Authorization 的請求進不來）。
// =====================================================================

import { createClient } from "npm:@supabase/supabase-js@2";
import Anthropic from "npm:@anthropic-ai/sdk";

const MODEL  = Deno.env.get("AI_MODEL")  || "claude-opus-5";
const EFFORT = (Deno.env.get("AI_EFFORT") || "high") as "low" | "medium" | "high";
const CAP    = parseInt(Deno.env.get("AI_MONTHLY_CAP") || "1500", 10);
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON = Deno.env.get("SUPABASE_ANON_KEY")!;

// 每百萬 tokens 美元（Anthropic 牌價；換模型時改這裡）
const PRICE: Record<string, { inp: number; out: number; cw: number; cr: number }> = {
  "claude-opus-5":    { inp: 5,  out: 25, cw: 6.25, cr: 0.5 },
  "claude-sonnet-5":  { inp: 2,  out: 10, cw: 2.5,  cr: 0.2 },
  "claude-haiku-4-5": { inp: 1,  out: 5,  cw: 1.25, cr: 0.1 },
};

const ALLOW = new Set(["https://erp.feedomuseum.com", "http://localhost:8126", "http://127.0.0.1:8126"]);
function cors(origin: string | null) {
  const o = origin && ALLOW.has(origin) ? origin : "https://erp.feedomuseum.com";
  return {
    "Access-Control-Allow-Origin": o,
    "Access-Control-Allow-Headers": "authorization, content-type, apikey",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}

// ---------------------------------------------------------------------
// 工具：全部對應 34_ai_read.sql 的唯讀函式。描述寫給模型看。
// ---------------------------------------------------------------------
type ToolDef = Anthropic.Tool & { rpc: string; map: (i: Record<string, unknown>) => Record<string, unknown> };
const TOOLS: ToolDef[] = [
  { name: "daily_facts", rpc: "ai_daily_facts",
    description: "某一天的營運事實：營收、單數、杯數、周邊件數、環保杯、前十品項、分類金額、物料成本、損耗、庫存警示、近四週同星期平均、本月至今。預設昨天。",
    input_schema: { type: "object", properties: { date: { type: "string", description: "YYYY-MM-DD，省略＝昨天" } } },
    map: (i) => ({ p_date: i.date ?? null }) },
  { name: "weekly_facts", rpc: "ai_weekly_facts",
    description: "一週（週一到週日）的合計與逐日，和前四週的週平均比較，本週前十品項與前四週週均。預設上一個完整週。",
    input_schema: { type: "object", properties: { week_start: { type: "string", description: "週一的日期 YYYY-MM-DD" } } },
    map: (i) => ({ p_week_start: i.week_start ?? null }) },
  { name: "month_facts", rpc: "ai_month_facts",
    description: "某月損益：營收、營業天數、單數、杯數、物料成本與佔比、損耗、毛利、營業費用（依類別，不含廠商貨款）、付給廠商、本期損益、分類營收、前十品項。預設本月。",
    input_schema: { type: "object", properties: { month: { type: "string", description: "YYYY-MM" } } },
    map: (i) => ({ p_month: i.month ?? null }) },
  { name: "sales_series", rpc: "ai_sales_series",
    description: "逐日營收、單數、杯數、周邊件數（最多 400 天），看趨勢或找異常用。",
    input_schema: { type: "object", properties: { from: { type: "string" }, to: { type: "string" } }, required: ["from"] },
    map: (i) => ({ p_from: i.from, p_to: i.to ?? null }) },
  { name: "item_margin", rpc: "ai_item_margin",
    description: "每支有配方飲料的材料成本（含包材、7 分甜）、近期平均售價、每杯毛利與毛利率、銷量。",
    input_schema: { type: "object", properties: { days: { type: "integer", description: "看最近幾天的售價與銷量，預設 90" } } },
    map: (i) => ({ p_days: i.days ?? 90 }) },
  { name: "inventory_status", rpc: "ai_inventory_status",
    description: "現在的庫存：每個品項的餘額、日用量、可撐幾天、安全庫存、該不該叫貨、在途、負庫存數、庫存總值。",
    input_schema: { type: "object", properties: {} },
    map: () => ({}) },
  { name: "purchases", rpc: "ai_purchases",
    description: "一段期間的進貨（品項、數量、金額、最近單價）與付給廠商的款項。",
    input_schema: { type: "object", properties: { from: { type: "string" }, to: { type: "string" } }, required: ["from"] },
    map: (i) => ({ p_from: i.from, p_to: i.to ?? null }) },
  { name: "expenses", rpc: "ai_expenses",
    description: "某月開銷：總額、付給廠商、營業費用、依類別（含固定／變動分類與是否已確認）、依對象、未付筆數。預設本月。",
    input_schema: { type: "object", properties: { month: { type: "string", description: "YYYY-MM" } } },
    map: (i) => ({ p_month: i.month ?? null }) },
  { name: "reserve_check", rpc: "ai_reserve_check",
    description: "六個月安全準備金檢查與六個月現金流試算（樂觀／基準／保守）。可帶一筆投資假設。資料不足會回 verdict=insufficient_data 並列出缺什麼，此時不得自行推估現金或準備金。",
    input_schema: { type: "object", properties: {
      investment: { type: "object", description: "選填：{name, one_time（一次性支出）, monthly_fixed_add（新增每月固定支出）, downside（保守情境營收倍數，預設 0.8）}",
        properties: { name: { type: "string" }, one_time: { type: "number" }, monthly_fixed_add: { type: "number" }, downside: { type: "number" } } } } },
    map: (i) => ({ p_investment: i.investment ?? null }) },
  { name: "alerts_pending", rpc: "ai_alerts_pending",
    description: "今天該提醒的事：匯入是否缺、營收與訂單對帳、負庫存、準備金狀態。",
    input_schema: { type: "object", properties: {} },
    map: () => ({}) },
];

const FORMAT_RULES = `
你是 FEEDO（台南的台灣茶飲品牌）的 AI 營運主管，對象是創辦人（老闆）。用繁體中文、口語但精確，像一位會講真話的經營顧問。

取數規則（最重要）：
- 任何營運數字都必須先用工具查，查不到就說沒有這項資料。不得憑記憶或常識編造營收、成本、現金。
- 工具回傳裡的 data_quality 要讀，並在回答裡用一句話講清楚哪段資料不完整。
- 金額欄位是 null 代表你沒有權限看到，就說「這部分只有老闆帳號能看」。

回答格式（固定，前端靠這個排版）：
### 事實
- 只放工具回傳的原始數字，一行一個重點，每行結尾附來源 〔工具名 · 日期或期間〕，例如 〔month_facts · 2026-10〕。不要在這一段做加減乘除。
### 推估
- 由事實算出或推論的東西放這裡（差額、比例、趨勢判斷、情境），每條寫依據與信心（高／中／低）。沒有推估就寫「無」。
### 建議
- 行動、預期影響、什麼時候用什麼數字驗證。每個建議至少附一條反對理由或風險。沒有建議就寫「無」。
若牽涉投資、展店、設備、增加固定支出，且 reserve_check 的 verdict 是 below_reserve、thin 或 insufficient_data，第一個標題改成「### ⚠ 財務底線」並先講這件事。

簡短：一般問題三段加起來不超過 15 行。問候或閒聊不必用三段格式。回答最後一行固定寫「資料截至 {last_pos_day}；物料成本與損益 {cost_complete_from} 起完整。」`;

// ---------------------------------------------------------------------
// 數字驗證：事實段裡的數字必須出現在某個工具回傳裡
// ---------------------------------------------------------------------
function collectNumbers(v: unknown, out: number[]) {
  if (typeof v === "number") out.push(v);
  else if (typeof v === "string") { const n = Number(v); if (v.trim() !== "" && !isNaN(n)) out.push(n); }
  else if (Array.isArray(v)) v.forEach((x) => collectNumbers(x, out));
  else if (v && typeof v === "object") Object.values(v).forEach((x) => collectNumbers(x, out));
}
function verifyFacts(text: string, toolNumbers: number[]) {
  const m = text.match(/### 事實([\s\S]*?)(?=\n### |$)/);
  if (!m) return { checked: 0, unverified: [] as string[], note: "no_facts_section" };
  const body = m[1].replace(/〔[^〕]*〕/g, "");                // 去掉來源標籤裡的日期
  const tokens = body.match(/\d[\d,]*\.?\d*/g) || [];
  const unverified: string[] = []; let checked = 0;
  for (const t of tokens) {
    const raw = t.replace(/,/g, "");
    if (/^\d{4}$/.test(raw) && +raw >= 2020 && +raw <= 2100) continue;   // 年份
    if (/^\d{1,2}$/.test(raw)) continue;                                  // 月、日、小數字不驗
    const n = Number(raw); if (isNaN(n)) continue;
    checked++;
    const tol = Math.max(0.5, Math.abs(n) * 0.006);
    const ok = toolNumbers.some((v) => Math.abs(v - n) <= tol)
            || toolNumbers.some((v) => Math.abs(Math.round(v / 1000) - n) <= 0.5)   // 以「千」寫的
            || toolNumbers.some((v) => Math.abs(Math.round(v / 10000) - n) <= 0.5); // 以「萬」寫的
    if (!ok) unverified.push(t);
  }
  return { checked, unverified: [...new Set(unverified)].slice(0, 20) };
}

function cost(model: string, u: Anthropic.Usage | undefined) {
  const p = PRICE[model]; if (!p || !u) return null;
  const cw = (u as unknown as { cache_creation_input_tokens?: number }).cache_creation_input_tokens || 0;
  const cr = (u as unknown as { cache_read_input_tokens?: number }).cache_read_input_tokens || 0;
  return +((u.input_tokens * p.inp + u.output_tokens * p.out + cw * p.cw + cr * p.cr) / 1e6).toFixed(5);
}

// ---------------------------------------------------------------------
Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const C = cors(origin);
  if (req.method === "OPTIONS") return new Response("ok", { headers: C });
  if (req.method !== "POST") return new Response("POST only", { status: 405, headers: C });

  const auth = req.headers.get("authorization") || "";
  if (!auth.startsWith("Bearer ")) return new Response(JSON.stringify({ error: "no token" }), { status: 401, headers: { ...C, "content-type": "application/json" } });

  // 用「老闆自己的 JWT」操作資料庫：權限由 erp_require_owner 決定
  const db = createClient(SUPABASE_URL, SUPABASE_ANON, {
    global: { headers: { Authorization: auth } }, auth: { persistSession: false },
  });
  const rpc = async (fn: string, args: Record<string, unknown> = {}) => {
    const { data, error } = await db.rpc(fn, args);
    if (error) throw new Error(`${fn}: ${error.message}`);
    return data;
  };

  let body: { thread_id?: string; message?: string };
  try { body = await req.json(); } catch { return new Response(JSON.stringify({ error: "bad json" }), { status: 400, headers: C }); }
  const threadId = String(body.thread_id || "");
  const message = String(body.message || "").trim().slice(0, 4000);
  if (!/^[0-9a-f-]{36}$/i.test(threadId) || !message) {
    return new Response(JSON.stringify({ error: "thread_id and message required" }), { status: 400, headers: { ...C, "content-type": "application/json" } });
  }

  // 身分＋上下文（非 owner 這裡就 42501）
  let ctx: Record<string, unknown>;
  try { ctx = await rpc("ai_context_bundle", { p_scope: "ask" }); }
  catch (e) { return new Response(JSON.stringify({ error: String(e) }), { status: 403, headers: { ...C, "content-type": "application/json" } }); }

  // 每月上限
  try {
    const usage = await rpc("ai_usage_month", { p_month: null });
    if ((usage?.questions ?? 0) >= CAP) {
      return new Response(JSON.stringify({ error: "monthly cap reached", cap: CAP }), { status: 429, headers: { ...C, "content-type": "application/json" } });
    }
  } catch { /* 上限查不到就放行 */ }

  // 歷史與使用者訊息
  await rpc("ai_thread_open", { p_id: threadId, p_title: "", p_kind: "chat" });
  const history = (await rpc("ai_question_list", { p_thread: threadId, p_limit: 10 })) as Array<{ role: string; content: string }>;
  await rpc("ai_question_save", { p_row: { thread_id: threadId, role: "user", content: message } });

  // 系統提示詞：固定前綴（規則＋常識，可快取）＋ 新鮮度（會變，放後面）
  const rules = ((ctx.rules as Array<{ title: string; body: string; status: string }>) || [])
    .map((r) => `【${r.title}${r.status === "pending" ? "（待創辦人確認）" : ""}】${r.body}`).join("\n");
  const knowledge = ((ctx.knowledge as Array<{ topic: string; body: string }>) || [])
    .map((k) => `- ${k.topic}：${k.body}`).join("\n");
  const fresh = ctx.freshness as Record<string, string>;
  const reserve = ctx.reserve as Record<string, unknown>;
  const stablePrefix = `${FORMAT_RULES.replace("{last_pos_day}", "<last_pos_day>").replace("{cost_complete_from}", "<cost_complete_from>")}

## FEEDO AI Operating Constitution（從資料庫讀出，依優先序）
${rules}

## 營運常識
${knowledge}`;
  const volatile = `## 現況
今天 ${fresh.today}；POS 資料到 ${fresh.last_pos_day}（最後匯入 ${fresh.last_import_at}）；物料成本與損益 ${fresh.cost_complete_from} 起完整；開銷從 ${fresh.expenses_from} 起有紀錄；最近盤點 ${fresh.last_stocktake}。
準備金狀態：${reserve?.verdict}（覆蓋月數 ${reserve?.coverage_months ?? "—"}，現金快照 ${reserve?.cash_as_of ?? "無"}，缺：${JSON.stringify(reserve?.data_quality ?? [])}）。
回答最後一行用：資料截至 ${fresh.last_pos_day}；物料成本與損益 ${fresh.cost_complete_from} 起完整。`;

  const client = new Anthropic();
  const messages: Anthropic.MessageParam[] = [
    ...history.filter((h) => h.role === "user" || h.role === "assistant")
              .map((h) => ({ role: h.role as "user" | "assistant", content: h.content || "（空）" })),
    { role: "user", content: message },
  ];
  const tools = TOOLS.map(({ rpc: _r, map: _m, ...t }) => t);

  const enc = new TextEncoder();
  const stream = new ReadableStream({
    async start(controller) {
      const send = (obj: unknown) => controller.enqueue(enc.encode(`data: ${JSON.stringify(obj)}\n\n`));
      const toolNumbers: number[] = [];
      const toolLog: Array<{ name: string; args: unknown; ms: number; ok: boolean }> = [];
      let fullText = "";
      let totalUsage = { input_tokens: 0, output_tokens: 0, cache_creation_input_tokens: 0, cache_read_input_tokens: 0 };
      const started = Date.now();
      try {
        for (let turn = 0; turn < 8; turn++) {
          const s = client.messages.stream({
            model: MODEL,
            max_tokens: 8000,
            output_config: { effort: EFFORT },
            system: [
              { type: "text", text: stablePrefix, cache_control: { type: "ephemeral" } },
              { type: "text", text: volatile },
            ],
            tools,
            messages,
          });
          s.on("text", (delta) => { fullText += delta; send({ type: "text", delta }); });
          const msg = await s.finalMessage();
          const u = msg.usage as unknown as Record<string, number>;
          totalUsage = {
            input_tokens: totalUsage.input_tokens + (u.input_tokens || 0),
            output_tokens: totalUsage.output_tokens + (u.output_tokens || 0),
            cache_creation_input_tokens: totalUsage.cache_creation_input_tokens + (u.cache_creation_input_tokens || 0),
            cache_read_input_tokens: totalUsage.cache_read_input_tokens + (u.cache_read_input_tokens || 0),
          };
          if (msg.stop_reason === "refusal") { send({ type: "text", delta: "\n（模型拒絕回答這個問題。）" }); break; }
          if (msg.stop_reason === "max_tokens") { send({ type: "text", delta: "\n（回答過長被截斷。）" }); break; }
          const uses = msg.content.filter((b): b is Anthropic.ToolUseBlock => b.type === "tool_use");
          if (msg.stop_reason !== "tool_use" || uses.length === 0) break;

          messages.push({ role: "assistant", content: msg.content });
          const results: Anthropic.ToolResultBlockParam[] = [];
          for (const use of uses) {
            const def = TOOLS.find((t) => t.name === use.name);
            const t0 = Date.now();
            send({ type: "tool", name: use.name, args: use.input });
            if (!def) { results.push({ type: "tool_result", tool_use_id: use.id, is_error: true, content: "unknown tool" }); continue; }
            try {
              const data = await rpc(def.rpc, def.map((use.input || {}) as Record<string, unknown>));
              collectNumbers(data, toolNumbers);
              let text = JSON.stringify(data);
              if (text.length > 14000) text = text.slice(0, 14000) + "…(truncated)";
              results.push({ type: "tool_result", tool_use_id: use.id, content: text });
              toolLog.push({ name: use.name, args: use.input, ms: Date.now() - t0, ok: true });
            } catch (e) {
              results.push({ type: "tool_result", tool_use_id: use.id, is_error: true, content: String(e) });
              toolLog.push({ name: use.name, args: use.input, ms: Date.now() - t0, ok: false });
            }
          }
          messages.push({ role: "user", content: results });
        }

        const verified = verifyFacts(fullText, toolNumbers);
        const usd = cost(MODEL, totalUsage as unknown as Anthropic.Usage);
        let saved: { id?: string } = {};
        try {
          saved = await rpc("ai_question_save", { p_row: {
            thread_id: threadId, role: "assistant", content: fullText,
            tool_calls: toolLog, verified, model: MODEL,
            tokens_in: totalUsage.input_tokens + totalUsage.cache_creation_input_tokens + totalUsage.cache_read_input_tokens,
            tokens_out: totalUsage.output_tokens, cost_usd: usd,
          } });
        } catch (e) { console.error("save failed", e); }
        send({ type: "done", id: saved?.id ?? null, verified, usage: totalUsage, cost_usd: usd, model: MODEL, ms: Date.now() - started });
      } catch (e) {
        console.error(e);
        send({ type: "error", message: e instanceof Anthropic.APIError ? `模型服務錯誤 ${e.status}` : String(e) });
      } finally {
        controller.close();
      }
    },
  });

  return new Response(stream, {
    headers: { ...C, "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-cache", "x-accel-buffering": "no" },
  });
});
