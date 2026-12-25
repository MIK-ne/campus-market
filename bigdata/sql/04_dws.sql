-- DWS 层：公共汇总层（日粒度：校区 / 类目 / 商品状态 / 支付分布）
-- 从同一批 DWD 派生多个粒度，保证各粒度相加等于总数
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- 交易域 校区粒度 订单最近 1 日汇总
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_campus_order_1d (
  campus           STRING           COMMENT '校区',
  order_cnt        INT              COMMENT '下单单数',
  deal_cnt         INT              COMMENT '成交单数',
  gmv              DECIMAL(20,2)    COMMENT '成交金额',
  buyer_cnt        INT              COMMENT '买家数',
  seller_cnt       INT              COMMENT '卖家数',
  avg_order_price  DECIMAL(10,2)    COMMENT '客单价'
) COMMENT '交易域校区粒度 1 日汇总'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_campus_order_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 成交口径：一律用 DWD 的 is_deal（等价于 status='done'），
-- deal_cnt / gmv / avg_order_price 三个指标必须同源，否则客单价会被除以一个更小的分母。
-- 校区口径：优先买家校区；买家账号已注销时取商品所在校区；两者都缺的归「校外周边」，
-- 保证各校区 gmv 之和等于全平台 gmv，不因维度缺失多出一行。
INSERT OVERWRITE TABLE campus_dws.dws_trade_campus_order_1d PARTITION (dt='${dt}')
SELECT COALESCE(a.buyer_campus, a.goods_campus, '校外周边') AS campus,
       COUNT(*)                                             AS order_cnt,
       SUM(is_deal)                                         AS deal_cnt,
       SUM(IF(is_deal = 1, price, 0))                       AS gmv,
       COUNT(DISTINCT buyer_id)                             AS buyer_cnt,
       COUNT(DISTINCT seller_id)                            AS seller_cnt,
       CAST(ROUND(SUM(IF(is_deal = 1, price, 0)) / NULLIF(SUM(is_deal), 0), 2) AS DECIMAL(10,2))
FROM (
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt = '9999-12-31'
  UNION ALL
  SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt <> '9999-12-31'
) a
GROUP BY COALESCE(a.buyer_campus, a.goods_campus, '校外周边');

SELECT campus, order_cnt, deal_cnt, gmv FROM campus_dws.dws_trade_campus_order_1d WHERE dt='${dt}' ORDER BY gmv DESC;

-- ============================================================
-- 商品 / 退款 / 收藏 三个主题的 DWS 汇总
--
-- 作用：把口径收在 DWS，ADS 不直连 ODS（否则应用层口径跟着贴源层物理字段漂移，
-- 业务库一改字段大屏口径就变，中间没有任何一层能拦住）：
--   ODS → DWD（明细事实）→ DWS（主题汇总）→ ADS（只读 DWS/DWD/DIM）
--
-- 依赖：03d_dwd_goods_refund_favorite.sql（商品/退款/收藏三张 DWD 明细）
-- ============================================================

-- ---------- 商品域：全站状态汇总（1 行） ----------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_goods_status_1d (
  goods_cnt   INT COMMENT '商品总数',
  on_sale_cnt INT COMMENT '在售商品数：审核通过 且 在架 且 未售出',
  sold_cnt    INT COMMENT '已售商品数',
  new_cnt     INT COMMENT '当日新增商品数：变更明细里 change_type=new 的条数'
) COMMENT '商品域全站状态汇总（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_goods_status_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 存量与当日新增放在一次聚合里：存量来自商品快照，新增来自变更明细的 new。
INSERT OVERWRITE TABLE campus_dws.dws_trade_goods_status_1d PARTITION (dt='${dt}')
SELECT CAST(SUM(IF(src='snap', 1, 0)) AS INT),
       -- COALESCE 兜底：分区为空时 SUM 返回 NULL，大屏 KPI 会变成空而不是 0
       CAST(COALESCE(SUM(IF(src='snap' AND audit_status='on' AND shelf<>'off' AND trade_status<>'sold', 1, 0)), 0) AS INT),
       CAST(COALESCE(SUM(IF(src='snap' AND trade_status='sold', 1, 0)), 0) AS INT),
       CAST(COALESCE(SUM(IF(src='chg' AND change_type='new', 1, 0)), 0) AS INT)
