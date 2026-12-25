"""启动自检：把「跑起来才会炸」的库结构问题提前到启动那一刻。

旧库常见的坑：
    PBKDF2 密码串约 100+ 字符，旧库 password 是 CHAR(32) 装不下，
    文档写了要跑 db/migrate_password.sql，但代码里没有任何探测。
    于是老库上「注册/登录」才 500：Data too long for column 'password'。

现在的策略：
  1. 启动时查 information_schema 看列宽；
  2. 不够就自动执行 ALTER（加宽 VARCHAR 是向后兼容的，不动任何数据，
     老行的 MD5 依然能校验，登录时再渐进升级成 PBKDF2）；
  3. 自动升级失败（账号没 ALTER 权限等）就返回明确的一句话，
     由 main.py 打印到控制台，而不是等第一个用户登录时炸出 500。

这里只做「探测 + 尽力修复」。password 列宽失败时读接口仍可用，只影响登录，
所以由 main.py 打印提示不阻断；visible 列不同——它是 GOODS_VISIBLE 的唯一口径，
缺了以后商品相关接口全部 1054，属于「起来也是残废服务」，main.py 见到它失败直接退出。
"""
import time

import pymysql

from .db import _mysql_pool, one, rows

# PBKDF2-SHA256 一行约 105 字符，留余量；CHAR(32) 是历史 MD5 的设计
_MIN_LEN = 100

# 多 worker 同时启动时只让一个进程做 DDL，其余等结果后复查结构
_DDL_LOCK = "campus_market:schema_ddl"
# 加 STORED 生成列会重写整表（t_shop_goods 上还有 FULLTEXT），锁等待别用默认 1 年
_DDL_LOCK_WAIT = 20


def _session_for_ddl(conn):
    """把 DDL 会话调成「等待有限、别把整张表锁死」。"""
    with conn.cursor() as cur:
        cur.execute("SET SESSION lock_wait_timeout=%s", (_DDL_LOCK_WAIT,))
        cur.execute("SET SESSION innodb_lock_wait_timeout=%s", (_DDL_LOCK_WAIT,))


def _ddl_lock(conn, timeout=15):
    """取 MySQL 级咨询锁；拿不到返回 False（说明另一个 worker 正在改表）。"""
    with conn.cursor() as cur:
        cur.execute("SELECT GET_LOCK(%s,%s) AS ok", (_DDL_LOCK, timeout))
        row = cur.fetchone() or {}
        return int(row.get("ok") or 0) == 1


def _ddl_unlock(conn):
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT RELEASE_LOCK(%s)", (_DDL_LOCK,))
    except Exception:
        pass


def ensure_user_password_column():
    """返回 (ok: bool, message: str)。ok=False 时 message 是人能直接照做的提示。"""
    try:
        pool = _mysql_pool()
        conn = pool.acquire()
    except Exception as exc:                    # 库连不上：交给健康检查去报，这里不重复刷屏
        return False, "启动自检跳过：业务库连接失败（%s）" % exc

    try:
        r = rows(conn, """
            SELECT DATA_TYPE AS data_type, CHARACTER_MAXIMUM_LENGTH AS max_len
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = DATABASE()
              AND TABLE_NAME = 't_shop_user' AND COLUMN_NAME = 'password'
        """)
        if not r:
            return False, ("没找到 t_shop_user.password：先执行 db/business.sql 建业务库，"
                           "或确认 .env 里的 MYSQL_DB 指向正确的库")

        data_type = (r[0]["data_type"] or "").lower()
        max_len = r[0]["max_len"]
        if data_type == "varchar" and max_len and int(max_len) >= _MIN_LEN:
            return True, "password 列 %s(%s)，够放 PBKDF2 摘要" % (data_type, max_len)

        try:
            with conn.cursor() as cur:
                cur.execute(
                    "ALTER TABLE `t_shop_user` MODIFY COLUMN `password` VARCHAR(255) NOT NULL "
                    "COMMENT 'PBKDF2-SHA256 摘要；历史数据为 32 位大写 MD5，登录时自动升级'")
            return True, ("password 原为 %s(%s)，启动时已自动扩容为 varchar(255)；"
                          "老行的 MD5 仍可登录，会在登录时就地升级成 PBKDF2"
                          % (data_type, max_len))
        except Exception as exc:
            return False, (
                "password 列只有 %s(%s)，放不下 PBKDF2 摘要（约 105 字符），"
                "启动时自动扩容失败：%s。请手工执行一次：\n"
                "           mysql -uroot -p <密码> campus_market < db/migrate_password.sql\n"
                "        不执行的话，登录/注册会报 Data too long for column 'password'"
                % (data_type, max_len, exc))
    finally:
        try:
            pool.release(conn)
        except Exception:
            pass


