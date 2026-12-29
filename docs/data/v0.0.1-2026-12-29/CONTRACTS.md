# Data Warehouse v0.0.1 — Contracts（对外交接契约）

- **版本**：`v0.0.1-2026-12-29`
- **适用对象**：爬虫开发同学、前端（地图/看板/匹配助手）开发同学、后台维护开发同学
- **Supabase API Base URL**：`https://wkizbpyddxcdelwfqoqb.supabase.co`

---

## 契约一：爬虫同学 → 写入 `ods` 贴源层

> **分工边界**：爬虫脚本只负责把真实抓到的公告原样塞进 `ods`，**不需要**做星型关联、金额汇总去重或企业匹配。清洗与聚合由数据库内函数自动完成。

### 1. 认证方式
- 使用**服务端密钥**（`SUPABASE_SECRET_KEY` 或 `.env.local` 中的 `DATABASE_URL` 直连 PostgreSQL）。
- **严禁**将密钥写死在代码里或提交到 GitHub。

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
| `raw_amount_text` | 否 | `text` | 原始金额文本（如 `标段估算 2.35亿元`、`最高投标限价 480万元`、`合同金额 ...`） |
| `raw_tenderer` | 否 | `text` | 招标人/发包方原文 |
| `raw_winner` | 否 | `text` | 中标人原文（仅结果类公告） |
| `raw_payload` | 是 | `jsonb` | 抓取到的完整结构化原文与正文片段（保留项目/标段编号、附件链接等） |

3. **完结批次并触发清洗**：
   - 更新 `ods.ingest_batches`（`status = 'success'`、`record_count`、`finished_at`）；若抓取出错则标记 `status = 'failed'` 并写 `error_message`，切勿删除历史数据。
   - 调用清洗函数刷新 `dwd` 与 `ads`：`SELECT dwd.refresh_tender_notices(<batch_id>);`（或通过 RPC 端点 `POST /rest/v1/rpc/refresh_tender_notices`）。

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

### 2. 开放的 5 个核心只读接口

| 视图端点（`ads` Schema） | 服务页面 | 常用查询参数示例（PostgREST 语法） | 关键返回字段 |
|---|---|---|---|
| `v_map_city_overview` | 江苏 13 市作战地图 | `?order=effective_section_amount_yuan.desc` | `region_code`, `city_name`, `lat`, `lng`, `owner_baseline_cnt`, `owner_ext_cnt`, `supplier_ok_cnt`, `supplier_blocked_cnt`, `notice_3d_cnt`, `large_project_2e_cnt`, `effective_section_amount_yuan`, `last_sync_at` |
| `v_owner_profiles` | 甲方发包平台名录 | `?city_name=eq.南京&in_summary_baseline=eq.true` | `enterprise_id`, `std_name`, `city_name`, `district_name`, `owner_category`, `business_desc`, `in_summary_baseline`, `matched_notice_cnt`, `latest_notice_date`, `ods_trace` |
| `v_supplier_match` | 供应商匹配助手 | `?device_name=eq.晶硅组件&city_name=eq.无锡&is_blocked=eq.false&order=recommend_score.desc` | `enterprise_id`, `std_name`, `aliases`, `city_name`, `district_name`, `device_name`, `project_type`, `match_level`, `ownership`, `parent_group_clue`, `scale_tier`, `partner_tier`, `is_verified_supply`, `cooperation_raw`, `is_blocked`, `block_reason`, `has_rename_history`, `rename_note`, `ods_trace` |
| `v_dashboard_notices` | 招标情报看板 | `?is_open_opportunity=eq.true&order=publish_date.desc&limit=50` | `notice_id`, `city_name`, `district_name`, `title`, `stage`, `is_open_opportunity`, `section_amount_yuan`, `section_amount_type`, `project_total_yuan`, `amount_raw_text`, `is_amount_anomaly`, `tenderer_name_raw`, `matched_owner_category`, `matched_owner_business_desc`, `energy_tags`, `publish_date`, `deadline_at`, `source_url`, `last_sync_at` |
| `v_dq_review_queue` | 后台待核实与风控页 | `?status=eq.open&order=severity.asc` | `issue_id`, `issue_type`, `severity`, `target_table`, `target_key`, `detail`, `ods_trace`, `status` |

### 3. 前端展示强制约定
- **无匹配诚实提示**：当 `v_supplier_match` 返回空数组 `[]` 时，界面必须提示“当前库中暂无符合该条件的供应商”，严禁让大模型自行编造厂家。
- **风险拦截醒目标红**：遇到 `is_blocked = true`（如扬中立顺电器）必须标红提示 `block_reason` 并禁止作为推荐对象；遇到 `has_rename_history = true` 展示 `rename_note` 提醒。
- **金额双口径分列**：招标看板必须分别标注“标段金额（及口径类型）”与“工程总投资（参考）”，并对 `is_amount_anomaly = true` 标注“异常待核、未计入汇总”。
- **溯源可查**：企业与推荐卡片支持展开查看 `ods_trace`（原表文件名、Sheet 与行号）。

---

## 契约三：业务后台 → 写入人工修订（`manual_overrides`）

- 业务员在后台页面修改企业状态、补齐待核实属性或新增合作记录时，前端使用**已登录用户的 JWT** 向人工修订接口提交记录（含 `target_table`、`target_key`、`field_name`、`override_value`、`reason`、`reviewer`）。
- 提交后触发 `dwd` 刷新函数，所有 `ads` 视图立即生效，且后续重跑原始 Excel 清洗脚本不会覆盖人工审核成果。
