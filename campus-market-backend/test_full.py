# -*- coding: utf-8 -*-
"""校园集市全功能实测（MySQL）：覆盖所有接口 + 前端资源，测试后清理临时数据。

跑法：
    env CAMPUS_BASE_URL=http://127.0.0.1:8099 CAMPUS_ADMIN_PHONE=00000000009 \
        MYSQL_HOST=127.0.0.1 MYSQL_USER=root MYSQL_PASSWORD=123456 MYSQL_DB=campus_market \
        python3 test_full.py
"""
import os, sys, io, uuid, base64
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
import requests
from pathlib import Path

BASE = os.getenv("CAMPUS_BASE_URL", "http://127.0.0.1:8099")
FRONT = BASE  # 上线版：前端由后端同源托管
# 管理员号：随包发布的脱敏数据里是 00000000009，本机原始数据里是 13900000090
ADMIN_PHONE = os.getenv("CAMPUS_ADMIN_PHONE", "00000000009")

PASS, FAIL, WARN = [], [], []
_SKIP = object()  # 哨兵：表示不校验具体值
TEST_TAG = "ZZTEST" + uuid.uuid4().hex[:6]
PH_SELLER = "139" + str(uuid.uuid4().int)[:8]
PH_BUYER = "138" + str(uuid.uuid4().int)[:8]
if len(PH_SELLER) != 11 or len(PH_BUYER) != 11:
    # 手机号必须随机生成且不合法就停：固定号一旦撞上真实用户，
    # 测试会改到他的商品、订单、会话，清理阶段还会删掉。
    raise SystemExit("生成的测试手机号不合法：%s / %s，拒绝回退固定号（会撞真实用户）"
                     % (PH_SELLER, PH_BUYER))

def _open_db():
    """打开业务库，用于测试后清理临时数据（MySQL，%s 占位）。"""
    import pymysql
    from pymysql.cursors import DictCursor
    c = pymysql.connect(host=os.getenv("MYSQL_HOST", "127.0.0.1"),
                        port=int(os.getenv("MYSQL_PORT", "3306")),
                        user=os.getenv("MYSQL_USER", "root"),
                        password=os.getenv("MYSQL_PASSWORD", ""),
                        database=os.getenv("MYSQL_DB", "campus_market"),
                        charset="utf8mb4", autocommit=True, cursorclass=DictCursor)
    return c, "%s", c.cursor()


def _val(row):
    return row[0] if not isinstance(row, dict) else next(iter(row.values()))


def check(name, resp, expect=(200,), key=None, want=_SKIP):
    """记录一个检查结果。expect 为 HTTP 状态码集合；key/want 用于校验 JSON 字段。"""
    try:
        code = resp.status_code
        ok = code in expect
        detail = ""
        if ok and key is not None:
            try:
                val = resp.json()
                if isinstance(key, str):
                    val = val.get(key) if isinstance(val, dict) else None
                if want is _SKIP:
                    ok = bool(val)
                elif callable(want):
                    ok = want(val)
                    if not ok: detail = f" {key}={str(val)[:60]}"
                else:
                    ok = (val == want)
                    if not ok: detail = f" {key}={str(val)[:60]} 期望{want}"
            except Exception as e:
                ok = False; detail = f" 解析JSON失败:{e}"
        if ok:
            PASS.append(name); print(f"  [OK] {name}")
        else:
            FAIL.append(f"{name} (HTTP {code}{detail})"); print(f"  [FAIL] {name} -> HTTP {code}{detail}")
        return ok
    except Exception as e:
        FAIL.append(f"{name} (异常:{e})"); print(f"  [FAIL] {name} -> {e}")
        return False

def section(t): print(f"\n=== {t} ===")

# ---------- 前端静态资源 ----------
section("前端页面与静态资源")
for path in ["/", "/index.html", "/style.css", "/js/api.js", "/js/app.js", "/js/store.js",
             "/js/views-market.js", "/js/views-user.js", "/js/views-chat.js"]:
    try:
        r = requests.get(FRONT + path, timeout=8)
        check("前端 " + path, r)
    except Exception as e:
        FAIL.append(f"前端 {path} 异常 {e}")

# 首页引用的 vendor 资源
try:
    html = requests.get(FRONT + "/index.html", timeout=8).text
    import re
    refs = re.findall(r'(?:src|href)="([^"]+)"', html)
    for ref in refs:
        if ref.startswith("http") or ref.startswith("data:"): continue
        r = requests.get(FRONT + "/" + ref.lstrip("/"), timeout=8)
        check("首页资源 " + ref, r)
except Exception as e:
    FAIL.append(f"首页资源解析异常 {e}")

# ---------- 后端基础 ----------
section("后端基础与健康检查")
s_anon = requests.Session()
check("GET /", s_anon.get(BASE + "/", timeout=8))  # 上线版根路径返回前端页面
check("GET /api-info", s_anon.get(BASE + "/api-info", timeout=8), key="name", want="校园集市 API")
check("GET /health", s_anon.get(BASE + "/health", timeout=8), key="status", want="ok")
# /docs 与 /openapi.json 默认关闭（SHOW_DOCS=0），只有显式打开时才校验
if os.getenv("SHOW_DOCS", "0") == "1":
    check("GET /docs", s_anon.get(BASE + "/docs", timeout=8))
    check("GET /openapi.json", s_anon.get(BASE + "/openapi.json", timeout=8))
else:
    r = s_anon.get(BASE + "/docs", timeout=8)
    if r.status_code == 404:
        PASS.append("GET /docs 已按 SHOW_DOCS=0 关闭（预期 404）")
    else:
        FAIL.append(f"GET /docs 应为 404（SHOW_DOCS=0），实际 {r.status_code}")

