-- DWS：用户粒度订单的近 30 日（nd）与累计（td）两级汇总
-- 交易域只有「当日」一个粒度时，复购率、用户生命周期价值这类指标只能每次现扫 DWD 明细；
-- 这里预聚合出滑动 30 日与累计两级，ADS 直接取用。
-- 商品存量与在售状态不在这里：商品快照由 03d 产出，全站状态汇总在 04_dws 的 dws_trade_goods_status_1d。
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads

-- ============================================================
-- 1. DWS：用户粒度订单近 30 日汇总（nd = N Day）
--    滑动窗口，每次跑批覆盖当天的分区；窗口长度写死在 SQL 里便于审计，
--    改窗口时只改这一处 date_sub(...,29) 与注释。
--    窗口取 30 天是为了对齐 ADS 的「近 30 日复购」口径。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_user_order_nd (
  user_id          INT              COMMENT '用户ID',
  order_cnt        INT              COMMENT '下单单数',
  deal_cnt         INT              COMMENT '成交单数',
  gmv              DECIMAL(20,2)    COMMENT '成交金额',
  first_order      STRING           COMMENT '首单日期',
  last_order       STRING           COMMENT '末单日期'
) COMMENT '交易域用户粒度 N 日汇总（近 30 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_user_order_nd'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_trade_user_order_nd PARTITION (dt='${dt}')
SELECT o.buyer_id,
       COUNT(*)                      AS order_cnt,
       SUM(IF(o.status='done',1,0))  AS deal_cnt,
       SUM(IF(o.is_deal=1, o.price, 0)) AS gmv,
       MIN(o.created_at)             AS first_order,
       MAX(o.created_at)             AS last_order
FROM (
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt = '9999-12-31'
  UNION ALL
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt <> '9999-12-31' AND dt <= '${dt}'
) o
WHERE SUBSTR(o.created_at, 1, 10) >= DATE_FORMAT(DATE_SUB('${dt}', 29), 'yyyy-MM-dd')
GROUP BY o.buyer_id;

-- ============================================================
-- 2. DWS：用户粒度订单累计汇总（td = To Date）
--    累加全部历史订单（未完成池 + 已完成归档），用于累计复购分层与用户生命周期分析。
--    按天全量重算：历史订单量在万级，重算成本可控，
--    换来的是上游补数后不需要再回刷下游分区。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_user_order_td (
  user_id          INT              COMMENT '用户ID',
  order_cnt        INT              COMMENT '下单单数',
  deal_cnt         INT              COMMENT '成交单数',
  gmv              DECIMAL(20,2)    COMMENT '成交金额',
  first_order      STRING           COMMENT '首单日期',
  last_order       STRING           COMMENT '末单日期',
  order_month_cnt  INT              COMMENT '下单月份数'
) COMMENT '交易域用户粒度历史累计汇总'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_user_order_td'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_trade_user_order_td PARTITION (dt='${dt}')
SELECT o.buyer_id,
       COUNT(*)                      AS order_cnt,
       SUM(IF(o.status='done',1,0))  AS deal_cnt,
       SUM(IF(o.is_deal=1, o.price, 0)) AS gmv,
       MIN(o.created_at)             AS first_order,
       MAX(o.created_at)             AS last_order,
       COUNT(DISTINCT SUBSTR(o.created_at, 1, 7)) AS order_month_cnt
FROM (
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt = '9999-12-31'
  UNION ALL
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt <> '9999-12-31' AND dt <= '${dt}'
) o
WHERE SUBSTR(o.created_at, 1, 10) <= '${dt}'
GROUP BY o.buyer_id;

-- 校验：nd 是近 30 日切片、td 是累计切片，人数与单量都应 nd <= td
SELECT 'nd' AS layer, COUNT(*) AS user_cnt, SUM(order_cnt) AS orders, ROUND(SUM(gmv), 2) AS gmv
FROM campus_dws.dws_trade_user_order_nd WHERE dt = '${dt}'
UNION ALL
SELECT 'td' AS layer, COUNT(*) AS user_cnt, SUM(order_cnt) AS orders, ROUND(SUM(gmv), 2) AS gmv
FROM campus_dws.dws_trade_user_order_td WHERE dt = '${dt}';

-- 复购人数与复购率：两段聚合再 CROSS JOIN。
-- 分母不用标量子查询（SELECT COUNT(*) ...）：Hive 2.x 的 FROM 里标量子查询支持不稳，
-- 换版本可能报错或返回 NULL，复购率就静默变空。
SELECT r.repeat_users,
       ROUND(r.repeat_users / NULLIF(t.total_users, 0), 4) AS repeat_rate
FROM (
  SELECT COUNT(*) AS repeat_users
  FROM campus_dws.dws_trade_user_order_td
  WHERE dt = '${dt}' AND order_cnt >= 2
) r
CROSS JOIN (
  SELECT COUNT(*) AS total_users
  FROM campus_dws.dws_trade_user_order_td WHERE dt = '${dt}'
) t;
