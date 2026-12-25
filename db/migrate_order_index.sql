-- 订单表索引迁移（2026-12-16）
-- 背景：business.sql 给 t_shop_order 定义了两个高频查询索引，建表语句里的索引
-- 对已存在的库不生效，存量库要执行本文件补齐。
--
-- 幂等：每个索引先查一次 information_schema.STATISTICS，已存在就跳过。
-- 裸 ALTER ... ADD INDEX 重跑会报 1061 Duplicate key name，脚本返回值非 0，
-- CI / 部署脚本一律判失败；这里拆成两条独立语句，跑几次都返回 0。
--
--   mysql -uroot -p123456 campus_market < db/migrate_order_index.sql
--
-- 两个索引服务的是这两类查询：
--   idx_goods_status   (goods_id, status)   -- 商品详情/下单校验：WHERE goods_id=? AND status IN ('created','paid')
--   idx_status_updated (status, updated_at) -- 数仓增量抽数：WHERE status IN (...) AND updated_at > 水位线
-- 建完后 t_shop_order 上共 5 个索引（PRIMARY / uk_order_no / idx_buyer / idx_seller / 新增 2 个）。

SET @has1 = (SELECT COUNT(*) FROM information_schema.STATISTICS
             WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_order'
               AND INDEX_NAME = 'idx_goods_status');
SET @s1 = IF(@has1 = 0,
  'ALTER TABLE `t_shop_order` ADD INDEX `idx_goods_status` (`goods_id`, `status`)',
  'DO 0');
PREPARE st1 FROM @s1; EXECUTE st1; DEALLOCATE PREPARE st1;

SET @has2 = (SELECT COUNT(*) FROM information_schema.STATISTICS
             WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_order'
               AND INDEX_NAME = 'idx_status_updated');
SET @s2 = IF(@has2 = 0,
  'ALTER TABLE `t_shop_order` ADD INDEX `idx_status_updated` (`status`, `updated_at`)',
  'DO 0');
PREPARE st2 FROM @s2; EXECUTE st2; DEALLOCATE PREPARE st2;

-- 校验：应能看到 idx_goods_status、idx_status_updated
-- SHOW INDEX FROM `t_shop_order`;
