-- =====================================================================
-- FEEDO ERP · 34_ai_read.sql · AI 營運主管 第一期（唯讀資料層）
--
-- 做什麼：給 AI 當「工具」的唯讀函式。每支都只 select、security definer、
--   回 jsonb；金額欄位只在呼叫者是老闆或 service_role 時才回（ai_money_ok）；
--   每支都回 data_quality 陣列，告訴模型哪一段資料不完整。
--   沒有任何自由 SQL，沒有任何寫入。
--
--   ai_daily_facts(p_date)          一天的事實（預設昨天）＋近四週同星期＋本月至今
--   ai_weekly_facts(p_week_start)   一週（週一～週日）vs 前四週
--   ai_month_facts(p_month)         月損益、分類、前十、資料品質
--   ai_sales_series(p_from, p_to)   逐日序列（趨勢、異常用）
--   ai_item_margin(p_days)          每支有配方飲料的材料成本、平均售價、毛利
--   ai_inventory_status()           餘額、可撐幾天、該叫貨、負庫存
--   ai_purchases(p_from, p_to)      進貨與付給廠商
--   ai_expenses(p_month)            開銷（owner only）
--   ai_reserve_check(p_investment)  六個月安全準備金與現金流試算（owner only）
--   ai_alerts_pending()             今天該提醒的事
--   ai_context_bundle(p_scope)      提示詞組裝用：規則＋常識＋資料新鮮度＋準備金狀態
--
-- 前置：33_ai_core.sql（ai schema、ai_money_ok 等）。
-- 部署：同 33。乾跑時把 33（去掉它的 DRY RUN 段）和這份接在一起跑，
--   檔尾 DRY RUN 段會用老闆身分實際呼叫每一支，然後回滾。
-- 中文一律用 chr() 拼，避免貼上時編碼壞掉而靜靜失效。
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. 共用：飲料判定（跟 erp_analytics 同一條推斷）、常數
-- ---------------------------------------------------------------------
-- 有分類就看分類（周邊、袋子不是飲料）；沒分類退回關鍵字：有甜度冰塊選項、或品名含茶／烏龍
create or replace function ai_is_drink(p_name text, p_options text, p_category text) returns boolean
language sql immutable as $$
  select case
    when p_category in (chr(21608)||chr(37002), chr(34955)||chr(23376)) then false   -- 周邊 / 袋子
    when p_category is not null then true
    else coalesce(p_options,'') ~ (chr(29980)||'|'||chr(20912))                     -- 甜 | 冰
      or coalesce(p_name,'') ~ (chr(33590)||'|'||chr(28879)||chr(40845))            -- 茶 | 烏龍
  end;
$$;

-- 資料可信起點（寫死在這裡，之後若回補歷史就改這一處）
create or replace function ai_cost_complete_from() returns date
language sql immutable as $$ select date '2026-10-01'; $$;

