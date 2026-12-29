# AGENTS.md

## 仓库定位

本仓库为 **中建八局江苏新能源项目寻源与供应商匹配系统** 协作仓库。  
整体工程架构及前端、爬虫、模块集成由开发同学主导；各业务模块按目录自治，后续新增模块（如前端、爬虫）请在此补充对应路由。

## 模块与全局文档路由

- **数据与数仓模块**（建库、清洗、治理与对外只读 `ads` 接口）→ 读取 [data/AGENTS.md](data/AGENTS.md)
- **全局业务术语与口径冲突**（所有模块共享）→ 读取 [GLOSSARY.md](GLOSSARY.md)
- **数仓规范与跨模块交接契约**（爬虫入库、前端 REST API、实施计划）→ 读取 [docs/data/README.md](docs/data/README.md)
- **背景资料与只读原始台账**（官方命题、原始 Excel/HTML、核验映射、讨论记录）→ 读取 [Background-information/README.md](Background-information/README.md)

## 全仓安全底线

- **严禁提交密钥与未脱敏受限材料**：保持 `.env.local`、`*.zip` 及任何真实数据库密码、`Secret Key` 处于 `.gitignore` 忽略状态；禁止将个人/敏感企业明细暴露至公开接口或提交至公开仓库。
