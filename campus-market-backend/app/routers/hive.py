"""Hive 数仓回流数据的只读接口（唯一数据来源）。

链路：业务库 + 埋点 → Python 导出 → HDFS → Hive（ODS/DIM/DWD/DWS/ADS）
      → datax/run_export_all.sh（DataX）导出 → campus_market_dw.ads_*
      →（后端连的不是 VirtualBox 那台时，再跑 etl/9b_pull_hive_ads.py 拉过来）
      → 这里读 → 前端「数仓」页（挂在管理员后台，两个接口都要求管理员身份）。

为什么不在这里直接查 Hive：一条 MR 查询 5~30 秒，页面等不起；
电商数仓的标准做法就是 ADS 导出到 MySQL/ClickHouse 供 BI 查询。
所以 synced_at 表示「数仓最后一次跑完并回流的时刻」，前端要显示它，
让用户知道这批数是批量算出来的，不是实时。

口径来源只有一个：Hadoop/Hive 算的（pv/uv/会话/路径/机型/交易都有完整链路）。
没有第二套 MySQL 口径，回流表缺失时接口直接报错。
"""
import os

from fastapi import APIRouter, Depends

from ..config import DW_CONFIG
from ..db import get_conn, one, rows
from ..security import require_admin

router = APIRouter(prefix="/api/hive", tags=["Hive 数仓"])

# 回流表落在同实例另一个库；库名统一从 DW_CONFIG 取，和 dw.py / stats.py 一个来源
DW_DB = DW_CONFIG.get("database") or "campus_market_dw"

# Hadoop/Hive 集群地址，只用于前端那句「这个数是什么机器算的」。
# 不能拿 MYSQL_CONFIG["host"] 顶替：后端连的是 MySQL，Hive 在另一台虚拟机上。
HIVE_HOST = os.getenv("HIVE_HOST", "192.168.10.102")

# 表名集中一处，前端也按这个 key 找块
TABLES = {
    "overview": "ads_traffic_overview_export_30d",
    "channel": "ads_traffic_channel_1d",
    "page": "ads_traffic_page_top_1d",
    "path": "ads_traffic_path_1d",
    # 交易总览统一读 ext：/api/stats/dashboard 用的也是这一张（12 个 KPI），
    # 读 6 列的旧表会让「数据统计」与「数仓」页的订单数/GMV 对不上。
    "trade": "ads_trade_overview_ext_1d",
    "start": "ads_traffic_start_1d",
    "device": "ads_traffic_device_top_1d",
}


def _t(key):
    """带库名的表名。库名走环境变量，所以不能写成常量拼死。"""
    return DW_DB + "." + TABLES[key]


