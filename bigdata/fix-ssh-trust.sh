#!/usr/bin/env bash
# 重建 root 到集群各节点的免密登录。
# 什么时候要用：虚拟机做过快照还原 / 重装 / 换机器后，/root/.ssh 里只剩 known_hosts，
# start-dfs.sh 会报 "Permission denied (publickey,...)"，103/104 的 DataNode 起不来。
# 在 hadoop102 上执行；每台会提示输入一次 root 口令。
set -euo pipefail
source "$(dirname "$0")/env.sh"

WORKERS=$(grep -vE '^\s*(#|$)' "$HADOOP_HOME/etc/hadoop/workers")

if [ ! -f /root/.ssh/id_rsa ]; then
  echo "[key] 生成 /root/.ssh/id_rsa"
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  ssh-keygen -t rsa -b 2048 -N '' -f /root/.ssh/id_rsa
fi

for h in $WORKERS; do
  if ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=4 "$h" true 2>/dev/null; then
    echo "[ok] $h 已经免密"
    continue
  fi
  echo "[copy] $h 需要输入 root 口令"
  ssh-copy-id -o StrictHostKeyChecking=no "root@$h"
done

echo "---- 校验 ----"
for h in $WORKERS; do
  printf '%-10s ' "$h"
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=4 "$h" hostname || echo "FAIL"
done

echo "下一步：bash $(dirname "$0")/start-cluster.sh"
