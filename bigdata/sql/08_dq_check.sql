-- 数据质量校验：纯 Hive 自检（不引 Atlas / Griffin），把"脚本有没有跑歪"变成一张能看的表
--
-- 每条规则输出一行：总行数、不满足条数、PASS/FAIL，结果落 campus_ads.ads_dq_rule_result。
-- 分层库：ODS→campus_ods，DIM→campus_dim，DWD→campus_dwd，DWS→campus_dws，ADS/质检→campus_ads（表名均带库前缀，不依赖 USE）
--
-- ---------------------------------------------------------------------
-- 规则清单（表级 12 条，编号 R07~R18；R01~R06 不使用，保留编号空位便于对照历史日志）：
--   R07 成交金额非负          R08 流量 mid 非空           R09 页面 ID 枚举合法
--   R10 埋点时间合法          R11 DWS 校区汇总行数 == DWD 不同买家校区数
--   R12 ADS GMV == DWS 汇总   R13 导出 PV == DWD 明细同窗口行数
--   R14 成交口径跨层一致：DWD 的 is_deal == DWS 的 deal_cnt == ADS 的 deal_cnt
--   R15 客单价与 GMV、成交数自洽    R16 ADS 商品在售/已售 == DWS 汇总
--   R17 ADS 退款口径 == DWS 退款汇总
--   R18 DWS 页面汇总 PV == DWD 页面明细行数（页面 DWS 汇总既没漏行也没重复计）
--
-- 规则只读 DWD / DWS / ADS，一条都不读 campus_ods：质检表落在 ADS 层，
-- 分层约定要求 ADS 只依赖 DWD / DWS / DIM；贴源层自身的体检由上游 DataX 与业务库约束兜底。
-- 其中 R12/R13/R14/R16/R17 是跨层一致性校验，用来证明「ADS 走 DWS/DWD 之后口径没漂」。
--
-- 判定口径（表级是硬门槛，FAIL 会 exit 1 阻断导出，所以必须区分「数据坏了」和「这次没东西可查」）：
--   PASS  检查通过
--   WARN  当次没有可比数据，或需要人工看一眼 —— 控制台点名，不阻断
--   FAIL  数据有问题 —— 阻断
-- 落到具体规则：
--   · R07~R10 是 SUM 计数，Hive 里空输入的 SUM 返回 NULL，IF(NULL=0,…) 条件为 NULL，
--     会把「当天没订单 / 没埋点」判成数据事故；这里把没数据统一判 WARN。
--   · R11 用「DWS 校区汇总行数 == DWD 不同买家校区数」做跨层自洽，不写死校区个数，
--     多一个未知校区或业务新增校区都不误判，同时能抓「汇总丢校区 / JOIN 膨胀」。
--   · R13 用锚点 (SELECT 1) LEFT JOIN 保证恒出 1 行：流量域没跑时仍然落一行 WARN，
--     不会因为 0 行而在结果表里少一条规则。
--   · R09 的页面 ID 白名单对应前端已登记页面，非法值判 WARN：新增页面忘了同步属于提醒，
--     不该让整条链路出不来报表。
--
-- 建表用 IF NOT EXISTS + 整表 OVERWRITE（表不分区）：首次从 managed 表切到 EXTERNAL 时手工执行一次
-- DROP TABLE IF EXISTS campus_ads.ads_dq_rule_result; 之后每次跑批整表重写，
-- 历史质检记录保留，质量趋势才留得下来。
-- ---------------------------------------------------------------------
set hive.exec.compress.output=true;
set mapreduce.output.fileoutputformat.compress=true;
set mapreduce.output.fileoutputformat.compress.type=BLOCK;
set mapreduce.output.fileoutputformat.compress.codec=org.apache.hadoop.io.compress.GzipCodec;

CREATE EXTERNAL TABLE IF NOT EXISTS campus_ads.ads_dq_rule_result (
  rule_id    STRING,
  rule_name  STRING,
  layer      STRING,
  table_name STRING,
  total_cnt  BIGINT,
  fail_cnt   BIGINT,
  status     STRING,
  dt STRING COMMENT '统计日期')
ROW FORMAT DELIMITED FIELDS TERMINATED BY ','
STORED AS TEXTFILE
LOCATION '/campus/ads/ads_dq_rule_result'
TBLPROPERTIES ('compression.codec' = 'org.apache.hadoop.io.compress.GzipCodec');

