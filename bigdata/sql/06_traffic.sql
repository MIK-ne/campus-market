-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_event_log (
  line STRING COMMENT '原始日志行（一行一条 JSON）'
) COMMENT '埋点原始日志表：Flume 落盘的 page.log 逐行映射'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS TEXTFILE
LOCATION '/campus/ods/event/page'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

ALTER TABLE campus_ods.ods_event_log ADD IF NOT EXISTS PARTITION (dt='${dt}')
  LOCATION '/campus/ods/event/page/dt=${dt}';

-- 解析 JSON：脏行（非 JSON）在这里被过滤掉，等价于 Flume ETL 拦截器

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_traffic_page_log_inc (
  mid STRING COMMENT '设备唯一标识',
  sid STRING COMMENT '会话ID（SDK common.sid，与业务库 t_shop_event.session_id 同源同值）',
  uid STRING COMMENT '用户ID',
  channel STRING COMMENT '渠道：App / 网页',
  area STRING COMMENT '区域编码',
  page_id STRING COMMENT '页面标识',
  during_time BIGINT COMMENT '停留时长（毫秒）',
  item STRING COMMENT '行为类型',
  action_id STRING COMMENT '动作ID',
  ts BIGINT COMMENT '事件时间戳（毫秒）',
  log_time STRING COMMENT '日志时间'
) COMMENT '流量明细：页面日志原始事件（mid / page_id / ts）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_traffic_page_log_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_page_log_inc PARTITION (dt='${dt}')
SELECT get_json_object(line,'$.common.mid'),
       get_json_object(line,'$.common.sid'),
       get_json_object(line,'$.common.uid'),
       get_json_object(line,'$.common.ch'),
       get_json_object(line,'$.common.ar'),
       get_json_object(line,'$.page.page_id'),
       CAST(get_json_object(line,'$.page.during_time') AS BIGINT),
       get_json_object(line,'$.page.item'),
       get_json_object(line,'$.actions[0].action_id'),
       CAST(get_json_object(line,'$.ts') AS BIGINT),
       from_unixtime(CAST(CAST(get_json_object(line,'$.ts') AS BIGINT)/1000 AS BIGINT),'yyyy-MM-dd HH:mm:ss')
FROM campus_ods.ods_event_log
WHERE dt='${dt}'
  AND get_json_object(line,'$.common') IS NOT NULL;

SELECT COUNT(*) AS total_rows,
       SUM(IF(mid IS NULL,1,0)) AS dirty_rows,
       COUNT(DISTINCT uid) AS UV,
       COUNT(DISTINCT mid) AS devices
FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}';

SELECT channel, COUNT(*) AS pv, COUNT(DISTINCT uid) AS uv
FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}' GROUP BY channel ORDER BY pv DESC;

SELECT page_id, COUNT(*) AS pv FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}' GROUP BY page_id ORDER BY pv DESC;
