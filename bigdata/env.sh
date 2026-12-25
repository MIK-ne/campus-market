#!/usr/bin/env bash
# 大数据组件环境变量：每开一个新 shell 先 source 本文件
# 用法：source bigdata/env.sh
#
# 两套路径都兼容：
#   1) 集群（hadoop102/103/104）—— /opt/module/hadoop、/opt/module/hive ...
#   2) 从零自装（install.sh）—— /opt/hadoop-3.3.6、/opt/hive ...
# 探测顺序：先找 /opt/module，找不到再回退。

export BD_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- JDK 8 ----------
for _cand in \
  /opt/module/java \
  /usr/lib/jvm/java-8-openjdk-amd64 \
  /usr/lib/jvm/java-1.8.0-openjdk \
  /usr/lib/jvm/java-1.8.0 \
  /opt/module/jdk1.8.0_212 \
  /opt/module/jdk1.8.0_171 ; do
  if [ -x "$_cand/bin/java" ]; then export JAVA_HOME="$_cand"; break; fi
done

# ---------- 组件根目录（先虚拟机，后自装） ----------
_pick() { for d in "$@"; do [ -d "$d" ] && { echo "$d"; return; }; done; echo "$1"; }

export HADOOP_HOME="$(_pick /opt/module/hadoop        /opt/hadoop-3.3.6)"
export HIVE_HOME="$(_pick   /opt/module/hive          /opt/hive)"
export SPARK_HOME="$(_pick  /opt/module/spark         /opt/spark)"
export KAFKA_HOME="$(_pick  /opt/module/kafka         /opt/kafka)"
export FLUME_HOME="$(_pick  /opt/module/flume         /opt/flume)"
export ZK_HOME="$(_pick     /opt/module/zookeeper     /opt/zookeeper)"

export HADOOP_CONF_DIR="$HADOOP_HOME/etc/hadoop"
export HIVE_CONF_DIR="$HIVE_HOME/conf"

export PATH="${JAVA_HOME:-}/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$HIVE_HOME/bin:$SPARK_HOME/bin:$KAFKA_HOME/bin:$FLUME_HOME/bin:$ZK_HOME/bin:$PATH"

# ---------- Python 3（ETL 脚本用） ----------
# 系统自带的是 python2.7；python3 只装在 miniconda 里，而 miniconda 只把 condabin 放进了
# PATH，bin 没放 —— 不补这一步，链路里调用 `python3` 的脚本（埋点导出、回流拉取）就报
# command not found。找到哪个用哪个，找不到就保持原样让脚本自己报错。
if ! command -v python3 >/dev/null 2>&1; then
  for _pybin in /home/atguigu/miniconda3/bin /opt/miniconda3/bin /opt/anaconda3/bin /usr/local/bin /usr/bin; do
    if [ -x "$_pybin/python3" ]; then export PATH="$_pybin:$PATH"; break; fi
  done
  unset _pybin
fi

# ---------- 小内存机器专用 ----------
# 虚拟机 hadoop102 只给了 5G，堆必须压住，否则 Hive 一开就 OOM
export HADOOP_HEAPSIZE=512
export HADOOP_CLIENT_OPTS="-Xmx1024m -Xms512m"
export HIVE_OPTS=""            # 不要往这里塞 JVM 参数，hive 脚本会把它当 CLI 参数
export HADOOP_NAMENODE_OPTS="-Xmx512m"
export HADOOP_DATANODE_OPTS="-Xmx512m"

# ---------- 采集暂存目录（1b_export_event.py 生成的 page/start 日志先落这里） ----------
export CAMPUS_EVENT_STAGE="${CAMPUS_EVENT_STAGE:-/home/atguigu/ev30}"
# Flume 采集端读的目录：1c 在这里按 <kind>.<dt>.log 建软链，Taildir 只认本机路径
export CAMPUS_FLUME_DATA="${CAMPUS_FLUME_DATA:-/opt/module/campus/flume-data}"

