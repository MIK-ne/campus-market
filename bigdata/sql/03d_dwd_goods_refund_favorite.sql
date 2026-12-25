-- 03d_dwd_goods_refund_favorite.sql  DWD 补充：商品快照 / 退款 / 收藏 三张明细事实表
--
-- 【这三张表的作用】
-- ADS 层（05_ads / 05b_ads_engagement / 16_dashboard_ads）只读 DWD / DWS / DIM，分层约定是：
--   ODS  → 只被 DIM / DWD 消费（贴源、清洗、明细化）
--   DWS  → 只被 ADS 消费（按主题轻度汇总）
--   ADS  → 只读 DWD / DWS / DIM，不越过 DWD 直连 ODS
-- 直连的后果不是"风格问题"：ADS 的口径跟着 ODS 的物理字段变，
-- 业务库一改字段（状态从 goods 表挪走），大屏口径跟着改，且没有任何一层拦住。
--
-- 本文件把 ODS 的商品 / 退款 / 收藏三块数据在 DWD 落成明细事实表，
-- 供 DWS 汇总与 ADS 指标读取，链路补齐：ODS → DWD → DWS → ADS。
--
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads
-- 表名均带库前缀，不依赖 USE。

-- ============================================================
-- ① 商品域每日快照事实表（一行一商品，含审核 / 上下架 / 交易状态）
--      那张只留 shelf='on' 的在架商品，是"在售天数"用的周期快照；
--      这张保留**全部**商品（含待审 / 驳回 / 已售），是大屏在售数、已售数、
--      类目分布、校区分布的唯一数据源。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_trade_goods_snapshot_inc (
  goods_id       INT              COMMENT '商品ID',
  title          STRING           COMMENT '商品标题',
  price          DECIMAL(10,2)    COMMENT '当前售价',
  origin_price   DECIMAL(10,2)    COMMENT '原价',
  category       STRING           COMMENT '商品类目',
  condition_name STRING           COMMENT '商品成色',
  campus         STRING           COMMENT '所在校区',
  seller_id      INT              COMMENT '卖家用户ID',
  audit_status   STRING           COMMENT '审核状态：on 通过 / rejected 驳回 / pending 待审',
  shelf          STRING           COMMENT '上下架：on 在架 / off 下架',
  trade_status   STRING           COMMENT '交易状态：available 可售 / reserved 已预订 / sold 已售出',
  views          INT              COMMENT '浏览量',
  favorites      INT              COMMENT '收藏数',
  created_at     STRING           COMMENT '上架时间',
  sold_at        STRING           COMMENT '成交时间'
) COMMENT '商品域每日快照事实表（一行一商品，含审核/上下架/交易状态）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_trade_goods_snapshot_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 源取商品全量表的当日分区：15 个字段全在一张表里，一次取齐，不再依赖拉链。
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_goods_snapshot_inc PARTITION (dt='${dt}')
SELECT CAST(g.id AS INT)                     AS goods_id,
       g.title,
       CAST(g.price AS DECIMAL(10,2))        AS price,
       CAST(g.origin_price AS DECIMAL(10,2)) AS origin_price,
       g.category,
       g.condition_name,
       g.campus,
       CAST(g.seller_id AS INT)              AS seller_id,
       g.audit_status,
       g.shelf,
       g.trade_status,
       CAST(g.views AS INT)                  AS views,
       CAST(g.favorites AS INT)              AS favorites,
       g.created_at,
       g.sold_at
FROM campus_ods.ods_goods_full g
WHERE g.dt = '${dt}';

