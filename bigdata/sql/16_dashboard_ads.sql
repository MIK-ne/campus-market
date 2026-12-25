-- 16_dashboard_ads.sql  大屏指标表（大屏数据全部来自 Hive ADS，不读 MySQL 侧快照）
-- 用法: hive --hivevar dt=2026-12-13 -f 16_dashboard_ads.sql
-- 口径说明：
--   * dwd_trade_order_acc 是「9999 未完成池 + 完成日归档」，全表即全部订单，读取时不过滤 dt；
--     「按业务日」的指标一律用 SUBSTR(created_at,1,10) 聚合，不能用 dt 当业务日。
--   * dim_* 的 dt 是跑批日分区，每个分区是全量快照，取 dt='${dt}'。
--   * 埋点 dwd_traffic_page_log_inc 的 dt 是真业务日（一天一个分区），可直接按 dt 聚合。
--   * anchor 取订单最大业务日（与 vm-dw-kit 的 ads_order_trend_7d 一致），
--     避免用跑批日当锚点导致最近两天全是 0。
--   分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS→campus_ads（均带库前缀）

set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;

-- ============ ① 交易总览（扩展：加用户/商品/退款口径，对齐大屏 KPI 八个数） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_trade_overview_ext_1d (
  order_cnt        INT                COMMENT '下单数',
  deal_cnt         INT                COMMENT '成交数',
  gmv              DECIMAL(20,2)      COMMENT '成交金额',
  avg_price        DECIMAL(10,2)      COMMENT '客单价',
  on_sale_cnt      INT                COMMENT '在售商品数',
  sold_cnt         INT                COMMENT '已售商品数',
  user_cnt         INT                COMMENT '用户数',
  goods_cnt        INT                COMMENT '商品数',
  refund_cnt       INT                COMMENT '退款单数',
  refund_amt       DECIMAL(20,2)      COMMENT '退款金额',
  net_income       DECIMAL(20,2)      COMMENT '净收入',
  refund_rate      DECIMAL(10,4)      COMMENT '退款率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_trade_overview_ext_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_trade_overview_ext_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT o.order_cnt, o.deal_cnt, o.gmv,
       CAST(ROUND(o.gmv / NULLIF(o.deal_cnt, 0), 2) AS DECIMAL(10,2)),
       g.on_sale_cnt, g.sold_cnt, u.user_cnt, g.goods_cnt,
       r.refund_cnt, CAST(r.refund_amt AS DECIMAL(20,2)),
       CAST(o.gmv - r.refund_amt AS DECIMAL(20,2)),
       -- 退款率分母用「下单数」：退款单里有相当一部分是没成交就取消的，
       -- 除以成交数会得出 >100% 的退款率
       CAST(ROUND(r.refund_cnt / NULLIF(o.order_cnt, 0), 4) AS DECIMAL(10,4))
FROM (
  SELECT COUNT(*) AS order_cnt,
         SUM(IF(status='done',1,0)) AS deal_cnt,
         SUM(IF(status = 'done', price, 0)) AS gmv
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
) o
-- 商品与退款口径都从 DWS 读，不直连 campus_ods.*：
--   商品在售/已售/总数 → campus_dws.dws_trade_goods_status_1d
--   退款单数/退款金额   → campus_dws.dws_trade_refund_1d
CROSS JOIN (
  SELECT on_sale_cnt, sold_cnt, goods_cnt
  FROM campus_dws.dws_trade_goods_status_1d WHERE dt='${dt}'
) g
CROSS JOIN (
  SELECT COUNT(*) AS user_cnt FROM campus_dim.dim_user_full WHERE dt='${dt}'
) u
CROSS JOIN (
  SELECT refund_cnt, refund_amt
  FROM campus_dws.dws_trade_refund_1d WHERE dt='${dt}'
) r
) u;

