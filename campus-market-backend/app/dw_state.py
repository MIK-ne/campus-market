"""数仓装载的互斥与状态：MySQL 表 ``t_shop_dw_run``（单行租约 + 心跳 + 持有者令牌）。

单行表 + 带心跳的租约 + lease_id：
    acquire()  —— 一条 UPDATE 抢占（running=0 或心跳超时 180 秒），同时写入一个随机
                  lease_id；MySQL 保证多进程下只有一个能改成功；
    beat()     —— 装载期间每 30 秒续租，**必须带自己的 lease_id**；
    set_result/finish —— 写进度与结果，同样按 lease_id 收尾。

beat/finish 校验 lease_id 的原因：租约超时被 B 抢走后，A 的 beat 会给 B 续命、
A 的 finish 会清掉 B 的状态，等于两批 Hive 同时在跑却只有一份状态。

建表不在这里做：DDL 在 `db/business.sql`（新库）和 `db/migrate_dw_run.sql`（老库升级）。
表不存在时这里给一句明确的运维提示。
"""
import json
import logging
import time
import uuid

from .config import MYSQL_CONFIG

log = logging.getLogger("campus.dw.state")

LEASE_SECONDS = 180          # 心跳超过这么久没更新，认为上个进程已死
_TABLE_READY = False

MISSING_TABLE = ("缺少表 t_shop_dw_run（数仓装载租约）。新库执行 db/business.sql，"
                 "老库升级执行 db/migrate_dw_run.sql，然后重启后端。")


def _conn(found_rows=False):
    import pymysql
    from pymysql.cursors import DictCursor
    kw = dict(MYSQL_CONFIG)
    kw["autocommit"] = True
    kw["cursorclass"] = DictCursor
    if found_rows:
        # 默认 rowcount 是「实际改动的行数」：同一秒内重复刷心跳 NOW() 不变，
        # rowcount 会变 0，beat() 就会误判租约被抢。FOUND_ROWS 让 rowcount 变「匹配行数」。
        kw["client_flag"] = pymysql.constants.CLIENT.FOUND_ROWS
    return pymysql.connect(**kw)


def _ensure(conn):
    """确认表在、单行在、列齐；不建表（DDL 归迁移脚本管）。"""
    global _TABLE_READY
    if _TABLE_READY:
        return
    with conn.cursor() as cur:
        cur.execute("SHOW TABLES LIKE 't_shop_dw_run'")
        if not cur.fetchone():
            raise RuntimeError(MISSING_TABLE)
        cur.execute("INSERT IGNORE INTO t_shop_dw_run(id, running) VALUES(1, 0)")
        cur.execute("SHOW COLUMNS FROM t_shop_dw_run LIKE 'lease_id'")
        if not cur.fetchone():
            raise RuntimeError("表 t_shop_dw_run 缺 lease_id 列，请执行 db/migrate_dw_run.sql")
        cur.execute("SHOW COLUMNS FROM t_shop_dw_run LIKE 'cancel_requested'")
        if not cur.fetchone():
            raise RuntimeError("表 t_shop_dw_run 缺 cancel_requested 列，请执行 db/migrate_ops_tables.sql")
    _TABLE_READY = True


def acquire(task, dt):
    """抢占租约，返回 (是否抢到, 当前状态快照)。

    抢到时快照里的 `lease_id` 是本批任务的令牌，之后 beat/set_result/finish 都要带上。
    """
    lease = uuid.uuid4().hex
    conn = _conn()
    try:
        _ensure(conn)
        with conn.cursor() as cur:
            cur.execute(
                "UPDATE t_shop_dw_run SET running=1, task=%s, started=%s, dt=%s, "
                "heartbeat=NOW(), lease_id=%s, cancel_requested=0, result_json=NULL "
                "WHERE id=1 AND (running=0 OR heartbeat IS NULL "
                "   OR heartbeat < NOW() - INTERVAL %s SECOND)",
                (task, time.strftime("%H:%M:%S"), dt, lease, LEASE_SECONDS))
            got = cur.rowcount == 1
            cur.execute("SELECT * FROM t_shop_dw_run WHERE id=1")
            row = cur.fetchone() or {}
        if got:
            snap = _snapshot(row)
            snap["lease_id"] = lease
            return True, snap
        log.info("装载租约被占用：task=%s started=%s", row.get("task"), row.get("started"))
        return False, _snapshot(row)
    finally:
        conn.close()


