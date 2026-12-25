-- ADS 层：应用层指标，结果落 tsv + gzip（行式），供 DataX 回流 MySQL 给大屏读
-- 交易类指标一律从 DWS 汇总，避免与业务库口径打架
-- 分层：ADS 只读 DWD / DWS / DIM，不直连 campus_ods.*。
--   商品状态（在售 / 已售 / 总数 / 类目分布）读 DWS：
--     campus_dws.dws_trade_goods_status_1d   全站 1 行
--     campus_dws.dws_trade_goods_category_1d 类目粒度
--   链路：ODS → DWD（03d 的 dwd_trade_goods_snapshot_inc）→ DWS → ADS。
-- 分层库：ODS→campus_ods，DIM→campus_dim，DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）

set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;


CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_goods_category_1d (
  category         STRING             COMMENT '商品类目',
  on_sale_cnt      INT                COMMENT '在售商品数',
  sold_cnt         INT                COMMENT '已售商品数',
  deal_cnt         INT                COMMENT '成交数',
  gmv              DECIMAL(20,2)      COMMENT '成交金额',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_goods_category_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

-- 商品侧与订单侧 FULL OUTER JOIN：商品被删除后，订单仍要保留在类目汇总里，
-- 否则「概览成交数 = 类目成交数之和」会少掉孤儿订单。空类目统一归入 unknown。
INSERT OVERWRITE TABLE campus_ads.ads_goods_category_1d
-- 类目名从 dim_category 取：源库类目编码与名称都能对上，COALESCE 兜底保留原值，
-- 这样 dim_category 有了真实下游，类目展示也不再依赖商品表里的冗余字段。
SELECT COALESCE(dc.cat_name, u.category) AS category,
       u.on_sale_cnt, u.sold_cnt, u.deal_cnt, u.gmv, '${dt}' AS dt
FROM (
SELECT COALESCE(g.category, d.category, 'unknown') AS category,
       COALESCE(g.on_sale_cnt, 0)                    AS on_sale_cnt,
       COALESCE(g.sold_cnt, 0)                       AS sold_cnt,
       COALESCE(d.deal_cnt, 0)                       AS deal_cnt,
       CAST(COALESCE(d.gmv, 0) AS DECIMAL(20,2))     AS gmv
FROM (
  SELECT COALESCE(category, 'unknown') AS category, on_sale_cnt, sold_cnt
  FROM campus_dws.dws_trade_goods_category_1d
  WHERE dt='${dt}'
) g
FULL OUTER JOIN (
  SELECT COALESCE(category, 'unknown') AS category,
         SUM(is_deal) AS deal_cnt,
         SUM(IF(is_deal=1, price, 0)) AS gmv
  FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
  GROUP BY COALESCE(category, 'unknown')
) d ON g.category = d.category
) u
LEFT JOIN campus_dim.dim_category dc
       ON (dc.cat_key = u.category OR dc.cat_name = u.category) AND dc.dt = '${dt}';

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_campus_trade_1d (
  campus           STRING             COMMENT '校区',
  deal_cnt         INT                COMMENT '成交数',
  gmv              DECIMAL(20,2)      COMMENT '成交金额',
  buyer_cnt        INT                COMMENT '买家数',
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED
  FIELDS TERMINATED BY '\t'
  NULL DEFINED AS '\N'
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_campus_trade_1d'
TBLPROPERTIES (
  'compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec'
);

INSERT OVERWRITE TABLE campus_ads.ads_campus_trade_1d
-- 校区名从 dim_campus 取，与维度表的标准枚举对齐（校外周边 / 东南西北校区），
-- COALESCE 兜底：出现维度里没有的校区名时仍保留原值，不会丢行。
SELECT COALESCE(dc.campus_name, u.campus) AS campus,
       u.deal_cnt, u.gmv, u.buyer_cnt, '${dt}' AS dt
FROM (
SELECT campus, deal_cnt, gmv, buyer_cnt FROM campus_dws.dws_trade_campus_order_1d WHERE dt='${dt}'
) u
LEFT JOIN campus_dim.dim_campus dc
       ON dc.campus_name = u.campus AND dc.dt = '${dt}';

SELECT * FROM campus_ads.ads_goods_category_1d WHERE dt='${dt}' ORDER BY gmv DESC;
SELECT * FROM campus_ads.ads_campus_trade_1d WHERE dt='${dt}' ORDER BY gmv DESC;
