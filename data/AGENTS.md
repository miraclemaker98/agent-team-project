# data/AGENTS.md — 数仓与数据治理模块指南

## 模块目的

本目录承载 **中建八局江苏新能源项目寻源与供应商匹配系统** 的数仓建表 DDL、标准映射字典、历史数据导入脚本与清洗治理代码（底座为 Supabase PostgreSQL 17，项目 ref：`wkizbpyddxcdelwfqoqb`）。目标是将分散且含脏数据的发包平台台账、供应链目录与招投标公告，治理为**可溯源、口径严格、防误导**的标准化数仓，并通过 `ads` 只读视图向前端与后台提供稳定接口。

## 文档路由（按需加载）

动手写 SQL 或脚本前，先读取对应入口，切勿凭记忆假设口径或表结构：

- **业务术语与口径冲突**（标段金额 vs 总投资、待核实 vs 暂无记录、业主单位 4 大类别、真假合作、风险拦截）→ 读取 [GLOSSARY.md](../GLOSSARY.md)
- **数仓规范与交接契约总入口**（当前生效版本的 `INTENT` / `SPEC` / `CONTRACTS` / `PLAN`）→ 读取 [docs/data/README.md](../docs/data/README.md)
- **原始命题、只读台账、前期核验与映射参考** → 读取 [Background-information/README.md](../Background-information/README.md)

> 注：`Background-information/04-meeting-notes/` 内的会议纪要仅作为前期讨论背景参考，**不是**执行方案；一切设计与口径以 `docs/data/README.md` 指向的当前生效 `SPEC.md` 及 `GLOSSARY.md` 为准。

## 目录结构约定

- `data/seeds/` — 经核定的人工/半自动映射字典（行政区划维表含江苏 13 市及京渝总部、企业性质映射、41 条真假合作分类字典、7×20 设备目录），用于数据驱动清洗。
- `data/sql/migrations/` — 可复现的 Supabase 迁移脚本（按序编号：`001_*` 起递增，当前含业主 v5.0 替换迁移 `006_replace_owners_v2.sql`）。
- `data/scripts/ingest/` — 本地 Python 导入脚本（读取根目录 `.env.local` 将只读原始材料写入 `ods` 与 `sec`）。
- `data/preview/` — 直连 Supabase `ads` 只读接口的单文件业务核对页（供业务复核与前端联调参考，不替代正式前端工程）。

## 环境与基础设施约定

- **数据库底座**：Supabase PostgreSQL 17（已初始化 5 个分层 Schema：`ods` / `dwd` / `dws` / `ads` / `sec`；Data API 仅暴露 `ads`）。
- **本地连接配置**：见仓库根目录 `.env.local`（已被 `.gitignore` 忽略），模板见 `.env.example`。IPv4 网络请优先使用 Session Pooler（`SUPABASE_POOLER_HOST`）。
- **开发期操作**：`apply_migration` / `execute_sql` 或 `.venv/bin/python` 直连 Pooler 执行 DDL、导数与校验。

## 不可违背的工程与合规红线

1. **严禁泄露密钥与原始受限材料**：保持 `.env.local`、`*.zip` 和真实密钥处于 git 忽略状态；切勿将数据库密码、`Secret Key` 或敏感企业压缩包提交到仓库。
2. **敏感数据严格隔离在 `sec`**：企业法人姓名、法人持股占比、股权穿透原文及业主领导/负责人姓名仅写入 `sec` Schema，禁止出现在 `ads` 视图或任何匿名/前端 REST 接口中。
3. **贴源层 `ods` 不改业务原值（合规脱敏除外）**：除业主 K 列下设机构中的负责人姓名须在入库前剥离外，业务数据原样入 `ods` 并保留 `batch_id`、`source_file`、`source_row_num`（技术损坏如反爬验证码、乱码等须拦截）。
4. **明细层 `dwd` 严禁臆造与隐性错误**：未知字段一律存 `NULL` 并在 `dwd.dq_issues` 登记，绝不将缺失金额补 `0`、绝不将无异常文字默认写为“存续”、绝不跨阶段累加同一标段金额。
5. **人工修订永不被重跑覆盖**：所有后台人工订正必须写入 `dwd.manual_overrides`，通过 `自动规则 + 人工优先覆写` 合成最终主档，确保清洗脚本随时可幂等重跑。
6. **先验证、再宣称完成**：任何建表、导入或清洗变更完成后，必须执行实际 SQL 核验（行数、空值、去重、风控标红与溯源抽检）并展示真实结果。
