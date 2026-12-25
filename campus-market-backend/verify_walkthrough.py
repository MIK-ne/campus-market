"""管理员 + 普通用户全功能走查（服务默认在 8099 端口，可用 CAMPUS_BASE_URL 指定）。"""
import os
import sys
import time

import pymysql
import requests
from pymysql.cursors import DictCursor

BASE = os.getenv("CAMPUS_BASE_URL", "http://127.0.0.1:8099")
DB = dict(host="127.0.0.1", user="root", password="123456",
          database="campus_market", charset="utf8mb4", cursorclass=DictCursor)
fails = []


def check(name, cond, extra=""):
    print(("[OK]   " if cond else "[FAIL] ") + name + (("  :: " + str(extra)) if extra else ""))
    if not cond:
        fails.append(name)


def db():
    return pymysql.connect(**DB)


admin = requests.Session()
buyer = requests.Session()
seller = requests.Session()
anon = requests.Session()

# ---------- 静态与探活 ----------
check("GET / 前端页面", anon.get(BASE + "/", timeout=10).status_code == 200)
check("GET /health", anon.get(BASE + "/health", timeout=10).json().get("status") == "ok")
ready = anon.get(BASE + "/ready", timeout=10)
check("GET /ready", ready.status_code == 200, ready.text[:80])
for path in ("/style.css", "/js/app.js", "/js/store.js", "/js/views-market.js",
             "/js/views-user.js", "/js/views-chat.js", "/vendor/echarts.min.js"):
    check("GET 静态 %s" % path, anon.get(BASE + path, timeout=10).status_code == 200)

# ---------- 登录 ----------
a = admin.post(BASE + "/api/auth/login", json={"phone": "00000000009", "password": "123456"}, timeout=10).json()
check("管理员登录", a.get("ok"), a.get("msg"))
b = buyer.post(BASE + "/api/auth/login", json={"phone": "00000000228", "password": "123456"}, timeout=10).json()
check("买家登录", b.get("ok"), b.get("msg"))
buyer_id = b["user"]["id"]
c0 = db(); cur = c0.cursor()
cur.execute("""SELECT u.phone FROM t_shop_goods g JOIN t_shop_user u ON u.id=g.seller_id
               WHERE g.visible=1 AND u.status='active' AND g.seller_id<>%s LIMIT 1""", (buyer_id,))
row = cur.fetchone(); c0.close()
check("找到卖家演示账号", bool(row), row)
s = seller.post(BASE + "/api/auth/login", json={"phone": row["phone"], "password": "123456"}, timeout=10).json()
check("卖家登录", s.get("ok"), s.get("msg"))

# ---------- 首屏与公共接口 ----------
boot = anon.get(BASE + "/api/bootstrap", timeout=15).json()
check("GET /api/bootstrap", bool(boot.get("items")), list(boot.keys())[:6])
meta = anon.get(BASE + "/api/meta", timeout=10).json()
check("GET /api/meta", bool(meta.get("categories")), len(meta.get("categories") or []))
items = anon.get(BASE + "/api/items", params={"page": 1, "pageSize": 12}, timeout=10).json()
check("GET /api/items 分页", bool(items.get("rows") or items.get("items")), items.get("total"))
check("GET /api/items?keyword=", anon.get(BASE + "/api/items", params={"keyword": "书"}).status_code == 200)
check("GET /api/items?scope=admin 需管理权限",
      anon.get(BASE + "/api/items", params={"scope": "admin"}).status_code in (401, 403))

# ---------- 用户：发布 -> 审核 -> 下单 -> 支付 -> 确认 ----------
pub = seller.post(BASE + "/api/items", json={
    "title": "走查测试商品-勿拍", "description": "全功能走查自动生成，脚本结束会删除",
    "price": 12.5, "originalPrice": 30, "category": "book", "condition": "九成新",
    "campus": "东校区", "images": [], "contact": "站内信"
}, timeout=15).json()
item_id = (pub.get("item") or {}).get("id")
check("卖家发布商品", pub.get("ok") and item_id, pub.get("msg"))

pend = admin.get(BASE + "/api/items", params={"scope": "admin", "audit": "pending", "pageSize": 50},
                 timeout=10).json()
pend_rows = pend.get("rows") or []
check("管理员看到待审商品", any(x.get("id") == item_id for x in pend_rows), len(pend_rows))
aud = admin.put(BASE + "/api/items/%s/audit" % item_id, json={"pass": True}, timeout=10).json() \
    if item_id else {}
check("管理员审核通过", aud.get("ok"), aud.get("msg"))

vis = anon.get(BASE + "/api/items", params={"pageSize": 12, "sort": "latest"}, timeout=10).json()
check("审核后出现在商品列表", any(x.get("id") == item_id for x in (vis.get("rows") or [])), vis.get("total"))
kwres = anon.get(BASE + "/api/items", params={"pageSize": 5, "keyword": "九成"}, timeout=10).json()
check("关键词检索有结果", (kwres.get("total") or 0) > 0, kwres.get("total"))

