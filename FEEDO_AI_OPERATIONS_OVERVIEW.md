# FEEDO ERP · AI 營運助理 總覽與交接

版本：2026-11-15（唯讀盤點，未修改任何程式或資料）
對象：要讓 AI（ChatGPT、Claude 或自建服務）讀懂 FEEDO ERP 的人與模型
狀態：**評估稿，等老闆確認後才開發**

> 這份文件放得進公開的 GitHub repo，所以**刻意不寫營收、成本、薪資等金額**，只寫資料表、筆數、涵蓋日期與品質判斷。
> 金額類的現況另外用對話或本機文件交給老闆。顧客個資、密碼、API Key 一律不出現。

---

## 0. 一頁摘要

- FEEDO ERP 是一個單檔前端（`index.html`，GitHub Pages）＋ Supabase（專案 `gezzdwwqxysesxoqhabe`，與 feedo-claim／feedo-pet 共用）的店務系統。所有資料表 RLS 全關，前端只能呼叫 `erp_*` RPC（共 42 支）。
- **POS 資料已經自動進來**：微碧每日報表寄到 Gmail → Apps Script 每 15 分鐘掃信 → 呼叫 `erp_pos_import` → `erp_pos_save_orders` → `erp_recipe_deduct`。每天的資料大約在**隔天上午 10:30 前**完整落庫（11 月的 13 個營業日全部由自動匯入帳號寫入，無人工介入）。
- **資料最可信的區段是 2026-10 起**：10 月是第一個完整記開銷、完整扣料、完整記損耗的月份。6～9 月營收與杯數可信，但物料成本與開銷不完整；3～5 月只有部分天數。
- AI 助理**可以直接加在現有 Supabase 上**，不需要新資料庫：用 Edge Function（專案已有 3 支在跑）當安全後端、pg_cron（已在用）排程、新增一組 `ai_*` 唯讀 RPC 和一張分析紀錄表即可。
- 建議分 4 個階段，第一階段是**資料整備**（不寫程式），第二階段先做**每日摘要**，再做問答，最後才做展店與投資評估。
- API 費用：每日摘要加上日常問答，以 Anthropic 現行牌價估算約 **每月 10～45 美元**（詳見 §4.6）。

---

## 1. 現有 ERP 功能（都已上線）

| 區 | 頁面 | 功能 | 對應 RPC |
|---|---|---|---|
| 今天 | 煮茶 | 按桶登記煮茶（拼茶自動拆原料扣料）、補登、明日建議備量＋PDF、奶蓋打製杯數、今日營收（店長） | `erp_log_brew`、`erp_brew_list`、`erp_cap_*` |
| 今天 | 叫貨 | 依「還能撐幾天」判斷該叫貨、扣在途量、複製叫貨訊息、標記已叫／到貨／取消 | `erp_place_orders`、`erp_cancel_order`、`erp_log_move` |
| 今天 | 進出 | 進貨（可填單價，移動平均更新成本）、用量；可用瓶／包／箱填 | `erp_log_move` |
| 今天 | 庫存 | 餘額、該叫貨、庫存總值（店長）、記損耗／報廢（含奶蓋整鍋、試喝整杯）、月度盤點＋列印盤點單、品項主檔、POS 品項對應、飲料配方 | `erp_stocktake`、`erp_save_item`、`erp_waste_*`、`erp_pos_map_item`、`erp_save_recipe` |
| 帳務 | 報表 | 標準會計格式損益表（營收 → 物料成本 → 毛利 → 費用 → 本期損益）、各月損益、當月營運六格（杯數／訂單／客單價／每杯均價／環保杯／周邊）、營收組成、熱門品項、每日營收、開銷明細、匯出月報表 CSV、手動匯入微碧報表、營收對帳提醒 | `erp_month_report`、`erp_month_series`、`erp_revenue_gaps`、`erp_pos_import` |
| 帳務 | 分析 | 期間 3／6／12 個月；規則式經營建議（10 條規則，不是 LLM）、月趨勢、星期表現（近 4 週 vs 之前）、賣什麼賺錢（品項毛利）、時段、活動對比、人力估算、一單買多少、客人怎麼點（甜度冰塊）、退燒品項 | `erp_analytics`、`erp_order_analytics`、`erp_campaign_report`、`erp_get_settings` |
| 帳務 | 開銷 | 記開銷（8 類：房租／水電／人事薪資／廠商貨款／行銷／設備／稅金／雜支）、選日期補登、待匯款清單 | `erp_add_expense`、`erp_delete_expense` |
| 帳務 | 月結 | 廠商月結對帳（系統累計 vs 廠商帳單） | 讀取 bootstrap |
| 自動 | Gmail 匯入 | 每 15 分鐘掃信、營運總表對帳（對不上就不匯）、跨夜報表防護、30 天舊信停止重試、失敗寄信 | `automation/weiby-gmail-import.gs` |
| 自動 | 扣料 | 紙杯每杯自動扣（自帶環保杯不扣）、周邊賣一件扣一件、飲料配方扣料（糖按甜度縮） | `erp_pos_import`、`erp_recipe_deduct` |

