# Data Warehouse v0.0.1 — Specification（技术规范与模型设计）

- **版本**：`v0.0.1-2026-12-29`
- **数据库**：Supabase PostgreSQL 17（项目 ref：`wkizbpyddxcdelwfqoqb`）
- **关联文档**：[INTENT.md](INTENT.md) | [CONTRACTS.md](CONTRACTS.md) | [PLAN.md](PLAN.md) | [GLOSSARY.md](../../../GLOSSARY.md)

---

## 1. 总体分层架构

```mermaid
flowchart TB
    subgraph SRC["上游数据源"]
        S1["原始 Excel 台账"]
        S2["历史快照 HTML"]
        S3["增量爬虫脚本"]
        S4["业务后台审核"]
    end

    subgraph ODS["ods 层：贴源证据箱（只追加不改原值）"]
        O1["ods.ingest_batches"]
        O2["ods.raw_excel_owners"]
        O3["ods.raw_excel_suppliers"]
        O4["ods.raw_web_notices"]
    end

    subgraph SEC["sec 层：受限敏感隔离"]
        X1["sec.enterprise_sensitive"]
    end

    subgraph DWD["dwd 层：星型模型 + 质检 + 人工覆写"]
        D1["字典表: dict_nature_map / dict_owner_category_map / dict_cooperation_map"]
        D2["维度表: dim_region / dim_enterprise / dim_device_catalog"]
        D3["桥接与事实: bridge_supplier_device / fact_tender_notice / fact_cooperation"]
        D4["治理辅助: manual_overrides / dq_issues"]
    end

    subgraph DWS["dws 层：轻度汇总视图"]
        W1["dws.v_city_tender_stats"]
        W2["dws.v_enterprise_summary"]
    end

    subgraph ADS["ads 层：对外只读 REST API 视图"]
        A1["ads.v_map_city_overview"]
        A2["ads.v_owner_profiles"]
        A3["ads.v_supplier_match"]
        A4["ads.v_dashboard_notices"]
        A5["ads.v_dq_review_queue"]
    end

    S1 --> O1 & O2 & O3
    S2 --> O1 & O4
    S3 --> O1 & O4
    O3 -->|"敏感列分流"| X1
    O2 & O3 & O4 --> D2 & D3
    D1 --> D2 & D3
    S4 --> D4
    D4 -->|"人工优先覆写"| D2 & D3
    D2 & D3 --> W1 & W2
    D2 & D3 & W1 & W2 & D4 --> A1 & A2 & A3 & A4 & A5
```

### 各层职责红线

| Schema | 定位 | 写入方 | 外部公开 API | 核心铁律 |
|---|---|---|---|---|
| `ods` | 原始贴源层 | 导入脚本 / 爬虫（服务端） | 禁止 | 只追加不覆盖；业务列用 `TEXT`/`JSONB` 宽进；必带批次号与原表坐标 |
| `sec` | 受限敏感层 | 仅授权导入脚本 | 绝对禁止 | 隔离法人姓名、持股比例、股权穿透原文；禁止与 `ads` 关联泄露 |
| `dwd` | 星型明细层 | SQL 清洗函数 / 授权后台 | 禁止直读 | 粒度唯一；未知为 `NULL`；三路分流（洗净 / 显式标风险 / 入 `dq_issues`） |
| `dws` | 主题汇总层 | SQL 视图（派生） | 禁止直读 | 按城市/赛道/企业口径预聚合；标段金额按最新有效阶段去重汇总 |
| `ads` | 应用服务层 | SQL 视图（派生） | **仅开放只读 `SELECT`** | 直接对齐前端地图、匹配助手、看板与待核队列需求，零业务脏数 |

---

## 2. 表结构与星型模型设计

### 2.1 `ods` 层（贴源层）