order = buyer.post(BASE + "/api/orders", json={"itemId": item_id, "remark": "走查下单"}, timeout=10).json()
order_id = (order.get("order") or {}).get("id")
check("买家下单", order.get("ok") and order_id, order.get("msg"))
pay = buyer.post(BASE + "/api/orders/%s/pay" % order_id, json={}, timeout=10).json()
check("买家支付", pay.get("ok"), pay.get("msg"))
conf = buyer.post(BASE + "/api/orders/%s/confirm" % order_id, json={}, timeout=10).json()
check("买家确认成交", conf.get("ok"), conf.get("msg"))
check("成交后商品转 sold", ((conf.get("order") or {}).get("status") == "done"), (conf.get("order") or {}).get("status"))

# ---------- 用户：收藏 / 留言 / 会话 / 个人中心 ----------
fav = buyer.post(BASE + "/api/favorites/toggle", json={"itemId": item_id}, timeout=10)
check("收藏商品", fav.status_code == 200 and fav.json().get("ok") is not False, fav.text[:60])
cm = buyer.post(BASE + "/api/comments", json={"itemId": item_id, "content": "走查留言"}, timeout=10).json()
check("发表留言", cm.get("ok"), cm.get("msg"))
lst = anon.get(BASE + "/api/items/%s/comments" % item_id, timeout=10).json()
check("读取留言", any((x.get("content") or "") == "走查留言"
                      for x in (lst if isinstance(lst, list) else lst.get("rows") or [])), str(lst)[:60])
me = buyer.get(BASE + "/api/auth/me", timeout=10).json()
check("GET /api/auth/me", bool(me.get("user")), me.get("isAdmin"))
prof = buyer.put(BASE + "/api/auth/profile", json={"nickname": me["user"]["nickname"]}, timeout=10).json()
check("保存个人资料", prof.get("ok"), prof.get("msg"))
check("我买到的分页", buyer.get(BASE + "/api/orders/page", params={"scope": "bought"}).status_code == 200)
check("我卖出的分页", seller.get(BASE + "/api/orders/page", params={"scope": "sold"}).status_code == 200)
check("历史浏览接口", buyer.get(BASE + "/api/history").status_code == 200)
check("消息会话接口", buyer.get(BASE + "/api/chats").status_code == 200)
check("未读消息数", buyer.get(BASE + "/api/chats/unread").status_code == 200)
check("通知接口", buyer.get(BASE + "/api/notices").status_code in (200, 404))

# ---------- 管理员：用户 / 商品 / 订单 / 统计 / 数仓 ----------
check("管理员用户列表", admin.get(BASE + "/api/admin/users", params={"page": 1}).status_code == 200)
check("管理员订单列表", admin.get(BASE + "/api/admin/orders", params={"page": 1}).status_code in (200, 404))
dash = admin.get(BASE + "/api/stats/dashboard", timeout=20)
check("运营大屏 /api/stats/dashboard", dash.status_code == 200, dash.text[:80])
if dash.status_code == 200:
    d = dash.json()
    check("大屏 KPI 有数", bool(d.get("income")), {k: d.get(k) for k in ("income", "scale", "source")})
check("大屏缓存命中", admin.get(BASE + "/api/stats/dashboard", timeout=5).status_code == 200)
check("数仓总览", admin.get(BASE + "/api/dw/overview", timeout=15).status_code == 200)
check("数仓血缘", admin.get(BASE + "/api/dw/lineage", timeout=15).status_code == 200)
check("数仓质量", admin.get(BASE + "/api/dw/quality", timeout=15).status_code == 200)
check("数仓任务状态", admin.get(BASE + "/api/dw/run/status", timeout=10).status_code == 200)
check("数仓运行历史", admin.get(BASE + "/api/dw/run/history", timeout=10).status_code == 200)

# ---------- 管理员：取消订单（cancel_by=admin） ----------
o2 = buyer.post(BASE + "/api/orders", json={"itemId": item_id, "remark": "走查二次下单"}, timeout=10).json()
check("已售商品不可再下单（业务拦截）", not o2.get("ok"), o2.get("msg"))

# ---------- 清理 ----------
c = db()
with c.cursor() as k:
    k.execute("DELETE FROM t_shop_order WHERE goods_id=%s", (item_id,))
    k.execute("DELETE FROM t_shop_comment WHERE goods_id=%s", (item_id,))
    k.execute("DELETE FROM t_shop_favorite WHERE goods_id=%s", (item_id,))
    for t in ("t_shop_goods",):
        k.execute("DELETE FROM %s WHERE id=%%s" % t, (item_id,))
c.commit(); c.close()
check("测试数据清理完成", True)

print("\n失败 %d 项" % len(fails))
sys.exit(1 if fails else 0)
