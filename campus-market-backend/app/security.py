"""密码哈希 + 24 小时服务端 Session。

口令从「无盐 MD5」升级到 PBKDF2-SHA256（每个用户独立盐、26 万次迭代）。
升级是渐进式的：老数据仍是 32 位大写 MD5，登录时用 verify_password 兼容校验，
校验通过后立刻把这一行改写成 PBKDF2（needs_rehash 为真），用户无感。
注意 t_shop_user.password 必须扩到 VARCHAR(255)，见 db/migrate_password.sql。
"""
import hashlib
import hmac
import secrets
from datetime import datetime, timedelta

from fastapi import Depends, HTTPException, Request

from .config import SESSION_COOKIE, SESSION_HOURS
from .db import execute, get_conn, one

PBKDF2_PREFIX = "pbkdf2_sha256"
PBKDF2_ITER = 260000


def md5(text: str) -> str:
    """32 位大写 MD5。只用于校验历史数据，新密码一律走 hash_password。"""
    return hashlib.md5(str(text or "").encode("utf-8")).hexdigest().upper()


def hash_password(password: str) -> str:
    salt = secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", str(password or "").encode("utf-8"),
                             salt.encode("utf-8"), PBKDF2_ITER)
    return "%s$%d$%s$%s" % (PBKDF2_PREFIX, PBKDF2_ITER, salt, dk.hex())


def needs_rehash(stored: str) -> bool:
    """老 MD5 或迭代次数偏低的哈希，登录成功后顺手升级。"""
    s = str(stored or "")
    if not s.startswith(PBKDF2_PREFIX + "$"):
        return True
    try:
        return int(s.split("$")[1]) < PBKDF2_ITER
    except (IndexError, ValueError):
        return True


def verify_password(password: str, stored: str) -> bool:
    s = str(stored or "")
    if s.startswith(PBKDF2_PREFIX + "$"):
        parts = s.split("$")
        if len(parts) != 4:
            return False
        try:
            it = int(parts[1])
        except ValueError:
            return False
        dk = hashlib.pbkdf2_hmac("sha256", str(password or "").encode("utf-8"),
                                 parts[2].encode("utf-8"), it)
        return hmac.compare_digest(dk.hex(), parts[3])
    # 历史数据：无盐 MD5，比较也走等时比较，避免按字节提前返回
    return hmac.compare_digest(s.upper(), md5(password))


def new_token() -> str:
    return secrets.token_urlsafe(48)


def read_token(request: Request) -> str:
    token = request.cookies.get(SESSION_COOKIE, "")
    if token:
        return token
    auth = request.headers.get("Authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    return ""


def create_session(conn, user_id: int) -> str:
    token = new_token()
    execute(conn, "DELETE FROM t_shop_session WHERE user_id=%s", (user_id,))
    execute(conn,
            "INSERT INTO t_shop_session(token,user_id,expires_at,created_at) VALUES(%s,%s,%s,%s)",
            (token, user_id,
             datetime.now() + timedelta(hours=SESSION_HOURS), datetime.now()))
    execute(conn, "UPDATE t_shop_user SET last_login=%s WHERE id=%s", (datetime.now(), user_id))
    return token


def destroy_session(conn, request: Request) -> None:
    token = read_token(request)
    if token:
        execute(conn, "DELETE FROM t_shop_session WHERE token=%s", (token,))


def current_user(request: Request, conn=Depends(get_conn)):
    """返回当前登录用户（未登录返回 None），过期会话自动清除。"""
    token = read_token(request)
    if not token:
        return None
    s = one(conn,
            "SELECT user_id,expires_at FROM t_shop_session WHERE token=%s", (token,))
    if not s:
        return None
    expires = s["expires_at"]
    if not isinstance(expires, datetime):
        # 只可能是库里被写坏（列类型是 DATETIME），当作失效处理
        execute(conn, "DELETE FROM t_shop_session WHERE token=%s", (token,))
        return None
    if expires < datetime.now():
        execute(conn, "DELETE FROM t_shop_session WHERE token=%s", (token,))
        return None
    u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (s["user_id"],))
    if not u or u["status"] == "frozen":
        return None
    return u


def require_user(user=Depends(current_user)):
    if not user:
        raise HTTPException(status_code=401, detail="请先登录")
    return user


def require_admin(user=Depends(require_user)):
    if int(user["power"]) < 90:
        raise HTTPException(status_code=403, detail="需要管理员权限")
    return user


def can_manage_item(user, item) -> bool:
    return bool(user and (int(item["seller_id"]) == int(user["id"]) or int(user["power"]) >= 90))
