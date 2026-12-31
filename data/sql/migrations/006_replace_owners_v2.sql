-- 006_replace_owners_v2.sql
-- Purpose:
--   Full clean replacement of obsolete owner platform dataset (334 rows / 556 ods rows / 6+1 dict / dual baseline)
--   with the authoritative v5.0 owner list (223 rows from 【5.0】江苏省新能源业主单位清单(1).xlsx).
--   Introduces sec.owner_contacts for physical isolation of leader names while exposing only
--   sanitized sub-org names and has_sec_contacts boolean flag to ads.
-- Preserves: 262 suppliers, bridge_supplier_device, fact_cooperation, 11,631 tender notices, and manual_overrides.

-- ============================================================
-- 1. Drop views depending on obsolete owner columns
-- ============================================================
DROP VIEW IF EXISTS ads.v_map_city_overview;
DROP VIEW IF EXISTS ads.v_owner_profiles;
DROP VIEW IF EXISTS ads.v_dashboard_notices;

-- ============================================================
-- 2. Purge obsolete owner data & deprecated mapping table
-- ============================================================
UPDATE dwd.fact_tender_notice SET owner_enterprise_id = NULL;

DELETE FROM dwd.dim_enterprise
 WHERE is_owner = true
   AND is_supplier = false;

UPDATE dwd.dim_enterprise
   SET is_owner = false,
       owner_category = NULL
 WHERE is_owner = true;

DELETE FROM dwd.dq_issues
 WHERE target_table = 'dim_enterprise'
   AND issue_type IN ('missing_city_conflict', 'multi_or_non_legal_entity', 'region_mismatch');

DROP TABLE IF EXISTS dwd.dict_owner_category_map;
DROP TABLE IF EXISTS ods.raw_excel_owners CASCADE;

DELETE FROM ods.ingest_batches
 WHERE source_type = 'excel_owners';

