"""商品：首页分区、筛选列表、详情、发布编辑删除、审核上下架、图片上传。"""
import base64
import hashlib
import io
import math
import uuid
from datetime import datetime
from pathlib import Path

from fastapi import APIRouter, Body, Depends, File, HTTPException, Query, UploadFile

from ..config import IMG_MAX, MAX_IMAGES, PAGE_SIZE, UPLOAD_DIR, UPLOAD_PREFIX
from ..cache import invalidate
from ..db import execute, get_conn, one, rows, transaction
from ..refund import cancel_orders
from ..security import can_manage_item, current_user, require_admin, require_user
from ..serializers import category_dict, item_dict, items_dict
from ..validation import campus_name, category_key, condition_name

try:                       # 没装 Pillow 就只原样落盘，上传接口不能因此挂掉
    from PIL import Image, ImageOps
except Exception:          # pragma: no cover
    Image = None

router = APIRouter(tags=["商品"])

from ..config import GOODS_VISIBLE

PUBLIC_WHERE = GOODS_VISIBLE


@router.get("/api/items/blocks")
def item_blocks(limit: int = 6, user=Depends(current_user), conn=Depends(get_conn)):
    """首页 7 个分类分区，每类最新 limit 件在售商品。"""
    cats = rows(conn, "SELECT * FROM t_shop_catelog WHERE status=0 ORDER BY id")
    out = []
    for cat in cats:
        where = PUBLIC_WHERE + " AND category=%s"
        items = rows(conn,
                     f"SELECT * FROM t_shop_goods WHERE {where} ORDER BY created_at DESC LIMIT %s",
                     (cat["cat_key"], limit))
        total = one(conn, f"SELECT COUNT(*) AS n FROM t_shop_goods WHERE {where}",
                    (cat["cat_key"],))["n"]
        out.append({"cat": category_dict(cat), "items": items_dict(conn, items, user, light=False),
                    "total": int(total)})
    return out


