-- 002_create_dwd_star_schema.sql
-- Purpose: Create dwd star schema (3 dict tables, 3 dim tables, 1 bridge table, 2 fact tables, 2 governance tables).
-- Security: dwd is NOT exposed in Data API. RLS enabled on all tables; manual_overrides restricted to app_metadata.role reviewers.

-- ============================================================
-- A. Mapping Dictionary Tables (3)
-- ============================================================
CREATE TABLE IF NOT EXISTS dwd.dict_nature_map (
    norm_raw_text     text     PRIMARY KEY,
    raw_examples      text[]   NOT NULL DEFAULT '{}',
    ownership         text     CHECK (ownership IS NULL OR ownership IN ('民营', '国有及国有控股', '外资', '中外合资')),
    legal_form        text,
    listing_status    text     CHECK (listing_status IS NULL OR listing_status IN ('上市', '非上市', '新三板挂牌')),
    operating_status  text     CHECK (operating_status IS NULL OR operating_status IN ('存续', '吊销未注销', '注销', '其他')),
    parent_group_clue text,
    dq_note           text
);

COMMENT ON TABLE dwd.dict_nature_map IS '企业性质四维标准化映射字典（待核实存 NULL）';

CREATE TABLE IF NOT EXISTS dwd.dict_owner_category_map (
    norm_raw_text          text     PRIMARY KEY,
    raw_example            text,
    std_category           text     CHECK (std_category IS NULL OR std_category IN (
                                        '机关事业单位',
                                        '市属综合国企',
                                        '市属专业国企',
                                        '区县属国资平台',
                                        '功能区/园区平台',
                                        '区县及园区专业国企'
                                    )),
    extracted_district     text,
    extracted_parent_group text,
    implies_listing        boolean  NOT NULL DEFAULT false,
    dq_note                text
);

COMMENT ON TABLE dwd.dict_owner_category_map IS '发包主体 72 种旧写法到 6 个固定类别映射字典（待核实存 NULL）';

CREATE TABLE IF NOT EXISTS dwd.dict_cooperation_map (
    norm_raw_text    text        PRIMARY KEY,
    partner_tier     text        NOT NULL CHECK (partner_tier IN (
                                     '真供货_八局',
                                     '真供货_中建其他',
                                     '参标未中标',
                                     '反向合作_中建承建其厂房',
                                     '联合体合作',
                                     '暂无记录',
                                     '待核实'
                                 )),
    classify_method  text        NOT NULL CHECK (classify_method IN ('rule', 'llm_assisted', 'manual_override')),
    review_note      text,
    reviewed_by      text,
    reviewed_at      timestamptz
);

COMMENT ON TABLE dwd.dict_cooperation_map IS '中建合作记录真伪分类字典（离线预标 + 人工审核定稿，供 SQL 确定性关联）';

-- ============================================================
-- B. Dimension Tables (3) & Bridge Table (1)
-- ============================================================
CREATE TABLE IF NOT EXISTS dwd.dim_region (
    region_code   text          PRIMARY KEY,
    province_name text          NOT NULL DEFAULT '江苏省',
    city_name     text          NOT NULL,
    district_name text,
    region_level  text          NOT NULL CHECK (region_level IN ('city', 'district')),
    lat           numeric(9,6),
    lng           numeric(9,6),
    UNIQUE (city_name, district_name)
);

CREATE INDEX IF NOT EXISTS idx_dim_region_city ON dwd.dim_region (city_name);

COMMENT ON TABLE dwd.dim_region IS '江苏省行政区划维表（13 地级市 + 95 县级行政区，GB/T 2260 标准码）';

