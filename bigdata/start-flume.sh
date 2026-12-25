#!/usr/bin/env bash
# 启动日志采集两个 agent + 业务增量 agent3（各自独立会话，退出 SSH 不被带走）
# agent1: Taildir(page/start) -> Kafka topic_log_campus
# agent2: Kafka topic_log_campus -> HDFS /campus/ods/event/{page,start}/dt=YYYY-MM-DD
# agent3: Kafka topic_db_campus2 -> HDFS /campus/ods/db/<表名>_inc/<日期>（Maxwell 全库增量）
# 三个 agent 都是常驻：a3 没有数据时只是空转，不影响别的 agent。
set -u
FLUME_HOME=/opt/module/flume
CONF_DIR=/opt/module/campus/bigdata/conf/flume
LOGDIR=/home/atguigu/flume-logs
mkdir -p "$LOGDIR"

PATTERN="org.apache.flume.node.Application"

if [ "${1:-start}" = "stop" ]; then
  if pkill -f "$PATTERN" 2>/dev/null; then
    sleep 3
    echo "已停止 Flume（剩余 $(pgrep -fc "$PATTERN" || echo 0) 个）"
  else
    echo "没有在跑的 Flume"
  fi
  exit 0
fi

# 每次启动前先清空旧进程：脚本本身不记 pid，重复执行会叠出多套 agent，
# 同一 topic 被多套消费端重复拉取，落盘就是重复数据。
RUNNING=$(pgrep -fc "$PATTERN" || true)
if [ "${RUNNING:-0}" -gt 0 ]; then
  echo "已有 $RUNNING 个 Flume agent 在跑，先停再起"
  pkill -f "$PATTERN" 2>/dev/null || true
  sleep 5
fi

# flume-ng 脚本自带 -Xmx20m，不改就 OOM；消费端给 1G，采集端 384M
start_one() {
  local name="$1" conf="$2" heap="$3"
  export JAVA_OPTS="-Xms256m -Xmx${heap}m -Dcom.sun.management.jmxremote"
  cd "$FLUME_HOME" || exit 1
  setsid nohup bin/flume-ng agent -n "$name" -c conf -f "$conf" \
    -Dflume.root.logger=INFO,LOGFILE \
    > "$LOGDIR/$name.log" 2>&1 < /dev/null &
  echo "launched $name heap=${heap}m pid=$!"
}

start_one a2 "$CONF_DIR/agent2_kafka2hdfs.conf" 1024
sleep 12
start_one a1 "$CONF_DIR/agent1_taildir2kafka.conf" 384
sleep 5
start_one a3 "$CONF_DIR/agent3_kafka2hdfs.conf" 768
sleep 5
ps -ef | grep "[f]lume-ng agent" | grep -v grep | awk '{print "pid", $2}'
exit 0
