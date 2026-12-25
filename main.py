"""发布平台根入口。

为什么单独一个 main.py：很多 PaaS / 容器平台默认找项目根的 `main.py` 或
`app.py` 里的 `app` 对象，找不到就起不来。项目真实后端在
`campus-market-backend/`，这里做一层薄封装：

  根目录 main.py  →  campus-market-backend/app.main:app（FastAPI 实例）

本地/服务器直接跑（和 server.py 等价，只是默认端口不同）：

    python3 main.py                      # 默认 3000，单进程（实时消息要求单进程）
    PORT=8099 WEB_WORKERS=1 python3 main.py

也可以被 gunicorn 直接托管：

    gunicorn main:app -k uvicorn.workers.UvicornWorker -w 4 -b 0.0.0.0:3000
"""
import os
import sys

# 把 campus-market-backend 放到 sys.path 最前面，这样 `import app.main` 才找得到
BACKEND = os.path.join(os.path.dirname(os.path.abspath(__file__)), "campus-market-backend")
if BACKEND not in sys.path:
    sys.path.insert(0, BACKEND)
# uvicorn 多 worker 是 spawn 子进程，环境变量会继承，sys.path 不一定 —— 两个都设
os.environ["PYTHONPATH"] = BACKEND + os.pathsep + os.environ.get("PYTHONPATH", "")

try:
    from app.main import app          # noqa: F401  —— gunicorn 用这个对象
except Exception as exc:              # pragma: no cover
    raise SystemExit(
        "启动失败：导入 app.main 出错（%s）。\n"
        "请先确认已装依赖：pip install -r campus-market-backend/requirements.txt" % exc
    )


def main():
    import uvicorn

    from app.config import WEB_WORKERS

    port = int(os.environ.get("PORT", "3000"))
    workers = WEB_WORKERS      # 唯一来源：app/config.py
    if workers > 1:
        print(f"[warn] WEB_WORKERS={workers}：多进程下实时推送退化为轮询（消息不丢）")
    # 传字符串而不是 app 对象，否则 workers 参数会被 uvicorn 忽略
    uvicorn.run("app.main:app", host="0.0.0.0", port=port, workers=workers)


if __name__ == "__main__":
    main()
