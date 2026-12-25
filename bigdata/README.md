# bigdata —— 校园集市离线数仓

采集链路由三段组成：**Maxwell binlog 增量 + Flume 日志采集 + DolphinScheduler 调度**。
业务库与埋点日志双线进 HDFS，Hive 分层出指标，DataX 回流 MySQL，后端大屏与「数仓」页只读这批表。

```
业务库 MySQL ──Maxwell binlog──┐
                           ├──► HDFS /campus/ods ──► Hive ODS ─► DIM ─► DWD ─► DWS ─► ADS
埋点 page/start ──Flume agent1──► Kafka ──Flume agent2──┘                                 │
                                                                  ADS ──DataX 回流──► MySQL campus_market_dw
```

依赖方向只有一条：**ODS → DIM → DWD → DWS → ADS**。
ODS 只被 DIM/DWD 读，ADS 只读 DWD/DWS/DIM，**ADS 不直连 ODS**（详见下文「分层依赖约定」）。

## 目录

```
bigdata/
├── etl/
│   ├── 00_ods_bootstrap.sql  首日历史：DataX 全量 TSV 转 bootstrap-insert（只跑一次）
│   ├── 1b_export_event.py       业务库 t_shop_event 还原 page.log / start.log（Flume 源文件）
│   ├── 1a_gen_event_demo.py     生成演示埋点（固定 seed 可复现，会话页数分布决定跳出率）
│   ├── 1c_reload_event_hdfs.sh  把 1b 的输出在 flume-data 下建 <kind>.<dt>.log 软链，交给 Taildir 采集
│   ├── 3_run_hive.sh            01→17 主链路（含 ODS 全量与增量表、DIM 与用户拉链、DWD、09b/09c 增量合并、DWS、ADS、互动 ADS、看板 ADS）
│   ├── 5_run_traffic.sh         流量域 30 天回填（13/14/15）
│   ├── 9b_pull_hive_ads.py      hadoop102 的 MySQL → 本机 MySQL（mysqldump + pymysql）
│   ├── dw_meta_export.py        导出五层表数与行数 → 后端「数仓」页
│   ├── dw_lineage_export.py     从 SQL 抽表级血缘 → 后端「数仓」页
│   └── run_all.sh               一键全链路（答辩用这个）
├── datax/
│   ├── job_goods/order/user/refund.json   全量同步作业
│   ├── gen_ads_datax.py                   ADS 回流作业生成器（读 metastore 拿列与分区）
│   ├── export/job_*.json                  26 个回流作业（24 张 ads_* + 质检 2 张）
│   └── run_export_all.sh                  串跑全部回流作业（唯一的回流入口）
├── conf/flume/
│   ├── agent1_taildir2kafka.conf   日志：Taildir 读 flume-data 下的 page.*.log / start.*.log → Kafka
│   ├── agent2_kafka2hdfs.conf      日志：Kafka → HDFS，路径 /campus/ods/event/{page,start}/dt=%{dt}
│   ├── agent3_kafka2hdfs.conf      增量：Kafka topic_db_campus2 → HDFS /campus/ods/db/<表>_inc/<日期>
├── interceptor/                  Flume 拦截器（日志清洗、类型分流）
│   ├── CampusETLInterceptor.java     日志 ETL：补 ts、清洗脏行
│   └── LogTypeInterceptor.java       日志分流：page / start 写 header，同时按 ts 写 dt header
├── sql/                          共 29 份（00→17，含 01a 全量维表 / 01e 增量表 / 02b 用户拉链 / 09b/09c 增量合并 / 13 回填 / 14 设备启动回填 / 17 回流表）
├── start-collect.sh / stop-collect.sh        ZooKeeper+Kafka+Maxwell+Flume 一键起停
├── start-flume.sh / start-cluster.sh / stop-cluster.sh
├── install.sh
└── env.sh
```

调度：日常链路由 `bigdata/etl/run_all.sh` 串跑，Web 端按 `campus-market-backend/data/dw_tasks.json`
的 20 个任务按层展开依赖执行；`DolphinScheduler 2.0.5` 已装在 hadoop102 的
`/opt/module/dolphinscheduler`，不参与日常运行。

## 环境

| 机器 | 角色 | 端口 |
|---|---|---|
| hadoop102 | NameNode、Hive Metastore(9083)、MySQL(3306)、ZK、Kafka、Flume、DolphinScheduler | 22/8020/9083/3306/2181/9092/12345 |
| hadoop103 | DataNode、ResourceManager、ZK、Kafka | — |
| hadoop104 | DataNode、SecondaryNameNode、ZK、Kafka | — |

