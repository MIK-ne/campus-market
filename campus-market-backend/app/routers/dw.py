"""数仓元数据服务：分层概览 / 表级血缘 / 质量历史 / 任务清单 / 按层执行。

这一层的作用是把「数仓」从一堆脚本变成可观测的对象：
  - 前端能看到每层多少张表、多少行、最后一次谁跑的、跑了多久；
  - 血缘从 ETL 的 SQL 里自动抽（bin/lineage.py），改 SQL 重跑一次图就更新；
  - 质量校验结果（ads_dq_rule_result / _daily）有历史，不是只看「今天都过了」；
  - 管理员能在页面上触发某一层重跑，不用登机器敲 shell。

所有接口都要管理员；数仓不在同库，单开连接（管理页低频，不必进业务池）。
"""
import json
import logging
import os
import threading
import time
import uuid
from datetime import datetime, timedelta

import pymysql
from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel

from .. import dw_state
from ..config import BASE_DIR, DW_CONFIG
from ..security import require_admin

log = logging.getLogger("campus.dw")

try:
    # 触发远端装载用 SSH（paramiko）：没装依赖时模块仍可导入，点「执行」时才给出提示。
    import paramiko
except ImportError:  # pragma: no cover
    paramiko = None

router = APIRouter(tags=["数仓"])

# 数仓页的数据来源是 Hive（hadoop102）：表清单与行数由 bigdata/etl/dw_meta_export.py
# 导出成 JSON，页面只读这份快照，后端不必装 Hive 客户端，虚拟机没开也不会整页 500。
DATA = BASE_DIR / "data"
META = DATA / "dw_overview.json"
LINEAGE = DATA / "dw_lineage.json"
TASKS_CFG = DATA / "dw_tasks.json"
LAYERS = ["ODS", "DIM", "DWD", "DWS", "ADS"]
HIVE_HOST = os.getenv("HIVE_HOST", "192.168.10.102")
# 默认账号 atguigu：Hive / HDFS 在集群上只认这个账号，用 root 连上去跑 hive 会
# 因为 HADOOP_USER 不对直接失败。
HIVE_USER = os.getenv("HIVE_USER", "atguigu")
# 口令不内置默认值：演示环境（CAMPUS_DEMO=1）才回退 000000 并打告警，
# 真实部署要么设 HIVE_PASSWORD，要么启动时就会因为空口令连不上而明确报错。
DEMO_MODE = os.getenv("CAMPUS_DEMO", "0") == "1"
HIVE_PASSWORD = os.getenv("HIVE_PASSWORD") or ("000000" if DEMO_MODE else "")
if not os.getenv("HIVE_PASSWORD") and DEMO_MODE:
    log.warning("CAMPUS_DEMO=1：HIVE_PASSWORD 未设置，回退演示口令 000000（真实部署请设 CAMPUS_DEMO=0）")
HIVE_DIR = os.getenv("HIVE_DIR", "/opt/module/campus")
# 装载互斥与状态不在这里：见 app/dw_state.py（MySQL 单行表 t_shop_dw_run，多 worker 共享）
_ssh_policy_warned = False


def _new_ssh_client():
    """建 SSH 客户端。演示模式沿用 AutoAddPolicy 并告警一次；

    CAMPUS_DEMO=0 时走 known_hosts 严格校验（RejectPolicy）：主机密钥不在
    ~/.ssh/known_hosts 里就直接连不上，而不是静默接受任何主机——生产里
    AutoAddPolicy 等于放弃中间人防护。
    """
    global _ssh_policy_warned
    cli = paramiko.SSHClient()
    if DEMO_MODE:
        cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        if not _ssh_policy_warned:
            log.warning("CAMPUS_DEMO=1：SSH 未校验主机密钥（AutoAddPolicy），"
                        "真实部署请设 CAMPUS_DEMO=0 并把 hadoop102 写进 known_hosts")
            _ssh_policy_warned = True
    else:
        cli.load_system_host_keys()
        cli.set_missing_host_key_policy(paramiko.RejectPolicy())
    return cli


