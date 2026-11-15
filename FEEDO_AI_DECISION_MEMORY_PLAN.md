# FEEDO ERP · AI 營運助理：創辦人決策檔案整合方案

版本：2026-11-15（規劃稿，未修改正式資料庫、未部署任何程式）
前一份文件：`FEEDO_AI_OPERATIONS_OVERVIEW.md`（現況盤點、資料品質、唯讀資料層與費用）
本文件：把「FEEDO 創辦人決策檔案」五個部分放進現有 Supabase 的方法、資料表設計、開發計畫

> 這份文件可以進公開 repo。**創辦人決策檔案本身不能進 repo**：它含有經營理念、風險偏好、決策當時的營收與成本，
> 必須存在資料庫裡（RLS 全關、只有老闆帳號能讀寫），原始檔留在老闆本機。

---

## 0. 一頁摘要

- 不新建 ERP、不動 POS 串接、不改現有 `erp_*` 資料表與 42 支 RPC。
- 新增一個 `ai` schema，**11 張表＋約 20 支唯讀／寫入 RPC**，全部走現有的 RPC-only 權限模型，另外新增 `erp_require_owner()` 讓「只有老闆」有後端依據。
- v1.2 的研發紀錄已在 Flavor Lab（另一個 Supabase 專案）完成，ERP 不重做；ERP 只加「新品生命週期」兩張表記選定版本、試售、驗證與決策（§2.9、§12）。
- v1.1 的安全準備金規則需要「可用現金、固定支出分類、貸款與承諾」三種資料，**ERP 目前都沒有**（§11），用三張小表由老闆手填補齊，不改現有表；資料不齊時試算函式只回「資料不足」。
- 五個部分的對應：

| 決策檔案 | 存在哪裡 | 誰能改 | 誰能讀 |
|---|---|---|---|
| 1. Founder Profile | `ai.profile`（分段、版本化） | 老闆 | 老闆、AI |
| 2. Business Knowledge | **不另存**，由 `ai_*` 唯讀函式即時讀 `erp_*`；ERP 沒有的常識放 `ai.knowledge` | 老闆（knowledge） | 老闆、店長（無金額）、AI |
| 3. Decision Memory | `ai.decisions` ＋ `ai.decision_reviews`，營運數據快照由系統自動抓 | 老闆 | 老闆、AI |
| 4. AI Operating Rules | `ai.rules`（版本化的提示詞段落）＋ 程式裡的硬規則 | 老闆 | AI |
| 5. Learning & Evaluation | `ai.predictions`（每次預測一列，系統回填實際值）＋ 季度回顧排程 | 系統 | 老闆、AI |

- 模型呼叫只在 Edge Function 裡發生；每次呼叫的提示詞 ＝ 規則 ＋ 創辦人檔案 ＋ 營運常識（固定前綴，可快取）＋ 當次事實（`ai_*` 查出）＋ 相關決策。
- 排程：**沿用現有 Apps Script**，匯入成功後直接打一次 `ai-daily-summary`，不用新裝 pg_net。
- 開發分三期，**第一期只做「每日營運分析＋六個月安全準備金監控」**（約 5 個工作天），第二期新品決策，第三期長期記憶；每期上線跑兩週再開下一期。全部約 13 個工作天，模型費用與前一份文件的估算相同（每月約 15～40 美元），創辦人檔案加入提示詞後靠 prompt caching 不會明顯增加。

---

## 1. 現有 Supabase 相關現況（2026-11-15 實查）

| 項目 | 現況 | 對方案的影響 |
|---|---|---|
| `ai` schema | 不存在 | 全新建立，不會撞到任何既有物件 |
| `erp_require_owner()` | 不存在，只有 `erp_require_staff` / `erp_require_manager`（owner 與 manager 同權） | 要新增一支，不改舊的 |
| Edge Functions | 已有 3 支（claim／pet 用）在跑 | 新增 `ai-daily-summary`、`ai-ask`、`ai-review` 三支，不碰舊的 |
| pg_cron | 1.6.4 已啟用，已有一個每日排程 | 季度回顧可用 pg_cron 直接跑 SQL |
| pg_net | **未啟用** | pg_cron 不能直接呼叫 Edge Function；每日摘要改由 Apps Script 觸發（它本來就每 15 分鐘跑） |
| Vault | 已啟用，目前沒有 secret | Edge Function 的模型 API Key 放 Edge Function secrets 即可；Vault 可留給自訂 GPT 的 token |
| RLS | 所有 `erp_*` 表 deny-all | `ai.*` 照同一套做 |
| 資料可信起點 | 營收 2026-06、成本與損益 2026-10 | 決策快照從 2026-10 起才有完整數字；更早的決策快照會標「成本不完整」 |

---

## 2. 資料表設計（`ai` schema）

全部 `enable + force row level security`、不建 policy、`revoke all from anon, authenticated`，只透過 RPC 存取。所有表都有 `created_by`、`created_at`，重要內容採**追加不覆蓋**（跟 `erp_stock_moves` 同一個哲學），改動留歷史。

### 2.1 `ai.profile` — Founder Profile

| 欄位 | 型別 | 說明 |
|---|---|---|
| id | uuid PK | |
| section | text | `philosophy`（經營理念）／`brand_goal`（品牌目標）／`risk`（風險偏好）／`management`（管理方式）／`blind_spot`（已知盲點） |
| title | text | 短標題，例如「不做果茶」 |
| body | text | 內容（markdown） |
| weight | int | 1～5，提示詞裡的排序與取捨 |
| active | boolean | 停用不刪 |
| supersedes | uuid | 指向被取代的舊版 |
| created_by / created_at | | |

ChatGPT 整理的檔案第 1 部分拆成一段一列，大約 15～40 列。

### 2.2 `ai.knowledge` — ERP 裡沒有的營運常識

| 欄位 | 說明 |
|---|---|
| id, topic, body, valid_from, valid_to, active, created_by, created_at | 例如：週二公休、觀光淡季從 9 月開始、紙杯一箱 1,000 個、700cc 杯子到貨前不調價、人力排班慣例 |

Business Knowledge 的其他部分（商品、成本、營收、庫存、採購、費用）**不複製**，由 `ai_daily_facts`、`ai_month_facts`、`ai_item_margin`、`ai_inventory_status`、`ai_sales_series`、`ai_purchases`、`ai_expenses` 即時從 `erp_*` 讀，永遠跟 ERP 一致。

