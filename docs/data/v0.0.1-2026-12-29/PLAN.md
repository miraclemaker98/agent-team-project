# Data Warehouse v0.0.1 — Implementation Plan（实施与验收计划）

- **版本**：`v0.0.1-2026-12-29`
- **当前状态**：基础数仓 v0.0.1（Phase 1–5）已建成；2026-12-30 起业主底表切换为 v5.0 权威清单（223 家 / 4 大类），通过迁移脚本 `006_replace_owners_v2.sql` 完成存量替换（具体执行结果以数据库实测核验为准）。
- **关联文档**：[INTENT.md](INTENT.md) | [SPEC.md](SPEC.md) | [CONTRACTS.md](CONTRACTS.md)

---

## 阶段总览与依赖顺序

```mermaid
flowchart LR
    P0["Phase 0\n基础设施 Schema\n(已完成)"] --> P1["Phase 1\n建表 DDL & 字典初始化"]
    P1 --> P2["Phase 2\n原始 Excel & 快照入 ods / sec"]
    P2 --> P3["Phase 3\nods → dwd 星型清洗与质检"]
    P3 --> P4["Phase 4\n建 dws / ads 视图 & 开放 REST API"]
    P4 --> P5["Phase 5\n端到端验收 & 幂等重跑测试"]
```

---

## Phase 1：建全套表结构（DDL）与静态维表初始化

**目标**：按 [SPEC.md](SPEC.md) 在 Supabase 中创建 `ods`、`sec`、`dwd` 的实体表、约束、索引与清洗函数；并通过 006 迁移将业主模型升级为 v5.0 口径。

- **交付物**：
  - 基础迁移脚本：`001_create_ods_sec_tables.sql`、`002_create_dwd_star_schema.sql`、`003_create_cleaning_functions.sql`（同步落盘到仓库 `data/sql/migrations/` 以便版本控制与评审交接）。
  - 业主口径替换迁移脚本：`data/sql/migrations/006_replace_owners_v2.sql`（重建 `ods.raw_excel_owners` 13 列非敏感结构、新建 `sec.owner_contacts`、删除废弃的 `dwd.dict_owner_category_map` 与 `dim_enterprise.in_summary_baseline`，并扩展 `owner_category` 四类 CHECK 约束及近三年发包、工商核查等字段）。
  - 标准种子字典落盘到 `data/seeds/`（数据驱动清洗，便于业务复核）：
    - `dwd.dim_region`（江苏省 13 市 + 区县标准字典与中心坐标，并补充北京、重庆以承载央企总部所在地）；
    - `dwd.dim_device_catalog`（7 类新能源工程 × 20 个标准产品词的 core/optional 规则）；
    - `dwd.dict_nature_map`（企业性质标准化映射）与 `dwd.dict_cooperation_map`（含中建合作文本的离线预标 + 人工审核定稿字典）。
    - 注：旧版 `dict_owner_category_map.csv`（6+1 映射 72 种旧写法）仅作为历史资料归档在 `Background-information/03-analysis-and-mappings/2026-12-29-发包主体映射.csv` 与 `2026-12-29-发包主体分类标准与脏数据排查.md`，不再入库。
- **验收标准**：
  - 006 执行后，`ods` 为 4 张表、`sec` 为 2 张表（`enterprise_sensitive`、`owner_contacts`）、`dwd` 为 10 张业务/字典表（`dict_owner_category_map` 已删除）；
  - `dwd.dim_region` 覆盖江苏全部 13 个地级市及北京、重庆；`dict_nature_map` 与 `dict_cooperation_map` 字典行数与种子 CSV 一致；
  - `dwd.dim_enterprise.owner_category` CHECK 约束仅允许 `五大六小`、`央企（三桶油）`、`省属平台`、`市属平台` 四个枚举（或 `NULL`），且表中不再存在 `in_summary_baseline` 列。

---

## Phase 2：原始 Excel 与快照入 `ods`（敏感列物理分流至 `sec`）

**目标**：通过轻量、可重复执行的 Python 导入脚本将原始材料写入贴源层；业务值保持原样，业主领导/负责人姓名在入库时物理隔离，绝不进入 `ods`。

