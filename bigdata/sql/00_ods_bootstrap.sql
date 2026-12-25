-- 00_ods_bootstrap.sql  首日历史装载（一次性）
-- 用法:
--   bash bigdata/etl/1_mysql_to_hdfs_full.sh 2026-12-16      # DataX 把 5 张增量业务表导成 TSV
--   hive --hivevar dt=2026-12-16 -f bigdata/sql/00_ods_bootstrap.sql
--
-- 作用：把 DataX 导出的全量 TSV 转成 ODS 增量表的 bootstrap-insert 分区，
--       转完即删用户/订单/留言/收藏 4 张临时全量表；退款全量表 ods_refund_full 保留，
--       作为 ODS 层的退款全量基线。商品与类目不在这里——它们本身就是每日全量，
--       由 01a_ods_full.sql 长期保留，不需要转成增量。
-- 幂等：bootstrap 分区用 INSERT OVERWRITE，重跑结果一致；表已删时 DDL 会重建再读。
--
-- 增量表的首日分区由 DataX 全量 TSV 转写生成，标记 pri=1 区分日常增量（pri=2）。
-- 不依赖 maxwell-bootstrap：本链路首日要一次补 5 张业务表的历史，DataX 更省一次全库扫描。
-- 详见 README「首日为什么要单独一步」。

SET hive.exec.compress.output=false;
-- 订单/退款/留言/收藏按业务时间（created_at）落到各自的 dt 分区，而不是整包塞进跑批当天。
-- 原因：MySQL 里有 372 天的历史，若全塞进一个 dt，DWD/DWS/ADS 就只有一天有数，
--       大屏「近 7 日订单趋势」「卖家成交 TOP」这类时间序列全部退化成单点。
-- hist_from_dt 控制往回铺几天，默认由调用方传（如 7 天前），只铺近 N 天避免全量 372 天太重。
SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;

-- ============================================================
-- ① 用户
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_user_full (
  id         INT    COMMENT '用户ID',
  phone      STRING COMMENT '手机号',
  password   STRING COMMENT '密码',
  nickname   STRING COMMENT '昵称',
  qq         STRING COMMENT 'QQ',
  college    STRING COMMENT '学院',
  campus     STRING COMMENT '校区',
  power      INT    COMMENT '权限等级',
  status     STRING COMMENT '账号状态',
  color      STRING COMMENT '头像色',
  created_at STRING COMMENT '注册时间',
  last_login STRING COMMENT '最后登录'
) COMMENT '用户全量表（仅首日 bootstrap 使用，装载后删除）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
NULL DEFINED AS '\\N'
STORED AS TEXTFILE
LOCATION '/campus/ods/user';

ALTER TABLE campus_ods.ods_user_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/user/dt=${hivevar:dt}';

INSERT OVERWRITE TABLE campus_ods.ods_user_inc PARTITION (dt='${hivevar:dt}')
SELECT 'bootstrap-insert', CAST(0 AS BIGINT),
       named_struct('id', CAST(id AS STRING),
                    'phone', phone,
                    'password', password,
                    'nickname', nickname,
                    'qq', qq,
                    'college', college,
                    'campus', campus,
                    'power', CAST(power AS STRING),
                    'status', status,
                    'color', color,
                    'created_at', created_at,
                    'last_login', last_login),
       map()
FROM campus_ods.ods_user_full WHERE dt='${hivevar:dt}';

-- ============================================================
-- ② 订单
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_order_full (
  id          INT           COMMENT '订单ID',
  order_no    STRING        COMMENT '订单号',
  goods_id    INT           COMMENT '商品ID',
  buyer_id    INT           COMMENT '买家ID',
  seller_id   INT           COMMENT '卖家ID',
  price       DECIMAL(10,2) COMMENT '成交价',
  status      STRING        COMMENT '订单状态',
  created_at  STRING        COMMENT '下单时间',
  paid_at     STRING        COMMENT '支付时间',
  finished_at STRING        COMMENT '完成时间'
) COMMENT '订单全量表（仅首日 bootstrap 使用，装载后删除）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
NULL DEFINED AS '\\N'
STORED AS TEXTFILE
LOCATION '/campus/ods/order';

ALTER TABLE campus_ods.ods_order_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/order/dt=${hivevar:dt}';

INSERT OVERWRITE TABLE campus_ods.ods_order_info_inc PARTITION (dt)
SELECT 'bootstrap-insert', CAST(0 AS BIGINT),
       named_struct('id', CAST(id AS STRING),
                    'order_no', order_no,
                    'goods_id', CAST(goods_id AS STRING),
                    'buyer_id', CAST(buyer_id AS STRING),
                    'seller_id', CAST(seller_id AS STRING),
                    'price', CAST(price AS STRING),
                    'status', status,
                    'remark', CAST(NULL AS STRING),
                    'pay_method', CAST(NULL AS STRING),
                    'created_at', created_at,
                    'paid_at', paid_at,
                    'finished_at', finished_at,
                    'cancelled_at', CAST(NULL AS STRING),
                    'cancel_by', CAST(NULL AS STRING),
                    'cancel_reason', CAST(NULL AS STRING),
                    'updated_at', CAST(NULL AS STRING)),
       map(),
       COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') AS dt
FROM campus_ods.ods_order_full
WHERE dt='${hivevar:dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') >= '${hivevar:hist_from_dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') <= '${hivevar:dt}';

