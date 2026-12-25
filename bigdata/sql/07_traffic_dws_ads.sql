-- 流量域 DWD / DWS / ADS：把埋点明细变成能看的指标
-- 流量主题 + ADS 报表
--
-- 分层：
--   DWD campus_dwd.dwd_traffic_page_log_inc   一行一次页面浏览
--   DWD campus_dwd.dwd_traffic_page_detail_inc 打上 session_id 的明细宽表
--   DWS campus_dws.dws_traffic_session_1d     会话粒度
--       campus_dws.dws_traffic_page_1d        页面粒度
--   ADS campus_ads.ads_traffic_overview_1d / campus_ads.ads_traffic_channel_1d / campus_ads.ads_traffic_page_top_1d
--
-- 会话口径：优先用前端 SDK 带来的 common.sid（= 业务库 t_shop_event.session_id，
-- 实测某日 CONCAT(mid,sid) 去重 733 = 业务库 distinct session_id 733，可逐会话对账）；
-- sid 为空（老日志/脏数据）时退回「同一 mid 30 分钟切会话」的桶号，保证不丢行。
-- 注意 dwd 里 ts 是毫秒。
-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- ============ DWD：明细打会话号（事件明细宽表） ============

-- 表结构见 00_traffic_ddl.sql（ORC + snappy + 分区 dt）。
-- 这里只写数据，不再重复建表：两处 DDL 都是 IF NOT EXISTS，先跑哪份就按哪份的存储格式落表，
-- 本文件若先执行会把 DWD 表建成 TEXTFILE，与同层 ORC 口径不一致。

INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_page_detail_inc PARTITION (dt='${dt}')
SELECT CONCAT(mid, '_', COALESCE(NULLIF(sid, ''), CONCAT('b', CAST(ts / 1800000 AS STRING)))) AS session_id,
       mid, uid, channel, page_id, during_time, ts
FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt='${dt}' AND mid IS NOT NULL;

-- ============ DWS：会话粒度 ============

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_traffic_session_1d (
  session_id STRING COMMENT '会话ID',
  mid STRING COMMENT '设备唯一标识',
  uid STRING COMMENT '用户ID',
  channel STRING COMMENT '渠道：App / 网页',
  first_ts BIGINT COMMENT '会话首个事件时间戳',
  last_ts BIGINT COMMENT '会话最后事件时间戳',
  page_cnt INT COMMENT '页面数',
  session_sec BIGINT COMMENT '会话时长（秒）',
  is_jump INT COMMENT '是否跳出：1 是，0 否'
) COMMENT '会话粒度汇总：会话数 / 时长 / 页面数 / 跳出'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_traffic_session_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_traffic_session_1d PARTITION (dt='${dt}')
SELECT session_id,
       MAX(mid)                                    AS mid,
       MAX(uid)                                    AS uid,
       MAX(channel)                                AS channel,
       MIN(ts)                                     AS first_ts,
       MAX(ts)                                     AS last_ts,
       COUNT(*)                                    AS page_cnt,
       CAST((MAX(ts) - MIN(ts)) / 1000 AS BIGINT)   AS session_sec,
       IF(COUNT(*) = 1, 1, 0)                      AS is_jump
FROM campus_dwd.dwd_traffic_page_detail_inc
WHERE dt='${dt}'
GROUP BY session_id;

-- ============ DWS：页面粒度 ============

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dws.dws_traffic_page_1d (
  page_id STRING COMMENT '页面标识',
  pv INT COMMENT '页面浏览量',
  uv INT COMMENT '独立访客数',
  avg_duration DECIMAL(10,2) COMMENT '平均停留时长（秒）'
) COMMENT '页面粒度汇总：PV / UV / 停留'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dws/dws_traffic_page_1d'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dws.dws_traffic_page_1d PARTITION (dt='${dt}')
SELECT page_id,
       COUNT(*)                                  AS pv,
       COUNT(DISTINCT uid)                       AS uv,
       CAST(ROUND(AVG(during_time) / 1000, 2) AS DECIMAL(10,2)) AS avg_duration
FROM campus_dwd.dwd_traffic_page_detail_inc
WHERE dt='${dt}'
GROUP BY page_id;

-- ============ ADS：见 15_traffic_ads_30d.sql ============
-- 三张 ADS 表（ads_traffic_overview_1d / ads_traffic_channel_1d / ads_traffic_page_top_1d）
-- 只在 15 号脚本建一次（ORC + 分区 + snappy）。本脚本不建，否则 CREATE IF NOT EXISTS
-- 谁先跑谁生效，会出现「表按 TEXTFILE 建、DataX 按 orc 读」的错位（读出来是乱码或 0 行）。
-- 07 作为单日版对照留在 sql/ 下，不参与调度。

-- ============ 自检（只查本脚本管的 DWD / DWS） ============
-- ADS 的校验放在 15_traffic_ads_30d.sql 末尾，本脚本不依赖它建的表，单独跑不会报表不存在。
SELECT 'DWD_detail_rows' k, COUNT(*) v FROM campus_dwd.dwd_traffic_page_detail_inc WHERE dt='${dt}'
UNION ALL SELECT 'DWS_session_cnt', COUNT(*) FROM campus_dws.dws_traffic_session_1d WHERE dt='${dt}'
UNION ALL SELECT 'DWS_jump_cnt', SUM(is_jump) FROM campus_dws.dws_traffic_session_1d WHERE dt='${dt}';
