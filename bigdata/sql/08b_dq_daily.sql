-- 日粒度数据质量校验：按埋点日期逐天算，供数仓页「数据质量 · 近 30 天」趋势图
--
-- 质检分两层，本文件只负责**日粒度**那一层：
--   表级（08_dq_check.sql → campus_ads.ads_dq_rule_result）：R07~R18 共 12 条，
--     只读 DWD / DWS / ADS，不碰 ODS；run_all.sh 第 7 步跑，FAIL 阻断导出。
--   日级（本文件 → campus_ads.ads_dq_rule_daily）：4 条规则 × 30 天数据，
--     只读 DWD 流量明细，出「近 30 天」趋势，不阻断导出。
-- 规则编号表级从 R07 起，R01~R06 不使用（编号不复用，便于对照历史日志）。
--
-- 规则全部真实可算，不是造点：
--   D01 当天有数据          PV > 0
--   D02 当日 mid 非空率      mid 是 UV 口径的根，空一个就少算一个人
--   D03 当日页面 ID 合法     前端新增页面没登记会在这里暴露
--   D04 当日埋点时间合法     毫秒时间戳必须为正

-- 表是 EXTERNAL 且不分区，脚本只做 IF NOT EXISTS 建表 + 单条 OVERWRITE，每次整表重写。
-- 库里同名对象若还是 managed 表，先手工执行一次
--   DROP TABLE IF EXISTS campus_ads.ads_dq_rule_daily;
-- 再跑本脚本。
set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_dq_rule_daily (
  rule_id    STRING,
  rule_name  STRING,
  layer      STRING,
  table_name STRING,
  total_cnt  BIGINT,
  fail_cnt   BIGINT,
  status     STRING,
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY ','
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_dq_rule_daily'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;

-- 四条规则必须写在同一条 INSERT OVERWRITE 里（UNION ALL 拼完）：
-- 每条规则各自 INSERT 会把同一批天数的结果多写一遍，重跑一次多 4 行、
-- 跑两次 8 行，「近 30 天」柱图就凭空长出重复数据。
INSERT OVERWRITE TABLE campus_ads.ads_dq_rule_daily
-- D01 当日有数据
SELECT 'D01','当日流量有数据','DWD','campus_dwd.dwd_traffic_page_log_inc',
       cnt, CAST(0 AS BIGINT), IF(cnt>0,'PASS','FAIL'), dt
FROM (SELECT dt, COUNT(*) cnt
      FROM campus_dwd.dwd_traffic_page_log_inc GROUP BY dt) t
UNION ALL
-- D02 mid 非空
SELECT 'D02','当日mid非空','DWD','campus_dwd.dwd_traffic_page_log_inc',
       cnt, bad, IF(bad=0,'PASS','FAIL'), dt
FROM (SELECT dt, COUNT(*) cnt, SUM(IF(mid IS NULL OR mid='',1,0)) bad
      FROM campus_dwd.dwd_traffic_page_log_inc GROUP BY dt) t
UNION ALL
-- D03 页面 ID 枚举合法
SELECT 'D03','当日页面ID枚举合法','DWD','campus_dwd.dwd_traffic_page_log_inc',
       cnt, bad, IF(bad=0,'PASS','FAIL'), dt
FROM (SELECT dt, COUNT(*) cnt,
             SUM(IF(page_id IN ('home','list','detail','me','order','search'),0,1)) bad
      FROM campus_dwd.dwd_traffic_page_log_inc GROUP BY dt) t
UNION ALL
-- D04 埋点时间合法
SELECT 'D04','当日埋点时间合法','DWD','campus_dwd.dwd_traffic_page_log_inc',
       cnt, bad, IF(bad=0,'PASS','FAIL'), dt
FROM (SELECT dt, COUNT(*) cnt, SUM(IF(ts IS NULL OR ts<=0,1,0)) bad
      FROM campus_dwd.dwd_traffic_page_log_inc GROUP BY dt) t;

-- 自检：按天汇总
SELECT dt, COUNT(*) rules, SUM(IF(status='PASS',1,0)) pass_rules,
       SUM(fail_cnt) bad_rows
FROM campus_ads.ads_dq_rule_daily GROUP BY dt ORDER BY dt;

-- ------------------------------------------------------------
-- 导出副本（非分区，9 列）：给 DataX 读
-- 主表是 dt 在末列的 8 列结构；这份副本把 dt 挪到第一列、再补一列 synced_at，
-- 列序与 MySQL 侧 ads_dq_rule_daily_export 完全对齐，hdfsreader 按列 index 直读，
-- 作业里不用再写列映射。每次全量覆盖写入，非分区就够。
-- ------------------------------------------------------------
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_dq_rule_daily_export (
  dt STRING COMMENT '统计日期',
  rule_id STRING COMMENT '规则编号',
  rule_name STRING COMMENT '规则名',
  layer STRING COMMENT '所在层',
  table_name STRING COMMENT '被校验表',
  total_cnt BIGINT COMMENT '检查行数',
  fail_cnt BIGINT COMMENT '异常行数',
  status STRING COMMENT 'PASS/FAIL',
  synced_at TIMESTAMP COMMENT '本行生成时间'
) COMMENT '日粒度质检·导出副本（非分区，9 列含 dt，供 DataX 回流）'
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_dq_rule_daily_export'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_dq_rule_daily_export
SELECT dt, rule_id, rule_name, layer, table_name, total_cnt, fail_cnt, status, current_timestamp()
FROM campus_ads.ads_dq_rule_daily;
