-- 18_rebuild_order_acc.sql —— 累积快照一次性重建脚本（不参与 run_all.sh 日常调度）
--
-- 何时用：dwd_trade_order_acc 的分区被误删、或只跑了近几天分区导致
--         12 个月订单量趋势出不全时，用本脚本从全年 TSV 一次性重建。
-- 重要：本脚本在 campus_ods 下临时建 ods_order_full（外部表指向全年 TSV），
--       跑完请执行 DROP TABLE campus_ods.ods_order_full 清理，
--       否则 ODS 层会多出一张非正式表（血缘与 dw_overview 统计会多算）。
--
-- 重建 dwd_trade_order_acc：装入全年 8735 单（业务库 372 天历史）
-- 源：HDFS /campus/ods/order/dt=2026-12-16/order.tsv（10 列、8735 行、892KB）
-- 用途：解决累积快照只有 7 天分区、12 个月订单量出不来一根柱的问题
-- 用法：hdfs dfs -rm -r /campus/dwd/dwd_trade_order_acc 之后执行本脚本

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=3000;
SET hive.exec.max.dynamic.partitions.pernode=3000;
SET hive.exec.parallel=true;

-- ---------------------------------------------------------------------------
-- 1. 全量订单临时表（外部表，指向 DataX 导出的全年 TSV，不搬数据）
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS campus_ods.ods_order_full;
CREATE EXTERNAL TABLE campus_ods.ods_order_full (
  order_id    INT            COMMENT '订单ID',
  order_no    STRING         COMMENT '订单编号',
  goods_id    INT            COMMENT '商品ID',
  buyer_id    INT            COMMENT '买家ID',
  seller_id   INT            COMMENT '卖家ID',
  price       DECIMAL(10,2)  COMMENT '成交价',
  status      STRING         COMMENT '订单状态',
  created_at  STRING         COMMENT '创建时间',
  paid_at     STRING         COMMENT '支付时间',
  finished_at STRING         COMMENT '完成时间'
) COMMENT '订单全量临时表（指向全年 TSV，重建累积快照用，跑完可 DROP）'
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
STORED AS TEXTFILE
LOCATION '/campus/ods/order/dt=2026-12-16';

-- ---------------------------------------------------------------------------
-- 2. 累积快照表本体（外部表，删了元数据 HDFS 目录里的 ORC 文件仍在）
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS campus_dwd.dwd_trade_order_acc;
CREATE EXTERNAL TABLE campus_dwd.dwd_trade_order_acc (
  order_id         INT              COMMENT '订单ID',
  order_no         STRING           COMMENT '订单编号',
  goods_id         INT              COMMENT '商品ID',
  buyer_id         INT              COMMENT '买家ID',
  seller_id        INT              COMMENT '卖家ID',
  price            DECIMAL(10,2)    COMMENT '成交价格',
  status           STRING           COMMENT '订单状态',
  category         STRING           COMMENT '商品类目',
  condition_name   STRING           COMMENT '商品成色',
  goods_campus     STRING           COMMENT '商品所在校区',
  buyer_college    STRING           COMMENT '买家学院',
  buyer_campus     STRING           COMMENT '买家校区',
  created_at       STRING           COMMENT '创建时间',
  paid_at          STRING           COMMENT '支付时间',
  finished_at      STRING           COMMENT '完成时间',
  is_deal          TINYINT          COMMENT '是否成交 1是0否'
) COMMENT '交易域下单累积快照（9999 未完成池 + 完成日归档，一单一行）'
PARTITIONED BY (dt STRING COMMENT '9999-12-31 为未完成池，其余为完成日')
STORED AS ORC
LOCATION '/campus/dwd/dwd_trade_order_acc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- ---------------------------------------------------------------------------
-- 3. 未完成池：没有 finished_at 的订单
-- ---------------------------------------------------------------------------
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_order_acc PARTITION (dt='9999-12-31')
SELECT
  o.order_id, o.order_no, o.goods_id, o.buyer_id, o.seller_id, o.price, o.status,
  g.category, g.condition_name, g.campus AS goods_campus,
  u.college AS buyer_college, u.campus AS buyer_campus,
  o.created_at, o.paid_at, o.finished_at,
  CAST(CASE WHEN o.status = 'done' THEN 1 ELSE 0 END AS TINYINT) AS is_deal
