# Flume 环境变量。虚拟机里 Flume 自带 flume-env.sh 已经配好，本文件仅作参考，不要覆盖它。
for c in /opt/module/java /usr/lib/jvm/java-8-openjdk-amd64 /usr/lib/jvm/java-1.8.0-openjdk \
         /usr/lib/jvm/java-1.8.0 /opt/module/jdk1.8.0_212; do
  if [ -x "$c/bin/java" ]; then export JAVA_HOME="$c"; break; fi
done

export JAVA_OPTS="-Xms256m -Xmx512m"
# 先虚拟机后自装
for d in /opt/module/hadoop /opt/hadoop-3.3.6; do
  [ -d "$d" ] && export HADOOP_HOME="$d" && export HADOOP_CONF_DIR="$d/etc/hadoop" && break
done
