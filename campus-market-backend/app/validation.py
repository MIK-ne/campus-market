# -*- coding: utf-8 -*-
"""接口层通用校验：把枚举值挡在写库之前，避免脏数据进入数仓。"""
from fastapi import HTTPException

from .config import CAMPUSES, CATEGORIES, CONDITIONS


def require_choice(value, allowed, field):
    if value not in allowed:
        raise HTTPException(status_code=400, detail="%s 取值非法" % field)


def category_key(value):
    require_choice(value, {x["key"] for x in CATEGORIES}, "类目")
    return value


def campus_name(value):
    require_choice(value, CAMPUSES, "校区")
    return value


def condition_name(value):
    require_choice(value, CONDITIONS, "成色")
    return value
