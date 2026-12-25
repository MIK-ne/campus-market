#!/usr/bin/env bash
# 采集侧一键常驻：ZooKeeper → Kafka → Maxwell → Flume(a1/a2/a3)
# 用法：bash bigdata/start-collect.sh
#
# 这一段是「业务库变更 → ODS 增量表」的采集侧。离线链路（etl/run_all.sh）不负责拉起它，
# 但第 3/9 步会去读它落的 /campus/ods/db/<表名>_inc/<日期>/，所以演示前先跑本脚本。
set -uo pipefail
source "$(dirname "$0")/env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"

ZK_HOME="${ZK_HOME:-/opt/module/zookeeper}"
KAFKA_HOME="${KAFKA_HOME:-/opt/module/kafka}"
TOPIC="${MAXWELL_KAFKA_TOPIC:-topic_db_campus2}"

port_open() { ss -lnt 2>/dev/null | grep -q ":$1 "; }

echo "=== 1/4 ZooKeeper ==="
if port_open 2181; then
  echo "  2181 已在监听，跳过"
else
  "$ZK_HOME/bin/zkServer.sh" start || { echo "!! ZooKeeper 启动失败，看 $ZK_HOME/logs"; exit 1; }
  for _ in $(seq 1 20); do port_open 2181 && break; sleep 1; done
  port_open 2181 || { echo "!! 2181 未监听"; exit 1; }
fi

echo "=== 2/4 Kafka ==="
if port_open 9092; then
  echo "  9092 已在监听，跳过"
else
  "$KAFKA_HOME/bin/kafka-server-start.sh" -daemon "$KAFKA_HOME/config/server.properties" \
    || { echo "!! Kafka 启动失败，看 $KAFKA_HOME/logs"; exit 1; }
  for _ in $(seq 1 30); do port_open 9092 && break; sleep 1; done
  port_open 9092 || { echo "!! 9092 未监听"; exit 1; }
fi
"$KAFKA_HOME/bin/kafka-topics.sh" --bootstrap-server hadoop102:9092 --list 2>/dev/null | grep -qx "$TOPIC" \
  || "$KAFKA_HOME/bin/kafka-topics.sh" --bootstrap-server hadoop102:9092 \
       --create --topic "$TOPIC" --partitions 1 --replication-factor 1
echo "  topic: $TOPIC"

echo "=== 3/4 Maxwell（全库 binlog → $TOPIC） ==="
bash "$HERE/start-maxwell.sh"

echo "=== 4/4 Flume（a1/a2/a3） ==="
bash "$HERE/start-flume.sh"

echo "---- 进程 ----"
jps | grep -E "QuorumPeerMain|Kafka|Maxwell|Flume" || true
echo "验证：往业务库改一行，等 15 秒后 hdfs dfs -ls /campus/ods/db/t_shop_order_inc/$(date +%F)"
