-- ============================================================
-- 迁移：dt 放开为可空 + 主键降级为普通索引（DataX 回流前置条件）
-- 适用：campus_market_dw（hadoop102 与 Windows 宿主机各一份，两边都要跑）
-- 幂等：用 information_schema 判断，主键已删/已可空/索引已存在就跳过，重复执行安全
--
-- 做什么：旧库的 dt 是 NOT NULL 且在主键里，DataX 整行写入时这一列一旦缺席就报 1364；
-- 现在的作业按列序整行写，dt 由 Hive 侧数据带过来，把这列放开为可空只是兼容旧库与手工补数，
-- 同时把主键降级成普通索引——这批表本来每次 truncate 后整表重灌，不需要主键去重。
--
-- 执行：mysql -uroot -p campus_market_dw < db/migrate_dw_dt_null.sql
-- ============================================================

DROP PROCEDURE IF EXISTS campus_migrate_dt_null;
DELIMITER $$
CREATE PROCEDURE campus_migrate_dt_null()
BEGIN
  DECLARE done INT DEFAULT 0;
  DECLARE tname VARCHAR(64);
  DECLARE cur CURSOR FOR
    SELECT TABLE_NAME FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = DATABASE()
      AND TABLE_TYPE = 'BASE TABLE'
      AND TABLE_NAME LIKE 'hive\_ads\_%';
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = 1;

  OPEN cur;
  read_loop: LOOP
    FETCH cur INTO tname;
    IF done = 1 THEN LEAVE read_loop; END IF;

    -- 1) 主键里含 dt 的，先降级（MySQL 主键列不允许 NULL）
    SET @pk_dt = (SELECT COUNT(*) FROM information_schema.STATISTICS
                  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = tname
                    AND INDEX_NAME = 'PRIMARY' AND COLUMN_NAME = 'dt');
    IF @pk_dt > 0 THEN
      SET @s = CONCAT('ALTER TABLE `', tname, '` DROP PRIMARY KEY');
      PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;
    END IF;

    -- 2) dt 放开为可空
    SET @not_null = (SELECT COUNT(*) FROM information_schema.COLUMNS
                     WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = tname
                       AND COLUMN_NAME = 'dt' AND IS_NULLABLE = 'NO');
    IF @not_null > 0 THEN
      SET @s = CONCAT('ALTER TABLE `', tname, '` MODIFY COLUMN `dt` date NULL DEFAULT NULL');
      PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;
    END IF;

    -- 3) 补 idx_dt（全量 truncate + 重灌按 dt 过滤，dt 必须有索引）
    SET @has_idx = (SELECT COUNT(*) FROM information_schema.STATISTICS
                    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = tname
                      AND INDEX_NAME = 'idx_dt');
    IF @has_idx = 0 THEN
      SET @s = CONCAT('ALTER TABLE `', tname, '` ADD INDEX `idx_dt` (`dt`)');
      PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;
    END IF;
  END LOOP;
  CLOSE cur;
END$$
DELIMITER ;

CALL campus_migrate_dt_null();
DROP PROCEDURE campus_migrate_dt_null;

-- ---------- 自检（三条都必须成立） ----------
-- 1) 仍为 NOT NULL 的 dt：应为 0
SELECT TABLE_NAME, IS_NULLABLE FROM information_schema.COLUMNS
 WHERE TABLE_SCHEMA = DATABASE() AND COLUMN_NAME = 'dt' AND IS_NULLABLE = 'NO';
-- 2) 有 idx_dt 的表数：应为 26
SELECT COUNT(DISTINCT TABLE_NAME) AS tables_with_idx_dt FROM information_schema.STATISTICS
 WHERE TABLE_SCHEMA = DATABASE() AND INDEX_NAME = 'idx_dt';
-- 3) 回流表总数：应为 26
SELECT COUNT(*) AS ads_tables FROM information_schema.TABLES
 WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE = 'BASE TABLE' AND TABLE_NAME LIKE 'hive\_ads\_%';
