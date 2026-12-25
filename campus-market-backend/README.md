# 校园集市（Campus Market）

面向高校学生的校园二手物品撮合平台。前端是**无需构建的 Vue 3 应用**，后端是 **FastAPI**，
**前后端已接通**：页面操作会真正读写数据库，刷新不丢数据。

> 数据库：**只支持 MySQL**，没有第二套后端。业务库 `campus_market` 与离线数仓结果库 `campus_market_dw` 同实例。
> 全链路是纯 Hive：业务库 + 埋点 → HDFS → Hive ODS/DIM/DWD/DWS/ADS（13/7/15/13/28，共 76 张表）→ 回流
> `campus_market_dw.ads_*`（26 张 = 23 张 ADS + 2 张质检 + 1 张月度复购，与 `db/dw_ddl.sql` 逐一对应）→ 后端大屏与「数仓」页只读这批表，不再读 `t_ads_snapshot`。
> 回归入口：`python test_full.py`，覆盖接口、租约并发与回流-源端比对；结果以实际运行输出为准。
> 后端同源托管前端，**一个端口**搞定，可直接部署到平台。

---

## ✨ 功能一览

### 原有功能
| 模块 | 说明 |
| --- | --- |
| 用户与会话 | 手机号注册 / 登录、24 小时 Session、冻结拦截、资料与密码修改 |
| 商品 | 发布 / 编辑 / 上下架、7 分类、关键词 + 分类 + 成色 + 价格筛选、分页 |
| 审核机制 | 商品三维度独立：审核状态 / 上下架 / 交易状态；后台审核通过才首页展示 |
| 互动 | 收藏、两级留言与卖家回复、浏览历史 |
| 交易 | 下单 → 模拟支付 → 确认成交，商品状态自动联动 |
| 公告 | 后台增删改，首页展示 |
| 后台 | 商品审核与管理、用户冻结 / 删除、公告管理 |

### 扩展功能
| 功能 | 前端 | 后端接口 | 说明 |
| --- | --- | --- | --- |
| 💬 即时聊天 | 商品详情「在线聊聊」→ 会话列表 + 消息收发，导航显示未读数 | `/api/chats/*` | 会话按「买家+卖家+商品」唯一；支持打开会话、发消息、标记已读、未读统计 |
| ✨ AI 描述生成 | 发布页「AI 一键生成描述」 | `/api/ai/description` | 默认离线规则模板，无需任何密钥；配置 `AI_API_KEY` 等环境变量可接入 OpenAI 兼容模型，失败自动降级 |
| 📊 数据统计大屏 | 后台「数据统计」tab：成交总额、订单数、7 日趋势、分类环形图、校区分布、卖家排行 | `/api/stats/dashboard` | 纯 CSS/SVG 实现；后端提供同口径 SQL 聚合 |
| 📈 运营大屏 | 后台「运营大屏」tab：6 个 KPI + 9 张图（7 日订单趋势、类目分布、校区成交、转化漏斗、卖家 TOP10、PV/UV 趋势、类目留言热度、收藏转化、页面停留） | `/api/stats/dashboard` | 深色科技风；ECharts 5.5.1 本地文件 `vendor/echarts.min.js`（1.0 MB，不走 CDN），数据同源于 `ads_*` 回流表 |

> 交易流程是「下单 → 模拟支付 → 线下当面交付 → 确认成交」，没有线上退款环节。

---

## 🚀 快速开始

### 完整运行（推荐：一个端口，前后端同源）

上线版只有一个入口：后端同时提供 API 和前端页面，**不需要单独起前端服务器**。

```bash
pip install -r requirements.txt
python server.py            # 默认 3000 端口；本地可用 PORT=3001 python server.py
# 浏览器访问 http://localhost:3000
```

数据库要自己建（先装 MySQL，再导包里的 DDL 与数据）：