### 2.3 `ai.decisions` — Decision Memory

| 欄位 | 型別 | 說明 |
|---|---|---|
| id | uuid PK | |
| title | text | 「北海道厚奶茶上架」「租 30 坪工作室」 |
| kind | text | `product`／`price`／`equipment`／`store`／`staffing`／`marketing`／`other` |
| status | text | `proposed` → `decided` → `in_progress` → `reviewed` → `closed`／`dropped` |
| context | text | 決策背景（老闆或 AI 寫） |
| snapshot | jsonb | **決策當時的營運數據**：由 `ai_snapshot(p_date)` 自動抓近 28 天與近 3 個月的營收、杯數、毛利率、損益、庫存警示，並記下 `data_quality` 標記（例如「開銷不完整」） |
| ai_advice | jsonb | AI 的建議：`options[]`、`risks[]`、`recommended`、`model`、`report_id`（指到 `ai.reports`） |
| owner_choice | text | 創辦人最後的選擇 |
| owner_reason | text | 原因 |
| expected | jsonb | 預期成果：`[{metric, target, by_date, how_measured}]`，例如 `{"metric":"厚奶茶日均杯數","target":5,"by_date":"2026-11-01"}` |
| decided_on | date | |
| review_due | date | 到期自動提醒 |
| created_by / created_at / updated_at | | |

### 2.4 `ai.decision_reviews` — 後續檢討（一次檢討一列）

| 欄位 | 說明 |
|---|---|
| id, decision_id | |
| reviewed_on | |
| actual | jsonb，與 `expected` 同結構，`value` 由 `ai_*` 函式自動填、`note` 可人工補 |
| verdict | `met`／`partly`／`missed`／`too_early` |
| ai_review | text，AI 的檢討：哪裡估對、哪裡估錯、下次要注意什麼 |
| owner_note | text |
| created_by / created_at | |

### 2.5 `ai.rules` — AI Operating Rules

| 欄位 | 說明 |
|---|---|
| id, scope, body, priority, active, supersedes, created_by, created_at | `scope`：`global`（所有場景）／`daily`／`ask`／`decision`／`review` |

**預設寫入的核心規則**（依老闆這次的要求）：
1. 主要目標是長期企業價值與獲利能力，不是單月營收。
2. 尊重品牌定位（賞味期限 2 小時內、茶為主體），但定位不是免死金牌：**必須主動指出**財務風險、低效率與可能的錯誤決策，即使與創辦人偏好相反。
3. 嚴格區分 `facts`（有來源與日期的 ERP 數字）、`estimates`（推估，寫出依據與信心）、`recommendations`（建議，寫出預期影響與何時驗證）。沒有資料就說沒有，**不得編造營收或成本**。
4. 引用數字時附上資料可信度（例如「物料成本 2026-10 起才完整」）。
5. 提到過去決策時引用 `ai.decisions` 的紀錄，並比對預期與實際。
6. 不建議任何會寫入營運資料的動作；要落地由人在 ERP 操作。

**程式裡的硬規則**（不靠提示詞）：唯讀資料庫連線、工具清單無寫入函式、輸出數字必須能在輸入快照裡找到、財務欄位只在呼叫者是 owner 時才送進模型。

### 2.6 `ai.predictions` — Learning & Evaluation

| 欄位 | 說明 |
|---|---|
| id, made_on, source（`daily`／`decision`／`ask`）, source_id | |
| metric, horizon_to, predicted, lower, upper | 例如「下週日均營收」「厚奶茶上架 4 週日均杯數」 |
| actual, actual_filled_on, error_pct | 到期由系統回填 |
| created_at | |

每日摘要與每個決策評估都要產出至少一條可驗證的預測；`ai-review` 每月跑一次回填實際值、算平均誤差、產出一段「我最近哪類預測最不準」寫進 `ai.rules`（scope=`learning`，由 AI 自己提出、老闆核准才 active）。

### 2.7 `ai.reports` 與 `ai.questions`

同前一份文件：每次呼叫的輸入快照 hash、模型、token、費用、輸出、驗證結果；問答另記提問者與用了哪些工具。

### 2.8 財務治理（v1.1）需要的三張表

v1.1 的安全準備金規則需要「可用現金」「固定支出」「貸款與承諾」三種資料，ERP 目前都沒有（見 §11）。
原則：**不改 `erp_expenses`**，用對照表與新表補，老闆手動維護，資料量極小。

**`ai.cash_snapshots` — 企業可用現金**

| 欄位 | 說明 |
|---|---|
| id, as_of（日期） | 一次記一天，建議每月 1 日與每次重大決策前各記一次 |
| unrestricted_cash | 可自由動用的企業現金（銀行＋現金） |
| restricted_cash | 已保留用途的錢（押金、已承諾付款、稅金預留） |
| source | `manual`（老闆填）／`bank_csv`（之後若匯入銀行對帳單） |
| note, created_by, created_at | |

**`ai.obligations` — 貸款、租約、訂閱、已承諾支出**

| 欄位 | 說明 |
|---|---|
| id, kind | `loan`（貸款）／`lease`（租約）／`subscription`（軟體、保險）／`commitment`（已簽約未付款的設備、裝潢） |
| name, counterparty | |
| monthly_amount | 每月要付的金額（貸款填本息合計） |
| principal_part | 其中本金部分（**只算進現金安全，不算進損益**，照 v1.1 §2） |
| outstanding | 剩餘本金或剩餘承諾金額 |
| start_on, end_on, due_day | |
| active, note, created_by, created_at | |

**`ai.expense_class` — 開銷分類對照（固定／變動／資本支出／融資）**

| 欄位 | 說明 |
|---|---|
| id, match_cat, match_payee（可空） | 對 `erp_expenses.cat`（必要時加 payee）做規則比對 |
| klass | `fixed`／`variable`／`capex`／`financing`／`exclude` |
| confirmed_by, confirmed_on | v1.1 §2 要求分類先由創辦人確認，確認前 AI 只能標「待確認」 |

預設建議（待老闆確認）：房租＝fixed；人事薪資＝fixed（如有計時人員變動部分，之後再拆）；水電＝fixed；設備＝capex；廠商貨款＝variable；行銷＝variable；稅金＝fixed；雜支＝variable（冰塊在裡面，實際是變動）。

