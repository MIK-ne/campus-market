#!/usr/bin/env python3
"""校验数仓任务声明：id 唯一、依赖存在、无环、层名合法。"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CFG = ROOT / "campus-market-backend" / "data" / "dw_tasks.json"
LAYERS = {"ODS", "DIM", "DWD", "DWS", "ADS"}


def fail(msg):
    print("[FAIL] %s" % msg, file=sys.stderr)
    raise SystemExit(1)


def main():
    try:
        cfg = json.loads(CFG.read_text(encoding="utf-8"))
    except Exception as exc:
        fail("无法读取 %s：%s" % (CFG, exc))
    tasks = cfg.get("tasks") or []
    if not tasks:
        fail("tasks 为空")
    by_id = {}
    for t in tasks:
        tid = t.get("id")
        if not tid:
            fail("存在没有 id 的任务")
        if tid in by_id:
            fail("任务 id 重复：%s" % tid)
        if t.get("layer") not in LAYERS:
            fail("任务 %s 层名非法：%r" % (tid, t.get("layer")))
        if not t.get("cmd"):
            fail("任务 %s 没有 cmd" % tid)
        by_id[tid] = t
    for tid, t in by_id.items():
        for dep in t.get("depends", []):
            if dep not in by_id:
                fail("任务 %s 依赖不存在的任务 %s" % (tid, dep))
    visiting, done = set(), set()

    def visit(tid):
        if tid in done:
            return
        if tid in visiting:
            fail("任务依赖有环：%s" % tid)
        visiting.add(tid)
        for dep in by_id[tid].get("depends", []):
            visit(dep)
        visiting.remove(tid)
        done.add(tid)

    for tid in by_id:
        visit(tid)
    print("[OK] dw_tasks.json：%d 个任务，依赖完整且无环" % len(tasks))


if __name__ == "__main__":
    main()
