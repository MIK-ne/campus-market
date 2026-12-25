"""数据统计大屏：主体指标来自 Hive 数仓回流表。

数据源是 campus_market_dw.ads_*（26 张 = 24 张业务 ADS + 2 张质检）。
由 bigdata/datax/run_export_all.sh 用 DataX 导进 MySQL 报表库。
同库另有 3 张辅助表（dw_etl_log / dw_watermark / etl_check），供数仓页展示装载状态，
不参与大屏指标 —— 大屏上任何一个数字都不允许绕过 ADS 直查业务库。

大屏口径：
- 主表最新 dt 作为整屏统一批次，所有表都按同一个 dt 读取；
- 整屏 payload 缓存 60 秒，避免每次刷新重复跑二十多条聚合；
- 只有 1146「表不存在」转成 503，其它数据库异常原样暴露，不再被当成 0 吞掉。

月度复购曲线读 ads_user_repurchase_monthly（与月度订单量同源，均来自累积快照），
响应中的 monthly_source 标注来源；KPI、趋势、榜单、漏斗、退款、流量、复购全部来自 Hive 回流表。
成交额只算 done（线下当面确认收货后才算成交，paid 只是已付款未交付）。
"""

import re
from datetime import datetime
from zoneinfo import ZoneInfo

import pymysql
from fastapi import APIRouter, Depends, HTTPException

from ..cache import cached
from ..config import DW_CONFIG
from ..db import get_conn, one, rows
from ..security import require_admin

HIVE_DB = DW_CONFIG.get("database") or "campus_market_dw"

try:
    _CN_TZ = ZoneInfo("Asia/Shanghai")
except Exception:
    _CN_TZ = None

router = APIRouter(prefix="/api/stats", tags=["数据统计"])


