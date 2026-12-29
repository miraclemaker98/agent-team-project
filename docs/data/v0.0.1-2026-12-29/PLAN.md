# Data Warehouse v0.0.1 — Implementation Plan（实施与验收计划）

- **版本**：`v0.0.1-2026-12-29`
- **当前状态**：`Phase 0（基础设施 Schema 与环境配置）已完成`；待审批本计划后依次执行 `Phase 1 → Phase 5`。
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

**目标**：按 [SPEC.md](SPEC.md) 在 Supabase 中创建 `ods`、`sec`、`dwd` 的全部实体表、约束、索引与基础函数。

- **交付物**：
  - Supabase 迁移脚本：`001_create_ods_sec_tables.sql`、`002_create_dwd_star_schema.sql`、`003_create_cleaning_functions.sql`（同步落盘到仓库 `data/sql/migrations/` 以便版本控制与评审交接）。
  - 标准种子字典落盘到 `data/seeds/`（数据驱动清洗，便于业务复核）：
    - `dwd.dim_region`（江苏省 13 市 + 124 区县标准字典与中心坐标）；
    - `dwd.dim_device_catalog`（7 类新能源工程 × 20 个标准产品词的 core/optional 规则）；
    - `dwd.dict_nature_map`（预标准化后的企业性质四维映射）、`dwd.dict_owner_category_map`（按 [发包主体分类标准与脏数据排查.md](../../../Background-information/03-analysis-and-mappings/发包主体分类标准与脏数据排查.md) 的 6+1 固定分类与剥离规则映射 72 种旧写法）与 `dwd.dict_cooperation_map`（41 条含中建合作文本的离线预标 + 人工审核定稿字典）。
- **验收标准**：
  - `list_tables` 确认 `ods`（4 表）、`sec`（1 表）、`dwd`（11 表）全部创建成功；
  - `dwd.dim_region` 覆盖全部 13 个地级市；`dwd.dict_nature_map`、`dwd.dict_owner_category_map` 与 `dwd.dict_cooperation_map` 字典行数核对一致，且 `dict_owner_category_map.std_category` 非空值全部落在 6 个固定枚举内。

---

## Phase 2：首批历史数据原样入 `ods`（敏感列自动分流至 `sec`）

**目标**：编写轻量、可重复执行的 Python 导入脚本，将工作区 3 份原始材料原样入库，不改业务原值。

- **交付物**：
  - `data/scripts/ingest/load_excel_owners.py`：读取 `江苏省13市新能源发包平台公司.xlsx`（全省汇总表 220 行 + 13 张城市清单 336 行）写入 `ods.raw_excel_owners`，记录 `sheet_name` 与精确 `source_row_num`。
  - `data/scripts/ingest/load_excel_suppliers.py`：读取 `12.1江苏省新能源产业相关供应链单位目录.xlsx`（262 行），非敏感列写入 `ods.raw_excel_suppliers`，第 6–8 列（法人/持股/股权穿透）分流写入 `sec.enterprise_sensitive`（同时提取更名线索）。
  - `data/scripts/ingest/load_html_notices.py`：解析存量招标情报快照 HTML（确认 `江苏省公共资源交易情况汇总快照_20261208.html` 与 `Background-information/03-analysis-and-mappings/江苏13市招标情报.html` 的记录集合，按批次标注来源），批量写入 `ods.raw_web_notices`。
- **验收标准**：
  - `SELECT count(*) FROM ods.raw_excel_owners WHERE is_summary_sheet = true` = **220**；`is_summary_sheet = false` = **336**；
  - `SELECT count(*) FROM ods.raw_excel_suppliers` = **262**；`SELECT count(*) FROM sec.enterprise_sensitive` = **262**；
  - `ods.raw_web_notices` 行数与 HTML 快照总记录数一致，且 `ods.ingest_batches` 全部记录 `status = 'success'`。

---

## Phase 3：`ods → dwd` 星型清洗、关联与质量分流

**目标**：运行纯 SQL 清洗函数，把 `ods` 原数据加工为干净的星型模型，并生成待核实队列。

