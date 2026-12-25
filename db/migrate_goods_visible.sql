-- 商品可见性物化列。
-- visible = audit_status='on' AND shelf<>'off' AND trade_status<>'sold'。
-- 首页、搜索、分类页统一查询 visible=1，走 (visible, created_at, id) 联合索引。
--
-- 幂等执行请使用：python db/migrate.py
-- 该脚本会先检查列和索引，再决定是否 ALTER，并把版本写入 schema_migrations。
-- 直接手工执行本文件时，如果列已存在会报 1060，属于预期。

ALTER TABLE t_shop_goods
  ADD COLUMN visible TINYINT
    GENERATED ALWAYS AS (
      CAST(audit_status='on' AND shelf<>'off' AND trade_status<>'sold' AS SIGNED)
    ) STORED,
  ADD KEY idx_visible_created (visible, created_at, id);

-- 验证：两条 COUNT 必须相等。
-- SELECT COUNT(*) FROM t_shop_goods
-- WHERE audit_status='on' AND shelf<>'off' AND trade_status<>'sold';
-- SELECT COUNT(*) FROM t_shop_goods WHERE visible=1;
-- EXPLAIN SELECT id FROM t_shop_goods WHERE visible=1 ORDER BY created_at DESC LIMIT 8;