@router.get("/overview")
def hive_overview(user=Depends(require_admin), conn=Depends(get_conn)):
    """一次返回 7 张回流表的当日数据；没跑过回流时 available=false。"""
    try:
        head = one(conn, "SELECT MAX(dt) AS dt FROM " + _t("overview"))
    except Exception as exc:                    # 表还没建：没跑过导出
        return {"available": False,
                "reason": "ads_* 未生成，先跑 bigdata/datax/run_export_all.sh",
                "detail": str(exc)[:200]}
    if not head or not head.get("dt"):
        return {"available": False, "reason": "ads_traffic_overview_export_30d 为空"}

    dt = head["dt"]
    # 7 张表逐个容错：任何一张缺表或字段不一致只空一块，并在 missing 里标出是哪张，
    # 其余指标照常返回，不会整页 500。
    missing = []

    def _one_of(key, sql):
        try:
            return one(conn, sql, (dt,)) or {}
        except Exception as exc:
            missing.append({"table": TABLES[key], "error": str(exc)[:120]})
            return {}

    def _rows_of(key, sql):
        try:
            return rows(conn, sql, (dt,))
        except Exception as exc:
            missing.append({"table": TABLES[key], "error": str(exc)[:120]})
            return []

    ov = _one_of("overview", "SELECT * FROM " + _t("overview") + " WHERE dt=%s")
    ch = _rows_of("channel", "SELECT * FROM " + _t("channel") + " WHERE dt=%s "
                  "ORDER BY session_cnt DESC")
    pg = _rows_of("page", "SELECT * FROM " + _t("page") + " WHERE dt=%s "
                  "ORDER BY pv DESC")
    ph = _rows_of("path", "SELECT * FROM " + _t("path") + " WHERE dt=%s "
                  "ORDER BY session_cnt DESC")
    tr = _one_of("trade", "SELECT * FROM " + _t("trade") + " WHERE dt=%s")
    st = _rows_of("start", "SELECT * FROM " + _t("start") + " WHERE dt=%s "
                  "ORDER BY starts DESC")
    dv = _rows_of("device", "SELECT * FROM " + _t("device") + " WHERE dt=%s "
                  "ORDER BY rank_no")

    # 会话路径的占比分母是全量会话（Top20 之外还有长尾），前端进度条按 path_share 画
    def _f(v):
        return float(v) if v is not None else None

    return {
        "available": True,
        "source": "hive",
        "engine": "Hadoop 3.3.4 + Hive 3.1.3 @ %s" % HIVE_HOST,
        "dt": str(dt),
        "degraded": bool(missing),
        "missing": missing,
        # overview 这一行是近 N 日的滚动汇总（Hive ads_traffic_overview_nd），
        # 不是单日快照；前端按这三项标注口径，避免把 30 天 PV 当成当天。
        "stat_days": ov.get("stat_days") or 1,
        "from_dt": str(ov.get("from_dt")) if ov.get("from_dt") else None,
        "to_dt": str(ov.get("to_dt")) if ov.get("to_dt") else None,
        "synced_at": ov.get("synced_at").strftime("%Y-%m-%d %H:%M:%S") if ov.get("synced_at") else None,
        "overview": {
            "pv": ov.get("pv"), "uv": ov.get("uv"),
            "session_cnt": ov.get("session_cnt"),
            "jump_rate": _f(ov.get("jump_rate")),
            "pages_per_session": _f(ov.get("pages_per_session")),
            "avg_page_sec": _f(ov.get("avg_page_sec")),
        },
        "channel": [{"channel": r["channel"], "pv": r["pv"], "uv": r["uv"],
                     "session_cnt": r["session_cnt"], "jump_rate": _f(r["jump_rate"])}
                    for r in ch],
        "page": [{"page_id": r["page_id"], "pv": r["pv"], "uv": r["uv"],
                  "avg_duration": _f(r["avg_duration"])} for r in pg],
        "path": [{"path": r["path"], "session_cnt": r["session_cnt"],
                  "user_cnt": r["user_cnt"], "conv_cnt": r["conv_cnt"],
                  "conv_rate": _f(r["conv_rate"]), "avg_pages": _f(r["avg_pages"]),
                  "path_share": _f(r["path_share"])} for r in ph],
        "trade": {"order_cnt": tr.get("order_cnt"), "deal_cnt": tr.get("deal_cnt"),
                  "gmv": _f(tr.get("gmv")), "avg_price": _f(tr.get("avg_price")),
                  "on_sale_cnt": tr.get("on_sale_cnt"), "sold_cnt": tr.get("sold_cnt")},
        "start": [{"channel": r["channel"], "entry": r["entry"], "starts": r["starts"],
                   "users": r["users"], "devices": r["devices"],
                   "avg_loading_ms": r["avg_loading_ms"], "ad_starts": r["ad_starts"],
                   "err_starts": r["err_starts"]} for r in st],
        "device": [{"rank_no": r["rank_no"], "brand": r["brand"], "model": r["model"],
                    "os": r["os"], "pv": r["pv"], "uv": r["uv"],
                    "pv_ratio": _f(r["pv_ratio"])} for r in dv],
    }


@router.get("/tables")
def hive_tables(user=Depends(require_admin), conn=Depends(get_conn)):
    """回流表清单与行数：给「数仓」页证明 Hadoop 那套真的接上了。"""
    out = []
    for key, tbl in TABLES.items():
        try:
            r = one(conn, "SELECT COUNT(*) AS n, MAX(dt) AS dt, MAX(synced_at) AS ts "
                     "FROM " + DW_DB + "." + tbl)
            out.append({"key": key, "table": tbl, "exists": True,
                        "rows": r["n"], "dt": str(r["dt"]) if r.get("dt") else None,
                        "synced_at": r["ts"].strftime("%Y-%m-%d %H:%M:%S") if r.get("ts") else None})
        except Exception:
            out.append({"key": key, "table": tbl, "exists": False,
                        "rows": 0, "dt": None, "synced_at": None})
    return {"tables": out}
