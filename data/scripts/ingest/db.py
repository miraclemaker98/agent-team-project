"""Shared DB connection and hashing helpers for local ingest scripts."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path

import psycopg
from dotenv import load_dotenv

REPO_ROOT = Path(__file__).resolve().parents[3]
SEEDS_DIR = REPO_ROOT / "data" / "seeds"
RAW_DIR = REPO_ROOT / "Background-information" / "02-raw-data"
ANALYSIS_DIR = REPO_ROOT / "Background-information" / "03-analysis-and-mappings"


def load_env() -> None:
    env_path = REPO_ROOT / ".env.local"
    if env_path.exists():
        load_dotenv(env_path, override=False)


def get_conn() -> psycopg.Connection:
    load_env()
    password = os.getenv("SUPABASE_DB_PASSWORD")
    ref = os.getenv("SUPABASE_PROJECT_REF")
    pooler_host = os.getenv("SUPABASE_POOLER_HOST")
    pooler_user = os.getenv("SUPABASE_POOLER_USER") or (f"postgres.{ref}" if ref else None)
    pooler_port = int(os.getenv("SUPABASE_POOLER_PORT", "5432"))

    # Prefer IPv4 Supavisor session pooler when configured (direct db.<ref>.supabase.co is IPv6-only)
    if pooler_host and pooler_user and password:
        return psycopg.connect(
            host=pooler_host,
            port=pooler_port,
            dbname=os.getenv("SUPABASE_DB_NAME", "postgres"),
            user=pooler_user,
            password=password,
            sslmode="require",
            autocommit=False,
        )

    host = os.getenv("SUPABASE_DB_HOST")
    if host and password:
        return psycopg.connect(
            host=host,
            port=int(os.getenv("SUPABASE_DB_PORT", "5432")),
            dbname=os.getenv("SUPABASE_DB_NAME", "postgres"),
            user=os.getenv("SUPABASE_DB_USER", "postgres"),
            password=password,
            sslmode="require",
            autocommit=False,
        )

    db_url = os.getenv("DATABASE_URL")
    if db_url:
        return psycopg.connect(db_url, sslmode="require", autocommit=False)
    raise RuntimeError("Missing Supabase DB credentials in .env.local")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
