-- 同步策略第四类：新增及变化表
--
-- 前几类本项目已有：
--   累积快照     dwd_trade_order_acc / dwd_trade_refund_acc（9999 池 + 完成日归档）
-- 缺的是「新增及变化」：既要知道今天新增了哪些商品，也要知道哪些商品被改过。
--
-- 做法：商品是每日全量，拿今日分区与昨日分区对比。
--   今日有、昨日无                     → new
--   两日都有但描述/价格/状态有差异      → changed
--   昨日有、今日无                     → deleted
--   两日完全一致                       → 不入表
-- 比对用 CONCAT_WS 把参与判断的列拼成一串再整体比较，避免写一长串 OR。
-- 昨日分区不存在时（首次入仓），prev 侧为空，当天所有商品都记为 new。
--
-- 价值：下游只需对 new + changed 的 id 重算，不必每天把 1.3 万条全量重跑一遍。

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_goods_change_inc (
  goods_id         INT              COMMENT '商品ID',
  change_type      STRING           COMMENT '变更类型：new 新增，changed 有改动，deleted 已下架'
) COMMENT '商品域变更明细事实表（新增/变更/下架）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_goods_change_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dwd.dwd_goods_change_inc PARTITION (dt='${dt}')
SELECT t.goods_id,
       CASE WHEN t.prev_sign IS NULL THEN 'new'
            WHEN t.curr_sign IS NULL THEN 'deleted'
            ELSE 'changed' END AS change_type
FROM (
  SELECT COALESCE(c.id, p.id) AS goods_id,
         p.sign AS prev_sign,
         c.sign AS curr_sign
  FROM (
    SELECT id,
           -- price / origin_price 是 decimal，CONCAT_WS 只收 string，必须显式转
           CONCAT_WS('|', title, CAST(price AS STRING), CAST(origin_price AS STRING),
                     category, condition_name, campus, shelf, trade_status, audit_status) AS sign
    FROM campus_ods.ods_goods_full
    WHERE dt = '${dt}'
  ) c
  FULL OUTER JOIN (
    SELECT id,
           -- price / origin_price 是 decimal，CONCAT_WS 只收 string，必须显式转
           CONCAT_WS('|', title, CAST(price AS STRING), CAST(origin_price AS STRING),
                     category, condition_name, campus, shelf, trade_status, audit_status) AS sign
    FROM campus_ods.ods_goods_full
    WHERE dt = DATE_FORMAT(DATE_SUB('${dt}', 1), 'yyyy-MM-dd')
  ) p
  ON c.id = p.id
) t
-- 两日都在且完全一致的不进表
WHERE NOT (t.prev_sign IS NOT NULL AND t.curr_sign IS NOT NULL AND t.prev_sign = t.curr_sign);

-- 校验：三类各多少条，new + changed 就是下游要重算的集合
SELECT change_type, COUNT(*) AS cnt
FROM campus_dwd.dwd_goods_change_inc
WHERE dt='${dt}'
GROUP BY change_type;
