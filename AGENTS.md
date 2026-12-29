# AGENTS.md

## 仓库目的

本仓库承载 **中建八局江苏新能源项目寻源与供应商匹配系统** 的数仓、数据治理流水线与对外数据服务（底座为 Supabase PostgreSQL，项目 ref：`wkizbpyddxcdelwfqoqb`）。核心目标是把分散且含脏数据的发包平台台账、供应链目录与招投标公告，治理为**可溯源、口径严格、防误导**的标准化数仓，向前端作战地图、供应商匹配助手、招标看板和后台维护页提供稳定的数据接口。

## 模块与文档路由（按需加载）

在开始具体任务前，先按分支读取对应稳定入口，不要凭记忆假设口径或表结构：

- **业务术语与口径冲突**（区分标段金额/总投资、待核实/暂无记录、汇总基线/分表扩展、风险拦截）→ 读取 [GLOSSARY.md](GLOSSARY.md)
- **数仓模块文档总入口**（查看当前生效版本的 `INTENT` / `SPEC` / `CONTRACTS` / `PLAN`：覆盖建表 DDL、星型模型、清洗规则、爬虫写入、前端 REST 接口与实施计划）→ 读取 [docs/data/README.md](docs/data/README.md)
- **原始命题、原始台账、前期清洗核验与映射字典**（查阅官方 PDF、原始 Excel/HTML、映射 CSV 或会议背景）→ 读取 [Background-information/README.md](Background-information/README.md)

> 注：`Background-information/04-meeting-notes/` 内的会议纪要仅作为前期讨论背景参考，**不是**执行方案；一切设计与口径以 `docs/data/README.md` 指向的当前生效 `SPEC.md` 及 `GLOSSARY.md` 为准。

## 环境与基础设施约定

- **数据库底座**：Supabase PostgreSQL 17（已初始化 5 个分层 Schema：`ods` / `dwd` / `dws` / `ads` / `sec`）。
- **本地连接配置**：见 `.env.local`（已被 `.gitignore` 忽略），模板见 `.env.example`。
- **开发期操作**：优先使用 Supabase MCP（`apply_migration` 执行 DDL，`execute_sql` 执行查询与验证）；批量导入本地 Excel/HTML 时使用 Python 脚本读取 `.env.local` 写入 `ods`。

## 不可违背的工程与合规红线

1. **严禁泄露密钥与原始受限材料**：保持 `.env.local`、`*.zip` 和真实密钥处于 git 忽略状态；切勿将数据库密码、`Secret Key` 或原始企业压缩包提交到公开 GitHub 仓库。
2. **敏感数据严格隔离在 `sec`**：企业法人姓名、法人持股占比、股权穿透原文仅写入 `sec` Schema，禁止出现在 `ads` 视图或任何匿名/前端 REST 接口中。
3. **贴源层 `ods` 只追加、不改业务原值**：进 `ods` 前只拦截技术损坏（反爬验证码、乱码、缺溯源坐标）；业务脏数据原样入 `ods` 并保留 `batch_id`、`source_file`、`source_row_num`。
4. **明细层 `dwd` 严禁臆造与隐性错误**：未知字段一律存 `NULL` 并在待核队列登记，绝不将缺失金额补 `0`、绝不将无异常文字默认写为“存续”、绝不跨阶段累加同一标段金额。
5. **人工修订永不被重跑覆盖**：所有后台人工订正必须写入 `dwd.manual_overrides`，通过 `自动规则 + 人工优先覆写` 合成最终主档，确保清洗脚本随时可幂等重跑。
6. **先验证、再宣称完成**：任何建表、导入或清洗变更完成后，必须执行实际 SQL 核验（行数、空值、去重、风控标红与溯源抽检）并展示真实结果。
