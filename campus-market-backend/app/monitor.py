"""轻量监控：访问日志 + 慢查询日志。

两个诉求，不做成一套 ELK：

1. **访问日志**：每个请求一行，写 ``logs/access_YYYYMMDD.log``，
   格式与 nginx combined 对齐（时间 / 方法 / 路径 / 状态 / 耗时 / IP / UA），
   排查「谁把接口打慢了」时直接 grep 时间戳。
2. **慢日志**：请求耗时 ≥ ``SLOW_MS``（默认 200ms）时打一条到 ``logs/slow_YYYYMMDD.log``，
   同时 db 层单条 SQL ≥ ``SLOW_SQL_MS``（默认 200ms）也会打一条，带 SQL 前 300 字符。

日志按天切分，单文件不会无限长；写失败只吞异常，不能因为写日志把业务打挂。
"""
import os
import time
from datetime import datetime

from starlette.middleware.base import BaseHTTPMiddleware

LOG_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "logs")
SLOW_MS = int(os.getenv("SLOW_MS", "200"))
SLOW_SQL_MS = int(os.getenv("SLOW_SQL_MS", "200"))
ACCESS_ON = os.getenv("ACCESS_LOG", "1") != "0"


def _append(prefix, line):
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        path = os.path.join(LOG_DIR, f"{prefix}_{datetime.now():%Y%m%d}.log")
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def log_slow_sql(sql, cost_ms, params=None):
    """db 层调用：单条 SQL 超过阈值时落一条慢查询。"""
    one_line = " ".join(str(sql).split())[:300]
    _append("slow", "[%s] SQL %dms | %s | params=%s"
            % (datetime.now().strftime("%F %T"), cost_ms, one_line, str(params)[:120] if params else "-"))


class AccessLogMiddleware(BaseHTTPMiddleware):
    """请求级访问日志 + 慢请求日志。静态资源不记访问日志，只记慢的。"""

    SKIP_PREFIX = ("/vendor/", "/js/", "/static/", "/style.css")

    async def dispatch(self, request, call_next):
        start = time.perf_counter()
        try:
            response = await call_next(request)
        except Exception:
            cost = (time.perf_counter() - start) * 1000
            _append("slow", "[%s] %6.1fms | 500 | %s %s | 异常"
                    % (datetime.now().strftime("%F %T"), cost, request.method,
                       request.url.path))
            raise
        cost = (time.perf_counter() - start) * 1000
        path = request.url.path
        line = "[%s] %6.1fms | %d | %s %s%s | %s | %s" % (
            datetime.now().strftime("%F %T"), cost, response.status_code,
            request.method, path, ("?" + request.url.query) if request.url.query else "",
            request.client.host if request.client else "-",
            (request.headers.get("user-agent") or "-")[:80])
        if ACCESS_ON and not path.startswith(self.SKIP_PREFIX):
            _append("access", line)
        if cost >= SLOW_MS:
            _append("slow", line)
        response.headers["X-Response-Time"] = "%.1fms" % cost
        return response