Hive 3.1.3，执行引擎固定 **MR local**；Hadoop 3.3.6（install.sh 的 HADOOP_VER 与集群实测一致）；JDK 8（Hadoop/Hive 用）；Maxwell 1.48.0（单独 `/opt/module/java11` 的 OpenJDK 11，class 版本 55，JDK 8 起不来）；Flume 1.10；Kafka 3.0.0；DataX 3.0。
业务库在 Windows 宿主机（`192.168.10.1:3306`），DataX 跨机连它。

## 分层与库

| 层 | 库 | 表数 | 说明 |
|---|---|---|---|
| ODS | campus_ods | 10 | 5 张 binlog 增量（订单/退款/留言/收藏/用户，`*_inc`）+ 商品、类目 2 张每日全量（`*_full`，DataX 每天抽）+ 退款首日全量基线 1 张（`ods_refund_full`，只在首日由 DataX 抽一次，给 `ods_order_refund_info_inc` 灌 bootstrap 分区后留作历史基线，日常退款走增量）+ 页面、启动埋点 2 张；增量表的首日历史以 `bootstrap-insert` 写在同表首日分区。累积快照重建用的 `ods_order_full` 是临时辅助表，脚本跑完即 DROP，不留在日常链路里 |
| DIM | campus_dim | 5 | 校区/类目/商品 3 张每日全量快照 + 用户 2 张（`dim_user_full` 快照 + `dim_user_zip` 拉链）。日期维未单独建表，需要按日聚合时直接用 `SUBSTR(created_at,1,10)` 就地取 |
| DWD | campus_dwd | 14 | 订单/退款/留言/收藏的增量事务事实（`*_inc`）+ 累积快照（`*_acc`）+ 商品变更与在售/交易快照 3 张 + 流量明细 4 张。累积快照分两种：订单、退款按「9999 未完成池 + 完成日归档」滚动，留言、收藏没有终点状态、仍是每日全量分区 |
| DWS | campus_dws | 12 | 交易与流量按校区/用户/类目/页面/会话轻度汇总 |
| ADS | campus_ads | 29 | 指标宽表 + 大屏指标 + 质检结果 + 回流专用表；其中 23 张有明确前端消费方，其余为质检与中间宽表 |

存储格式：**ODS 用文本（业务全量 .tsv 未压缩、埋点/增量 .log.gz）、DIM/DWD/DWS 用 ORC + snappy、
ADS 用行式 tsv + gzip**。DIM/DWD/DWS 统一按 `dt=yyyy-MM-dd` 分区；ADS 不分分区，`dt` 是表里的普通列。

ADS 之所以不用 ORC：它只负责「落盘给 DataX 读走」，不参与 Hive 内部的多层 JOIN，
行式 + gzip 让 DataX `hdfsreader` 直接按 `\t` 切分（`fileType=text`、`compress=gzip`、`nullFormat=\N`），
不用为 ORC 单独配 serde；同时 gzip 压缩比高、小文件更少。代价是 ADS 内部再被引用时
（15/16 号脚本的窗口重算、08 号质检）无法做列裁剪，但 ADS 单表每天只有几千行，影响可忽略。

**ADS 层不分区，`dt` 当普通列，放在最后一列。**
写入是 `INSERT OVERWRITE` 整表覆盖，表里保留的就是最近一次跑批的结果；
`ads_traffic_daily_30d`（30 行）、`ads_dq_rule_daily`（4 条规则 × 每天）这类窗口表本身就是多行结果，
整表覆盖天然幂等，重跑不会叠数据。DataX 直接从表目录 `/campus/ads/<表>/*` 读走，
`dt` 作为数据列一起搬进 MySQL（`ads_*` 的 dt 列直接由数据写入，不再靠 postSql 回填）。
DIM / DWD / DWS 仍是 `dt=yyyy-MM-dd` 分区 + ORC + snappy。

**从 dt 分区版本升级必须做一步迁移**（两个坑都不会有明显报错）：

1. 建表是 `CREATE EXTERNAL TABLE IF NOT EXISTS`，表已存在时**不会改结构**——老库的 ADS 仍是分区表，
   新的 `INSERT OVERWRITE TABLE <表>` 不带 `PARTITION`，对分区表执行会直接报错；
2. 就算手工 `DROP` 重建，旧分区目录 `/campus/ads/<表>/dt=2026-12-16/` 里的文件还留着，
   不分区表会把子目录一起读进来，旧文件没有 dt 列，回流到 MySQL 就是列数不齐。

所以「删表 + 删 HDFS 目录」必须成对做：

```bash
bash etl/run_all.sh <dt>                         # 重建，不分区、dt 末列
```

DWD 的增量表带 `paid_at / finished_at` 两列（09b 合并时要用）。

