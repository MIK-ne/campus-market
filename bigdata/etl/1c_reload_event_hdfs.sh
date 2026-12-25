#!/usr/bin/env bash
# 第 1c 步：把 1b 导出的 JSON 日志投喂给 Flume 采集端（不直接 put HDFS）。
#
# 为什么走投喂：page / start 的落盘由 agent1（Taildir -> Kafka）和
# agent2（Kafka -> HDFS）负责，分区取拦截器写的 dt header。这里再 put 一份
# 会和 Flume 的 log.*.log.gz 在同分区并存，外部表读两遍，PV 翻倍。
#
# 做法：在 flume-data 下按 <kind>.<dt>.log 建软链，指向 1b 的输出文件。
# Taildir 的 filegroup 是 page..*.log / start..*.log，软链名正好命中；
# 目标文件必须真实存在，否则 Taildir 起不来。
#
# 认两种目录布局，kind 取文件名、dt 取所在目录（可带 dt= 前缀）：
#   <out>/<dt>/page.log、<out>/<dt>/start.log          ← 1b_export_event.py --out 的输出
#   <out>/<kind>/dt=<dt>/<kind>.log                    ← 手工整理的布局
# 目录里没有 *.log、或全部被跳过时退出码非 0，不允许静默「处理 0 个分区」成功。
#
# 用法：
#   bash etl/1c_reload_event_hdfs.sh ./data/ev30
#   bash etl/1c_reload_event_hdfs.sh ./data/ev30 --dry-run   # 只打印将要做什么
set -euo pipefail
source "$(dirname "$0")/../env.sh"

SRC=${1:-}
DRY=${2:-}
STAGE=${CAMPUS_FLUME_DATA:-/opt/module/campus/flume-data}
if [ -z "$SRC" ] || [ ! -d "$SRC" ]; then
  echo "用法: bash etl/1c_reload_event_hdfs.sh <1b 导出的目录> [--dry-run]" >&2
  exit 2
fi

run() {
  if [ "$DRY" = "--dry-run" ]; then
    echo "[dry-run] $*"
  else
    eval "$@"
  fi
}

mapfile -t logs < <(find "$SRC" -type f -name '*.log' | sort)
if [ "${#logs[@]}" -eq 0 ]; then
  echo "[ FAIL ] $SRC 下没有 *.log。1b_export_event.py 的输出是" >&2
  echo "         <out>/<dt>/page.log、<out>/<dt>/start.log，请确认 --out 指向的目录" >&2
  exit 3
fi

run "mkdir -p '$STAGE'"
total=0
for f in "${logs[@]}"; do
  kind=$(basename "$f" .log)
  case "$kind" in page|start) ;; *) echo "[ SKIP ] $f（不是 page/start）"; continue ;; esac
  dt=$(basename "$(dirname "$f")")
  dt=${dt#dt=}
  case "$dt" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) echo "[ SKIP ] $f（目录名 $dt 不是 yyyy-MM-dd）"; continue ;;
  esac
  link="$STAGE/$kind.$dt.log"
  run "ln -sfn '$f' '$link'"
  echo "[ LINK ] $kind dt=$dt -> $link"
  total=$((total + 1))
done

if [ "$total" -eq 0 ]; then
  echo "[ FAIL ] 没有可投喂的 page/start 日志（见上面的 SKIP 原因）" >&2
  exit 4
fi

echo "已投喂 $total 个文件到 $STAGE"
echo "Flume 的 agent1 读这些软链，agent2 按事件里的 dt 落 /campus/ods/event/{page,start}/dt=..."
echo "改动后要让 Taildir 重新扫一遍：删 flume-data/taildir_position_v2.json 再重启 agent1。"
