#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""把业务库整表导出成 Maxwell 风格的 insert 事件（JSON Lines），供首日全量初始化灌 Kafka。

用法（在 102 上跑）：
  /home/atguigu/miniconda3/bin/python mysql_to_kafka_inc_init.py \
      --host 127.0.0.1 --port 3306 --user root --password 000000 \
      --db campus_market --out /tmp/campus_init.jsonl \
      --tables t_shop_order t_shop_refund t_shop_comment t_shop_favorite t_shop_goods t_shop_user

输出一行一个事件：
  {"database":"campus_market","table":"t_shop_order","type":"insert","ts":1700000000000,
   "data":{"id":"1",...},"old":null}

只依赖 mysql 命令行客户端，不需要 pymysql。
"""
import argparse
import json
import subprocess
import sys
import time


def mysql_cmd(args, sql):
    base = ["mysql", "-h", args.host, "-P", str(args.port), "-u", args.user,
            "--batch", "--raw", "--skip-column-names", "-e", sql, args.db]
    if args.password:
        base.insert(5, "-p" + args.password)
    return subprocess.run(base, capture_output=True, text=True)


def columns(args, table):
    r = mysql_cmd(args, "SHOW COLUMNS FROM `%s`" % table)
    if r.returncode != 0:
        sys.exit("读表结构失败 %s: %s" % (table, r.stderr.strip()))
    return [line.split("\t")[0] for line in r.stdout.strip().split("\n") if line]


def dump(args, table, out, ts):
    cols = columns(args, table)
    sel = "SELECT " + ",".join("`%s`" % c for c in cols) + " FROM `%s`" % table
    r = mysql_cmd(args, sel)
    if r.returncode != 0:
        sys.exit("读表失败 %s: %s" % (table, r.stderr.strip()))
    n = 0
    for line in r.stdout.split("\n"):
        if not line:
            continue
        vals = line.split("\t")
        if len(vals) != len(cols):
            continue
        data = {}
        for c, v in zip(cols, vals):
            data[c] = None if v == "NULL" else v
        ev = {"database": args.db, "table": table, "type": "insert",
              "ts": ts, "data": data, "old": None}
        out.write(json.dumps(ev, ensure_ascii=False) + "\n")
        n += 1
    print("  %-20s %6d 行" % (table, n))
    return n


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=3306)
    p.add_argument("--user", default="root")
    p.add_argument("--password", default="")
    p.add_argument("--db", default="campus_market")
    p.add_argument("--out", required=True)
    p.add_argument("--tables", nargs="+", required=True)
    args = p.parse_args()

    ts = int(time.time() * 1000)
    total = 0
    with open(args.out, "w", encoding="utf-8") as f:
        for t in args.tables:
            total += dump(args, t, f, ts)
    print("总计 %d 行 -> %s" % (total, args.out))


if __name__ == "__main__":
    main()
