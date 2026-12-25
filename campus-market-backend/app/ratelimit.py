"""接口限流：MySQL 多实例共享计数，内存模式作为降级兜底。

RATE_LIMIT_BACKEND=auto（默认）优先写 t_shop_rate_limit；旧库缺表或数据库异常时
自动降级到进程内存并打印告警。RATE_LIMIT_BACKEND=memory 可强制单进程模式。
"""
import asyncio
import hashlib
import logging
import os
import time
from collections import defaultdict, deque
from datetime import datetime, timedelta

from starlette.middleware.base import BaseHTTPMiddleware
from starlette.responses import JSONResponse

log = logging.getLogger("campus.ratelimit")

# (次数, 窗口秒数)
# 注册按手机号在路由内限流（见 auth.register）：校园网/Nginx 后所有学生共用
# 一个出口 IP，按 IP 限 5 次/分钟会让整栋楼都注册不了。
LIMITS = {
    ("POST", "/api/auth/login"): (20, 60),
    ("POST", "/api/auth/register"): (30, 60),
    ("POST", "/api/comments"): (30, 60),
    ("POST", "/api/ai/description"): (10, 60),
    ("POST", "/api/track"): (120, 60),
}

_ON = os.getenv("RATE_LIMIT", "1") != "0"
_BACKEND = os.getenv("RATE_LIMIT_BACKEND", "auto").lower()
_hits: dict[tuple[str, str], deque] = defaultdict(deque)
_last_cleanup = 0.0
_mysql_cooldown_until = 0.0

_TRUST_PROXY = os.getenv("TRUST_PROXY", "0") == "1"
_PROXY_HOPS = int(os.getenv("TRUST_PROXY_HOPS", "1") or 1)


def client_ip(request) -> str:
    """客户端真实 IP。只有显式信任反向代理时才读取 X-Forwarded-For。"""
    if _TRUST_PROXY:
        fwd = request.headers.get("x-forwarded-for", "")
        parts = [p.strip() for p in fwd.split(",") if p.strip()]
        if parts:
            return parts[max(0, len(parts) - _PROXY_HOPS)]
        real = request.headers.get("x-real-ip", "").strip()
        if real:
            return real
    return request.client.host if request.client else "-"


_client_key = client_ip


def _memory_hit(key: str, limit: int, window: int):
    global _last_cleanup
    now = time.time()
    if now - _last_cleanup > 300:
        for old_key, q in list(_hits.items()):
            while q and now - q[0] > window:
                q.popleft()
            if not q:
                _hits.pop(old_key, None)
        _last_cleanup = now
    q = _hits[key]
    while q and now - q[0] > window:
        q.popleft()
    if len(q) >= limit:
        retry = int(window - (now - q[0])) + 1
        return False, retry
    q.append(now)
    return True, 0


def _mysql_hit(key: str, limit: int, window: int):
    """固定窗口计数；所有 worker/实例共享 t_shop_rate_limit。"""
    from .db import _mysql_pool, transaction

    bucket = hashlib.sha256(key.encode("utf-8")).hexdigest()
    cutoff = datetime.now() - timedelta(seconds=window)
    pool = _mysql_pool()
    conn = pool.acquire()
    try:
        with transaction(conn):
            cur = conn.cursor()
            cur.execute(
                "INSERT INTO t_shop_rate_limit(bucket_key,window_start,hits) VALUES(%s,NOW(),1) "
                "ON DUPLICATE KEY UPDATE "
                "hits=IF(window_start < %s,1,hits+1),"
                "window_start=IF(window_start < %s,NOW(),window_start)",
                (bucket, cutoff, cutoff),
            )
            cur.execute("SELECT hits,window_start FROM t_shop_rate_limit WHERE bucket_key=%s",
                        (bucket,))
            row = cur.fetchone()
            cur.close()
        hits = int((row or {}).get("hits") or 1)
        started = (row or {}).get("window_start")
        if hits > limit:
            elapsed = (datetime.now() - started).total_seconds() if started else 0
            return False, max(1, int(window - elapsed))
        return True, 0
    finally:
        pool.release(conn)


async def _hit(key: str, limit: int, window: int):
    global _mysql_cooldown_until
    if _BACKEND == "memory":
        return _memory_hit(key, limit, window)
    if time.time() < _mysql_cooldown_until:
        return _memory_hit(key, limit, window)
    try:
        return await asyncio.to_thread(_mysql_hit, key, limit, window)
    except Exception as exc:
        _mysql_cooldown_until = time.time() + 30
        log.warning("MySQL 限流不可用，30 秒内降级内存模式：%s", exc)
        return _memory_hit(key, limit, window)


def hit_sync(key: str, limit: int, window: int):
    """同步限流，供路由内部按业务键（手机号、商品 id）限流。

    中间件拿不到请求体，没法按手机号分桶，所以注册这类「同一出口 IP 有大量
    真实用户」的接口要在 handler 里自己调本函数。
    """
    global _mysql_cooldown_until
    if not _ON:
        return True, 0
    if _BACKEND == "memory" or time.time() < _mysql_cooldown_until:
        return _memory_hit(key, limit, window)
    try:
        return _mysql_hit(key, limit, window)
    except Exception as exc:
        _mysql_cooldown_until = time.time() + 30
        log.warning("MySQL 限流不可用，30 秒内降级内存模式：%s", exc)
        return _memory_hit(key, limit, window)


class RateLimitMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request, call_next):
        rule = LIMITS.get((request.method, request.url.path))
        if not _ON or not rule:
            return await call_next(request)

        limit, window = rule
        key = "%s|%s" % (request.url.path, _client_key(request))
        allowed, retry = await _hit(key, limit, window)
        if not allowed:
            return JSONResponse(
                {"ok": False, "msg": "请求过于频繁，请 %s 秒后再试" % retry},
                status_code=429,
                headers={"Retry-After": str(retry)},
            )
        return await call_next(request)
