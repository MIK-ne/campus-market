#!/usr/bin/env python3
"""校验仓库内所有 JSON 文件可被解析（跳过 node_modules）。"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP_PARTS = {"node_modules", ".git", "dist"}


def main():
    files = []
    for p in sorted(ROOT.rglob("*.json")):
        if SKIP_PARTS & set(p.parts):
            continue
        files.append(p)
    bad = []
    for f in files:
        try:
            json.loads(f.read_text(encoding="utf-8"))
        except Exception as exc:
            bad.append("%s -> %s" % (f.relative_to(ROOT), exc))
    print("checked %d json files" % len(files))
    if bad:
        print("\n".join(bad), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