```bash
mysql -uroot -p -e "CREATE DATABASE campus_market DEFAULT CHARSET utf8mb4"
mysql -uroot -p campus_market < ../db/business.sql
# 演示数据随包以 gzip 形式提供（原文件 16.6MB，压缩后约 4MB）
gunzip -c ../db/business_data.sql.gz | mysql -uroot -p campus_market   # 末尾自带口令 UPDATE，导完即可登录
```

> Windows 没有 `gunzip` 时：`7z x ..\db\business_data.sql.gz` 解出 `.sql` 再
> `mysql -uroot -p campus_market < business_data.sql`。
> 这份数据是可选的：不导也能跑，只是库是空的、页面没有订单和商品。

两处结构性设计：

- **商品可见性生成列**：`t_shop_goods.visible` 是生成列，首页/搜索统一走 `visible=1`，配合 `(visible, created_at, id)` 联合索引。新库 `business.sql` 已包含；已有库执行 `python ../db/migrate.py` 幂等升级，后端启动时也会自检并兜底补齐。
- **大屏统一批次**：`/api/stats/dashboard` 以主表最新 `dt` 作为整屏唯一批次，所有 Hive 回流表按同一个 `dt` 读取；整屏结果缓存 60 秒。缺表返回 503，其它数据库异常不再被静默吞掉。

运维与接口加固现状：

- 商品发布/编辑、注册/资料保存统一校验校区、类目、成色；下单抢占商品时同时校验审核与上架状态。
- 收藏、历史、会话、留言列表支持分页与批量组装；`/api/bootstrap?compact=1` 只返回当前页面相关用户。
- 注册、登录、埋点等入口支持 MySQL 多实例共享限流，数据库异常时自动降级内存限流。
- 后端定时清理过期会话、登录失败记录、限流桶与超过 24 小时的孤儿图片；`db/cleanup.py` 支持手工 dry-run 和归档清理。
- `/health` 只做存活检查，`/ready` 同时检查业务库与 Hive 回流主表批次。
- 数仓装载支持依赖自动展开、运行历史、取消、快照刷新期间持续续租与远端临时文件清理。
  - `POST /api/dw/run`：`{all|layer|task, dt?, with_deps?}`，默认 `with_deps=true` 按 `dw_tasks.json` 展开上游。
  - `GET /api/dw/run/history?limit=20`：最近装载记录，含状态、起止时间与结果摘要。
  - `POST /api/dw/run/cancel`：请求取消当前装载，worker 下一轮探活时杀掉远端进程。

（可选）需要 HTTPS 部署时，把 `.env` 里的 `COOKIE_SECURE` 设为 1。

演示账号：登录页**默认不显示口令**；访问 `http://localhost:3000/?demo=1` 才显示快捷填入入口。

- 普通用户：`00000000228 / 123456`（历史下单 1 单，适合演示订单列表）
- 普通用户：`00000000001 / 123456`（金同学，无订单）
- 管理员：`00000000009 / 123456`（可进后台看数仓与大屏）
- 冻结账号：`00000000006 / 123456`（登录会被拦截，用于演示风控）

> 全部 2,000 个账号的口令都是 `123456`，手机号是 `00000000001` ~ `00000000200x` 的脱敏号。

> 若公开发布，请务必修改以上演示口令，或不要带 `?demo=1` 分享链接。

### 局部变量

复制 `.env.example` 为 `.env` 可覆盖：Cookie 安全标志 `COOKIE_SECURE`、登录限流
`LOGIN_MAX_FAILS` / `LOGIN_WINDOW_MIN`、AI 密钥、MySQL 连接参数等。

启动后用 `python test_full.py` 可跑接口回归测试。其中两组是
「数据绿」而不只是「脚本绿」：

- **数仓装载租约**（9 项）：两线程同时抢租约只能成一个、假 `lease_id` 不能续租也不能结束
  真任务、心跳超 180 秒后新批次能接管且旧 lease 立即失效；跑完自动还原 `t_shop_dw_run`。