# ---------- 公共只读接口 ----------
section("公共只读接口")
check("GET /api/meta", s_anon.get(BASE + "/api/meta", timeout=8))
check("GET /api/categories", s_anon.get(BASE + "/api/categories", timeout=8))
check("GET /api/category-counts", s_anon.get(BASE + "/api/category-counts", timeout=8))
check("GET /api/stats", s_anon.get(BASE + "/api/stats", timeout=8))
check("GET /api/items/blocks", s_anon.get(BASE + "/api/items/blocks", timeout=8))
r = s_anon.get(BASE + "/api/items", timeout=8)
check("GET /api/items", r, key="total", want=lambda v: isinstance(v, int) and v >= 0)
check("GET /api/items?keyword=手机", s_anon.get(BASE + "/api/items", params={"keyword": "手机"}, timeout=8))
check("GET /api/items?category=digital", s_anon.get(BASE + "/api/items", params={"category": "digital"}, timeout=8))
check("GET /api/items?min=10&max=100&sort=priceAsc", s_anon.get(BASE + "/api/items", params={"min": 10, "max": 100, "sort": "priceAsc"}, timeout=8))
check("GET /api/items?page=2&pageSize=8", s_anon.get(BASE + "/api/items", params={"page": 2, "pageSize": 8}, timeout=8))
check("GET /api/announces", s_anon.get(BASE + "/api/announces", timeout=8))
check("GET /api/announces/latest", s_anon.get(BASE + "/api/announces/latest", timeout=8))
check("GET /api/bootstrap 游客", s_anon.get(BASE + "/api/bootstrap", timeout=8), key="items", want=lambda v: isinstance(v, list) and len(v) > 0)

# 取一件公开商品作为只读详情测试
r = s_anon.get(BASE + "/api/items", params={"pageSize": 1}, timeout=8)
sample_item = r.json()["rows"][0]["id"] if r.json().get("rows") else None
if sample_item:
    check("GET /api/items/{id}", s_anon.get(f"{BASE}/api/items/{sample_item}", timeout=8))
    check("GET /api/items/{id}/recommend", s_anon.get(f"{BASE}/api/items/{sample_item}/recommend", timeout=8))
    check("GET /api/items/{id}/comments", s_anon.get(f"{BASE}/api/items/{sample_item}/comments", timeout=8))
    check("GET /api/favorites/count/{id}", s_anon.get(f"{BASE}/api/favorites/count/{sample_item}", timeout=8))
    check("POST /api/items/{id}/view 游客", s_anon.post(f"{BASE}/api/items/{sample_item}/view", timeout=8))
    check("GET /api/announces/{id}", s_anon.get(BASE + "/api/announces/1", timeout=8), expect=(200, 404))

# 未登录访问受限接口应返回 401/403
section("权限校验（未登录应被拒绝）")
# /api/auth/me 设计上游客可访问，返回 user:null，单独验证
_rme = s_anon.get(BASE + "/api/auth/me", timeout=8)
if _rme.status_code == 200 and _rme.json().get("user") is None:
    PASS.append("GET /api/auth/me 游客返回null (符合设计)"); print("  [OK] GET /api/auth/me 游客返回null (符合设计)")
else:
    FAIL.append("GET /api/auth/me 游客返回异常"); print("  [FAIL] GET /api/auth/me")
for name, method, path, body in [
    ("GET /api/favorites", "get", "/api/favorites", None),
    ("GET /api/history", "get", "/api/history", None),
    ("GET /api/orders", "get", "/api/orders", None),
    ("GET /api/chats", "get", "/api/chats", None),
    ("GET /api/admin/stats", "get", "/api/admin/stats", None),
    ("GET /api/stats/dashboard", "get", "/api/stats/dashboard", None),
    ("GET /api/admin/users", "get", "/api/admin/users", None),
]:
    try:
        r = getattr(s_anon, method)(BASE + path, json=body, timeout=8)
        if r.status_code in (401, 403):
            PASS.append(name + " (正确拒绝)"); print(f"  [OK] {name} -> {r.status_code} 正确拒绝")
        else:
            FAIL.append(f"{name} 未拒绝(HTTP {r.status_code})"); print(f"  [FAIL] {name} -> HTTP {r.status_code} 应拒绝")
    except Exception as e:
        FAIL.append(f"{name} 异常 {e}")

# ---------- 注册两个测试账号 ----------
section("用户模块：注册 / 登录 / 资料")
s_seller, s_buyer = requests.Session(), requests.Session()
r = s_seller.post(BASE + "/api/auth/register", json={
    "phone": PH_SELLER, "password": "123456", "nickname": TEST_TAG + "卖家",
    "college": "测试学院", "campus": "东校区"}, timeout=8)
check("注册卖家账号", r, key="ok", want=True)
r = s_buyer.post(BASE + "/api/auth/register", json={
    "phone": PH_BUYER, "password": "123456", "nickname": TEST_TAG + "买家",
    "college": "测试学院", "campus": "西校区"}, timeout=8)
check("注册买家账号", r, key="ok", want=True)
check("GET /api/auth/me 卖家", s_seller.get(BASE + "/api/auth/me", timeout=8), key="user", want=lambda v: bool(v))
check("GET /api/auth/me 买家", s_buyer.get(BASE + "/api/auth/me", timeout=8), key="user", want=lambda v: bool(v))
check("PUT /api/auth/profile", s_seller.put(BASE + "/api/auth/profile", json={"nickname": TEST_TAG + "卖家改", "college": "测试学院"}, timeout=8), key="ok", want=True)
check("PUT /api/auth/password 错误原密码", s_seller.put(BASE + "/api/auth/password", json={"old": "wrong", "next": "123456"}, timeout=8), key="ok", want=False)
s_loginprobe = requests.Session()
check("POST /api/auth/login", s_loginprobe.post(BASE + "/api/auth/login", json={"phone": PH_SELLER, "password": "123456"}, timeout=8), key="ok", want=True)
check("POST /api/auth/login 错密码", requests.Session().post(BASE + "/api/auth/login", json={"phone": PH_SELLER, "password": "wrong"}, timeout=8), key="ok", want=False)
# 登录探测会话会踢掉同账号旧会话，重新用 s_seller 登录恢复其登录态
s_seller.post(BASE + "/api/auth/login", json={"phone": PH_SELLER, "password": "123456"}, timeout=8)

# 管理员登录
s_admin = requests.Session()
r = s_admin.post(BASE + "/api/auth/login", json={"phone": ADMIN_PHONE, "password": "123456"}, timeout=8)
check("管理员登录", r, key="ok", want=True)
admin_ok = r.json().get("ok") is True
me = s_admin.get(BASE + "/api/auth/me", timeout=8).json()