@router.get("/api/items")
def list_items(
    keyword: str | None = Query(None, alias="keyword"),
    q: str | None = None,
    category: str | None = None,
    condition: str | None = None,
    cond: str | None = None,
    min_price: str | None = Query(None, alias="min"),
    max_price: str | None = Query(None, alias="max"),
    sort: str = "latest",
    scope: str = "public",
    status: str | None = None,
    shelf: str | None = None,
    trade_status: str | None = Query(None, alias="tradeStatus"),
    seller_id: int | None = Query(None, alias="sellerId"),
    page: int = 1,
    page_size: int = Query(PAGE_SIZE, alias="pageSize"),
    user=Depends(current_user),
    conn=Depends(get_conn),
):
    """关键词 + 分类 + 成色 + 价格筛选，支持 public / mine / admin 三种范围。"""
    where, params = ["1=1"], []
    if scope == "mine":
        if not user:
            raise HTTPException(status_code=401, detail="请先登录")
        where.append("seller_id=%s")
        params.append(user["id"])
    elif scope == "admin":
        if not user or int(user["power"]) < 90:
            raise HTTPException(status_code=403, detail="需要管理员权限")
    else:
        where.append(PUBLIC_WHERE)

    if status:
        where.append("audit_status=%s")
        params.append(status)
    if shelf:
        where.append("shelf=%s")
        params.append(shelf)
    if trade_status:
        where.append("trade_status=%s")
        params.append(trade_status)
    if category:
        where.append("category=%s")
        params.append(category)
    cond_value = condition or cond
    if cond_value:
        where.append("condition_name=%s")
        params.append(cond_value)
    if seller_id is not None:
        where.append("seller_id=%s")
        params.append(seller_id)

    kw = (keyword or q or "").strip()
    if kw:
        # 全文检索走 ngram 倒排（ft_goods_text），比 title LIKE '%kw%' 全表扫快一个数量级。
        # 约束：ngram_token_size=2，单字搜不到（"+书" 命中 0），所以长度 1 回退 LIKE。
        # Boolean 模式的操作符要先剔掉，否则用户输入 "+" "(" 之类会直接语法报错。
        safe = "".join(ch for ch in kw if ch not in '+-<>()~*"@')
        if len(safe) >= 2:
            # 英文/数字用前缀匹配（iPhone*），中文用必含（+四级）
            term = f"{safe}*" if safe.isascii() else f"+{safe}"
            where.append("MATCH(title, description) AGAINST (%s IN BOOLEAN MODE)")
            params.append(term)
        elif safe:
            like = f"%{safe}%"
            where.append("(title LIKE %s OR description LIKE %s)")
            params.extend([like, like])
        else:
            # 只输入了 Boolean 操作符（+ - ( ) * 等），不是有效关键词，返回空集而不是忽略条件
            where.append("1=0")
    try:
        if min_price not in (None, ""):
            where.append("price>=%s")
            params.append(float(min_price))
        if max_price not in (None, ""):
            where.append("price<=%s")
            params.append(float(max_price))
    except ValueError as exc:
        raise HTTPException(status_code=400, detail="价格区间必须是数字") from exc

    sort_sql = {
        "latest": "created_at DESC",
        "priceAsc": "price ASC",
        "priceDesc": "price DESC",
        "hot": "views DESC",
    }.get(sort, "created_at DESC")

    clause = " AND ".join(where)
    total = int(one(conn, f"SELECT COUNT(*) AS n FROM t_shop_goods WHERE {clause}", params)["n"])
    size = max(1, min(page_size, 100))
    pages = max(1, math.ceil(total / size))
    current = min(max(1, page), pages)
    items = rows(conn,
                 f"SELECT * FROM t_shop_goods WHERE {clause} ORDER BY {sort_sql} LIMIT %s OFFSET %s",
                 params + [size, (current - 1) * size])
    data = items_dict(conn, items, user, light=False)
    # 后台商品管理要显示「发布者共 N 件」，按本页卖家一次 GROUP BY，避免前端拿全量数据数
    if data:
        sids = sorted({d["sellerId"] for d in data})
        ph = ",".join(["%s"] * len(sids))
        cnt = {r["seller_id"]: int(r["n"]) for r in rows(
            conn, f"SELECT seller_id, COUNT(*) AS n FROM t_shop_goods "
                  f"WHERE seller_id IN ({ph}) GROUP BY seller_id", sids)}
        # public_user_dict 把 phone pop 掉了（普通用户不该拿到别人手机号），
        # 但审核页要打电话联系卖家，所以只给 admin 范围单独补一列。
        phone = {}
        if scope == "admin":
            phone = {r["id"]: (r["phone"] or "") for r in rows(
                conn, f"SELECT id, phone FROM t_shop_user WHERE id IN ({ph})", sids)}
        for d in data:
            d["sellerItemCount"] = cnt.get(d["sellerId"], 0)
            if scope == "admin":
                d["sellerPhone"] = phone.get(d["sellerId"], "")

    return {"rows": data, "total": total, "pages": pages, "page": current}


@router.get("/api/items/{item_id}/recommend")
def recommend(item_id: int, n: int = 4, user=Depends(current_user), conn=Depends(get_conn)):
    """看了又看：三路召回 + 加权打分。

    为什么不用协同过滤：库里的浏览记录是造数脚本按概率随机撒的，没有真实偏好结构，
    算出来的 item-item 相似度是噪声。改用商品自身的真实属性（类目/校区/价格/新鲜度/热度）打分，
    结果可解释，也经得起"这两个商品为什么推给我"的追问。
    """
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return []
    price = float(item["price"] or 0)

    # 三路召回并成一次查询：同类目 / 同校区 / 同价格带(±50%)，排除自己
    cand = rows(conn, f"""
        SELECT g.*,
               (g.category = %s)      AS same_cat,
               (g.campus  = %s)      AS same_campus,
               ABS(g.price - %s)     AS price_gap,
               DATEDIFF(NOW(), g.created_at) AS age_days,
               IFNULL(g.views, 0)    AS vw
        FROM t_shop_goods g
        WHERE {PUBLIC_WHERE} AND g.id <> %s
          AND (g.category = %s OR g.campus = %s
               OR g.price BETWEEN %s AND %s)
        ORDER BY g.created_at DESC
        LIMIT 200
    """, (item["category"], item["campus"], price,
          item_id, item["category"], item["campus"],
          price * 0.5, max(price * 1.5, price + 1)))

    def score(g):
        s = 0.0
        if g["same_cat"]:
            s += 0.35                      # 类目一致，权重最大
        if g["same_campus"]:
            s += 0.10                      # 同校区，面交方便
        age = int(g["age_days"] or 0)
        s += 0.25 * max(0.0, 1 - age / 30.0)            # 新鲜度：30 天线性衰减到 0
        s += 0.18 * min(1.0, (g["vw"] or 0) / 300.0)    # 热度：300 次浏览封顶
        s += 0.12 * max(0.0, 1 - abs(g["price_gap"]) / max(price * 0.5, 1.0))  # 价格契合
        return s

    cand.sort(key=lambda g: (score(g), g["created_at"]), reverse=True)
    return items_dict(conn, cand[:max(1, min(n, 12))], user, light=True)