- **回流数据一致性**（6 项）：26 张 `ads_*` 逐张非空（`ads_traffic_start_1d` /
  `ads_traffic_device_top_1d` 属 DataX 白名单可空）、漏斗四步人数单调且转化率与人数比值一致、
  概览 PV = 30 天日报 PV 之和、交易概览 = 类目维度求和。
  设了 `CAMPUS_VM_HOST` 时会额外跑一条 Hive 查询，把「快照单量 / 四步人数」与回流表、业务库
  逐值比对（`CAMPUS_VM_HOST=192.168.10.102 CAMPUS_VM_PASSWORD=000000`）；不设就打印
  `[SKIP]` 并记一条警告，日常不影响本地回归。

### 启动（MySQL，本包默认）

```bash
# 1) 建库建表（DDL 里已含 16 张业务表）
mysql -uroot -p -e "CREATE DATABASE IF NOT EXISTS campus_market DEFAULT CHARSET utf8mb4"
mysql -uroot -p campus_market < ../db/business.sql
gunzip -c ../db/business_data.sql.gz | mysql -uroot -p campus_market   # 随包脱敏数据（gzip）

# 2) 启动（账号密码换成你自己的）
MYSQL_HOST=127.0.0.1 MYSQL_USER=root MYSQL_PASSWORD=你的密码 \
MYSQL_DB=campus_market PORT=3001 python server.py
```

对应环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `MYSQL_HOST` / `MYSQL_PORT` | `127.0.0.1` / `3306` | MySQL 地址 |
| `MYSQL_USER` / `MYSQL_PASSWORD` | `root` / 空 | 账号 |
| `MYSQL_DB` | `campus_market` | 业务库名 |
| `MYSQL_POOL` | `min(40, 100 / WEB_WORKERS)` | 单进程连接池上限。池是**固定大小**的：设 `1` 不是「每次新建连接」，而是全进程只有 1 条连接、所有请求排队串行（慢请求会把整站堵住，只适合本地单线程调试） |
| `WEB_WORKERS` | `1` | uvicorn 进程数，**默认单进程**（实时消息要求）。唯一来源是 `app/config.py`；多进程要用环境变量设，别用命令行 `--workers`，否则连接池会按 1 算。数仓「触发装载」的互斥与状态放在 MySQL 表 `t_shop_dw_run`（单行租约 + 30 秒心跳，见 `app/dw_state.py`），多进程下也只有一个能抢到，不会再跑两遍 |
| `CAMPUS_DEMO` | `0` | 演示开关，**默认 0（生产语义）**。`1` 才允许口令缺省时回退演示值（`000000`/`123456`）并打告警，同时 SSH 跳过 known_hosts 校验。`0` 时：数仓触发缺 `HIVE_PASSWORD` 直接报错；`server.py` 缺 `MYSQL_PASSWORD` 表现为连库失败（不是主动退出，只有 `start-server.bat` 会先检查并停下） |
| `HIVE_PASSWORD` | 空（演示下 `000000`） | 数仓页通过 SSH 触发 hadoop102 装载用的口令 |
| `SHOW_DOCS` | `0` | 设 `1` 才开放 `/docs` 与 `/openapi.json`；答辩演示可开，真实部署保持关 |

SQL 统一用 pymysql 风格 `%s` 占位（`app/db.py` 里的 `SQL_PH` 常量就是它），不再有方言分支。

**连接池**：请求不再每次 `pymysql.connect()`，而是从池里取、用完归还（归还前 `rollback`，
取用时 `ping(reconnect=True)` 自愈）。本机实测 50 次 `/api/stats`：

| | 每请求新建 | 连接池 |
| --- | --- | --- |
| 平均响应 | 38.0 ms | **22.8 ms** |
| MySQL 新建连接数 | 50 | **1** |
| 100 并发 QPS | 39 | **56** |