**計算函式 `ai_reserve_check(p_investment jsonb default null)`（owner）** 回傳：

```
monthly_fixed_cost   = 近 3 個完整月 erp_expenses 中 klass=fixed 的平均 ＋ active obligations 的 monthly_amount
reserve_required     = monthly_fixed_cost × 6
unrestricted_cash    = 最新 cash_snapshots.unrestricted_cash（超過 30 天沒更新 → data_quality='stale'，不下結論）
immediate_outflow    = p_investment.one_time ＋ 已承諾 commitments 未付部分
cash_after           = unrestricted_cash − immediate_outflow
reserve_surplus      = cash_after − reserve_required（投資後新增固定支出也加進 monthly_fixed_cost 再算）
coverage_months      = cash_after ÷ (monthly_fixed_cost ＋ 投資新增固定支出)
projection[6]        = 逐月：期初現金 ＋ 情境營收 − 物料成本（以近 3 月成本率）− 固定 − 變動 − 貸款本息 → 期末現金
                       三種情境：樂觀（近 3 月日均 ×1.1）、基準（×1.0）、保守（×0.8，或老闆設定）
verdict              = 'below_reserve' / 'thin' / 'ok'，並附 data_quality 清單
```

沒有現金快照、固定分類未確認、或損益資料不足 3 個完整月時，函式回 `verdict='insufficient_data'` 並列出缺什麼，**不產生數字**。這就是 v1.1 §5「不得在資料不足時宣稱投資安全」的程式版。

### 2.9 新品生命週期（v1.2）需要的兩張表

v1.2 的五階段制度在 ERP 裡沒有對應物（見 §12）。研發紀錄本身已經在 **Flavor Lab**（另一個 Supabase 專案），ERP 不複製它，只在 ERP 這邊記「哪個版本被選定、上市後表現如何」。

**`ai.products` — 一款新品一列**

| 欄位 | 說明 |
|---|---|
| id, name | 商品名（正式上市後要與微碧 `pos_name` 一字不差） |
| product_type | `tea`／`milk_tea`／`cold_brew_fruit`／`seasonal`／`merch`（v1.2 §06，決定驗證指標） |
| stage | `explore`／`check`／`trial`／`validate`／`decided`（五階段） |
| stage_since | 進入現階段的日期（算每階段停留天數） |
| owner_role | `founder`／`ops`（v1.2 §05 的負責人；填 `erp_staff.user_id`） |
| lab_ref | Flavor Lab 的 project／experiment id（文字，跨專案不做外鍵） |
| selected_version | 創辦人選定的候選版本（Flavor Lab experiment id ＋ 版本號） |
| pos_name | 試售或上市後對應的微碧品名，接 `erp_pos_sales` 與 `erp_recipes` |
| trial | jsonb：`{from, to, price, qty_limit, fixed_recipe: true}`（v1.2 Stage 3） |
| forecast | jsonb：上市前預測 `[{metric, value, basis}]`，例如日均杯數、毛利率 |
| decision_id | 對應 `ai.decisions`（正式上市／改良／延長／淘汰那一筆） |
| owner_user | 產品負責人的 `erp_staff.user_id`（憲章第六章 6.2，通常是店長） |
| launch_proposal | jsonb：產品負責人提交的正式上市提案（SOP 完成、成本、供應、產能、試售結果摘要、提交人、提交日） |
| launch_approval | jsonb：**創辦人核准紀錄**（核准人、日期、理由、附帶條件）；只能由 `ai_product_approve` 寫入 |
| active, created_by, created_at, updated_at | |

**正式上市核准流程（憲章 3.1、6.1）**：`stage` 多一個值 `launched`。流程是 產品負責人（manager）呼叫 `ai_product_propose_launch` 填提案 → AI 產出獨立上市建議（可反對）寫進 `ai.reports` → 老闆在決策頁看提案與 AI 意見 → 呼叫 `ai_product_approve(p_id, p_decision, p_reason)`（`erp_require_owner`，`p_decision` ∈ `approve`／`revise`／`extend_trial`／`drop`）。AI 的工具清單裡**沒有** `ai_product_approve`，程式上不可能由 AI 核准；店長也呼叫不到（後端 `42501`）。

**`ai.product_stage_log` — 每次換階段一列**

| 欄位 | 說明 |
|---|---|
| id, product_id, from_stage, to_stage, moved_on | |
| checklist | jsonb：Stage 2 的七項檢查各自 `pass`／`fail`／`n/a` 與備註（風味達標、可重複、食安與保存、成本可算、供應穩定、SOP 可做、試售價與產能） |
| ai_report_id | 當次 AI 階段審查報告（v1.2 §07 格式）→ `ai.reports` |
| note, created_by, created_at | |

**函式**：`ai_product_metrics(p_product_id, p_from, p_to)`（Stage 4 用）從 `erp_pos_sales`／`erp_pos_categories`／`erp_recipes`／`erp_stock_moves(waste)` 算：銷量與日均、銷售速度（上架後逐週）、售價與單杯貢獻毛利（配方成本可算才給，否則回 `margin_unknown`）、損耗、排擠效應（同類既有品項同期日均變化）。**回購率一律回 `not_available`**（POS 沒有會員編號，照 v1.2 Stage 4 不得假設）。製作時間、顧客評價 ERP 沒有，由 `ai.knowledge` 或試售紀錄人工填。

**研發停止提醒（v1.2 §04）的觸發條件**：`stage='check'` 且 checklist 七項全 pass，而 Flavor Lab 同一 `lab_ref` 在之後又新增實驗版本（由老闆在 AI 設定頁手動同步，或之後做跨專案唯讀查詢）→ 每日摘要帶出五個問句。初期用「stage=check 超過 N 天未進 trial」當替代訊號（N 建議 14 天，待確認）。

---

## 3. RPC 設計