### 1.1 四大主題的完成度

| 主題 | 狀態 | 說明 |
|---|---|---|
| 原料、庫存、採購、供應商 | ✅ 功能完整 | 流水帳庫存（只增不刪）、盤點寫調整不覆蓋、叫貨單位／盤點單位／庫存單位三套分開、16 家供應商。**叫貨單功能實際很少用**（`erp_orders` 只有 8 筆且全部取消），店家靠「複製訊息」叫貨。 |
| 商品配方與成本 | ✅ 功能完整 | 31 支飲料、145 列配方，全部材料都有單位成本；茶葉只算成本不扣庫存（煮茶頁扣）；奶蓋、拼茶、厚奶茶都已建。 |
| 營收、支出、毛利、淨利 | ✅ 功能完整，資料從 2026-10 起才完整 | 損益表已是會計格式；「廠商貨款」刻意不算進費用（成本從耗料算，避免重複）。 |
| 其他管理功能 | ✅ | 人力估算、活動對比、退燒品項、客單分析、經營建議（規則式）。權限兩層（店長／店員），**老闆與店長目前權限相同**。 |

---

## 2. 資料庫架構

### 2.1 ERP 資料表（public schema，`erp_` 前綴）

| 資料表 | 主鍵 | 重要欄位 | 關聯 | 實際筆數（2026-11-15） |
|---|---|---|---|---|
| `erp_staff` | user_id | name, role(staff/manager/owner), active | → auth.users | 3（owner 1、自動匯入 manager 1、staff 1） |
| `erp_suppliers` | name | contact, terms_days, active | ← erp_items.supplier | 16 |
| `erp_items` | code | name, cat, unit（庫存單位）, cost（每庫存單位）, safe_qty, supplier, is_tea, pack_g, pos_role(cup/film/bag), order_unit/order_pack（叫貨）, count_unit/count_pack（盤點）, lead_days, cover_days, brew_ml_per_g, avg_per_day_manual, active | → erp_suppliers | 59（55 啟用：茶葉 14、包材 16、周邊 18、乳品 5、配料 4、糖類 2） |
| `erp_stock_moves` | id（前端 uuid） | item_code, kind(brew/use/receive/waste/stocktake), qty_delta, occurred_on, note, buckets, unit_cost, created_by | → erp_items | 1,948 |
| `erp_orders` | id | item_code, qty, unit, status(pending/received/cancelled), ordered_on, received_on | → erp_items | 8（全部 cancelled） |
| `erp_expenses` | id | spent_on, cat, amount, payee, method, paid | → auth.users | 86（2026-09 起） |
| `erp_revenue` | revenue_on | amount, note（來源）, updated_by | — | 172 天 |
| `erp_pos_imports` | id | source, file_name, file_hash（唯一）, date_from/to, order_count, row_count, revenue, imported_by | → auth.users | 245 |
| `erp_pos_sales` | id | import_id, sales_on, order_no, pos_name, qty, options（甜度／冰塊／封膜／環保杯／贈品）, amount（**恆為 0**） | → erp_pos_imports（cascade） | 37,708 |
| `erp_pos_categories` | id | import_id, sales_on, category（微碧分類）, pos_name, qty, amount（**單品營收唯一來源**） | → erp_pos_imports | 4,415 |
| `erp_pos_item_map` | pos_name | item_code, ignored, category | → erp_items | 59（11 筆對到品項） |
| `erp_pos_orders` | id；自然鍵 (sales_on, order_no, paid_at) 唯一 | paid_at, total, items, channel, served_at | — | 19,046 |
| `erp_recipes` | (pos_name, item_code) | qty, scale_by_sweet, deduct | → erp_items | 145（31 支飲料） |
| `erp_tea_blends` | (blend_code, part_code) | grams | → erp_items ×2 | 7 |
| `erp_cap_log` | id | made_on, cups | → auth.users | 22 |
| `erp_settings` | key | value(jsonb) | — | 2（labor、campaigns） |

