#!/usr/bin/env bash
# 启动 HDFS（可选 YARN）。关机、快照还原后先跑这个。
set -euo pipefail
source "$(dirname "$0")/env.sh"

HERE="$(cd "$(dirname "$0")" && pwd)"
WITH_YARN=0
[ "${1:-}" = "--with-yarn" ] && WITH_YARN=1

# root 下 start-dfs.sh 要求这些变量，hadoop-env.sh 里也写了一份，这里兜底
export HDFS_NAMENODE_USER=root HDFS_DATANODE_USER=root HDFS_SECONDARYNAMENODE_USER=root
export HDFS_JOURNALNODE_USER=root HDFS_ZKFC_USER=root
export YARN_RESOURCEMANAGER_USER=root YARN_NODEMANAGER_USER=root YARN_PROXYSERVER_USER=root
export MAPRED_HISTORYSERVER_USER=root

# start-dfs.sh 依赖 root 到 workers 的免密登录；快照还原后 /root/.ssh 会只剩 known_hosts
WORKERS=$(grep -vE '^\s*(#|$)' "$HADOOP_HOME/etc/hadoop/workers")
for h in $WORKERS; do
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=4 "$h" true 2>/dev/null \
    || { echo "!! 到 $h 的免密登录不可用，先执行：bash $HERE/fix-ssh-trust.sh"; exit 2; }
done

echo "[start] NameNode / DataNode / SecondaryNameNode（按 workers 全量启动）"
start-dfs.sh || true

if [ $WITH_YARN -eq 1 ]; then
  echo "[start] ResourceManager / NodeManager（103 上的 Spark 要用）"
  start-yarn.sh || true
fi

# 等 8020 真正监听：只看到 "Starting namenodes" 不代表起得来，NN 会因为
# 元数据/磁盘问题立刻退出，调用方只会看到 ECONNREFUSED
for _ in $(seq 1 30); do
  ss -lnt 2>/dev/null | grep -q ':8020 ' && break
  sleep 1
done
if ! ss -lnt 2>/dev/null | grep -q ':8020 '; then
  echo "!! 8020 未监听，看最近的 namenode 日志："
  ls -t "$HADOOP_HOME"/logs/*namenode*.log 2>/dev/null | head -1 | xargs -r tail -20
  exit 1
fi

echo "---- 进程 ----"; jps
echo "---- HDFS ----"
# 刚起来的 NN 会先在安全模式里等 DataNode 上报（默认 ~30 秒），这期间写 HDFS 会失败
for _ in $(seq 1 45); do
  hdfs dfsadmin -safemode get 2>/dev/null | grep -q "OFF" && break
  sleep 2
done
hdfs dfsadmin -safemode get || true
hdfs dfsadmin -report 2>/dev/null | grep -E "Live datanodes|DFS Remaining|Missing blocks" || true
echo "---- 目录 ----"; hdfs dfs -ls /campus/ods 2>/dev/null | head -5 || true
