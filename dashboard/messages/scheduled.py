"""One scheduled collection in an isolated temporary workspace."""
import argparse
import json
import shutil
import subprocess
import sys
import tempfile
import traceback
from datetime import datetime
from pathlib import Path
from notify import deliver
import ingest

ROOT = Path(__file__).resolve().parents[1]


def publish(source, target):
    temp = target.with_suffix(target.suffix + ".partial")
    shutil.copyfile(source, temp)
    temp.replace(target)


def run(output, log):
    with tempfile.TemporaryDirectory(prefix="tender-board-") as folder:
        work = Path(folder)
        scripts = work / "messages"
        scripts.mkdir()
        for pattern in ("*.py", "areas.json", "messages/*.py", "messages/board.html"):
            for path in ROOT.glob(pattern):
                shutil.copyfile(path, work / path.relative_to(ROOT))
        feed = ROOT / "messages/feed.json"
        if feed.exists():
            shutil.copyfile(feed, scripts / "feed.json")
        subprocess.run(
            [sys.executable, "-B", "-X", "utf8", "messages/refresh_board.py", "--merge"],
            cwd=work, stdout=log, stderr=subprocess.STDOUT, check=True,
        )
        records = json.loads((scripts / "feed.json").read_text(encoding="utf8"))
        if not records or len({r["id"] for r in records}) != len(records):
            raise ValueError("Invalid feed")
        previous = json.loads(feed.read_text("utf8")) if feed.exists() else []
        publish(scripts / "feed.json", feed)
        publish(work / "index.html", ROOT / "index.html")
        if output and output != ROOT / "index.html":
            publish(work / "index.html", output)
            private = ROOT / "messages/internal.json"
            if private.is_file() and output.name == "江苏13市招采消息看板.html":
                try:
                    units = json.loads(private.read_text("utf8"))
                    blob = json.dumps(units, ensure_ascii=False, separators=(',', ':')).replace('<', r'\u003c')
                    page = (work / "index.html").read_text("utf8")
                    internal = work / "internal.html"
                    internal.write_text(page.replace('id="records">[]', 'id="records">'+blob, 1), encoding="utf8")
                    publish(internal, output.with_name("江苏新能源作战地图与消息看板.html"))
                except (OSError, ValueError):
                    print("Local directory refresh failed", file=log)
        cloud = (ROOT / ".env.cloud-active").is_file()
        deliver(records, previous, log, local_only=cloud)
        if cloud:
            print("Supabase and Feishu managed by GitHub Actions", file=log)
        elif ingest.CONFIG.is_file():
            ingest.sync(records, log)
        else:
            print("Supabase disabled: no local configuration", file=log)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    path = ROOT / "schedule.log"
    if path.exists() and path.stat().st_size > 2_000_000:
        path.replace(ROOT / "schedule.log.1")
    with path.open("a", encoding="utf8") as log:
        print(datetime.now(), "START", file=log, flush=True)
        try:
            run(args.output, log)
        except Exception:
            traceback.print_exc(file=log)
            print(datetime.now(), "FAILED", file=log)
            sys.exit(1)
        print(datetime.now(), "OK", file=log)