# 同一用户在同一商品上的重复访问只计一次浏览量的时间窗：详情页每次渲染都会上报，
# 没有这个窗口，刷新 500 次 views 就 +500，热榜排序（items.py 的 "hot": views DESC）能被单账号刷上去。
VIEW_DEDUP_SEC = 30 * 60


@router.post("/api/items/{item_id}/view")
def view_item(item_id: int, user=Depends(current_user), conn=Depends(get_conn)):
    """详情页访问：只有对普通访客可见的商品才计浏览量，同时为登录用户写浏览历史。

    - 商品不存在 / 未过审 / 已下架：404，不涨 views、不写历史，历史表里不会出现
      指向空商品的条目。
    - 卖家与管理员预览自己的商品不计 views，避免自刷。
    - 同一用户 VIEW_DEDUP_SEC 内重复打开同一商品只计一次；匿名访问没有身份可比，
      仍按次计（真实流量里匿名只占少数）。
    """
    item = one(conn, "SELECT id, seller_id, audit_status, shelf FROM t_shop_goods WHERE id=%s",
               (item_id,))
    if not item:
        raise HTTPException(status_code=404, detail="商品不存在")
    visible = item["audit_status"] == "on" and item["shelf"] != "off"
    manager = can_manage_item(user, item)
    if not visible and not manager:
        raise HTTPException(status_code=404, detail="无法查看该商品")

    counted = False
    with transaction(conn):
        if visible and not manager:
            counted = True
            if user:
                last = one(conn, "SELECT viewed_at FROM t_shop_history "
                                 "WHERE user_id=%s AND goods_id=%s", (user["id"], item_id))
                last_at = (last or {}).get("viewed_at")
                counted = last_at is None or \
                    (datetime.now() - last_at).total_seconds() >= VIEW_DEDUP_SEC
            if counted:
                execute(conn, "UPDATE t_shop_goods SET views=views+1 WHERE id=%s", (item_id,))
        if user:
            execute(conn, "DELETE FROM t_shop_history WHERE user_id=%s AND goods_id=%s",
                    (user["id"], item_id))
            execute(conn,
                    "INSERT INTO t_shop_history(user_id,goods_id,viewed_at) VALUES(%s,%s,%s)",
                    (user["id"], item_id, datetime.now()))
            execute(conn,
                    "DELETE FROM t_shop_history WHERE user_id=%s AND id NOT IN "
                    "(SELECT id FROM (SELECT id FROM t_shop_history WHERE user_id=%s "
                    "ORDER BY viewed_at DESC LIMIT 200) t)", (user["id"], user["id"]))
    return {"ok": True, "counted": counted}


@router.get("/api/items/{item_id}")
def get_item(item_id: int, user=Depends(current_user), conn=Depends(get_conn)):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        raise HTTPException(status_code=404, detail="商品不存在")
    visible = item["audit_status"] == "on" and item["shelf"] != "off"
    if not visible and not can_manage_item(user, item):
        raise HTTPException(status_code=404, detail="无法查看该商品")
    return item_dict(conn, item, user)


