-- 004_create_dws_ads_views.sql
-- Purpose: Create 2 dws summary views and 5 ads read-only REST API views.
-- Security: Only ads schema grants USAGE + SELECT to anon/authenticated; ods/dwd/dws/sec remain completely unexposed.
--           ads views use security_invoker = false intentionally so anon NEVER needs direct SELECT on dwd/dws/sec.

-- ============================================================
-- A. dws Summary Views (2)
-- ============================================================
CREATE OR REPLACE VIEW dws.v_city_tender_stats
WITH (security_invoker = false) AS
SELECT
    r.city_name,
    count(f.notice_id) FILTER (
        WHERE f.is_latest_stage = true AND f.stage <> '撤销流标'
    ) AS effective_section_cnt,
    count(f.notice_id) FILTER (
        WHERE f.publish_date >= (CURRENT_DATE - INTERVAL '3 days')
    ) AS notice_3d_cnt,
    count(f.notice_id) FILTER (
        WHERE f.publish_date >= (CURRENT_DATE - INTERVAL '30 days')
    ) AS notice_30d_cnt,
    count(f.notice_id) FILTER (
        WHERE f.stage IN ('招标公告', '采购公告')
          AND f.is_latest_stage = true
          AND (f.deadline_at IS NULL OR f.deadline_at >= now())
    ) AS open_opportunity_cnt,
    count(f.notice_id) FILTER (
        WHERE f.is_latest_stage = true
          AND f.stage <> '撤销流标'
          AND f.is_large_project_2e = true
    ) AS large_project_2e_cnt,
    COALESCE(sum(f.section_amount_yuan) FILTER (
        WHERE f.is_latest_stage = true
          AND f.stage <> '撤销流标'
          AND NOT f.is_amount_anomaly
    ), 0)::numeric(18,2) AS effective_section_amount_yuan,
    count(f.notice_id) FILTER (
        WHERE cardinality(f.energy_tags) > 0
    ) AS energy_notice_cnt,
    max(f.updated_at) AS last_sync_at
FROM dwd.dim_region r
LEFT JOIN dwd.fact_tender_notice f
  ON f.city_name = r.city_name
WHERE r.region_level = 'city'
GROUP BY r.city_name;

CREATE OR REPLACE VIEW dws.v_enterprise_summary
WITH (security_invoker = false) AS
WITH coop_ranked AS (
    SELECT
        c.enterprise_id,
        c.partner_tier,
        c.is_verified_supply,
        c.cooperation_raw,
        c.verify_status,
        CASE c.partner_tier
            WHEN '真供货_八局'     THEN 3
            WHEN '真供货_中建其他' THEN 2
            ELSE 0
        END AS partner_score,
        row_number() OVER (
            PARTITION BY c.enterprise_id
            ORDER BY
                CASE c.partner_tier
                    WHEN '真供货_八局'          THEN 6
                    WHEN '真供货_中建其他'      THEN 5
                    WHEN '联合体合作'           THEN 4
                    WHEN '参标未中标'           THEN 3
                    WHEN '反向合作_中建承建其厂房' THEN 2
                    WHEN '待核实'               THEN 1
                    ELSE 0
                END DESC,
                c.updated_at DESC
        ) AS rn
    FROM dwd.fact_cooperation c
),
dq_cnt AS (
    SELECT target_key, count(*) AS open_dq_issue_cnt
      FROM dwd.dq_issues
     WHERE status = 'open' AND target_table IN ('dim_enterprise', 'fact_cooperation')
     GROUP BY target_key
)
SELECT
    e.enterprise_id,
    e.std_name,
    COALESCE(cr.partner_tier, '暂无记录') AS partner_tier,
    COALESCE(cr.is_verified_supply, false) AS is_verified_supply,
    COALESCE(cr.partner_score, 0) AS partner_score,
    NULLIF(cr.cooperation_raw, '') AS cooperation_raw,
    COALESCE(cr.verify_status, '已核实') AS coop_verify_status,
    COALESCE(dq.open_dq_issue_cnt, 0) AS open_dq_issue_cnt,
    (e.is_supplier AND NOT e.is_blocked) AS is_match_eligible
FROM dwd.dim_enterprise e
LEFT JOIN coop_ranked cr
  ON cr.enterprise_id = e.enterprise_id AND cr.rn = 1
LEFT JOIN dq_cnt dq
  ON dq.target_key = e.std_name;

-- ============================================================
-- B. ads Read-Only Service Views (5) — Exposed via Data API
-- ============================================================