`*_cdc_inc` 四张中间表已废弃（增量解析直接写在 09b / 09c 里），老库要「删表 + 删目录」成对做一次：

```bash
for t in dwd_trade_order_cdc_inc dwd_trade_refund_cdc_inc dwd_comment_cdc_inc dwd_favor_cdc_inc; do
  hdfs dfs -rm -r -skipTrash /campus/dwd/$t
  hive -e "DROP TABLE IF EXISTS campus_dwd.$t"
done
```

## 部署前必做（回流库）

回流只走 `datax/run_export_all.sh` 一条链路，它把 24 张 ADS + 2 张质检表写到
hadoop102 本机 MySQL 的 `campus_market_dw`。空库上新部署，先执行：

```bash
mysql -uroot -p < db/dw_ddl.sql          # 30 张表：4 张调度表 + 26 张 ads_*
```

已有旧库（表结构是 `dt date NOT NULL` + dt 在主键里）则执行增量迁移：

```bash
mysql -uroot -p < db/migrate_dw_dt_null.sql
```

ADS 表不分区，`dt` 是表里的普通列，DataX 直接把它当数据读出来写进 MySQL；
MySQL 侧 dt 因此可以留空（`migrate_dw_dt_null.sql` 已放开），dt 由数据本身带过来。
MySQL 主键列不允许 NULL，因此这批表的主键降级成 `KEY idx_dt(dt)`——全量 truncate + 重灌的语义下不需要主键去重。

## 跑法

```bash
# 一键（在 hadoop102 的 /opt/module/campus 下）
bash bigdata/etl/run_all.sh 2026-12-13

# 或者交给 DolphinScheduler（推荐，等同一条命令）
# 打开 http://hadoop102:12345/dolphinscheduler → 项目 campus_market
# → 「校园集市离线数仓全链路」→ 上线 → 运行
```

分步：

```bash
bash bigdata/etl/1_mysql_to_hdfs_full.sh 2026-12-16 --with-history  # 仅首日：DataX 把 7 张表导成 TSV
bash bigdata/etl/3_run_hive.sh 2026-12-13             # 01→17 主链路，约 3~4 分钟
bash bigdata/etl/5_run_traffic.sh 2026-12-13          # 流量域，约 1 分钟
bash bigdata/datax/run_export_all.sh 2026-12-13       # 26 张表（24 ADS + 2 质检）导出到 MySQL，约 4 分钟
```

`run_export_all.sh` 的日期参数可省略（省略取当天），**不是必须带**。
注入方式也不是 `-p"-Ddt=..."`：脚本把 `${dt}` / `${dw_password}` 这些占位符用 sed 渲染到
`/tmp/datax_export.XXXXXX/` 下的临时作业文件（`chmod 600`），DataX 只看到文件名——
口令不会出现在 `ps -ef` 里。作业里的路径是 `hdfs://hadoop102:8020/campus/ads/<表>/*`，
表不分区、目录下直接就是当次跑批的文件。确实允许为空的作业列在 `EMPTY_OK`（默认 `job_ads_traffic_start_1d.json`
与 `job_ads_traffic_device_top_1d.json`），其余作业 0 行按失败处理。

Windows 本机再拉一次，后端读本机 MySQL：

```bash
python bigdata/etl/9b_pull_hive_ads.py --vm-user root --vm-password 000000 --mysql-password 123456
python bigdata/etl/dw_meta_export.py        # 刷新「数仓」页的五层表数
python bigdata/etl/dw_lineage_export.py     # 刷新血缘
```

## 命名规范

### 1. 前缀 = 层级

| 层 | 库 | 表名前缀 |
|---|---|---|
| ODS | `campus_ods` | `ods_` |
| DIM | `campus_dim` | `dim_` |
| DWD | `campus_dwd` | `dwd_` |
| DWS | `campus_dws` | `dws_` |
| ADS | `campus_ads` | `ads_` |

质检结果表也属于 ADS 层，所以统一用 `ads_dq_` 前缀，不再用破坏层级语义的 `dq_`。

### 2. 后缀 = 时间粒度 / 表类型

