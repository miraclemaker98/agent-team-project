-- 003_create_cleaning_functions.sql
-- Purpose: Deterministic SQL cleaning & refresh functions for ods -> dwd.
-- Security: Kept in non-exposed schema dwd; SECURITY INVOKER; execute revoked from PUBLIC/anon/authenticated.

-- ============================================================
-- 1. Text / City / Region / Amount helper functions
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.normalize_text(p_text text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT regexp_replace(
        replace(
            replace(
                replace(
                    replace(trim(COALESCE(p_text, '')), '（', '('),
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
AS $$
DECLARE
    v text;
BEGIN
    v := trim(COALESCE(p_city, ''));
    IF v = '' THEN
        RETURN NULL;
    END IF;
    v := regexp_replace(v, '（.*$|\(.*$', '');
    v := regexp_replace(v, '市$', '');
    v := trim(v);
    IF v IN ('南京','无锡','徐州','常州','苏州','南通','连云港','淮安','盐城','扬州','镇江','泰州','宿迁') THEN
        RETURN v;
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION dwd.resolve_region(p_city text, p_district text)
RETURNS TABLE(region_code text, city_name text, district_name text)
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_city text;
    v_dist text;
    v_code text;
    v_std_dist text;
BEGIN
    v_city := dwd.normalize_city(p_city);
    IF v_city IS NULL THEN
        RETURN QUERY SELECT NULL::text, NULL::text, NULL::text;
        RETURN;
    END IF;

    v_dist := NULLIF(trim(COALESCE(p_district, '')), '');
    IF v_dist IN ('区县未详', '未知', '市本级', '全省', '无') THEN
        v_dist := NULL;
    END IF;

    IF v_dist IS NOT NULL THEN
        SELECT r.region_code, r.district_name
          INTO v_code, v_std_dist
          FROM dwd.dim_region r
         WHERE r.city_name = v_city
           AND r.region_level = 'district'
           AND (
               r.district_name = v_dist
               OR r.district_name = v_dist || '区'
               OR r.district_name = v_dist || '市'
               OR r.district_name = v_dist || '县'
           )
         LIMIT 1;
    END IF;

    IF v_code IS NOT NULL THEN
        RETURN QUERY SELECT v_code, v_city, v_std_dist;
        RETURN;
    END IF;

    SELECT r.region_code
      INTO v_code
      FROM dwd.dim_region r
     WHERE r.city_name = v_city
       AND r.region_level = 'city'
     LIMIT 1;

    RETURN QUERY SELECT v_code, v_city, NULL::text;
END;
$$;

CREATE OR REPLACE FUNCTION dwd.parse_amount_info(
    p_raw_text  text,
    p_cal       text,
    p_amt_wan   numeric,
    p_ak        text
)
RETURNS TABLE(
    section_amount_yuan numeric(18,2),
    section_amount_type text,
    project_total_yuan  numeric(18,2),
    is_amount_anomaly   boolean,
    anomaly_note        text
)
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_clean   text;
    v_label   text;
    v_num_txt text;
    v_unit    text;
    v_num     numeric;
    v_yuan    numeric(18,2);
    v_type    text;
BEGIN
    -- Branch 1: Structured numeric amount in 万元 (from HTML1 snapshot)
    IF p_amt_wan IS NOT NULL THEN
        IF p_amt_wan <= 0 THEN
            RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), true,
                format('金额数值异常（<=0）：%s 万元', p_amt_wan);
            RETURN;
        END IF;

        v_yuan := round(p_amt_wan * 10000, 2);
        IF COALESCE(p_cal, '') = '总投资' OR COALESCE(p_ak, '') IN ('总投资', '项目总投资', '工程总投资', '投资额') THEN
            RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, v_yuan, false, NULL::text;
            RETURN;
        ELSE
            v_type := CASE COALESCE(p_ak, '')
                WHEN '预算金额'   THEN '预算'
                WHEN '最高限价'   THEN '最高限价'
                WHEN '招标控制价' THEN '最高限价'
                WHEN '合同估算价' THEN '估算'
                WHEN '投资估算'   THEN '估算'
                WHEN '估算价'     THEN '估算'
                WHEN '合同价'     THEN '合同金额'
                WHEN '中标价'     THEN '中标价'
                ELSE '未知'
            END;
            RETURN QUERY SELECT v_yuan, v_type, NULL::numeric(18,2), false, NULL::text;
            RETURN;
        END IF;
    END IF;

    -- Branch 2: Raw Chinese amount text (from HTML2 or crawler)
    v_clean := trim(COALESCE(p_raw_text, ''));
    IF v_clean = '' THEN
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), false, NULL::text;
        RETURN;
    END IF;

    v_label   := trim(COALESCE(substring(v_clean FROM '^([^\d]+)'), ''));
    v_num_txt := replace(COALESCE(substring(v_clean FROM '([0-9][0-9,]*\.?[0-9]*)'), ''), ',', '');
    v_unit    := COALESCE(substring(v_clean FROM '[0-9][0-9,]*\.?[0-9]*\s*(亿元|万元|亿|万|元)'), '');

    IF v_num_txt = '' THEN
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), true,
            format('无法从金额文本提取数值：%s', v_clean);
        RETURN;
    END IF;

    BEGIN
        v_num := v_num_txt::numeric;
    EXCEPTION WHEN OTHERS THEN
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), true,
            format('金额数字格式非法：%s', v_clean);
        RETURN;
    END;

    IF v_num <= 0 THEN
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), true,
            format('金额数值异常（<=0）：%s', v_clean);
        RETURN;
    END IF;

    IF v_unit IN ('亿元', '亿') THEN
        v_yuan := round(v_num * 100000000, 2);
    ELSIF v_unit IN ('万元', '万') THEN
        v_yuan := round(v_num * 10000, 2);
    ELSIF v_unit = '元' THEN
        v_yuan := round(v_num, 2);
    ELSE
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, NULL::numeric(18,2), true,
            format('金额缺少明确单位：%s', v_clean);
        RETURN;
    END IF;

    -- Total project investment goes ONLY to project_total_yuan
    IF v_label IN ('概算投资', '投资估算', '计划总投资', '总投资', '项目总投资', '工程总投资') THEN
        RETURN QUERY SELECT NULL::numeric(18,2), NULL::text, v_yuan, false, NULL::text;
        RETURN;
    END IF;

    v_type := CASE
        WHEN v_label ~ '(中标|成交)' THEN '中标价'
        WHEN v_label ~ '(最高限价|最高投标限价|招标控制价|控制价)' THEN '最高限价'
        WHEN v_label ~ '预算' THEN '预算'
        WHEN v_label ~ '(合同金额|合同价|发包价)' THEN '合同金额'
        WHEN v_label ~ '(估算|预估)' THEN '估算'
        ELSE '未知'
    END;

    RETURN QUERY SELECT v_yuan, v_type, NULL::numeric(18,2), false, NULL::text;
