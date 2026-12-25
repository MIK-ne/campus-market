"""数据库行 -> 前端 Store 使用的字段结构（createdAt 为毫秒时间戳）。"""
import json
from datetime import date, datetime

from .db import SQL_PH, one, rows


def ts(value):
    if isinstance(value, datetime):
        return int(value.timestamp() * 1000)
    if isinstance(value, date):
        return int(datetime(value.year, value.month, value.day).timestamp() * 1000)
    if isinstance(value, str) and value:
        # MySQL DATETIME 经驱动返回 datetime 对象；这里仍兼容字符串（'YYYY-MM-DD HH:MM:SS' 与 ISO），老库/导出数据不会炸
        try:
            return ts(datetime.fromisoformat(value))
        except ValueError:
            return None
    return None


def user_dict(row, contact=True):
    """用户结构。contact=False 时抹掉手机号/QQ/最近登录。

    只有「已付款、需要线下交付」的订单才给联系方式（见 order_dict）。
    """
    if not row:
        return {"nickname": "已注销用户", "college": "", "qq": "", "campus": "",
                "power": 10, "status": "active", "phone": ""}
    d = {
        "id": row["id"],
        "nickname": row["nickname"],
        "college": row["college"] or "",
        "campus": row["campus"] or "",
        "power": int(row["power"]),
        "status": row["status"],
        "color": row["color"] or "#076653",
        "joinedAt": ts(row["created_at"]),
    }
    if contact:
        d["phone"] = row["phone"]
        d["qq"] = row["qq"] or ""
        d["lastLogin"] = ts(row["last_login"])
    else:
        d["phone"] = ""
        d["qq"] = ""
        d["lastLogin"] = None
    return d


def public_user_dict(row):
    """对外公开的用户信息：剔除手机号、QQ 等个人联系方式。"""
    d = user_dict(row)
    d.pop("phone", None)
    d.pop("qq", None)
    d.pop("lastLogin", None)
    return d


def category_dict(row):
    return {"key": row["cat_key"], "label": row["name"], "emoji": row["emoji"] or "",
            "g1": row["g1"], "g2": row["g2"]}


def _item_payload(row, images, comment_count, fav_count, favored=False):
    """商品行 -> 前端结构。images 已按 id 排好序，计数由调用方给（单条查或批量查）。"""
    return {
        "id": row["id"],
        "title": row["title"],
        "price": float(row["price"]),
        "originPrice": float(row["origin_price"]) if row["origin_price"] is not None else None,
        "category": row["category"],
        "condition": row["condition_name"],
        "campus": row["campus"],
        "sellerId": row["seller_id"],
        "status": row["audit_status"],
        "shelf": row["shelf"],
        "tradeStatus": row["trade_status"],
        "auditNote": row["audit_note"] or "",
        "views": int(row["views"]),
        "desc": row["description"] or "",
        "images": images,
        "createdAt": ts(row["created_at"]),
        "updatedAt": ts(row["updated_at"]),
        "soldAt": ts(row["sold_at"]),
        "commentCount": int(comment_count),
        "favCount": int(fav_count),
        "favored": favored,
    }


def item_dict(conn, row, viewer=None):
    if not row:
        return None
    images = rows(conn,
                  "SELECT img_name,img_url FROM t_shop_image WHERE goods_id=%s "
                  "ORDER BY LOCATE('_b.', img_name) > 0, id",
                  (row["id"],))
    # 含主留言与回复两种，与后台「留言数」同口径；商品详情页顶部的「留言 N」只数主留言。
    comment_count = one(conn, "SELECT COUNT(*) AS n FROM t_shop_comment WHERE goods_id=%s",
                        (row["id"],))["n"]
    fav_count = one(conn, "SELECT COUNT(*) AS n FROM t_shop_favorite WHERE goods_id=%s",
                    (row["id"],))["n"]
    favored = False
    if viewer:
        f = one(conn, "SELECT id FROM t_shop_favorite WHERE user_id=%s AND goods_id=%s",
                (viewer["id"], row["id"]))
        favored = bool(f)
    return _item_payload(row, [{"name": im["img_name"], "src": im["img_url"]} for im in images],
                         comment_count, fav_count, favored)


def _in_ph(ids):
    return ",".join([SQL_PH] * len(ids))