-- ============================================================
-- 3. Rebuild ods.raw_excel_owners (13-col v5.0, non-sensitive only)
-- ============================================================
CREATE TABLE ods.raw_excel_owners (
    raw_id                  bigserial   PRIMARY KEY,
    batch_id                uuid        NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_file             text        NOT NULL,
    sheet_name              text        NOT NULL,
    source_row_num          integer     NOT NULL,
    raw_seq                 text,
    raw_enterprise_name     text,
    raw_category            text,
    raw_enterprise_nature   text,
    raw_business_desc       text,
    raw_reg_capital         text,
    raw_city                text,
    raw_reg_address         text,
    raw_actual_controller   text,
    raw_sub_orgs_sanitized  text,
    raw_contract_cnt_3y     text,
    raw_contract_amt_3y_wan text,
    raw_payload             jsonb       NOT NULL DEFAULT '{}'::jsonb,
    ingested_at             timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_raw_excel_owners_batch ON ods.raw_excel_owners (batch_id);
CREATE INDEX idx_raw_excel_owners_name  ON ods.raw_excel_owners (raw_enterprise_name);

COMMENT ON TABLE ods.raw_excel_owners IS '新版业主单位清单贴源表（【5.0】江苏省新能源业主单位清单，223行；J列领导姓名与K列负责人姓名已物理分流至 sec.owner_contacts）';

ALTER TABLE ods.raw_excel_owners ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE ods.raw_excel_owners FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE ods.raw_excel_owners_raw_id_seq FROM PUBLIC, anon, authenticated;

-- ============================================================
-- 4. Create sec.owner_contacts (strictly isolated PII table)
-- ============================================================
CREATE TABLE IF NOT EXISTS sec.owner_contacts (
    contact_id                bigserial   PRIMARY KEY,
    batch_id                  uuid        NOT NULL REFERENCES ods.ingest_batches(batch_id),
    source_file               text        NOT NULL,
    sheet_name                text        NOT NULL,
    source_row_num            integer     NOT NULL,
    raw_enterprise_name       text        NOT NULL,
    major_leaders_raw         text,
    sub_orgs_with_leaders_raw text,
    created_at                timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_owner_contacts_batch ON sec.owner_contacts (batch_id);
CREATE INDEX IF NOT EXISTS idx_owner_contacts_name  ON sec.owner_contacts (raw_enterprise_name);

COMMENT ON TABLE sec.owner_contacts IS '受限敏感隔离表：保存业主单位主要领导姓名与下设机构负责人姓名，严禁暴露至 ads 或公开接口';

ALTER TABLE sec.owner_contacts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE sec.owner_contacts FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE sec.owner_contacts_contact_id_seq FROM PUBLIC, anon, authenticated;

-- ============================================================
-- 5. Upgrade dwd.dim_enterprise & dwd.dq_issues schemas
-- ============================================================
DROP INDEX IF EXISTS dwd.idx_dim_enterprise_roles;

ALTER TABLE dwd.dim_enterprise
    DROP COLUMN IF EXISTS in_summary_baseline;

ALTER TABLE dwd.dim_enterprise
    DROP CONSTRAINT IF EXISTS dim_enterprise_owner_category_check;

ALTER TABLE dwd.dim_enterprise
    ADD CONSTRAINT dim_enterprise_owner_category_check
    CHECK (owner_category IS NULL OR owner_category IN (
        '五大六小',
        '央企（三桶油）',
        '省属平台',
        '市属平台'
    ));

ALTER TABLE dwd.dim_enterprise
    ADD COLUMN IF NOT EXISTS owner_enterprise_nature text
        CHECK (owner_enterprise_nature IS NULL OR owner_enterprise_nature IN (
            '央企', '国企', '政府派出机构/事业单位'
        )),
    ADD COLUMN IF NOT EXISTS reg_capital_yi          numeric(14,6)
        CHECK (reg_capital_yi IS NULL OR reg_capital_yi >= 0),
    ADD COLUMN IF NOT EXISTS actual_controller       text,
    ADD COLUMN IF NOT EXISTS sub_org_names           text[]  NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS contract_cnt_3y         integer
        CHECK (contract_cnt_3y IS NULL OR contract_cnt_3y >= 0),
    ADD COLUMN IF NOT EXISTS contract_amt_3y_wan     numeric(14,2)
        CHECK (contract_amt_3y_wan IS NULL OR contract_amt_3y_wan >= 0),
    ADD COLUMN IF NOT EXISTS owner_audit_note        text,
    ADD COLUMN IF NOT EXISTS has_sec_contacts        boolean NOT NULL DEFAULT false;

CREATE INDEX idx_dim_enterprise_roles
    ON dwd.dim_enterprise (is_owner, is_supplier, owner_category);

ALTER TABLE dwd.dq_issues
    DROP CONSTRAINT IF EXISTS dq_issues_issue_type_check;

ALTER TABLE dwd.dq_issues
    ADD CONSTRAINT dq_issues_issue_type_check
    CHECK (issue_type IN (
        'missing_city_conflict',
        'nature_unverified',
        'nature_contradiction',
        'region_mismatch',
        'amount_anomaly',
        'enterprise_risk_blocked',
        'enterprise_renamed',
        'multi_or_non_legal_entity',
        'duplicate_notice_suspect',
        'entity_not_found_suspect',
        'subsidiary_risk_alert'
    ));

-- ============================================================
-- 6. Upgrade helper functions (zero-width strip + Beijing/Chongqing)
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.normalize_text(p_text text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT regexp_replace(
        replace(
            replace(
                replace(
                    replace(
                        trim(regexp_replace(COALESCE(p_text, ''), E'[\u200B-\u200D\uFEFF]', '', 'g')),
                        '（', '('),
                '）', ')'),
            '；', ';'),
        '，', ','),
        '\s+', ' ', 'g'
    );
$$;

CREATE OR REPLACE FUNCTION dwd.normalize_city(p_city text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v text;
BEGIN
    v := trim(regexp_replace(COALESCE(p_city, ''), E'[\u200B-\u200D\uFEFF]', '', 'g'));
    IF v = '' THEN
        RETURN NULL;
    END IF;
    v := regexp_replace(v, '（.*$|\(.*$', '');
    v := regexp_replace(v, '市$', '');
    v := trim(v);
    IF v IN ('南京','无锡','徐州','常州','苏州','南通','连云港','淮安','盐城','扬州','镇江','泰州','宿迁','北京','重庆') THEN
        RETURN v;
    END IF;
    RETURN NULL;
END;
$$;

-- ============================================================
-- 7. Rebuild dwd.refresh_enterprises() for v5.0 owners + suppliers
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.refresh_enterprises()
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_owner_batch     uuid;
    v_supplier_batch  uuid;
    v_owner_cnt       integer := 0;
    v_central_cnt     integer := 0;
    v_platform_cnt    integer := 0;
    v_sec_cnt         integer := 0;
    v_conflict_cnt    integer := 0;
    v_rename_cnt      integer := 0;
    v_supplier_cnt    integer := 0;
    v_blocked_cnt     integer := 0;
    v_bridge_cnt      integer := 0;
    v_coop_cnt        integer := 0;
    v_dq_cnt          integer := 0;
    v_ov              record;
    v_target_id       uuid;
    v_remark_pattern  constant text := '(更名为|曾用名|存疑|不符|不一致|未检索|笔误|留空|折算|破产|法定代表人|工商快照|工商登记为|工商为|工商企业类型|工商主体|工商住所|名称含公司|合并口径|事业单位|派出机构|派出机关|内设机构|工作部门|行政机关|机关法人|机关单位|议事协调|指挥部|项目法人|不同主体|猎聘|半角括号|管理机构|全额拨款|开办资金)';
BEGIN
    SELECT batch_id INTO v_owner_batch
      FROM ods.ingest_batches
     WHERE source_type = 'excel_owners' AND status = 'success'
     ORDER BY finished_at DESC NULLS LAST, started_at DESC
     LIMIT 1;

    SELECT batch_id INTO v_supplier_batch
      FROM ods.ingest_batches
     WHERE source_type = 'excel_suppliers' AND status = 'success'
     ORDER BY finished_at DESC NULLS LAST, started_at DESC
     LIMIT 1;

    -- Clear open auto-generated enterprise/coop dq_issues before rebuild
    DELETE FROM dwd.dq_issues
     WHERE status = 'open'
       AND target_table IN ('dim_enterprise', 'fact_cooperation');

    -- ========================================================
    -- A. Owners v5.0 (single authoritative sheet, 223 entities)
    -- ========================================================
    IF v_owner_batch IS NOT NULL THEN
        DROP TABLE IF EXISTS _stg_owners_v2;
        CREATE TEMP TABLE _stg_owners_v2 ON COMMIT DROP AS
        WITH base AS (
            SELECT
                r.raw_id,
                r.batch_id,
                r.source_file,
                r.sheet_name,
                r.source_row_num,
                NULLIF(trim(COALESCE(r.raw_seq, '')), '') AS raw_seq,
                trim(regexp_replace(COALESCE(r.raw_enterprise_name, ''), E'[\u200B-\u200D\uFEFF]', '', 'g')) AS std_name,
                NULLIF(trim(COALESCE(r.raw_category, '')), '') AS raw_category,
                NULLIF(trim(COALESCE(r.raw_enterprise_nature, '')), '') AS raw_enterprise_nature,
                NULLIF(trim(COALESCE(r.raw_business_desc, '')), '') AS business_desc,
                NULLIF(trim(COALESCE(r.raw_reg_capital, '')), '') AS raw_reg_capital,
                dwd.normalize_city(r.raw_city) AS city_name,
                NULLIF(trim(COALESCE(r.raw_reg_address, '')), '') AS reg_address,
                NULLIF(trim(COALESCE(r.raw_actual_controller, '')), '') AS raw_col_i,
                NULLIF(trim(COALESCE(r.raw_sub_orgs_sanitized, '')), '') AS raw_sub_orgs_sanitized,
                NULLIF(trim(COALESCE(r.raw_contract_cnt_3y, '')), '') AS raw_contract_cnt_3y,
                NULLIF(trim(COALESCE(r.raw_contract_amt_3y_wan, '')), '') AS raw_contract_amt_3y_wan,
                EXISTS (
                    SELECT 1
                      FROM sec.owner_contacts sc
                     WHERE sc.batch_id = r.batch_id
                       AND sc.source_row_num = r.source_row_num
                       AND (
                           NULLIF(trim(COALESCE(sc.major_leaders_raw, '')), '') IS NOT NULL
                           OR NULLIF(trim(COALESCE(sc.sub_orgs_with_leaders_raw, '')), '') IS NOT NULL
                       )
                ) AS has_sec_contacts
            FROM ods.raw_excel_owners r
            WHERE r.batch_id = v_owner_batch
              AND NULLIF(trim(regexp_replace(COALESCE(r.raw_enterprise_name, ''), E'[\u200B-\u200D\uFEFF]', '', 'g')), '') IS NOT NULL
        ),
        parsed AS (
            SELECT
                b.*,
                CASE b.raw_category
                    WHEN '五大六小' THEN '五大六小'
                    WHEN '/'       THEN '央企（三桶油）'
                    WHEN '省属平台' THEN '省属平台'
                    WHEN '市属平台' THEN '市属平台'
                    ELSE NULL
                END AS owner_category,
                CASE b.raw_enterprise_nature
                    WHEN '央企' THEN '央企'
                    WHEN '国企' THEN '国企'
                    WHEN '政府派出机构/事业单位' THEN '政府派出机构/事业单位'
                    ELSE NULL
                END AS owner_enterprise_nature,
                CASE
                    WHEN b.raw_enterprise_nature IN ('央企', '国企') THEN '国有及国有控股'
                    ELSE NULL
                END AS ownership,
                CASE
                    WHEN b.raw_reg_capital IS NOT NULL AND b.raw_reg_capital ~ '^\d+(\.\d+)?$'
                    THEN b.raw_reg_capital::numeric(14,6)
                    ELSE NULL
                END AS reg_capital_yi,
                CASE
                    WHEN b.raw_contract_cnt_3y IS NOT NULL
                         AND b.raw_contract_cnt_3y <> '/'
                         AND b.raw_contract_cnt_3y ~ '^\d+(\.0+)?$'
                    THEN b.raw_contract_cnt_3y::numeric::integer
                    ELSE NULL
                END AS contract_cnt_3y,
                CASE
                    WHEN b.raw_contract_amt_3y_wan IS NOT NULL
                         AND b.raw_contract_amt_3y_wan <> '/'
                         AND b.raw_contract_amt_3y_wan ~ '^\d+(\.\d+)?$'
                    THEN b.raw_contract_amt_3y_wan::numeric(14,2)
                    ELSE NULL
                END AS contract_amt_3y_wan,
                -- Split col I into pure actual_controller vs owner_audit_note
                CASE
                    WHEN b.raw_col_i IS NULL THEN NULL
                    WHEN b.raw_col_i ~ v_remark_pattern THEN NULL
                    ELSE b.raw_col_i
                END AS actual_controller,
                CASE
                    WHEN b.raw_col_i IS NOT NULL AND b.raw_col_i ~ v_remark_pattern THEN b.raw_col_i
                    ELSE NULL
                END AS owner_audit_note,
                -- Detect renames & extract alias
                (COALESCE(b.raw_col_i, '') ~ '(更名为|现工商登记名称为|由.+更名)') AS has_rename_history,
                CASE
                    WHEN COALESCE(b.raw_col_i, '') ~ '(更名为|现工商登记名称为|由.+更名)'
                    THEN b.raw_col_i
                    ELSE NULL
                END AS rename_note,
                COALESCE(
                    NULLIF(substring(b.raw_col_i FROM '(?:更名为|现工商登记名称为)([^\s，,；;。]+)'), ''),
                    NULLIF(substring(b.raw_col_i FROM '由([^\s，,；;。]+?)更名'), '')
                ) AS rename_alias,
                -- Parse sanitized sub_org_names array (zero leader names)
                (
                    SELECT COALESCE(array_agg(DISTINCT clean_tok), '{}'::text[])
                      FROM (
                          SELECT trim(regexp_replace(
                                     regexp_replace(tok, '等[（(][^）)]*[）)]$', ''),
                                     '等+$', ''
                                 )) AS clean_tok
                            FROM regexp_split_to_table(COALESCE(b.raw_sub_orgs_sanitized, ''), '[；;、]+') AS tok
                      ) s
                     WHERE clean_tok <> '' AND clean_tok <> '等'
                ) AS sub_org_names,
                -- Detect city mismatch between listed city_name and reg_address
                (
                    b.reg_address IS NOT NULL
                    AND b.city_name IS NOT NULL
                    AND (
                        EXISTS (
                            SELECT 1
                              FROM dwd.dim_region rc
                             WHERE rc.region_level = 'city'
                               AND rc.province_name = '江苏省'
                               AND rc.city_name <> b.city_name
                               AND b.reg_address LIKE '%' || rc.city_name || '市%'
                        )
                        OR EXISTS (
                            SELECT 1
                              FROM dwd.dim_region rd
                             WHERE rd.region_level = 'district'
                               AND rd.city_name <> b.city_name
                               AND rd.district_name <> '鼓楼区'
                               AND b.reg_address LIKE '%' || rd.district_name || '%'
                        )
                    )
                ) AS region_conflict_flag,
                -- Best-effort conflict city description for dq_issues
                COALESCE(
                    (SELECT rc.city_name
                       FROM dwd.dim_region rc
                      WHERE rc.region_level = 'city'
                        AND rc.province_name = '江苏省'
                        AND rc.city_name <> b.city_name
                        AND b.reg_address LIKE '%' || rc.city_name || '市%'
                      LIMIT 1),
                    (SELECT rd.city_name || '（' || rd.district_name || '）'
                       FROM dwd.dim_region rd
                      WHERE rd.region_level = 'district'
                        AND rd.city_name <> b.city_name
                        AND rd.district_name <> '鼓楼区'
                        AND b.reg_address LIKE '%' || rd.district_name || '%'
                      LIMIT 1)
                ) AS conflict_target_city,
                -- Best-effort same-city district name (only when address matches listed city)
                (
                    SELECT rd.district_name
                      FROM dwd.dim_region rd
                     WHERE rd.region_level = 'district'
                       AND rd.city_name = b.city_name
                       AND b.reg_address LIKE '%' || rd.district_name || '%'
                     ORDER BY length(rd.district_name) DESC
                     LIMIT 1
                ) AS matched_district
            FROM base b
        )
        SELECT * FROM parsed;

        -- Remove any stale owners absent from latest authoritative batch (preserves UUIDs on idempotent re-run)
        UPDATE dwd.fact_tender_notice f
           SET owner_enterprise_id = NULL
         WHERE f.owner_enterprise_id IN (
             SELECT e.enterprise_id
               FROM dwd.dim_enterprise e
              WHERE e.is_owner = true
                AND e.is_supplier = false
                AND e.std_name NOT IN (SELECT s.std_name FROM _stg_owners_v2 s)
         );

        DELETE FROM dwd.dim_enterprise e
         WHERE e.is_owner = true
           AND e.is_supplier = false
           AND e.std_name NOT IN (SELECT s.std_name FROM _stg_owners_v2 s);

        UPDATE dwd.dim_enterprise e
           SET is_owner = false,
               owner_category = NULL
         WHERE e.is_owner = true
           AND e.std_name NOT IN (SELECT s.std_name FROM _stg_owners_v2 s);

        -- Upsert 223 authoritative owners
        INSERT INTO dwd.dim_enterprise (
            std_name, aliases,
            is_owner, owner_category, owner_enterprise_nature,
            business_desc, reg_capital_yi, actual_controller, sub_org_names,
            contract_cnt_3y, contract_amt_3y_wan, owner_audit_note, has_sec_contacts,
            region_code, city_name, district_name, reg_address, region_conflict_flag,
            ownership,
            has_rename_history, rename_note,
            ods_trace, updated_at
        )
        SELECT
            s.std_name,
            (
                SELECT COALESCE(array_agg(DISTINCT x), '{}'::text[])
                  FROM unnest(
                      dwd.extract_owner_aliases(s.std_name)
                      || CASE WHEN s.rename_alias IS NOT NULL THEN ARRAY[s.rename_alias] ELSE '{}'::text[] END
                  ) x
                 WHERE x IS NOT NULL AND x <> '' AND x <> s.std_name
            ) AS aliases,
            true,
            s.owner_category,
            s.owner_enterprise_nature,
            s.business_desc,
            s.reg_capital_yi,
            s.actual_controller,
            s.sub_org_names,
            s.contract_cnt_3y,
            s.contract_amt_3y_wan,
            s.owner_audit_note,
            s.has_sec_contacts,
            reg.region_code,
            COALESCE(reg.city_name, s.city_name),
            CASE WHEN s.region_conflict_flag THEN NULL ELSE reg.district_name END,
            s.reg_address,
            s.region_conflict_flag,
            s.ownership,
            s.has_rename_history,
            s.rename_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file,
                'sheet_name', s.sheet_name,
                'row_num', s.source_row_num,
                'seq', s.raw_seq,
                'batch_id', s.batch_id
            )),
            now()
        FROM _stg_owners_v2 s
        LEFT JOIN LATERAL dwd.resolve_region(
            s.city_name,
            CASE WHEN s.region_conflict_flag THEN NULL ELSE s.matched_district END
        ) reg ON true
        ON CONFLICT (std_name) DO UPDATE SET
            aliases                 = (SELECT COALESCE(array_agg(DISTINCT x), '{}'::text[]) FROM unnest(dwd.dim_enterprise.aliases || EXCLUDED.aliases) x WHERE x IS NOT NULL AND x <> '' AND x <> EXCLUDED.std_name),
            is_owner                = true,
            owner_category          = EXCLUDED.owner_category,
            owner_enterprise_nature = EXCLUDED.owner_enterprise_nature,
            business_desc           = EXCLUDED.business_desc,
            reg_capital_yi          = EXCLUDED.reg_capital_yi,
            actual_controller       = EXCLUDED.actual_controller,
            sub_org_names           = EXCLUDED.sub_org_names,
            contract_cnt_3y         = EXCLUDED.contract_cnt_3y,
            contract_amt_3y_wan     = EXCLUDED.contract_amt_3y_wan,
            owner_audit_note        = EXCLUDED.owner_audit_note,
            has_sec_contacts        = EXCLUDED.has_sec_contacts,
            region_code             = COALESCE(EXCLUDED.region_code, dwd.dim_enterprise.region_code),
            city_name               = COALESCE(EXCLUDED.city_name, dwd.dim_enterprise.city_name),
            district_name           = CASE WHEN EXCLUDED.region_conflict_flag THEN NULL ELSE COALESCE(EXCLUDED.district_name, dwd.dim_enterprise.district_name) END,
            reg_address             = COALESCE(EXCLUDED.reg_address, dwd.dim_enterprise.reg_address),
            region_conflict_flag    = EXCLUDED.region_conflict_flag,
            ownership               = CASE WHEN dwd.dim_enterprise.is_supplier THEN COALESCE(dwd.dim_enterprise.ownership, EXCLUDED.ownership) ELSE EXCLUDED.ownership END,
            has_rename_history      = CASE WHEN dwd.dim_enterprise.is_supplier THEN (dwd.dim_enterprise.has_rename_history OR EXCLUDED.has_rename_history) ELSE EXCLUDED.has_rename_history END,
            rename_note             = COALESCE(EXCLUDED.rename_note, dwd.dim_enterprise.rename_note),
            ods_trace               = CASE
                                        WHEN dwd.dim_enterprise.is_supplier THEN EXCLUDED.ods_trace || dwd.dim_enterprise.ods_trace
                                        ELSE EXCLUDED.ods_trace
                                      END,
            updated_at              = now();

        -- Register owner dq_issues
        -- 1. Region mismatches (8 rows)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'region_mismatch', 'medium',
            format('表列地市为「%s」，但注册地址指向「%s」（地址：%s）%s',
                   s.city_name, COALESCE(s.conflict_target_city, '外市'), COALESCE(s.reg_address, '空'),
                   CASE WHEN s.owner_audit_note IS NOT NULL THEN ' | ' || s.owner_audit_note ELSE '' END),
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE s.region_conflict_flag = true;

        -- 2. Enterprise renames (8 rows)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'enterprise_renamed', 'medium',
            format('业主企业更名提醒：%s', s.rename_note),
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE s.has_rename_history = true;

        -- 3. Entity not found / suspected typo (1 row: seq 47)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'entity_not_found_suspect', 'high',
            s.owner_audit_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE COALESCE(s.owner_audit_note, '') ~ '未检索到';

        -- 4. Special ownership / unverified enterprise nature (3 rows: seq 91/122/157)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'nature_unverified', 'low',
            COALESCE(s.owner_audit_note, '原表企业性质留空，待核实'),
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE s.owner_enterprise_nature IS NULL
          AND COALESCE(s.owner_audit_note, '') !~ '未检索到';

        -- 5. Subsidiary bankruptcy risk alert (1 row: seq 54)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'subsidiary_risk_alert', 'high',
            s.owner_audit_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE COALESCE(s.owner_audit_note, '') ~ '破产';

        -- 6. Owner nature contradiction (1 row: seq 187)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id, 'dim_enterprise', s.std_name, 'nature_contradiction', 'medium',
            s.owner_audit_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file, 'sheet_name', s.sheet_name,
                'row_num', s.source_row_num, 'seq', s.raw_seq, 'batch_id', s.batch_id
            ))
        FROM _stg_owners_v2 s
        WHERE COALESCE(s.owner_audit_note, '') ~ '猎聘';
    END IF;

    -- ========================================================
    -- B. Suppliers (262 rows) + bridge + fact_cooperation (unchanged)
    -- ========================================================
    IF v_supplier_batch IS NOT NULL THEN
        INSERT INTO dwd.dim_enterprise (
            std_name, aliases, parent_group_clue,
            is_supplier, supplier_supply_type,
            region_code, city_name, district_name, reg_address,
            ownership, legal_form, listing_status, operating_status, nature_raw_note,
            scale_tier, scale_raw,
            is_blocked, block_reason,
            has_rename_history, rename_note,
            ods_trace, updated_at
        )
        SELECT
            trim(s.raw_enterprise_name) AS std_name,
            '{}'::text[] AS aliases,
            NULLIF(nm.parent_group_clue, '') AS parent_group_clue,
            true AS is_supplier,
            CASE trim(COALESCE(s.raw_supply_type, ''))
                WHEN '设备' THEN '设备'
                WHEN '材料' THEN '材料'
                WHEN '设备和材料' THEN '设备及材料'
                WHEN '设备及材料' THEN '设备及材料'
                ELSE NULL
            END AS supplier_supply_type,
            reg.region_code,
            COALESCE(reg.city_name, dwd.normalize_city(s.raw_region)) AS city_name,
            reg.district_name,
            NULLIF(trim(COALESCE(s.raw_reg_address, '')), '') AS reg_address,
            nm.ownership,
            nm.legal_form,
            nm.listing_status,
            nm.operating_status,
            NULLIF(nm.dq_note, '') AS nature_raw_note,
            substring(COALESCE(s.raw_scale, '') FROM '(大型|中型|小型|微型)') AS scale_tier,
            NULLIF(trim(COALESCE(s.raw_scale, '')), '') AS scale_raw,
            COALESCE(nm.operating_status IN ('吊销未注销', '注销'), false) AS is_blocked,
            CASE
                WHEN nm.operating_status IN ('吊销未注销', '注销')
                THEN format('经营状态异常：%s（原表 %s 第 %s 行）', nm.operating_status, s.sheet_name, s.source_row_num)
                ELSE NULL
            END AS block_reason,
            NULLIF(trim(COALESCE(sec.rename_clue_extracted, '')), '') IS NOT NULL AS has_rename_history,
            NULLIF(trim(COALESCE(sec.rename_clue_extracted, '')), '') AS rename_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file,
                'sheet_name', s.sheet_name,
                'row_num', s.source_row_num,
                'batch_id', s.batch_id
            )) AS ods_trace,
            now()
        FROM ods.raw_excel_suppliers s
        LEFT JOIN dwd.dict_nature_map nm
          ON nm.norm_raw_text = dwd.normalize_text(s.raw_nature)
        LEFT JOIN sec.enterprise_sensitive sec
          ON sec.batch_id = s.batch_id
         AND sec.source_file = s.source_file
         AND sec.sheet_name = s.sheet_name
         AND sec.source_row_num = s.source_row_num
        LEFT JOIN LATERAL dwd.resolve_region(
            dwd.normalize_city(s.raw_region),
            NULLIF(substring(COALESCE(s.raw_region, '') FROM '[（(]([^）)]+)[）)]'), '')
        ) reg ON true
        WHERE s.batch_id = v_supplier_batch
          AND NULLIF(trim(COALESCE(s.raw_enterprise_name, '')), '') IS NOT NULL
        ON CONFLICT (std_name) DO UPDATE SET
            parent_group_clue    = COALESCE(EXCLUDED.parent_group_clue, dwd.dim_enterprise.parent_group_clue),
            is_supplier          = true,
            supplier_supply_type = EXCLUDED.supplier_supply_type,
            region_code          = COALESCE(EXCLUDED.region_code, dwd.dim_enterprise.region_code),
            city_name            = COALESCE(EXCLUDED.city_name, dwd.dim_enterprise.city_name),
            district_name        = COALESCE(EXCLUDED.district_name, dwd.dim_enterprise.district_name),
            reg_address          = COALESCE(EXCLUDED.reg_address, dwd.dim_enterprise.reg_address),
            ownership            = EXCLUDED.ownership,
            legal_form           = EXCLUDED.legal_form,
            listing_status       = COALESCE(EXCLUDED.listing_status, dwd.dim_enterprise.listing_status),
            operating_status     = EXCLUDED.operating_status,
            nature_raw_note      = COALESCE(EXCLUDED.nature_raw_note, dwd.dim_enterprise.nature_raw_note),
            scale_tier           = EXCLUDED.scale_tier,
            scale_raw            = EXCLUDED.scale_raw,
            is_blocked           = EXCLUDED.is_blocked,
            block_reason         = EXCLUDED.block_reason,
            has_rename_history   = EXCLUDED.has_rename_history,
            rename_note          = EXCLUDED.rename_note,
            ods_trace            = CASE
                                     WHEN dwd.dim_enterprise.is_owner THEN dwd.dim_enterprise.ods_trace || EXCLUDED.ods_trace
                                     ELSE EXCLUDED.ods_trace
                                   END,
            updated_at           = now();

        DELETE FROM dwd.bridge_supplier_device;
        INSERT INTO dwd.bridge_supplier_device (enterprise_id, device_name, raw_products_text)
        SELECT DISTINCT
            e.enterprise_id,
            trim(prod_tok) AS device_name,
            trim(s.raw_products) AS raw_products_text
        FROM ods.raw_excel_suppliers s
        JOIN dwd.dim_enterprise e
          ON e.std_name = trim(s.raw_enterprise_name)
        CROSS JOIN LATERAL regexp_split_to_table(COALESCE(s.raw_products, ''), '[、+/，,]+') AS prod_tok
        WHERE s.batch_id = v_supplier_batch
          AND trim(prod_tok) <> ''
        ON CONFLICT (enterprise_id, device_name) DO NOTHING;

        DELETE FROM dwd.fact_cooperation;
        INSERT INTO dwd.fact_cooperation (
            enterprise_id, partner_tier, cooperation_raw,
            classify_method, verify_status, review_note, ods_trace, updated_at
        )
        SELECT
            e.enterprise_id,
            CASE
                WHEN NULLIF(trim(COALESCE(s.raw_cooperation, '')), '') IS NULL THEN '暂无记录'
                ELSE COALESCE(cm.partner_tier, '待核实')
            END AS partner_tier,
            COALESCE(NULLIF(trim(s.raw_cooperation), ''), '') AS cooperation_raw,
            CASE
                WHEN NULLIF(trim(COALESCE(s.raw_cooperation, '')), '') IS NULL THEN 'rule'
                ELSE COALESCE(cm.classify_method, 'rule')
            END AS classify_method,
            CASE
                WHEN NULLIF(trim(COALESCE(s.raw_cooperation, '')), '') IS NULL THEN '已核实'
                WHEN cm.reviewed_at IS NOT NULL THEN '已核实'
                ELSE '待核实'
            END AS verify_status,
            CASE
                WHEN NULLIF(trim(COALESCE(s.raw_cooperation, '')), '') IS NULL THEN '原表空白，暂无合作记录'
                ELSE COALESCE(cm.review_note, '未命中合作分类字典，待人工甄别')
            END AS review_note,
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file,
                'sheet_name', s.sheet_name,
                'row_num', s.source_row_num,
                'batch_id', s.batch_id
            )) AS ods_trace,
            now()
        FROM ods.raw_excel_suppliers s
        JOIN dwd.dim_enterprise e
          ON e.std_name = trim(s.raw_enterprise_name)
        LEFT JOIN dwd.dict_cooperation_map cm
          ON cm.norm_raw_text = dwd.normalize_text(s.raw_cooperation)
        WHERE s.batch_id = v_supplier_batch;

        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            v_supplier_batch, 'dim_enterprise', e.std_name, 'enterprise_risk_blocked', 'high',
            e.block_reason, e.ods_trace
        FROM dwd.dim_enterprise e
        WHERE e.is_supplier = true AND e.is_blocked = true;

        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            v_supplier_batch, 'dim_enterprise', e.std_name, 'enterprise_renamed', 'medium',
            format('企业存在更名记录：%s', e.rename_note), e.ods_trace
        FROM dwd.dim_enterprise e
        WHERE e.is_supplier = true AND e.has_rename_history = true;

        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            v_supplier_batch, 'dim_enterprise', e.std_name, 'nature_unverified', 'low',
            COALESCE(e.nature_raw_note, '原表未明确所有制，待核实'), e.ods_trace
        FROM dwd.dim_enterprise e
        WHERE e.is_supplier = true AND e.ownership IS NULL;

        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            v_supplier_batch, 'dim_enterprise', e.std_name, 'nature_contradiction', 'medium',
            e.nature_raw_note, e.ods_trace
        FROM dwd.dim_enterprise e
        WHERE e.is_supplier = true AND COALESCE(e.nature_raw_note, '') LIKE '%交叉核对%';
    END IF;

    -- ========================================================
    -- C. Apply active manual_overrides LAST (human > rules)
    -- ========================================================
    FOR v_ov IN
        SELECT *
          FROM dwd.manual_overrides
         WHERE is_active = true
           AND target_table IN ('dim_enterprise', 'fact_cooperation')
         ORDER BY created_at ASC, override_id ASC
    LOOP
        IF v_ov.target_table = 'dim_enterprise' THEN
            SELECT enterprise_id INTO v_target_id
              FROM dwd.dim_enterprise
             WHERE enterprise_id::text = v_ov.target_key OR std_name = v_ov.target_key
             LIMIT 1;
            IF v_target_id IS NOT NULL THEN
                CASE v_ov.field_name
                    WHEN 'ownership'               THEN UPDATE dwd.dim_enterprise SET ownership = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'legal_form'              THEN UPDATE dwd.dim_enterprise SET legal_form = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'listing_status'          THEN UPDATE dwd.dim_enterprise SET listing_status = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'operating_status'        THEN UPDATE dwd.dim_enterprise SET operating_status = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'owner_category'          THEN UPDATE dwd.dim_enterprise SET owner_category = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'owner_enterprise_nature' THEN UPDATE dwd.dim_enterprise SET owner_enterprise_nature = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'reg_capital_yi'          THEN UPDATE dwd.dim_enterprise SET reg_capital_yi = NULLIF(v_ov.override_value, '')::numeric(14,6), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'actual_controller'       THEN UPDATE dwd.dim_enterprise SET actual_controller = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'contract_cnt_3y'         THEN UPDATE dwd.dim_enterprise SET contract_cnt_3y = NULLIF(v_ov.override_value, '')::integer, updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'contract_amt_3y_wan'     THEN UPDATE dwd.dim_enterprise SET contract_amt_3y_wan = NULLIF(v_ov.override_value, '')::numeric(14,2), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'owner_audit_note'        THEN UPDATE dwd.dim_enterprise SET owner_audit_note = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'region_conflict_flag'    THEN UPDATE dwd.dim_enterprise SET region_conflict_flag = COALESCE(v_ov.override_value::boolean, false), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'is_blocked'              THEN UPDATE dwd.dim_enterprise SET is_blocked = COALESCE(v_ov.override_value::boolean, false), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'block_reason'            THEN UPDATE dwd.dim_enterprise SET block_reason = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'parent_group_clue'       THEN UPDATE dwd.dim_enterprise SET parent_group_clue = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'scale_tier'              THEN UPDATE dwd.dim_enterprise SET scale_tier = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'business_desc'           THEN UPDATE dwd.dim_enterprise SET business_desc = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'has_rename_history'      THEN UPDATE dwd.dim_enterprise SET has_rename_history = COALESCE(v_ov.override_value::boolean, false), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'rename_note'             THEN UPDATE dwd.dim_enterprise SET rename_note = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    ELSE NULL;
                END CASE;
            END IF;
        ELSIF v_ov.target_table = 'fact_cooperation' THEN
            SELECT enterprise_id INTO v_target_id
              FROM dwd.dim_enterprise
             WHERE enterprise_id::text = v_ov.target_key OR std_name = v_ov.target_key
             LIMIT 1;
            IF v_target_id IS NOT NULL THEN
                CASE v_ov.field_name
                    WHEN 'partner_tier'  THEN UPDATE dwd.fact_cooperation SET partner_tier = v_ov.override_value, classify_method = 'manual_override', verify_status = '已核实', review_note = v_ov.reason, updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'verify_status' THEN UPDATE dwd.fact_cooperation SET verify_status = v_ov.override_value, updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'review_note'   THEN UPDATE dwd.fact_cooperation SET review_note = v_ov.override_value, updated_at = now() WHERE enterprise_id = v_target_id;
                    ELSE NULL;
                END CASE;
            END IF;
        END IF;
    END LOOP;

    SELECT count(*) FILTER (WHERE is_owner),
           count(*) FILTER (WHERE is_owner AND owner_category IN ('五大六小', '央企（三桶油）')),
           count(*) FILTER (WHERE is_owner AND owner_category IN ('省属平台', '市属平台')),
           count(*) FILTER (WHERE is_owner AND has_sec_contacts),
           count(*) FILTER (WHERE is_owner AND region_conflict_flag),
           count(*) FILTER (WHERE is_owner AND has_rename_history),
           count(*) FILTER (WHERE is_supplier),
           count(*) FILTER (WHERE is_blocked)
      INTO v_owner_cnt, v_central_cnt, v_platform_cnt, v_sec_cnt, v_conflict_cnt, v_rename_cnt, v_supplier_cnt, v_blocked_cnt
      FROM dwd.dim_enterprise;
    SELECT count(*) INTO v_bridge_cnt FROM dwd.bridge_supplier_device;
    SELECT count(*) INTO v_coop_cnt FROM dwd.fact_cooperation;
    SELECT count(*) INTO v_dq_cnt FROM dwd.dq_issues WHERE status = 'open';

    RETURN jsonb_build_object(
        'owner_entities', v_owner_cnt,
        'owner_central_entities', v_central_cnt,
        'owner_platform_entities', v_platform_cnt,
        'owner_with_sec_contacts', v_sec_cnt,
        'owner_region_conflicts', v_conflict_cnt,
        'owner_renames', v_rename_cnt,
        'supplier_entities', v_supplier_cnt,
        'blocked_entities', v_blocked_cnt,
        'bridge_rows', v_bridge_cnt,
        'coop_rows', v_coop_cnt,
        'open_dq_issues', v_dq_cnt
    );
