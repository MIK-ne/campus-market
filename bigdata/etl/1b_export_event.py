#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
第 1b 步：把业务库的埋点表（campus_market.t_shop_event）导出成埋点 JSON 日志。

为什么要有这一步：
    Hive 的流量域（06/13/14）读的是 /campus/ods/event/{page,start}/dt=/ 下的
    JSON 行，字段是 common / page / actions / start 四段。业务库里存的是扁平的
    t_shop_event（session_id, event_type, page_id, channel, stay_ms ...），
    中间必须有一次「扁平表 -> 嵌套日志」的还原，否则数仓里的流量与业务库对不上。
    早先这条日志是另写的造数脚本生成的，和业务库不同源，导致大屏 PV 42.6 万
    而业务库只有 5.3 万。本脚本让两边同源：数仓每个 PV 都能在 t_shop_event 里找到行。

映射：
    page_view -> page.log   （一次页面浏览）
    launch    -> start.log  （一次 App 启动，双日志模型）
    exposure / click / error 不进流量主题（行为埋点，本项目未做行为域）

用法：
    python 1b_export_event.py --from-dt 2026-11-14 --to-dt 2026-12-13 --out ./data/ev30
"""
import argparse
import hashlib
import json
import os

import pymysql

# 设备池：品牌 / 机型 / 系统成组出现，不能出现「iPhone 跑 Android」
DEVICES = {
    "ios": [("Apple", "iPhone 13", "iOS 16"), ("Apple", "iPhone 14", "iOS 17"),
            ("Apple", "iPhone 15", "iOS 17"), ("Apple", "iPad Air", "iOS 17")],
    "android": [("Xiaomi", "MI 13", "Android 13"), ("Xiaomi", "Redmi K60", "Android 14"),
                ("HUAWEI", "Mate 60", "Android 14"), ("HUAWEI", "P60", "Android 13"),
                ("OPPO", "Find X6", "Android 13"), ("vivo", "X90", "Android 14"),
                ("HONOR", "Magic5", "Android 13")],
    "web": [("Google", "Chrome 126", "Windows 11"), ("Microsoft", "Edge 126", "Windows 11"),
            ("Apple", "Safari 17", "macOS 14")],
}

# 页面 ID 白名单，与 08b_dq_daily.sql 的 D03 规则一致；
# admin / login 属管理端与登录页，不计入用户浏览路径
PAGE_OK = {"home", "list", "detail", "search", "me", "order"}


def pick_device(device, uid):
    """同一 uid + 同一设备类型永远落到同一台机型，保证 mid 稳定。"""
    pool = DEVICES.get(device or "android", DEVICES["android"])
    h = int(hashlib.md5(("%s-%s" % (device, uid)).encode()).hexdigest(), 16)
    return pool[h % len(pool)]


def md5_int(text, mod):
    return int(hashlib.md5(text.encode()).hexdigest(), 16) % mod


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from-dt", required=True)
    ap.add_argument("--to-dt", required=True)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=3306)
    ap.add_argument("--user", default="root")
    ap.add_argument("--password", default=os.getenv("MYSQL_PASSWORD", ""),
                    help="MySQL 口令；不传就读 MYSQL_PASSWORD，与其它脚本同一口径")
    ap.add_argument("--db", default="campus_market")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "ev30"))
    args = ap.parse_args()

    conn = pymysql.connect(host=args.host, port=args.port, user=args.user,
                           password=args.password, database=args.db, charset="utf8mb4")
    cur = conn.cursor(pymysql.cursors.DictCursor)

    # 新用户标记：全表首次出现的那一天算 is_new=1
    cur.execute("SELECT user_id, MIN(SUBSTR(created_at,1,10)) AS d FROM t_shop_event GROUP BY user_id")
    first_day = {r["user_id"]: r["d"] for r in cur.fetchall()}

    cur.execute("""
        SELECT id, session_id, user_id, event_type, page_id, channel,
               goods_id, stay_ms, device, city, source, created_at
        FROM t_shop_event
        WHERE SUBSTR(created_at,1,10) BETWEEN %s AND %s
          AND event_type IN ('page_view','launch')
        ORDER BY created_at, id
    """, (args.from_dt, args.to_dt))

    buckets = {}
    total_page = total_start = skipped = 0
    for r in cur.fetchall():
        if r["event_type"] == "page_view" and r["page_id"] not in PAGE_OK:
            skipped += 1
            continue
        dt = r["created_at"].strftime("%Y-%m-%d")
        uid = r["user_id"] or 0
        dev = (r["device"] or "android").lower()
        brand, model, osname = pick_device(dev, uid)
        # 一台设备一个 mid：同一个人换端就是两台设备，UV 才不会被重复计
        mid = "mid_%05d_%s" % (uid, dev)
        ts_ms = int(r["created_at"].timestamp() * 1000)
        common = {
            "ar": r["city"] or "校外周边",
            "ba": brand,
            "ch": r["channel"] or "direct",
            "is_new": "1" if first_day.get(uid) == dt else "0",
            "md": model,
            "mid": mid,
            "os": osname,
            "sid": r["session_id"],
            "source": r.get("source") or "web",
            "uid": str(uid),
            "vc": "2.1.0",
        }
        if r["event_type"] == "page_view":
            rec = {
                "common": common,
                "page": {
                    "during_time": int(r["stay_ms"] or 3000),
                    "page_id": r["page_id"],
                    "item": str(r["goods_id"]) if r["goods_id"] else None,
                },
                "actions": [{"action_id": r["page_id"], "item": str(r["goods_id"] or 0), "ts": 0}],
                "err": {"error_code": "0", "msg": ""},
                "ts": ts_ms,
            }
            total_page += 1
            key = (dt, "page")
        else:
            rec = {
                "common": common,
                "start": {
                    "entry": "icon",
                    "loading_time": 800 + md5_int(str(r["id"]), 3200),
                    "open_ad_id": 0, "open_ad_ms": 0, "open_ad_skip_ms": 0,
                },
                "err": {"error_code": "0", "msg": ""},
                "ts": ts_ms,
            }
            total_start += 1
            key = (dt, "start")
        buckets.setdefault(key, []).append(json.dumps(rec, ensure_ascii=False))

    conn.close()

    for (dt, kind), lines in sorted(buckets.items()):
        d = os.path.join(args.out, dt)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "%s.log" % kind), "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(lines) + "\n")
        print("  %s %-5s %6d 行" % (dt, kind, len(lines)))

    print("完成：page %d 行 / start %d 行 / 跳过 %d 行(admin,login)" %
          (total_page, total_start, skipped))


if __name__ == "__main__":
    main()
