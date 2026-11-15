# FEEDO ERP · 「AI 營運主管」頁面：介面設計與開發計畫

版本：2026-11-15（設計稿，未修改 `index.html`、未部署）
相關文件：`FEEDO_AI_OPERATIONS_OVERVIEW.md`（資料與唯讀層）、`FEEDO_AI_DECISION_MEMORY_PLAN.md`（`ai` schema、三期計畫）
目標：把 AI 營運主管直接做在 erp.feedomuseum.com 裡，不另建網站；對話介面；遵守 FEEDO AI Operating Constitution v1.0。

---

## 0. 結論

- **ERP 沒有左側選單**。它是手機優先的單欄介面（內容寬度上限 520px），上方是 appbar ＋ 兩顆模式鍵（今天 TODAY／帳務 BOOKS），下方是每個模式 4 格的底部分頁列，每個頁面是一個 `<div class="screen">`。桌機開也是同一套置中的手機版面。
- 「新增一個頁面」在這個架構裡最自然的做法是**在模式列多一顆「AI 主管 ADVISOR」**，切過去底部分頁列變成它自己的分頁（第一期只有「對話」與「財務安全」兩格）。不需要改版面、不需要側欄，店長帳號看不到那顆鍵（跟現在「帳務」對店員的做法一樣）。
- 對話頁用現有的設計語言（紙色卡片、墨色 appbar、金線），訊息流在中間，輸入列固定在底部分頁列上方（跟煮茶頁的送出列同一個位置與寬度）。
- 後端是一支 Edge Function `ai-ask`，用現有 supabase-js 的 session 帶 JWT；模型只能呼叫 `ai_*` 唯讀函式；憲章從 `ai.rules` 讀進系統提示詞，回答固定分「事實／推估／建議」三段並附來源。
- 這一頁就是前一份計畫的**第一期**載體：每日摘要先以「每天第一則訊息」的形式出現在對話頁，六個月準備金狀態放在「財務安全」分頁；之後再搬到首頁與商品頁。
- 第一期約 **7 個工作天**（SQL 2.5、Edge Function 2、前端 2.5）。

---

## 1. 現有介面架構（實查 `index.html`，4,431 行）

| 層 | 現況 | 對新頁面的意義 |
|---|---|---|
| 外殼 | `body` 直欄 flex：`.appbar`（墨底金線，標題 Daybook／Ledger）→ `.modebar`（兩顆鍵）→ `#sync-badge` → 多個 `.screen` → `.tabbar`（固定底部，4 格，`max-width:520px`） | 新模式只要多一顆鍵、多一組 tabs、多兩個 `.screen` |
| 導航 | `STOCK_TABS`／`MONEY_TABS` 兩個陣列；`setMode()` 切模式並 `buildTabs()`；`nav(scr)` 用**寫死的 9 個 screen 名單**切換顯示，並依頁面顯示對應的底部送出列 | 要改三處：tabs 陣列加 `AI_TABS`、`setMode` 接受 `'ai'`、`nav` 的名單加 `ai-chat`／`ai-finance` |
| 權限 | `isManager()` 把 owner 與 manager 視為相同；`applyRole()` 只是藏按鈕，真正的門在後端 `erp_require_manager` | 要加 `isOwner()`（`me.role==='owner'`）；後端加 `erp_require_owner()`；AI 模式鍵只給 owner |
| 資料 | `sb = supabase.createClient(...)`；所有讀寫走 `callRpc(fn,args)` 或離線佇列 `push()`；登入後 `erp_bootstrap` 一次載入 | 對話**不走離線佇列**（沒網路就不能問）；呼叫 Edge Function 用 `sb.auth.getSession()` 的 access token |
| 樣式 | CSS 變數：`--ink`、`--news`（底）、`--paper`（卡）、`--gilt`（金）、`--line`、`--alert`／`--warn`／`--ok`；`.card`、`.sec-eyebrow`、`.submit-bar`（固定在 tabbar 上方 62px）、`.modal-sheet`（底部抽屜，已處理 iOS 鍵盤遮擋） | 對話泡泡、來源標籤、輸入列都用既有變數；輸入列複用 `.submit-bar` 的定位與鍵盤處理 |
| 部署 | 單檔 GitHub Pages，快取 10 分鐘，要用新的 `?v=` 才看得到 | 前端改動約 350～450 行，仍是單檔 |

