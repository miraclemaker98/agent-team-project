"""GitHub runner entry points. Never store secrets in the state branch."""
import concurrent.futures
import json
from html import escape
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT.parents[1] / "state"
MSG = ROOT / "messages"


def read(path):
    return json.loads(path.read_text("utf8"))


def collect():
    previous = read(STATE / "feed.json")
    shutil.copyfile(STATE / "feed.json", MSG / "feed.json")
    os.environ.update(TENDER_RUN="cloud", BOARD_PARTIAL="1")
    def scrape(name):
        try:
            subprocess.run([sys.executable, "-u", f"messages/{name}.py"], cwd=ROOT,
                           check=True, timeout=2100)
        except (subprocess.SubprocessError, OSError):
            print(f"::warning::{name} unavailable. Preserving previous data.")
            (MSG / (name+".json")).write_text("[]")
        return read(MSG / (name+".json"))
    remote = None
    if os.environ.get("BOARD_SSH"):
        from mainland import fetch
        try:
            remote = fetch()
        except Exception as error:
            print("::warning::Mainland collection failed, using hosted runner:",type(error).__name__)
        finally:
            for key in ("BOARD_SSH","BOARD_HOST_KEY","BOARD_HOST"):
                os.environ.pop(key,None)
    if remote:
        cities, province = remote
        print("Mainland collection", len({x['city'] for x in cities}), "cities",len(cities),len(province))
        for name, data in zip(("cities","province"),remote):
            (MSG/(name+".json")).write_text(json.dumps(data,ensure_ascii=False),encoding="utf8")
        (MSG/"batch.json").write_text('"cloud"')
    else:
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            cities, province = pool.map(scrape, ["cities", "province"])
    if not cities and not province:
        raise RuntimeError("All sources unavailable")
    if not cities:
        (MSG/"batch.json").write_text('"cloud"')
    missing = sorted({r["city"] for r in previous} - {r["city"] for r in cities})
    if missing or not province:
        print(f"::warning::Missing municipal sources {missing}, province rows {len(province)}")
    subprocess.run([sys.executable, "messages/assemble.py", "--merge"], cwd=ROOT, check=True)
    rows = read(MSG / "feed.json")
    if not {r["id"] for r in previous}.issubset({r["id"] for r in rows}):
        raise RuntimeError("History loss")
    if len(set(r["url"] for r in rows)) != len(rows):
        raise RuntimeError("Duplicate URLs")
    shutil.copyfile(MSG/"feed.json", STATE/"feed.json")
    page = (ROOT/"index.html").read_text("utf8")
    if missing or not province:
        sources = missing + ([] if province else ["江苏政府采购网"])
        alert = '<p role="status" style="padding:10px 14px;background:#fff4d9;color:#704700;border-radius:8px;font-size:14px">本轮未取得以下来源的公告：' + escape("、".join(sources)) + '。已保留历史记录，请以各平台原文为准。</p>'
        page = page.replace('<main class="wrap">','<main class="wrap">'+alert,1)
    (STATE/"index.html").write_text(page, encoding="utf8")


def render():
    """Republish the public layout without collecting or sending notifications."""
    import re
    target = STATE / "index.html"
    old = target.read_text("utf8")
    stamp = re.search(r'数据生成于 (\d{4}-\d\d-\d\d \d\d:\d\d)', old)[1]
    rows = read(STATE / "feed.json")
    template = (MSG / "board.html").read_text("utf8")
    if not rows or 'id="records">[]' not in template or template.count('__ROWS__') != 1:
        raise ValueError("Invalid public template or feed")
    payload = json.dumps(rows, ensure_ascii=False, separators=(',', ':')).replace('<', r'\u003c')
    page = template.replace('__BUILT__', stamp).replace('__ROWS__', payload)
    warning = re.search(r'<p role="status"[^>]*>本轮未取得[^<]+</p>', old)
    if warning:
        page = page.replace('<main class="wrap">', '<main class="wrap">'+warning[0], 1)
    target.write_text(page, encoding="utf8")


def database():
    import ingest
    ingest.CONFIG.write_text(os.environ.pop("BOARD_DB"), encoding="utf8")
    try:
        ingest.sync(read(STATE/"feed.json"), sys.stdout)
    finally:
        ingest.CONFIG.unlink(missing_ok=True)


def push():
    import notify
    rows = read(STATE/"feed.json")
    seen = set(read(STATE/"feishu.json"))
    fresh = [r for r in rows if r["id"] not in seen and not r.get("intent")]
    if fresh:
        notify.feishu(json.loads(os.environ.pop("BOARD_FEISHU")), notify.digest(fresh))
        notify.save(STATE/"feishu.json", sorted(seen.union(r["id"] for r in rows)))
    print("Feishu new records",len(fresh))


if __name__ == "__main__":
    {"collect":collect, "render":render, "database":database, "feishu":push}[sys.argv[1]]()
