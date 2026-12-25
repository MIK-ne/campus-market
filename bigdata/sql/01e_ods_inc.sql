-- 01e_ods_inc.sql  ODS 层增量表（Maxwell binlog → Kafka → Flume → HDFS → Hive）
-- 用法: hive --hivevar dt=2026-12-16 -f 01e_ods_inc.sql
-- 说明: 本脚本每天都会跑（6_run_cdc.sh 先跑它挂分区，3_run_hive.sh 也排了它），
--       所以建表一律 IF NOT EXISTS，只有已下线的旧表才 DROP。
--
-- 结构：type / ts / data(struct) / old(map) + dt 分区，行格式 JsonSerDe。
--   type = insert / update / delete；首日历史由 00_ods_bootstrap.sql 写成 bootstrap-insert。
-- 分区不靠 msck：每个 dt 由本脚本 ALTER TABLE ADD PARTITION 显式挂，
-- 指向 /campus/ods/db/<表>_inc/<dt>（Flume a3 的 %Y-%m-%d 目录，不带 dt= 前缀）。
--
-- 覆盖 5 张走增量的业务表：订单、退款、留言、收藏、用户。
-- 商品与类目行数少、变更少，走每日全量（01a_ods_full.sql），不在这里。
-- 其余业务表（公告、会话、浏览历史、图片、私信、登录、限流）不入仓，不建空表。

-- 早期「一行一条 binlog 文本」的原始表已由 ods_order_info_inc 取代
DROP TABLE IF EXISTS campus_ods.ods_db_t_shop_order_full;

-- ① 订单
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_order_info_inc
(
  `type` STRING COMMENT '变动类型：insert/update/delete',
  `ts`   BIGINT COMMENT '变动时间戳',
  `data` STRUCT<id:STRING,
                order_no:STRING,
                goods_id:STRING,
                buyer_id:STRING,
                seller_id:STRING,
                price:STRING,
                status:STRING,
                remark:STRING,
                pay_method:STRING,
                created_at:STRING,
                paid_at:STRING,
                finished_at:STRING,
                cancelled_at:STRING,
                cancel_by:STRING,
                cancel_reason:STRING,
                updated_at:STRING> COMMENT '数据',
  `old`  MAP<STRING,STRING> COMMENT '旧值'
) COMMENT '订单表（增量）'
PARTITIONED BY (`dt` STRING COMMENT '分区日期')
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.JsonSerDe'
LOCATION '/campus/ods/db/t_shop_order_inc'
TBLPROPERTIES ('compression.codec'='org.apache.hadoop.io.compress.GzipCodec');

-- ② 退款
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_order_refund_info_inc
(
  `type` STRING COMMENT '变动类型',
  `ts`   BIGINT COMMENT '变动时间戳',
  `data` STRUCT<id:STRING,
                order_id:STRING,
                buyer_id:STRING,
                seller_id:STRING,
                goods_id:STRING,
                amount:STRING,
                reason:STRING,
                status:STRING,
                created_at:STRING,
                finished_at:STRING> COMMENT '数据',
  `old`  MAP<STRING,STRING> COMMENT '旧值'
) COMMENT '退款表（增量）'
PARTITIONED BY (`dt` STRING COMMENT '分区日期')
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.JsonSerDe'
LOCATION '/campus/ods/db/t_shop_refund_inc'
TBLPROPERTIES ('compression.codec'='org.apache.hadoop.io.compress.GzipCodec');

-- ③ 留言
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_comment_info_inc
(
  `type` STRING COMMENT '变动类型',
  `ts`   BIGINT COMMENT '变动时间戳',
  `data` STRUCT<id:STRING,
                goods_id:STRING,
                user_id:STRING,
                parent_id:STRING,
                content:STRING,
                mentions:STRING,
                created_at:STRING,
                edited_at:STRING> COMMENT '数据',
  `old`  MAP<STRING,STRING> COMMENT '旧值'
) COMMENT '留言表（增量）'
PARTITIONED BY (`dt` STRING COMMENT '分区日期')
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.JsonSerDe'
LOCATION '/campus/ods/db/t_shop_comment_inc'
TBLPROPERTIES ('compression.codec'='org.apache.hadoop.io.compress.GzipCodec');

-- ④ 收藏
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_favor_info_inc
(
  `type` STRING COMMENT '变动类型',
  `ts`   BIGINT COMMENT '变动时间戳',
  `data` STRUCT<id:STRING,
                user_id:STRING,
                goods_id:STRING,
                created_at:STRING> COMMENT '数据',
  `old`  MAP<STRING,STRING> COMMENT '旧值'
) COMMENT '收藏表（增量）'
PARTITIONED BY (`dt` STRING COMMENT '分区日期')
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.JsonSerDe'
LOCATION '/campus/ods/db/t_shop_favorite_inc'
TBLPROPERTIES ('compression.codec'='org.apache.hadoop.io.compress.GzipCodec');

-- ⑤ 用户
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_user_inc
(
  `type` STRING COMMENT '变动类型',
  `ts`   BIGINT COMMENT '变动时间戳',
  `data` STRUCT<id:STRING,
                phone:STRING,
                password:STRING,
                nickname:STRING,
                qq:STRING,
                college:STRING,
                campus:STRING,
                power:STRING,
                status:STRING,
                color:STRING,
                created_at:STRING,
                last_login:STRING> COMMENT '数据',
  `old`  MAP<STRING,STRING> COMMENT '旧值'
) COMMENT '用户表（增量）'
PARTITIONED BY (`dt` STRING COMMENT '分区日期')
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.JsonSerDe'
LOCATION '/campus/ods/db/t_shop_user_inc'
TBLPROPERTIES ('compression.codec'='org.apache.hadoop.io.compress.GzipCodec');

-- 挂当天分区（Flume 目录是 %Y-%m-%d，不带 dt= 前缀）
ALTER TABLE campus_ods.ods_order_info_inc        ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}') LOCATION '/campus/ods/db/t_shop_order_inc/${hivevar:dt}';
ALTER TABLE campus_ods.ods_order_refund_info_inc ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}') LOCATION '/campus/ods/db/t_shop_refund_inc/${hivevar:dt}';
ALTER TABLE campus_ods.ods_comment_info_inc      ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}') LOCATION '/campus/ods/db/t_shop_comment_inc/${hivevar:dt}';
ALTER TABLE campus_ods.ods_favor_info_inc        ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}') LOCATION '/campus/ods/db/t_shop_favorite_inc/${hivevar:dt}';
ALTER TABLE campus_ods.ods_user_inc              ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}') LOCATION '/campus/ods/db/t_shop_user_inc/${hivevar:dt}';
