# -*- coding: utf-8 -*-
"""作业向导进度：五步就绪度唯一数据源。零 schema 改动。

前端作业向导页（wizard.js）唯一的数据接口：一次返回五步的完成度与
关键数字（复用具象聚合 container_detail / 批次治理统计 / 报告文件扫描），
数字与柜详情页、报告生成器同源，不各算各的。
"""
from fastapi import APIRouter

from tools.productlib.deps import con
from tools.productlib import store

router = APIRouter()


@router.get('/api/containers/{cid}/progress')
def api_container_progress(cid: str):
    """柜的向导进度。"""
    c = con()
    try:
        return store.container_progress(c, cid)
    finally:
        c.close()
