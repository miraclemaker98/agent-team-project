# 江苏 13 市招采消息看板

[在线打开看板](https://miraclemaker98.github.io/agent-team-project/) · [运行记录和手动运行](https://github.com/miraclemaker98/agent-team-project/actions/workflows/jiangsu-board.yml)

## 云端运行

采集优先在上海轻量服务器运行。Actions 通过 ZHH_BOARD_HOST、ZHH_BOARD_HOST_KEY 和 ZHH_BOARD_SSH 三个密钥连接专用账号，固定主机公钥。服务器只接收与已批准 SHA-256 摘要一致的程序包，采集结果返回 Actions 清洗、合并、发布和推送。业务凭证不发送到采集机。连接或采集失败时回退到 GitHub 托管环境，部分市站可能不可达。

更新 mainland.py 的 FILES 清单内任何文件后，先运行 `python dashboard/messages/mainland.py` 获取新摘要，在腾讯云核对并更新受限程序允许的摘要后再切换工作流版本。试用实例到期或更换时，应撤销旧专用密钥并重新核对新主机公钥。手动回退可移除 ZHH_BOARD_SSH。

GitHub Actions 按北京时间每天 08:00、12:00、15:00 排队运行，实际开始时间受 GitHub 调度影响。默认分支 main 的 `.github/workflows/jiangsu-board.yml` 固定引用 zhh 的采集代码提交。更新代码后需同步更新工作流中的 ref。board-state 分支保存公开公告、网页和飞书已推送的公告编号。Pages 只发布 index.html。

云端访问各市站的结果可能与境内访问不同。页面提示本次未取得公告的来源，保留过往数据。若所有来源失败，工作流报告失败并发布上一版。可在 Actions 查看具体失败步骤。无新增时不推送。个人微信仅由登录过 ClawBot 的本机处理。

Actions Secrets 使用 ZHH_BOARD_DB 和 ZHH_BOARD_FEISHU，分别保存专用入库配置和飞书机器人配置。请勿把凭证放入代码或公开数据。已迁移的 Windows 实例在 dashboard 下保留空标记文件 `.env.cloud-active`，以跳过本地飞书与数据库写入。回退时先停用云端工作流，再移除标记，并核对推送进度。

按城市、区县、发布日期、消息类别、金额和关键词检索公告。支持截止提醒、重点项目、原文追溯、浏览器本地关注和 CSV 导出。所有命令在仓库根目录执行，使用 Python 3.11 或更新版本。

## 快速预览

```sh
python -m pip install -r dashboard/requirements.txt
python -B dashboard/messages/assemble.py --snapshot
```

打开 `dashboard/snapshot.html`。预览读取仓库 `Background-information` 目录下的原始 HTML 快照，不依赖数据库或其他分支。快照数据只反映原文件覆盖时段，不包含近期采集和后续补录。预览中的截止时间缺失时会显示待核实。

## 重新采集

```sh
python -B dashboard/messages/refresh_board.py
```

该命令联网读取省采购网和 13 市公开栏目，在本地生成 `dashboard/index.html`。浏览器直接打开生成文件即可。网页不会自动刷新，需重新执行命令获取新批次。城市覆盖不完整时刷新会报错，旧页面保留。

如需合并 Supabase 历史公告，先在本地环境中提供项目地址 `SUPABASE_URL` 和公开访问配置 `SUPABASE_PUBLISHABLE_KEY`，再运行下列命令。只使用公开读取权限，无需数据库密码或管理员密钥。

```sh
python -B dashboard/messages/refresh_board.py --ads
```

本地已有采集结果时，可运行 `python -B dashboard/messages/assemble.py` 重新生成页面。添加 `--ads` 可复用本地历史视图缓存。采集缓存、可选补录、生成的 HTML 和访问配置不纳入版本管理。

## 数据口径

- 启用历史视图时只读取 Supabase 的 ads.v_dashboard_notices，按 notice_id 分页校验总数。保留来源、原链接和可用的金额依据。历史数据要求标题明确或已核对原文，未确认城市的省级数据不摊派。
- 13 市采集复用上级目录中的 collect.py、build.py、enrich.py、amounts.py 等，读取公开列表样本和部分详情。仅对已识别的市站栏目做增量核对。可选补录来源为 data/notices.json。省采购网读取市、县级首页公开栏目，按公告 ID 取正文，非全历史抓取。
- 正式采购计划和采购意向分开。省网披露的意向可在「采购计划」下选择「查看意向线索」。一个公告可能列多个意向项目，按公告计数。采购意向预算单列，预计月份早于发布月份时提示复核。招标计划不计入。
- 资格预审依据标题、原站正文或已核实公告 ID。排除预审结果、未入围、澄清、更正及中标等消息。资格后审不计为预审。标题为公开招标公告时按招标公告归类。
- 屏蔽同一链接、相同公告 ID 和同城同日同标题且关键字段无冲突的重复项。不同标段可能共用项目总投资，切勿跨公告汇总。单位冲突或极低且口径不清的限价保留原始依据待核。截止仅比较明确时间，未跟踪撤回和后续变更。
- 近 7 日和 30 日以最新收录发布日期为基准。每个栏目采样时间及覆盖范围不同，图表仅表示样本。


## 源码入口

- `messages/board.html` 为网页模板，数据占位符由构建脚本替换。
- `messages/assemble.py` 处理去重、金额核验、截止时间和页面生成。
- `messages/cities.py` 和 `messages/province.py` 分别处理市站和省采购网。
- `messages/sync.py` 读取可选的历史公告视图。
- `messages/snapshot.py` 从已有快照中提取结构化数据，不执行原网页脚本。

## Windows 每日定时采集

使用中国标准时间、Python 3.11 以上版本并安装 lxml。在仓库根目录用当前用户的 PowerShell 执行以下命令。

```powershell
.\dashboard\install_schedule.ps1 -Python (Get-Command python).Source
Get-ScheduledTaskInfo -TaskName JiangsuTenderBoard-zhh
```

每天北京时间 08:00、12:00、15:00 运行。可在安装命令后加 `-OutputFile "D:\看板\公告.html"`，将看板同步到已有目录中的指定 HTML 文件。该文件会被覆盖。请保留仓库和 Python 安装路径。

任务在当前用户登录期间运行，允许锁屏。采集时需要联网。错过触发时间后由 Windows 安排补跑，运行中不重复启动。单次最长 45 分钟，失败后每隔 10 分钟重试，最多两次。

每次在临时目录采集市站及江苏政府采购网，与本机 `dashboard/messages/feed.json` 合并去重。抓取或校验失败时保留旧版。成功后更新本机历史数据与 `dashboard/index.html`，已打开的页面需刷新。运行日志见 `dashboard/schedule.log`。配置入库后自动同步 Supabase。任务不向 GitHub 上传数据。

## Supabase 看板入库

定时任务调用 `messages/ingest.py`，通过 ads.zhh_sync 分批同步到 ads.zhh_notices。该表是独立看板副本，与历史视图存在重叠，不可直接相加。采购意向用 is_intent 单独标识。标段金额、工程总投资、预算均以元存储。payload 保存原始看板字段。

新环境需在已有 ads 架构并启用相应 Data API 的项目中部署一次。用 `secrets.token_hex(32)` 生成专用随机令牌，在本机将令牌文本的 SHA-256 十六进制摘要替换到 ingest.sql 的 TOKEN_SHA256 后再执行 SQL。将项目地址、公开 API key 和原始令牌保存在本机 `dashboard/.env.zhh`，JSON 字段分别为 url、key、token。此文件含敏感信息，请勿共享。已部署环境无需重建。

在 dashboard 下执行 `python messages/ingest.py --probe` 可检查连接。去掉 --probe 即可单独重同步本地记录。每批最多 150 条，按 ID 更新有变化的记录，URL 唯一，逐条比对 JSON。不删除云端记录。若中途断网，已提交批次保留，下一次成功运行会重传并校验全量。缺少配置时仅更新本地。

## 可选推送

在 dashboard 下执行 `python messages/notify.py preview` 可查看本地样例。用 `python messages/notify.py enable feishu` 设置飞书群机器人 Webhook 和可选签名密钥。个人微信需先安装 OpenClaw、登录 openclaw-weixin 插件并确认接收者 ID，再运行 `python messages/notify.py enable wechat`。将 enable 换成 disable 即可关闭对应渠道。设置和发送进度存放在用户目录 .jiangsu-board 下，请勿共享。默认关闭，启用后从当前记录开始计算新增。

手动试跑可执行 `Start-ScheduledTask -TaskName JiangsuTenderBoard-zhh`。如需更换路径或卸载，执行 `Unregister-ScheduledTask -TaskName JiangsuTenderBoard-zhh` 后按需重新安装。