衍生檢視：`erp_v_balance`（餘額＝異動加總）、`erp_v_usage`（近 28 天實際日用量）、`erp_v_on_order`（在途量換算回庫存單位）、`erp_v_items`（前端用的完整品項狀態）。

### 2.2 關聯圖（文字版）

```
auth.users ─┬─ erp_staff (role)
            ├─ erp_stock_moves.created_by / erp_expenses.created_by / erp_revenue.updated_by
            └─ erp_pos_imports.imported_by

erp_suppliers ──< erp_items ──< erp_stock_moves      (庫存＝sum(qty_delta))
                     │  ──< erp_orders
                     │  ──< erp_recipes (pos_name ↔ 微碧品名)
                     │  ──< erp_tea_blends (茶桶 → 原料)
                     └──< erp_pos_item_map (微碧品名 → 品項，周邊用)

erp_pos_imports ──< erp_pos_sales      (逐品項逐單，無金額)
                ──< erp_pos_categories (逐品項小計，有金額，一份報表一組)
erp_pos_orders                          (逐單：時間、總價、件數；由匯入後另外 upsert)
erp_revenue                             (一天一筆，匯入時以 POS 總價覆蓋)
```

**同一個 Supabase 專案裡的其他系統**（AI 之後可能用到，但目前與 ERP **沒有任何關聯鍵**）：
`public.claims`／`slots`／`inventory`（杯套領取站）、`pet.members`（1,321 位會員）、`pet.member_items`、`pet.lifetime`、`pet.room_state` 等（寵物房間）。POS 訂單沒有會員編號，所以目前看不到回頭客。

### 2.3 每日打烊資料怎麼進 ERP

```
微碧 POS 打烊 → 報表信（訂單列表／營運總表／交易列表 三個 CSV）→ feedotea@gmail.com
   → Google Apps Script（每 15 分鐘）
      1. 解析「訂單列表」：排除取消單；日期以付款時間為準，沒有就退回確認／取單／成立時間；招待單「多一格」從右邊對回
      2. 用「營運總表」的訂單數與營業額回驗，對不上就不匯、不打標籤、下次再試
      3. erp_pos_import  → erp_pos_imports / erp_pos_sales / erp_pos_categories / erp_pos_item_map.category / erp_revenue
                         → erp_stock_moves（紙杯自動扣、周邊賣一件扣一件，note='POS自動扣料'）
                         → 夾帶日防護：某天訂單數不到庫裡已有的一半就整天跳過
      4. erp_pos_save_orders → erp_pos_orders（自然鍵 upsert）
      5. erp_recipe_deduct   → erp_stock_moves（note='配方自動扣料'，整天重算、可重跑）
   → 會話全部成功才打「ERP已匯入」標籤；失敗寄信通知
```

- 實測落庫時間：11 月每天 **上午 10:12～10:57** 由「自動匯入」帳號寫入（報表信以前一天 18:xx 收攤為區間）。**AI 每日摘要排在 11:00 之後最穩**，或由匯入完成觸發。
- 手動路徑：ERP 報表頁「⬆ 匯入微碧報表」可補匯（**沒有**對帳保護），後台「銷售報表」只能補營收。
- 備援檢查：`erp_revenue_gaps()` 比對營收 vs 訂單總價，差額同時超過 100 元與 5% 才警示。

### 2.4 資料完整度、重複與缺漏（2026-11-15 實查）

**涵蓋期間**

| 資料 | 起 | 迄 | 備註 |
|---|---|---|---|
| 每日營收 `erp_revenue` | 2026-03-13 | 2026-11-15 | 3 月 6 天、4 月 15 天、5 月 16 天為部分；6 月起每月 22～26 天 |
| 品項明細 `erp_pos_sales` | 2026-03-13 | 2026-11-15 | 與營收天數完全一致（沒有「有營收無明細」或反之的日子） |
| 分類小計 `erp_pos_categories` | 2026-03-13 | 2026-11-15 | 飲料三類 168～171 天；周邊只在有賣出的日子出現 |
| 訂單層 `erp_pos_orders` | 2026-03、2026-06 起 | 2026-11-15 | **2026-04 全月與 2026-05 幾乎整月沒有**（30 天有營收但無訂單層）→ 這兩個月沒有時段、客單、人力分析 |
| 煮茶 `brew` | 2026-09-09 | 2026-11-06 | 9 月只有 7 筆，10 月起才天天記 |
| 損耗 `waste` | 2026-10-01 | 2026-11-15 | 10 月起才有 |
| 進貨 `receive` | 2026-09-30 | 2026-11-13 | 之前進貨沒記 |
| 盤點 `stocktake` | 2026-09-11 | 2026-11-13 | 2026-10-02 做過一次完整盤點，負庫存清零 |
| 開銷 `erp_expenses` | 2026-09 | 2026-11 | **2026-08 以前完全沒有**；9 月只記了一部分（人事明顯偏少）；10 月是第一個完整月 |
| 奶蓋打製 `erp_cap_log` | 2026-10-01 | 2026-11-05 | 零星，11 月初之後沒再記 |