-- ============================================================
-- ② 退款域明细事实表
--    order_price 从 DWD 订单事实带出来：全额退款判定（退款额 ≥ 订单价）
--    需要订单价，ADS 不应该自己去 join 订单明细，那属于跨主题拼装。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_trade_refund_acc (
  refund_id   INT           COMMENT '退款单ID',
  order_id    INT           COMMENT '关联订单ID',
  buyer_id    INT           COMMENT '买家用户ID',
  seller_id   INT           COMMENT '卖家用户ID',
  goods_id    INT           COMMENT '商品ID',
  amount      DECIMAL(10,2) COMMENT '退款金额',
  reason      STRING        COMMENT '退款原因',
  status      STRING        COMMENT '退款状态：applied 申请中 / agreed 已同意 / rejected 已拒绝',
  created_at  STRING        COMMENT '申请时间',
  finished_at STRING        COMMENT '处理完成时间',
  order_price DECIMAL(10,2) COMMENT '关联订单成交价（取自 DWD 订单事实）'
) COMMENT '退款域明细事实表（一行一退款单）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_trade_refund_acc'
TBLPROPERTIES ('orc.compress' = 'snappy');

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=3000;
SET hive.exec.max.dynamic.partitions.pernode=3000;

-- 分区语义（累积快照，9999 池模型）：
--   dt='9999-12-31'  未处理完的退款，每次整体重写（段1，静态分区）
--   dt='yyyy-MM-dd'  已处理完的退款，按 finished_at 归档（段2，动态分区）
-- 装载源 = 未处理完的退款池 ∪ ODS 退款全量（同主键以 ts 最新为准，delete 整单剔除）
--   ODS 退款表累积各分区变更：首日 bootstrap 一次性铺入历史全部退款单，之后 Maxwell 按变更追加；
--   每次装载按全部分区重算，退款单量小、结果幂等，历史已完成退款不会因为不在当日增量里而丢失。
--
-- 为什么拆成两段写：
--   单条 INSERT OVERWRITE ... PARTITION (dt) 是动态分区，只覆盖结果集里出现过的分区。
--   某天所有退款都处理完时，结果集里没有 9999，旧的 dt='9999-12-31' 分区不会被覆盖，
--   已完成的退款会残留在池里，次日又被读回来重复计入。
--   段1 用静态分区把池整体重写，池里没有数据就是一个空分区，不会残留旧行。

-- 段1：未处理完的退款池（静态分区，整体重写）
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_refund_acc PARTITION (dt='9999-12-31')
SELECT s.refund_id, s.order_id, s.buyer_id, s.seller_id, s.goods_id, s.amount, s.reason, s.status,
       s.created_at, s.finished_at,
       CAST(o.price AS DECIMAL(10,2)) AS order_price
FROM (
  SELECT refund_id, order_id, buyer_id, seller_id, goods_id, amount, reason, status,
         created_at, finished_at
  FROM (
    SELECT u2.*,
           ROW_NUMBER() OVER (PARTITION BY refund_id ORDER BY src_pri DESC, cdc_ts DESC) AS rn
    FROM (
      -- 未处理完的退款池：历史累积，优先级别低，被当日增量覆盖
      SELECT refund_id, order_id, buyer_id, seller_id, goods_id, amount,
             reason, status, created_at, finished_at, 2 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_refund_acc
      WHERE dt = '9999-12-31'
      UNION ALL
      -- 退款全量：ODS 各分区累积的全部退款变更（首日 bootstrap + Maxwell 实时），按 ts 取最新
      SELECT CAST(data.id AS INT) AS refund_id,
             CAST(data.order_id AS INT) AS order_id,
             CAST(data.buyer_id AS INT) AS buyer_id,
             CAST(data.seller_id AS INT) AS seller_id,
             CAST(data.goods_id AS INT) AS goods_id,
             CAST(data.amount AS DECIMAL(10,2)) AS amount,
             data.reason AS reason,
             data.status AS status,
             data.created_at AS created_at,
             data.finished_at AS finished_at,
             1 AS src_pri, `ts` AS cdc_ts
      FROM campus_ods.ods_order_refund_info_inc
      WHERE `type` <> 'delete' AND data.id IS NOT NULL AND data.id <> ''
    ) u2
  ) rr
  WHERE rr.rn = 1
) s
LEFT JOIN (
  -- 订单成交价从订单累积表读（池 + 归档）：读的是已提交的数据，不与 03_dwd 争写
  SELECT order_id, price
  FROM campus_dwd.dwd_trade_order_acc
) o ON s.order_id = o.order_id
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS refund_id
  FROM campus_ods.ods_order_refund_info_inc
  WHERE `type` = 'delete' AND data.id IS NOT NULL AND data.id <> ''
) d ON s.refund_id = d.refund_id
WHERE d.refund_id IS NULL
  AND (s.finished_at IS NULL OR s.finished_at = '');