-- 1. Map city overview
CREATE OR REPLACE VIEW ads.v_map_city_overview
WITH (security_invoker = false) AS
SELECT
    r.region_code,
    r.city_name,
    r.lat,
    r.lng,
    count(e.enterprise_id) FILTER (WHERE e.is_owner AND e.in_summary_baseline) AS owner_baseline_cnt,
    count(e.enterprise_id) FILTER (WHERE e.is_owner AND NOT e.in_summary_baseline) AS owner_ext_cnt,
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
GROUP BY
    r.region_code, r.city_name, r.lat, r.lng,
    t.effective_section_cnt, t.notice_3d_cnt, t.notice_30d_cnt,
    t.open_opportunity_cnt, t.large_project_2e_cnt, t.energy_notice_cnt,
    t.effective_section_amount_yuan, t.last_sync_at;

-- 2. Owner profiles (with tender notice overlap stats)
CREATE OR REPLACE VIEW ads.v_owner_profiles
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
    e.parent_group_clue,
    e.listing_status,
    e.business_desc,
    e.in_summary_baseline,
    COALESCE(onot.matched_notice_cnt, 0) AS matched_notice_cnt,
    onot.latest_notice_date,
    e.ods_trace,
    e.updated_at
FROM dwd.dim_enterprise e
LEFT JOIN owner_notices onot
  ON onot.owner_enterprise_id = e.enterprise_id
WHERE e.is_owner = true;

-- 3. Supplier match assistant (expanded to supplier x single device x project rule)
CREATE OR REPLACE VIEW ads.v_supplier_match
WITH (security_invoker = false) AS
SELECT
    e.enterprise_id,
    e.std_name,
    e.aliases,
    e.city_name,
    e.district_name,
    e.supplier_supply_type,
    b.device_name,
    dc.project_type,
    dc.match_level,
    e.ownership,
    e.legal_form,
    e.listing_status,
    e.operating_status,
    e.parent_group_clue,
    e.scale_tier,
    e.scale_raw,
    es.partner_tier,
    es.is_verified_supply,
    es.cooperation_raw,
    es.coop_verify_status,
    e.is_blocked,
    e.block_reason,
    e.has_rename_history,
    e.rename_note,
    (
        (es.partner_score * 100)
        + CASE WHEN dc.match_level = 'core' THEN 20 ELSE 5 END
        + CASE e.scale_tier
              WHEN '大型' THEN 10
              WHEN '中型' THEN 6
              WHEN '小型' THEN 3
              ELSE 0
          END
        - CASE WHEN e.is_blocked THEN 1000 ELSE 0 END
    ) AS recommend_score,
    e.ods_trace,
    e.updated_at
FROM dwd.dim_enterprise e
JOIN dwd.bridge_supplier_device b
  ON b.enterprise_id = e.enterprise_id
LEFT JOIN dwd.dim_device_catalog dc
  ON dc.device_name = b.device_name
LEFT JOIN dws.v_enterprise_summary es
  ON es.enterprise_id = e.enterprise_id
WHERE e.is_supplier = true;

-- 4. Tender intelligence dashboard
CREATE OR REPLACE VIEW ads.v_dashboard_notices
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

-- 5. Data quality & risk review queue
CREATE OR REPLACE VIEW ads.v_dq_review_queue
WITH (security_invoker = false) AS
SELECT
    q.issue_id,
    q.issue_type,
    q.severity,
    CASE q.severity
        WHEN 'high'   THEN 1
        WHEN 'medium' THEN 2
        ELSE 3
    END AS severity_rank,
    q.target_table,
    q.target_key,
    q.detail,
    q.ods_trace,
    q.status,
    q.created_at
FROM dwd.dq_issues q;

-- ============================================================
-- C. Minimal Read-Only Permissions (ads ONLY)
-- ============================================================
REVOKE ALL ON SCHEMA dws FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA dws FROM PUBLIC, anon, authenticated;

REVOKE ALL ON SCHEMA ads FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA ads FROM PUBLIC, anon, authenticated;

GRANT USAGE ON SCHEMA ads TO anon, authenticated;
GRANT SELECT ON ads.v_map_city_overview  TO anon, authenticated;
GRANT SELECT ON ads.v_owner_profiles     TO anon, authenticated;
GRANT SELECT ON ads.v_supplier_match     TO anon, authenticated;
GRANT SELECT ON ads.v_dashboard_notices  TO anon, authenticated;
GRANT SELECT ON ads.v_dq_review_queue    TO anon, authenticated;
