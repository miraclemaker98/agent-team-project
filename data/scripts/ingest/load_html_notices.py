"""Ingest both historical tender HTML snapshots into ods.raw_web_notices via fast COPY."""
from __future__ import annotations

import json
import re
from datetime import datetime, timezone

from db import ANALYSIS_DIR, RAW_DIR, get_conn, sha256_file

SNAP_1 = RAW_DIR / "江苏省公共资源交易情况汇总快照_20261208.html"
SNAP_2 = ANALYSIS_DIR / "2026-12-29-江苏13市招标情报.html"


def parse_snap1() -> list[tuple]:
    text = SNAP_1.read_text(encoding="utf-8")
    m = re.search(r"const DATA = (\{.*\});\s*\n", text)
    if not m:
        raise RuntimeError("Could not locate const DATA in SNAP_1")
    data = json.loads(m.group(1))

    # Merge richer metadata from today/big/energy onto all by URL; keep energy-only records too
    by_url: dict[str, dict] = {}
    ordered: list[dict] = []

    for item in data.get("all", []):
        u = (item.get("u") or "").strip()
        t = (item.get("t") or "").strip()
        if not u or not t:
            continue
        rec = dict(item)
        if u not in by_url:
            by_url[u] = rec
            ordered.append(rec)
        else:
            # Keep duplicate occurrence only if different title/cat; otherwise merge
            ordered.append(rec)

    for bucket in ("today", "big", "energy"):
        for item in data.get(bucket, []):
            u = (item.get("u") or "").strip()
            t = (item.get("t") or "").strip()
            if not u or not t:
                continue
            if u in by_url:
                for k, v in item.items():
                    if v not in (None, "", []) and by_url[u].get(k) in (None, "", []):
                        by_url[u][k] = v
            else:
                rec = dict(item)
                by_url[u] = rec
                ordered.append(rec)

    rows = []
    for item in ordered:
        amt_txt = None
        if item.get("a") is not None:
            label = item.get("ak") or item.get("cal") or "金额"
            amt_txt = f"{label} {item['a']}万元"
        rows.append((
            "jsggzy_snapshot_20261208",
            None,
            item["u"].strip(),
            item["t"].strip(),
            (item.get("cat") or "").strip() or None,
            (item.get("c") or "").strip() or None,
            (item.get("di") or "").strip() or None,
            (item.get("d") or "").strip() or None,
            None,  # raw_deadline not in SNAP_1
            amt_txt,
            None,  # raw_tenderer extracted from ab in dwd SQL
            None,
            json.dumps(item, ensure_ascii=False),
        ))
    return rows


def parse_snap2() -> list[tuple]:
    text = SNAP_2.read_text(encoding="utf-8")
    m = re.search(r'<script[^>]*id="records"[^>]*>(.*?)</script>', text, re.S)
    if not m:
        raise RuntimeError("Could not locate #records JSON in SNAP_2")
    records = json.loads(m.group(1))

    rows = []
    for rec in records:
        u = (rec.get("url") or "").strip()
        t = (rec.get("title") or "").strip()
        if not u or not t:
            continue
        rows.append((
            "js13_intel_20261228",
            (rec.get("id") or "").strip() or None,
            u,
            t,
            (rec.get("stage") or "").strip() or None,
            (rec.get("city") or "").strip() or None,
            (rec.get("district") or "").strip() or None,
            (rec.get("date") or "").strip() or None,
            None,  # raw_deadline not in SNAP_2
            (rec.get("amountText") or "").strip() or None,
            (rec.get("owner") or "").strip() or None,
            (rec.get("winner") or "").strip() or None,
            json.dumps(rec, ensure_ascii=False),
        ))
    return rows


def ingest_batch(conn, source_name: str, digest: str, rows: list[tuple]) -> str:
    with conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO ods.ingest_batches (source_type, source_name, file_sha256, status)
            VALUES ('html_snapshot', %s, %s, 'running')
            RETURNING batch_id
            """,
            (source_name, digest),
        )
        batch_id = cur.fetchone()[0]
        try:
            with cur.copy(
                """
                COPY ods.raw_web_notices (
                    batch_id, source_platform, source_notice_id, source_url,
                    raw_title, raw_stage, raw_city, raw_district,
                    raw_publish_date, raw_deadline, raw_amount_text,
                    raw_tenderer, raw_winner, raw_payload
                ) FROM STDIN
                """
            ) as copy:
                for row in rows:
                    copy.write_row((batch_id, *row))
            cur.execute(
                """
                UPDATE ods.ingest_batches
                   SET status = 'success', record_count = %s, finished_at = %s
                 WHERE batch_id = %s
                """,
                (len(rows), datetime.now(timezone.utc), batch_id),
            )
            conn.commit()
            return str(batch_id)
        except Exception as exc:
            conn.rollback()
            cur.execute(
                """
                UPDATE ods.ingest_batches
                   SET status = 'failed', error_message = %s, finished_at = %s
                 WHERE batch_id = %s
                """,
                (str(exc)[:1000], datetime.now(timezone.utc), batch_id),
            )
            conn.commit()
            raise


def main() -> None:
    rows1 = parse_snap1()
    rows2 = parse_snap2()
    with get_conn() as conn:
        b1 = ingest_batch(conn, SNAP_1.name, sha256_file(SNAP_1), rows1)
        print(f"Loaded {SNAP_1.name} batch={b1}: {len(rows1)} rows")
        b2 = ingest_batch(conn, SNAP_2.name, sha256_file(SNAP_2), rows2)
        print(f"Loaded {SNAP_2.name} batch={b2}: {len(rows2)} rows")


if __name__ == "__main__":
    main()