-- 段2：已处理完的退款按完成日归档（动态分区）
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_refund_acc PARTITION (dt)
SELECT s.refund_id, s.order_id, s.buyer_id, s.seller_id, s.goods_id, s.amount, s.reason, s.status,
       s.created_at, s.finished_at,
       CAST(o.price AS DECIMAL(10,2)) AS order_price,
       DATE_FORMAT(s.finished_at, 'yyyy-MM-dd') AS dt
FROM (
  SELECT refund_id, order_id, buyer_id, seller_id, goods_id, amount, reason, status,
         created_at, finished_at
  FROM (
    SELECT u2.*,
           ROW_NUMBER() OVER (PARTITION BY refund_id ORDER BY src_pri DESC, cdc_ts DESC) AS rn
    FROM (
      -- 未处理完的退款池：历史累积，优先级别低，被当日增量覆盖
      SELECT refund_id, order_id, buyer_id, seller_id, goods_id, amount,
             reason, status, created_at, finished_at, 2 AS src_pri, CAST(NULL AS BIGINT) AS cdc_ts
      FROM campus_dwd.dwd_trade_refund_acc
      WHERE dt = '9999-12-31'
      UNION ALL
      -- 退款全量：ODS 各分区累积的全部退款变更（首日 bootstrap + Maxwell 实时），按 ts 取最新
      SELECT CAST(data.id AS INT) AS refund_id,
             CAST(data.order_id AS INT) AS order_id,
             CAST(data.buyer_id AS INT) AS buyer_id,
             CAST(data.seller_id AS INT) AS seller_id,
             CAST(data.goods_id AS INT) AS goods_id,
             CAST(data.amount AS DECIMAL(10,2)) AS amount,
             data.reason AS reason,
             data.status AS status,
             data.created_at AS created_at,
             data.finished_at AS finished_at,
             1 AS src_pri, `ts` AS cdc_ts
      FROM campus_ods.ods_order_refund_info_inc
      WHERE `type` <> 'delete' AND data.id IS NOT NULL AND data.id <> ''
    ) u2
  ) rr
  WHERE rr.rn = 1
) s
LEFT JOIN (
  -- 订单成交价从订单累积表读（池 + 归档）：读的是已提交的数据，不与 03_dwd 争写
  SELECT order_id, price
  FROM campus_dwd.dwd_trade_order_acc
) o ON s.order_id = o.order_id
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS refund_id
  FROM campus_ods.ods_order_refund_info_inc
  WHERE `type` = 'delete' AND data.id IS NOT NULL AND data.id <> ''
) d ON s.refund_id = d.refund_id
WHERE d.refund_id IS NULL
  AND s.finished_at IS NOT NULL AND s.finished_at <> '';