| 函式 | 權限 | 說明 |
|---|---|---|
| `erp_require_owner()` | — | 新增；`erp_staff.role='owner'` 才過，其他 `42501` |
| `ai_profile_list()` / `ai_profile_save(p_row)` | owner | Founder Profile 讀寫（save 一律新增一列並把舊列 `supersedes`） |
| `ai_knowledge_list()` / `ai_knowledge_save(p_row)` | owner 寫、manager 讀 | 營運常識 |
| `ai_rules_list()` / `ai_rules_save(p_row)` | owner | 規則 |
| `ai_decision_list(p_status)` / `ai_decision_save(p_row)` / `ai_decision_review_save(p_row)` | owner | 決策與檢討 |
| `ai_snapshot(p_date)` | owner | 回決策當時的數據快照（jsonb），含 `data_quality` |
| `ai_daily_facts`、`ai_month_facts`、`ai_item_margin`、`ai_inventory_status`、`ai_sales_series`、`ai_purchases`、`ai_expenses` | staff 可呼叫；金額欄位 owner 才有 | Business Knowledge 即時讀取（前一份文件 §4.2） |
| `ai_cash_snapshot_save` / `ai_obligation_save` / `ai_expense_class_save` | owner | §2.8 三張表的寫入 |
| `ai_reserve_check(p_investment)` | owner | 安全準備金與 6 個月現金流試算（§2.8），資料不足就回 `insufficient_data` |
| `ai_product_list` / `ai_product_save` / `ai_product_stage_move` | owner 寫、manager 讀（無金額） | 新品生命週期（§2.9） |
| `ai_product_metrics(p_product_id, p_from, p_to)` | owner | Stage 4 市場驗證指標；回購率固定回 `not_available` |
| `ai_product_propose_launch(p_id, p_proposal)` | manager 以上 | 產品負責人提交正式上市提案 |
| `ai_product_approve(p_id, p_decision, p_reason)` | **owner only** | 創辦人核准／退回／延長／淘汰；不在 AI 工具清單 |
| `ai_weekly_facts(p_week_start)` | staff 可呼叫；金額 owner 才有 | 每週摘要用：7 天合計與前 4 週同期、品項前十、新品進度、庫存警示 |
| `ai_alerts_pending()` | 內部 | 回傳今天該發的預警（準備金低於門檻、對帳落差、匯入失敗、新品檢查通過超過 N 天未試售） |
| `ai_context_bundle(p_scope)` | 內部（Edge Function 用） | 一次回：active 規則＋active 檔案＋常識＋開放中的決策＋到期待檢討＋最新準備金狀態，給提示詞組裝用 |
| `ai_prediction_fill()` | 內部 | 回填到期預測的實際值 |
| `ai_report_save` / `ai_question_save` | 內部 | 寫紀錄 |

全部放在 `supabase/33_ai_schema.sql`（表＋權限）、`34_ai_read.sql`（唯讀函式）、`35_ai_write.sql`（owner 寫入），照既有部署流程：寫檔 → 乾跑（結尾 `raise exception` 回滾）→ 老闆按 Run → 查 catalog。

---

## 4. 提示詞組裝與呼叫流程

```
Edge Function（ai-daily-summary / ai-ask / ai-review）
 1. 驗身分：JWT → erp_staff.role（排程呼叫用專屬 token，視為 owner）
 2. ai_context_bundle(scope)：
      [固定前綴，可快取]  規則(active) ＋ 創辦人檔案(active, 依 weight) ＋ 營運常識(valid)
      [當次內容]          事實（ai_* 查出，依角色決定有無金額）＋ 相關決策（開放中／到期）＋ 前 7 天摘要
 3. 呼叫模型，要求固定 JSON：facts / estimates / recommendations / anomalies / predictions / decision_refs
 4. 後端驗證：facts 數字必須存在於步驟 2 的快照；不符標 unverified
 5. 寫 ai.reports（或 ai.questions）、ai.predictions；若場景是 decision，回填 ai.decisions.ai_advice
 6. 回傳給 ERP 畫面 / 寄信
```

- 固定前綴（規則＋檔案＋常識）估 3～6k tokens，放在提示詞最前面並加快取標記，之後每次呼叫只付快取讀取價。
- 創辦人檔案改版才會讓快取失效，正常一個月改不了幾次。

### 4.1 三個場景

| 場景 | 觸發 | 輸入 | 輸出 |
|---|---|---|---|
| 每日摘要 | Apps Script 匯入成功後呼叫（約隔日 10:30）；失敗則 pg_cron 12:00 補跑一次 | 昨日事實、近 4 週同星期、開放決策的進度、`ai_alerts_pending()` | 摘要、異常、今日待辦、1～2 條短期預測、**財務預警一行**（準備金覆蓋月數或「尚無現金資料」） |
| 每週摘要 | 每週一的每日摘要多跑一段（同一支函式，判斷星期一），不另設排程 | `ai_weekly_facts`：上週 7 天 vs 前 4 週、品項前十與退燒、周邊、物料成本率、損耗、新品階段、本月至今損益 | 週報；本週建議的 3 件事；上週預測的對錯 |
| 財務安全預警 | 併在每日摘要；低於門檻時另寄一封獨立信給老闆（頻率與對象待確認，憲章 4.1／v1.1 §4） | `ai_reserve_check()` | `below_reserve`／`thin`／`ok`／`insufficient_data` 四種狀態，前兩種附建議調整方案 |
| 問答／決策評估 | 老闆在 ERP 分析頁或自訂 GPT 發問；或在決策頁按「請 AI 評估」 | 問題、當次抓的事實、相關決策紀錄 | 回答；若是決策，寫 `ai_advice` 與 `expected` 草稿給老闆改 |
| 定期回顧 | pg_cron 每月 1 日；每季多一次深度回顧 | 到期的預測與決策、實際值 | 回填 `actual`、產出 `decision_reviews.ai_review`、提出要加進 `ai.rules` 的學習（待老闆核准） |

---

## 5. 把創辦人決策檔案 v1.0／v1.1 匯進來

兩份檔案已存在老闆本機 `Documents/FEEDO-ERP/創辦人決策檔案_v1.0.md`、`創辦人決策檔案_v1.1_財務治理.md`，**不進 repo**。
`ai.profile` 與 `ai.rules` 都多一個 `status` 欄：`confirmed`（創辦人已確認）／`pending`（待確認）／`ai_suggested`（AI 提的建議值），對應 v1.0 §08「區分已確認原則與 AI 推測」。