def _ssh_exec(cmd: str, timeout: int = 20) -> str:
    """在 hadoop102 上执行一条短命令并返回 stdout+stderr（轮询用，每次新建连接）。"""
    if paramiko is None:
        raise RuntimeError("缺少 paramiko")
    if not HIVE_PASSWORD:
        raise RuntimeError("未配置 HIVE_PASSWORD（CAMPUS_DEMO=0 时必须显式提供）")
    cli = _new_ssh_client()
    cli.connect(HIVE_HOST, 22, HIVE_USER, HIVE_PASSWORD, timeout=timeout,
                allow_agent=False, look_for_keys=False)
    try:
        _, out, err = cli.exec_command(cmd, timeout=timeout)
        return out.read().decode("utf-8", "ignore") + err.read().decode("utf-8", "ignore")
    finally:
        cli.close()


def _log_tail(n: int = 8, log_path: str = None) -> list:
    """取远程装载日志最后几行；连不上就返回空列表，不抛异常。

    log_path 每次装载不同（/tmp/dw_web_<run_id>.log）；不传时给个兜底默认值，
    方便手工排查。
    """
    path = log_path or "/tmp/dw_web.log"
    try:
        lines = [ln for ln in _ssh_exec("tail -n %d %s" % (n, path)).splitlines()
                 if ln.strip()]
        return lines[-n:]
    except Exception:
        return []


def _refresh_snapshot() -> str:
    """跑完一层后重新导出数仓页快照，返回一句人话描述结果。

    data/dw_overview.json、data/dw_lineage.json 是静态文件，不重导就会一直是
    上次导出的那份（页面上表数、行数、血缘都停在旧日期）。这两个脚本本身就是
    在 Windows 本机跑、用 paramiko 连 hadoop102 采数，所以直接在这里调一次。
    失败不影响主流程——dw_meta_export.py 采到 0 张表时自己不会覆盖旧快照，
    这里只把结果显示给用户，不能因为刷新失败把装载结果判成失败。
    """
    import subprocess
    import sys
    root = BASE_DIR.parent                       # 项目根：校园集市-上线版-v19.6
    msgs = []
    for name in ("dw_meta_export.py", "dw_lineage_export.py"):
        script = root / "bigdata" / "etl" / name
        if not script.exists():
            continue
        try:
            rc = subprocess.run([sys.executable, str(script)], cwd=str(root),
                                timeout=900, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, check=False).returncode
        except Exception as exc:
            msgs.append("%s 调用失败：%s" % (name, exc))
            continue
        if rc == 2:
            msgs.append("%s：Hive/HDFS 没起来，已保留旧快照" % name)
        elif rc == 4:
            msgs.append("%s：缺少 SSH 口令（启动时设 VM_SSH_PASSWORD），已保留旧快照" % name)
        elif rc != 0:
            msgs.append("%s 退出码 %s，快照可能没更新" % (name, rc))
        else:
            msgs.append("%s 已更新" % name)
    return "数仓页快照：" + ("；".join(msgs) if msgs else "没有可执行的导出脚本")


def dw_conn():
    """数仓连接：走 DW_CONFIG，可与业务库分处两台机器。

    连不上时返回 503 和明确的地址，而不是一个看不出原因的 500。
    """
    cfg = dict(DW_CONFIG)
    try:
        return pymysql.connect(**cfg, cursorclass=pymysql.cursors.DictCursor, autocommit=True)
    except pymysql.err.OperationalError as exc:
        raise HTTPException(
            status_code=503,
            detail="数仓连不上 %s:%s/%s —— %s（检查虚拟机是否开机、MySQL 是否允许远程、DW_* 配置）"
                   % (cfg["host"], cfg["port"], cfg["database"], exc))


def _query(sql, params=None):
    conn = dw_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params or ())
            return cur.fetchall()
    finally:
        conn.close()


def _layer_of(name):
    """层归属：ODS / DIM / DWD / DWS / ADS。

    dw_etl_log、dw_watermark 这些是调度元数据，不算数据层，
    归到内部桶「调度」，只参与计数，不出现在分层卡片里。
    """
    for p, l in (("ods_", "ODS"), ("dim_", "DIM"), ("dwd_", "DWD"),
                 ("dws_", "DWS"), ("ads_", "ADS")):
        if name.startswith(p):
            return l
    return "调度"


def _load_json(path):
    """读快照 JSON；文件缺失、被截断、内容不是对象都返回 None 并记一条日志。

    这些文件是跑批脚本写出来的，磁盘写一半、手工改坏、跑批中被读到都可能出现
    半个 JSON。这里不让 json.loads 的异常冒出去（否则整个数仓页 500、连层卡片都看不到），
    而是退化成「这份快照没有」，其余部分照常渲染。
    """
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        log.warning("快照读取失败 %s：%s", path.name, exc)
        return None
    if not isinstance(data, dict):
        log.warning("快照格式不是对象，已忽略 %s", path.name)
        return None
    return data


