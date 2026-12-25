"""从 Hive SQL 里抽出表级血缘，产出后端数仓页用的 data/dw_lineage.json。

做法：把每个 .sql 按分号切开，逐条语句看
  INSERT (OVERWRITE|INTO) TABLE 目标表  ← FROM / JOIN 出来的源表
一条 INSERT 里的多个源表都连到同一个目标表，边方向是「源 → 目标」。

入口：python bigdata/etl/dw_lineage_export.py
"""
import json
import os
import re
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
BIGDATA = os.path.dirname(HERE)
PROJECT = os.path.dirname(BIGDATA)
SQL_DIR = os.path.join(BIGDATA, "sql")
OUT = os.path.join(PROJECT, "campus-market-backend", "data", "dw_lineage.json")

DB_LAYER = {
    "campus_ods": "ODS",
    "campus_dim": "DIM",
    "campus_dwd": "DWD",
    "campus_dws": "DWS",
    "campus_ads": "ADS",
}

TABLE = r"([a-z_]+\.[a-z_][a-z0-9_]*)"
RE_INSERT = re.compile(r"INSERT\s+(?:OVERWRITE|INTO)\s+TABLE\s+" + TABLE, re.I)
# 必须带 (?:EXTERNAL\s+)?：「CREATE EXTERNAL TABLE」才是本项目建表的常规写法，
# 漏掉这一段等于把所有建表语句都跳过了。
RE_CREATE = re.compile(r"CREATE\s+(?:EXTERNAL\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?" + TABLE, re.I)
RE_SRC = re.compile(r"(?:FROM|JOIN)\s+" + TABLE, re.I)


def layer_of(table):
    db = table.split(".", 1)[0]
    return DB_LAYER.get(db, "其他")


# 拉链脚本里用来倒换分区的 *_tmp 表：建成、写完、当天就 DROP，不是数仓的一层，
# 算进血缘会把 DIM 数成 9 张（真实是 7 张），也画出一堆指向临时表的边。
def is_tmp(table):
    return table.split(".", 1)[-1].endswith("_tmp")


# 00_ods_bootstrap.sql 里的表同样是「建→装历史→DROP」的一次性壳子
# （ods_user_full / ods_refund_full / ods_comment_full / ods_favorite_full）。
# 它们跑完即删，Hive 里并不存在；不排除会让血缘把 ODS 画成 14 张，而实际只有 10 张。
BOOTSTRAP_TABLES = set()


def is_bootstrap_shell(table):
    return table in BOOTSTRAP_TABLES


def main():
    nodes, edges = {}, []
    files = sorted(f for f in os.listdir(SQL_DIR) if f.endswith(".sql"))
    # 先扫一遍 bootstrap 脚本，收集它自己建的一次性表
    for fn in files:
        if "bootstrap" not in fn:
            continue
        text = open(os.path.join(SQL_DIR, fn), encoding="utf-8").read()
        for c in RE_CREATE.finditer(text):
            BOOTSTRAP_TABLES.add(c.group(1))
    for fn in files:
        path = os.path.join(SQL_DIR, fn)
        text = open(path, encoding="utf-8").read()
        for stmt in text.split(";"):
            if not stmt.strip():
                continue
            m = RE_INSERT.search(stmt)
            if not m:
                c = RE_CREATE.search(stmt)
                if c and not is_tmp(c.group(1)) and not is_bootstrap_shell(c.group(1)):
                    nodes.setdefault(c.group(1), {"table": c.group(1),
                                                  "layer": layer_of(c.group(1)),
                                                  "sql_derived": False})
                continue
            target = m.group(1)
            if is_tmp(target) or is_bootstrap_shell(target):
                continue
            nodes.setdefault(target, {"table": target, "layer": layer_of(target),
                                      "sql_derived": True})
            body = stmt[m.end():]
            for src in RE_SRC.findall(body):
                if src == target or is_tmp(src) or is_bootstrap_shell(src):
                    continue
                nodes.setdefault(src, {"table": src, "layer": layer_of(src),
                                       "sql_derived": True})
                e = {"from": src, "to": target, "file": fn}
                if e not in edges:
                    edges.append(e)

    order = ["ODS", "DIM", "DWD", "DWS", "ADS", "其他"]
    payload = {
        "generated_by": "bigdata/etl/dw_lineage_export.py",
        "generated_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "layers": [x for x in order if any(n["layer"] == x for n in nodes.values())],
        "nodes": sorted(nodes.values(), key=lambda n: (order.index(n["layer"]), n["table"])),
        "edges": edges,
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=1)

    print("SQL 文件 %d 个" % len(files))
    for l in payload["layers"]:
        print("  %-4s %2d 张" % (l, sum(1 for n in nodes.values() if n["layer"] == l)))
    print("  边 %d 条" % len(edges))
    print("已写:", OUT)


if __name__ == "__main__":
    main()