def _i(v, d=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return d


def _f(v, d=0.0):
    try:
        return round(float(v), 4)
    except (TypeError, ValueError):
        return d


def _missing_table(exc):
    """只认 1146（表不存在）。其它异常不能被当成空数据吞掉。"""
    return (isinstance(exc, pymysql.err.ProgrammingError)
            and bool(getattr(exc, "args", ()))
            and getattr(exc, "args")[0] == 1146)


def _table_name(exc):
    m = re.search(r"Table\s+'([^']+)'\s+doesn't exist", str(exc))
    return m.group(1) if m else "(未知 Hive 回流表)"


def _missing_table_error(exc):
    return HTTPException(
        status_code=503,
        detail="Hive 回流表缺失：%s。先在 hadoop102 执行 bash bigdata/etl/run_all.sh <日期>，"
               "再在本机执行 python bigdata/etl/9b_pull_hive_ads.py" % _table_name(exc),
    )


def _q1(conn, sql, args=None):
    try:
        return one(conn, sql, args) if args else one(conn, sql)
    except pymysql.err.ProgrammingError as exc:
        if _missing_table(exc):
            raise _missing_table_error(exc) from exc
        raise


def _qs(conn, sql, args=None):
    try:
        return rows(conn, sql, args) if args else rows(conn, sql)
    except pymysql.err.ProgrammingError as exc:
        if _missing_table(exc):
            raise _missing_table_error(exc) from exc
        raise


def _from_hive(conn, dt):
    """按统一批次 dt 拼出完整大屏 payload。"""
    te = _q1(conn, "SELECT * FROM " + HIVE_DB + ".ads_trade_overview_ext_1d "
                   "WHERE dt=%s", (dt,))
    if not te:
        return None

    used = ["ads_trade_overview_ext_1d"]

    # ---------- KPI ----------
    payload = {
        "source": "hive",
        "generated_at": str(te.get("synced_at") or ""),
        "data_range": dt,
        "income": round(float(te.get("gmv") or 0), 2),
        "totalOrders": _i(te.get("order_cnt")),
        "doneOrders": _i(te.get("deal_cnt")),
        "onSale": _i(te.get("on_sale_cnt")),
        "userCount": _i(te.get("user_cnt")),
        "goodsCount": _i(te.get("goods_cnt")),
        "refundAmt": round(float(te.get("refund_amt") or 0), 2),
        "netIncome": round(float(te.get("net_income") or 0), 2),
        "refundRate": _f(te.get("refund_rate")),
        "avgPrice": round(float(te.get("avg_price") or 0), 2),
    }

    # ---------- 规模 ----------
    tr = _q1(conn, "SELECT * FROM " + HIVE_DB + ".ads_traffic_overview_export_30d "
                   "WHERE dt=%s", (dt,))
    payload["scale"] = {
        "users": payload["userCount"],
        "goods": payload["goodsCount"],
        "orders": payload["totalOrders"],
        "browses": _i(tr.get("pv")) if tr else 0,
    }

    # ---------- 类目分布 ----------
    cats = _qs(conn,
               "SELECT a.category AS cat_key, a.on_sale_cnt AS count, a.sold_cnt AS sold, "
               "a.deal_cnt, a.gmv, c.name AS label, c.g2 AS color "
               "FROM " + HIVE_DB + ".ads_goods_category_1d a "
               "LEFT JOIN t_shop_catelog c ON c.cat_key = a.category "
               "WHERE a.dt=%s "
               "ORDER BY a.on_sale_cnt DESC", (dt,))
    if cats:
        used.append("ads_goods_category_1d")
    payload["byCategory"] = [{
        "key": c.get("cat_key"),
        "label": ("其他" if c.get("cat_key") in (None, "", "unknown") else (c.get("label") or c.get("cat_key"))),
        "color": c.get("color") or "#cfeade",
        "count": _i(c.get("count")),
        "sold": _i(c.get("sold")),
    } for c in cats]

    # ---------- 校区商品分布 / 校区成交榜 ----------
    cg = _qs(conn, "SELECT campus, goods_count FROM " + HIVE_DB + ".ads_trade_campus_1d "
                   "WHERE dt=%s "
                   "ORDER BY goods_count DESC", (dt,))
    if cg:
        used.append("ads_trade_campus_1d")
    payload["byCampus"] = [{"label": r.get("campus"), "count": _i(r.get("goods_count"))}
                           for r in cg]

    cr = _qs(conn, "SELECT campus, deal_cnt, gmv FROM " + HIVE_DB + ".ads_campus_trade_1d "
                   "WHERE dt=%s "
                   "ORDER BY gmv DESC", (dt,))
    if cr:
        used.append("ads_campus_trade_1d")
    # DWS 已按 COALESCE 归并过；后端再兜一次，防止旧批次或脏数据把「未知校区」带上大屏。
    merged = {}
    for r in cr:
        name = r.get("campus") or "校外周边"
        if name == "未知校区":
            name = "校外周边"
        row = merged.setdefault(name, {"campus": name, "income": 0.0, "orders": 0})
        row["income"] = round(row["income"] + float(r.get("gmv") or 0), 2)
        row["orders"] += _i(r.get("deal_cnt"))
    payload["campusRank"] = sorted(merged.values(), key=lambda x: -x["income"])

    # ---------- 近 7 日订单趋势 ----------
    t7 = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_order_trend_7d "
                   "WHERE dt=%s "
                   "ORDER BY stat_date", (dt,))
    if t7:
        used.append("ads_order_trend_7d")
    payload["days"] = [{"label": r.get("label"),
                        "orders": _i(r.get("order_cnt")),
                        "done": _i(r.get("done_cnt"))} for r in t7]

    # ---------- 卖家榜 ----------
    seller = _qs(conn,
                 "SELECT a.rank_no, a.user_id, a.nickname, a.sold_cnt, a.income, "
                 "u.color AS color "
                 "FROM " + HIVE_DB + ".ads_seller_rank_1d a "
                 "LEFT JOIN t_shop_user u ON u.id = a.user_id "
                 "WHERE a.dt=%s "
                 "ORDER BY a.rank_no", (dt,))
    if seller:
        used.append("ads_seller_rank_1d")
    payload["sellerRank"] = [{
        "userId": _i(r.get("user_id")),
        "nickname": r.get("nickname"),
        "color": r.get("color") or "#8fb8a6",
        "sold": _i(r.get("sold_cnt")),
        "income": round(float(r.get("income") or 0), 2),
        "user": {"id": _i(r.get("user_id")), "nickname": r.get("nickname"),
                 "color": r.get("color") or "#8fb8a6"},
    } for r in seller]

    # ---------- 漏斗 ----------
    fn = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_funnel_1d "
                   "WHERE dt=%s "
                   "ORDER BY step_no", (dt,))
    if fn:
        used.append("ads_funnel_1d")
    payload["funnel"] = [{"step_no": _i(r.get("step_no")),
                          "step_name": r.get("step_name"),
                          "user_cnt": _i(r.get("user_cnt")),
                          "event_cnt": _i(r.get("event_cnt")),
                          "conv_rate": _f(r.get("conv_rate"))} for r in fn]

    # ---------- 留存 ----------
    rt = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_user_retention_1d "
                   "WHERE dt=%s "
                   "ORDER BY cohort_month", (dt,))
    if rt:
        used.append("ads_user_retention_1d")
    payload["retention"] = [{"cohort_month": r.get("cohort_month"),
                             "cohort_users": _i(r.get("cohort_users")),
                             "retained_users": _i(r.get("retained_users")),
                             "retention_rate": _f(r.get("retention_rate"))} for r in rt]

    # ---------- 商品周转 ----------
    cy = _qs(conn,
             "SELECT a.category, a.avg_days, a.deal_cnt, a.bucket, c.name AS label "
             "FROM " + HIVE_DB + ".ads_goods_cycle_1d a "
             "LEFT JOIN t_shop_catelog c ON c.cat_key = a.category "
             "WHERE a.dt=%s "
             "ORDER BY a.deal_cnt DESC", (dt,))
    if cy:
        used.append("ads_goods_cycle_1d")
    payload["goodsCycle"] = [{"category": r.get("category"),
                              "label": r.get("label") or r.get("category"),
                              "avg_days": round(float(r.get("avg_days") or 0), 2),
                              "deal_cnt": _i(r.get("deal_cnt")),
                              "bucket": r.get("bucket")} for r in cy]

    # ---------- 月度订单 ----------
    mo = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_monthly_order "
                   "WHERE dt=%s "
                   "ORDER BY month", (dt,))
    if mo:
        used.append("ads_monthly_order")
    payload["monthlyOrders"] = [{"month": r.get("month"), "orders": _i(r.get("orders"))}
                                for r in mo]

    # ---------- 复购 ----------
    rp = _q1(conn, "SELECT * FROM " + HIVE_DB + ".ads_user_repurchase_1d "
                   "WHERE dt=%s", (dt,))
    if rp:
        used.append("ads_user_repurchase_1d")
    # 月度复购曲线：读 ads_user_repurchase_monthly（与 ads_monthly_order 同源，
    # 都从 dwd_trade_order_acc 全表按月聚合），口径可追溯到同一张 ADS 表。
    monthly = []
    for r in _qs(conn,
                 "SELECT month, buyer_cnt, repeat_cnt, repurchase_rate "
                 "FROM " + HIVE_DB + ".ads_user_repurchase_monthly "
                 "WHERE dt=%s ORDER BY month", (dt,)):
        monthly.append({"month": str(r.get("month")),
                        "buyers": _i(r.get("buyer_cnt")),
                        "repeat_buyers": _i(r.get("repeat_cnt")),
                        "rate": _f(r.get("repurchase_rate"))})
    if monthly:
        used.append("ads_user_repurchase_monthly")
    payload["repurchase"] = {
        "window_days": _i(rp.get("window_days"), 30) if rp else 30,
        "buyers": _i(rp.get("buyer_cnt")) if rp else 0,
        "repeat_buyers": _i(rp.get("repeat_cnt")) if rp else 0,
        "rate": _f(rp.get("repurchase_rate")) if rp else 0,
        "stat_date": str(rp.get("dt") or "") if rp else "",
        "monthly": monthly,
        "monthly_source": "hive:ads_user_repurchase_monthly" if monthly else "",
    }

    # ---------- 退款 ----------
    rf = _q1(conn, "SELECT * FROM " + HIVE_DB + ".ads_refund_analysis_1d "
                   "WHERE dt=%s", (dt,))
    reason = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_refund_reason_1d "
                       "WHERE dt=%s "
                       "ORDER BY cnt DESC", (dt,))
    if rf:
        used.append("ads_refund_analysis_1d")
    if reason:
        used.append("ads_refund_reason_1d")
    payload["refund"] = {
        "cnt": _i(rf.get("refund_cnt")) if rf else 0,
        "amount": round(float(rf.get("refund_amt") or 0), 2) if rf else 0,
        "agreedCnt": _i(rf.get("agreed_cnt")) if rf else 0,
        "agreedAmount": round(float(rf.get("agreed_amt") or 0), 2) if rf else 0,
        "rate": _f(rf.get("refund_rate")) if rf else 0,
        "fullCnt": _i(rf.get("full_cnt")) if rf else 0,
        "avgHandleHours": round(float(rf.get("avg_handle_hours") or 0), 2) if rf else 0,
        "topReason": (rf.get("top_reason") if rf else "") or "",
        "reason": [{"reason": r.get("reason"), "cnt": _i(r.get("cnt")),
                    "amount": round(float(r.get("amount") or 0), 2),
                    "share": _f(r.get("share")),
                    "agreeRate": _f(r.get("agree_rate"))} for r in reason],
    }

    # ---------- 流量 ----------
    daily = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_traffic_daily_30d "
                      "WHERE dt=%s "
                      "ORDER BY stat_date", (dt,))
    if daily:
        used.append("ads_traffic_daily_30d")
    ch = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_traffic_channel_1d "
                   "WHERE dt=%s "
                   "ORDER BY session_cnt DESC", (dt,))
    if ch:
        used.append("ads_traffic_channel_1d")
    pth = _qs(conn, "SELECT * FROM " + HIVE_DB + ".ads_traffic_path_1d "
                    "WHERE dt=%s "
                    "ORDER BY session_cnt DESC LIMIT 10", (dt,))
    if pth:
        used.append("ads_traffic_path_1d")

    if tr:
        used.append("ads_traffic_overview_export_30d")
        pv, uv = _i(tr.get("pv")), _i(tr.get("uv"))
        sessions = _i(tr.get("session_cnt"))
        ordered = sum(_i(p.get("conv_cnt")) for p in pth) if pth else 0
        payload["traffic"] = {
            "days": _i(tr.get("stat_days"), 30),
            "pv": pv, "uv": uv, "sessions": sessions,
            "bounceRate": round(float(tr.get("jump_rate") or 0) / 100.0, 4),
            "avgStay": round(float(tr.get("avg_page_sec") or 0), 2),
            "pagesPerSession": round(float(tr.get("pages_per_session") or 0), 2),
            "pvPerUv": round(pv / uv, 2) if uv else 0,
            "orderedSession": ordered,
            "sessionConv": round(ordered / sessions, 4) if sessions else 0,
            "channel": [{"channel": c.get("channel"),
                         "sessions": _i(c.get("session_cnt")),
                         "users": _i(c.get("uv")),
                         "bounceRate": round(float(c.get("jump_rate") or 0) / 100.0, 4),
                         "avgPages": 0,
                         "convRate": 0,
                         "share": round(_i(c.get("session_cnt")) / sessions, 4) if sessions else 0}
                        for c in ch],
            "trend": [{"day": str(r.get("stat_date")).replace("-", "/")[5:],
                       "label": str(r.get("stat_date"))[5:].replace("-", "/").lstrip("0"),
                       "pv": _i(r.get("pv")), "uv": _i(r.get("uv")),
                       "sessions": _i(r.get("session_cnt"))} for r in daily],
            "path": [{"path": p.get("path"), "sessions": _i(p.get("session_cnt")),
                      "convCnt": _i(p.get("conv_cnt")), "convRate": _f(p.get("conv_rate")),
                      "share": _f(p.get("path_share")),
                      "avgPages": round(float(p.get("avg_pages") or 0), 2)} for p in pth],
        }

    # ---------- 规律实测值 ----------
    rules = {}
    kr = _qs(conn, "SELECT k, v FROM " + HIVE_DB + ".ads_dashboard_rules "
                   "WHERE dt=%s", (dt,))
    if kr:
        used.append("ads_dashboard_rules")
        rules = {r.get("k"): r.get("v") for r in kr}

    def _num(key):
        try:
            return float(rules.get(key) or 0)
        except (TypeError, ValueError):
            return 0.0

    if _num("订单_3月"):
        rules["订单_9月比3月倍数"] = round(_num("订单_9月") / _num("订单_3月"), 2)
    if _num("发布_3月"):
        rules["发布_6月比3月倍数"] = round(_num("发布_6月") / _num("发布_3月"), 2)

    if daily:
        wk_pv = [_i(r.get("pv")) for r in daily
                 if datetime.strptime(str(r.get("stat_date")), "%Y-%m-%d").weekday() < 5]
        we_pv = [_i(r.get("pv")) for r in daily
                 if datetime.strptime(str(r.get("stat_date")), "%Y-%m-%d").weekday() >= 5]
        if wk_pv:
            rules["工作日单日均浏览"] = round(sum(wk_pv) / len(wk_pv))
        if we_pv:
            rules["周末单日均浏览"] = round(sum(we_pv) / len(we_pv))
        if wk_pv and we_pv:
            # 工作日均值做分母：若这些天的 pv 全是 0（回流残缺/只导了空分区），除零会让整页 500
            wk_avg = sum(wk_pv) / len(wk_pv)
            if wk_avg:
                rules["周末比工作日高百分比"] = round(
                    (sum(we_pv) / len(we_pv) - wk_avg) / wk_avg * 100, 1)
    payload["rules"] = rules

    meta = {
        "layer": "hive",
        "dt": dt,
        "syncedAt": str(te.get("synced_at") or ""),
        "tables": used,
        "tableCount": len(used),
    }
    return {"payload": payload, "meta": meta}