-- ---------------------------------------------------------------------
-- 1. ai_daily_facts
-- ---------------------------------------------------------------------
create or replace function ai_daily_facts(p_date date default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare
  r      text := ai_caller_role();
  money  boolean := ai_money_ok();
  d      date := coalesce(p_date, erp_today() - 1);
  mds    text := chr(21608)||chr(37002);
  eco    text := chr(29872)||chr(20445)||chr(26479);
  m0     date := date_trunc('month', d)::date;
  dq     jsonb := '[]'::jsonb;
  rev    numeric; ords int; cups numeric; merch numeric; ecoq numeric;
  ord_tot numeric; imp timestamptz; rev_row boolean;
  same4  jsonb; top jsonb; cats jsonb; cogs numeric; waste numeric; alerts jsonb; mtd jsonb;
begin
  select amount into rev from erp_revenue where revenue_on = d;
  rev_row := found;
  select count(*), coalesce(sum(total),0) into ords, ord_tot from erp_pos_orders where sales_on = d;

  select coalesce(sum(s.qty) filter (where ai_is_drink(s.pos_name, s.options, m.category)),0),
         coalesce(sum(s.qty) filter (where m.category = mds),0),
         coalesce(sum(s.qty) filter (where s.options like '%'||eco||'%'),0)
    into cups, merch, ecoq
    from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
   where s.sales_on = d;

  select max(imported_at) into imp from erp_pos_imports where d between date_from and date_to;

  -- 近四週同星期（只算有資料的那幾天）
  select jsonb_build_object(
           'days', count(*),
           'avg_revenue', case when money then round(avg(x.rev)) end,
           'avg_orders',  round(avg(x.ords),1),
           'avg_cups',    round(avg(x.cups),1))
    into same4
    from (select r2.amount as rev,
                 (select count(*) from erp_pos_orders o where o.sales_on = r2.revenue_on) as ords,
                 (select coalesce(sum(s.qty),0) from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
                   where s.sales_on = r2.revenue_on and ai_is_drink(s.pos_name, s.options, m.category)) as cups
            from erp_revenue r2
           where r2.revenue_on in (d-7, d-14, d-21, d-28)) x;

  select coalesce(jsonb_agg(jsonb_build_object('name', z.pos_name, 'qty', z.q) order by z.q desc), '[]'::jsonb)
    into top
    from (select s.pos_name, sum(s.qty) q
            from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
           where s.sales_on = d and ai_is_drink(s.pos_name, s.options, m.category)
           group by s.pos_name order by q desc limit 10) z;

  select coalesce(jsonb_agg(jsonb_build_object('category', z.category, 'qty', z.q,
                              'amount', case when money then z.a end) order by z.a desc), '[]'::jsonb)
    into cats
    from (select category, sum(qty) q, sum(amount) a from erp_pos_categories where sales_on = d group by category) z;

  select coalesce(round(sum(-x.qty_delta * i.cost)),0),
         coalesce(round(sum(-x.qty_delta * i.cost) filter (where x.kind = 'waste')),0)
    into cogs, waste
    from erp_stock_moves x join erp_items i on i.code = x.item_code
   where x.occurred_on = d and x.kind in ('brew','use','waste') and x.qty_delta < 0;

  -- 庫存警示：負數、或撐不過到貨天數＋2 天（排除拼茶桶；「自己拼自己」的茶葉不算桶）
  select coalesce(jsonb_agg(jsonb_build_object('code', v.code, 'name', v.name, 'bal', v.bal, 'unit', v.unit,
            'days_left', case when v.avg_per_day > 0 then round(v.bal / v.avg_per_day, 1) end,
            'on_order', v.on_order) order by v.bal), '[]'::jsonb)
    into alerts
    from (select * from erp_v_items v
           where not exists (select 1 from erp_tea_blends b where b.blend_code = v.code and b.part_code <> v.code)
             and (v.bal < 0 or (v.avg_per_day > 0 and v.bal / v.avg_per_day <= v.lead_days + 2))
           order by v.bal limit 12) v;

  -- 本月至今
  select jsonb_build_object(
           'month', to_char(m0,'YYYY-MM'),
           'days', count(*),
           'revenue', case when money then sum(amount) end,
           'avg_per_day', case when money then round(sum(amount)/nullif(count(*),0)) end)
    into mtd from erp_revenue where revenue_on >= m0 and revenue_on <= d;

  if not rev_row and ords = 0 and extract(dow from d) = 2 then dq := dq || '"closed_tuesday"'::jsonb; end if;
  if not rev_row and ords = 0 and extract(dow from d) <> 2 then dq := dq || '"no_data_for_day"'::jsonb; end if;
  if rev_row and ords > 0 and abs(coalesce(rev,0) - ord_tot) > greatest(100, coalesce(rev,0)*0.05) then dq := dq || '"revenue_orders_mismatch"'::jsonb; end if;
  if d < ai_cost_complete_from() then dq := dq || '"cost_incomplete_before_2026-10"'::jsonb; end if;
  if imp is null and rev_row then dq := dq || '"import_record_missing"'::jsonb; end if;

  return jsonb_build_object(
    'date', d, 'dow', extract(dow from d)::int,
    'revenue', case when money then rev end,
    'orders', ords, 'cups', cups, 'merch_qty', merch, 'eco_cups', ecoq,
    'avg_ticket', case when money and ords > 0 then round(coalesce(rev,0)/ords) end,
    'orders_total', case when money then ord_tot end,
    'imported_at', imp,
    'same_weekday_4w', same4,
    'top_items', top, 'categories', cats,
    'cogs', case when money then cogs end, 'waste_cost', case when money then waste end,
    'inventory_alerts', alerts,
    'mtd', mtd,
    'caller', r, 'data_quality', dq);
end $$;

-- ---------------------------------------------------------------------
-- 2. ai_weekly_facts：p_week_start 是週一；預設上一個完整週
-- ---------------------------------------------------------------------
create or replace function ai_weekly_facts(p_week_start date default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare
  money boolean := ai_money_ok();
  ws date := coalesce(p_week_start, (date_trunc('week', erp_today())::date - 7));
  we date := ws + 6;
  mds text := chr(21608)||chr(37002);
  cur jsonb; prev jsonb; days jsonb; top jsonb; dq jsonb := '[]'::jsonb;
  cogs numeric; waste numeric;
begin
  perform ai_caller_role();
  if extract(dow from ws) <> 1 then
    raise exception 'p_week_start must be a Monday' using errcode = '22023';
  end if;

  with wk as (
    select r.revenue_on d, r.amount rev,
           (select count(*) from erp_pos_orders o where o.sales_on = r.revenue_on) ords,
           (select coalesce(sum(s.qty),0) from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
             where s.sales_on = r.revenue_on and ai_is_drink(s.pos_name, s.options, m.category)) cups,
           (select coalesce(sum(s.qty),0) from erp_pos_sales s join erp_pos_item_map m on m.pos_name = s.pos_name
             where s.sales_on = r.revenue_on and m.category = mds) merch
      from erp_revenue r where r.revenue_on between ws and we)
  select jsonb_build_object('days', count(*), 'revenue', case when money then sum(rev) end,
                            'orders', sum(ords), 'cups', sum(cups), 'merch_qty', sum(merch),
                            'avg_per_day', case when money then round(sum(rev)/nullif(count(*),0)) end),
         coalesce(jsonb_agg(jsonb_build_object('date', d, 'dow', extract(dow from d)::int,
                            'revenue', case when money then rev end, 'orders', ords, 'cups', cups, 'merch_qty', merch)
                            order by d), '[]'::jsonb)
    into cur, days from wk;

  -- 前四週的「每週平均」
  with wk as (
    select r.revenue_on d, r.amount rev,
           (select count(*) from erp_pos_orders o where o.sales_on = r.revenue_on) ords,
           (select coalesce(sum(s.qty),0) from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
             where s.sales_on = r.revenue_on and ai_is_drink(s.pos_name, s.options, m.category)) cups
      from erp_revenue r where r.revenue_on between ws - 28 and ws - 1)
  select jsonb_build_object('weeks', 4, 'days', count(*),
                            'revenue_per_week', case when money then round(sum(rev)/4) end,
                            'orders_per_week', round(sum(ords)/4.0), 'cups_per_week', round(sum(cups)/4.0),
                            'avg_per_day', case when money then round(sum(rev)/nullif(count(*),0)) end)
    into prev from wk;

  -- 本週前十 vs 前四週週均
  select coalesce(jsonb_agg(jsonb_build_object('name', z.n, 'qty', z.q, 'prev_week_avg', z.p) order by z.q desc), '[]'::jsonb)
    into top
    from (select s.pos_name n, sum(s.qty) filter (where s.sales_on >= ws) q,
                 round(sum(s.qty) filter (where s.sales_on < ws) / 4.0, 1) p
            from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
           where s.sales_on between ws - 28 and we and ai_is_drink(s.pos_name, s.options, m.category)
           group by s.pos_name having sum(s.qty) filter (where s.sales_on >= ws) > 0
           order by q desc limit 10) z;

  select coalesce(round(sum(-x.qty_delta * i.cost)),0),
         coalesce(round(sum(-x.qty_delta * i.cost) filter (where x.kind = 'waste')),0)
    into cogs, waste
    from erp_stock_moves x join erp_items i on i.code = x.item_code
   where x.occurred_on between ws and we and x.kind in ('brew','use','waste') and x.qty_delta < 0;

  if ws < ai_cost_complete_from() then dq := dq || '"cost_incomplete_before_2026-10"'::jsonb; end if;
  if we >= erp_today() then dq := dq || '"week_not_finished"'::jsonb; end if;

  return jsonb_build_object('week_start', ws, 'week_end', we, 'current', cur, 'previous_4w', prev,
                            'days', days, 'top_items', top,
                            'cogs', case when money then cogs end, 'waste_cost', case when money then waste end,
                            'data_quality', dq);
end $$;

-- ---------------------------------------------------------------------
-- 3. ai_month_facts
-- ---------------------------------------------------------------------
create or replace function ai_month_facts(p_month text default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare
  money boolean := ai_money_ok();
  m0 date := coalesce(to_date(p_month || '-01', 'YYYY-MM-DD'), date_trunc('month', erp_today())::date);
  m1 date := (m0 + interval '1 month')::date;
  mds text := chr(21608)||chr(37002);
  vend text := chr(24288)||chr(21830)||chr(36008)||chr(27454);
  rev numeric; days int; ords int; cups numeric; merch numeric;
  cogs numeric; waste numeric; opex numeric; vendor numeric; expn int;
  bycat jsonb; opexcat jsonb; top jsonb; dq jsonb := '[]'::jsonb;
begin
  perform ai_caller_role();
  select coalesce(sum(amount),0), count(*) into rev, days from erp_revenue where revenue_on >= m0 and revenue_on < m1;
  select count(*) into ords from erp_pos_orders where sales_on >= m0 and sales_on < m1;
  select coalesce(sum(s.qty) filter (where ai_is_drink(s.pos_name, s.options, m.category)),0),
         coalesce(sum(s.qty) filter (where m.category = mds),0)
    into cups, merch
    from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
   where s.sales_on >= m0 and s.sales_on < m1;

  select coalesce(round(sum(-x.qty_delta * i.cost)),0),
         coalesce(round(sum(-x.qty_delta * i.cost) filter (where x.kind = 'waste')),0)
    into cogs, waste
    from erp_stock_moves x join erp_items i on i.code = x.item_code
   where x.occurred_on >= m0 and x.occurred_on < m1 and x.kind in ('brew','use','waste') and x.qty_delta < 0;

  select coalesce(sum(amount) filter (where cat <> vend),0), coalesce(sum(amount) filter (where cat = vend),0), count(*)
    into opex, vendor, expn
    from erp_expenses where spent_on >= m0 and spent_on < m1;

  select coalesce(jsonb_agg(jsonb_build_object('cat', z.cat, 'amount', z.a) order by z.a desc), '[]'::jsonb)
    into opexcat
    from (select cat, sum(amount) a from erp_expenses where spent_on >= m0 and spent_on < m1 and cat <> vend group by cat) z;

  select coalesce(jsonb_agg(jsonb_build_object('category', z.category, 'qty', z.q,
                              'amount', case when money then z.a end,
                              'share', case when money and rev > 0 then round(100*z.a/rev,1) end) order by z.a desc), '[]'::jsonb)
    into bycat
    from (select category, sum(qty) q, sum(amount) a from erp_pos_categories
           where sales_on >= m0 and sales_on < m1 group by category) z;

  select coalesce(jsonb_agg(jsonb_build_object('name', z.pos_name, 'qty', z.q) order by z.q desc), '[]'::jsonb)
    into top
    from (select s.pos_name, sum(s.qty) q
            from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
           where s.sales_on >= m0 and s.sales_on < m1 and ai_is_drink(s.pos_name, s.options, m.category)
           group by s.pos_name order by q desc limit 10) z;

  if m0 < ai_cost_complete_from() then dq := dq || '"cost_incomplete_before_2026-10"'::jsonb; end if;
  if expn = 0 then dq := dq || '"no_expenses_recorded"'::jsonb; end if;
  if m1 > erp_today() then dq := dq || '"month_in_progress"'::jsonb; end if;
  if ords = 0 and days > 0 then dq := dq || '"no_order_level_data"'::jsonb; end if;

  return jsonb_build_object(
    'month', to_char(m0,'YYYY-MM'), 'days', days, 'orders', ords, 'cups', cups, 'merch_qty', merch,
    'revenue', case when money then rev end,
    'avg_per_day', case when money then round(rev/nullif(days,0)) end,
    'avg_ticket', case when money and ords > 0 then round(rev/ords) end,
    'cogs', case when money then cogs end,
    'cogs_pct', case when money and rev > 0 then round(100*cogs/rev,1) end,
    'waste_cost', case when money then waste end,
    'gross_profit', case when money then rev - cogs end,
    'opex', case when money then opex end,
    'opex_by_cat', case when money then opexcat end,
    'vendor_payments', case when money then vendor end,
    'profit', case when money then rev - cogs - opex end,
    'profit_pct', case when money and rev > 0 then round(100*(rev - cogs - opex)/rev,1) end,
    'by_category', bycat, 'top_items', top,
    'data_quality', dq);
end $$;

-- ---------------------------------------------------------------------
-- 4. ai_sales_series：逐日（最多 400 天）
-- ---------------------------------------------------------------------
create or replace function ai_sales_series(p_from date, p_to date default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare money boolean := ai_money_ok(); t date := coalesce(p_to, erp_today() - 1);
        mds text := chr(21608)||chr(37002);
begin
  perform ai_caller_role();
  if p_from is null or t < p_from or t - p_from > 400 then
    raise exception 'range must be 1..400 days' using errcode = '22023';
  end if;
  return jsonb_build_object('from', p_from, 'to', t,
    'days', coalesce((select jsonb_agg(jsonb_build_object(
        'date', r.revenue_on, 'dow', extract(dow from r.revenue_on)::int,
        'revenue', case when money then r.amount end,
        'orders', (select count(*) from erp_pos_orders o where o.sales_on = r.revenue_on),
        'cups', (select coalesce(sum(s.qty),0) from erp_pos_sales s left join erp_pos_item_map m on m.pos_name = s.pos_name
                  where s.sales_on = r.revenue_on and ai_is_drink(s.pos_name, s.options, m.category)),
        'merch_qty', (select coalesce(sum(s.qty),0) from erp_pos_sales s join erp_pos_item_map m on m.pos_name = s.pos_name
                  where s.sales_on = r.revenue_on and m.category = mds)) order by r.revenue_on)
      from erp_revenue r where r.revenue_on between p_from and t), '[]'::jsonb),
    'data_quality', case when p_from < ai_cost_complete_from() then '["cost_incomplete_before_2026-10"]'::jsonb else '[]'::jsonb end);
end $$;

-- ---------------------------------------------------------------------
-- 5. ai_item_margin：有配方的飲料，材料成本（7 分甜）＋包材，平均售價來自營運總表小計
-- ---------------------------------------------------------------------
create or replace function ai_item_margin(p_days int default 90) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare money boolean := ai_money_ok(); d0 date := erp_today() - greatest(7, least(p_days, 365));
        pack numeric;
begin
  perform ai_caller_role();
  select coalesce(sum(cost),0) into pack from erp_items where pos_role in ('cup','film') and active;
  return jsonb_build_object('since', d0, 'pack_cost_per_cup', case when money then round(pack,2) end,
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'name', z.pos_name,
        'qty', z.qty,
        'cost', case when money then z.cost end,
        'price', case when money then z.price end,
        'margin', case when money and z.price is not null then round(z.price - z.cost, 1) end,
        'margin_pct', case when money and z.price > 0 then round(100*(z.price - z.cost)/z.price, 1) end,
        'n_ingredients', z.n) order by z.qty desc nulls last)
      from (
        select r.pos_name,
               round(sum(r.qty * i.cost * case when r.scale_by_sweet then 0.7 else 1 end) + pack, 2) cost,
               count(*) n,
               (select sum(c.qty) from erp_pos_categories c where c.pos_name = r.pos_name and c.sales_on >= d0) qty,
               (select round(sum(c.amount)/nullif(sum(c.qty),0)) from erp_pos_categories c
                 where c.pos_name = r.pos_name and c.sales_on >= d0 and c.qty > 0) price
          from erp_recipes r join erp_items i on i.code = r.item_code
         group by r.pos_name) z), '[]'::jsonb),
    'data_quality', '["cost_uses_current_unit_prices","sweetness_assumed_0.7"]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 6. ai_inventory_status
-- ---------------------------------------------------------------------
create or replace function ai_inventory_status() returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare money boolean := ai_money_ok();
begin
  perform ai_caller_role();
  return jsonb_build_object(
    'as_of', erp_today(),
    'stock_value', case when money then (select round(sum(v.bal * v.cost)) from erp_v_items v where v.bal > 0) end,
    'negative', (select count(*) from erp_v_items v where v.bal < 0
                  and not exists (select 1 from erp_tea_blends b where b.blend_code = v.code and b.part_code <> v.code)),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'code', v.code, 'name', v.name, 'cat', v.cat, 'unit', v.unit,
        'bal', v.bal, 'safe_qty', v.safe_qty,
        'avg_per_day', v.avg_per_day, 'avg_is_actual', v.avg_is_actual,
        'days_left', case when v.avg_per_day > 0 then round(v.bal / v.avg_per_day, 1) end,
        'lead_days', v.lead_days,
        'needs_order', (v.bal < 0 or v.bal <= v.safe_qty or (v.avg_per_day > 0 and v.bal / v.avg_per_day <= v.lead_days + 2)),
        'on_order', v.on_order,
        'supplier', v.supplier) order by v.cat, v.sort_order, v.code)
      from erp_v_items v
      where not exists (select 1 from erp_tea_blends b where b.blend_code = v.code and b.part_code <> v.code)), '[]'::jsonb),
    'data_quality', '["balances_reliable_after_2026-10-02_stocktake","packaging_except_cups_counted_monthly"]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 7. ai_purchases：進貨（receive）與付給廠商（開銷「廠商貨款」）
