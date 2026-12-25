"""后台用户管理：搜索、冻结解冻、删除用户。"""
import secrets

from fastapi import APIRouter, Body, Depends

from ..db import execute, get_conn, one, rows, transaction
from ..refund import cancel_orders
from ..ws import manager
from ..security import hash_password, require_admin
from ..serializers import user_dict

router = APIRouter(prefix="/api/admin", tags=["后台管理"])


@router.get("/users")
def find_users(q: str = "", page: int = 1, page_size: int = 20,
               status: str = "", role: str = "",
               conn=Depends(get_conn), admin=Depends(require_admin)):
    """后台用户列表：关键词 + 状态 + 角色筛选，服务端分页。

    和 bootstrap 下发的用户表不同，这里带手机号——bootstrap 走 public_user_dict
    会脱敏，后台必须能按手机号核实身份，所以这一个接口单独放开给管理员。
    """
    key = (q or "").strip().lower()
    conds, params = [], []
    if key:
        # 转义 LIKE 通配符，避免 ?q=%25 等价于查全部。
        # 转义符用 '!' 而不是反斜杠：MySQL 里字符串字面量的 '\' 会被当成转义引号，ESCAPE '\\' 直接语法错。
        esc = key.replace("!", "!!").replace("%", "!%").replace("_", "!_")
        like = f"%{esc}%"
        conds.append("(LOWER(nickname) LIKE %s ESCAPE '!' OR phone LIKE %s ESCAPE '!' "
                     "OR LOWER(college) LIKE %s ESCAPE '!')")
        params += [like, like, like]
    if status in ("active", "frozen"):
        conds.append("status=%s")
        params.append(status)
    if role == "admin":
        conds.append("power>=90")
    elif role == "normal":
        conds.append("power<90")
    where = ("WHERE " + " AND ".join(conds) + " ") if conds else ""

    size = max(1, min(page_size, 100))
    page = max(1, page)
    total = int(one(conn, f"SELECT COUNT(*) AS n FROM t_shop_user {where}", params or ())["n"])
    users = rows(conn,
                 f"SELECT * FROM t_shop_user {where}ORDER BY id LIMIT %s OFFSET %s",
                 params + [size, (page - 1) * size])

    # 商品数一次 GROUP BY 取齐，避免每行一条 COUNT 的 N+1
    cnt = {}
    ids = [u["id"] for u in users]
    if ids:
        marks = ",".join(["%s"] * len(ids))
        for r in rows(conn,
                      f"SELECT seller_id, COUNT(*) AS n FROM t_shop_goods "
                      f"WHERE seller_id IN ({marks}) GROUP BY seller_id", ids):
            cnt[r["seller_id"]] = int(r["n"])

    out = [dict(user_dict(u), itemCount=cnt.get(u["id"], 0)) for u in users]
    return {"ok": True, "rows": out, "total": total, "page": page, "page_size": size}


@router.get("/users/{user_id}")
def user_detail(user_id: int, conn=Depends(get_conn), admin=Depends(require_admin)):
    """用户详情：档案 + 交易画像，供后台「详情」抽屉使用。"""
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    if not u:
        return {"ok": False, "msg": "用户不存在"}

    def n(sql, *args):
        return int(one(conn, sql, args)["n"])

    stat = {
        "goods": n("SELECT COUNT(*) AS n FROM t_shop_goods WHERE seller_id=%s", user_id),
        "onSale": n("SELECT COUNT(*) AS n FROM t_shop_goods WHERE seller_id=%s "
                    "AND trade_status='available' AND shelf='on' AND audit_status='on'", user_id),
        "sold": n("SELECT COUNT(*) AS n FROM t_shop_goods WHERE seller_id=%s AND trade_status='sold'", user_id),
        "soldOrders": n("SELECT COUNT(*) AS n FROM t_shop_order WHERE seller_id=%s AND status='done'", user_id),
        "soldIncome": float(one(conn,
                                "SELECT COALESCE(SUM(price),0) AS n FROM t_shop_order "
                                "WHERE seller_id=%s AND status='done'", (user_id,))["n"]),
        "boughtOrders": n("SELECT COUNT(*) AS n FROM t_shop_order WHERE buyer_id=%s", user_id),
        "boughtDone": n("SELECT COUNT(*) AS n FROM t_shop_order WHERE buyer_id=%s AND status='done'", user_id),
        "comments": n("SELECT COUNT(*) AS n FROM t_shop_comment WHERE user_id=%s", user_id),
        "favorites": n("SELECT COUNT(*) AS n FROM t_shop_favorite WHERE user_id=%s", user_id),
        "refunds": n("SELECT COUNT(*) AS n FROM t_shop_refund WHERE buyer_id=%s OR seller_id=%s",
                     user_id, user_id),
    }
    return {"ok": True, "user": dict(user_dict(u), itemCount=stat["goods"]), "stat": stat}


