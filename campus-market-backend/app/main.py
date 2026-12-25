"""校园集市后端入口：uvicorn app.main:app --reload"""
import asyncio
import mimetypes
import os
from contextlib import asynccontextmanager

# 商品图用 WebP（同样画质体积减半）。Python 的 mimetypes 在部分系统上
# 不认识 .webp，会按 text/plain 下发，浏览器就不渲染了 —— 显式登记一次。
mimetypes.add_type("image/webp", ".webp")

from fastapi import FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from starlette.exceptions import HTTPException as StarletteHTTPException

from .config import BASE_DIR, SESSION_COOKIE
from .monitor import AccessLogMiddleware
from .ratelimit import RateLimitMiddleware
from .routers import (admin, ai, announces, auth, bootstrap, chats, comments, dw,
                      favorites, history, hive, hot, items, meta, orders, stats, track)
from .ws import manager, session_user

# 交互文档默认关闭：/docs、/redoc、/openapi.json 会公开全部接口（含后台），
# 需要时显式 SHOW_DOCS=1 才打开。
_SHOW_DOCS = os.getenv("SHOW_DOCS", "0") == "1"


@asynccontextmanager
async def lifespan(app: FastAPI):
    """启动/关闭钩子：绑事件循环 → 数仓同实例自检 → 密码列/visible 列自检 → 拉超时订单巡检。
    退出时取消后台巡检任务，避免线程池里留下孤儿任务。"""
    # 1) 记下主事件循环：同步路由在线程池里，推送要回到这个循环执行
    manager.bind_loop(asyncio.get_running_loop())
    # 2) 数仓与业务库必须同实例（分离部署被显式放行时只告警）。
    #    这个函数里会连 MySQL，放到线程里跑，别在启动时堵住事件循环
    await asyncio.to_thread(_check_dw_instance_on_boot)
    # 3) 老库 password 列可能装不下 PBKDF2 摘要，能加宽就加宽
    await _check_schema_on_boot()
    # 4) 每分钟取消超时未支付订单，释放被占住的商品
    expire_task = asyncio.create_task(_expire_orders_loop())
    # 5) 每 6 小时清理过期会话/失败记录/限流桶与孤儿图片
    maintenance_task = asyncio.create_task(_maintenance_loop())

    try:
        yield
    finally:
        expire_task.cancel()
        maintenance_task.cancel()
        try:
            await expire_task
        except asyncio.CancelledError:
            pass                       # 正常取消：退出时不该刷一条错误日志
        except Exception as exc:       # 真异常要看得见，别和取消混在一起吞掉
            print(f"[orders] 退出巡检任务异常：{exc}")
        try:
            await maintenance_task
        except asyncio.CancelledError:
            pass
        except Exception as exc:
            print(f"[maintenance] 退出维护任务异常：{exc}")


app = FastAPI(
    title="校园集市 API",
    description="校园二手交易后端：用户 / 商品 / 收藏 / 留言 / 浏览历史 / 订单 / 即时聊天 / AI 描述生成 / 数据统计 / 公告 / 后台",
    version="1.2.0",
    lifespan=lifespan,
    docs_url="/docs" if _SHOW_DOCS else None,
    redoc_url="/redoc" if _SHOW_DOCS else None,
    openapi_url="/openapi.json" if _SHOW_DOCS else None,
)

# 压缩响应：Element Plus 等 vendor 资源 gzip 后约为原体积 1/4
app.add_middleware(GZipMiddleware, minimum_size=1024)

# 访问日志 + 慢请求日志（logs/access_YYYYMMDD.log、logs/slow_YYYYMMDD.log）
app.add_middleware(AccessLogMiddleware)

# 登录爆破 / 留言刷屏的粗粒度限流（内存滑动窗口，RATE_LIMIT=0 可关）
app.add_middleware(RateLimitMiddleware)


@app.middleware("http")
async def cache_static(request: Request, call_next):
    """第三方 vendor 资源带版本指纹依赖较少，给长缓存；业务 js/css 短缓存。"""
    response = await call_next(request)
    path = request.url.path
    if path.startswith("/api/"):
        # 数仓页的数据是「Hive 跑完才变」，浏览器启发式缓存会把刷新变成看旧数据，
        # 答辩现场按 F5 必须是最新一批，所以 API 一律不缓存
        response.headers["Cache-Control"] = "no-store, max-age=0"
    elif path.startswith("/vendor/"):
        response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
    elif path.startswith("/static/uploads/"):
        # 图片按内容哈希命名，内容变了文件名一定变，可以永久缓存
        response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
    elif path.startswith("/js/") or path == "/style.css":
        # 引用处一律带 ?v=<版本号>，改动即换 URL，可以给永久缓存
        response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
    elif path in ("/index.html", "/"):
        # 页面本体不带指纹，必须每次协商，否则升了版本号用户还看旧页
        response.headers["Cache-Control"] = "no-cache, must-revalidate"
    return response