FROM (
  SELECT 'snap' AS src, audit_status, shelf, trade_status, CAST(NULL AS STRING) AS change_type
  FROM campus_dwd.dwd_trade_goods_snapshot_inc WHERE dt='${dt}'
  UNION ALL
  SELECT 'chg', CAST(NULL AS STRING), CAST(NULL AS STRING), CAST(NULL AS STRING), change_type
  FROM campus_dwd.dwd_goods_change_inc WHERE dt='${dt}'
) t;

-- ---------- 商品域：类目粒度汇总 ----------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_goods_category_1d (
  category    STRING COMMENT '商品类目',
  goods_cnt   INT    COMMENT '该类目商品总数',
  on_sale_cnt INT    COMMENT '该类目在售商品数',
  sold_cnt    INT    COMMENT '该类目已售商品数'
) COMMENT '商品域类目粒度汇总（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_goods_category_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_trade_goods_category_1d PARTITION (dt='${dt}')
SELECT category,
       CAST(COUNT(*) AS INT),
       CAST(COALESCE(SUM(IF(audit_status='on' AND shelf<>'off' AND trade_status<>'sold', 1, 0)), 0) AS INT),
       CAST(COALESCE(SUM(IF(trade_status='sold', 1, 0)), 0) AS INT)
FROM campus_dwd.dwd_trade_goods_snapshot_inc
WHERE dt='${dt}'
GROUP BY category;

-- ---------- 商品域：校区在售分布 ----------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_goods_campus_1d (
  campus     STRING COMMENT '校区',
  goods_cnt  INT    COMMENT '该校区在售商品数'
) COMMENT '商品域校区在售分布（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_goods_campus_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_trade_goods_campus_1d PARTITION (dt='${dt}')
SELECT COALESCE(campus, '未知校区'), CAST(COUNT(*) AS INT)
FROM campus_dwd.dwd_trade_goods_snapshot_inc
WHERE dt='${dt}'
  AND audit_status='on' AND shelf<>'off' AND trade_status<>'sold'
GROUP BY COALESCE(campus, '未知校区');

-- ---------- 退款域：汇总（1 行） ----------
-- refund_amt 只算 agreed：申请中 / 已拒绝的钱没退出去，
-- 计进净收入会把 gmv - refund_amt 算小，净收入反而低于实际。
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_refund_1d (
  refund_cnt       INT           COMMENT '退款单数',
  refund_amt       DECIMAL(20,2) COMMENT '已同意退款金额',
  agreed_cnt       INT           COMMENT '已同意退款单数',
  agreed_amt       DECIMAL(20,2) COMMENT '已同意退款金额',
  full_cnt         INT           COMMENT '全额退款单数（退款额 ≥ 订单价）',
  avg_handle_hours DECIMAL(10,2) COMMENT '平均处理时长（小时）'
) COMMENT '退款域汇总（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_refund_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_trade_refund_1d PARTITION (dt='${dt}')
SELECT CAST(COUNT(*) AS INT),
       CAST(COALESCE(SUM(IF(status='agreed', amount, 0)), 0) AS DECIMAL(20,2)),
       CAST(COALESCE(SUM(IF(status='agreed', 1, 0)), 0) AS INT),
       CAST(COALESCE(SUM(IF(status='agreed', amount, 0)), 0) AS DECIMAL(20,2)),
       -- 全额退款 = 已同意且退款额不小于订单价
       CAST(COALESCE(SUM(IF(status='agreed' AND order_price IS NOT NULL AND amount >= order_price, 1, 0)), 0) AS INT),
       CAST(COALESCE(ROUND(AVG(IF(finished_at IS NOT NULL,
                         (UNIX_TIMESTAMP(finished_at) - UNIX_TIMESTAMP(created_at)) / 3600,
                         NULL)), 2), 0) AS DECIMAL(10,2))
