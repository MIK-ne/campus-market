"""WebSocket 实时推送。

会话本身走 HTTP（Cookie 里的 session token），消息落库成功后由这里推给会话
双方，前端收到即刻刷新，不再靠 5~10 秒轮询等消息。连接按 user_id 分组，
同一用户多开页面会各有一条连接，全部推送。

设计取舍：
* 推送是「尽力而为」，推失败不影响写库，也不回滚事务；
* 同步路由（线程池）里调用 push 时把协程丢回主事件循环，避免跨线程直接用
  WebSocket 对象；
* 只推「有新消息」这一件事，未读数、会话排序由前端收到后自行刷一次轻量接口。
"""
import asyncio
import json
import logging
from datetime import datetime
from typing import Dict, Iterable, Optional, Set

from fastapi import WebSocket

from .db import _mysql_pool, one

log = logging.getLogger("campus.ws")


def session_user(token: str):
    """按 session token 取登录用户；WebSocket 握手时 Cookie 已经带过来了。"""
    if not token:
        return None
    pool = _mysql_pool()
    try:
        conn = pool.acquire()
    except Exception:
        return None
    try:
        s = one(conn, "SELECT user_id,expires_at FROM t_shop_session WHERE token=%s", (token,))
        if not s:
            return None
        expires = s["expires_at"]
        if not isinstance(expires, datetime) or expires < datetime.now():
            return None
        u = one(conn, "SELECT * FROM t_shop_user WHERE id=%s", (s["user_id"],))
        if not u or u["status"] == "frozen":
            return None
        return u
    except Exception:
        return None
    finally:
        pool.release(conn)


def alive_users(user_ids: Iterable[int]) -> Optional[Set[int]]:
    """批量复查：一次 IN 查询拿回「还在且未冻结」的用户集合。

    返回 None 表示**查询本身失败**（连不上库、超时、SQL 错），与「查到但没有此人」严格区分：
    前者不能据此判定用户失效，否则数据库抖一下就会把所有在线用户按 4401 踢下线。

    一次 IN 查询覆盖所有待查用户，只查「确实有连接」的人。
    """
    ids = sorted({int(u) for u in user_ids})
    if not ids:
        return set()
    pool = _mysql_pool()
    conn = None
    try:
        conn = pool.acquire()
        cur = conn.cursor()
        cur.execute(
            "SELECT id FROM t_shop_user WHERE status<>%s AND id IN (%s)"
            % ("%s", ",".join(["%s"] * len(ids))),
            tuple(["frozen"] + ids),
        )
        return {int(r["id"] if isinstance(r, dict) else r[0]) for r in cur.fetchall()}
    except Exception:
        log.warning("ws 存活批量查询失败，本轮不推也不踢", exc_info=True)
        return None
    finally:
        if conn is not None:
            pool.release(conn)


class ConnectionManager:
    def __init__(self):
        self._conns: Dict[int, Set[WebSocket]] = {}
        self._loop: Optional[asyncio.AbstractEventLoop] = None

    def bind_loop(self, loop):
        """启动时记下主事件循环，供线程池里的同步路由回推。"""
        self._loop = loop

    @property
    def online(self) -> int:
        return len(self._conns)

    async def connect(self, user_id: int, ws: WebSocket):
        await ws.accept()
        self._conns.setdefault(int(user_id), set()).add(ws)

    def disconnect(self, user_id: int, ws: WebSocket):
        conns = self._conns.get(int(user_id))
        if not conns:
            return
        conns.discard(ws)
        if not conns:
            self._conns.pop(int(user_id), None)

    async def _deliver(self, user_ids: Iterable[int], payload: dict):
        text = json.dumps(payload, ensure_ascii=False, default=str)
        uids = {int(u) for u in user_ids}
        # 存活检查一次批量查询，只查真在线的人：离线用户没有连接可推，不必查库
        online = [u for u in uids if self._conns.get(u)]
        alive = await asyncio.get_running_loop().run_in_executor(None, alive_users, online)
        if alive is None:
            # 查库失败：这条消息宁可不推，但绝不能因此判定所有连接都失效
            log.warning("ws 存活检查不可用，跳过本次推送（不踢连接）")
            return
        dead = []
        for uid in uids:
            if not self._conns.get(uid):
                continue
            if uid not in alive:
                for ws in list(self._conns.get(uid, ())):
                    dead.append((uid, ws))
                    try:
                        await ws.close(code=4401)
                    except Exception:
                        pass
                continue
            for ws in list(self._conns.get(uid, ())):
                try:
                    await ws.send_text(text)
                except Exception:
                    dead.append((uid, ws))
        for uid, ws in dead:
            self.disconnect(uid, ws)

    def kick(self, user_id):
        """冻结/注销/改密时立即断开该用户的全部连接，不等下一次推送。"""
        loop = self._loop
        if loop is None or not loop.is_running():
            return
        async def _kick():
            for ws in list(self._conns.get(int(user_id), ())):
                try:
                    await ws.close(code=4401)
                except Exception:
                    pass
                self.disconnect(int(user_id), ws)
        try:
            asyncio.run_coroutine_threadsafe(_kick(), loop)
        except Exception:
            log.exception("ws kick 失败")

    def push(self, user_ids: Iterable[int], payload: dict):
        loop = self._loop
        if loop is None or not loop.is_running():
            return
        try:
            asyncio.run_coroutine_threadsafe(self._deliver(user_ids, payload), loop)
        except Exception:
            log.exception("ws push 失败")


manager = ConnectionManager()
