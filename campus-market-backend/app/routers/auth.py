"""用户与会话：登录、注册、退出、资料、改密码、注销账号。"""
import re
import secrets
from datetime import datetime, timedelta

from fastapi import APIRouter, Body, Depends, HTTPException, Request, Response

from ..config import (COOKIE_SECURE, LOGIN_MAX_FAILS, LOGIN_WINDOW_MIN,
                      SESSION_COOKIE, SESSION_HOURS)
from ..db import execute, get_conn, one, transaction
from ..ratelimit import client_ip, hit_sync
from ..refund import cancel_orders
from ..security import (create_session, current_user, destroy_session, hash_password,
                        needs_rehash, require_user, verify_password)
from ..serializers import user_dict
from ..validation import campus_name
from ..ws import manager

router = APIRouter(prefix="/api/auth", tags=["后台用户与会话"])

# 登录失败计数落库（t_shop_login_fail）：多 worker 下每个进程各有一份内存字典，
# 阈值会被放大成 进程数 × 10 次；放数据库里所有 worker 共享同一份计数。
LOGIN_FAIL_TABLE = "t_shop_login_fail"


def _client_ip(request: Request) -> str:
    # 统一走 ratelimit.client_ip：默认不采信可伪造的 X-Forwarded-For，取第一段会被换头绕过。
    # t_shop_login_fail.ip 是 VARCHAR(45)（IPv6 上限）；TRUST_PROXY=1 时 XFF 段没有长度约束，
    # 超长头会让 INSERT 撞 1406 → 每次试密码都 500，COUNT(*) 不增长，锁定形同虚设。
    return client_ip(request)[:45]


def _fail_cutoff() -> datetime:
    return datetime.now() - timedelta(minutes=LOGIN_WINDOW_MIN)


def _check_login_limit(conn, request: Request):
    n = one(conn, f"SELECT COUNT(*) AS n FROM {LOGIN_FAIL_TABLE} WHERE ip=%s AND failed_at>=%s",
            (_client_ip(request), _fail_cutoff()))["n"]
    if int(n) >= LOGIN_MAX_FAILS:
        raise HTTPException(status_code=429, detail="登录失败次数过多，请稍后再试")


def _note_login_fail(conn, request: Request):
    ip = _client_ip(request)
    execute(conn, f"INSERT INTO {LOGIN_FAIL_TABLE} (ip,failed_at) VALUES (%s,%s)",
            (ip, datetime.now()))
    # 顺手清过期，避免表无限长（每次失败只多一次 DELETE，量级很小）
    execute(conn, f"DELETE FROM {LOGIN_FAIL_TABLE} WHERE failed_at<%s", (_fail_cutoff(),))


def _login_ok(conn, request: Request):
    execute(conn, f"DELETE FROM {LOGIN_FAIL_TABLE} WHERE ip=%s", (_client_ip(request),))


def _set_cookie(response: Response, token: str):
    response.set_cookie(SESSION_COOKIE, token, max_age=SESSION_HOURS * 3600,
                        httponly=True, samesite="lax", path="/", secure=COOKIE_SECURE)


@router.post("/login")
def login(request: Request, response: Response, payload: dict = Body(...),
          conn=Depends(get_conn)):
    _check_login_limit(conn, request)
    phone = str(payload.get("phone") or "").strip()
    password = str(payload.get("password") or "")
    user = one(conn, "SELECT * FROM t_shop_user WHERE phone=%s", (phone,))
    if not user:
        _note_login_fail(conn, request)
        return {"ok": False, "msg": "该手机号还未注册"}
    if user["status"] == "frozen":
        return {"ok": False, "msg": "该账号已被冻结，请联系管理员"}
    if not verify_password(password, user["password"]):
        # password 理论上非空，但造数/人工改库可能留 NULL，这里按「密码错误」处理而不是抛 500
        _note_login_fail(conn, request)
        return {"ok": False, "msg": "密码不正确"}
    if needs_rehash(user["password"]):
        # 老数据是无盐 MD5，登录成功这一刻顺手换成 PBKDF2，用户无感
        execute(conn, "UPDATE t_shop_user SET password=%s WHERE id=%s",
                (hash_password(password), user["id"]))
    _login_ok(conn, request)
    with transaction(conn):
        token = create_session(conn, user["id"])
    _set_cookie(response, token)
    user = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user["id"],))
    return {"ok": True, "msg": "登录成功，登录状态保持 24 小时", "user": user_dict(user)}