**多 worker（`WEB_WORKERS`）**：`server.py` 用 import string 起 uvicorn，`--workers` 才生效；
每个 worker 独立一个连接池，池上限按 worker 数分摊（4×25=100），给 `max_connections=151` 留余量。

同机 2 核实测（`/api/items?sort=latest&page=1&pageSize=8`，长连接客户端，600 请求）：

| 并发 | 1 worker | 4 workers |
| --- | --- | --- |
| 串行 | 13.6 ms | 11.7 ms |
| 10 | QPS 81 / P50 98 ms | QPS 129 / P50 49 ms |
| 20 | QPS 91 / P50 201 ms | QPS 148 / P50 105 ms |
| 40 | QPS 74 / P50 536 ms | QPS 135 / P50 262 ms |
| 100 | **349/600 超时** | QPS 132 / P50 642 ms，0 失败 |

单请求差 2 ms，但并发一上来 1 worker 就开始排队，100 并发直接雪崩；4 workers 吞吐约 1.6~1.8 倍且不丢请求。

回归测试：

```bash
CAMPUS_BASE_URL=http://127.0.0.1:3001 CAMPUS_ADMIN_PHONE=00000000009 \
MYSQL_USER=你的账号 MYSQL_PASSWORD=你的密码 python test_full.py
```

> 随包的 MySQL 数据是脱敏库：手机号统一为 `00000000xxx`，登录口令一律 `123456`，
> 管理员是 `00000000009 / 123456`。

另有两个针对性脚本（服务先起在 8000 端口）：

```bash
MYSQL_PASSWORD=你的密码 python verify_fixes.py      # 口径与边界项逐条验证
MYSQL_PASSWORD=你的密码 python verify_walkthrough.py  # 管理员 + 普通用户全功能走查
```

### 库结构自检与迁移

启动时会自检 5 项结构，其中 `goods_visible` 是**硬门槛**：`GOODS_VISIBLE="visible=1"`
是商品接口的唯一口径，列不在（或不是 STORED 生成列）时 `/api/items`、`/api/bootstrap`
全部 1054、首页空白，所以自检失败直接 `RuntimeError` 拒绝启动，而不是「服务起着但是残废」。
其余 4 项（password 列宽、限流表、埋点 source 列、数仓运维表）失败只打印，不影响启动。

```bash
python db/migrate.py --check           # 只检查：visible 生成列 / 索引 / 口径对账 / 运维结构
python db/migrate.py                   # 结构收敛：缺列补列、缺索引补索引（版本登记过也复查）
python db/migrate.py --rebuild-visible # visible 是普通列或口径被改坏时，删列重建为生成列
```

多 worker 同时启动时 DDL 用 `GET_LOCK('campus_market:schema_ddl')` 串行化，
`lock_wait_timeout` 收到 20 秒（加 STORED 生成列会重建整表，`t_shop_goods` 上还有 FULLTEXT）。

### 数据库暴露面（默认已收紧）

三层，缺一层都算漏：

1. **浏览器**只发 `/api/*`，前端代码里没有任何数据库地址或账号；
2. **MySQL 只监听回环**（`bind-address = 127.0.0.1`）。从外网地址连 3306 会直接
   `ERROR 2003 (HY000) ... (111)`，不是"密码错了"，是端口根本没对外开；
3. **业务账号只能从本机连**：`dw@localhost` / `dw@127.0.0.1`，没有 `dw@%`。

权限也不是超级账号：`campus_market` 只有查改增删，`campus_market_dw` 才给建表/改表
（数仓每轮要 DROP/CREATE 分层表）。

> 数据库要独立到另一台机器时，别把 `bind-address` 直接改成 `0.0.0.0`：
> 应该只在内网网卡监听 + 防火墙白名单 + 独立账号，TLS 另说。

### 演示数据与 ADS 回流

