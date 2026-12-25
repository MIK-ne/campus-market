-- ============================================================
-- 迁移：新增登录失败计数表 t_shop_login_fail
-- 适用：campus_market（debian 虚拟机与 Windows 宿主机各一份）
-- 幂等：CREATE TABLE IF NOT EXISTS，重复执行安全
--
-- 为什么要单独发一个迁移：登录接口（app/routers/auth.py）每次登录都会
-- INSERT / COUNT 这张表，老库升级时若漏建，登录直接抛 1146（表不存在），
-- 所有用户都进不来——这是「少跑一个脚本就全站不可用」的表，必须显式给出来。
--
-- 执行：mysql -uroot -p campus_market < db/migrate_login_fail.sql
-- ============================================================

CREATE TABLE IF NOT EXISTS `t_shop_login_fail` (
  `id`        BIGINT NOT NULL AUTO_INCREMENT COMMENT '主键',
  `ip`        VARCHAR(45) NOT NULL COMMENT '客户端 IP（IPv4/IPv6 都能装）',
  `failed_at` DATETIME NOT NULL COMMENT '失败时间',
  PRIMARY KEY (`id`),
  KEY `idx_ip_time` (`ip`,`failed_at`) COMMENT '按 IP + 时间窗计数'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='登录失败计数，多 worker 共享';

-- ---------- 自检（应为 1 行） ----------
-- SELECT COUNT(*) FROM information_schema.TABLES
--  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_login_fail';
