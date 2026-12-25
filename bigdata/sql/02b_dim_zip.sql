-- 02b_dim_zip.sql  维度拉链表：dim_user_zip
-- 用法: hive --hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local \
--            --hivevar dt=2026-12-16 -f 02b_dim_zip.sql
--
-- 商品维度不在这里：商品与类目走每日全量（01a_ods_full.sql），
-- 维度表每天直接读 ods_goods_full 的当日分区，不需要拉链。
-- 用户则是全库 binlog 增量，注册信息虽然少改，但昵称/校区/权限会变，用拉链保留历史。
--
-- 拉链口径（9999-12-31 单分区滚动）：
--   start_date   该条版本生效日
--   end_date     该条版本失效日；'9999-12-31' 表示当前仍有效
--   历史关链行（end_date <> '9999-12-31'）原样保留在同一个分区里。
-- 每天的动作（对当前有效行和当日增量做一次合并）：
--   当日有 update/insert  → 新行开链（start=当日），原行关链（end=当日）
--   区间一律左闭右开：start_date 含、end_date 不含，否则新行与关链行会在同一天重叠、JOIN 出双份；
--   首次出现的用户首版 start_date = 1970-01-01，保证早于拉链建立日的订单也能取到属性。
--   当日无变更            → 原行照抄
--   当日 delete           → 原行关链（end=当日），不产生新行
-- 幂等：同一天重跑，输入不变则输出不变。

SET hive.exec.dynamic.partition=false;

-- ============================================================
-- ① 用户维度拉链
-- ============================================================
CREATE EXTERNAL TABLE IF NOT EXISTS campus_dim.dim_user_zip (
  user_id    INT    COMMENT '用户ID',
  phone      STRING COMMENT '手机号',
  nickname   STRING COMMENT '昵称',
  college    STRING COMMENT '学院',
  campus     STRING COMMENT '所在校区',
  power      INT    COMMENT '权限等级',
  status     STRING COMMENT '账号状态',
  start_date STRING COMMENT '生效日',
  end_date   STRING COMMENT '失效日，9999-12-31 表示当前有效'
) COMMENT '用户维度拉链表（一行一个用户版本）'
PARTITIONED BY (dt STRING COMMENT '固定为 9999-12-31')
STORED AS ORC
LOCATION '/campus/dim/dim_user_zip'
TBLPROPERTIES ('orc.compress' = 'snappy');

CREATE TABLE IF NOT EXISTS campus_dim.dim_user_zip_tmp (
  user_id    INT,
  phone      STRING,
  nickname   STRING,
  college    STRING,
  campus     STRING,
  power      INT,
  status     STRING,
  start_date STRING,
  end_date   STRING
) STORED AS ORC TBLPROPERTIES ('orc.compress' = 'snappy');

INSERT OVERWRITE TABLE campus_dim.dim_user_zip_tmp
SELECT user_id, phone, nickname, college, campus, power, status, start_date, end_date
FROM campus_dim.dim_user_zip
WHERE dt = '9999-12-31' AND end_date <> '9999-12-31'
UNION ALL
SELECT p.user_id, p.phone, p.nickname, p.college, p.campus, p.power, p.status, p.start_date, '${hivevar:dt}'
FROM campus_dim.dim_user_zip p
JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS user_id
  FROM campus_ods.ods_user_inc
  WHERE dt = '${hivevar:dt}' AND `type` = 'delete'
) d ON p.user_id = d.user_id
WHERE p.dt = '9999-12-31' AND p.end_date = '9999-12-31'
UNION ALL
-- 首日引导段已删除（2026-12-24）：它和下面的增量段在同一个 INSERT 里并行执行，
-- 池空时两段都会插，每用户落下两条 end_date='9999-12-31' 的有效行；下游订单按
-- start_date <= order_date < end_date 一对多 JOIN，直接把订单数翻倍
-- （实测 8,735 单 JOIN 出 17,461 行，校区成交额也随之翻番）。
-- 首版语义已由增量段的 IF(e.user_id IS NULL, '1970-01-01', dt) 完整覆盖，
-- 池里没有该用户时首版生效日同样取 1970-01-01，无需再有一段独立的引导 SQL。
SELECT t.user_id, t.phone, t.nickname, t.college, t.campus, t.power, t.status,
       t.start_date,
       IF(t.rn = 1, '9999-12-31', '${hivevar:dt}') AS end_date
FROM (
  SELECT u.*,
         ROW_NUMBER() OVER (PARTITION BY u.user_id ORDER BY u.pri, u.start_date DESC) AS rn
  FROM (
    SELECT user_id, phone, nickname, college, campus, power, status, start_date, '9999-12-31' AS end_date, 2 AS pri
    FROM campus_dim.dim_user_zip
    WHERE dt = '9999-12-31' AND end_date = '9999-12-31'
    UNION ALL
    -- 首次出现的用户（拉链里还没有当前有效行）把首版生效日拉到最早，
    -- 否则首日批量导入的用户首版从批次日开始，早于该日的订单匹配不到任何版本、属性为空；
    -- 已有当前有效行的才是真的变更，新版生效日取当天。
    -- 同上：采集端错位，按真实含义回填（password←昵称、nickname←学院、qq←校区、
    -- college←权限、campus←账号状态）
    SELECT CAST(i.data.id AS INT), i.data.phone, i.data.password, i.data.nickname, i.data.qq,
           CAST(i.data.college AS INT), i.data.campus,
           IF(e.user_id IS NULL, '1970-01-01', '${hivevar:dt}') AS start_date,
           '9999-12-31' AS end_date, 1 AS pri
    FROM campus_ods.ods_user_inc i
    LEFT JOIN (
      SELECT DISTINCT user_id FROM campus_dim.dim_user_zip
      WHERE dt = '9999-12-31' AND end_date = '9999-12-31'
    ) e ON e.user_id = CAST(i.data.id AS INT)
    -- bootstrap 只在池里还没有该用户时才处理。bootstrap-insert 是全量历史快照，
    -- 每天的分区里都有一份完整的 2005 条；若照单全收，每跑一次本脚本就给每个用户
    -- 多开一条链（首版被关链成跑批日、新版从跑批日开链），拉链逐日膨胀。
    -- insert/update 才是真实变更，任何一天都要处理。
    WHERE i.dt = '${hivevar:dt}'
      AND (i.`type` IN ('insert','update')
           OR (i.`type` = 'bootstrap-insert' AND e.user_id IS NULL))
  ) u
) t
LEFT JOIN (
  SELECT DISTINCT CAST(data.id AS INT) AS user_id
  FROM campus_ods.ods_user_inc
  WHERE dt = '${hivevar:dt}' AND `type` = 'delete'
) d ON t.user_id = d.user_id
WHERE d.user_id IS NULL
  AND (t.rn = 1 OR (t.rn = 2 AND t.pri = 2));

INSERT OVERWRITE TABLE campus_dim.dim_user_zip PARTITION (dt='9999-12-31')
SELECT user_id, phone, nickname, college, campus, power, status, start_date, end_date
FROM campus_dim.dim_user_zip_tmp;
DROP TABLE IF EXISTS campus_dim.dim_user_zip_tmp;

-- ============================================================
-- 自检：总行数 / 当前有效行数 / 已关链行数
-- ============================================================
SELECT 'dim_user_zip' AS t, COUNT(*) AS rows_all,
       SUM(IF(end_date='9999-12-31',1,0)) AS rows_open
  FROM campus_dim.dim_user_zip WHERE dt='9999-12-31';
