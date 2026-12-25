#!/usr/bin/env bash
# 第 1 步：DataX 全量把业务库同步到 HDFS
#
# mysqlreader -> hdfswriter，且目标路径必须提前存在（否则 HdfsWriter-02 报错）。
# 本项目的业务库在 Windows 本机（后端服务所在机器），不在这三台虚机上，
# 所以 jdbcUrl 用 CAMPUS_SRC_HOST 指向宿主机。
#
# 口令两条规矩（和 datax/run_export_all.sh 保持一致）：
#   1) 不进命令行：-p"-DmysqlPassword=xxx" 会出现在 ps -ef 里，任何登录用户都能看见。
#      这里先把占位符渲染进 0600 的临时作业文件，datax 只看到文件名。
#   2) 不写死：CAMPUS_DEMO=0 时必须显式给 CAMPUS_SRC_PASSWORD，缺了就停，
#      不能拿演示口令 123456 去连生产库。
#
# 用法：
#   bash 1_mysql_to_hdfs_full.sh                 # 取今天
#   bash 1_mysql_to_hdfs_full.sh 2026-12-13      # 指定业务日期
set -euo pipefail
source "$(dirname "$0")/../env.sh"

DT="${1:-$(date +%F)}"
SRC_HOST="${CAMPUS_SRC_HOST:-192.168.10.1}"
SRC_USER="${CAMPUS_SRC_USER:-root}"
SRC_PWD="${CAMPUS_SRC_PASSWORD:-}"
DATAX_HOME="${DATAX_HOME:-/opt/module/datax}"
JOB_DIR="$BD_HOME/datax"

if [ -z "$SRC_PWD" ]; then
  if [ "$CAMPUS_DEMO" = "1" ]; then
    SRC_PWD="123456"
    echo "[warn] CAMPUS_DEMO=1：CAMPUS_SRC_PASSWORD 未设置，回退演示口令 123456（真实部署请设 CAMPUS_DEMO=0）" >&2
  else
    echo "[fatal] CAMPUS_DEMO=0 但未设置 CAMPUS_SRC_PASSWORD，已停止" >&2
    exit 1
  fi
fi

log(){ echo -e "\n\033[32m[datax]\033[0m $*"; }

# 口令/主机渲染进临时作业文件：目录 0700、文件 0600，跑完即删
TMP=$(mktemp -d /tmp/datax_sync.XXXXXX) || exit 1
chmod 700 "$TMP"
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT

_json_esc(){ printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
_sed_esc(){ printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
_val(){ _sed_esc "$(_json_esc "$1")"; }

# DataX 落盘是 <fileName>__<uuid>，Hive 能读但目录里不整洁，统一改回 <name>
rename_one() {
  local dir="$1" name="$2" f
  f=$(hdfs dfs -ls "$dir" | tail -n +2 | awk '{print $NF}' | head -1)
  [ -n "${f:-}" ] || return 0
  case "$f" in
    *__*) hdfs dfs -mv "$f" "$dir/$name" >/dev/null 2>&1 || true ;;
  esac
}

sync_partitioned() {
  local t="$1" job="$TMP/job_$t.json"
  log "全量同步 $t -> $ODS_ROOT/$t/dt=$DT"
  [ -f "$JOB_DIR/job_$t.json" ] || { echo "缺作业模板 $JOB_DIR/job_$t.json" >&2; exit 1; }
  sed -e "s|\${dt}|$(_val "$DT")|g" \
      -e "s|\${mysqlHost}|$(_val "$SRC_HOST")|g" \
      -e "s|\${mysqlUser}|$(_val "$SRC_USER")|g" \
      -e "s|\${mysqlPassword}|$(_val "$SRC_PWD")|g" "$JOB_DIR/job_$t.json" > "$job"
  chmod 600 "$job"
  hdfs dfs -rm -r -skipTrash "$ODS_ROOT/$t/dt=$DT" >/dev/null 2>&1 || true
  hdfs dfs -mkdir -p "$ODS_ROOT/$t/dt=$DT"
  python2 "$DATAX_HOME/bin/datax.py" "$job" > /tmp/datax_$t.log 2>&1 \
    || { tail -20 /tmp/datax_$t.log; exit 1; }
  rename_one "$ODS_ROOT/$t/dt=$DT" "$t.tsv"
  grep -E "Total [0-9]+ records" /tmp/datax_$t.log | tail -1
}

# 商品与类目是每日全量（01a_ods_full.sql 读它们），每天都要导。
# 订单/退款/留言/收藏/用户是增量表，日常由 Maxwell 走 binlog；
# 只有首日要给 00_ods_bootstrap.sql 准备历史时才加 --with-history 一起导。
TABLES="goods catalog"
if [ "${2:-}" = "--with-history" ]; then
  TABLES="goods catalog order user comment favorite refund"
fi
for t in $TABLES; do
  sync_partitioned "$t"
done

log "完成，HDFS 现状："
for t in $TABLES; do
  hdfs dfs -du -h "$ODS_ROOT/$t/dt=$DT" 2>/dev/null || true
done
