-- ETL 调度日志（记录每次分层装载）
-- ============================================================
-- 建表用 CREATE TABLE IF NOT EXISTS，不清空既有记录：审计日志要跨批次保留失败痕迹
CREATE TABLE IF NOT EXISTS dw_etl_log (
  id          INT AUTO_INCREMENT COMMENT '日志ID',
  job_name    VARCHAR(50)  COMMENT '任务名',
  layer       VARCHAR(10)  COMMENT '层次 ODS/DIM/DWD/DWS/ADS',
  row_count   INT          COMMENT '处理行数',
  status      VARCHAR(10)  COMMENT 'SUCCESS/FAIL',
  message     VARCHAR(255) COMMENT '说明',
  start_time  DATETIME     COMMENT '开始时间',
  end_time    DATETIME     COMMENT '结束时间',
  PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ETL分层调度日志';

-- 数据质量校验结果（每次跑完整链落一组记录，异常可直接筛 status）
CREATE TABLE IF NOT EXISTS etl_check (
  id           INT AUTO_INCREMENT COMMENT '记录ID',
  check_name   VARCHAR(40)  COMMENT '校验项：主键唯一/金额非负/时间不倒挂/日行数波动',
  layer        VARCHAR(10)  COMMENT 'ODS/DWD',
  dimension    VARCHAR(16)  COMMENT '质量维度：完整性/唯一性/一致性/及时性/有效性/准确性',
  table_name   VARCHAR(40)  COMMENT '被校验表',
  checked_rows INT          COMMENT '检查行数',
  bad_rows     INT          COMMENT '异常行数',
  threshold    VARCHAR(40)  COMMENT '阈值说明',
  status       VARCHAR(10)  COMMENT 'PASS/WARN/FAIL',
  message      VARCHAR(255) COMMENT '结果说明',
  check_time   DATETIME     COMMENT '校验时间',
  PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ETL数据质量校验结果';

-- 增量抽取水位：每张 ODS 增量表记「已装载到的最大业务时间」，
-- 下次抽取只读 WHERE 业务时间 >= 水位 的新增/变更行，不再整表重扫。
CREATE TABLE IF NOT EXISTS dw_watermark (
  table_name  VARCHAR(40) NOT NULL COMMENT 'ODS 增量表名',
  ts_field    VARCHAR(40) NOT NULL COMMENT '水位依据的业务时间字段',
  last_ts     DATETIME    NOT NULL COMMENT '已装载到的最大业务时间',
  last_rows   INT         DEFAULT 0 COMMENT '上次抽取行数',
  update_time DATETIME    DEFAULT NULL COMMENT '水位更新时间',
  PRIMARY KEY (table_name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='增量抽取水位（ODS 增量表）';

-- ------------------------------------------------------------
-- etl_check 有 dimension（六性）列，兼容老库。CREATE TABLE IF NOT EXISTS
-- 对已存在的表不会补列，所以这里用 information_schema 判断后幂等 ALTER。
-- ------------------------------------------------------------
SET @has_dim := (SELECT COUNT(*) FROM information_schema.columns
                 WHERE table_schema = DATABASE() AND table_name = 'etl_check' AND column_name = 'dimension');
SET @ddl := IF(@has_dim = 0,
  'ALTER TABLE etl_check ADD COLUMN dimension VARCHAR(16) COMMENT ''质量维度：完整性/唯一性/一致性/及时性/有效性/准确性'' AFTER layer',
  'DO 0');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;
