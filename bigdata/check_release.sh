#!/usr/bin/env bash
# 打包前自检：任何一项红了就不许打包。
# 用法：bash bigdata/check_release.sh [项目根]
# 退出码：0 全绿；1 有硬性失败
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || exit 1
FAIL=0
# python 解释器：优先 python3。虚拟机上只有 python 2.7，pathlib / encoding= 这些
# 在 2.7 下不可用，所以下面跟 python 有关的检查项按 PY3 开关走，缺 python3 时显式
# 打印 [SKIP] 而不是抛 SyntaxError 让整项变成"看起来跑过其实没跑"。
PY=${PYTHON:-}
if [ -z "$PY" ]; then
  for c in python3 python; do
    command -v "$c" >/dev/null 2>&1 && { PY=$c; break; }
  done
fi
PY3=0
if [ -n "$PY" ] && "$PY" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' 2>/dev/null; then
  PY3=1
fi

red()   { echo "  [FAIL] $*"; FAIL=1; }
green() { echo "  [ OK ] $*"; }
# 只搜真正的代码行：跳过 # 注释行，避免"注释里提到 9_sync_ads_mysql"就误报
codesearch() { grep -rn --include="$1" -E "$2" "$3" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'; }

echo "== 1. 回流作业里不能有写死日期 / alter column =="
# 日期正则用任意 YYYY-MM-DD，不写死年份和月份：写死具体日期时，
# 过了那一天这条检查就再也匹配不到任何东西，等于永远绿。
HIT=$(grep -rnE "20[0-9]{2}-[0-9]{2}-[0-9]{2}" bigdata/datax/export/ 2>/dev/null | grep -v '\${dt}' | wc -l)
[ "$HIT" -eq 0 ] && green "无写死日期" || red "写死日期 $HIT 处"
HIT=$(grep -rn "alter column" bigdata/datax/export/ 2>/dev/null | wc -l)
[ "$HIT" -eq 0 ] && green "无 alter column set default" || red "alter column $HIT 处"
# 生成器只看代码行：文档字符串里解释"别再用 alter column set default"不算问题
HIT=$(codesearch "*.py" "alter column .* set default" bigdata/datax/ | wc -l)
[ "$HIT" -eq 0 ] && green "生成器不再产出 set default" || red "生成器仍有 $HIT 处 set default"

echo "== 2. 成交口径只能有一个 =="
HIT=$(grep -rn "status *= *'paid'" bigdata/sql/ 2>/dev/null | wc -l)
[ "$HIT" -eq 0 ] && green "SQL 里没有 status='paid' 当成交" || red "仍有 $HIT 处把 paid 当成交"

echo "== 3. 回流链路只能有一条 =="
if [ -f bigdata/etl/9_sync_ads_mysql.sh ]; then
  red "etl/ 下出现了 hive -S + LOAD DATA 回流脚本 9_sync_ads_mysql.sh"
else
  green "回流只有 DataX 一条链路"
fi
for f in bigdata/etl/run_all.sh bigdata/etl/daily_dw.sh; do
  # 只看到底执行了什么：run_all 直接调 run_export_all.sh，daily_dw 是薄封装、调 run_all.sh，
  # 两种都算合规；注释行里出现旧脚本名不算问题。
  calls=$(grep -vE '^[[:space:]]*#' "$f" 2>/dev/null | grep -cE 'run_export_all\.sh|etl/run_all\.sh')
  old=$(grep -vE '^[[:space:]]*#' "$f" 2>/dev/null | grep -c '9_sync_ads_mysql')
  if [ "${calls:-0}" -ge 1 ] && [ "${old:-0}" -eq 0 ]; then
    green "$(basename "$f") 只走 DataX 回流"
  else
    red "$(basename "$f") 回流入口不正确（DataX 调用 $calls 处 / 旧脚本 $old 处）"
  fi
done
N=$(ls bigdata/datax/export/job_*.json 2>/dev/null | wc -l)
[ "$N" -ge 26 ] && green "回流作业 $N 个" || red "回流作业只有 $N 个（应 ≥26）"

echo "== 4. 发布包里不允许出现的东西 =="
if find . -name ".env" -not -name ".env.example" | grep -q .; then
  echo "  [WARN] 工作目录仍有 .env（打包必须用 /XF .env 排除）："
  find . -name ".env" -not -name ".env.example" | sed 's/^/          /'
else
  green "无 .env"
fi
# 只统计源码目录下的 pyc，别把 .git / vendor 算进来
HIT=$(find bigdata campus-market-backend db -name "*.pyc" -o -name "__pycache__" -type d 2>/dev/null | wc -l)
[ "$HIT" -eq 0 ] && green "无 .pyc / __pycache__" || red "残留 $HIT 个 .pyc 或 __pycache__"

echo "== 5. 语法 =="
# 用 ast.parse 而不是 compileall：compileall 自己会生成 __pycache__，让第 4 项第二次跑必红
if [ "$PY3" -eq 1 ]; then
"$PY" - <<'PYEOF' || FAIL=1
import ast, pathlib, sys
bad = []
for d in ("campus-market-backend/app", "bigdata/etl"):
    for p in pathlib.Path(d).rglob("*.py"):
        try:
            ast.parse(p.read_text(encoding="utf-8"))
        except SyntaxError as e:
            bad.append("%s: %s" % (p, e))
if bad:
    [print("  语法错误", b) for b in bad]
    sys.exit(1)
print("  [ OK ] Python 语法通过")
PYEOF
else
  echo "  [SKIP] 没找到 python3（当前 $PY），Python 语法检查请在本机跑"
fi
if command -v node >/dev/null 2>&1; then
  bad=0
  for f in campus-market-backend/frontend/js/*.js; do
    node --check "$f" >/dev/null 2>&1 || { echo "          $f"; bad=1; }
  done
  [ "$bad" -eq 0 ] && green "JS 语法通过" || red "JS 语法错误"
else
  echo "  [SKIP] 没装 node，跳过 JS 语法检查"
fi
for f in bigdata/etl/*.sh bigdata/datax/*.sh bigdata/*.sh bigdata/interceptor/*.sh; do
  [ -f "$f" ] || continue
  bash -n "$f" 2>/dev/null || red "shell 语法错误：$f"
done
green "shell 语法检查完成"

echo "== 6. JSON 作业可解析 =="
if [ "$PY3" -eq 1 ]; then
"$PY" - <<'PYEOF' || FAIL=1
import glob, json, sys
files = glob.glob("bigdata/datax/export/job_*.json") + glob.glob("bigdata/datax/job_*.json")
bad = 0
for p in files:
    try:
        json.load(open(p, encoding="utf-8"))
    except Exception as e:
        print("  解析失败", p, e); bad = 1
print("  [ OK ] %d 个作业 JSON 可解析" % len(files))
sys.exit(bad)
PYEOF
else
  # python2 也能校验 JSON，只是不能带 encoding= 参数
"$PY" - <<'PYEOF' || FAIL=1
import glob, json, sys
files = glob.glob("bigdata/datax/export/job_*.json") + glob.glob("bigdata/datax/job_*.json")
bad = 0
for p in files:
    try:
        json.load(open(p))
    except Exception as e:
        print("  parse failed", p, e); bad = 1
print("  [ OK ] %d job json parsed" % len(files))
sys.exit(bad)
PYEOF
fi

echo "== 7. 前端静态资源版本号统一 =="
if [ -f campus-market-backend/frontend/index.html ]; then
  N=$(grep -o '?v=[0-9a-z]*' campus-market-backend/frontend/index.html | sort -u | wc -l)
  [ "$N" -eq 1 ] && green "版本号统一为 $(grep -o '?v=[0-9a-z]*' campus-market-backend/frontend/index.html | sort -u)" \
    || red "index.html 有 $N 个不同版本号"
else
  echo "  [SKIP] 当前目录没有 campus-market-backend/frontend/index.html，不是完整发布树"
fi

echo "== 8. 回流占位符转义自检 =="
# 口令里带 & | \ " 时，渲染出来的作业文件必须仍是合法 JSON、口令原样还原。
# 用 run_export_all.sh 自己的 --selftest-sed（真实作业文件 + 真实转义函数），
# 只往 /tmp 写一个临时文件，不跑 DataX、不连库。
# 显式把解释器与一个「带特殊字符的假口令」传下去：run_export_all.sh 在 CAMPUS_DEMO=0
# 下必须先有 DW_PASSWORD 才肯跑，这里给的就是被转义的那个字符串，顺便把转义也验了。
OUT=$(PYTHON="${PY:-}" DW_PASSWORD='selftest&p|w"d' bash bigdata/datax/run_export_all.sh --selftest-sed 2>&1)
RC=$?
echo "$OUT" | sed 's/^/  /'
if [ "$RC" -eq 0 ]; then green "转义自检通过"; else red "转义自检失败"; fi

echo "== 9. 埋点 ODS 分区不混放（导出 page.log + Flume log.*.log.gz 并存 = 一天读两遍） =="
# 这是真实踩过的坑：补历史用 `hdfs dfs -put -f ./page /campus/ods/event/`，
# -f 只覆盖同名文件，分区里原有的 log.1797335400446.log.gz 会留下来。
# 结果同一天既读 Flume 落盘又读导出文件，PV 直接翻倍（95,399 vs 业务库 47,720），
# 每会话页数翻倍、单页会话被复制成两页，跳出率被压到 0.02%。
# 现在统一走 etl/1c_reload_event_hdfs.sh（先删分区再 put），这里做发版前把关。
if command -v hdfs >/dev/null 2>&1; then
  MIXED=0
  for kind in page start; do
    for d in $(hdfs dfs -ls "/campus/ods/event/$kind" 2>/dev/null | awk '{print $NF}' | grep 'dt='); do
      n_exp=$(hdfs dfs -ls "$d" 2>/dev/null | grep -c "[ps]age\.log\|start\.log")
      n_flu=$(hdfs dfs -ls "$d" 2>/dev/null | grep -c 'log\.[0-9]')
      if [ "${n_exp:-0}" -gt 0 ] && [ "${n_flu:-0}" -gt 0 ]; then
        echo "  [FAIL] $d 同时有导出日志和 Flume 日志（会被读两遍）"
        MIXED=$((MIXED + 1))
      fi
    done
  done
  if [ "$MIXED" -eq 0 ]; then green "没有混放分区"; else red "$MIXED 个分区混放"; fi
else
  echo "  [SKIP] 当前环境没有 hdfs 客户端，跳过"
fi

echo "== 10. 00_traffic_ddl.sql 覆盖 13/14 号回填依赖的表 =="
# 13/14 号一共引用 10 张表，其中 ads_traffic_device_top_1d 由 14 号自己 CREATE，
# 其余 9 张必须在 00_traffic_ddl.sql 里有 CREATE。缺一张，全新环境第一天
# 13 号第一行 `MSCK REPAIR TABLE campus_ods.ods_event_log` 就 10001 表不存在。
NEED="campus_ods.ods_event_log campus_ods.ods_event_start_log
      campus_dwd.dwd_traffic_page_log_inc campus_dwd.dwd_traffic_page_detail_inc
      campus_dwd.dwd_traffic_device_log_inc campus_dwd.dwd_traffic_start_log_inc
      campus_dws.dws_traffic_session_1d campus_dws.dws_traffic_page_1d
      campus_dws.dws_traffic_start_1d"
MISS=""
for t in $NEED; do
  grep -qF "CREATE EXTERNAL TABLE IF NOT EXISTS $t (" bigdata/sql/00_traffic_ddl.sql \
    || MISS="$MISS $t"
done
[ -z "$MISS" ] && green "9 张依赖表都有 CREATE" || red "00_traffic_ddl.sql 缺:$MISS"
# 只搬 CREATE：混进 INSERT OVERWRITE / ALTER PARTITION 会和 13/14 号的整窗回填打架
# 过滤 -- 注释行：文件头解释「为什么不放写数语句」时本身会提到这两个词
HIT=$(grep -vE '^[[:space:]]*--' bigdata/sql/00_traffic_ddl.sql | grep -cE 'INSERT OVERWRITE|ALTER TABLE')
[ "${HIT:-0}" -eq 0 ] && green "00_traffic_ddl.sql 是纯建表" \
  || red "00_traffic_ddl.sql 混进了 $HIT 处写数语句"

echo "== 11. wsUrl() 输出必须是绝对 ws:// 或 wss:// =="
if command -v node >/dev/null 2>&1; then
  OUT=$(node - <<'JSEOF' 2>&1
const fs = require('fs');
const src = fs.readFileSync('campus-market-backend/frontend/js/api.js', 'utf8');
const forms = ['', 'http://h:8000', 'http://h:8000/api', 'https://h:8443',
               '//h:8000', '//h:8000/api', 'ws://h:8000', 'wss://h:8443'];
let bad = 0;
for (const base of forms) {
  for (const proto of ['http:', 'https:']) {
    const window = { CAMPUS_API_BASE: base };
    const location = { protocol: proto, host: 'page.example' };
    new Function('window', 'location', src)(window, location);
    const u = window.Api.wsUrl('/api/ws');
    if (!/^wss?:\/\//.test(u)) {
      console.log('  [FAIL] base=' + JSON.stringify(base) + ' proto=' + proto + ' -> ' + u);
      bad = 1;
    }
  }
}
process.exit(bad);
JSEOF
)
  RC=$?
  [ "$RC" -eq 0 ] && green "8 种 API_BASE × 2 种页面协议都是绝对 ws/wss 地址" \
    || { echo "$OUT" | sed 's/^/  /'; red "wsUrl 产出非法地址"; }
else
  echo "  [SKIP] 没装 node，跳过 wsUrl 检查"
fi

echo "== 12. 3_run_hive.sh 不在 17 号导出前 DROP 重建流量表 =="
# 只搜代码行：注释里说明「为什么不能 DROP」不算问题
HIT=$(grep -vE '^[[:space:]]*#' bigdata/etl/3_run_hive.sh | grep -c 'DROP TABLE')
[ "${HIT:-0}" -eq 0 ] && green "3_run_hive.sh 无 DROP TABLE" \
  || red "3_run_hive.sh 仍有 $HIT 处 DROP TABLE"
if grep -vE '^[[:space:]]*#' bigdata/etl/5_run_traffic.sh | grep -q '17_ads_export_tables.sql'; then
  green "5_run_traffic.sh 在流量回填后补跑 17 号导出表"
else
  red "5_run_traffic.sh 没有在回填后补跑 17 号（当天流量导报表会是空的）"
fi

echo "== 13. ADS 层不得直连 ODS（分层规范硬约束） =="
# 分层约定：ODS 只应被 DIM / DWD 消费；ADS 只能读 DWD / DWS / DIM。
# ADS 直连 ODS 的后果不是"风格问题"：应用层口径直接绑在贴源层物理字段上，
# 业务库一改字段（状态从 goods 表挪走），大屏口径跟着漂，中间没有任何一层能拦。
# 商品/退款/收藏的 DWD 明细集中在 03d_dwd_goods_refund_favorite.sql；DWS 汇总在 04_dws.sql；
# 05_ads / 05b_ads_engagement / 16_dashboard_ads 全部读 DWD / DWS。
#
# 判定方式：按";"把每个 SQL 拆成语句，凡「目标是 campus_ads.* 且同一条语句里出现
# campus_ods.*」就是违规。这样新增 ADS 文件也会被自动盯上，不用维护白名单。
#
# 注意：质检表 campus_ads.ads_dq_rule_* 不设白名单例外：
# 表级检 12 条规则（R07~R18）一条 ODS 都不碰；日粒度 08b_dq_daily.sql 也只读 DWD。
# 因此 ADS 层对 ODS 是零直连。
ADS_BAD_TMP=$(mktemp /tmp/ads_ods_XXXXXX)
for f in bigdata/sql/*.sql; do
  [ -f "$f" ] || continue
  grep -vE '^[[:space:]]*--' "$f" \
    | awk -v F="$(basename "$f")" '
        BEGIN { RS = ";" }
        {
          if ($0 ~ /INSERT[[:space:]]+(OVERWRITE|INTO)[[:space:]]+TABLE[[:space:]]+campus_ads\./ \
              && $0 ~ /campus_ods\./) { print F; exit }
        }' >>"$ADS_BAD_TMP" 2>/dev/null
done
if [ ! -s "$ADS_BAD_TMP" ]; then
  green "ADS 层（含质检表）无 campus_ods 直连"
else
  red "ADS 直连 ODS：$(tr '\n' ' ' <"$ADS_BAD_TMP")"
fi
rm -f "$ADS_BAD_TMP"
# 表级质检 12 条（R07~R18），零 ODS 直连。
# 这里额外确认两件事：表级质检文件里不出现 campus_ods；规则数为 12。
HIT=$(grep -vE '^[[:space:]]*--' bigdata/sql/08_dq_check.sql | grep -c 'campus_ods\.' || true)
[ "${HIT:-0}" -eq 0 ] && green "08_dq_check.sql 无 campus_ods 直连（12 条规则均只读 DWD/DWS/ADS）" \
  || red "08_dq_check.sql 又有 $HIT 处 campus_ods 直连"
NR=$(grep -cE "SELECT[[:space:]]+'R[0-9]{2}'" bigdata/sql/08_dq_check.sql || true)
[ "${NR:-0}" -eq 12 ] && green "表级质检 12 条规则（R07~R18）" \
  || red "表级质检规则数 ${NR:-0}（应为 12）"
# 保留下来的日粒度质检也不许出现 campus_ods
HIT=$(grep -vE '^[[:space:]]*--' bigdata/sql/08b_dq_daily.sql | grep -c 'campus_ods\.' || true)
[ "${HIT:-0}" -eq 0 ] && green "08b_dq_daily.sql 无 campus_ods 直连" \
  || red "08b_dq_daily.sql 仍有 $HIT 处 campus_ods 直连"
# 中间层必须存在：没有 03d 的 DWD 明细，04_dws 里的商品/退款/收藏汇总就没有数据源
for t in campus_dwd.dwd_trade_goods_snapshot_inc campus_dwd.dwd_trade_refund_acc campus_dwd.dwd_user_favorite_acc; do
  grep -qF "CREATE EXTERNAL TABLE IF NOT EXISTS $t (" bigdata/sql/03d_dwd_goods_refund_favorite.sql 2>/dev/null \
    || red "缺 DWD 明细表 $t（03d_dwd_goods_refund_favorite.sql）"
done
for t in campus_dws.dws_trade_goods_status_1d campus_dws.dws_trade_goods_category_1d \
         campus_dws.dws_trade_goods_campus_1d campus_dws.dws_trade_refund_1d \
         campus_dws.dws_trade_refund_reason_1d campus_dws.dws_user_favorite_goods_1d; do
  grep -qF "CREATE EXTERNAL TABLE IF NOT EXISTS $t (" bigdata/sql/04_dws.sql 2>/dev/null \
    || red "缺 DWS 汇总表 $t（04_dws.sql）"
done
# 增量链路：ODS 增量表、两类合并（解析在合并脚本内完成）、维度拉链
for f in sql/01e_ods_inc.sql sql/09b_dwd_merge_cdc.sql \
         sql/09c_dwd_merge_interaction.sql sql/02b_dim_zip.sql; do
  [ -f "bigdata/$f" ] || red "缺增量/拉链脚本 bigdata/$f"
done
for t in ods_order_info_inc ods_order_refund_info_inc ods_comment_info_inc ods_favor_info_inc; do
  grep -qF "campus_ods.$t" bigdata/sql/01e_ods_inc.sql 2>/dev/null \
    || red "缺 ODS 增量表 campus_ods.$t（01e_ods_inc.sql）"
done
for t in dim_user_zip; do
  grep -qF "campus_dim.$t" bigdata/sql/02b_dim_zip.sql 2>/dev/null \
    || red "缺拉链表 campus_dim.$t（02b_dim_zip.sql）"
done
# 03d 必须排在 04_dws 之前，否则 DWS 读到的是上一批数据
if [ -f bigdata/etl/3_run_hive.sh ]; then
  o3d=$(grep -vE '^[[:space:]]*#' bigdata/etl/3_run_hive.sh | grep -c '03d_dwd_goods_refund_favorite' || true)
  if [ "${o3d:-0}" -ge 1 ]; then
    green "3_run_hive.sh 已纳入 03d"
  else
    red "3_run_hive.sh 没跑 03d（DWS 汇总会读不到新数据）"
  fi
fi
# 大屏 ADS 必须在表级质检之前跑：
# R12/R14/R15/R16/R17 都要读当天的大屏结果（ads_trade_overview_ext_1d / ads_refund_analysis_1d），
# 顺序颠倒这几条当天查不到新数据，规则数会少五条，看着"全 PASS"其实没跑。
if [ -f bigdata/etl/run_all.sh ]; then
  i_dash=$(grep -vE '^[[:space:]]*#' bigdata/etl/run_all.sh | grep -n '16_dashboard_ads.sql' | head -1 | cut -d: -f1)
  i_dq=$(grep -vE '^[[:space:]]*#' bigdata/etl/run_all.sh | grep -n '08_dq_check.sql' | head -1 | cut -d: -f1)
  if [ -n "$i_dash" ] && [ -n "$i_dq" ] && [ "$i_dash" -lt "$i_dq" ]; then
    green "run_all.sh：大屏 ADS 在表级质检之前"
  else
    red "run_all.sh 顺序错了：大屏 ADS（${i_dash:-?}）必须在表级质检（${i_dq:-?}）之前，否则 R12/R14/R15/R16/R17 查不到当天数据"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then echo "全部通过，可以打包"; else echo "有失败项，别打包"; fi
exit "$FAIL"
