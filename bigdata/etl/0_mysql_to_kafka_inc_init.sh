#!/usr/bin/env bash
# 首日全量初始化：把业务库整表当成 insert 事件灌进 Kafka，补齐“历史基线”
#
# 用法：bash etl/0_mysql_to_kafka_inc_init.sh                 # 六张业务表全量
#       bash etl/0_mysql_to_kafka_inc_init.sh t_shop_order   # 只灌订单
#
# 顺序（顺序错了会丢事件或重复）：
#   1) 停 Maxwell：初始化期间不能有第二个消费者动 binlog 断点
#   2) 清 Maxwell 元数据库的断点表（bootstrap / positions / columns / heartbeats）
#   3) 从业务库整表导出 maxwell 风格 insert JSON
#   4) 灌 Kafka topic_db_campus2
#   5) 起 Maxwell（从当前 binlog 位点继续）
#
# 注意：初始化只灌一遍，Flume a3 落盘后 ODS 增量表按 dt 分区，重复执行同一天会重复计数；
#       重跑前先删掉当天 HDFS 目录：hdfs dfs -rm -r -skipTrash /campus/ods/db/t_shop_order_inc/<日期>
set -euo pipefail
BD="$(cd "$(dirname "$0")/.." && pwd)"
source "$BD/env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"

PY="${PY_BIN:-/home/atguigu/miniconda3/bin/python}"
KAFKA_HOME="${KAFKA_HOME:-/opt/module/kafka}"
TOPIC="${MAXWELL_KAFKA_TOPIC:-topic_db_campus2}"
BOOT=192.168.10.102:9092
# 初始化读的是 102 本机的业务库副本；要读 Windows 宿主库就覆盖 MYSQL_INIT_HOST
INIT_HOST="${MYSQL_INIT_HOST:-127.0.0.1}"
INIT_PORT="${MYSQL_INIT_PORT:-3306}"
INIT_USER="${MYSQL_INIT_USER:-root}"
INIT_PASS="${MYSQL_INIT_PASSWORD:-000000}"
INIT_DB="${MYSQL_INIT_DB:-campus_market}"

TABLES=("$@")
if [ ${#TABLES[@]} -eq 0 ]; then
  TABLES=(t_shop_order t_shop_refund t_shop_comment t_shop_favorite t_shop_goods t_shop_user)
fi

echo "=== 1/5 停 Maxwell ==="
bash "$BD/start-maxwell.sh" stop || true

echo "=== 2/5 清 Maxwell 断点表 ==="
mysql -h"$INIT_HOST" -P"$INIT_PORT" -u"$INIT_USER" -p"$INIT_PASS" -e "
  DELETE FROM maxwell.bootstrap;
  DELETE FROM maxwell.positions;
  DELETE FROM maxwell.columns;
  DELETE FROM maxwell.heartbeats;" 2>/dev/null || echo "  （maxwell 库还没建过，跳过错点清理）"

OUT="/tmp/campus_init_$(date +%Y%m%d_%H%M%S).jsonl"
echo "=== 3/5 导出全量事件 -> $OUT ==="
"$PY" "$HERE/mysql_to_kafka_inc_init.py" \
  --host "$INIT_HOST" --port "$INIT_PORT" --user "$INIT_USER" --password "$INIT_PASS" \
  --db "$INIT_DB" --out "$OUT" --tables "${TABLES[@]}"

echo "=== 4/5 灌 Kafka（$TOPIC） ==="
"$KAFKA_HOME/bin/kafka-console-producer.sh" --bootstrap-server "$BOOT" --topic "$TOPIC" < "$OUT"
echo "  已写入 $(wc -l < "$OUT") 条"

echo "=== 5/5 起 Maxwell ==="
bash "$BD/start-maxwell.sh"

echo "=== 完成：等 Flume a3 落盘后执行 6_run_cdc.sh <日期> ==="
echo "  验证：hdfs dfs -ls /campus/ods/db/t_shop_order_inc/$(date +%F)"
