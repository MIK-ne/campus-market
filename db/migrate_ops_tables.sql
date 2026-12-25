-- 运维增强表结构：数仓取消开关、运行历史、埋点来源。
-- 可通过 information_schema 判断后重复执行。

SET @ddl = IF(
  (SELECT COUNT(*) FROM information_schema.COLUMNS
   WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_dw_run' AND COLUMN_NAME='cancel_requested')=0,
  'ALTER TABLE t_shop_dw_run ADD COLUMN cancel_requested TINYINT NOT NULL DEFAULT 0 COMMENT ''1=管理员请求取消'' AFTER lease_id',
  'SELECT 1'
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

CREATE TABLE IF NOT EXISTS t_shop_dw_run_history (
  id BIGINT NOT NULL AUTO_INCREMENT,
  lease_id CHAR(32) NOT NULL,
  task VARCHAR(200) DEFAULT NULL,
  dt VARCHAR(10) DEFAULT NULL,
  status VARCHAR(20) NOT NULL DEFAULT 'running',
  operator_id BIGINT DEFAULT NULL,
  started_at DATETIME NOT NULL,
  finished_at DATETIME DEFAULT NULL,
  result_json TEXT,
  PRIMARY KEY(id),
  UNIQUE KEY uk_lease(lease_id),
  KEY idx_started(started_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='数仓装载运行历史';

SET @ddl = IF(
  (SELECT COUNT(*) FROM information_schema.COLUMNS
   WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_event' AND COLUMN_NAME='source')=0,
  -- 不写 AFTER is_new：老库可能还没补 is_new，AFTER 会 1054 打断整次迁移
  'ALTER TABLE t_shop_event ADD COLUMN source VARCHAR(16) NOT NULL DEFAULT ''web'' COMMENT ''数据来源：web 真实埋点 / demo 演示造数''',
  'SELECT 1'
);
PREPARE stmt FROM @ddl;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
