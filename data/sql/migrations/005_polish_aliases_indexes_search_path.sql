-- 005_polish_aliases_indexes_search_path.sql
-- Purpose:
--   1. Fix Supabase Security Advisor WARN: set immutable search_path on all 6 dwd functions.
--   2. Fix Supabase Performance Advisor INFO: add 4 covering indexes on foreign key columns.
--   3. Enrich owner dim_enterprise.aliases with parenthesis-stripped base names and short aliases
--      so tender notices match corporate names reliably without modifying ods raw data.

-- 1. Covering indexes for foreign keys
CREATE INDEX IF NOT EXISTS idx_dim_enterprise_region_code
    ON dwd.dim_enterprise (region_code);
CREATE INDEX IF NOT EXISTS idx_fact_notice_ods_raw_id
    ON dwd.fact_tender_notice (ods_raw_id);
CREATE INDEX IF NOT EXISTS idx_fact_notice_region_code
    ON dwd.fact_tender_notice (region_code);
CREATE INDEX IF NOT EXISTS idx_fact_notice_winner
    ON dwd.fact_tender_notice (winner_enterprise_id)
    WHERE winner_enterprise_id IS NOT NULL;

-- 2. Lock down search_path on all dwd functions
ALTER FUNCTION dwd.normalize_text(text)                             SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION dwd.normalize_city(text)                             SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION dwd.resolve_region(text, text)                       SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION dwd.parse_amount_info(text, text, numeric, text)     SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION dwd.refresh_enterprises()                            SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION dwd.refresh_tender_notices(uuid)                     SET search_path = pg_catalog, pg_temp;

-- 3. Helper function to extract clean corporate base name & short alias from trailing （...）
CREATE OR REPLACE FUNCTION dwd.extract_owner_aliases(p_std_name text)
RETURNS text[]
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_base  text;
    v_inner text;
    v_out   text[] := '{}'::text[];
BEGIN
    IF p_std_name IS NULL OR p_std_name = '' THEN
        RETURN v_out;
    END IF;
    -- Skip multi-entity / non-corporate strings containing / or 及 or 相关平台
    IF p_std_name ~ '(/|相关平台|及.+集团|及子公司)' THEN
        RETURN v_out;
    END IF;

    v_base := trim(regexp_replace(p_std_name, '（[^）]*）$', ''));
    IF v_base <> '' AND v_base <> p_std_name AND length(v_base) >= 4 THEN
        v_out := array_append(v_out, v_base);
    END IF;

    v_inner := trim(COALESCE(substring(p_std_name FROM '（([^）]+)）$'), ''));
    IF v_inner <> ''
       AND length(v_inner) BETWEEN 2 AND 16
       AND v_inner !~ '(下属|旗下|子公司|全资|合资|管理|原|含|及|、)'
    THEN
        v_out := array_append(v_out, v_inner);
    END IF;

    RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION dwd.extract_owner_aliases(text) FROM PUBLIC, anon, authenticated;