**判斷：哪一段可以當真**

| 指標 | 可信起點 | 原因 |
|---|---|---|
| 營收、杯數、品項銷量、甜度冰塊 | 2026-06 | 自動匯入＋對帳保護；6 月前天數不全 |
| 客單價、時段、一單幾件 | 2026-06（4、5 月除外） | 訂單層 4～5 月缺 |
| 物料成本、毛利率 | **2026-10** | 配方 9/26 才匯入、煮茶 10 月才天天記、損耗 10 月才算進成本；6～9 月的物料成本佔比明顯偏低，不是真的毛利高 |
| 營業費用、本期損益 | **2026-10** | 8 月前沒記、9 月不完整 |
| 庫存餘額、可撐幾天 | 2026-10-02 盤點後 | 之前多數品項是負數 |

**重複與異常（已實查）**

- 營收 vs 訂單層對帳：6 月以後只有 **1 天**（2026-10-23）差額超過門檻，其餘全部對得上；31 筆落差全在 4～5 月（訂單層缺）。
- 訂單編號重複：6～8 月各 2～3 筆同日同編號（微碧本身會重複，已用自然鍵處理），不影響金額。
- 品項明細重複列：0。
- 6 月以後**非週二**（週二公休）而沒有營收的日子：6 月 3 天、7 月 2 天、8 月 3 天、10 月 1 天（10-26），9 月與 11 月 0 天。需要老闆確認這 9 天是臨時公休還是漏匯（可從微碧後台匯出補）。
- 庫存：目前只有 1 個品項負數（科克蘭鮮奶 MLK-03），5 個品項從來沒有任何異動；全部品項都有單位成本；2 個品項沒設供應商（JUI-01、PKG-01）。
- 配方：10 月以後賣出但沒配方的飲料只有「奶蓋（招待)」；沒對應分類的品名 2 個。
- 通路欄位 `channel` 幾乎全是「外帶」（外送僅個位數），`served_at` 全空 → **時段分析有，等候時間與通路分析沒有**。
- 個資：`erp_pos_sales.options` 有極少數列含手機號碼（店員備註帶進來）。**送給 AI 前必須過濾備註欄**。
- 叫貨單 8 筆全部取消 → `erp_orders` 不能用來分析採購頻率；採購要看 `receive` 異動與「廠商貨款」開銷。

---

## 3. AI 可以分析的營運數據

