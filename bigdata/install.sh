#!/usr/bin/env bash
# 校园集市离线数仓 —— Hadoop + Hive 单机伪分布式一键安装
# 适用：Ubuntu 20.04/22.04、CentOS 7（内存 ≥ 4G，磁盘 ≥ 15G）
# 用法：
#   sudo bash install.sh                 仅装 Hadoop + Hive（Derby 元数据，零外部依赖）
#   sudo bash install.sh --with-yarn     额外启用 YARN（内存 ≥ 6G 再开）
#   sudo bash install.sh --metastore-mysql  Hive 元数据改用 MySQL（需自备 mysql-connector-java.jar）
set -euo pipefail

HADOOP_VER=${HADOOP_VER:-3.3.6}
HIVE_VER=3.1.3
HADOOP_HOME=/opt/hadoop-${HADOOP_VER}
HIVE_HOME=/opt/hive
DATA_ROOT=/opt/hadoop-data
DOWNLOAD=/opt/packages

WITH_YARN=0
METASTORE_MYSQL=0
for a in "$@"; do
  case "$a" in
    --with-yarn) WITH_YARN=1 ;;
    --metastore-mysql) METASTORE_MYSQL=1 ;;
    *) echo "未知参数 $a"; exit 1 ;;
  esac
done

log(){ echo -e "\n\033[32m[install]\033[0m $*"; }

# ---------- 0. 基础检查 ----------
[ "$(id -u)" -eq 0 ] || { echo "请用 root 或 sudo 执行"; exit 1; }
MEM_MB=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
log "内存 ${MEM_MB}MB，磁盘 $(df -h /opt | awk 'NR==2{print $4}') 可用"

# ---------- 1. JDK 8（必须是 8，Hive 3.1.3 在 JDK 11 下会 ClassCastException） ----------
install_jdk8(){
  if command -v java >/dev/null 2>&1; then
    JV=$(java -version 2>&1 | head -1)
    if echo "$JV" | grep -qE '"1\.8|"8[.0]'; then log "已有 JDK8：$JV"; return 0; fi
    log "当前 $JV 不是 8，需另装 JDK8 并切换 JAVA_HOME"
  fi
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openjdk-8-jdk-headless
  elif command -v yum >/dev/null 2>&1; then
    yum install -y java-1.8.0-openjdk-devel
  else
    echo "无法识别包管理器，请手动安装 JDK8"; exit 1
  fi
}
install_jdk8

detect_java_home(){
  for c in /usr/lib/jvm/java-8-openjdk-amd64 /usr/lib/jvm/java-1.8.0-openjdk \
           /usr/lib/jvm/java-1.8.0 /usr/lib/jvm/jre-1.8.0 /opt/module/jdk1.8.0_212; do
    [ -x "$c/bin/java" ] && { echo "$c"; return; }
  done
  echo ""
}
JAVA_HOME=$(detect_java_home)
[ -n "$JAVA_HOME" ] || { echo "没找到 JDK8 目录"; exit 1; }
log "JAVA_HOME=$JAVA_HOME"

# ---------- 2. 下载（国内镜像：Apache 官方 archive 只有 14KB/s） ----------
mkdir -p "$DOWNLOAD"
HADOOP_TGZ="$DOWNLOAD/hadoop-${HADOOP_VER}.tar.gz"
HIVE_TGZ="$DOWNLOAD/apache-hive-${HIVE_VER}-bin.tar.gz"

if [ ! -s "$HADOOP_TGZ" ]; then
  log "下载 Hadoop ${HADOOP_VER}（清华镜像）"
  curl -fL --retry 3 -o "$HADOOP_TGZ" \
    "https://mirrors.tuna.tsinghua.edu.cn/apache/hadoop/common/hadoop-${HADOOP_VER}/hadoop-${HADOOP_VER}.tar.gz"
fi
if [ ! -s "$HIVE_TGZ" ]; then
  log "下载 Hive ${HIVE_VER}（华为云镜像，清华镜像无 3.1.3）"
  curl -fL --retry 3 -o "$HIVE_TGZ" \
    "https://mirrors.huaweicloud.com/apache/hive/hive-${HIVE_VER}/apache-hive-${HIVE_VER}-bin.tar.gz"
fi

# ---------- 3. 解压 ----------
if [ ! -d "$HADOOP_HOME" ]; then
  log "解压 Hadoop"
  tar -xzf "$HADOOP_TGZ" -C /opt