def beat(lease_id):
    """续租。True=租约还在自己手里；False=已被别人抢走（调用方应停止轮询）。"""
    conn = _conn(found_rows=True)
    try:
        with conn.cursor() as cur:
            cur.execute("UPDATE t_shop_dw_run SET heartbeat=NOW() "
                        "WHERE id=1 AND running=1 AND lease_id=%s", (lease_id,))
            mine = cur.rowcount == 1
        if not mine:
            log.warning("租约已不属于本批（lease=%s），停止续租", lease_id[:8])
        return mine
    except Exception as exc:            # 心跳失败不该把装载本身搞挂，下一轮再试
        log.warning("心跳失败：%s", exc)
        return True
    finally:
        conn.close()


def set_result(result, lease_id):
    """写中间进度（还没结束），前端轮询能看到 tail 在动。"""
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute("UPDATE t_shop_dw_run SET result_json=%s, heartbeat=NOW() "
                        "WHERE id=1 AND lease_id=%s",
                        (json.dumps(result, ensure_ascii=False), lease_id))
    finally:
        conn.close()


def finish(result, lease_id):
    """结束装载：写最终结果并释放租约。租约已易主时这一句不会影响新任务。"""
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute("UPDATE t_shop_dw_run SET running=0, heartbeat=NOW(), result_json=%s "
                        "WHERE id=1 AND lease_id=%s",
                        (json.dumps(result, ensure_ascii=False), lease_id))
    finally:
        conn.close()


def record_start(lease_id, task, dt, operator_id=None):
    """追加一条运行历史；失败只记日志，不阻塞真正装载。"""
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute(
                "INSERT IGNORE INTO t_shop_dw_run_history"
                "(lease_id,task,dt,status,operator_id,started_at) VALUES(%s,%s,%s,'running',%s,NOW())",
                (lease_id, task, dt, operator_id))
    except Exception as exc:
        log.warning("写入数仓运行历史失败：%s", exc)
    finally:
        conn.close()


def record_finish(lease_id, result):
    status = "success" if result.get("ok") else "failed"
    if result.get("cancelled"):
        status = "cancelled"
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute(
                "UPDATE t_shop_dw_run_history SET status=%s,finished_at=NOW(),result_json=%s "
                "WHERE lease_id=%s",
                (status, json.dumps(result, ensure_ascii=False), lease_id))
    except Exception as exc:
        log.warning("更新数仓运行历史失败：%s", exc)
    finally:
        conn.close()


def request_cancel():
    """请求取消当前装载；worker 轮询到后杀掉远端进程。"""
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute("UPDATE t_shop_dw_run SET cancel_requested=1 "
                        "WHERE id=1 AND running=1")
            return cur.rowcount == 1
    finally:
        conn.close()


def is_cancel_requested(lease_id):
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT cancel_requested FROM t_shop_dw_run "
                        "WHERE id=1 AND running=1 AND lease_id=%s", (lease_id,))
            row = cur.fetchone() or {}
            return bool(row.get("cancel_requested"))
    except Exception:
        return False
    finally:
        conn.close()


def history(limit=20):
    conn = _conn()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM t_shop_dw_run_history ORDER BY id DESC LIMIT %s", (limit,))
            out = []
            for r in cur.fetchall():
                r["finished_at"] = r["finished_at"].isoformat() if r.get("finished_at") else None
                r["started_at"] = r["started_at"].isoformat() if r.get("started_at") else None
                if r.get("result_json"):
                    try:
                        r["result"] = json.loads(r["result_json"])
                    except Exception:
                        r["result"] = None
                else:
                    r["result"] = None
                out.append(r)
            return out
    finally:
        conn.close()


def snapshot():
    """读当前状态（任何进程都能读，形状与旧 _run_state 一致，前端不用改）。"""
    conn = _conn()
    try:
        _ensure(conn)
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM t_shop_dw_run WHERE id=1")
            row = cur.fetchone() or {}
        return _snapshot(row)
    finally:
        conn.close()


def _snapshot(row):
    result = None
    raw = (row or {}).get("result_json")
    if raw:
        try:
            result = json.loads(raw)
        except Exception:
            result = {"ok": False, "finished": True,
                      "tail": ["状态字段不是合法 JSON，已忽略"]}
    return {"running": bool(row.get("running")),
            "task": row.get("task"),
            "started": row.get("started"),
            "dt": row.get("dt"),
            "cancelRequested": bool(row.get("cancel_requested")),
            "result": result}