def _temp_password(n: int = 10) -> str:
    """生成一次性临时口令：去掉 0/O/1/l/I 这些念不清的字符，方便管理员口头转述。"""
    alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789"
    return "".join(secrets.choice(alphabet) for _ in range(n))


@router.put("/users/{user_id}/password")
def reset_user_password(user_id: int, payload: dict = Body(default=None),
                        conn=Depends(get_conn), admin=Depends(require_admin)):
    """重置密码：不传就生成一次性随机口令（只在本条响应里出现一次），也允许管理员指定。

    库里只存 PBKDF2 哈希，明文只回给发起重置的管理员一次，不落日志、不入响应缓存。
    """
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    if not u:
        return {"ok": False, "msg": "用户不存在"}

    given = ((payload or {}).get("password") or "").strip() if isinstance(payload, dict) else ""
    if given:
        if not (8 <= len(given) <= 32):
            return {"ok": False, "msg": "指定口令长度需 8~32 位"}
        pwd, generated = given, False
    else:
        pwd, generated = _temp_password(), True

    with transaction(conn):
        # 重置口令也和注册/改密一样走 PBKDF2，不再写无盐 MD5
        execute(conn, "UPDATE t_shop_user SET password=%s WHERE id=%s",
                (hash_password(pwd), user_id))
        execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user_id,))
    # 会话删了只挡住下一次请求，连着的长连接要主动踢（和改密/冻结同一口径）
    manager.kick(user_id)
    if generated:
        return {"ok": True, "generated": True, "password": pwd,
                "msg": f"「{u['nickname']}」密码已重置为临时口令 {pwd}（请当面告知，只显示这一次），原登录态已失效"}
    return {"ok": True, "generated": False,
            "msg": f"「{u['nickname']}」密码已重置为指定口令，原登录态已失效"}


@router.put("/users/{user_id}/power")
def set_user_power(user_id: int, payload: dict = Body(...),
                   conn=Depends(get_conn), admin=Depends(require_admin)):
    """权限升降：10=普通用户，90=管理员（与库里现有取值保持一致）。"""
    level = payload.get("power")
    if level not in (10, 90):
        return {"ok": False, "msg": "权限值只能是 10 或 90"}
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    if not u:
        return {"ok": False, "msg": "用户不存在"}
    if int(u["id"]) == int(admin["id"]):
        return {"ok": False, "msg": "不能修改自己的权限"}
    if int(u["power"]) >= 90 and level < 90:
        admins = int(one(conn, "SELECT COUNT(*) AS n FROM t_shop_user WHERE power>=90")["n"])
        if admins <= 1:
            return {"ok": False, "msg": "至少要保留一个管理员"}
    with transaction(conn):
        execute(conn, "UPDATE t_shop_user SET power=%s WHERE id=%s", (level, user_id))
        # 权限变了必须重新登录，否则旧 Cookie 还带着旧身份
        execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user_id,))
    return {"ok": True, "msg": ("已设为管理员，需重新登录" if level >= 90 else "已撤销管理员权限，需重新登录")}


@router.put("/users/{user_id}/status")
def set_user_status(user_id: int, payload: dict = Body(...),
                    admin=Depends(require_admin), conn=Depends(get_conn)):
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    if not u:
        return {"ok": False, "msg": "用户不存在"}
    if int(u["power"]) >= 90:
        return {"ok": False, "msg": "不能冻结管理员账号"}
    status = payload.get("status")
    if status not in ("active", "frozen"):
        return {"ok": False, "msg": "状态不合法"}
    with transaction(conn):
        execute(conn, "UPDATE t_shop_user SET status=%s WHERE id=%s", (status, user_id))
        if status == "frozen":
            execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user_id,))
            # 冻结卖家后商品立即下架。下架有两种来源（系统冻结 / 卖家手动），
            # 这里先记下原值 frozen_shelf，解冻时按原值还原，不会把手动下架的也上回去。
            execute(conn,
                    "UPDATE t_shop_goods SET frozen_shelf=shelf, shelf='off' "
                    "WHERE seller_id=%s AND trade_status='available' "
                    "AND shelf='on' AND frozen_shelf IS NULL", (user_id,))
        else:
            execute(conn,
                    "UPDATE t_shop_goods SET shelf=frozen_shelf, frozen_shelf=NULL "
                    "WHERE seller_id=%s AND frozen_shelf IS NOT NULL", (user_id,))
    if status == "frozen":
        # 会话删了只挡住下一次请求；已经连着的 WebSocket 不会自己断，
        # 冻结的人还能靠长连接继续收消息、看推送。这里主动踢掉。
        manager.kick(user_id)
    return {"ok": True, "msg": "账号已冻结" if status == "frozen" else "账号已解冻"}


