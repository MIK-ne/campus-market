package com.campus.flume.interceptor;

import com.alibaba.fastjson.JSONObject;
import org.apache.flume.Context;
import org.apache.flume.Event;
import org.apache.flume.interceptor.Interceptor;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/**
 * 业务增量落盘拦截器：给落盘文件名补时间戳与表名，便于后续按表增量导入。
 *
 * 只有两处与环境相关：
 *   1. 包名改为 com.campus
 *   2. 依赖 fastjson 取自 DataX 自带的 jar（102 无外网，没法拉 maven 依赖）
 */
public class TimestampAndTableNameInterceptor implements Interceptor {

    @Override
    public void initialize() {
    }

    @Override
    public Event intercept(Event event) {
        Map<String, String> headers = event.getHeaders();
        String log = new String(event.getBody(), StandardCharsets.UTF_8);
        JSONObject jsonObject = JSONObject.parseObject(log);
        Long ts = jsonObject.getLong("ts");
        // Maxwell 的 DML 事件 ts 是秒，Flume HDFSSink 要毫秒。缺 ts 的事件用当前时间。
        long timeMills = (ts == null || ts <= 0L) ? System.currentTimeMillis() : ts * 1000L;
        String tableName = jsonObject.getString("table");
        headers.put("timestamp", String.valueOf(timeMills));
        headers.put("tableName", tableName);
        return event;
    }

    @Override
    public List<Event> intercept(List<Event> events) {
        for (Event event : events) {
            intercept(event);
        }
        return events;
    }

    @Override
    public void close() {
    }

    public static class Builder implements Interceptor.Builder {
        @Override
        public Interceptor build() {
            return new TimestampAndTableNameInterceptor();
        }

        @Override
        public void configure(Context context) {
        }
    }
}
