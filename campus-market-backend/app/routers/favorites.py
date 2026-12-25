"""收藏：列表、计数、是否已收藏、切换、取消。"""
from datetime import datetime

from fastapi import APIRouter, Body, Depends, HTTPException, Query

from ..db import SQL_INSERT_IGNORE, execute, get_conn, one, rows, transaction
from ..security import require_user
from ..serializers import favorite_dicts

router = APIRouter(prefix="/api/favorites", tags=["收藏"])


@router.get("")
def my_favorites(user=Depends(require_user), conn=Depends(get_conn)):
    items = rows(conn,
                 "SELECT * FROM t_shop_favorite WHERE user_id=%s ORDER BY created_at DESC",
                 (user["id"],))
    return favorite_dicts(conn, items, user)


@router.get("/page")
def my_favorites_page(page: int = Query(1, ge=1), pageSize: int = Query(20, ge=1, le=100),
                      user=Depends(require_user), conn=Depends(get_conn)):
    total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_favorite WHERE user_id=%s",
                    (user["id"],))["n"])
    items = rows(conn, "SELECT * FROM t_shop_favorite WHERE user_id=%s "
                        "ORDER BY created_at DESC LIMIT %s OFFSET %s",
                 (user["id"], pageSize, (page - 1) * pageSize))
    return {"rows": favorite_dicts(conn, items, user), "total": total,
            "pages": (total + pageSize - 1) // pageSize, "page": page}


@router.get("/count/{item_id}")
def favorite_count(item_id: int, conn=Depends(get_conn)):
    n = one(conn, "SELECT COUNT(*) AS n FROM t_shop_favorite WHERE goods_id=%s", (item_id,))["n"]
    return {"count": int(n)}


@router.get("/status/{item_id}")
def favorite_status(item_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    f = one(conn, "SELECT id FROM t_shop_favorite WHERE user_id=%s AND goods_id=%s",
            (user["id"], item_id))
    return {"favored": bool(f)}


@router.post("/toggle")
def toggle_favorite(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    try:
        item_id = int(payload.get("itemId") or payload.get("item_id"))
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="itemId 不合法") from exc
    if not one(conn, "SELECT id FROM t_shop_goods WHERE id=%s", (item_id,)):
        return {"ok": False, "msg": "商品不存在"}
    # 插入用 INSERT IGNORE，双击或重试并发不会撞唯一键报 500。
    with transaction(conn):
        existing = one(conn,
                       "SELECT id FROM t_shop_favorite WHERE user_id=%s AND goods_id=%s",
                       (user["id"], item_id))
        if existing:
            execute(conn, "DELETE FROM t_shop_favorite WHERE id=%s", (existing["id"],))
            return {"ok": True, "favored": False, "msg": "已取消收藏"}
        execute(conn, SQL_INSERT_IGNORE + " INTO t_shop_favorite(user_id,goods_id,created_at) "
                      "VALUES(%s,%s,%s)", (user["id"], item_id, datetime.now()))
        return {"ok": True, "favored": True, "msg": "已加入收藏"}


@router.delete("/{item_id}")
def remove_favorite(item_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    execute(conn, "DELETE FROM t_shop_favorite WHERE user_id=%s AND goods_id=%s",
            (user["id"], item_id))
    return {"ok": True, "msg": "已取消收藏"}