| 檔案段落 | 去向 | status | 說明 |
|---|---|---|---|
| v1.0 §01 品牌核心理念 | `ai.profile` section=`philosophy`／`brand_goal`，約 6 列 | confirmed | |
| v1.0 §02 決策風格 A～D | `ai.profile` section=`management`／`risk`，4 列 | pending | 檔案自述「可修正的觀察」 |
| v1.0 §03 三個盲點 | `ai.profile` section=`blind_spot`，3 列；每個盲點的提醒問句另存 `ai.rules` scope=`decision` | confirmed | 新品六階段（構想→研發→內測→小量上市→銷售驗證→商品化）同時存成 `ai.knowledge`，供決策頁的 kind=product 用 |
| v1.0 §04 行為準則 7 條 | `ai.rules` scope=`global` | confirmed | 第 7 條與程式硬規則重疊，仍保留在提示詞 |
| v1.0 §05 六層分析框架 | `ai.rules` scope=`decision`，1 列（整段） | confirmed | 決策評估的輸出 JSON 依六層分段 |
| v1.0 §06 財務底線 | `ai.rules` scope=`global`：「門檻未確認前只能提建議值」 | confirmed | 六項門檻各建一列 `ai.rules` status=`pending`，值留空；v1.1 已確認其中「最低現金安全準備＝6 個月固定支出」→ 該列改 confirmed |
| v1.0 §07 決策記憶 | 已由 `ai.decisions`／`decision_reviews`／`predictions` 結構實作 | — | 「不得因單次結果改寫核心原則」→ `ai.rules` scope=`learning` |
| v1.0 §08 資料治理 | 已由 RLS、版本化、owner-only 實作 | — | |
| v1.1 §1 已確認財務原則 | `ai.rules` scope=`global`，5 列 | confirmed | |
| v1.1 §2 準備金公式、§3 審核八步、§4 預警三級 | `ai_reserve_check` 函式＋ `ai.rules` scope=`decision` | confirmed（公式）／pending（預警頻率與對象） | 固定支出分類要老闆在 `ai.expense_class` 逐項確認 |
| v1.1 §5 八個不得 | `ai.rules` scope=`global`，1 列（整段） | confirmed | 其中「營業額≠可用現金」「淨利≠現金流」也做成程式檢查：facts 裡不得把 `revenue` 當 `cash` 引用 |
| v1.1 §6 盲點管理 | 併入 v1.0 §03 三列的 body | confirmed | |
| v1.1 §8 決策權限 | `ai.rules` scope=`global`；程式面本來就沒有任何寫入路徑 | confirmed | |
| v1.2 §01 研發特徵 | `ai.profile` section=`management`，1 列 | pending | 自述為觀察 |
| v1.2 §02 研發原則 | `ai.rules` scope=`product`：「品質達標優先小量上市；食安與保存期限不得省略」 | confirmed | |
| v1.2 §03 五階段、§05 分工 | `ai.products.stage`／`owner_role` 結構＋ Stage 2 七項 checklist 存 `ai.knowledge` | confirmed | 試售規模建議值 status=`ai_suggested` |
| v1.2 §04 停止提醒五問 | `ai.rules` scope=`product` | confirmed | 觸發條件見 §2.9 |
| v1.2 §06 產品類型差異 | `ai.knowledge`，每類一列；`ai.products.product_type` 對應 | confirmed | |
| v1.2 §07 報告格式 | `ai-ask` 的 decision/product 場景輸出 JSON 欄位 | confirmed | |
| v1.2 §08、§09 | 併入 `ai_reserve_check` 與 `ai.products.forecast`／`decision_id` | confirmed | |
| 憲章 v1.0（整併版） | 存成 `ai.rules` 的**主來源**（`source='constitution-1.0'`），第一、二、九章各段為 scope=`global`，第四章 scope=`decision`，第五章 scope=`product`，第六章 scope=`roles`；v1.0～v1.2 的細節列標 `source='profile-1.x'` 當附件，衝突時以憲章為準 | confirmed（3.1、4、5.1、6、9）／pending（3.2 觀察、預警頻率、試售規模） | 第八章「不代表模型重新訓練」寫進 `ai.rules` scope=`learning`，並在 AI 設定頁顯示這句 |

匯入步驟：
1. 我依上表拆成約 40 列，產出 `決策檔案匯入.sql`（本機，不進 repo），先乾跑回滾看筆數。
2. 老闆按 Run；之後在 ERP「AI 設定」頁逐列把 `pending` 改成 `confirmed` 或修改內容。
3. 文件裡提到的既有決策（厚奶茶上架、維也納停賣、好市多鮮奶、包材改月盤點、700cc 調價計畫、30 坪空間）→ `ai.decisions`，`snapshot` 用 `ai_snapshot(decided_on)` 補抓當時數據，資料不完整的月份自動標記。

---

## 6. ERP 前端要加的東西（都只給 owner）

| 頁面 | 內容 |
|---|---|
| 報表頁 | 「AI 今日摘要」卡（已在前一份文件規劃） |
| 分析頁 | 「問 AI」輸入框＋歷史問答 |
| 新增「決策」頁（帳務模式下第五個分頁） | 決策清單（依 status）、新增決策表單、「請 AI 評估」、到期檢討提醒、預期 vs 實際對照 |
| 新增「AI 設定」頁 | 創辦人檔案、營運常識、規則的檢視與編輯（版本化）、模型與費用統計 |

店長登入看不到這四處；後端也擋（`erp_require_owner`）。這需要先把前端 `isManager()` 拆成 `isOwner()` 與 `isManager()`，現有功能行為不變。

---

## 7. 開發計畫（分三期，一次只做一件事）

老闆 2026-11-15 定案：**先做「每日營運分析＋六個月安全準備金監控」，再加新品決策，最後才是長期記憶。** 每一期上線後跑兩週、看過結果再開下一期；每一期都能獨立運作，不依賴後面的功能。

### 第一期：每日營運分析 ＋ 六個月安全準備金監控（約 5 個工作天）

