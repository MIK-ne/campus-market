-- 14_backfill_device_start.sql  设备/启动维度回填：DWD 多天分区 + DWS/ADS 30 日窗口
-- 建表统一由主链 SQL（00_traffic_ddl / 06/07/10/11/12）负责，本文件只补数据，
-- 不在文件内重复 CREATE TABLE（两份列定义会互相冲突）。
-- 用法: hive --hivevar from_dt=2026-11-14 --hivevar to_dt=2026-12-13 -f 14_backfill_device_start.sql
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）
set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=200;
SET hive.exec.max.dynamic.partitions.pernode=200;

-- ================= 设备维度 =================



INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_device_log_inc PARTITION (dt)
SELECT get_json_object(line,'$.common.mid'),
       get_json_object(line,'$.common.uid'),
       get_json_object(line,'$.common.ba'),
       get_json_object(line,'$.common.md'),
       get_json_object(line,'$.common.os'),
       get_json_object(line,'$.common.vc'),
       get_json_object(line,'$.common.is_new'),
       get_json_object(line,'$.common.ch'),
       get_json_object(line,'$.page.page_id'),
       CAST(get_json_object(line,'$.page.during_time') AS BIGINT),
       CAST(get_json_object(line,'$.ts') AS BIGINT),
       dt
FROM campus_ods.ods_event_log
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  AND get_json_object(line,'$.common') IS NOT NULL
  AND get_json_object(line,'$.page.page_id') IS NOT NULL;

-- ADS：机型 Top10（窗口内）
-- 这张表的建表语句放在本文件里（10_device_dws_ads.sql 不在日常调度中），
-- 保证日常回填时表一定存在。
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_device_top_1d (
  rank_no  INT     COMMENT '排名',
  model    STRING  COMMENT '机型',
  brand    STRING  COMMENT '手机品牌',
  os       STRING  COMMENT '操作系统',
  pv       BIGINT  COMMENT '页面浏览量',
  uv       BIGINT  COMMENT '独立访客数',
  pv_ratio DOUBLE  COMMENT '该机型 PV 占比（%）',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_device_top_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_device_top_1d
SELECT u.*, '${hivevar:to_dt}' AS dt
FROM (
SELECT rn, model, brand, os, pv, uv,
       ROUND(pv * 100.0 / SUM(pv) OVER (), 2) pv_ratio
FROM (
  SELECT model, brand, os, COUNT(*) pv, COUNT(DISTINCT uid) uv,
         ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC) rn
  FROM campus_dwd.dwd_traffic_device_log_inc
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  GROUP BY model, brand, os
) t WHERE rn <= 10
) u;

-- ================= 启动维度 =================


MSCK REPAIR TABLE campus_ods.ods_event_start_log;



INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_start_log_inc PARTITION (dt)
SELECT get_json_object(line,'$.common.mid'),
       get_json_object(line,'$.common.uid'),
       get_json_object(line,'$.common.sid'),
       get_json_object(line,'$.common.ba'),
       get_json_object(line,'$.common.md'),
       get_json_object(line,'$.common.os'),
       get_json_object(line,'$.common.vc'),
       get_json_object(line,'$.common.is_new'),
       get_json_object(line,'$.common.ch'),
       get_json_object(line,'$.common.ar'),
       get_json_object(line,'$.start.entry'),
       CAST(get_json_object(line,'$.start.loading_time')    AS BIGINT),
       CAST(get_json_object(line,'$.start.open_ad_id')      AS INT),
       CAST(get_json_object(line,'$.start.open_ad_ms')      AS BIGINT),
       CAST(get_json_object(line,'$.start.open_ad_skip_ms') AS BIGINT),
       get_json_object(line,'$.err.error_code'),
       get_json_object(line,'$.err.msg'),
       CAST(get_json_object(line,'$.ts') AS BIGINT),
       dt
FROM campus_ods.ods_event_start_log
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  AND get_json_object(line,'$.common') IS NOT NULL
  AND get_json_object(line,'$.start') IS NOT NULL;



INSERT OVERWRITE TABLE campus_dws.dws_traffic_start_1d PARTITION (dt='${hivevar:to_dt}')
SELECT channel, entry, COUNT(*) starts, COUNT(DISTINCT uid) users, COUNT(DISTINCT mid) devices,
       COUNT(DISTINCT IF(is_new='1', uid, NULL)) new_users,
       ROUND(AVG(loading_time), 1) avg_loading_ms,
       SUM(IF(open_ad_id > 0, 1, 0)) ad_starts,
       ROUND(AVG(IF(open_ad_id > 0, open_ad_ms, NULL)), 1) avg_ad_ms,
       SUM(IF(err_code IS NOT NULL AND err_code <> '0', 1, 0)) err_starts
FROM campus_dwd.dwd_traffic_start_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
GROUP BY channel, entry;

-- 自检
SELECT 'page_pv' k, CAST(COUNT(*) AS STRING) v FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'start_cnt', CAST(COUNT(*) AS STRING) FROM campus_dwd.dwd_traffic_start_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'models', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_traffic_device_top_1d
WHERE dt='${hivevar:to_dt}';