END;
$$;

-- ============================================================
-- 8. Enhance dwd.refresh_tender_notices() to also match aliases & sub_org_names
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.refresh_tender_notices(p_batch_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_total      integer := 0;
    v_anomalies  integer := 0;
    v_dups       integer := 0;
    v_matched    integer := 0;
    v_ov         record;
BEGIN
    WITH src AS (
        SELECT DISTINCT ON (dedup_key)
            r.raw_id,
            r.batch_id,
            r.source_platform,
            NULLIF(trim(COALESCE(r.source_notice_id, '')), '') AS source_notice_id,
            trim(r.source_url) AS source_url,
            CASE
                WHEN NULLIF(trim(COALESCE(r.source_notice_id, '')), '') IS NOT NULL
                    THEN r.source_platform || ':' || trim(r.source_notice_id)
                ELSE regexp_replace(lower(trim(r.source_url)), '^https?://', '')
            END AS dedup_key,
            trim(r.raw_title) AS title,
            NULLIF(trim(COALESCE(r.raw_stage, '')), '') AS raw_stage,
            r.raw_city,
            r.raw_district,
            NULLIF(trim(COALESCE(r.raw_publish_date, '')), '') AS raw_publish_date,
            NULLIF(trim(COALESCE(r.raw_deadline, '')), '') AS raw_deadline,
            NULLIF(trim(COALESCE(r.raw_amount_text, '')), '') AS raw_amount_text,
            COALESCE(
                NULLIF(trim(COALESCE(r.raw_tenderer, '')), ''),
                NULLIF(trim(substring(COALESCE(r.raw_payload->>'ab', '') FROM '招标人为[：:\s]*([^，,。；;\s]{3,40})')), '')
            ) AS tenderer_name_raw,
            NULLIF(trim(COALESCE(r.raw_winner, '')), '') AS winner_name_raw,
            r.raw_payload
        FROM ods.raw_web_notices r
        WHERE (p_batch_id IS NULL OR r.batch_id = p_batch_id)
          AND NULLIF(trim(COALESCE(r.raw_title, '')), '') IS NOT NULL
          AND NULLIF(trim(COALESCE(r.source_url, '')), '') IS NOT NULL
        ORDER BY
            CASE
                WHEN NULLIF(trim(COALESCE(r.source_notice_id, '')), '') IS NOT NULL
                    THEN r.source_platform || ':' || trim(r.source_notice_id)
                ELSE regexp_replace(lower(trim(r.source_url)), '^https?://', '')
            END,
            (CASE WHEN r.raw_payload->>'ab' IS NOT NULL AND r.raw_payload->>'ab' <> '' THEN 1 ELSE 0 END) DESC,
            (CASE WHEN r.raw_amount_text IS NOT NULL AND r.raw_amount_text <> '' THEN 1 ELSE 0 END) DESC,
            r.raw_id DESC
    ),
    enriched AS (
        SELECT
            s.*,
            reg.region_code,
            reg.city_name,
            reg.district_name,
            NULLIF(trim(COALESCE(s.raw_payload->>'code', '')), '') AS project_code,
            CASE
                WHEN COALESCE(s.raw_stage, '') ~ '(失败|撤销|流标|终止|废标)' OR s.title ~ '(流标|废标|招标失败|终止公告)' THEN '撤销流标'
                WHEN COALESCE(s.raw_stage, '') ~ '(更正|变更|澄清|补遗)' OR s.title ~ '(更正公告|澄清修改|答疑变更)' THEN '更正'
                WHEN COALESCE(s.raw_stage, '') ~ '(中标结果|成交公告|中标公告|结果公示|中标公示)' THEN '中标结果'
                WHEN COALESCE(s.raw_stage, '') ~ '候选人' THEN '中标候选人'
                WHEN COALESCE(s.raw_stage, '') ~ '招标计划' THEN '招标计划'
                WHEN COALESCE(s.raw_stage, '') ~ '采购公告' THEN '采购公告'
                WHEN COALESCE(s.raw_stage, '') ~ '(招标公告|资审|资格预审|提前公示|房建市政-招标公告|水利工程-招标公告|交通工程-招标公告)' THEN '招标公告'
                ELSE '其他'
            END AS stage,
            amt.section_amount_yuan,
            amt.section_amount_type,
            amt.project_total_yuan,
            CASE
                WHEN s.title ~ '#ggzycsxm#' THEN true
                ELSE amt.is_amount_anomaly
            END AS is_amount_anomaly,
            (
                SELECT COALESCE(array_agg(DISTINCT t), '{}'::text[])
                FROM unnest(
                    ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(s.raw_payload->'en') = 'array' THEN s.raw_payload->'en' ELSE '[]'::jsonb END))
                    || ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(s.raw_payload->'energy') = 'array' THEN s.raw_payload->'energy' ELSE '[]'::jsonb END))
                    || CASE WHEN NULLIF(s.raw_payload->>'k', '') IS NOT NULL THEN ARRAY[s.raw_payload->>'k'] ELSE '{}'::text[] END
                    || CASE WHEN s.title ~ '(光伏|渔光|农光|屋顶分布式)' THEN ARRAY['光伏'] ELSE '{}'::text[] END
                    || CASE WHEN s.title ~ '风电' THEN ARRAY['风电'] ELSE '{}'::text[] END
                    || CASE WHEN s.title ~ '储能' THEN ARRAY['储能'] ELSE '{}'::text[] END
                    || CASE WHEN s.title ~ '(充电桩|充换电|光储充)' THEN ARRAY['充电'] ELSE '{}'::text[] END
                    || CASE WHEN s.title ~ '(微电网|源网荷储|综合能源|零碳园区)' THEN ARRAY['综合能源'] ELSE '{}'::text[] END
                ) t
                WHERE t IS NOT NULL AND trim(t) <> ''
            ) AS energy_tags,
            CASE
                WHEN s.raw_publish_date ~ '^\d{4}-\d{2}-\d{2}' THEN substring(s.raw_publish_date FROM '^\d{4}-\d{2}-\d{2}')::date
                ELSE NULL
            END AS publish_date,
            CASE
                WHEN s.raw_deadline ~ '^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}' THEN (substring(s.raw_deadline FROM '^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}') || ':00+08')::timestamptz
                WHEN s.raw_deadline ~ '^\d{4}-\d{2}-\d{2}' THEN (substring(s.raw_deadline FROM '^\d{4}-\d{2}-\d{2}') || ' 00:00:00+08')::timestamptz
                ELSE NULL
            END AS deadline_at,
            -- Match owner by std_name -> aliases (incl. renamed names) -> clean sub_org_names
            (
                SELECT e.enterprise_id
                  FROM dwd.dim_enterprise e
                 WHERE s.tenderer_name_raw IS NOT NULL
                   AND e.is_owner = true
                   AND (
                       e.std_name = s.tenderer_name_raw
                       OR s.tenderer_name_raw = ANY(e.aliases)
                       OR (
                           length(s.tenderer_name_raw) >= 6
                           AND s.tenderer_name_raw !~ '(等|代管|事业部|采油厂|研究中心)$'
                           AND s.tenderer_name_raw = ANY(e.sub_org_names)
                       )
                   )
                 ORDER BY
                     CASE
                         WHEN e.std_name = s.tenderer_name_raw THEN 1
                         WHEN s.tenderer_name_raw = ANY(e.aliases) THEN 2
                         ELSE 3
                     END
                 LIMIT 1
            ) AS owner_enterprise_id,
            (
                SELECT e.enterprise_id
                  FROM dwd.dim_enterprise e
                 WHERE s.winner_name_raw IS NOT NULL
                   AND (e.std_name = s.winner_name_raw OR s.winner_name_raw = ANY(e.aliases))
                 LIMIT 1
            ) AS winner_enterprise_id
        FROM src s
        LEFT JOIN LATERAL dwd.resolve_region(s.raw_city, s.raw_district) reg ON true
        LEFT JOIN LATERAL dwd.parse_amount_info(
            s.raw_amount_text,
            s.raw_payload->>'cal',
            CASE WHEN jsonb_typeof(s.raw_payload->'a') = 'number' THEN (s.raw_payload->>'a')::numeric ELSE NULL END,
            s.raw_payload->>'ak'
        ) amt ON true
    )
    INSERT INTO dwd.fact_tender_notice (
        dedup_key, source_platform, source_notice_id, source_url, all_source_urls,
        region_code, city_name, district_name, owner_enterprise_id, winner_enterprise_id,
        title, project_code, section_key, stage, energy_tags,
        tenderer_name_raw, winner_name_raw,
        section_amount_yuan, section_amount_type, project_total_yuan, amount_raw_text, is_amount_anomaly,
        publish_date, deadline_at, batch_id, ods_raw_id, updated_at
    )
    SELECT
        e.dedup_key,
        e.source_platform,
        e.source_notice_id,
        e.source_url,
        ARRAY[e.source_url],
        e.region_code,
        e.city_name,
        e.district_name,
        e.owner_enterprise_id,
        e.winner_enterprise_id,
        e.title,
        e.project_code,
        COALESCE(
            NULLIF(e.project_code, ''),
            COALESCE(e.city_name, 'UNK') || ':' || regexp_replace(e.title, '(中标结果公告|中标候选人公示|中标公告|成交公告|招标公告|采购公告|澄清修改公告|更正公告|招标计划|最高限价公示|\(第[0-9]+次.*?\))$', '')
        ) AS section_key,
        e.stage,
        e.energy_tags,
        e.tenderer_name_raw,
        e.winner_name_raw,
        CASE WHEN e.is_amount_anomaly THEN NULL ELSE e.section_amount_yuan END,
        e.section_amount_type,
        e.project_total_yuan,
        e.raw_amount_text,
        e.is_amount_anomaly,
        e.publish_date,
        e.deadline_at,
        e.batch_id,
        e.raw_id,
        now()
    FROM enriched e
    ON CONFLICT (dedup_key) DO UPDATE SET
        all_source_urls      = (SELECT array_agg(DISTINCT u) FROM unnest(dwd.fact_tender_notice.all_source_urls || EXCLUDED.all_source_urls) u),
        region_code          = COALESCE(EXCLUDED.region_code, dwd.fact_tender_notice.region_code),
        city_name            = COALESCE(EXCLUDED.city_name, dwd.fact_tender_notice.city_name),
        district_name        = COALESCE(EXCLUDED.district_name, dwd.fact_tender_notice.district_name),
        owner_enterprise_id  = EXCLUDED.owner_enterprise_id,
        winner_enterprise_id = COALESCE(EXCLUDED.winner_enterprise_id, dwd.fact_tender_notice.winner_enterprise_id),
        project_code         = COALESCE(EXCLUDED.project_code, dwd.fact_tender_notice.project_code),
        tenderer_name_raw    = COALESCE(EXCLUDED.tenderer_name_raw, dwd.fact_tender_notice.tenderer_name_raw),
        winner_name_raw      = COALESCE(EXCLUDED.winner_name_raw, dwd.fact_tender_notice.winner_name_raw),
        section_amount_yuan  = CASE
                                 WHEN EXCLUDED.is_amount_anomaly THEN NULL
                                 ELSE COALESCE(EXCLUDED.section_amount_yuan, dwd.fact_tender_notice.section_amount_yuan)
                               END,
        section_amount_type  = COALESCE(EXCLUDED.section_amount_type, dwd.fact_tender_notice.section_amount_type),
        project_total_yuan   = COALESCE(EXCLUDED.project_total_yuan, dwd.fact_tender_notice.project_total_yuan),
        amount_raw_text      = COALESCE(EXCLUDED.amount_raw_text, dwd.fact_tender_notice.amount_raw_text),
        is_amount_anomaly    = EXCLUDED.is_amount_anomaly,
        energy_tags          = (SELECT COALESCE(array_agg(DISTINCT t), '{}'::text[]) FROM unnest(dwd.fact_tender_notice.energy_tags || EXCLUDED.energy_tags) t),
        deadline_at          = COALESCE(EXCLUDED.deadline_at, dwd.fact_tender_notice.deadline_at),
        batch_id             = EXCLUDED.batch_id,
        ods_raw_id           = EXCLUDED.ods_raw_id,
        updated_at           = now();

    WITH ranked AS (
        SELECT
            notice_id,
            row_number() OVER (
                PARTITION BY section_key
                ORDER BY
                    publish_date DESC NULLS LAST,
                    CASE stage
                        WHEN '中标结果'   THEN 6
                        WHEN '中标候选人' THEN 5
                        WHEN '撤销流标'   THEN 5
                        WHEN '更正'       THEN 4
                        WHEN '招标公告'   THEN 3
                        WHEN '采购公告'   THEN 3
                        WHEN '招标计划'   THEN 2
                        ELSE 1
                    END DESC,
                    ods_raw_id DESC NULLS LAST
            ) AS rn
        FROM dwd.fact_tender_notice
    )
    UPDATE dwd.fact_tender_notice f
       SET is_latest_stage = (r.rn = 1)
      FROM ranked r
     WHERE f.notice_id = r.notice_id
       AND f.is_latest_stage IS DISTINCT FROM (r.rn = 1);

    FOR v_ov IN
        SELECT *
          FROM dwd.manual_overrides
         WHERE is_active = true
           AND target_table = 'fact_tender_notice'
         ORDER BY created_at ASC, override_id ASC
    LOOP
        CASE v_ov.field_name
            WHEN 'stage'               THEN UPDATE dwd.fact_tender_notice SET stage = v_ov.override_value, updated_at = now() WHERE notice_id::text = v_ov.target_key OR dedup_key = v_ov.target_key;
            WHEN 'section_amount_yuan' THEN UPDATE dwd.fact_tender_notice SET section_amount_yuan = NULLIF(v_ov.override_value, '')::numeric(18,2), is_amount_anomaly = false, updated_at = now() WHERE notice_id::text = v_ov.target_key OR dedup_key = v_ov.target_key;
            WHEN 'is_amount_anomaly'   THEN UPDATE dwd.fact_tender_notice SET is_amount_anomaly = v_ov.override_value::boolean, section_amount_yuan = CASE WHEN v_ov.override_value::boolean THEN NULL ELSE section_amount_yuan END, updated_at = now() WHERE notice_id::text = v_ov.target_key OR dedup_key = v_ov.target_key;
            ELSE NULL;
        END CASE;
    END LOOP;

    DELETE FROM dwd.dq_issues
     WHERE status = 'open'
       AND target_table = 'fact_tender_notice';

    INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
    SELECT
        f.batch_id, 'fact_tender_notice', f.dedup_key, 'amount_anomaly', 'medium',
        format('异常金额或测试公告（已置 NULL 不计入汇总）：%s | %s', COALESCE(f.amount_raw_text, '无金额文本'), left(f.title, 60)),
        jsonb_build_array(jsonb_build_object('source_url', f.source_url, 'batch_id', f.batch_id, 'ods_raw_id', f.ods_raw_id))
    FROM dwd.fact_tender_notice f
    WHERE f.is_amount_anomaly = true;

    INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
    SELECT
        min(f.batch_id::text)::uuid,
        'fact_tender_notice',
        COALESCE(f.city_name, 'UNK') || '|' || COALESCE(f.publish_date::text, 'UNK') || '|' || f.stage || '|' || left(f.title, 40),
        'duplicate_notice_suspect',
        'low',
        format('同市同日同阶段同标题但链接不同的疑似转载公告（%s 条）：%s', count(*), left(f.title, 60)),
        jsonb_agg(jsonb_build_object('dedup_key', f.dedup_key, 'source_url', f.source_url))
    FROM dwd.fact_tender_notice f
    WHERE f.city_name IS NOT NULL AND f.publish_date IS NOT NULL
    GROUP BY f.city_name, f.publish_date, f.stage, f.title
    HAVING count(*) > 1;

    SELECT count(*),
           count(*) FILTER (WHERE is_amount_anomaly),
           count(*) FILTER (WHERE owner_enterprise_id IS NOT NULL)
      INTO v_total, v_anomalies, v_matched
      FROM dwd.fact_tender_notice;
    SELECT count(*) INTO v_dups
      FROM dwd.dq_issues
     WHERE target_table = 'fact_tender_notice' AND issue_type = 'duplicate_notice_suspect' AND status = 'open';

    RETURN jsonb_build_object(
        'fact_notice_total', v_total,
        'owner_matched_notices', v_matched,
        'amount_anomalies', v_anomalies,
        'duplicate_suspect_groups', v_dups
    );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA dwd FROM PUBLIC, anon, authenticated;