@router.get("/dashboard")
def dashboard(admin=Depends(require_admin), conn=Depends(get_conn)):
    # 主表最大 dt 即整屏统一批次；主表缺失同样转 503。
    dt_row = _q1(conn, "SELECT MAX(dt) AS d FROM " + HIVE_DB + ".ads_trade_overview_ext_1d")
    dt = str((dt_row or {}).get("d") or "")
    if not dt:
        raise HTTPException(
            status_code=503,
            detail="Hive 回流表无数据：ads_trade_overview_ext_1d。先跑 bigdata/etl/run_all.sh，"
                   "再跑 bigdata/etl/9b_pull_hive_ads.py",
        )

    hive = cached("stats:%s:%s" % (HIVE_DB, dt), 60, lambda: _from_hive(conn, dt))
    if hive:
        p = hive["payload"]
        return {
            "source": "hive",
            "hive": hive["meta"],
            "generatedAt": p.get("generated_at"),
            "dataRange": p.get("data_range"),
            "scale": p.get("scale"),
            "income": p.get("income", 0),
            "avgPrice": p.get("avgPrice", 0),
            "totalOrders": p.get("totalOrders", 0),
            "doneOrders": p.get("doneOrders", 0),
            "onSale": p.get("onSale", 0),
            "userCount": p.get("userCount", 0),
            "goodsCount": p.get("goodsCount", 0),
            "byCategory": p.get("byCategory", []),
            "byCampus": p.get("byCampus", []),
            "campusRank": p.get("campusRank", []),
            "days": p.get("days", []),
            "sellerRank": p.get("sellerRank", []),
            "funnel": p.get("funnel", []),
            "retention": p.get("retention", []),
            "goodsCycle": p.get("goodsCycle", []),
            "monthlyOrders": p.get("monthlyOrders", []),
            "rules": p.get("rules", {}),
            "repurchase": p.get("repurchase", {}),
            "refundAmt": p.get("refundAmt", 0),
            "netIncome": p.get("netIncome", 0),
            "refundRate": p.get("refundRate", 0),
            "refund": p.get("refund"),
            "traffic": p.get("traffic"),
        }

    raise HTTPException(
        status_code=503,
        detail="Hive 回流表无数据：先在 hadoop102 执行 bash bigdata/etl/run_all.sh <日期>，"
               "再在本机执行 python bigdata/etl/9b_pull_hive_ads.py",
    )


