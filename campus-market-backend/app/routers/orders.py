"""订单交易：下单、模拟支付、取消、确认成交，商品状态联动。"""
import secrets
from datetime import datetime, timedelta

from fastapi import APIRouter, Body, Depends, HTTPException

from ..cache import invalidate
from ..config import ORDER_TIMEOUT_MIN
from ..db import execute, get_conn, one, rows, transaction
from ..refund import ensure_refund, release_if_idle
from ..security import require_user
from ..serializers import order_dict, order_dict_batch

router = APIRouter(prefix="/api/orders", tags=["订单"])


def _like(keyword: str) -> str:
    """LIKE 关键词转义：% 和 _ 是通配符，不转义的话搜一个 "%" 就等于全表扫描。

    用 '!' 作转义符（MySQL 里字符串字面量的反斜杠容易和 ESCAPE 打架）。
    """
    esc = keyword.replace("!", "!!").replace("%", "!%").replace("_", "!_")
    return "%" + esc + "%"


class _ClaimFailed(Exception):
    """事务内抢占商品失败（被其他买家抢先），用于回滚整个下单事务。"""


# 取消订单后释放商品占用的规则已收进 refund.release_if_idle（注销/删号也要用），
# 这里保留旧名字，避免调用点散落两套写法。
_release_if_idle = release_if_idle


@router.get("")
def list_orders(scope: str = "bought", status: str | None = None,
                user=Depends(require_user), conn=Depends(get_conn)):
    where = ["seller_id=%s" if scope == "sold" else "buyer_id=%s"]
    params = [user["id"]]
    if status:
        where.append("status=%s")
        params.append(status)
    items = rows(conn,
                 f"SELECT * FROM t_shop_order WHERE {' AND '.join(where)} "
                 "ORDER BY created_at DESC, id DESC", params)
    # 批量组装：固定 5 次 SQL，与 /api/orders/page 同一套（逐行 order_dict 会让一单打到 6 次以上）。
    return order_dict_batch(conn, items)


@router.get("/stats")
def order_stats(user=Depends(require_user), conn=Depends(get_conn)):
    bought = one(conn, "SELECT COUNT(*) AS n FROM t_shop_order WHERE buyer_id=%s",
                 (user["id"],))["n"]
    sold = one(conn, "SELECT COUNT(*) AS n FROM t_shop_order WHERE seller_id=%s",
               (user["id"],))["n"]
    todo_buy = one(conn,
                   "SELECT COUNT(*) AS n FROM t_shop_order WHERE buyer_id=%s "
                   "AND status IN ('created','paid')", (user["id"],))["n"]
    todo_sell = one(conn,
                    "SELECT COUNT(*) AS n FROM t_shop_order WHERE seller_id=%s AND status='paid'",
                    (user["id"],))["n"]
    return {"bought": int(bought), "sold": int(sold), "todo": int(todo_buy) + int(todo_sell)}


@router.get("/page")
def page_orders(scope: str = "bought", status: str | None = None,
                keyword: str | None = None, page: int = 1,
                pageSize: int = 20, user=Depends(require_user), conn=Depends(get_conn)):
    """订单列表分页：bought 我买的 / sold 我卖的 / admin 全站（仅管理员）。

    返回 {rows,total,pages,page}；带商品、买家、卖家三项关联，前端不用再回本地表拼。
    """
    where, params = [], []
    if scope == "admin":
        if int(user["power"]) < 90:
            raise HTTPException(status_code=403, detail="需要管理员权限")
    elif scope == "sold":
        where.append("o.seller_id=%s")
        params.append(user["id"])
    else:
        where.append("o.buyer_id=%s")
        params.append(user["id"])
    kw = (keyword or "").strip()
    if kw:
        like = _like(kw)
        where.append("(o.order_no LIKE %s ESCAPE '!' OR g.title LIKE %s ESCAPE '!')")
        params.extend([like, like])
    clause = (" WHERE " + " AND ".join(where)) if where else ""
    base = f"FROM t_shop_order o LEFT JOIN t_shop_goods g ON g.id=o.goods_id{clause}"

    # 各状态计数只按 scope + keyword，不带 status，否则切筛选条时顶部计数会被筛成 0；
    # 四个状态先补 0：GROUP BY 只返回出现过的状态，缺键前端会渲染成空白。
    counts = {"all": 0, "created": 0, "paid": 0, "done": 0, "cancelled": 0}
    for r in rows(conn, f"SELECT o.status AS s, COUNT(*) AS n {base} GROUP BY o.status", params):
        if r["n"]:
            counts[r["s"]] = int(r["n"])
        counts["all"] += int(r["n"])

    where_status, params_status = list(where), list(params)
    if status:
        where_status.append("o.status=%s")
        params_status.append(status)
    clause_status = (" WHERE " + " AND ".join(where_status)) if where_status else ""
    base_status = f"FROM t_shop_order o LEFT JOIN t_shop_goods g ON g.id=o.goods_id{clause_status}"

    total = int(one(conn, f"SELECT COUNT(*) AS n {base_status}", params_status)["n"])
    size = max(1, min(pageSize, 100))
    pages = max(1, (total + size - 1) // size)
    current = min(max(1, page), pages)
    order_rows = rows(conn,
                      f"SELECT o.* {base_status} ORDER BY o.created_at DESC, o.id DESC "
                      "LIMIT %s OFFSET %s", params_status + [size, (current - 1) * size])
    return {"rows": order_dict_batch(conn, order_rows), "total": total,
            "pages": pages, "page": current, "counts": counts}


@router.get("/{order_id}")
def get_order(order_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    o = one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,))
    if not o:
        raise HTTPException(status_code=404, detail="订单不存在")
    if user["id"] not in (o["buyer_id"], o["seller_id"]) and int(user["power"]) < 90:
        raise HTTPException(status_code=403, detail="无权查看该订单")
    return order_dict(conn, o)


