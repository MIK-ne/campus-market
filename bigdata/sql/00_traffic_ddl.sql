-- ============================================================
-- 流量域基础表 DDL（幂等，只建表不写数）
--
-- 为什么单独抽一个文件：
--   `17_ads_export_tables.sql` 属于**日调度链**（3_run_hive.sh 最后一步），它要读
--   dwd_traffic_page_log_inc / dws_traffic_session_1d / dws_traffic_start_1d 三张表；
--   而这三张表的 CREATE 分别写在 06_traffic.sql、07_traffic_dws_ads.sql、
--   11_traffic_start.sql 里——这三个脚本只在**流量域批**（5_run_traffic.sh，走 13/14/15）
--   才会被执行，日链根本不碰。
--   于是全新环境 / 重建集群的第一天：日链跑到 17 号 → 10001 表不存在 → 整批红，
--   而且报错信息是「SemanticException: Table not found」，看起来像数据缺失，很容易误判。
--
-- 现在把建表语句集中到这一处，日链和流量域批各自在开头跑一次
-- （CREATE ... IF NOT EXISTS，重复跑无副作用）。真正的建表口径以本文件为准，
-- 06/07/10/11 里的同名 DDL 必须与本文件逐字一致，改动时两边一起改。
--
-- 只建上面 3 张表还不够。13/14 号回填脚本（5_run_traffic.sh）
-- 一共要读 / 写 11 张表，其中 8 张的 CREATE 只写在 06/07/10/11 里，而那四个脚本
-- 只做单日口径演示、日常调度不调用。全新环境第一天跑到 13 号第一行
-- `MSCK REPAIR TABLE campus_ods.ods_event_log` 就会 10001 表不存在，整批红，
-- 所以这些结构在本文件补齐，全新环境不依赖那四个脚本先跑过。
-- 这里只放纯 CREATE，绝不放 06/07/10/11 里的 INSERT OVERWRITE / ALTER PARTITION：
-- 那些会写单日分区，和 13/14 号的动态分区整窗回填打架。
-- ============================================================

CREATE DATABASE IF NOT EXISTS campus_ods COMMENT 'ODS 层：业务镜像与埋点原始数据';
CREATE DATABASE IF NOT EXISTS campus_dwd COMMENT 'DIM/DWD 层：维度表与明细事实';
CREATE DATABASE IF NOT EXISTS campus_dws COMMENT 'DWS 层：轻度汇总';
CREATE DATABASE IF NOT EXISTS campus_ads COMMENT 'ADS 层：应用报表与质检结果';

-- ---- 来自 06_traffic.sql ----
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

-- ---- 来自 07_traffic_dws_ads.sql ----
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

-- ---- 来自 11_traffic_start.sql ----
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

-- ============================================================
-- 13/14 号回填脚本还要用到的 8 张表。
-- 下面每段都与 06/07/10/11 号里的同名 DDL 逐字一致，只搬 CREATE、不搬写数语句。
-- ============================================================

-- ---- 来自 06_traffic.sql（13 号第一行 MSCK 就要它）----
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_event_log (
  line STRING COMMENT '原始日志行（一行一条 JSON）'
) COMMENT '埋点原始日志表：Flume 落盘的 page.log 逐行映射'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS TEXTFILE
LOCATION '/campus/ods/event/page'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

-- ---- 来自 11_traffic_start.sql（14 号 MSCK 要它）----
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ods.ods_event_start_log (
  line STRING COMMENT '原始日志行（一行一条 JSON）'
) COMMENT '启动日志原始表：Flume 落盘的 start.log 逐行映射'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS TEXTFILE
LOCATION '/campus/ods/event/start'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

-- ---- 来自 07_traffic_dws_ads.sql ----
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_traffic_page_detail_inc (
  session_id STRING COMMENT '会话ID',
  mid STRING COMMENT '设备唯一标识',
  uid STRING COMMENT '用户ID',
  channel STRING COMMENT '渠道：App / 网页',
  page_id STRING COMMENT '页面标识',
  during_time BIGINT COMMENT '停留时长（毫秒）',
  ts BIGINT COMMENT '事件时间戳（毫秒）'
) COMMENT '页面访问明细：按会话切分后的单页记录'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_traffic_page_detail_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- ---- 来自 10_device_dws_ads.sql ----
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

-- ---- 来自 11_traffic_start.sql ----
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

-- ---- 来自 07_traffic_dws_ads.sql ----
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

-- 剩下 campus_ads.ads_traffic_device_top_1d 由 14 号脚本自己 CREATE，
-- campus_ads 下的 ADS 汇总表由 15 号脚本自己 CREATE，不用搬到这里。