def item_dict_map(conn, goods_rows, favored_ids=None):
    """批量版 item_dict：图片/留言数/收藏数各 1 条 IN 查询，避免一页 20 条商品打 80 次库。"""
    live = [g for g in goods_rows if g]
    if not live:
        return {}
    ids = [g["id"] for g in live]
    ph = _in_ph(ids)
    images = {}
    for im in rows(conn, f"SELECT goods_id,img_name,img_url FROM t_shop_image "
                         f"WHERE goods_id IN ({ph}) "
                         f"ORDER BY LOCATE('_b.', img_name) > 0, id", ids):
        images.setdefault(im["goods_id"], []).append({"name": im["img_name"], "src": im["img_url"]})
    comments = {r["goods_id"]: int(r["n"]) for r in rows(
        conn, f"SELECT goods_id,COUNT(*) AS n FROM t_shop_comment "
              f"WHERE goods_id IN ({ph}) GROUP BY goods_id", ids)}
    favs = {r["goods_id"]: int(r["n"]) for r in rows(
        conn, f"SELECT goods_id,COUNT(*) AS n FROM t_shop_favorite "
              f"WHERE goods_id IN ({ph}) GROUP BY goods_id", ids)}
    favored = set()
    if favored_ids:
        fph = _in_ph(ids)
        favored = {r["goods_id"] for r in rows(
            conn, f"SELECT goods_id FROM t_shop_favorite "
                  f"WHERE user_id={SQL_PH} AND goods_id IN ({fph})", [favored_ids] + ids)}
    return {g["id"]: _item_payload(g, images.get(g["id"], []), comments.get(g["id"], 0),
                                   favs.get(g["id"], 0), g["id"] in favored)
            for g in live}


def _item_base(row):
    """商品的基础字段（与 item_dict 输出一致，但不查关联表）。"""
    return {
        "id": row["id"], "title": row["title"], "price": float(row["price"]),
        "originPrice": float(row["origin_price"]) if row["origin_price"] is not None else None,
        "category": row["category"], "condition": row["condition_name"],
        "campus": row["campus"], "sellerId": row["seller_id"],
        "status": row["audit_status"], "shelf": row["shelf"],
        "tradeStatus": row["trade_status"], "auditNote": row["audit_note"] or "",
        "views": int(row["views"]), "desc": row["description"] or "",
        "createdAt": ts(row["created_at"]), "updatedAt": ts(row["updated_at"]),
        "soldAt": ts(row["sold_at"]),
    }


def _group_count(conn, table, col, ids):
    """一次 GROUP BY 取本页商品的计数，返回 {goods_id: count}。

    必须带 IN：一页只有 8~20 件商品，整表 GROUP BY 会全量扫 1.2 万行注释表。
    """
    ph = ",".join([SQL_PH] * len(ids))
    return {r["goods_id"]: int(r["n"]) for r in rows(
        conn, f"SELECT {col} AS goods_id, COUNT(*) AS n FROM {table} "
              f"WHERE {col} IN ({ph}) GROUP BY {col}", ids)}


def items_dict(conn, items, viewer=None, light=False):
    """批量版：4 条 SQL 取齐所有商品的图片/留言数/收藏数/收藏状态，内存组装。

    light=True 时列表场景不返回 commentCount/favCount/favored，进一步瘦身。
    """
    items = list(items)
    if not items:
        return []
    ids = [it["id"] for it in items]
    ph = ",".join([SQL_PH] * len(ids))   # 占位符统一走 SQL_PH（MySQL 是 %s），不要再写死 ?

    # 图片：一次取全部（按 goods_id 分组）
    imgs = {}
    for r in rows(conn,
                  f"SELECT goods_id,img_name,img_url FROM t_shop_image "
                  f"WHERE goods_id IN ({ph}) "
                  f"ORDER BY LOCATE('_b.', img_name) > 0, id", ids):
        imgs.setdefault(r["goods_id"], []).append(
            {"name": r["img_name"], "src": r["img_url"]})

    counts_c = counts_f = {}
    favored_ids = set()
    if not light:
        counts_c = _group_count(conn, "t_shop_comment", "goods_id", ids)
        counts_f = _group_count(conn, "t_shop_favorite", "goods_id", ids)
        if viewer:
            favored_ids = {r["goods_id"] for r in rows(
                conn,
                f"SELECT goods_id FROM t_shop_favorite WHERE user_id={SQL_PH} AND goods_id IN ({ph})",
                [viewer["id"]] + ids)}

    out = []
    for it in items:
        d = _item_base(it)
        d["images"] = imgs.get(it["id"], [])
        if not light:
            d["commentCount"] = counts_c.get(it["id"], 0)
            d["favCount"] = counts_f.get(it["id"], 0)
            d["favored"] = it["id"] in favored_ids
        out.append(d)
    return out