fi
if [ ! -d "$HIVE_HOME" ]; then
  log "解压 Hive"
  mkdir -p /opt/_hive_tmp && tar -xzf "$HIVE_TGZ" -C /opt/_hive_tmp
  mv /opt/_hive_tmp/apache-hive-${HIVE_VER}-bin "$HIVE_HOME" && rmdir /opt/_hive_tmp
fi

# ---------- 4. Hadoop 配置（伪分布式：NameNode + DataNode 同机） ----------
log "写 Hadoop 配置"
mkdir -p "$DATA_ROOT"/{tmp,name,data} "$HADOOP_HOME/logs"

cat > "$HADOOP_HOME/etc/hadoop/core-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <!-- 端口必须是 8020、主机名必须是跑批用的 hadoop102，否则 DataX 作业里写死的
       hdfs://hadoop102:8020 在本机自装环境下连不上 -->
  <property><name>fs.defaultFS</name><value>hdfs://${HDFS_HOST:-hadoop102}:${HDFS_PORT:-8020}</value></property>
  <property><name>hadoop.tmp.dir</name><value>${DATA_ROOT}/tmp</value></property>
  <property><name>hadoop.http.staticuser.user</name><value>root</value></property>
</configuration>
EOF

cat > "$HADOOP_HOME/etc/hadoop/hdfs-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>dfs.replication</name><value>1</value></property>
  <property><name>dfs.namenode.name.dir</name><value>file://${DATA_ROOT}/name</value></property>
  <property><name>dfs.datanode.data.dir</name><value>file://${DATA_ROOT}/data</value></property>
  <property><name>dfs.permissions.enabled</name><value>false</value></property>
  <property><name>dfs.namenode.http-address</name><value>localhost:9870</value></property>
</configuration>
EOF

