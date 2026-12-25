"""把 Hive 五层的表清单与行数导出成 JSON，供后端「数仓」页读取。

为什么要有这一步：后端跑在 Windows 本机，Hive 跑在 hadoop102。
数仓页要展示的必须是 Hive 的真实分层（campus_ods / campus_dim / campus_dwd /
campus_dws / campus_ads），而不是 MySQL 里的副本表。每跑完一轮全链路，
执行一次本脚本，页面上的表数与行数就跟着更新。

用法（Windows 本机，anaconda python）：
    python bigdata/etl/dw_meta_export.py
    python bigdata/etl/dw_meta_export.py --host 192.168.10.102 --user root --password 000000

输出：campus-market-backend/data/dw_overview.json
"""
import argparse
import json
import os
import re
import warnings
from datetime import datetime

warnings.filterwarnings("ignore")

LAYERS = [
    ("ODS", "campus_ods"),
    ("DIM", "campus_dim"),
    ("DWD", "campus_dwd"),
    ("DWS", "campus_dws"),
    ("ADS", "campus_ads"),
]

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(os.path.dirname(HERE))          # 校园集市-上线版-v19.6
OUT = os.path.join(PROJECT, "campus-market-backend", "data", "dw_overview.json")

HIVE = ("hive --hiveconf hive.execution.engine=mr "
        "--hiveconf mapreduce.framework.name=local -S")


def ssh_connect(host, user, password):
    import paramiko
    cli = paramiko.SSHClient()
    # 演示环境仍用 AutoAddPolicy（否则第一次连就要手工确认 known_hosts），
    # 真实部署（CAMPUS_DEMO=0）走 known_hosts 严格校验，主机密钥不认识就失败。
    if os.getenv("CAMPUS_DEMO", "0") == "1":
        cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    else:
        cli.load_system_host_keys()
        cli.set_missing_host_key_policy(paramiko.RejectPolicy())
    cli.connect(host, 22, user, password, timeout=20,
                allow_agent=False, look_for_keys=False)
    return cli


def run(cli, cmd, timeout=1800):
    # 以 root 登录，但 Hive 必须以 atguigu 身份执行：
    # HDFS 的 /tmp 是 atguigu:supergroup 700，root 连 /tmp 都穿不过去，
    # 会直接抛 AccessControlException: Permission denied: user=root。
    import shlex
    _, out, _ = cli.exec_command("su - atguigu -c " + shlex.quote(cmd), timeout=timeout)
    return out.read().decode("utf-8", "replace")


def list_tables(cli, db):
    out = run(cli, "%s -e 'SHOW TABLES IN %s' 2>/dev/null" % (HIVE, db), 300)
    return [x.strip() for x in out.splitlines()
            if x.strip() and x.strip() != "tab_name"]


def count_tables(cli, db, tables):
    """逐表 COUNT。

    不要合成一条 UNION ALL：多表 UNION 会走 MapRedLocalTask，
    在这套 local 模式的 Hive 上稳定报 `return code 2 from MapRedTask`，
    单表查询则一直是好的。慢一点（每表约 8 秒）但结果可靠。
    """
    result = {}
    for idx, t in enumerate(tables, 1):
        sql = "SELECT COUNT(*) AS c FROM %s.%s" % (db, t)
        out = run(cli, "%s -e \"%s\" 2>/dev/null" % (HIVE, sql), 600)
        num = -1  # -1 = 查询失败/不可用，不再伪装成 0 行
        for line in out.splitlines():
            line = line.strip()
            if re.fullmatch(r"\d+", line):
                num = int(line)
                break
        result[t] = num
        print("  %s: %d/%d  %s=%s" % (db, idx, len(tables), t,
                                      "不可用" if num < 0 else format(num, ",")))
    return result


def main():
    demo = os.getenv("CAMPUS_DEMO", "0") == "1"
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default=os.getenv("VM_HOST", "192.168.10.102"))
    # 账号/口令从环境变量取，只有演示模式才回退演示值。
    # 账号必须留 root（脚本内部自己 su - atguigu 跑 hive），换成 atguigu 会变成 atguigu 再 su atguigu。
    ap.add_argument("--user", default=os.getenv("VM_SSH_USER", "root"))
    ap.add_argument("--password",
                    default=os.getenv("VM_SSH_PASSWORD") or ("000000" if demo else None))
    ap.add_argument("--dt", default=datetime.now().strftime("%Y-%m-%d"),
                    help="仅记录到 JSON，不影响行数；默认当天")
    args = ap.parse_args()
    if not args.password:
        # 用 4 而不是 argparse 默认的 2：2 已经被「五层一张表都没采到」占用，
        # 后端拿退出码判原因，缺口令和 Hive 没起来不能混成同一句话。
        print("[缺少口令] 需要 SSH 口令：CAMPUS_DEMO=1 用演示口令，或设 VM_SSH_PASSWORD / --password")
        raise SystemExit(4)

    # 连接放在 try 里：连不上要给人话（虚拟机没开 / 口令错），而不是一段 paramiko 栈
    try:
        cli = ssh_connect(args.host, args.user, args.password)
    except Exception as exc:
        print("[失败] 连不上 %s：%s" % (args.host, exc))
        print("       先确认虚拟机已开、SSH 22 端口通、账号口令对；旧快照保留不动：", OUT)
        raise SystemExit(3)
    layers = []
    try:
        for layer, db in LAYERS:
            tables = list_tables(cli, db)
            print("%s(%s): %d 张表" % (layer, db, len(tables)))
            rows = count_tables(cli, db, tables) if tables else {}
            # -1 表示这张表 COUNT 失败，不是 0 行；直接 sum 会把总数算小（甚至算成负数）
            good = {k: v for k, v in rows.items() if v >= 0}
            layers.append({
                "layer": layer,
                "db": db,
                "tables": len(tables),
                "rows": sum(good.values()),
                "unavailable": len(rows) - len(good),
                "names": tables,
                "rowsByTable": rows,
            })
    finally:
        cli.close()

    payload = {
        "engine": "hive",
        "dt": args.dt,
        "generatedAt": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "source": "%s (Hive metastore)" % args.host,
        "layers": layers,
        "totalTables": sum(x["tables"] for x in layers),
        "totalRows": sum(x["rows"] for x in layers),
        "unavailableTables": sum(x["unavailable"] for x in layers),
    }

    # 一张表都没采到 = Hive/HDFS 没起来（典型：su - atguigu 后的 hive 命令报
    # "Call From hadoop102 to hadoop102:8020 failed on connection exception"）。
    # 这时如果照写不误，数仓页的五层会全变成 0 张 0 行，比旧快照更误导人。
    # 所以采集失败就不覆盖旧文件，退出码非 0，让调用方（后端「跑这一层」后的自动重导）知道没成功。
    if payload["totalTables"] == 0:
        print("\n[跳过] 五层一张表都没采到：Hive/HDFS 可能没启动（先 start-dfs.sh / 起 Hive）。")
        print("       保留原有快照不动:", OUT)
        raise SystemExit(2)

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=1)

    print("\n=== 五层汇总 ===")
    for x in layers:
        print("  %-4s %3d 张  %12s 行" % (x["layer"], x["tables"], format(x["rows"], ",")))
    print("  合计 %d 张 / %s 行" % (payload["totalTables"], format(payload["totalRows"], ",")))
    print("已写:", OUT)


if __name__ == "__main__":
    main()
