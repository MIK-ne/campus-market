-- ADS：商品互动两张指标表（留言热度、收藏转化）
-- 这两张表回答两个产品问题：
--   1）哪些商品被问得最多 —— 反映「描述不清 / 价格犹豫」，可反哺详情页提示卖家补图补描述
--   2）收藏了却没成交的有多少 —— 收藏 7066 次覆盖 2954 个商品，是转化池的主要来源
-- 分层库：ADS→campus_ads
--
-- 数据来源（ADS 只读 DWD / DWS / DIM，不直连 ODS）：
--   收藏数/收藏人数 → campus_dws.dws_user_favorite_goods_1d（DWS 商品粒度汇总）
--   已售数        → campus_dwd.dwd_trade_order_acc（DWD 订单明细，is_deal=1）
--   商品标题/类目 → campus_dim.dim_goods_full（DIM 维度表）
-- 链路：ODS → DWD → DWS → ADS。

-- 1. 商品留言热度
set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_goods_comment_rank_1d (
  goods_id         BIGINT           COMMENT '商品ID',
  goods_title      STRING           COMMENT '商品标题',
  category         STRING           COMMENT '商品类目',
  campus           STRING           COMMENT '校区',
  comment_cnt      BIGINT           COMMENT '评论数',
  commenter_cnt    BIGINT           COMMENT '评论人数',
  avg_content_len  DECIMAL(10,1)    COMMENT '平均评论字数',
  first_comment    STRING           COMMENT '首评时间',
  last_comment     STRING           COMMENT '末评时间',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_goods_comment_rank_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_goods_comment_rank_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT
  goods_id,
  MAX(goods_title),
  MAX(category),
  MAX(campus),
  COUNT(*)                              AS comment_cnt,
  COUNT(DISTINCT user_id)               AS commenter_cnt,
  ROUND(AVG(LENGTH(content)), 1)        AS avg_content_len,
  MIN(created_at)                       AS first_comment,
  MAX(created_at)                       AS last_comment
FROM campus_dwd.dwd_comment_detail_acc
WHERE dt = '${dt}'
GROUP BY goods_id
) u;

-- 2. 商品收藏转化（口径：每 N 次收藏带来多少笔已完成订单）
CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_goods_favorite_conv_1d (
  goods_id         BIGINT           COMMENT '商品ID',
  goods_title      STRING           COMMENT '商品标题',
  category         STRING           COMMENT '商品类目',
  fav_cnt          BIGINT           COMMENT '收藏数',
  fav_user_cnt     BIGINT           COMMENT '收藏人数',
  sold_cnt         BIGINT           COMMENT '已售数',
  conv_rate        DECIMAL(10,4)    COMMENT '收藏转化率',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_goods_favorite_conv_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 口径：每 N 次收藏带来多少笔已完成订单。
-- 必须先把「收藏」和「成交」各自按 goods_id 聚合到一行，再做 JOIN；
-- 直接 LEFT JOIN 会让 10 次收藏 × 3 笔订单膨胀成 30 行，fav_cnt 被放大、转化率必然算错。
-- 数据来源：收藏侧读 DWS 汇总（dws_user_favorite_goods_1d），
-- 成交侧读 DWD 订单明细（is_deal=1，与全链路成交口径一致），
-- 标题/类目读 DIM 维度表（dim_goods_full），不直连 ODS。
INSERT OVERWRITE TABLE campus_ads.ads_goods_favorite_conv_1d
SELECT u.*, '${dt}' AS dt
FROM (
SELECT
  s.goods_id,
  s.goods_title,
  s.category,
  s.fav_cnt,
  s.fav_user_cnt,
  COALESCE(o.sold_cnt, 0)                       AS sold_cnt,
  CASE WHEN s.fav_cnt = 0 THEN CAST(0 AS DECIMAL(10,4))
       ELSE CAST(ROUND(COALESCE(o.sold_cnt, 0) / s.fav_cnt, 4) AS DECIMAL(10,4))
  END                                           AS conv_rate
FROM (
  SELECT f.goods_id,
         MAX(g.title)                           AS goods_title,
         MAX(g.category)                        AS category,
         MAX(f.fav_cnt)                         AS fav_cnt,
         MAX(f.fav_user_cnt)                    AS fav_user_cnt
  FROM campus_dws.dws_user_favorite_goods_1d f
  LEFT JOIN campus_dim.dim_goods_full g
         ON CAST(f.goods_id AS STRING) = g.goods_id AND g.dt = '${dt}'
  WHERE f.dt = '${dt}'
  GROUP BY f.goods_id
) s
LEFT JOIN (
  SELECT goods_id, COUNT(*) AS sold_cnt
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  WHERE acc.is_deal = 1
  GROUP BY acc.goods_id
) o ON s.goods_id = o.goods_id
) u;

-- 3. 校验输出
SELECT 'comment_rank' AS t, COUNT(*) AS n FROM campus_ads.ads_goods_comment_rank_1d WHERE dt = '${dt}'
UNION ALL
SELECT 'favorite_conv', COUNT(*) FROM campus_ads.ads_goods_favorite_conv_1d WHERE dt = '${dt}';