**為什麼不做左側選單**：現有版面是 520px 單欄，沒有側欄的空間；加側欄等於重做版面，而且店長在手機上用。模式鍵就是這個 App 的「主選單」。

---

## 2. 頁面設計

### 2.1 入口

```
┌ appbar ───────────────────────────────┐
│ FEEDO · 店務管理 · 老闆          登出   │
│ Advisor                                │  ← 第三個標題（Daybook／Ledger／Advisor）
│ 2026-11-15                             │
├ modebar ──────────────────────────────┤
│ [今天 TODAY] [帳務 BOOKS] [AI 主管 ADVISOR] │  ← 第三顆鍵，owner 才顯示
└───────────────────────────────────────┘
底部分頁（AI 模式）：  💬 對話   ◎ 財務安全   （第二期加：▦ 摘要、✦ 決策）
```

### 2.2 「對話」分頁（`#scr-ai-chat`）

由上到下：

1. **今日狀態列**（一張小卡）：資料更新到哪一天（例如「POS 資料到 11-14，物料成本 10 月起完整」）、準備金狀態一行（`ok`／`thin`／`below_reserve`／「尚無現金資料」）。這一行就是憲章第七章「ERP 缺資料必須明確指出」的常駐提醒。
2. **訊息流**：
   - 使用者訊息：右側、`--ink` 底淺字。
   - AI 訊息：左側、`--paper` 卡片，固定三段，各有眉標（`.sec-eyebrow` 樣式）：
     - **事實**：每個數字後面一個來源標籤 `ai_month_facts · 2026-10`，點了展開那次查到的原始值；後端驗證不過的數字顯示灰色＋「未驗證」。
     - **推估**：每條寫依據與信心（高／中／低）。
     - **建議**：行動、預期影響、何時驗證；若憲章規則觸發（例如投資可能低於準備金），卡片左邊變成 `--alert` 紅線並以「⚠ 財務底線」開頭。
   - 工具呼叫過程以一行灰字顯示（「查 10 月損益…」「算準備金…」），回答完成後收合成「用了 3 個查詢」可展開。
   - 每則 AI 訊息底部：👍／👎（寫回 `ai.questions.feedback`，第三期回顧用）、「存成決策」（第二期才啟用）。
3. **建議問題**：第一次進來或對話空白時，顯示 6 顆 chip：「這個月到現在賺不賺錢？」「哪些品項在退燒？」「鮮奶還能撐幾天？」「厚奶茶上架後表現？」「如果買一台 X 元的設備，準備金夠嗎？」「上週和前四週比怎樣？」
4. **輸入列**（固定在 tabbar 上方，複用 `.submit-bar`）：多行輸入框＋送出鍵；送出中顯示停止鍵；沒網路時輸入框停用並提示「對話需要連線」。

對話串：右上角「對話紀錄」開 `.modal-sheet` 列出最近 20 串（標題由第一句自動取），可新開、可刪（只刪自己的）。

### 2.3 「財務安全」分頁（`#scr-ai-finance`）

- 頂部四格：準備金覆蓋月數、最低準備金、可用現金（最後更新日）、每月固定支出（近 3 個完整月）。資料不足時格子顯示「—」並列出缺什麼。
- 三張表單卡（都是 owner 寫 `ai_*` RPC）：現金快照（日期、可用現金、保留現金、備註）、貸款與承諾清單（新增／停用）、固定支出分類確認（把 8 個開銷類別各選 固定／變動／資本支出／融資）。
- 「投資試算」：輸入一次性支出與新增每月固定支出 → 呼叫 `ai_reserve_check` → 顯示投資後覆蓋月數與 6 個月三情境現金曲線（用現有分析頁的柱狀樣式即可）。這一格不呼叫模型，純計算；想要 AI 解讀就按「請 AI 評估」把結果丟進對話。

### 2.4 之後的兩個落點（不在第一期）

- **首頁（煮茶頁）每日摘要卡**：對話頁每天第一則訊息的精簡版，放在「今天還沒做」卡上方，owner 才看得到；點它跳到對話頁。
- **商品管理頁 AI 上市評估**：庫存頁「飲料配方」modal 裡每支飲料多一顆「AI 上市評估」，帶著 `pos_name` 進對話頁並自動送出階段審查（v1.2 §07 格式）。