1. **`ods.ingest_batches`**（采集与导入批次表）
   - 粒度：1 行 = 1 次导入或抓取任务
   - 字段：`batch_id (uuid PK)`, `source_type (text: excel_owners / excel_suppliers / html_snapshot / web_crawler)`, `source_name (text)`, `file_sha256 (text)`, `record_count (int)`, `status (text: running / success / failed)`, `error_message (text)`, `started_at (timestamptz)`, `finished_at (timestamptz)`。

2. **`ods.raw_excel_owners`**（发包平台 Excel 原始行）
   - 粒度：1 行 = Excel 中 1 条原始数据行（含全省汇总表 220 行 + 13 市清单 336 行）
   - 字段：`raw_id (bigserial PK)`, `batch_id (uuid FK)`, `source_file (text)`, `sheet_name (text)`, `is_summary_sheet (boolean)`, `source_row_num (int)`, `raw_city (text)`, `raw_seq (text)`, `raw_enterprise_name (text)`, `raw_category (text)`, `raw_business_desc (text)`, `raw_payload (jsonb)`, `ingested_at (timestamptz)`。

3. **`ods.raw_excel_suppliers`**（供应链目录 Excel 原始行，仅含非敏感列）
   - 粒度：1 行 = 供应链单位目录 1 条原始数据行（262 行）
   - 字段：`raw_id (bigserial PK)`, `batch_id (uuid FK)`, `source_file (text)`, `sheet_name (text)`, `source_row_num (int)`, `raw_seq (text)`, `raw_supply_type (text)`, `raw_products (text)`, `raw_enterprise_name (text)`, `raw_nature (text)`, `raw_region (text)`, `raw_reg_address (text)`, `raw_scale (text)`, `raw_cooperation (text)`, `raw_payload (jsonb)`, `ingested_at (timestamptz)`。
   - 注：原表第 6–8 列（`企业法人姓名`、`企业法人股权占比`、`股权穿透情况`）在导入时自动剥离并单独写入 `sec.enterprise_sensitive`，不落入 `ods.raw_excel_suppliers`。

4. **`ods.raw_web_notices`**（招投标公告原始表）
   - 粒度：1 行 = 1 次采集到的原始公告记录
   - 字段：`raw_id (bigserial PK)`, `batch_id (uuid FK)`, `source_platform (text)`, `source_notice_id (text)`, `source_url (text)`, `raw_title (text)`, `raw_stage (text)`, `raw_city (text)`, `raw_district (text)`, `raw_publish_date (text)`, `raw_deadline (text)`, `raw_amount_text (text)`, `raw_tenderer (text)`, `raw_winner (text)`, `raw_payload (jsonb)`, `ingested_at (timestamptz)`。
   - 索引：在 `(source_platform, source_notice_id)`（非空时）与 `source_url` 上建索引辅助去重。

---

### 2.2 `sec` 层（受限敏感隔离层）

1. **`sec.enterprise_sensitive`**
   - 粒度：1 行 = 1 条企业敏感来源记录
   - 字段：`sensitive_id (bigserial PK)`, `batch_id (uuid FK)`, `source_file (text)`, `sheet_name (text)`, `source_row_num (int)`, `raw_enterprise_name (text)`, `legal_representative (text)`, `legal_rep_equity_raw (text)`, `legal_rep_equity_ratio (numeric(6,4))`, `equity_penetration_raw (text)`, `rename_clue_extracted (text)`, `created_at (timestamptz)`。
   - 说明：仅由脚本读取提取非敏感的“更名线索”（如原表 H4/H23/H29 记载的更名事实）供 `dwd` 标示曾用名，自然人姓名与股权穿透原文严禁透出 `sec`。

---

### 2.3 `dwd` 层（明细层与星型模型）

#### 映射字典表（数据驱动清洗，避免硬编码）

1. **`dwd.dict_nature_map`**（企业性质预标准化映射表，源自 `企业性质映射.csv`）
   - 字段：`norm_raw_text (text PK)`, `raw_examples (text[])`, `ownership (text)`, `legal_form (text)`, `listing_status (text)`, `operating_status (text)`, `parent_group_clue (text)`, `dq_note (text)`。
   - 规则：映射表中的 `待核实` 在入库时转为 `NULL`，原因写入 `dq_note`。