- **交付物**：
  - `data/scripts/ingest/load_excel_owners.py`：读取权威业主表 `【5.0】江苏省新能源业主单位清单(1).xlsx`（单 Sheet `Sheet1`，第 2 行为表头，数据区 223 家）：
    - 非敏感列与**脱敏后的 K 列（剔除 `（负责人：xxx）` 片段的下设机构名称）**写入 `ods.raw_excel_owners`，记录 `sheet_name` 与精确 `source_row_num`；
    - **J 列主要领导姓名原文 + K 列含负责人原文**仅写入 `sec.owner_contacts`；
    - 脚本内置表头前缀校验与隐私防线（若脱敏文本中仍残留“负责人”字样则直接报错中止）；旧表《江苏省13市新能源发包平台公司.xlsx》已作废删除。
  - `data/scripts/ingest/load_excel_suppliers.py`：读取 `12.1江苏省新能源产业相关供应链单位目录.xlsx`（262 行），非敏感列写入 `ods.raw_excel_suppliers`，第 6–8 列（法人/持股/股权穿透）分流写入 `sec.enterprise_sensitive`（同时提取更名线索）。
  - `data/scripts/ingest/load_html_notices.py`：解析存量招标情报快照 HTML（`江苏省公共资源交易情况汇总快照_20261208.html` 与归档后的 `Background-information/03-analysis-and-mappings/2026-12-29-江苏13市招标情报.html`），按批次写入 `ods.raw_web_notices`。
- **验收标准**：
  - 当前生效批次 `SELECT count(*) FROM ods.raw_excel_owners WHERE batch_id = :owner_batch_id` = **223**；同批次 `sec.owner_contacts` 记录数 = **223**；
  - `ods.raw_excel_owners.raw_sub_orgs_sanitized` 与 `raw_payload` 中均不包含领导姓名或 `负责人` 标记，且 `ods` 全表无任何 J/K 列原始人名列；
  - `SELECT count(*) FROM ods.raw_excel_suppliers` = **262**；`SELECT count(*) FROM sec.enterprise_sensitive` = **262**；
  - `ods.raw_web_notices` 行数与 HTML 快照记录集合一致，且对应批次 `ods.ingest_batches.status = 'success'`。

---

## Phase 3：`ods → dwd` 星型清洗、关联与质量分流

**目标**：运行 SQL 清洗函数，把 `ods` 原数据加工为干净的星型模型，并生成待核实队列。

- **执行步骤**：
  1. 执行 `006_replace_owners_v2.sql` 后运行/验证 `dwd.refresh_enterprises()`：
     - 以 v5.0 单表 **223 家**业主为唯一权威来源，替换旧版 220/114 双基线与 334 家旧主体；
     - 归类 `owner_category`：`五大六小` 直接映射，原表类别为 `/` 的映射为 `央企（三桶油）`，`省属平台` / `市属平台` 直接映射；
     - 拆出独立属性 `owner_enterprise_nature`（`央企` / `国企` / `政府派出机构/事业单位` / 空值待核）、`reg_capital_yi`、`actual_controller`、脱敏后的 `sub_org_names` 与 `has_sec_contacts`；
     - 原表发包数/金额为 `/`（16 家三桶油）时 `contract_cnt_3y` 与 `contract_amt_3y_wan` 严格保持 `NULL`，**禁填 0**；
     - 地市与注册地址不一致时标记 `region_conflict_flag = true`（对应区县字段置 `NULL`），并将属地冲突、业主更名、疑似错别字主体写入 `dwd.dq_issues`；
     - 保留并拆分 262 家供应商产品词至 `dwd.bridge_supplier_device`、供应商风控拦截（如扬中立顺电器 `is_blocked = true`）与 `dwd.fact_cooperation`；
     - 叠加 `dwd.manual_overrides` 生效修订（含新增的 `owner_category`、`owner_enterprise_nature`、`reg_capital_yi`、`actual_controller`、`contract_cnt_3y`、`contract_amt_3y_wan`、`owner_audit_note`、`region_conflict_flag` 白名单字段），确保重跑不覆盖人工审核成果。
  2. 运行 `dwd.refresh_tender_notices()`：
     - 按平台/编号/链接去重，拆出强类型 `section_amount_yuan`、`section_amount_type`、`project_total_yuan`；
     - 标记异常金额（`is_amount_anomaly = true` 时数值置 `NULL`）；
     - 关联 `dim_region`，招标人按 `std_name → aliases（含历史更名）→ sub_org_names` 匹配业主并回填 `owner_enterprise_id`；计算同标段 `is_latest_stage`。