FROM (
  SELECT * FROM campus_dwd.dwd_trade_refund_acc WHERE dt = '9999-12-31'
  UNION ALL
  SELECT * FROM campus_dwd.dwd_trade_refund_acc WHERE dt <> '9999-12-31'
) r;

-- ---------- 退款域：原因分布 ----------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_trade_refund_reason_1d (
  reason     STRING        COMMENT '退款原因',
  cnt        INT           COMMENT '该原因退款单数',
  amount     DECIMAL(20,2) COMMENT '该原因退款金额',
  agree_cnt  INT           COMMENT '该原因已同意单数',
  total_cnt  INT           COMMENT '全部退款单数（用于算占比）'
) COMMENT '退款域原因分布（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_trade_refund_reason_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 窗口函数求全部退款笔数，供占比用；不用标量子查询（Hive 对它支持不稳）。
-- 窗口函数放在子查询里再 CAST，避免 CAST 直接包住 OVER() 在 Hive 2.x 上解析不稳。
INSERT OVERWRITE TABLE campus_dws.dws_trade_refund_reason_1d PARTITION (dt='${dt}')
SELECT reason, cnt, amount, agree_cnt, CAST(total_cnt AS INT)
FROM (
  SELECT reason,
         COUNT(*)                                            AS cnt,
         CAST(SUM(amount) AS DECIMAL(20,2))                   AS amount,
         SUM(IF(status='agreed', 1, 0))                       AS agree_cnt,
         SUM(COUNT(*)) OVER ()                               AS total_cnt
  FROM (
    SELECT * FROM campus_dwd.dwd_trade_refund_acc WHERE dt = '9999-12-31'
    UNION ALL
    SELECT * FROM campus_dwd.dwd_trade_refund_acc WHERE dt <> '9999-12-31'
  ) r
  GROUP BY reason
) t;

-- ---------- 用户域：商品粒度收藏汇总 ----------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_user_favorite_goods_1d (
  goods_id     BIGINT COMMENT '商品ID',
  fav_cnt      BIGINT COMMENT '收藏次数',
  fav_user_cnt BIGINT COMMENT '收藏人数'
) COMMENT '用户域商品粒度收藏汇总（1 日）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_user_favorite_goods_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_user_favorite_goods_1d PARTITION (dt='${dt}')
SELECT goods_id,
       CAST(COUNT(*) AS BIGINT),
       CAST(COUNT(DISTINCT user_id) AS BIGINT)
FROM campus_dwd.dwd_user_favorite_acc
WHERE dt='${dt}'
GROUP BY goods_id;

-- ---------- 自检：DWS 三块汇总的行数 ----------
SELECT 'goods_status' AS t, COUNT(*) AS n FROM campus_dws.dws_trade_goods_status_1d WHERE dt='${dt}'
UNION ALL SELECT 'goods_category', COUNT(*) FROM campus_dws.dws_trade_goods_category_1d WHERE dt='${dt}'
UNION ALL SELECT 'goods_campus', COUNT(*) FROM campus_dws.dws_trade_goods_campus_1d WHERE dt='${dt}'
UNION ALL SELECT 'refund', COUNT(*) FROM campus_dws.dws_trade_refund_1d WHERE dt='${dt}'
UNION ALL SELECT 'refund_reason', COUNT(*) FROM campus_dws.dws_trade_refund_reason_1d WHERE dt='${dt}'
UNION ALL SELECT 'favorite_goods', COUNT(*) FROM campus_dws.dws_user_favorite_goods_1d WHERE dt='${dt}';