-- ============================================================
-- 9. Rebuild ads views (strictly non-PII, read-only)
-- ============================================================
CREATE VIEW ads.v_map_city_overview
WITH (security_invoker = false) AS
SELECT
    r.region_code,
    r.city_name,
    r.lat,
    r.lng,
    count(e.enterprise_id) FILTER (WHERE e.is_owner) AS owner_cnt,
    count(e.enterprise_id) FILTER (WHERE e.is_owner AND e.owner_category IN ('五大六小', '央企（三桶油）')) AS owner_central_cnt,
    count(e.enterprise_id) FILTER (WHERE e.is_owner AND e.owner_category IN ('省属平台', '市属平台')) AS owner_platform_cnt,
    COALESCE(sum(e.contract_cnt_3y) FILTER (WHERE e.is_owner), 0)::bigint AS owner_contract_cnt_3y,
    COALESCE(sum(e.contract_amt_3y_wan) FILTER (WHERE e.is_owner), 0)::numeric(18,2) AS owner_contract_amt_3y_wan,
    count(e.enterprise_id) FILTER (WHERE e.is_supplier AND NOT e.is_blocked) AS supplier_ok_cnt,
    count(e.enterprise_id) FILTER (WHERE e.is_blocked) AS supplier_blocked_cnt,
    COALESCE(t.effective_section_cnt, 0) AS effective_section_cnt,
    COALESCE(t.notice_3d_cnt, 0) AS notice_3d_cnt,
    COALESCE(t.notice_30d_cnt, 0) AS notice_30d_cnt,
    COALESCE(t.open_opportunity_cnt, 0) AS open_opportunity_cnt,
    COALESCE(t.large_project_2e_cnt, 0) AS large_project_2e_cnt,
    COALESCE(t.energy_notice_cnt, 0) AS energy_notice_cnt,
    COALESCE(t.effective_section_amount_yuan, 0)::numeric(18,2) AS effective_section_amount_yuan,
    GREATEST(max(e.updated_at), t.last_sync_at) AS last_sync_at