# 上线后前后端同源，仅保留本地开发常用来源；不再允许 "null"（本地直接打开的网页带凭证跨域）
app.add_middleware(
    CORSMiddleware,
    allow_origins=[
        "http://localhost:8080", "http://127.0.0.1:8080",
        "http://localhost:5173", "http://127.0.0.1:5173",
    ],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

class _StaticFiles(StaticFiles):
    """StaticFiles 的 content-type 全靠 mimetypes.guess_type，而它在部分系统上
    不认识 .webp（返回 None → 落到 text/plain），浏览器拿到 text/plain 的图片
    标签就不渲染。这里对 .webp 直接定死 image/webp，其余按原逻辑。"""

    def guess_type(self, path):
        if str(path).lower().endswith(".webp"):
            return "image/webp"
        return super().guess_type(path)


app.mount("/static", _StaticFiles(directory=str(BASE_DIR / "static")), name="static")

# 前端静态资源（vendor / js）由后端同源托管
_FRONTEND = BASE_DIR / "frontend"
for _asset in ("vendor", "js"):
    app.mount("/" + _asset, StaticFiles(directory=str(_FRONTEND / _asset)), name=_asset)

for module in (meta, bootstrap, auth, items, favorites, comments, history, orders,
               chats, ai, stats, announces, admin, dw, track, hive, hot):
    app.include_router(module.router)


@app.get("/", tags=["前端页面"])
def index_page():
    """根路径直接返回前端页面（哈希路由，无需服务端路由转发）。"""
    return FileResponse(str(_FRONTEND / "index.html"))


@app.get("/index.html", tags=["前端页面"])
def index_html():
    return FileResponse(str(_FRONTEND / "index.html"))


@app.get("/api-info", tags=["健康检查"])
def api_info():
    """API 元信息（根路径已让给前端页面，保留接口供程序化访问）。"""
    # 文档关闭时返回空串，避免给出一个 404 地址
    docs = app.docs_url or ""
    return {"name": "校园集市 API", "docs": docs, "docsEnabled": bool(docs),
            "openapi": app.openapi_url or "", "health": "/health"}


@app.get("/style.css", tags=["前端页面"])
def style_css():
    return FileResponse(str(_FRONTEND / "style.css"), media_type="text/css")


@app.get("/health", tags=["健康检查"])
def health():
    """存活检查：进程能响应即 ok，不依赖数据库。"""
    return {"status": "ok"}


@app.get("/ready", tags=["健康检查"])
def readiness():
    """就绪检查：业务库可写连接可用，Hive 回流主表可读且有批次。"""
    from .config import DW_CONFIG
    from .db import _mysql_pool

    checks = {}
    ok = True
    pool = _mysql_pool()
    conn = None
    try:
        conn = pool.acquire()
        with conn.cursor() as cur:
            cur.execute("SELECT 1 AS ok")
            checks["mysql"] = bool(cur.fetchone())
    except Exception as exc:
        ok = False
        checks["error"] = str(exc)
    finally:
        if conn is not None:
            pool.release(conn)
    if ok:
        # 数仓库可能与业务库不在同一台机器，单独连一次，别借业务库的连接去查。
        dw_conn = None
        try:
            import pymysql
            kw = dict(DW_CONFIG)
            kw.setdefault("charset", "utf8mb4")
            kw["cursorclass"] = pymysql.cursors.DictCursor
            dw_conn = pymysql.connect(**kw)
            with dw_conn.cursor() as cur:
                cur.execute("SELECT MAX(dt) AS dt FROM ads_trade_overview_ext_1d")
                row = cur.fetchone()
            checks["dw_dt"] = str((row or {}).get("dt") or "")
            checks["dw"] = bool(checks["dw_dt"])
            ok = bool(checks["dw"])
        except Exception as exc:
            ok = False
            checks["dw"] = False
            checks["dw_error"] = str(exc)
        finally:
            if dw_conn is not None:
                try:
                    dw_conn.close()
                except Exception:
                    pass
    return JSONResponse(status_code=200 if ok else 503,
                        content={"status": "ok" if ok else "not_ready", "checks": checks})


# 统一错误响应：{code, message, detail}，code 稳定、message 供人读，detail 原样保留兼容老调用方
@app.exception_handler(StarletteHTTPException)
async def unified_http_error(request: Request, exc: StarletteHTTPException):
    return JSONResponse(
        status_code=exc.status_code,
        content={"code": exc.status_code, "message": str(exc.detail), "detail": exc.detail},
    )


@app.exception_handler(RequestValidationError)
async def unified_validation_error(request: Request, exc: RequestValidationError):
    # 参数校验失败统一成 422 + 首条错误，前端不必再解析 pydantic 的嵌套结构
    first = ""
    try:
        errs = exc.errors()
        if errs:
            loc = ".".join(str(x) for x in errs[0].get("loc", []) if x != "body")
            first = f"{loc}: {errs[0].get('msg', '')}".strip(": ")
    except Exception:
        first = ""
    return JSONResponse(
        status_code=422,
        content={"code": 422, "message": first or "请求参数不合法", "detail": first or "请求参数不合法"},
    )


def _check_dw_instance_on_boot():
    """启动自检：数仓与业务库必须同实例（否则大屏那几个跨库查询必 1146）。

    配了 DW_HOST 又指向另一台机器时，这里直接抛错让进程起不来——
    比「服务起着但大屏全空、日志里一片 1146」好排查得多。
    """
    from .config import assert_dw_instance, check_dw_instance, DW_REMOTE_OK
    try:
        assert_dw_instance()
        ok, why = check_dw_instance()
        if ok and DW_REMOTE_OK and "同实例" not in why:
            # 分离部署被 DW_REMOTE_OK=1 强行放行：不能再打「同实例」的假 OK，
            # 否则排查 1146 时日志会误导人。
            print("[config][WARN] 已用 DW_REMOTE_OK=1 绕过同实例校验：%s" % why)
        else:
            print("[config] OK: 数仓与业务库同实例")
    except RuntimeError as exc:
        # 不吞异常：拿不到正确的库，起来也是个残废服务
        print(str(exc))
        raise


async def _check_schema_on_boot():
    """启动自检：口令列宽、visible 生成列、限流表、埋点来源列、数仓运维表。

    goods_visible 是硬门槛：GOODS_VISIBLE 只有 `visible=1` 一种口径，
    列不在（或不是生成列）时 /api/items、/api/bootstrap 全部 1054，
    进程活着但前端首屏空白，所以这里直接抛错拒绝启动。
    其它几项失败只影响单项能力，打印提示后继续。
    """
    from .schema_guard import (ensure_dw_ops_tables, ensure_event_source_column,
                               ensure_goods_visible_column, ensure_rate_limit_table,
                               ensure_user_password_column)
    fatal = []
    for label, fn in (("password", ensure_user_password_column),
                      ("goods_visible", ensure_goods_visible_column),
                      ("rate_limit", ensure_rate_limit_table),
                      ("event_source", ensure_event_source_column),
                      ("dw_ops", ensure_dw_ops_tables)):
        try:
            ok, msg = await asyncio.to_thread(fn)
        except Exception as exc:
            print(f"[schema] {label} 启动自检异常：{exc}")
            ok, msg = False, str(exc)
        if ok:
            print(f"[schema] OK: {msg}")
            continue
        print("[schema] !! 库结构不满足要求：")
        print("         " + msg)
        if label == "goods_visible":
            fatal.append(msg)

    if fatal:
        print("[schema] goods_visible 是全站商品口径的唯一依赖，拒绝启动。")
        print("         修法：python db/migrate.py（结构不对用 --rebuild-visible）")
        raise RuntimeError("goods_visible 自检未通过：" + fatal[0])


async def _expire_orders_loop():
    """后台巡检：每分钟把超时未支付的订单取消掉，释放被占住的商品。

    没有这一步时，买家下完单不付款，商品会永远停在「已预订」：
    别人下不了单、卖家也下不了架。巡检放在后端进程里，
    不依赖 DolphinScheduler，本地跑也不会漏。
    """
    while True:
        try:
            n = await asyncio.to_thread(orders.expire_stale_orders)
            if n:
                print(f"[orders] 自动释放超时未支付订单 {n} 笔")
        except Exception as exc:              # 巡检失败不能拖垮服务
            print(f"[orders] 超时释放巡检失败: {exc}")
        await asyncio.sleep(60)


async def _maintenance_loop():
    """每 6 小时跑一次轻量维护；首次启动 5 分钟后执行。"""
    from .maintenance import run_maintenance
    await asyncio.sleep(300)
    while True:
        try:
            await asyncio.to_thread(run_maintenance)
        except Exception as exc:
            print(f"[maintenance] 维护失败: {exc}")
        await asyncio.sleep(6 * 3600)


@app.websocket("/api/ws")
async def realtime_channel(websocket: WebSocket):
    """实时消息通道。鉴权沿用 HTTP 的 session cookie，未登录直接 4401 关闭。

    客户端只需收：一条新消息推一次 {type:"message", conversation_id, message}。
    心跳由客户端每 30 秒发 "ping"，服务端回 "pong"。
    """
    user = session_user(websocket.cookies.get(SESSION_COOKIE, ""))
    if not user:
        await websocket.close(code=4401)
        return
    await manager.connect(user["id"], websocket)
    try:
        while True:
            text = await websocket.receive_text()
            if text == "ping":
                await websocket.send_text('{"type":"pong"}')
    except WebSocketDisconnect:
        pass
    except Exception:
        pass
    finally:
        manager.disconnect(user["id"], websocket)