| 分析項目 | 狀態 | 資料來源 | 備註 |
|---|---|---|---|
| 每日、每月營業額 | ✅ 已經有資料 | `erp_revenue`、`erp_pos_orders` | 2026-06 起完整；每日對帳機制已存在 |
| 訂單數、客單價、每杯均價、一單幾件 | ✅ 已經有資料 | `erp_pos_orders` | 4～5 月缺訂單層 |
| 時段（每小時單數、尖峰） | ✅ 已經有資料 | `erp_pos_orders.paid_at` | 付款時間，不是出杯時間 |
| 飲料銷量、品項排行、退燒品項 | ✅ 已經有資料 | `erp_pos_sales`、`erp_pos_categories` | 以微碧品名為鍵 |
| 飲料 vs 周邊營收拆分 | ✅ 已經有資料 | `erp_pos_categories.amount` | 唯一有單品金額的表；周邊只在有賣的日子出現 |
| 甜度、冰塊、環保杯、封膜比例 | ✅ 已經有資料 | `erp_pos_sales.options` | |
| 商品毛利（每杯材料成本） | ✅ 已經有資料 | `erp_recipes` × `erp_items.cost` | 配方成本以「現在單價」計算，不是歷史單價 |
| 周邊毛利 | ✅ 已經有資料 | `erp_pos_item_map` → `erp_items.cost` | 杯套佔周邊絕大多數 |
| 月物料成本、毛利率、本期損益 | ⚠️ 有功能但資料不足 | `erp_month_report`、`erp_month_series` | **2026-10 起才可信**；之前月份會高估毛利 |
| 原料消耗（煮茶桶數、配方扣料） | ⚠️ 有功能但資料不足 | `erp_stock_moves(brew/use)` | 10 月起完整；可做「每杯實際耗用 vs 配方理論用量」比對 |
| 庫存餘額、可撐幾天、該叫貨 | ⚠️ 有功能但資料不足 | `erp_v_items` | 10/02 盤點後可信，需每月盤點維持 |
| 損耗率（過期、試喝、招待、奶蓋倒掉） | ⚠️ 有功能但資料不足 | `erp_stock_moves(waste)`、`erp_cap_log` | 10 月起；奶蓋打製 11 月後沒再記 |
| 營運費用（房租、水電、人事…） | ⚠️ 有功能但資料不足 | `erp_expenses` | 9 月起，10 月起完整；6～8 月要補登才有完整年度損益 |
| 現金流（付給廠商、待匯款） | ⚠️ 有功能但資料不足 | `erp_expenses(cat=廠商貨款, paid)` | 只有已記的；沒有銀行對帳 |
| 採購（進貨量、單價走勢） | ⚠️ 有功能但資料不足 | `erp_stock_moves(receive, unit_cost)` | 9/30 起才記進貨；46 筆 |
| 新品銷售表現（上架後日均、活動對比） | ✅ 已經有資料 | `erp_pos_sales` ＋ `erp_campaign_report` | 要注意「剛上架」基準期會低估 |
| 人力成本與排班效率 | ⚠️ 有功能但資料不足 | `erp_settings.labor`、`erp_order_analytics.hours_dow` | 排班工時是手填，`CREW_EFF` 是估值 |
| 回頭客、會員消費 | ❌ 目前沒有功能 | — | POS 訂單無會員編號；feedo-pet 會員表在同一庫但沒接 |
| 等候時間、出杯速度 | ❌ 目前沒有功能 | — | `served_at` 全空（微碧打烊才補） |
| 內用／外送通路分析 | ❌ 目前沒有功能 | — | `channel` 幾乎全是外帶 |
| 單品歷史成本（成本隨進價變動） | ❌ 目前沒有功能 | — | `erp_items.cost` 被移動平均覆蓋，配方成本只有「現在」 |
| 天氣、假日、觀光人潮等外部因素 | ❌ 目前沒有功能 | — | AI 分析季節性時需要另外補 |
| 展店／投資損益兩平試算 | ❌ 目前沒有功能 | — | 需要老闆提供租金、裝潢、人力假設，系統沒有地方存 |

---

## 4. AI 營運助理的建立方式

### 4.1 結論

**可以直接在現有 Supabase 上加，不需要新資料庫、不需要改 POS 串接、不需要動現有 42 支 RPC。** 專案已經具備三個現成元件：

1. **Edge Functions**（Deno）：專案已部署 `register`、`line-verify`、`pet-room` 三支，API Key 放 Supabase secrets，不會進前端。
2. **pg_cron**：專案已有一個每日排程在跑（個資清除），可直接加「每日摘要」排程。
3. **RPC-only 架構**：要給 AI 的資料只要再寫一組 `ai_*` 唯讀函式，權限模型跟現有 `erp_*` 一樣。

### 4.2 系統架構（建議）

