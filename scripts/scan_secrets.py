#!/usr/bin/env python3
"""扫描疑似明文口令，只提示不阻断（CI 中以警告方式运行）。"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP_PARTS = {"node_modules", ".git", "dist", "uploads", "vendor"}
TEXT_SUFFIX = {".py", ".sh", ".yml", ".yaml", ".json", ".env", ".js", ".md"}
PATTERNS = [
    re.compile(r"""(password|passwd|pwd)\s*[:=]\s*['"]\d{6}['"]""", re.I),
    re.compile(r"""(password|passwd|pwd)\s*[:=]\s*['"][^'"]{8,}['"]""", re.I),
    re.compile(r"ghp_[A-Za-z0-9]{30,}"),
]


def main():
    hits = 0
    for f in sorted(ROOT.rglob("*")):
        if not f.is_file() or SKIP_PARTS & set(f.parts):
            continue
        if f.suffix.lower() not in TEXT_SUFFIX:
            continue
        try:
            lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
        except Exception:
            continue
        for no, line in enumerate(lines, 1):
            for pat in PATTERNS:
                if pat.search(line):
                    hits += 1
                    print("%s:%d: %s" % (f.relative_to(ROOT), no, line.strip()[:120]))
                    break
    print("疑似明文凭据 %d 处（仅提示，不阻断构建）" % hits)


if __name__ == "__main__":
    main()
