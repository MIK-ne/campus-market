-- 09b_dwd_merge_cdc.sql  订单：ODS 增量 → 当日增量事务事实表
-- 用法: hive --hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local \
--            --hivevar dt=2026-12-13 -f 09b_dwd_merge_cdc.sql
-- 前置: 03_dwd.sql 已按 dt 写出 dwd_trade_order_acc 的未完成池与完成日分区，并建好 dwd_trade_order_inc。
-- 输入: campus_ods.ods_order_info_inc（JsonSerDe，dt 分区），本脚本内直接解析，不落中间表。
--
-- 本脚本只产出「当天发生变更」的事务事实；累积快照（9999 池 + 完成日归档）由 03_dwd 一次装载完成，
-- 那里已经合并了同一份增量，因此这里不再回写 acc。
-- 幂等：重复跑结果不变（覆盖当日分区）。
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- ============================================================
-- 增量事实表：当天变更（update 取最新、delete 剔除）
-- ============================================================
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_order_inc PARTITION (dt='${hivevar:dt}')
SELECT
  t.order_id,
  t.order_no,
  t.goods_id,
  t.buyer_id,
  t.seller_id,
  t.price,
  t.status,
  g.category,
  g.condition_name,
  g.campus AS goods_campus,
  u.college AS buyer_college,
  u.campus AS buyer_campus,
  t.created_at,
  t.paid_at,
  t.finished_at,
  CASE WHEN t.status = 'done' THEN 1 ELSE 0 END AS is_deal
FROM (
  SELECT
    CAST(data.id AS INT) AS order_id,
    data.order_no AS order_no,
    CAST(data.goods_id AS INT) AS goods_id,
    CAST(data.buyer_id AS INT) AS buyer_id,
    CAST(data.seller_id AS INT) AS seller_id,
    CAST(data.price AS DECIMAL(10,2)) AS price,
    data.status AS status,
    data.created_at AS created_at,
    data.paid_at AS paid_at,
    data.finished_at AS finished_at,
    `type` AS op_type,
    ts AS cdc_ts,
    ROW_NUMBER() OVER (PARTITION BY data.id ORDER BY ts DESC) AS rn
  FROM campus_ods.ods_order_info_inc
  WHERE dt = '${hivevar:dt}'
    AND `type` IN ('insert','update','delete','bootstrap-insert')
    AND data.id IS NOT NULL
    AND data.id <> ''
) t
LEFT JOIN campus_dim.dim_goods_full g
  ON t.goods_id = g.goods_id AND g.dt = '${hivevar:dt}'
-- 买家属性按下单时刻取（用户拉链区间匹配），与累积快照表口径一致
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = t.buyer_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(t.created_at, 1, 10) >= u.start_date
 AND SUBSTR(t.created_at, 1, 10) < u.end_date
WHERE t.rn = 1 AND t.op_type <> 'delete';

-- ============================================================
-- 自检：当日增量条数与成交数
-- ============================================================
SELECT 'dwd_trade_order_inc' AS t, COUNT(*) AS n, SUM(is_deal) AS deal_n
  FROM campus_dwd.dwd_trade_order_inc WHERE dt='${hivevar:dt}';