| 后缀 | 含义 | 示例 |
|---|---|---|
| `_full` | 每日全量快照，只留在 DIM 层（ODS 已无全量表） | `dim_goods_full`、`dim_user_full` |
| 无后缀（ODS 例外） | 流式埋点日志，按天分区但不是全量快照 | `ods_event_log`、`ods_event_start_log` |
| `_inc` | ODS/DWD 增量表（Maxwell binlog 变更） | `ods_order_info_inc`、`dwd_trade_order_acc`、`dwd_trade_refund_acc` |
| `_zip` | DIM 拉链表（start_date / end_date 记版本） | `dim_user_zip` |
| `_1d` | 单日粒度 | `ads_trade_overview_ext_1d`、`dws_trade_goods_status_1d` |
| `_7d` | 近 7 天窗口 | `ads_order_trend_7d` |
| `_30d` | 近 30 天窗口 | `ads_traffic_daily_30d`、`ads_traffic_overview_export_30d` |
| `_nd` | n 日窗口中间表 | `ads_traffic_overview_nd` |
| 无后缀 | 无时间粒度：静态规则、月度、原始分布 | `ads_dashboard_rules`、`ads_monthly_order` |

**`_inc` 与 `_1d` 不是同义词**：`_inc` 只用于带 binlog 增量的 ODS/DWD 表；`_1d` 用于 DWS/ADS 的单日汇总。
`_zip` 只用于维度拉链，不进事实层。

### 3. MySQL 报表表名

MySQL 回流表名与 Hive 表名**完全同名**：`campus_ads.ads_funnel_1d` 写进
`campus_market_dw.ads_funnel_1d`，不加前缀、不改窗口后缀，也不需要任何映射字典。
`gen_ads_datax.py` 生成作业时写端表名直接取 Hive 表名，只有 `SKIP_TABLES`
（两张中间表 + 两张手写 job 的脱分区副本）不出作业。

### 4. 文件编号

| 编号段 | 内容 |
|---|---|
| `00_` | 初始化 / 流量表 DDL |
| `01_` | ODS |
| `02_` | DIM |
| `03_` | DWD |
| `04_` | DWS |
| `05_` | ADS（含 `05b_ads_engagement.sql`） |
| `06_`~`07_` | 流量域 DWD/DWS/ADS |
| `08_` | 数据质量 |
| `10_`~`17_` | 专项回填 / 导出表 |


### 5. 旧环境迁移注意

Hive 表名与 HDFS LOCATION 是一套的，改表名必须连 LOCATION 一起对齐。
`CREATE EXTERNAL TABLE IF NOT EXISTS` 看到新表名不存在时，会按新 LOCATION 建一张空表，
**不会自动继承旧表的历史分区**。所以：

- **全新环境**：直接跑 `run_all.sh`，从 ODS 全量重算，没有迁移问题；
- **旧环境**：建议直接重跑全链路（ODS → DWD → DWS → ADS），
  新表会从 ODS 重新算出当天分区；历史分区如需保留，按日期补跑 `5_run_traffic.sh <dt>`；
- **不要只手工 `ALTER TABLE ... RENAME TO`**：旧表的 LOCATION 还是 `/campus/ads/旧名/`，
  和新 DDL 声明的 `/campus/ads/新名/` 不一致，DataX 会读错目录；
- **MySQL 报表库跟着一起改名**：Hive 表名变了，MySQL 同名表也要 `RENAME TABLE` 到新名，
  否则 DataX 写入时找不到目标表（`gen_ads_datax.py` 已按同名生成，不再做名字转换）。

### 6. 建库语句

五个库的 `CREATE DATABASE IF NOT EXISTS ... COMMENT '...'` 以 `00_init.sql` 为准。
`00_traffic_ddl.sql`、`02_dim.sql`、`install.sh` 里保留同样的建库语句（保证各脚本可独立执行），
但 COMMENT 已全部统一。`00_init.sql` 现在也包含 `campus_dim`，不再漏建。

---

## 分层依赖约定

```
ODS  campus_ods   贴源层：DataX / Flume 落盘的原始快照
  ↓  只允许 DIM / DWD 消费
DIM  campus_dim   维度层：商品 / 用户 / 类目 / 校区 / 日期
DWD  campus_dwd   明细层：订单 / 商品快照 / 退款 / 收藏 / 留言 / 流量
  ↓  只允许 DWS 消费
DWS  campus_dws   汇总层：交易 / 商品状态 / 退款 / 收藏 / 流量
  ↓  只允许 ADS 消费
ADS  campus_ads   应用层：大屏与数仓页直接读的指标表
```

**ADS 不允许直连 ODS。** 应用层指标全部从 DWS / DWD / DIM 取数：
ADS 一旦直接查 `campus_ods.ods_goods_full / ods_order_refund_info_inc / ods_favor_info_inc / ods_order_info_inc`，
就等于把应用层口径绑在贴源层的物理字段上——业务库一改字段（比如商品状态从 goods 表挪走），
大屏口径跟着漂，而中间没有任何一层能拦住。

指标与来源表：