-- 当日增量事实表：只放当天发生变更的退款（09c 写入）
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_trade_refund_inc (
  refund_id   INT           COMMENT '退款单ID',
  order_id    INT           COMMENT '关联订单ID',
  buyer_id    INT           COMMENT '买家用户ID',
  seller_id   INT           COMMENT '卖家用户ID',
  goods_id    INT           COMMENT '商品ID',
  amount      DECIMAL(10,2) COMMENT '退款金额',
  reason      STRING        COMMENT '退款原因',
  status      STRING        COMMENT '退款状态',
  created_at  STRING        COMMENT '申请时间',
  finished_at STRING        COMMENT '处理完成时间',
  order_price DECIMAL(10,2) COMMENT '关联订单成交价'
) COMMENT '退款域增量事实表（只含当天发生变更的退款单）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_trade_refund_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- ============================================================
-- ③ 用户收藏明细事实表（一行一收藏记录）
--    收藏转化率（收藏 → 成交）在 DWS 聚合，ADS 只读汇总结果。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_user_favorite_acc (
  favorite_id BIGINT COMMENT '收藏记录ID',
  user_id     BIGINT COMMENT '收藏用户ID',
  goods_id    BIGINT COMMENT '商品ID',
  created_at  STRING COMMENT '收藏时间'
) COMMENT '用户收藏明细事实表（一行一收藏记录）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_user_favorite_acc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 当日全量 = 昨日分区 + 当日增量合并（收藏没有终点状态，按每日全量保留，可回溯）
INSERT OVERWRITE TABLE campus_dwd.dwd_user_favorite_acc PARTITION (dt='${dt}')
SELECT g.favorite_id, g.user_id, g.goods_id, g.created_at
FROM (
  SELECT u.favorite_id, u.user_id, u.goods_id, u.created_at,
         ROW_NUMBER() OVER (PARTITION BY u.favorite_id ORDER BY u.pri, u.ts DESC) AS rn
  FROM (
    SELECT favorite_id, user_id, goods_id, created_at, 2 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_dwd.dwd_user_favorite_acc
    WHERE dt = DATE_FORMAT(DATE_SUB('${dt}', 1), 'yyyy-MM-dd')
    UNION ALL
    -- 当日增量改读 DWD 收藏明细（09c 已解析并去掉 delete）
    SELECT favorite_id, user_id, goods_id, created_at, 1 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_dwd.dwd_user_favorite_inc
    WHERE dt = '${dt}'
    UNION ALL
    -- 首日初始化：昨日累积分区还不存在时，用 ODS 当日收藏增量建首版基数。
    -- 已有昨日分区时 c.n > 0，本段被 CROSS JOIN 过滤为空。
    -- 数据源用 ods_favor_info_inc（不是 ods_favorite_full）：后者是 bootstrap 的临时表，跑完即删。
    SELECT CAST(f.data.id AS BIGINT) AS favorite_id,
           CAST(f.data.user_id AS BIGINT) AS user_id,
           CAST(f.data.goods_id AS BIGINT) AS goods_id,
           f.data.created_at, 3 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_ods.ods_favor_info_inc f
    CROSS JOIN (
      SELECT COUNT(*) AS n FROM campus_dwd.dwd_user_favorite_acc
      WHERE dt = DATE_FORMAT(DATE_SUB('${dt}', 1), 'yyyy-MM-dd')
    ) c
    WHERE f.dt = '${dt}' AND f.`type` <> 'delete' AND c.n = 0
  ) u
) g
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS BIGINT) AS favorite_id
  FROM campus_ods.ods_favor_info_inc
  WHERE dt = '${dt}' AND `type` = 'delete'
) d ON g.favorite_id = d.favorite_id
WHERE g.rn = 1 AND d.favorite_id IS NULL;

-- 当日增量事实表：只放当天新增的收藏（09c 写入）
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_user_favorite_inc (
  favorite_id BIGINT COMMENT '收藏记录ID',
  user_id     BIGINT COMMENT '收藏用户ID',
  goods_id    BIGINT COMMENT '商品ID',
  created_at  STRING COMMENT '收藏时间'
) COMMENT '用户收藏增量事实表（只含当天新增的收藏）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_user_favorite_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');


-- ============================================================
-- 自检：打印三张明细表的行数，跑完对照上游 ODS 分区行数即可
-- （只打印、不自动比较：差异要人看，靠这里 exit 1 反而会挡住排查）
-- ============================================================
SELECT 'dwd_trade_goods_snapshot_inc' AS t, COUNT(*) AS n
  FROM campus_dwd.dwd_trade_goods_snapshot_inc WHERE dt='${dt}'
UNION ALL
SELECT 'dwd_trade_refund_pool', COUNT(*)
  FROM campus_dwd.dwd_trade_refund_acc WHERE dt='9999-12-31'
UNION ALL
SELECT 'dwd_trade_refund_archived', COUNT(*)
  FROM campus_dwd.dwd_trade_refund_acc WHERE dt<'9999-12-31'
UNION ALL
SELECT 'dwd_user_favorite_acc', COUNT(*)
  FROM campus_dwd.dwd_user_favorite_acc WHERE dt='${dt}';