CREATE TABLE IF NOT EXISTS dwd.dim_enterprise (
    enterprise_id        uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    std_name             text         NOT NULL UNIQUE,
    aliases              text[]       NOT NULL DEFAULT '{}',
    credit_code          text         UNIQUE,
    parent_group_clue    text,
    -- Roles & baseline
    is_owner             boolean      NOT NULL DEFAULT false,
    is_supplier          boolean      NOT NULL DEFAULT false,
    owner_category       text         CHECK (owner_category IS NULL OR owner_category IN (
                                          '机关事业单位',
                                          '市属综合国企',
                                          '市属专业国企',
                                          '区县属国资平台',
                                          '功能区/园区平台',
                                          '区县及园区专业国企'
                                      )),
    supplier_supply_type text         CHECK (supplier_supply_type IS NULL OR supplier_supply_type IN ('设备', '材料', '设备及材料')),
    in_summary_baseline  boolean      NOT NULL DEFAULT false,
    business_tags        text[]       NOT NULL DEFAULT '{}',
    business_desc        text,
    -- Region
    region_code          text         REFERENCES dwd.dim_region(region_code),
    city_name            text,
    district_name        text,
    reg_address          text,
    region_conflict_flag boolean      NOT NULL DEFAULT false,
    -- Four-dimensional nature (unknown MUST be NULL)
    ownership            text         CHECK (ownership IS NULL OR ownership IN ('民营', '国有及国有控股', '外资', '中外合资')),
    legal_form           text,
    listing_status       text         CHECK (listing_status IS NULL OR listing_status IN ('上市', '非上市', '新三板挂牌')),
    operating_status     text         CHECK (operating_status IS NULL OR operating_status IN ('存续', '吊销未注销', '注销', '其他')),
    nature_raw_note      text,
    -- Scale & risk
    scale_tier           text,
    scale_raw            text,
    is_blocked           boolean      NOT NULL DEFAULT false,
    block_reason         text,
    has_rename_history   boolean      NOT NULL DEFAULT false,
    rename_note          text,
    -- Lineage & audit
    ods_trace            jsonb        NOT NULL DEFAULT '[]'::jsonb,
    updated_at           timestamptz  NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_dim_enterprise_city ON dwd.dim_enterprise (city_name);
CREATE INDEX IF NOT EXISTS idx_dim_enterprise_roles ON dwd.dim_enterprise (is_owner, is_supplier, in_summary_baseline);
CREATE INDEX IF NOT EXISTS idx_dim_enterprise_blocked ON dwd.dim_enterprise (is_blocked) WHERE is_blocked = true;
CREATE INDEX IF NOT EXISTS idx_dim_enterprise_aliases_gin ON dwd.dim_enterprise USING gin (aliases);

COMMENT ON TABLE dwd.dim_enterprise IS '企业统一主档维表（1 行 = 1 家独立法人/机构主体，不含自然人隐私）';

CREATE TABLE IF NOT EXISTS dwd.dim_device_catalog (
    rule_id       serial  PRIMARY KEY,
    project_type  text    NOT NULL,
    device_name   text    NOT NULL,
    match_level   text    NOT NULL CHECK (match_level IN ('core', 'optional')),
    rule_version  text    NOT NULL DEFAULT 'v0.0.1',
    UNIQUE (project_type, device_name)
);

CREATE INDEX IF NOT EXISTS idx_dim_device_catalog_device ON dwd.dim_device_catalog (device_name);

COMMENT ON TABLE dwd.dim_device_catalog IS '新能源工程类型—标准产品词匹配规则维表（7 类工程 × core/optional）';

CREATE TABLE IF NOT EXISTS dwd.bridge_supplier_device (
    enterprise_id     uuid  NOT NULL REFERENCES dwd.dim_enterprise(enterprise_id) ON DELETE CASCADE,
    device_name       text  NOT NULL,
    raw_products_text text,
    PRIMARY KEY (enterprise_id, device_name)
);

CREATE INDEX IF NOT EXISTS idx_bridge_supplier_device_name ON dwd.bridge_supplier_device (device_name);

COMMENT ON TABLE dwd.bridge_supplier_device IS '供应商—单个标准产品多对多桥接表';

-- ============================================================
-- C. Fact Tables (2)
-- ============================================================
CREATE TABLE IF NOT EXISTS dwd.fact_tender_notice (
    notice_id            uuid           PRIMARY KEY DEFAULT gen_random_uuid(),
    dedup_key            text           NOT NULL UNIQUE,
    source_platform      text           NOT NULL,
    source_notice_id     text,
    source_url           text           NOT NULL,
    all_source_urls      text[]         NOT NULL DEFAULT '{}',
    -- Foreign keys
    region_code          text           REFERENCES dwd.dim_region(region_code),
    city_name            text,
    district_name        text,
    owner_enterprise_id  uuid           REFERENCES dwd.dim_enterprise(enterprise_id),
    winner_enterprise_id uuid           REFERENCES dwd.dim_enterprise(enterprise_id),
    -- Business attributes
    title                text           NOT NULL,
    project_code         text,
    section_key          text,
    stage                text           NOT NULL CHECK (stage IN (
                                            '招标计划', '招标公告', '采购公告',
                                            '中标候选人', '中标结果', '更正', '撤销流标', '其他'
                                        )),
    is_latest_stage      boolean        NOT NULL DEFAULT true,
    energy_tags          text[]         NOT NULL DEFAULT '{}',
    tenderer_name_raw    text,
    winner_name_raw      text,
    -- Dual amount caliber (Yuan; unknown MUST be NULL, never 0)
    section_amount_yuan  numeric(18,2),
    section_amount_type  text           CHECK (section_amount_type IS NULL OR section_amount_type IN (
                                            '估算', '预算', '最高限价', '合同金额', '中标价', '未知'
                                        )),
    project_total_yuan   numeric(18,2),
    amount_raw_text      text,
    is_amount_anomaly    boolean        NOT NULL DEFAULT false,
    is_large_project_2e  boolean        GENERATED ALWAYS AS (
                                            COALESCE(section_amount_yuan, 0) >= 200000000
                                            AND NOT is_amount_anomaly
                                        ) STORED,
    -- Timestamps (Asia/Shanghai display)
    publish_date         date,
    deadline_at          timestamptz,
    batch_id             uuid           NOT NULL REFERENCES ods.ingest_batches(batch_id),
    ods_raw_id           bigint         REFERENCES ods.raw_web_notices(raw_id),
    updated_at           timestamptz    NOT NULL DEFAULT now(),
    CONSTRAINT chk_anomaly_amount_null CHECK (NOT (is_amount_anomaly AND section_amount_yuan IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS idx_fact_notice_city_date ON dwd.fact_tender_notice (city_name, publish_date DESC);
CREATE INDEX IF NOT EXISTS idx_fact_notice_stage_latest ON dwd.fact_tender_notice (stage, is_latest_stage);
CREATE INDEX IF NOT EXISTS idx_fact_notice_owner ON dwd.fact_tender_notice (owner_enterprise_id) WHERE owner_enterprise_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_fact_notice_section ON dwd.fact_tender_notice (section_key) WHERE section_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_fact_notice_batch ON dwd.fact_tender_notice (batch_id);
CREATE INDEX IF NOT EXISTS idx_fact_notice_energy_gin ON dwd.fact_tender_notice USING gin (energy_tags);

COMMENT ON TABLE dwd.fact_tender_notice IS '招投标公告原子事实表（1 行 = 1 条独立公开公告，标段金额与工程总投资双口径分列）';

CREATE TABLE IF NOT EXISTS dwd.fact_cooperation (
    coop_id             uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    enterprise_id       uuid         NOT NULL REFERENCES dwd.dim_enterprise(enterprise_id) ON DELETE CASCADE,
    partner_tier        text         NOT NULL CHECK (partner_tier IN (
                                         '真供货_八局',
                                         '真供货_中建其他',
                                         '参标未中标',
                                         '反向合作_中建承建其厂房',
                                         '联合体合作',
                                         '暂无记录',
                                         '待核实'
                                     )),
    is_verified_supply  boolean      GENERATED ALWAYS AS (
                                         partner_tier IN ('真供货_八局', '真供货_中建其他')
                                     ) STORED,
    cooperation_raw     text,
    classify_method     text         NOT NULL CHECK (classify_method IN ('rule', 'llm_assisted', 'manual_override')),
    verify_status       text         NOT NULL DEFAULT '待核实' CHECK (verify_status IN ('已核实', '待核实')),
    review_note         text,
    ods_trace           jsonb        NOT NULL DEFAULT '[]'::jsonb,
    updated_at          timestamptz  NOT NULL DEFAULT now(),
    UNIQUE (enterprise_id, cooperation_raw)
);

CREATE INDEX IF NOT EXISTS idx_fact_coop_enterprise ON dwd.fact_cooperation (enterprise_id);
CREATE INDEX IF NOT EXISTS idx_fact_coop_verified ON dwd.fact_cooperation (is_verified_supply, partner_tier);

COMMENT ON TABLE dwd.fact_cooperation IS '历史合作履历事实表（严格区分真供货、参标未中标、反向工程承建、联合体合作）';

-- ============================================================
-- D. Governance Tables (2)
-- ============================================================
CREATE TABLE IF NOT EXISTS dwd.manual_overrides (
    override_id     uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    target_table    text         NOT NULL CHECK (target_table IN ('dim_enterprise', 'fact_cooperation', 'fact_tender_notice')),
    target_key      text         NOT NULL,
    field_name      text         NOT NULL,
    override_value  text,
    reason          text         NOT NULL,
    evidence_ref    text,
    reviewer        text         NOT NULL,
    is_active       boolean      NOT NULL DEFAULT true,
    created_at      timestamptz  NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_manual_overrides_lookup ON dwd.manual_overrides (target_table, target_key, field_name, created_at DESC) WHERE is_active = true;

COMMENT ON TABLE dwd.manual_overrides IS '人工修订覆写表（优先级高于自动清洗规则，确保重跑不丢人工审核成果）';

CREATE TABLE IF NOT EXISTS dwd.dq_issues (
    issue_id      bigserial    PRIMARY KEY,
    batch_id      uuid,
    target_table  text         NOT NULL,
    target_key    text         NOT NULL,
    issue_type    text         NOT NULL CHECK (issue_type IN (
                                   'missing_city_conflict',
                                   'nature_unverified',
                                   'nature_contradiction',
                                   'region_mismatch',
                                   'amount_anomaly',
                                   'enterprise_risk_blocked',
                                   'enterprise_renamed',
                                   'multi_or_non_legal_entity',
                                   'duplicate_notice_suspect'
                               )),
    severity      text         NOT NULL CHECK (severity IN ('high', 'medium', 'low')),
    detail        text         NOT NULL,
    ods_trace     jsonb        NOT NULL DEFAULT '[]'::jsonb,
    status        text         NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved', 'ignored')),
    created_at    timestamptz  NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_dq_issues_status_sev ON dwd.dq_issues (status, severity);
CREATE INDEX IF NOT EXISTS idx_dq_issues_type ON dwd.dq_issues (issue_type);
CREATE INDEX IF NOT EXISTS idx_dq_issues_target ON dwd.dq_issues (target_table, target_key);

COMMENT ON TABLE dwd.dq_issues IS '数据质量异常与待核实队列';

-- ============================================================
-- Defense-in-depth RLS & privileges
-- ============================================================
ALTER TABLE dwd.dict_nature_map          ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dict_owner_category_map  ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dict_cooperation_map     ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dim_region               ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dim_enterprise           ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dim_device_catalog       ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.bridge_supplier_device   ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.fact_tender_notice       ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.fact_cooperation         ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.manual_overrides         ENABLE ROW LEVEL SECURITY;
ALTER TABLE dwd.dq_issues                ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON ALL TABLES IN SCHEMA dwd FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA dwd FROM PUBLIC, anon, authenticated;

-- Reviewer-only RLS policies on dwd.manual_overrides (app_metadata.role, never user_metadata)
DROP POLICY IF EXISTS manual_overrides_reviewer_select ON dwd.manual_overrides;
DROP POLICY IF EXISTS manual_overrides_reviewer_insert ON dwd.manual_overrides;
DROP POLICY IF EXISTS manual_overrides_reviewer_update ON dwd.manual_overrides;

CREATE POLICY manual_overrides_reviewer_select ON dwd.manual_overrides
    FOR SELECT TO authenticated
    USING (
        (SELECT auth.uid()) IS NOT NULL
        AND COALESCE((SELECT auth.jwt()) -> 'app_metadata' ->> 'role', '') IN ('reviewer', 'admin')
    );

CREATE POLICY manual_overrides_reviewer_insert ON dwd.manual_overrides
    FOR INSERT TO authenticated
    WITH CHECK (
        (SELECT auth.uid()) IS NOT NULL
        AND COALESCE((SELECT auth.jwt()) -> 'app_metadata' ->> 'role', '') IN ('reviewer', 'admin')
    );

CREATE POLICY manual_overrides_reviewer_update ON dwd.manual_overrides
    FOR UPDATE TO authenticated
    USING (
        (SELECT auth.uid()) IS NOT NULL
        AND COALESCE((SELECT auth.jwt()) -> 'app_metadata' ->> 'role', '') IN ('reviewer', 'admin')
    )
    WITH CHECK (
        (SELECT auth.uid()) IS NOT NULL
        AND COALESCE((SELECT auth.jwt()) -> 'app_metadata' ->> 'role', '') IN ('reviewer', 'admin')
    );