随包 MySQL 数据是 12 个月大库：2005 用户 / 12930 商品（在售 5411、已售 7433）/
8735 订单 / 157 笔退款（脱敏：手机号 `00000000xxx`，口令一律 `123456`，
管理员 `00000000009 / 123456`）。以上数字与 `t_shop_*` 当前行数一致，可直接对账。

大屏数据链路现在是**纯 Hive 单链路**：hadoop102 上 `bigdata/etl/run_all.sh` 跑完
ODS→ADS 后用 `bigdata/datax/run_export_all.sh`（DataX，25 个作业）导出到 MySQL
`campus_market_dw.ads_*`（23 张 ADS + 2 张质检，含表级 12 条质检与日级 30 天质检），
本机再跑 `9b_pull_hive_ads.py` 拉到本地库。后端 `/api/stats/dashboard` 只读这批表，
返回里 `source="hive"`、`hive.tables` 就是实际参与计算的表名。

回流只有这一条链路：`bigdata/datax/run_export_all.sh`（DataX），
报表库建表见 `db/dw_ddl.sql`，`dt` 可空迁移见 `db/migrate_dw_dt_null.sql`。
业务库增量迁移都在 `db/migrate_*.sql`：`migrate_password.sql`（口令字段加长）、
`migrate_order_index.sql`、`migrate_event_is_new.sql`、`migrate_goods_frozen_shelf.sql`
（商品冻结前上下架原值，解冻按原值还原，见「用户冻结/解冻」）、`migrate_dw_run.sql`
（数仓装载租约表 `t_shop_dw_run`，含 `lease_id`/`dt` 补列）、`migrate_login_fail.sql`
（登录失败计数表 `t_shop_login_fail`）、`migrate_ops_tables.sql`
（数仓取消开关、运行历史、埋点 `source` 字段）。

启动自检会兜底补齐 `visible`、限流表、埋点来源和数仓运维表；账号没有 DDL 权限时再手工执行：

```bash
mysql -uroot -p campus_market < db/migrate_dw_run.sql
mysql -uroot -p campus_market < db/migrate_login_fail.sql
mysql -uroot -p campus_market < db/migrate_ops_tables.sql
```

`t_shop_dw_run` 只有一行（`id=1`），靠 `UPDATE … WHERE running=0 OR heartbeat 超时` 抢租约；
`lease_id` 缺失时 `app/dw_state.py` 会抛 `RuntimeError` 指名要执行 `migrate_dw_run.sql`。

埋点同样来自业务库：`1b_export_event.py` 把 `t_shop_event`（现有 532,554 行）还原成
`page.log / start.log`，`mid/uid/渠道/机型` 与业务库同源；30 天窗口 PV 52,505、UV 1,877、
会话 25,781、跳出率 37.18%、2.04 页/会话（对应 `ads_traffic_overview_export_30d` 最新 dt，
UV 按 `uid` 去重，设备数另存 `dws_traffic_device_1d.devices`），
可在业务库按 `t_shop_event` 直接对账。
埋点分区按天落在 `/campus/ods/event/{page,start}/dt=…`，缺天用
`1b_export_event.py --from-dt … --to-dt …` 导出、`1c_reload_event_hdfs.sh` 推到 HDFS，
再跑 `5_run_traffic.sh` 重算。**别再用 `hdfs dfs -put -f` 覆盖分区**：`-f` 只覆盖同名文件，
分区里原有的 Flume `log.*.log.gz` 会留下来，同一天被读两遍 → PV 翻倍、跳出率塌到 0.02%。
`1c` 的做法是先删分区目录再 put，并在结束时校验每个分区只有一个数据文件；发版自检
`check_release.sh` 第 9 组会拦「导出日志与 Flume 日志混放」的分区。

演示用的历史埋点由 `etl/1a_gen_event_demo.py` 生成（固定 seed 可复现，会话页数分布
1 页 38% / 2 页 27% / 3 页 19% …，页面流转、时段峰谷、停留时长对数正态），不随包附带数据。
生成行写入 `t_shop_event.source='demo'`，`--replace` 只替换 demo 行，不删除真实埋点。