- **验收标准（SQL 必过断言）**：
  - `dwd.dim_enterprise` 中业主主体数 = **223**，四类分布为：`五大六小` = **11**、`央企（三桶油）` = **16**、`省属平台` = **5**、`市属平台` = **191**；`owner_category` 非空值 100% 落在 4 个固定枚举内；
  - 原表发包指标为 `/` 的 16 家三桶油 `contract_cnt_3y IS NULL AND contract_amt_3y_wan IS NULL`；
  - 不存在 `owner_category` 为旧 6 类枚举或 `in_summary_baseline IS NOT NULL` 的残留数据；
  - 业主质检队列包含预期内的属地冲突（`region_mismatch`）、更名提醒与疑似主体异常记录，且人工修订叠加后保持有效；
  - 扬中立顺电器 `operating_status = '吊销未注销'` 且 `is_blocked = true`；合作真伪甄别规则（如中建承建其厂房归 `is_verified_supply = false`）保持有效；
  - `dwd.fact_tender_notice` 中不存在 `is_amount_anomaly = true AND section_amount_yuan IS NOT NULL` 的脏行。

---

## Phase 4：建 `dws` / `ads` 视图与开放 REST API 权限

**目标**：建立对外应用视图，配置最小权限并在 Supabase Data API 中仅暴露 `ads`。

- **交付物**：
  - 基础视图脚本 `data/sql/migrations/004_create_dws_ads_views.sql` 及 006 重建后的 3 个业主相关视图（`v_map_city_overview`、`v_owner_profiles`、`v_dashboard_notices`），连同保留的 `v_supplier_match`、`v_dq_review_queue` 共 5 个 `ads` 视图；
  - 在 Supabase 项目配置中将 `ads` 加入 Exposed Schemas，确保 `ods`、`dwd`、`dws`、`sec` 不可被 `anon` 访问；
  - 运行 Supabase Security Advisors 检查权限或 RLS 告警。
- **验收标准**：
  - 使用 `Publishable Key` + `Accept-Profile: ads` 调用 `curl` 实测 5 个 `ads` 视图均返回 HTTP 200 及符合 [CONTRACTS.md](CONTRACTS.md) 字段表的 JSON（如 `v_map_city_overview` 返回 `owner_cnt / owner_central_cnt / owner_platform_cnt / owner_contract_cnt_3y / owner_contract_amt_3y_wan`，`v_owner_profiles` 返回 `owner_category / sub_org_names / has_sec_contacts` 等，且不返回领导姓名）；
  - 使用同一 `Publishable Key` 尝试访问 `sec.owner_contacts`、`sec.enterprise_sensitive`、`ods`、`dwd` 均被拒绝（HTTP 401/403/404/406）；
  - Security Advisors 无高危安全告警。

---

## Phase 5：幂等重跑与交接验收

**目标**：验证数仓的抗造性与可交接性。

- **验证项**：
  1. **幂等性测试**：连续重跑业主/供应商入库脚本（新批次不污染当前生效口径）与 `dwd.refresh_enterprises()`、`dwd.refresh_tender_notices()`，比对清洗后 `dwd` 与 `ads` 核心行数、业主四类分布及汇总金额保持一致，且 `sec.owner_contacts` 不泄露至 `ads`。
  2. **人工覆写防覆盖测试**：向 `dwd.manual_overrides` 插入 1 条测试修订（例如订正某业主的 `owner_category` 或 `contract_amt_3y_wan`），重跑清洗函数后确认该人工修订依然生效，随后清理测试数据。
  3. **交接验证**：用 [CONTRACTS.md](CONTRACTS.md) 中的示例命令实际演练一次“模拟爬虫写 1 条测试公告进 `ods` → 调 `refresh` → 前端 `ads` 接口立即可查 → 清理测试数据”。
