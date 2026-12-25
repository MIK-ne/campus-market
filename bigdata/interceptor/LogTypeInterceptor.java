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
 * 日志分流拦截器：把启动日志与页面日志分到不同 HDFS 目录。
 *
 * 日志模型是双日志：
 *   页面日志 —— 带 page 对象，一次页面浏览一条
 *   启动日志 —— 带 start 对象，一次启动一条（entry / loading_time / 广告字段）
 *
 * 两种日志都过同一个 Kafka topic，靠 body 里的字段判断类型，写进 header，
 * 再由 source selector 分流到两个 channel，分别落 page/ 和 start/ 目录。
 *
 * 放行规则：有 start 判为 start；否则有 page.page_id 判为 page；都不是就丢掉。
 */
public class LogTypeInterceptor implements Interceptor {

    public static final String HEADER = "logType";
    // 日志时间戳（body 顶层 ts，毫秒）。回放历史日志时靠它落到日志当天的分区，
    // 而不是落到回放执行的当天 —— 用日志自带时间戳解决零点漂移。
    public static final String HEADER_TS = "timestamp";
    // 分区日期 yyyy-MM-dd，由 ts 按东八区换算。sink 的 hdfs.path 直接用 %{dt}：
    // 实时日志落当天，30 天历史日志同时灌进来也各归各天，不用改配置文件。
    public static final String HEADER_DT = "dt";
    private static final java.text.SimpleDateFormat DF =
            new java.text.SimpleDateFormat("yyyy-MM-dd");
    static {
        DF.setTimeZone(java.util.TimeZone.getTimeZone("Asia/Shanghai"));
    }
    private static final Object DF_LOCK = new Object();
    public static final String TYPE_PAGE = "page";
    public static final String TYPE_START = "start";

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
            JsonObject common = root.has("common") && root.get("common").isJsonObject()
                    ? root.getAsJsonObject("common") : null;
            if (common == null) {
                return null;
            }
            if (!common.has("mid") || common.get("mid").isJsonNull()
                    || common.get("mid").getAsString().isEmpty()) {
                return null;
            }

            long ts = System.currentTimeMillis();
            try {
                if (root.has("ts") && !root.get("ts").isJsonNull()) {
                    ts = root.get("ts").getAsLong();
                    event.getHeaders().put(HEADER_TS, String.valueOf(ts));
                }
            } catch (Exception ignore) {
            }
            synchronized (DF_LOCK) {
                event.getHeaders().put(HEADER_DT, DF.format(new java.util.Date(ts)));
            }

            if (root.has("start") && root.get("start").isJsonObject()) {
                event.getHeaders().put(HEADER, TYPE_START);
                return event;
            }
            if (root.has("page") && root.get("page").isJsonObject()) {
                JsonObject page = root.getAsJsonObject("page");
                if (!page.has("page_id") || page.get("page_id").isJsonNull()
                        || page.get("page_id").getAsString().isEmpty()) {
                    return null;
                }
                event.getHeaders().put(HEADER, TYPE_PAGE);
                return event;
            }
            return null;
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
            return new LogTypeInterceptor();
        }

        @Override
        public void configure(Context context) {
        }
    }
}