FROM dwd.dim_region r
LEFT JOIN dwd.dim_enterprise e
  ON e.city_name = r.city_name
LEFT JOIN dws.v_city_tender_stats t
  ON t.city_name = r.city_name
WHERE r.region_level = 'city'
  AND r.province_name = '江苏省'
GROUP BY
    r.region_code, r.city_name, r.lat, r.lng,
    t.effective_section_cnt, t.notice_3d_cnt, t.notice_30d_cnt,
    t.open_opportunity_cnt, t.large_project_2e_cnt, t.energy_notice_cnt,
    t.effective_section_amount_yuan, t.last_sync_at;

CREATE VIEW ads.v_owner_profiles
WITH (security_invoker = false) AS
WITH owner_notices AS (
    SELECT
        owner_enterprise_id,
        count(*) AS matched_notice_cnt,
        max(publish_date) AS latest_notice_date
    FROM dwd.fact_tender_notice
    WHERE owner_enterprise_id IS NOT NULL
    GROUP BY owner_enterprise_id
)
SELECT
    e.enterprise_id,
    e.std_name,
    e.aliases,
    e.city_name,
    e.district_name,
    e.owner_category,
    e.owner_enterprise_nature,
    e.ownership,
    e.reg_capital_yi,
    e.reg_address,
    e.actual_controller,
    e.business_desc,
    e.sub_org_names,
    e.contract_cnt_3y,
    e.contract_amt_3y_wan,
    e.has_sec_contacts,
    e.region_conflict_flag,
    e.has_rename_history,
    e.rename_note,
    e.owner_audit_note,
    COALESCE(onot.matched_notice_cnt, 0) AS matched_notice_cnt,
    onot.latest_notice_date,
    e.ods_trace,
    e.updated_at
