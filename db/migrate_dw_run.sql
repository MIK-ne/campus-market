-- ============================================================
-- 迁移：新增数仓装载租约表 t_shop_dw_run（后端「数仓 → 触发装载」用）
-- 适用：campus_market（debian 虚拟机与 Windows 宿主机各一份，两边都要跑）
-- 幂等：表已存在就跳过建表；表存在但缺 lease_id 列时补列；重复执行安全
--
-- 为什么建表放在迁移里：生产账号往往只有 DML 权限，运行时代码执行 CREATE
-- 会把「触发装载」直接打成 500；结构变更统一走迁移脚本，DBA 能查到加列记录。
-- 运行时代码只做 INSERT IGNORE（单行）+ 校验列是否齐。
--
-- 执行：mysql -uroot -p campus_market < db/migrate_dw_run.sql
-- ============================================================

CREATE TABLE IF NOT EXISTS `t_shop_dw_run` (
  `id`          TINYINT      NOT NULL DEFAULT 1 COMMENT '固定 1：单行租约',
  `running`     TINYINT      NOT NULL DEFAULT 0 COMMENT '1=正在装载',
  `task`        VARCHAR(200) DEFAULT NULL COMMENT '正在跑的任务 id，逗号分隔',
  `started`     VARCHAR(20)  DEFAULT NULL COMMENT '开始时间 HH:MM:SS',
  `dt`          VARCHAR(10)  DEFAULT NULL COMMENT '本次装载的数据日期',
  `heartbeat`   DATETIME     DEFAULT NULL COMMENT '心跳时间，判活靠它',
  `lease_id`    CHAR(32)     DEFAULT NULL COMMENT '本次租约令牌（UUID hex）',
  `result_json` TEXT         COMMENT '最近一次装载结果（ok/finished/tail）',
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='数仓装载租约（单行，多进程共享）';

INSERT IGNORE INTO `t_shop_dw_run` (`id`, `running`) VALUES (1, 0);

-- 缺 lease_id 就补：持有者校验读这一列
SET @has_lease = (SELECT COUNT(*) FROM information_schema.COLUMNS
                  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_dw_run'
                    AND COLUMN_NAME = 'lease_id');
SET @s = IF(@has_lease = 0,
  'ALTER TABLE `t_shop_dw_run` ADD COLUMN `lease_id` CHAR(32) DEFAULT NULL COMMENT ''本次租约令牌（UUID hex）'' AFTER `heartbeat`',
  'DO 0');
PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;

-- 缺 dt 就补：补跑日期靠它显示
SET @has_dt = (SELECT COUNT(*) FROM information_schema.COLUMNS
               WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_dw_run'
                 AND COLUMN_NAME = 'dt');
SET @s2 = IF(@has_dt = 0,
  'ALTER TABLE `t_shop_dw_run` ADD COLUMN `dt` VARCHAR(10) DEFAULT NULL COMMENT ''本次装载的数据日期'' AFTER `started`',
  'DO 0');
PREPARE st2 FROM @s2; EXECUTE st2; DEALLOCATE PREPARE st2;

-- ---------- 自检（应为 1 行，lease_id 有值列为 NULL 即可） ----------
-- SELECT * FROM t_shop_dw_run;
