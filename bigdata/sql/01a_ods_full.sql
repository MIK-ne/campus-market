-- 01a_ods_full.sql  ODS 层（低频维度表每日全量：DataX → HDFS TSV → Hive 外部表）
-- 用法: hive --hivevar dt=2026-12-16 -f 01a_ods_full.sql
--
-- 为什么这两张走全量而不是 binlog 增量：
--   商品和类目是「行数少、变更相对少」的维度侧数据（商品 1.3 万行、类目 7 行），
--   每天整表抽一次的成本低于维护一条 CDC 链路，因此商品与类目统一归到 *_full。
--   订单、退款、留言、收藏、用户则走 01e 的增量表。
--
-- 落盘：DataX 由 1_mysql_to_hdfs_full.sh 写 /campus/ods/<表>/dt=<日期>/<表>.tsv，
--       字段顺序与 datax/job_<表>.json 的 column 完全一致，这里不改顺序。
-- 分区：每天 ALTER ADD PARTITION 挂一次，路径用表 LOCATION + dt= 子目录（Hive 默认分区布局）。

-- ============================================================
-- 商品全量表：15 列，与 datax/job_goods.json 的 column 一一对应
-- （audit_note / frozen_shelf / description / updated_at / visible 未采集）
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_goods_full (
  id             BIGINT        COMMENT '商品ID',
  title          STRING        COMMENT '商品标题',
  price          STRING        COMMENT '售价',
  origin_price   STRING        COMMENT '原价',
  category       STRING        COMMENT '类目编码',
  condition_name STRING        COMMENT '成色',
  campus         STRING        COMMENT '所在校区',
  seller_id      BIGINT        COMMENT '卖家用户ID',
  audit_status   STRING        COMMENT '审核状态',
  shelf          STRING        COMMENT '上下架',
  trade_status   STRING        COMMENT '交易状态',
  views          BIGINT        COMMENT '浏览量',
  favorites      BIGINT        COMMENT '收藏数',
  created_at     STRING        COMMENT '发布时间',
  sold_at        STRING        COMMENT '成交时间'
) COMMENT '商品表（每日全量快照）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
STORED AS TEXTFILE
LOCATION '/campus/ods/goods';

-- ============================================================
-- 类目全量表：5 列，与 datax/job_catalog.json 的 column 一一对应
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_catelog_full (
  id       STRING COMMENT '源库类目ID',
  cat_key  STRING COMMENT '类目编码',
  name     STRING COMMENT '类目名称',
  emoji    STRING COMMENT '类目图标',
  status   STRING COMMENT '类目状态：0 启用，1 停用'
) COMMENT '类目表（每日全量快照）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\t'
STORED AS TEXTFILE
LOCATION '/campus/ods/catalog';

-- 挂当天分区（DataX 写的目录就是 dt=<日期>）
ALTER TABLE campus_ods.ods_goods_full   ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}');
ALTER TABLE campus_ods.ods_catelog_full ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}');

-- 自检：当日两张全量表的行数（商品应为业务库当前行数，类目应为 7）
SELECT 'ods_goods_full' AS t, COUNT(*) AS n FROM campus_ods.ods_goods_full WHERE dt='${hivevar:dt}'
UNION ALL
SELECT 'ods_catelog_full', COUNT(*) FROM campus_ods.ods_catelog_full WHERE dt='${hivevar:dt}';
