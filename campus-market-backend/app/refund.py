"""退款单的统一出口。

订单取消 → 已付款的必须补一张退款单，取消方有四处：
  routers/orders.py  买家/卖家取消订单
  routers/items.py   卖家删除商品
  routers/admin.py   管理员删除用户/商品
全部走这里，保证「取消即留痕」，数仓 ads_refund_analysis_1d 的退款额才完整。
"""
from datetime import datetime

from .db import execute, one, rows


def ensure_refund(conn, order, reason):
    """给一张已付款订单补退款单；已有退款单就不重复插（幂等）。"""
    if one(conn, "SELECT id FROM t_shop_refund WHERE order_id=%s", (order["id"],)):
        return 0
    now = datetime.now()
    return execute(
        conn,
        "INSERT INTO t_shop_refund(order_id,buyer_id,seller_id,goods_id,amount,"
        "reason,status,created_at,finished_at) "
        "VALUES(%s,%s,%s,%s,%s,%s,'agreed',%s,%s)",
        (order["id"], order["buyer_id"], order["seller_id"], order["goods_id"],
         order["price"], str(reason)[:40], now, now))


def release_if_idle(conn, goods_id):
    """订单取消后释放商品占用：同一件商品还有别的 created/paid 订单就不动。

    「取消订单」不等于「商品变回在售」——reserved 状态是下单时抢下来的，
    只把订单改 cancelled 会让商品永远锁在 reserved，卖家再也卖不出去。
    这里和下单时的抢占规则（orders.py）口径保持一致。
    """
    active = one(conn,
                 "SELECT id FROM t_shop_order WHERE goods_id=%s AND status IN ('created','paid')",
                 (goods_id,))
    if not active:
        execute(conn,
                "UPDATE t_shop_goods SET trade_status='available',sold_at=NULL WHERE id=%s "
                "AND trade_status='reserved'", (goods_id,))


def cancel_orders(conn, where_sql, params, by, reason, refund_reason=None,
                  release_goods=False):
    """取消满足条件的 created/paid 订单，已付款的自动补退款单。

    必须在事务里调用；FOR UPDATE 锁住待取消的行，避免和支付/确认成交并发打架。
    release_goods=True 时顺带把因这些订单被占用的商品放回在售（买家侧取消用）。
    返回实际被取消的订单数。
    """
    todo = rows(conn,
                "SELECT id,buyer_id,seller_id,goods_id,price,status FROM t_shop_order "
                "WHERE %s AND status IN ('created','paid') FOR UPDATE" % where_sql,
                params)
    n = 0
    for o in todo:
        now = datetime.now()
        n += execute(conn,
                     "UPDATE t_shop_order SET status='cancelled',cancelled_at=%s,cancel_by=%s,"
                     "cancel_reason=%s,updated_at=%s WHERE id=%s AND status IN ('created','paid')",
                     (now, by, reason, now, o["id"]))
        if o["status"] == "paid":
            ensure_refund(conn, o, refund_reason or (reason + "自动退款"))
        if release_goods:
            release_if_idle(conn, o["goods_id"])
    return n
