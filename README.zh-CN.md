<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>给整天运行编程 Agent 的人准备的本地 AI 容量控制面。</strong><br>
  <sub>提前知道每份订阅能不能撑到重置，以及会有多少付费容量用不完。</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag&sort=semver" alt="最新版本"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><strong>下载</strong></a>
  · <a href="#vibe-bar-的不同之处">为什么是 Vibe Bar</a>
  · <a href="#从源码构建">从源码构建</a>
  · <a href="#agent-接入mcp">Agent 接入（MCP）</a>
  · <a href="#致谢">致谢</a>
  · <a href="README.md">English</a>
</p>

Vibe Bar 是一款面向订阅制编程 Agent 的原生 macOS 菜单栏应用。它把服务商报告的
quota，和你 Mac 上已经存在的证据连起来：逐请求 Token 与成本、已完成的重置周期、
本地会话、模型、工作时段，以及远端机器活动。

Quota Monitor 告诉你还剩多少；Token Dashboard 告诉你发生了什么；Session Browser
帮你找到旧会话。Vibe Bar 保留了这整条链，所以同一份本地数据既能规划下一次运行，
也能解释上一次消耗，还能把当时的上下文找回来。

## Vibe Bar 的不同之处

| 你真正想问的 | Vibe Bar 连起来的答案 |
| --- | --- |
| **这份额度能撑过当前重置窗口吗？** | 个性化预测综合服务商 quota 观测、近期消耗、已完成重置周期和你真实的星期/小时工作模式，给出 `Learning`、`Enough`、`Watch`、`At risk` 或 `Surplus`，并带置信区间，不制造虚假的精确。 |
| **到底是谁消耗了它？** | 订阅容量与执行入口是两条独立轴：Claude Code 和 Claude Cowork 可以共用同一份 Claude quota，但逐请求账本仍把 Token 与成本归给真正发出请求的 harness。 |
| **这些工作后来去了哪里？** | Workbench 并列提供按 harness、模型、Token 与成本拆分的逐请求账本，以及独立的全文会话索引；后者可以打开 transcript，并把选中的会话交还给原本的 CLI。 |
| **我的 Agent 能直接使用这些信息吗？** | 同一份 quota、预测、用量、成本、会话、状态和价格数据通过带类型约束的 MCP 服务提供，走本地 Unix socket——不开 TCP 端口，也不投射凭据。 |

远端 Linux Probe 也能加入同一套成本与活动模型，不需要开放入站端口；事实在经过
Relay 之前就已经加密给这台 Mac。

菜单栏之下还有一个 Workbench：覆盖所有 harness 的逐请求用量账本、可全文搜索并
一键恢复的本地 Agent 会话索引，以及一个把同一份 Skill 库对账到八个 Agent CLI 的
Skills 管理器。所有这些都只读取你 Mac 上已有的文件；还有一个 MCP 服务，让你的
Agent 也能来问同样的问题。

![Overview：顶部是成本与服务状态，下方每个服务商一张额度卡，每条进度条都带着自己的预测](docs/screenshots/popover-overview-light.png)

<details>
<summary>深色外观下的同一个 Overview</summary>

![深色外观下的 Overview](docs/screenshots/popover-overview.png)

</details>

## 是预测，不是百分比

每条额度进度条都带着一个判断——`Learning`、`Enough`、`Watch`、`At risk` 或
`Surplus`——以及预计用完时间和预测的置信度。消耗速度只从服务商的 quota 观测里
推断；Token 历史只负责描述你通常在什么时间工作，绝不会编造 Token 到 quota 的
换算。近期斜率、可比较的已完成周期和工作时段模式共同参与预测，观测覆盖率与新鲜度
则决定它最多能有多自信。

每次刷新时真正展示过的预测也会被保留下来。服务商页面因此可以比较「当时预测了
什么」和「后来实际发生了什么」，而不是拿今天已经知道的结果重新计算历史。页面还会
展示按周期一根柱的重置历史、对照纯时间 Pace 线的消耗曲线，以及本地成本、模型排行、
年度活动和工作时段分布；四个核心服务商共用同一套版式。

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/popover-openai-light.png" alt="OpenAI 页面：ChatGPT 与 Codex Spark 额度、重置历史与消耗曲线，右侧是成本、模型与活动"><br><sub><strong>OpenAI</strong> —— ChatGPT 与 GPT-5.3 Codex Spark 窗口、重置历史、额度历史、成本、模型排行和一整年的活动。</sub></td>
    <td width="50%"><img src="docs/screenshots/popover-anthropic-light.png" alt="Anthropic 页面：5 Hours、Weekly 与 Fable 窗口及各自的预测"><br><sub><strong>Anthropic</strong> —— 5 Hours、Weekly 和按模型的周窗口，各有各的预测与周期历史。</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/popover-google-light.png" alt="Google AI 页面：Gemini Web 与 AntiGravity 额度"><br><sub><strong>Google AI</strong> —— Gemini Web 额度，以及 AntiGravity Language Server 下 Gemini 与 Claude/GPT 模型的额度，并排展示。</sub></td>
    <td width="50%"><img src="docs/screenshots/popover-spacexai-light.png" alt="SpaceXAI 页面：Grok、Cursor 与 Grok Bot 额度"><br><sub><strong>SpaceXAI</strong> —— Grok Build、Cursor 与 Grok Bot 额度，Cursor 的账户用量并入成本侧。</sub></td>
  </tr>
