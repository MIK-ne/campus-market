-- 15_traffic_ads_30d.sql  ADS：日粒度（30 天数据）+ 近 30 日滚动汇总 + 会话路径
-- ads_traffic_path_1d 的完整定义（列序与 12_traffic_path.sql 一致）写在本文件里，
-- 日常调度不跑 12 号时也能重建这张表；其余 5 张表只有本文件定义。
-- 用法: hive --hivevar from_dt=2026-11-14 --hivevar to_dt=2026-12-13 -f 15_traffic_ads_30d.sql
-- 分层库：ODS→campus_ods，DIM→campus_dim，DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）
set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

SET hive.exec.dynamic.partition=true;
SET hive.exec.dynamic.partition.mode=nonstrict;
SET hive.exec.max.dynamic.partitions=200;
SET hive.exec.max.dynamic.partitions.pernode=200;

-- ① 日粒度总览：每天一行（dt = 数据日期）

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_overview_1d (
  pv INT, uv INT, session_cnt INT,
  jump_rate DECIMAL(10,2), pages_per_session DECIMAL(10,2), avg_page_sec DECIMAL(10,2),
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_overview_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_overview_1d
SELECT CAST(p.pv AS INT), CAST(p.uv AS INT), CAST(s.session_cnt AS INT),
       CAST(ROUND(s.jump_cnt * 100.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       CAST(ROUND(p.pv * 1.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       CAST(ROUND(s.total_sec * 1.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       p.dt
FROM (
  SELECT dt, COUNT(*) pv, COUNT(DISTINCT uid) uv
  FROM campus_dwd.dwd_traffic_page_log_inc
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  GROUP BY dt
) p
LEFT JOIN (
  SELECT dt, COUNT(*) session_cnt, SUM(is_jump) jump_cnt, SUM(session_sec) total_sec
  FROM campus_dws.dws_traffic_session_1d
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  GROUP BY dt
) s ON p.dt = s.dt;

-- ② 渠道（窗口内汇总，写一行到 to_dt，和总览同口径）

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_channel_1d (
  channel STRING, pv INT, uv INT, session_cnt INT, jump_rate DECIMAL(10,2),
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_channel_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_channel_1d
SELECT u.*, '${hivevar:to_dt}' AS dt
FROM (
SELECT channel, CAST(pv AS INT), CAST(uv AS INT), CAST(session_cnt AS INT), jump_rate
FROM (
  SELECT c.channel, c.pv, c.uv, s.session_cnt,
         CAST(ROUND(s.jump_cnt * 100.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)) jump_rate
  FROM (
    SELECT channel, COUNT(*) pv, COUNT(DISTINCT uid) uv
    FROM campus_dwd.dwd_traffic_page_detail_inc
    WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
    GROUP BY channel
  ) c
  LEFT JOIN (
    SELECT channel, COUNT(*) session_cnt, SUM(is_jump) jump_cnt
    FROM campus_dws.dws_traffic_session_1d
    WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
    GROUP BY channel
  ) s ON c.channel = s.channel
) t
) u;

-- ③ 页面 Top10（窗口内汇总，写一行到 to_dt）

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_page_top_1d (
  page_id STRING, pv INT, uv INT, avg_duration DECIMAL(10,2),
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_page_top_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_page_top_1d
SELECT u.*, '${hivevar:to_dt}' AS dt
FROM (
-- 只保留 page_id / pv / uv / avg_duration 四列：MySQL 侧 ads_traffic_page_top_1d
-- 也只有这四列，DataX 是按下标顺序搬运的，多出 rank_no / pv_ratio 会让整表错位成脏数据
-- （排出序号当 page_id、丢掉真实 page_id），所以序号只用来挑 Top10，不落表。
SELECT page_id, pv, uv, avg_duration
FROM (
  SELECT page_id, COUNT(*) pv, COUNT(DISTINCT uid) uv,
         CAST(ROUND(AVG(during_time)/1000, 2) AS DECIMAL(10,2)) avg_duration,
         ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC) rn
  FROM campus_dwd.dwd_traffic_page_detail_inc
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
  GROUP BY page_id
) t WHERE rn <= 10
) u;

-- ④ 近 30 日滚动总览：一条记录，dt = 统计截止日，页面直接读这一行

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_overview_nd (
  pv INT, uv INT, session_cnt INT,
  jump_rate DECIMAL(10,2), pages_per_session DECIMAL(10,2), avg_page_sec DECIMAL(10,2),
  stat_days INT, from_dt STRING, to_dt STRING,
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_overview_nd'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_overview_nd
SELECT u.*, '${hivevar:to_dt}' AS dt
FROM (
SELECT CAST(p.pv AS INT), CAST(p.uv AS INT), CAST(s.session_cnt AS INT),
       CAST(ROUND(s.jump_cnt * 100.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       CAST(ROUND(p.pv * 1.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       CAST(ROUND(s.total_sec * 1.0 / NULLIF(s.session_cnt,0), 2) AS DECIMAL(10,2)),
       p.stat_days, p.from_dt, p.to_dt
FROM (
  SELECT COUNT(*) pv, COUNT(DISTINCT uid) uv, COUNT(DISTINCT dt) stat_days,
         MIN(dt) from_dt, MAX(dt) to_dt
  FROM campus_dwd.dwd_traffic_page_log_inc
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
) p
CROSS JOIN (
  SELECT COUNT(*) session_cnt, SUM(is_jump) jump_cnt, SUM(session_sec) total_sec
  FROM campus_dws.dws_traffic_session_1d
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
) s
) u;

-- ④b 流量总览的「导出友好」副本：列序与 MySQL 侧 ads_traffic_overview_export_30d 一一对齐
--   为什么要多一张：主表 ads_traffic_overview_nd 的 dt 在末列、也没有 synced_at；
--   这份副本把 dt 挪到首列、末尾补 synced_at，正好是 MySQL 表的 11 列顺序，
--   DataX 按列 index 直读、作业里不用写列映射，和其它 ADS 表走同一条导出链路。
--   每次覆盖式写入（单行），所以非分区即可。

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_overview_export_30d (
  dt STRING COMMENT '统计截止日',
  pv INT COMMENT '页面浏览量',
  uv INT COMMENT '独立访客数',
  session_cnt INT COMMENT '会话数',
  jump_rate DECIMAL(10,2) COMMENT '跳出率',
  pages_per_session DECIMAL(10,2) COMMENT '页均浏览页数',
  avg_page_sec DECIMAL(10,2) COMMENT '页均停留秒',
  stat_days INT COMMENT '窗口天数',
  from_dt STRING COMMENT '窗口起始日',
  to_dt STRING COMMENT '窗口截止日',
  synced_at TIMESTAMP COMMENT '本行生成时间'
) COMMENT '流量总览·导出副本（非分区，11 列含 dt，供 DataX 回流）'
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_overview_export_30d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_overview_export_30d
SELECT '${hivevar:to_dt}', pv, uv, session_cnt, jump_rate, pages_per_session, avg_page_sec,
       stat_days, from_dt, to_dt, current_timestamp()
FROM campus_ads.ads_traffic_overview_nd WHERE dt='${hivevar:to_dt}';

-- ⑤ 会话路径（30 日窗口，dt=截止日）
-- 这张表的建表语句放在本文件里（12 号不在日常调度中），定义与 12_traffic_path.sql 完全一致，
-- 保证只有一份口径。
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_path_1d (
  path         STRING COMMENT '会话路径，如 home→list→detail',
  session_cnt  BIGINT COMMENT '该路径的会话数',
  user_cnt     BIGINT COMMENT '该路径的去重用户数',
  conv_cnt     BIGINT COMMENT '其中到达下单页的会话数',
  conv_rate    DOUBLE COMMENT '路径下单转化率',
  avg_pages    DOUBLE COMMENT '路径平均页数',
  path_share   DOUBLE COMMENT '占全部会话比例',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_traffic_path_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_traffic_path_1d
SELECT u.*, '${hivevar:to_dt}' AS dt
FROM (
SELECT path, session_cnt, user_cnt, conv_cnt,
       ROUND(conv_cnt / session_cnt, 4), ROUND(pages / session_cnt, 2),
       ROUND(session_cnt / SUM(session_cnt) OVER (), 4)
FROM (
  SELECT path, COUNT(1) session_cnt, COUNT(DISTINCT uid) user_cnt,
         SUM(IF(order_hit > 0, 1, 0)) conv_cnt, SUM(pages) pages
  FROM (
    SELECT sid, MAX(uid) uid,
           CASE WHEN CONCAT_WS('→', COLLECT_LIST(IF(page_id = 'order', NULL, page_id))) = ''
                THEN '仅下单'
                ELSE CONCAT_WS('→', COLLECT_LIST(IF(page_id = 'order', NULL, page_id))) END AS path,
           COUNT(1) pages, SUM(IF(page_id = 'order', 1, 0)) order_hit
    FROM (
      SELECT mid, uid, page_id, ts,
             CONCAT(mid, '#', SUM(new_flag) OVER (PARTITION BY mid ORDER BY ts
                                                  ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS sid
      FROM (
        SELECT mid, uid, page_id, ts,
               IF(LAG(ts) OVER (PARTITION BY mid ORDER BY ts) IS NULL
                  OR ts - LAG(ts) OVER (PARTITION BY mid ORDER BY ts) > 1800000, 1, 0) AS new_flag
        FROM campus_dwd.dwd_traffic_page_log_inc
        WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
      ) a
      DISTRIBUTE BY mid SORT BY mid, ts
    ) b
    GROUP BY sid DISTRIBUTE BY sid
  ) c
  GROUP BY path
) d ORDER BY session_cnt DESC LIMIT 20
) u;

-- ⑥ 自检：与业务库对账用
SELECT 'nd' k, CONCAT(pv,'/',uv,'/',session_cnt,'/',jump_rate,'/',pages_per_session) v
FROM campus_ads.ads_traffic_overview_nd WHERE dt='${hivevar:to_dt}'
UNION ALL SELECT 'day_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_traffic_overview_1d
WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
UNION ALL SELECT 'path_rows', CAST(COUNT(*) AS STRING) FROM campus_ads.ads_traffic_path_1d WHERE dt='${hivevar:to_dt}';

-- ⑦ 窗口完整性体检（只打印，不落表）
--   统计口径：ads_traffic_overview_nd.stat_days = 窗口内**实际有数据**的天数，
--   不是 from_dt→to_dt 的日历跨度。中间缺一天，stat_days 就是 29 而不是 30，
--   汇总（PV/UV/会话/跳出率）也只覆盖这 29 天。
--   缺天不会自己暴露，所以这里把缺失日期直接打出来，补数时照着补。
--   stat_days 不保证等于请求天数；要单独反映请求天数，得给表加 request_days 列
--   并同步 DataX / MySQL DDL。当前只保证缺天可见。
SELECT 'missing_dt' AS kind, m.miss_dt AS dt
FROM (
  -- space(k) 产生 k 个空格，split 后是 k+1 个元素，posexplode 得到 0..k，
  -- 正好覆盖 from_dt..to_dt 这 n = datediff+1 天
  SELECT date_add('${hivevar:from_dt}', i) AS miss_dt
  FROM (
    SELECT posexplode(split(space(datediff('${hivevar:to_dt}', '${hivevar:from_dt}')), ' ')) AS (i, x)
  ) s
) m
LEFT JOIN (
  SELECT DISTINCT dt FROM campus_dwd.dwd_traffic_page_log_inc
  WHERE dt >= '${hivevar:from_dt}' AND dt <= '${hivevar:to_dt}'
) d ON m.miss_dt = d.dt
WHERE d.dt IS NULL;