cat > "$HADOOP_HOME/etc/hadoop/mapred-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>mapreduce.framework.name</name><value>$([ $WITH_YARN -eq 1 ] && echo yarn || echo local)</value></property>
  <property><name>mapreduce.application.classpath</name><value>\$HADOOP_HOME/share/hadoop/mapreduce/*:\$HADOOP_HOME/share/hadoop/mapreduce/lib/*</value></property>
</configuration>
EOF

cat > "$HADOOP_HOME/etc/hadoop/yarn-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>yarn.nodemanager.aux-services</name><value>mapreduce_shuffle</value></property>
  <property><name>yarn.nodemanager.resource.memory-mb</name><value>3072</value></property>
  <property><name>yarn.scheduler.maximum-allocation-mb</name><value>1536</value></property>
  <property><name>yarn.nodemanager.pmem-check-enabled</name><value>false</value></property>
  <property><name>yarn.nodemanager.vmem-check-enabled</name><value>false</value></property>
</configuration>
EOF

echo "localhost" > "$HADOOP_HOME/etc/hadoop/workers"

# hadoop-env.sh：JDK 路径和小内存参数都写这里
grep -q "^export JAVA_HOME=" "$HADOOP_HOME/etc/hadoop/hadoop-env.sh" || cat >> "$HADOOP_HOME/etc/hadoop/hadoop-env.sh" <<EOF

export JAVA_HOME=$JAVA_HOME
export HADOOP_HEAPSIZE=$([ $MEM_MB -lt 6000 ] && echo 256 || echo 768)
export HADOOP_NAMENODE_OPTS="-Xmx\$([ $MEM_MB -lt 6000 ] && echo 256 || echo 768)m"
export HADOOP_DATANODE_OPTS="-Xmx\$([ $MEM_MB -lt 6000 ] && echo 256 || echo 768)m"
EOF

# ---------- 5. Hive 配置 ----------
log "写 Hive 配置"
if [ $METASTORE_MYSQL -eq 1 ]; then
  DRV=$(ls /opt/*mysql*connector*.jar /usr/share/java/mysql-connector*.jar 2>/dev/null | head -1 || true)
  [ -n "$DRV" ] || { echo "未找到 mysql-connector-java.jar，请放到 /opt/ 下再重跑"; exit 1; }
  cp "$DRV" "$HIVE_HOME/lib/"
  METASTORE_CONF=$(cat <<EOF
  <property><name>javax.jdo.option.ConnectionURL</name>
    <value>jdbc:mysql://localhost:3306/hive_metastore?createDatabaseIfNotExist=true&amp;useSSL=false&amp;serverTimezone=Asia/Shanghai</value></property>
  <property><name>javax.jdo.option.ConnectionDriverName</name><value>com.mysql.cj.jdbc.Driver</value></property>
  <property><name>javax.jdo.option.ConnectionUserName</name><value>root</value></property>
  <property><name>javax.jdo.option.ConnectionPassword</name><value>${HIVE_PASSWORD:-000000}</value></property>
EOF
)
  SCHEMA_TYPE=mysql
else
  mkdir -p "$HIVE_HOME/metastore_db"
  METASTORE_CONF=$(cat <<EOF
  <property><name>javax.jdo.option.ConnectionURL</name>
    <value>jdbc:derby:;databaseName=${HIVE_HOME}/metastore_db;create=true</value></property>
  <property><name>javax.jdo.option.ConnectionDriverName</name><value>org.apache.derby.jdbc.EmbeddedDriver</value></property>
EOF
)
  SCHEMA_TYPE=derby
fi

cat > "$HIVE_HOME/conf/hive-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
${METASTORE_CONF}
  <property><name>hive.metastore.warehouse.dir</name><value>/user/hive/warehouse</value></property>
  <property><name>hive.exec.scratchdir</name><value>/tmp/hive</value></property>
  <property><name>hive.metastore.schema.verification</name><value>false</value></property>
  <property><name>datanucleus.schema.autoCreateAll</name><value>true</value></property>
  <property><name>hive.exec.dynamic.partition</name><value>true</value></property>
  <property><name>hive.exec.dynamic.partition.mode</name><value>nonstrict</value></property>
  <property><name>hive.exec.max.dynamic.partitions</name><value>200</value></property>
  <property><name>hive.exec.mode.local.auto</name><value>true</value></property>
</configuration>
EOF

# Hive 3.1.3 自带 guava 19，Hadoop 3.3.6 要 27，不换会 NoSuchMethodError
if [ -f "$HIVE_HOME/lib/guava-19.0.jar" ]; then
  log "替换 Hive guava 19 → 27"
  rm -f "$HIVE_HOME/lib/guava-19.0.jar"
  cp "$HADOOP_HOME/share/hadoop/common/lib/guava-27.0-jre.jar" "$HIVE_HOME/lib/"
fi

# ---------- 6. 格式化并启动 HDFS ----------
export JAVA_HOME
export HADOOP_HOME
export PATH="$JAVA_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$PATH"
export HADOOP_CONF_DIR="$HADOOP_HOME/etc/hadoop"

if [ ! -d "$DATA_ROOT/name/current" ]; then
  log "格式化 NameNode"
  hdfs namenode -format -force -nonInteractive >/dev/null
fi

log "启动 HDFS"
hdfs --daemon start namenode || true
hdfs --daemon start datanode || true
if [ $WITH_YARN -eq 1 ]; then
  log "启动 YARN"
  yarn --daemon start resourcemanager || true
  yarn --daemon start nodemanager || true
fi
sleep 6
hdfs dfsadmin -report 2>/dev/null | grep -E "Live datanodes|Configured Capacity" || true

# ---------- 7. Hive 初始化 + 建库 ----------
if [ ! -d "$HIVE_HOME/metastore_db" ] || [ $METASTORE_MYSQL -eq 1 ]; then
  log "初始化 Hive 元数据（$SCHEMA_TYPE）"
  schematool -dbType "$SCHEMA_TYPE" -initSchema --verbose 2>&1 | tail -3 || \
  schematool -dbType "$SCHEMA_TYPE" -initSchema || true
fi

log "建 HDFS 目录与数仓库"
hdfs dfs -mkdir -p /campus/ods/{goods,user,order,event} /user/hive/warehouse /tmp/hive
hdfs dfs -chmod -R 777 /tmp/hive /user/hive/warehouse /campus || true
hive -e "CREATE DATABASE IF NOT EXISTS campus_ods COMMENT 'ODS 层：业务镜像与埋点原始数据'; CREATE DATABASE IF NOT EXISTS campus_dim COMMENT 'DIM 层：描述性维度'; CREATE DATABASE IF NOT EXISTS campus_dwd COMMENT 'DIM/DWD 层：维度表与明细事实'; CREATE DATABASE IF NOT EXISTS campus_dws COMMENT 'DWS 层：轻度汇总'; CREATE DATABASE IF NOT EXISTS campus_ads COMMENT 'ADS 层：应用报表与质检结果'"; 2>&1 | tail -2

log "安装完成"
echo "-----------------------------------------------"
echo "  source $(dirname "$0")/env.sh"
echo "  bash $(dirname "$0")/start-cluster.sh"
echo "  浏览器看 HDFS：http://localhost:9870"
echo "-----------------------------------------------"
