"""留言：两级留言、@ 提醒、修改删除、我的留言。"""
import json
from datetime import datetime

from fastapi import APIRouter, Body, Depends, HTTPException, Query

from ..db import SQL_PH, execute, get_conn, one, rows
from ..security import require_user
from ..serializers import comment_dict

router = APIRouter(tags=["留言"])


@router.get("/api/items/{item_id}/comments")
def comments_of(item_id: int, conn=Depends(get_conn)):
    all_rows = rows(conn,
                    "SELECT * FROM t_shop_comment WHERE goods_id=%s "
                    "ORDER BY created_at DESC, id DESC", (item_id,))
    all_c = [comment_dict(c) for c in all_rows]
    top = [c for c in all_c if not c["parentId"]]
    replies = {}
    for c in all_c:
        if c["parentId"]:
            replies.setdefault(c["parentId"], []).append(c)
    for key in replies:
        replies[key].sort(key=lambda x: x["createdAt"] or 0)
    return {"rows": all_c, "top": top, "replies": replies, "count": len(all_c)}


@router.get("/api/items/{item_id}/comments/page")
def comments_of_page(item_id: int, page: int = Query(1, ge=1),
                     pageSize: int = Query(20, ge=1, le=100), conn=Depends(get_conn)):
    total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_comment WHERE goods_id=%s",
                    (item_id,))["n"])
    data = rows(conn, "SELECT * FROM t_shop_comment WHERE goods_id=%s "
                     "ORDER BY created_at DESC, id DESC LIMIT %s OFFSET %s",
                (item_id, pageSize, (page - 1) * pageSize))
    return {"rows": [comment_dict(c) for c in data], "total": total,
            "pages": (total + pageSize - 1) // pageSize, "page": page}


@router.get("/api/items/{item_id}/mention-candidates")
def mention_candidates(item_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    ids = []
    item = one(conn, "SELECT seller_id FROM t_shop_goods WHERE id=%s", (item_id,))
    if item:
        ids.append(item["seller_id"])
    for c in rows(conn, "SELECT DISTINCT user_id FROM t_shop_comment WHERE goods_id=%s", (item_id,)):
        ids.append(c["user_id"])
    out, seen = [], set()
    for uid in ids:
        if uid in seen or uid == user["id"]:
            continue
        seen.add(uid)
    if not seen:
        return out
    id_list = list(seen)[:8]
    users = rows(conn, "SELECT id,nickname,color FROM t_shop_user WHERE id IN ("
                      + ",".join([SQL_PH] * len(id_list)) + ")", id_list)
    umap = {u["id"]: u for u in users}
    for uid in id_list:
        u = umap.get(uid)
        if u:
            out.append({"id": u["id"], "nickname": u["nickname"], "color": u["color"] or "#076653"})
    return out


@router.post("/api/comments")
def add_comment(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    try:
        item_id = int(payload.get("itemId") or payload.get("item_id"))
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="itemId 不合法") from exc
    content = str(payload.get("content") or "").strip()
    if not content:
        return {"ok": False, "msg": "留言内容不能为空"}
    if len(content) > 200:
        return {"ok": False, "msg": "留言不要超过 200 字"}
    parent = payload.get("parentId")
    try:
        parent = int(parent) if parent not in (None, "") else None
    except (TypeError, ValueError):
        parent = None
    # 校验商品存在；回复必须指向同一商品下的父留言，避免造孤儿数据
    if not one(conn, "SELECT id FROM t_shop_goods WHERE id=%s", (item_id,)):
        return {"ok": False, "msg": "商品不存在"}
    if parent is not None:
        p = one(conn, "SELECT goods_id FROM t_shop_comment WHERE id=%s", (parent,))
        if not p or p["goods_id"] != item_id:
            return {"ok": False, "msg": "回复的留言不存在或不属于该商品"}
    mentions = payload.get("mentions") or []
    if not isinstance(mentions, list):
        mentions = []
    clean_mentions = []
    for value in mentions:
        try:
            uid = int(value)
        except (TypeError, ValueError):
            continue
        if uid > 0 and uid != user["id"] and uid not in clean_mentions:
            clean_mentions.append(uid)
    clean_mentions = clean_mentions[:20]
    if clean_mentions:
        placeholders = ",".join([SQL_PH] * len(clean_mentions))
        valid_ids = {r["id"] for r in rows(
            conn, "SELECT id FROM t_shop_user WHERE id IN (" + placeholders + ")",
            clean_mentions)}
        clean_mentions = [uid for uid in clean_mentions if uid in valid_ids]
    mentions = clean_mentions
    execute(conn,
            "INSERT INTO t_shop_comment(goods_id,user_id,parent_id,content,mentions,created_at) "
            "VALUES(%s,%s,%s,%s,%s,%s)",
            (item_id, user["id"], parent, content, json.dumps(mentions, ensure_ascii=False),
             datetime.now()))
    return {"ok": True, "msg": "留言已发布"}


@router.put("/api/comments/{comment_id}")
def update_comment(comment_id: int, payload: dict = Body(...),
                   user=Depends(require_user), conn=Depends(get_conn)):
    c = one(conn, "SELECT * FROM t_shop_comment WHERE id=%s", (comment_id,))
    if not c:
        return {"ok": False, "msg": "评论不存在"}
    if c["user_id"] != user["id"] and int(user["power"]) < 90:
        return {"ok": False, "msg": "只能修改自己的评论"}
    content = str(payload.get("content") or "").strip()
    if not content:
        return {"ok": False, "msg": "评论内容不能为空"}
    if len(content) > 200:
        return {"ok": False, "msg": "留言不要超过 200 字"}
    execute(conn, "UPDATE t_shop_comment SET content=%s,edited_at=%s WHERE id=%s",
            (content, datetime.now(), comment_id))
    return {"ok": True}


@router.delete("/api/comments/{comment_id}")
def remove_comment(comment_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    c = one(conn, "SELECT user_id FROM t_shop_comment WHERE id=%s", (comment_id,))
    if not c:
        return {"ok": False}
    is_owner = c["user_id"] == user["id"]
    if not is_owner and int(user["power"]) < 90:
        return {"ok": False, "msg": "只能删除自己的评论"}
    with conn.cursor() as cur:
        # 主留言连同树下的回复一起删。父留言没了，回复的 parent_id 就指向一条
        # 不存在的记录，两级树里挂不上任何节点：界面上凭空消失，留言统计还会虚高
        cur.execute("DELETE FROM t_shop_comment WHERE id=%s OR parent_id=%s",
                    (comment_id, comment_id))
    return {"ok": True}


@router.get("/api/me/comments")
def my_comments(user=Depends(require_user), conn=Depends(get_conn)):
    rows_ = rows(conn,
                 "SELECT * FROM t_shop_comment WHERE user_id=%s ORDER BY created_at DESC, id DESC",
                 (user["id"],))
    gids = [c["goods_id"] for c in rows_]
    goods = rows(conn, "SELECT id,title FROM t_shop_goods WHERE id IN ("
                      + ",".join([SQL_PH] * len(gids)) + ")", gids) if gids else []
    gmap = {g["id"]: {"id": g["id"], "title": g["title"]} for g in goods}
    out = []
    for c in rows_:
        d = comment_dict(c)
        d["item"] = gmap.get(c["goods_id"])
        out.append(d)
    return out


@router.get("/api/me/comments/page")
def my_comments_page(page: int = Query(1, ge=1), pageSize: int = Query(20, ge=1, le=100),
                     user=Depends(require_user), conn=Depends(get_conn)):
    total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_comment WHERE user_id=%s",
                    (user["id"],))["n"])
    rows_ = rows(conn, "SELECT * FROM t_shop_comment WHERE user_id=%s "
                        "ORDER BY created_at DESC, id DESC LIMIT %s OFFSET %s",
                 (user["id"], pageSize, (page - 1) * pageSize))
    gids = [c["goods_id"] for c in rows_]
    goods = rows(conn, "SELECT id,title FROM t_shop_goods WHERE id IN ("
                      + ",".join([SQL_PH] * len(gids)) + ")", gids) if gids else []
    gmap = {g["id"]: {"id": g["id"], "title": g["title"]} for g in goods}
    out = []
    for c in rows_:
        d = comment_dict(c)
        d["item"] = gmap.get(c["goods_id"])
        out.append(d)
    return {"rows": out, "total": total, "pages": (total + pageSize - 1) // pageSize,
            "page": page}
