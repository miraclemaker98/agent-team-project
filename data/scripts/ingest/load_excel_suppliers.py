"""Ingest 12.1江苏省新能源产业相关供应链单位目录.xlsx into ods (non-sensitive) and sec (cols 6-8)."""
from __future__ import annotations

import json
import re
from datetime import datetime, timezone
from decimal import Decimal

import openpyxl

from db import RAW_DIR, get_conn, sha256_file

SOURCE_FILE = "12.1江苏省新能源产业相关供应链单位目录.xlsx"
SHEET_NAME = "供应链单位目录"


def _txt(v) -> str | None:
    if v is None:
        return None
    s = str(v)
    return s if s != "" else None


def parse_direct_equity_ratio(raw: str | None) -> Decimal | None:
    """Only parse unambiguous single direct percentage (0..1); reject indirect/total/approx text."""
    if not raw:
        return None
    s = raw.strip()
    if any(k in s for k in ("间接", "合计", "约", "通过", "控股", "穿透", ";", "；", "、", "-")):
        return None
    m = re.fullmatch(r"(\d+(?:\.\d+)?)\s*%", s)
    if not m:
        return None
    ratio = (Decimal(m.group(1)) / Decimal("100")).quantize(Decimal("0.0001"))
    if Decimal("0") <= ratio <= Decimal("1"):
        return ratio
    return None


def extract_rename_clue(penetration_raw: str | None) -> str | None:
    """Extract strictly non-PII corporate rename sentences from col 8."""
    if not penetration_raw:
        return None
    if "更名" not in penetration_raw:
        return None
    parts = re.split(r"[；;。]", penetration_raw)
    clues = [p.strip() for p in parts if "更名" in p]
    return "；".join(clues) if clues else None


def main() -> None:
    path = RAW_DIR / SOURCE_FILE
    digest = sha256_file(path)
    wb = openpyxl.load_workbook(path, data_only=True)
    ws = wb[SHEET_NAME]

    ods_rows = []
    sec_rows = []
    for r in range(3, ws.max_row + 1):
        vals = [ws.cell(r, c).value for c in range(1, 13)]
        if all(v is None or str(v).strip() == "" for v in vals):
            continue
        # Non-sensitive columns: 1..5 and 9..12 (NEVER include cols 6..8 in ods!)
        ods_rows.append((
            SOURCE_FILE,
            SHEET_NAME,
            r,
            _txt(vals[0]),
            _txt(vals[1]),
            _txt(vals[2]),
            _txt(vals[3]),
            _txt(vals[4]),
            _txt(vals[8]),
            _txt(vals[9]),
            _txt(vals[10]),
            _txt(vals[11]),
            json.dumps({
                "序号": _txt(vals[0]),
                "类别": _txt(vals[1]),
                "主要产品": _txt(vals[2]),
                "企业名称": _txt(vals[3]),
                "企业性质": _txt(vals[4]),
                "所属区域": _txt(vals[8]),
                "注册地址": _txt(vals[9]),
                "企业规模": _txt(vals[10]),
                "与中国建筑的合作情况": _txt(vals[11]),
            }, ensure_ascii=False),
        ))
        # Sensitive columns: 6..8 strictly isolated in sec.enterprise_sensitive
        eq_raw = _txt(vals[6])
        pen_raw = _txt(vals[7])
        sec_rows.append((
            SOURCE_FILE,
            SHEET_NAME,
            r,
            (_txt(vals[3]) or "").strip(),
            _txt(vals[5]),
            eq_raw,
            parse_direct_equity_ratio(eq_raw),
            pen_raw,
            extract_rename_clue(pen_raw),
        ))

    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO ods.ingest_batches (source_type, source_name, file_sha256, status)
                VALUES ('excel_suppliers', %s, %s, 'running')
                RETURNING batch_id
                """,
                (SOURCE_FILE, digest),
            )
            batch_id = cur.fetchone()[0]
            try:
                cur.executemany(
                    """
                    INSERT INTO ods.raw_excel_suppliers (
                        batch_id, source_file, sheet_name, source_row_num,
                        raw_seq, raw_supply_type, raw_products, raw_enterprise_name,
                        raw_nature, raw_region, raw_reg_address, raw_scale, raw_cooperation,
                        raw_payload
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s::jsonb)
                    """,
                    [(batch_id, *row) for row in ods_rows],
                )
                cur.executemany(
                    """
                    INSERT INTO sec.enterprise_sensitive (
                        batch_id, source_file, sheet_name, source_row_num,
                        raw_enterprise_name, legal_representative, legal_rep_equity_raw,
                        legal_rep_equity_ratio, equity_penetration_raw, rename_clue_extracted
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                    """,
                    [(batch_id, *row) for row in sec_rows],
                )
                cur.execute(
                    """
                    UPDATE ods.ingest_batches
                       SET status = 'success', record_count = %s, finished_at = %s
                     WHERE batch_id = %s
                    """,
                    (len(ods_rows), datetime.now(timezone.utc), batch_id),
                )
                conn.commit()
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

    renamed = sum(1 for x in sec_rows if x[8])
    ratios = sum(1 for x in sec_rows if x[6] is not None)
    print(f"Loaded excel_suppliers batch={batch_id}: ods={len(ods_rows)}, sec={len(sec_rows)}, rename_clues={renamed}, direct_ratios={ratios}")


if __name__ == "__main__":
    main()
