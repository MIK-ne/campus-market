#!/usr/bin/env bash
# 一键跑完整条离线数仓链路
#
#   业务库 --Maxwell(全库binlog)--> Kafka --Flume agent3--> HDFS ODS 增量表
#   埋点日志 --Flume taildir--> Kafka --Flume agent2--> HDFS ODS(event)
#   HDFS ODS --Hive--> ODS/DIM(含拉链)/DWD/DWS/ADS --DataX--> MySQL(ads_*)
#
# 首日历史由 sql/00_ods_bootstrap.sql 一次性灌成 bootstrap-insert，日常不再跑全量导入。
#
# 用法：bash etl/run_all.sh 2026-12-16
#       SKIP_TRAFFIC=1 bash etl/run_all.sh 2026-12-16   # 没有埋点数据时跳过流量域
set -euo pipefail
BD="$(cd "$(dirname "$0")/.." && pwd)"
source "$BD/env.sh"
DT=${1:-$(date +%F)}
HIVE="hive --hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local"

echo "=========== 1/8 业务增量（Maxwell 全库 → Kafka → Flume a3 → ODS 增量表） ==========="
# 固定跑：采集侧没起时 6_run_cdc.sh 自己会说明「当天 6 张表都没有落盘目录」并返回 0，
# 此后的 DWD 就是纯全量快照口径。采集侧起来以后无需改这里。
bash "$BD/etl/6_run_cdc.sh" "$DT"

echo "=========== 2/8 全量维度表（DataX：商品、类目 → ODS 全量分区） ==========="
# 商品与类目不是增量表，每天整表抽一次，落成 ods_goods_full / ods_catelog_full
# 的当日分区，供 02_dim 直接读取。
bash "$BD/etl/1_mysql_to_hdfs_full.sh" "$DT"

echo "=========== 3/8 Hive 分层计算（ODS/DIM/DWD/DWS/ADS，DWD 之后接 09b 增量合并） ==========="
bash "$BD/etl/3_run_hive.sh" "$DT"

if [ "${SKIP_TRAFFIC:-0}" != "1" ] && hdfs dfs -test -d "/campus/ods/event/page/dt=$DT" 2>/dev/null; then
  echo "=========== 4/8 流量域（近 30 日滚动：DWD → DWS → ADS） ==========="
  bash "$BD/etl/5_run_traffic.sh" "$DT"
else
  echo "=========== 4/8 跳过流量域（/campus/ods/event/page/dt=$DT 不存在） ==========="
  # 显式导出：第 8 步的 DataX 回流据此把 7 个流量作业按「允许 0 行」放行；
  # 不回传时 5 个作业读到 0 行会被判 FAILED，整条链路变红。
  export SKIP_TRAFFIC=1
fi

mkdir -p "$BD/logs"

echo "=========== 5/8 大屏 ADS（13 张专用指标表） ==========="
$HIVE --hivevar dt="$DT" -f "$BD/sql/16_dashboard_ads.sql"

echo "=========== 6/8 数据质量校验 · 表级（12 条六性规则 → ads_dq_rule_result） ==========="
# 质检是硬门槛，不能用 `| grep ... || true` 把 hive 报错吞掉：
#   脚本本身跑挂        → 立即退出
#   有规则 FAIL         → 立即退出，除非显式 DQ_BLOCK=0（那时只告警）
DQ_LOG="$BD/logs/dq_check_$DT.log"
RC=0
$HIVE --hivevar dt="$DT" -f "$BD/sql/08_dq_check.sql" >"$DQ_LOG" 2>&1 || RC=$?
grep -E "PASS|WARN|FAIL|Time taken" "$DQ_LOG" | tail -20 || true
# 注意：脚本开了 set -o pipefail，一旦某类结论行一条都没有（例如 12 条全 PASS 时
# 没有 FAIL 行），grep 返回 1 会让整条赋值失败、脚本被 set -e 静默打断。
# 所以两处 grep 都补 `|| true`，计数交给 awk 兜底成 0。
DQ_PASS=$(grep -E '^PASS[[:space:]]+[0-9]+' "$DQ_LOG" | awk '{s+=$2} END{print s+0}' || true)
DQ_FAIL=$(grep -E '^FAIL[[:space:]]+[0-9]+' "$DQ_LOG" | awk '{s+=$2} END{print s+0}' || true)
DQ_WARN=$(grep -E '^WARN[[:space:]]+[0-9]+' "$DQ_LOG" | awk '{s+=$2} END{print s+0}' || true)
if [ "$RC" -ne 0 ]; then
  echo ""
  echo "!! 质检脚本执行失败（hive exit=$RC），完整日志：$DQ_LOG"
  echo "!! 没有质检结论就不该产出报表，链路在此中断。"
  exit 1