# ---------------------------------------------------------------- 商品互动与页面停留
# 三张 ADS 回流表按大屏同一批次 dt 读取：
#   ads_goods_comment_rank_1d   商品留言明细（每行一个商品），接口内按大类汇总后输出
#   ads_goods_favorite_conv_1d  收藏 → 成交转化（每行一个商品：收藏数、已售、转化率）
#   ads_traffic_page_top_1d     页面 PV / UV / 平均停留
# dt 取主表 MAX(dt)，与 KPI、趋势图同一批数据，口径不另立一套。

def _big_dt(conn):
    r = _q1(conn, "SELECT MAX(dt) AS d FROM " + HIVE_DB + ".ads_trade_overview_ext_1d")
    d = (r or {}).get("d")
    if not d:
        raise HTTPException(
            status_code=503,
            detail="Hive 回流表无数据：ads_trade_overview_ext_1d。先跑 bigdata/etl/run_all.sh 与 9b_pull_hive_ads.py",
        )
    return str(d)


@router.get("/engagement")
def engagement(admin=Depends(require_admin), conn=Depends(get_conn)):
    dt = _big_dt(conn)

    # 留言热度按「大类」汇总，不落到具体商品：
    #   ads_goods_comment_rank_1d 是商品级明细，这里 GROUP BY category 再求一次；
    #   comment_cnt 可直接求和，avg_content_len 用留言条数加权，避免短标题商品拉偏均值；
    #   commenter_cnt 是商品内去重人数，跨商品会重复计数，因此改报「涉及商品数」更准。
    cm = _qs(conn,
             "SELECT a.category AS cat_key, c.name AS label, "
             "       COUNT(*) AS goods_cnt, "
             "       SUM(a.comment_cnt) AS comment_cnt, "
             "       ROUND(SUM(a.avg_content_len * a.comment_cnt) "
             "             / NULLIF(SUM(a.comment_cnt), 0), 1) AS avg_content_len "
             "FROM " + HIVE_DB + ".ads_goods_comment_rank_1d a "
             "LEFT JOIN t_shop_catelog c ON c.cat_key = a.category "
             "WHERE a.dt=%s GROUP BY a.category, c.name "
             "ORDER BY comment_cnt DESC LIMIT 10", (dt,))
    comment = [{"category": ("其他" if r.get("cat_key") in (None, "", "unknown")
                             else (r.get("label") or r.get("cat_key"))),
                "categoryKey": r.get("cat_key"),
                "title": ("其他" if r.get("cat_key") in (None, "", "unknown")
                          else (r.get("label") or r.get("cat_key"))),
                "goodsCnt": _i(r.get("goods_cnt")),
                "cnt": _i(r.get("comment_cnt")),
                "avgLen": round(float(r.get("avg_content_len") or 0), 1)}
               for r in cm]

    fv = _qs(conn,
             "SELECT goods_id, goods_title, category, fav_cnt, fav_user_cnt, sold_cnt, conv_rate "
             "FROM " + HIVE_DB + ".ads_goods_favorite_conv_1d "
             "WHERE dt=%s AND fav_cnt > 0 ORDER BY fav_cnt DESC LIMIT 400", (dt,))
    favorite = [{"goodsId": _i(r.get("goods_id")), "title": r.get("goods_title"),
                 "category": r.get("category"), "fav": _i(r.get("fav_cnt")),
                 "favUsers": _i(r.get("fav_user_cnt")), "sold": _i(r.get("sold_cnt")),
                 "conv": round(float(r.get("conv_rate") or 0), 4)} for r in fv]

    pg = _qs(conn, "SELECT page_id, pv, uv, avg_duration "
                   "FROM " + HIVE_DB + ".ads_traffic_page_top_1d "
                   "WHERE dt=%s ORDER BY pv DESC", (dt,))
    page = [{"pageId": r.get("page_id"), "pv": _i(r.get("pv")), "uv": _i(r.get("uv")),
             "avgDuration": round(float(r.get("avg_duration") or 0), 1)} for r in pg]

    return {"source": "hive", "dt": dt, "comment": comment,
            "favorite": favorite, "page": page}