-- ============ ② 近 7 日订单趋势（锚点=订单最大业务日，label 形如 12/8） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_order_trend_7d (
  stat_date        STRING             COMMENT '统计日期',
  label            STRING             COMMENT '指标名称',
  order_cnt        INT                COMMENT '下单数',
  done_cnt         INT                COMMENT '完成数',
  gmv              DECIMAL(20,2)      COMMENT '成交金额',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_order_trend_7d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 时间轴由 anchor 往前推 7 天的日历生成，再 LEFT JOIN 订单聚合补零。
-- 不能直接对订单一 GROUP BY 取近 7 天：当天 0 单的日期不会出现在结果里，
-- 图上就会出现断档（曾出现过 12/18 整天缺失、只剩 6 根柱）。
-- Hive 3.1.3 没有 sequence() 函数，用 explode(array(0..6)) 造偏移量。
INSERT OVERWRITE TABLE campus_ads.ads_order_trend_7d
SELECT cal.d,
       CONCAT(CAST(MONTH(TO_DATE(cal.d)) AS STRING), '/', CAST(DAY(TO_DATE(cal.d)) AS STRING)) AS label,
       COALESCE(agg.order_cnt, 0) AS order_cnt,
       COALESCE(agg.done_cnt, 0) AS done_cnt,
       COALESCE(agg.gmv, 0) AS gmv,
       '${dt}' AS dt
FROM (
  SELECT DATE_FORMAT(DATE_SUB(TO_DATE(a.anchor), off), 'yyyy-MM-dd') AS d
  FROM (
    SELECT MAX(SUBSTR(created_at,1,10)) AS anchor
    FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  ) a
  LATERAL VIEW explode(array(0,1,2,3,4,5,6)) cal AS off
) cal
LEFT JOIN (
  SELECT SUBSTR(created_at,1,10) AS d,
         COUNT(*) AS order_cnt,
         SUM(IF(status='done', 1, 0)) AS done_cnt,
         SUM(IF(status='done', price, 0)) AS gmv
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  GROUP BY SUBSTR(created_at,1,10)
) agg ON cal.d = agg.d;

-- ============ ③ 卖家排行 Top10（按成交额） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_seller_rank_1d (
  rank_no          INT                COMMENT '排名',
  user_id          INT                COMMENT '用户ID',
  nickname         STRING             COMMENT '昵称',
  sold_cnt         INT                COMMENT '已售商品数',
  income           DECIMAL(20,2)      COMMENT '收入',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_seller_rank_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_seller_rank_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT t.rn, t.seller_id, NVL(u.nickname, CONCAT('卖家', CAST(t.seller_id AS STRING))), t.sold_cnt, t.income
FROM (
  SELECT o.seller_id, COUNT(*) AS sold_cnt, SUM(o.price) AS income,
         ROW_NUMBER() OVER (ORDER BY SUM(o.price) DESC) AS rn
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
  -- 排除被冻结的卖家，用反连接（LEFT JOIN + IS NULL）实现：
  --   NOT IN 只要子查询里出现一行 NULL 就整体退化成 UNKNOWN，卖家排行直接空表；
  --   Hive 3 的 NOT EXISTS 又要求按别名相关，这里同层引用外表列会报 10250。
  LEFT JOIN (
    SELECT user_id FROM campus_dim.dim_user_full
    WHERE dt='${dt}' AND status='frozen'
  ) f ON o.seller_id = f.user_id
  WHERE o.is_deal=1 AND f.user_id IS NULL
  GROUP BY o.seller_id
) t
LEFT JOIN (
  SELECT user_id, nickname FROM campus_dim.dim_user_full WHERE dt='${dt}'
) u ON t.seller_id = u.user_id
WHERE t.rn <= 10
) u;

-- ============ ④ 校区商品分布（大屏 byCampus：各校区在售商品数） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_trade_campus_1d (
  campus           STRING             COMMENT '校区',
  goods_count      INT                COMMENT '商品数',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_trade_campus_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 校区在售商品数读 DWS（dws_trade_goods_campus_1d），不直连 ODS。
-- 口径：在售 = 审核通过 且 在架 且 未售出。
INSERT OVERWRITE TABLE campus_ads.ads_trade_campus_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT campus, goods_cnt AS goods_count
FROM campus_dws.dws_trade_goods_campus_1d
WHERE dt='${dt}'
) u;

-- ============ ⑤ 转化漏斗（浏览 → 下单 → 支付 → 成交，按用户去重） ============
-- 四步必须同窗口，否则比率没有意义：
--   窗口不一致时会算出「1,295 个浏览用户里 856 人下单 = 66%」这种不成立的结果。
--   四步统一取近 30 日，与流量域 ads_traffic_overview_nd 的窗口一致。
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_funnel_1d (
  step_no          INT                COMMENT '步骤序号',
  step_name        STRING             COMMENT '步骤名称',
  user_cnt         INT                COMMENT '用户数',
  event_cnt        INT                COMMENT '事件数',
  conv_rate        DECIMAL(10,4)      COMMENT '转化率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_funnel_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_funnel_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT t.step_no, t.step_name, t.user_cnt, t.event_cnt,
       -- 用户转化率 = 本步去重人数 / 上一步去重人数；第一步没有上一步，固定记 1。
       -- 注意：不能在**同一层**同时用 CASE 和 LAG。Hive 2.x 上
       -- `CASE WHEN step_no=1 THEN 1.0000 ELSE ROUND(x/LAG(...)) END` 实测结果仍是 NULL
       -- （窗口函数与 CASE 一起被改写成先算比值再回填，第一步拿到的是 NULL，CASE 的 THEN 分支不生效）。
       -- 所以先在内层用 LAG 取上一步人数，外层再 IF 判断，第一步就稳定是 1.0000。
       -- 上一步人数为 0 时仍留 NULL：那是「上游没人来」，不该显示 100% 转化。
       CAST(IF(t.step_no = 1, 1.0000,
               ROUND(t.user_cnt / NULLIF(t.prev_cnt, 0), 4)) AS DECIMAL(10,4))
FROM (
  SELECT s.*, LAG(s.user_cnt) OVER (ORDER BY s.step_no) AS prev_cnt
  FROM (
  SELECT 1 AS step_no, '浏览商品' AS step_name,
         COUNT(DISTINCT uid) AS user_cnt, COUNT(*) AS event_cnt
  FROM campus_dwd.dwd_traffic_page_log_inc
  WHERE dt >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd') AND dt <= '${dt}'
    AND page_id = 'detail'
  UNION ALL
  -- 【口径声明】2~4 步读 dwd_trade_order_acc 的全表（9999 未完成池 + 完成日归档），四步是同一个 30 天窗口。
  -- 两种分区的订单互斥：未完成单只在 9999 分区，完成单只在对应完成日分区，
  --   合计即全库订单，每笔只出现一次。
  -- 所以「全表 + created_at ∈ [dt-29, dt]」= 截至 dt 的全量订单里最近 30 天创建的部分，
  -- 与第 1 步「最近 30 天埋点」口径同源。
  -- 反例（禁止这么改）：把这里换成 dt BETWEEN dt-29 AND dt 扫 30 个分区 ——
  -- 同一笔老订单会在 30 份快照里各出现一次，人数和单量直接翻 30 倍。
  -- 两个边界都要给：下界管 30 天窗口，上界管「晚于 dt 的单不算」（只有补跑历史日期才会踩到）。
  SELECT 2, '提交订单', COUNT(DISTINCT buyer_id), COUNT(*)
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  WHERE SUBSTR(created_at,1,10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
    AND SUBSTR(created_at,1,10) <= '${dt}'
  UNION ALL
  -- 第 3、4 步各按自己的动作取人：第 3 步只数「有 paid_at 的买家」，第 4 步只数成交买家。
  -- 若两步都写成 COUNT(DISTINCT buyer_id)，就都等于「全部下单人」、与第 2 步完全一样，
  -- 用户转化率恒为 100%。
  SELECT 3, '完成支付', COUNT(DISTINCT IF(paid_at IS NOT NULL, buyer_id, NULL)),
         SUM(IF(paid_at IS NOT NULL, 1, 0))
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  WHERE SUBSTR(created_at,1,10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
    AND SUBSTR(created_at,1,10) <= '${dt}'
  UNION ALL
  SELECT 4, '交易成交', COUNT(DISTINCT IF(status='done', buyer_id, NULL)),
         SUM(IF(status='done', 1, 0))
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  WHERE SUBSTR(created_at,1,10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
    AND SUBSTR(created_at,1,10) <= '${dt}'
  ) s
) t
) u;

-- 漏斗口径自检：结果直接打在装载日志里，答辩/验收时不用再手敲 SQL。
--   snapshot_orders  快照里全部订单（应等于业务库订单总数，说明 dt 分区是全量快照）
--   window_orders    30 天窗口内订单数（应等于第 2 步 event_cnt，证明两步同源）
--   non_monotonic    四步人数里「后一步比前一步多」的个数（必须为 0）
--   step_rows        写入的漏斗行数（应为 4）
-- 写法说明：三个统计各自是一个聚合子查询，用 CROSS JOIN 拼成一行。
-- 不用标量子查询（SELECT (SELECT ...)）是因为 Hive 2.x 对 FROM 里的标量子查询支持不稳，
-- 换个版本就可能变成 NULL，自检反而失效。
SELECT 'funnel_audit' AS item,
       s.snapshot_orders, s.window_orders, s.window_buyers,
       m.non_monotonic,
       f.step_rows
FROM (
  SELECT COUNT(*) AS snapshot_orders,
         SUM(IF(SUBSTR(created_at,1,10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
                AND SUBSTR(created_at,1,10) <= '${dt}', 1, 0)) AS window_orders,
         COUNT(DISTINCT IF(SUBSTR(created_at,1,10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
                AND SUBSTR(created_at,1,10) <= '${dt}', buyer_id, NULL)) AS window_buyers
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
) s
CROSS JOIN (
  SELECT COUNT(*) AS step_rows FROM campus_ads.ads_funnel_1d WHERE dt = '${dt}'
) f
CROSS JOIN (
  SELECT COUNT(*) AS non_monotonic
  FROM campus_ads.ads_funnel_1d a
  JOIN campus_ads.ads_funnel_1d b ON b.dt = a.dt AND b.step_no = a.step_no - 1
  WHERE a.dt = '${dt}' AND a.user_cnt > b.user_cnt
) m;

-- ============ ⑥ 用户留存（按首单月 cohort，看后续是否复购） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_user_retention_1d (
  cohort_month     STRING             COMMENT '留存 cohort 月份',
  cohort_users     INT                COMMENT 'cohort 用户数',
  retained_users   INT                COMMENT '留存用户数',
  retention_rate   DECIMAL(10,4)      COMMENT '留存率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_user_retention_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_user_retention_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT c.cohort_month,
       COUNT(DISTINCT c.buyer_id) AS cohort_users,
       COUNT(DISTINCT IF(l.buyer_id IS NOT NULL, c.buyer_id, NULL)) AS retained_users,
       CAST(ROUND(COUNT(DISTINCT IF(l.buyer_id IS NOT NULL, c.buyer_id, NULL))
                  / NULLIF(COUNT(DISTINCT c.buyer_id), 0), 4) AS DECIMAL(10,4))
FROM (
  SELECT buyer_id, MIN(SUBSTR(created_at,1,7)) AS cohort_month
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  GROUP BY buyer_id
) c
LEFT JOIN (
  SELECT DISTINCT buyer_id, SUBSTR(created_at,1,7) AS m
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
) l ON c.buyer_id = l.buyer_id
     -- 只认「次月」留存：条件写成 l.m = cohort_month 的下一个月。
     -- 若写成 l.m > cohort_month，含义变成「以后任意月份再买过」，观察期越长比率越高，
     -- 与留存曲线的定义不是一回事。
     AND l.m = SUBSTR(ADD_MONTHS(CONCAT(c.cohort_month, '-01'), 1), 1, 7)
GROUP BY c.cohort_month
-- 当月/上月 cohort 的「次月」还没走完，留存率会被低估，直接不进面板
HAVING c.cohort_month <= SUBSTR(DATE_SUB('${dt}', 62), 1, 7)
) u;

-- ============ ⑦ 商品周转（按类目：发布到成交的平均天数） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_goods_cycle_1d (
  category         STRING             COMMENT '商品类目',
  avg_days         DECIMAL(10,2)      COMMENT '平均周转天数',
  deal_cnt         INT                COMMENT '成交数',
  bucket           STRING             COMMENT '周转分档（≤7天 / 8-15天 / 16-30天 / >30天）',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_goods_cycle_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_goods_cycle_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT t.category, t.avg_days, t.deal_cnt,
       CASE WHEN t.avg_days <= 3 THEN '3天内'
            WHEN t.avg_days <= 7 THEN '4-7天'
            WHEN t.avg_days <= 30 THEN '8-30天'
            ELSE '30天以上' END
FROM (
  SELECT o.category,
         CAST(ROUND(AVG(DATEDIFF(SUBSTR(o.finished_at,1,10), SUBSTR(g.created_at,1,10))), 2) AS DECIMAL(10,2)) AS avg_days,
         COUNT(*) AS deal_cnt
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
  JOIN campus_dim.dim_goods_full g ON CAST(o.goods_id AS STRING) = g.goods_id AND g.dt='${dt}'
  WHERE o.is_deal=1 AND o.finished_at IS NOT NULL
  GROUP BY o.category
) t
) u;

-- ============ ⑧ 复购率（近 30 日买家口径，读 DWS 的 30 日用户汇总） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_user_repurchase_1d (
  window_days      INT                COMMENT '留存窗口天数',
  buyer_cnt        INT                COMMENT '买家数',
  repeat_cnt       INT                COMMENT '复购人数',
  repurchase_rate  DECIMAL(10,4)      COMMENT '复购率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_user_repurchase_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_user_repurchase_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT 30,
       COUNT(*) AS buyer_cnt,
       SUM(IF(order_cnt >= 2, 1, 0)) AS repeat_cnt,
       CAST(ROUND(SUM(IF(order_cnt >= 2, 1, 0)) / NULLIF(COUNT(*), 0), 4) AS DECIMAL(10,4))
FROM campus_dws.dws_trade_user_order_nd
WHERE dt = '${dt}'
) u;

-- ============ ⑧b 月度复购（按业务月，读 dwd_trade_order_acc 全表） ============
-- 口径与 ads_monthly_order 同源：acc 全表（9999 未完成池 + 完成日归档），
-- 按 created_at 的业务月聚合，空月不出行（与月度订单量保持同一个月序列）。
-- 这张表是大屏月度复购的唯一数据源：
-- 大屏所有数字必须同源同批次，否则答辩时会被问「复购曲线和订单趋势为什么对不上」。
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_user_repurchase_monthly (
  month           STRING             COMMENT '月份',
  buyer_cnt       INT                COMMENT '当月买家数',
  repeat_cnt      INT                COMMENT '当月下过 2 单及以上的买家数',
  repurchase_rate DECIMAL(10,4)      COMMENT '当月复购率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_user_repurchase_monthly'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_user_repurchase_monthly
SELECT mon AS month,
       CAST(COUNT(*) AS INT) AS buyer_cnt,
       CAST(SUM(IF(c >= 2, 1, 0)) AS INT) AS repeat_cnt,
       CAST(ROUND(SUM(IF(c >= 2, 1, 0)) / NULLIF(COUNT(*), 0), 4) AS DECIMAL(10,4)),
       '${dt}' AS dt
FROM (
  SELECT buyer_id, LEFT(created_at, 7) AS mon, COUNT(*) AS c
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31'
        UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') a
  GROUP BY buyer_id, LEFT(created_at, 7)
) t
GROUP BY mon;

-- ============ ⑨ 月度下单量 ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_monthly_order (
  month            STRING             COMMENT '月份',
  orders           INT                COMMENT '订单数',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_monthly_order'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_monthly_order
SELECT u.*, '${dt}' AS dt
FROM (
-- 口径：读 acc 全表（9999 未完成池 + 完成日归档），不过滤分区。
-- acc 的 dt 是「完成日/9999」分区，不能按 dt='${dt}' 过滤，
-- 否则只留下当天完成的那几单，12 个月趋势只有一根柱。
SELECT SUBSTR(created_at,1,7) AS month, COUNT(*) AS orders
FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
GROUP BY SUBSTR(created_at,1,7)
) u;

-- ============ ⑩ 退款总览 ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_refund_analysis_1d (
  refund_cnt       INT                COMMENT '退款单数',
  refund_amt       DECIMAL(20,2)      COMMENT '退款金额',
  agreed_cnt       INT                COMMENT '同意退款单数',
  agreed_amt       DECIMAL(20,2)      COMMENT '同意退款金额',
  refund_rate      DECIMAL(10,4)      COMMENT '退款率（退款单数/下单数）',
  full_cnt         INT                COMMENT '全额退款单数',
  avg_handle_hours DECIMAL(10,2)      COMMENT '平均处理时长（小时）',
  top_reason       STRING             COMMENT '最主要退款原因',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_refund_analysis_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 退款口径全部从 DWS 读，不直连 campus_ods.ods_refund_full：
--   汇总数（笔数/金额/同意数/全额数/平均处理时长）→ campus_dws.dws_trade_refund_1d
--   最主要退款原因                                → campus_dws.dws_trade_refund_reason_1d
--   退款率分母（下单数，与 ads_trade_overview_ext_1d 同一口径）→ campus_dwd.dwd_trade_order_acc（DWD 明细）
INSERT OVERWRITE TABLE campus_ads.ads_refund_analysis_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT r.refund_cnt, r.refund_amt, r.agreed_cnt, r.agreed_amt,
       CAST(ROUND(r.refund_cnt / NULLIF(o.order_cnt, 0), 4) AS DECIMAL(10,4)),
       r.full_cnt, r.avg_handle_hours, m.reason
FROM (
  -- refund_amt 只算 agreed：申请中/已拒绝的钱没退出去，
  -- 计进净收入会把 gmv - refund_amt 算小，净收入反而低于实际（口径在 DWS 已固化）
  SELECT refund_cnt, refund_amt, agreed_cnt, agreed_amt, full_cnt, avg_handle_hours
  FROM campus_dws.dws_trade_refund_1d WHERE dt='${dt}'
) r
CROSS JOIN (
  -- 分母口径为「下单数」：退款单里有相当一部分是没成交就取消的订单，
  -- 用成交数做分母会把退款率算高；此处与 ads_trade_overview_ext_1d 同一个口径。
  SELECT COUNT(*) AS order_cnt FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
) o
-- 「最主要原因」用聚合子查询取：聚合恒出 1 行，没有退款数据时兜底「其他」。
-- 与主查询用 CROSS JOIN 拼接，不做「列 = 常量」的 ON 条件：本段在 ADS 硬门槛上，
-- 编译失败即中断，等值/聚合写法不依赖 Hive 对复杂 ON 表达式的支持。
CROSS JOIN (
  SELECT COALESCE(MAX(IF(rn = 1, reason, NULL)), '其他') AS reason
  FROM (SELECT reason,
               ROW_NUMBER() OVER (ORDER BY cnt DESC) AS rn
        FROM campus_dws.dws_trade_refund_reason_1d WHERE dt='${dt}') t
) m
) u;

-- ============ ⑪ 退款原因分布 ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_refund_reason_1d (
  reason           STRING             COMMENT '退款原因',
  cnt              INT                COMMENT '人数',
  amount           DECIMAL(20,2)      COMMENT '金额',
  share            DECIMAL(10,4)      COMMENT '原因占比',
  agree_rate       DECIMAL(10,4)      COMMENT '同意率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_refund_reason_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 原因分布读 DWS（dws_trade_refund_reason_1d）：
-- cnt / amount / agree_cnt / total_cnt 都在 DWS 里算好，ADS 只做占比与同意率换算。
INSERT OVERWRITE TABLE campus_ads.ads_refund_reason_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT t.reason, t.cnt, t.amount,
       CAST(ROUND(t.cnt / NULLIF(t.total_cnt, 0), 4) AS DECIMAL(10,4)),
       CAST(ROUND(t.agree_cnt / NULLIF(t.cnt, 0), 4) AS DECIMAL(10,4))
FROM (
  SELECT reason, cnt, amount, agree_cnt, total_cnt
  FROM campus_dws.dws_trade_refund_reason_1d WHERE dt='${dt}'
) t
) u;

-- ============ ⑫ 规律实测值（key-value，大屏「规律」卡片直接读） ============
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_dashboard_rules (
  k                STRING             COMMENT '指标键',
  v                STRING             COMMENT '指标值',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_dashboard_rules'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_dashboard_rules
SELECT u.*, '${dt}' AS dt
FROM (
SELECT '订单_9月', CAST(SUM(IF(SUBSTR(created_at,6,2)='09', 1, 0)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
UNION ALL
SELECT '订单_3月', CAST(SUM(IF(SUBSTR(created_at,6,2)='03', 1, 0)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
UNION ALL
SELECT '发布_6月', CAST(SUM(IF(SUBSTR(created_at,6,2)='06', 1, 0)) AS STRING)
       FROM campus_dim.dim_goods_full WHERE dt='${dt}'
UNION ALL
SELECT '发布_3月', CAST(SUM(IF(SUBSTR(created_at,6,2)='03', 1, 0)) AS STRING)
       FROM campus_dim.dim_goods_full WHERE dt='${dt}'
UNION ALL
SELECT '数码客单价', CAST(CAST(ROUND(AVG(o.price), 2) AS DECIMAL(10,2)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
       JOIN campus_dim.dim_goods_full g ON CAST(o.goods_id AS STRING) = g.goods_id AND g.dt='${dt}'
       WHERE o.category='digital'
UNION ALL
SELECT '教材客单价', CAST(CAST(ROUND(AVG(o.price), 2) AS DECIMAL(10,2)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
       JOIN campus_dim.dim_goods_full g ON CAST(o.goods_id AS STRING) = g.goods_id AND g.dt='${dt}'
       WHERE o.category='book'
UNION ALL
SELECT '数码平均成交天数', CAST(CAST(ROUND(AVG(DATEDIFF(SUBSTR(o.finished_at,1,10), SUBSTR(g.created_at,1,10))), 1) AS DECIMAL(10,1)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
       JOIN campus_dim.dim_goods_full g ON CAST(o.goods_id AS STRING) = g.goods_id AND g.dt='${dt}'
       WHERE o.is_deal=1 AND o.finished_at IS NOT NULL AND o.category='digital'
UNION ALL
SELECT '教材平均成交天数', CAST(CAST(ROUND(AVG(DATEDIFF(SUBSTR(o.finished_at,1,10), SUBSTR(g.created_at,1,10))), 1) AS DECIMAL(10,1)) AS STRING)
       FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') o
       JOIN campus_dim.dim_goods_full g ON CAST(o.goods_id AS STRING) = g.goods_id AND g.dt='${dt}'
       WHERE o.is_deal=1 AND o.finished_at IS NOT NULL AND o.category='book'
UNION ALL
SELECT '累计下单用户', CAST(COUNT(*) AS STRING)
       FROM campus_dws.dws_trade_user_order_td WHERE dt='${dt}'
UNION ALL
SELECT '累计复购用户', CAST(SUM(IF(order_cnt>=2, 1, 0)) AS STRING)
       FROM campus_dws.dws_trade_user_order_td WHERE dt='${dt}'
) u;

-- ============ 自检 ============
SELECT 'trade' k, CONCAT(order_cnt,'/',deal_cnt,'/',gmv,'/',on_sale_cnt,'/',user_cnt,'/',goods_cnt) v
  FROM campus_ads.ads_trade_overview_ext_1d WHERE dt='${dt}'
UNION ALL SELECT 'trend7_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_order_trend_7d WHERE dt='${dt}'
UNION ALL SELECT 'seller_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_seller_rank_1d WHERE dt='${dt}'
UNION ALL SELECT 'campus_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_trade_campus_1d WHERE dt='${dt}'
UNION ALL SELECT 'funnel_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_funnel_1d WHERE dt='${dt}'
UNION ALL SELECT 'retention_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_user_retention_1d WHERE dt='${dt}'
UNION ALL SELECT 'cycle_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_goods_cycle_1d WHERE dt='${dt}'
UNION ALL SELECT 'repurchase_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_user_repurchase_1d WHERE dt='${dt}'
UNION ALL SELECT 'month_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_monthly_order WHERE dt='${dt}'
UNION ALL SELECT 'refund_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_refund_analysis_1d WHERE dt='${dt}'
UNION ALL SELECT 'reason_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_refund_reason_1d WHERE dt='${dt}'
UNION ALL SELECT 'rules_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_dashboard_rules WHERE dt='${dt}';
