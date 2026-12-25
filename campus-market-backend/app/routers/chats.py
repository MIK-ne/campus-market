"""即时聊天：会话列表、打开会话、发消息、标记已读、未读数。

会话与消息落 MySQL，WebSocket 负责实时推送；REST 接口负责列表和历史消息。
"""
import secrets
from datetime import datetime

from fastapi import APIRouter, Body, Depends, HTTPException, Query

from ..db import execute, get_conn, one, rows, transaction
from ..security import require_user
from ..serializers import conversation_dict, conversation_dicts, message_dict
from ..ws import manager

router = APIRouter(prefix="/api/chats", tags=["即时聊天"])


def _new_id(prefix: str) -> str:
    return prefix + secrets.token_hex(10)


def _get_conversation(conn, conv_id, user):
    c = one(conn, "SELECT * FROM t_shop_conversation WHERE id=%s", (conv_id,))
    if not c:
        raise HTTPException(status_code=404, detail="会话不存在")
    if int(user["id"]) not in (int(c["buyer_id"]), int(c["seller_id"])):
        raise HTTPException(status_code=403, detail="无权访问该会话")
    return c


@router.get("")
def my_conversations(user=Depends(require_user), conn=Depends(get_conn)):
    """当前用户参与的全部会话，按最后消息时间倒序。"""
    items = rows(conn,
                 "SELECT * FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s "
                 "ORDER BY updated_at DESC", (user["id"], user["id"]))
    return conversation_dicts(conn, items, user)


@router.get("/page")
def my_conversations_page(page: int = Query(1, ge=1), pageSize: int = Query(20, ge=1, le=100),
                          user=Depends(require_user), conn=Depends(get_conn)):
    total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_conversation "
                        "WHERE buyer_id=%s OR seller_id=%s", (user["id"], user["id"]))["n"])
    items = rows(conn, "SELECT * FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s "
                        "ORDER BY updated_at DESC LIMIT %s OFFSET %s",
                 (user["id"], user["id"], pageSize, (page - 1) * pageSize))
    return {"rows": conversation_dicts(conn, items, user), "total": total,
            "pages": (total + pageSize - 1) // pageSize, "page": page}


@router.get("/unread")
def unread_total(user=Depends(require_user), conn=Depends(get_conn)):
    n = one(conn,
            "SELECT COUNT(*) AS n FROM t_shop_message m "
            "JOIN t_shop_conversation c ON m.conversation_id=c.id "
            "WHERE (c.buyer_id=%s OR c.seller_id=%s) AND m.sender_id<>%s AND m.is_read=0",
            (user["id"], user["id"], user["id"]))["n"]
    return {"count": int(n)}


@router.post("/open")
def open_conversation(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    """买家点击「联系卖家」时调用；同一商品+买卖家只保留一个会话。"""
    try:
        item_id = int(payload.get("itemId") or payload.get("item_id"))
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="itemId 不合法") from exc
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return {"ok": False, "msg": "商品不存在"}
    seller_id = int(item["seller_id"])
    buyer_id = int(user["id"])
    if seller_id == buyer_id:
        return {"ok": False, "msg": "不能和自己聊天"}
    existing = one(conn,
                   "SELECT * FROM t_shop_conversation WHERE item_id=%s AND buyer_id=%s AND seller_id=%s",
                   (item_id, buyer_id, seller_id))
    if existing:
        return {"ok": True, "conversation": conversation_dict(conn, existing, user)}
    conv_id = _new_id("v")
    try:
        with transaction(conn):
            execute(conn,
                    "INSERT INTO t_shop_conversation(id,item_id,buyer_id,seller_id,created_at,updated_at) "
                    "VALUES(%s,%s,%s,%s,%s,%s)",
                    (conv_id, item_id, buyer_id, seller_id, datetime.now(), datetime.now()))
    except Exception as exc:
        # 连点两下「联系卖家」时两个请求都会通过上面的 existing 检查，
        # 第二个撞 uk_pair 唯一键直接 500。这里按「已经开好了」处理，返回已有会话。
        if "Duplicate entry" not in str(exc) and "uk_pair" not in str(exc):
            raise
        existing = one(conn,
                       "SELECT * FROM t_shop_conversation "
                       "WHERE item_id=%s AND buyer_id=%s AND seller_id=%s",
                       (item_id, buyer_id, seller_id))
        if existing:
            return {"ok": True, "conversation": conversation_dict(conn, existing, user)}
        raise
    c = one(conn, "SELECT * FROM t_shop_conversation WHERE id=%s", (conv_id,))
    return {"ok": True, "conversation": conversation_dict(conn, c, user)}


@router.get("/{conv_id}/messages")
def messages(conv_id: str, user=Depends(require_user), conn=Depends(get_conn)):
    _get_conversation(conn, conv_id, user)
    items = rows(conn,
                 "SELECT * FROM t_shop_message WHERE conversation_id=%s ORDER BY created_at ASC, id ASC",
                 (conv_id,))
    return [message_dict(m) for m in items]


@router.post("/{conv_id}/messages")
def send_message(conv_id: str, payload: dict = Body(...),
                 user=Depends(require_user), conn=Depends(get_conn)):
    conv = _get_conversation(conn, conv_id, user)
    content = str(payload.get("content") or "").strip()[:500]
    if not content:
        return {"ok": False, "msg": "消息不能为空"}
    mid, now = _new_id("m"), datetime.now()
    with transaction(conn):
        execute(conn,
                "INSERT INTO t_shop_message(id,conversation_id,sender_id,content,is_read,created_at) "
                "VALUES(%s,%s,%s,%s,0,%s)",
                (mid, conv_id, user["id"], content, now))
        execute(conn, "UPDATE t_shop_conversation SET updated_at=%s WHERE id=%s",
                (now, conv_id))
    # 落库成功再推给双方（含自己，用于多标签页同步）；推送失败不影响发送结果
    try:
        msg = one(conn, "SELECT * FROM t_shop_message WHERE id=%s", (mid,))
        if msg:
            manager.push([conv["buyer_id"], conv["seller_id"]],
                         {"type": "message", "conversation_id": conv_id,
                          "message": message_dict(msg)})
    except Exception:
        pass
    return {"ok": True, "msg": "已发送", "id": mid}


@router.post("/{conv_id}/read")
def mark_read(conv_id: str, user=Depends(require_user), conn=Depends(get_conn)):
    _get_conversation(conn, conv_id, user)
    execute(conn,
            "UPDATE t_shop_message SET is_read=1 WHERE conversation_id=%s AND sender_id<>%s AND is_read=0",
            (conv_id, user["id"]))
    return {"ok": True}
