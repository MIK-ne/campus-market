"""项目配置：数据库连接、常量。可用环境变量覆盖。"""
import os
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent.parent

try:  # 可选：读取项目根目录下的 .env
    from dotenv import load_dotenv
    load_dotenv(BASE_DIR / ".env")
except ImportError:
    pass

# 数据库：只支持 MySQL（业务库 campus_market，数仓库 campus_market_dw 同实例）。

# MySQL 连接池（每个 worker 一份）：WEB_WORKERS × MYSQL_POOL 要小于 max_connections（默认 151）。
# worker 数只在这里取，server.py / main.py 不要各自读 WEB_WORKERS。
WEB_WORKERS = max(1, int(os.getenv("WEB_WORKERS", "1") or 1))
# 上限 40：uvicorn 每个 worker 的同步路由只有 40 个线程，池再大也没人用。
MYSQL_POOL = int(os.getenv("MYSQL_POOL", str(min(40, max(8, 100 // max(1, WEB_WORKERS))))))

# 业务库连接（MySQL 只当业务源库和 ADS 回流落地库，不参与任何计算）
MYSQL_CONFIG = {
    "host": os.getenv("MYSQL_HOST", "127.0.0.1"),
    "port": int(os.getenv("MYSQL_PORT", "3306")),
    "user": os.getenv("MYSQL_USER", "root"),
    "password": os.getenv("MYSQL_PASSWORD", ""),
    "database": os.getenv("MYSQL_DB", "campus_market"),
    "charset": "utf8mb4",
    "connect_timeout": 5,
}

# 数仓连接：默认与业务库同实例（同机不同库）。
# 要让数仓跑在另一台机器（如 Linux 虚拟机上的 MySQL），设 DW_HOST / DW_PORT / DW_USER / DW_PASSWORD，
# 其余未设的项自动回落到 MYSQL_*。
DW_CONFIG = {
    "host": os.getenv("DW_HOST") or os.getenv("MYSQL_HOST", "127.0.0.1"),
    "port": int(os.getenv("DW_PORT") or os.getenv("MYSQL_PORT", "3306")),
    "user": os.getenv("DW_USER") or os.getenv("MYSQL_USER", "root"),
    "password": (os.getenv("DW_PASSWORD") if os.getenv("DW_PASSWORD") is not None
                 else os.getenv("MYSQL_PASSWORD", "")),
    "database": os.getenv("MYSQL_DW_DB", "campus_market_dw"),
    "charset": "utf8mb4",
    "connect_timeout": 5,
}

# 数仓与业务库必须同实例：stats/hive/hot 三个路由用业务库连接跨库查
# `campus_market_dw.ads_*`，DW_HOST 指到别的机器会整片 1146。
# 分离部署需要先把这三个路由改成双连接，临时绕过可设 DW_REMOTE_OK=1。
DW_REMOTE_OK = os.getenv("DW_REMOTE_OK", "0") == "1"


def check_dw_instance() -> tuple:
    """检查数仓连接是否与业务库同实例。返回 (ok, 说明)。"""
    bh, bp = str(MYSQL_CONFIG["host"]).lower(), int(MYSQL_CONFIG["port"])
    dh, dp = str(DW_CONFIG["host"]).lower(), int(DW_CONFIG["port"])
    if (bh, bp) == (dh, dp):
        return True, "%s:%s（同实例，跨库查询成立）" % (dh, dp)
    msg = ("数仓连接 %s:%s 与业务库 %s:%s 不是同一实例。当前版本的大屏/数仓接口"
           "（stats/hive/hot）用的是业务库连接跨库读 ads_*，分离部署会整片 1146。"
           "要让它们分开，必须先改成双连接；临时绕过（不推荐、未验证）可设 DW_REMOTE_OK=1。"
           % (dh, dp, bh, bp))
    return (DW_REMOTE_OK, msg)


def assert_dw_instance() -> None:
    """启动时调用：配置不自洽就直接拒绝启动，而不是等业务请求报 1146。"""
    ok, msg = check_dw_instance()
    if not ok:
        raise RuntimeError("[config] " + msg)


# AI 描述生成：未配置 API_KEY 时使用内置规则模板（离线可用）
AI_API_KEY = os.getenv("AI_API_KEY", "")
AI_API_BASE = os.getenv("AI_API_BASE", "https://api.openai.com/v1").rstrip("/")
AI_MODEL = os.getenv("AI_MODEL", "gpt-4o-mini")

SESSION_HOURS = 24
SESSION_COOKIE = "cm_session"
# HTTPS 部署时置 1 让 Cookie 带 Secure；本地 HTTP 演示保持 0
COOKIE_SECURE = os.getenv("COOKIE_SECURE", "0") == "1"
# 登录失败限流：同一 IP 在窗口期内失败超过阈值则临时锁定
LOGIN_MAX_FAILS = int(os.getenv("LOGIN_MAX_FAILS", "10"))
LOGIN_WINDOW_MIN = int(os.getenv("LOGIN_WINDOW_MIN", "15"))
IMG_MAX = 10 * 1024 * 1024          # 单张图片 10MB
MAX_IMAGES = 5
PAGE_SIZE = 8
# 下单后多久没付款就自动取消并释放商品（分钟）。置 0 关闭自动释放。
# 没有这个机制时，买家下完单不付款，商品会一直停在 reserved，别人下不了单。
ORDER_TIMEOUT_MIN = int(os.getenv("ORDER_TIMEOUT_MIN", "30"))
UPLOAD_DIR = BASE_DIR / "static" / "uploads"
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
UPLOAD_PREFIX = "/static/uploads/"

CATEGORIES = [
    {"key": "digital",   "label": "闲置数码", "emoji": "💻", "g1": "#eaf1fd", "g2": "#d3e2fb"},
    {"key": "commute",   "label": "校园代步", "emoji": "🛴", "g1": "#e9f8f1", "g2": "#cdeee0"},
    {"key": "appliance", "label": "电器日用", "emoji": "🔌", "g1": "#fff4e8", "g2": "#ffe2c8"},
    {"key": "book",      "label": "图书教材", "emoji": "📚", "g1": "#eaf7f0", "g2": "#cfeade"},
    {"key": "beauty",    "label": "美妆衣物", "emoji": "👗", "g1": "#fdf0f6", "g2": "#f8dceb"},
    {"key": "sport",     "label": "运动棋牌", "emoji": "🏸", "g1": "#eef6e8", "g2": "#dbeccc"},
    {"key": "ticket",    "label": "票券小物", "emoji": "🎫", "g1": "#f4f0fb", "g2": "#e5dcf7"},
]

CONDITIONS = ["全新", "几乎全新", "九成新", "八成新", "六成新"]
CAMPUSES = ["东校区", "西校区", "南校区", "北校区", "校外周边"]

ITEM_STATUS = {"pending": {"label": "待审核", "type": "warning"},
               "on": {"label": "已通过", "type": "success"},
               "rejected": {"label": "已拒绝", "type": "danger"}}
TRADE_STATUS = {"available": {"label": "在售", "type": "success"},
                "reserved": {"label": "已预订", "type": "warning"},
                "sold": {"label": "已售出", "type": "info"}}
SHELF_STATUS = {"on": {"label": "已上架", "type": "success"},
                "off": {"label": "已下架", "type": "info"}}
ORDER_STATUS = {"created": {"label": "待付款", "type": "warning"},
                "paid": {"label": "待交付", "type": ""},
                "done": {"label": "已完成", "type": "success"},
                "cancelled": {"label": "已取消", "type": "info"}}

# ---------------------------------------------------------------------------
# 商品口径（唯一来源）
#   GOODS_VISIBLE  —— 首页/搜索可见：审核通过 + 在架 + 未售出（含已预订）
#   GOODS_ON_SALE  —— 可下单：可见且状态为 available（仅下单校验用，不是 KPI 口径）
#   GOODS_RESERVED —— 已预订但仍在架上
#   GOODS_SOLD     —— 已售出
# visible 是 db/migrate_goods_visible.sql 建的生成列，等价于「审核通过 + 在架 + 未售出」，
# 查询统一走 visible=1，才能用 (visible, created_at, id) 联合索引避免 filesort。
GOODS_VISIBLE = "visible=1"
GOODS_ON_SALE = "audit_status='on' AND shelf<>'off' AND trade_status='available'"
GOODS_RESERVED = "audit_status='on' AND shelf<>'off' AND trade_status='reserved'"
GOODS_SOLD = "trade_status='sold'"
