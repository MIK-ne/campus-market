#!/usr/bin/env bash
# 流量域：解析 HDFS 上的埋点日志，算出「最近 30 天滚动」的 ODS → DWD → DWS → ADS。
#
# 用法：bash etl/5_run_traffic.sh 2026-12-13      # 截止日 12-13，窗口自动取 11-14~12-13
#       WINDOW=7 bash etl/5_run_traffic.sh 2026-12-13
#
# 窗口一次跑完，不是一天一跑：13 号脚本用动态分区一次 MR 写满窗口内所有 dt，
# 15 号再出滚动汇总。单日版（06/07）只写一个分区，补 30 天要循环 30 次，
# 且 ADS 的「近 30 日」SQL 在只有一个分区时会退化成单日。30 天 5.2 万行本地 MR 约 20~40 秒。
#
# 单日版 06/07/10/11/12 仍保留在 sql/ 下，日常调度不再调用。
set -euo pipefail
source "$(dirname "$0")/../env.sh"

DT=${1:-$(date +%F)}
WINDOW=${WINDOW:-30}
FROM_DT=$(date -d "$DT -$((WINDOW-1)) days" +%F)
SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"

FILTER='^WARN|SLF4J|log4j|Hive Session|^Found |^OK$|MapReduce|HDFS Read|HDFS Write|Total MapReduce|^Stage-|Number of reduce|In order to|Job running|Ended Job|Query ID|Launching Job|Total jobs|No Stats|Execution completed|MapredLocal'

# 虚拟机默认 hive.execution.engine=spark，而 ResourceManager 在 103。
# 流量数据量小，本地 MR 更稳，103 没开机也能跑。想用 spark 就 HIVE_ENGINE=spark。
HIVE_ENGINE="${HIVE_ENGINE:-mr}"
EXTRA=""
if [ "$HIVE_ENGINE" = "mr" ]; then
  EXTRA="--hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local"
fi

LOG_DIR="$(dirname "$0")/../logs"
mkdir -p "$LOG_DIR"

echo "=== 流量域窗口：$FROM_DT ~ $DT（$WINDOW 天） ==="
# 先过一遍建表：单独跑这个脚本（不跑日链）时，13/14 已经不再建表，
# 这里不补一次的话，新机器上直接 10001。幂等，重复跑无副作用。
hive $EXTRA -f "$SQL_DIR/00_traffic_ddl.sql" >/dev/null 2>&1 || {
  echo "!! 00_traffic_ddl.sql 建表失败，先看这一条：hive -f $SQL_DIR/00_traffic_ddl.sql"; exit 1; }

# 旧表结构对齐（这是「重建」而不是「补列」，原因见下）：
# * `CREATE EXTERNAL TABLE IF NOT EXISTS` 对已存在的表是空操作，缺列它不会补；
# * 但也不能用 `ALTER TABLE ... ADD COLUMNS (sid ...)`——Hive 把新列追加到**表末尾**，
#   而 13 号 INSERT 是按位置写的（mid 在第 1 列、sid 在第 2 列）。
#   补到末尾后 11 个值会整体错位一格，uid 里装 sid、page_id 里装 area……
#   这是静默写歪数据，比直接报错更危险。
# 所以判定标准是「第 2 列是不是 sid」：
#   表不存在        → 不动，交给上面刚跑的 00_traffic_ddl 建（全新环境正常路径）
#   第 2 列是 sid   → 不动
#   其它（缺列/错位）→ DROP 后按新 DDL 重建；该表由埋点日志全量重算，
#                     13 号随后会整窗回填，不丢口径。
_ensure_traffic_sid() {
  local cols second
  cols=$(hive $EXTRA -e "DESCRIBE campus_dwd.dwd_traffic_page_log_inc" 2>/dev/null \
    | awk 'NF>=2 && $1 !~ /^#/ && $1 != "col_name" && $1 != "dt" {print $1}')
  [ -z "$cols" ] && return 0                      # 表不存在或查不到，交给 DDL
  second=$(printf '%s\n' "$cols" | sed -n '2p')
  [ "$second" = "sid" ] && return 0               # 结构已经正确
  echo "--- dwd_traffic_page_log_inc 第 2 列是 '${second:-空}' 而非 sid，DROP 后按新 DDL 重建"
  hive $EXTRA -e "DROP TABLE IF EXISTS campus_dwd.dwd_traffic_page_log_inc" >/dev/null 2>&1 || return 1
  hive $EXTRA -f "$SQL_DIR/00_traffic_ddl.sql" >/dev/null 2>&1 || return 1
  return 0
}
_ensure_traffic_sid || {
  echo "!! 重建 dwd_traffic_page_log_inc 失败：hive -f $SQL_DIR/00_traffic_ddl.sql 看具体报错"; exit 1; }

for step in 13_backfill_traffic 14_backfill_device_start 15_traffic_ads_30d; do
  echo "--- $step"
  LOG="$LOG_DIR/${step}_${DT}.log"
  # 先把 hive 的输出整个落文件，再按需过滤显示：
  # 直接 `hive ... | grep -vE ... | grep -E ... || true` 会把报错一起过滤掉，失败等于静默跳过。
  if ! hive $EXTRA --hivevar from_dt="$FROM_DT" --hivevar to_dt="$DT" -f "$SQL_DIR/$step.sql" \
        > "$LOG" 2>&1; then
    echo "!! $step 执行失败，日志：$LOG"
    grep -vE "$FILTER" "$LOG" | tail -30
    exit 1
  fi
  grep -vE "$FILTER" "$LOG" \
    | grep -E "FAILED|Error while|^nd|^days|^pv|^uv|^sessions|page_pv|start_cnt|day_rows|path_rows" || true
done

# 17 号的两张导出表（ads_traffic_daily_30d / ads_traffic_start_1d）读的是 13/14 号回填完的
# dwd_traffic_page_log_inc / dws_traffic_session_1d / dws_traffic_start_1d，
# 所以必须等 15 号之后补跑一次：日链里它排在 3_run_hive.sh 末尾（4/9），
# 那时 dt=当天的分区还没回填，start 表会是 0 行、daily_30d 的 JOIN 少当天。
# 用同一套 hivevar 覆盖当天分区（INSERT OVERWRITE 幂等）；3_run_hive.sh 里那次保留，
# 保证单独跑日链 / SKIP_TRAFFIC=1 时导出表仍然存在。
LOG="$LOG_DIR/17_ads_export_tables_${DT}.log"
echo "--- 17_ads_export_tables（流量回填后重算导出表）"
if ! hive $EXTRA --hivevar dt="$DT" -f "$SQL_DIR/17_ads_export_tables.sql" > "$LOG" 2>&1; then
  echo "!! 17_ads_export_tables 执行失败，日志：$LOG"
  grep -vE "$FILTER" "$LOG" | tail -30
  exit 1
fi

echo "=== 流量结果（近 $WINDOW 日） ==="
# shellcheck disable=SC2086
hive $EXTRA -S -e "
SELECT 'PV', CAST(pv AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT'
UNION ALL SELECT 'UV', CAST(uv AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT'
UNION ALL SELECT '会话数', CAST(session_cnt AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT'
UNION ALL SELECT '跳出率%', CAST(jump_rate AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT'
UNION ALL SELECT '页每会话', CAST(pages_per_session AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT'
UNION ALL SELECT '页均停留s', CAST(avg_page_sec AS STRING) FROM campus_ads.ads_traffic_overview_nd WHERE dt='$DT';" 2>/dev/null