@router.post("/register")
def register(response: Response, payload: dict = Body(...), conn=Depends(get_conn)):
    phone = str(payload.get("phone") or "").strip()
    if not re.match(r"^1\d{10}$", phone):
        return {"ok": False, "msg": "请输入 11 位手机号"}
    # 按手机号限流：同一出口 IP 后面可能是一整栋宿舍楼，按 IP 卡会误伤。
    # 放在「是否已注册」之前，反复试同一号码也计数。
    allowed, retry = hit_sync("register:phone:%s" % phone, 3, 600)
    if not allowed:
        return {"ok": False, "msg": "该手机号注册太频繁，请 %d 分钟后再试" % max(1, (retry + 59) // 60)}
    if one(conn, "SELECT id FROM t_shop_user WHERE phone=%s", (phone,)):
        return {"ok": False, "msg": "该手机号已注册，请直接登录"}
    password = str(payload.get("password") or "")
    if len(password) < 6:
        return {"ok": False, "msg": "密码至少 6 位"}
    colors = ["#076653", "#2f6fa8", "#a15c1e", "#8c3f5e", "#5b4b8a", "#0e7c74"]
    total = one(conn, "SELECT COUNT(*) AS n FROM t_shop_user")["n"]
    nickname = str(payload.get("nickname") or "").strip() or ("同学" + phone[-4:])
    qq = str(payload.get("qq") or "").strip()
    college = str(payload.get("college") or "未填写学院").strip()
    if len(nickname) > 30:
        return {"ok": False, "msg": "昵称不要超过 30 字"}
    if len(qq) > 15 or (qq and not qq.isdigit()):
        return {"ok": False, "msg": "QQ 应为 5~15 位数字"}
    if qq and len(qq) < 5:
        return {"ok": False, "msg": "QQ 应为 5~15 位数字"}
    if len(college) > 60:
        return {"ok": False, "msg": "学院名称不要超过 60 字"}
    try:
        with transaction(conn):
            cur = conn.cursor()
            cur.execute(
                "INSERT INTO t_shop_user(phone,password,nickname,qq,college,campus,power,status,color,created_at) "
                "VALUES(%s,%s,%s,%s,%s,%s,10,'active',%s,%s)",
                (phone, hash_password(password), nickname, qq,
                 college, campus_name(payload.get("campus") or "东校区"),
                 colors[total % len(colors)], datetime.now()))
            user_id = cur.lastrowid
            cur.close()
            token = create_session(conn, user_id)
    except Exception as exc:
        # 「查手机号」与 INSERT 之间有窗口：并发注册同一号码会撞 uk_phone，
        # 这里收敛成和「已注册」一样的提示，不抛 500。
        if "Duplicate entry" in str(exc) or "uk_phone" in str(exc):
            return {"ok": False, "msg": "该手机号已注册，请直接登录"}
        raise
    _set_cookie(response, token)
    user = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (user_id,))
    return {"ok": True, "msg": "注册成功，已自动登录", "user": user_dict(user)}


@router.post("/logout")
def logout(request: Request, response: Response, conn=Depends(get_conn)):
    with transaction(conn):
        destroy_session(conn, request)
    response.delete_cookie(SESSION_COOKIE, path="/")
    return {"ok": True, "msg": "已退出登录"}


@router.get("/me")
def me(user=Depends(current_user)):
    return {"user": user_dict(user) if user else None,
            "isAdmin": bool(user and int(user["power"]) >= 90),
            "sessionHoursLeft": 24 if user else 0}


@router.put("/profile")
def update_profile(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    nickname = str(payload.get("nickname") if payload.get("nickname") is not None
                   else user["nickname"]).strip()
    if not nickname:
        return {"ok": False, "msg": "用户名不能为空"}
    if len(nickname) > 30:
        return {"ok": False, "msg": "昵称不要超过 30 字"}
    new_campus = campus_name(payload["campus"]) if payload.get("campus") is not None else user["campus"]
    new_qq = str(payload["qq"]).strip() if payload.get("qq") is not None else user["qq"]
    new_college = (str(payload["college"]).strip()
                   if payload.get("college") is not None else user["college"])
    if new_qq and (not str(new_qq).isdigit() or not 5 <= len(str(new_qq)) <= 15):
        return {"ok": False, "msg": "QQ 应为 5~15 位数字"}
    if len(str(new_college or "")) > 60:
        return {"ok": False, "msg": "学院名称不要超过 60 字"}
    execute(conn,
            "UPDATE t_shop_user SET nickname=%s,qq=%s,college=%s,campus=%s WHERE id=%s",
            (nickname, new_qq, new_college, new_campus, user["id"]))
    return {"ok": True, "msg": "资料已保存"}


@router.put("/password")
def change_password(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    old = str(payload.get("old") or payload.get("oldPassword") or "")
    new = str(payload.get("next") or payload.get("newPassword") or "")
    if not verify_password(old, user["password"]):
        return {"ok": False, "msg": "原密码不正确"}
    if len(new) < 6:
        return {"ok": False, "msg": "新密码至少 6 位"}
    with transaction(conn):
        execute(conn, "UPDATE t_shop_user SET password=%s WHERE id=%s",
                (hash_password(new), user["id"]))
        # 改密后作废该用户所有会话（含当前），强制重新登录
        execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user["id"],))
    # 删会话只挡住下一次 HTTP 请求，已建立的长连接不会自己断；
    # 改密最常见的动机就是「怀疑号被人拿着」，所以必须主动踢（ws.kick 的 docstring 早就这么承诺）。
    manager.kick(user["id"])
    return {"ok": True, "msg": "密码已修改，请重新登录"}


@router.delete("/account")
def delete_account(request: Request, response: Response,
                   user=Depends(require_user), conn=Depends(get_conn)):
    """注销账号（逻辑注销）：清空会话、停用账号并改写密码，使账号无法再登录。

    采用逻辑注销而非物理删除，是为了不破坏其他用户订单、留言、会话里对本账号的引用。
    """
    uid = user["id"]
    now = datetime.now()
    with transaction(conn):
        execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (uid,))
        execute(conn, "UPDATE t_shop_user SET status='frozen',password=%s WHERE id=%s",
                (hash_password(secrets.token_urlsafe(24)), uid))
        # 注销后商品必须一起下架，否则买家付了钱却没人能交付（幽灵订单）：
        # 在售的全部下架，进行中的订单一起取消，已付款的补一张退款单。
        execute(conn, "UPDATE t_shop_goods SET shelf='off',updated_at=%s "
                      "WHERE seller_id=%s AND shelf<>'off'", (now, uid))
        # 卖家侧：我卖出去的、还在 created/paid 的订单
        cancel_orders(conn, "seller_id=%s", (uid,), by="system",
                      reason="卖家账号已注销", refund_reason="卖家账号注销自动退款")
        # 买家侧：我买进来的、还在 created/paid 的订单也要一起收，
        # 否则那件商品一直锁在 reserved，谁都动不了。
        cancel_orders(conn, "buyer_id=%s", (uid,), by="system",
                      reason="买家账号已注销", refund_reason="买家账号注销自动退款",
                      release_goods=True)
        # 自己商品身上因这些订单占用的 reserved 状态收回（商品已下架，状态也要归位）
        execute(conn, "UPDATE t_shop_goods SET trade_status='available',updated_at=%s "
                      "WHERE seller_id=%s AND trade_status='reserved'", (now, uid))
    manager.kick(uid)   # 账号已停用，长连接不能继续收推送
    response.delete_cookie(SESSION_COOKIE, path="/")
    return {"ok": True, "msg": "账号已注销，无法再登录"}
