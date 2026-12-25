"""常量字典与统计，方便前端去掉硬编码。"""
from fastapi import APIRouter, Depends

from ..config import (CAMPUSES, CATEGORIES, CONDITIONS, IMG_MAX, ITEM_STATUS,
                      ORDER_STATUS, PAGE_SIZE, SHELF_STATUS, TRADE_STATUS,
                      GOODS_RESERVED, GOODS_SOLD, GOODS_VISIBLE)
from ..db import get_conn, one, rows
from ..security import require_admin
from ..serializers import category_dict

router = APIRouter(tags=["字典与统计"])


@router.get("/api/meta")
def meta():
    return {"categories": CATEGORIES, "conditions": CONDITIONS, "campuses": CAMPUSES,
            "itemStatus": ITEM_STATUS, "tradeStatus": TRADE_STATUS,
            "shelfStatus": SHELF_STATUS, "orderStatus": ORDER_STATUS,
            "imgMax": IMG_MAX, "pageSize": PAGE_SIZE}


@router.get("/api/categories")
def categories(conn=Depends(get_conn)):
    return [category_dict(c) for c in rows(conn,
            "SELECT * FROM t_shop_catelog WHERE status=0 ORDER BY id")]


@router.get("/api/category-counts")
def category_counts(conn=Depends(get_conn)):
    out = {}
    for c in rows(conn, "SELECT * FROM t_shop_catelog WHERE status=0"):
        out[c["cat_key"]] = int(one(conn,
            "SELECT COUNT(*) AS n FROM t_shop_goods WHERE category=%s AND " + GOODS_VISIBLE,
            (c["cat_key"],))["n"])
    return out


def _stats(conn):
    def count(sql, params=None):
        return int(one(conn, sql, params)["n"])
    return {
        # onSale 与 Hive ADS 的 on_sale_cnt 对齐：05_ads.sql 用的是 GOODS_VISIBLE 同一条件，
        # 所以这里也必须用 VISIBLE，否则大屏 KPI（Hive 回流 5403）和首页（5395）会打架。
        "onSale": count("SELECT COUNT(*) AS n FROM t_shop_goods WHERE " + GOODS_VISIBLE),
        "reserved": count("SELECT COUNT(*) AS n FROM t_shop_goods WHERE " + GOODS_RESERVED),
        "sold": count("SELECT COUNT(*) AS n FROM t_shop_goods WHERE " + GOODS_SOLD),
        "pending": count("SELECT COUNT(*) AS n FROM t_shop_goods WHERE audit_status='pending'"),
        # 用户总数含 1 个平台管理员：2005（2004 普通 + 1 管理员）。
        # 早先用 power<90 过滤成 2004，而大屏 scale.users 是 2005，同一屏两个数打架。
        "users": count("SELECT COUNT(*) AS n FROM t_shop_user"),
        "comments": count("SELECT COUNT(*) AS n FROM t_shop_comment"),
        "announces": count("SELECT COUNT(*) AS n FROM t_shop_announce"),
        "orders": count("SELECT COUNT(*) AS n FROM t_shop_order"),
        "done": count("SELECT COUNT(*) AS n FROM t_shop_order WHERE status='done'"),
        # 成交买家数：done 是「笔数」，users 是「人数」，两者量纲不同，
        # 首页必须再给一个同量纲的买家数，否则 2005 注册 / 1922 成交买家 看着像矛盾。
        "buyers": count("SELECT COUNT(DISTINCT buyer_id) AS n FROM t_shop_order WHERE status='done'"),
    }


@router.get("/api/stats")
def stats(conn=Depends(get_conn)):
    return _stats(conn)


@router.get("/api/admin/stats")
def admin_stats(conn=Depends(get_conn), admin=Depends(require_admin)):
    return _stats(conn)
