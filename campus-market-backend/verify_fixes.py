"""口径与边界项的行为验证（服务默认在 8099 端口，可用 CAMPUS_BASE_URL 指定）。"""
import json
import os
import sys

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


# ---------- 1 / 2：visible 自检逻辑（进程内打桩，不改真库） ----------
os.environ.setdefault("MYSQL_PASSWORD", "123456")
sys.path.insert(0, os.getcwd())
import asyncio

from app import main as app_main
from app import schema_guard


async def _t1():
    orig = schema_guard.ensure_goods_visible_column
    schema_guard.ensure_goods_visible_column = lambda: (False, "模拟：缺 visible 列")
    try:
        await app_main._check_schema_on_boot()
        return "no-raise"
    except RuntimeError as exc:
        return "raise:" + str(exc)[:40]
    finally:
        schema_guard.ensure_goods_visible_column = orig


r = asyncio.run(_t1())
check("① visible 自检失败 -> 拒绝启动", r.startswith("raise"), r)

_orig_state = schema_guard._visible_state
schema_guard._visible_state = lambda conn: ({"data_type": "tinyint", "extra": ""}, True)
conn = db()
ok2, msg2 = schema_guard.ensure_goods_visible_column()
schema_guard._visible_state = _orig_state
check("② 普通 visible 列被识别为不合格", (not ok2) and "普通列" in msg2, msg2)
ok2b, msg2b = schema_guard.ensure_goods_visible_column()
check("② 补测：真实库仍判定合格", ok2b, msg2b)

# ---------- 3：DDL 咨询锁互斥 ----------
c1, c2 = db(), db()
schema_guard._session_for_ddl(c1)
schema_guard._session_for_ddl(c2)
held = schema_guard._ddl_lock(c1)
second = schema_guard._ddl_lock(c2, timeout=1)
schema_guard._ddl_unlock(c1)
after = schema_guard._ddl_lock(c2, timeout=1)
schema_guard._ddl_unlock(c2)
check("③ GET_LOCK 串行化 DDL", held and (not second) and after,
      "held=%s second=%s after=%s" % (held, second, after))
cur = c1.cursor()
cur.execute("SELECT @@lock_wait_timeout AS t, @@innodb_lock_wait_timeout AS i")
row = cur.fetchone()
check("③ 锁等待被收窄到 20 秒", int(row["t"]) == 20 and int(row["i"]) == 20, row)
c1.close(); c2.close()

# ---------- 4：管理员取消 -> 买家侧显示 cancelBy=admin ----------
buyer = requests.Session()
lg = buyer.post(BASE + "/api/auth/login", json={"phone": "00000000228", "password": "123456"},
                timeout=10).json()
check("④ 买家登录", lg.get("ok") and lg.get("user"), lg.get("msg"))
buyer_id = lg["user"]["id"]
c = db(); cur = c.cursor()
cur.execute("""SELECT g.id FROM t_shop_goods g JOIN t_shop_user u ON u.id=g.seller_id
               WHERE g.visible=1 AND g.trade_status='available' AND u.status='active'
                 AND g.seller_id<>%s ORDER BY g.id DESC LIMIT 1""", (buyer_id,))
gid = (cur.fetchone() or {}).get("id")
order_id = None
if gid:
    co = buyer.post(BASE + "/api/orders", json={"itemId": gid, "remark": "取消展示校验"},
                    timeout=10).json()
    order_id = (co.get("order") or {}).get("id")
    check("④ 下单成功", bool(order_id), co.get("msg"))
if order_id:
    admin = requests.Session()
    admin.post(BASE + "/api/auth/login", json={"phone": "00000000009", "password": "123456"}, timeout=10)
    ca = admin.post(BASE + "/api/orders/%s/cancel" % order_id, json={"reason": "管理员取消订单"},
                    timeout=10).json()
    check("④ 管理员取消成功", ca.get("ok"), ca.get("msg"))
    lst = buyer.get(BASE + "/api/orders", params={"scope": "bought", "status": "cancelled"},
                    timeout=10).json()
    rows = lst if isinstance(lst, list) else (lst.get("rows") or lst.get("orders") or [])
    mine = [x for x in rows if x.get("id") == order_id]
    by = (mine[0].get("cancelBy") if mine else None)
    check("④ 买家侧 cancelBy=admin（前端映射为「管理员取消」）", by == "admin", by)
    # 清理：删掉这单并释放商品
    with c.cursor() as k:
        k.execute("DELETE FROM t_shop_order WHERE id=%s OR remark='取消展示校验'", (order_id,))
        k.execute("UPDATE t_shop_goods SET trade_status='available' WHERE id=%s AND trade_status='reserved'", (gid,))
    c.commit()
c.close()

# 兜底清理上次异常中断留下的单
_c = db()
with _c.cursor() as k:
    k.execute("DELETE FROM t_shop_order WHERE remark='取消展示校验'")
_c.commit()
_c.close()

# ---------- 5：注册限流按手机号分桶，不再全站按 IP 一刀切 ----------
s = requests.Session()
phone = "1990000%04d" % (int(__import__("time").time()) % 10000)
msgs = []
for _ in range(4):
    r = s.post(BASE + "/api/auth/register",
               json={"phone": phone, "password": "123456", "nickname": "限流验证"}, timeout=10).json()
    msgs.append(r.get("msg"))
blocked = [m for m in msgs if "频繁" in str(m)]
check("⑤ 同一手机号第 4 次被限流", len(blocked) >= 1, msgs)
check("⑤ 首次注册未被 IP 桶误拦", msgs[0] and "频繁" not in msgs[0], msgs[0])
# 同一 IP 下另一手机号仍可注册（证明不是 IP 全局限流）
phone2 = "1991111%04d" % (int(__import__("time").time()) % 10000)
r2 = s.post(BASE + "/api/auth/register",
            json={"phone": phone2, "password": "123456", "nickname": "限流验证2"}, timeout=10).json()
check("⑤ 同 IP 换手机号仍可注册（NAT 不共桶）", r2.get("ok"), r2.get("msg"))
c = db()
with c.cursor() as k:
    k.execute("DELETE FROM t_shop_user WHERE phone IN (%s,%s)", (phone, phone2))
c.commit()
c.close()

print("\n失败 %d 项" % len(fails))
sys.exit(1 if fails else 0)