@router.get("/api/dw/overview")
def overview(user=Depends(require_admin)):
    """各层表数与行数：读 Hive 五层快照；调度与质检历史仍查 MySQL 元数据表。

    行数是快照里 COUNT(*) 的真值：ADS 的 _1d 表每轮整表重写、只留最新一天，
    所以 overview 只有 1 行、channel 5 行、page_top 6 行，行数等于维度取值个数，
    不代表覆盖天数；要按天看趋势请用 _30d / _daily 表。
    """
    layers, meta_info = [], {}
    snap = _load_json(META)
    if snap is not None:
        meta_info = {
            "engine": snap.get("engine", "hive"),
            "dt": snap.get("dt"),
            "generatedAt": snap.get("generatedAt"),
            "source": snap.get("source"),
            "totalRows": snap.get("totalRows", 0),
            "rowsByTable": {},
        }
        for x in snap.get("layers", []):
            layers.append({
                "layer": x["layer"],
                "db": x.get("db"),
                "tables": x.get("tables", 0),
                "rows": x.get("rows", 0),
                "names": x.get("names", []),
            })
            meta_info["rowsByTable"].update(x.get("rowsByTable", {}))

    # 快照缺失时才退回 MySQL（保证页面不白屏，但会明确标注来源）
    if not layers:
        try:
            tables = _query(
                "SELECT table_name t, table_rows r FROM information_schema.tables "
                "WHERE table_schema=%s", (os.getenv("MYSQL_DW_DB", "campus_market_dw"),))
        except Exception as exc:
            raise HTTPException(status_code=503, detail="数仓快照缺失且 MySQL 连不上：%s" % exc) from exc
        buckets = {l: {"layer": l, "tables": 0, "rows": 0, "names": []} for l in LAYERS}
        for t in tables:
            l = _layer_of(t["t"])
            if l in buckets:
                buckets[l]["tables"] += 1
                buckets[l]["rows"] += int(t["r"] or 0)
                buckets[l]["names"].append(t["t"])
        layers = [buckets[l] for l in LAYERS]
        meta_info = {"engine": "mysql", "source": "MySQL information_schema"}

    recent, quality = [], {"PASS": 0, "WARN": 0, "FAIL": 0}
    try:
        # 表级质检（12 条）优先；表级还没回流时退回日粒度（4 条）
        try:
            q = _query("SELECT status, COUNT(*) c FROM ads_dq_rule_result "
                       "WHERE dt = (SELECT MAX(dt) FROM ads_dq_rule_result) GROUP BY status")
        except Exception:
            q = _query("SELECT status, COUNT(*) c FROM ads_dq_rule_daily_export "
                       "WHERE dt = (SELECT MAX(dt) FROM ads_dq_rule_daily_export) GROUP BY status")
        for r in q:
            quality[r["status"]] = int(r["c"])
    except Exception:
        quality = {"PASS": 0, "WARN": 0, "FAIL": 0}

    # 最近装载优先取 DataX 作业日志 dw_export_log：每条带真实耗时（秒）与完成时间。
    # 该表还没由回流脚本生成时（首次部署、老版本包），退回按 ADS 表 synced_at 推断。
    try:
        for r in _query(
                "SELECT job_name, table_name, row_count, seconds, status, finished_at "
                "FROM dw_export_log WHERE dt = (SELECT MAX(dt) FROM dw_export_log) "
                "ORDER BY finished_at DESC, id DESC LIMIT 12"):
            done = r["finished_at"]
            secs = int(r["seconds"] or 0)
            # EMPTY 是「按白名单放行的 0 行」，对页面而言也是正常完成
            st = "OK" if r["status"] in ("OK", "EMPTY") else "FAILED"
            recent.append({
                "job_name": (r["table_name"] or r["job_name"]).replace("ads_", ""),
                "layer": "ADS",
                "row_count": int(r["row_count"] or 0),
                "status": st,
                "start_time": done - timedelta(seconds=secs),
                "end_time": done,
                "seconds": secs,
            })
    except Exception:
        recent = []

    if not recent:
        try:
            # 最近装载取每张回流表的 synced_at（Hive 真正跑完并导出的时间）。
            # goods_comment_rank / goods_favorite_conv 没有该列：先查 information_schema，缺列跳过，每表单独兜错。
            db = os.getenv("MYSQL_DW_DB", "campus_market_dw")
            cols = {}
            for r in _query(
                    "SELECT table_name t, COUNT(*) c FROM information_schema.columns "
                    "WHERE table_schema=%s AND column_name='synced_at' GROUP BY table_name", (db,)):
                cols[r["t"]] = int(r["c"])
            tabs = [x["t"] for x in _query(
                "SELECT table_name t FROM information_schema.tables "
                "WHERE table_schema=%s AND table_name LIKE 'ads_%%'", (db,))]
            for t in tabs:
                if not cols.get(t):
                    continue                 # 该表没有 synced_at，跳过而不是整批失败
                try:
                    r = _query("SELECT MAX(synced_at) m, COUNT(*) c FROM `%s`" % t)[0]
                except Exception:
                    continue
                if r["m"]:
                    recent.append({
                        "job_name": t.replace("ads_", ""),
                        "layer": "ADS",
                        "row_count": int(r["c"]),
                        "status": "OK",
                        "start_time": r["m"],
                        "end_time": r["m"],
                        "seconds": 0,
                    })
            recent.sort(key=lambda x: x["start_time"], reverse=True)
            recent = recent[:12]
        except Exception:
            recent = []                 # 装载日志是附加信息，缺了不影响层卡片

    tasks = []
    cfg = _load_json(TASKS_CFG) or {}
    tasks = cfg.get("tasks", [])

    return {
        "layers": layers,
        "totalTables": sum(l["tables"] for l in layers),
        "engine": meta_info.get("engine", "hive"),
        "meta": meta_info,
        "recentRuns": recent,
        "quality": quality,
        "tasks": tasks,
        "lastRun": recent[0]["start_time"].isoformat() if recent and recent[0].get("start_time") else None,
    }


