"""一次性数据装载：前端 store.js 启动时拉取数据填充本地缓存。

前端组件读 Store.publicItems / itemById 等同步接口，启动时把数据从后端灌进 state，
写操作再逐个换成 /api 请求。

私有数据（收藏 / 历史 / 订单 / 会话 / 消息）只返回当前登录用户的部分；
未登录时这些字段返回空数组，公开数据照常返回。
"""
from fastapi import APIRouter, Depends

from ..cache import cached
from ..db import SQL_PH, get_conn, one, rows
from ..security import current_user
from ..serializers import (
    ts,
    announce_dict, conversation_dicts,
    items_dict, message_dict, order_dict_batch, public_user_dict, user_dict,
)

router = APIRouter(prefix="/api/bootstrap", tags=["前端数据装载"])

from ..config import GOODS_VISIBLE

# 首页可见 = 审核通过 + 在架 + 未售出（口径定义在 config.py，别在这里再写一遍）
PUBLIC_WHERE = GOODS_VISIBLE


def _items_by_goods_id(conn, rows_, viewer, id_key="goods_id"):
    """批量补商品详情：一次 IN 查询 + 一次 items_dict，避免逐行 item_dict 的 N+1。"""
    ids = sorted({r[id_key] for r in rows_ if r[id_key] is not None})
    if not ids:
        return {}
    ph = ",".join([SQL_PH] * len(ids))
    goods = rows(conn, f"SELECT * FROM t_shop_goods WHERE id IN ({ph})", ids)
    return {it["id"]: it for it in items_dict(conn, goods, viewer)}