@router.post("")
def create_order(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    try:
        item_id = int(payload.get("itemId") or payload.get("item_id"))
    except (TypeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="itemId 不合法") from exc
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return {"ok": False, "msg": "商品不存在"}
    if item["seller_id"] == user["id"]:
        return {"ok": False, "msg": "不能购买自己发布的商品"}
    if item["audit_status"] != "on" or item["shelf"] == "off":
        return {"ok": False, "msg": "该商品已下架，无法下单"}
    if item["trade_status"] == "sold":
        return {"ok": False, "msg": "该商品已售出"}
    if item["trade_status"] == "reserved":
        return {"ok": False, "msg": "该商品已被预订，等对方取消后可以再下单"}
    # 卖家账号若已注销/冻结，商品仍在架上也不能下单：否则买家付了钱，
    # 卖家永远登不进来交付，订单只能烂在 paid 状态（幽灵订单）。
    seller = one(conn, "SELECT status FROM t_shop_user WHERE id=%s", (item["seller_id"],))
    if not seller or seller["status"] != "active":
        return {"ok": False, "msg": "卖家账号已注销或冻结，该商品暂不可交易"}
    remark = str(payload.get("remark") or "").strip()[:200]
    try:
        with transaction(conn):
            # 带状态条件的 UPDATE 当乐观锁：审核、上下架、交易状态必须同时满足，
            # 避免“刚查完可售，后台随后下架，订单仍然插入”的竞态。
            cur = conn.cursor()
            cur.execute(
                "UPDATE t_shop_goods SET trade_status='reserved',updated_at=%s "
                "WHERE id=%s AND audit_status='on' AND shelf<>'off' AND trade_status='available'",
                (datetime.now(), item_id))
            claimed = cur.rowcount
            cur.close()
            if claimed != 1:
                raise _ClaimFailed()
            cur = conn.cursor()
            cur.execute(
                "INSERT INTO t_shop_order(order_no,goods_id,buyer_id,seller_id,price,status,remark,"
                "pay_method,created_at,updated_at) VALUES(%s,%s,%s,%s,%s,'created',%s,'',%s,%s)",
                ("TMP" + secrets.token_hex(12), item_id, user["id"],
                 item["seller_id"], item["price"], remark, datetime.now(), datetime.now()))
            order_id = cur.lastrowid
            # 订单号固定 16 位：CM + 下单日期 8 位 + 自增 id 补零 6 位。
            # 用自增 id 拼，删单再下单也不会重号；先用 TMP 随机串占位保证唯一，插入后回填正式单号。
            cur.execute("UPDATE t_shop_order SET order_no=%s WHERE id=%s",
                        ("CM" + datetime.now().strftime("%Y%m%d") + f"{order_id:06d}", order_id))
            cur.close()
    except _ClaimFailed:
        return {"ok": False, "msg": "手慢了，该商品刚被预订，等对方取消后可以再下单"}
    o = one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,))
    return {"ok": True, "msg": "下单成功，请完成模拟支付", "order": order_dict(conn, o)}


@router.post("/{order_id}/pay")
def pay_order(order_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    o = one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,))
    if not o:
        return {"ok": False, "msg": "订单不存在"}
    if o["buyer_id"] != user["id"]:
        return {"ok": False, "msg": "只有买家可以支付"}
    if o["status"] != "created":
        return {"ok": False, "msg": "当前订单状态不能支付"}
    # 状态条件放进 WHERE，用受影响行数判成败：只有 created 能被改成 paid，
    # 避免并发下已取消的订单被支付、同一单被重复支付。
    with transaction(conn):
        n = execute(conn,
                    "UPDATE t_shop_order SET status='paid',paid_at=%s,pay_method='模拟支付',"
                    "updated_at=%s WHERE id=%s AND status='created'",
                    (datetime.now(), datetime.now(), order_id))
    if n != 1:
        return {"ok": False, "msg": "订单状态已变化（可能已被支付或取消），请刷新后重试"}
    return {"ok": True, "msg": "模拟支付成功，等待卖家交付",
            "order": order_dict(conn, one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,)))}


