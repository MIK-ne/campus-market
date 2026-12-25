#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""第 1a 步：生成「演示用」前端埋点（写 campus_market.t_shop_event）。

为什么需要这一步：
    真实埋点只有 campus-market-backend/app/routers/track.py 一个入口，
    要攒出 30 天、每天一千多条 PV 的历史，只能靠浏览器一直逛。
    这里把历史数据生成做成项目里的正式工具：
    同一条命令 + 同一个 seed = 同一份数据，可复现、可审阅。

行为模型（对齐真实校园二手场景，不是「每个会话都逛到底」）：
    会话页数  1 页 38% / 2 页 27% / 3 页 19% / 4 页 9% / 5 页 5% / 6 页 2%
              → 跳出率 ~38%，每会话约 2.1 页，与业务库口径一致
    入口页面  home 45% / list 28% / search 12% / detail 8% / me 7%
    页面流转  home→list→detail 为主链，detail→order 为下单转化，
              me→order 是「从我的订单直接看单」的短路径
    停留时长  按页面类型给对数正态（detail 最长，me 最短），不是恒定值
    时段分布  11-13 点、19-23 点为高峰，凌晨几乎没人
    渠道/设备 direct·search·category·share·scan；ios·android·web

生成的事件与 1b_export_event.py 的映射完全对应：
    launch    -> start.log
    page_view -> page.log
    exposure / click 只进业务库，不进流量域（双日志模型）

用法：
    python 1a_gen_event_demo.py --from-dt 2026-12-14 --to-dt 2026-12-16 --replace
    python 1a_gen_event_demo.py --from-dt 2026-12-15 --to-dt 2026-12-15 --seed 7