def _item_payload(payload: dict):
    title = str(payload.get("title") or "").strip()
    price = payload.get("price")
    desc = str(payload.get("desc") or payload.get("description") or "").strip()
    if not title:
        return None, "请填写商品标题"
    if len(title) > 100:
        return None, "商品标题不要超过 100 字"
    try:
        price = float(price)
    except (TypeError, ValueError):
        return None, "请填写正确的价格"
    if not math.isfinite(price) or price <= 0 or price > 99999999.99:
        return None, "请填写正确的价格"
    if not desc:
        return None, "请填写商品描述，便于同学了解成色和配件"
    if len(desc) > 5000:
        return None, "商品描述不要超过 5000 字"
    origin = payload.get("originPrice")
    try:
        origin = float(origin) if origin not in (None, "") else None
    except (TypeError, ValueError):
        return None, "原价格式不正确"
    if origin is not None and (not math.isfinite(origin) or origin < price or origin > 99999999.99):
        return None, "原价不应低于售价，且不能超出允许范围"
    images = payload.get("images") or []
    if not isinstance(images, list) or len(images) > MAX_IMAGES:
        return None, f"最多上传 {MAX_IMAGES} 张图片"
    # 兼容两种写法：["/static/..."] 与 [{"name":..,"src":..}]，统一成 dict
    # 只允许已上传到本服务器的图片路径；拒绝 dataURL / 外部 URL 直接入库
    normalized = []
    for im in images:
        if isinstance(im, str):
            src, name = im.strip(), ""
        elif isinstance(im, dict):
            src = str(im.get("src") or im.get("imgUrl") or "").strip()
            raw_name = str(im.get("name") or "").strip()
            name = _safe_img_name(raw_name) if raw_name else ""
        else:
            return None, "图片格式不正确"
        if src and not src.startswith(UPLOAD_PREFIX):
            return None, "图片必须先上传，不能直接使用外部地址"
        if src and (".." in src or "\\" in src or "?" in src or "#" in src):
            return None, "图片路径不合法"
        if src:
            normalized.append({"name": name, "src": src})
    if len(normalized) != len(images):
        return None, "图片格式不正确"
    return {
        "title": title, "price": price, "origin": origin, "desc": desc,
        "category": category_key(payload.get("category") or "digital"),
        "condition": condition_name(payload.get("condition") or "九成新"),
        "campus": campus_name(payload.get("campus") or "东校区"),
        "images": normalized,
    }, None


IMG_EXT_WHITELIST = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp"}


def _safe_img_name(name) -> str:
    """把客户端传来的文件名收敛成「纯文件名 + 白名单扩展名」，否则换成随机名。

    删除商品时会 (UPLOAD_DIR / name).unlink()，所以这里做三件事：
      1) 只取 basename，且必须与原始字符串完全一致（滤掉 ../ 与绝对路径）
      2) 扩展名必须在白名单里
      3) resolve 之后父目录必须仍是 UPLOAD_DIR
    """
    raw = str(name or "").strip().replace("\\", "/")
    base = Path(raw).name
    fallback = uuid.uuid4().hex + ".jpg"
    if not base or base != raw or base in (".", ".."):
        return fallback
    if Path(base).suffix.lower() not in IMG_EXT_WHITELIST:
        return fallback
    try:
        if (UPLOAD_DIR / base).resolve().parent != UPLOAD_DIR.resolve():
            return fallback
    except OSError:
        return fallback
    return base


def _unlink_img(name, conn=None):
    """删磁盘图片时的唯一入口：名字不合法或已跳出 UPLOAD_DIR 就不碰。

    图片是内容寻址命名的（sha256 前 24 位），两个商品上传同一张图会共用同一个文件。
    删除任一商品前必须确认这张图已经没有任何 t_shop_image 行在引用，
    否则会把另一件商品的主图删成 404。
    """
    safe = _safe_img_name(name)
    if safe != name:          # 库里存着脏名字，直接跳过，不做任何文件操作
        return
    if conn is not None:
        try:
            still = one(conn, "SELECT COUNT(*) AS n FROM t_shop_image WHERE img_name=%s",
                        (safe,))["n"]
            if int(still) > 0:
                return        # 还有别的商品在用这个文件，留着
        except Exception:
            return            # 查不了就别删，宁可留垃圾也不要误删
    try:
        if (UPLOAD_DIR / _thumb_name(safe)).exists():
            (UPLOAD_DIR / _thumb_name(safe)).unlink(missing_ok=True)
    except Exception:
        pass
    try:
        (UPLOAD_DIR / safe).unlink(missing_ok=True)
    except OSError:
        pass