| 步驟 | 內容 | 產出 | 工時 | 驗證方式 |
|---|---|---|---|---|
| 1-1 | `erp_require_owner()`；`ai` schema 只建這一期要的表：`ai.reports`、`ai.cash_snapshots`、`ai.obligations`、`ai.expense_class`、`ai.rules`（先只放憲章第四、七、九章，當提示詞用） | `supabase/33_ai_core.sql` | 1 天 | 回滾乾跑；用 staff 001、店長、老闆三個身分各跑一次 |
| 1-2 | 唯讀函式 `ai_daily_facts`、`ai_weekly_facts`、`ai_month_facts`、`ai_inventory_status`、`ai_alerts_pending`；試算函式 `ai_reserve_check`；owner 寫入函式 `ai_cash_snapshot_save`、`ai_obligation_save`、`ai_expense_class_save` | `supabase/34_ai_daily.sql` | 1.5 天 | `ai_reserve_check` 在沒有現金快照時必須回 `insufficient_data`；金額欄位對店長回 null |
| 1-3 | Edge Function `ai-daily-summary`（週一多跑週報段）＋ Apps Script 匯入成功後呼叫（約 10 行）＋ pg_cron 12:00 補跑檢查 | 函式、`.gs` | 1.5 天 | 先用昨天的資料手動觸發，輸出寄給老闆看兩天 |
| 1-4 | 前端（owner only）：報表頁「AI 今日摘要」卡；「財務安全」卡（填現金快照、貸款與承諾、確認固定支出分類、顯示覆蓋月數與四種狀態） | `index.html` | 1 天 | 本機假 RPC 測；正式站用老闆帳號看、店長帳號看不到 |

第一期完成時老闆每天上午會收到：昨日營運摘要、異常、預警一行（準備金覆蓋月數或「尚無現金資料」）；每週一多一份週報。**第一期不做問答、不做決策紀錄、不匯入創辦人檔案全文**，提示詞只放憲章裡與每日分析直接相關的章節。

### 第二期：新品決策（約 4 個工作天，第一期跑穩兩週後）

| 步驟 | 內容 | 產出 |
|---|---|---|
| 2-1 | `ai.products`、`ai.product_stage_log`；`ai_product_*` 函式（含 `ai_product_propose_launch`、owner only 的 `ai_product_approve`、`ai_product_metrics`）；`ai.rules` 加憲章第五、六章與 v1.2 的產品規則 | `supabase/35_ai_products.sql` |
| 2-2 | Edge Function `ai-ask` 的第一個場景：新品階段審查（v1.2 §07 報告格式），其他問答場景先不開 | 函式 |
| 2-3 | 前端「決策」分頁第一版：新品清單、五階段、checklist、提案與核准；每日摘要加「新品進度與停止提醒」一段 | `index.html` |

第二期先用厚奶茶（已上市）與下一支要試售的新品各建一筆試跑。

### 第三期：長期記憶（約 4 個工作天，第二期之後）

| 步驟 | 內容 | 產出 |
|---|---|---|
| 3-1 | `ai.profile`、`ai.knowledge`、`ai.decisions`、`ai.decision_reviews`、`ai.predictions`；`ai_snapshot`、`ai_context_bundle`、`ai_prediction_fill`；四份創辦人檔案全文匯入（本機 SQL，不進 repo） | `supabase/36_ai_memory.sql` |
| 3-2 | `ai-ask` 開放一般問答與決策評估；`ai-review` 每月回填預測、產出檢討；pg_cron 排程 | 函式、SQL |
| 3-3 | 前端：決策頁加一般決策與檢討；AI 設定頁（檔案、常識、規則、版本、費用統計）；選配 ChatGPT 自訂 GPT／MCP 連接 | `index.html` |

第一次有意義的季度回顧在 2027-01（屆時有 10～12 月三個完整月）。

### 共同原則
- 每一期的 SQL 都是「只新增」，先乾跑回滾再由老闆按 Run；Edge Function 用 `supabase functions deploy`，secrets 在 dashboard 設。
- 每一步獨立 commit；SQL 與程式進 repo，**資料內容（決策檔案、現金、決策紀錄）不進 repo**。
- 每一期上線兩週內不開下一期，先看 AI 有沒有說錯話、數字對不對帳。

## 8. 費用

- 模型費用：與前一份文件相同（每日摘要每月不到 3 美元；加問答每月約 15～40 美元）。創辦人檔案放在可快取前綴，每次多付的只有快取讀取，約為原價的十分之一。
- Supabase：`ai` 表資料量很小（一年內不到 1 萬列），現有方案不需升級。Edge Function 呼叫量每天幾十次，在免費額度內。
- 人力：上表約 10 個工作天。

## 9. 安全與風險

| 風險 | 對策 |
|---|---|
| 創辦人檔案外流 | 只存資料庫；RLS deny-all；只有 owner RPC 能讀；不進 repo；不送給店長的任何畫面 |
| AI 把推估講成事實 | JSON 分段＋後端驗證＋畫面上 unverified 灰字 |
| AI 迎合創辦人偏好 | 規則 2 明文要求指出風險；每月回顧要列「與創辦人意見相左的建議有幾條、後來誰對」 |
| 決策快照用到不完整的月份 | `ai_snapshot` 自動帶 `data_quality`，AI 評估時必須引用 |
| 模型供應商保留資料 | 只送彙總數字與品名；選擇不用於訓練的方案；問答紀錄留在自己的資料庫 |
| 排程失敗沒人知道 | Apps Script 已有失敗寄信；`ai-daily-summary` 失敗同樣寄信；pg_cron 12:00 補跑 |
| 權限拆分影響現有功能 | 只新增 `erp_require_owner`，不改 `erp_require_manager`；店長現有功能完全不變 |

## 10. 需要老闆確認的事

1. 同意新增 `ai` schema、`erp_require_owner`，以及把老闆與店長權限分開（店長看不到決策、AI 設定與財務段落）。
2. 決策檔案的保存位置：只在資料庫＋老闆本機（建議），不進 repo。
3. 每日摘要的送達方式：ERP 報表頁卡片、Email，或兩者都要。
4. 模型供應商與是否開放自訂 GPT 問答（影響 token 管理）。
5. 哪些歷史決策要先匯入（建議：厚奶茶上架、維也納停賣、包材改月盤點、好市多鮮奶、700cc 調價計畫、30 坪空間）。
6. v1.1 的三項資料由誰、多久填一次：可用現金快照（建議每月 1 日＋重大決策前）、貸款與承諾清單、固定支出分類確認。
7. v1.1 §4 預警的頻率與對象（建議：每日摘要附一行準備金覆蓋月數；低於 6 個月時每日提醒並寄信給老闆）。
8. 保守情境的營收下修比例（建議 −20%，或用 2026-09 淡季實績）。
9. v1.2：新品試售的預設規模與期間（建議值：2～4 週、固定售價，AI 只提建議）；「商品化檢查通過後幾天未試售就提醒」的天數（建議 14 天）。
10. v1.2：要不要在 ERP 保存配方歷史版本（`ai.recipe_versions`），以及 Flavor Lab 要不要開唯讀 Edge Function 給 AI 讀批次與評分（第二期）。

