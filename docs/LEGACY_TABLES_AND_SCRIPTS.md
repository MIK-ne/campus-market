# 辅助脚本与调度边界

本文件说明各脚本的接入状态与调度边界，避免把保留文件误认为仍在主链路运行。

## 表状态

| 对象 | 状态 | 说明 |
|---|---|---|
| `campus_market.t_ads_snapshot` | 已删除（12-24） | 后端大屏与数仓页只读 `campus_market_dw.ads_*`；该表 1 行旧快照、0 处代码引用，建表语句与实表一并移除。 |
| `campus_market.t_shop_dw_run` | 使用中 | 单行租约表，负责装载互斥、心跳、取消开关。 |
| `campus_market.t_shop_dw_run_history` | 使用中 | 每次装载一条历史记录，供运行历史接口查询。 |
| `campus_market.t_shop_event.source` | 使用中 | `web` 表示真实埋点，`demo` 表示演示造数；演示脚本只替换自己生成的 `demo` 数据。 |

## 脚本状态

| 文件 | 状态 | 主链入口 | 结论 |
|---|---|---|---|
| `bigdata/sql/03c_goods_change.sql` | 接入主链 | `3_run_hive.sh`；Web 调度任务 `hive_goods_change` | 输出商品 new/changed/deleted/same，当前不被 ADS 直接消费，不影响大屏口径。 |
| `bigdata/sql/06_traffic.sql` | 不参与调度 | 无 | 表结构来源之一，DDL 已收进 `00_traffic_ddl.sql`；流量计算由 `13_backfill_traffic.sql` 的 30 天窗口完成。 |
| `bigdata/sql/07_traffic_dws_ads.sql` | 不参与调度 | 无 | 会话与 DWS 口径来源之一，计算由 `13/14/15` 完成。 |
| `bigdata/sql/10_device_dws_ads.sql` | 不参与调度 | 无 | 设备维度口径来源之一，计算由 `14_backfill_device_start.sql` 完成。 |
| `bigdata/sql/11_traffic_start.sql` | 不参与调度 | 无 | 启动日志口径来源之一，计算由 `14_backfill_device_start.sql` 完成。 |
| `bigdata/sql/12_traffic_path.sql` | 不参与调度 | 无 | 路径表口径来源之一，计算由 `15_traffic_ads_30d.sql` 完成。 |
| `bigdata/sql/17_ads_export_tables.sql` | 接入主链 | `3_run_hive.sh` 与 `5_run_traffic.sh` | 流量回填后重算两张导出表，DataX 回流依赖它。 |

## 调度边界

- 主链：`1_mysql_to_hdfs_full.sh` → `3_run_hive.sh` → `5_run_traffic.sh` → `run_export_all.sh`。
- Web 端按层执行以 `campus-market-backend/data/dw_tasks.json` 为准，依赖自动展开；`with_deps=false` 时只跑选中任务。
- 标记为「不参与调度」的脚本只作口径来源与结构对照，不进 `run_all.sh`，也不进 `dw_tasks.json`。