def _save_images(conn, item_id: int, images: list):
    # 记录即将被替换掉的旧图片，供调用方在事务提交后清理磁盘
    old_names = [r["img_name"] for r in rows(
        conn, "SELECT img_name FROM t_shop_image WHERE goods_id=%s", (item_id,))]
    execute(conn, "DELETE FROM t_shop_image WHERE goods_id=%s", (item_id,))
    for im in images[:MAX_IMAGES]:
        if isinstance(im, str):
            im = {"src": im}
        name = str(im.get("name") or uuid.uuid4().hex + ".jpg")
        src = str(im.get("src") or im.get("imgUrl") or "")
        if not src:
            continue
        execute(conn,
                "INSERT INTO t_shop_image(goods_id,img_name,img_url) VALUES(%s,%s,%s)",
                (item_id, name, src))
    return old_names


@router.post("/api/items")
def publish(payload: dict = Body(...), user=Depends(require_user), conn=Depends(get_conn)):
    data, err = _item_payload(payload)
    if err:
        return {"ok": False, "msg": err}
    with transaction(conn):
        cur = conn.cursor()
        cur.execute(
            "INSERT INTO t_shop_goods(title,price,origin_price,category,condition_name,campus,"
            "seller_id,audit_status,audit_note,shelf,trade_status,views,description,created_at,updated_at) "
            "VALUES(%s,%s,%s,%s,%s,%s,%s,'pending','','on','available',0,%s,%s,%s)",
            (data["title"], data["price"], data["origin"], data["category"], data["condition"],
             data["campus"], user["id"], data["desc"], datetime.now(), datetime.now()))
        item_id = cur.lastrowid
        cur.close()
        _save_images(conn, item_id, data["images"])
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    invalidate("counts")  # 在售数/角标已变，清缓存
    return {"ok": True, "msg": "发布成功，等待审核", "item": item_dict(conn, item, user)}


@router.put("/api/items/{item_id}")
def update_item(item_id: int, payload: dict = Body(...),
                user=Depends(require_user), conn=Depends(get_conn)):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return {"ok": False, "msg": "商品不存在"}
    if not can_manage_item(user, item):
        return {"ok": False, "msg": "只能编辑自己发布的商品"}
    if item["trade_status"] != "available":
        return {"ok": False, "msg": "有进行中订单或已售出，不能编辑"}
    data, err = _item_payload(payload)
    if err:
        return {"ok": False, "msg": err}
    with transaction(conn):
        execute(conn,
                "UPDATE t_shop_goods SET title=%s,price=%s,origin_price=%s,category=%s,"
                "condition_name=%s,campus=%s,description=%s,audit_status='pending',audit_note='',"
                "updated_at=%s WHERE id=%s",
                (data["title"], data["price"], data["origin"], data["category"], data["condition"],
                 data["campus"], data["desc"], datetime.now(), item_id))
        old_names = _save_images(conn, item_id, data["images"])
    # 清掉确实被替换掉的旧图片文件（仍在新列表里的保留）
    kept = {str(im.get("name") or "") for im in data["images"]}
    for name in old_names:
        if name not in kept:
            _unlink_img(name, conn)
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    invalidate("counts")  # 在售数/角标已变，清缓存
    return {"ok": True, "msg": "修改已保存，重新进入待审核", "item": item_dict(conn, item, user)}


@router.delete("/api/items/{item_id}")
def remove_item(item_id: int, user=Depends(require_user), conn=Depends(get_conn)):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item or not can_manage_item(user, item):
        return {"ok": False, "msg": "商品不存在或无权操作"}
    # 先记下磁盘文件名，事务提交成功后再删文件（避免回滚后图片丢失）
    img_names = [r["img_name"] for r in rows(
        conn, "SELECT img_name FROM t_shop_image WHERE goods_id=%s", (item_id,))]
    with transaction(conn):
        # 走统一入口：只改订单状态不落退款单，数仓退款额会漏掉这一批
        cancel_orders(conn, "goods_id=%s", (item_id,),
                      by="system", reason="商品已被卖家删除")
        execute(conn, "DELETE FROM t_shop_comment WHERE goods_id=%s", (item_id,))
        execute(conn, "DELETE FROM t_shop_favorite WHERE goods_id=%s", (item_id,))
        execute(conn, "DELETE FROM t_shop_history WHERE goods_id=%s", (item_id,))
        execute(conn, "DELETE FROM t_shop_image WHERE goods_id=%s", (item_id,))
        execute(conn, "DELETE FROM t_shop_goods WHERE id=%s", (item_id,))
    for name in img_names:
        _unlink_img(name, conn)
    invalidate("counts")  # 在售数/角标已变，清缓存
    return {"ok": True}