END;
$$;

-- ============================================================
-- 2. Main enterprise refresh: ods -> dwd (idempotent + overrides)
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.refresh_enterprises()
RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_owner_batch    uuid;
    v_supplier_batch uuid;
    v_owner_cnt      integer := 0;
    v_supplier_cnt   integer := 0;
    v_baseline_cnt   integer := 0;
    v_ext_cnt        integer := 0;
    v_blocked_cnt    integer := 0;
    v_bridge_cnt     integer := 0;
    v_coop_cnt       integer := 0;
    v_dq_cnt         integer := 0;
    v_ov             record;
    v_target_id      uuid;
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

    -- Temporary staging table for owners deduplication
    DROP TABLE IF EXISTS _stg_owners_raw;
    CREATE TEMP TABLE _stg_owners_raw ON COMMIT DROP AS
    WITH sum_rows AS (
        SELECT *
          FROM ods.raw_excel_owners
         WHERE batch_id = v_owner_batch
           AND is_summary_sheet = true
    ),
    city_rows AS (
        SELECT *
          FROM ods.raw_excel_owners
         WHERE batch_id = v_owner_batch
           AND is_summary_sheet = false
    ),
    -- Resolve blank summary cities via exact lookup in 13 city sheets (fixes Changzhou A65:A75)
    resolved_summary AS (
        SELECT
            s.raw_id,
            s.batch_id,
            s.source_file,
            s.sheet_name,
            s.source_row_num,
            s.raw_enterprise_name,
            s.raw_category,
            s.raw_business_desc,
            COALESCE(
                dwd.normalize_city(s.raw_city),
                CASE
                    WHEN (SELECT count(DISTINCT dwd.normalize_city(c.raw_city))
                            FROM city_rows c
                           WHERE trim(c.raw_enterprise_name) = trim(s.raw_enterprise_name)) = 1
                    THEN (SELECT min(dwd.normalize_city(c.raw_city))
                            FROM city_rows c
                           WHERE trim(c.raw_enterprise_name) = trim(s.raw_enterprise_name))
                    ELSE NULL
                END
            ) AS resolved_city,
            s.raw_city AS orig_raw_city
        FROM sum_rows s
    ),
    -- Combine summary rows (to flag baseline) and city-sheet rows (canonical source of 336 rows)
    tagged_city AS (
        SELECT
            c.raw_id,
            c.batch_id,
            c.source_file,
            c.sheet_name,
            c.source_row_num,
            dwd.normalize_city(c.raw_city) AS city_name,
            trim(c.raw_enterprise_name) AS raw_name,
            trim(COALESCE(c.raw_category, '')) AS raw_cat,
            NULLIF(trim(COALESCE(c.raw_business_desc, '')), '') AS business_desc,
            EXISTS (
                SELECT 1
                  FROM resolved_summary rs
                 WHERE trim(rs.raw_enterprise_name) = trim(c.raw_enterprise_name)
                   AND (rs.resolved_city = dwd.normalize_city(c.raw_city) OR rs.resolved_city IS NULL)
            ) AS in_baseline,
            -- Canonical owner std_name rules
            CASE
                WHEN trim(c.raw_enterprise_name) IN (
                    '宿迁经济开发集团有限公司（宿迁国开集团）',
                    '宿迁经济开发集团有限公司'
                ) THEN '宿迁经济开发集团有限公司'
                WHEN trim(c.raw_enterprise_name) ~ '（及子公司.+）$'
                THEN regexp_replace(trim(c.raw_enterprise_name), '（及子公司.+）$', '')
                ELSE trim(c.raw_enterprise_name)
            END AS std_name,
            -- Dirty multi-entity / non-legal-entity flag (5 known entities)
            trim(c.raw_enterprise_name) IN (
                '宿迁市宿城区/宿城区充电网络公司',
                '徐州高新技术产业开发区管委会及徐州高新集团',
                '无锡经开区（太湖新城）相关平台',
                '江苏方洋集团有限公司/方洋能源科技有限公司',
                '扬州苏能产业投资基金'
            ) AS is_multi_or_non_legal
        FROM city_rows c
        WHERE NULLIF(trim(COALESCE(c.raw_enterprise_name, '')), '') IS NOT NULL
    )
    SELECT * FROM tagged_city;

    -- Log missing_city_conflict for any unresolved summary row
    IF v_owner_batch IS NOT NULL THEN
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            s.batch_id,
            'dim_enterprise',
            trim(s.raw_enterprise_name),
            'missing_city_conflict',
            'high',
            format('全省汇总表第 %s 行城市为空且无法在分表唯一确定城市', s.source_row_num),
            jsonb_build_array(jsonb_build_object(
                'source_file', s.source_file,
                'sheet_name', s.sheet_name,
                'row_num', s.source_row_num,
                'batch_id', s.batch_id
            ))
        FROM ods.raw_excel_owners s
        WHERE s.batch_id = v_owner_batch
          AND s.is_summary_sheet = true
          AND dwd.normalize_city(s.raw_city) IS NULL
          AND (
              SELECT count(DISTINCT dwd.normalize_city(c.raw_city))
                FROM ods.raw_excel_owners c
               WHERE c.batch_id = v_owner_batch
                 AND c.is_summary_sheet = false
                 AND trim(c.raw_enterprise_name) = trim(s.raw_enterprise_name)
          ) <> 1;

        -- Upsert unified owner entities (336 rows -> 334 entities)
        WITH grouped_owners AS (
            SELECT
                o.std_name,
                min(o.city_name) AS city_name,
                bool_or(o.in_baseline) AS in_summary_baseline,
                bool_or(o.is_multi_or_non_legal) AS is_multi_or_non_legal,
                -- Prefer the longest business_desc when merging duplicates
                (array_agg(o.business_desc ORDER BY length(COALESCE(o.business_desc, '')) DESC, o.source_row_num ASC))[1] AS business_desc,
                -- Collect raw names & mother/child suffixes into aliases
                array_agg(DISTINCT o.raw_name) AS raw_names_arr,
                COALESCE(
                    array_agg(DISTINCT o.raw_name) FILTER (WHERE o.raw_name <> o.std_name),
                    '{}'::text[]
                ) AS extra_aliases,
                -- Prefer mapped category (all merged pairs land in same category under 6+1)
                (array_agg(o.raw_cat ORDER BY o.in_baseline DESC, o.source_row_num ASC))[1] AS primary_raw_cat,
                -- Collect all source traces (city rows)
                jsonb_agg(jsonb_build_object(
                    'source_file', o.source_file,
                    'sheet_name', o.sheet_name,
                    'row_num', o.source_row_num,
                    'batch_id', o.batch_id,
                    'raw_name', o.raw_name,
                    'raw_category', o.raw_cat
                ) ORDER BY o.sheet_name, o.source_row_num) AS city_traces
            FROM _stg_owners_raw o
            GROUP BY o.std_name
        ),
        enriched_owners AS (
            SELECT
                g.std_name,
                CASE
                    WHEN g.std_name = '宿迁经济开发集团有限公司'
                        THEN array_append(g.extra_aliases, '宿迁国开集团')
                    ELSE g.extra_aliases
                END AS aliases,
                g.city_name,
                g.in_summary_baseline,
                g.is_multi_or_non_legal,
                g.business_desc,
                g.primary_raw_cat,
                CASE
                    WHEN g.is_multi_or_non_legal THEN NULL
                    WHEN g.primary_raw_cat = '区属/功能区平台' THEN
                        CASE
                            WHEN g.std_name ~ '(经济技术开发|经开区|经济开发|高新|新城|园区|科技岛|大学城|新区|开发示范区|科创城|科技城)'
                            THEN '功能区/园区平台'
                            ELSE '区县属国资平台'
                        END
                    ELSE m.std_category
                END AS owner_category,
                NULLIF(m.extracted_district, '') AS extracted_district,
                NULLIF(m.extracted_parent_group, '') AS extracted_parent_group,
                COALESCE(m.implies_listing, false) AS implies_listing,
                g.city_traces || (
                    SELECT COALESCE(jsonb_agg(jsonb_build_object(
                        'source_file', s.source_file,
                        'sheet_name', s.sheet_name,
                        'row_num', s.source_row_num,
                        'batch_id', s.batch_id
                    ) ORDER BY s.source_row_num), '[]'::jsonb)
                    FROM ods.raw_excel_owners s
                    WHERE s.batch_id = v_owner_batch
                      AND s.is_summary_sheet = true
                      AND trim(s.raw_enterprise_name) = ANY(g.raw_names_arr)
                ) AS ods_trace,
                m.dq_note AS map_note
            FROM grouped_owners g
            LEFT JOIN dwd.dict_owner_category_map m
              ON m.norm_raw_text = dwd.normalize_text(g.primary_raw_cat)
        )
        INSERT INTO dwd.dim_enterprise (
            std_name, aliases, parent_group_clue,
            is_owner, owner_category, in_summary_baseline, business_desc,
            region_code, city_name, district_name,
            listing_status, nature_raw_note, ods_trace, updated_at
        )
        SELECT
            e.std_name,
            (
                SELECT COALESCE(array_agg(DISTINCT x), '{}'::text[])
                  FROM unnest(e.aliases || dwd.extract_owner_aliases(e.std_name)) x
                 WHERE x IS NOT NULL AND x <> '' AND x <> e.std_name
            ),
            e.extracted_parent_group,
            true,
            e.owner_category,
            e.in_summary_baseline,
            e.business_desc,
            reg.region_code,
            COALESCE(reg.city_name, e.city_name),
            reg.district_name,
            CASE WHEN e.implies_listing THEN '上市' ELSE NULL END,
            CASE WHEN e.is_multi_or_non_legal THEN '多主体混写/泛指平台/非公司制基金，待核实单一签约法人' ELSE NULLIF(e.map_note, '') END,
            e.ods_trace,
            now()
        FROM enriched_owners e
        LEFT JOIN LATERAL dwd.resolve_region(e.city_name, e.extracted_district) reg ON true
        ON CONFLICT (std_name) DO UPDATE SET
            aliases             = (SELECT COALESCE(array_agg(DISTINCT x), '{}'::text[]) FROM unnest(dwd.dim_enterprise.aliases || EXCLUDED.aliases) x WHERE x IS NOT NULL AND x <> ''),
            parent_group_clue   = COALESCE(EXCLUDED.parent_group_clue, dwd.dim_enterprise.parent_group_clue),
            is_owner            = true,
            owner_category      = EXCLUDED.owner_category,
            in_summary_baseline = EXCLUDED.in_summary_baseline,
            business_desc       = EXCLUDED.business_desc,
            region_code         = COALESCE(EXCLUDED.region_code, dwd.dim_enterprise.region_code),
            city_name           = COALESCE(EXCLUDED.city_name, dwd.dim_enterprise.city_name),
            district_name       = COALESCE(EXCLUDED.district_name, dwd.dim_enterprise.district_name),
            listing_status      = COALESCE(dwd.dim_enterprise.listing_status, EXCLUDED.listing_status),
            nature_raw_note     = COALESCE(EXCLUDED.nature_raw_note, dwd.dim_enterprise.nature_raw_note),
            ods_trace           = EXCLUDED.ods_trace,
            updated_at          = now();

        -- Register multi-entity / non-legal-entity dq_issues (5 records)
        INSERT INTO dwd.dq_issues (batch_id, target_table, target_key, issue_type, severity, detail, ods_trace)
        SELECT
            v_owner_batch,
            'dim_enterprise',
            e.std_name,
            'multi_or_non_legal_entity',
            'high',
            format('发包主体名称非单一公司法人（%s），owner_category 已置 NULL 待补全工商全称', e.std_name),
            e.ods_trace
        FROM dwd.dim_enterprise e
        WHERE e.is_owner = true
          AND e.std_name IN (
              '宿迁市宿城区/宿城区充电网络公司',
              '徐州高新技术产业开发区管委会及徐州高新集团',
              '无锡经开区（太湖新城）相关平台',
              '江苏方洋集团有限公司/方洋能源科技有限公司',
              '扬州苏能产业投资基金'
          );
    END IF;

    -- Suppliers upsert (262 rows) + bridge + fact_cooperation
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

        -- Rebuild supplier -> single device bridge (split by 、 + / ， ,)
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

        -- Rebuild fact_cooperation via deterministic dictionary join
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

        -- Supplier dq_issues: blocked / renamed / nature_unverified / nature_contradiction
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

    -- Apply active manual_overrides LAST (human decisions always beat automated cleaning)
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
                    WHEN 'ownership'          THEN UPDATE dwd.dim_enterprise SET ownership = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'legal_form'         THEN UPDATE dwd.dim_enterprise SET legal_form = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'listing_status'     THEN UPDATE dwd.dim_enterprise SET listing_status = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'operating_status'   THEN UPDATE dwd.dim_enterprise SET operating_status = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'owner_category'     THEN UPDATE dwd.dim_enterprise SET owner_category = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'is_blocked'         THEN UPDATE dwd.dim_enterprise SET is_blocked = COALESCE(v_ov.override_value::boolean, false), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'block_reason'       THEN UPDATE dwd.dim_enterprise SET block_reason = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'parent_group_clue'  THEN UPDATE dwd.dim_enterprise SET parent_group_clue = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'scale_tier'         THEN UPDATE dwd.dim_enterprise SET scale_tier = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'business_desc'      THEN UPDATE dwd.dim_enterprise SET business_desc = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'has_rename_history' THEN UPDATE dwd.dim_enterprise SET has_rename_history = COALESCE(v_ov.override_value::boolean, false), updated_at = now() WHERE enterprise_id = v_target_id;
                    WHEN 'rename_note'        THEN UPDATE dwd.dim_enterprise SET rename_note = NULLIF(v_ov.override_value, ''), updated_at = now() WHERE enterprise_id = v_target_id;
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
           count(*) FILTER (WHERE is_supplier),
           count(*) FILTER (WHERE is_owner AND in_summary_baseline),
           count(*) FILTER (WHERE is_owner AND NOT in_summary_baseline),
           count(*) FILTER (WHERE is_blocked)
      INTO v_owner_cnt, v_supplier_cnt, v_baseline_cnt, v_ext_cnt, v_blocked_cnt
      FROM dwd.dim_enterprise;
    SELECT count(*) INTO v_bridge_cnt FROM dwd.bridge_supplier_device;
    SELECT count(*) INTO v_coop_cnt FROM dwd.fact_cooperation;
    SELECT count(*) INTO v_dq_cnt FROM dwd.dq_issues WHERE status = 'open';

    RETURN jsonb_build_object(
        'owner_entities', v_owner_cnt,
        'owner_summary_baseline', v_baseline_cnt,
        'owner_sheet_extension', v_ext_cnt,
        'supplier_entities', v_supplier_cnt,
        'blocked_entities', v_blocked_cnt,
        'bridge_rows', v_bridge_cnt,
        'coop_rows', v_coop_cnt,
        'open_dq_issues', v_dq_cnt
    );
