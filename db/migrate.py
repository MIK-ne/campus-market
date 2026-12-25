#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""数据库迁移入口：商品可见性生成列 + 运维结构（取消开关、运行历史、埋点来源）。

用法：
    python db/migrate.py --dry-run
    python db/migrate.py

连接参数读取 MYSQL_HOST / MYSQL_PORT / MYSQL_USER / MYSQL_PASSWORD / MYSQL_DB。
CAMPUS_DEMO=1 时允许口令缺省回退 123456；生产环境必须显式设置。
"""
import argparse
import os
import sys

import pymysql
from pymysql.cursors import DictCursor

VERSION = "20261220_b1_goods_visible"
OPS_VERSION = "20261220_ops_tables"
VISIBLE_SQL = (
    "ALTER TABLE t_shop_goods "
    "ADD COLUMN visible TINYINT GENERATED ALWAYS AS "
    "(CAST(audit_status='on' AND shelf<>'off' AND trade_status<>'sold' AS SIGNED)) STORED"
)
INDEX_SQL = "ALTER TABLE t_shop_goods ADD KEY idx_visible_created (visible, created_at, id)"
DW_HISTORY_SQL = (
    "CREATE TABLE IF NOT EXISTS t_shop_dw_run_history ("
    "id BIGINT NOT NULL AUTO_INCREMENT,"
    "lease_id CHAR(32) NOT NULL,"
    "task VARCHAR(200) DEFAULT NULL,"
    "dt VARCHAR(10) DEFAULT NULL,"
    "status VARCHAR(20) NOT NULL DEFAULT 'running',"
    "operator_id BIGINT DEFAULT NULL,"
    "started_at DATETIME NOT NULL,"
    "finished_at DATETIME DEFAULT NULL,"
    "result_json TEXT,"
    "PRIMARY KEY(id),"
    "UNIQUE KEY uk_lease(lease_id),"
    "KEY idx_started(started_at)"
    ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='数仓装载运行历史'"
)


def _column(conn):
    with conn.cursor() as cur:
        cur.execute(
            "SELECT DATA_TYPE, EXTRA FROM information_schema.COLUMNS "
            "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_goods' AND COLUMN_NAME='visible'"
        )
        return cur.fetchone()


def _index(conn):
    with conn.cursor() as cur:
        cur.execute(
            "SELECT 1 AS ok FROM information_schema.STATISTICS "
            "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_goods' "
            "AND INDEX_NAME='idx_visible_created' LIMIT 1"
        )
        return bool(cur.fetchone())


def _verify(conn):
    with conn.cursor() as cur:
        cur.execute(
            "SELECT "
            "(SELECT COUNT(*) FROM t_shop_goods WHERE audit_status='on' AND shelf<>'off' AND trade_status<>'sold') AS old_n, "
            "(SELECT COUNT(*) FROM t_shop_goods WHERE visible=1) AS new_n"
        )
        row = cur.fetchone()
    if int(row["old_n"]) != int(row["new_n"]):
        raise RuntimeError("visible 口径校验失败：old=%s new=%s" % (row["old_n"], row["new_n"]))
    return row


def _has_column(conn, table, column):
    with conn.cursor() as cur:
        cur.execute(
            "SELECT 1 AS ok FROM information_schema.COLUMNS "
            "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME=%s AND COLUMN_NAME=%s",
            (table, column))
        return bool(cur.fetchone())


def _has_index(conn, table, index):
    with conn.cursor() as cur:
        cur.execute(
            "SELECT 1 AS ok FROM information_schema.STATISTICS "
            "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME=%s AND INDEX_NAME=%s LIMIT 1",
            (table, index))
        return bool(cur.fetchone())


def _apply_ops(conn, dry_run):
    """补齐数仓取消开关、运行历史表、埋点来源列与时间来源联合索引。"""
    todo = []
    if not _has_column(conn, "t_shop_dw_run", "cancel_requested"):
        todo.append(("ALTER TABLE t_shop_dw_run ADD COLUMN cancel_requested "
                     "TINYINT NOT NULL DEFAULT 0 COMMENT '1=管理员请求取消' AFTER lease_id",
                     "t_shop_dw_run.cancel_requested"))
    todo.append((DW_HISTORY_SQL, "t_shop_dw_run_history"))
    if not _has_column(conn, "t_shop_event", "source"):
        # 不写 AFTER is_new：老库可能还没加 is_new（migrate_event_is_new.sql 没跑过），
        # 那时 AFTER 会 1054，列加不上还让整次迁移半途退出。位置无所谓，列在就行。
        todo.append(("ALTER TABLE t_shop_event ADD COLUMN source VARCHAR(16) NOT NULL "
                     "DEFAULT 'web' COMMENT '数据来源：web 真实埋点 / demo 演示造数'",
                     "t_shop_event.source"))
    if not _has_index(conn, "t_shop_event", "idx_time_source"):
        todo.append(("ALTER TABLE t_shop_event ADD KEY idx_time_source (created_at, source)",
                     "t_shop_event.idx_time_source"))
    if dry_run:
        for sql, label in todo:
            print("[DRY-RUN] %s：%s" % (label, sql))
        return
    for sql, label in todo:
        with conn.cursor() as cur:
            try:
                cur.execute(sql)
            except pymysql.err.OperationalError as exc:
                if exc.args and exc.args[0] in (1060, 1061, 1071):      # 列/索引已存在
                    continue
                raise
        print("[OK] %s" % label)


def _is_generated(conn):
    col = _column(conn)
    return bool(col) and "generated" in str(col.get("EXTRA") or "").lower()


def _rebuild_visible(conn, dry_run):
    """把普通列/错口径的 visible 整列重建为生成列（先删索引再删列）。"""
    sqls = [
        "ALTER TABLE t_shop_goods DROP INDEX idx_visible_created",
        "ALTER TABLE t_shop_goods DROP COLUMN visible",
        VISIBLE_SQL,
        INDEX_SQL,
    ]
    for sql in sqls:
        if dry_run:
            print("[DRY-RUN] " + sql)
            continue
        try:
            with conn.cursor() as cur:
                cur.execute(sql)
        except pymysql.err.OperationalError as exc:
            code = exc.args[0] if exc.args else None
            if code in (1091, 1060, 1061, 1072):      # 已不存在 / 已存在，继续收敛
                continue
            raise
        print("[OK] %s" % sql[:70])


def main():
    demo = os.getenv("CAMPUS_DEMO", "0") == "1"
    ap = argparse.ArgumentParser(description="校园集市数据库迁移")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--rebuild-visible", dest="rebuild_visible", action="store_true",
                    help="visible 是普通列或口径不对时，删列重建为 STORED 生成列")
    args = ap.parse_args()

    password = os.getenv("MYSQL_PASSWORD")
    if not password and demo:
        password = "123456"
    if not password and not (args.dry_run or args.check):
        ap.error("未设置 MYSQL_PASSWORD；演示环境可 export CAMPUS_DEMO=1")

    conn = pymysql.connect(
        host=os.getenv("MYSQL_HOST", "127.0.0.1"),
        port=int(os.getenv("MYSQL_PORT", "3306")),
        user=os.getenv("MYSQL_USER", "root"),
        password=password or "",
        database=os.getenv("MYSQL_DB", "campus_market"),
        charset="utf8mb4",
        autocommit=True,
        cursorclass=DictCursor,
    )
    try:
        if not (args.dry_run or args.check):
            # 加 STORED 生成列要重写整表，锁等待收窄；并发跑批时只让一个进程做
            with conn.cursor() as cur:
                cur.execute("SET SESSION lock_wait_timeout=20")
                cur.execute("SET SESSION innodb_lock_wait_timeout=20")
                cur.execute("SELECT GET_LOCK('campus_market:schema_ddl',20) AS ok")
                if int((cur.fetchone() or {}).get("ok") or 0) != 1:
                    print("[FAIL] 另一个进程正在做库结构变更，稍后重试")
                    return 2
        with conn.cursor() as cur:
            cur.execute(
                "SELECT 1 AS ok FROM information_schema.TABLES "
                "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='schema_migrations'"
            )
            has_migration_table = bool(cur.fetchone())
            if has_migration_table:
                cur.execute("SELECT version FROM schema_migrations WHERE version=%s", (VERSION,))
                done = bool(cur.fetchone())
            else:
                done = False
            if not (args.dry_run or args.check):
                cur.execute(
                    "CREATE TABLE IF NOT EXISTS schema_migrations ("
                    "version VARCHAR(64) NOT NULL PRIMARY KEY,"
                    "applied_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP"
                    ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4"
                )
        col = _column(conn)
        idx = _index(conn)
        generated = _is_generated(conn)
        print("migration=%s recorded=%s visible_column=%s generated=%s visible_index=%s"
              % (VERSION, done, bool(col), generated, idx))
        if args.check:
            if col and idx and generated:
                print("[OK] 商品可见性结构完整：%s" % _verify(conn))
            else:
                print("[FAIL] 商品可见性结构不完整（column=%s generated=%s index=%s）"
                      % (bool(col), generated, idx))
                return 1
            ops_missing = []
            if not _has_column(conn, "t_shop_dw_run", "cancel_requested"):
                ops_missing.append("t_shop_dw_run.cancel_requested")
            if not _has_column(conn, "t_shop_event", "source"):
                ops_missing.append("t_shop_event.source")
            if not _has_index(conn, "t_shop_event", "idx_time_source"):
                ops_missing.append("t_shop_event.idx_time_source")
            if ops_missing:
                print("[FAIL] 运维结构缺：%s" % "、".join(ops_missing))
                return 1
            print("[OK] 运维结构完整（取消开关 / 运行历史 / 埋点来源）")
            return 0
        if args.dry_run:
            if args.rebuild_visible or (col and not generated):
                _rebuild_visible(conn, dry_run=True)
            else:
                if not col:
                    print("[DRY-RUN] " + VISIBLE_SQL)
                if not idx:
                    print("[DRY-RUN] " + INDEX_SQL)
            _apply_ops(conn, dry_run=True)
            return 0

        # 迁移以「结构收敛」为准：版本登记过也照样复查，缺索引/被误删都能补回来
        if args.rebuild_visible or (col and not generated):
            _rebuild_visible(conn, dry_run=False)
        else:
            if not col:
                with conn.cursor() as cur:
                    cur.execute(VISIBLE_SQL)
                print("[OK] 已添加 visible 生成列")
            if not _index(conn):
                with conn.cursor() as cur:
                    cur.execute(INDEX_SQL)
                print("[OK] 已添加 idx_visible_created")
        row = _verify(conn)
        with conn.cursor() as cur:
            cur.execute("INSERT IGNORE INTO schema_migrations(version) VALUES(%s)", (VERSION,))
        print("[OK] 商品可见性结构就绪：old=%s new=%s" % (row["old_n"], row["new_n"]))
        _apply_ops(conn, dry_run=False)
        with conn.cursor() as cur:
            cur.execute("INSERT IGNORE INTO schema_migrations(version) VALUES(%s)", (OPS_VERSION,))
        print("[OK] 运维结构迁移已登记：%s" % OPS_VERSION)
        return 0
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(main())