@router.put("/api/items/{item_id}/shelf")
def set_shelf(item_id: int, payload: dict = Body(...), user=Depends(require_user),
              conn=Depends(get_conn)):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return {"ok": False, "msg": "商品不存在"}
    if not can_manage_item(user, item):
        return {"ok": False, "msg": "只能操作自己发布的商品"}
    shelf = payload.get("shelf")
    if shelf not in ("on", "off"):
        return {"ok": False, "msg": "上下架状态不合法"}
    # 上架必须重新过审：待审核/已拒绝的商品不能被卖家自己点上线绕过审核
    if shelf == "on" and item["audit_status"] != "on":
        return {"ok": False, "msg": "该商品还未通过审核，不能上架"}
    if shelf == "off" and item["trade_status"] == "reserved":
        return {"ok": False, "msg": "该商品有进行中的订单，先处理订单再下架"}
    if shelf == "off" and item["trade_status"] == "sold":
        return {"ok": False, "msg": "已售出的商品无需下架"}
    execute(conn, "UPDATE t_shop_goods SET shelf=%s,updated_at=%s WHERE id=%s",
            (shelf, datetime.now(), item_id))
    invalidate("counts")  # 在售数/角标已变，清缓存
    return {"ok": True, "item": item_dict(conn, one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,)), user)}


@router.put("/api/items/{item_id}/audit")
def audit_item(item_id: int, payload: dict = Body(...), admin=Depends(require_admin),
               conn=Depends(get_conn)):
    item = one(conn, "SELECT * FROM t_shop_goods WHERE id=%s", (item_id,))
    if not item:
        return {"ok": False, "msg": "商品不存在"}
    # bool("false") 在 Python 里是 True：前端/脚本传字符串 "false" 会把商品审核通过。
    # 先按字符串白名单解析，再退回真值判断。
    raw_pass = payload.get("pass")
    if isinstance(raw_pass, str):
        passed = raw_pass.strip().lower() in ("1", "true", "yes", "on", "pass")
    else:
        passed = bool(raw_pass)
    note = "" if passed else str(payload.get("note") or "内容不符合平台规范").strip()
    execute(conn,
            "UPDATE t_shop_goods SET audit_status=%s,audit_note=%s,updated_at=%s WHERE id=%s",
            ("on" if passed else "rejected", note, datetime.now(), item_id))
    invalidate("counts")  # 在售数/角标已变，清缓存
    return {"ok": True}


# ---------------------------- 图片上传 ----------------------------

# 常见图片的真实文件头（不信任浏览器上报的 content_type，它可伪造）
_IMAGE_MAGIC = (
    (b"\xff\xd8\xff", ".jpg"),                       # JPEG
    (b"\x89PNG\r\n\x1a\n", ".png"),                  # PNG
    (b"GIF87a", ".gif"), (b"GIF89a", ".gif"),        # GIF
    (b"RIFF", ".webp"),                              # WEBP（下面再校验 WEBP 标记）
    (b"BM", ".bmp"),                                 # BMP
)


def _detect_image_ext(data: bytes):
    """按文件头识别真实图片类型，返回扩展名；非图片返回 None。"""
    for magic, ext in _IMAGE_MAGIC:
        if data.startswith(magic):
            if ext == ".webp":
                return ".webp" if data[8:12] == b"WEBP" else None
            return ext
    return None


_MAX_EDGE = 1600       # 详情页按原图展示，长边 1600 已经够锐
_THUMB_EDGE = 480      # 列表页用缩略图，首屏体积能降一个数量级


