"""AI 商品描述生成：默认用离线规则模板（无需任何 API Key），
可选接入 OpenAI 兼容接口（配置 AI_API_KEY / AI_API_BASE / AI_MODEL 即启用）。

参考校易通的「AI 商品描述生成」能力，并保留其"未配置密钥时模板降级"的策略。
"""
import json
import urllib.request

from fastapi import APIRouter, Body, Depends

from ..config import CATEGORIES, AI_API_KEY, AI_API_BASE, AI_MODEL
from ..security import require_user

router = APIRouter(prefix="/api/ai", tags=["AI 能力"])

SCENES = {
    "digital": "自用闲置，功能完好，配件齐全，支持当面验机测试。",
    "commute": "日常通勤使用，车况/功能正常，已做基础保养，可现场试骑试用。",
    "appliance": "宿舍可用，功能正常，包装或配件尽量齐全，支持当面通电测试。",
    "book": "教材/资料完整，笔记仅作重点标注，不影响正常阅读使用。",
    "beauty": "仅少量使用，干净整洁，支持当面查看实物。",
    "sport": "器材完好无损坏，适合日常锻炼与社团活动，可现场试用。",
    "ticket": "票券真实有效，因时间冲突转让，可按约定方式交付。",
}


def _template_description(form: dict) -> str:
    title = str(form.get("title") or "").strip() or "这件闲置"
    cat_key = form.get("category") or "digital"
    cat = next((c for c in CATEGORIES if c["key"] == cat_key), None)
    cat_label = (cat["label"] if cat else "闲置好物").replace("闲置", "")
    condition = form.get("condition") or "九成新"
    campus = form.get("campus") or "东校区"
    try:
        price = float(form.get("price") or 0)
        origin = float(form.get("originPrice") or 0)
    except (TypeError, ValueError):
        price, origin = 0.0, 0.0
    discount = round(price / origin * 10, 1) if origin > 0 and price > 0 else 0
    if condition in ("全新", "几乎全新"):
        care = "几乎未使用，成色很新。"
    elif condition == "九成新":
        care = "使用痕迹轻微，成色保持得不错。"
    elif condition == "八成新":
        care = "有正常使用痕迹，功能不受影响。"
    else:
        care = "使用时间较长，成色一般但功能正常，价格已相应优惠。"
    parts = [
        f"{title}，" + (f"原价 {origin:g} 元，现 {price:g} 元（约 {discount} 折），" if discount
                       else f"售价 {price:g} 元，") + f"属于{cat_label}类。",
        care + SCENES.get(cat_key, SCENES["digital"]),
        f"交易地点在{campus}，支持校内当面交付，可先验货再付款。",
        "因毕业/换新/买重复闲置转出，诚心要的同学欢迎留言或私聊，非诚勿扰。",
    ]
    return "\n".join(parts)


def _llm_description(form: dict) -> str | None:
    """可选：配置环境变量后走 OpenAI 兼容接口；失败返回 None 自动降级。"""
    if not AI_API_KEY:
        return None
    base = AI_API_BASE
    model = AI_MODEL
    prompt = (
        "你是校园二手交易平台的商品描述助手。请根据以下商品信息写一段中文描述，"
        "包含成色、使用场景、交易方式，控制在 150 字以内，不要夸张宣传：\n"
        + json.dumps({k: form.get(k) for k in
                      ("title", "category", "condition", "campus", "price", "originPrice")},
                     ensure_ascii=False)
    )
    body = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "temperature": 0.7,
    }).encode("utf-8")
    try:
        req = urllib.request.Request(
            base + "/chat/completions", data=body,
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {AI_API_KEY}"},
        )
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        return data["choices"][0]["message"]["content"].strip()
    except Exception:
        return None


@router.post("/description")
def generate_description(payload: dict = Body(...), user=Depends(require_user)):
    """生成商品描述。必须登录：配了 AI_API_KEY 时这里是真实的外部计费调用，
    匿名也能刷等于把额度直接挂在公网上（模板降级时同样要走登录，口径一致）。"""
    form = payload.get("form") if isinstance(payload.get("form"), dict) else payload
    if not str(form.get("title") or "").strip():
        return {"ok": False, "msg": "请先填写商品标题"}
    llm_desc = _llm_description(form)
    if llm_desc:
        return {"ok": True, "desc": llm_desc, "source": "llm"}
    return {"ok": True, "desc": _template_description(form), "source": "template"}
