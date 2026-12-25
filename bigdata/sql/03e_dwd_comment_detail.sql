-- DWD：留言明细宽表（留言 × 商品 × 用户）
-- ODS 层只有裸字段，留言要能按商品分类、校区、卖家维度分析，必须先补维度。
-- 留言表 14,560 条（主留言 11,234 + 回复 3,326）、覆盖 5,953 个商品、1,998 个用户，是站内互动最密的一路数据。
-- 分层库：DWD→campus_dwd

CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_comment_detail_acc (
  comment_id       BIGINT           COMMENT '评论ID',
  goods_id         BIGINT           COMMENT '商品ID',
  goods_title      STRING           COMMENT '商品标题',
  category         STRING           COMMENT '商品类目',
  campus           STRING           COMMENT '校区',
  seller_id        BIGINT           COMMENT '卖家ID',
  user_id          BIGINT           COMMENT '用户ID',
  user_nickname    STRING           COMMENT '用户昵称',
  parent_id        STRING           COMMENT '父评论ID',
  content          STRING           COMMENT '评论内容',
  mentions         STRING           COMMENT '提及用户',
  created_at       STRING           COMMENT '创建时间',
  edited_at        STRING           COMMENT '编辑时间'
) COMMENT '互动域商品评论明细事实表'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_comment_detail_acc'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 当日全量 = 昨日宽表分区 + 当日增量（留言无终点状态，按每日全量保留，可回溯）
INSERT OVERWRITE TABLE campus_dwd.dwd_comment_detail_acc PARTITION (dt = '${dt}')
SELECT g.comment_id, g.goods_id, g.goods_title, g.category, g.campus, g.seller_id, g.user_id,
       g.user_nickname, g.parent_id, g.content, g.mentions, g.created_at, g.edited_at
FROM (
  SELECT u.*,
         ROW_NUMBER() OVER (PARTITION BY u.comment_id ORDER BY u.pri, u.ts DESC) AS rn
  FROM (
    SELECT comment_id, goods_id, goods_title, category, campus, seller_id, user_id,
           user_nickname, parent_id, content, mentions, created_at, edited_at,
           2 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_dwd.dwd_comment_detail_acc
    WHERE dt = DATE_FORMAT(DATE_SUB('${dt}', 1), 'yyyy-MM-dd')
    UNION ALL
    -- 当日增量改读 DWD 明细（09c 已解析 ODS 并补好商品/用户字段），不再回到 ODS 解 struct + 连维表
    SELECT comment_id, goods_id, goods_title, category, campus, seller_id, user_id,
           user_nickname, parent_id, content, mentions, created_at, edited_at,
           1 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_dwd.dwd_comment_detail_inc
    WHERE dt = '${dt}'
    UNION ALL
    -- 首日初始化：昨日累积分区还不存在时，用 ODS 当日留言增量建首版基数，
    -- 之后每天在此基础上叠加增量。已有昨日分区时 c.n > 0，本段被 CROSS JOIN 过滤为空。
    -- 数据源用 ods_comment_info_inc（不是 ods_comment_full）：后者是 bootstrap 的临时表，跑完即删。
    SELECT CAST(f.data.id AS BIGINT) AS comment_id,
           CAST(f.data.goods_id AS BIGINT) AS goods_id,
           g.title AS goods_title, g.category, g.campus,
           CAST(g.seller_id AS BIGINT) AS seller_id,
           CAST(f.data.user_id AS BIGINT) AS user_id, uz.nickname AS user_nickname,
           f.data.parent_id, f.data.content, f.data.mentions,
           f.data.created_at, f.data.edited_at,
           3 AS pri, CAST(NULL AS BIGINT) AS ts
    FROM campus_ods.ods_comment_info_inc f
    LEFT JOIN campus_dim.dim_goods_full g
           ON g.goods_id = CAST(f.data.goods_id AS BIGINT) AND g.dt = '${dt}'
    LEFT JOIN campus_dim.dim_user_zip uz
           ON uz.user_id = CAST(f.data.user_id AS BIGINT)
          AND uz.dt = '9999-12-31'
          AND SUBSTR(f.data.created_at, 1, 10) >= uz.start_date
          AND SUBSTR(f.data.created_at, 1, 10) < uz.end_date
    CROSS JOIN (
      SELECT COUNT(*) AS n FROM campus_dwd.dwd_comment_detail_acc
      WHERE dt = DATE_FORMAT(DATE_SUB('${dt}', 1), 'yyyy-MM-dd')
    ) c
    WHERE f.dt = '${dt}' AND f.`type` <> 'delete' AND c.n = 0
  ) u
) g
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS BIGINT) AS comment_id
  FROM campus_ods.ods_comment_info_inc
  WHERE dt = '${dt}' AND `type` = 'delete'
) d ON g.comment_id = d.comment_id
WHERE g.rn = 1 AND d.comment_id IS NULL;

-- 当日增量事实表：只放当天新增/编辑的评论（09c 写入）
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dwd.dwd_comment_detail_inc (
  comment_id       BIGINT           COMMENT '评论ID',
  goods_id         BIGINT           COMMENT '商品ID',
  goods_title      STRING           COMMENT '商品标题',
  category         STRING           COMMENT '商品类目',
  campus           STRING           COMMENT '校区',
  seller_id        BIGINT           COMMENT '卖家ID',
  user_id          BIGINT           COMMENT '用户ID',
  user_nickname    STRING           COMMENT '用户昵称',
  parent_id        STRING           COMMENT '父评论ID',
  content          STRING           COMMENT '评论内容',
  mentions         STRING           COMMENT '提及用户',
  created_at       STRING           COMMENT '创建时间',
  edited_at        STRING           COMMENT '编辑时间'
) COMMENT '互动域评论增量事实表（只含当天新增/编辑的评论）'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dwd/dwd_comment_detail_inc'
TBLPROPERTIES ('orc.compress' = 'snappy');