---

## 3. 資料流與後端

```
對話頁 ──(fetch, Authorization: Bearer <session access_token>, SSE)──▶ Edge Function ai-ask
   1. 驗 JWT → erp_staff.role；非 owner 回 403（第一期只開 owner）
   2. 讀 ai.rules（憲章 v1.0 各章，active）＋ ai.knowledge → 系統提示詞固定前綴（可快取）
   3. 讀本串前 10 則訊息（ai.questions）
   4. 呼叫模型，tools ＝ ai_daily_facts / ai_weekly_facts / ai_month_facts / ai_sales_series /
      ai_item_margin / ai_inventory_status / ai_purchases / ai_expenses / ai_reserve_check / ai_product_metrics(第二期)
      —— 沒有任何寫入函式、沒有自由 SQL
   5. 每次工具回傳都附 data_quality；模型輸出固定 JSON（facts / estimates / recommendations / flags）
   6. 後端驗證 facts 的數字是否出現在工具回傳裡 → 標 verified / unverified
   7. 邊生成邊以 SSE 推回前端；結束後寫 ai.questions（thread_id、角色、內容、工具呼叫、驗證、tokens、費用）
```

- **串流**：Supabase Edge Function（Deno）可以回 `text/event-stream`；前端用 `fetch` 讀 `ReadableStream`，不用 `sb.functions.invoke`（它會等整包）。
- **逾時**：Edge Function 單次上限內（含工具回合）足夠；超過 60 秒前端顯示「還在算」並保留連線。
- **費用控制**：每人每日問題數上限（建議 60）、每串最多帶 10 則歷史、工具回傳截到 8k tokens。

### 3.1 憲章怎麼被遵守（不是只靠提示詞）

| 憲章要求 | 做法 |
|---|---|
| 第七章：優先用 ERP 實際資料、缺資料要講 | 模型只有 `ai_*` 工具；每個工具回 `data_quality`；系統提示詞要求先查再答；今日狀態列常駐 |
| 第九章 4、5：結論附依據、區分事實／推估／建議 | 輸出 JSON 三段；前端三段分開畫；來源標籤可展開 |
| 第四章：準備金、不得把營業額當現金 | `ai_reserve_check` 是唯一算準備金的路徑，沒現金快照就回 `insufficient_data`；後端在 facts 裡看到 `cash` 來源不是 `ai_reserve_check` 就標 unverified |
| 第九章 1、6：不迎合、主動反對與替代方案 | 系統提示詞要求每個建議至少一條反對理由或風險；第三期回顧統計「與創辦人意見相左的建議」 |
| 第六章：AI 不得核准、付款、改財務資料 | 工具清單沒有寫入函式；核准函式只有 owner 在決策頁按 |
| 第八章：決策記憶 | 第一期先記對話；第三期加 `ai.decisions` 與預測回填 |
| 第九章 9：創辦人可檢視、修正、刪除設定 | `ai.rules` 版本化；第三期 AI 設定頁；第一期先用 SQL 檔維護 |

---

## 4. 要新增的程式（不改現有功能）

### 4.1 SQL（兩支，只新增）

| 檔案 | 內容 |
|---|---|
| `supabase/33_ai_core.sql` | `erp_require_owner()`；`ai` schema；`ai.rules`（憲章各章，`source='constitution-1.0'`）、`ai.knowledge`、`ai.threads`、`ai.questions`、`ai.reports`、`ai.cash_snapshots`、`ai.obligations`、`ai.expense_class`；RLS deny-all；owner 寫入 RPC（`ai_thread_*`、`ai_cash_snapshot_save`、`ai_obligation_save`、`ai_expense_class_save`、`ai_rules_list`） |
| `supabase/34_ai_read.sql` | `ai_daily_facts`、`ai_weekly_facts`、`ai_month_facts`、`ai_sales_series`、`ai_item_margin`、`ai_inventory_status`、`ai_purchases`、`ai_expenses`、`ai_reserve_check`、`ai_context_bundle`；全部 `stable`、個資過濾、金額依角色 |

### 4.2 Edge Function

`supabase/functions/ai-ask/index.ts`：驗證、提示詞組裝、工具迴圈、串流、驗證、落庫。模型 API Key 在 Edge Function secrets。另一支 `ai-daily-summary` 共用同一組工具與提示詞，由 Apps Script 匯入成功後觸發，結果寫成當天對話串的第一則訊息（owner 開對話頁就看到）。

