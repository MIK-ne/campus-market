"""前端埋点上报。

一次上报落一份：业务库 t_shop_event。
数仓不直接读它，而是由 bigdata/etl/1b_export_event.py 还原成 page.log / start.log
落到 HDFS —— 这样埋点和业务库同源，PV/UV 能一条条对账。

日志字段与 Hive 侧的解析 SQL（bigdata/sql/06_traffic.sql）严格对应：
    common.{ar,ba,ch,is_new,md,mid,os,uid,vc}
    page.{during_time,page_id,item}
    actions[0].{action_id,item,ts}
    ts（毫秒）
改字段必须两边同时改，否则 Hive 解析出来是 NULL。

埋点失败不能影响业务：写库包在 try 里，异常只打日志不上抛。
"""
from datetime import datetime
from typing import Optional

from fastapi import APIRouter, Depends, Request
from pydantic import BaseModel, Field

from ..db import execute, get_conn
from ..security import current_user

router = APIRouter(prefix="/api", tags=["埋点"])

# t_shop_event.page_id 是 varchar(32)，这里限长避免脏数据把日志写坏
MAX_PAGE = 32


class TrackIn(BaseModel):
    page_id: str = Field(..., max_length=MAX_PAGE, description="页面标识：home/list/detail/me/order/search/admin")
    page_name: Optional[str] = Field(None, max_length=32)
    referrer: Optional[str] = Field(None, max_length=32, description="上一个页面，空表示直接进入")
    channel: Optional[str] = Field(None, max_length=16, description="direct/category/search/share/scan")
    goods_id: Optional[int] = None
    keyword: Optional[str] = Field(None, max_length=40)
    stay_ms: Optional[int] = Field(0, ge=0, description="上一页停留毫秒")
    device: Optional[str] = Field(None, max_length=16, description="设备型号，如 MI 13")
    device_id: Optional[str] = Field(None, max_length=40, description="前端持久化的设备标识，UV 用它去重")
    city: Optional[str] = Field(None, max_length=20)
    event_type: Optional[str] = Field("page_view", max_length=16, description="page_view/favorite/order/search")
    session_id: Optional[str] = Field(None, max_length=32)
    is_new: Optional[int] = Field(0, description="是否首次访问")


def _ua_os(request: Request) -> str:
    ua = (request.headers.get("user-agent") or "").lower()
    if "android" in ua:
        return "Android"
    if "iphone" in ua or "ipad" in ua:
        return "iOS"
    if "windows" in ua:
        return "Windows"
    if "mac os" in ua:
        return "macOS"
    if "linux" in ua:
        return "Linux"
    return "unknown"


@router.post("/track")
def track(payload: TrackIn, request: Request,
          user=Depends(current_user), conn=Depends(get_conn)):
    """接收埋点事件。永远返回 200，避免前端因为埋点失败而报错。"""
    now = datetime.now()
    uid = user["id"] if user else None
    sid = payload.session_id or "anon"
    device = payload.device or "unknown"

    # ---- 1. 落业务库，后台可直接查 ----
    # is_new 是 Hive 侧判定「新老访客」的字段（导出成 page.log 的 common.is_new），必须写库；
    # 老库还没加列时回退到不含 is_new 的插入，不让埋点丢掉。
    try:
        execute(conn,
                """INSERT INTO t_shop_event
                   (session_id,user_id,event_type,page_id,page_name,referrer,channel,
                    goods_id,keyword,stay_ms,device,city,is_new,source,created_at)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,'web',%s)""",
                (sid, uid, payload.event_type, payload.page_id, payload.page_name,
                 payload.referrer, payload.channel, payload.goods_id, payload.keyword,
                 payload.stay_ms or 0, device, payload.city,
                 1 if payload.is_new else 0, now))
    except Exception as exc:
        try:
            execute(conn,
                    """INSERT INTO t_shop_event
                       (session_id,user_id,event_type,page_id,page_name,referrer,channel,
                        goods_id,keyword,stay_ms,device,city,created_at)
                       VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                    (sid, uid, payload.event_type, payload.page_id, payload.page_name,
                     payload.referrer, payload.channel, payload.goods_id, payload.keyword,
                     payload.stay_ms or 0, device, payload.city, now))
        except Exception as exc2:  # 埋点不能拖垮业务接口
            print(f"[track] 写 t_shop_event 失败: {exc2}（首次错误: {exc}）")

    return {"ok": True}