FROM campus_ods.ods_order_full o
-- 商品维度只用 12-16 这一个分区：商品类目是低频变更属性，
-- 全量 12930 个商品在这一份里都有，用它关联全年订单不会丢商品
LEFT JOIN campus_dim.dim_goods_full g
  ON o.goods_id = g.goods_id AND g.dt = '2026-12-16'
-- 买家属性按下单时刻取：用户拉链的当前有效分区 + created_at 落在 [start_date, end_date) 内。
-- 一个用户在同一天可能被改过昵称/校区，拉链里就有多个版本；按下单时刻取版本才是
-- 拉链表的意义所在（订单发生当时的校区，而不是现在的校区）。
-- 这里能安全地做区间 JOIN，前提是拉链本身保证「任一时刻只有一条有效行」——
-- 2026-12-24 之前 02b 的首日引导段与增量段在同一个 INSERT 里并行插入，池空时
-- 两段都插，每用户落下两条 end_date='9999-12-31' 的行，区间 JOIN 一对多，
-- 8735 单被放大成 17461 行。该段已在 02b 删除，拉链重建后每用户只剩一条有效行。
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = o.buyer_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(o.created_at, 1, 10) >= u.start_date
 AND SUBSTR(o.created_at, 1, 10) < u.end_date
WHERE o.finished_at IS NULL OR o.finished_at = '';

-- ---------------------------------------------------------------------------
-- 4. 已完成归档：按 finished_at 落到对应日期分区（预计 372 个日分区）
-- ---------------------------------------------------------------------------
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_order_acc PARTITION (dt)
SELECT
  o.order_id, o.order_no, o.goods_id, o.buyer_id, o.seller_id, o.price, o.status,
  g.category, g.condition_name, g.campus AS goods_campus,
  u.college AS buyer_college, u.campus AS buyer_campus,
  o.created_at, o.paid_at, o.finished_at,
  CAST(CASE WHEN o.status = 'done' THEN 1 ELSE 0 END AS TINYINT) AS is_deal,
  DATE_FORMAT(o.finished_at, 'yyyy-MM-dd') AS dt
FROM campus_ods.ods_order_full o
LEFT JOIN campus_dim.dim_goods_full g
  ON o.goods_id = g.goods_id AND g.dt = '2026-12-16'
-- 同上：按下单时刻取拉链版本，区间左闭右开
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = o.buyer_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(o.created_at, 1, 10) >= u.start_date
 AND SUBSTR(o.created_at, 1, 10) < u.end_date
WHERE o.finished_at IS NOT NULL AND o.finished_at <> '';

-- ---------------------------------------------------------------------------
-- 5. 自检
-- ---------------------------------------------------------------------------
SELECT '总行数' AS k, COUNT(*) AS n FROM campus_dwd.dwd_trade_order_acc
UNION ALL
SELECT '池行数', COUNT(*) FROM campus_dwd.dwd_trade_order_acc WHERE dt = '9999-12-31'
UNION ALL
SELECT '归档行数', COUNT(*) FROM campus_dwd.dwd_trade_order_acc WHERE dt < '9999-12-31'
UNION ALL
SELECT '派单数', COUNT(DISTINCT order_id) FROM campus_dwd.dwd_trade_order_acc
UNION ALL
SELECT '类目缺失', COUNT(*) FROM campus_dwd.dwd_trade_order_acc WHERE category IS NULL
UNION ALL
SELECT '校区缺失', COUNT(*) FROM campus_dwd.dwd_trade_order_acc WHERE buyer_campus IS NULL;

SELECT SUBSTR(created_at, 1, 7) AS ym, COUNT(*) AS orders, SUM(is_deal) AS deals
FROM campus_dwd.dwd_trade_order_acc
GROUP BY SUBSTR(created_at, 1, 7)
ORDER BY ym;