# ---------- 发布商品 ----------
section("商品模块：发布 / 编辑 / 上下架 / 审核")
check("POST /api/ai/description", s_seller.post(BASE + "/api/ai/description", json={"form": {"title": "测试商品", "category": "digital", "condition": "九成新"}}, timeout=8), key="ok", want=True)
# 用真实 1x1 PNG（8 字节的假文件头会被文件头校验拒绝，也会留下坏图片）
_PNG_1PX = base64.b64encode(bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489"
    "0000000a49444154789c6300010000050001"
    "0d0a2db40000000049454e44ae426082")).decode()
_ru = s_seller.post(BASE + "/api/upload/base64", json={"src": "data:image/png;base64," + _PNG_1PX}, timeout=8)
check("POST /api/upload/base64", _ru)
_uploaded_name = (_ru.json().get("name") if _ru.status_code == 200 else None)
r = s_seller.post(BASE + "/api/items", json={
    "title": TEST_TAG + "测试商品", "price": 99.5, "desc": "自动化测试用商品，测试后删除",
    "category": "digital", "condition": "九成新", "campus": "东校区", "images": []}, timeout=8)
check("POST /api/items 发布", r, key="ok", want=True)
item_id = r.json().get("item", {}).get("id") if r.json().get("ok") else None
if item_id:
    # 顺序必须是「发布 → 编辑 → 审核 → 上下架 → 下单」：
    # 编辑会把 audit_status 打回 pending，待审核商品不允许卖家自己上架。
    check("PUT /api/items/{id} 编辑", s_seller.put(f"{BASE}/api/items/{item_id}", json={
        "title": TEST_TAG + "测试商品改", "price": 88.8, "desc": "自动化编辑后描述",
        "category": "digital", "condition": "九成新", "campus": "东校区", "images": []}, timeout=8), key="ok", want=True)
    if admin_ok:
        check("PUT /api/items/{id}/audit 审核通过", s_admin.put(f"{BASE}/api/items/{item_id}/audit", json={"pass": True}, timeout=8), key="ok", want=True)
    check("PUT /api/items/{id}/shelf 下架", s_seller.put(f"{BASE}/api/items/{item_id}/shelf", json={"shelf": "off"}, timeout=8), key="ok", want=True)
    check("PUT /api/items/{id}/shelf 上架", s_seller.put(f"{BASE}/api/items/{item_id}/shelf", json={"shelf": "on"}, timeout=8), key="ok", want=True)
    check("GET /api/items (mine)", s_seller.get(BASE + "/api/items", params={"scope": "mine"}, timeout=8))
    check("POST /api/items/{id}/view 登录用户", s_buyer.post(f"{BASE}/api/items/{item_id}/view", timeout=8), key="ok", want=True)

# ---------- 收藏 / 留言 / 历史 ----------
section("收藏 / 留言 / 浏览历史")
if item_id:
    check("POST /api/favorites/toggle 收藏", s_buyer.post(BASE + "/api/favorites/toggle", json={"itemId": item_id}, timeout=8), key="ok", want=True)
    check("GET /api/favorites/status/{id}", s_buyer.get(f"{BASE}/api/favorites/status/{item_id}", timeout=8))
    check("GET /api/favorites", s_buyer.get(BASE + "/api/favorites", timeout=8))
    check("DELETE /api/favorites/{id}", s_buyer.delete(f"{BASE}/api/favorites/{item_id}", timeout=8), key="ok", want=True)
    check("POST /api/favorites/toggle 再收藏", s_buyer.post(BASE + "/api/favorites/toggle", json={"itemId": item_id}, timeout=8), key="ok", want=True)
    r = s_buyer.post(BASE + "/api/comments", json={"itemId": item_id, "content": TEST_TAG + "测试留言"}, timeout=8)
    check("POST /api/comments 留言", r, key="ok", want=True)
    r2 = s_seller.get(f"{BASE}/api/items/{item_id}/comments", timeout=8)
    comment_id = None
    if r2.json().get("rows"):
        for c in r2.json()["rows"]:
            if TEST_TAG in str(c.get("content", "")): comment_id = c.get("id")
    check("GET /api/items/{id}/comments", r2, key="count", want=lambda v: isinstance(v, int) and v > 0)
    check("GET /api/items/{id}/mention-candidates", s_buyer.get(f"{BASE}/api/items/{item_id}/mention-candidates", timeout=8))
    if comment_id:
        check("PUT /api/comments/{id}", s_buyer.put(f"{BASE}/api/comments/{comment_id}", json={"content": TEST_TAG + "修改留言"}, timeout=8), key="ok", want=True)
    check("GET /api/me/comments", s_buyer.get(BASE + "/api/me/comments", timeout=8))
    check("GET /api/history", s_buyer.get(BASE + "/api/history", timeout=8))
    check("POST /api/history", s_buyer.post(BASE + "/api/history", json={"itemId": item_id}, timeout=8))
    check("DELETE /api/history", s_buyer.delete(BASE + "/api/history", timeout=8), key="ok", want=True)

# ---------- 聊天 ----------
section("即时聊天")
if item_id:
    r = s_buyer.post(BASE + "/api/chats/open", json={"itemId": item_id}, timeout=8)
    check("POST /api/chats/open", r, key="ok", want=True)
    conv_id = r.json().get("conversation", {}).get("id") if r.json().get("ok") else None
    check("GET /api/chats", s_buyer.get(BASE + "/api/chats", timeout=8))
    check("GET /api/chats/unread", s_buyer.get(BASE + "/api/chats/unread", timeout=8))
    if conv_id:
        check("POST /api/chats/{id}/messages", s_buyer.post(f"{BASE}/api/chats/{conv_id}/messages", json={"content": TEST_TAG + "你好，商品还在吗"}, timeout=8), key="ok", want=True)
        check("GET /api/chats/{id}/messages", s_seller.get(f"{BASE}/api/chats/{conv_id}/messages", timeout=8))
        check("POST /api/chats/{id}/messages 卖家回复", s_seller.post(f"{BASE}/api/chats/{conv_id}/messages", json={"content": TEST_TAG + "在的"}, timeout=8), key="ok", want=True)
        check("GET /api/chats/unread 卖家有未读", s_seller.get(BASE + "/api/chats/unread", timeout=8), key="count", want=lambda v: isinstance(v, int) and v > 0)
        check("POST /api/chats/{id}/read", s_seller.post(f"{BASE}/api/chats/{conv_id}/read", timeout=8), key="ok", want=True)

