-- 10_device_dws_ads.sql  移动端设备维度：DWD(带 ba/md/os) -> DWS(系统×品牌) -> ADS(机型 Top)
-- 用法: hive --hivevar dt=2026-12-12 -f 10_device_dws_ads.sql
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- ① DWD：页面日志 + 设备维度（common 里的 ba 品牌 / md 机型 / os 系统 / vc 版本）

set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_traffic_device_log_inc (
  mid STRING COMMENT '设备唯一标识',
  uid STRING COMMENT '用户ID',
  brand STRING COMMENT '手机品牌',
  model STRING COMMENT '机型',
  os STRING COMMENT '操作系统',
  app_version STRING COMMENT 'App 版本号',
  is_new STRING COMMENT '是否新用户：1 是',
  channel STRING COMMENT '渠道：App / 网页',
  page_id STRING COMMENT '页面标识',
  during_time BIGINT COMMENT '停留时长（毫秒）',
  ts BIGINT COMMENT '事件时间戳（毫秒）'
) COMMENT '设备日志明细：品牌 / 机型 / 系统'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_traffic_device_log_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_device_log_inc PARTITION (dt='${hivevar:dt}')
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
       CAST(get_json_object(line,'$.ts') AS BIGINT)
FROM campus_ods.ods_event_log
WHERE dt = '${hivevar:dt}'
  AND get_json_object(line,'$.common') IS NOT NULL
  AND get_json_object(line,'$.page.page_id') IS NOT NULL;

-- ② ADS：机型 Top10（带 PV 占比）
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_device_top_1d (
  rank_no INT COMMENT '排名',
  model STRING COMMENT '机型',
  brand STRING COMMENT '手机品牌',
  os STRING COMMENT '操作系统',
  pv BIGINT COMMENT '页面浏览量',
  uv BIGINT COMMENT '独立访客数',
  pv_ratio DOUBLE COMMENT 'pv_ratio',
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
SELECT u.*, '${hivevar:dt}' AS dt
FROM (
SELECT rn,
       model,
       brand,
       os,
       pv,
       uv,
       ROUND(pv * 100.0 / SUM(pv) OVER (), 2) AS pv_ratio
FROM (
  SELECT model, brand, os,
         COUNT(*)            AS pv,
         COUNT(DISTINCT uid) AS uv,
         ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC) AS rn
  FROM campus_dwd.dwd_traffic_device_log_inc
  WHERE dt = '${hivevar:dt}'
  GROUP BY model, brand, os
) t
WHERE rn <= 10
) u;