2. **`dwd.dict_owner_category_map`**（甲方主体类别映射表，按 `发包主体分类标准与脏数据排查.md` 将 72 种旧写法收口为 6 个固定类别 + 待核实）
   - 字段：`norm_raw_text (text PK)`, `std_category (text: 机关事业单位 / 市属综合国企 / 市属专业国企 / 区县属国资平台 / 功能区/园区平台 / 区县及园区专业国企，待核实置 NULL)`, `extracted_district (text)`, `extracted_parent_group (text)`, `implies_listing (boolean)`, `dq_note (text)`。

3. **`dwd.dict_cooperation_map`**（中建合作记录真伪分类字典，离线预标 + 人工审核定稿，供 `ods → dwd` 确定性关联）
   - 字段：`norm_raw_text (text PK)`, `partner_tier (text NOT NULL: 真供货_八局 / 真供货_中建其他 / 参标未中标 / 反向合作_中建承建其厂房 / 联合体合作 / 暂无记录 / 待核实)`, `classify_method (text: rule / llm_assisted / manual_override)`, `review_note (text)`, `reviewed_by (text)`, `reviewed_at (timestamptz)`。

#### 维度表（Dimensions）与桥接表（Bridge）

3. **`dwd.dim_region`**（江苏省行政区划维）
   - 粒度：1 行 = 1 个标准市或区县（江苏省 13 地级市 + 124 区县）
   - 字段：`region_code (text PK)`, `province_name (text DEFAULT '江苏省')`, `city_name (text NOT NULL)`, `district_name (text)`, `region_level (text: city / district)`, `lat (numeric(9,6))`, `lng (numeric(9,6))`。

4. **`dwd.dim_enterprise`**（企业统一主档维）
   - 粒度：1 行 = 1 家独立法人/机构主体
   - 字段：
     - 标识：`enterprise_id (uuid PK)`, `std_name (text NOT NULL UNIQUE)`, `aliases (text[] DEFAULT '{}')`, `credit_code (text UNIQUE)`, `parent_group_clue (text)`
     - 角色与基线：`is_owner (boolean DEFAULT false)`, `is_supplier (boolean DEFAULT false)`, `owner_category (text: 机关事业单位 / 市属综合国企 / 市属专业国企 / 区县属国资平台 / 功能区/园区平台 / 区县及园区专业国企，待核实置 NULL)`, `supplier_supply_type (text: 设备 / 材料 / 设备及材料)`, `in_summary_baseline (boolean DEFAULT false)`, `business_tags (text[] DEFAULT '{}')`, `business_desc (text)`
     - 地区：`region_code (text FK → dim_region)`, `city_name (text)`, `district_name (text)`, `reg_address (text)`, `region_conflict_flag (boolean DEFAULT false)`
     - 四维性质（未知一律 `NULL`）：`ownership (text)`, `legal_form (text)`, `listing_status (text)`, `operating_status (text)`, `nature_raw_note (text)`
     - 规模与风控：`scale_tier (text)`, `scale_raw (text)`, `is_blocked (boolean DEFAULT false)`, `block_reason (text)`, `has_rename_history (boolean DEFAULT false)`, `rename_note (text)`
     - 溯源与审计：`ods_trace (jsonb NOT NULL)`（记录 `[{source_file, sheet_name, row_num, batch_id}]`）, `updated_at (timestamptz)`。

5. **`dwd.dim_device_catalog`**（新能源项目—设备规则维）
   - 粒度：1 行 = 1 条（项目类型 × 标准产品词）匹配规则
   - 字段：`rule_id (serial PK)`, `project_type (text NOT NULL)`（7 类项目：分布式光伏、集中式光伏、风电、储能、充电与光储充、综合能源与微电网、集电线路与升压送出）, `device_name (text NOT NULL)`（20 个标准产品词）, `match_level (text NOT NULL: core / optional)`, `rule_version (text DEFAULT 'v0.0.1')`。
   - 唯一约束：`UNIQUE (project_type, device_name)`。