```
┌────────────────────────────────────────────────────────────────┐
│ 資料層（現有，不動）                                             │
│   erp_* 資料表 ＋ erp_* RPC ＋ Apps Script 自動匯入                │
├────────────────────────────────────────────────────────────────┤
│ 新增：AI 唯讀資料層（SQL，一支 33_ai_readonly.sql）                │
│   schema ai：                                                    │
│   • ai_daily_facts(p_date)      一天的事實：營收、單數、杯數、分類、  │
│                                 前 10 品項、物料成本、損耗、庫存警示 │
│   • ai_month_facts(p_month)     月損益、各類費用、毛利率、日均        │
│   • ai_item_margin()            每支飲料的材料成本與毛利（現價）      │
│   • ai_inventory_status()       餘額、可撐幾天、該叫貨、負庫存        │
│   • ai_sales_series(p_from,p_to) 逐日序列，給趨勢與異常偵測用         │
│   全部 SECURITY DEFINER、STABLE、只 select；品名備註欄先去除個資；     │
│   金額欄位依呼叫者角色決定是否回傳（owner 才有）                      │
│                                                                  │
│   • ai_reports   表：每次分析的輸入快照、模型、輸出、token、成本、狀態 │
│   • ai_questions 表：問答紀錄（誰問、問什麼、用了哪些 facts、答案）    │
│   • ai_scenarios 表：新品／設備／展店的假設與 AI 評估，之後比對實際     │
├────────────────────────────────────────────────────────────────┤
│ 新增：安全後端（Supabase Edge Functions）                          │
│   • ai-daily-summary  pg_cron 11:00 觸發 → 讀 ai_daily_facts        │
│                       → 呼叫模型 → 寫 ai_reports → 寄給老闆          │
│   • ai-ask            ERP 前端或 ChatGPT/Claude 連接器呼叫            │
│                       驗 JWT → 查 erp_staff.role → 只開放 ai_* 工具   │
│                       → 模型以 tool use 取數 → 回答 → 寫 ai_questions │
│   模型 API Key 只存在 Edge Function secrets                          │
├────────────────────────────────────────────────────────────────┤
│ 呈現層                                                            │
│   • ERP 報表頁新增「AI 摘要」卡（owner 才看得到財務段落）             │
│   • ERP 分析頁新增「問 AI」輸入框                                   │
│   • （選配）ChatGPT 自訂 GPT 的 Action／MCP 連接器指向 ai-ask         │
└────────────────────────────────────────────────────────────────┘
```

**為什麼不讓 AI 直接下 SQL**：自由 SQL 會讓模型自己拼數字、也可能碰到個資欄位。固定的 `ai_*` 工具讓每個數字都能追溯到一支函式與一段日期，「不可自行編造營收或成本」靠這個做到，而不是靠提示詞。第二階段若真的需要自由查詢，再加一個 `ai_sql(p_query)`，限制在 `set transaction read only`＋`statement_timeout`＋獨立唯讀角色。

### 4.3 讓 ChatGPT／Claude 唯讀取得資料的三種方式

| 方式 | 做法 | 優點 | 缺點 | 建議 |
|---|---|---|---|---|
| A. 自訂 GPT／Claude 專案 ＋ Action（HTTPS） | 把 `ai-ask` 或一組 `ai-facts` 端點用 OpenAPI 描述，給 ChatGPT 自訂 GPT 當 Action；驗證用專屬 API token（存 Supabase secrets，與老闆帳號綁定） | 不用寫對話介面；老闆用習慣的 ChatGPT 就能問 | 需要付費方案；token 要管好；每次對話重抓資料 | **第三階段做**，給老闆用 |
| B. MCP 伺服器 | 同一支 Edge Function 實作 MCP（Claude、ChatGPT 開發者模式都支援），工具就是 `ai_*` | 工具定義一次、兩邊都能用 | 設定門檻較高 | 與 A 二選一 |
| C. 排程產出摘要 | pg_cron → Edge Function → 模型 → 寄信／存表 | 最簡單、成本最低、不需要互動 | 不能追問 | **第二階段先做** |

三種都走同一個 Edge Function，資料永遠不會從前端出去。**不建議**把 Supabase anon key 或 service key 交給任何外部 AI 平台，也不建議匯出 CSV 丟進對話（會把個資一起帶出去，也沒有紀錄）。

### 4.4 區分「實際數據、推估、建議」

每次模型輸出固定用結構化 JSON，三段分開存：

```json
{
  "facts":           [{ "metric": "營收", "value": 0, "source": "ai_daily_facts", "date_range": "2026-11-14", "unit": "NTD" }],
  "estimates":       [{ "claim": "…", "basis": "近 4 週同星期平均", "confidence": "中" }],
  "recommendations": [{ "action": "…", "expected_impact": "…", "check_after": "2 週" }],
  "anomalies":       [{ "metric": "…", "observed": 0, "expected": 0, "rule": "低於近 4 週同星期平均 25%" }]
}
```

後端在存檔前做一道檢查：`facts` 裡的每個數字必須能在當次送給模型的資料快照裡找到，找不到就標記 `unverified` 並在畫面上灰掉。這比提示詞可靠，也讓「AI 說的 vs 系統算的」永遠對得起來。

### 4.5 開發階段