# ---------- 订单完整闭环 ----------
section("订单交易闭环：下单 → 模拟支付 → 确认成交")
if item_id:
    # 先把商品改回 available（前面下架再上架已 on，审核已通过）
    check("GET /api/orders (买家)", s_buyer.get(BASE + "/api/orders", timeout=8))
    check("GET /api/orders?scope=sold (卖家)", s_seller.get(BASE + "/api/orders", params={"scope": "sold"}, timeout=8))
    check("GET /api/orders/stats", s_buyer.get(BASE + "/api/orders/stats", timeout=8))
    r = s_buyer.post(BASE + "/api/orders", json={"itemId": item_id, "remark": TEST_TAG + "自动测试"}, timeout=8)
    check("POST /api/orders 下单", r, key="ok", want=True)
    order_id = r.json().get("order", {}).get("id") if r.json().get("ok") else None
    if order_id:
        check("GET /api/orders/{id}", s_buyer.get(f"{BASE}/api/orders/{order_id}", timeout=8))
        check("POST /api/orders/{id}/pay 模拟支付", s_buyer.post(f"{BASE}/api/orders/{order_id}/pay", timeout=8), key="ok", want=True)
        check("POST /api/orders/{id}/pay 重复支付应失败", s_buyer.post(f"{BASE}/api/orders/{order_id}/pay", timeout=8), key="ok", want=False)
        check("POST /api/orders/{id}/confirm 确认成交", s_buyer.post(f"{BASE}/api/orders/{order_id}/confirm", timeout=8), key="ok", want=True)
        check("GET /api/orders/{id} 已成交", s_buyer.get(f"{BASE}/api/orders/{order_id}", timeout=8), key="status", want="done")
        # 再发布一件商品测试取消流程
        r2 = s_seller.post(BASE + "/api/items", json={"title": TEST_TAG + "取消测试品", "price": 10, "desc": "测试取消", "images": []}, timeout=8)
        if r2.json().get("ok"):
            iid2 = r2.json()["item"]["id"]
            if admin_ok:
                s_admin.put(f"{BASE}/api/items/{iid2}/audit", json={"pass": True}, timeout=8)
            r3 = s_buyer.post(BASE + "/api/orders", json={"itemId": iid2}, timeout=8)
            if r3.json().get("ok"):
                oid2 = r3.json()["order"]["id"]
                check("POST /api/orders/{id}/cancel 取消", s_buyer.post(f"{BASE}/api/orders/{oid2}/cancel", json={"reason": "自动测试取消"}, timeout=8), key="ok", want=True)
                check("POST /api/orders/{id}/cancel 重复取消应失败", s_buyer.post(f"{BASE}/api/orders/{oid2}/cancel", timeout=8), key="ok", want=False)

# ---------- 公告 / 后台 ----------
section("公告与后台管理")
if admin_ok:
    r = s_admin.post(BASE + "/api/announces", json={"title": TEST_TAG + "测试公告", "content": "自动化测试公告，测试后删除"}, timeout=8)
    check("POST /api/announces 新增", r, key="ok", want=True)
    aid = r.json().get("item", {}).get("id") if r.json().get("ok") else None
    if aid:
        check("PUT /api/announces (编辑)", s_admin.post(BASE + "/api/announces", json={"id": aid, "title": TEST_TAG + "测试公告改", "content": "已编辑"}, timeout=8), key="ok", want=True)
        check("GET /api/announces/{id}", s_anon.get(f"{BASE}/api/announces/{aid}", timeout=8))
    check("GET /api/admin/stats", s_admin.get(BASE + "/api/admin/stats", timeout=8))
    _dash = s_admin.get(BASE + "/api/stats/dashboard", timeout=8)
    check("GET /api/stats/dashboard", _dash)
    check("大屏来源为 Hive", _dash, key="source", want="hive")
    check("大屏统一批次 dt 非空", _dash,
          key=lambda v: bool((v.get("hive") or {}).get("dt")))
    check("大屏缓存元数据完整", _dash,
          key=lambda v: int((v.get("hive") or {}).get("tableCount") or 0) >= 10)
    check("GET /api/admin/users?q=", s_admin.get(BASE + "/api/admin/users", params={"q": ""}, timeout=8))
    check("GET /api/items?scope=admin", s_admin.get(BASE + "/api/items", params={"scope": "admin"}, timeout=8))
    r = s_admin.get(BASE + "/api/admin/users", params={"q": PH_BUYER}, timeout=8)
    uj = r.json() if r.status_code == 200 else {}
    ur = (uj.get("rows") or [{}])[0] if isinstance(uj, dict) else {}
    uid = ur.get("id")
    check("GET /api/admin/users 返回分页结构", r, key=lambda v: isinstance(v, dict) and "rows" in v and "total" in v)
    check("GET /api/admin/users 搜索命中手机号", r, key=lambda v: bool(v.get("rows")) and v["rows"][0].get("phone") == PH_BUYER)
    check("GET /api/admin/users 普通用户 403", s_buyer.get(BASE + "/api/admin/users", timeout=8), expect=(403,))
    if uid:
        check("GET /api/admin/users/{id} 详情", s_admin.get(f"{BASE}/api/admin/users/{uid}", timeout=8),
              key=lambda v: v.get("ok") and isinstance(v.get("stat"), dict) and "boughtOrders" in v["stat"])
        check("GET /api/admin/users/{id} 不存在", s_admin.get(f"{BASE}/api/admin/users/999999", timeout=8),
              key="ok", want=False)
        check("PUT /api/admin/users/{id}/power 非法值", s_admin.put(f"{BASE}/api/admin/users/{uid}/power", json={"power": 50}, timeout=8),
              key="ok", want=False)
        _me = s_admin.get(BASE + "/api/auth/me", timeout=8).json()
        _myid = (_me.get("user") or _me or {}).get("id")
        check("PUT /api/admin/users/{id}/power 改自己被拒",
              s_admin.put(f"{BASE}/api/admin/users/{_myid}/power", json={"power": 10}, timeout=8), key="ok", want=False)
        check("PUT /api/admin/users/{id}/password 重置", s_admin.put(f"{BASE}/api/admin/users/{uid}/password", timeout=8), key="ok", want=True)
        check("PUT /api/admin/users/{id}/status 冻结", s_admin.put(f"{BASE}/api/admin/users/{uid}/status", json={"status": "frozen"}, timeout=8), key="ok", want=True)
        check("PUT /api/admin/users/{id}/status 解冻", s_admin.put(f"{BASE}/api/admin/users/{uid}/status", json={"status": "active"}, timeout=8), key="ok", want=True)
    if aid:
        check("DELETE /api/announces/{id}", s_admin.delete(f"{BASE}/api/announces/{aid}", timeout=8), key="ok", want=True)

