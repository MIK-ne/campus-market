#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""一键跑完整条离线链路：虚拟机跑 run_all.sh，跑完自动拉回本机 MySQL。

为什么还要这一层：
    `bigdata/etl/run_all.sh` 只能在 Linux 上跑（DataX / Hive / HDFS 都在 hadoop102），
    而 `9b_pull_hive_ads.py` 只能在 Windows 本机跑（后端连的是 127.0.0.1 那个 MySQL，
    虚拟机里又只有 python2）。这里把两段串成一条命令，中间任何一步非 0 立即停；
    漏跑最后一步就是「大屏没数据而日志一片绿」。

用法（Windows 本机、项目根目录）：
    python bigdata/etl/run_all.py                      # 今天
    python bigdata/etl/run_all.py 2026-12-16
    python bigdata/etl/run_all.py 2026-12-16 --skip-traffic
    python bigdata/etl/run_all.py 2026-12-16 --no-pull  # 只跑虚拟机那半段

环境变量（与 run_all.sh / 9b 保持一致，演示环境可全部不设）：
    VM_HOST(192.168.10.102) VM_SSH_USER(root) VM_SSH_PASSWORD(CAMPUS_DEMO=1 时 000000)
    VM_DB_PASSWORD(CAMPUS_DEMO=1 时 000000) MYSQL_PASSWORD(CAMPUS_DEMO=1 时 123456)
    VM_PROJECT(/opt/module/campus)  CAMPUS_DEMO(1)
"""
import argparse
import os
import subprocess
import sys
from datetime import date

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(os.path.dirname(HERE))     # 项目根
PULL = os.path.join(HERE, "9b_pull_hive_ads.py")


def main():
    demo = os.getenv("CAMPUS_DEMO", "0") == "1"
    ap = argparse.ArgumentParser(description="虚拟机跑全链路 + 自动拉回本机")
    ap.add_argument("dt", nargs="?", default=date.today().strftime("%Y-%m-%d"))
    ap.add_argument("--skip-traffic", action="store_true", help="没有埋点分区时跳过流量域")
    ap.add_argument("--no-pull", action="store_true", help="只跑虚拟机那半段，不拉回本机")
    ap.add_argument("--vm-host", default=os.getenv("VM_HOST", "192.168.10.102"))
    ap.add_argument("--vm-user", default=os.getenv("VM_SSH_USER", "root"))
    ap.add_argument("--vm-password",
                    default=os.getenv("VM_SSH_PASSWORD") or ("000000" if demo else None))
    ap.add_argument("--vm-project", default=os.getenv("VM_PROJECT", "/opt/module/campus"))
    # 下面几个是「拉回本机」那一段要用的：9b 的账号、口令、库名全部从这份参数往下传，
    # 不让 run_all 与 9b 各走各的默认值（否则会出现两处登录账号不一致）。
    ap.add_argument("--vm-db-password",
                    default=os.getenv("VM_DB_PASSWORD") or ("000000" if demo else None),
                    help="虚拟机 MySQL 口令（9b 的 mysqldump 用）")
    ap.add_argument("--vm-mysql-user", default=os.getenv("VM_MYSQL_USER", "root"))
    ap.add_argument("--vm-mysql-db", default=os.getenv("VM_DW_DB", "campus_market_dw"))
    ap.add_argument("--mysql-user", default=os.getenv("MYSQL_USER", "root"))
    ap.add_argument("--mysql-password",
                    default=os.getenv("MYSQL_PASSWORD") or ("123456" if demo else None),
                    help="本机 MySQL 口令（写回流表用）")
    ap.add_argument("--mysql-db", default=os.getenv("MYSQL_DW_DB", "campus_market_dw"))
    a = ap.parse_args()
    if not a.vm_password:
        ap.error("缺少 SSH 口令：设 CAMPUS_DEMO=1 用演示口令，或给 VM_SSH_PASSWORD / --vm-password")

    import paramiko
    cli = paramiko.SSHClient()
    if demo:
        cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    else:
        cli.load_system_host_keys()
        cli.set_missing_host_key_policy(paramiko.RejectPolicy())
    cli.connect(a.vm_host, 22, a.vm_user, a.vm_password, timeout=20,
                allow_agent=False, look_for_keys=False)

    env = ("SKIP_TRAFFIC=%d " % (1 if a.skip_traffic else 0))
    cmd = ("set -e; %sbash %s/bigdata/etl/run_all.sh %s"
           % (env, a.vm_project, a.dt))
    print("== 虚拟机：%s" % cmd, flush=True)
    try:
        # get_pty 让 Hive / DataX 的进度行按行刷出来，不然要等全部跑完才看到东西
        _, out, err = cli.exec_command(cmd, timeout=None, get_pty=True)
        for line in iter(out.readline, ""):
            sys.stdout.write(line)
            sys.stdout.flush()
        rc = out.channel.recv_exit_status()
        # 远端报错必须在 cli.close() 之前读：连接一关，ChannelFile 就取不到内容，
        # 失败时只会剩下一句没有细节的 rc 提示。
        err_text = err.read().decode("utf-8", "replace")[-500:] if rc != 0 else ""
    finally:
        cli.close()
    if rc != 0:
        sys.exit("虚拟机全链路失败 rc=%s（日志见 /opt/module/campus/bigdata/logs/）：%s"
                 % (rc, err_text))

    if a.no_pull:
        print("== --no-pull：跳过拉回本机。要补这一步：python bigdata/etl/9b_pull_hive_ads.py")
        return

    print("== 本机：拉 ads_* 回 127.0.0.1:", flush=True)
    pull_args = [sys.executable, PULL, "--vm-host", a.vm_host, "--vm-user", a.vm_user,
                 "--vm-password", a.vm_password,
                 "--vm-mysql-user", a.vm_mysql_user, "--vm-mysql-db", a.vm_mysql_db,
                 "--mysql-user", a.mysql_user, "--mysql-db", a.mysql_db]
    # 只传非空的：没设就交给 9b 自己按 CAMPUS_DEMO 判断并报错，别把 None 变成字符串 "None"
    if a.vm_db_password:
        pull_args += ["--vm-mysql-password", a.vm_db_password]
    if a.mysql_password:
        pull_args += ["--mysql-password", a.mysql_password]
    print("  （9b 会用 %s@%s 登虚拟机，和上一步同一账号）" % (a.vm_user, a.vm_host), flush=True)
    rc = subprocess.run(pull_args, cwd=PROJECT).returncode
    if rc != 0:
        sys.exit("拉回本机失败 rc=%s（虚拟机里的报表是好的，重跑 9b_pull_hive_ads.py 即可）" % rc)
    print("== 全链路完成：dt=%s，本机报表库已更新" % a.dt)


if __name__ == "__main__":
    main()