| 階段 | 內容 | 要動什麼 | 預估工時 | 前置 |
|---|---|---|---|---|
| **0. 資料整備**（不寫程式） | 確認 9 天非週二缺口；補 6～8 月開銷（老闆決定要不要）；MLK-03 負庫存盤點；「奶蓋（招待)」建配方或設不對應；兩個品項補供應商；確認周邊 11 月銷售是否正常 | 用現有 ERP 畫面操作 | 店長 1～2 小時／老闆 1 小時 | — |
| **1. AI 唯讀資料層** | `supabase/33_ai_readonly.sql`：`ai` schema、5 支 `ai_*` 函式、3 張紀錄表、RLS deny-all、個資過濾、角色分流 | 只新增，不改既有物件 | 1～2 天；用回滾乾跑測試 | 階段 0 |
| **2. 每日摘要** | Edge Function `ai-daily-summary`、pg_cron 11:00、寄信給老闆（沿用 Gmail 或 Supabase SMTP）、ERP 報表頁「AI 摘要」卡（owner only） | 新 Edge Function、`index.html` 加一張卡 | 2～3 天 | 階段 1；模型 API Key |
| **3. 問答與連接器** | Edge Function `ai-ask`（tool use 只掛 `ai_*`）、分析頁「問 AI」、問答紀錄；選配：自訂 GPT Action 或 MCP | 新 Edge Function、前端一個輸入框 | 3～5 天 | 階段 2 跑穩兩週 |
| **4. 決策評估** | `ai_scenarios`：新品試算（配方成本 → 建議售價 → 損益兩平杯數）、設備投資回收、展店損益兩平（租金、裝潢、人力假設由老闆輸入）；每季比對「當時評估 vs 實際」 | SQL ＋ 前端表單 | 3～5 天 | 至少 3 個完整月的損益資料（預計 2027-01 之後） |

每日摘要的內容建議（第 2 階段）：昨日營收／單數／杯數與近 4 週同星期比較、前 5 品項、周邊件數、異常（低於同星期平均 25%、對帳落差、匯入失敗）、今日該叫貨、本月至今損益與日均、上月同期。

### 4.6 預估 API 費用

以 Anthropic 現行牌價（2026-06 快取：Sonnet 5 每百萬 tokens 輸入 2 美元／輸出 10 美元；Opus 5 輸入 5／輸出 25）估算。OpenAI 同級模型數量級相近，實際以官網為準。

| 用途 | 頻率 | 每次 tokens（輸入／輸出） | Sonnet 5 | Opus 5 |
|---|---|---|---|---|
| 每日摘要 | 30 次／月 | 約 10k／1.5k | 約 1 美元／月 | 約 2.6 美元／月 |
| 月報深度分析 | 1 次／月 | 約 40k／5k | 約 0.13 美元 | 約 0.33 美元 |
| 日常問答 | 假設 15 題／天 | 約 10k／1k | 約 14 美元／月 | 約 34 美元／月 |
| **合計** | | | **約 15 美元／月** | **約 37 美元／月** |

- 每日摘要與月報不急，可走 Batch API 再省一半。
- 系統提示與工具定義固定在前面可用 prompt caching，問答成本再降。
- 若只做第 2 階段（摘要），每月不到 3 美元。
- 若老闆選擇用 ChatGPT 自訂 GPT 問答，API 端只付 facts 查詢的部分，對話費用含在 ChatGPT 訂閱裡。

### 4.7 安全設計

| 項目 | 做法 |
|---|---|
| API Key | 只放 Supabase Edge Function secrets；`index.html` 與 GitHub repo 永遠不出現 |
| 唯讀 | `ai_*` 函式全部 `stable`、只 `select`；Edge Function 用的資料庫連線設 `default_transaction_read_only = on`；AI 的工具清單裡沒有任何寫入函式；初期不開 `ai_sql` |
| 身分 | `ai-ask` 要求 Supabase JWT，查 `erp_staff`；非 staff 直接 401；自訂 GPT 用獨立長 token 對應到老闆帳號，可隨時撤銷 |
| 財務資訊只給老闆 | `erp_staff.role='owner'` 才回金額欄位；店長問到成本或損益時模型只拿到 null（跟現有 `erp_waste_list` 同一套做法）。**前提：先把老闆與店長權限分開**（目前 `isManager()` 把兩者視為相同，後端 `erp_require_manager` 也一樣） |
| 個資 | `ai_*` 函式輸出前移除 `options` 與備註中的電話／姓名；不回 `payee` 以外的個人資料；不碰 `pet.*`、`claims` 表 |
| 資料外流 | 送出的只有彙總數字與品名；不送逐單明細。選模型供應商時確認資料不用於訓練、保留期可設為最短 |
| 紀錄 | 每次呼叫寫 `ai_reports`／`ai_questions`：輸入快照 hash、模型、token、費用、回答、驗證結果；老闆可回看「當時 AI 怎麼說」 |
| 限流與費用上限 | Edge Function 每人每日次數上限；每月 token 上限到了就只出摘要不回答問答 |
| 不改營運資料 | AI 的建議要落地，仍由人在 ERP 畫面操作；AI 沒有任何寫入 `erp_*` 的路徑 |
| 部署 | SQL 照既有流程：寫檔 → 乾跑（結尾 raise exception 回滾）→ 老闆按 Run → 查 catalog 驗證；Edge Function 用 `supabase functions deploy`，secrets 用 dashboard 設 |

