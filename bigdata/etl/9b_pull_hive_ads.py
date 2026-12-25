#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把虚拟机 MySQL 里的 ads_* 拉到本机 MySQL（后端实际连的那台）。

为什么需要这一步：Hive 在虚拟机（192.168.10.102）上算，DataX 回流
（datax/run_export_all.sh）的默认目标也是虚拟机自己的 MySQL。但后端跑在本机、连的是
127.0.0.1 的 campus_market_dw —— 两个库不是同一个，页面就会显示 available=false。
这条脚本补的就是「虚拟机库 → 本机库」这最后一段：mysqldump → 下载 → 导入。

用法（在 Windows 本机、项目根目录下）：
  python bigdata/etl/9b_pull_hive_ads.py
  python bigdata/etl/9b_pull_hive_ads.py --mysql-password 123456 --vm-password 000000
  python bigdata/etl/9b_pull_hive_ads.py --dry-run      # 只看会同步哪几张表

依赖：pip install paramiko pymysql
"""
import argparse
import os
import sys
import tempfile
import uuid

TABLES = [
    "ads_traffic_overview_export_30d",
    "ads_traffic_channel_1d",
    "ads_traffic_page_top_1d",
    "ads_traffic_path_1d",
    "ads_traffic_start_1d",
    "ads_traffic_device_top_1d",
    "ads_goods_category_1d",
    "ads_campus_trade_1d",
    "ads_trade_overview_ext_1d",
    "ads_order_trend_7d",
    "ads_seller_rank_1d",
    "ads_trade_campus_1d",
    "ads_funnel_1d",
    "ads_user_retention_1d",
    "ads_goods_cycle_1d",
    "ads_user_repurchase_1d",
    # 月度复购曲线：与 ads_monthly_order 同源（都读 dwd_trade_order_acc 全表），
    # 由 ADS 回流提供
    "ads_user_repurchase_monthly",
    "ads_monthly_order",
    "ads_refund_analysis_1d",
    "ads_refund_reason_1d",
    "ads_dashboard_rules",
    "ads_traffic_daily_30d",
    "ads_dq_rule_result",
    "ads_dq_rule_daily_export",
    "ads_goods_comment_rank_1d",
    "ads_goods_favorite_conv_1d",
]


# 允许「合法为空」的表：与 datax/run_export_all.sh 的 EMPTY_OK 一一对应。
# job_ads_traffic_start_1d.json    → ads_traffic_start_1d   （没人带 utm 参数进来时为空）
# job_ads_traffic_device_top_1d.json → ads_traffic_device_top_1d （设备维度样本不足时为空）
# job_ads_user_retention_1d.json   → ads_user_retention_1d  （只有一天分区时，次日回访必然为 0）
# 一刀切「任何表 0 行就整批放弃」会把整批 26 张表都拒掉，大屏停在旧批次，
# 所以这三张单列白名单，其余表 0 行仍视为 dump 不完整。
EMPTY_OK = {"ads_traffic_start_1d", "ads_traffic_device_top_1d", "ads_user_retention_1d"}


def main():
    demo = os.getenv("CAMPUS_DEMO", "0") == "1"
    ap = argparse.ArgumentParser(description="虚拟机 ads_* → 本机 MySQL")
    ap.add_argument("--vm-host", default=os.getenv("VM_HOST", "192.168.10.102"))
    ap.add_argument("--vm-user", default=os.getenv("VM_SSH_USER", "atguigu"))
    # 口令默认值只在演示模式给：CAMPUS_DEMO=0 时留空，下面的校验直接报错退出
    ap.add_argument("--vm-password",
                    default=os.getenv("VM_SSH_PASSWORD") or ("000000" if demo else None))
    ap.add_argument("--vm-mysql-user", default="root")
    ap.add_argument("--vm-mysql-password",
                    default=os.getenv("VM_DB_PASSWORD") or ("000000" if demo else None))
    ap.add_argument("--vm-mysql-db", default="campus_market_dw")
    ap.add_argument("--mysql-host", default=os.getenv("MYSQL_HOST", "127.0.0.1"))
    ap.add_argument("--mysql-port", type=int, default=int(os.getenv("MYSQL_PORT", "3306")))
    ap.add_argument("--mysql-user", default=os.getenv("MYSQL_USER", "root"))
    ap.add_argument("--mysql-password",
                    default=os.getenv("MYSQL_PASSWORD") or ("123456" if demo else None))
    ap.add_argument("--mysql-db", default=os.getenv("MYSQL_DW_DB", "campus_market_dw"))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    missing = [n for n, v in (("--vm-password(VM_SSH_PASSWORD)", a.vm_password),
                              ("--vm-mysql-password(VM_DB_PASSWORD)", a.vm_mysql_password),
                              ("--mysql-password(MYSQL_PASSWORD)", a.mysql_password)) if not v]
    if missing:
        ap.error("缺少口令：%s。演示环境可 export CAMPUS_DEMO=1 使用默认口令，真实部署请显式传入。"
                 % "、".join(missing))

    if a.dry_run:
        print("会同步：", ", ".join(TABLES))
        print("从 %s/%s → %s:%s/%s"
              % (a.vm_host, a.vm_mysql_db, a.mysql_host, a.mysql_port, a.mysql_db))
        return

    import paramiko
    import pymysql

    ssh = paramiko.SSHClient()
    if os.getenv("CAMPUS_DEMO", "0") == "1":
        ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    else:
        ssh.load_system_host_keys()
        ssh.set_missing_host_key_policy(paramiko.RejectPolicy())
    ssh.connect(a.vm_host, 22, a.vm_user, a.vm_password, timeout=20,
                allow_agent=False, look_for_keys=False)
    tag = uuid.uuid4().hex[:8]
    # 远端文件带随机后缀：并发执行或上一次残留会互相覆盖，固定路径事后查不出来。
    remote = "/tmp/ads_pull_%s.sql" % tag
    remote_log = "/tmp/ads_pull_log_%s.sql" % tag
    has_log = False
    cnf = "/tmp/.ads_%s.cnf" % tag
    # 口令走 0600 的 option-file：mysqldump -p<口令> 会出现在 ps 与 ssh 日志里，
    # 用配置文件后 ps 里只剩文件名。
    cnf_body = ("[client]\nuser=%s\npassword=%s\nhost=localhost\n"
                "default-character-set=utf8mb4\n"
                % (a.vm_mysql_user, a.vm_mysql_password))
    sftp = ssh.open_sftp()
    try:
        with sftp.open(cnf, "w") as f:
            f.write(cnf_body)
        sftp.chmod(cnf, 0o600)
        # --no-create-info：只搬数据，不带建表语句。表结构统一由 db/dw_ddl.sql 管，
        # 整库 dump 会把本机列定义覆盖成虚拟机那份（dt 可空、idx_dt 等）。
        cmd = ("mysqldump --defaults-extra-file=%s --no-create-info --complete-insert "
               "--skip-comments --skip-add-locks %s %s > %s"
               % (cnf, a.vm_mysql_db, " ".join(TABLES), remote))
        _, out, err = ssh.exec_command(cmd, timeout=180)
        rc = out.channel.recv_exit_status()
        warn = err.read().decode("utf-8", "replace").strip()
        # 退出码才是失败依据：stderr 被重定向时为空，只看它会拿空/半截 dump 去覆盖本机表。
        if rc != 0:
            sys.exit("虚拟机 mysqldump 失败 rc=%s：%s" % (rc, warn[:300]))
        local = os.path.join(tempfile.gettempdir(), "ads_pull_%s.sql" % tag)
        sftp.get(remote, local)

        # 作业日志 dw_export_log 单独搬一份：虚拟机还没跑过带日志的回流脚本时该表不存在，
        # 这里失败只跳过日志同步，26 张报表照常走。
        _, out2, _ = ssh.exec_command(
            "mysqldump --defaults-extra-file=%s --no-create-info --complete-insert "
            "--skip-comments --skip-add-locks %s dw_export_log > %s 2>/dev/null"
            % (cnf, a.vm_mysql_db, remote_log), timeout=60)
        has_log = out2.channel.recv_exit_status() == 0
        if has_log:
            local_log = os.path.join(tempfile.gettempdir(), "ads_pull_log_%s.sql" % tag)
            sftp.get(remote_log, local_log)
    finally:
        # 无论成败都把口令文件删掉，别把它留在 /tmp
        for p in (remote, remote_log, cnf):
            try:
                sftp.remove(p)
            except Exception:
                pass
        sftp.close()
        ssh.close()
    print("已下载 %s（%.1f KB）" % (local, os.path.getsize(local) / 1024))

    # mysqldump 是多语句，pymysql 必须开 MULTI_STATEMENTS
    sql = open(local, encoding="utf-8").read()
    # 原子切换：先灌到 _stg_<表>，全部成功再 RENAME 换上去。
    # 先 TRUNCATE 再裸导，导入中途报错等于本机报表被清空且回滚不了。
    for t in TABLES:
        sql = sql.replace("`%s`" % t, "`_stg_%s`" % t)
    conn = pymysql.connect(host=a.mysql_host, port=a.mysql_port, user=a.mysql_user,
                           password=a.mysql_password, database=a.mysql_db, charset="utf8mb4",
                           client_flag=pymysql.constants.CLIENT.MULTI_STATEMENTS,
                           cursorclass=pymysql.cursors.DictCursor)
    with conn.cursor() as cur:
        for t in TABLES:
            cur.execute("DROP TABLE IF EXISTS `_stg_%s`" % t)
            cur.execute("CREATE TABLE `_stg_%s` LIKE `%s`" % (t, t))
        try:
            cur.execute(sql)
            while cur.nextset():
                pass
        except Exception:
            conn.rollback()
            with conn.cursor() as c2:
                for t in TABLES:
                    try:
                        c2.execute("DROP TABLE IF EXISTS `_stg_%s`" % t)
                    except Exception:
                        pass
            conn.commit()
            raise
        # 先确认每张表都有数据再换：0 行说明 dump 不完整，保留本机旧数据
        empty = []
        for t in TABLES:
            cur.execute("SELECT COUNT(*) AS n FROM `_stg_%s`" % t)
            if int(cur.fetchone()["n"]) == 0:
                empty.append(t)
        bad = [t for t in empty if t not in EMPTY_OK]
        if bad:
            conn.rollback()
            with conn.cursor() as c3:
                for t in TABLES:
                    c3.execute("DROP TABLE IF EXISTS `_stg_%s`" % t)
            conn.commit()
            sys.exit("以下表 dump 出来是 0 行，已放弃本次同步（本机数据未动）：%s" % ", ".join(bad))
        if empty:
            # 白名单内的空表照常切换，并打印告警
            print("[warn] 以下表本批 0 行，按 DataX EMPTY_OK 白名单放行：%s" % ", ".join(empty))
        for t in TABLES:
            cur.execute("DROP TABLE IF EXISTS `_old_%s`" % t)
            cur.execute("RENAME TABLE `%s` TO `_old_%s`, `_stg_%s` TO `%s`" % (t, t, t, t))
            cur.execute("DROP TABLE `_old_%s`" % t)
        # 作业日志 dw_export_log 是累加记录，不参与上面的快照替换：
        # 本机缺表先建，再清空重灌，保证「最近装载」的耗时与本批回流一致。
        if has_log:
            cur.execute("CREATE TABLE IF NOT EXISTS dw_export_log ("
                        "id BIGINT AUTO_INCREMENT PRIMARY KEY,"
                        "job_name VARCHAR(80) NOT NULL COMMENT 'DataX 作业文件名',"
                        "table_name VARCHAR(80) NOT NULL COMMENT '目标报表表名',"
                        "dt CHAR(10) NOT NULL COMMENT '数据日期',"
                        "row_count INT NOT NULL DEFAULT 0 COMMENT '写入行数',"
                        "seconds INT NOT NULL DEFAULT 0 COMMENT '作业耗时（秒）',"
                        "status VARCHAR(12) NOT NULL COMMENT 'OK/FAILED/EMPTY',"
                        "finished_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '完成时间',"
                        "KEY idx_finished (finished_at),"
                        "KEY idx_dt (dt)"
                        ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DataX 回流作业执行日志'")
            cur.execute("DELETE FROM dw_export_log")
            cur.execute(open(local_log, encoding="utf-8").read())
            while cur.nextset():
                pass
    conn.commit()

    with conn.cursor() as cur:
        # 部分 ads_* 没有 synced_at 列（ads_traffic_start_1d、ads_dq_rule_daily_export），
        # 直接 SELECT synced_at 会抛 1054；先查列清单，没有就只报行数。
        cur.execute("SELECT TABLE_NAME, COLUMN_NAME FROM information_schema.COLUMNS "
                    "WHERE TABLE_SCHEMA=%s AND COLUMN_NAME='synced_at'", (a.mysql_db,))
        has_synced = {r["TABLE_NAME"] for r in cur.fetchall()}
        for t in TABLES:
            if t in has_synced:
                cur.execute("SELECT COUNT(*) n, MAX(synced_at) ts FROM " + t)
                r = cur.fetchone()
                print("  %-28s %5d 行   synced_at=%s" % (t, r["n"], r["ts"]))
            else:
                cur.execute("SELECT COUNT(*) n FROM " + t)
                print("  %-28s %5d 行   （该表无 synced_at 列）" % (t, cur.fetchone()["n"]))
        if has_log:
            cur.execute("SELECT COUNT(*) n, MAX(finished_at) ts FROM dw_export_log")
            r = cur.fetchone()
            print("  %-28s %5d 行   最近一批=%s" % ("dw_export_log", r["n"], r["ts"]))
    conn.close()
    print("完成：本机 %s 已是最新一批 Hive 回流数据" % a.mysql_db)


if __name__ == "__main__":
    main()