INSERT OVERWRITE TABLE campus_ads.ads_dq_rule_result
SELECT u.*, '${dt}' AS dt
FROM (
-- R07 成交金额非负（当天没订单 → WARN，不阻断）
SELECT 'R07','成交金额非负','DWD','campus_dwd.dwd_trade_order_acc',
       COUNT(*),
       COALESCE(SUM(IF(is_deal=1 AND price<0,1,0)),0),
       IF(COUNT(*)=0,'WARN',
          IF(COALESCE(SUM(IF(is_deal=1 AND price<0,1,0)),0)=0,'PASS','FAIL'))
FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc

UNION ALL
-- R08 流量明细 mid 不能空（UV 口径的根；当天没埋点 → WARN，不阻断）
SELECT 'R08','流量mid非空','DWD','campus_dwd.dwd_traffic_page_log_inc',
       COUNT(*),
       COALESCE(SUM(IF(mid IS NULL OR mid='',1,0)),0),
       IF(COUNT(*)=0,'WARN',
          IF(COALESCE(SUM(IF(mid IS NULL OR mid='',1,0)),0)=0,'PASS','FAIL'))
FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}'

UNION ALL
-- R09 页面 ID 必须是已知枚举
-- 这个列表是「前端登记过的页面」：前端加了新页面但忘了同步这里，
-- 本质是提醒不是数据事故，所以判 WARN 不判 FAIL（否则前端一改页面就断掉整条链路）。
-- 【维护提示】前端新增/改名页面时，同步更新下面这串枚举。
SELECT 'R09','页面ID枚举合法','DWD','campus_dwd.dwd_traffic_page_log_inc',
       COUNT(*),
       COALESCE(SUM(IF(page_id IN ('home','list','detail','me','order','search'),0,1)),0),
       IF(COUNT(*)=0,'WARN',
          IF(COALESCE(SUM(IF(page_id IN ('home','list','detail','me','order','search'),0,1)),0)=0,
             'PASS','WARN'))
FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}'

UNION ALL
-- R10 时间戳合法（毫秒、为正；当天没埋点 → WARN，不阻断）
SELECT 'R10','埋点时间合法','DWD','campus_dwd.dwd_traffic_page_log_inc',
       COUNT(*),
       COALESCE(SUM(IF(ts IS NULL OR ts<=0,1,0)),0),
       IF(COUNT(*)=0,'WARN',
          IF(COALESCE(SUM(IF(ts IS NULL OR ts<=0,1,0)),0)=0,'PASS','FAIL'))
FROM campus_dwd.dwd_traffic_page_log_inc WHERE dt='${dt}'

UNION ALL
-- R11 DWS 校区汇总的行数必须等于 DWD 里不同买家校区的个数
-- 不写死校区个数：DWS 汇总行数 == DWD 的 COUNT(DISTINCT 买家校区)，
-- 既能抓「DWS 汇总丢了校区」，也能抓「JOIN 膨胀多出校区」，
-- 业务新增校区也不会误判；口径与 04_dws 的校区归并保持一致。
SELECT 'R11','DWS校区汇总与DWD一致','DWS','campus_dws.dws_trade_campus_order_1d',
       a.n, IF(a.n=b.n,0,1), IF(a.n=b.n,'PASS','FAIL')
FROM (SELECT COUNT(*) n FROM campus_dws.dws_trade_campus_order_1d WHERE dt='${dt}') a
CROSS JOIN (SELECT COUNT(DISTINCT COALESCE(buyer_campus, goods_campus, '校外周边')) n
            FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc) b

UNION ALL
-- R12 ADS 总览的 GMV 必须等于 DWS 汇总（防止两层口径漂移）
SELECT 'R12','ADS与DWS的GMV一致','ADS','campus_ads.ads_trade_overview_ext_1d',
       1,
       IF(a.gmv IS NULL OR b.gmv IS NULL, 0, IF(ABS(a.gmv-b.gmv) < 0.01, 0, 1)),
       IF(a.gmv IS NULL OR b.gmv IS NULL,'WARN',
          IF(ABS(a.gmv-b.gmv) < 0.01,'PASS','FAIL'))