# ---------- 业务库（导出源）与回流目标 ----------
# 口令不写死：未设置 CAMPUS_DEMO 时按「课程演示环境」处理（本机虚拟机 + 演示口令）并提示一句；
# 真实部署 export CAMPUS_DEMO=0，此时 MYSQL_PASSWORD 必须显式给出，缺了就退出。
# 演示开关在此处统一默认 1，跑批靠这一处，不需要每个脚本各自 fallback。
if [ -z "${CAMPUS_DEMO:-}" ]; then
  echo "[env][warn] 未设置 CAMPUS_DEMO，按演示环境处理（演示口令 000000）；真实部署请 export CAMPUS_DEMO=0" >&2
fi
export CAMPUS_DEMO="${CAMPUS_DEMO:-1}"
export MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
export MYSQL_PORT="${MYSQL_PORT:-3306}"
export MYSQL_USER="${MYSQL_USER:-root}"
if [ -z "${MYSQL_PASSWORD:-}" ]; then
  if [ "$CAMPUS_DEMO" = "1" ]; then
    export MYSQL_PASSWORD="000000"
    echo "[env][warn] CAMPUS_DEMO=1：MYSQL_PASSWORD 未设置，回退演示口令 000000（真实部署请设 CAMPUS_DEMO=0 并显式给出密码）" >&2
  else
    echo "[env][fatal] CAMPUS_DEMO=0 但未设置 MYSQL_PASSWORD，已停止" >&2
    exit 1
  fi
else
  export MYSQL_PASSWORD
fi
export MYSQL_DB="${MYSQL_DB:-campus_market}"
export MYSQL_DW_DB="${MYSQL_DW_DB:-campus_market_dw}"

# 回流目标库（campus_market_dw）与业务库同实例，账号口令默认同源。
# run_export_all.sh 只认 DW_PASSWORD，缺了就在第 8 步 fatal 退出——
# 所以必须在这里补齐，否则真实部署「前 8 步全绿、报表一张没更新」。
export DW_HOST="${DW_HOST:-$MYSQL_HOST}"
export DW_PORT="${DW_PORT:-$MYSQL_PORT}"
export DW_USER="${DW_USER:-$MYSQL_USER}"
export DW_PASSWORD="${DW_PASSWORD:-$MYSQL_PASSWORD}"

# ---------- Maxwell（业务增量，随链路常驻） ----------
# 第 3/9 步：Maxwell 读业务库全库 binlog → Kafka(topic_db_campus2) → Flume a3 → /campus/ods/db/，
# 订单/退款/评论/收藏由 09 解析、09b 与 09c 合并进 DWD 当日分区；商品/用户的增量供 02b 拉链。
# 采集侧常驻：bash bigdata/start-maxwell.sh、bash bigdata/start-flume.sh。
export MAXWELL_HOME="${MAXWELL_HOME:-/opt/module/maxwell}"
# Maxwell 1.48 的 class 文件版本是 55（Java 11），系统 JAVA_HOME 是 JDK 8（Hadoop/Hive 在用），
# 不能改全局，只给 Maxwell 单独指一个 JDK 11。
export MAXWELL_JAVA_HOME="${MAXWELL_JAVA_HOME:-/opt/module/java11}"
# 源库是 Windows 宿主机上的业务库，跟回流用的 DW_HOST 不是一台机器，单独一个变量。
export MAXWELL_HOST="${MAXWELL_HOST:-192.168.10.1}"
export MAXWELL_USER="${MAXWELL_USER:-maxwell}"
export MAXWELL_PASSWORD="${MAXWELL_PASSWORD:-$MYSQL_PASSWORD}"
export MAXWELL_KAFKA_TOPIC="${MAXWELL_KAFKA_TOPIC:-topic_db_campus2}"
export MAXWELL_LOG_DIR="${MAXWELL_LOG_DIR:-$HOME/maxwell-logs}"

# ---------- HDFS 路径 ----------
export ODS_ROOT=${ODS_ROOT:-/campus/ods}
# 表名已全部带库前缀（campus_ods / campus_dwd / campus_dws / campus_ads），不再依赖 USE 或库名变量
# export HIVE_DB 已废弃（物理分库后不再存在单一默认库）

echo "[env] JAVA_HOME=${JAVA_HOME:-}"
echo "[env] HADOOP_HOME=$HADOOP_HOME  HIVE_HOME=$HIVE_HOME"
echo "[env] KAFKA_HOME=$KAFKA_HOME  FLUME_HOME=$FLUME_HOME  SPARK_HOME=$SPARK_HOME"

