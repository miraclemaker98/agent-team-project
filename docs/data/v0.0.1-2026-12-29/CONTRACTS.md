# Data Warehouse v0.0.1 — Contracts（对外交接契约）

- **版本**：`v0.0.1-2026-12-29`
- **适用对象**：爬虫开发同学、前端（地图/看板/匹配助手）开发同学、后台维护开发同学
- **Supabase API Base URL**：`https://wkizbpyddxcdelwfqoqb.supabase.co`
- **当前 Exposed Schemas**：`public, graphql_public, ads`（`ods` / `dwd` / `dws` / `sec` 均保持未暴露，已实测 `HTTP 406` 拦截）

---

## 契约一：爬虫同学 → 写入 `ods` 贴源层

> **分工边界**：爬虫脚本只负责把真实抓到的公告原样塞进 `ods`，**不需要**做星型关联、金额汇总去重或企业匹配。清洗与聚合由数据库内函数自动完成。

### 1. 连接与认证方式
- 爬虫脚本通过 **PostgreSQL 直连**写入 `ods` 并调用清洗函数（`ods` / `dwd` 均不对外暴露 HTTP 接口）。
- **IPv4 网络连接提醒**：Supabase 直连地址 `db.<ref>.supabase.co:5432` 为 IPv6-only，国内/IPv4 网络会断连。请使用 **IPv4 Session Pooler**：
  - Host：`aws-0-eu-west-1.pooler.supabase.com`
  - Port：`5432`
  - User：`postgres.wkizbpyddxcdelwfqoqb`
  - Database：`postgres`（开启 `sslmode=require`）
- **密钥与管理员权限底线**：严禁将密码或 `Secret Key` 写死在代码里或提交到 GitHub；即使拥有数据库管理员权限，也**切勿**将 `ods` / `dwd` / `dws` / `sec` 加入 Exposed Schemas，**切勿**绕过 `dwd.manual_overrides` 直接手动覆盖 `dwd` 主档。

### 2. 进 `ods` 前唯一要拦的“技术垃圾”
在写入前必须过滤：HTTP 非 200 响应、反爬验证码页面、空标题、缺失 `source_url` 的无效抓取结果。业务上的脏字段（如金额写法怪异、区县缺失）**不要改，原样传进来**。

### 3. 标准写入流程（3 步）

1. **创建批次**：向 `ods.ingest_batches` 插入一条记录（`status = 'running'`），拿到 `batch_id`。
2. **批量写入原始公告**：向 `ods.raw_web_notices` 批量插入，字段要求如下：

| 字段 | 必填 | 类型 | 说明与示例 |
|---|---|---|---|
| `batch_id` | 是 | `uuid` | 第 1 步返回的批次 ID |
| `source_platform` | 是 | `text` | 来源网站标识，如 `jsggzy`（江苏省公共资源交易平台） |
| `source_notice_id` | 建议 | `text` | 源站公告唯一编号（优先用于去重） |
| `source_url` | 是 | `text` | 公告原文链接 |
| `raw_title` | 是 | `text` | 公告原始标题 |
| `raw_stage` | 建议 | `text` | 源站栏目或阶段原文（优先抓取 `招标公告`、`采购公告`；兼容 `招标计划`、`中标结果`） |
| `raw_city` | 建议 | `text` | 城市原文（如 `苏州市` 或 `苏州`） |
| `raw_district` | 否 | `text` | 区县原文（如 `昆山市`） |
| `raw_publish_date` | 建议 | `text` | 原始发布日期文本（如 `2026-12-29`） |
| `raw_deadline` | 建议 | `text` | 投标截止日期/时间原文（用于筛选最新可投标机会） |
| `raw_amount_text` | 否 | `text` | 原始金额文本，建议保留“口径词 + 数值 + 单位”格式（如 `最高限价 480万元`、`中标价 1200万元`、`合同估算价 350万元`、`总投资 2.3亿元`）；无法解析或 `<= 0` 的金额会被自动标异常置 `NULL` |
| `raw_tenderer` | 否 | `text` | 招标人/发包方原文（留空时清洗函数会尝试从 `raw_payload.ab` 摘要自动提取 `招标人为...`） |
| `raw_winner` | 否 | `text` | 中标人原文（仅结果类公告） |
| `raw_payload` | 是 | `jsonb` | 完整结构化原文。清洗函数会自动识别以下可选键：`code`（项目/标段编号，用于同标段合并与 `is_latest_stage` 计算）、`en` / `energy`（字符串数组，能源标签）、`k`（单个能源词）、`ab`（正文摘要，用于提取招标人）；如传入结构化数值，使用 `a`（**单位：万元**）+ `cal`（`标段` 或 `总投资`）+ `ak`（口径名称） |

