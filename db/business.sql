-- 业务库唯一建表脚本（campus_market）：只含 DDL，不含演示数据
SET FOREIGN_KEY_CHECKS=0;

CREATE TABLE IF NOT EXISTS `t_shop_user` (
  `id`          INT(11) NOT NULL AUTO_INCREMENT COMMENT '用户主键',
  `phone`       CHAR(11) NOT NULL COMMENT '登录手机号',
  `password`    VARCHAR(255) NOT NULL COMMENT 'PBKDF2-SHA256 摘要；历史数据为 32 位大写 MD5，登录时自动升级',
  `nickname`    VARCHAR(30) DEFAULT NULL COMMENT '展示昵称',
  `qq`          VARCHAR(15) DEFAULT '' COMMENT 'QQ',
  `college`     VARCHAR(60) DEFAULT '' COMMENT '学院',
  `campus`      VARCHAR(20) DEFAULT '东校区' COMMENT '校区',
  `power`       TINYINT(4) NOT NULL DEFAULT 10 COMMENT '10 普通用户，90 管理员',
  `status`      VARCHAR(10) NOT NULL DEFAULT 'active' COMMENT 'active 正常 / frozen 冻结',
  `color`       VARCHAR(20) DEFAULT '#076653' COMMENT '头像颜色',
  `created_at`  DATETIME DEFAULT NULL COMMENT '注册时间',
  `last_login`  DATETIME DEFAULT NULL COMMENT '最近登录时间',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_phone` (`phone`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_catelog` (
  `id`      INT(11) NOT NULL AUTO_INCREMENT,
  `cat_key` VARCHAR(20) NOT NULL COMMENT '前端使用的分类 key',
  `name`    VARCHAR(30) DEFAULT NULL COMMENT '分类名',
  `emoji`   VARCHAR(16) DEFAULT '',
  `g1`      VARCHAR(16) DEFAULT '#eaf1fd' COMMENT '占位图渐变起色',
  `g2`      VARCHAR(16) DEFAULT '#d3e2fb' COMMENT '占位图渐变终色',
  `status`  TINYINT(4) DEFAULT 0 COMMENT '0 正常，1 暂用',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_cat_key` (`cat_key`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_goods` (
  `id`            INT(11) NOT NULL AUTO_INCREMENT,
  `title`         VARCHAR(100) NOT NULL COMMENT '商品标题',
  `price`         DECIMAL(10,2) NOT NULL COMMENT '售价',
  `origin_price`  DECIMAL(10,2) DEFAULT NULL COMMENT '原价',
  `category`      VARCHAR(20) NOT NULL COMMENT '分类 key',
  `condition_name` VARCHAR(20) DEFAULT '九成新' COMMENT '成色',
  `campus`        VARCHAR(20) DEFAULT '东校区',
  `seller_id`     INT(11) NOT NULL,
  `audit_status`  VARCHAR(10) NOT NULL DEFAULT 'pending' COMMENT 'pending/on/rejected',
  `audit_note`    VARCHAR(255) DEFAULT '' COMMENT '审核拒绝原因',
  `shelf`         VARCHAR(5) NOT NULL DEFAULT 'on' COMMENT 'on 上架 / off 下架',
  `frozen_shelf`  VARCHAR(5) DEFAULT NULL COMMENT '被冻结系统下架前的 shelf 原值；NULL=不是系统下架（解冻按它还原）',
  `trade_status`  VARCHAR(10) NOT NULL DEFAULT 'available' COMMENT 'available/reserved/sold',
  `visible`       TINYINT GENERATED ALWAYS AS
                    (CAST(`audit_status`='on' AND `shelf`<>'off' AND `trade_status`<>'sold' AS SIGNED)) STORED
                    COMMENT '可见性物化列：1=首页/搜索可见',
  `views`         INT(11) NOT NULL DEFAULT 0,
  `favorites`     INT(11) NOT NULL DEFAULT 0 COMMENT '收藏数回写',
  `description`   TEXT COMMENT '商品描述',
  `sold_at`       DATETIME DEFAULT NULL,
  `created_at`    DATETIME NOT NULL,
  `updated_at`    DATETIME DEFAULT NULL,
  PRIMARY KEY (`id`),
  KEY `idx_category` (`category`),
  KEY `idx_seller` (`seller_id`),
  KEY `idx_audit` (`audit_status`),
  KEY `idx_created` (`created_at`),
  -- 分类页「某类目 + 按上架时间倒序」直接走这个复合索引，不再回表后 filesort
  KEY `idx_cat_time` (`category`,`created_at`),
  -- 首页「在售可见」过滤后按时间倒序
  KEY `idx_visible_time` (`audit_status`,`trade_status`,`created_at`),
  -- 生成列 + 联合索引，首页/搜索/分类页统一走 visible=1
  KEY `idx_visible_created` (`visible`,`created_at`,`id`),
  -- 搜索：ngram 分词的中文全文索引，替掉 title LIKE '%kw%' 的全表扫
  -- 注意 ngram_token_size 默认 2，单字搜不到，代码里长度 1 会回退 LIKE
  FULLTEXT KEY `ft_goods_text` (`title`,`description`) WITH PARSER ngram
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_image` (
  `id`       INT(11) NOT NULL AUTO_INCREMENT,
  `goods_id` INT(11) NOT NULL,
  `img_name` VARCHAR(64) NOT NULL COMMENT 'UUID 重命名后的文件名',
  `img_url`  TEXT NOT NULL COMMENT '访问路径或 data URL',
  PRIMARY KEY (`id`),
  KEY `idx_goods_image` (`goods_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_comment` (
  `id`         INT(11) NOT NULL AUTO_INCREMENT,
  `goods_id`   INT(11) NOT NULL,
  `user_id`    INT(11) NOT NULL,
  `parent_id`  INT(11) DEFAULT NULL,
  `content`    TEXT NOT NULL,
  `mentions`   VARCHAR(255) DEFAULT '[]' COMMENT '@ 到的用户 id 列表，JSON 数组',
  `created_at` DATETIME NOT NULL,
  `edited_at`  DATETIME DEFAULT NULL,
  PRIMARY KEY (`id`),
  KEY `idx_goods_comment` (`goods_id`),
  KEY `idx_user_comment` (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_favorite` (
  `id`         INT(11) NOT NULL AUTO_INCREMENT,
  `user_id`    INT(11) NOT NULL,
  `goods_id`   INT(11) NOT NULL,
  `created_at` DATETIME NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_user_goods` (`user_id`,`goods_id`),
  KEY `idx_goods_fav` (`goods_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_history` (
  `id`        INT(11) NOT NULL AUTO_INCREMENT,
  `user_id`   INT(11) NOT NULL,
  `goods_id`  INT(11) NOT NULL,
  `viewed_at` DATETIME NOT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_user_goods_view` (`user_id`,`goods_id`),
  KEY `idx_viewed_at` (`viewed_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_order` (
  `id`           INT(11) NOT NULL AUTO_INCREMENT,
  `order_no`     VARCHAR(32) NOT NULL COMMENT '订单号 CM+日期+序号',
  `goods_id`     INT(11) NOT NULL,
  `buyer_id`     INT(11) NOT NULL,
  `seller_id`    INT(11) NOT NULL,
  `price`        DECIMAL(10,2) NOT NULL,
  `status`       VARCHAR(10) NOT NULL DEFAULT 'created' COMMENT 'created/paid/done/cancelled',
  `remark`       VARCHAR(200) DEFAULT '',
  `pay_method`   VARCHAR(30) DEFAULT '',
  `created_at`   DATETIME NOT NULL,
  `paid_at`      DATETIME DEFAULT NULL,
  `finished_at`  DATETIME DEFAULT NULL,
  `cancelled_at` DATETIME DEFAULT NULL,
  `cancel_by`    VARCHAR(10) DEFAULT '' COMMENT 'buyer/seller/admin/system',
  `cancel_reason` VARCHAR(200) DEFAULT '',
  `updated_at`   DATETIME DEFAULT NULL COMMENT '最近一次状态变更时间，供数仓增量水位线使用',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_order_no` (`order_no`),
  KEY `idx_buyer` (`buyer_id`),
  KEY `idx_seller` (`seller_id`),
  KEY `idx_goods_status` (`goods_id`, `status`),
  KEY `idx_status_updated` (`status`, `updated_at`),
  KEY `idx_buyer_status_time` (`buyer_id`, `status`, `created_at`),
  KEY `idx_seller_status_time` (`seller_id`, `status`, `created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_conversation` (
  `id`         VARCHAR(64) NOT NULL COMMENT '会话ID',
  `item_id`    INT(11) NOT NULL COMMENT '关联商品',
  `buyer_id`   INT(11) NOT NULL COMMENT '买家',
  `seller_id`  INT(11) NOT NULL COMMENT '卖家',
  `created_at` DATETIME NOT NULL,
  `updated_at` DATETIME NOT NULL COMMENT '最后一条消息时间',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_pair` (`item_id`,`buyer_id`,`seller_id`),
  KEY `idx_buyer` (`buyer_id`),
  KEY `idx_seller` (`seller_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_message` (
  `id`              VARCHAR(64) NOT NULL,
  `conversation_id` VARCHAR(64) NOT NULL,
  `sender_id`       INT(11) NOT NULL COMMENT '发送者用户ID',
  `content`         VARCHAR(500) NOT NULL,
  `is_read`         TINYINT(1) NOT NULL DEFAULT 0 COMMENT '0 未读 1 已读（接收方读过）',
  `created_at`      DATETIME NOT NULL,
  PRIMARY KEY (`id`),
  KEY `idx_conv` (`conversation_id`),
  KEY `idx_created` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_announce` (
  `id`         INT(11) NOT NULL AUTO_INCREMENT,
  `title`      VARCHAR(100) NOT NULL,
  `content`    TEXT NOT NULL,
  `author_id`  INT(11) NOT NULL,
  `created_at` DATETIME NOT NULL,
  `updated_at` DATETIME NOT NULL,
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `t_shop_session` (
  `token`      VARCHAR(64) NOT NULL,
  `user_id`    INT(11) NOT NULL,
  `expires_at` DATETIME NOT NULL,
  `created_at` DATETIME NOT NULL,
  PRIMARY KEY (`token`),
  KEY `idx_session_user` (`user_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- 登录失败计数、限流桶等运维表的结构定义统一放在本文件，业务库只保留这一份。
CREATE TABLE IF NOT EXISTS `t_shop_login_fail` (
  `id`        BIGINT NOT NULL AUTO_INCREMENT COMMENT '主键',
  `ip`        VARCHAR(45) NOT NULL COMMENT '客户端 IP（IPv4/IPv6 都能装）',
  `failed_at` DATETIME NOT NULL COMMENT '失败时间',
  PRIMARY KEY (`id`),
  KEY `idx_ip_time` (`ip`,`failed_at`) COMMENT '按 IP + 时间窗计数'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='登录失败计数，多 worker 共享';

CREATE TABLE IF NOT EXISTS `t_shop_rate_limit` (
  `bucket_key`   CHAR(64) NOT NULL COMMENT 'path+IP 的 SHA256',
  `window_start` DATETIME NOT NULL COMMENT '当前窗口开始时间',
  `hits`         INT NOT NULL DEFAULT 0,
  PRIMARY KEY (`bucket_key`),
  KEY `idx_window_start` (`window_start`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='接口限流，多 worker/多实例共享';



-- ---------------------------------------------------------------------------
-- 埋点事件表（52 万行由 data/gen_events.py 生成）与退款单表（由 data/gen_refunds.py 生成）
-- 只建表不塞数：事件表 52 万行写进 SQL 会让包体积翻三倍，改用固定种子的脚本现场生成
-- ---------------------------------------------------------------------------
/*!40101 SET @saved_cs_client     = @@character_set_client */;
/*!50503 SET character_set_client = utf8mb4 */;
CREATE TABLE IF NOT EXISTS `t_shop_event` (
  `id` bigint NOT NULL AUTO_INCREMENT,
  `session_id` char(32) NOT NULL COMMENT '会话ID（前端SDK生成）',
  `user_id` int DEFAULT NULL COMMENT '用户ID，未登录为NULL',
  `event_type` varchar(16) NOT NULL COMMENT 'launch/page_view/click/exposure/error',
  `page_id` varchar(32) NOT NULL COMMENT 'home/list/detail/search/order/me',
  `page_name` varchar(32) DEFAULT NULL COMMENT '页面中文名',
  `referrer` varchar(32) DEFAULT NULL COMMENT '来源页面',
  `channel` varchar(16) DEFAULT NULL COMMENT 'direct/search/category/share/scan',
  `goods_id` int DEFAULT NULL COMMENT '商品ID（detail页）',
  `keyword` varchar(40) DEFAULT NULL COMMENT '搜索词',
  `stay_ms` int DEFAULT NULL COMMENT '本页停留毫秒',
  `device` varchar(16) DEFAULT NULL COMMENT 'ios/android/web',
  `city` varchar(20) DEFAULT NULL COMMENT '城市/校区',
  `is_new` tinyint NOT NULL DEFAULT 0 COMMENT '是否首次访问：1 新客，0 老客（导出成 common.is_new）',
  `source` varchar(16) NOT NULL DEFAULT 'web' COMMENT '数据来源：web 真实埋点 / demo 演示造数',
  `created_at` datetime NOT NULL COMMENT '客户端时间',
  PRIMARY KEY (`id`),
  KEY `idx_sess` (`session_id`),
  KEY `idx_time` (`created_at`),
  KEY `idx_user` (`user_id`),
  KEY `idx_page` (`page_id`),
  KEY `idx_time_source` (`created_at`,`source`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='前端埋点事件表（2026-06 上线）';
/*!40101 SET character_set_client = @saved_cs_client */;
/*!40101 SET @saved_cs_client     = @@character_set_client */;
/*!50503 SET character_set_client = utf8mb4 */;
CREATE TABLE IF NOT EXISTS `t_shop_refund` (
  `id` int NOT NULL AUTO_INCREMENT,
  `order_id` int NOT NULL COMMENT '订单ID',
  `buyer_id` int NOT NULL COMMENT '买家',
  `seller_id` int NOT NULL COMMENT '卖家',
  `goods_id` int NOT NULL COMMENT '商品',
  `amount` decimal(10,2) NOT NULL COMMENT '退款金额',
  `reason` varchar(40) NOT NULL COMMENT '退款原因',
  `status` varchar(16) NOT NULL COMMENT 'applying/agreed/rejected',
  `created_at` datetime NOT NULL COMMENT '申请时间',
  `finished_at` datetime DEFAULT NULL COMMENT '处理完成时间',
  PRIMARY KEY (`id`),
  KEY `idx_order` (`order_id`),
  KEY `idx_time` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='退款/退单表';
/*!40101 SET character_set_client = @saved_cs_client */;

SET FOREIGN_KEY_CHECKS=1;

-- ============================================================
-- 数仓装载租约（t_shop_dw_run）：后端「数仓 → 触发装载」的互斥与状态
--
-- 为什么是表而不是进程内锁：WEB_WORKERS>1 时每个 uvicorn 进程各有一把锁，
-- 两个人能同时点「执行」把同一批脚本跑两遍。这里用单行表做租约，
-- 抢租约是一条 UPDATE，MySQL 保证只有一个进程能改成功。
-- 只有一行（id=1）；running=1 表示有人在跑，heartbeat 每 30 秒刷新，
-- 超过 180 秒没刷新视为上一个进程已死，允许抢占。
-- lease_id 是每次抢占生成的令牌，beat/finish 必须带它，
-- 防止「租约过期被抢走后，旧进程恢复又把新任务的状态覆盖掉」。
-- 老库升级见 db/migrate_dw_run.sql（幂等，可重复执行）。
-- ============================================================
CREATE TABLE IF NOT EXISTS `t_shop_dw_run` (
  `id`          TINYINT      NOT NULL DEFAULT 1 COMMENT '固定 1：单行租约',
  `running`     TINYINT      NOT NULL DEFAULT 0 COMMENT '1=正在装载',
  `task`        VARCHAR(200) DEFAULT NULL COMMENT '正在跑的任务 id，逗号分隔',
  `started`     VARCHAR(20)  DEFAULT NULL COMMENT '开始时间 HH:MM:SS',
  `dt`          VARCHAR(10)  DEFAULT NULL COMMENT '本次装载的数据日期',
  `heartbeat`   DATETIME     DEFAULT NULL COMMENT '心跳时间，判活靠它',
  `lease_id`    CHAR(32)     DEFAULT NULL COMMENT '本次租约令牌（UUID hex）',
  `cancel_requested` TINYINT NOT NULL DEFAULT 0 COMMENT '1=管理员请求取消',
  `result_json` TEXT         COMMENT '最近一次装载结果（ok/finished/tail）',
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='数仓装载租约（单行，多进程共享）';
INSERT IGNORE INTO `t_shop_dw_run` (`id`, `running`) VALUES (1, 0);

CREATE TABLE IF NOT EXISTS `t_shop_dw_run_history` (
  `id`          BIGINT NOT NULL AUTO_INCREMENT,
  `lease_id`    CHAR(32) NOT NULL,
  `task`        VARCHAR(200) DEFAULT NULL,
  `dt`          VARCHAR(10) DEFAULT NULL,
  `status`      VARCHAR(20) NOT NULL DEFAULT 'running',
  `operator_id` BIGINT DEFAULT NULL,
  `started_at`  DATETIME NOT NULL,
  `finished_at` DATETIME DEFAULT NULL,
  `result_json` TEXT,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk_lease` (`lease_id`),
  KEY `idx_started` (`started_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='数仓装载运行历史';
