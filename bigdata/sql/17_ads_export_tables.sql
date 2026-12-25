-- ADS 层补充：30 天日趋势 + 启动统计，和大屏其它 ADS 层统一 tsv + gzip（行式），
-- 回流口径统一走 DataX（hdfsreader -> mysqlwriter），不再由 Python 直写 MySQL。
-- 参数：${dt}（快照日期，输出分区）；日趋势窗口固定包含 dt 在内的 30 天。

set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_daily_30d (
  stat_date STRING COMMENT '统计日期',
  pv BIGINT COMMENT '页面浏览量',
  uv BIGINT COMMENT '独立访客数',
  session_cnt BIGINT COMMENT '会话数',
  jump_rate DECIMAL(10,2) COMMENT '跳出率',
  pages_per_session DECIMAL(10,2) COMMENT 'pages_per_session',
  avg_page_sec DECIMAL(10,2) COMMENT 'avg_page_sec',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_daily_30d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_daily_30d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT
  s.dt,
  p.pv,
  s.uv,
  s.session_cnt,
  round(s.jump_rate, 2),
  round(s.pages_per_session, 2),
  round(s.avg_page_sec, 2)
FROM (
  SELECT dt,
         count(*) AS session_cnt,
         -- uv 与大屏 KPI / 数仓页同一口径：按 uid 去重（人）。
         -- mid 是设备标识（一人换端算两台），用它算 uv 会让趋势线和大屏 KPI 对不上；
         -- 机型维度另有 ads_traffic_device_top_1d，这里只算人。
         count(DISTINCT uid) AS uv,
         sum(is_jump) * 100.0 / count(*) AS jump_rate,
         avg(page_cnt) AS pages_per_session,
         avg(session_sec) AS avg_page_sec
  FROM campus_dws.dws_traffic_session_1d
  WHERE dt BETWEEN date_sub('${dt}', 29) AND '${dt}'
  GROUP BY dt
) s
JOIN (
  SELECT dt, count(*) AS pv
  FROM campus_dwd.dwd_traffic_page_log_inc
  WHERE dt BETWEEN date_sub('${dt}', 29) AND '${dt}'
  GROUP BY dt
) p ON s.dt = p.dt
) u;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_start_1d (
  channel STRING COMMENT '渠道：App / 网页',
  entry STRING COMMENT '入口',
  starts BIGINT COMMENT '启动次数',
  users BIGINT COMMENT '用户数',
  devices BIGINT COMMENT '设备数',
  avg_loading_ms INT COMMENT '平均加载耗时（毫秒）',
  ad_starts BIGINT COMMENT '开屏广告启动次数',
  err_starts BIGINT COMMENT '异常启动次数',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_start_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_start_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT channel, entry, starts, users, devices,
       cast(avg_loading_ms AS INT), ad_starts, err_starts
FROM campus_dws.dws_traffic_start_1d
WHERE dt = '${dt}'
) u;
