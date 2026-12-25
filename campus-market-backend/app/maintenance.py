# -*- coding: utf-8 -*-
"""后台维护：过期会话/失败记录/限流桶清理，以及孤儿图片扫描。"""
import logging
import time
from pathlib import Path

from .config import UPLOAD_DIR
from .db import _mysql_pool, rows

log = logging.getLogger("campus.maintenance")


def cleanup_expired_state():
    """清理已过期会话、超过 24 小时的登录失败记录和限流桶。"""
    pool = _mysql_pool()
    conn = pool.acquire()
    out = {}
    try:
        with conn.cursor() as cur:
            cur.execute("DELETE FROM t_shop_session WHERE expires_at < NOW()")
            out["sessions"] = cur.rowcount
            cur.execute("DELETE FROM t_shop_login_fail WHERE failed_at < NOW() - INTERVAL 1 DAY")
            out["login_fails"] = cur.rowcount
            cur.execute("DELETE FROM t_shop_rate_limit WHERE window_start < NOW() - INTERVAL 1 DAY")
            out["rate_buckets"] = cur.rowcount
        return out
    finally:
        pool.release(conn)


def cleanup_orphan_images(min_age_hours=24, dry_run=False):
    """删除未被 t_shop_image 引用且超过 min_age_hours 的上传图片。

    默认 dry_run=False 会真删；定时任务调用方可用 dry_run=True 先看报告。
    """
    cutoff = time.time() - max(1, int(min_age_hours)) * 3600
    pool = _mysql_pool()
    conn = pool.acquire()
    try:
        referenced = {str(r["img_name"]) for r in rows(
            conn, "SELECT DISTINCT img_name FROM t_shop_image WHERE img_name<>''")}
    finally:
        pool.release(conn)

    root = Path(UPLOAD_DIR)
    if not root.exists():
        return {"scanned": 0, "orphan": 0, "deleted": 0, "bytes": 0}
    scanned = orphan = deleted = total_bytes = 0
    for p in root.iterdir():
        if not p.is_file():
            continue
        scanned += 1
        if p.name in referenced:
            continue
        try:
            st = p.stat()
        except OSError:
            continue
        if st.st_mtime >= cutoff:
            continue
        orphan += 1
        total_bytes += st.st_size
        if not dry_run:
            try:
                p.unlink()
                deleted += 1
            except OSError as exc:
                log.warning("删除孤儿图片失败 %s：%s", p, exc)
    return {"scanned": scanned, "orphan": orphan, "deleted": deleted, "bytes": total_bytes}


def run_maintenance():
    result = {"expired": cleanup_expired_state(),
              "images": cleanup_orphan_images(min_age_hours=24, dry_run=False)}
    log.info("后台维护完成：%s", result)
    return result