@router.post("/{order_id}/cancel")
def cancel_order(order_id: int, payload: dict = Body(default={}),
                 user=Depends(require_user), conn=Depends(get_conn)):
    o = one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,))
    if not o:
        return {"ok": False, "msg": "订单不存在"}
    is_buyer = o["buyer_id"] == user["id"]
    is_seller = o["seller_id"] == user["id"]
    is_admin = int(user["power"]) >= 90
    if not is_buyer and not is_seller and not is_admin:
        return {"ok": False, "msg": "无权操作该订单"}
    if o["status"] == "done":
        return {"ok": False, "msg": "已完成的订单不能取消"}
    if o["status"] == "cancelled":
        return {"ok": False, "msg": "订单已取消"}
    # cancel_by 是审计字段，必须由服务端身份推导，不能信任前端传入的 by。
    by = "admin" if is_admin else ("buyer" if is_buyer else "seller")
    reason = str(payload.get("reason") or "").strip()
    reason = reason or {"admin": "管理员取消订单", "seller": "卖家取消交易",
                        "buyer": "买家主动取消"}[by]
    # cancel_reason 是 VARCHAR(200)：粘贴长文本时严格模式会 1406，整单事务回滚成 500。
    # 理由只是给人看的备注，截断比报错合理。
    reason = reason[:200]
    # 条件更新 + FOR UPDATE：只有进行中的订单能取消，避免与支付/确认并发互相覆盖；
    # 锁住这一行才能可靠判断取消前是否已付款，已付款的必须补退款单。
    with transaction(conn):
        locked = one(conn, "SELECT status FROM t_shop_order WHERE id=%s FOR UPDATE", (order_id,))
        prev = str(locked["status"]) if locked else ""
        n = 0
        if prev in ("created", "paid"):
            n = execute(conn,
                        "UPDATE t_shop_order SET status='cancelled',cancelled_at=%s,cancel_by=%s,"
                        "cancel_reason=%s,updated_at=%s WHERE id=%s AND status IN ('created','paid')",
                        (datetime.now(), by, reason, datetime.now(), order_id))
        if n == 1:
            if prev == "paid":
                # 退款单统一由 app/refund.py 出，三个入口（订单取消/删商品/删用户）口径一致
                ensure_refund(conn, o, "订单取消自动退款：" + reason)
            _release_if_idle(conn, o["goods_id"])
    if n != 1:
        return {"ok": False, "msg": "订单状态已变化（可能已完成或已取消），请刷新后重试"}
    return {"ok": True, "msg": "订单已取消",
            "order": order_dict(conn, one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,)))}


@router.post("/{order_id}/confirm")
def confirm_order(order_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    o = one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,))
    if not o:
        return {"ok": False, "msg": "订单不存在"}
    if o["buyer_id"] != user["id"]:
        return {"ok": False, "msg": "只有买家可以确认成交"}
    if o["status"] != "paid":
        return {"ok": False, "msg": "请先完成模拟支付，再确认成交"}
    with transaction(conn):
        n = execute(conn,
                    "UPDATE t_shop_order SET status='done',finished_at=%s,updated_at=%s "
                    "WHERE id=%s AND status='paid'",
                    (datetime.now(), datetime.now(), order_id))
        if n == 1:
            execute(conn,
                    "UPDATE t_shop_goods SET trade_status='sold',sold_at=%s,updated_at=%s WHERE id=%s",
                    (datetime.now(), datetime.now(), o["goods_id"]))
    if n != 1:
        return {"ok": False, "msg": "订单状态已变化（可能已完成或已取消），请刷新后重试"}
    invalidate("counts")  # 商品转 sold，在售数减一
    return {"ok": True, "msg": "交易完成，商品已标记为已售出",
            "order": order_dict(conn, one(conn, "SELECT * FROM t_shop_order WHERE id=%s", (order_id,)))}


def expire_stale_orders(minutes: int | None = None) -> int:
    """把超时未支付的 created 订单自动取消，并释放被占住的商品。

    下单即把商品置 reserved，不设超时的话买家不付款也不取消，商品会一直被锁着。
    created 超过 ORDER_TIMEOUT_MIN 分钟（默认 30）就自动取消。

    只处理 created，不碰 paid：已付款的订单要走取消流程留痕。
    """
    from ..db import _mysql_pool          # 后台任务没有请求上下文，自己借连接

    mins = ORDER_TIMEOUT_MIN if minutes is None else int(minutes)
    if mins <= 0:                          # 置 0 表示关闭自动释放
        return 0
    deadline = datetime.now() - timedelta(minutes=mins)
    pool = _mysql_pool()
    conn = pool.acquire()
    done = 0
    try:
        stale = rows(conn,
                     "SELECT id,goods_id FROM t_shop_order WHERE status='created' "
                     "AND created_at < %s ORDER BY id LIMIT 200", (deadline,))
        for s in stale:
            try:
                with transaction(conn):
                    k = execute(conn,
                                "UPDATE t_shop_order SET status='cancelled',cancelled_at=%s,"
                                "cancel_by='system',cancel_reason='下单超时未支付，已自动取消',"
                                "updated_at=%s WHERE id=%s AND status='created'",
                                (datetime.now(), datetime.now(), s["id"]))
                    if k == 1:
                        _release_if_idle(conn, s["goods_id"])
                        done += 1
            except Exception:
                continue
    finally:
        pool.release(conn)
    if done:
        invalidate("counts")
    return done