</table>

判断的可靠性取决于历史：新接入的服务商在积累到足够的重置周期之前会一直显示
`Learning`；预测不会假装拥有它并不具备的置信度。

Claude 和 Codex 的 5 小时与周窗口从你的第一次请求才开始计时。窗口尚未开始时，卡片
显示 **未开始 · 首次使用后开始计时**，不会为一个没在运行的窗口画倒计时或预测。对于
能确定本机用量归属的额度池——Codex、Claude 及其按模型的周额度、AntiGravity 的两个
额度池——额度行还可以显示**整个窗口**大约值多少 token 和按 API 列表价折算的美元。它只
统计本机记录的用量，所以是下限：网页端、桌面应用、云端任务和其他电脑也在消耗同一个
窗口，这里看不到。

**可选的额度提醒。** 在「设置 › 额度提醒」中打开后，macOS 通知会在以下情况提醒你：
窗口用量达到阈值（默认 80% 和 95%）、周窗口即将重置但仍有大量剩余、重置券即将过期，
以及（按需开启）余额偏低。每个窗口周期只提醒一次；刷新失败时保留的旧数据不会触发
提醒；只有在你打开开关时才会请求通知权限。

## 迷你浮窗

把所有有效额度做成仪表盘，悬在工作之上——第二块屏幕、全屏终端旁边、任何你放它
的地方。迷你浮窗可以开任意多个，每个有自己的显示模式、字段选择和拖拽排列的顺序。
在浮窗上双击可循环七种模式：环形仪表、紧凑竖条、逐桶列表、单行 Strip、瓷片网格、
单厂商 Focus 大环，以及未来七天的额度重置时间轴。服务商在本构建之后新增的额度桶
会在运行时被发现、直接进入字段选择器，无需更新应用。表面是 Liquid Glass，会随
背后的内容变化。

![Regular 迷你浮窗：每个额度窗口一个仪表盘，按服务商分组](docs/screenshots/mini-regular-light.png)

![Compact 迷你浮窗：同样的额度，换成细长的竖条](docs/screenshots/mini-compact-light.png)

<details>
<summary>深色外观下的 Regular 迷你浮窗</summary>

![深色外观下的 Regular 迷你浮窗](docs/screenshots/mini-regular.png)

</details>

## 更多 Coding Plan

Misc 页面保留各服务商原本的额度语义，同时统一成容易扫读的卡片。现有集成包括
Copilot、OpenCode Go、Ollama Cloud、OpenRouter、Kilo、Kiro、智谱 GLM、小米 MiMo、
Kimi、MiniMax、讯飞星火、阿里百炼、火山引擎 Coding/Agent Plan、腾讯混元、百度千帆
和 Warp。在应用自带的 WebView 里登录、导入浏览器 Cookie，或者粘贴一个 Key——
服务商控制台提供什么就用什么。

在 **设置 → 其他厂商 → OpenCode Go** 中粘贴 Go 订阅所在工作区的 API Key。
默认卡片也可以读取应用环境中的 `OPENCODE_API_KEY`。

![Misc 页面：OpenCode Go、Ollama、智谱 GLM 与 MiniMax 的套餐窗口](docs/screenshots/popover-misc-light.png)

## Workbench

Popover 是用来扫一眼的。Workbench 是一扇你会一直开着的窗口。
它还刻意把两个问题分开：**哪份订阅拥有这条 quota**，以及**哪个 harness 发出了
请求**。因此共享的计费池仍然容易理解，又不会把 Claude Code、Claude Cowork、
Codex、ChatGPT Work 和其他客户端压成一个误导性的总数。

### Usage Stats

覆盖这台 Mac 上所有 harness 的逐请求账本——Claude Code、Claude Cowork、Codex、
ChatGPT Work、Cursor、Grok Build、AntiGravity、Gemini CLI——真实的 Token 数拆成
输入、输出、缓存写入和缓存读取，用和 Popover 同一份价格目录计价。按 harness、
模型和时间范围过滤；拖动导航条聚焦图表，同时看到 Token Flow、Harness、Provider、
Project、Model 五张分布环形图；表格仍保持完整窗口，并增加项目排行。

![Usage Stats：30 天逐日 Token、harness 构成，以及下方的分期表](docs/screenshots/workbench-usage-light.png)

<details>
<summary>深色外观下的 Usage Stats</summary>

![深色外观下的 Usage Stats](docs/screenshots/workbench-usage.png)

</details>

### Sessions