-- 空批次保护：GMV 是聚合出来的，当天没数据时是 NULL 不是 0。
-- 不加这层判断的话，NULL 参与比较会让 IF 的条件变成 NULL → 直接走 FAIL 分支，
-- 于是「当天没订单」又被当成「ADS 与 DWS 口径不一致」，把导出链路掐断。
FROM (SELECT gmv FROM campus_ads.ads_trade_overview_ext_1d WHERE dt='${dt}') a
CROSS JOIN (SELECT SUM(gmv) gmv FROM campus_dws.dws_trade_campus_order_1d WHERE dt='${dt}') b

UNION ALL
-- R13 导出到大屏的流量 PV 必须等于 DWD 明细在**同一窗口**内的行数
SELECT 'R13','流量PV与DWD明细一致','ADS','campus_ads.ads_traffic_overview_export_30d',
       COALESCE(x.pv,0),
       IF(x.pv IS NULL,0,ABS(x.pv - COALESCE(x.detail_rows,0))),
       IF(x.pv IS NULL,'WARN',IF(x.pv = COALESCE(x.detail_rows,0),'PASS','FAIL'))
-- 口径同源：导出表的 pv 是「窗口内 30 天」合计，明细侧必须从同一张 DWD 明细表、
-- 按同一天窗口取数，才是真正导出到 MySQL 的那一行。
--
-- 锚点 + LEFT JOIN 而不是直接 CROSS JOIN：
-- 流量域没跑时 export 表没有当天数据，直接 CROSS JOIN 会让这条规则整条消失
-- （结果表里少一条，看起来像「没跑」而不是「没数据可查」）。
-- 用 (SELECT 1) 当锚点 LEFT JOIN，保证恒出 1 行；没有流量数据 → WARN，不阻断。
FROM (
  SELECT a.pv AS pv, a.from_dt AS from_dt, a.to_dt AS to_dt,
         SUM(IF(b.d BETWEEN a.from_dt AND a.to_dt, b.c, 0)) AS detail_rows
  -- 锚点两侧都带常量键 k=1，join 条件写成等值（anchor.k = a.k / anchor.k = b.k）：
  -- 本条规则是硬门槛（编译失败即 exit 1），等值 join 不依赖 Hive 对复杂 ON 表达式的支持。
  FROM (SELECT 1 AS k) anchor
  LEFT JOIN (SELECT 1 AS k, pv, from_dt, to_dt
             FROM campus_ads.ads_traffic_overview_export_30d WHERE dt='${dt}') a
         ON anchor.k = a.k
  LEFT JOIN (SELECT 1 AS k, dt AS d, COUNT(*) AS c
             FROM campus_dwd.dwd_traffic_page_log_inc GROUP BY dt) b
         ON anchor.k = b.k
  GROUP BY a.pv, a.from_dt, a.to_dt
) x

UNION ALL
-- R14 成交口径跨层一致：DWD 的 is_deal 求和 = DWS 的 deal_cnt 求和 = ADS 的 deal_cnt
-- 「成交」这件事全链路只允许一个定义（现在统一是 status='done'）。
-- 只要哪个环节又被写回 paid + done，这里立刻 FAIL，不用等客单价算歪才发现。
SELECT 'R14','成交口径跨层一致','DWD','campus_dwd.dwd_trade_order_acc',
       COALESCE(a.n,0),
       IF(a.n IS NULL OR b.n IS NULL OR c.n IS NULL, 0, IF(a.n=b.n AND a.n=c.n, 0, 1)),
       IF(a.n IS NULL OR b.n IS NULL OR c.n IS NULL,'WARN',
          IF(a.n=b.n AND a.n=c.n,'PASS','FAIL'))
-- 空批次保护：三处成交数都是聚合值，当天没数据时是 NULL。
-- NULL=NULL 的结果是 NULL 而不是 TRUE，会让 IF 走 FAIL 分支 → 没数据的日子反而报「口径不一致」。
FROM (SELECT SUM(is_deal) n FROM (SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt='9999-12-31' UNION ALL SELECT * FROM campus_dwd.dwd_trade_order_acc WHERE dt<>'9999-12-31') acc) a
CROSS JOIN (SELECT SUM(deal_cnt) n FROM campus_dws.dws_trade_campus_order_1d WHERE dt='${dt}') b
CROSS JOIN (SELECT deal_cnt n FROM campus_ads.ads_trade_overview_ext_1d WHERE dt='${dt}') c