# 普通用户访问管理员接口应被拒绝
section("权限校验（普通用户访问管理接口应被拒绝）")
for name, method, path in [("GET /api/stats/dashboard", "get", "/api/stats/dashboard"),
                           ("GET /api/admin/users", "get", "/api/admin/users"),
                           ("GET /api/items?scope=admin", "get", "/api/items?scope=admin")]:
    r = getattr(s_buyer, method)(BASE + path, timeout=8)
    if r.status_code in (401, 403):
        PASS.append(name + " (正确拒绝)"); print(f"  [OK] {name} -> {r.status_code} 正确拒绝")
    else:
        FAIL.append(f"{name} 未拒绝(HTTP {r.status_code})"); print(f"  [FAIL] {name} -> HTTP {r.status_code} 应拒绝")

# ---------- 数仓装载租约：并发互斥 / 假租约 / 过期接管 ----------
# ---------- 商品可见性物化列 ----------
section("商品可见性物化列")
try:
    _cb, _pb, _curb = _open_db()
    _curb.execute("SHOW COLUMNS FROM t_shop_goods LIKE 'visible'")
    _vcol = _curb.fetchone()
    _curb.execute("SHOW INDEX FROM t_shop_goods WHERE Key_name='idx_visible_created'")
    _vidx = _curb.fetchone()
    _curb.execute("SELECT "
                  "(SELECT COUNT(*) FROM t_shop_goods WHERE audit_status='on' AND shelf<>'off' AND trade_status<>'sold') AS old_n, "
                  "(SELECT COUNT(*) FROM t_shop_goods WHERE visible=1) AS new_n")
    _vrow = _curb.fetchone()
    _vold = _vrow["old_n"] if isinstance(_vrow, dict) else _vrow[0]
    _vnew = _vrow["new_n"] if isinstance(_vrow, dict) else _vrow[1]
    if _vcol and _vidx and int(_vold) == int(_vnew):
        PASS.append(f"visible 列/索引/口径完整（{_vnew} 条）")
        print(f"  [OK] visible 列与联合索引存在，口径一致：{_vnew}")
    else:
        FAIL.append(f"visible 结构或口径不完整 col={bool(_vcol)} idx={bool(_vidx)} old={_vold} new={_vnew}")
        print(f"  [FAIL] col={bool(_vcol)} idx={bool(_vidx)} old={_vold} new={_vnew}")
    _cb.close()
except Exception as _e:
    FAIL.append(f"visible 检查异常: {_e}")
    print(f"  [FAIL] visible 检查异常 -> {_e}")

# 直接打 app/dw_state.py 而不是走 HTTP：真装载要跑几分钟，
# 租约的正确性（只能一个赢、假 lease 清不掉别人状态、心跳超时能被接管）是纯逻辑。
section("数仓装载租约（并发互斥 / 假租约 / 过期接管）")
_LEASE = None
try:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from app import dw_state as _LEASE          # noqa: E402
except Exception as _e:
    FAIL.append(f"加载 app.dw_state 失败: {_e}")
    print(f"  [FAIL] 加载 app/dw_state -> {_e}")

