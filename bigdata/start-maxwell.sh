#!/usr/bin/env bash
# 启动 Maxwell —— CDC 的前半段（业务库全库 binlog → Kafka topic_db_campus2）
#
#   业务库 campus_market.* --binlog--> Maxwell --Kafka--> Flume a3 --HDFS--> ODS 增量表
#   --09b / 09c 解析并合并--> DWD 当日分区
#
# 用法：
#   bash bigdata/start-maxwell.sh          # 启动（已在跑则只提示）
#   bash bigdata/start-maxwell.sh stop     # 停止
#
# 前置条件（缺一个就起不来，脚本会直接报出来）：
#   1. MAXWELL_HOME 下有 maxwell-*.jar（默认 /opt/module/maxwell，可用 env.sh 覆盖）
#   2. MAXWELL_JAVA_HOME 是 JDK 11（Maxwell 1.48 的 class 版本 55，JDK 8 起不来）
#   3. 业务库开了 binlog 且格式为 ROW：SHOW VARIABLES LIKE 'log_bin' / 'binlog_format'
#   4. 采集账号有 REPLICATION SLAVE / REPLICATION CLIENT 权限（默认账号 maxwell），
#      并且能建元数据库 maxwell（Maxwell 首次启动要建表）
#   日链第 3/9 步固定跑增量段，Maxwell 与 Flume a3 需要常驻。
set -euo pipefail
BD="$(cd "$(dirname "$0")" && pwd)"
source "$BD/env.sh"

TPL="$BD/conf/maxwell.properties"
LOG_DIR="${MAXWELL_LOG_DIR:-$HOME/maxwell-logs}"
mkdir -p "$LOG_DIR"

# jar 的位置随解包方式不同：官方 tar 包解出来在 lib/ 下，手工挪过的在根目录，
# 两处都找，避免「明明装了却报没有 maxwell-*.jar」。
find_jar() {
  local j
  for j in "$MAXWELL_HOME"/maxwell-*.jar "$MAXWELL_HOME"/lib/maxwell-*.jar; do
    [ -f "$j" ] && { echo "$j"; return 0; }
  done
  return 1
}

if [ "${1:-start}" = "stop" ]; then
  if pkill -f "maxwell-.*\.jar|com\.zendesk\.maxwell\.Maxwell" 2>/dev/null; then
    echo "已停止 Maxwell"
  else
    echo "没有在跑的 Maxwell"
  fi
  exit 0
fi

if pgrep -f "maxwell-.*\.jar|com\.zendesk\.maxwell\.Maxwell" >/dev/null 2>&1; then
  echo "Maxwell 已在运行（pid $(pgrep -f 'maxwell-.*\.jar|com\.zendesk\.maxwell\.Maxwell' | tr '\n' ' ')）；先 bash $0 stop"
  exit 0
fi

[ -f "$TPL" ] || { echo "缺少配置模板 $TPL"; exit 1; }
[ -d "$MAXWELL_HOME" ] || {
  echo "找不到 MAXWELL_HOME=$MAXWELL_HOME"
  echo "  装好 Maxwell 后 export MAXWELL_HOME=/opt/module/maxwell，或在 env.sh 里写死"
  exit 1
}
JAR=$(find_jar) || { echo "$MAXWELL_HOME 下（含 lib/）没有 maxwell-*.jar"; exit 1; }

# 口令不落盘：模板里是 __PASSWORD__ 占位，这里替换成 600 权限的临时配置，启动完即删
TMP=$(mktemp "${TMPDIR:-/tmp}/maxwell.XXXXXX.properties")
chmod 600 "$TMP"
trap 'rm -f "$TMP"' EXIT
sed -e "s|__HOST__|${MAXWELL_HOST}|g" \
    -e "s|__PORT__|${MYSQL_PORT}|g" \
    -e "s|__USER__|${MAXWELL_USER}|g" \
    -e "s|__PASSWORD__|${MAXWELL_PASSWORD}|g" \
    -e "s|__DB__|${MYSQL_DB}|g" \
    -e "s|__TOPIC__|${MAXWELL_KAFKA_TOPIC}|g" \
    -e "s|__INIT_POS__|${MAXWELL_INIT_POS:-}|g" \
    "$TPL" > "$TMP"
# 没给位点就把空行删掉，留给 Maxwell 自己定位；留着空的 init_position= 它会当成位点解析失败。
sed -i '/^init_position=$/d' "$TMP"

echo "启动 Maxwell"
echo "  jar     $JAR"
echo "  java    ${MAXWELL_JAVA_HOME}/bin/java（Maxwell 1.48 需要 Java 11）"
echo "  源库    ${MAXWELL_USER}@${MAXWELL_HOST}:${MYSQL_PORT}/${MYSQL_DB}（全库 ${MYSQL_DB}.*）"
echo "  目标    Kafka topic_db_campus2 = ${MAXWELL_KAFKA_TOPIC}"

# bin/maxwell 用 $JAVA_HOME/bin/java 启动，给它一个 JDK 11 的 JAVA_HOME（只在本脚本进程内生效）
if [ -x "${MAXWELL_JAVA_HOME}/bin/java" ]; then
  export JAVA_HOME="$MAXWELL_JAVA_HOME"
else
  echo "找不到 MAXWELL_JAVA_HOME=${MAXWELL_JAVA_HOME}，Maxwell 1.48 在 JDK 8 上会报 UnsupportedClassVersionError"
  exit 1
fi

# 官方包里的 maxwell-*.jar 是普通依赖 jar，没有 Main-Class（java -jar 会报「没有主清单属性」），
# 入口是 bin/maxwell 里那条 com.zendesk.maxwell.Maxwell 的 classpath 启动；
# 只有把 jar 重新打成 fat jar 的环境才能直接 -jar。两种都支持，优先用官方启动脚本。
if [ -x "$MAXWELL_HOME/bin/maxwell" ]; then
  echo "  启动方式 $MAXWELL_HOME/bin/maxwell（classpath 启动）"
  MAXWELL_OPTS="${MAXWELL_OPTS:--Xms512m -Xmx1g}" \
  setsid nohup "$MAXWELL_HOME/bin/maxwell" --config "$TMP" \
    > "$LOG_DIR/maxwell.out" 2>&1 < /dev/null &
else
  echo "  启动方式 java -jar（fat jar）"
  setsid nohup "$JAVA_HOME/bin/java" -Xms512m -Xmx1g -Dfile.encoding=UTF-8 -jar "$JAR" --config "$TMP" \
    > "$LOG_DIR/maxwell.out" 2>&1 < /dev/null &
fi
PID=$!
sleep 8
if kill -0 "$PID" 2>/dev/null; then
  echo "已启动 pid=$PID，日志 $LOG_DIR/maxwell.out"
  echo "下一步：bash bigdata/start-flume.sh   # a3 也起起来（常驻）"
  echo "验证：kafka-console-consumer.sh --bootstrap-server hadoop102:9092 \\"
  echo "        --topic ${MAXWELL_KAFKA_TOPIC} --max-messages 1"
else
  echo "启动失败，日志尾部："
  tail -20 "$LOG_DIR/maxwell.out" || true
  echo "常见原因：binlog 不是 ROW、账号缺 REPLICATION 权限、host/port 连不上 Windows 宿主。"
  exit 1
fi

