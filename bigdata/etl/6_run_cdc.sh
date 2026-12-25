#!/usr/bin/env bash
# 业务数据增量链路（离线侧的收尾）：
#   MySQL binlog(全库) → Maxwell → Kafka(topic_db_campus2) → Flume agent3
#     → HDFS /campus/ods/db/<表名>_inc/<日期>/db.*.log.gz（原始 JSON）
#     → ODS 增量表（01e_ods_inc.sql，JsonSerDe：type/ts/data/old + dt 分区）
#
# 用法：bash etl/6_run_cdc.sh 2026-12-13
#       整链跑：bash etl/run_all.sh <dt>（第 3 步固定调用本脚本）
#
# 定位说明：本脚本负责「HDFS 落盘 → ODS 增量表挂分区」；
# 真正「增量覆盖快照」发生在下一步 3_run_hive.sh 里的 sql/09b_dwd_merge_cdc.sql 与
# sql/09c_dwd_merge_interaction.sql —— 两者直接解析 ODS 增量表，把当天变更
# 按主键合并进 DWD 当日分区，之后 DWS/ADS 都基于合并后的明细算。
#
# 采集侧不归本脚本管：bash bigdata/start-maxwell.sh、bash bigdata/start-flume.sh 把
# Maxwell 与 Flume a3 常驻起来，之后每天的变更自动落 HDFS。
set -euo pipefail
BD="$(cd "$(dirname "$0")/.." && pwd)"
source "$BD/env.sh"
DT=${1:-$(date +%F)}
ODS_DB="/campus/ods/db"
HIVE="hive --hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local"

echo "=== [6] HDFS 上的 CDC 落盘情况（dt=$DT） ==="
FOUND=0
for t in t_shop_order_inc t_shop_refund_inc t_shop_comment_inc t_shop_favorite_inc \
         t_shop_goods_inc t_shop_user_inc; do
  d="$ODS_DB/$t/$DT"
  if hdfs dfs -test -d "$d" 2>/dev/null; then
    FOUND=1
    n=$(hdfs dfs -cat "$d/*" 2>/dev/null | gzip -dc 2>/dev/null | wc -l)
    sz=$(hdfs dfs -du -s -h "$d" 2>/dev/null | awk '{print $1}')
    echo "  $t  事件=${n}条  体积=${sz}"
  fi
done
if [ "$FOUND" = "0" ]; then
  echo "  当天 6 个增量目录都没有落盘（Maxwell/Flume 没起，或业务库当天无变更）"
  echo "  这一天 DWD 就是纯全量快照：09b / 09c 读不到 ODS 增量分区，合并退化成原样保留。"
  exit 0
fi

echo "=== [6] ODS 增量表挂当天分区（01e，幂等） ==="
$HIVE --hivevar dt="$DT" -f "$BD/sql/01e_ods_inc.sql" >/dev/null 2>&1 || {
  echo "!!! [6] 01e_ods_inc.sql 执行失败（ODS 增量表建表/挂分区）"; exit 1; }

echo "=== [6] 结果（ODS 增量表当日事件数） ==="
$HIVE -e "
SELECT 'order' AS t, COUNT(*) AS n FROM campus_ods.ods_order_info_inc WHERE dt='$DT'
UNION ALL SELECT 'refund',  COUNT(*) FROM campus_ods.ods_order_refund_info_inc WHERE dt='$DT'
UNION ALL SELECT 'comment', COUNT(*) FROM campus_ods.ods_comment_info_inc WHERE dt='$DT'
UNION ALL SELECT 'favor',   COUNT(*) FROM campus_ods.ods_favor_info_inc WHERE dt='$DT';" 2>/dev/null