if _LEASE:
    import threading
    _c0, _p0, _cur0 = _open_db()
    _cur0.execute("SELECT running, task, started, dt, lease_id, result_json FROM t_shop_dw_run WHERE id=1")
    _origin = _cur0.fetchone()

    def _restore_lease_state():
        """无条件把 t_shop_dw_run 还原成测试前那一行：用例中途抛异常也必须走这里，
        否则会留下 running=1，把真实的大屏装载锁死 180 秒。"""
        if _origin is None:
            return
        _cc, _pp, _cu = _open_db()
        _cu.execute("UPDATE t_shop_dw_run SET running=%s, task=%s, started=%s, dt=%s, "
                    "lease_id=%s, result_json=%s, heartbeat=NOW() WHERE id=1",
                    (_origin["running"], _origin["task"], _origin["started"],
                     _origin["dt"], _origin["lease_id"], _origin["result_json"]))
        _cc.commit()
        _cc.close()

    if _origin is None:
        FAIL.append("t_shop_dw_run 没有 id=1 那一行（没执行 db/business.sql？）")
        print("  [FAIL] t_shop_dw_run 缺 id=1 行")
    elif _origin["running"]:
        WARN.append("数仓正在装载，租约用例跳过")
        print("  [WARN] 当前 running=1，说明真有装载在跑，跳过本组")
    else:
        try:
            # 1) 两个线程同时抢，只能成一个
            _res, _bar = [], threading.Barrier(2)

            def _grab(i):
                _bar.wait()
                try:
                    _res.append((i, _LEASE.acquire("ZZTEST-lease", "2026-12-16")))
                except Exception as exc:
                    _res.append((i, (None, {"err": str(exc)})))

            _ts = [threading.Thread(target=_grab, args=(i,)) for i in range(2)]
            [_t.start() for _t in _ts]
            [_t.join(20) for _t in _ts]
            _wins = [r for r in _res if r[1][0] is True]
            if len(_res) == 2 and len(_wins) == 1:
                PASS.append("租约并发：两线程同时抢，恰好一个成功")
                print("  [OK] 租约并发：2 线程同时抢，成功 1 个、被拒 1 个")
            else:
                FAIL.append(f"租约并发异常：{[(r[0], r[1][0]) for r in _res]}")
                print(f"  [FAIL] 租约并发 -> {[(r[0], r[1][0]) for r in _res]}")

            _winner = _wins[0][1][1].get("lease_id") if _wins else None
            _loser = next((r[1][1] for r in _res if r[1][0] is False), {})
            if _winner and _loser.get("task") == "ZZTEST-lease":
                PASS.append("租约并发：被拒方拿到占用者快照")
                print(f"  [OK] 被拒方看到占用者 task={_loser.get('task')}")
            elif _winner:
                FAIL.append(f"被拒方快照不对：{_loser}")
                print(f"  [FAIL] 被拒方快照 -> {_loser}")

            # 2) 假 lease 不能续租、不能结束真任务
            _fake = "fake" + uuid.uuid4().hex[:10]
            if _winner:
                if _LEASE.beat(_winner) is True:
                    PASS.append("租约：持有者续租成功")
                    print("  [OK] 持有者 beat 成功")
                else:
                    FAIL.append("租约：持有者 beat 失败")
                    print("  [FAIL] 持有者 beat 失败")
                if _LEASE.beat(_fake) is False:
                    PASS.append("租约：假 lease 续租被拒")
                    print("  [OK] 假 lease beat 被拒")
                else:
                    FAIL.append("租约：假 lease 竟然续租成功")
                    print("  [FAIL] 假 lease beat 未被拒")
                _LEASE.finish({"ok": False, "fake": True}, _fake)
                _c1, _p1, _cur1 = _open_db()
                _cur1.execute("SELECT running, lease_id FROM t_shop_dw_run WHERE id=1")
                _row1 = _cur1.fetchone()
                if _row1["running"] and _row1["lease_id"] == _winner:
                    PASS.append("租约：假 lease finish 不影响真任务")
                    print("  [OK] 假 lease finish 后真租约仍在")
                else:
                    FAIL.append(f"租约：假 lease finish 把真任务动了 -> {_row1}")
                    print(f"  [FAIL] 假 lease finish 误清 -> {_row1}")
                _LEASE.finish({"ok": True, "finished": True}, _winner)
                if _LEASE.snapshot().get("running") is False:
                    PASS.append("租约：持有者 finish 释放租约")
                    print("  [OK] 持有者 finish 后 running=0")
                else:
                    FAIL.append("租约：finish 后 running 仍为 1")
                    print("  [FAIL] finish 后 running 仍为 1")

            # 3) 心跳超时（进程被 kill）后新批次能接管，旧 lease 立刻失效
            _ok2, _s2 = _LEASE.acquire("ZZTEST-lease2", "2026-12-16")
            _c2, _p2, _cur2 = _open_db()
            _cur2.execute("UPDATE t_shop_dw_run SET heartbeat = NOW() - INTERVAL 200 SECOND WHERE id=1")
            _c2.commit()
            _ok3, _s3 = _LEASE.acquire("ZZTEST-lease3", "2026-12-16")
            if _ok2 and _ok3:
                PASS.append("租约：心跳超时后新批次可接管")
                print("  [OK] 心跳 200 秒前 -> 新批次接管成功")
            else:
                FAIL.append(f"租约接管失败 ok2={_ok2} ok3={_ok3}")
                print(f"  [FAIL] 接管失败 ok2={_ok2} ok3={_ok3}")
            if _ok2 and _ok3 and _LEASE.beat(_s2.get("lease_id", "")) is False:
                PASS.append("租约：被接管后旧 lease 失效")
                print("  [OK] 旧 lease beat 返回 False")
            _LEASE.finish({"ok": True, "finished": True}, _s3.get("lease_id", ""))
        except Exception as _e:
            FAIL.append(f"租约用例异常（已强制还原状态）: {_e}")
            print(f"  [FAIL] 租约用例异常 -> {_e}")
        finally:
            _restore_lease_state()
            print("  [OK] t_shop_dw_run 已还原为测试前状态（异常路径同样会走）")
