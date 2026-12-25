#!/usr/bin/env bash
# 第 4 步：Hive 建表 + ODS → DWD（含 09b 订单增量合并）→ DWS → ADS 计算
# 用法：bash 3_run_hive.sh 2026-12-12
#       FROM_STEP=03b_snapshot_nd_td bash 3_run_hive.sh 2026-12-12   # 从指定步骤续跑（前面的视为已完成）
#       MAX_PAR=2 bash 3_run_hive.sh 2026-12-12                      # 同一批次内并发度，默认 2
set -euo pipefail
source "$(dirname "$0")/../env.sh"

DT=${1:-$(date +%F)}
SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"
LOG_DIR="$(dirname "$0")/../logs"
mkdir -p "$LOG_DIR"

# 这台虚拟机的 hive.execution.engine 默认是 spark，而 ResourceManager 配在 hadoop103。
# 103 不开机时 SparkClient 会一直重试 hadoop103:8032（十几次、每次十几秒），看起来像卡死。
# 业务数据量只有万级，本地 MR 足够，默认就走 MR；要试 Spark 用 HIVE_ENGINE=spark。
HIVE_ENGINE="${HIVE_ENGINE:-mr}"
EXTRA=""
if [ "$HIVE_ENGINE" = "mr" ]; then
  EXTRA="--hiveconf hive.execution.engine=mr --hiveconf mapreduce.framework.name=local"
fi

# 并发度：这台机器 4 核 / 5G 内存，每个 hive CLI 自带一个本地 MR 的 JVM，
# 同时起 3 路就要 3G 以上，4 路一定换页。默认 2，机器升级后再往上调。
MAX_PAR="${MAX_PAR:-2}"

# 顺序有依赖，不能随便调：
#   00_traffic_ddl.sql  流量域基础表（幂等建表，不写数）
#   01a  商品与类目两张全量表挂分区（DataX 已落好 TSV）
#   01e  订单 / 退款 / 留言 / 收藏 / 用户五张增量表建表并挂分区
#   02_dim 维表（商品/类目读全量、用户读增量）→ 02b 用户拉链
#   09b  订单增量合并：只读 ODS，产出 dwd_trade_order_inc，必须排在 03_dwd 之前
#   03_dwd 订单累积快照：当日增量读 09b 的订单明细，不再回读 ODS
#   03b 用户 nd/td 汇总 → 03c 商品变更识别（依赖 ods_goods_full 的 dt-1 分区）
#   09c  退款 / 留言 / 收藏增量明细：退款的 order_price 要读 03_dwd 的累积快照
#   03e  留言累积、03d 商品/退款/收藏累积：当日增量都读 09c 的明细表
#   04_dws 汇总 → 05_ads 交易 ADS → 05b 互动 ADS → 17 导出表
# 分层约束：ADS 不得直连 ODS，DWS 不得直连 ODS。
#   05_ads / 05b / 16_dashboard_ads 的指标统一走 ODS → DWD → 04_dws(DWS) → ADS，
#   ADS 只读 DWD / DWS / DIM；所以 03d 与 04_dws 的先后不能颠倒。
# 一次性迁移脚本（建 /campus/ads 下的 EXTERNAL 表）不在每日链路里：
#   放进每日第一步等于「每天先删 6 张 ADS 表，再指望 14/15 在本次跑批里重建」——
#   SKIP_TRAFFIC=1 或 14/15 失败的那天，这 6 张表就停在不存在的状态。
# 本脚本也不做「表结构对齐 / DROP 重建」：那段守卫在 5_run_traffic.sh 里，紧挨着 13 号回填，
#   DROP 之后马上整窗重写才成立；本脚本后面紧接着是 17 号导出表，
#   在这之前 DROP 会清掉 Metastore 分区登记（13 号只对 ods_event_log 做 MSCK），
#   17 号读到空表 → ads_traffic_start_1d 当天 0 行、ads_traffic_daily_30d 少当天。
# 两个 DataX 导出作业再把这份空/残缺结果回流到 MySQL。
#
# 写法说明：批次之间串行（后一批读前一批的表），批次内部并发（组内各步骤互不读写同一张表）。
# 并发跑的是多个 hive CLI 进程，每个进程各自起本地 MR，互不共享 Session，所以能真正重叠。
FLAT_ORDER="00_traffic_ddl 01a_ods_full 01e_ods_inc 02_dim 02b_dim_zip 09b_dwd_merge_cdc \
03_dwd 03c_goods_change 09c_dwd_merge_interaction \
03e_dwd_comment_detail 03d_dwd_goods_refund_favorite 03b_snapshot_nd_td \
04_dws 05_ads 05b_ads_engagement 16_dashboard_ads 17_ads_export_tables"