---

## 5. 建議的下一步

1. **老闆決定三件事**：要不要補 6～8 月開銷、第一版用哪家模型、第三階段是走 ChatGPT 自訂 GPT 還是 ERP 內建問答。
2. **店長做資料整備**（§4.5 階段 0），不需要寫程式。
3. 確認後，我先交 `supabase/33_ai_readonly.sql` 的乾跑版與 Edge Function 草稿，不碰正式資料。
4. 第 2 階段上線後跑兩週，看摘要有沒有說錯話，再開問答。
5. 2027-01 之後有 3 個完整月損益，再做展店與投資評估模組。

---

## 附錄 A：已部署的 42 支 `erp_*` RPC（M＝店長以上、S＝店員可用、−＝內部）

`erp_add_expense[M]`、`erp_analytics[M]`、`erp_bootstrap[S]`、`erp_brew_list[S]`、`erp_campaign_report[M]`、`erp_cancel_order[S]`、`erp_cap_day[S]`、`erp_cap_log_add[S]`、`erp_cap_log_del[S]`、`erp_cap_range[S]`、`erp_cap_recipe[S]`、`erp_delete_expense[M]`、`erp_delete_item[M]`、`erp_delete_revenue[M]`、`erp_fill_revenue[M]`、`erp_get_settings[S]`、`erp_is_manager[−]`、`erp_is_staff[−]`、`erp_log_brew[S]`、`erp_log_move[S]`、`erp_month_report[M]`、`erp_month_series[M]`、`erp_order_analytics[M]`、`erp_place_orders[S]`、`erp_pos_config[M]`、`erp_pos_import[M]`、`erp_pos_map_item[M]`、`erp_pos_save_orders[M]`、`erp_recipe_deduct[M]`、`erp_recipe_names[S]`、`erp_recipes_config[M]`、`erp_require_manager`、`erp_require_staff`、`erp_revenue_gaps[M]`、`erp_save_item[M]`、`erp_save_recipe[M]`、`erp_set_revenue[M]`、`erp_set_setting[M]`、`erp_stocktake[S]`、`erp_sweet_ratio[−]`、`erp_today[−]`、`erp_waste_delete[S]`、`erp_waste_list[S]`

## 附錄 B：相關檔案

- 前端：`index.html`（單檔，約 4,400 行）
- 後端 SQL：`supabase/01_schema.sql` ～ `32_import_guard.sql`（`supabase/README.md` 的部署表只列到 15，16～32 尚未登記；`24_` 編號重複兩次）
- 自動匯入：`automation/weiby-gmail-import.gs`（線上版與 repo 已於 2026-10-04 同步）
- 使用手冊、成本整理、交接紀錄：在老闆本機，不在 repo

## 附錄 C：已知限制（來自既有交接紀錄，AI 分析時要知道）

- 老闆與店長權限相同；人力產能倍數是估值；活動對比排不掉季節。
- 配方成本用「現在單價」，歷史毛利會跟著現價變。
- 紙杯以外的包材（杯膜、吸管、袋子）改月盤點，不自動扣，叫貨頁對這幾樣靠安全庫存判斷。
- 奶蓋「打製杯數」只登記不扣料；茶葉配方只算成本不扣庫存（煮茶頁按桶扣）。
- 微碧報表跨夜會切成兩封信，歷史上造成過 4 次漏匯，現已有兩道防護；若某天營收異常低，先懷疑匯入而不是生意。
- POS 品項對應清單只列出賣出過的品名，新周邊第一次賣出後才能對應。
