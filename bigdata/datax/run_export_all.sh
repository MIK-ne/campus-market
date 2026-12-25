#!/bin/bash
# 26 张表回流 MySQL（DataX）—— 全项目唯一的一条回流链路
#   24 张 ADS 报表表 + 2 张质检表（ads_dq_rule_result 表级 12 条 / ads_dq_rule_daily_export 日级）
#   作业就是 export/job_*.json 全部，共 26 个
# 用法：bash datax/run_export_all.sh 2026-12-16
#
# 两条硬约定：
#   1) 密码不进命令行：-p"-Ddw_password=xxx" 会让密码出现在 ps -ef 里，
#      这里把占位符先替换进 /tmp 下的临时作业文件（chmod 600），datax 只看到文件名。
#   2) 0 行视为失败：truncate 成功 + 写入 0 行 = 报表被清空，这是最坏的结果。
#      读出/写入 0 行一律标 FAILED 并最终非 0 退出（确实应该空的表写进 EMPTY_OK）。
set -uo pipefail

# ---------- 路径全部相对脚本自身，不写死 /opt/module ----------
#   DATAX_HOME 优先取环境变量，缺省回退 /opt/module/datax（集群默认安装位置）
#   HERE / BD 由脚本自身位置推出来，作业目录、日志目录都跟着走，
#   换目录部署、打包机、Windows 本机跑 --selftest-sed 都不依赖固定路径
HERE="$(cd "$(dirname "$0")" && pwd)"
BD="$(cd "$HERE/.." && pwd)"
cd "$HERE" || exit 1

DATAX_HOME="${DATAX_HOME:-/opt/module/datax}"
DATAX_BIN="${DATAX_BIN:-$DATAX_HOME/bin/datax.py}"

# 单独手工调用时也读一次 env.sh：口令 / CAMPUS_DEMO 的口径只放在那里一处，
# 否则这个脚本要么自带一份默认值（两处打架），要么在演示机上直接报「未设置 DW_PASSWORD」。
if [ -f "$BD/env.sh" ]; then
  # shellcheck disable=SC1090
  . "$BD/env.sh"
fi

case "${1:-}" in
  --*) DT="${dt:-$(date +%F)}" ;;   # --selftest-sed / --dry-run 不要被当成日期
  *)   DT="${1:-${dt:-$(date +%F)}}" ;;
esac
DW_HOST="${DW_HOST:-127.0.0.1}"
DW_PORT="${DW_PORT:-3306}"
DW_USER="${DW_USER:-root}"
DW_DB="${DW_DB:-campus_market_dw}"
# 口令默认值只在演示模式给；CAMPUS_DEMO 默认 **0**（生产语义）。
# 演示环境由 bigdata/env.sh 显式 export CAMPUS_DEMO=1；这个脚本也可能被单独调用
# （check_release / 手工），所以自己也按 0 起步，不再假设「一定是演示」。
CAMPUS_DEMO="${CAMPUS_DEMO:-0}"
if [ -z "${DW_PASSWORD:-}" ]; then
  if [ "$CAMPUS_DEMO" = "1" ]; then
    DW_PASSWORD="000000"
    echo "[warn] CAMPUS_DEMO=1：DW_PASSWORD 未设置，回退演示口令 000000（真实部署请设 CAMPUS_DEMO=0 并显式给出密码）" >&2
  else
    echo "[fatal] 未设置 DW_PASSWORD（CAMPUS_DEMO=0）。演示环境可 export CAMPUS_DEMO=1 用演示口令。" >&2
    exit 1
  fi
fi

# 日志默认放项目内 logs/（.gitignore + 打包排除），可用 EXPORT_LOG 覆盖
LOG="${EXPORT_LOG:-$BD/logs/datax_export_$(date +%Y%m%d).log}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
FAIL=0
OK=0

# 两层转义，缺一不可：
#   1) JSON 转义：口令里一个 \ 或 " 直接让作业文件语法坏掉（\d 是非法转义）；
#   2) sed 转义：& 表示"整个匹配"、| 会截断 s|...|...| 表达式、\ 要写成 \\。
# 顺序是先 JSON 再 sed：先得到 JSON 里合法的字面量，再让它安全穿过 sed。
_json_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
_sed_esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
_val() { _sed_esc "$(_json_esc "$1")"; }

