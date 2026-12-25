#!/usr/bin/env bash
# 停掉采集侧：Flume → Maxwell（Kafka / ZooKeeper 一般保持运行，不停）
set -uo pipefail
pkill -f "flume-ng agent" 2>/dev/null && echo "已停 Flume" || echo "没有在跑的 Flume"
bash "$(dirname "$0")/start-maxwell.sh" stop