-- ============================================================
-- ③ 退款
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_refund_full (
  id          INT           COMMENT '退款单ID',
  order_id    INT           COMMENT '订单ID',
  buyer_id    INT           COMMENT '买家ID',
  seller_id   INT           COMMENT '卖家ID',
  goods_id    INT           COMMENT '商品ID',
  amount      DECIMAL(10,2) COMMENT '退款金额',
  reason      STRING        COMMENT '退款原因',
  status      STRING        COMMENT '退款状态',
  created_at  STRING        COMMENT '申请时间',
  finished_at STRING        COMMENT '完成时间'
) COMMENT '退款全量表（仅首日 bootstrap 使用，装载后删除）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
NULL DEFINED AS '\\N'
STORED AS TEXTFILE
LOCATION '/campus/ods/refund';

ALTER TABLE campus_ods.ods_refund_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/refund/dt=${hivevar:dt}';

INSERT OVERWRITE TABLE campus_ods.ods_order_refund_info_inc PARTITION (dt)
SELECT 'bootstrap-insert', CAST(0 AS BIGINT),
       named_struct('id', CAST(id AS STRING),
                    'order_id', CAST(order_id AS STRING),
                    'buyer_id', CAST(buyer_id AS STRING),
                    'seller_id', CAST(seller_id AS STRING),
                    'goods_id', CAST(goods_id AS STRING),
                    'amount', CAST(amount AS STRING),
                    'reason', reason,
                    'status', status,
                    'created_at', created_at,
                    'finished_at', finished_at),
       map(),
       COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') AS dt
FROM campus_ods.ods_refund_full
WHERE dt='${hivevar:dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') >= '${hivevar:hist_from_dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') <= '${hivevar:dt}';

-- ============================================================
-- ④ 留言
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_comment_full (
  id         BIGINT COMMENT '留言ID',
  goods_id   BIGINT COMMENT '商品ID',
  user_id    BIGINT COMMENT '用户ID',
  parent_id  STRING COMMENT '父留言ID',
  content    STRING COMMENT '内容',
  mentions   STRING COMMENT '提及用户',
  created_at STRING COMMENT '留言时间',
  edited_at  STRING COMMENT '编辑时间'
) COMMENT '留言全量表（仅首日 bootstrap 使用，装载后删除）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
NULL DEFINED AS '\\N'
STORED AS TEXTFILE
LOCATION '/campus/ods/comment';

ALTER TABLE campus_ods.ods_comment_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/comment/dt=${hivevar:dt}';

INSERT OVERWRITE TABLE campus_ods.ods_comment_info_inc PARTITION (dt)
SELECT 'bootstrap-insert', CAST(0 AS BIGINT),
       named_struct('id', CAST(id AS STRING),
                    'goods_id', CAST(goods_id AS STRING),
                    'user_id', CAST(user_id AS STRING),
                    'parent_id', parent_id,
                    'content', content,
                    'mentions', mentions,
                    'created_at', created_at,
                    'edited_at', edited_at),
       map(),
       COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') AS dt
FROM campus_ods.ods_comment_full
WHERE dt='${hivevar:dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') >= '${hivevar:hist_from_dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') <= '${hivevar:dt}';

-- ============================================================
-- ⑤ 收藏
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_favorite_full (
  id         BIGINT COMMENT '收藏记录ID',
  user_id    BIGINT COMMENT '用户ID',
  goods_id   BIGINT COMMENT '商品ID',
  created_at STRING COMMENT '收藏时间'
) COMMENT '收藏全量表（仅首日 bootstrap 使用，装载后删除）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
NULL DEFINED AS '\\N'
STORED AS TEXTFILE
LOCATION '/campus/ods/favorite';

ALTER TABLE campus_ods.ods_favorite_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/favorite/dt=${hivevar:dt}';

INSERT OVERWRITE TABLE campus_ods.ods_favor_info_inc PARTITION (dt)
SELECT 'bootstrap-insert', CAST(0 AS BIGINT),
       named_struct('id', CAST(id AS STRING),
                    'user_id', CAST(user_id AS STRING),
                    'goods_id', CAST(goods_id AS STRING),
                    'created_at', created_at),
       map(),
       COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') AS dt
FROM campus_ods.ods_favorite_full
WHERE dt='${hivevar:dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') >= '${hivevar:hist_from_dt}'
  AND COALESCE(SUBSTR(created_at, 1, 10), '${hivevar:dt}') <= '${hivevar:dt}';

-- ============================================================
-- ⑥ 自检：7 张增量表的 bootstrap 分区行数
-- ============================================================
SELECT 'user' AS t,    COUNT(*) AS n FROM campus_ods.ods_user_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'order',   COUNT(*) FROM campus_ods.ods_order_info_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'refund',  COUNT(*) FROM campus_ods.ods_order_refund_info_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'comment', COUNT(*) FROM campus_ods.ods_comment_info_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'favorite',COUNT(*) FROM campus_ods.ods_favor_info_inc WHERE dt='${hivevar:dt}';

-- ============================================================
-- ⑦ 用完即删临时全量表（只删 Metastore 元数据，HDFS 的 TSV 由 shell 决定是否清）
--    退款全量 ods_refund_full 是 ODS 长期表，不在删除之列
-- ============================================================
DROP TABLE IF EXISTS campus_ods.ods_user_full;
DROP TABLE IF EXISTS campus_ods.ods_order_full;
-- ods_refund_full 不删：它是 ODS 层的退款全量基线（ODS 10 张之一），
-- 日常退款走 ods_order_refund_info_inc 增量，这张表保留可供回溯首日退款明细。
DROP TABLE IF EXISTS campus_ods.ods_comment_full;
DROP TABLE IF EXISTS campus_ods.ods_favorite_full;
