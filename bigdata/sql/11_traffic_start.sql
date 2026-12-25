-- 11_traffic_start.sql  启动日志：ODS -> DWD -> DWS
-- 启动日志，字段如下：
--   common: ar ba ch is_new md mid os sid uid vc
--   start : entry loading_time open_ad_id open_ad_ms open_ad_skip_ms
--   err   : error_code msg
-- 用法: hive --hivevar dt=2026-12-12 -f 11_traffic_start.sql
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- ① ODS：Flume 按 logType 分流后的 start 目录

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_event_start_log (
  line STRING COMMENT '原始日志行（一行一条 JSON）'
) COMMENT '启动日志原始表：Flume 落盘的 start.log 逐行映射'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS TEXTFILE
LOCATION '/campus/ods/event/start'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

ALTER TABLE campus_ods.ods_event_start_log ADD IF NOT EXISTS PARTITION (dt='${hivevar:dt}')
  LOCATION '/campus/ods/event/start/dt=${hivevar:dt}';

-- ② DWD：一次启动一行
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_traffic_start_log_inc (
  mid STRING COMMENT '设备唯一标识',
  uid STRING COMMENT '用户ID',
  sid STRING COMMENT '会话ID（埋点原始字段）',
  brand STRING COMMENT '手机品牌',
  model STRING COMMENT '机型',
  os STRING COMMENT '操作系统',
  app_version STRING COMMENT 'App 版本号',
  is_new STRING COMMENT '是否新用户：1 是',
  channel STRING COMMENT '渠道：App / 网页',
  area STRING COMMENT '区域编码',
  entry STRING COMMENT '入口',
  loading_time BIGINT COMMENT 'loading_time',
  open_ad_id INT COMMENT 'open_ad_id',
  open_ad_ms BIGINT COMMENT 'open_ad_ms',
  open_ad_skip_ms BIGINT COMMENT '开屏广告跳过耗时（毫秒）',
  err_code STRING COMMENT 'err_code',
  err_msg STRING COMMENT 'err_msg',
  ts BIGINT COMMENT '事件时间戳（毫秒）'
) COMMENT '启动日志明细：渠道 / 入口 / 加载耗时'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_traffic_start_log_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_start_log_inc PARTITION (dt='${hivevar:dt}')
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
       CAST(get_json_object(line,'$.ts') AS BIGINT)
FROM campus_ods.ods_event_start_log
WHERE dt = '${hivevar:dt}'
  AND get_json_object(line,'$.common') IS NOT NULL
  AND get_json_object(line,'$.start') IS NOT NULL;

-- ③ DWS：渠道 × 入口 的日启动汇总
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_traffic_start_1d (
  channel STRING COMMENT '渠道：App / 网页',
  entry STRING COMMENT '入口',
  starts BIGINT COMMENT '启动次数',
  users BIGINT COMMENT '用户数',
  devices BIGINT COMMENT '设备数',
  new_users BIGINT COMMENT '新增用户数',
  avg_loading_ms DOUBLE COMMENT '平均加载耗时（毫秒）',
  ad_starts BIGINT COMMENT '开屏广告启动次数',
  avg_ad_ms DOUBLE COMMENT 'avg_ad_ms',
  err_starts BIGINT COMMENT '异常启动次数'
) COMMENT '启动粒度汇总：渠道 / 入口启动次数'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_traffic_start_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_traffic_start_1d PARTITION (dt='${hivevar:dt}')
SELECT channel,
       entry,
       COUNT(*)                                          AS starts,
       COUNT(DISTINCT uid)                               AS users,
       COUNT(DISTINCT mid)                               AS devices,
       COUNT(DISTINCT IF(is_new='1', uid, NULL))         AS new_users,
       ROUND(AVG(loading_time), 1)                       AS avg_loading_ms,
       SUM(IF(open_ad_id > 0, 1, 0))                     AS ad_starts,
       ROUND(AVG(IF(open_ad_id > 0, open_ad_ms, NULL)), 1) AS avg_ad_ms,
       SUM(IF(err_code IS NOT NULL AND err_code <> '0', 1, 0)) AS err_starts
FROM campus_dwd.dwd_traffic_start_log_inc
WHERE dt = '${hivevar:dt}'
GROUP BY channel, entry;

-- ④ 自检：启动数、启动用户、会话数、人均启动次数
SELECT COUNT(*)                          AS starts,
       COUNT(DISTINCT uid)               AS users,
       COUNT(DISTINCT sid)               AS sessions,
       ROUND(COUNT(*) / COUNT(DISTINCT sid), 2) AS starts_per_session,
       ROUND(AVG(loading_time), 1)       AS avg_loading_ms
FROM campus_dwd.dwd_traffic_start_log_inc
WHERE dt = '${hivevar:dt}';
