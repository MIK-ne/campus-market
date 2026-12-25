"""数据库连接与查询辅助（MySQL 单一后端）。

业务库 campus_market、数仓库 campus_market_dw 同实例，SQL 统一写 pymysql 风格的
``%s`` 占位符。

连接用进程内连接池：请求结束归还而不是关闭，避免每请求一次 TCP 握手
（实测建连中位 14.9ms，占 /api/stats 平均耗时的四成）。
"""
import queue
import threading
import time
from contextlib import contextmanager

from fastapi import HTTPException

from .config import MYSQL_CONFIG, MYSQL_POOL
from .monitor import SLOW_SQL_MS, log_slow_sql

# 两处方言常量：MySQL 语法固定，保留成常量只是为了调用处语义清楚
SQL_INSERT_IGNORE = "INSERT IGNORE"
SQL_PH = "%s"                      # 动态拼 IN (%s,%s,...) 时用


class MysqlConn:
    """pymysql 连接包装，提供 cursor / begin / commit / rollback 四个方法。

    autocommit=True：不显式开事务的语句立即生效；
    需要多步写入时用 transaction()，内部 begin() 发 START TRANSACTION。
    """
    def __init__(self, cfg=None):
        import pymysql
        from pymysql.cursors import DictCursor
        kw = dict(cfg or MYSQL_CONFIG)
        kw["autocommit"] = True
        kw["cursorclass"] = DictCursor
        self._conn = pymysql.connect(**kw)

    def cursor(self):
        return self._conn.cursor()

    def begin(self):
        self._conn.begin()

    def commit(self):
        self._conn.commit()

    def rollback(self):
        self._conn.rollback()

    def close(self):
        self._conn.close()


class MysqlPool:
    """固定上限的连接池。

    取用前 ping 一次（空闲久了会被服务端 wait_timeout 掐掉），断了就重连；
    归还前先 rollback，避免异常路径把脏事务带给下一个请求。
    """
    def __init__(self, size):
        self._size = max(1, int(size))
        self._idle = queue.LifoQueue()
        self._sem = threading.Semaphore(self._size)
        self._lock = threading.Lock()
        self._n = 0

    def acquire(self, timeout=5.0):
        # 池满必须等到超时就抛，否则慢查询占满后整个服务无限挂起
        if not self._sem.acquire(timeout=timeout):
            raise RuntimeError("连接池已满，等待 %.1fs 未取到连接（疑似慢查询把池占满）" % timeout)
        try:
            conn = self._idle.get_nowait()
        except queue.Empty:
            conn = None
        if conn is not None:
            try:
                conn._conn.ping(reconnect=True)
                return conn
            except Exception:
                # 坏连接必须真的关掉，否则 socket 一直泄漏；计数也只减这一次
                try:
                    conn.close()
                except Exception:
                    pass
                with self._lock:
                    self._n -= 1
        try:
            with self._lock:
                n = self._n + 1
                if n > self._size:
                    raise RuntimeError("连接数超过池上限 %d" % self._size)
                self._n = n
            try:
                return MysqlConn()
            except Exception:
                with self._lock:
                    self._n -= 1
                raise
        except Exception:
            self._sem.release()
            raise

    def release(self, conn):
        try:
            conn._conn.rollback()
            self._idle.put_nowait(conn)
        except Exception:
            try:
                conn.close()
            except Exception:
                pass
            with self._lock:
                self._n -= 1
        finally:
            self._sem.release()

    @property
    def stats(self):
        return {"size": self._size, "opened": self._n, "idle": self._idle.qsize()}


_POOL = None
_POOL_LOCK = threading.Lock()


def _mysql_pool():
    # 双检加锁：多 worker 下每个进程各自初始化，同进程内并发首请求也不会建两个池
    global _POOL
    if _POOL is None:
        with _POOL_LOCK:
            if _POOL is None:
                _POOL = MysqlPool(MYSQL_POOL)
    return _POOL


def get_conn():
    """FastAPI 依赖：每个请求借一个连接，结束归还。"""
    pool = _mysql_pool()
    try:
        conn = pool.acquire()
    except Exception as exc:                     # 连不上给 503，不是 500
        raise HTTPException(status_code=503, detail=f"业务库连接失败：{exc}") from exc
    try:
        yield conn
    finally:
        pool.release(conn)


def _timed(cur, sql, params):
    """执行并计时，单条 SQL 超过阈值写慢查询日志（SLOW_SQL_MS，默认 200ms）。"""
    t0 = time.perf_counter()
    try:
        return cur.execute(sql, params or ())
    finally:
        cost = (time.perf_counter() - t0) * 1000
        if cost >= SLOW_SQL_MS:
            log_slow_sql(sql, int(cost), params)


def rows(conn, sql, params=None):
    with conn.cursor() as cur:
        _timed(cur, sql, params)
        return cur.fetchall()


def one(conn, sql, params=None):
    with conn.cursor() as cur:
        _timed(cur, sql, params)
        return cur.fetchone()


def execute(conn, sql, params=None):
    with conn.cursor() as cur:
        return _timed(cur, sql, params)


@contextmanager
def transaction(conn):
    """多步写入显式开事务（连接默认 autocommit）。"""
    conn.begin()
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