def _visible_state(conn):
    """返回 (列信息 or None, 是否有联合索引)。列信息含 data_type 与 extra。"""
    col = rows(conn, """
        SELECT DATA_TYPE AS data_type, EXTRA AS extra
        FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE()
          AND TABLE_NAME = 't_shop_goods' AND COLUMN_NAME = 'visible'
    """)
    idx = rows(conn, """
        SELECT 1 AS ok FROM information_schema.STATISTICS
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't_shop_goods'
          AND INDEX_NAME = 'idx_visible_created' LIMIT 1
    """)
    return (col[0] if col else None), bool(idx)


def ensure_goods_visible_column():
    """商品可见性兜底：缺 visible 生成列或联合索引时自动补齐。

    返回 (ok, message)。三件事都做到了才算 ok：
      1. visible 存在且确实是 GENERATED 列（残留的普通列不算，普通列不会随状态刷新）；
      2. idx_visible_created 存在；
      3. 生成列口径与三条件写法对账一致。
    ok=False 时 main.py 会直接拒绝启动：所有商品接口都靠 visible，缺了就是全站 500。
    """
    try:
        pool = _mysql_pool()
        conn = pool.acquire()
    except Exception as exc:
        return False, "启动自检跳过：业务库连接失败（%s）" % exc

    try:
        _session_for_ddl(conn)
        col, has_idx = _visible_state(conn)
        impersonal = col is not None and "generated" not in str(col.get("extra") or "").lower()
        if impersonal:
            return False, (
                "t_shop_goods.visible 是普通列而不是生成列，值不会跟随上下架刷新（前端会一直 0 条）。\n"
                "        修法：python db/migrate.py --rebuild-visible")
        if col is None or not has_idx:
            if not _ddl_lock(conn):
                # 另一个 worker 正在改表：等它做完再复查，不要并发 ALTER
                time.sleep(2)
                col, has_idx = _visible_state(conn)
                if col is None or not has_idx:
                    return False, ("另一个进程正在给 t_shop_goods 加 visible/索引，"
                                   "启动自检超时。等它结束后重启即可")
            else:
                try:
                    if col is None:
                        try:
                            with conn.cursor() as cur:
                                cur.execute(
                                    "ALTER TABLE t_shop_goods ADD COLUMN visible TINYINT "
                                    "GENERATED ALWAYS AS (CAST(audit_status='on' AND "
                                    "shelf<>'off' AND trade_status<>'sold' AS SIGNED)) STORED"
                                )
                        except pymysql.err.OperationalError as exc:
                            if exc.args and exc.args[0] == 1060:      # 并发下已被别人加好
                                pass
                            elif exc.args and exc.args[0] in (1205, 1213):
                                return False, ("给 t_shop_goods 加 visible 时锁等待/死锁：%s。"
                                               "避开业务高峰，或手工执行 db/migrate_goods_visible.sql" % exc)
                            else:
                                raise
                    col, has_idx = _visible_state(conn)
                    if col is not None and not has_idx:
                        try:
                            with conn.cursor() as cur:
                                cur.execute("ALTER TABLE t_shop_goods "
                                            "ADD KEY idx_visible_created (visible, created_at, id)")
                        except pymysql.err.OperationalError as exc:
                            if not (exc.args and exc.args[0] in (1061, 1071)):
                                raise
                except Exception as exc:
                    return False, ("补齐 visible 结构失败：%s。账号需要 ALTER 权限，"
                                   "或手工执行 python db/migrate.py" % exc)
                finally:
                    _ddl_unlock(conn)

        col, has_idx = _visible_state(conn)
        if col is None:
            return False, "t_shop_goods 缺 visible 列，请执行 python db/migrate.py"
        if "generated" not in str(col.get("extra") or "").lower():
            return False, "t_shop_goods.visible 不是生成列，请执行 python db/migrate.py --rebuild-visible"
        if not has_idx:
            return False, "t_shop_goods 缺 idx_visible_created，请执行 python db/migrate.py"
        check = one(conn, """
            SELECT
              (SELECT COUNT(*) FROM t_shop_goods
               WHERE audit_status='on' AND shelf<>'off' AND trade_status<>'sold') AS old_n,
              (SELECT COUNT(*) FROM t_shop_goods WHERE visible=1) AS new_n
        """)
        if int(check["old_n"]) != int(check["new_n"]):
            return False, ("visible 口径不一致：三条件=%s，visible=1 只有 %s。"
                           "生成列可能被普通列覆盖过，执行 python db/migrate.py --rebuild-visible"
                           % (check["old_n"], check["new_n"]))
        return True, "visible 生成列与 idx_visible_created 已就绪（%s 条可见商品）" % check["new_n"]
    finally:
        try:
            pool.release(conn)
        except Exception:
            pass


