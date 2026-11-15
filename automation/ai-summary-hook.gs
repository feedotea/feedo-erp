/**
 * FEEDO ERP · AI 每日摘要：接在微碧匯入之後
 *
 * 這段要加進線上的 weiby-gmail-import 專案（不是整份覆蓋）：
 *   1. 把下面兩個函式貼到檔案最後面
 *   2. 在 run() 的最後一行 `if (fails.length) alertFails(fails);` 之後加一行：
 *        if (done > 0) aiSummaryAfterImport();
 *   3. 專案設定 → 指令碼屬性新增：
 *        AI_SUMMARY_URL     https://gezzdwwqxysesxoqhabe.supabase.co/functions/v1/ai-daily-summary
 *        AI_SERVICE_TOKEN   跟 Supabase Edge Function secret AI_SERVICE_TOKEN 一模一樣的字串
 *        AI_SUMMARY_TO      收摘要的信箱（老闆）
 *
 * 為什麼放這裡：Apps Script 本來就每 15 分鐘跑、匯入成功的那一刻最知道資料齊了；
 * 專案沒裝 pg_net，pg_cron 打不到 Edge Function。
 * 同一天 Edge Function 會自己擋重複（已做過就回 skipped），多呼叫幾次沒關係。
 */
function aiSummaryAfterImport() {
  const P = PropertiesService.getScriptProperties();
  const url = P.getProperty('AI_SUMMARY_URL'), token = P.getProperty('AI_SERVICE_TOKEN'), to = P.getProperty('AI_SUMMARY_TO');
  if (!url || !token) { Logger.log('AI 摘要：屬性還沒設'); return; }
  const res = UrlFetchApp.fetch(url, {
    method: 'post', contentType: 'application/json',
    headers: { 'x-ai-service-token': token },
    payload: JSON.stringify({}),
    muteHttpExceptions: true,
  });
  const code = res.getResponseCode(); const txt = res.getContentText();
  Logger.log('AI 摘要 ' + code + '：' + txt.slice(0, 300));
  if (code !== 200) { if (to) GmailApp.sendEmail(to, 'FEEDO AI 摘要失敗', txt.slice(0, 2000)); return; }
  const out = JSON.parse(txt);
  if (out.skipped) return;                       // 今天已經寄過
  if (to && out.summary) {
    const unv = (out.verified && out.verified.unverified && out.verified.unverified.length)
      ? '\n\n（有 ' + out.verified.unverified.length + ' 個數字對不回查詢結果：' + out.verified.unverified.join('、') + '）' : '';
    GmailApp.sendEmail(to, 'FEEDO 營運摘要 ' + out.date + (out.kind === 'weekly' ? '（含週報）' : ''),
      out.summary + unv + '\n\n完整內容在 ERP → AI 主管 → 對話。');
  }
}

// 手動測試：在編輯器選這個函式按執行，看 Log
function aiSummaryTest() { aiSummaryAfterImport(); }
