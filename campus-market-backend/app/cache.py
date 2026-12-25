"""极简 TTL 缓存：进程内存、按 key 存、过期重算、写操作主动失效。

只给「首页角标」这类**读多写少、算起来是聚合**的数据用：
    SELECT category, COUNT(*) ... GROUP BY category   -- 7 类目
    SELECT COUNT(*) ...                               -- 在售总数

为什么值得：这两条每次 bootstrap 都要跑，是全表条件聚合；缓 60 秒后
重复访客直接复用，省掉两趟聚合。

为什么敢缓：数据只会在「发布 / 编辑 / 下架 / 审核 / 成交」这 5 个动作后变，
所以这 5 个接口里各调一次 invalidate("counts")，改完立刻生效，不会出现
「管理员刚审核通过、首页角标还是旧数」的情况。

多 worker 注意：每个进程各存一份，失效也只清当前进程。本项目 WEB_WORKERS
默认 1；真要开多 worker，把这里换成 Redis 即可，接口不用改。
"""
import time
from typing import Any, Callable, Dict, Tuple

_STORE: Dict[str, Tuple[Any, float]] = {}


def cached(key: str, ttl: int, fn: Callable[[], Any]) -> Any:
    """命中且未过期直接返回，否则调用 fn() 重算并回写。"""
    now = time.time()
    hit = _STORE.get(key)
    if hit is not None and now - hit[1] < ttl:
        return hit[0]
    value = fn()
    _STORE[key] = (value, now)
    return value


def invalidate(prefix: str = "") -> int:
    """清掉以 prefix 开头的缓存项；prefix 为空则全清。返回清掉的条数。"""
    keys = [k for k in _STORE if k.startswith(prefix)]
    for k in keys:
        _STORE.pop(k, None)
    return len(keys)


def stats() -> Dict[str, Any]:
    """给 /api/health 之类看的缓存概况。"""
    now = time.time()
    return {
        "keys": len(_STORE),
        "entries": {k: round(now - v[1], 1) for k, v in _STORE.items()},
    }