"""
import argparse
import hashlib
import os
import random
from datetime import datetime, timedelta

import pymysql

PAGE_NAME = {"home": "首页", "list": "列表", "detail": "详情", "search": "搜索",
             "me": "我的", "order": "订单"}

# 会话页数分布：跳出率就由这一列决定，改这里等于改跳出率
PAGES_W = [(1, 38), (2, 27), (3, 19), (4, 9), (5, 5), (6, 2)]

FIRST_PAGE = [("home", 45), ("list", 28), ("search", 12), ("detail", 8), ("me", 7)]

NEXT = {
    "home":   [("list", 50), ("detail", 25), ("search", 15), ("me", 10)],
    "list":   [("detail", 70), ("list", 15), ("search", 10), ("home", 5)],
    "search": [("detail", 75), ("list", 20), ("home", 5)],
    "detail": [("detail", 35), ("list", 30), ("order", 15), ("home", 15), ("me", 5)],
    "me":     [("order", 40), ("home", 30), ("list", 20), ("detail", 10)],
    "order":  [("detail", 40), ("me", 30), ("home", 30)],
}

# 各页平均停留（秒），取自业务库现有分布
STAY_SEC = {"home": 33, "list": 47, "search": 38, "detail": 110, "me": 23, "order": 66}

CHANNEL = [("direct", 35), ("search", 30), ("category", 20), ("share", 10), ("scan", 5)]
DEVICE = [("ios", 45), ("android", 40), ("web", 15)]
CITY = ["绍兴", "杭州", "宁波", "温州", "上海", "南京", "嘉兴", "金华"]
# 一天 24 小时的访问权重（校园作息：中午、晚上各一个峰）
HOUR_W = [1, 1, 1, 1, 1, 1, 2, 4, 6, 8, 9, 11, 12, 10, 8, 7, 7, 8, 10, 13, 14, 12, 8, 4]

# 连接参数一律从环境变量来，命令行可以覆盖；口令没有写死的默认值。
# 演示模式（CAMPUS_DEMO=1，项目里其它脚本同一个开关）才回退 123456 并告警。
DB = dict(host=os.getenv("MYSQL_HOST", "127.0.0.1"),
          port=os.getenv("MYSQL_PORT", "3306"),
          user=os.getenv("MYSQL_USER", "root"),
          password=os.getenv("MYSQL_PASSWORD"),
          database=os.getenv("MYSQL_DB", "campus_market"),
          charset="utf8mb4")


def pick(rng, pairs):
    total = sum(w for _, w in pairs)
    x = rng.uniform(0, total)
    acc = 0.0
    for v, w in pairs:
        acc += w
        if x <= acc:
            return v
    return pairs[-1][0]


def sid_of(seed, day, uid, idx):
    return hashlib.md5(("%s|%s|%s|%s" % (seed, day, uid, idx)).encode()).hexdigest()[:32]


def gen_day(rng, day, users, goods, seed):
    """生成一天的事件，返回 (events, 统计)"""
    n_users = rng.randint(505, 565)
    actives = rng.sample(users, min(n_users, len(users)))
    day0 = datetime.strptime(day, "%Y-%m-%d")
    events = []
    sess_cnt = 0

    for uid in actives:
        is_new = 1 if rng.random() < 0.08 else 0
        n_sess = pick(rng, [(1, 75), (2, 20), (3, 5)])
        for k in range(n_sess):
            sess_cnt += 1
            sid = sid_of(seed, day, uid, k)
            device = pick(rng, DEVICE)
            channel = pick(rng, CHANNEL)
            city = rng.choice(CITY)
            hour = pick(rng, [(h, w) for h, w in enumerate(HOUR_W)])
            t = day0 + timedelta(hours=hour, minutes=rng.randint(0, 59),
                                 seconds=rng.randint(0, 59))

            events.append((sid, uid, "launch", "home", PAGE_NAME["home"], None,
                           channel, None, None, None, device, city, is_new, t))

            pages = pick(rng, PAGES_W)
            page = pick(rng, FIRST_PAGE)
            # referrer 取上一页（来源页），首条为空。若直接用 page，
            # 当前页在赋值时已是本页，referral 会变成「自己指自己」，
            # 路径分析里跳转率恒为 0。
            prev = None
            for i in range(pages):
                gid = rng.choice(goods) if page == "detail" and goods else None
                stay = max(1200, int(rng.lognormvariate(0, 0.6) * STAY_SEC[page] * 1000))
                referrer = prev
                events.append((sid, uid, "page_view", page, PAGE_NAME[page], referrer,
                               channel, gid, None, stay, device, city, is_new, t))
                # 列表页会带出曝光，详情页可能点「想要」
                if page == "list" and rng.random() < 0.35:
                    events.append((sid, uid, "exposure", "list", PAGE_NAME["list"], None,
                                   channel, None, None, None, device, city, is_new, t))
                if page == "detail" and rng.random() < 0.12:
                    events.append((sid, uid, "click", "detail", PAGE_NAME["detail"], None,
                                   channel, gid, None, None, device, city, is_new, t))
                t += timedelta(milliseconds=stay + rng.randint(3000, 40000))
                prev = page
                if i < pages - 1:
                    page = pick(rng, NEXT[page])
    events.sort(key=lambda e: e[-1])
    return events, sess_cnt, len(actives)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from-dt", required=True)
    ap.add_argument("--to-dt", required=True)
    ap.add_argument("--seed", type=int, default=20261217)
    ap.add_argument("--replace", action="store_true",
                    help="先删掉该日期区间已有埋点再写入（默认只追加）")
    ap.add_argument("--dry-run", action="store_true")
    for k, v in DB.items():
        ap.add_argument("--" + k.replace("_", "-"), default=v)
    a = ap.parse_args()
    db = {k: a.__dict__[k.replace("_", "-")] for k in DB}
    db["port"] = int(db["port"])
    if not db["password"]:
        if os.getenv("CAMPUS_DEMO", "0") == "1":
            db["password"] = "123456"
            print("[warn] CAMPUS_DEMO=1：MYSQL_PASSWORD 未设置，回退演示口令 123456"
                  "（真实环境请设 CAMPUS_DEMO=0 并显式给出密码）")
        else:
            raise SystemExit("[fatal] 未设置 MYSQL_PASSWORD（CAMPUS_DEMO=0 时必须显式提供）")

    conn = pymysql.connect(**db, cursorclass=pymysql.cursors.DictCursor)
    cur = conn.cursor()
    cur.execute("SELECT id FROM t_shop_user WHERE status='active'")
    users = [r["id"] for r in cur.fetchall()]
    cur.execute("SELECT id FROM t_shop_goods WHERE shelf='on'")
    goods = [r["id"] for r in cur.fetchall()]
    if not users:
        raise SystemExit("t_shop_user 没有可用用户，无法生成埋点")

    d0 = datetime.strptime(a.from_dt, "%Y-%m-%d")
    d1 = datetime.strptime(a.to_dt, "%Y-%m-%d")
    total = 0
    day = d0
    while day <= d1:
        dt = day.strftime("%Y-%m-%d")
        rng = random.Random("%s-%s" % (a.seed, dt))
        events, sess, act = gen_day(rng, dt, users, goods, a.seed)
        print("  %s  %5d 事件 / %4d 会话 / %3d 用户" % (dt, len(events), sess, act))
        total += len(events)
        if not a.dry_run:
            if a.replace:
                cur.execute("DELETE FROM t_shop_event WHERE DATE(created_at)=%s AND source='demo'", (dt,))
            cur.executemany(
                "INSERT INTO t_shop_event(session_id,user_id,event_type,page_id,page_name,"
                "referrer,channel,goods_id,keyword,stay_ms,device,city,is_new,source,created_at) "
                "VALUES(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,'demo',%s)", events)
            conn.commit()
        day += timedelta(days=1)

    if not a.dry_run:
        cur.execute("""SELECT source, COUNT(*) n, COUNT(DISTINCT session_id) s,
                              SUM(event_type='page_view') pv
                       FROM t_shop_event WHERE DATE(created_at) BETWEEN %s AND %s
                       GROUP BY source ORDER BY source""",
                    (a.from_dt, a.to_dt))
        for r in cur.fetchall():
            print("入库合计[%s]：" % r["source"], r)
    print("完成：%s ~ %s 共 %d 条%s" % (a.from_dt, a.to_dt, total,
                                     "（dry-run 未写库）" if a.dry_run else ""))
    conn.close()


if __name__ == "__main__":
    main()



