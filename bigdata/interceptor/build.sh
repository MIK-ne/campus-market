#!/usr/bin/env bash
# 编译并安装埋点 ETL 拦截器。
#
# 不依赖 maven：classpath 直接用 Flume 发布包自带的 jar（里面有 flume-ng-core 和 gson），
# 所以没有外网、没有私服也能编出来，直接 javac 编译。
#
# 用法：bash build.sh        # 默认 FLUME_HOME=/opt/module/flume
set -euo pipefail

FLUME_HOME=${FLUME_HOME:-/opt/module/flume}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/target"

if [ ! -d "$FLUME_HOME/lib" ]; then
  echo "找不到 $FLUME_HOME/lib，先装 Flume 或设 FLUME_HOME"
  exit 1
fi

if [ -n "${JAVA_HOME:-}" ]; then
  JAVAC="$JAVA_HOME/bin/javac"
  JAR="$JAVA_HOME/bin/jar"
else
  JAVAC=javac
  JAR=jar
fi

rm -rf "$OUT"
mkdir -p "$OUT/classes"

# TimestampAndTableNameInterceptor 用到 fastjson（解析 binlog 的 data 字段），
# 编译期找不到会在 javac 阶段就报 cannot find symbol，运行期是 ClassNotFound。
# 注意：set -e 下 `ls 通配符 | head` 在无匹配时整条管道会非 0，脚本直接死在这里，
# 下面的友好提示永远打不出来。用 compgen 判断，找不到再退出。
FASTJSON_JAR=""
for cand in "$HERE/lib"/fastjson*.jar "$FLUME_HOME/lib"/fastjson*.jar; do
  [ -f "$cand" ] && { FASTJSON_JAR="$cand"; break; }
done
if [ -z "$FASTJSON_JAR" ]; then
  echo "[!] 没找到 fastjson jar，TimestampAndTableNameInterceptor 编译会失败。"
  echo "    把 fastjson-1.2.83.jar 放到 $HERE/lib/ 或 $FLUME_HOME/lib/ 再跑本脚本。"
  exit 1
fi
echo "fastjson: $FASTJSON_JAR"

"$JAVAC" -encoding UTF-8 -source 8 -target 8 \
  -cp "$FLUME_HOME/lib/*:$FASTJSON_JAR" \
  -d "$OUT/classes" \
  "$HERE/CampusETLInterceptor.java" \
  "$HERE/LogTypeInterceptor.java" \
  "$HERE/TimestampAndTableNameInterceptor.java"

"$JAR" cf "$OUT/campus-flume-interceptor.jar" -C "$OUT/classes" .
cp "$OUT/campus-flume-interceptor.jar" "$FLUME_HOME/lib/"

echo "已安装：$FLUME_HOME/lib/campus-flume-interceptor.jar"
echo "在 agent 配置里加："
echo "  a1.sources.r1.interceptors = i1"
echo "  a1.sources.r1.interceptors.i1.type = com.campus.flume.interceptor.LogTypeInterceptor\$Builder"