def comment_dict(row):
    try:
        mentions = json.loads(row["mentions"] or "[]")
    except (ValueError, TypeError):
        mentions = []
    return {
        "id": row["id"],
        "itemId": row["goods_id"],
        "userId": row["user_id"],
        "parentId": row["parent_id"],
        "content": row["content"],
        "mentions": mentions,
        "createdAt": ts(row["created_at"]),
        "editedAt": ts(row["edited_at"]),
    }


def favorite_dict(conn, row, viewer=None):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (row["goods_id"],))
    return {"id": row["id"], "userId": row["user_id"], "itemId": row["goods_id"],
            "createdAt": ts(row["created_at"]),
            "item": item_dict(conn, item, viewer) if item else None}


def favorite_dicts(conn, fav_rows, viewer=None):
    """批量版收藏列表：商品 1 条 + 图片/计数/收藏状态 4 条，不再逐行查。"""
    if not fav_rows:
        return []
    gids = [r["goods_id"] for r in fav_rows if r["goods_id"]]
    goods = rows(conn, f"SELECT * FROM t_shop_goods WHERE id IN ({_in_ph(gids)})", gids) if gids else []
    gmap = item_dict_map(conn, goods, favored_ids=viewer["id"] if viewer else None)
    return [{"id": r["id"], "userId": r["user_id"], "itemId": r["goods_id"],
             "createdAt": ts(r["created_at"]), "item": gmap.get(r["goods_id"])}
            for r in fav_rows]


def history_dict(conn, row, viewer=None):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (row["goods_id"],))
    return {"id": row["id"], "userId": row["user_id"], "itemId": row["goods_id"],
            "viewedAt": ts(row["viewed_at"]),
            "item": item_dict(conn, item, viewer) if item else None}


def history_dicts(conn, history_rows, viewer=None):
    """批量版浏览历史：与收藏列表同一套商品组装逻辑。"""
    if not history_rows:
        return []
    gids = [r["goods_id"] for r in history_rows if r["goods_id"]]
    goods = rows(conn, f"SELECT * FROM t_shop_goods WHERE id IN ({_in_ph(gids)})", gids) if gids else []
    gmap = item_dict_map(conn, goods, favored_ids=viewer["id"] if viewer else None)
    return [{"id": r["id"], "userId": r["user_id"], "itemId": r["goods_id"],
             "viewedAt": ts(r["viewed_at"]), "item": gmap.get(r["goods_id"])}
            for r in history_rows]


def _order_base(row):
    return {
        "id": row["id"],
        "orderNo": row["order_no"],
        "itemId": row["goods_id"],
        "buyerId": row["buyer_id"],
        "sellerId": row["seller_id"],
        "price": float(row["price"]),
        "status": row["status"],
        "remark": row["remark"] or "",
        "payMethod": row["pay_method"] or "",
        "createdAt": ts(row["created_at"]),
        "paidAt": ts(row["paid_at"]),
        "finishedAt": ts(row["finished_at"]),
        "cancelledAt": ts(row["cancelled_at"]),
        "cancelBy": row["cancel_by"] or "",
        "cancelReason": row["cancel_reason"] or "",
    }


def _show_contact(order_row) -> bool:
    """只有已付款/已成交的订单才把对方手机号、QQ 放出去。

    待付款、已取消的订单还没有交付关系，没必要把联系方式交给对方；
    完成或待交付时买卖双方需要打电话/加 QQ 交接，才放开。
    """
    return str(order_row["status"]) in ("paid", "done")


def order_dict(conn, row, with_relations=True):
    d = _order_base(row)
    if with_relations:
        item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (row["goods_id"],))
        buyer = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (row["buyer_id"],))
        seller = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (row["seller_id"],))
        contact = _show_contact(row)
        d["item"] = item_dict(conn, item) if item else None
        d["buyer"] = user_dict(buyer, contact=contact)
        d["seller"] = user_dict(seller, contact=contact)
    return d