FROM dwd.dim_enterprise e
LEFT JOIN owner_notices onot
  ON onot.owner_enterprise_id = e.enterprise_id
WHERE e.is_owner = true;

CREATE VIEW ads.v_dashboard_notices
WITH (security_invoker = false) AS
SELECT
    f.notice_id,
    f.city_name,
    f.district_name,
    f.title,
    f.project_code,
    f.stage,
    f.is_latest_stage,
    (
        f.stage IN ('招标公告', '采购公告')
        AND f.is_latest_stage = true
        AND (f.deadline_at IS NULL OR f.deadline_at >= now())
    ) AS is_open_opportunity,
    f.section_amount_yuan,
    f.section_amount_type,
    f.project_total_yuan,
    f.amount_raw_text,
    f.is_amount_anomaly,
    f.is_large_project_2e,
    f.tenderer_name_raw,
    f.winner_name_raw,
    f.owner_enterprise_id,
    o.owner_category AS matched_owner_category,
    o.business_desc  AS matched_owner_business_desc,
    f.energy_tags,
    f.publish_date,
    f.deadline_at,
    f.source_platform,
    f.source_url,
    f.updated_at AS last_sync_at
FROM dwd.fact_tender_notice f
LEFT JOIN dwd.dim_enterprise o
  ON o.enterprise_id = f.owner_enterprise_id;

GRANT USAGE ON SCHEMA ads TO anon, authenticated;
GRANT SELECT ON ads.v_map_city_overview TO anon, authenticated;
GRANT SELECT ON ads.v_owner_profiles    TO anon, authenticated;
GRANT SELECT ON ads.v_dashboard_notices TO anon, authenticated;