-- ---------------------------------------------------------------------
create or replace function ai_purchases(p_from date, p_to date default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare money boolean := ai_money_ok(); t date := coalesce(p_to, erp_today());
        vend text := chr(24288)||chr(21830)||chr(36008)||chr(27454);
begin
  perform ai_caller_role();
  return jsonb_build_object('from', p_from, 'to', t,
    'receipts', coalesce((select jsonb_agg(jsonb_build_object(
        'code', z.item_code, 'name', z.name, 'unit', z.unit, 'supplier', z.supplier,
        'qty', z.q, 'times', z.n,
        'amount', case when money then z.amt end,
        'last_unit_cost', case when money then z.last_cost end,
        'last_on', z.last_on) order by z.amt desc nulls last)
      from (select x.item_code, i.name, i.unit, i.supplier, sum(x.qty_delta) q, count(*) n,
                   round(sum(x.qty_delta * x.unit_cost)) amt,
                   (array_agg(x.unit_cost order by x.occurred_on desc))[1] last_cost,
                   max(x.occurred_on) last_on
              from erp_stock_moves x join erp_items i on i.code = x.item_code
             where x.kind = 'receive' and x.occurred_on between p_from and t
             group by x.item_code, i.name, i.unit, i.supplier) z), '[]'::jsonb),
    'vendor_payments', case when money then coalesce((select jsonb_agg(jsonb_build_object('payee', z.payee, 'amount', z.a, 'n', z.n) order by z.a desc)
      from (select payee, sum(amount) a, count(*) n from erp_expenses
             where cat = vend and spent_on between p_from and t group by payee) z), '[]'::jsonb) end,
    'data_quality', '["receipts_recorded_since_2026-09-30","unit_cost_only_when_entered"]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 8. ai_expenses（owner only）
-- ---------------------------------------------------------------------
create or replace function ai_expenses(p_month text default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare m0 date := coalesce(to_date(p_month || '-01', 'YYYY-MM-DD'), date_trunc('month', erp_today())::date);
        m1 date := (m0 + interval '1 month')::date;
        vend text := chr(24288)||chr(21830)||chr(36008)||chr(27454);
begin
  if not ai_money_ok() then raise exception 'owner only' using errcode = '42501'; end if;
  return jsonb_build_object('month', to_char(m0,'YYYY-MM'),
    'total', (select coalesce(sum(amount),0) from erp_expenses where spent_on >= m0 and spent_on < m1),
    'vendor_payments', (select coalesce(sum(amount),0) from erp_expenses where spent_on >= m0 and spent_on < m1 and cat = vend),
    'opex_excl_vendor', (select coalesce(sum(amount),0) from erp_expenses where spent_on >= m0 and spent_on < m1 and cat <> vend),
    'unpaid', (select count(*) from erp_expenses where not paid),
    'by_cat', coalesce((select jsonb_agg(jsonb_build_object('cat', z.cat, 'amount', z.a, 'n', z.n,
                 'klass', (select c.klass from ai.expense_class c where c.match_cat = z.cat and c.match_payee is null),
                 'klass_confirmed', (select c.confirmed_on is not null from ai.expense_class c where c.match_cat = z.cat and c.match_payee is null)) order by z.a desc)
      from (select cat, sum(amount) a, count(*) n from erp_expenses where spent_on >= m0 and spent_on < m1 group by cat) z), '[]'::jsonb),
    'by_payee', coalesce((select jsonb_agg(jsonb_build_object('payee', z.payee, 'cat', z.cat, 'amount', z.a) order by z.a desc)
      from (select payee, cat, sum(amount) a from erp_expenses where spent_on >= m0 and spent_on < m1 group by payee, cat) z), '[]'::jsonb),
    'data_quality', case when m0 < date '2026-10-01' then '["expenses_incomplete_before_2026-10"]'::jsonb else '[]'::jsonb end);
end $$;

-- ---------------------------------------------------------------------
-- 9. ai_reserve_check：六個月安全準備金（憲章第四章、v1.1 §2～§4）
--    p_investment: {"name":"...", "one_time": 80000, "monthly_fixed_add": 0, "downside": 0.8}
--    資料不足 → verdict='insufficient_data'，不產生現金與準備金數字。
-- ---------------------------------------------------------------------
create or replace function ai_reserve_check(p_investment jsonb default null) returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare
  today date := erp_today();
  cm date := date_trunc('month', today)::date;         -- 本月 1 日
  w0 date := (cm - interval '3 months')::date;         -- 近 3 個完整月：w0 .. cm-1
  vend text := chr(24288)||chr(21830)||chr(36008)||chr(27454);
  reasons jsonb := '[]'::jsonb;
  months_fixed int; fixed_avg numeric; var_avg numeric; capex_avg numeric; unclass int; unconfirmed int;
  oblig numeric; oblig_n int; commit_out numeric;
  cash_as_of date; cash numeric; cash_restricted numeric;
  rev_avg numeric; cogs_avg numeric; var_ratio numeric;
  inv_one numeric := coalesce((p_investment->>'one_time')::numeric, 0);
  inv_fixed numeric := coalesce((p_investment->>'monthly_fixed_add')::numeric, 0);
  downside numeric := coalesce((p_investment->>'downside')::numeric, 0.8);
  monthly_fixed numeric; reserve_req numeric; outflow numeric; cash_after numeric; surplus numeric; coverage numeric;
  proj jsonb := '[]'::jsonb; scen text; mult numeric; c numeric; i int; months jsonb;
  verdict text;
begin
  if not ai_money_ok() then raise exception 'owner only' using errcode = '42501'; end if;

  -- 每筆開銷配一個分類（有指定 payee 的優先），只算 confirmed 的 fixed
  with e as (
    select x.spent_on, x.cat, x.payee, x.amount, k.klass, k.confirmed_on
      from erp_expenses x
      left join lateral (select c.klass, c.confirmed_on from ai.expense_class c
                          where c.match_cat = x.cat and (c.match_payee is null or c.match_payee = x.payee)
                          order by c.match_payee nulls last limit 1) k on true
     where x.spent_on >= w0 and x.spent_on < cm)
  select count(distinct date_trunc('month', spent_on)) filter (where klass = 'fixed' and confirmed_on is not null),
         coalesce(sum(amount) filter (where klass = 'fixed' and confirmed_on is not null), 0),
         coalesce(sum(amount) filter (where klass = 'variable'), 0),
         coalesce(sum(amount) filter (where klass = 'capex'), 0),
         count(*) filter (where klass is null),
         count(*) filter (where klass is not null and confirmed_on is null)
    into months_fixed, fixed_avg, var_avg, capex_avg, unclass, unconfirmed
    from e;
  if months_fixed > 0 then fixed_avg := round(fixed_avg / months_fixed); var_avg := round(var_avg / 3); capex_avg := round(capex_avg / 3); end if;

  select coalesce(sum(monthly_amount),0), count(*) into oblig, oblig_n from ai.obligations where active;
  select coalesce(sum(outstanding),0) into commit_out from ai.obligations where active and kind = 'commitment';

  select as_of, unrestricted_cash, restricted_cash into cash_as_of, cash, cash_restricted
    from ai.cash_snapshots order by as_of desc, created_at desc limit 1;

  select coalesce(round(sum(amount)/3),0) into rev_avg from erp_revenue where revenue_on >= w0 and revenue_on < cm;
  select coalesce(round(sum(-x.qty_delta * i.cost)/3),0) into cogs_avg
    from erp_stock_moves x join erp_items i on i.code = x.item_code
   where x.occurred_on >= w0 and x.occurred_on < cm and x.kind in ('brew','use','waste') and x.qty_delta < 0;
  var_ratio := case when rev_avg > 0 then var_avg / rev_avg else 0 end;

  if cash_as_of is null then reasons := reasons || '"no_cash_snapshot"'::jsonb;
  elsif today - cash_as_of > 30 then reasons := reasons || '"cash_snapshot_stale"'::jsonb; end if;
  if months_fixed = 0 then reasons := reasons || '"no_confirmed_fixed_costs"'::jsonb;
  elsif months_fixed < 3 then reasons := reasons || format('"fixed_costs_only_%s_months"', months_fixed)::jsonb; end if;
  if unclass > 0 then reasons := reasons || '"expenses_unclassified"'::jsonb; end if;
  if unconfirmed > 0 then reasons := reasons || '"expense_class_unconfirmed"'::jsonb; end if;
  if w0 < ai_cost_complete_from() then reasons := reasons || '"window_before_cost_complete"'::jsonb; end if;
  if var_avg < cogs_avg * 0.7 then reasons := reasons || '"vendor_payments_lower_than_cogs"'::jsonb; end if;

  monthly_fixed := coalesce(fixed_avg,0) + oblig + inv_fixed;
  reserve_req := monthly_fixed * 6;
  outflow := inv_one + commit_out;

  if cash_as_of is null or months_fixed = 0 then
    verdict := 'insufficient_data';
  else
    cash_after := cash - outflow;
    surplus := cash_after - reserve_req;
    coverage := case when monthly_fixed > 0 then round(cash_after / monthly_fixed, 1) end;
    verdict := case when surplus < 0 then 'below_reserve'
                    when coverage < 7 then 'thin' else 'ok' end;

    -- 6 個月現金流：三種情境
    foreach scen in array array['optimistic','base','conservative'] loop
      mult := case scen when 'optimistic' then 1.1 when 'base' then 1.0 else downside end;
      c := cash_after; months := '[]'::jsonb;
      for i in 1..6 loop
        c := c + round(rev_avg * mult) - round(rev_avg * mult * var_ratio) - monthly_fixed;
        months := months || jsonb_build_object('month', to_char((cm + (i || ' month')::interval)::date, 'YYYY-MM'), 'cash_end', c);
      end loop;
      proj := proj || jsonb_build_object('scenario', scen, 'revenue_mult', mult, 'months', months,
                                         'min_cash', (select min((m->>'cash_end')::numeric) from jsonb_array_elements(months) m),
                                         'breaches_reserve', (select bool_or((m->>'cash_end')::numeric < reserve_req) from jsonb_array_elements(months) m));
    end loop;
  end if;

  return jsonb_build_object(
    'as_of', today,
    'verdict', verdict,
    'investment', p_investment,
    'window', jsonb_build_object('from', w0, 'to', cm - 1, 'months_with_fixed_costs', months_fixed),
    'monthly_fixed_cost', case when months_fixed > 0 then monthly_fixed end,
    'monthly_fixed_detail', jsonb_build_object('expenses_fixed_avg', case when months_fixed > 0 then fixed_avg end,
                                               'obligations', oblig, 'obligations_n', oblig_n, 'investment_add', inv_fixed),
    'monthly_variable_avg', case when months_fixed > 0 then var_avg end,
    'monthly_capex_avg', case when months_fixed > 0 then capex_avg end,
    'monthly_revenue_avg', rev_avg, 'monthly_cogs_avg', cogs_avg,
    'reserve_required', case when months_fixed > 0 then reserve_req end,
    'cash', jsonb_build_object('as_of', cash_as_of, 'unrestricted', cash, 'restricted', cash_restricted),
    'immediate_outflow', outflow,
    'cash_after_investment', cash_after,
    'reserve_surplus', surplus,
    'coverage_months', coverage,
    'projection_6m', proj,
    'data_quality', reasons,
    'rule', 'reserve_required = monthly_fixed_cost x 6; cash figures only from ai.cash_snapshots; revenue is not cash');
end $$;

-- ---------------------------------------------------------------------
-- 10. ai_alerts_pending：今天該提醒的事（每日摘要與預警用）
-- ---------------------------------------------------------------------
create or replace function ai_alerts_pending() returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare r text := ai_caller_role(); money boolean := ai_money_ok(); a jsonb := '[]'::jsonb;
        y date := erp_today() - 1; rc jsonb; gaps jsonb;
begin
  -- 昨天（非週二）還沒有營收 → 匯入可能卡住
  if extract(dow from y) <> 2 and not exists (select 1 from erp_revenue where revenue_on = y) then
    a := a || jsonb_build_object('type', 'import_missing', 'date', y, 'severity', 'warn');
  end if;
  -- 近 7 天營收 vs 訂單對不上
  select coalesce(jsonb_agg(jsonb_build_object('type','revenue_mismatch','date', z.d,'severity','warn')), '[]'::jsonb) into gaps
    from (select r2.revenue_on d, r2.amount rev, (select coalesce(sum(total),0) from erp_pos_orders o where o.sales_on = r2.revenue_on) ot
            from erp_revenue r2 where r2.revenue_on > erp_today() - 7) z
   where abs(z.rev - z.ot) > greatest(100, z.rev * 0.05) and z.ot > 0;
  a := a || gaps;
  -- 負庫存
  a := a || coalesce((select jsonb_agg(jsonb_build_object('type','negative_stock','code', v.code,'name', v.name,'bal', v.bal,'severity','info'))
    from erp_v_items v where v.bal < 0 and not exists (select 1 from erp_tea_blends b where b.blend_code = v.code and b.part_code <> v.code)), '[]'::jsonb);
  -- 準備金（只有 owner / service 看得到）
  if money then
    rc := ai_reserve_check(null);
    a := a || jsonb_build_object('type', 'reserve', 'verdict', rc->>'verdict', 'coverage_months', rc->'coverage_months',
                                 'data_quality', rc->'data_quality',
                                 'severity', case rc->>'verdict' when 'below_reserve' then 'alert' when 'thin' then 'warn'
                                                                 when 'insufficient_data' then 'info' else 'ok' end);
  end if;
  return jsonb_build_object('as_of', erp_today(), 'caller', r, 'alerts', a);
end $$;

-- ---------------------------------------------------------------------
-- 11. ai_context_bundle：Edge Function 組提示詞用
-- ---------------------------------------------------------------------
create or replace function ai_context_bundle(p_scope text default 'ask') returns jsonb
language plpgsql stable security definer set search_path = public, ai as $$
declare r text := ai_caller_role(); money boolean := ai_money_ok(); rc jsonb;
begin
  if r not in ('owner','service') then raise exception 'owner only' using errcode = '42501'; end if;
  rc := ai_reserve_check(null);
  return jsonb_build_object(
    'caller', r,
    'rules', coalesce((select jsonb_agg(jsonb_build_object('scope', x.scope, 'title', x.title, 'body', x.body, 'status', x.status)
                        order by x.priority, x.created_at)
                       from ai.rules x where x.active and x.scope in ('global', p_scope)), '[]'::jsonb),
    'knowledge', coalesce((select jsonb_agg(jsonb_build_object('topic', k.topic, 'body', k.body, 'status', k.status) order by k.topic)
                       from ai.knowledge k where k.active
                        and (k.valid_from is null or k.valid_from <= erp_today())
                        and (k.valid_to is null or k.valid_to >= erp_today())), '[]'::jsonb),
    'freshness', jsonb_build_object(
        'today', erp_today(),
        'last_pos_day', (select max(revenue_on) from erp_revenue),
        'last_import_at', (select max(imported_at) from erp_pos_imports),
        'cost_complete_from', ai_cost_complete_from(),
        'expenses_from', (select min(spent_on) from erp_expenses),
        'last_stocktake', (select max(occurred_on) from erp_stock_moves where kind = 'stocktake')),
    'reserve', jsonb_build_object('verdict', rc->>'verdict', 'coverage_months', rc->'coverage_months',
                                  'cash_as_of', rc->'cash'->'as_of', 'data_quality', rc->'data_quality'),
    'money_visible', money);
end $$;

-- ---------------------------------------------------------------------
-- 12. 權限：只給 authenticated（service_role 本來就有）；內部輔助收掉
-- ---------------------------------------------------------------------
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.proname like 'ai\_%' loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;
revoke all on function ai_caller_role(), ai_money_ok(), ai_require_owner_or_service(),
                       ai_is_drink(text,text,text), ai_cost_complete_from() from authenticated;

-- =====================================================================
-- DRY RUN —— 用老闆身分真的呼叫每一支，再回滾。正式部署時整段刪掉。
-- =====================================================================
do $$
declare uid uuid; rep text := ''; j jsonb; sid uuid; cls jsonb;
begin
  select user_id into uid from erp_staff where role = 'owner' and active limit 1;
  -- 要在切成 authenticated 之前先讀（之後 ai.* 直接存取會被 RLS 擋，那是設計要的）
  select jsonb_agg(jsonb_build_object('match_cat', c.match_cat, 'klass', c.klass, 'confirm', true)) into cls from ai.expense_class c;
  perform set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', uid::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('role', 'authenticated', true);

  j := ai_daily_facts(null);
  rep := rep || format('daily %s rev_set=%s orders=%s cups=%s dq=%s | ', j->>'date', (j->'revenue') is not null and j->>'revenue' <> 'null', j->>'orders', j->>'cups', j->'data_quality');
  j := ai_weekly_facts(null);
  rep := rep || format('weekly %s~%s days=%s | ', j->>'week_start', j->>'week_end', j->'current'->>'days');
  j := ai_month_facts('2026-10');
  rep := rep || format('month10 days=%s cogs_pct=%s profit_set=%s dq=%s | ', j->>'days', j->>'cogs_pct', j->>'profit' <> 'null', j->'data_quality');
  j := ai_sales_series(erp_today() - 14, null);
  rep := rep || format('series n=%s | ', jsonb_array_length(j->'days'));
  j := ai_item_margin(90);
  rep := rep || format('margin items=%s | ', jsonb_array_length(j->'items'));
  j := ai_inventory_status();
  rep := rep || format('inventory items=%s neg=%s | ', jsonb_array_length(j->'items'), j->>'negative');
  j := ai_purchases(erp_today() - 60, null);
  rep := rep || format('purchases receipts=%s | ', jsonb_array_length(j->'receipts'));
  j := ai_expenses('2026-10');
  rep := rep || format('expenses cats=%s | ', jsonb_array_length(j->'by_cat'));
  j := ai_reserve_check('{"one_time":80000}'::jsonb);
  rep := rep || format('reserve verdict=%s dq=%s | ', j->>'verdict', j->'data_quality');
  j := ai_alerts_pending();
  rep := rep || format('alerts n=%s | ', jsonb_array_length(j->'alerts'));
  j := ai_context_bundle('ask');
  rep := rep || format('bundle rules=%s knowledge=%s last_pos=%s | ', jsonb_array_length(j->'rules'), jsonb_array_length(j->'knowledge'), j->'freshness'->>'last_pos_day');

  -- 寫入面：開一串、存一則、記一筆現金、再用 reserve 看 verdict 變了沒
  sid := gen_random_uuid();
  perform ai_thread_open(sid, 'dry run', 'chat');
  perform ai_question_save(jsonb_build_object('thread_id', sid, 'role', 'user', 'content', 'dry run question'));
  perform ai_cash_snapshot_save(jsonb_build_object('as_of', erp_today(), 'unrestricted_cash', 1, 'note', 'dry run'));
  perform ai_expense_class_save(cls);
  j := ai_reserve_check(null);
  rep := rep || format('after-seed verdict=%s coverage=%s months_fixed=%s dq=%s | ', j->>'verdict', j->>'coverage_months', j->'window'->>'months_with_fixed_costs', j->'data_quality');
  rep := rep || format('threads=%s questions_in_thread=%s', jsonb_array_length(ai_thread_list(5)), jsonb_array_length(ai_question_list(sid, 10)));

  raise exception 'DRY RUN OK (rolled back): %', rep;
end $$;