@router.delete("/users/{user_id}")
def remove_user(user_id: int, admin=Depends(require_admin), conn=Depends(get_conn)):
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    if not u:
        return {"ok": False, "msg": "用户不存在"}
    if int(u["power"]) >= 90:
        return {"ok": False, "msg": "不能删除管理员账号"}
    img_names = []
    with transaction(conn):
        goods_ids = [r["id"] for r in rows(conn,
                                           "SELECT id FROM t_shop_goods WHERE seller_id=%s",
                                           (user_id,))]
        for gid in goods_ids:
            img_names += [r["img_name"] for r in rows(
                conn, "SELECT img_name FROM t_shop_image WHERE goods_id=%s", (gid,))]
            # 取消 + 退款一步到位（统一入口），不再手写 INSERT ... t_shop_refund
            cancel_orders(conn, "goods_id=%s", (gid,),
                          by="system", reason="商品已被卖家删除")
            execute(conn, "DELETE FROM t_shop_comment WHERE goods_id=%s", (gid,))
            execute(conn, "DELETE FROM t_shop_favorite WHERE goods_id=%s", (gid,))
            execute(conn, "DELETE FROM t_shop_image WHERE goods_id=%s", (gid,))
            execute(conn, "DELETE FROM t_shop_history WHERE goods_id=%s", (gid,))
        # 买家侧：取消 + 退款走统一入口，release_goods=True 让商品从 reserved 回到在售
        cancel_orders(conn, "buyer_id=%s", (user_id,),
                      by="system", reason="买家账号已注销", release_goods=True)
        # 聊天与消息：不删的话会话列表里会残留「已注销用户」的头像和聊天记录
        conv_ids = [r["id"] for r in rows(
            conn, "SELECT id FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s",
            (user_id, user_id))]
        if conv_ids:
            marks = ",".join(["%s"] * len(conv_ids))
            execute(conn, f"DELETE FROM t_shop_message WHERE conversation_id IN ({marks})", conv_ids)
        execute(conn, "DELETE FROM t_shop_message WHERE sender_id=%s", (user_id,))
        execute(conn, "DELETE FROM t_shop_conversation WHERE buyer_id=%s OR seller_id=%s",
                (user_id, user_id))
        # 退款记录是财务流水，不能跟着账号一起删：上面 cancel_orders() 刚按
        # 「已付款取消必留痕」补完退款单，删掉会让退款额/退款率偏低、客服也查不到。
        # 表上没有外键，buyer_id/seller_id 指向已删除的 id 不影响数仓按退款单聚合。
        execute(conn, "DELETE FROM t_shop_comment WHERE user_id=%s", (user_id,))
        execute(conn, "DELETE FROM t_shop_favorite WHERE user_id=%s", (user_id,))
        execute(conn, "DELETE FROM t_shop_history WHERE user_id=%s", (user_id,))
        execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user_id,))
        # 埋点是流量历史，不删行，只把归属置空（保留 PV/UV 的可追溯性）
        execute(conn, "UPDATE t_shop_event SET user_id=NULL WHERE user_id=%s", (user_id,))
        execute(conn, "DELETE FROM t_shop_goods WHERE seller_id=%s", (user_id,))
        # 不做全局 goods 状态重置：不带 seller 条件的 UPDATE 会误改其他卖家的商品，
        # 该卖家的商品已在上面按 seller_id 删光。
        execute(conn, "DELETE FROM t_shop_user WHERE id=%s", (user_id,))
    manager.kick(user_id)   # 账号都删了，长连接必须跟着断
    # 商品图是内容寻址共享文件，必须按「还有没有别的商品在用」判断后再删
    for name in set(img_names):
        try:
            from .items import _unlink_img
            _unlink_img(name, conn)
        except Exception:
            pass
    return {"ok": True}