# FROM_STEP 之前的步骤视为已完成，只跳不跑；组内仍保持并发。
SKIP_LIST=""
if [ -n "${FROM_STEP:-}" ]; then
  if ! echo "$FLAT_ORDER" | tr ' ' '\n' | grep -qx "$FROM_STEP"; then
    echo "!! FROM_STEP=$FROM_STEP 不是一个已知步骤"
    echo "   可选：$(echo $FLAT_ORDER)"
    exit 2
  fi
  SKIP_LIST=$(echo "$FLAT_ORDER" | tr ' ' '\n' | sed "/^$FROM_STEP\$/,\$d")
  echo "=== 续跑：跳过 $(echo $SKIP_LIST | wc -w) 个已完成步骤，从 $FROM_STEP 开始 ==="
fi

# 上一次的运行结果文件先清掉，否则「本次没跑到」会被上一次的 rc 误判成失败
rm -f "$LOG_DIR"/*_"$DT".rc

skipped() {
  [ -n "$SKIP_LIST" ] || return 1
  echo "$SKIP_LIST" | tr ' ' '\n' | grep -qx "$1"
}

# 增量分区必须「真有文件」才算有增量：
#   hdfs dfs -test -d 对空目录也返回 0，01e 挂分区后目录本身就是建好的，
#   只看目录存在会让 09b 在读不到数据的情况下照样起 job。
has_files() {
  local dir="$1" cnt
  cnt=$(hdfs dfs -count "$dir" 2>/dev/null | awk '{print $2}')
  [ "${cnt:-0}" -gt 0 ]
}

run_step() {
  local step="$1"
  local log="$LOG_DIR/${step}_${DT}.log"
  hive $EXTRA --hivevar dt="$DT" -f "$SQL_DIR/$step.sql" 2>&1 \
    | grep -vE "^WARN|SLF4J|log4j|Hive Session|^Found |^OK$|MapReduce|HDFS Read|HDFS Write|Total MapReduce|^Stage-|Number of reduce|In order to|Job running|Ended Job|Query ID|Launching Job|Total jobs|Kill Command" \
    | tee "$log"
  # 管道最后是 tee，永远返回 0，hive 失败会被 set -e 漏掉；取 PIPESTATUS[0] 才准
  return ${PIPESTATUS[0]}
}

# 09b / 09c 直接读 ODS 增量表（JsonSerDe）解析当日变更，不落中间表；
# 增量事实表 *_inc 与累积快照 *_acc 都由这两个脚本产出。

# 组内并发：按 MAX_PAR 切片，一片内的步骤同时起、全部 wait 完再起下一片。
# 不用 wait -n + 动态补位：那样等结束的 pid 会被回收两次，退出码判断不可靠。
run_group() {
  local name="$1"; shift
  local todo=() pids=() names=() batch=() s t hit rc k
  echo "=== [$name] 并发 ${MAX_PAR} 路：$* ==="

  for s in "$@"; do
    if skipped "$s"; then echo "    $s  跳过（FROM_STEP 之前）"; continue; fi
    # 门控：无增量就跳过 09b / 09c，快照即最终结果，不必白跑一遍分区重写
    # 门控看的是 09b/09c 真正读的表所在目录（ods_order_info_inc 等 → /campus/ods/<域>/dt=<日期>），
    # 不是 Maxwell 落新 ODS 的 /campus/ods/db/<表>_inc/<日期>：两套路径不同，混用会把有数据的当天误判为空。
    if [ "$s" = "09b_dwd_merge_cdc" ] && ! has_files "/campus/ods/order/dt=$DT"; then
      echo "    09b_dwd_merge_cdc  跳过：订单增量分区为空，快照即最终结果"; continue
    fi
    if [ "$s" = "09c_dwd_merge_interaction" ]; then
      hit=0
      for t in refund comment favorite; do
        has_files "/campus/ods/$t/dt=$DT" && hit=1
      done
      if [ "$hit" = "0" ]; then
        echo "    09c_dwd_merge_interaction  跳过：退款/评论/收藏增量分区为空，快照即最终结果"; continue
      fi
    fi
    todo+=("$s")
  done

  k=0
  while [ "$k" -lt "${#todo[@]}" ]; do
    batch=("${todo[@]:$k:$MAX_PAR}")
    pids=(); names=(); rc=0
    for s in "${batch[@]}"; do
      echo "=== $s  (dt=$DT) ==="
      ( run_step "$s" >/dev/null 2>&1; echo $? >"$LOG_DIR/${s}_${DT}.rc" ) &
      pids+=("$!"); names+=("$s")
    done
    for s in "${!pids[@]}"; do
      wait "${pids[$s]}" || rc=1
      if [ -f "$LOG_DIR/${names[$s]}_${DT}.rc" ] && [ "$(cat "$LOG_DIR/${names[$s]}_${DT}.rc")" != "0" ]; then
        echo "!!! ${names[$s]} 失败（rc=$(cat "$LOG_DIR/${names[$s]}_${DT}.rc")），见 $LOG_DIR/${names[$s]}_${DT}.log"
        rc=1
      fi
    done
    [ "$rc" -ne 0 ] && return 1
    k=$(( k + MAX_PAR ))
  done
  return 0
}

# 批次 1：DDL + ODS 三张主表 + 附属表 + 增量表 + 空值格式 + 维表 + 拉链
#   ODS 各表互不依赖，但作业本身只有秒级，串行更省 JVM；02b 要读 02_dim 的结果，必须在其后。
run_group "L1 建表与 ODS" 00_traffic_ddl 01a_ods_full 01e_ods_inc || exit 1
run_group "L1 维表" 02_dim || exit 1
run_group "L1 拉链表" 02b_dim_zip || exit 1

# 批次 2：DWD 三个分支同时开——03 订单、03e 评论、03c 变更识别（03b 已挪到批次 3 之后）
run_group "L2 订单增量明细" 09b_dwd_merge_cdc || exit 1
run_group "L2 DWD 明细" 03_dwd 03c_goods_change || exit 1
run_group "L2 互动增量明细" 09c_dwd_merge_interaction || exit 1
run_group "L2 DWD 累积合并" 03e_dwd_comment_detail 03d_dwd_goods_refund_favorite || exit 1

# 批次 3：03b 产出的两张表在 campus_dws 库（用户近 7/30 日与累计下单），
#   读的是 03_dwd 刚写的订单累积表，放在 DWD 之后、DWS 之前，与 04_dws 串行。
run_group "L3 用户累加 DWS" 03b_snapshot_nd_td || exit 1


# 批次 4：DWS 只读 DWD 的累积表与增量表
run_group "L3 DWS" 04_dws || exit 1

# 批次 5：ADS 三张脚本各写自己的表，互为独立
run_group "L4 ADS" 05_ads 05b_ads_engagement || exit 1

# 16 号产出的看板 ADS（漏斗 / 趋势 / 排行 / 复购 / 留存 / 类目 / 校区等 13 张）是前端图表的数据源，
# 必须紧接 05_ads 之后跑：它既读 DWS 也读 05_ads 的类目表，不能与 05_ads 同批并发。
run_group "L4 看板 ADS" 16_dashboard_ads || exit 1

# 批次 6：导出表定义（读 ADS）
run_group "L4 导出表" 17_ads_export_tables || exit 1

echo "=== 结果 ==="
hive $EXTRA --hivevar dt="$DT" -e "
SELECT '订单总数' k, CAST(COUNT(*) AS STRING) v FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
UNION ALL SELECT '成交单数', CAST(SUM(IF(status='done',1,0)) AS STRING) FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
UNION ALL SELECT 'GMV', CAST(SUM(IF(status='done',price,0)) AS STRING) FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc
UNION ALL SELECT '在售商品', CAST(MAX(on_sale_cnt) AS STRING) FROM campus_dws.dws_trade_goods_status_1d WHERE dt='$DT'
UNION ALL SELECT '已售商品', CAST(MAX(sold_cnt) AS STRING) FROM campus_dws.dws_trade_goods_status_1d WHERE dt='$DT';" 2>/dev/null