3. **完结批次并触发清洗**：
   - 更新 `ods.ingest_batches`（`status = 'success'`、`record_count`、`finished_at`）；若抓取出错则标记 `status = 'failed'` 并写 `error_message`，切勿删除历史数据。
   - **通过 PostgreSQL 直连**调用清洗函数刷新 `dwd` 与 `ads`（返回 JSON 摘要）：
     ```sql
     SELECT dwd.refresh_tender_notices('<batch_id>'::uuid);
     ```
   - ⚠️ **注意**：当前未开放 `POST /rest/v1/rpc/refresh_tender_notices` HTTP RPC 端点（`dwd` 未暴露且已收回 `anon`/`authenticated` 执行权限）；若后续需要通过 HTTP 触发，需另建仅允许服务端密钥调用的 Edge Function。

---

## 契约二：前端同学 → 读取 `ads` 只读 REST API

> **分工边界**：前端页面（作战地图、供应商匹配助手、招标看板）直接调用 Supabase 开放的 **`ads` 只读视图**，无需自建后端接口。

### 1. 通用请求头（安全公开）
前端只需使用 **`Publishable Key`**（可在浏览器端安全使用），并在请求头指定 `Accept-Profile: ads`：

```http
GET https://wkizbpyddxcdelwfqoqb.supabase.co/rest/v1/<view_name>?<filters>
apikey: <SUPABASE_PUBLISHABLE_KEY>
Authorization: Bearer <SUPABASE_PUBLISHABLE_KEY>
Accept-Profile: ads
```

### 2. 开放的 5 个核心只读接口（实际数据库列清单）

> **⚠️ 两个前端联调必踩坑**：
> 1. **PostgREST 默认单页上限 1000 行**：`v_dashboard_notices`（11,631 行）与 `v_supplier_match`（2,532 行）必须配合筛选条件或 `Range: 0-999` / `limit` + `offset` 分页拉取，否则会被静默截断。
> 2. **`v_supplier_match` 展开粒度**：该视图为“供应商 × 单产品 × 工程类型”，只筛 `device_name` 不筛 `project_type` 时同一家供应商会出现多行，前端展示厂家列表时请指定 `project_type` 或按 `enterprise_id` 去重（参考示例：[data-overview.html](../../../data/preview/data-overview.html)）。

| 视图端点（`ads` Schema） | 服务页面 | 常用查询参数示例（PostgREST 语法） | 实际返回字段 |
|---|---|---|---|
| `v_map_city_overview` | 江苏 13 市作战地图 | `?order=effective_section_amount_yuan.desc` | `region_code`, `city_name`, `lat`, `lng`, `owner_cnt`, `owner_central_cnt`, `owner_platform_cnt`, `owner_contract_cnt_3y`, `owner_contract_amt_3y_wan`, `supplier_ok_cnt`, `supplier_blocked_cnt`, `effective_section_cnt`, `notice_3d_cnt`, `notice_30d_cnt`, `open_opportunity_cnt`, `large_project_2e_cnt`, `energy_notice_cnt`, `effective_section_amount_yuan`, `last_sync_at` |
| `v_owner_profiles` | 业主单位名录（v5.0 · 223 家） | `?city_name=eq.南京&owner_category=eq.五大六小` | `enterprise_id`, `std_name`, `aliases`, `city_name`, `district_name`, `owner_category`, `owner_enterprise_nature`, `ownership`, `reg_capital_yi`, `reg_address`, `actual_controller`, `business_desc`, `sub_org_names`, `contract_cnt_3y`, `contract_amt_3y_wan`, `has_sec_contacts`, `region_conflict_flag`, `has_rename_history`, `rename_note`, `owner_audit_note`, `matched_notice_cnt`, `latest_notice_date`, `ods_trace`, `updated_at` |
| `v_supplier_match` | 供应商匹配助手 | `?device_name=eq.晶硅组件&project_type=eq.光伏-分布式&is_blocked=eq.false&order=recommend_score.desc` | `enterprise_id`, `std_name`, `aliases`, `city_name`, `district_name`, `supplier_supply_type`, `device_name`, `project_type`, `match_level`, `ownership`, `legal_form`, `listing_status`, `operating_status`, `parent_group_clue`, `scale_tier`, `scale_raw`, `partner_tier`, `is_verified_supply`, `cooperation_raw`, `coop_verify_status`, `is_blocked`, `block_reason`, `has_rename_history`, `rename_note`, `recommend_score`, `ods_trace`, `updated_at` |
| `v_dashboard_notices` | 招标情报看板 | `?is_open_opportunity=eq.true&order=publish_date.desc&limit=50` | `notice_id`, `city_name`, `district_name`, `title`, `project_code`, `stage`, `is_latest_stage`, `is_open_opportunity`, `section_amount_yuan`, `section_amount_type`, `project_total_yuan`, `amount_raw_text`, `is_amount_anomaly`, `is_large_project_2e`, `tenderer_name_raw`, `winner_name_raw`, `owner_enterprise_id`, `matched_owner_category`, `matched_owner_business_desc`, `energy_tags`, `publish_date`, `deadline_at`, `source_platform`, `source_url`, `last_sync_at` |
| `v_dq_review_queue` | 后台待核实与风控页 | `?status=eq.open&order=severity_rank.asc` | `issue_id`, `issue_type`, `severity`, `severity_rank`（`1=high / 2=medium / 3=low`）, `target_table`, `target_key`, `detail`, `ods_trace`, `status`, `created_at` |

