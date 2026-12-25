-- DWD 层：交易域下单累积快照表，关联 DIM 补维度属性
-- 分区语义（累积快照，9999 池模型）：
--   dt='9999-12-31'  未完成订单池（status<>'done' 或没有完成时间），每次整体重写
--   dt='yyyy-MM-dd'  已完成订单，按 finished_at 归档到对应日期
-- 装载源 = 未完成池（dt='9999-12-31'）∪ 当日 ODS 增量（同一主键以增量最新一条为准，delete 整单剔除）
-- 分区列 = 完成时间所在日期，没有完成时间就落 '9999-12-31'
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=3000;
SET hive.exec.max.dynamic.partitions.pernode=3000;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_trade_order_acc (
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

-- 为什么拆成两段写：
--   单条 INSERT OVERWRITE ... PARTITION (dt) 是动态分区，只覆盖结果集里出现过的分区。
--   某天所有订单都完成时，结果集里没有 9999，旧的 dt='9999-12-31' 分区不会被覆盖，
--   已完成的单会残留在池里，次日又被读回来重复计入。
--   段1 用静态分区把池整体重写，池里没有数据就是一个空分区，不会残留旧行。

-- 段1：未完成订单池（静态分区，整体重写）
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_order_acc PARTITION (dt='9999-12-31')
SELECT
  s.order_id, s.order_no, s.goods_id, s.buyer_id, s.seller_id, s.price, s.status,
  g.category, g.condition_name, g.campus,
  u.college AS buyer_college, u.campus AS buyer_campus,
  s.created_at, s.paid_at, s.finished_at,
  -- 成交口径全链路唯一：只有 status='done'（买家确认收货完成）才算成交。
  -- paid 是「已付款未完成」，计入下单但不计入成交，否则 GMV 含未完成单、
  -- 而 deal_cnt 只算 done，avg_price 与 refund_rate 会系统性偏高。
  CASE WHEN s.status = 'done' THEN 1 ELSE 0 END AS is_deal
FROM (
  SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
         created_at, paid_at, finished_at
  FROM (
    SELECT u2.*,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY src_pri DESC, cdc_ts DESC) AS rn
    FROM (
      -- 未完成池：历史累积的未完成单，优先级别低，被当日增量覆盖
      SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
             created_at, paid_at, finished_at, 2 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_order_acc
      WHERE dt = '9999-12-31'
      UNION ALL
      -- 当日增量：优先级高，同主键内按 ts 取最新
      -- 源取 DWD 订单增量明细（09b 已把 ODS 增量加工成宽表），不再回到 ODS 解析 struct：
      -- 这样 ODS → DWD 明细 → DWD 累积的链路是完整的，明细表也有了真实下游。
      SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
             created_at, paid_at, finished_at, 1 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_order_inc
      WHERE dt = '${dt}'
    ) u2
  ) r
  WHERE r.rn = 1
) s
LEFT JOIN campus_dim.dim_goods_full g
  ON s.goods_id = g.goods_id AND g.dt = '${dt}'
-- 买家属性按下单时刻取：走用户拉链区间匹配。用户改学院/校区后，
-- 历史订单仍归到下单当时的院校与校区，校区 GMV 与院校分布可复现。
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = s.buyer_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(s.created_at, 1, 10) >= u.start_date
 AND SUBSTR(s.created_at, 1, 10) < u.end_date
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS order_id
  FROM campus_ods.ods_order_info_inc
  WHERE dt = '${dt}' AND `type` = 'delete' AND data.id IS NOT NULL AND data.id <> ''
) d ON s.order_id = d.order_id
-- delete 的整单不进表
WHERE d.order_id IS NULL
  AND (s.finished_at IS NULL OR s.finished_at = '');

-- 段2：已完成订单按完成日归档（动态分区）
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_order_acc PARTITION (dt)
SELECT
  s.order_id, s.order_no, s.goods_id, s.buyer_id, s.seller_id, s.price, s.status,
  g.category, g.condition_name, g.campus,
  u.college AS buyer_college, u.campus AS buyer_campus,
  s.created_at, s.paid_at, s.finished_at,
  CASE WHEN s.status = 'done' THEN 1 ELSE 0 END AS is_deal,
  DATE_FORMAT(s.finished_at, 'yyyy-MM-dd') AS dt
FROM (
  SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
         created_at, paid_at, finished_at
  FROM (
    SELECT u2.*,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY src_pri DESC, cdc_ts DESC) AS rn
    FROM (
      -- 已归档历史：优先级最低，src_pri=3。
      -- 这一段必须加，否则累积快照会丢历史：动态分区 OVERWRITE 只覆盖「本次结果集里
      -- 出现过的 dt」，结果集若只含「池 ∪ 当日增量」，重跑某一天就把该日归档分区
      -- 整体换成仅当日那几单。12-24 实测到过：重跑 12-15 后，12-12 由 24 行变 14 行、
      -- 12-14 由 26 行变 42 行、12-16 由 109 行变 4 行。加上历史后语义变成
      -- 「全表 ∪ 当日增量 → 重写全表分区」，重复执行结果一致（幂等）。
      SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
             created_at, paid_at, finished_at, 3 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_order_acc
      WHERE dt < '9999-12-31'
      UNION ALL
      -- 未完成池：历史累积的未完成单，优先级次之，被当日增量覆盖
      SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
             created_at, paid_at, finished_at, 2 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_order_acc
      WHERE dt = '9999-12-31'
      UNION ALL
      -- 当日增量：优先级高，同主键内按 ts 取最新
      SELECT order_id, order_no, goods_id, buyer_id, seller_id, price, status,
             created_at, paid_at, finished_at, 1 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_order_inc
      WHERE dt = '${dt}'
    ) u2
  ) r
  WHERE r.rn = 1
) s
LEFT JOIN campus_dim.dim_goods_full g
  ON s.goods_id = g.goods_id AND g.dt = '${dt}'
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = s.buyer_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(s.created_at, 1, 10) >= u.start_date
 AND SUBSTR(s.created_at, 1, 10) < u.end_date
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS order_id
  FROM campus_ods.ods_order_info_inc
  WHERE dt = '${dt}' AND `type` = 'delete' AND data.id IS NOT NULL AND data.id <> ''
) d ON s.order_id = d.order_id
WHERE d.order_id IS NULL
  AND s.finished_at IS NOT NULL AND s.finished_at <> '';

-- 当日增量事务事实表：只放「跑批当天发生变更」的订单（09b 写入），不含历史
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_trade_order_inc (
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
) COMMENT '交易域下单增量事实表（只含当天发生变更的订单）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_trade_order_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 自检：池内未完成单 + 已归档完成单；两者之和应等于全量订单数
SELECT 'pool' AS k, COUNT(*) AS n, SUM(IF(category IS NULL, 1, 0)) AS miss_category
  FROM campus_dwd.dwd_trade_order_acc WHERE dt = '9999-12-31'
UNION ALL
SELECT 'archived', COUNT(*), SUM(IF(category IS NULL, 1, 0))
  FROM campus_dwd.dwd_trade_order_acc WHERE dt < '9999-12-31'
UNION ALL
SELECT 'gmv_all', CAST(SUM(IF(is_deal = 1, price, 0)) AS BIGINT), COUNT(*)
  FROM campus_dwd.dwd_trade_order_acc;
