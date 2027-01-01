"""Local notification settings and per-destination delivery checkpoints."""
import argparse
import base64
import getpass
import hashlib
import hmac
import json
import re
import shutil
import subprocess
import time
import urllib.request
from collections import Counter
from pathlib import Path

HOME = Path.home() / ".jiangsu-board"
FEED = Path(__file__).with_name("feed.json")
TYPES = ("招标公告", "采购公告", "资格预审公告", "采购计划")


def save(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_suffix(".partial")
    tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf8")
    tmp.replace(path)


def digest(rows):
    counts = Counter(r["type"] for r in rows)
    lines = [f"江苏招采看板｜新增 {len(rows)} 条",
             " · ".join(f"{t} {counts[t]}" for t in TYPES)]
    for r in sorted(rows, key=lambda r: r["date"], reverse=True)[:5]:
        title = " ".join(r["title"].split())
        lines.append(f"\n{r['date']} {r['city']}｜{r['type']}\n" + title[:65] + ("…" if len(title)>65 else ""))
        if r.get("due"):
            lines.append("截止 " + r["due"])
        if re.fullmatch(r"https?://[^\s<>]{1,240}", r["url"]):
            lines.append(r["url"])
    if len(rows) > 5:
        lines.append(f"\n其余 {len(rows)-5} 条请查看本地看板")
    return "\n".join(lines)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def feishu(cfg, text):
    if not re.fullmatch(r"https://open\.feishu\.cn/open-apis/bot/v2/hook/[\w-]+", cfg["hook"]):
        raise ValueError("Invalid Feishu webhook")
    body = {"msg_type": "text", "content": {"text": text}}
    if cfg.get("secret"):
        ts = str(int(time.time()))
        key = (ts + "\n" + cfg["secret"]).encode()
        body.update(timestamp=ts, sign=base64.b64encode(hmac.digest(key, b"", "sha256")).decode())
    req = urllib.request.Request(cfg["hook"], json.dumps(body, ensure_ascii=False).encode(),
                                 {"Content-Type": "application/json"})
    with urllib.request.build_opener(NoRedirect()).open(req, timeout=15) as response:
        result = json.load(response)
    if result.get("code", result.get("StatusCode")) != 0:
        raise RuntimeError("Feishu rejected delivery")


def openclaw_command(cfg):
    if cfg.get("runtime"):
        entry = Path(cfg["runtime"])
        if not entry.is_file():
            raise FileNotFoundError("OpenClaw Node entry")
        return [cfg["node"], str(entry)]
    exe = shutil.which("openclaw")
    if not exe:
        raise FileNotFoundError("OpenClaw")
    command = [exe]
    # Never pass external bulletin text through cmd.exe.
    if Path(exe).suffix.lower() in (".cmd", ".bat", ".ps1"):
        entry = Path(exe).parent / "node_modules/openclaw/openclaw.mjs"
        if not entry.is_file():
            raise FileNotFoundError("OpenClaw Node entry")
        command = ["node", str(entry)]
    return command


def wechat(cfg, text):
    if cfg.get("personal"):
        data = {"target":cfg["target"], "account":cfg["account"], "text":text}
        subprocess.run([cfg["node"], str(Path(__file__).with_name("wechat.mjs"))],
                       input=json.dumps(data).encode(), timeout=60, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    command = openclaw_command(cfg)
    command += ["message", "send", "--channel", "openclaw-weixin", "--target", cfg["target"]]
    if cfg.get("account"):
        command += ["--account", cfg["account"]]
    subprocess.run(command + ["--message", text], check=True, timeout=60,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def checkpoint(channel, cfg):
    destination = [cfg.get(k) for k in ("hook", "target", "account")]
    token = hashlib.sha256(json.dumps(destination).encode()).hexdigest()[:24]
    return HOME / f"{channel}-{token}.json"


def deliver(records, previous, log, local_only=False):
    for channel, send in (("feishu", feishu), ("wechat", wechat)):
        if local_only and channel == "feishu":
            continue
        try:
            path = HOME / (channel + ".json")
            if not path.exists():
                continue
            cfg = json.loads(path.read_text("utf8"))
            if not cfg.get("enabled"):
                continue
            state = checkpoint(channel, cfg)
            if not state.exists():
                save(state, [r["id"] for r in previous or records])
            seen = set(json.loads(state.read_text("utf8")))
            fresh = [r for r in records if r["id"] not in seen and
                     r["type"] in TYPES and not r.get("intent")]
            if fresh:
                send(cfg, digest(fresh))
                save(state, sorted(seen.union(r["id"] for r in fresh)))
            print(channel, "sent records", len(fresh), file=log)
        except Exception as exc:
            print(channel, "FAILED", type(exc).__name__, file=log)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["enable", "disable", "preview", "status"])
    parser.add_argument("channel", choices=["feishu", "wechat"], nargs="?")
    args = parser.parse_args()
    if args.action == "preview":
        rows = json.loads(FEED.read_text("utf8"))
        print("本地示例，未发送")
        print(digest([r for r in rows if not r.get("intent")][:8]))
    elif args.action == "status":
        for name in ("feishu", "wechat"):
            path = HOME / (name + ".json")
            print(name, "已开启" if path.exists() and json.loads(path.read_text("utf8")).get("enabled") else "未开启")
    else:
        if not args.channel:
            parser.error("请选择 feishu 或 wechat")
        cfg = {"enabled": args.action == "enable"}
        if cfg["enabled"]:
            if args.channel == "feishu":
                cfg.update(hook=getpass.getpass("飞书 Webhook（隐藏输入） ").strip(),
                           secret=getpass.getpass("签名密钥（未开启签名直接回车） ").strip())
                if not re.fullmatch(r"https://open\.feishu\.cn/open-apis/bot/v2/hook/[\w-]+", cfg["hook"]):
                    parser.error("飞书 Webhook 地址格式有误")
            else:
                if not shutil.which("openclaw"):
                    parser.error("请先安装 OpenClaw 并登录微信插件")
                cfg.update(target=input("微信插件接收者 ID ").strip(), account=input("插件账号 ID（默认留空） ").strip())
                if not cfg["target"]:
                    parser.error("接收者不能为空")
            if FEED.exists():
                save(checkpoint(args.channel, cfg), [r["id"] for r in json.loads(FEED.read_text("utf8"))])
        save(HOME / (args.channel + ".json"), cfg)
        print("已保存设置，未发送测试消息")