- **执行步骤**：
  1. 运行 `dwd.refresh_enterprises()`：
     - 完成全省汇总表 208 行空白城市回填（含常州 `A65:A75` 11 行准确回查分表）；
     - 合并徐州第 5/7 行与宿迁经济开发集团 2 组重复记录（336 行 → 334 家）；标记 `in_summary_baseline`（220 vs 114）；按 6+1 规则归类 `owner_category` 并将 5 条多主体/非法人基金置 `NULL` 入 `dq_issues`；
     - 应用 `dict_nature_map` 拆出四维性质（`待核实` → `NULL`）；
     - 拆分 262 家供应商组合产品词写入 `dwd.bridge_supplier_device`；
     - 标记扬中立顺电器（原表第 226 行）`is_blocked = true`、3 家更名企业 `has_rename_history = true`；
     - 写入合作事实表 `dwd.fact_cooperation`；
     - 叠加 `dwd.manual_overrides` 生效修订，并把冲突与未知写入 `dwd.dq_issues`。
  2. 运行 `dwd.refresh_tender_notices()`：
     - 按平台/编号/链接去重，拆出强类型 `section_amount_yuan`、`section_amount_type`、`project_total_yuan`；
     - 标记异常金额（`is_amount_anomaly = true`，数值置 `NULL`）；
     - 关联 `dim_region` 与 `dim_enterprise`；计算同标段 `is_latest_stage`。
- **验收标准（SQL 必过断言）**：
  - 常州 11 行汇总表记录 `city_name = '常州'`，0 行误填为 `宿迁`；
  - 汇总基线企业数 = 220，分表扩展企业数 = 114（合计 334 家，徐州 + 宿迁 2 组重复均合并），供应商数 = 262；
  - `owner_category` 非空值 100% 落在 6 个固定枚举内；4 条多主体/泛指名称 + 1 条 `扬州苏能产业投资基金` 全部 `owner_category IS NULL` 并登记于 `dwd.dq_issues (multi_or_non_legal_entity)`；
  - 扬中立顺电器 `operating_status = '吊销未注销'` 且 `is_blocked = true`，`ods_trace` 指向 `供应链单位目录` 第 226 行；
  - 合作真伪甄别验收：天合光能/阿特斯等中建承建厂房记录归为 `反向合作_中建承建其厂房`（`is_verified_supply = false`）、江苏瑞恩第二中标候选人归为 `参标未中标`（`is_verified_supply = false`），且原始 Excel 源文件零修改；
  - `dwd.fact_tender_notice` 中不存在 `is_amount_anomaly = true AND section_amount_yuan IS NOT NULL` 的脏行；
  - `dwd.dq_issues` 准确列出 35 条所有制待核实、1 条吊销拦截、3 条更名提醒及金额异常告警。

---

## Phase 4：建 `dws` / `ads` 视图与开放 REST API 权限

**目标**：建立轻度汇总层与对外应用视图，配置最小权限并在 Supabase Data API 中暴露 `ads`。

- **交付物**：
  - 迁移脚本：`data/sql/migrations/004_create_dws_ads_views.sql`（创建 2 个 `dws` 视图 + 5 个 `ads` 视图 + 权限授权语句）。
  - 在 Supabase 项目配置中将 `ads` 加入 Exposed Schemas，确保 `ods`、`dwd`、`dws`、`sec` 不可被 `anon` 访问。
  - 运行 Supabase Security Advisors（MCP `get_advisors`）检查是否存在权限或 RLS 告警。
- **验收标准**：
  - 使用 `Publishable Key` + `Accept-Profile: ads` 调用 `curl` 实测 5 个 `ads` 视图均返回 HTTP 200 及正确 JSON；
  - 使用同一 `Publishable Key` 尝试访问 `sec`、`ods`、`dwd` 均被拒绝（HTTP 401/403/404）；
  - `get_advisors` 无高危安全告警。

---

## Phase 5：幂等重跑与交接验收

**目标**：验证数仓的抗造性与可交接性。

- **验证项**：
  1. **幂等性测试**：连续重跑 `dwd.refresh_enterprises()` 与 `dwd.refresh_tender_notices()` 两次，比对所有 `dwd` 与 `ads` 行数及汇总金额完全一致。
  2. **人工覆写防覆盖测试**：向 `dwd.manual_overrides` 插入 1 条测试修订（例如补齐某待核企业的 `ownership`），重跑清洗函数后确认该人工修订依然生效，随后清理测试数据。
  3. **交接验证**：用 [CONTRACTS.md](CONTRACTS.md) 中的示例命令实际演练一次“模拟爬虫写 1 条测试公告进 `ods` → 调 `refresh` → 前端 `ads` 接口立即可查 → 清理测试数据”。
