#!/usr/bin/env bash
# 每日离线调度入口 —— crontab 就调这一个。
#
#   crontab -e
#   10 2 * * * bash /opt/module/campus/bigdata/etl/daily_dw.sh >> /opt/module/campus/logs/cron.log 2>&1
#
# 只做三件事：取日期、写日志、调 run_all.sh 并透传退出码。
# 全链路顺序、跳过规则、失败处理都在 run_all.sh 一处定义，crontab 看到的退出码就是真实结果。
set -uo pipefail

BD="$(cd "$(dirname "$0")/.." && pwd)"
DT=${1:-$(date -d 'yesterday' +%F)}
LOG_DIR=/opt/module/campus/logs
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/dw_$DT.log"

echo "" >>"$LOG"
echo "================ $(date '+%F %T')  daily_dw → run_all  dt=$DT ================" >>"$LOG"

bash "$BD/etl/run_all.sh" "$DT" >>"$LOG" 2>&1
RC=$?
if [ "$RC" -eq 0 ]; then
  echo "================ $(date '+%F %T')  daily_dw OK  dt=$DT ================" >>"$LOG"
else
  echo "================ $(date '+%F %T')  daily_dw FAILED rc=$RC  dt=$DT（见 $LOG） ================" >>"$LOG"
fi
exit "$RC"
