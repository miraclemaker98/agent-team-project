"""Read the repository's published JSON snapshot without executing page scripts."""
import json
import re
from decimal import Decimal
from pathlib import Path


def read_snapshot(folder: Path):
    files = sorted(folder.rglob("江苏省公共资源交易情况汇总快照_*.html"))
    if not files:
        raise FileNotFoundError("请同时检出仓库 Background-information 下的原始 HTML 快照")
    content = files[-1].read_text(encoding="utf-8-sig")
    marker = re.search(r"\bconst\s+DATA\s*=\s*", content)
    if not marker:
        raise ValueError("无法识别原始快照格式")
    data, _ = json.JSONDecoder().raw_decode(content, marker.end())
    for item in data["all"]:
        stage = item["cat"]
        if "招标公告" in stage:
            stage = "招标公告"
        elif stage not in ("采购公告", "采购计划", "资格预审公告"):
            continue
        amount = item.get("a")
        label = item.get("ak")
        scope = item.get("cal")
        value = float(Decimal(str(amount)) * 10000) if amount and amount > 0 else None
        kind = {
            "预算金额": "预算",
            "合同估算价": "估算",
            "估算价": "估算",
            "招标控制价": "最高限价",
            "最高限价": "最高限价",
        }.get(label)
        yield {
            "title": item["t"], "stage": stage, "source_url": item["u"],
            "city_name": item["c"].removesuffix("市"), "district_name": item.get("di"),
            "publish_date": item["d"], "project_code": None, "tenderer_name_raw": None,
            "deadline_at": None, "is_latest_stage": True, "is_amount_anomaly": False,
            "amount_raw_text": f"{label} {amount}万元" if value else "",
            "section_amount_type": kind,
            "section_amount_yuan": value if scope == "标段" and kind else None,
            "project_total_yuan": value if scope == "总投资" else None,
        }
