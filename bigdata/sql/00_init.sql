-- 数仓库初始化：在 Hive 里执行一次
-- 用法：hive -f sql/00_init.sql
-- 物理分库：ods / dwd（含 dim）/ dws / ads
-- HDFS 上的 /campus/ods/* 由 install.sh 建好

CREATE DATABASE IF NOT EXISTS campus_ods COMMENT 'ODS 层：业务镜像与埋点原始数据';
CREATE DATABASE IF NOT EXISTS campus_dim COMMENT 'DIM 层：描述性维度';
CREATE DATABASE IF NOT EXISTS campus_dwd COMMENT 'DIM/DWD 层：维度表与明细事实';
CREATE DATABASE IF NOT EXISTS campus_dws COMMENT 'DWS 层：轻度汇总';
CREATE DATABASE IF NOT EXISTS campus_ads COMMENT 'ADS 层：应用报表与质检结果';

SHOW DATABASES;
