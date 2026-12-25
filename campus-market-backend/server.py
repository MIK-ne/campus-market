"""平台发布专用启动入口：从环境变量读取端口并绑定 0.0.0.0。

多进程说明：
- `WEB_WORKERS` 控制进程数。**默认 1**：实时消息通道（/api/ws）的连接表在
  进程内存里，多进程之间看不到彼此的连接，推送会随机丢。单进程对本项目的
  并发量完全够用。
- 真要开多进程，消息仍然不会丢（先落库），但实时推送退化为前端 10 秒轮询；
  此时启动会打印一条警告。要同时拿到多进程和实时推送，得引 Redis 做跨进程
  广播，本项目未引入。
- `uvicorn.run` 传的是 "app.main:app" 字符串而不是 app 对象，否则 workers 参数会被忽略。
- 每个 worker 各有一个连接池，`WEB_WORKERS × MYSQL_POOL` 必须小于 MySQL 的
  max_connections（默认 151）。config.py 里池大小会按 worker 数自动分摊。
"""
import os

import uvicorn

from app.config import WEB_WORKERS

if __name__ == "__main__":
    port = int(os.environ.get("PORT", "3000"))
    workers = WEB_WORKERS      # 唯一来源：app/config.py
    if workers > 1:
        print(f"[warn] WEB_WORKERS={workers}：多进程下 WebSocket 只能覆盖本进程内的"
              "连接，实时推送会退化为轮询（消息不丢，最多延迟 10 秒）")
    uvicorn.run("app.main:app", host="0.0.0.0", port=port, workers=workers)