fi
if [ "${DQ_FAIL:-0}" -gt 0 ]; then
  echo ""
  echo "!! 数据质量未通过：FAIL ${DQ_FAIL} 条 / PASS ${DQ_PASS} 条"
  echo "!! 明细（规则号 / 说明 / 异常行数）："
  grep -E '^FAIL' "$DQ_LOG" | sed 's/^/     /' || true
  if [ "${DQ_BLOCK:-1}" = "1" ]; then
    echo "!! 已阻断后续导出。确认这批数据可以发布，再加 DQ_BLOCK=0 重跑。"
    exit 1
  fi
  echo "!! DQ_BLOCK=0：仅告警，继续往下跑（导出的报表会带着这份数据问题）"
fi
# WARN 不阻断（多半是「当天没数据可查」或「前端新页面没登记」），但必须在控制台点名，
# 否则看日志的人会以为「12 条全 PASS」，实际有几条根本没查成。
if [ "${DQ_WARN:-0}" -gt 0 ]; then
  echo "!! 质检告警 ${DQ_WARN} 条（不阻断导出）："
  grep -E '^WARN' "$DQ_LOG" | sed 's/^/     /' || true
fi

echo "=========== 7/8 数据质量校验 · 日级（4 条规则 × 30 天 → ads_dq_rule_daily） ==========="
# 日级是 30 天趋势，历史某一两天 FAIL 属于事实记录，不该阻断今天；但必须在控制台点名。
DQD_LOG="$BD/logs/dq_daily_$DT.log"
RC=0
$HIVE -f "$BD/sql/08b_dq_daily.sql" >"$DQD_LOG" 2>&1 || RC=$?
grep -E "^20|Time taken" "$DQD_LOG" | tail -8 || true
if [ "$RC" -ne 0 ]; then
  echo "!! 日级质检执行失败（hive exit=$RC），见 $DQD_LOG"
else
  BAD_DAYS=$(grep -E "^20[0-9]{2}-[0-9]{2}-[0-9]{2}" "$DQD_LOG" \
             | awk -F'\t' '$3+0 < $2+0 {n++} END{print n+0}' || true)
  if [ "${BAD_DAYS:-0}" -gt 0 ]; then
    echo "!! 日级质检：近 30 天里有 ${BAD_DAYS} 天存在未通过规则（历史记录，不阻断当天）"
    grep -E "^20[0-9]{2}-[0-9]{2}-[0-9]{2}" "$DQD_LOG" \
      | awk -F'\t' '$3+0 < $2+0 {printf "     %s  规则 %s 条 / 通过 %s 条 / 异常 %s 行\n",$1,$2,$3,$4}' || true
  fi
fi

echo "=========== 8/8 报表数据导出到 MySQL（DataX，26 张表） ==========="
# 全项目只有这一条回流链路（hive -S + LOAD DATA 的方式不在项目里），
# 报表库建表在 db/dw_ddl.sql、dt 可空迁移在 db/migrate_dw_dt_null.sql。
bash "$BD/datax/run_export_all.sh" "$DT"

echo "全部完成：dt=$DT"
echo "最后一步别忘：Windows 本机 python bigdata/etl/9b_pull_hive_ads.py 把结果拉到本机 MySQL"
echo "（或者直接在 Windows 上跑一条命令：python bigdata/etl/run_all.py $DT —— 它会把"
echo "  虚拟机这半段跑完再自动拉回本机，不用记这一步）"