@router.get("")
def bootstrap(light: bool = False, compact: bool = False,
              user=Depends(current_user), conn=Depends(get_conn)):
    # light=1 时只返回私有数据（写操作后刷新用），跳过体积最大的 items/users，
    # 把每次刷新的 58KB/400+ SQL 降到几 KB；前端只更新私有 state，不动 shared items。
    if light:
        favorites, history, orders, conversations, messages = [], [], [], [], []
        if user:
            fav_rows = rows(conn, "SELECT * FROM t_shop_favorite WHERE user_id=%s "
                                  "ORDER BY created_at DESC", (user["id"],))
            hist_rows = rows(conn, "SELECT * FROM t_shop_history WHERE user_id=%s "
                                   "ORDER BY viewed_at DESC", (user["id"],))
            fav_items = _items_by_goods_id(conn, fav_rows, user)
            hist_items = _items_by_goods_id(conn, hist_rows, user)
            favorites = [{"id": f["id"], "userId": f["user_id"], "itemId": f["goods_id"],
                          "createdAt": ts(f["created_at"]),
                          "item": fav_items.get(f["goods_id"])} for f in fav_rows]
            history = [{"id": h["id"], "userId": h["user_id"], "itemId": h["goods_id"],
                        "viewedAt": ts(h["viewed_at"]),
                        "item": hist_items.get(h["goods_id"])} for h in hist_rows]
            # light 只给我的订单；联系方式由 order_dict 按订单状态放开（只有 paid/done 给手机号）。
            # 商品关系保留：订单卡要显示商品图、标题、分类。
            order_rows = rows(conn,
                "SELECT * FROM t_shop_order WHERE buyer_id=%s OR seller_id=%s "
                "ORDER BY created_at DESC", (user["id"], user["id"]))
            orders = order_dict_batch(conn, order_rows)
            conv_rows = rows(conn,
                "SELECT * FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s "
                "ORDER BY updated_at DESC", (user["id"], user["id"]))
            conversations = conversation_dicts(conn, conv_rows, user)
            message_rows = rows(conn,
                "SELECT m.* FROM t_shop_message m JOIN t_shop_conversation c "
                "ON m.conversation_id=c.id WHERE c.buyer_id=%s OR c.seller_id=%s "
                "ORDER BY m.created_at ASC, m.id ASC", (user["id"], user["id"]))
            messages = [message_dict(m) for m in message_rows]
        # 留言按商品懒加载（GET /api/items/{id}/comments），这里返回空数组
        return {"ok": True, "light": True, "me": user_dict(user) if user else None,
                "comments": [], "favorites": favorites, "history": history,
                "orders": orders, "conversations": conversations, "messages": messages}

    # 公开数据：用户一律脱敏（不带手机号/QQ）；商品只回审核通过的在架商品 +
    # 当前登录者自己的商品；留言同理只回公开商品的。
    # 用户管理页的「发布商品数」按卖家一次 GROUP BY 取齐。
    item_cnt = {r["seller_id"]: int(r["n"]) for r in rows(
        conn, "SELECT seller_id, COUNT(*) AS n FROM t_shop_goods GROUP BY seller_id")}
    # 商品不再整包下发（1.3 万件、几 MB）：首页要的首屏、自己的商品、管理员的待审商品留下，
    # 其余交给 /api/items 后端分页（市场列表、后台商品管理都走分页接口）。
    HEAD_ITEMS = 60
    # 首屏这 60 件就是匿名访客在首页看到的第一屏，必须和列表接口同一套可见性条件：
    # 只写 audit_status='on' 会把已下架、已卖出的也塞进首屏（列表里没有、首屏却有）。
    head = rows(conn, "SELECT * FROM t_shop_goods WHERE " + PUBLIC_WHERE +
                      " ORDER BY created_at DESC LIMIT %s", (HEAD_ITEMS,))
    picked = {it["id"]: it for it in head}
    if user and int(user["power"]) >= 90:
        for it in rows(conn, "SELECT * FROM t_shop_goods WHERE audit_status='pending' "
                             "ORDER BY created_at DESC"):
            picked.setdefault(it["id"], it)
    elif user:
        for it in rows(conn, "SELECT * FROM t_shop_goods WHERE seller_id=%s "
                             "ORDER BY created_at DESC", (user["id"],)):
            picked.setdefault(it["id"], it)
    item_list = items_dict(conn, list(picked.values()), user)
    # 首页分类角标取自这两条全表条件聚合，缓 60 秒；
    # 发布/编辑/下架/审核/成交 5 个写接口里主动 invalidate("counts")。
    def _counts():
        cats = {r["category"]: int(r["n"]) for r in rows(
            conn, "SELECT category, COUNT(*) AS n FROM t_shop_goods WHERE " + PUBLIC_WHERE +
                  " GROUP BY category")}
        total_ = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_goods WHERE " + PUBLIC_WHERE)["n"])
        return cats, total_

    cat_counts, item_total = cached("counts:home", 60, _counts)
    # 留言不进 bootstrap（1.4 万条约 3MB），进详情页时按商品拉取
    comments = []
    announces = [announce_dict(a) for a in rows(
        conn, "SELECT * FROM t_shop_announce ORDER BY created_at DESC")]

    # 私有数据（登录后才有）
    favorites, history, orders, conversations, messages = [], [], [], [], []
    fav_rows = hist_rows = order_rows = conv_rows = []
    fav_items = hist_items = {}
    if user:
        fav_rows = rows(conn, "SELECT * FROM t_shop_favorite WHERE user_id=%s "
                              "ORDER BY created_at DESC", (user["id"],))
        hist_rows = rows(conn, "SELECT * FROM t_shop_history WHERE user_id=%s "
                               "ORDER BY viewed_at DESC", (user["id"],))
        fav_items = _items_by_goods_id(conn, fav_rows, user)
        hist_items = _items_by_goods_id(conn, hist_rows, user)
        favorites = [{"id": f["id"], "userId": f["user_id"], "itemId": f["goods_id"],
                      "createdAt": ts(f["created_at"]),
                      "item": fav_items.get(f["goods_id"])} for f in fav_rows]
        history = [{"id": h["id"], "userId": h["user_id"], "itemId": h["goods_id"],
                    "viewedAt": ts(h["viewed_at"]),
                    "item": hist_items.get(h["goods_id"])} for h in hist_rows]
        # 「我的订单」只看自己买卖的；大屏走 /api/stats（ADS），全站订单走
        # /api/orders/page?scope=admin；联系方式由 order_dict 按状态放开。
        order_rows = rows(conn,
            "SELECT * FROM t_shop_order WHERE buyer_id=%s OR seller_id=%s "
            "ORDER BY created_at DESC", (user["id"], user["id"]))
        orders = order_dict_batch(conn, order_rows)
        conv_rows = rows(conn,
            "SELECT * FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s "
            "ORDER BY updated_at DESC", (user["id"], user["id"]))
        conversations = conversation_dicts(conn, conv_rows, user)
        conv_ids = [c["id"] for c in conv_rows]
        if conv_ids:
            placeholders = ",".join(["%s"] * len(conv_ids))
            messages = [message_dict(m) for m in rows(
                conn, f"SELECT * FROM t_shop_message WHERE conversation_id IN ({placeholders}) "
                      "ORDER BY created_at ASC, id ASC", conv_ids)]

    # compact=1 时只下发当前页面会用到的用户：首屏/自己的商品卖家、当前用户、
    # 订单双方、会话双方、收藏/历史商品卖家、公告作者、首屏商品留言人。
    # 默认仍保留全量用户，旧前端无需改动；新客户端可显式 ?compact=1 减小首包。
    if compact:
        uids = {int(user["id"])} if user else set()
        uids.update(int(it["seller_id"]) for it in picked.values())
        uids.update(int(a["authorId"]) for a in announces if a.get("authorId"))
        for r in order_rows:
            uids.update((int(r["buyer_id"]), int(r["seller_id"])))
        for r in conv_rows:
            uids.update((int(r["buyer_id"]), int(r["seller_id"])))
        for it in list(fav_items.values()) + list(hist_items.values()):
            if it and it.get("sellerId"):
                uids.add(int(it["sellerId"]))
        picked_ids = list(picked.keys())
        if picked_ids:
            ph = ",".join([SQL_PH] * len(picked_ids))
            uids.update(int(r["user_id"]) for r in rows(
                conn, f"SELECT DISTINCT user_id FROM t_shop_comment WHERE goods_id IN ({ph})",
                picked_ids))
        id_list = sorted(uids)
        if id_list:
            ph = ",".join([SQL_PH] * len(id_list))
            user_rows = rows(conn, f"SELECT * FROM t_shop_user WHERE id IN ({ph}) ORDER BY id", id_list)
        else:
            user_rows = []
    else:
        user_rows = rows(conn, "SELECT * FROM t_shop_user ORDER BY id")
    users = [dict(public_user_dict(u), itemCount=item_cnt.get(u["id"], 0)) for u in user_rows]

    order_total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_order")["n"]) if user else 0
    return {
        "ok": True,
        "me": user_dict(user) if user else None,
        "users": users,
        "usersCompact": bool(compact),
        "items": item_list,
        "itemTotal": item_total,
        "catCounts": cat_counts,
        "orderTotal": order_total,
        "comments": comments,
        "announces": announces,
        "favorites": favorites,
        "history": history,
        "orders": orders,
        "conversations": conversations,
        "messages": messages,
    }
