"""Idempotently load data/seeds/*.csv into dwd dimension & dictionary tables."""
from __future__ import annotations

import csv
from pathlib import Path

from db import SEEDS_DIR, get_conn


def _null(val: str | None) -> str | None:
    v = (val or "").strip()
    return v if v != "" else None


def load_dim_region(cur) -> int:
    path = SEEDS_DIR / "dim_region.csv"
    rows = []
    with path.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            rows.append((
                r["region_code"].strip(),
                r["province_name"].strip(),
                r["city_name"].strip(),
                _null(r["district_name"]),
                r["region_level"].strip(),
                float(r["lat"]) if _null(r["lat"]) else None,
                float(r["lng"]) if _null(r["lng"]) else None,
            ))
    cur.executemany(
        """
        INSERT INTO dwd.dim_region (region_code, province_name, city_name, district_name, region_level, lat, lng)
        VALUES (%s, %s, %s, %s, %s, %s, %s)
        ON CONFLICT (region_code) DO UPDATE SET
            province_name = EXCLUDED.province_name,
            city_name     = EXCLUDED.city_name,
            district_name = EXCLUDED.district_name,
            region_level  = EXCLUDED.region_level,
            lat           = EXCLUDED.lat,
            lng           = EXCLUDED.lng
        """,
        rows,
    )
    return len(rows)


def load_dim_device_catalog(cur) -> int:
    path = SEEDS_DIR / "dim_device_catalog.csv"
    rows = []
    with path.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            rows.append((
                r["project_type"].strip(),
                r["device_name"].strip(),
                r["match_level"].strip(),
                r["rule_version"].strip(),
            ))
    cur.executemany(
        """
        INSERT INTO dwd.dim_device_catalog (project_type, device_name, match_level, rule_version)
        VALUES (%s, %s, %s, %s)
        ON CONFLICT (project_type, device_name) DO UPDATE SET
            match_level  = EXCLUDED.match_level,
            rule_version = EXCLUDED.rule_version
        """,
        rows,
    )
    return len(rows)


def load_dict_nature_map(cur) -> int:
    path = SEEDS_DIR / "dict_nature_map.csv"
    rows = []
    with path.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            examples = [x.strip() for x in r["raw_examples"].split("|") if x.strip()]
            rows.append((
                r["norm_raw_text"].strip(),
                examples,
                _null(r["ownership"]),
                _null(r["legal_form"]),
                _null(r["listing_status"]),
                _null(r["operating_status"]),
                _null(r["parent_group_clue"]),
                _null(r["dq_note"]),
            ))
    cur.executemany(
        """
        INSERT INTO dwd.dict_nature_map (
            norm_raw_text, raw_examples, ownership, legal_form,
            listing_status, operating_status, parent_group_clue, dq_note
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
        ON CONFLICT (norm_raw_text) DO UPDATE SET
            raw_examples      = EXCLUDED.raw_examples,
            ownership         = EXCLUDED.ownership,
            legal_form        = EXCLUDED.legal_form,
            listing_status    = EXCLUDED.listing_status,
            operating_status  = EXCLUDED.operating_status,
            parent_group_clue = EXCLUDED.parent_group_clue,
            dq_note           = EXCLUDED.dq_note
        """,
        rows,
    )
    return len(rows)


def load_dict_owner_category_map(cur) -> int:
    path = SEEDS_DIR / "dict_owner_category_map.csv"
    rows = []
    with path.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            rows.append((
                r["norm_raw_text"].strip(),
                _null(r["raw_example"]),
                _null(r["std_category"]),
                _null(r["extracted_district"]),
                _null(r["extracted_parent_group"]),
                r["implies_listing"].strip().lower() == "true",
                _null(r["dq_note"]),
            ))
    cur.executemany(
        """
        INSERT INTO dwd.dict_owner_category_map (
            norm_raw_text, raw_example, std_category,
            extracted_district, extracted_parent_group, implies_listing, dq_note
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s)
        ON CONFLICT (norm_raw_text) DO UPDATE SET
            raw_example            = EXCLUDED.raw_example,
            std_category           = EXCLUDED.std_category,
            extracted_district     = EXCLUDED.extracted_district,
            extracted_parent_group = EXCLUDED.extracted_parent_group,
            implies_listing        = EXCLUDED.implies_listing,
            dq_note                = EXCLUDED.dq_note
        """,
        rows,
    )
    return len(rows)


def load_dict_cooperation_map(cur) -> int:
    path = SEEDS_DIR / "dict_cooperation_map.csv"
    rows = []
    with path.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            rows.append((
                r["norm_raw_text"].strip(),
                r["partner_tier"].strip(),
                r["classify_method"].strip(),
                _null(r["review_note"]),
            ))
    cur.executemany(
        """
        INSERT INTO dwd.dict_cooperation_map (
            norm_raw_text, partner_tier, classify_method, review_note
        )
        VALUES (%s, %s, %s, %s)
        ON CONFLICT (norm_raw_text) DO UPDATE SET
            partner_tier    = EXCLUDED.partner_tier,
            classify_method = EXCLUDED.classify_method,
            review_note     = EXCLUDED.review_note
        """,
        rows,
    )
    return len(rows)


def main() -> None:
    with get_conn() as conn:
        with conn.cursor() as cur:
            counts = {
                "dim_region": load_dim_region(cur),
                "dim_device_catalog": load_dim_device_catalog(cur),
                "dict_nature_map": load_dict_nature_map(cur),
                "dict_owner_category_map": load_dict_owner_category_map(cur),
                "dict_cooperation_map": load_dict_cooperation_map(cur),
            }
        conn.commit()
    print("Loaded seeds:", counts)


if __name__ == "__main__":
    main()
