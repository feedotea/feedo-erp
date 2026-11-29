-- =====================================================================
-- 35_sales_items.sql — 「賣出品項」頁：任意期間每個品項賣幾個、跟前期比
--
-- 為什麼要這一支
--   營運分析的「賣什麼賺錢」最短只能看近 3 個月、只列營收前 12 名。
--   新品上市一週、周邊上架四天這種「最近」的事，會被三個月的舊品蓋掉，
--   老闆每次都只能請人去資料庫撈。
--
-- 做法
--   兩支唯讀 RPC（stable、只給店長／老闆，金額店員看不到）：
--   erp_sales_items(p_preset, p_from, p_to)
--     期間：給了 p_from／p_to 就用它；否則 p_preset = '1'｜'7'｜'30'｜'month'，
--     都以「最後一天有資料的日子」當終點（POS 是隔天早上才匯入，用今天算會永遠少一天）。
--     前期＝緊接在前面、一樣長的一段；只看一天的時候改比「上週同一天」（星期幾差很多）。
--     件數／營收來自 erp_pos_categories（微碧營運總表的品項小計，飲料周邊袋子都有）。
--     成本：有配方的＝當期每一杯實際甜度 × 配方用量 × 現在的單價，再加每杯包材；
--           沒配方但 POS 對應到庫存品項的（周邊）＝件數 × 品項成本；都沒有就回 null，前端留空。
--     新品＝第一次出現在資料裡距離期間終點不到 30 天（而且不是資料一開始就有的舊品）。
--   erp_sales_item_days(p_name, p_from, p_to)
--     單一品項在期間內每天賣幾個，點開品項才打。最多回 92 天。
--
-- 不動任何資料表，可重複執行。
-- =====================================================================

create or replace function erp_sales_items(
  p_preset text default '7',
  p_from   date default null,
  p_to     date default null
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  last_day  date;
  first_day date;
  d_from    date;
  d_to      date;
  n         int;
  pv_from   date;
  pv_to     date;
  pack      numeric;
  v_out     jsonb;
begin
  perform erp_require_manager();

  select max(sales_on), min(sales_on) into last_day, first_day from erp_pos_categories;
  if last_day is null then
    return jsonb_build_object('items', '[]'::jsonb);
  end if;

  if p_from is not null and p_to is not null then
    d_from := least(p_from, p_to);
    d_to   := greatest(p_from, p_to);
  elsif p_preset = '1' then
    d_from := last_day;  d_to := last_day;
  elsif p_preset = '30' then
    d_to := last_day;    d_from := last_day - 29;
  elsif p_preset = 'month' then
    d_to := last_day;    d_from := date_trunc('month', last_day)::date;
  else
    d_to := last_day;    d_from := last_day - 6;
  end if;

  n := d_to - d_from + 1;
  if n = 1 then
    pv_from := d_from - 7;  pv_to := pv_from;      -- 上週同一天
  else
    pv_to := d_from - 1;    pv_from := d_from - n; -- 緊接在前、一樣長
  end if;

  select coalesce(sum(cost), 0) into pack
    from erp_items where active and pos_role in ('cup', 'film');

  with cur as (
    select pos_name, max(category) as cat, sum(qty) as qty, sum(amount) as amount
      from erp_pos_categories
     where sales_on between d_from and d_to
     group by pos_name
  ),
  prev as (
    select pos_name, sum(qty) as qty, sum(amount) as amount
      from erp_pos_categories
     where sales_on between pv_from and pv_to
     group by pos_name
  ),
  firsts as (
    select pos_name, min(sales_on) as first_on from erp_pos_categories group by pos_name
  ),
  rc as (
    select s.pos_name,
           sum(s.qty * r.qty * i.cost
               * case when r.scale_by_sweet then erp_sweet_ratio(s.options) else 1 end) as cost
      from erp_pos_sales s
      join erp_recipes r on r.pos_name = s.pos_name
      join erp_items   i on i.code = r.item_code
     where s.sales_on between d_from and d_to
     group by s.pos_name
  ),
  agg as (
    select c.pos_name                                as name,
           coalesce(mp.category, c.cat, '')          as category,
           c.qty, c.amount,
           coalesce(p.qty, 0)                        as prev_qty,
           coalesce(p.amount, 0)                     as prev_amount,
           f.first_on,
           (f.first_on >= d_to - 29 and f.first_on > first_day + 13) as is_new,
           case when rc.cost is not null then rc.cost + c.qty * pack
                when mi.code is not null then c.qty * mi.cost
           end                                       as cost
      from cur c
      left join prev p            on p.pos_name  = c.pos_name
      left join firsts f          on f.pos_name  = c.pos_name
      left join rc                on rc.pos_name = c.pos_name
      left join erp_pos_item_map mp on mp.pos_name = c.pos_name
      left join erp_items mi      on mi.code = mp.item_code
  )
  select jsonb_build_object(
    'from', d_from, 'to', d_to, 'prev_from', pv_from, 'prev_to', pv_to,
    'last_day', last_day,
    'days',      (select count(distinct sales_on) from erp_pos_categories where sales_on between d_from and d_to),
    'prev_days', (select count(distinct sales_on) from erp_pos_categories where sales_on between pv_from and pv_to),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'name', name, 'category', category,
               'qty', qty, 'amount', amount,
               'prev_qty', prev_qty, 'prev_amount', prev_amount,
               'first_on', first_on, 'is_new', is_new,
               'cost', case when cost is null then null else round(cost, 2) end
             ) order by qty desc, amount desc)
        from agg), '[]'::jsonb)
  ) into v_out;

  return v_out;
end $$;

create or replace function erp_sales_item_days(
  p_name text,
  p_from date,
  p_to   date
) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  d_to   date := greatest(p_from, p_to);
  d_from date := greatest(least(p_from, p_to), greatest(p_from, p_to) - 91);
begin
  perform erp_require_manager();
  return coalesce((
    select jsonb_agg(jsonb_build_object('d', g.d::date, 'qty', coalesce(c.qty, 0), 'amount', coalesce(c.amount, 0))
                     order by g.d)
      from generate_series(d_from, d_to, interval '1 day') as g(d)
      left join (
        select sales_on, sum(qty) as qty, sum(amount) as amount
          from erp_pos_categories
         where pos_name = p_name and sales_on between d_from and d_to
         group by sales_on
      ) c on c.sales_on = g.d::date
  ), '[]'::jsonb);
end $$;

revoke all on function erp_sales_items(text, date, date)      from public, anon;
revoke all on function erp_sales_item_days(text, date, date)  from public, anon;
grant execute on function erp_sales_items(text, date, date)     to authenticated;
grant execute on function erp_sales_item_days(text, date, date) to authenticated;

-- 驗證（要以店長身分；在 SQL 編輯器直接跑會被 erp_require_manager 擋，這是對的）
-- select erp_sales_items('7');
-- select erp_sales_item_days('台東紅烏龍', current_date - 14, current_date);
