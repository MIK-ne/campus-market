-- 13_backfill_traffic.sql  流量域历史回填（一次写多天分区）
-- 用法: hive --hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local \
--            --hivevar from_dt=2026-11-14 --hivevar to_dt=2026-12-13 -f 13_backfill_traffic.sql
-- 说明: 用于补历史分区。DWD/DWS 走动态分区，一次 MR 把 from_dt~to_dt 的所有天写进去
--       （30 天只要 1 次作业；06+07 是「跑一天写一个分区」的写法）。
-- 分层库：ODS→campus_ods，DIM→campus_dim，DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）
--
-- 列口径：本文件与 00_traffic_ddl.sql / 06_traffic.sql / 07_traffic_dws_ads.sql 逐字段对齐，
-- 均为「带 sid」的 11 列（sid = SDK common.sid = 业务库 t_shop_event.session_id）。
-- 某日 CONCAT(mid,sid) 去重与业务库 distinct session_id 可逐会话对账；
-- sid 为空时退回 30 分钟桶号，保证不丢行。
--
-- 前置：ods_event_log / dwd_traffic_page_log_inc / dws_* 由 00_traffic_ddl.sql 与 06/07 建好。
-- 本文件只写数据、不建表：所有流量表的 DDL 只在 00_traffic_ddl.sql 与 06/07/10/11/12 里维护一份，
-- 避免同一张表出现两份列定义。

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=200;
SET hive.exec.max.dynamic.partitions.pernode=200;

-- ① ODS：按目录自动发现分区（HDFS 上已经有 dt=... 的 30 个目录）
MSCK REPAIR TABLE campus_ods.ods_event_log;

-- ② DWD：一行一次页面浏览，dt 取数据自身的日期（11 列，与 00_traffic_ddl / 06 逐字一致）
INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_page_log_inc PARTITION (dt)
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
       from_unixtime(CAST(CAST(get_json_object(line,'$.ts') AS BIGINT)/1000 AS BIGINT),'yyyy-MM-dd HH:mm:ss'),
       dt
FROM campus_ods.ods_event_log
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  AND get_json_object(line,'$.common') IS NOT NULL
  AND get_json_object(line,'$.page.page_id') IS NOT NULL;

-- ③ DWD：明细打会话号（口径与 07_traffic_dws_ads.sql 完全一致）
--    session_id = CONCAT(mid, '_', sid)，sid 取 SDK 的 common.sid；
--    sid 为空时退回「同一 mid 30 分钟桶号」，不丢行。
INSERT OVERWRITE TABLE campus_dwd.dwd_traffic_page_detail_inc PARTITION (dt)
SELECT CONCAT(mid, '_', COALESCE(NULLIF(sid, ''), CONCAT('b', CAST(ts / 1800000 AS STRING)))) AS session_id,
       mid, uid, channel, page_id, during_time, ts, dt
FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}' AND mid IS NOT NULL;

-- ④ DWS：会话粒度（字段顺序与 00_traffic_ddl 的 dws_traffic_session_1d 一致）
INSERT OVERWRITE TABLE campus_dws.dws_traffic_session_1d PARTITION (dt)
SELECT session_id, MAX(mid), MAX(uid), MAX(channel),
       MIN(ts), MAX(ts), COUNT(*),
       CAST((MAX(ts) - MIN(ts)) / 1000 AS BIGINT),
       IF(COUNT(*) = 1, 1, 0),
       dt
FROM campus_dwd.dwd_traffic_page_detail_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
GROUP BY session_id, dt;

-- ⑤ DWS：页面粒度
--    uv 与 ADS / 大屏同一口径：按 uid 去重（人）。mid 是设备标识，一人换端算两台，
--    用它算 uv 会让「当日 UV」在 ADS 与 DWS 之间差一截。
INSERT OVERWRITE TABLE campus_dws.dws_traffic_page_1d PARTITION (dt)
SELECT page_id, COUNT(*), COUNT(DISTINCT uid),
       CAST(ROUND(AVG(during_time) / 1000, 2) AS DECIMAL(10,2)),
       dt
FROM campus_dwd.dwd_traffic_page_detail_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
GROUP BY page_id, dt;

-- ⑥ 自检：天数 / PV / UV / 会话数 / 明细行数 / 会话页数之和（后两者必须相等，
--    不等就说明 ③ 的会话切分把行弄丢或弄重了）
SELECT 'days' k, CAST(COUNT(DISTINCT dt) AS STRING) v FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'pv', CAST(COUNT(*) AS STRING) FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'uv', CAST(COUNT(DISTINCT uid) AS STRING) FROM campus_dwd.dwd_traffic_page_log_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'sessions', CAST(COUNT(*) AS STRING) FROM campus_dws.dws_traffic_session_1d
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'detail_rows', CAST(COUNT(*) AS STRING) FROM campus_dwd.dwd_traffic_page_detail_inc
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'session_page_sum', CAST(SUM(page_cnt) AS STRING) FROM campus_dws.dws_traffic_session_1d
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}';
