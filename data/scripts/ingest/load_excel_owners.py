"""Ingest 【5.0】江苏省新能源业主单位清单(1).xlsx with physical PII split.

Non-sensitive columns (A-I, sanitized K, L-M) -> ods.raw_excel_owners
Leader names (J column & raw K column with 负责人) -> sec.owner_contacts
"""
from __future__ import annotations

import json
import re
from datetime import datetime, timezone

import openpyxl

from db import RAW_DIR, get_conn, sha256_file

SOURCE_FILE = "【5.0】江苏省新能源业主单位清单(1).xlsx"
SHEET_NAME = "Sheet1"

LEADER_TAG_RE = re.compile(r"[（(]\s*负责人\s*[：:][^）)]*[）)]")
EXPECTED_HEADER_PREFIXES = [
    "序号",
    "单位名称",
    "类别",
    "企业性质",
    "主营业务",
    "注册资本",
    "所在地市",
    "注册地址",
    "实际控制人",
    "主要领导姓名",
    "下设机构",
    "近三年单位发包数",
    "发包金额",
]


def _txt(v) -> str | None:
    if v is None:
        return None
    s = str(v)
    return s if s != "" else None


def _sanitize_sub_orgs(raw: str | None) -> str | None:
    """Strip （负责人：xxx） fragments before storing in ods."""
    if not raw or not raw.strip():
        return None
    cleaned = LEADER_TAG_RE.sub("", raw).strip()
    return cleaned if cleaned else None


def main() -> None:
    path = RAW_DIR / SOURCE_FILE
    digest = sha256_file(path)
    wb = openpyxl.load_workbook(path, data_only=True)
    ws = wb[SHEET_NAME]

    headers = [str(ws.cell(2, c).value or "").strip() for c in range(1, 14)]
    for idx, prefix in enumerate(EXPECTED_HEADER_PREFIXES):
        if not headers[idx].startswith(prefix):
            raise ValueError(
                f"Header mismatch at column {idx + 1}: expected prefix {prefix!r}, got {headers[idx]!r}"
            )

    ods_rows = []
    sec_rows = []

    for r in range(3, ws.max_row + 1):
        vals = [ws.cell(r, c).value for c in range(1, 14)]
        if all(v is None or str(v).strip() == "" for v in vals):
            continue

        raw_seq = _txt(vals[0])
        raw_name = _txt(vals[1])
        raw_cat = _txt(vals[2])
        raw_nature = _txt(vals[3])
        raw_biz = _txt(vals[4])
        raw_cap = _txt(vals[5])
        raw_city = _txt(vals[6])
        raw_addr = _txt(vals[7])
        raw_ctrl = _txt(vals[8])
        raw_leaders = _txt(vals[9])          # J -> sec ONLY
        raw_sub_orgs = _txt(vals[10])        # K raw -> sec ONLY
        raw_sub_orgs_san = _sanitize_sub_orgs(raw_sub_orgs)  # sanitized K -> ods
        raw_cnt_3y = _txt(vals[11])
        raw_amt_3y = _txt(vals[12])

        # Non-sensitive payload ONLY (zero leader names in ods)
        payload = {
            "序号": raw_seq,
            "单位名称": raw_name,
            "类别": raw_cat,
            "企业性质": raw_nature,
            "主营业务": raw_biz,
            "注册资本（亿元）": raw_cap,
            "所在地市": raw_city,
            "注册地址": raw_addr,
            "实际控制人或核查备注": raw_ctrl,
            "下设机构（已脱敏）": raw_sub_orgs_san,
            "近三年单位发包数": raw_cnt_3y,
            "发包金额(万元)": raw_amt_3y,
        }

        ods_rows.append((
            SOURCE_FILE,
            SHEET_NAME,
            r,
            raw_seq,
            raw_name,
            raw_cat,
            raw_nature,
            raw_biz,
            raw_cap,
            raw_city,
            raw_addr,
            raw_ctrl,
            raw_sub_orgs_san,
            raw_cnt_3y,
            raw_amt_3y,
            json.dumps(payload, ensure_ascii=False),
        ))

        sec_rows.append((
            SOURCE_FILE,
            SHEET_NAME,
            r,
            raw_name or "",
            raw_leaders,
            raw_sub_orgs,
        ))

    # Defensive privacy check: ensure no leader marker leaked into ods sanitized text
    for row in ods_rows:
        san = row[12] or ""
        if "负责人" in san:
            raise RuntimeError(f"Privacy guard triggered: '负责人' remained in sanitized col K at row {row[2]}")

    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO ods.ingest_batches (source_type, source_name, file_sha256, status)
                VALUES ('excel_owners', %s, %s, 'running')
                RETURNING batch_id
                """,
                (SOURCE_FILE, digest),
            )
            batch_id = cur.fetchone()[0]
            try:
                cur.executemany(
                    """
                    INSERT INTO ods.raw_excel_owners (
                        batch_id, source_file, sheet_name, source_row_num,
                        raw_seq, raw_enterprise_name, raw_category, raw_enterprise_nature,
                        raw_business_desc, raw_reg_capital, raw_city, raw_reg_address,
                        raw_actual_controller, raw_sub_orgs_sanitized,
                        raw_contract_cnt_3y, raw_contract_amt_3y_wan, raw_payload
                    )
                    VALUES (
                        %s, %s, %s, %s,
                        %s, %s, %s, %s,
                        %s, %s, %s, %s,
                        %s, %s,
                        %s, %s, %s::jsonb
                    )
                    """,
                    [(batch_id, *row) for row in ods_rows],
                )
                cur.executemany(
                    """
                    INSERT INTO sec.owner_contacts (
                        batch_id, source_file, sheet_name, source_row_num,
                        raw_enterprise_name, major_leaders_raw, sub_orgs_with_leaders_raw
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s)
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

    with_leaders = sum(1 for r in sec_rows if r[4] or r[5])
    print(
        f"Loaded excel_owners v5.0 batch={batch_id}: "
        f"ods_rows={len(ods_rows)}, sec_rows={len(sec_rows)} (with_contacts={with_leaders}), sha256={digest[:12]}..."
    )


if __name__ == "__main__":
    main()