没有第二套口径：`t_ads_snapshot`、现场查业务库、旧的 `etl_check` 三条回退已全部删除，
`ads_*` 缺失时接口直接返回 503 并提示先跑 `run_all.sh`，不会悄悄换一套数据顶上。
在售/分类/校区三处数字保持同一批次计算；商品已删除的孤儿成交订单归入 `unknown` 类目，
后端显示为「其他」，避免类目汇总漏单。

### 前后端数据流

- `frontend/js/api.js`：封装所有 `/api` 请求，携带 Session Cookie。
- `frontend/js/store.js`：启动时调 `/api/bootstrap` 一次装载数据到 `state`；
  写操作后默认只调 `/api/bootstrap?light=1` 刷新私有数据（几 KB），避免每次重拉全量商品。
- 页面操作（登录、发布、收藏、留言、下单、聊天、后台审核……）全部经 API 写入 MySQL，
  不使用 localStorage。接口清单默认关闭：设 `SHOW_DOCS=1` 启动后 `/docs` 才可访问
  （演示环境打开方便答辩，真实部署保持关闭）。

---

## 🧩 目录结构

```
campus-market-backend/
├── app/
│   ├── main.py              # FastAPI 入口，注册所有路由
│   ├── config.py            # 数据库配置、分类/状态常量
│   ├── db.py                # 连接依赖与事务
│   ├── security.py          # PBKDF2-SHA256 + 服务端 Session（老 MD5 登录时自动升级）
│   ├── validation.py        # 校区 / 类目 / 成色统一校验
│   ├── serializers.py       # 行数据 -> 前端结构（含批量组装）
│   ├── ratelimit.py         # MySQL 多实例共享限流，异常降级内存
│   ├── maintenance.py       # 过期数据与孤儿图片清理
│   ├── dw_state.py          # 数仓租约 / 心跳 / 取消 / 运行历史
│   ├── schema_guard.py      # 启动自检与旧库结构兜底
│   └── routers/
│       ├── meta.py auth.py items.py favorites.py comments.py history.py
│       ├── bootstrap.py     # 一次性装载全部数据给前端
│       ├── orders.py        # 订单（下单/支付/取消/成交）
│       ├── chats.py         # 即时聊天
│       ├── ai.py            # AI 描述生成
│       ├── stats.py         # 数据统计（只读 ads_*，无兜底）
│       ├── dw.py            # 数仓元数据 / 质检 / 依赖调度 / 历史 / 取消
│       └── announces.py admin.py
├── frontend/
│   ├── index.html           # 引入 Vue / VueRouter / ElementPlus + 6 个 js
│   ├── js/
│   │   ├── api.js           # 后端 API 封装（新增）
│   │   ├── store.js         # 数据层：后端缓存 + 全部业务方法（已连库）
│   │   ├── views-market.js  # 首页 / 详情 / 公告
│   │   ├── views-user.js    # 登录 / 发布 / 个人中心 / 订单 / 后台
│   │   ├── views-chat.js    # 聊天页（新增）
│   │   └── app.js           # 根组件、路由、导航
│   ├── style.css
│   └── vendor/              # 本地化 Vue / ElementPlus 运行时
├── monitor.py               # 访问日志 + 慢查询日志（>200ms）
├── test_full.py             # 接口 + 租约并发 + 回流一致性回归
│                            # 造数器与压测脚本在 bigdata/etl 与 bigdata/datax，本目录不再列这两个文件
├── requirements.txt
└── start-server.bat         # Windows 一键启动
```

## 📝 说明

- 支付是**模拟支付**，不接真实渠道；校园内当面交付、当面验货。
- AI 描述生成默认走本地规则模板，**完全离线可用**；接外部模型需自行配置密钥。
- 数据统计图表用 `conic-gradient` 与 CSS 柱状图实现，无需额外图表库。
- 仅用于学习交流。