| 指标 | 来源表 |
|---|---|
| 在售数 / 已售数 | `dws_trade_goods_status_1d` |
| 类目在售/已售 | `dws_trade_goods_category_1d` |
| 校区在售分布 | `dws_trade_goods_campus_1d` |
| 退款笔数/金额/全额/时长 | `dws_trade_refund_1d` |
| 退款原因分布 | `dws_trade_refund_reason_1d` |
| 收藏数 / 收藏人数 | `dws_user_favorite_goods_1d` |
| 收藏转化的已售数 | `dwd_trade_order_acc`（`is_deal=1`，与全链路成交口径一致） |
| 商品标题 / 类目 | `dim_goods_full` |

支撑这些口径的中间层：

- `03d_dwd_goods_refund_favorite.sql`：`dwd_trade_goods_snapshot_inc`（全量商品快照，含审核/上下架/交易状态）、
  `dwd_trade_refund_acc`（退款明细，带订单价）、`dwd_user_favorite_acc`（收藏明细）。
- `04_dws.sql` 里的 6 张商品/退款/收藏汇总表：商品状态 / 商品类目 / 商品校区 / 退款汇总 / 退款原因 / 商品收藏。

### 质检表也只读 DWD / DWS / ADS

`08_dq_check.sql` 产出 `campus_ads.ads_dq_rule_result`，表级 12 条规则（R07~R18）。
规则编号从 R07 起，R01~R06 不使用（留空位便于对照历史日志）。

质检表落在 ADS 层，同样受分层约定约束（依赖方向只能是
`ODS → DIM → DWD → DWS → ADS`，ADS 只应读 DWD / DWS / DIM），
所以这 12 条**一条 ODS 都不碰**；「拿 ODS 当基准」的贴源层体检交给上游 DataX 跟业务库约束。

其中 6 条是跨层一致性校验，用来证明「ADS 走 DWS/DWD 之后口径没漂」：

| 规则 | 校验内容 |
|---|---|
| R12 | ADS 的 GMV 必须等于 DWS 汇总 |
| R13 | 导出到大屏的 PV 必须等于 DWD 明细同窗口行数 |
| R14 | 成交口径跨层一致：DWD 的 `is_deal` = DWS 的 `deal_cnt` = ADS 的 `deal_cnt` |
| R16 | ADS 商品在售/已售 必须等于 DWS 汇总 |
| R17 | ADS 退款口径 必须等于 DWS 退款汇总 |
| R18 | DWS 页面汇总 PV 必须等于 DWD 页面明细行数 |

| 项 | 现状 |
|---|---|
| 质检表 | `ads_dq_rule_result`（表级 12 条，R07~R18）+ `ads_dq_rule_daily`（日粒度 4 条 × 30 天） |
| 数据来源 | 表级、日级都不碰 `campus_ods.*` |
| 大屏展示 | 表级出「最近一次明细 / 六性」，日级出「近 30 天趋势」 |
| 跑批门槛 | 表级 FAIL 直接阻断导出（硬门槛） |

后端 `/api/dw/quality` 与 `/api/dw/overview` 是**表级优先、日级兜底**；
六性维度按规则号显式映射（关键词匹配不准：`R07/R09/R15` 一个关键词都不含，
会全掉进「完整性」一格）：

| 维度 | 规则 |
|---|---|
| 完整性 | R08 流量 mid 非空 |
| 有效性 | R09 页面 ID 枚举合法 |
| 准确性 | R07 成交金额非负、R10 埋点时间合法、R15 客单价自洽 |
| 一致性 | R11 / R12 / R13 / R14 / R16 / R17 |

结果：**ADS 层（含质检表）对 ODS 零直连，且没有白名单。**

### 质检判定：区分「数据坏了」和「这次没东西可查」

质检是硬门槛（`FAIL` 会 `exit 1` 阻断导出），所以四条边界必须按下面的口径写：

| 场景 | 写法 | 为什么 |
|---|---|---|
| 当天没订单 / 没埋点（R07~R10） | 没数据 → `WARN` | Hive 里空输入 `SUM` 返回 NULL，`IF(NULL=0,…)` 条件为 NULL → 走 FAIL。若判 FAIL，「当天没数据」就变成「数据坏了」并阻断导出，没数据的日子整条链路出不来报表 |
| 校区覆盖（R11） | DWS 校区汇总行数 == DWD 不同买家校区数 | 若写 `IF(COUNT(*)=5)`，等于把「当前数据恰好 5 个校区」当成规则：多一个「未知校区」（买家没填 campus）或业务新增校区就永远 FAIL |
| 导出 PV（R13） | 锚点 `LEFT JOIN` 恒出 1 行 | 流量域没跑时 export 表没有当天分区，直接 `CROSS JOIN` 会让整条规则 0 行 → 结果表里少一条规则，看着像「没跑」而不是「没数据可查」 |
| 页面 ID 枚举（R09） | 非法值 → `WARN` | 白名单是「前端登记过的页面」，前端加页面忘了同步属于提醒，判 FAIL 会让整条数仓链路断掉 |

