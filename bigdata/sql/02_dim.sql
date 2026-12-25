-- DIM 层：维度表
-- 规范：EXTERNAL + ORC + snappy，主键一律 STRING，每列带 COMMENT
--
-- 建模范式：维度表只放「相对稳定、用于描述」的属性。
-- 价格是度量，上下架/交易/审核状态是随时间变化的快照，两者都不属于维度——
-- 商品维度不含价格与库存：库存与销量都在 DWS/DWD 事实侧。
-- 因此 price / shelf / trade_status / audit_status 的位置是：
--   价格与状态 → campus_ods.ods_goods_full（每日全量快照，15 个字段都在）
--   变更识别   → 对比今日与昨日全量分区（03c），不依赖维表
--
-- 商品与类目读 ODS 的每日全量分区（ods_goods_full / ods_catelog_full）。
-- 用户有两份：本表是当日快照（直接取 ods_user_full 当日全量），
-- 历史属性在 02b 的 dim_user_zip 拉链里，订单按下单时刻取属性走那张。

CREATE DATABASE IF NOT EXISTS campus_dim COMMENT 'DIM 层：描述性维度';

-- ============================================================
-- 商品维度：只保留描述属性
-- （五张 DIM 表统一 EXTERNAL + IF NOT EXISTS + dt 分区，不 DROP，避免丢历史分区）
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dim.dim_goods_full (
  goods_id       STRING COMMENT '商品ID',
  title          STRING COMMENT '商品标题',
  category       STRING COMMENT '类目编码，关联 dim_category.cat_key',
  condition_name STRING COMMENT '成色描述',
  campus         STRING COMMENT '所在校区，关联 dim_campus.campus_name',
  seller_id      STRING COMMENT '卖家用户ID',
  created_at     STRING COMMENT '发布时间'
) COMMENT '商品维度表：只存描述性属性，价格与状态不进维表'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dim/dim_goods_full'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 商品：源库每日全量 → 只保留描述性属性，落当日分区
INSERT OVERWRITE TABLE campus_dim.dim_goods_full PARTITION (dt='${dt}')
SELECT CAST(g.id AS STRING)        AS goods_id,
       g.title,
       g.category,
       g.condition_name,
       g.campus,
       CAST(g.seller_id AS STRING) AS seller_id,
       g.created_at
FROM campus_ods.ods_goods_full g
WHERE g.dt = '${dt}';

-- ============================================================
-- 类目维度：补齐星型模型里缺的类目维
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dim.dim_category (
  cat_key     STRING COMMENT '类目编码',
  cat_name    STRING COMMENT '类目名称',
  emoji       STRING COMMENT '类目图标',
  status      STRING COMMENT '类目状态：0 启用，1 停用',
  category_id STRING COMMENT '源库类目ID'
) COMMENT '商品类目维度表'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dim/dim_category'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 类目：源库每日全量（7 行），直接落当日分区
INSERT OVERWRITE TABLE campus_dim.dim_category PARTITION (dt='${dt}')
SELECT c.cat_key,
       c.name,
       c.emoji,
       c.status,
       c.id AS category_id
FROM campus_ods.ods_catelog_full c
WHERE c.dt = '${dt}';

-- ============================================================
-- 校区维度：源库里校区只是商品/用户表上的一个字符串枚举，没有独立表，
-- 这里按枚举固定生成 5 行。
-- 虽然内容不变，仍按 dt 分区：五张 DIM 表的分区键必须一致，
-- 下游 JOIN 统一写 ON ... AND d.dt='${dt}'，少一张分区表就得多写一套分支逻辑。
-- 首次从旧的非分区表切过来要手工 DROP 一次（IF NOT EXISTS 不会重建已存在的表）。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dim.dim_campus (
  campus_id   STRING COMMENT '校区序号',
  campus_name STRING COMMENT '校区名称',
  is_inside   STRING COMMENT '是否校内：1 校内，0 校外周边'
) COMMENT '校区维度表：5 个固定枚举，按天全量覆盖'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dim/dim_campus'
TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dim.dim_campus PARTITION (dt='${dt}')
SELECT CAST(pos AS STRING)                       AS campus_id,
       campus_name,
       IF(campus_name = '校外周边', '0', '1')     AS is_inside
FROM (
  SELECT pos, campus_name
  FROM (SELECT 1) x
  LATERAL VIEW posexplode(split('北校区,南校区,东校区,西校区,校外周边', ',')) t AS pos, campus_name
) y;

-- ============================================================
-- 用户维度：注册信息不会回改，用 full 不用拉链表；
-- power 是权限等级（0 普通 / 90 管理员），属于稳定的用户属性，保留。
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dim.dim_user_full (
  user_id    STRING COMMENT '用户ID',
  nickname   STRING COMMENT '昵称',
  college    STRING COMMENT '学院',
  campus     STRING COMMENT '所在校区，关联 dim_campus.campus_name',
  power      STRING COMMENT '权限等级：0 普通用户，90 管理员',
  status     STRING COMMENT '账号状态：active / frozen',
  created_at STRING COMMENT '注册时间'
) COMMENT '用户维度表：当日快照，用于用户总数与昵称展示；需要历史属性时走 dim_user_zip 拉链'
PARTITIONED BY (dt STRING COMMENT '分区日期')
STORED AS ORC
LOCATION '/campus/dim/dim_user_full'
TBLPROPERTIES ('orc.compress' = 'snappy');

-- 用户维度当日快照：源库 t_shop_user 经 CDC 落 ods_user_inc（JSON 增量表），
-- 这里取当日分区的 data 结构体解出属性，与 dim_goods / dim_category 同一「当日快照」口径。
-- 为什么不再读 ods_user_full：那张表是 00_ods_bootstrap 首日一次性装载用的临时表，
-- 脚本第 ⑦ 步装载完就 DROP，本表若依赖它，bootstrap 跑完之后每天都会 "Table not found"。
-- 不再用「昨日分区 + 当日增量」合并：那套写法只有在 binlog 增量稳定产出时成立，
-- 一旦某天 CDC 增量缺席、昨日分区又不存在，整张表会算出 0 行（前端「注册用户」直接变 0）；
-- 用户属性的历史变化交给拉链表 dim_user_zip，full 表只保证「当日快照」语义。
INSERT OVERWRITE TABLE campus_dim.dim_user_full PARTITION (dt='${dt}')
SELECT CAST(u.data.id AS STRING)    AS user_id,
       u.data.nickname,
       u.data.college,
       u.data.campus,
       CAST(u.data.power AS STRING) AS power,
       u.data.status,
       u.data.created_at
FROM campus_ods.ods_user_inc u
WHERE u.dt = '${dt}'
  AND u.type <> 'delete';


SELECT 'dim_goods' AS t, COUNT(*) AS n FROM campus_dim.dim_goods_full WHERE dt='${dt}'
UNION ALL SELECT 'dim_category', COUNT(*) FROM campus_dim.dim_category WHERE dt='${dt}'
UNION ALL SELECT 'dim_campus', COUNT(*) FROM campus_dim.dim_campus
UNION ALL SELECT 'dim_user', COUNT(*) FROM campus_dim.dim_user_full WHERE dt='${dt}';

