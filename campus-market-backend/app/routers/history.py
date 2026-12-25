"""浏览历史（拓展功能）：写入、列表、清空。"""
from datetime import datetime

from fastapi import APIRouter, Body, Depends, HTTPException, Query

from ..db import execute, get_conn, one, rows, transaction
from ..security import require_user
from ..serializers import history_dicts

router = APIRouter(prefix="/api/history", tags=["浏览历史"])


@router.get("")
def my_history(user=Depends(require_user), conn=Depends(get_conn)):
    # JOIN 商品表：商品被彻底删掉后残留的历史行不返回，
    # 否则前端会拿到 item=None 的条目，列表里就是一行空白。
    items = rows(conn,
                 "SELECT h.* FROM t_shop_history h JOIN t_shop_goods g ON g.id = h.goods_id "
                 "WHERE h.user_id=%s ORDER BY h.viewed_at DESC",
                 (user["id"],))
    return history_dicts(conn, items, user)


@router.get("/page")
def my_history_page(page: int = Query(1, ge=1), pageSize: int = Query(20, ge=1, le=100),
                    user=Depends(require_user), conn=Depends(get_conn)):
    total = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_history h "
                          "JOIN t_shop_goods g ON g.id = h.goods_id WHERE h.user_id=%s",
                    (user["id"],))["n"])
    items = rows(conn, "SELECT h.* FROM t_shop_history h JOIN t_shop_goods g ON g.id = h.goods_id "
                        "WHERE h.user_id=%s ORDER BY h.viewed_at DESC LIMIT %s OFFSET %s",
                 (user["id"], pageSize, (page - 1) * pageSize))
    return {"rows": history_dicts(conn, items, user), "total": total,
            "pages": (total + pageSize - 1) // pageSize, "page": page}


@router.post("")
def record_view(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    try:
        item_id = int(payload.get("itemId") or payload.get("item_id"))
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="itemId 不合法") from exc
    # 商品存在才落历史：只判 itemId 是数字的话，乱传一个 id 就会在历史里
    # 留下一条指向空商品的记录。
    if not one(conn, "SELECT id FROM t_shop_goods WHERE id=%s", (item_id,)):
        raise HTTPException(status_code=404, detail="商品不存在")
    with transaction(conn):
        execute(conn, "DELETE FROM t_shop_history WHERE user_id=%s AND goods_id=%s",
                (user["id"], item_id))
        execute(conn,
                "INSERT INTO t_shop_history(user_id,goods_id,viewed_at) VALUES(%s,%s,%s)",
                (user["id"], item_id, datetime.now()))
        execute(conn,
                "DELETE FROM t_shop_history WHERE user_id=%s AND id NOT IN "
                "(SELECT id FROM (SELECT id FROM t_shop_history WHERE user_id=%s "
                "ORDER BY viewed_at DESC LIMIT 200) t)", (user["id"], user["id"]))
    return {"ok": True}


@router.delete("")
def clear_history(user=Depends(require_user), conn=Depends(get_conn)):
    execute(conn, "DELETE FROM t_shop_history WHERE user_id=%s", (user["id"],))
    return {"ok": True}
