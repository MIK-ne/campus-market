#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
生成 ADS 回流的 DataX 作业（hdfsreader -> mysqlwriter）。

四件事必须按 Hive 实际元数据来，否则作业要么读不出、要么写不进：
1. ADS 表是行式 tsv + gzip，reader 的 fileType 用 text；按 orc 读会把文本当压缩块切错列。
2. ADS 表不分区，文件直接落在 <location>/ 下，路径就是 <location>/*；
   表里只保留最近一次跑批的结果，不存在「多个历史分区一起进 MySQL」的问题。
3. dt 是 ADS 表的普通列（末列），随数据一起读出来写进 MySQL，不需要 postSql 回填；
   synced_at 仍是 MySQL 侧列，写完补一次 now()。
4. Hive 表名与报表库表名完全同名（ads_funnel_1d 就写进 campus_market_dw.ads_funnel_1d），
   不做任何前缀或后缀改写，因此写端表名直接取 Hive 表名，无需映射字典。

目标库的账号 / 主机 / 端口也全部参数化（${dw_host} / ${dw_user} / ${dw_password}）。
生成时只连一次目标库读列名，用来和 Hive 列求交集；连哪台由 CAMPUS_SRC_HOST 决定。

元数据直接从 Hive metastore 库读，比逐表 desc 快两个数量级。
"""
import json
import os
import sys

import pymysql

SRC_HOST = os.environ.get("CAMPUS_SRC_HOST", "127.0.0.1")
SRC_USER = os.environ.get("CAMPUS_SRC_USER", "root")
SRC_PWD = os.environ.get("CAMPUS_SRC_PASSWORD", "000000")
DW_DB = "campus_market_dw"
HIVE_DB = "campus_ads"
HDFS_ROOT = "hdfs://hadoop102:8020"
OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "export")

# 写端表名 = Hive 表名（同名同库，无前缀无后缀，无需映射字典）。
# 下面这些不归本脚本出 job：
SKIP_TABLES = {
    # 中间表：ADS 计算过程用，不进 MySQL
    "ads_traffic_overview_1d",
    "ads_traffic_overview_nd",
    # 脱分区副本由手写 job 导出：job_ads_dq_rule_daily_export.json、job_ads_traffic_overview_export_30d.json
    "ads_dq_rule_daily_export",
    "ads_traffic_overview_export_30d",
}


# Hive metastore 连接：优先读 META_* 环境变量。
# 库名按 hive_metastore → metastore 依次探测：不同镜像的 ConnectionURL 建库名不一致，
# 探测不到会报 1049。
META_HOST = os.environ.get("META_HOST", "127.0.0.1")
META_PORT = int(os.environ.get("META_PORT", "3306"))
META_USER = os.environ.get("META_USER", "root")
META_PWD = os.environ.get("META_PASSWORD", "000000")
META_DBS = [os.environ.get("META_DB") or "hive_metastore", "metastore"]


def _meta_conn():
    last = None
    for db in [d for i, d in enumerate(META_DBS) if d and d not in META_DBS[:i]]:
        try:
            return pymysql.connect(host=META_HOST, port=META_PORT, user=META_USER,
                                   password=META_PWD, database=db, charset="utf8mb4"), db
        except pymysql.err.OperationalError as e:
            last = e
    raise SystemExit("连不上 Hive metastore（%s:%s，试过库 %s）：%s"
                     % (META_HOST, META_PORT, ", ".join(META_DBS), last))


def meta():
    """返回 {table: {"cols": [...], "loc": ..., "dt": ..., "partitioned": bool}}"""
    m = {}
    c, used_db = _meta_conn()
    cur = c.cursor()
    cur.execute("select t.TBL_NAME, s.LOCATION from TBLS t join SDS s on t.SD_ID=s.SD_ID "
                "join DBS d on t.DB_ID=d.DB_ID where d.NAME=%s", (HIVE_DB,))
    if used_db != "hive_metastore":
        print("[info] metastore 实际使用库：%s" % used_db)
    for name, loc in cur.fetchall():
        m[name] = {"cols": [], "loc": loc, "dt": None, "partitioned": False}

    cur.execute("select t.TBL_NAME, c.COLUMN_NAME from COLUMNS_V2 c "
                "join SDS s on c.CD_ID=s.CD_ID join TBLS t on t.SD_ID=s.SD_ID "
                "join DBS d on t.DB_ID=d.DB_ID where d.NAME=%s "
                "order by t.TBL_NAME, c.INTEGER_IDX", (HIVE_DB,))
    for name, col in cur.fetchall():
        if name in m:
            m[name]["cols"].append(col)

    cur.execute("select t.TBL_NAME, count(*) from PARTITION_KEYS pk "
                "join TBLS t on pk.TBL_ID=t.TBL_ID join DBS d on t.DB_ID=d.DB_ID "
                "where d.NAME=%s group by t.TBL_NAME", (HIVE_DB,))
    for name, n in cur.fetchall():
        if name in m and n:
            m[name]["partitioned"] = True

    cur.execute("select t.TBL_NAME, max(kv.PART_KEY_VAL) from PARTITION_KEY_VALS kv "
                "join PARTITIONS p on kv.PART_ID=p.PART_ID "
                "join TBLS t on p.TBL_ID=t.TBL_ID join DBS d on t.DB_ID=d.DB_ID "
                "where d.NAME=%s group by t.TBL_NAME", (HIVE_DB,))
    for name, val in cur.fetchall():
        if name in m:
            m[name]["dt"] = val
    c.close()
    return m


def mysql_columns(table):
    conn = pymysql.connect(host=SRC_HOST, port=3306, user=SRC_USER, password=SRC_PWD,
                           database=DW_DB, charset="utf8mb4")
    try:
        cur = conn.cursor()
        cur.execute("select column_name from information_schema.columns "
                    "where table_schema=%s and table_name=%s order by ordinal_position",
                    (DW_DB, table))
        return [r[0] for r in cur.fetchall()]
    finally:
        conn.close()


def build_job(all_cols, keep_cols, path, target, has_synced_at=False):
    """
    all_cols：Hive 表全部普通列（决定 ORC 文件里的物理位置）
    keep_cols：要写入 MySQL 的列（all_cols 的子集，保持 all_cols 顺序）
    reader 的 index 必须用 keep_cols 在 all_cols 里的真实下标；若按 0..n 顺序读，
    一旦 MySQL 缺了某一列（比如缺 rank_no），整行会错位，page_id 被当成 pv 写进去。
    dt：ADS 表不分区，dt 是末列的普通列，随数据一起读出来，不需要回填。
    """
    idx = [i for i, n in enumerate(all_cols) if n in set(keep_cols)]
    pre = ["truncate table %s" % target]
    post = []
    if has_synced_at and "synced_at" not in set(keep_cols):
        post.append("update %s set synced_at=now() where synced_at is null" % target)
    job = {
        "job": {
            "setting": {"speed": {"channel": 1}, "errorLimit": {"record": 0, "percentage": 0.0}},
            "content": [{
                "reader": {
                    "name": "hdfsreader",
                    "parameter": {
                        "path": path,
                        "defaultFS": HDFS_ROOT,
                        "fileType": "text",
                        "encoding": "UTF-8",
                        "fieldDelimiter": "\t",
                        "nullFormat": "\\\\N",
                        "column": [{"index": i, "type": "string"} for i in idx],
                    },
                },
                "writer": {
                    "name": "mysqlwriter",
                    "parameter": {
                        # 目标和账号全部走占位符，由 run_export_all.sh 用 -p 注入，
                        # 换机器 / 换密码不用改任何一个 json
                        "username": "${dw_user}",
                        "password": "${dw_password}",
                        "writeMode": "replace",
                        "column": keep_cols,
                        "connection": [{
                            "jdbcUrl": "jdbc:mysql://${dw_host}:${dw_port}/%s?useUnicode=true"
                                       "&characterEncoding=utf8&useSSL=false"
                                       "&serverTimezone=Asia/Shanghai&allowPublicKeyRetrieval=true" % DW_DB,
                            "table": [target],
                        }],
                        "preSql": pre,
                    },
                },
            }],
        }
    }
    if post:
        job["job"]["content"][0]["writer"]["parameter"]["postSql"] = post
    return job


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    m = meta()
    ok, skip = 0, []
    for t in sorted(m):
        if not t.startswith("ads_"):
            continue
        if t in SKIP_TABLES:
            skip.append("%s (中间表/副本表，由手写 job 或下游代劳)" % t)
            continue
        target = t  # 写端表名与 Hive 表名完全同名
        try:
            mcols = mysql_columns(target)
        except Exception as e:
            skip.append("%s (无目标表 %s: %s)" % (t, target, e))
            continue
        if not mcols:
            skip.append("%s (目标表 %s 不存在)" % (t, target))
            continue
        info = m[t]
        cols = [c for c in info["cols"] if c in set(mcols)]
        if not cols:
            skip.append("%s (与 %s 列名无交集)" % (t, target))
            continue
        writer_cols = list(cols)
        # ADS 表不分区，路径就是表目录；若遇到仍是分区表的老表，退回按 dt 分区目录读
        path = "%s/dt=${dt}/*" % info["loc"] if info["partitioned"] else "%s/*" % info["loc"]
        job = build_job(info["cols"], writer_cols, path, target,
                        has_synced_at="synced_at" in set(mcols))
        with open(os.path.join(OUT_DIR, "job_%s.json" % t), "w", encoding="utf-8") as f:
            json.dump(job, f, ensure_ascii=False, indent=2)
        ok += 1
        print("%-30s -> %-26s %2d 列 %s" % (t, target, len(cols),
                                            "dt=${dt}" if info["partitioned"] else "非分区"))
    print("\n生成 %d 个作业，跳过 %d 个" % (ok, len(skip)))
    for s in skip:
        print("  跳过:", s)


if __name__ == "__main__":
    sys.exit(main())
