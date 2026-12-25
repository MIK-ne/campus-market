-- 分层库：ODS→campus_ods，DIM/DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

-- 会话路径 Top20（Hive 侧，供回流到 MySQL campus_ads.ads_traffic_path_1d 给前端画「页面路径」）
--
-- 会话怎么切：页面日志里没有 sid，只有 mid（设备）和 ts。
-- 与 campus_dws.dws_traffic_session_1d 同一口径：同一 mid 相邻两条间隔 > 30 分钟算新会话。
-- 路径怎么拼：同一会话内按 ts 排序，page_id 用 → 连起来。
-- 「下单转化」看这条路径的会话里有没有出现过 order 页——不是看 detail→order 的边，
-- 否则只统计到过下单页的会话，分母天然是 1，属于循环论证。
--
-- 用法：hive --hiveconf hive.execution.engine=mr --hivevar dt=2026-12-12 -f sql/12_traffic_path.sql

set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_traffic_path_1d (
  path         STRING  COMMENT '会话路径，如 home→list→detail',
  session_cnt  BIGINT  COMMENT '该路径的会话数',
  user_cnt     BIGINT  COMMENT '该路径的去重用户数',
  conv_cnt     BIGINT  COMMENT '其中到达下单页的会话数',
  conv_rate    DOUBLE  COMMENT '路径下单转化率',
  avg_pages    DOUBLE  COMMENT '路径平均页数',
  path_share   DOUBLE  COMMENT '占全部会话比例',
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
SELECT u.*, '${hivevar:dt}' AS dt
FROM (
SELECT path,
       session_cnt,
       user_cnt,
       conv_cnt,
       ROUND(conv_cnt / session_cnt, 4)                      AS conv_rate,
       ROUND(pages / session_cnt, 2)                         AS avg_pages,
       ROUND(session_cnt / SUM(session_cnt) OVER (), 4)      AS path_share
FROM (
  SELECT path,
         COUNT(1)                        AS session_cnt,
         COUNT(DISTINCT uid)             AS user_cnt,
         SUM(IF(order_hit > 0, 1, 0))    AS conv_cnt,
         SUM(pages)                      AS pages
  FROM (
    -- 一个 sid 一行：把该会话浏览过的页面按时间顺序拼成路径
    SELECT sid,
           MAX(uid)                     AS uid,
           -- 路径只拼「浏览页」：order 是转化结果，拼进去就变成 detail→order 必然 100%，是循环论证
           CASE WHEN CONCAT_WS('→', COLLECT_LIST(IF(page_id = 'order', NULL, page_id))) = ''
                THEN '仅下单'
                ELSE CONCAT_WS('→', COLLECT_LIST(IF(page_id = 'order', NULL, page_id))) END AS path,
           COUNT(1)                     AS pages,
           SUM(IF(page_id = 'order', 1, 0)) AS order_hit
    FROM (
      SELECT mid, uid, page_id, ts,
             CONCAT(mid, '#', SUM(new_flag) OVER (PARTITION BY mid ORDER BY ts
                                                  ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS sid
      FROM (
        SELECT mid, uid, page_id, ts,
               IF(LAG(ts) OVER (PARTITION BY mid ORDER BY ts) IS NULL
                  OR ts - LAG(ts) OVER (PARTITION BY mid ORDER BY ts) > 1800000, 1, 0) AS new_flag
        FROM campus_dwd.dwd_traffic_page_log_inc
        WHERE dt = '${hivevar:dt}'
      ) a
      DISTRIBUTE BY mid SORT BY mid, ts
    ) b
    GROUP BY sid
    DISTRIBUTE BY sid
  ) c
  GROUP BY path
) d
ORDER BY session_cnt DESC
LIMIT 20
) u;

-- 自检：路径行数、会话合计、Top3
SELECT COUNT(1) AS path_rows, SUM(session_cnt) AS sessions FROM campus_ads.ads_traffic_path_1d WHERE dt = '${hivevar:dt}';
SELECT path, session_cnt, path_share, conv_rate FROM campus_ads.ads_traffic_path_1d
WHERE dt = '${hivevar:dt}' ORDER BY session_cnt DESC LIMIT 3;
