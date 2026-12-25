package com.campus.flume.interceptor;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import org.apache.flume.Context;
import org.apache.flume.Event;
import org.apache.flume.interceptor.Interceptor;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * 埋点日志 ETL 拦截器。
 *
 * 在数据进入 Channel 之前把脏数据丢掉，
 * 别让垃圾流进 Kafka 和 HDFS。这里用 Flume 自带的 gson，
 * 省掉一个依赖。
 *
 * 放行的条件（四条都满足）：
 *   1. 整行是合法 JSON 对象
 *   2. 有 common 子对象
 *   3. common.mid 非空（这是 UV 的统计口径，没有它后面算不出 UV）
 *   4. 有 page 子对象且 page.page_id 非空
 * 放行时补两样东西：缺 ts 就补服务器时间，common 里打 etl_ok=1 便于排查。
 *
 * 注意：拦截器丢数据是静默的，只有 Channel 计数看得出差异，别指望日志里有 ERROR。
 */
public class CampusETLInterceptor implements Interceptor {

    @Override
    public void initialize() {
    }

    @Override
    public void close() {
    }

    @Override
    public Event intercept(Event event) {
        String body = new String(event.getBody(), StandardCharsets.UTF_8);
        if (body == null || body.trim().isEmpty()) {
            return null;
        }
        try {
            JsonObject root = new JsonParser().parse(body).getAsJsonObject();
            if (root == null) {
                return null;
            }
            if (!root.has("common") || !root.get("common").isJsonObject()) {
                return null;
            }
            JsonObject common = root.getAsJsonObject("common");
            if (!common.has("mid") || common.get("mid").isJsonNull()
                    || common.get("mid").getAsString().isEmpty()) {
                return null;
            }
            // page.log 与 start.log 走同一条 Flume 链路：只认 page 会把启动日志全丢光。
            boolean hasPage = false;
            if (root.has("page") && root.get("page").isJsonObject()) {
                JsonObject page = root.getAsJsonObject("page");
                hasPage = page.has("page_id") && !page.get("page_id").isJsonNull()
                        && !page.get("page_id").getAsString().isEmpty();
            }
            boolean hasStart = root.has("start") && root.get("start").isJsonObject();
            if (!hasPage && !hasStart) {
                return null;
            }

            if (!root.has("ts") || root.get("ts").isJsonNull()) {
                root.addProperty("ts", System.currentTimeMillis());
            }
            common.addProperty("etl_ok", 1);

            event.setBody(root.toString().getBytes(StandardCharsets.UTF_8));
            event.getHeaders().put("etl", "ok");
            return event;
        } catch (Exception e) {
            return null;
        }
    }

    @Override
    public List<Event> intercept(List<Event> events) {
        List<Event> out = new ArrayList<Event>(events.size());
        for (Event event : events) {
            Event r = intercept(event);
            if (r != null) {
                out.add(r);
            }
        }
        return out;
    }

    public static class Builder implements Interceptor.Builder {
        @Override
        public Interceptor build() {
            return new CampusETLInterceptor();
        }

        @Override
        public void configure(Context context) {
        }
    }
}