### 4.3 前端（`index.html`，估 350～450 行）

| 區塊 | 改動 |
|---|---|
| modebar | 加 `#mode-ai` 鍵（owner 才顯示，`applyRole()` 控制） |
| 常數與導航 | `AI_TABS=[["ai-chat","💬","對話"],["ai-finance","◎","財務安全"]]`；`setMode('ai')`；`nav()` 名單加兩個 screen；`appTitle` 加 `Advisor` |
| `#scr-ai-chat` | 狀態卡、訊息流、建議問題、輸入列（複用 `.submit-bar`）、對話紀錄 sheet |
| `#scr-ai-finance` | 四格＋三張表單卡＋投資試算 |
| JS | `aiSend()`（fetch SSE、增量渲染、停止）、`renderAiMsg()`（三段＋來源標籤＋未驗證）、`aiThreads()`、`loadReserve()`、三個表單的 save |
| 樣式 | `.ai-msg.user`、`.ai-msg.bot`、`.ai-src`（來源標籤）、`.ai-unverified`、`.ai-tool`（灰色過程行）、`.ai-alert`（紅線） |

不動的：所有 `erp_*` RPC、既有 9 個頁面、離線佇列、匯入流程。

---

## 5. 開發計畫（第一期）

| 步驟 | 內容 | 工時 | 驗證 |
|---|---|---|---|
| 1 | `33_ai_core.sql` | 1 天 | 回滾乾跑；owner／manager／staff 三身分測 `erp_require_owner` |
| 2 | `34_ai_read.sql` | 1.5 天 | 每支函式用 10 月資料對 ERP 報表頁的數字；`ai_reserve_check` 無快照回 `insufficient_data` |
| 3 | Edge Function `ai-ask`（含串流與驗證） | 2 天 | 本機 `supabase functions serve` 用老闆 token 問 10 題，檢查 facts 全部能對回工具回傳 |
| 4 | 前端 AI 模式、對話頁、財務安全頁 | 2.5 天 | 本機預覽（port 8126）用假 RPC；正式站用 `?v=` 新號；店長帳號看不到 AI 鍵、直接呼叫 RPC 被擋 |
| 5 | `ai-daily-summary` 接進對話頁 ＋ Apps Script 觸發 | 0.5 天 | 連續兩天早上看對話頁第一則 |

合計約 7 個工作天。跑兩週後再做首頁摘要卡與商品頁上市評估（第二期）。

---

## 6. 風險與取捨

| 風險 | 處理 |
|---|---|
| 單檔 `index.html` 已 4,400 行，再加 400 行 | 新程式集中放在檔尾一個區段，前面加 `/* ===== AI 營運主管 ===== */` 標記；不改既有函式簽名 |
| 手機上對話＋鍵盤 | 複用 10/01 做的 `visualViewport` 處理；輸入列在鍵盤上方；訊息流自動捲到底 |
| 串流在 LINE／IG 內建瀏覽器 | 若 `ReadableStream` 不可用就退回一次回完（Edge Function 支援兩種） |
| 模型回答引用錯數字 | 後端驗證＋灰字未驗證；回答末尾固定一行「資料截至 ○月○日；成本 2026-10 起完整」 |
| 老闆在對話裡要求「幫我改成本」 | 沒有寫入工具；AI 只能回「請到庫存頁改」。憲章第六章 |
| 費用失控 | 每日問題上限、歷史截斷、`ai.questions` 記每次 tokens 與費用，財務安全頁顯示本月 AI 費用 |
| GitHub Pages 公開 repo | `index.html` 只多了呼叫 Edge Function 的網址與 UI；沒有 key、沒有憲章全文（憲章在資料庫） |

---

## 7. 需要老闆確認

1. 入口用「模式列第三顆鍵 AI 主管」（建議），還是放在「帳務」裡當第五格（手機上會擠）。
2. 第一期只開 owner；店長版（無金額）要不要排進第二期。
3. 對話紀錄保留多久（建議永久，第三期回顧要用）。
4. 每日摘要先以「對話頁每天第一則訊息」呈現，首頁卡片等第二期，可以嗎。
5. 模型供應商（影響 Edge Function 的 SDK 與費用；前一份文件 §4.6）。
