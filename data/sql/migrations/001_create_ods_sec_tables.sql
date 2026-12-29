-- 001_create_ods_sec_tables.sql
-- Purpose: Create ods (append-only raw layer) and sec (restricted PII/equity layer) tables.
-- Security: Neither ods nor sec is exposed via Supabase Data API; RLS enabled as defense in depth.

-- ============================================================
-- 1. ods.ingest_batches
-- ============================================================
CREATE TABLE IF NOT EXISTS ods.ingest_batches (
    batch_id       uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
    source_type    text        NOT NULL CHECK (source_type IN ('excel_owners', 'excel_suppliers', 'html_snapshot', 'web_crawler')),
    source_name    text        NOT NULL,
    file_sha256    text,
    record_count   integer     NOT NULL DEFAULT 0 CHECK (record_count >= 0),
    status         text        NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'success', 'failed')),
    error_message  text,
    started_at     timestamptz NOT NULL DEFAULT now(),
    finished_at    timestamptz
);

COMMENT ON TABLE ods.ingest_batches IS '采集与导入批次追踪表（1 行 = 1 次导入或抓取任务）';

-- ============================================================
-- 2. ods.raw_excel_owners
-- ============================================================
CREATE TABLE IF NOT EXISTS ods.raw_excel_owners (
    raw_id               bigserial   PRIMARY KEY,
    batch_id             uuid        NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_file          text        NOT NULL,
    sheet_name           text        NOT NULL,
    is_summary_sheet     boolean     NOT NULL DEFAULT false,
    source_row_num       integer     NOT NULL,
    raw_city             text,
    raw_seq              text,
    raw_enterprise_name  text,
    raw_category         text,
    raw_business_desc    text,
    raw_payload          jsonb       NOT NULL DEFAULT '{}'::jsonb,
    ingested_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_raw_excel_owners_batch ON ods.raw_excel_owners (batch_id);
CREATE INDEX IF NOT EXISTS idx_raw_excel_owners_summary ON ods.raw_excel_owners (is_summary_sheet, sheet_name);
CREATE INDEX IF NOT EXISTS idx_raw_excel_owners_name ON ods.raw_excel_owners (raw_enterprise_name);

COMMENT ON TABLE ods.raw_excel_owners IS '发包平台 Excel 贴源原始行（全省汇总表 + 13 市清单，只追加不改原值）';

-- ============================================================
-- 3. ods.raw_excel_suppliers (non-sensitive columns ONLY)
-- ============================================================
CREATE TABLE IF NOT EXISTS ods.raw_excel_suppliers (
    raw_id               bigserial   PRIMARY KEY,
    batch_id             uuid        NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_file          text        NOT NULL,
    sheet_name           text        NOT NULL,
    source_row_num       integer     NOT NULL,
    raw_seq              text,
    raw_supply_type      text,
    raw_products         text,
    raw_enterprise_name  text,
    raw_nature           text,
    raw_region           text,
    raw_reg_address      text,
    raw_scale            text,
    raw_cooperation      text,
    raw_payload          jsonb       NOT NULL DEFAULT '{}'::jsonb,
    ingested_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_raw_excel_suppliers_batch ON ods.raw_excel_suppliers (batch_id);
CREATE INDEX IF NOT EXISTS idx_raw_excel_suppliers_name ON ods.raw_excel_suppliers (raw_enterprise_name);

COMMENT ON TABLE ods.raw_excel_suppliers IS '供应链单位目录贴源原始行（第 6-8 列敏感信息已分流至 sec.enterprise_sensitive）';

-- ============================================================
-- 4. ods.raw_web_notices
-- ============================================================
CREATE TABLE IF NOT EXISTS ods.raw_web_notices (
    raw_id            bigserial   PRIMARY KEY,
    batch_id          uuid        NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_platform   text        NOT NULL,
    source_notice_id  text,
    source_url        text        NOT NULL,
    raw_title         text        NOT NULL,
    raw_stage         text,
    raw_city          text,
    raw_district      text,
    raw_publish_date  text,
    raw_deadline      text,
    raw_amount_text   text,
    raw_tenderer      text,
    raw_winner        text,
    raw_payload       jsonb       NOT NULL DEFAULT '{}'::jsonb,
    ingested_at       timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_raw_web_notices_batch ON ods.raw_web_notices (batch_id);
CREATE INDEX IF NOT EXISTS idx_raw_web_notices_platform_nid ON ods.raw_web_notices (source_platform, source_notice_id) WHERE source_notice_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_raw_web_notices_url ON ods.raw_web_notices (source_url);

COMMENT ON TABLE ods.raw_web_notices IS '招投标公告贴源原始表（历史 HTML 快照与增量爬虫统一入口，只追加不改原值）';

-- ============================================================
-- 5. sec.enterprise_sensitive (STRICTLY ISOLATED)
-- ============================================================
CREATE TABLE IF NOT EXISTS sec.enterprise_sensitive (
    sensitive_id            bigserial     PRIMARY KEY,
    batch_id                uuid          NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_file             text          NOT NULL,
    sheet_name              text          NOT NULL,
    source_row_num          integer       NOT NULL,
    raw_enterprise_name     text          NOT NULL,
    legal_representative    text,
    legal_rep_equity_raw    text,
    legal_rep_equity_ratio  numeric(6,4)  CHECK (legal_rep_equity_ratio IS NULL OR (legal_rep_equity_ratio >= 0 AND legal_rep_equity_ratio <= 1)),
    equity_penetration_raw  text,
    rename_clue_extracted   text,
    created_at              timestamptz   NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_enterprise_sensitive_batch ON sec.enterprise_sensitive (batch_id);
CREATE INDEX IF NOT EXISTS idx_enterprise_sensitive_name ON sec.enterprise_sensitive (raw_enterprise_name);

COMMENT ON TABLE sec.enterprise_sensitive IS '受限敏感隔离表：保存自然人法人姓名、直接持股比例与股权穿透原文，严禁暴露至 ads 或公开接口';

-- ============================================================
-- Defense-in-depth RLS & privileges
-- ============================================================
ALTER TABLE ods.ingest_batches        ENABLE ROW LEVEL SECURITY;
ALTER TABLE ods.raw_excel_owners      ENABLE ROW LEVEL SECURITY;
ALTER TABLE ods.raw_excel_suppliers   ENABLE ROW LEVEL SECURITY;
ALTER TABLE ods.raw_web_notices       ENABLE ROW LEVEL SECURITY;
ALTER TABLE sec.enterprise_sensitive  ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON ALL TABLES IN SCHEMA ods FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA ods FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA sec FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA sec FROM PUBLIC, anon, authenticated;
