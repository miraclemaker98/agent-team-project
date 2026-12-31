"""Mirror the local feed into a separate Supabase table. No delete operation."""
import json
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / ".env.zhh"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def sync(rows, log):
    cfg = json.loads(CONFIG.read_text("utf8"))
    if not re.fullmatch(r"https://[a-z]{20}\.supabase\.co", cfg["url"]):
        raise ValueError("Invalid Supabase URL")
    if len({r["id"] for r in rows}) != len(rows) or len({r["url"] for r in rows}) != len(rows):
        raise ValueError("Duplicate local IDs or URLs")
    headers = {"apikey": cfg["key"], "Content-Profile": "ads", "Content-Type": "application/json",
               "x-board-token": cfg["token"]}
    client = urllib.request.build_opener(NoRedirect())
    changed = matched = 0
    for offset in range(0, max(len(rows), 1), 150):
        batch = rows[offset:offset+150]
        req = urllib.request.Request(cfg["url"]+"/rest/v1/rpc/zhh_sync",
                                     json.dumps({"batch": batch}, ensure_ascii=False, allow_nan=False).encode(),
                                     headers)
        for attempt in range(3):
            try:
                with client.open(req, timeout=25) as response:
                    result = json.load(response)
                break
            except urllib.error.HTTPError as err:
                print("Supabase HTTP", err.code, "batch", offset, file=log, flush=True)
                if err.code not in (429, 500, 502, 503, 504) or attempt == 2:
                    raise
            except (OSError, ValueError):
                if attempt == 2:
                    raise
            time.sleep(2 ** attempt)
        if result["matched"] != len(batch):
            raise RuntimeError("Database verification failed")
        matched += result["matched"]
        changed += result["changed"]
    print("Supabase matched", matched, "changed", changed, "total", result["total"], file=log, flush=True)


if __name__ == "__main__":
    sync([] if "--probe" in sys.argv else json.loads((ROOT/"messages/feed.json").read_text("utf8")), sys.stdout)
