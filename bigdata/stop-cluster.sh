#!/usr/bin/env bash
# 停止 HDFS（可选 YARN）
set -uo pipefail
source "$(dirname "$0")/env.sh"
hdfs --daemon stop datanode  || true
hdfs --daemon stop namenode  || true
yarn --daemon stop nodemanager   2>/dev/null || true
yarn --daemon stop resourcemanager 2>/dev/null || true
sleep 2
jps