@router.get("/api/dw/lineage")
def lineage(user=Depends(require_admin)):
    """表级血缘：Hive SQL 里解析出的上下游关系（data/dw_lineage.json），行数取自五层快照。"""
    if not LINEAGE.exists():
        raise HTTPException(status_code=404,
                            detail="还没有血缘文件，先跑 python bigdata/etl/dw_lineage_export.py")
    data = _load_json(LINEAGE)
    if data is None:
        raise HTTPException(status_code=503,
                            detail="血缘文件读不出来（可能正在重写），稍后刷新；重建用 python bigdata/etl/dw_lineage_export.py")

    rows = {}
    snap = _load_json(META)
    if snap is not None:
        for x in snap.get("layers", []):
            rows.update(x.get("rowsByTable", {}))

    up, down = {}, {}
    for e in data["edges"]:
        up.setdefault(e["to"], []).append(e["from"])
        down.setdefault(e["from"], []).append(e["to"])
    for n in data["nodes"]:
        t = n["table"]
        n["rows"] = rows.get(t) or rows.get(t.split(".")[-1], 0)
        n["upstream"] = sorted(set(up.get(t, [])))
        n["downstream"] = sorted(set(down.get(t, [])))
    data["generatedAt"] = time.strftime("%Y-%m-%d %H:%M:%S",
                                        time.localtime(LINEAGE.stat().st_mtime))
    return data


# 规则号 → 六性维度的显式映射。靠关键词匹配不准：
#   R07「成交金额非负」、R09「页面ID枚举合法」、R15「客单价自洽」一个关键词都不含，
#   全会掉进「完整性」，六性格子就只剩一格。
_RULE_DIMENSION = {
    # 表级 R07~R18（12 条）
    "R07": "准确性",   # 成交金额非负
    "R08": "完整性",   # 流量 mid 非空
    "R09": "有效性",   # 页面 ID 枚举合法
    "R10": "准确性",   # 埋点时间合法
    "R11": "一致性",   # DWS 校区汇总与 DWD 一致
    "R12": "一致性",   # ADS GMV = DWS 汇总
    "R13": "一致性",   # 导出 PV = DWD 明细
    "R14": "一致性",   # 成交口径跨层一致
    "R15": "准确性",   # 客单价与 GMV/成交数自洽
    "R16": "一致性",   # ADS 商品状态 = DWS
    "R17": "一致性",   # ADS 退款口径 = DWS
    "R18": "一致性",   # DWS 页面 PV = DWD 明细行数
    # 日粒度 D01~D04
    "D01": "完整性",   # 当日流量有数据
    "D02": "完整性",   # 当日 mid 非空
    "D03": "有效性",   # 当日页面 ID 枚举合法
    "D04": "准确性",   # 当日埋点时间合法
}


