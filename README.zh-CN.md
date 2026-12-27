<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>在 Mac 菜单栏看编程订阅余额和 Agent 用量。</strong><br>
  <sub>预估额度能否撑到重置，按模型、项目和会话追查用量。</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag" alt="最新版本"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest">下载</a> · <a href="#start">快速开始</a> · <a href="#tools">支持的工具</a> · <a href="#mcp">MCP</a> · <a href="#privacy">隐私</a> · <a href="#build">构建</a><br>
  <a href="README.md">English</a> · <a href="README.ja.md">日本語</a> · <a href="README.zh-TW.md">繁體中文</a> · <strong>简体中文</strong>
</p>

Windows 和 Linux 用户请看 [Vibe Bar Desktop](https://github.com/AstroQore/vibe-bar-desktop)。各客户端的功能和发布进度有所不同。

![总览中的订阅额度、预测、成本和服务状态](docs/screenshots/popover-overview-light.png)

<a id="start"></a>

## 快速开始

1. 在运行 macOS 26 或更高版本的 Apple 芯片 Mac 上下载 [Release 压缩包](https://github.com/AstroQore/vibe-bar/releases/latest)。解压后将 **Vibe Bar.app** 移到“应用程序”并启动。
2. 点击菜单栏图标，在设置里先接入一家服务商。根据服务商提供的方式，使用已有的 CLI 登录、登录网页控制台或填写 API Key。导入失败时可查阅[浏览器权限说明](docs/browser-data-permissions.md)。
3. 在总览里查看下次重置时间。用编程工具发送一次请求，再到 **Workbench → Usage Stats** 查看处理请求的模型。即使工具没有本地请求记录，服务商仍可能返回订阅额度。

如果 Gatekeeper 拦截了临时签名版本，请先核对发布页上的 ZIP 校验值，确认来源可信后再到“系统设置 → 隐私与安全性”批准打开。

本文介绍 main 分支的功能，稳定版可能稍后才会提供部分更新。

**更新渠道**可在“设置 → 系统”中选择。Main 提供稳定版，Dev 同时接收预览版和稳定版。也可以手动点击“检查更新”。

## 额度能撑到下次重置吗？

打开服务商卡片，分别查看短周期和每周额度。预测会参考已完成的周期，以及你在一周内各个时段的使用习惯。还在学习时，先看服务商返回的余额和重置时间。积累足够数据后，若看到 Watch 或 At risk，建议在开始长任务前检查对应窗口。

开启额度提醒后，Mac 会在达到阈值时通知你。点数余额和额外用量单独显示。额度充足却请求失败时，也可以在这里查看服务状态。

![OpenAI 额度窗口和历史用量](docs/screenshots/popover-openai-light.png)

可以[自定义菜单栏](docs/menu-bar-studio.md)，只保留最关心的数字，也可以常驻迷你浮窗。在迷你浮窗设置中选择“自定义 → 打开 Studio”，即可[按网格或自由摆放文字和仪表](docs/mini-canvas.md)。桌面上的 [Dot. Quote/0 墨水屏组](docs/eink-screen-groups.md)也能显示选定指标。

![紧凑迷你浮窗](docs/screenshots/mini-compact-light.png)

## Token 用在哪了？

**Usage Stats** 按实际执行请求的工具统计。Claude Code 和 Cowork 可以共用订阅额度，用量记录仍然分开。筛选后可把请求明细导出为 CSV。按 API 价格估算的成本适合比较模型，实际费用以服务商账单为准。

![近 30 天的用量、工具分布和额度窗口](docs/screenshots/workbench-usage-light.png)

在 **Sessions** 搜索本地会话，查看工具调用、导出 Markdown，或将支持的会话转换成新的 Codex 或 Claude Code 会话。转换会保留原记录。

![搜索结果和会话正文](docs/screenshots/workbench-sessions-light.png)

在[资源库](docs/agent-library.md)查看哪些 Agent 使用了同一份技能、MCP 服务或指令文件。更改共享资源前可以先确认归属。如需自动分类会话和推荐项目，可在“设置 → 模型”里配置端点和允许发送的数据。

## 多台设备怎么统计？

- **多台 Mac** 加入同一工作区后，可加密同步用量、额度快照和近期会话元数据。共享会话正文需要单独开启。缺少原生用量 ID 的请求会按上报设备分别计数。详见[同步数据项](docs/device-sync-collections.md)和[资源库同步](docs/device-sync-library.md)。
- **设置第一台 Mac** 时选择“使用 Vibe Bar 的中转服务器”，用 GitHub 登录，Vibe Bar 会选最近的区域并建好同步组。之后的设备都用配对码加入，不需要账号。“使用自建中转服务器”保留原来的自建方式。详见 [Vibe Bar 中转服务器](docs/device-sync-official-relay.md)。*预览：*“使用 Vibe Bar 的中转服务器”背后的托管服务处于早期开放阶段，只为已获准的账号创建同步组；其他账号会看到暂未开放的提示，可以选择“使用自建中转服务器”。iPhone 应用尚未发布。
- **Linux 服务器** 可在使用 systemd 的主机上安装 [VibeBar Probe](https://github.com/AstroQore/vibebar-probe)，带 `join` 命令的探针版本可以用配对码作为只写设备加入同步组：只发送自己的用量，读不到任何内容。*预览：*目前还没有发布带这个命令的探针版本。旧版探针仍通过之前的远端功能转发加密用量，需要在机器列表中逐台开启“计入总量”。[安装指南](https://vibebar.aqor.io/docs/guide/remote-probes)

![两台离线设备和计入总量开关](docs/screenshots/popover-machines-light.png)

<a id="mcp"></a>

## 连接 Agent

在设置中开启 MCP，保持 Vibe Bar 运行。Claude Code 用户可运行下面的命令，其他客户端可参考[配置指南](docs/agent-setup/prompt.md)。

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

试着问“这周哪个模型用了最多 Token？”stdio 桥接程序连接本机 Unix 套接字。会话搜索可能返回私人文本，请只接入可信客户端。额度刷新、技能安装和记忆写入各有独立开关。

要让多个 Agent 共用上下文，可在 **Workbench → Memory** 绑定 Obsidian Vault。先用 `memory.context` 取上下文，再用 `memory.search` 搜索、用 `memory.read` 打开笔记。需要 Agent 更新笔记时再开启记忆写入。[记忆引擎说明](docs/memory-engine.md)

<a id="tools"></a>

## Vibe Bar 会读取什么

| 页面 | 配额与状态 | 成本与活动 |
| --- | --- | --- |
| ChatGPT Agentic（Codex） | Codex 订阅窗口、Spark、点数余额、限额重置券及 OpenAI 状态 | `~/.codex/sessions/**/*.jsonl` |
| Claude Code / Cowork | 5 Hours、Weekly、按模型的周窗口、Anthropic 状态 | `~/.claude/projects/**/*.jsonl`，以及 Claude.app 的 Cowork transcript |
| Gemini + AntiGravity | Gemini Web 配额、本地 AntiGravity Language Server 配额 | 本地 Gemini / AntiGravity 用量记录 |
| Grok + Grok Build | Grok 配额、Grok Build Models 与 Other Models、Grok Bot 周配额、SpaceXSI + Grok Build 状态 | 本地 Grok 记录、Cursor 账户用量事件；Cursor 会话来自 `~/.cursor/chats` 与 `~/.cursor/projects/*/agent-transcripts` 下的 agent transcript；Grok Bot 会话只读 |
| Devin | Cognition 的 Daily 与 Weekly 窗口，来自 `devin` CLI 的套餐缓存；Devin 状态 | `~/.local/share/devin/cli/sessions.db`（CLI 与 Devin 桌面 app 共用），按模型计价 |
| Mistral Vibe | Mistral AI 的 Monthly 窗口，来自 console.mistral.ai 的浏览器会话；Mistral 状态 | `~/.vibe/logs/session/*/meta.json`，按 Mistral API 单价折算；Vibe 3.1 的统一存储（`~/.vibe/logs/session/unified/`）作为只读会话 |
| Muse Code | Meta AI 的 5 Hours 与 Weekly 窗口，macOS 允许后读取 `muse` CLI 的登录信息；Meta Model API 状态 | `~/.local/share/muse/sessions/**/session.jsonl` —— token 用量，成本按 Meta API 单价折算（订阅本身不按 token 计费） |
| Muse | Meta AI 的 Weekly 窗口与套餐，来自 muse.ai 的浏览器会话，调用网页自身的订阅请求（其随部署变化的 id 从 muse.ai 的公开脚本中自动发现并缓存）；没有公开状态页 | Muse.app 缓存的主聊天（`~/Library/Caches/ConversationCache/hatch-*.json`），作为只读会话 —— 不含模型与 token 数，因此没有成本 |
| DeepSeek Harness、OpenCode、WorkBuddy、CodeBuddy Code | 不跟踪额度 | 从本地回复读取 Token，有匹配价格时估算成本。WorkBuddy 和 CodeBuddy 的统计仍待更多实测。 |
| Misc Providers | 各服务商自己的 Coding/Token Plan 接口 | 除非 Adapter 能取得本地用量，否则仅显示额度 |

概览和服务商详情页分开显示 Codex 点数余额与限额重置次数。Claude 按接口返回情况显示
Cloud 赠送额度、Duet 每周赠送额度及其 24 小时上限，以及每月额外用量。
使用 Claude 网页登录时，Vibe Bar 还会从同一组织的 `/prepaid/credits` 读取美元预付余额：
余额为空时显示 0；读取失败时保留上次的余额，并注明更新时间和失败原因。
隐私模式会隐藏这些金额和点数。

服务商的接口随时可能变化。Vibe Bar 会明确显示刷新错误，保留上一次成功的快照，
绝不把陈旧数据伪装成一次成功更新。

## 更多 Coding Plan

Misc 页面保留各服务商原本的额度语义，同时统一成容易扫读的卡片。现有集成包括
Copilot、OpenCode Go、Ollama Cloud、OpenRouter、DeepSeek、Kilo、Kiro、智谱 GLM、小米 MiMo、
Kimi、MiniMax、讯飞星火、阿里百炼、火山引擎 Coding/Agent Plan、腾讯混元、百度千帆
和 Warp。在应用自带的 WebView 里登录、导入浏览器 Cookie，或者粘贴一个 Key——
服务商控制台提供什么就用什么。

在 **设置 → 其他厂商** 中启用需要的套餐。

- **OpenCode Go** 在已订阅的工作区进入 [Console](https://opencode.ai/console) → API → API keys，使用个人密钥。实测 Models Read 和 Usage Read 权限即可。默认卡片也可读取 `OPENCODE_API_KEY`。密钥被拒和未开通订阅会分别提示。
- **Vercel Token Pass** 使用已订阅团队的 [AI Gateway 密钥](https://vercel.com/~/ai-gateway/api-keys)，支持限定为 Token Pass 的密钥。应用只向[额度接口](https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api)查询，显示月度额度和适用的 5 小时窗口。Plus 没有 5 小时限制，普通 Gateway 余额单独计算。
- **小米 MiMo** 在[套餐管理页](https://mimo.mi.com/platform/console/plan-manage)登录后导入当前会话。旧域名的 Cookie 无法用于新控制台。
- **Ollama** 在[用量页](https://ollama.com/settings)登录。周额度耗尽时，卡片会显示服务商给出的恢复时间。

![Ollama、智谱 GLM、Kimi 和 MiniMax 的套餐窗口](docs/screenshots/popover-misc-light.png)

## 关于截图

截图于 2026 年 12 月 20 日使用正式构建的 **演示模式** 拍摄。应用读取由 [`Scripts/demo_home.py`](Scripts/demo_home.py) 生成的独立主目录。额度、
预测、成本和账本的数字是一位维护者的真实用量，原样复制；所有会指向某个人的东西
——账号 ID、机器名、路径、会话、Cookie、Keychain 条目——都被替换或重新编造，
所有会离开那个目录的刷新都被关掉。Agent 会话和 Skill 是专为截图写的。
[`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh)
在两种外观下逐个打开每个界面，在纯色背景上抓图；`DemoMode.swift` 是那个开关。

<a id="privacy"></a>

## 隐私与本地数据

Vibe Bar 没有遥测管线，也没有托管的明文分析后端。本地与远端 Probe 的用量分析都
留在这台 Mac 上；可选的托管账号/控制服务只保存 Workspace、纳管、Relay 目录与审计
元数据。衍生数据保存在：

```text
~/.vibebar/
├── settings.json
├── quotas/
├── cost_snapshots/
├── scan_cache/
├── scan-cache-*.seen
├── pricing_sources/
├── pricing_cache.json
├── quota_limits.json
├── service_status.json
├── usage_events.sqlite3
├── session_index.sqlite3
├── remote_core.json
├── remote_usage.sqlite3
├── sync/               （设备同步）
├── cost_history.json
├── eink_state.json
├── memory/             （每个已绑定 Vault 的索引、命中计数与状态）
├── model_usage.json
├── session_insights.json
├── quota_alert_state.json
└── mcp.sock            （仅在应用运行时存在，权限 0600）
```

- OAuth 刷新可能更新 Codex 和 Grok 的凭据文件。扫描保留会话原文。主动转换会创建新会话。删除优先使用废纸篓，永久删除前会再次确认。导出文件写到你选择的位置。
- Skills 管理器只写 `~/.agents/skills/`、六个受管 harness 的 skills 根目录，以及
  Codex/Claude/Gemini/Grok/Muse Code/Mistral Vibe 用户配置里明确的 Skill 启停字段；每次配置 patch 都先备份到
  `~/.vibebar/skill_backups/`。
- **Grok Build 桌面用量**从你在「设置 → SpaceXSI」确认 Cursor 的 `stop` 命令后开始记录。
  本地收件表入账后清理，只保留已完成回合的用量、模型、回合和会话标识、时间与状态等元数据，
  丢弃消息正文和工作区路径。未知模型只统计 token。关闭开关或停用 SpaceXSI 时，
  Vibe Bar 先将已核实的回合入账，再从 `~/.cursor/hooks.json` 撤销唯一匹配的条目。遇到重复条目会提示并保留原样。
  Cursor IDE 和 CLI 也会执行命令，其事件会被忽略。安装用户钩子后，Grok Build 会在更多文件夹要求信任。
  待核对的事件最多重试七天，收件表满时设置页会提示截断。
  费用隐私模式会停止采集并清空收件表。CLI 继续读取 `usage.json`，桌面端历史回合暂不补录。
- 资源库只修改选定的原生 MCP 配置条目、全局指令文件或自己创建的链接，以及它在
  Agent 目录里创建或经你认领的子 Agent / 斜杠命令文件（你改过的文件不再碰）、经你确认
  完整命令后写入的 hook 条目，以及它自己在指令文件中的标记块，保留无关
  字段，并将仅当前用户可读的备份放在 `~/.vibebar/agent_library/`。读取清单不写入
  配置，也不启动 MCP 服务器；外链技能的源目录继续由原工具管理。
- 共享记忆只读取你绑定的那个 Obsidian Vault（以及 Obsidian 的 Vault 列表，用于
  让你选择）。它只写入这个 Vault：`notes/` 下的新笔记、工具调用点名的笔记的
  front matter 字段、hub 的受管块、`_system/BRIEF.md` 与各隔离域自己的
  `_BRIEF.md`、`_system/memory.json`，以及初始化空 Vault 时的视图文件——从不碰
  `.obsidian/` 或任何点目录，从不经过符号链接；Agent 的写入只在你允许时发生。笔记
  正文从不写入日志。
- Vibe Bar 自己的 Cookie 与服务商密钥保存在一个带版本的 Keychain Vault 里，而不是
  每个密钥一条、各自弹窗的 Keychain 条目。
- 填入密钥并开启墨水屏推送后，所选指标会发往设备服务。面板没有本地接口，所以每一张渲染好的幻灯片都会带着你的 Dot. API Key
  发到 `dot.mindreset.tech`，由那边画到设备上。Key 存在 Keychain Vault 里；
  `eink_state.json` 只保存上次画了什么的摘要和面板上次报告的状态。
- 模型调用（设置 › 模型）默认关闭：只有在你打开开关、添加端点、为用途选择端点并
  允许某类数据（仅元数据、记忆笔记、会话摘录，每类默认都关闭）之后才会发送内容。
  此时请求只携带功能放进去的文字，只发到你填写的 Base URL（`https`，或仅限本机回环
  地址的 `http`），不跟随重定向、不带 Cookie，并附带 Keychain Vault 中该端点的密钥。
  隐私模式和演示模式下一律不发送。请求与响应正文不落盘、不进日志；
  `model_usage.json` 只记录当日请求数、token 数和最近一次错误的类别。**测试连接**只
  发送一句固定文字。会话智能各项功能各有开关（默认关闭）与每日请求上限，只会发送：
  会话状态用的 agent 最后一条消息结尾（最多 600 字符，密钥与邮箱已遮蔽）——会话摘录；
  工作类别用的标题、项目文件夹名、分支名与操作计数，Skill 诊断用的 Skill 名称与描述，
  项目归属用的会话标题与其使用过的路径（主目录写作 `~`）——仅元数据；记忆引擎用的
  笔记文本——记忆笔记。`session_insights.json` 只保存计数、判断结果和你接受或忽略的
  建议，从不保存发送过的内容。
- 设备同步默认关闭。加入工作区后，本机会把端到端加密的设备状态、用量、额度快照和
  近期会话索引发到工作区 Relay。额度记录只使用工作区内的账号哈希。排除目录会隐藏
  用量记录的项目字段，并省略该目录的整条会话。会话正文共享和预推送均需单独开启。
  余额、赠金、花费、重置券和按金额计的额度是额度同步里另一项单独的选择，同意之前不会同步；
  关闭后本机立即发布一份不含金额的记录，同步暂停期间也会执行。
  共享的是脱敏文本和简短的工具摘要，最多保留 90 天。服务商凭据、恢复密钥和原始日志
  留在本机。技能、全局指令的共享段落和允许同步的显示设置可分别开启，
  新收到的技能须经确认才会安装。Relay 可见传输元数据，并用设备的工作区凭据进行认证。用量明细最多保留
  400 天，缺少原生用量 ID 的请求逐设备计数。隐私模式和演示模式会暂停设备同步。
  如果中转服务器的运营方暂停了同步组，所有数据都留在你的设备上，恢复后会自动继续同步。
- 在 Vibe Bar 中转服务器上创建第一个同步组需要你主动选择：在你选择这条路径并点击
  “用 GitHub 登录”之前，不会向控制台（`vibebar.aqor.io`，或你在“使用其他控制台”里
  填写的地址）发送任何请求。登录在系统网页面板中完成，控制台会给这台 Mac 发一个它自己的
  登录 token，存进 Keychain Vault；Vibe Bar 拿不到你的 GitHub token。创建同步组时只发送
  这个 token、本机的两把公钥、所选区域和一个随机请求 ID，不发送任何用量、私钥或恢复密钥；
  之后设备和中转服务器之间照常端到端加密。选择区域时会向每个可选中转服务器的 `/health`
  发三次请求测延迟。“退出登录”会注销并删除这个 token；隐私模式下只在本机删除，不联系控制台。
- Vibe Bar 其余的外发都很窄，而且每一项都由你自己发起：Skills 搜索会把你的查询
  发给 `skills.sh`；检查更新（或默认关闭的每日检查）会向 `api.github.com` 和
  `github.com` 询问已安装技能来源仓库所在的 commit，只下载有变化的仓库归档，
  请求里只有仓库名和分支；纳管一台远端机器会提交它的名字和公钥；远端同步会向 Relay 提交
  确认游标，而 Relay 读不到它转发的内容。配额刷新则是把你自己配置的凭据发给对应
  的服务商，除此之外没有别的。
- 额度提醒是可选的系统通知，默认关闭；由本机 macOS 显示，不发往任何地方。通知只写
  服务商、窗口和数字——不含邮箱、账号 ID 或 token——Privacy Mode 下不含金额。
  `quota_alert_state.json` 记录哪些提醒已经发过。
- 为某个服务商填写允许的出口地区后，Vibe Bar 每次刷新前会先向该服务商自己的网站
  查询它看到的国家或地区，请求不带任何凭据；只有在列表内才会刷新。地区只保存在内存中，
  不保留 IP 地址。Google 等不提供该信息的服务商无法验证，照常刷新。默认关闭。
- Privacy Mode 会清除衍生的成本数据，并在开启期间不把成本历史落盘。保留期可配置，
  Cost Data 也可以手动清除。

为支持浏览器导入和本地 AntiGravity 探测，Vibe Bar 未启用 App Sandbox。文件访问范围见[项目指南](AGENTS.md)。

<a id="cost-data-recovery"></a>

### 恢复本地花费数据

`scan_cache/` 同级的 `scan-cache-*.seen` 标记记录哪些工具曾建立过扫描缓存。
如果只删除缓存目录，保留这些标记，Vibe Bar 会进入有损恢复状态，暂停受影响工具
的历史花费修正。若用于核对聊天记录与遥测数据的覆盖记录也已丢失，Gemini CLI
的用量更新会暂停。

备份或还原时，请先退出 Vibe Bar，再一起处理 `scan_cache/` 与配套标记。
如需从头重建，使用「设置 → 花费数据 → 清除花费数据」，再点「重新扫描花费日志」。
这会清除本机的衍生花费历史，只有仍留在来源日志中的用量可以重建。

<a id="build"></a>

## 从源码构建

应用界面位于 VibeBarApp，统计和存储逻辑位于 VibeBarCore。会话解析与本地 MCP 传输来自 [agent-session-kit](https://github.com/AstroQore/agent-session-kit)。可在“设置 → 系统 → 组件”查看随应用编译的版本。

需要 macOS 26+、Xcode 26 和 Swift 6.2+。

```bash
git clone https://github.com/AstroQore/vibe-bar.git
cd vibe-bar
swift test
./Scripts/build_app.sh release
open ".build/Vibe Bar.app"
```

Swift Package 包含 `VibeBar` 可执行目标和可测试的 `VibeBarCore` 库。打包脚本会
生成 `.build/Vibe Bar.app`、复制资源与 Sparkle Framework，并对 Bundle 做
ad-hoc 签名。

## 参与贡献

Mac 应用采用日历版本号 `YY.MMDD.R`，按上海时间（UTC+8）计日。Main 和 Dev 共用每天从 1 开始的序号，只计已发布的版本。例如先发布 `v26.1226.1-dev.129`，当天再发 Main 就是 `v26.1226.2`。Sparkle 用持续递增的整数构建号判断更新。共享库沿用 SemVer。详见[发版说明](RELEASING.md)。

- [CONTRIBUTING.md](CONTRIBUTING.md) —— 面向人类贡献者的精简说明。
- [AGENTS.md](AGENTS.md) —— 面向 Coding Agent 的完整仓库规范。
- [AGENT-PR.md](AGENT-PR.md) —— 建分支、校验、推送并创建 PR。
- [AGENT-DEPLOY.md](AGENT-DEPLOY.md) —— 构建、打包、验证，以及可选的本机安装。
- [SECURITY.md](SECURITY.md) —— 在不暴露 Secret 的前提下报告安全问题。

Provider API 和配额协议变化很快，欢迎提交聚焦的 Adapter、Fixture 与界面优化。

## 致谢

Vibe Bar 是一个独立项目，也得益于 Coding Agent 开源社区分享的工作：

- [CodexBar](https://github.com/steipete/CodexBar) 是 macOS 菜单栏配额体验的
  主要技术参考。部分浏览器 Cookie 与 Keychain 工具、Provider 行为，以及
  AntiGravity 本地探测流程，是在参考其实现后移植、简化或重新实现的。
- [CC Switch](https://github.com/farion1231/cc-switch) 为统一 Skills 工作流
  提供了参考，也是 Vibe Bar 识别现有跨 Agent Skill 布局时的互操作对象。
  它的用量统计页（带每请求速度与首字时延的请求日志、按供应商 / 模型的
  拆分）是 Workbench 用量页对标的参照。
- [Magpie](https://github.com/yetone/magpie) 是 Workbench 在配额之外许多
  部分的参考：会话阅读页与跨 Agent 的会话互转；资源库的资源模型（来源、
  分配给哪些 Agent、每次改动的归属，包括 Hooks、受管指令块，以及 Agent
  自带内容的只读清单）；写配置前遵守 Agent 自己的配置锁、为每个状态文件
  保留一份上次可用副本的做法；MCP 会话工具以文本为主的输出形态；通过 MCP
  向 Agent 提供共享记忆的思路；以及用量页的信息布局。见
  [docs/agent-library.md](docs/agent-library.md) 与
  [docs/memory-engine.md](docs/memory-engine.md)。Vibe Bar 以原生方式重新
  实现了这些能力，并在必要处有所不同：记忆存放在用户绑定的 Obsidian
  vault 里，也不经过任何中继转发。
- [CodexBar 兼容性说明](docs/CODEXBAR-COMPATIBILITY.md) 记录了 provider 迁移边界、
  只读 bridge，以及它的 CLI 到底负责什么。
- [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) 及其生态帮助我们
  理解多 Provider CLI 账号与配额工作流。Vibe Bar 不内置、不启动，也不依赖
  CLIProxyAPI 运行。
- [ccusage](https://github.com/ccusage/ccusage) 为本地 Session 成本解析与定价语义
  提供了参考。
- [LiteLLM](https://github.com/BerriAI/litellm)、
  [models.dev](https://github.com/anomalyco/models.dev) 与
  [Portkey Models](https://github.com/Portkey-AI/models) 持续维护 Vibe Bar
  用于成本归集的公开模型价格目录；
  [AstroQore VibeBar Model Pricing](https://github.com/AstroQore/vibebar-model-pricing)
  维护少量 Vibe Bar 专用补充条目，以及优先于公开目录、用于纠正错误价格的少数条目。

Vibe Bar 还直接使用
[SweetCookieKit](https://github.com/steipete/SweetCookieKit) 读取本地浏览器 Cookie，
并使用 [Sparkle](https://github.com/sparkle-project/Sparkle) 实现带签名的应用更新。
具体关系与许可证信息见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)；适用的完整许可证文本位于
[Resources/ThirdPartyLicenses](Resources/ThirdPartyLicenses)，并会随打包后的
App Bundle 一并提供。上述项目均与 Vibe Bar 相互独立；本致谢不表示存在隶属、
背书或其他官方关系。

## 许可证

Vibe Bar 采用
[GNU Affero General Public License v3.0 only](LICENSE) 许可。

同步内核 [`Sources/VibeBarSyncKit`](Sources/VibeBarSyncKit) 是唯一的例外：该目录按
[Apache License 2.0](Sources/VibeBarSyncKit/LICENSE) 许可，便于其他客户端共用协议层。
向该目录提交的贡献按 Apache-2.0 许可，其余位置的贡献按 AGPL-3.0 许可。

## Star 历史

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star History Chart">
  </a>
</p>
