"""公告：列表、最新、详情、后台增删改。"""
from datetime import datetime

from fastapi import APIRouter, Body, Depends, HTTPException

from ..db import execute, get_conn, one, rows
from ..security import require_admin
from ..serializers import announce_dict

router = APIRouter(prefix="/api/announces", tags=["公告"])


@router.get("")
def list_announces(conn=Depends(get_conn)):
    items = rows(conn, "SELECT * FROM t_shop_announce ORDER BY created_at DESC, id DESC")
    return [announce_dict(a) for a in items]


@router.get("/latest")
def latest_announce(conn=Depends(get_conn)):
    a = one(conn, "SELECT * FROM t_shop_announce ORDER BY created_at DESC, id DESC LIMIT 1")
    return announce_dict(a) if a else None


@router.get("/{announce_id}")
def get_announce(announce_id: int, conn=Depends(get_conn)):
    a = one(conn, "SELECT * FROM t_shop_announce WHERE id=%s", (announce_id,))
    if not a:
        raise HTTPException(status_code=404, detail="公告不存在")
    return announce_dict(a)


@router.post("")
def save_announce(payload: dict = Body(...), admin=Depends(require_admin), conn=Depends(get_conn)):
    title = str(payload.get("title") or "").strip()
    content = str(payload.get("content") or "").strip()
    if not title:
        return {"ok": False, "msg": "请填写公告标题"}
    if not content:
        return {"ok": False, "msg": "请填写公告内容"}
    announce_id = payload.get("id")
    if announce_id:
        if not one(conn, "SELECT id FROM t_shop_announce WHERE id=%s", (announce_id,)):
            return {"ok": False, "msg": "公告不存在"}
        execute(conn, "UPDATE t_shop_announce SET title=%s,content=%s,updated_at=%s WHERE id=%s",
                (title, content, datetime.now(), announce_id))
    else:
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO t_shop_announce(title,content,author_id,created_at,updated_at) "
                "VALUES(%s,%s,%s,%s,%s)",
                (title, content, admin["id"], datetime.now(), datetime.now()))
            announce_id = cur.lastrowid
    a = one(conn, "SELECT * FROM t_shop_announce WHERE id=%s", (announce_id,))
    return {"ok": True, "msg": "公告已保存", "item": announce_dict(a)}


@router.delete("/{announce_id}")
def remove_announce(announce_id: int, admin=Depends(require_admin), conn=Depends(get_conn)):
    execute(conn, "DELETE FROM t_shop_announce WHERE id=%s", (announce_id,))
    return {"ok": True}