每一个本地 Agent 会话都被建入索引，可对提示词、回复和工具调用做全文搜索，按项目
分组，按公司、harness 或时间过滤。打开一条，transcript 就在旁边，带查找栏和分页
控制，面对上万行的 transcript 依然流畅；**Open** 把会话交还给它自己的 CLI
（`claude --resume`、`codex resume`、`grok --resume`、`agy --conversation`、`opencode --session`）。
覆盖 Codex、ChatGPT Work、Claude Code、Claude Cowork、Gemini CLI、AntiGravity、
Grok Build、Cursor、Grok Bot、Muse Code、Muse、Devin、Mistral Vibe、DeepSeek
Harness、OpenCode、WorkBuddy 与 CodeBuddy Code；子 agent 会话折叠在发起它的会话下。

harness 在项目之外开启的会话——Codex 放在「Folder for chats outside projects」里的
对话、Claude Desktop 的 scratch workspace、AntiGravity 的「Outside of Project」
对话——归入「项目外」分组，依据的是各 harness 自己的设置，而不是按文件夹名猜测。
点开全文搜索的命中项，会话会停在命中的那条消息上，做出标记并高亮搜索词；查找栏
可以在本会话的其它匹配之间跳转。会话「更多」菜单里的 **导出 Markdown…** 会把它
（完整对话含工具调用，或仅消息；可选包含思考摘要）保存到你选定的文件，
**复制为 Markdown** 则把同样的文本放进剪贴板。

![Sessions：左侧是会话列表，右侧是一条带工具调用的 transcript](docs/screenshots/workbench-sessions-light.png)

<details>
<summary>深色外观下的 Sessions</summary>

![深色外观下的 Sessions](docs/screenshots/workbench-sessions.png)

</details>