状态语义：`PASS`=通过 / `WARN`=没数据可查或需人工看一眼（不阻断）/ `FAIL`=数据有问题（阻断）。
`run_all.sh` 第 7 步（表级质检）只按 `FAIL` 阻断，`WARN` 会在控制台单独点名，
第 8 步（日级质检）只出报告、从不阻断，
不会让人误以为「12 条全 PASS」其实有几条没查成。

配套约束：

- `3_run_hive.sh` 里 `09b_dwd_merge_cdc` 紧跟 `03_dwd`、`09c_dwd_merge_interaction` 排在 `03d / 03e` 之后，
  两者都在 `04_dws` 之前：合并要在 DWS 汇总之前完成，顺序错了 DWS 会读到上一批数据；
- `run_all.sh` 顺序：大屏 ADS（6/9）→ 表级质检（7/9）→ 日级质检（8/9）→ 导出（9/9）。
  大屏必须在表级质检之前，否则 R12/R14/R15/R16/R17 当天查不到新分区，
  规则数会少五条，看着「全 PASS」其实没跑；
- `check_release.sh` 第 13 项：扫描 ADS 层 SQL 是否出现 `campus_ods.`，
  质检表不设白名单例外，并额外检查 `08_dq_check.sql` 零 ODS 直连、
  规则数为 11、`08b_dq_daily.sql` 也不出现 `campus_ods.`，
  以及 03d / 04_dws 里 9 张中间层表是否齐备。

## 四个设计取舍（答辩会被问）

**1. 全量快照 + binlog 增量双路，增量在 DWD 合并，维度走拉链**

商品、类目每天用 DataX（mysqlreader → hdfswriter）整表拉一次，Hive 里每层 `INSERT OVERWRITE` 重算当天分区；
增量走 `MySQL binlog(全库) → Maxwell → Kafka topic_db_campus2 → Flume agent3 →
HDFS /campus/ods/db/<表名>_inc/ → 01e_ods_inc.sql（ODS 增量表：type/ts/data(struct)/old(map) + dt 分区）
→ 09b_dwd_merge_cdc.sql / 09c_dwd_merge_interaction.sql（直接解析 ODS 增量表，订单 / 退款 / 评论 / 收藏
各取当天 ts 最新一条，按主键合并进 DWD 当日分区）`，
对应 `etl/6_run_cdc.sh`（`run_all.sh` 固定第 3/8 步，只负责落盘与挂分区）与 `3_run_hive.sh` 里紧跟 `03_dwd` 的那一步。

为什么两路并存：全量快照只记录「导入那一刻的状态」，当天发生的付款（paid）、完成（done）、
退款处理只出现在 binlog 里，不合并的话 `is_deal` 永远停在快照时刻，当日成交数偏低。
合并规则是「同一主键以增量行为准」，增量当天多次变更取 ts 最大的一条，`op_type='delete'` 的整行剔除；
没有增量分区时 09b 跳过，快照即最终结果，重复跑结果不变。

维度拉链（`02b_dim_zip.sql`）：`dim_user_zip` 按 `start_date / end_date` 记版本，
`end_date='9999-12-31'` 为当前有效。每日拿当日增量与昨日开链行比对（用户取昵称/学院/校区/权限/状态）：
未变照抄、有变关旧链开新链、新增开链、`delete` 的关链。
商品与类目不走拉链——它们本身就是每日全量，`dim_goods_full` 每天重写当日分区就够。

采集侧常驻（三个进程都在就跑得起来）：

```bash
bash bigdata/start-collect.sh                  # ZK + Kafka + Maxwell + Flume(a1/a2/a3) 一次起齐
bash etl/run_all.sh 2026-12-21                # 3/8 解析增量，4/8 里 09b 合并进 DWD、02b 生成用户拉链
bash bigdata/stop-collect.sh                   # 停 Flume 与 Maxwell（ZK/Kafka 留着）
```

相关文件：`conf/maxwell.properties`（配置模板，口令用 `__PASSWORD__` 占位，启动时替换成
600 权限的临时文件，不落盘；采集范围 `filter=exclude:*.*,include:__DB__.*`（启动时替换成业务库名），`output_ddl=false`）、
`start-maxwell.sh`（读 `env.sh` 的 `MAXWELL_HOME / MAXWELL_HOST / MAXWELL_USER /
MAXWELL_PASSWORD / MAXWELL_KAFKA_TOPIC`）、`conf/flume/agent3_kafka2hdfs.conf`、
`sql/01e_ods_inc.sql`、`sql/09b_dwd_merge_cdc.sql`、`sql/09c_dwd_merge_interaction.sql`、`sql/02b_dim_zip.sql`、
`etl/6_run_cdc.sh`。