def _shrink(data: bytes, ext: str) -> bytes:
    """按长边 1600 重压。GIF 不动（重压会丢动画）；压完反而更大就保留原图。"""
    if Image is None or ext == ".gif":
        return data
    try:
        img = Image.open(io.BytesIO(data))
        img = ImageOps.exif_transpose(img)
        if max(img.size) <= _MAX_EDGE and len(data) <= 600 * 1024:
            return data
        img.thumbnail((_MAX_EDGE, _MAX_EDGE), Image.LANCZOS)
        buf = io.BytesIO()
        if ext == ".png":
            img.save(buf, "PNG", optimize=True)
        elif ext == ".webp":
            img.save(buf, "WEBP", quality=85, method=4)
        else:
            if img.mode in ("RGBA", "P", "LA"):
                img = img.convert("RGB")
            img.save(buf, "JPEG", quality=85, optimize=True, progressive=True)
        out = buf.getvalue()
        return out if len(out) < len(data) else data
    except Exception:
        return data


def _thumb_name(name: str) -> str:
    return name.rsplit(".", 1)[0] + "_t.jpg"


def _make_thumb(path, name: str, ext: str) -> None:
    """顺手生成 480px 缩略图，失败就算了，不能影响主流程。"""
    if Image is None or ext == ".gif":
        return
    tpath = UPLOAD_DIR / _thumb_name(name)
    if tpath.exists():
        return
    try:
        img = Image.open(path)
        img = ImageOps.exif_transpose(img)
        img.thumbnail((_THUMB_EDGE, _THUMB_EDGE), Image.LANCZOS)
        if img.mode in ("RGBA", "P", "LA"):
            img = img.convert("RGB")
        img.save(tpath, "JPEG", quality=80, optimize=True)
    except Exception:
        pass


def _save_bytes(data: bytes, ext: str):
    if not data:
        raise HTTPException(status_code=400, detail="图片内容为空")
    if len(data) > IMG_MAX:
        raise HTTPException(status_code=400, detail="单张图片不能超过 10MB")
    real_ext = _detect_image_ext(data)
    if not real_ext:
        raise HTTPException(status_code=400, detail="文件内容不是有效的图片")
    data = _shrink(data, real_ext)
    # 内容寻址：同一张图重复上传直接命中已有文件，文件名即指纹，可永久缓存
    name = hashlib.sha256(data).hexdigest()[:24] + real_ext
    path = UPLOAD_DIR / name
    if not path.exists():
        path.write_bytes(data)
    _make_thumb(path, name, real_ext)
    return {"name": name, "src": UPLOAD_PREFIX + name,
            "thumb": UPLOAD_PREFIX + _thumb_name(name), "size": len(data)}


@router.post("/api/upload")
async def upload_image(file: UploadFile = File(...), user=Depends(require_user)):
    if not (file.content_type or "").startswith("image/"):
        raise HTTPException(status_code=400, detail="只能上传图片文件")
    data = await file.read(IMG_MAX + 1)
    ext = "." + ((file.filename or "jpg").split(".")[-1].lower())
    if ext not in (".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp"):
        ext = ".jpg"
    return _save_bytes(data, ext)


@router.post("/api/upload/base64")
def upload_base64(payload: dict = Body(...), user=Depends(require_user)):
    """兼容前端原型里的 canvas dataURL。"""
    src = str(payload.get("src") or "")
    if not src.startswith("data:image/"):
        raise HTTPException(status_code=400, detail="请上传图片的 data URL")
    # base64 比原图大 1/3，先按字符串长度掐掉明显超限的，避免先 decode 再判断（那时候内存已经吃掉了）
    if len(src) > IMG_MAX * 4 // 3 + 1024:
        raise HTTPException(status_code=413, detail="图片过大，请压缩到 10MB 以内")
    header, _, b64 = src.partition(",")
    mime = header.split(";")[0].replace("data:", "")
    if not mime.startswith("image/"):
        raise HTTPException(status_code=400, detail="只能上传图片文件")
    ext = "." + mime.split("/")[-1].replace("jpeg", "jpg")
    try:
        data = base64.b64decode(b64)
    except Exception as exc:
        raise HTTPException(status_code=400, detail="图片数据无法解析") from exc
    return _save_bytes(data, ext)