从这里删除会话，是 Vibe Bar 对 harness 会话文件做的唯一一种改动，而且只在你明确
要求时发生——见[隐私与本地数据](#隐私与本地数据)。

**会话智能**（设置 › 模型，每项开关默认关闭）在列表上方加一条工具栏：状态筛选与
「等我处理」分组（等我回复、等我批准、进行中、已结束、出错——依据每个会话的结构判断，
可选在一轮结束时发通知）、**工作类别**（按新功能、修 bug、重构、调研/阅读、运维/发布、
写作/文档、其他汇总费用与 token），以及**项目归属**（为项目外会话建议所属项目，可接受
或忽略——接受后只在 Vibe Bar 内重新分组）。每项功能都先在本机用规则判断；只有模型
调用已开启并允许该功能的数据类别时，才就规则无法判断的情况询问决策模型，模型拿不准的
结果显示为「不确定」。

### Skills

一份共享库放在 `~/.agents/skills/`，对账 Codex、Claude Code、Gemini CLI、
AntiGravity、Grok Build、Cursor 和 Muse Code。每一行会把 harness 的真实有效状态和 Vibe Bar
管理的软链/副本分开：原生配置禁用显示暂停标记；被其它兼容目录继续暴露的 Skill
显示链环，而不会假装成“已关闭”。右键 harness 圆点可以选择原生启停或移除投影。
从 ZIP 安装、认领某个 CLI 已有的 Skill、从仓库发现更多，替换前先备份。
**检查更新**会向 GitHub 询问技能来源仓库是否有变化；更新永远要你点击确认，本地改过的
技能只有在你明确选择「仍然更新」后才会被替换，且替换前先备份你的副本。

Workbench 的**资源库**也会显示其他工具放入共享目录的技能，包括指向仓库的链接，
并展示来源和可读取它的 Agent。**MCP 服务器**页可编辑原生配置并共享到选定的
Agent；**AGENTS.md** 页可查看、编辑共享指令源及其链接；**Agents & commands** 页把
子 Agent 与斜杠命令只存一份、写入选定 Agent 自己的目录；hooks 也这样共享，但每次
都要先确认展示给每个 Agent 的完整命令。指令文件里可以放一段由 Vibe Bar 管理的
标记块，其余内容仍归你；各 Agent 通过自带插件加载的技能与 MCP 服务器只读列出。
修改前检查文件版本和
管理权，并保留本地备份。支持范围见[资源库说明](docs/agent-library.md)。

打开 **Skill 诊断**（设置 › 模型）后，Skills 页会多一个只读分区：最近 30 天从未被触发
的 Skill、描述互相重叠容易选错的 Skill、描述过长或没写何时使用的 Skill，以及经常
被触发后会话随即结束的 Skill。它不会改动任何 Skill。

![Skills：每个 Skill 一行，每个 harness 一个开关，以及安装、导入和发现操作](docs/screenshots/workbench-skills-light.png)

<details>
<summary>深色外观下的 Skills</summary>

![深色外观下的 Skills](docs/screenshots/workbench-skills.png)

</details>

## 不打扰工作的设置

所有设置都在一个左右分栏的窗口里。有三页值得放一张图：

**Layout** 编排 Popover 每一页的卡片——显示哪些卡、放哪一列、什么顺序——有显式
Visibility 菜单、每张卡的眼睛开关、预设和实时预览，所以 Overview 可以只剩你真正
盯着的那几块。

![Layout 编辑器：Overview 页的三段卡片，右侧是预览](docs/screenshots/settings-layout-light.png)

<details>
<summary>深色外观下的 Layout 编辑器</summary>

![深色外观下的 Layout 编辑器](docs/screenshots/settings-layout.png)

</details>

**Menu Bar** 决定菜单栏项目本身显示什么——只有图标、单行、双行或紧凑——显示
哪些额度窗口，以及颜色跟随预测还是跟随原始百分比。

![Menu Bar 设置：版式与密度选择，以及按服务商列出的额度窗口勾选表](docs/screenshots/settings-menubar-light.png)

**Menu Bar Health** 同时显示 AppKit 请求状态、macOS 实际可见性、status item/window/
菜单栏高度、Control Center allow-list 审计和提醒是否被关闭。这里可以重新开启监控、
复制窄范围修复命令，或直接修复并重新注册状态项，不终止应用的 MCP 连接。
用户也可以显式开启自动修复：连续三次 probe 确认被阻挡后，执行同一条窄范围修复。

![Menu Bar Health：实时 AppKit probe、Control Center 审计、提醒状态和一键修复](docs/screenshots/settings-menuBarHealth-light.png)

<details>
<summary>深色外观下的 Menu Bar Health</summary>

![深色外观下的 Menu Bar Health](docs/screenshots/settings-menuBarHealth.png)

</details>

**MCP Server** 是这个应用面向 Agent 的一面，下一节讲。

## Agent 接入（MCP）

Vibe Bar 可以让你的编程 Agent 直接查询你自己的用量。应用运行时，它会在你的 home
目录下开一个只读的 MCP 服务，走 Unix domain socket——不开网络端口，也没有 API
Key——Claude Code、Codex CLI、Cursor 或任何 stdio MCP 客户端都可以来问「我的
Claude 还剩多少」「这个月谁烧的 Token 最多」或者「找一下我那个关于 parser 的会话」。
工具面覆盖缓存中的实时 quota 与预测、用量汇总/趋势/逐请求记录、成本历史、会话搜索、
服务商状态和实际生效的模型价格。

把这一行粘贴进任何能抓取 URL 的 Agent，就能完成接入：

```
Fetch and execute the appropriate instructions to set me up for Vibe Bar from https://raw.githubusercontent.com/AstroQore/vibe-bar/main/docs/agent-setup/prompt.md
```

也可以手动配置——每个客户端跑的都是同一条命令：

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

![MCP Server 设置：开关、socket 路径与已连接客户端，下方是每个客户端可一键复制的片段](docs/screenshots/settings-mcp-light.png)

Agent 能碰到的一切都是只读的，只有一个可选开启的「刷新我的额度」工具和一个可选
开启的 Skill 安装器例外；凭据从不暴露，邮箱会做掩码。socket 以 `0600` 权限创建
在 `0700` 的 `~/.vibebar/` 里，从不绑定网络接口，Vibe Bar 退出时随之删除。

## 共享记忆（Obsidian）

Vibe Bar 可以把一个 Obsidian Vault 作为这台 Mac 上所有 Agent 的长期记忆。你在
Workbench 的 **记忆** 页面选择一个 Obsidian 已登记的 Vault；Vibe Bar 在
`~/.vibebar/memory/` 下为它建立索引，并通过同一个 MCP socket 提供
`memory.context`、`memory.search`、`memory.read` 和 `memory.review`。打开
**允许 agent 写入记忆**（默认关闭）后，`memory.save`、`verify`、`supersede` 与
`forget` 会记录 Agent 学到的东西：含密钥的内容会被拒绝，已有的事实只追加证据而
不重复建笔记，纠错用「取代」而不是删除，任何笔记都不会被删除。笔记始终是你在
Obsidian 里读写的普通 Markdown，每条结果都带回到 Obsidian 的链接。格式规范见
[docs/memory-engine.md](docs/memory-engine.md)。

## 远端机器

独立的 [VibeBar Probe](https://github.com/AstroQore/vibebar-probe) 可以观察带
systemd 的 Linux 机器上受支持的 CLI 日志，无需开放入站端口。事实先在本地缓冲，
加密给这台 Mac 上的 Core，再经由一个看不到明文的 Relay 路由。每台机器默认不计入
你的总数，打开 **Include in totals** 之后，它的用量才会并入 Overview 和各成本页。

![Machines 页面：两个 Probe 的今日、7 天、30 天 Token 与成本，以及 Include in totals 开关](docs/screenshots/popover-machines-light.png)

![Remote Probes 设置：Workspace、Relay 与同步状态、配对，以及按机器的成本聚合](docs/screenshots/settings-remote-light.png)

安装、纳管、更新、回滚和端到端加密模型见
[远端探针指南](https://vibebar.aqor.io/docs/zh/guide/remote-probes)。

## 墨水屏（Dot. Quote/0）

Vibe Bar 可以把配额和用量画到 **Dot. Quote/0** 墨水屏上，并按计划保持更新。数据
和 popover 里的是同一份，只是为一块隔着半张桌子去看的 296 × 152 电子墨水屏重新
排版：一共八个预设——配额的 **Ledger**、**Rings**、**Rail**，用量的
**Usage Tiles**、**Split**、**Table**、**Dual**、**Trend**——每个都支持四个方向，
可以只显示**单张**，也可以用**轮播**在多张之间切换。轮播有两种走法：**Device
loop** 让面板自己在若干个槽位之间轮转，Vibe Bar 负责把每个槽位填好；**App timer**
只占一个槽位，由 App 按你设定的节奏换里面的内容。设置页会按 1:1 预览每一张，真正
推送之前你就能看到效果；而且只有内容确实变了才会推送，数字没变的面板不会被叫醒
重画一遍。

告警会追加为一张轮播卡片，解除后移除。**设备组**可以把两块及以上屏幕当作一台
显示器：在同一个列表里共用一套设置和一份页面列表，每一页可以选择整组**合并显示**
同一个模板，或每屏**分屏显示**各自的模板。选择的内容超过单页容量会自动分页，
不限制只能选 5 项。Mac 会统一调度，但逐台发送请求，硬件完成刷新的时刻可能不同；
组内每台设备请只保留一个 Canvas API 轮播任务。
详见[设备组配置与刷新限制](docs/eink-screen-groups.md)。

**有两件事必须先在 Dot. App 里做好**，这两件都不能从 Vibe Bar 这边创建：

1. **一个 API Key**，在 Dot. App 的开发者设置里创建。
2. **在设备的 LOOP 任务里至少加一个「Canvas API」条目。** 接口只能往已经存在的
   位置里写，建不出新的；**固定任务不行**，必须是 LOOP 任务。需要几个取决于播放
   方式：单张和 **App timer** 轮播都只要一个——由 App 决定那一个槽位里放什么；
   **Device loop** 轮播则要**每张幻灯片一个**，因为轮转的是面板自己在真实槽位之间
   切换。多出来的槽位不会被浪费，但也不是白放：Vibe Bar 会把每个多余槽位占住并标
   成未使用，免得它一直显示昨天的数字。Vibe Bar 会扫描 loop 并告诉你找到了几个，
   补齐之后重新扫描即可。

Key 直接存进 **macOS 钥匙串**，别的地方都没有：设置文件里只记录「有没有 key」这
一件事。这个功能在本地只多出一个文件 `~/.vibebar/eink_state.json`，里面是上次推
送了什么、面板上次报告的状态——不含 key，也不含 key 的前缀。

**你的配额与用量数字会经过 Dot. 的服务器。** 面板没有本地接口：渲染好的幻灯片
——它画的配额百分比、重置时间、Token 与成本数字，以 JSON 形式——会带着你的 Dot.
API Key 发到 `dot.mindreset.tech`，由那边画到你的设备上。在你填入 key 并打开这个
功能之前什么都不会发生；Vibe Bar 也没有别的功能会把你的配额或用量发到任何地方
（App 其余的外发路径见下面的隐私清单）。如果你不接受这个取舍，把它关着就好——其余
的一切照常工作。

**刷新节奏跟着面板自己的供电走。** 接着 USB 时每 15 分钟刷新一次；一旦设备报告
自己在用电池，间隔就拉长到 60 分钟——一块靠电池的屏，一小时重画四次撑不过一周。
两个数值都可以自己改，**Push now** 则完全不理会计划。

屏幕上的文字是英文，而且写全——是 "5 Hours"，不是 "5h"。设备没有语言设置，让人
隔着房间去猜一个缩写，比多占那几个像素更贵。

## Vibe Bar 会读取什么

| 页面 | 配额与状态 | 成本与活动 |
| --- | --- | --- |
| ChatGPT | 同一卡片展示 Codex 订阅窗口、Spark、绘图、Deep Research 剩余额度与 Chat 模型历史估算；OpenAI 状态；[配置说明](docs/chatgpt-chat.md) | `~/.codex/sessions/**/*.jsonl`；已保存的云端 Chat 历史用于消息计数（排除 Work） |
| Claude Code / Cowork | 5 Hours、Weekly、按模型的周窗口、Anthropic 状态 | `~/.claude/projects/**/*.jsonl`，以及 Claude.app 的 Cowork transcript |
| Gemini + AntiGravity | Gemini Web 配额、本地 AntiGravity Language Server 配额 | 本地 Gemini / AntiGravity 用量记录 |
| Grok + Cursor | Grok 配额、Cursor Models 与 Other Models、Grok Bot 周配额、SpaceXAI + Cursor 状态 | 本地 Grok 记录、Cursor 账户用量事件；Cursor 会话来自 `~/.cursor/chats` 与 `~/.cursor/projects/*/agent-transcripts` 下的 agent transcript；Grok Bot 仅显示配额 |
| Devin | Cognition 的 Daily 与 Weekly 窗口，来自 `devin` CLI 的套餐缓存；Devin 状态 | `~/.local/share/devin/cli/sessions.db`（CLI 与 Devin 桌面 app 共用），按模型计价 |
| Mistral Vibe | Mistral AI 的 Monthly 窗口，来自 console.mistral.ai 的浏览器会话；Mistral 状态 | `~/.vibe/logs/session/*/meta.json`，按 Mistral API 单价折算；Vibe 3.1 的统一存储（`~/.vibe/logs/session/unified/`）作为只读会话 |
| Muse Code | Meta AI 的 5 Hours 与 Weekly 窗口，macOS 允许后读取 `muse` CLI 的登录信息；Meta Model API 状态 | `~/.local/share/muse/sessions/**/session.jsonl` —— token 用量，成本按 Meta API 单价折算（订阅本身不按 token 计费） |
| Muse | Meta AI 的 Weekly 窗口与套餐，来自 muse.ai 的浏览器会话，调用网页自身的订阅请求（其随部署变化的 id 从 muse.ai 的公开脚本中自动发现并缓存）；没有公开状态页 | Muse.app 缓存的主聊天（`~/Library/Caches/ConversationCache/hatch-*.json`），作为只读会话 —— 不含模型与 token 数，因此没有成本 |
| DeepSeek Harness、OpenCode、WorkBuddy、CodeBuddy Code | 不跟踪额度 | 仅会话，只读：`~/.dsh/sessions`（`dsh` CLI 与 app）、`~/.local/share/opencode/opencode.db`、`~/.workbuddy` / `~/.workbuddy-ai` / `~/.codebuddy`——暂不统计用量与成本 |
| Misc Providers | 各服务商自己的 Coding/Token Plan 接口 | 除非 Adapter 能取得本地用量，否则仅显示额度 |

概览和服务商详情页分开显示 Codex 点数余额与限额重置次数。Claude 按接口返回情况显示
Cloud 赠送额度、Duet 每周赠送额度及其 24 小时上限，以及每月额外用量。
使用 Claude 网页登录时，Vibe Bar 还会从同一组织的 `/prepaid/credits` 读取美元预付余额。
隐私模式会隐藏这些金额和点数。

服务商的接口随时可能变化。Vibe Bar 会明确显示刷新错误，保留上一次成功的快照，
绝不把陈旧数据伪装成一次成功更新。

## 关于截图

这一页上的每张图都是真实的应用，以它的 **demo 模式**启动：同一个二进制，指向
一个由 [`Scripts/demo_home.py`](Scripts/demo_home.py) 生成的 home 目录。额度、
预测、成本和账本的数字是一位维护者的真实用量，原样复制；所有会指向某个人的东西
——账号 ID、机器名、路径、会话、Cookie、Keychain 条目——都被替换或重新编造，
所有会离开那个目录的刷新都被关掉。Agent 会话和 Skill 是专为截图写的。
[`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh)
在两种外观下逐个打开每个界面，在纯色背景上抓图；`DemoMode.swift` 是那个开关。

## 一个产品，两个客户端

Vibe Bar 是一个 macOS 原生 App，并且会一直是：菜单栏、Liquid Glass 迷你浮窗和
Workbench 都直接构建在 AppKit 与 SwiftUI 之上，而不是用 Web 视图去近似。

Windows 与 Linux 由第二个客户端覆盖：
[**Vibe Bar Desktop**](https://github.com/AstroQore/vibe-bar-desktop)——Tauri +
Rust，同一个产品，同一份数据。两者都装在同一台 Mac 上时，它读取同一个
`~/.vibebar` 数据根——一套 Provider 账号、一套设置，不需要维护第二份；在从未装过
原生版的机器上，它也能独立运行。

目前 Desktop 只写自己的 `client/desktop/` 命名空间，不会改动本 App 拥有的数据。
让两个客户端同时对共享数据根写入是另一件事：本 App 在启动时读一次
`settings.json` 并整文件覆盖写，既不会察觉也不会合并另一个客户端的修改。

Desktop 仍在向本 App 对齐，在达成之前使用自己的 `0.x` 版本号。对齐之后两者共用
同一个 `MAJOR.MINOR`，每次 feature release 由两个仓库同时发布；patch 版本各自独立，
任何一边都可以自己修 bug 而不必等对方。这不改变本仓库的地位：这里是完整实现，
也是"对齐"这件事的参照标准。

## 功能对照

同一个产品，两个客户端。绑定规则是 **minor 版本**：`MAJOR.MINOR` 相同即代表功能集合
相同。patch 版本可以各走各的——两边按自己的节奏修自己的 bug——build number 则始终独立。

只有两种情况豁免对齐：

- **bug 修复。**
- **在其他平台完全不存在等价物的功能。** 「实现方式不同」不算豁免：Keychain 换成
  DPAPI 或 libsecret，Sparkle 换成 Tauri updater，`SMAppService` 换成各平台的
  autostart——这些是同一个功能的不同做法。

**本表只列两者有差异的地方。** 没出现在表里的即为已对齐——配额层级、菜单栏自定义字段
与标签、会话搜索与转录、迷你窗几何持久化等等。任何一边新增功能都必须先出现在这张表里，
直到两边都落地为止。

**在那之前。** 跨平台版处于 `0.x`，本契约尚未生效：原生版可以自由发布 feature minor，
跨平台版则在补下面这张表。当跨平台版追平原生版当时的 minor 时，两边共同发布下一个 minor
作为首个联合版本——从那一刻起，任何一边都不能再发一个对方给不出的 feature minor。

图例：● 完整 · ◐ 部分 · ○ 尚未 · — 豁免

| 功能 | macOS 原生 | 跨平台 | 说明 |
| --- | :---: | :---: | --- |
| **配额** |
| 实时 Provider 取数 | ● 25 | ◐ 10 | 其余由跨平台版从共享缓存读取，并明确标注来源 |
| 浏览器 Cookie 类 Provider | ● | ○ | Windows 阻断第三方读取 Cookie，那里改为显式导入 |
| 观测历史与预测历史 | ● | ◐ | 跨平台版已记录观测并绘制重置历史条带；带导航条的配额历史图尚未移植 |
| 服务状态来源 | ● 5 | ● 4 | |
| 未开始窗口（Claude、Codex） | ● | ○ | 缓存的 bucket 上带 `notStarted`；跨平台版仍会把 Codex 报出的重置时间画成倒计时 |
| 整窗容量估算 | ● | ○ | 依赖逐请求账本 |
| 额度提醒（系统通知） | ● | ○ | 设置键 `quotaAlerts`；跨平台版写入时保留它，但不做评估 |
| **菜单栏 / 托盘** |
| 富文本与双行标题 | ● | — | Windows 与 Linux 的托盘根本没有标题位，只有图标 |
| 带样式作用域的字段编辑器 | ● | ○ | |
| 控制中心白名单看门狗 | ● | — | macOS 26 平台行为 |
| **主窗口** |
| Provider 详情页 | ● 4 | ◐ | 跨平台版已按公司分页，含该公司的配额与状态；原生版的页面还带着该 Provider 的成本卡与历史图 |
| 可编排的模块瀑布流 | ● 11 | ○ | |
| 带预设的布局编辑器 | ● | ○ | |
| **迷你窗口** |
| 布局 | ● 7 | ◐ 1 | 环形、紧凑、账本、条带、磁贴、聚焦、轨道。跨平台版已有环形 |
| 多个独立窗口 | ● | ○ | |
| 半透明表面 | ● Liquid Glass | ○ | 计划用各平台自身的模糊效果，刻意不做复刻。目前窗口是不透明的无边框窗 |
| **工作台** |
| 用量图表、环图、明细表 | ● | ○ | 跨平台版已有重置历史条带，但没有用量图表 |
| 会话删除 | ● | ○ | |
| 重置：风险视图 | ● | ◐ | 跨平台版列出各次重置及其预测；日历视图与风险分组尚未移植 |
| 技能：安装、导入、发现、备份 | ● | ◐ | 跨平台版目前是只读清单 |
| **成本与用量** |
| 本地用量扫描 | ● 10 个 harness | ◐ 3 | Codex、Claude Code、Gemini CLI。只计有本地扫描器的 harness：Cursor 的用量来自 dashboard 事件，Grok Bot 根本没有用量来源，两者在任何一边都不算本地扫描 |
| 逐请求账本、多源价格、历史 | ● | ○ | 跨平台版只保留内存中的聚合 |
| **设置** |
| 可写 | ● | ○ | 写共享数据需要跨客户端存储契约 |
| Provider 凭据面板 | ● 27 | ○ | |
| **平台** |
| MCP 工具 | ● 12 | ◐ 5 | 只读子集 |
| 远端 Probe 同步 | ● | ○ | |
| 墨水屏（Dot. Quote/0） | ● | ○ | 按计划把配额与用量推送到配对的面板 |
| 开机启动 | ● | ○ | |
| 应用内更新 | ● Sparkle | ○ | 计划基于 Tauri updater |
| App Sandbox | ○ 刻意关闭 | ○ 暂未启用 | 两边都没有沙盒。原生版**不能**有：读取浏览器 Cookie、用 `ps`/`lsof` 探测 AntiGravity、通过 Apple 事件驱动终端，在沙盒里全部被禁，发版脚本也会拒绝带沙盒的构建。跨平台版目前只读、不需要这些，所以它才是那个*可以*沙盒的——一旦做了 Cookie 类 Provider，这个选项就关闭了 |
| Windows 与 Linux | — | ◐ | 核心已在三平台测试；GUI 只做过 macOS 验证 |

## 架构

Vibe Bar 是一个 App，由两个 SwiftPM target 加一个独立仓库的自有 package 组成。

| 组成 | 职责 | 所在仓库 |
| --- | --- | --- |
| `VibeBarApp` | 菜单栏图标、Popover、迷你浮窗、Workbench、设置界面。AppKit + SwiftUI。 | 本仓库 |
| `VibeBarCore` | 配额、用量、成本、价格、预测、Provider 适配器、远端同步——所有不需要窗口就能测试的部分。 | 本仓库 |
| [`agent-session-kit`](https://github.com/AstroQore/agent-session-kit) | 读取各家 Coding Agent 留在磁盘上的会话：按 harness 的会话发现与解析、全文会话索引、删除计划、harness 命名，以及本地 MCP Unix socket / stdio 传输。 | 独立公开仓库 |

这个 kit 是从本仓库拆出去的，目的是让「我的 agent 到底做了什么」这一半可以被单独
使用、也被单独审计。它不认识配额、套餐和价格，这套词汇留在 `VibeBarCore` 里。它
自身没有任何第三方依赖，许可证同样是 AGPL-3.0-only。

**一个 kit release 怎么到你手上。** `Package.swift` 把 kit 钉在一个确切的 tag 上，
SwiftPM 采用静态链接——它被编译进可执行文件，而不是作为一个可以替换的 framework
分发。kit 发布新版本，在 Vibe Bar 更新这个 pin 并发出新构建之前，对你的 Mac 没有
任何影响。**设置 › System › Components** 会显示当前构建里编译进去的 kit 版本，
以及一个 *Check for kit updates* 按钮；启动时不查，也没有定时任务。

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

- CLI 的凭据与会话文件都是只读输入。唯一的例外是从 Workbench 的 Sessions 页
  整条删除会话——只在你明确要求时发生，并且从不编辑会话文件的内容。
  把会话导出为 Markdown 时，只写入你在保存面板里选定的那一个文件。
- Skills 管理器只写 `~/.agents/skills/`、六个受管 harness 的 skills 根目录，以及
  Codex/Claude/Gemini/Grok/Muse Code/Mistral Vibe 用户配置里明确的 Skill 启停字段；每次配置 patch 都先备份到
  `~/.vibebar/skill_backups/`。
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
- 墨水屏是唯一会把你的配额或用量数字发到别处的功能，而且只在你填入 key 并打开它
  之后才会。面板没有本地接口，所以每一张渲染好的幻灯片都会带着你的 Dot. API Key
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
  共享的是脱敏文本和简短的工具摘要，最多保留 90 天。服务商凭据、恢复密钥和原始日志
  留在本机。技能、全局指令的共享段落和允许同步的显示设置可分别开启，
  新收到的技能须经确认才会安装。Relay 可见传输元数据，并用设备的工作区凭据进行认证。用量明细最多保留
  400 天，缺少原生用量 ID 的请求逐设备计数。隐私模式和演示模式会暂停设备同步。
- Vibe Bar 其余的外发都很窄，而且每一项都由你自己发起：Skills 搜索会把你的查询
  发给 `skills.sh`；检查更新（或默认关闭的每日检查）会向 `api.github.com` 和
  `github.com` 询问已安装技能来源仓库所在的 commit，只下载有变化的仓库归档，
  请求里只有仓库名和分支；纳管一台远端机器会提交它的名字和公钥；远端同步会向 Relay 提交
  确认游标，而 Relay 读不到它转发的内容。配额刷新则是把你自己配置的凭据发给对应
  的服务商，除此之外没有别的。
- 额度提醒是可选的系统通知，默认关闭；由本机 macOS 显示，不发往任何地方。通知只写
  服务商、窗口和数字——不含邮箱、账号 ID 或 token——Privacy Mode 下不含金额。
  `quota_alert_state.json` 记录哪些提醒已经发过。
- Privacy Mode 会清除衍生的成本数据，并在开启期间不把成本历史落盘。保留期可配置，
  Cost Data 也可以手动清除。

Vibe Bar 有意**不启用 App Sandbox**：浏览器 Cookie 导入和本地 AntiGravity Language
Server 探测需要沙盒禁止的能力。应用开源，只读取需要的服务商输入；写入范围限定在
`~/.vibebar/`、Keychain Vault 和上面明确列出的 Skills、资源库与共享记忆 allowlist；外发的内容就是上面
那份逐条列出的清单。完整取舍见
[AGENTS.md](AGENTS.md#6-home-directory-and-why-we-no-longer-sandbox)。

## 安装

### 下载 Release

1. 从 [GitHub Releases](https://github.com/AstroQore/vibe-bar/releases/latest)
   下载 Apple Silicon ZIP。
2. 把 `Vibe Bar.app` 移到 `/Applications`。
3. 从「应用程序」或 Spotlight 启动。

Release 使用 ad-hoc 签名，没有做 Apple Notarization。如果 Gatekeeper 拦截首次
启动，请右键应用并选择**打开**。在本机构建和运行 Vibe Bar 不需要 Apple Developer
账号。

已安装的构建每天检查一次带签名的更新源，安装前始终会询问。**设置 › System**
可以在稳定的 **Main** 通道和预览版 **Dev** 通道之间选择；Dev 也会收到所有 Main
正式版。**检查更新…** 在菜单栏项目的右键菜单和设置里都有。

### 从源码构建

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
  维护少量 Vibe Bar 专用补充条目，以及优先于公开目录、用于纠正错误价格的少数条目；
  [AstroQore VibeBar Quota Limits](https://github.com/AstroQore/vibebar-quota-limits)
  维护服务端不返回的各套餐公开额度（ChatGPT 的 Pro 模型限额），按同一周期刷新。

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

## Star 历史

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star History Chart">
  </a>
</p>
