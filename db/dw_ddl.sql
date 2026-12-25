-- ============================================================
-- 报表库 campus_market_dw 建表（Hive ADS 回流落地的目标库）
-- 与 db/business.sql 一样是幂等 DDL：线上直接执行即可，已存在的表跳过。
--
-- 设计说明：
-- 1. dt 允许 NULL。Hive 侧 dt 是表的末列、随数据一起导出，作业按列序整行写入，
--    正常不会出现空值；保留 NULL 只是兼容旧库与手工补数，
--    sql_mode 带 STRICT_TRANS_TABLES 时也不会因为缺这一列报 1364。
-- 2. 因此 dt 不能做主键（MySQL 主键列不允许 NULL），改用普通索引 idx_dt。
--    这批表是「每次 truncate 后整表重灌」的语义，唯一性由全量替换保证，不需要主键约束。
-- ============================================================

CREATE TABLE IF NOT EXISTS `dw_etl_log` (
  `id` int NOT NULL AUTO_INCREMENT COMMENT '日志ID',
  `job_name` varchar(50) COMMENT '任务名',
  `layer` varchar(10) COMMENT '层次 ODS/DIM/DWD/DWS/DWT/ADS',
  `row_count` int COMMENT '处理行数',
  `status` varchar(10) COMMENT 'SUCCESS/FAIL',
  `message` varchar(255) COMMENT '说明',
  `start_time` datetime COMMENT '开始时间',
  `end_time` datetime COMMENT '结束时间',
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ETL分层调度日志';
CREATE TABLE IF NOT EXISTS `dw_export_log` (
  `id` bigint NOT NULL AUTO_INCREMENT COMMENT '日志ID',
  `job_name` varchar(80) NOT NULL COMMENT 'DataX 作业文件名',
  `table_name` varchar(80) NOT NULL COMMENT '目标报表表名',
  `dt` char(10) NOT NULL COMMENT '数据日期',
  `row_count` int NOT NULL DEFAULT '0' COMMENT '写入行数',
  `seconds` int NOT NULL DEFAULT '0' COMMENT '作业耗时（秒）',
  `status` varchar(12) NOT NULL COMMENT 'OK/FAILED/EMPTY',
  `finished_at` datetime NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '完成时间',
  PRIMARY KEY (`id`),
  KEY `idx_finished` (`finished_at`),
  KEY `idx_dt` (`dt`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DataX 回流作业执行日志';
CREATE TABLE IF NOT EXISTS `dw_watermark` (
  `table_name` varchar(40) NOT NULL COMMENT 'ODS 增量表名',
  `ts_field` varchar(40) NOT NULL COMMENT '水位依据的业务时间字段',
  `last_ts` datetime NOT NULL COMMENT '已装载到的最大业务时间',
  `last_rows` int DEFAULT '0' COMMENT '上次抽取行数',
  `update_time` datetime COMMENT '水位更新时间',
  PRIMARY KEY (`table_name`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='增量抽取水位（ODS 增量表）';
CREATE TABLE IF NOT EXISTS `etl_check` (
  `id` int NOT NULL AUTO_INCREMENT COMMENT '记录ID',
  `check_name` varchar(40) COMMENT '校验项：主键唯一/金额非负/时间不倒挂/日行数波动',
  `layer` varchar(10) COMMENT 'ODS/DWD',
  `dimension` varchar(16) COMMENT '质量维度：完整性/唯一性/一致性/及时性/有效性/准确性',
  `table_name` varchar(40) COMMENT '被校验表',
  `checked_rows` int COMMENT '检查行数',
  `bad_rows` int COMMENT '异常行数',
  `threshold` varchar(40) COMMENT '阈值说明',
  `status` varchar(10) COMMENT 'PASS/WARN/FAIL',
  `message` varchar(255) COMMENT '结果说明',
  `check_time` datetime COMMENT '校验时间',
  PRIMARY KEY (`id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ETL数据质量校验结果';
CREATE TABLE IF NOT EXISTS `ads_campus_trade_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `campus` varchar(32) NOT NULL,
  `deal_cnt` int,
  `gmv` decimal(20,2),
  `buyer_cnt` int,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `campus`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='';
CREATE TABLE IF NOT EXISTS `ads_dashboard_rules` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `k` varchar(64) NOT NULL,
  `v` varchar(64),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `k`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 规律实测值';
CREATE TABLE IF NOT EXISTS `ads_dq_rule_result` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `rule_id` varchar(8) NOT NULL,
  `rule_name` varchar(64),
  `layer` varchar(8),
  `table_name` varchar(64),
  `total_cnt` bigint,
  `fail_cnt` bigint,
  `status` varchar(8),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `rule_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 数据质量校验结果';
CREATE TABLE IF NOT EXISTS `ads_dq_rule_daily_export` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `rule_id` varchar(8) NOT NULL,
  `rule_name` varchar(64),
  `layer` varchar(8),
  `table_name` varchar(64),
  `total_cnt` bigint,
  `fail_cnt` bigint,
  `status` varchar(8),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `rule_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 日粒度质量校验（30 天趋势）';
CREATE TABLE IF NOT EXISTS `ads_funnel_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `step_no` int NOT NULL,
  `step_name` varchar(32),
  `user_cnt` int,
  `event_cnt` int,
  `conv_rate` decimal(10,4),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `step_no`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 转化漏斗';
CREATE TABLE IF NOT EXISTS `ads_goods_category_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `category` varchar(32) NOT NULL,
  `on_sale_cnt` int,
  `sold_cnt` int,
  `deal_cnt` int,
  `gmv` decimal(20,2),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `category`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='';
CREATE TABLE IF NOT EXISTS `ads_goods_comment_rank_1d` (
  `goods_id` bigint,
  `goods_title` varchar(255),
  `category` varchar(64),
  `campus` varchar(64),
  `comment_cnt` int,
  `commenter_cnt` int,
  `avg_content_len` decimal(10,1),
  `first_comment` varchar(32),
  `last_comment` varchar(32),
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `goods_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='';
CREATE TABLE IF NOT EXISTS `ads_goods_cycle_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `category` varchar(32) NOT NULL,
  `avg_days` decimal(10,2),
  `deal_cnt` int,
  `bucket` varchar(16),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `bucket`, `category`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 商品周转';
CREATE TABLE IF NOT EXISTS `ads_goods_favorite_conv_1d` (
  `goods_id` bigint,
  `goods_title` varchar(255),
  `category` varchar(64),
  `fav_cnt` int,
  `fav_user_cnt` int,
  `sold_cnt` int,
  `conv_rate` decimal(10,4),
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `goods_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='';
CREATE TABLE IF NOT EXISTS `ads_monthly_order` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `month` varchar(7) NOT NULL,
  `orders` int,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `month`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 月度下单';
CREATE TABLE IF NOT EXISTS `ads_order_trend_7d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `stat_date` date NOT NULL,
  `label` varchar(8),
  `order_cnt` int,
  `done_cnt` int,
  `gmv` decimal(14,2),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`,`stat_date`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 近 7 日订单趋势';
CREATE TABLE IF NOT EXISTS `ads_refund_analysis_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `refund_cnt` int,
  `refund_amt` decimal(14,2),
  `agreed_cnt` int,
  `agreed_amt` decimal(14,2),
  `refund_rate` decimal(10,4) COMMENT '退款率（退款单数/下单数）',
  `full_cnt` int,
  `avg_handle_hours` decimal(10,2),
  `top_reason` varchar(64),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 退款总览';
CREATE TABLE IF NOT EXISTS `ads_refund_reason_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `reason` varchar(64) NOT NULL,
  `cnt` int,
  `amount` decimal(14,2),
  `share` decimal(10,4),
  `agree_rate` decimal(10,4),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `reason`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 退款原因';
CREATE TABLE IF NOT EXISTS `ads_seller_rank_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `rank_no` int NOT NULL,
  `user_id` int,
  `nickname` varchar(64),
  `sold_cnt` int,
  `income` decimal(14,2),
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `rank_no`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 卖家排行 Top10';
CREATE TABLE IF NOT EXISTS `ads_trade_campus_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `campus` varchar(32) NOT NULL,
  `goods_count` int,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `campus`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hive-ADS 校区商品分布';


-- ------------------------------------------------------------
-- 以下 10 张为流量域与用户域回流表，此前遗漏于本脚本（线上库已存在，
-- 但全新部署执行本脚本会缺表，DataX 写入报 1146），按线上实际结构补齐。
-- ------------------------------------------------------------

CREATE TABLE IF NOT EXISTS `ads_trade_overview_ext_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `order_cnt` int DEFAULT NULL,
  `deal_cnt` int DEFAULT NULL,
  `gmv` decimal(14,2) DEFAULT NULL,
  `avg_price` decimal(10,2) DEFAULT NULL,
  `on_sale_cnt` int DEFAULT NULL,
  `sold_cnt` int DEFAULT NULL,
  `user_cnt` int DEFAULT NULL,
  `goods_cnt` int DEFAULT NULL,
  `refund_cnt` int DEFAULT NULL,
  `refund_amt` decimal(14,2) DEFAULT NULL,
  `net_income` decimal(14,2) DEFAULT NULL,
  `refund_rate` decimal(10,4) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 交易总览扩展（12 个 KPI）';

CREATE TABLE IF NOT EXISTS `ads_traffic_channel_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `channel` varchar(32) NOT NULL,
  `pv` int DEFAULT NULL,
  `uv` int DEFAULT NULL,
  `session_cnt` int DEFAULT NULL,
  `jump_rate` decimal(10,2) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `channel`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `ads_traffic_daily_30d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `stat_date` date NOT NULL,
  `pv` int DEFAULT NULL,
  `uv` int DEFAULT NULL,
  `session_cnt` int DEFAULT NULL,
  `jump_rate` decimal(10,2) DEFAULT NULL,
  `pages_per_session` decimal(10,2) DEFAULT NULL,
  `avg_page_sec` decimal(10,2) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `stat_date`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 30 天日粒度流量';

CREATE TABLE IF NOT EXISTS `ads_traffic_device_top_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `rank_no` int NOT NULL,
  `brand` varchar(32) DEFAULT NULL,
  `model` varchar(48) DEFAULT NULL,
  `os` varchar(32) DEFAULT NULL,
  `pv` int DEFAULT NULL,
  `uv` int DEFAULT NULL,
  `pv_ratio` decimal(10,4) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `rank_no`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 机型 Top10';

CREATE TABLE IF NOT EXISTS `ads_traffic_overview_export_30d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `pv` int DEFAULT NULL,
  `uv` int DEFAULT NULL,
  `session_cnt` int DEFAULT NULL,
  `jump_rate` decimal(10,2) DEFAULT NULL,
  `pages_per_session` decimal(10,2) DEFAULT NULL,
  `avg_page_sec` decimal(10,2) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  `stat_days` int DEFAULT '1',
  `from_dt` date DEFAULT NULL,
  `to_dt` date DEFAULT NULL,
  PRIMARY KEY (`dt`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `ads_traffic_page_top_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `page_id` varchar(32) NOT NULL,
  `pv` int DEFAULT NULL,
  `uv` int DEFAULT NULL,
  `avg_duration` decimal(10,2) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `page_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci;

CREATE TABLE IF NOT EXISTS `ads_traffic_path_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `path` varchar(200) NOT NULL,
  `session_cnt` int DEFAULT NULL,
  `user_cnt` int DEFAULT NULL,
  `conv_cnt` int DEFAULT NULL,
  `conv_rate` decimal(10,4) DEFAULT NULL,
  `avg_pages` decimal(10,2) DEFAULT NULL,
  `path_share` decimal(10,4) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `path`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 会话路径 Top20';

CREATE TABLE IF NOT EXISTS `ads_traffic_start_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `channel` varchar(32) NOT NULL,
  `entry` varchar(16) NOT NULL,
  `starts` int DEFAULT NULL,
  `users` int DEFAULT NULL,
  `devices` int DEFAULT NULL,
  `avg_loading_ms` int DEFAULT NULL,
  `ad_starts` int DEFAULT NULL,
  `err_starts` int DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `channel`, `entry`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-DWS 启动日志（渠道×入口）';

CREATE TABLE IF NOT EXISTS `ads_user_repurchase_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `window_days` int NOT NULL,
  `buyer_cnt` int DEFAULT NULL,
  `repeat_cnt` int DEFAULT NULL,
  `repurchase_rate` decimal(10,4) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `window_days`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 复购率';
CREATE TABLE IF NOT EXISTS `ads_user_repurchase_monthly` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `month` varchar(7) NOT NULL COMMENT '自然月 yyyy-MM',
  `buyer_cnt` int NOT NULL DEFAULT 0,
  `repeat_cnt` int NOT NULL DEFAULT 0,
  `repurchase_rate` decimal(10,4) NOT NULL DEFAULT 0.0000,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `month`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 月度复购';

CREATE TABLE IF NOT EXISTS `ads_user_retention_1d` (
  `dt` date NOT NULL COMMENT '统计日期（Hive 侧末列，随数据一起导出）',
  `cohort_month` varchar(7) NOT NULL,
  `cohort_users` int DEFAULT NULL,
  `retained_users` int DEFAULT NULL,
  `retention_rate` decimal(10,4) DEFAULT NULL,
  `synced_at` datetime DEFAULT NULL COMMENT '本机同步时间（DataX 写完补 now()）',
  PRIMARY KEY (`dt`, `cohort_month`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci COMMENT='Hive-ADS 用户留存';