---

## 11. v1.1 §7 技術整合檢查：現有 Supabase 有沒有這些資料（2026-11-15 實查）

| 項目 | 狀態 | 現況 | 補足方式 |
|---|---|---|---|
| 企業可用現金及銀行餘額 | ❌ 尚未建立 | ERP 沒有任何現金或銀行餘額欄位；營收是 POS 營業額，不是入帳現金（刷卡、行動支付的入帳時間差未記錄） | 新增 `ai.cash_snapshots`，老闆每月 1 日與重大決策前填一次；之後可考慮匯入銀行對帳單 CSV |
| 固定支出分類 | ⚠️ 已有功能但資料不足 | `erp_expenses.cat` 有 8 類（房租／水電／人事薪資／廠商貨款／行銷／設備／稅金／雜支），但沒有「固定／變動」標記；雇主負擔（勞健保）、保險、軟體訂閱、網路沒有獨立類別，目前混在人事或雜支；資料 2026-09 起，完整月只有 2026-10、11 | 新增 `ai.expense_class` 對照表，老闆逐類確認；建議在開銷頁新增「保險／訂閱」類別（前端加一個 chip，不改表）；雇主負擔若要單列，記開銷時 payee 寫「勞健保」即可用 payee 比對 |
| 貸款及定期還款 | ❌ 尚未建立 | 沒有任何貸款、本息、剩餘本金資料；若目前有還款，可能被記在雜支或根本沒記 | 新增 `ai.obligations` kind=`loan`，填每月本息、本金部分、剩餘本金、到期；本金只算現金安全不算損益 |
| 未付款項及已承諾支出 | ⚠️ 已有功能但資料不足 | `erp_expenses.paid=false` 的「待匯款」機制存在，但目前 86 筆全部已付；`erp_suppliers.terms_days` 欄位存在但沒人填；`erp_orders` 在途叫貨單目前 0 筆有效 | 廠商月結改用「待匯款」記（記的時候 paid=false，匯了再確認），`terms_days` 填上；已簽約未付的設備、裝潢用 `ai.obligations` kind=`commitment` |
| 每日與每月營運現金流 | ⚠️ 已有功能但資料不足 | 流入：每日營收有（2026-06 起完整），但只有總額，沒有現金／刷卡／行動支付拆分（微碧營運總表有「現金」欄，匯入時沒存）；流出：開銷有日期與已付標記，2026-10 起完整；沒有期初期末現金 | 短期：以「營收＝當日流入、已付開銷＝流出」做近似，並在 facts 裡標 `approx`；中期：Apps Script 匯入時多存營運總表的付款方式欄到 `erp_pos_categories` 同類的新表（只加不改）；期初現金來自 `ai.cash_snapshots` |
| 投資及設備支出紀錄 | ⚠️ 已有功能但資料不足 | `erp_expenses.cat='設備'` 可記（2026-09 有紀錄），但沒有資產清單、購入日、預計使用年限、是否分期；展店／裝潢沒有類別 | 用 `ai.decisions` kind=`equipment`／`store` 當投資紀錄主檔（含金額、回收目標、實際成效），`erp_expenses` 的設備支出用 `decision_id` 備註對回去；折舊不做會計處理，只在 `ai_reserve_check` 的回收期計算用 |

結論：v1.1 的準備金規則**現在算不出來**，缺「可用現金」與「固定支出確認」兩項硬資料。補齊方式都是老闆填幾筆資料，不需要改現有表；填齊之後 `ai_reserve_check` 才會給數字，之前一律回「資料不足」。

---

## 12. v1.2 §10 技術整合檢查：研發與商品化功能現況（2026-11-15 實查）

研發紀錄不在 ERP，而在 **FEEDO Flavor Lab**（`~/feedo-flavor-lab`，Next.js，Vercel；**另一個 Supabase 專案**，不是 ERP 的那個）：`fl_projects`（研發專案）→ `fl_experiments`（批次：配方、製程、版本號、狀態 draft／in_progress／completed／archived、萃取量、Brix、每杯用量）→ `fl_ingredients`、`fl_tastings`（1～10 分感官評分）、`fl_photos`；可複製批次成新版本、並排比較 2～4 個批次。RLS 依 owner_id，目前只有老闆在用。

| 項目 | 狀態 | 現況 | 補足方式 |
|---|---|---|---|
| 研發配方紀錄 | ✅ 已完成（在 Flavor Lab） | 專案／批次／原料／評分／照片齊全，2026-10-20 上線，持續在用 | ERP 不重做；`ai.products.lab_ref` 記對應的 project／experiment id |
| 配方版本管理 | ⚠️ 已有功能但分兩處 | Flavor Lab：每個批次有 version、可由舊批次複製成新版本、可比較。ERP：`erp_recipes` 只存**現行版**（`erp_save_recipe` 整支刪了重寫），只有 `updated_at`，沒有歷史 | ERP 端加 `ai.recipe_versions`（每次 `erp_save_recipe` 前把舊列快照存一份，用 trigger 或在 RPC 外包一層，不改原函式簽名），才能回答「歷史成本用的是哪一版配方」 |
| 商品成本計算 | ✅ 已完成 | `erp_recipes × erp_items.cost`，31 支飲料、材料全部有單價；糖按甜度縮、茶葉只算成本不扣庫存；`erp_analytics.items` 回每品項毛利 | 試售品要先在 ERP 建配方才有毛利；Flavor Lab 的原料成本與 ERP 不同步（Lab 目前沒有成本欄） |
| 商品銷售紀錄 | ✅ 已完成 | `erp_pos_sales`（逐杯、甜度冰塊）、`erp_pos_categories`（單品金額）、2026-06 起完整 | 試售品在微碧建品項後自動進來；**品名必須與 `ai.products.pos_name` 一致** |
| 新品試售追蹤 | ⚠️ 已有功能但資料不足 | 可用 `erp_campaign_report(p_from,p_to,p_item)` 看活動期 vs 基準期（含排擠效應的 up／down 清單）；交接紀錄裡已有「上架 4 週看日均杯數」的人工做法（厚奶茶）。沒有「這是試售品」的標記、沒有試售成本、沒有顧客反應欄位、沒有回購資料 | `ai.products.trial` ＋ `ai_product_metrics`；顧客反應用 `ai.knowledge` 或試售紀錄人工填；回購率不做 |
| 研發與上市決策紀錄 | ❌ 尚未建立 | 決策散在交接文件與對話；ERP 沒有任何決策表 | `ai.decisions`＋`ai.products.decision_id`＋`ai.product_stage_log` |
| 商品負責人及審核流程 | ❌ 尚未建立 | ERP 只有 staff／manager／owner 三種角色；沒有「產品負責人」欄位；沒有階段審核 | `ai.products.owner_role`＋`ai.product_stage_log.checklist`；審核就是 owner 在決策頁把 stage 往前移並填 checklist，不另做簽核系統 |