# ---------- 占位符转义自检（打包前检查会调它） ----------
# 目的：证明"口令含 & | \ " 时，渲染出来的作业文件仍是合法 JSON 且口令原样还原"。
# 用真实作业文件 + 真实转义函数，只往 /tmp 写一个临时文件，不碰数据库、不跑 DataX。
selftest_sed() {
  local job="export/job_ads_trade_overview_ext_1d.json"
  local nasty="${DW_PASSWORD:-selftest&p|w\"d}"
  local rc=0
  [ -f "$job" ] || { echo "  [FAIL] 找不到 $job"; return 1; }
  # 找不到解释器算失败，不跳过：这是 check_release 的第 8 组，SKIP 等于这一组永远绿。
  # 解释器按 python3 → python 探测，只有 python 的机器也能跑。
  local pybin="${PYTHON:-}"
  if [ -z "$pybin" ]; then
    for c in python3 python; do
      command -v "$c" >/dev/null 2>&1 && { pybin=$c; break; }
    done
  fi
  [ -n "$pybin" ] || { echo "  [FAIL] 没有 python3/python，转义自检无法执行（不允许跳过）"; return 1; }
  tmp=$(mktemp /tmp/selftest_esc.XXXXXX.json) || return 1
  sed -e "s|\${dt}|$(_val "2026-01-01")|g" \
      -e "s|\${dw_host}|$(_val "127.0.0.1")|g" \
      -e "s|\${dw_port}|$(_val "3306")|g" \
      -e "s|\${dw_user}|$(_val "root")|g" \
      -e "s|\${dw_password}|$(_val "$nasty")|g" "$job" > "$tmp"
  if "$pybin" - "$tmp" "$nasty" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    job = json.load(fh)
got = job["job"]["content"][0]["writer"]["parameter"]["password"]
sys.exit(0 if got == sys.argv[2] else 3)
PY
  then
    echo "  [ OK ] 转义自检通过（口令 & | \\ \\\" 原样还原）"
  else
    rc=1
    echo "  [FAIL] 转义自检失败：$tmp 不是合法 JSON 或口令被改写"
  fi
  [ "$rc" -eq 0 ] && rm -f "$tmp"
  return "$rc"
}
if [ "${1:-}" = "--selftest-sed" ]; then
  selftest_sed
  exit $?
fi

# 不装 DataX 也能看的预演：只打印会跑哪些作业、写到哪个库
if [ "${1:-}" = "--dry-run" ]; then
  echo "[dry-run] datax=$DATAX_BIN  target=jdbc:mysql://$DW_HOST:$DW_PORT/campus_market_dw  dt=$DT"
  n=0
  for f in export/job_*.json; do n=$((n + 1)); echo "  would export $(basename "$f")"; done
  echo "[dry-run] 共 $n 个作业，未执行"
  exit 0
fi

: >> "$LOG"
FAIL=0
OK=0

# 确实可能为空的作业（比如没有启动日志时的 traffic_start），其余 0 行一律算失败
# ads_user_retention_1d 统计的是留存：只有一天分区时，次日回访必然为 0，属于正常空表
EMPTY_OK="${EMPTY_OK:-job_ads_traffic_start_1d.json job_ads_traffic_device_top_1d.json job_ads_user_retention_1d.json}"
# SKIP_TRAFFIC=1 时流量域整段没跑，7 个流量作业都会读到 0 行（表被 truncate 后为空）。
# 只放行 start_1d / device_top_1d 两个不够：另外 5 个会把「按文档跳过流量域」判成 FAILED，
# 让第 8 步非 0 退出、daily_dw 记 FAILED。这里按同一个开关一起放行。
if [ "${SKIP_TRAFFIC:-0}" = "1" ]; then
  EMPTY_OK="$EMPTY_OK job_ads_traffic_daily_30d.json job_ads_traffic_channel_1d.json \
job_ads_traffic_page_top_1d.json job_ads_traffic_path_1d.json job_ads_traffic_overview_export_30d.json"
  echo "[info] SKIP_TRAFFIC=1：7 个流量作业按「允许 0 行」处理" | tee -a "$LOG"
fi

TMP=$(mktemp -d /tmp/datax_export.XXXXXX) || exit 1
chmod 700 "$TMP"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

echo "target: jdbc:mysql://$DW_HOST:$DW_PORT/campus_market_dw  user=$DW_USER  dt=$DT" | tee -a "$LOG"

# ---- 25 个作业的执行函数：供串行（PAR=1）和并行（PAR=N）两种模式共用 ----
#   执行与判定分离：子进程只负责「渲染作业 + 跑 datax + 记状态/行数」，
#   汇总（OK/FAIL 计数、0 行判定）回到父进程做，因为子进程改不了父进程的变量。
_export_one() {
  local f="$1" tmp="$2" b t0 t1
  b=$(basename "$f")
  # 占位符在本地展开，作业文件里不再出现 ${...}
  sed -e "s|\${dt}|$(_val "$DT")|g" \
      -e "s|\${dw_host}|$(_val "$DW_HOST")|g" \
      -e "s|\${dw_port}|$(_val "$DW_PORT")|g" \
      -e "s|\${dw_user}|$(_val "$DW_USER")|g" \
      -e "s|\${dw_password}|$(_val "$DW_PASSWORD")|g" "$f" > "$tmp/$b"
  chmod 600 "$tmp/$b"
  t0=$(date +%s)
  if "$DATAX_BIN" "$tmp/$b" > "$tmp/$b.log" 2>&1; then
    echo OK > "$tmp/$b.status"
  else
    echo FAIL > "$tmp/$b.status"
  fi
  t1=$(date +%s)
  echo $((t1 - t0)) > "$tmp/$b.secs"
  grep -oE 'Total [0-9]+ records' "$tmp/$b.log" | tail -1 | awk '{print $2}' > "$tmp/$b.rows" 2>/dev/null
}