Flume 按表名分目录落盘（全库），Hive 侧只建参与加工的订单 / 退款 / 评论 / 收藏 / 用户五张增量表；
商品与类目的变更不做增量，每天由 DataX 整表抽一次就够。
当前 `output_ddl=false`：DDL 事件不发 Kafka；若改成 `true`，DDL 事件才进 Kafka，Flume 照常按表名落盘，
Hive 侧按 `type` 过滤掉（DDL 事件没有 `data.id`，09 的 `WHERE data.id IS NOT NULL` 会剔除）。

前置条件：业务库 `log_bin=ON`、`binlog_format=ROW`，采集账号有
`REPLICATION SLAVE, REPLICATION CLIENT`（默认账号名 `maxwell`，可用 `MAXWELL_USER` 改），
并且能建元数据库 `maxwell`（首次启动要建表）：

```sql
CREATE USER 'maxwell'@'%' IDENTIFIED BY '<口令>';
GRANT SELECT, REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO 'maxwell'@'%';
GRANT ALL ON maxwell.* TO 'maxwell'@'%';
```

**2. 日志三段式 Flume + Kafka，而不是直推 HDFS**

`Taildir Source → Kafka Channel/Sink → HDFS Sink`，中间加 Kafka 是为了让采集端和落盘端解耦：
采集端挂了不影响已入 Kafka 的数据，落盘端可以按 128M/500 事件滚动、按天分目录，
不会因为 HDFS 短时不可用把日志丢在内存 channel 里。三台机器各起一个 agent，
`agent1` 在 102 收文件，`agent2` 消费日志 topic 落 HDFS。
代价是多占约 1.2G 内存（ZK + Kafka + 2 个 Flume agent），答辩机上做了堆内存下调
（a1 384m / a2 1024m）。

**3. Hive 用 MR 而不是 Spark**

虚拟机上的 Hive 默认引擎是 Spark，但 Spark 3.3.1 与本机 Hive 3.1.3 的
`HiveConf` 不兼容，`INSERT` 直接 FAILED；而且 ResourceManager 在 hadoop103，
103 不开机时 SparkClient 会重试十几次、每次十几秒，看起来像卡死。
数据量万级，MR local 跑完全链路约 11 分钟（含导出回流），够用。

**4. 累积快照的分区口径**

`dwd_trade_order_acc` / `dwd_trade_refund_acc` 是累积快照，分区按「单子有没有走完」切：
未完成单全在 `dt='9999-12-31'` 这个池里滚动更新，完成的当天搬到 `dt=<完成日>` 归档。
两种分区的行互斥，**全表就是全部订单**，所以下游读取一律不按 dt 过滤：

```sql
(SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31'
 UNION ALL
 SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31')
```

`03b_snapshot_nd_td.sql` 里 nd/td 都读这份全表，再用 `created_at` 过滤时间窗口，
不再依赖分区范围（分区已经是完成日，不再是装载日）。
写成区间会把同一批商品重复累加。

> 升级提示：分区语义变了，旧的全量分区（每天一份）必须清掉，否则全表读会成倍重复。
> 部署时对这两张表执行 `DROP TABLE` + 删 HDFS 目录后重建，再整链重跑一次。

**5. 首日历史怎么进来**

日常链路里没有 DataX 全量这一步，历史只在装机时灌一次：

```bash
bash bigdata/etl/1_mysql_to_hdfs_full.sh 2026-12-16 --with-history   # 7 张表（含 5 张增量的历史）
hive --hivevar dt=2026-12-16 -f bigdata/sql/00_ods_bootstrap.sql
```

第二步把这 5 张的 TSV 读成 `type='bootstrap-insert'` 的行写进增量表的首日分区，
写完立刻 DROP 这 5 张临时全量表。商品与类目不用转换：它们本身就是全量表，留在 ODS 当每日快照。
这与 `maxwell-bootstrap` 生成 `bootstrap-insert` 是同一个位置、同一个语义，
只是历史来源换成 DataX（这台库早期 Maxwell 起不来，历史已经在 TSV 里，不必再导一遍）。

之后每天的链路只有一条：`run_all.sh` → `6_run_cdc.sh`（挂增量分区）→ `3_run_hive.sh`（分层计算）。