**Flavor Lab 與 ERP 的連接方式（建議最簡單的）**：不做跨專案資料庫連線。老闆在 Flavor Lab 選定候選版本後，在 ERP 決策頁建 `ai.products`、貼上 experiment id，並照現在的做法在 ERP 建配方。之後若要讓 AI 直接讀 Lab 的批次與評分，再在 Lab 專案加一支唯讀 Edge Function 給 `ai-ask` 當工具（第二期）。

---

## 13. 憲章 v1.0 第十章：七個問題的對應與功能差距總表

憲章 v1.0 整併了 v1.0～v1.2，本節把它第十章要求的七件事對回前面各節，並給一張總表（系統架構見 §1～§4、費用見 §8、階段見 §7）。

### 13.1 七個問題

| 憲章要求 | 做法 | 本文件位置 | 現況 |
|---|---|---|---|
| 安全地讀取現有營運資料 | `ai_*` 唯讀 SECURITY DEFINER 函式 ＋ Edge Function 唯讀連線 ＋ 金額欄位只給 owner ＋ 個資過濾；AI 沒有自由 SQL、沒有寫入工具 | §2、§3、前一份文件 §4.2／§4.7 | 資料已在；函式待建 |
| 建立創辦人決策設定 | `ai.profile`／`ai.rules`／`ai.knowledge`，版本化、`status` 區分已確認與待確認，AI 設定頁（owner only）可檢視、修改、停用（憲章第九章 9） | §2.1、§2.2、§2.5、§5 | 待建；四份檔案已存老闆本機 |
| 保存新品研發與上市決策 | `ai.products`＋`ai.product_stage_log`（五階段、checklist、提案、核准）；研發紀錄沿用 Flavor Lab | §2.9、§12 | 待建；Flavor Lab 已有 |
| 建立 AI 分析與決策紀錄 | `ai.reports`／`ai.questions`／`ai.decisions`／`ai.decision_reviews`／`ai.predictions`，**獨立 `ai` schema**，與 `erp_*` 分開、權限獨立（憲章第十章「獨立且經授權的資料區域」） | §2.3～§2.7 | 待建 |
| 產生每日及每週營運摘要 | `ai-daily-summary`（Apps Script 匯入後觸發）；週一多跑週報段 | §4.1 | 待建；資料已在 |
| 建立財務安全預警 | `ai_reserve_check` ＋ `ai_alerts_pending`，每日摘要帶一行，低於門檻另寄信 | §2.8、§4.1、§11 | 待建；**現金、貸款、固定分類資料尚未存在**，補齊前只會顯示「尚無現金資料」 |
| 讓創辦人核准正式上市 | `ai_product_propose_launch`（店長提案）→ AI 獨立意見 → `ai_product_approve`（owner only，AI 與店長都呼叫不到） | §2.9 | 待建；需先拆 owner／manager 權限 |

### 13.2 功能差距總表（三個狀態）

| 能力 | ✅ 已完成（沿用） | ⚠️ 有功能但資料不足 | ❌ 尚未建立（本案要做） |
|---|---|---|---|
| 營收、杯數、品項、甜度冰塊、時段、客單 | ERP 全部有，2026-06 起完整 | 4～5 月無訂單層 | — |
| 成本、毛利、損益 | ERP 有，2026-10 起完整 | 6～9 月成本不完整；8 月前無開銷 | 配方歷史版本（選配） |
| 庫存、採購、損耗 | ERP 有，10/02 盤點後可信 | 進貨單價紀錄從 9/30 起 | — |
| 現金、固定支出分類、貸款、承諾 | — | 開銷有類別無固定／變動標記；待匯款機制沒在用 | `ai.cash_snapshots`、`ai.obligations`、`ai.expense_class`、`ai_reserve_check` |
| 研發紀錄、配方版本 | Flavor Lab | ERP 配方只有現行版 | `ai.products` 連結 |
| 新品試售與驗證 | 活動對比函式 | 無試售標記、無顧客反應、無回購 | `ai.products.trial`、`ai_product_metrics` |
| 決策與檢討紀錄 | — | — | `ai.decisions`、`decision_reviews`、`predictions` |
| 創辦人設定與規則 | — | — | `ai.profile`、`ai.rules`、`ai.knowledge`、AI 設定頁 |
| 每日／每週摘要、預警 | 規則式經營建議（分析頁） | — | 兩支 Edge Function、Apps Script 觸發 |
| 上市核准流程 | — | 角色只有 staff／manager／owner | `erp_require_owner`、提案與核准 RPC、決策頁 |
| 權限：老闆 vs 店長 | — | 目前相同 | 前端 `isOwner()`、後端 `erp_require_owner` |

### 13.3 費用與階段（彙整）

- 模型費用：每日＋每週摘要每月不到 3 美元；加日常問答每月約 15～40 美元（前一份文件 §4.6）。Supabase 與 Edge Function 在現有方案額度內。
- 開發：§7 三期共約 13 個工作天；第一期（每日分析＋準備金監控）約 5 天，先做先驗。
- 上線順序（老闆定案）：第一期每日／每週摘要＋準備金監控跑兩週 → 第二期新品決策 → 第三期長期記憶與問答 → 2027-01 第一次季度回顧。