def _dimension_of(rule_name, rule_id=""):
    """把 Hive 质检规则归到「六性」，页面按 6 个格子展示。

    规则名里的关键词覆盖不全（R07/R09/R15 一个都不含），
    光靠关键词匹配会全落进「完整性」，六性格子就只剩一格。
    这里按规则号显式映射，含义是准的：
      R07 成交金额非负       → 准确性     R08 流量 mid 非空   → 完整性
      R09 页面 ID 枚举合法   → 有效性     R10 埋点时间合法   → 准确性
      R11 DWS 校区汇总与 DWD 一致 → 一致性  R12 ADS GMV = DWS  → 一致性
      R13 导出 PV = DWD 明细 → 一致性     R14 成交口径跨层   → 一致性
      R15 客单价自洽         → 准确性     R16 商品状态 = DWS → 一致性
      R17 退款口径 = DWS     → 一致性
    """
    if rule_id in _RULE_DIMENSION:
        return _RULE_DIMENSION[rule_id]
    for key in ("唯一", "一致", "及时", "有效", "准确"):
        if key in rule_name:
            return key + "性"
    return "完整性"


@router.get("/api/dw/quality")
def quality(days: int = Query(30, ge=1, le=365), user=Depends(require_admin)):
    """质检历史：读 Hive 质检回流表。

    表级质检（campus_ads.ads_dq_rule_result）共 12 条，R07~R18，一条 campus_ods 都不读；
    日粒度质检（campus_ads.ads_dq_rule_daily，4 条 × 30 天数据）作为趋势数据源。
    「最近一次明细」「六性分布」优先取表级，表级不在时退回日粒度。

    趋势天数由 `days` 决定：前端传 30 就拿 30 天。SQL 里的窗口必须跟着这个参数走，
    写死 INTERVAL 40 DAY 会让接口签名收 days 却不生效——请求 30 天返回 40 天。
    """
    # 最近一次质检明细：优先表级（12 条，六性维度更全），
    # 表级还没回流时退回日粒度（4 条 × 30 天）。
    try:
        latest = _query(
            "SELECT rule_id, rule_name, layer, table_name, total_cnt, fail_cnt, status, dt "
            "FROM ads_dq_rule_result "
            "WHERE dt = (SELECT MAX(dt) FROM ads_dq_rule_result) ORDER BY rule_id")
    except Exception:
        latest = []
    if not latest:
        try:
            latest = _query(
                "SELECT rule_id, rule_name, layer, table_name, total_cnt, fail_cnt, status, dt "
                "FROM ads_dq_rule_daily_export "
                "WHERE dt = (SELECT MAX(dt) FROM ads_dq_rule_daily_export) ORDER BY rule_id")
        except Exception:
            latest = []

    # 逐日趋势读日粒度质检（Hive 08b：4 条规则 × 30 天数据，dt 是普通列）。
    # 窗口右端取表内最大 dt，不用 CURDATE()：数据截止日（2026-12-16）比今天早时，
    # 以今天为基准会把最早几天截掉，30 天的数据只剩 25 天。
    try:
        rd = _query(
            "SELECT dt d, SUM(status='PASS') p, SUM(status='WARN') w, SUM(status='FAIL') f "
            "FROM ads_dq_rule_daily_export "
            "WHERE dt >= DATE_SUB((SELECT MAX(dt) FROM ads_dq_rule_daily_export), INTERVAL %s DAY) "
            "GROUP BY dt ORDER BY dt", (max(0, days - 1),))
        daily = [{"day": x["d"].isoformat(), "pass": int(x["p"] or 0),
                  "warn": int(x["w"] or 0), "fail": int(x["f"] or 0)} for x in rd]
    except Exception:
        daily = []

    if not latest and not daily:
        # 纯 Hive：Hive 质检结果缺失就报错，不读旧的 MySQL etl_check 表
        raise HTTPException(
            status_code=503,
            detail="Hive 质检结果缺失：先跑 bigdata/sql/08_dq_check.sql 与 08b_dq_daily.sql，"
                   "再用 bigdata/datax/run_export_all.sh 导出到 MySQL",
        )

    rows = []
    for r in latest:
        rows.append({
            "check_name": r["rule_name"],
            "layer": r["layer"],
            "dimension": _dimension_of(r["rule_name"] or "", r["rule_id"] or ""),
            "table_name": r["table_name"],
            "checked_rows": int(r["total_cnt"] or 0),
            "bad_rows": int(r["fail_cnt"] or 0),
            "threshold": "0",
            "status": r["status"],
            # status 三态：PASS=通过 / WARN=当次没数据可查或需人工看一眼 / FAIL=数据有问题
            # WARN 不是「不通过」，所以不能显示成「N 条不满足」，那样会让人误以为数据坏了。
            "message": {"PASS": "通过",
                        "WARN": "需关注：%s" % ("当次没有数据可查" if not int(r["total_cnt"] or 0)
                                             else "%s 条待人工确认" % r["fail_cnt"])}
                       .get(r["status"], "%s 条不满足" % r["fail_cnt"]),
            "check_time": r["dt"],
        })
    if not daily:                    # 日粒度表还没回流时，退回「最新一次」单点
        d = latest[0]["dt"]
        stat = {"day": d.isoformat(), "pass": 0, "warn": 0, "fail": 0}
        for r in latest:
            st = (r["status"] or "").upper()
            stat["pass" if st == "PASS" else ("warn" if st == "WARN" else "fail")] += 1
        daily = [stat]
    dims = {}
    for r in rows:
        dm = r["dimension"]
        slot = dims.setdefault(dm, {"dimension": dm, "total": 0, "pass": 0, "warn": 0, "fail": 0})
        slot["total"] += 1
        st = (r["status"] or "").upper()
        slot["pass" if st == "PASS" else ("warn" if st == "WARN" else "fail")] += 1
    order = ["完整性", "唯一性", "一致性", "及时性", "有效性", "准确性"]
    return {"daily": daily, "latest": rows,
            "dimensions": [dims[x] for x in order if x in dims],
            "total": len(rows), "engine": "hive"}