6. **`dwd.bridge_supplier_device`**（供应商—标准产品多对多桥接表）
   - 粒度：1 行 = 1 家供应商 × 1 个标准产品词
   - 字段：`enterprise_id (uuid FK → dim_enterprise)`, `device_name (text NOT NULL)`, `raw_products_text (text)`。
   - 主键：`PRIMARY KEY (enterprise_id, device_name)`。

#### 事实表（Facts）

7. **`dwd.fact_tender_notice`**（招投标公告原子事实表）
   - 粒度：**1 行 = 1 条独立公开公告**
   - 字段：
     - 标识与去重：`notice_id (uuid PK)`, `dedup_key (text UNIQUE NOT NULL)`, `source_platform (text)`, `source_notice_id (text)`, `source_url (text)`, `all_source_urls (text[])`
     - 关联外键：`region_code (text FK → dim_region)`, `city_name (text)`, `district_name (text)`, `owner_enterprise_id (uuid FK → dim_enterprise)`, `winner_enterprise_id (uuid FK → dim_enterprise)`
     - 业务属性：`title (text NOT NULL)`, `project_code (text)`, `section_key (text)`（同一标段归一化标识）, `stage (text NOT NULL: 招标计划 / 招标公告 / 采购公告 / 中标候选人 / 中标结果 / 更正 / 撤销流标 / 其他)`, `is_latest_stage (boolean DEFAULT true)`, `energy_tags (text[] DEFAULT '{}')`, `tenderer_name_raw (text)`, `winner_name_raw (text)`
     - 金额双口径（单位：元，未披露为 `NULL`，严禁补 `0`）：`section_amount_yuan (numeric(18,2))`, `section_amount_type (text: 估算 / 预算 / 最高限价 / 合同金额 / 中标价 / 未知)`, `project_total_yuan (numeric(18,2))`, `amount_raw_text (text)`, `is_amount_anomaly (boolean DEFAULT false)`, `is_large_project_2e (boolean GENERATED ALWAYS AS (COALESCE(section_amount_yuan, 0) >= 200000000 AND NOT is_amount_anomaly) STORED)`
     - 时间（北京时间）：`publish_date (date)`, `deadline_at (timestamptz)`, `batch_id (uuid FK → ods.ingest_batches)`, `ods_raw_id (bigint)`。

8. **`dwd.fact_cooperation`**（历史合作履历事实表）
   - 粒度：1 行 = 1 家供应商 × 1 条核实或原始合作记录
   - 字段：`coop_id (uuid PK)`, `enterprise_id (uuid FK → dim_enterprise)`, `partner_tier (text NOT NULL: 真供货_八局 / 真供货_中建其他 / 参标未中标 / 反向合作_中建承建其厂房 / 暂无记录 / 待核实)`, `is_verified_supply (boolean GENERATED ALWAYS AS (partner_tier IN ('真供货_八局', '真供货_中建其他')) STORED)`, `cooperation_raw (text)`, `classify_method (text: rule / llm_assisted / manual_override)`, `verify_status (text DEFAULT '待核实')`, `ods_trace (jsonb)`。
   - 红线：严禁直接修改原始 Excel；所有合作真伪甄别在 `dwd` 层通过规则与人工覆写完成，原始原文保留在 `cooperation_raw`。

#### 治理辅助表（防重跑覆盖 & 质量告警）

9. **`dwd.manual_overrides`**（人工修订覆写表）
   - 粒度：1 行 = 1 条针对某个主体字段的生效人工审核裁定
   - 字段：`override_id (uuid PK)`, `target_table (text: dim_enterprise / fact_cooperation / fact_tender_notice)`, `target_key (text NOT NULL)`, `field_name (text NOT NULL)`, `override_value (text)`, `reason (text NOT NULL)`, `evidence_ref (text)`, `reviewer (text NOT NULL)`, `is_active (boolean DEFAULT true)`, `created_at (timestamptz DEFAULT now())`。
   - 机制：每次 `ods → dwd` 清洗完成后，自动应用 `is_active = true` 的最新覆写记录，确保**人工审核结果优先级 > 自动清洗规则**。

