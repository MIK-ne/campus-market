#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""手动清理/归档脚本。定时任务可调用，后端进程内也会做轻量维护。

示例：
    python db/cleanup.py --dry-run
    python db/cleanup.py --event-days 90 --history-days 180 --archive-dir ./archives
"""
import argparse
import csv
import gzip
import os
from datetime import datetime, timedelta
from pathlib import Path

import pymysql
from pymysql.cursors import DictCursor


def _archive(conn, table, time_column, cutoff, archive_dir):
    if not archive_dir:
        return 0
    archive_dir = Path(archive_dir)
    archive_dir.mkdir(parents=True, exist_ok=True)
    path = archive_dir / ("%s_%s.csv.gz" % (table, cutoff.strftime("%Y%m%d")))
    cur = conn.cursor()
    cur.execute("SELECT * FROM `%s` WHERE `%s` < %%s" % (table, time_column), (cutoff,))
    rows = cur.fetchall()
    cur.close()
    if not rows:
        return 0
    with gzip.open(path, "wt", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)
    return len(rows)


def main():
    ap = argparse.ArgumentParser(description="校园集市数据清理/归档")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--event-days", type=int, default=90)
    ap.add_argument("--history-days", type=int, default=180)
    ap.add_argument("--archive-dir", default="")
    args = ap.parse_args()

    password = os.getenv("MYSQL_PASSWORD")
    if not password and os.getenv("CAMPUS_DEMO", "0") == "1":
        password = "123456"
    conn = pymysql.connect(
        host=os.getenv("MYSQL_HOST", "127.0.0.1"),
        port=int(os.getenv("MYSQL_PORT", "3306")),
        user=os.getenv("MYSQL_USER", "root"),
        password=password or "",
        database=os.getenv("MYSQL_DB", "campus_market"),
        charset="utf8mb4",
        autocommit=False,
        cursorclass=DictCursor,
    )
    result = {}
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT COUNT(*) AS n FROM t_shop_session WHERE expires_at < NOW()")
            result["sessions"] = cur.fetchone()["n"]
            cur.execute("SELECT COUNT(*) AS n FROM t_shop_login_fail WHERE failed_at < NOW() - INTERVAL 1 DAY")
            result["login_fails"] = cur.fetchone()["n"]
            cur.execute("SELECT COUNT(*) AS n FROM t_shop_rate_limit WHERE window_start < NOW() - INTERVAL 1 DAY")
            result["rate_buckets"] = cur.fetchone()["n"]
            cur.execute("SELECT COUNT(*) AS n FROM t_shop_event WHERE created_at < NOW() - INTERVAL %s DAY",
                        (args.event_days,))
            result["events"] = cur.fetchone()["n"]
            cur.execute("SELECT COUNT(*) AS n FROM t_shop_history WHERE viewed_at < NOW() - INTERVAL %s DAY",
                        (args.history_days,))
            result["history"] = cur.fetchone()["n"]
        if args.dry_run:
            print("[DRY-RUN] %s" % result)
            return 0

        event_cutoff = datetime.now() - timedelta(days=args.event_days)
        history_cutoff = datetime.now() - timedelta(days=args.history_days)
        result["events_archived"] = _archive(conn, "t_shop_event", "created_at", event_cutoff, args.archive_dir)
        result["history_archived"] = _archive(conn, "t_shop_history", "viewed_at", history_cutoff, args.archive_dir)

        with conn.cursor() as cur:
            cur.execute("DELETE FROM t_shop_session WHERE expires_at < NOW()")
            cur.execute("DELETE FROM t_shop_login_fail WHERE failed_at < NOW() - INTERVAL 1 DAY")
            cur.execute("DELETE FROM t_shop_rate_limit WHERE window_start < NOW() - INTERVAL 1 DAY")
            cur.execute("DELETE FROM t_shop_event WHERE created_at < NOW() - INTERVAL %s DAY",
                        (args.event_days,))
            cur.execute("DELETE FROM t_shop_history WHERE viewed_at < NOW() - INTERVAL %s DAY",
                        (args.history_days,))
        conn.commit()
        print("[OK] %s" % result)
        return 0
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


if __name__ == "__main__":
    raise SystemExit(main())