class RunReq(BaseModel):
    layer: str = ""
    task: str = ""
    all: bool = False
    # 指定装载日期：补跑历史、答辩按日期演示都要靠它。空串表示不指定。
    dt: str = ""
    # 默认把 tasks.json 里声明的上游依赖一起展开，避免只跑 DWS 却读旧 ODS。
    with_deps: bool = True


@router.post("/api/dw/run")
def run_layer(req: RunReq, user=Depends(require_admin)):
    """在 hadoop102 上触发某一层 / 某个任务：按 tasks.json 的依赖顺序串起来跑。"""
    if not TASKS_CFG.exists():
        raise HTTPException(status_code=503, detail="没有 dw_tasks.json，无法调度")
    cfg = _load_json(TASKS_CFG)
    if cfg is None or not cfg.get("tasks"):
        raise HTTPException(status_code=503, detail="dw_tasks.json 读取失败（内容损坏），无法调度")
    tasks = cfg["tasks"]
    by_id = {t["id"]: t for t in tasks}

    if req.all:
        picked = [t["id"] for t in tasks]
    elif req.task:
        if req.task not in by_id:
            raise HTTPException(status_code=400, detail="没有这个任务：%s" % req.task)
        picked = [req.task]
    elif req.layer:
        layer = req.layer.upper()
        if layer not in LAYERS:
            raise HTTPException(status_code=400, detail="层只能是 %s" % "/".join(LAYERS))
        picked = [t["id"] for t in tasks if t["layer"] == layer]
        if not picked:
            raise HTTPException(status_code=400, detail="%s 层没有登记任务" % layer)
    else:
        raise HTTPException(status_code=400, detail="要么给 all / layer / task")

    if req.with_deps and not req.all:
        selected = set()
        visiting = set()

        def _add_with_deps(tid):
            if tid in selected:
                return
            if tid in visiting:
                raise HTTPException(status_code=500, detail="数仓任务依赖有环：%s" % tid)
            visiting.add(tid)
            for dep in by_id[tid].get("depends", []):
                if dep in by_id:
                    _add_with_deps(dep)
            visiting.remove(tid)
            selected.add(tid)

        for tid in picked:
            _add_with_deps(tid)
        picked = [t["id"] for t in tasks if t["id"] in selected]

    if paramiko is None:
        raise HTTPException(status_code=503,
                            detail="缺少 paramiko，无法通过 SSH 触发装载：pip install paramiko")

    # 日期优先级：请求体 dt > DW_DT > 上一次装载的 dt > 今天。
    # 显式传参最高优先，其次才是环境变量，这样补跑任意日期都能直接指定。
    def _norm_dt(value, source):
        """所有来源的 dt 都走同一道校验，返回 "" 或合法的 YYYY-MM-DD。

        这个值会被替换进远端要执行的 shell 命令（tasks.json 的 ${dt}），
        所以请求体、DW_DT、上次装载记录三个来源都要过同一道校验：
        环境变量写错一个字符，就等于把任意字符串塞进 hadoop102 的命令行。
        这里额外做 strftime 回写比对，挡住 2026-1-5 / 2026-12-16x 这类半合法值。
        """
        text = (value or "").strip()
        if not text:
            return ""
        try:
            parsed = datetime.strptime(text, "%Y-%m-%d")
        except ValueError:
            parsed = None
        if parsed is None or parsed.strftime("%Y-%m-%d") != text:
            raise HTTPException(
                status_code=400,
                detail="dt 要写成 YYYY-MM-DD，收到：%r（来源：%s）" % (text, source))
        return text

    dt = _norm_dt(req.dt, "请求体 dt")
    if not dt:
        dt = _norm_dt(os.getenv("DW_DT"), "环境变量 DW_DT")
    if not dt:
        try:
            dt = _norm_dt(dw_state.snapshot().get("dt"), "上次装载记录")
        except HTTPException:
            raise
        except Exception:
            dt = ""
    if not dt:
        dt = time.strftime("%Y-%m-%d")

    # 互斥用数据库租约（app/dw_state.py）：表 t_shop_dw_run 单行，UPDATE 抢租约，
    # 心跳 30 秒一次，进程被 kill 后 180 秒自然过期；lease 是本批任务的身份。
    ok, snap = dw_state.acquire(",".join(picked), dt)
    if not ok:
        raise HTTPException(
            status_code=409,
            detail="已有装载在跑：%s（%s 开始）。等它结束或心跳超时（180 秒）后再试"
                   % (snap.get("task"), snap.get("started")))
    lease = snap["lease_id"]
    dw_state.record_start(lease, ",".join(picked), dt, operator_id=user.get("id"))

    # 远端脚本和日志每次带唯一 run_id：租约超时后新批次会覆盖同名脚本，
    # 两批共用一份日志时 __ALL_OK__ / DONE_FAIL 可能来自另一批，状态就判错了。
    run_id = uuid.uuid4().hex[:10]
    remote_sh = "/tmp/dw_run_%s.sh" % run_id
    remote_log = "/tmp/dw_web_%s.log" % run_id

    def worker():
        def _progress(res):
            dw_state.set_result(res, lease)

        def _done(res):
            try:
                _ssh_exec("rm -f %s %s" % (remote_sh, remote_log))
            except Exception:
                pass
            dw_state.record_finish(lease, res)
            dw_state.finish(res, lease)

        try:
            cli = _new_ssh_client()
            cli.connect(HIVE_HOST, 22, HIVE_USER, HIVE_PASSWORD, timeout=20,
                        allow_agent=False, look_for_keys=False)
            # 每个任务一条命令；失败即中断，后面的层没有意义
            lines = ["set -e", "source /etc/profile", "cd %s" % HIVE_DIR]
            for tid in picked:
                t = by_id[tid]
                cmd = " ".join(x.replace("${dt}", dt) for x in t["cmd"])
                if cmd.startswith("hive "):
                    cmd = cmd.replace("hive ", "hive --hiveconf hive.execution.engine=mr "
                                              "--hiveconf mapreduce.framework.name=local ", 1)
                lines.append('echo "[%s] %s"' % (tid, cmd))
                lines.append(cmd)
            lines.append('echo "__ALL_OK__"')
            script = "\n".join(lines) + "\n"
            sftp = cli.open_sftp()
            with sftp.open(remote_sh, "w") as f:
                f.write(script)
            sftp.close()
            tr = cli.get_transport()
            chan = tr.open_session()
            chan.exec_command("chmod +x %s; setsid bash %s > %s 2>&1 < /dev/null &"
                              % (remote_sh, remote_sh, remote_log))
            chan.close()
            cli.close()
            # 注意这里只是「启动成功」，不能标成跑完：Hive SQL 还在远程跑，
            # 这个状态让前端显示「装载中」，真正的结束由下面轮询日志决定。
            _progress({"ok": True, "finished": False,
                       "tail": ["已在 hadoop102 后台启动：" + ",".join(picked),
                                "日志 %s，跑到 __ALL_OK__ 才算完成" % remote_log]})
        except Exception as exc:
            _done({"ok": False, "finished": True, "tail": ["触发失败：%s" % exc]})
            return

        # 盯远程日志直到真正结束：出现 __ALL_OK__ = 全部成功；
        # 进程没了却没有这个标记 = 中途失败。最长等 60 分钟。
        deadline = time.time() + 3600
        last_beat = time.time()
        while time.time() < deadline:
            time.sleep(8)
            if dw_state.is_cancel_requested(lease):
                try:
                    _ssh_exec("pkill -f %s || true" % remote_sh)
                except Exception:
                    pass
                _done({"ok": False, "finished": True, "cancelled": True,
                       "tail": ["管理员已取消本次装载"] + _log_tail(8, remote_log)})
                return
            if time.time() - last_beat > 30:      # 续租，防止被当成死进程抢走
                if not dw_state.beat(lease):
                    # 租约已被新批次接管：本批还在远程跑，但状态归新批次了，
                    # 继续写只会互相覆盖，这里主动退出轮询。
                    log.warning("run_id=%s 的租约已被接管，停止轮询", run_id)
                    dw_state.record_finish(lease, {"ok": False, "finished": True,
                                                   "tail": ["租约已被新批次接管，停止轮询"]})
                    return
                last_beat = time.time()
            try:
                probe = _ssh_exec(
                    'grep -q "__ALL_OK__" %s && echo DONE_OK || '
                    "(pgrep -f %s >/dev/null && echo RUNNING || echo DONE_FAIL)"
                    % (remote_log, remote_sh))
            except Exception:
                continue                     # 网络抖动，下一轮再试
            if "DONE_OK" in probe:
                # 先重导快照再置 finished：前端收到「装载完成」后立刻 loadDw，
                # 那时 dw_overview.json 已经是新的，不会出现「刚跑完行数还是旧的」
                _progress({"ok": True, "finished": False,
                           "tail": ["Hive 全部跑通，正在重导数仓页快照…"] + _log_tail(8, remote_log)})
                stop_beat = threading.Event()

                def _beat_while_snapshot():
                    while not stop_beat.wait(30):
                        if not dw_state.beat(lease):
                            return

                hb = threading.Thread(target=_beat_while_snapshot, daemon=True)
                hb.start()
                try:
                    snap_msg = _refresh_snapshot()
                except Exception as exc:
                    _done({"ok": True, "finished": True,
                           "tail": ["Hive 已跑通，但快照刷新失败（旧快照保留）：%s" % exc]
                                   + _log_tail(8, remote_log)})
                    return
                finally:
                    stop_beat.set()
                    hb.join(timeout=2)
                _done({"ok": True, "finished": True,
                       "tail": [snap_msg] + _log_tail(8, remote_log)})
                return
            if "DONE_FAIL" in probe:
                _done({"ok": False, "finished": True, "tail": _log_tail(8, remote_log)})
                return
        _done({"ok": False, "finished": True,
               "tail": ["超过 60 分钟仍未结束，已停止等待"] + _log_tail(8, remote_log)})

    threading.Thread(target=worker, daemon=True).start()
    return {"ok": True, "msg": "已在 hadoop102 上开始装载，跑完刷新概览", "tasks": picked,
            "state": dw_state.snapshot()}


@router.get("/api/dw/run/status")
def run_status(user=Depends(require_admin)):
    """装载状态：读 t_shop_dw_run 那一行，任何 worker 看到的一样。"""
    return dw_state.snapshot()


@router.get("/api/dw/run/history")
def run_history(limit: int = Query(20, ge=1, le=100), user=Depends(require_admin)):
    return {"items": dw_state.history(limit)}


@router.post("/api/dw/run/cancel")
def run_cancel(user=Depends(require_admin)):
    ok = dw_state.request_cancel()
    if not ok:
        raise HTTPException(status_code=409, detail="当前没有可取消的装载")
    return {"ok": True, "msg": "已请求取消，等待远端进程退出"}
