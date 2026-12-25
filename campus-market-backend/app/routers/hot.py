"""数仓结果反哺业务：把 ADS 回流表直接读给前台用。

数仓的最终去向是报表与业务看板。这里做同一件事，
只是把看板换成前台首页：热榜的口径与大屏完全一致，都取 campus_market_dw.ads_*，
不查业务库现算，避免“大屏一个数、首页另一个数”。

另附一个卖家信任标识接口：已完成订单数与在校身份来自业务库，是实时值，
不适合放进 T+1 的数仓回流，所以单独走轻量查询（每页最多 60 个卖家，一次 IN 查完）。
"""
import logging

from fastapi import APIRouter, Depends, Query

from ..cache import cached
from ..config import DW_CONFIG
from ..db import get_conn, rows

log = logging.getLogger("campus.hot")

router = APIRouter(prefix="/api", tags=["数仓反哺"])

# 与 stats.py / hive.py 同源，不各自写死库名
HIVE_DB = DW_CONFIG.get("database") or "campus_market_dw"


def _i(v, d=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return d


def _f(v, d=0.0):
    try:
        return round(float(v), 2)
    except (TypeError, ValueError):
        return d


@router.get("/hot/board")
def hot_board(conn=Depends(get_conn)):
    """首页热榜：类目成交榜 + 卖家成交榜，全部来自 Hive ADS 回流表。

    回流表还没同步时返回空列表，前端隐藏该模块，不抛错——首页不能因为数仓没跑就白屏。
    热榜是 T+1 数据、每天只变一次，但每个访客进首页都会调，所以缓 60 秒：
    两条聚合带 JOIN 的查询只付一次，之后直接复用。
    """
    def _load():
        # 回流表可能还没同步，也可能表结构没跟上：必须兜住并返回空列表（docstring 的约定），
        # 否则 1146 会把首页热榜连同整个模块打成 500。
        try:
            cats = rows(
                conn,
                "SELECT a.category AS key_, a.on_sale_cnt, a.sold_cnt, a.deal_cnt, a.gmv, "
                "c.name AS label, c.g2 AS color "
                "FROM " + HIVE_DB + ".ads_goods_category_1d a "
                "LEFT JOIN t_shop_catelog c ON c.cat_key = a.category "
                "WHERE a.dt = (SELECT MAX(dt) FROM " + HIVE_DB + ".ads_goods_category_1d) "
                "ORDER BY a.sold_cnt DESC, a.on_sale_cnt DESC LIMIT 6",
            )
            sellers = rows(
                conn,
                "SELECT a.user_id, a.nickname, a.sold_cnt, a.income, u.college, u.campus "
                "FROM " + HIVE_DB + ".ads_seller_rank_1d a "
                "LEFT JOIN t_shop_user u ON u.id = a.user_id "
                "WHERE a.dt = (SELECT MAX(dt) FROM " + HIVE_DB + ".ads_seller_rank_1d) "
                "ORDER BY a.rank_no LIMIT 5",
            )
        except Exception as exc:
            log.warning("热榜读回流表失败，按空榜返回：%s", exc)
            return {"source": "ads", "categories": [], "sellers": []}
        return {
            "source": "ads",
            "categories": [{
                "key": r.get("key_"),
                "label": r.get("label") or r.get("key_"),
                "color": r.get("color") or "#cfeade",
                "onSale": _i(r.get("on_sale_cnt")),
                "sold": _i(r.get("sold_cnt")),
            } for r in cats],
            "sellers": [{
                "userId": _i(r.get("user_id")),
                "nickname": r.get("nickname"),
                "sold": _i(r.get("sold_cnt")),
                "income": _f(r.get("income")),
                "college": r.get("college") or "",
                "campus": r.get("campus") or "",
            } for r in sellers],
        }

    return cached("hot:board", 60, _load)


@router.get("/trust/sellers")
def seller_trust(ids: str = Query("", description="卖家 ID，逗号分隔，最多 60 个"),
                 conn=Depends(get_conn)):
    """商品卡片上的信任标识：已完成交易数 + 在校身份。

    在校身份取自注册时填写的 college / campus，两条都有才算“已认证在校生”，
    不做额外审核接口——答辩时也说得清：这是注册信息，不是模型编的信用分。
    """
    id_list = []
    for part in (ids or "").split(","):
        part = part.strip()
        if part.isdigit() and int(part) > 0:
            id_list.append(int(part))
    id_list = list(dict.fromkeys(id_list))[:60]
    if not id_list:
        return {"sellers": {}}

    marks = ",".join(["%s"] * len(id_list))
    sold = rows(conn, "SELECT seller_id, COUNT(*) AS n FROM t_shop_order "
                      "WHERE status = 'done' AND seller_id IN (" + marks + ") "
                      "GROUP BY seller_id", tuple(id_list))
    users = rows(conn, "SELECT id, college, campus FROM t_shop_user "
                       "WHERE id IN (" + marks + ")", tuple(id_list))
    sold_map = {int(r["seller_id"]): _i(r.get("n")) for r in sold}
    out = {}
    for u in users:
        uid = int(u["id"])
        college = (u.get("college") or "").strip()
        campus = (u.get("campus") or "").strip()
        out[str(uid)] = {
            "sold": sold_map.get(uid, 0),
            "college": college,
            "campus": campus,
            "verified": bool(college and campus),
        }
    return {"sellers": out}
