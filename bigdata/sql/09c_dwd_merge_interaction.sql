-- 09c_dwd_merge_interaction.sql  退款 / 评论 / 收藏：当日增量事实表（评论、收藏另含累积快照合并）
-- 用法: hive --hivevar dt=2026-12-13 -f 09c_dwd_merge_interaction.sql
-- 前置: 03d / 03e 已按 dt 写出累积快照基线并建好对应的 *_inc 表。
-- 输入: campus_ods 的三张增量表（JsonSerDe），本脚本内直接解析，不落中间表。
-- 说明: 退款的累积快照（9999 池 + 完成日归档）由 03d 一次装载完成，这里只产出当日增量事实；
--       评论 / 收藏没有「处理完成」这类终点状态，累积快照仍是每日全量分区：
--       *_acc = 当日基线剔除当天变更行 + 当天变更。09b 只处理订单。
-- 幂等：重复跑结果不变（基线取 03d/03e 刚写的分区，不叠加上一轮）。

-- ============================================================
-- ① 退款：只写当日增量事实
-- ============================================================
INSERT OVERWRITE TABLE campus_dwd.dwd_trade_refund_inc PARTITION (dt='${hivevar:dt}')
SELECT
  t.refund_id, t.order_id, t.buyer_id, t.seller_id, t.goods_id, t.amount, t.reason, t.status,
  t.created_at, t.finished_at,
  CAST(o.price AS DECIMAL(10,2)) AS order_price
FROM (
  SELECT
    CAST(data.id AS INT) AS refund_id,
    CAST(data.order_id AS INT) AS order_id,
    CAST(data.buyer_id AS INT) AS buyer_id,
    CAST(data.seller_id AS INT) AS seller_id,
    CAST(data.goods_id AS INT) AS goods_id,
    CAST(data.amount AS DECIMAL(10,2)) AS amount,
    data.reason AS reason,
    data.status AS status,
    data.created_at AS created_at,
    data.finished_at AS finished_at,
    `type` AS op_type,
    ts AS cdc_ts,
    ROW_NUMBER() OVER (PARTITION BY data.id ORDER BY ts DESC) AS rn
  FROM campus_ods.ods_order_refund_info_inc
  WHERE dt = '${hivevar:dt}'
    AND `type` IN ('insert','update','delete','bootstrap-insert')
    AND data.id IS NOT NULL
    AND data.id <> ''
) t
LEFT JOIN (
  SELECT order_id, price
  FROM campus_dwd.dwd_trade_order_acc
) o ON t.order_id = o.order_id
WHERE t.rn = 1 AND t.op_type <> 'delete';

-- ============================================================
-- ② 评论
-- ============================================================
INSERT OVERWRITE TABLE campus_dwd.dwd_comment_detail_inc PARTITION (dt='${hivevar:dt}')
SELECT
  t.comment_id, t.goods_id, g.title AS goods_title, g.category AS category, g.campus AS campus,
  g.seller_id, t.user_id, u.nickname AS user_nickname,
  t.parent_id, t.content, t.mentions, t.created_at, t.edited_at
FROM (
  SELECT
    CAST(data.id AS BIGINT) AS comment_id,
    CAST(data.goods_id AS BIGINT) AS goods_id,
    CAST(data.user_id AS BIGINT) AS user_id,
    data.parent_id AS parent_id,
    data.content AS content,
    data.mentions AS mentions,
    data.created_at AS created_at,
    data.edited_at AS edited_at,
    `type` AS op_type,
    ts AS cdc_ts,
    ROW_NUMBER() OVER (PARTITION BY data.id ORDER BY ts DESC) AS rn
  FROM campus_ods.ods_comment_info_inc
  WHERE dt = '${hivevar:dt}'
    AND `type` IN ('insert','update','delete','bootstrap-insert')
    AND data.id IS NOT NULL
    AND data.id <> ''
) t
LEFT JOIN campus_dim.dim_goods_full g
  ON g.goods_id = t.goods_id AND g.dt = '${hivevar:dt}'
-- 留言人昵称按留言时刻取（用户拉链区间匹配），改昵称后历史留言保留当时的昵称
LEFT JOIN campus_dim.dim_user_zip u
  ON u.user_id = t.user_id
 AND u.dt = '9999-12-31'
 AND SUBSTR(t.created_at, 1, 10) >= u.start_date
 AND SUBSTR(t.created_at, 1, 10) < u.end_date
WHERE t.rn = 1 AND t.op_type <> 'delete';

-- 评论累积快照由 03e 一次装载（昨日分区 + 当日增量），这里不再回写。

-- ============================================================
-- ③ 收藏
-- ============================================================
INSERT OVERWRITE TABLE campus_dwd.dwd_user_favorite_inc PARTITION (dt='${hivevar:dt}')
SELECT t.favorite_id, t.user_id, t.goods_id, t.created_at
FROM (
  SELECT
    CAST(data.id AS BIGINT) AS favorite_id,
    CAST(data.user_id AS BIGINT) AS user_id,
    CAST(data.goods_id AS BIGINT) AS goods_id,
    data.created_at AS created_at,
    `type` AS op_type,
    ts AS cdc_ts,
    ROW_NUMBER() OVER (PARTITION BY data.id ORDER BY ts DESC) AS rn
  FROM campus_ods.ods_favor_info_inc
  WHERE dt = '${hivevar:dt}'
    AND `type` IN ('insert','update','delete','bootstrap-insert')
    AND data.id IS NOT NULL
    AND data.id <> ''
) t
WHERE t.rn = 1 AND t.op_type <> 'delete';

-- 收藏累积快照由 03d 一次装载（昨日分区 + 当日增量），这里不再回写。

-- ============================================================
-- 自检：本步产出的三组增量条数（累积表由后续 03e/03d 装载，那里再统计）
-- ============================================================
SELECT 'refund_inc' AS t, COUNT(*) AS n FROM campus_dwd.dwd_trade_refund_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'comment_inc', COUNT(*) FROM campus_dwd.dwd_comment_detail_inc WHERE dt='${hivevar:dt}'
UNION ALL SELECT 'favor_inc', COUNT(*) FROM campus_dwd.dwd_user_favorite_inc WHERE dt='${hivevar:dt}';