def order_dict_batch(conn, order_rows):
    """批量版 order_dict：一页订单固定 5 次查询（商品 1 + 用户 1 + 商品内 3 条聚合）。"""
    if not order_rows:
        return []
    gids = {r["goods_id"] for r in order_rows if r["goods_id"]}
    uids = {r["buyer_id"] for r in order_rows} | {r["seller_id"] for r in order_rows}
    goods = rows(conn, f"SELECT * FROM t_shop_goods WHERE id IN ({_in_ph(list(gids))})",
                 list(gids)) if gids else []
    users = rows(conn, f"SELECT * FROM t_shop_user WHERE id IN ({_in_ph(list(uids))})",
                 list(uids)) if uids else []
    gmap = item_dict_map(conn, goods)
    umap = {u["id"]: user_dict(u) for u in users}
    out = []
    for r in order_rows:
        d = _order_base(r)
        d["item"] = gmap.get(r["goods_id"])
        # 用户被删时与单条版保持一致：给「已注销用户」占位，而不是 None
        # 联系方式同样按订单状态决定，避免列表页一次性把整页手机号带出去
        if _show_contact(r):
            d["buyer"] = umap.get(r["buyer_id"]) or user_dict(None)
            d["seller"] = umap.get(r["seller_id"]) or user_dict(None)
        else:
            d["buyer"] = dict(umap.get(r["buyer_id"]) or user_dict(None, contact=False),
                              phone="", qq="", lastLogin=None)
            d["seller"] = dict(umap.get(r["seller_id"]) or user_dict(None, contact=False),
                               phone="", qq="", lastLogin=None)
        out.append(d)
    return out


def announce_dict(row):
    return {"id": row["id"], "title": row["title"], "content": row["content"],
            "authorId": row["author_id"], "createdAt": ts(row["created_at"]),
            "updatedAt": ts(row["updated_at"])}


def conversation_dict(conn, row, viewer=None):
    """会话：带上对方用户、商品摘要和未读条数。"""
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (row["item_id"],))
    peer_id = row["seller_id"] if viewer and int(viewer["id"]) == int(row["buyer_id"]) else row["buyer_id"]
    peer = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (peer_id,))
    unread = 0
    if viewer:
        unread = one(conn,
                     "SELECT COUNT(*) AS n FROM t_shop_message WHERE conversation_id=%s "
                     "AND sender_id<>%s AND is_read=0", (row["id"], viewer["id"]))["n"]
    return {
        "id": row["id"], "itemId": row["item_id"],
        "buyerId": row["buyer_id"], "sellerId": row["seller_id"],
        "peer": user_dict(peer, contact=False),
        "item": {"id": item["id"], "title": item["title"], "price": float(item["price"]),
                 "category": item["category"]
                 } if item else None,
        "unread": int(unread),
        "createdAt": ts(row["created_at"]), "updatedAt": ts(row["updated_at"]),
    }


def conversation_dicts(conn, conv_rows, viewer=None):
    """批量版会话列表：用户、商品摘要、未读数各一次查询。"""
    if not conv_rows:
        return []
    gids = [r["item_id"] for r in conv_rows if r["item_id"]]
    peer_ids = [r["seller_id"] if viewer and int(viewer["id"]) == int(r["buyer_id"]) else r["buyer_id"]
                for r in conv_rows]
    goods = rows(conn, f"SELECT id,title,price,category FROM t_shop_goods "
                       f"WHERE id IN ({_in_ph(gids)})", gids) if gids else []
    users = rows(conn, f"SELECT * FROM t_shop_user WHERE id IN ({_in_ph(peer_ids)})", peer_ids) if peer_ids else []
    gmap = {g["id"]: {"id": g["id"], "title": g["title"], "price": float(g["price"]),
                      "category": g["category"]} for g in goods}
    umap = {u["id"]: user_dict(u, contact=False) for u in users}
    unread_map = {}
    if viewer:
        cids = [r["id"] for r in conv_rows]
        unread_map = {r["conversation_id"]: int(r["n"]) for r in rows(
            conn,
            "SELECT conversation_id,COUNT(*) AS n FROM t_shop_message "
            f"WHERE conversation_id IN ({_in_ph(cids)}) AND sender_id<>{SQL_PH} AND is_read=0 "
            "GROUP BY conversation_id",
            cids + [viewer["id"]])}
    out = []
    for r in conv_rows:
        peer_id = r["seller_id"] if viewer and int(viewer["id"]) == int(r["buyer_id"]) else r["buyer_id"]
        out.append({
            "id": r["id"], "itemId": r["item_id"],
            "buyerId": r["buyer_id"], "sellerId": r["seller_id"],
            "peer": umap.get(peer_id) or user_dict(None, contact=False),
            "item": gmap.get(r["item_id"]),
            "unread": unread_map.get(r["id"], 0),
            "createdAt": ts(r["created_at"]), "updatedAt": ts(r["updated_at"]),
        })
    return out


def message_dict(row):
    return {"id": row["id"], "conversationId": row["conversation_id"],
            "senderId": row["sender_id"], "content": row["content"],
            "read": bool(row["is_read"]), "createdAt": ts(row["created_at"])}