def ensure_rate_limit_table():
    """旧库缺 t_shop_rate_limit 时自动建表，供多 worker 共享限流。"""
    try:
        pool = _mysql_pool()
        conn = pool.acquire()
    except Exception as exc:
        return False, "启动自检跳过：业务库连接失败（%s）" % exc
    try:
        exists = rows(conn, """
            SELECT 1 AS ok FROM information_schema.TABLES
            WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_rate_limit'
        """)
        if not exists:
            with conn.cursor() as cur:
                cur.execute(
                    "CREATE TABLE IF NOT EXISTS t_shop_rate_limit ("
                    "bucket_key CHAR(64) NOT NULL,"
                    "window_start DATETIME NOT NULL,"
                    "hits INT NOT NULL DEFAULT 0,"
                    "PRIMARY KEY(bucket_key),"
                    "KEY idx_window_start(window_start)"
                    ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4"
                )
        return True, "t_shop_rate_limit 已就绪"
    except Exception as exc:
        return False, "创建 t_shop_rate_limit 失败：%s" % exc
    finally:
        try:
            pool.release(conn)
        except Exception:
            pass


def ensure_dw_ops_tables():
    """补齐数仓取消列与运行历史表；旧库可无感升级。"""
    try:
        pool = _mysql_pool()
        conn = pool.acquire()
    except Exception as exc:
        return False, "启动自检跳过：业务库连接失败（%s）" % exc
    try:
        cols = rows(conn, """
            SELECT 1 AS ok FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_dw_run'
              AND COLUMN_NAME='cancel_requested'
        """)
        if not cols:
            try:
                with conn.cursor() as cur:
                    cur.execute("ALTER TABLE t_shop_dw_run ADD COLUMN cancel_requested "
                                "TINYINT NOT NULL DEFAULT 0 COMMENT '1=管理员请求取消' AFTER lease_id")
            except Exception as exc:
                if getattr(exc, "args", (None,))[0] != 1060:
                    return False, "添加 cancel_requested 失败：%s" % exc
        exists = rows(conn, """
            SELECT 1 AS ok FROM information_schema.TABLES
            WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_dw_run_history'
        """)
        if not exists:
            with conn.cursor() as cur:
                cur.execute(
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
        return True, "数仓运行历史与取消开关已就绪"
    except Exception as exc:
        return False, "补齐数仓运维表失败：%s" % exc
    finally:
        try:
            pool.release(conn)
        except Exception:
            pass


def ensure_event_source_column():
    """旧库补 source 列，区分真实埋点与演示造数。"""
    try:
        pool = _mysql_pool()
        conn = pool.acquire()
    except Exception as exc:
        return False, "启动自检跳过：业务库连接失败（%s）" % exc
    try:
        cols = rows(conn, """
            SELECT 1 AS ok FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='t_shop_event'
              AND COLUMN_NAME='source'
        """)
        if not cols:
            try:
                with conn.cursor() as cur:
                    # 不带 AFTER is_new：老库可能还没补 is_new，那会 1054 让启动自检失败
                    cur.execute("ALTER TABLE t_shop_event ADD COLUMN source "
                                "VARCHAR(16) NOT NULL DEFAULT 'web' "
                                "COMMENT '数据来源：web 真实埋点 / demo 演示造数'")
            except Exception as exc:
                if getattr(exc, "args", (None,))[0] != 1060:
                    return False, "添加 t_shop_event.source 失败：%s" % exc
        return True, "t_shop_event.source 已就绪"
    except Exception as exc:
        return False, "补齐埋点来源字段失败：%s" % exc
    finally:
        try:
            pool.release(conn)
        except Exception:
            pass