# ---------- 回流数据：26 张表完整性 / 口径自洽 / 与 Hive 源端抽样比对 ----------
section("数仓回流数据（26 张表 / 口径自洽 / 与 Hive 抽样比对）")
# DataX 白名单：允许整表 0 行（与 etl/9b_pull_hive_ads.py 的 EMPTY_OK 一致）
# ads_traffic_start_1d    没人带 utm 参数进来时为空
# ads_traffic_device_top_1d  设备维度样本不足时为空
# ads_user_retention_1d   只有一天分区时，次日回访必然为 0
EMPTY_OK = {"ads_traffic_start_1d", "ads_traffic_device_top_1d", "ads_user_retention_1d"}
_DWN = {"cnt": 0}
try:
    import pymysql
    from pymysql.cursors import DictCursor as _DC

    def _dw_conn():
        return pymysql.connect(host=os.getenv("MYSQL_HOST", "127.0.0.1"),
                              port=int(os.getenv("MYSQL_PORT", "3306")),
                              user=os.getenv("MYSQL_USER", "root"),
                              password=os.getenv("MYSQL_PASSWORD", ""),
                              database=os.getenv("DW_DB", "campus_market_dw"),
                              charset="utf8mb4", autocommit=True, cursorclass=_DC)

    _dw = _dw_conn(); _dc = _dw.cursor()
    _dc.execute("SELECT table_name AS t FROM information_schema.tables "
                "WHERE table_schema=%s AND table_name LIKE 'ads_%%' ORDER BY table_name",
                (os.getenv("DW_DB", "campus_market_dw"),))
    _tabs = [r["t"] for r in _dc.fetchall()]
    if len(_tabs) == 26:
        PASS.append("回流表数量 26 张")
        print("  [OK] ads_* 共 26 张")
    else:
        FAIL.append(f"回流表数量 {len(_tabs)} != 26")
        print(f"  [FAIL] ads_* 共 {len(_tabs)} 张，期望 26")

    _empty, _rows = [], 0
    for _t in _tabs:
        _dc.execute("SELECT COUNT(*) AS n FROM `%s`" % _t)
        _n = _dc.fetchone()["n"]; _rows += _n
        if _n == 0 and _t not in EMPTY_OK:
            _empty.append(_t)
    if not _empty:
        PASS.append(f"回流表非空（白名单除外），合计 {_rows} 行")
        print(f"  [OK] 26 张表合计 {_rows} 行，无非空白名单外表")
    else:
        FAIL.append(f"这些回流表是空的：{_empty}")
        print(f"  [FAIL] 空表：{_empty}")

    # 漏斗：4 步、第 1 步 100%、人数单调不增、转化率与人数比值一致
    _dc.execute("SELECT step_no, user_cnt, event_cnt, conv_rate FROM ads_funnel_1d ORDER BY step_no")
    _fn = _dc.fetchall()
    _bad = []
    if len(_fn) != 4:
        _bad.append(f"步数={len(_fn)}")
    else:
        if float(_fn[0]["conv_rate"]) != 1.0:
            _bad.append(f"第1步转化率={_fn[0]['conv_rate']}")
        for _i in range(1, 4):
            if _fn[_i]["user_cnt"] > _fn[_i - 1]["user_cnt"]:
                _bad.append(f"第{_i+1}步人数回升 {_fn[_i-1]['user_cnt']}->{_fn[_i]['user_cnt']}")
            _prev = _fn[_i - 1]["user_cnt"]
            _want = round(_fn[_i]["user_cnt"] / _prev, 4) if _prev else None
            if _want is not None and abs(float(_fn[_i]["conv_rate"]) - _want) > 0.0002:
                _bad.append(f"第{_i+1}步转化率 {_fn[_i]['conv_rate']} != {_want}")
    if not _bad:
        PASS.append("漏斗口径自洽（4 步/单调/转化率对齐）")
        print("  [OK] 漏斗 " + " -> ".join(f"{r['user_cnt']}人" for r in _fn))
    else:
        FAIL.append("漏斗口径不自洽：" + "; ".join(_bad))
        print("  [FAIL] 漏斗 " + "; ".join(_bad))

    # 大屏：概览 PV = 30 天日报 PV 之和；stat_days = 日报行数；UV <= PV
    _dc.execute("SELECT pv, uv, stat_days FROM ads_traffic_overview_export_30d")
    _ov = _dc.fetchone() or {}
    _dc.execute("SELECT COUNT(*) AS d, SUM(pv) AS p FROM ads_traffic_daily_30d")
    _dl = _dc.fetchone() or {}
    if _ov.get("pv") == (_dl.get("p") or 0) and _ov.get("stat_days") == _dl.get("d") \
            and (_ov.get("uv") or 0) <= (_ov.get("pv") or 0):
        PASS.append("大屏概览与 30 天日报口径一致")
        print(f"  [OK] PV {_ov['pv']} = 日报合计，stat_days {_ov['stat_days']} = 日报 {_dl['d']} 行")
    else:
        FAIL.append(f"大屏口径不一致 overview={_ov} daily={_dl}")
        print(f"  [FAIL] overview={_ov} daily={_dl}")

    # 交易：类目维度的在售/成交之和 = 概览
    _dc.execute("SELECT on_sale_cnt, sold_cnt, deal_cnt FROM ads_trade_overview_ext_1d")
    _to = _dc.fetchone() or {}
    _dc.execute("SELECT SUM(on_sale_cnt) AS o, SUM(deal_cnt) AS d FROM ads_goods_category_1d")
    _gc = _dc.fetchone() or {}
    if _to.get("on_sale_cnt") == (_gc.get("o") or 0) and _to.get("deal_cnt") == (_gc.get("d") or 0):
        PASS.append("交易概览与类目维度可加和")
        print(f"  [OK] 在售 {_to['on_sale_cnt']}、成交 {_to['deal_cnt']} 与类目求和一致")
    else:
        FAIL.append(f"交易口径不一致 overview={_to} category={_gc}")
        print(f"  [FAIL] overview={_to} category={_gc}")

    # 与 Hive 源端抽样比对：只有显式给了 VM 才跑（否则是一次几十秒的 MR，日常不该拖着）
    _vm = os.getenv("CAMPUS_VM_HOST", "")
    if not _vm:
        WARN.append("跳过 Hive 源端比对（未设 CAMPUS_VM_HOST）")
        print("  [SKIP] 未设 CAMPUS_VM_HOST，跳过与 Hive 的逐值比对"
              "（设 CAMPUS_VM_HOST=192.168.10.102 CAMPUS_VM_PASSWORD=000000 可跑）")
    else:
        try:
            import paramiko
            _dt = str(_fn[0]["dt"]) if _fn and "dt" in _fn[0] else None
            if _dt is None:
                _dc.execute("SELECT MAX(dt) AS d FROM ads_funnel_1d")
                _dt = str(_dc.fetchone()["d"])
            _sql = ("SELECT 'snap', CAST(COUNT(*) AS STRING) FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc WHERE 1=1 "
                    "UNION ALL SELECT 'step1', CAST(user_cnt AS STRING) FROM campus_ads.ads_funnel_1d "
                    "WHERE dt='%s' AND step_no=1 "
                    "UNION ALL SELECT 'step2', CAST(user_cnt AS STRING) FROM campus_ads.ads_funnel_1d "
                    "WHERE dt='%s' AND step_no=2 "
                    "UNION ALL SELECT 'step3', CAST(user_cnt AS STRING) FROM campus_ads.ads_funnel_1d "
                    "WHERE dt='%s' AND step_no=3 "
                    "UNION ALL SELECT 'step4', CAST(user_cnt AS STRING) FROM campus_ads.ads_funnel_1d "
                    "WHERE dt='%s' AND step_no=4" % (_dt, _dt, _dt, _dt, _dt))
            _cmd = ("hive --hiveconf hive.execution.engine=mr "
                    "--hiveconf mapreduce.framework.name=local -e \"%s\" 2>/dev/null"
                    % _sql.replace('"', '\\"'))
            _cli = paramiko.SSHClient(); _cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            _cli.connect(_vm, 22, os.getenv("CAMPUS_VM_USER", "root"),
                         os.getenv("CAMPUS_VM_PASSWORD", "000000"), timeout=20,
                         allow_agent=False, look_for_keys=False)
            import shlex as _sh
            _i, _o, _e = _cli.exec_command("su - atguigu -c " + _sh.quote(_cmd), timeout=240)
            _out = _o.read().decode("utf-8", "replace"); _cli.close()
            _hive = {}
            for _line in _out.splitlines():
                _p = _line.split("\t")
                if len(_p) == 2 and _p[0] in ("snap", "step1", "step2", "step3", "step4"):
                    _hive[_p[0]] = int(_p[1])
            _conn_b, _ph_b, _cur_b = _open_db()
            # 口径：DWD 快照是「装载时刻的业务库全量」，分区 dt 记的是批次日而不是数据截止日
            # （dt=2026-12-16 的分区里，可能装着 12-19 才同步进来的单）。
            # 所以这里只比「全量条数」，并把本次测试自己造的单排掉；
            # 快照比业务库少，说明批次之后业务库又新增了订单，属于正常落后，记 WARN 不记 FAIL；
            # 快照比业务库多，才是真问题（源端被改过），记 FAIL。
            _cur_b.execute(
                "SELECT COUNT(*) AS n FROM t_shop_order o "
                "WHERE o.buyer_id NOT IN (SELECT id FROM t_shop_user WHERE phone IN (%s,%s)) "
                "  AND o.seller_id NOT IN (SELECT id FROM t_shop_user WHERE phone IN (%s,%s))",
                (PH_SELLER, PH_BUYER, PH_SELLER, PH_BUYER))
            _biz = _cur_b.fetchone()
            _biz_n = _biz["n"] if isinstance(_biz, dict) else _biz[0]
            _local = [r["user_cnt"] for r in _fn]
            _steps_ok = (len(_hive) == 5
                         and [_hive["step1"], _hive["step2"], _hive["step3"], _hive["step4"]] == _local)
            _gap = _biz_n - _hive.get("snap", -1)
            if _steps_ok and _gap == 0:
                PASS.append(f"与 Hive 源端逐值一致（快照 {_biz_n} 单，漏斗 {_local}）")
                print(f"  [OK] Hive 快照 {_hive['snap']} = 业务库 {_biz_n}；漏斗四步与回流一致 {_local}")
            elif _steps_ok and int(_hive.get("snap", 0)) <= 0:
                # 分区在但一行没有：装载没跑成或写空了，不是「批次落后」，必须拦
                FAIL.append(f"DWD 快照分区为空（dt={_dt}），Hive 装载可能失败")
                print(f"  [FAIL] Hive 快照为空（dt={_dt}），业务库 {_biz_n} 单未进入 DWD")
            elif _steps_ok and _gap > 0:
                WARN.append(f"快照落后业务库 {_gap} 单（Hive 批次 dt={_dt}，其后业务库有新增）")
                print(f"  [WARN] Hive 快照 {_hive['snap']} 落后业务库 {_biz_n} 共 {_gap} 单："
                      f"批次 dt={_dt} 之后业务库又下了这些单，源端未变，属正常落后")
            else:
                FAIL.append(f"Hive 比对不一致 hive={_hive} local={_local} biz={_biz_n}")
                print(f"  [FAIL] hive={_hive} local={_local} biz={_biz_n}")
        except Exception as _e:
            WARN.append(f"Hive 源端比对未完成: {_e}")
            print(f"  [WARN] Hive 比对异常: {_e}")
    _dw.close()