10. **`dwd.dq_issues`**（数据质量异常与待核实队列）
    - 粒度：1 行 = 1 条需人工关注的数据质量问题
    - 字段：`issue_id (bigserial PK)`, `batch_id (uuid)`, `target_table (text)`, `target_key (text)`, `issue_type (text: missing_city_conflict / nature_unverified / nature_contradiction / region_mismatch / amount_anomaly / enterprise_risk_blocked / enterprise_renamed / multi_or_non_legal_entity / duplicate_notice_suspect)`, `severity (text: high / medium / low)`, `detail (text)`, `ods_trace (jsonb)`, `status (text DEFAULT 'open': open / resolved / ignored)`, `created_at (timestamptz DEFAULT now())`。

---

### 2.4 `dws` 与 `ads` 层（派生视图）

- **`dws.v_city_tender_stats`**：按 `city_name` 统计有效标段数（`is_latest_stage = true` 且排除撤销流标）、近 3 天新增公告数、≥2 亿大项目数、有效标段总金额（仅汇总 `NOT is_amount_anomaly` 且 `is_latest_stage = true`）。
- **`dws.v_enterprise_summary`**：为每家企业计算最高**真供货**合作等级权重（`真供货_八局`=3、`真供货_中建其他`=2、`参标未中标`=0、`反向合作_中建承建其厂房`=0、`暂无记录`=0；仅真供货业绩参与正向加分）、待核问题数与匹配可用状态。
- **`ads.v_map_city_overview`**：江苏 13 市地图总览宽表（城市编码、坐标、汇总基线甲方数、分表扩展甲方数、合格供应商数、风险拦截企业数、近期招标机会数与标段总金额、最新数据同步时间）。
- **`ads.v_owner_profiles`**：甲方发包平台档案视图（展示规范名称、所在市县、`owner_category` 主体类别、`business_desc` 新能源核心业务方向、`in_summary_baseline` 口径标志，以及按 `owner_enterprise_id` 关联重叠的公告数与最新招标机会摘要）。
- **`ads.v_supplier_match`**：供应商匹配推荐宽表（展开至供应商 × 单个标准产品粒度，既支持按项目类型筛选也支持按单个产品词精准触发；显式暴露 `ownership` 所有制、`parent_group_clue` 集团背景、`scale_tier` 规模、`partner_tier` & `is_verified_supply` 真伪合作记录、`is_blocked` & `block_reason` 风险预警与 `ods_trace`）。
- **`ads.v_dashboard_notices`**：招标情报看板视图（按发布日期倒序，清晰分列 `section_amount_yuan`、`section_amount_type` 与 `project_total_yuan`、`deadline_at` 投标截止时间；自动左连接 `dim_enterprise` 在招标人与甲方主档重叠时带出 `owner_category` 与 `business_desc`；提供 `is_open_opportunity` 标志便于默认筛选 `招标公告 / 采购公告` 的最新投标机会）。
- **`ads.v_dq_review_queue`**：后台待核实与风控告警列表（按严重度 `high → medium → low` 排序，展示原表行号与待核原因）。

---

## 3. 核心清洗与质检规则（`ods → dwd`）

1. **统一文本预标准化函数 `dwd.normalize_text(text)`**：去除首尾空白、全角括号 `（）` 转半角 `()`、中文分号 `；` 转半角 `;`、折叠连续空格，所有字典查找前先过此函数。
2. **发包平台合并单元格城市回填**：
   - 全省汇总表内先识别合并块首格向下继承（补齐 197 行）；
   - 对整块为空的区域（常州 `A65:A75` 共 11 行），禁止跨块继承上一组（宿迁），改为按规范企业名 + 类别 + 业务描述回查 13 市分表唯一匹配回填；
   - 若匹配多个城市或证据冲突，置 `NULL` 并写入 `dwd.dq_issues (missing_city_conflict)`。