# 每个作业的耗时写进报表库 dw_export_log，供「最近装载」面板展示真实秒数。
# 表不存在就建；写失败只告警不影响导出结果（日志是附加信息）。
_export_log() {
  local sql="$1" cnf
  command -v mysql >/dev/null 2>&1 || { echo "[warn] 没有 mysql 客户端，跳过装载日志" >&2; return 0; }
  cnf=$(mktemp "${TMPDIR:-/tmp}/.dxlog.XXXXXX") || return 0
  printf '[client]\nuser=%s\npassword=%s\nhost=%s\nport=%s\ndefault-character-set=utf8mb4\n' \
    "$DW_USER" "$DW_PASSWORD" "$DW_HOST" "$DW_PORT" > "$cnf"
  chmod 600 "$cnf"
  mysql --defaults-extra-file="$cnf" "$DW_DB" -e "$sql" 2>/dev/null \
    || echo "[warn] 装载日志写入失败（不影响导出）" >&2
  rm -f "$cnf"
}
_export_log "CREATE TABLE IF NOT EXISTS dw_export_log (
  id BIGINT AUTO_INCREMENT PRIMARY KEY,
  job_name VARCHAR(80) NOT NULL COMMENT 'DataX 作业文件名',
  table_name VARCHAR(80) NOT NULL COMMENT '目标报表表名',
  dt CHAR(10) NOT NULL COMMENT '数据日期',
  row_count INT NOT NULL DEFAULT 0 COMMENT '写入行数',
  seconds INT NOT NULL DEFAULT 0 COMMENT '作业耗时（秒）',
  status VARCHAR(12) NOT NULL COMMENT 'OK/FAILED/EMPTY',
  finished_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '完成时间',
  KEY idx_finished (finished_at),
  KEY idx_dt (dt)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DataX 回流作业执行日志'"

# PAR：并发作业数。默认 1 即串行执行；演示机 4 核 6G 上设 4 是安全的，
# 单机 DataX 一个作业约 200-400MB 堆，4 路并发实测可用内存还剩 1G 以上。
PAR="${PAR:-1}"
echo "concurrency: PAR=$PAR（作业数 $(ls export/job_*.json | wc -l)）" | tee -a "$LOG"

if [ "$PAR" -gt 1 ]; then
  export -f _json_esc _sed_esc _val _export_one
  export DATAX_BIN DT DW_HOST DW_PORT DW_USER DW_PASSWORD
  ls export/job_*.json | xargs -P "$PAR" -I{} bash -c '_export_one "$@"' _ {} "$TMP"
else
  for f in export/job_*.json; do
    _export_one "$f" "$TMP"
  done
fi

# ---- 汇总：按作业顺序拼日志并判定 ----
LOG_VALUES=""
for f in export/job_*.json; do
  b=$(basename "$f")
  echo "===== $b  (dt=$DT)" >> "$LOG"
  # 每个作业单独落一份日志再拼进总日志：总日志是累加的，从总日志里取
  # 最后一条 "Total N records" 会把上一个作业的行数算到这一个头上。
  JOB_LOG="$TMP/$b.log"
  cat "$JOB_LOG" >> "$LOG" 2>/dev/null
  ROWS=0
  if [ "$(cat "$TMP/$b.status" 2>/dev/null)" = "OK" ]; then
    ROWS=$(cat "$TMP/$b.rows" 2>/dev/null)
    ROWS=${ROWS:-0}
    if [ "$ROWS" -eq 0 ]; then
      case " $EMPTY_OK " in
        *" $b "*) echo "  [WARN] $b 写入 0 行（在 EMPTY_OK 白名单内，放行）" | tee -a "$LOG"; LOG_ST="EMPTY" ;;
        *) echo "!! FAILED: $b 写入 0 行（表已被 truncate，等于把报表清空）" | tee -a "$LOG"; FAIL=$((FAIL+1)); LOG_ST="FAILED" ;;
      esac
    else
      OK=$((OK+1))
      LOG_ST="OK"
    fi
  else
    echo "!! FAILED: $b" | tee -a "$LOG"
    FAIL=$((FAIL+1))
    LOG_ST="FAILED"
  fi
  # 行数/耗时容错成 0，避免日志里出现空串把 INSERT 语法搞坏
  case "$ROWS" in ''|*[!0-9]*) ROWS=0 ;; esac
  SECS=$(cat "$TMP/$b.secs" 2>/dev/null)
  case "$SECS" in ''|*[!0-9]*) SECS=0 ;; esac
  TBL="${b#job_}"
  TBL="${TBL%.json}"
  LOG_VALUES="$LOG_VALUES ('$b','$TBL','$DT',$ROWS,$SECS,'$LOG_ST',NOW()),"
done

# 一批作业的耗时落一张表，供「最近装载」面板按表显示真实秒数
if [ -n "$LOG_VALUES" ]; then
  _export_log "INSERT INTO dw_export_log (job_name,table_name,dt,row_count,seconds,status,finished_at) VALUES ${LOG_VALUES%,}"
fi

echo "ALLDONE dt=$DT target=$DW_HOST:$DW_PORT ok=$OK fail=$FAIL" | tee -a "$LOG"
exit $((FAIL > 0 ? 1 : 0))