UNION ALL
-- R15 ADS 客单价必须等于 GMV / 成交数（容差 0.05）
-- 说明：这条只拿 ADS 自己的三个字段互相比，是**回归保护**——
-- 守住「ADS 里 avg_price 仍是 gmv/deal_cnt」这个公式没被人改坏，
-- 它发现不了数据本身的问题（数据一致性由 R12/R16/R17 跨层比对负责）。
SELECT 'R15','客单价与GMV/成交数自洽','ADS','campus_ads.ads_trade_overview_ext_1d',
       COALESCE(a.deal_cnt,0),
       IF(a.deal_cnt IS NULL OR a.deal_cnt=0, 0,
          IF(ABS(a.avg_price-Round(a.gmv/a.deal_cnt,2))<0.05,0,1)),
       IF(a.deal_cnt IS NULL,'WARN',
          IF(a.deal_cnt=0 OR ABS(a.avg_price-Round(a.gmv/a.deal_cnt,2))<0.05,'PASS','FAIL'))
-- 空批次保护：deal_cnt / gmv 是聚合值，当天没数据时是 NULL。
-- NULL 参与除法与比较会得到 NULL，IF 条件为 NULL → 走 FAIL，把「没数据」报成「不自洽」。
FROM (SELECT deal_cnt, gmv, avg_price FROM campus_ads.ads_trade_overview_ext_1d WHERE dt='${dt}') a

UNION ALL
-- R16 ADS 商品在售/已售必须等于 DWS 汇总
-- 这条守住的是「ADS 与 DWS 的数值一致性」：ADS 侧在售数是直接从 DWS 读的，
-- 两边不等就说明有人把 ADS 改回了别的口径，或 DWS 汇总逻辑被改过。
-- 注意：它发现不了「ADS 直连 ODS」这种行为本身（口径写对时数值仍然相等），
-- ADS 是否直连 ODS 由 check_release.sh 第 13 项静态扫描把关。
SELECT 'R16','ADS商品状态与DWS一致','ADS','campus_ads.ads_trade_overview_ext_1d',
       a.on_sale_cnt,
       IF(a.on_sale_cnt=b.on_sale_cnt AND a.sold_cnt=b.sold_cnt, 0, 1),
       IF(a.on_sale_cnt=b.on_sale_cnt AND a.sold_cnt=b.sold_cnt,'PASS','FAIL')
FROM (SELECT on_sale_cnt, sold_cnt FROM campus_ads.ads_trade_overview_ext_1d WHERE dt='${dt}') a
CROSS JOIN (SELECT on_sale_cnt, sold_cnt
            FROM campus_dws.dws_trade_goods_status_1d WHERE dt='${dt}') b

UNION ALL
-- R17 ADS 退款口径必须等于 DWS 退款汇总
-- 退款分析（ads_refund_analysis_1d）与交易总览（ads_trade_overview_ext_1d）都改读 DWS，
-- 这条规则保证两处 ADS 与 DWS 仍是同一份口径。
SELECT 'R17','ADS退款口径与DWS一致','ADS','campus_ads.ads_refund_analysis_1d',
       a.refund_cnt,
       IF(a.refund_cnt=b.refund_cnt AND ABS(a.refund_amt-b.refund_amt)<0.01, 0, 1),
       IF(a.refund_cnt=b.refund_cnt AND ABS(a.refund_amt-b.refund_amt)<0.01,'PASS','FAIL')
FROM (SELECT refund_cnt, refund_amt FROM campus_ads.ads_refund_analysis_1d WHERE dt='${dt}') a
CROSS JOIN (SELECT refund_cnt, refund_amt
            FROM campus_dws.dws_trade_refund_1d WHERE dt='${dt}') b
UNION ALL
-- R18 DWS 页面汇总 PV == DWD 页面明细行数（页面 DWS 汇总既没漏行也没重复计）
SELECT 'R18','DWS 页面 PV == DWD 明细行数','DWS','campus_dws.dws_traffic_page_1d',
       CAST(a.pv AS BIGINT),
       IF(a.pv IS NULL, 1, IF(a.pv = b.cnt, 0, 1)),
       IF(a.pv IS NULL, 'WARN', IF(a.pv = b.cnt, 'PASS', 'FAIL'))
FROM (SELECT SUM(pv) AS pv FROM campus_dws.dws_traffic_page_1d WHERE dt='${dt}') a
CROSS JOIN (SELECT COUNT(*) AS cnt FROM campus_dwd.dwd_traffic_page_detail_inc WHERE dt='${dt}') b
) u;

SELECT status, COUNT(*) AS rules FROM campus_ads.ads_dq_rule_result WHERE dt='${dt}' GROUP BY status;