> **排序提醒**：请勿对 `v_dq_review_queue` 使用 `?order=severity.asc`（字母序会排成 `high → low → medium`），务必使用数值列 **`severity_rank.asc`**。

### 3. 前端展示强制约定
- **无匹配诚实提示**：当 `v_supplier_match` 返回空数组 `[]` 时，界面必须提示“当前库中暂无符合该条件的供应商”，严禁让大模型自行编造厂家。
- **风险拦截醒目标红**：遇到 `is_blocked = true`（如扬中立顺电器）必须标红提示 `block_reason` 并禁止作为推荐对象；遇到 `has_rename_history = true` 展示 `rename_note` 提醒。
- **金额双口径分列**：招标看板必须分别标注“标段金额（及口径类型）”与“工程总投资（参考）”，并对 `is_amount_anomaly = true` 标注“异常待核、未计入汇总”。
- **溯源可查**：企业与推荐卡片支持展开查看 `ods_trace`（原表文件名、Sheet 与行号）。

---

## 契约三：业务后台 → 写入人工修订（`dwd.manual_overrides`）

- **当前状态**：`dwd` 未对 Data API 暴露，**前端目前不能直接 `POST /rest/v1/manual_overrides`**；本期修订请通过更新 `data/seeds/*.csv`（规则级）或服务端/数据库直接插入 `dwd.manual_overrides`（单条主体级）完成。二期如需在线审核后台，需另建后端/Edge Function 并在 Supabase Auth 用户 `app_metadata.role` 中赋予 `'reviewer'` 或 `'admin'`。
- **隐私物理隔离说明**：业主原表 J 列「主要领导姓名」与 K 列「负责人姓名」已在入库阶段分流至私有表 `sec.owner_contacts`（启用 RLS，未暴露至 Data API，匿名请求返回 `HTTP 406`）；`v_owner_profiles` 仅返回脱敏后的 `sub_org_names` 数组与 `has_sec_contacts` 布尔状态标记。
- **空发包指标禁填 0**：16 家三桶油在原表中近三年发包数与发包金额为 `/`，在 `v_owner_profiles` 中严格返回 `null`。
- **支持覆写的 `target_table` 与字段白名单**：
  - `dim_enterprise`：`ownership`, `legal_form`, `listing_status`, `operating_status`, `owner_category`, `owner_enterprise_nature`, `reg_capital_yi`, `actual_controller`, `contract_cnt_3y`, `contract_amt_3y_wan`, `owner_audit_note`, `region_conflict_flag`, `is_blocked`, `block_reason`, `parent_group_clue`, `scale_tier`, `business_desc`, `has_rename_history`, `rename_note`
  - `fact_cooperation`：`partner_tier`, `verify_status`, `review_note`
  - `fact_tender_notice`：`stage`, `section_amount_yuan`, `is_amount_anomaly`
- 写入后执行 `SELECT dwd.refresh_enterprises();` 或 `SELECT dwd.refresh_tender_notices();` 立即在所有 `ads` 视图生效，且后续重跑原始 Excel 清洗脚本不会覆盖人工审核成果。