3. **发包平台双口径隔离、去重与 6+1 分类清洗**：
   - **去重与双口径**：汇总表 220 条置 `in_summary_baseline = true`；13 市分表（336 行）合并 2 组重复主体（徐州 `江苏淮海科技城发展集团有限公司` 重复行 + 宿迁 `宿迁经济开发集团有限公司` 带括号/不带括号重复行，均保留双来源 `ods_trace`）后共 334 家，超出汇总基线的 114 家置 `in_summary_baseline = false`，前端可切换查看，永不混加。
   - **6+1 分类与剥离规则**：严格收口至 6 个固定类别（`机关事业单位` / `市属综合国企` / `市属专业国企` / `区县属国资平台` / `功能区/园区平台` / `区县及园区专业国企`）；括号内上级集团移入 `parent_group_clue`、区县移入 `district_name`、行业词保留在 `business_desc`、`上市/龙头` 降级进 `listing_status`/标签；跨界旧标签（如 `区属/功能区平台`、`市属功能区集团`）优先按名称是否含“经开区/高新区/新城/园区”归入 `功能区/园区平台`，否则归 `区县属国资平台`。
   - **特殊主体与母子混写处理**：4 条多主体/泛指平台（如 `宿迁市宿城区/宿城区充电网络公司`、`徐州高新技术产业开发区管委会及徐州高新集团`、`无锡经开区（太湖新城）相关平台`、`江苏方洋集团有限公司/方洋能源科技有限公司`）及 1 条非公司制基金（`扬州苏能产业投资基金`），`owner_category` 置 `NULL` 并写入 `dwd.dq_issues (multi_or_non_legal_entity)`；母子公司括号混写（如 `淮安市城市资产经营有限公司（及子公司…）`）在 `std_name` 保留母公司规范全称，子公司移入 `aliases`。
4. **供应链产品多对多拆解**：按顿号 `、`、加号 `+`、斜杠 `/` 拆分组合产品词（如 `光缆+接头盒` → `光缆`、`接头盒`），映射到 20 个标准产品词并去重入 `bridge_supplier_device`，同时保留 `raw_products_text`。
5. **风险拦截与更名识别**：
   - `operating_status = '吊销未注销'` 或 `'注销'` → 自动置 `is_blocked = true`、写入高优先级 `dq_issues (enterprise_risk_blocked)`；
   - 含更名描述（如原表 H4/H23/H29）→ 置 `has_rename_history = true`、记录 `aliases` 与 `rename_note`，不自动拦截。
6. **三路质量分流**：
   - 确定可清洗 → 正常落 `dwd`；
   - 客观业务风险/异常金额 → 显式打标入 `dwd`（不删行、不污染汇总）；
   - 无法判定/冲突 → 对应字段置 `NULL`，写入 `dwd.dq_issues` 等待后台审核。

---

## 4. 权限与安全规范（Supabase）

- **Schema 暴露**：在 Supabase Data API 设置中，仅将 `ads`（以及后续经认证后的后台写接口）加入对外暴露列表；`ods`、`dwd`、`dws`、`sec` 保持不暴露。
- **视图安全**：PostgreSQL 17 中 `ads` 只读视图统一声明 `WITH (security_invoker = false)` 且仅授予 `anon`、`authenticated` 对 `ads` 的 `USAGE` 和 `SELECT` 权限（不授 `INSERT/UPDATE/DELETE`），底层 `dwd`/`dws` 表对 `anon` 保持零权限，确保前端无法绕过视图读取底层或敏感数据。
- **人工覆写写入**：`dwd.manual_overrides` 开启 RLS，仅允许通过 Supabase Auth 登录的 `authenticated` 审核员写入与查看，禁止匿名写入。