> 升级提示：`dim_goods_zip` 已下线（商品改走每日全量）。旧环境里残留的这张表可以删掉：
>
> ```bash
> hive -e "DROP TABLE IF EXISTS campus_dim.dim_goods_zip"
> hdfs dfs -rm -r -skipTrash /campus/dim/dim_goods_zip
> ```

## 采集侧怎么起

```bash
# 集群（ZK / HDFS+YARN / Kafka）
su - atguigu -c "bash /home/atguigu/bin/zk.sh start"
su - atguigu -c "bash /home/atguigu/bin/hdp.sh start"
su - atguigu -c "bash /home/atguigu/bin/kf.sh start"

# Flume 两个 agent
su - atguigu -c "bash /opt/module/campus/bigdata/start-flume.sh"

# DolphinScheduler 单机
su - atguigu -c "export JAVA_HOME=/opt/module/java; export DATABASE_TYPE=mysql; \
  cd /opt/module/dolphinscheduler && ./bin/dolphinscheduler-daemon.sh start standalone-server"
```

## 常见问题

- **8020 连不上 / `Connection refused` 到 hadoop102:8020**：NameNode 根本没起。
  先 `jps` 看有没有 `NameNode`，没有就按顺序恢复：

  ```bash
  # 1) 免密登录是否还在（快照还原后 /root/.ssh 只剩 known_hosts）
  ssh -o BatchMode=yes hadoop103 true || bash /opt/module/campus/bigdata/fix-ssh-trust.sh
  # 2) 按 workers 全量起 HDFS，脚本会等到 8020 真正监听才算成功
  bash /opt/module/campus/bigdata/start-cluster.sh
  # 3) 只有用 Spark 引擎才需要 YARN（103 上的 RM）
  bash /opt/module/campus/bigdata/start-cluster.sh --with-yarn
  ```

  `start-dfs.sh` 在 root 下需要 `HDFS_*_USER`（已写进 `hadoop-env.sh`，缺了会直接
  `ERROR: but there is no HDFS_NAMENODE_USER defined`）。`3_run_hive.sh` 默认用
  `hive.execution.engine=mr`，所以日常跑批不依赖 YARN；但 `hive -e` 手工查表会走
  `spark`，103 没起时会报 `Failed to create Spark client`，加
  `--hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local` 即可。
- **`Map local work failed` / `BlockMissingException`**：HDFS 块损坏或丢失。
  `hdfs fsck /campus -files -blocks | grep MISSING` 确认，重跑对应分区即可。
- **`Database does not exist: campus_dim`**：跑 `02_dim.sql` 即可（它开头就有
  `CREATE DATABASE IF NOT EXISTS campus_dim`），或重新执行 `install.sh` 的建库步骤。
  注意 `00_init.sql` 只建 campus_ods/dwd/dws/ads 四个库，**不建 campus_dim**，别照它排查。
- **DataX 报 `HdfsWriter-02`**：目标目录必须提前 `mkdir`，脚本里已经处理。
- **回流表是旧数**：DataX 回流写的是 hadoop102 本机 MySQL，
  本机后端要跑 `9b_pull_hive_ads.py` 才更新，`synced_at` 是判断依据。
- **`Field 'dt' doesn't have a default value`(1364)**：回流库还是老的 `dt NOT NULL`，
  按上面「部署前必做」跑 `db/migrate_dw_dt_null.sql`。
- **质检表导出失败 `HdfsReader-08/12/11`**：`campus_ads.ads_dq_rule_result` 与 `ads_dq_rule_daily`
  如果是早期版本建出来的托管表，路径会在 `/user/hive/warehouse` 且文件不带 gzip，
  DataX 会报"目录为空"或"文件类型不一致"。按下面三步切到 SQL 里声明的 EXTERNAL 路径：

  ```sql
  ALTER TABLE campus_ads.ads_dq_rule_result SET TBLPROPERTIES('EXTERNAL'='TRUE');
  ALTER TABLE campus_ads.ads_dq_rule_result SET LOCATION 'hdfs://hadoop102:8020/campus/ads/ads_dq_rule_result';
  -- ads_dq_rule_daily 同样两条；然后把原 warehouse 下的 dt=* 目录 mv 过去，再 MSCK REPAIR TABLE
  ```

  注意 `ALTER ... SET LOCATION` 不会改**已有分区**的 location，必须 mv 目录后
  `DROP PARTITION` + `MSCK REPAIR TABLE` 重建元数据，否则查询结果会变成 0 行。
- **DS 任务全红**：先看 `conf/env/dolphinscheduler_env.sh` 里的路径是否为本机真实路径
  （本机装在 `/opt/module/*`）。
- **大屏 403**：`/api/stats/dashboard` 要 `power>=90`，
  用平台管理员 `00000000009 / 123456` 登录，普通用户只有 power=10。