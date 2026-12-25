-- 埋点 is_new 字段迁移（2026-12-16）
-- 背景：/api/track 收 is_new（是否首次访问）并落 t_shop_event；缺这一列时
-- 埋点接口只能把它丢掉，导出 page.log 的 common.is_new 一律是 0，
-- 数仓的「新老访客占比」恒为 0%。
--
-- 幂等：先查 information_schema，列已存在就跳过（DO 0）。
-- 必须幂等的原因：这类脚本按「可重复执行」验收，裸 ALTER 第二次会报
-- 1060 Duplicate column name，脚本中断、后面的迁移跟着不跑；
-- 部署脚本又把非 0 当失败，于是「重跑一次」变成必须人工判断的坑。
--
--   mysql -uroot -p123456 campus_market < db/migrate_event_is_new.sql
--
-- 存量 52 万行保持默认 0（老数据本来就无法回溯判定是否新客，不必造数）。

SET @has_col = (SELECT COUNT(*) FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = DATABASE()
                  AND TABLE_NAME = 't_shop_event'
                  AND COLUMN_NAME = 'is_new');
SET @s = IF(@has_col = 0,
  'ALTER TABLE `t_shop_event` ADD COLUMN `is_new` tinyint NOT NULL DEFAULT 0 COMMENT ''是否首次访问：1 新客，0 老客（导出成 common.is_new）'' AFTER `city`',
  'DO 0');
PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;

-- 校验：应返回 1 行，Type=tinyint
-- SHOW COLUMNS FROM `t_shop_event` LIKE 'is_new';
