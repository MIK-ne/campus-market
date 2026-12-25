-- 口令字段扩容迁移（2026-12-16）
-- 背景：password 存 PBKDF2-SHA256 哈希，一行形如
-- `pbkdf2_sha256$260000$<32位盐>$<64位摘要>`，约 105 字符，CHAR(32) 会被截断。
--
-- 执行一次即可（可重复执行，不会丢数据）：
--   mysql -uroot -p123456 campus_market < db/migrate_password.sql
--
-- 扩容后不需要批量重算密码：老行仍是 MD5，登录时 verify_password 兼容校验，
-- 校验通过就地把该行改写成 PBKDF2（app/security.py 的 needs_rehash）。
-- 所以渐进升级即可，2000 多个用户不会因为迁移而集体登不上。
--
-- 幂等：先查 information_schema，已经是 VARCHAR(255) 就跳过。
-- 无条件 MODIFY 每次执行都会重建/校验整表，只读从库还会直接报错；
-- 跳过时输出「已是 VARCHAR，跳过」。

SET @need := (
  SELECT COUNT(*) FROM information_schema.COLUMNS
  WHERE TABLE_SCHEMA = DATABASE()
    AND TABLE_NAME = 't_shop_user'
    AND COLUMN_NAME = 'password'
    AND (CHARACTER_MAXIMUM_LENGTH IS NULL OR CHARACTER_MAXIMUM_LENGTH < 255)
);

SET @sql := IF(@need > 0,
  'ALTER TABLE `t_shop_user` MODIFY COLUMN `password` VARCHAR(255) NOT NULL COMMENT ''PBKDF2-SHA256 摘要；历史数据为 32 位大写 MD5，登录时自动升级''',
  'SELECT ''password 已是 VARCHAR(255)，跳过'' AS msg');

PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

-- 校验：应返回 varchar(255)
-- SHOW COLUMNS FROM `t_shop_user` LIKE 'password';
