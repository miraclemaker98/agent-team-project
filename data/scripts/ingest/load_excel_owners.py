"""Ingest 江苏省13市新能源发包平台公司.xlsx verbatim into ods.raw_excel_owners."""
from __future__ import annotations

import json
from datetime import datetime, timezone

import openpyxl

from db import RAW_DIR, get_conn, sha256_file

SOURCE_FILE = "江苏省13市新能源发包平台公司.xlsx"


def _txt(v) -> str | None:
    if v is None:
        return None
    s = str(v)
    return s if s != "" else None


def main() -> None:
    path = RAW_DIR / SOURCE_FILE
    digest = sha256_file(path)
    wb = openpyxl.load_workbook(path, data_only=True)

    rows = []
    # 1. Summary sheet (220 rows, raw_city NOT forward-filled!)
    ws_sum = wb["全省汇总表"]
    for r in range(2, ws_sum.max_row + 1):
        vals = [ws_sum.cell(r, c).value for c in range(1, 6)]
        if all(v is None or str(v).strip() == "" for v in vals):
            continue
        rows.append((
            SOURCE_FILE,
            "全省汇总表",
            True,
            r,
            _txt(vals[0]),
            _txt(vals[1]),
            _txt(vals[2]),
            _txt(vals[3]),
            _txt(vals[4]),
            json.dumps({
                "城市": _txt(vals[0]),
                "序号": _txt(vals[1]),
                "平台公司发包主体名称": _txt(vals[2]),
                "主体类别": _txt(vals[3]),
                "新能源核心业务方向": _txt(vals[4]),
            }, ensure_ascii=False),
        ))

    # 2. 13 city sheets (336 rows)
    for sheet_name in wb.sheetnames:
        if not sheet_name.endswith("市清单"):
            continue
        ws = wb[sheet_name]
        for r in range(2, ws.max_row + 1):
            vals = [ws.cell(r, c).value for c in range(1, 5)]
            if all(v is None or str(v).strip() == "" for v in vals):
                continue
            rows.append((
                SOURCE_FILE,
                sheet_name,
                False,
                r,
                _txt(vals[0]),
                None,
                _txt(vals[1]),
                _txt(vals[2]),
                _txt(vals[3]),
                json.dumps({
                    "城市": _txt(vals[0]),
                    "发包主体名称": _txt(vals[1]),
                    "主体类别": _txt(vals[2]),
                    "新能源核心业务方向": _txt(vals[3]),
                }, ensure_ascii=False),
            ))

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
                        batch_id, source_file, sheet_name, is_summary_sheet, source_row_num,
                        raw_city, raw_seq, raw_enterprise_name, raw_category, raw_business_desc, raw_payload
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s::jsonb)
                    """,
                    [(batch_id, *row) for row in rows],
                )
                cur.execute(
                    """
                    UPDATE ods.ingest_batches
                       SET status = 'success', record_count = %s, finished_at = %s
                     WHERE batch_id = %s
                    """,
                    (len(rows), datetime.now(timezone.utc), batch_id),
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

    sum_cnt = sum(1 for x in rows if x[2])
    city_cnt = sum(1 for x in rows if not x[2])
    print(f"Loaded excel_owners batch={batch_id}: summary={sum_cnt}, city_sheets={city_cnt}, total={len(rows)}")


if __name__ == "__main__":
    main()