END;
$$;

-- ============================================================
-- 3. Tender notice refresh: ods.raw_web_notices -> dwd.fact_tender_notice
-- ============================================================
CREATE OR REPLACE FUNCTION dwd.refresh_tender_notices(p_batch_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_total      integer := 0;
    v_anomalies  integer := 0;
    v_dups       integer := 0;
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
            -- Classify stage from raw_stage + title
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
            -- Parse dual amount caliber
            amt.section_amount_yuan,
            amt.section_amount_type,
            amt.project_total_yuan,
            CASE
                WHEN s.title ~ '#ggzycsxm#' THEN true
                ELSE amt.is_amount_anomaly
            END AS is_amount_anomaly,
            -- Extract energy tags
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
            -- Publish date (safe parse YYYY-MM-DD)
            CASE
                WHEN s.raw_publish_date ~ '^\d{4}-\d{2}-\d{2}' THEN substring(s.raw_publish_date FROM '^\d{4}-\d{2}-\d{2}')::date
                ELSE NULL
            END AS publish_date,
            -- Deadline (safe parse ISO/date as Asia/Shanghai)
            CASE
                WHEN s.raw_deadline ~ '^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}' THEN (substring(s.raw_deadline FROM '^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}') || ':00+08')::timestamptz
                WHEN s.raw_deadline ~ '^\d{4}-\d{2}-\d{2}' THEN (substring(s.raw_deadline FROM '^\d{4}-\d{2}-\d{2}') || ' 00:00:00+08')::timestamptz
                ELSE NULL
            END AS deadline_at,
            -- Match owner / winner enterprise IDs by exact std_name or aliases
            (
                SELECT e.enterprise_id
                  FROM dwd.dim_enterprise e
                 WHERE s.tenderer_name_raw IS NOT NULL
                   AND (e.std_name = s.tenderer_name_raw OR s.tenderer_name_raw = ANY(e.aliases))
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
        owner_enterprise_id  = COALESCE(EXCLUDED.owner_enterprise_id, dwd.fact_tender_notice.owner_enterprise_id),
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

    -- Recompute is_latest_stage per section_key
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

    -- Apply active manual_overrides for fact_tender_notice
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

    -- Refresh open dq_issues for fact_tender_notice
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

    SELECT count(*), count(*) FILTER (WHERE is_amount_anomaly)
      INTO v_total, v_anomalies
      FROM dwd.fact_tender_notice;
    SELECT count(*) INTO v_dups
      FROM dwd.dq_issues
     WHERE target_table = 'fact_tender_notice' AND issue_type = 'duplicate_notice_suspect' AND status = 'open';

    RETURN jsonb_build_object(
        'fact_notice_total', v_total,
        'amount_anomalies', v_anomalies,
        'duplicate_suspect_groups', v_dups
    );
END;
$$;

-- Lock down execute privileges to service/owner roles only
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA dwd FROM PUBLIC, anon, authenticated;