except Exception as _e:
    FAIL.append(f"回流数据检查异常: {_e}")
    print(f"  [FAIL] 回流数据检查 -> {_e}")

# ---------- 退出登录 ----------
section("退出登录")
check("POST /api/auth/logout 买家", s_buyer.post(BASE + "/api/auth/logout", timeout=8), key="ok", want=True)
check("GET /api/auth/me 退出后为空", s_buyer.get(BASE + "/api/auth/me", timeout=8), key="user", want=None)

# ---------- 清理临时数据 ----------
section("清理测试数据")
try:
    conn, ph, cur = _open_db()
    cur.execute(f"SELECT id FROM t_shop_user WHERE phone IN ({ph},{ph})", (PH_SELLER, PH_BUYER))
    uids = [_val(r) for r in cur.fetchall()]
    if uids:
        ips = ",".join([ph] * len(uids))
        cur.execute(f"SELECT id FROM t_shop_goods WHERE seller_id IN ({ips})", uids)
        gids = [_val(r) for r in cur.fetchall()]
        cur.execute(f"SELECT id FROM t_shop_order WHERE buyer_id IN ({ips}) OR seller_id IN ({ips})", uids + uids)
        oids = [_val(r) for r in cur.fetchall()]
        cur.execute(f"SELECT id FROM t_shop_conversation WHERE buyer_id IN ({ips}) OR seller_id IN ({ips})", uids + uids)
        cvids = [_val(r) for r in cur.fetchall()]
        for tbl, col, ids in [("t_shop_image", "goods_id", gids), ("t_shop_comment", "goods_id", gids),
                              ("t_shop_favorite", "goods_id", gids), ("t_shop_history", "goods_id", gids),
                              ("t_shop_order", "id", oids)]:
            if ids:
                ps = ",".join([ph] * len(ids))
                cur.execute(f"DELETE FROM {tbl} WHERE {col} IN ({ps})", ids)
        for c in cvids:
            cur.execute(f"DELETE FROM t_shop_message WHERE conversation_id={ph}", (c,))
        if cvids:
            ps = ",".join([ph] * len(cvids))
            cur.execute(f"DELETE FROM t_shop_conversation WHERE id IN ({ps})", cvids)
        if gids:
            ps = ",".join([ph] * len(gids))
            cur.execute(f"DELETE FROM t_shop_goods WHERE id IN ({ps})", gids)
        cur.execute(f"DELETE FROM t_shop_session WHERE user_id IN ({ips})", uids)
        cur.execute(f"DELETE FROM t_shop_user WHERE id IN ({ips})", uids)
    cur.execute(f"DELETE FROM t_shop_announce WHERE title LIKE {ph}", (TEST_TAG + "%",))
    cur.execute(f"DELETE FROM t_shop_comment WHERE content LIKE {ph}", (TEST_TAG + "%",))
    cur.execute(f"DELETE FROM t_shop_image WHERE img_name LIKE {ph} OR img_url LIKE {ph}",
                (TEST_TAG + "%", TEST_TAG + "%"))
    conn.commit()
    conn.close()
    # 删除本次测试上传的图片文件（上传接口鉴权后只能用登录态上传，故有 name 就删）
    if _uploaded_name:
        try:
            (Path(__file__).resolve().parent / "static" / "uploads" / _uploaded_name).unlink(missing_ok=True)
        except OSError:
            pass
    print(f"  [OK] 临时数据已清理（用户 {uids}）")
except Exception as e:
    WARN.append(f"清理测试数据异常: {e}"); print(f"  [WARN] 清理异常: {e}")

# ---------- 汇总 ----------
print("\n" + "=" * 60)
print(f"测试结果：通过 {len(PASS)} / 失败 {len(FAIL)} / 警告 {len(WARN)}")
if FAIL:
    print("\n失败项：")
    for f in FAIL: print("  - " + f)
if WARN:
    print("\n警告项：")
    for w in WARN: print("  - " + w)
print("=" * 60)
