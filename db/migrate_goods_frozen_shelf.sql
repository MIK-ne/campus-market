-- ============================================================
-- 迁移：t_shop_goods 增加 frozen_shelf（冻结时记住上下架原值）
-- 适用：campus_market（hadoop102 与 Windows 宿主机各一份，两边都要跑）
-- 幂等：列已存在就跳过，重复执行安全
--
-- 为什么必须做：冻结卖家时把商品 shelf 改 off，解冻时要还原成冻结前的值；
-- 解冻时一律改回 on，会把卖家自己手动下架的商品强行上架。
-- 记下原值才能「解冻=还原」，而不是「解冻=全部上架」。
--
-- 执行：mysql -uroot -p campus_market < db/migrate_goods_frozen_shelf.sql
-- ============================================================

SET @has_col = (SELECT COUNT(*) FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_goods'
                  AND COLUMN_NAME = 'frozen_shelf');
SET @s = IF(@has_col = 0,
  'ALTER TABLE `t_shop_goods` ADD COLUMN `frozen_shelf` VARCHAR(5) DEFAULT NULL COMMENT ''被冻结系统下架前的 shelf 原值；NULL=不是系统下架（解冻按它还原）'' AFTER `shelf`',
  'DO 0');
PREPARE st FROM @s; EXECUTE st; DEALLOCATE PREPARE st;

-- ---------- 自检（应为 1 行，类型 varchar(5)、允许 NULL） ----------
-- SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE FROM information_schema.COLUMNS
--  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_goods'
--    AND COLUMN_NAME = 'frozen_shelf';
