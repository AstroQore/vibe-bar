<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>在 macOS 選單列掌握程式開發訂閱與 agent 的使用狀況。</strong><br>
  <sub>先看重設前還剩多少額度，再把用量追溯到模型、專案或工作階段。</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag" alt="最新版本"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest">下載</a> · <a href="#start">快速開始</a> · <a href="#tools">支援的工具</a> · <a href="#mcp">MCP</a> · <a href="#privacy">隱私權</a> · <a href="#build">建置</a><br>
  <a href="README.md">English</a> · <a href="README.ja.md">日本語</a> · <strong>繁體中文</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

Windows 和 Linux 使用者請改用 [Vibe Bar Desktop](https://github.com/AstroQore/vibe-bar-desktop)。各用戶端的功能與發布時程有所不同。

> 應用程式介面目前提供英文與簡體中文。本文保留介面上的英文名稱，並在首次出現時以括號附上中文說明。

![顯示各服務供應商額度、預測、費用與服務狀態的 Overview](docs/screenshots/popover-overview-light.png)

<a id="start"></a>

## 快速開始

1. 在執行 macOS 26 或更新版本的 Apple 晶片 Mac 上，下載[發行版 ZIP](https://github.com/AstroQore/vibe-bar/releases/latest)。解壓縮後，將 **Vibe Bar.app** 移到「應用程式」檔案夾並啟動。
2. 點一下選單列圖示，開啟 Settings（設定）並連接一家服務供應商。依服務而定，可以沿用現有的 CLI 登入、登入網頁主控台，或提供 API 金鑰。如果匯入失敗，請參閱[瀏覽器權限](docs/browser-data-permissions.md)。
3. 在 Overview（總覽）查看重設時間。用你的程式開發工具送出一次請求，再開啟 **Workbench → Usage Stats**（工作台 → 用量統計），看看是由哪個模型處理。即使工具沒有本機請求記錄，訂閱仍可能回報額度。

如果 Gatekeeper 阻擋了臨時（ad-hoc）簽署的版本，請先用發布頁的校驗碼核對 ZIP 並確認來源，再到 macOS 的 **系統設定 → 隱私權與安全性** 允許開啟。

本文以 main 分支為準，部分功能可能稍後才會進入穩定版。

**更新：** 在 **Settings → System**（設定 → 系統）選擇 Main 取得穩定版，或選擇 Dev 取得預覽版。Dev 也會收到 Main 的版本。若要手動檢查，請使用 **Check for Updates**（檢查更新）。

## 額度撐得到重設嗎？

開啟服務供應商卡片，可以比較短週期與每週的額度區間。預測會從已完成的週期，以及你在一週中各天、各時段的使用情形學習。顯示 **Learning**（學習中）時，請先參考服務供應商目前的餘額與重設時間。累積足夠的歷史記錄後，**Watch**（留意）或 **At risk**（可能不足）會標示出長時間執行前值得先確認的額度區間。

啟用 **Quota Alerts**（額度提醒）即可收到本機通知。點數餘額與額外用量會和「會重設的百分比」分開顯示。如果額度充足但請求仍然失敗，請查看服務狀態。

![OpenAI 的額度區間與用量記錄](docs/screenshots/popover-openai-light.png)

你可以自訂[選單列](docs/menu-bar-studio.md)，只顯示一個數字，也可以讓浮動的 Mini Window（迷你視窗）常駐在畫面上。在 Mini Windows 設定中選擇 **Custom → Open Studio**（自訂 → 開啟 Studio），就能在格線上或自由[排列儀表與文字](docs/mini-canvas.md)。[Dot. Quote/0 群組](docs/eink-screen-groups.md)則可在電子紙螢幕上顯示選定的指標。

![精簡的 Mini Window](docs/screenshots/mini-compact-light.png)

## Token 用到哪裡去了？

**Usage Stats** 依照實際執行請求的工具分組。Claude Code 和 Cowork 可能使用同一份訂閱，用量記錄則各自獨立。你可以篩選請求清單，並將選取的範圍匯出成 CSV。以 API 價格換算的預估費用有助於比較模型；實際支付的金額以服務供應商的帳單為準。

![30 天的用量總計、工具與額度區間](docs/screenshots/workbench-usage-light.png)

**Sessions**（工作階段）可搜尋本機對話。你可以檢視工具呼叫、匯出 Markdown，或將支援的工作階段轉換成新的 Codex 或 Claude Code 工作階段。轉換時，原始對話記錄會保持不變。

![搜尋結果與對話記錄](docs/screenshots/workbench-sessions-light.png)

**[Library](docs/agent-library.md)**（資源庫）會顯示哪些 agent 使用了各項技能、MCP 伺服器或指示檔。更動共用資源之前，請先確認歸屬。如需選用的工作階段分類與專案建議，請在 **Settings → Models**（設定 → 模型）設定端點和允許傳送的資料。

## 使用多台電腦

- **Mac** — 將裝置配對到同一個工作區，即可共享加密的用量、額度快照和近期工作階段的中繼資料。是否共享對話記錄可自行選擇。沒有原生用量 ID 的請求，會依每台回報裝置各計一次。請參閱[同步資料類型](docs/device-sync-collections.md)與[資源庫同步](docs/device-sync-library.md)。
- **設定第一台 Mac** — 選擇 **Use the Vibe Bar relay**（使用 Vibe Bar 的中繼伺服器）並以 GitHub 登入，Vibe Bar 會挑選最近的區域並建立群組。之後的每台裝置都用配對碼加入，不需要帳號。**Use my own relay**（使用自己的中繼伺服器）則保留自行架設的方式。請參閱 [Vibe Bar 中繼伺服器](docs/device-sync-official-relay.md)。*預覽：* **Use the Vibe Bar relay** 背後的託管服務目前為搶先體驗階段，只為已獲准的帳號建立群組；其他帳號會看到尚未開放的訊息，並可選擇 **Use my own relay**。iPhone 應用程式尚未發布。
- **Linux 伺服器** — 在使用 systemd 的主機上安裝 [VibeBar Probe](https://github.com/AstroQore/vibebar-probe)。具備 `join` 指令的 Probe 版本會用配對碼，以唯寫裝置的身分加入裝置同步群組：它只送出自己的用量，不會讀取任何內容。*預覽：* 目前還沒有任何 Probe 版本具備這個指令。舊版 Probe 會透過先前的遠端功能轉送加密用量；請為每一台這類電腦選取 **Include in totals**（計入總計）。[安裝指南](https://vibebar.aqor.io/docs/guide/remote-probes)

![兩台離線裝置與計入總計的設定](docs/screenshots/popover-machines-light.png)

<a id="mcp"></a>

## 連接 agent

在 Settings 啟用 MCP，並讓 Vibe Bar 保持執行。Claude Code 請執行下列指令，其他用戶端可參考[設定指南](docs/agent-setup/prompt.md)。

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

試著問：「這週哪個模型用了最多 token？」stdio 橋接程式會連接到本機的 Unix socket。工作階段搜尋可能傳回私人文字，因此請只連接你信任的用戶端。重新整理額度、安裝技能和寫入記憶各有獨立的控制選項。

若要在多個 agent 之間共享脈絡，請在 **Workbench → Memory**（工作台 → 記憶）綁定 Obsidian vault。先呼叫 `memory.context`，再用 `memory.search` 搜尋，並用 `memory.read` 開啟筆記。只有在需要讓 agent 更新 vault 時，才啟用記憶寫入。[記憶指南](docs/memory-engine.md)

<a id="tools"></a>

## Vibe Bar 會讀取哪些資料

| 項目 | 額度與狀態 | 費用與活動 |
| --- | --- | --- |
| ChatGPT Agentic (Codex) | Codex 訂閱額度區間、Spark、點數與重設點數，以及 OpenAI 狀態 | `~/.codex/sessions/**/*.jsonl` |
| Claude Code / Cowork | 5 Hours、Weekly、各模型的每週額度、Anthropic 狀態 | `~/.claude/projects/**/*.jsonl`、Claude.app 的 Cowork 對話記錄 |
| Gemini + AntiGravity | Gemini Web 額度、本機 AntiGravity language server 額度 | 本機 Gemini / AntiGravity 用量記錄 |
| Grok + Grok Build | Grok 額度、Grok Build Models 與 Other Models、Grok Bot 每週額度、SpaceXSI + Grok Build 狀態 | 本機 Grok 記錄、Cursor 帳號用量事件；Cursor 工作階段來自 `~/.cursor/chats` 與 `~/.cursor/projects/*/agent-transcripts` 底下的 agent 對話記錄；Grok Bot 工作階段為唯讀 |
| Devin | Cognition 的 Daily 與 Weekly 額度區間，取自 `devin` CLI 的方案快取；Devin 狀態 | `~/.local/share/devin/cli/sessions.db`（CLI 與 Devin 應用程式），依模型計算費用 |
| Mistral Vibe | Mistral AI 的 Monthly 額度區間，取自 console.mistral.ai 的瀏覽器工作階段；Mistral 狀態 | `~/.vibe/logs/session/*/meta.json`，依 Mistral 的 API 費率計算費用；Vibe 3.1 的統一儲存區（`~/.vibe/logs/session/unified/`）為唯讀工作階段 |
| Muse Code | Meta AI 的 5 Hours 與 Weekly 額度區間，在 macOS 允許後以 `muse` CLI 的登入資訊讀取；Meta Model API 狀態 | `~/.local/share/muse/sessions/**/session.jsonl` — token 數，依 Meta 的 API 費率計算費用（訂閱沒有按 token 計費的帳單） |
| Muse | Meta AI 的 Weekly 額度區間與方案，取自 muse.ai 的瀏覽器工作階段，使用網頁應用程式本身的訂閱請求（隨每次部署變動的 ID 會從 muse.ai 的公開指令碼中找出並快取）；沒有公開的狀態頁 | Muse.app 快取的主要聊天（`~/Library/Caches/ConversationCache/hatch-*.json`），為唯讀工作階段 — 沒有模型或 token 數，因此沒有費用 |
| DeepSeek Harness、OpenCode、WorkBuddy、CodeBuddy Code | 不追蹤額度 | 本機回覆的 token 數，以及有價格資料時的預估費用。WorkBuddy 與 CodeBuddy 的用量支援仍屬暫定。 |
| Misc providers | 各服務供應商自己的 coding plan 或 token plan 端點 | 除非轉接器提供本機用量，否則僅顯示額度 |

Overview 與服務供應商頁面會把 Codex 點數餘額和額度上限的重設分開顯示。Claude 可能回報促銷贈送的 Cloud 與 Duet 點數（包括 Duet 每週額度內的 24 小時上限），以及每月的額外用量。使用 Claude Web 時，Vibe Bar 也會從 `/prepaid/credits` 讀取同一個組織的美元餘額：餘額用盡時顯示 0；無法讀取時，則保留上次的餘額，並標示資料已經過多久與失敗原因。Privacy Mode（隱私模式）會隱藏這些數字。

服務供應商的介面規格可能隨時變更，不另行通知。Vibe Bar 會清楚顯示重新整理的錯誤，保留最後一份正常的快照，絕不會把過時的資料當成更新成功來呈現。

## 更多 coding plan

Misc 頁面保留各服務供應商特有的額度定義，同時力求簡單、一目了然。支援的整合包括 Copilot、OpenCode Go、Ollama Cloud、OpenRouter、DeepSeek、Kilo、Kiro、Zhipu GLM、Xiaomi MiMo、Kimi、MiniMax、iFlytek Spark、Alibaba Bailian、Volcengine 的 Coding Plan 與 Agent Plan、Tencent Hunyuan、Baidu Qianfan 和 Warp。你可以透過應用程式內建的 WebView 登入、匯入瀏覽器 cookie，或貼上金鑰，視服務供應商的主控台支援哪種方式而定。

在 **Settings → Misc Providers**（設定 → 其他服務供應商）啟用想查看的方案。

- **OpenCode Go** — 在已訂閱的工作區中，開啟 [Console](https://opencode.ai/console) → API → API keys。具備 Models Read 與 Usage Read 權限的個人金鑰即可。預設卡片也接受 `OPENCODE_API_KEY`。金鑰遭拒與訂閱未啟用會分別顯示。
- **Vercel Token Pass** — 為已訂閱的團隊建立 [AI Gateway 金鑰](https://vercel.com/~/ai-gateway/api-keys)，僅限 Token Pass 的金鑰也能使用。Vibe Bar 只會把它送到[點數端點](https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api)，並顯示每月配額，以及 5 小時額度區間（如果有的話）。Plus 沒有 5 小時上限。一般的 Gateway 餘額另外計算。
- **Xiaomi MiMo** — 在 [Token Plan 頁面](https://mimo.mi.com/platform/console/plan-manage)登入，並匯入目前的工作階段。舊網域的 cookie 無法用於這個主控台的驗證。
- **Ollama** — 在 [Usage](https://ollama.com/settings) 登入。當每週上限導致工作階段無法使用時，卡片會顯示服務供應商提供的恢復時間。

![Ollama、Zhipu GLM、Kimi 與 MiniMax 的方案額度區間](docs/screenshots/popover-misc-light.png)

## 關於螢幕截圖

這些螢幕截圖於 2026 年 12 月 20 日，以發行版的**示範模式**拍攝，並使用由 [`Scripts/demo_home.py`](Scripts/demo_home.py) 產生的獨立個人專屬目錄。額度、預測、費用與帳本的數字，是複製自一位維護者的真實用量；所有可能識別個人身分的內容，包括帳號 ID、電腦名稱、路徑、工作階段、cookie 和鑰匙圈項目，都已替換或改為虛構，所有會離開該目錄的重新整理也都已關閉。Agent 工作階段與技能則是專為拍攝撰寫。[`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh) 會以淺色與深色外觀開啟每個畫面，並在純色背景上截圖；切換開關位於 `DemoMode.swift`。

<a id="privacy"></a>

## 隱私權與本機資料

Vibe Bar 沒有遙測管線，也沒有處理明文資料的託管分析後端。本機與遠端 Probe 的用量分析都留在這台 Mac 上。選用的託管帳號／控制服務只儲存工作區、註冊、Relay 目錄與稽核的中繼資料。衍生的狀態資料存放於：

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
├── sync/               （裝置同步）
├── cost_history.json
├── eink_state.json
├── memory/             （每個已綁定 vault 的索引、使用次數與狀態）
├── model_usage.json
├── session_insights.json
├── quota_alert_state.json
└── mcp.sock            （僅在應用程式執行時存在，權限 0600）
```

- 更新 OAuth 時，可能會一併更新 Codex 與 Grok 的憑證檔案。掃描不會更動對話記錄。由你主動執行的轉換會建立新的工作階段。移除時會優先使用垃圾桶，永久刪除前則會先詢問。匯出的檔案會存到你選擇的位置。
- 技能管理員會寫入 `~/.agents/skills/`、六個受管理的 harness 技能根目錄，以及 Codex/Claude/Gemini/Grok/Muse Code/Mistral Vibe 使用者設定中少數的原生技能欄位。每次修改設定前，都會先備份到 `~/.vibebar/skill_backups/`。
- **Grok Build 桌面版用量**從你在 Settings → SpaceXSI 核准 Cursor 的 `stop` 指令後開始記錄。Vibe Bar 會把已完成的回合記錄在本機佇列中，寫入帳本後再清空；內容包括 token 數、模型、回合 ID、工作階段 ID、時間與狀態，訊息文字與工作區路徑則會捨棄。未知的模型只計入 token。關閉 hook 或 SpaceXSI 時，會先處理完已驗證的回合，再從 `~/.cursor/hooks.json` 移除唯一相符的項目；若有重複相符的項目，則會原樣保留供你檢查。CLI 的收集仍透過 `usage.json` 進行。Cursor IDE 與 CLI 也會執行這個指令，但它們的事件會被忽略。使用者 hook 會讓 Grok Build 在更多檔案夾中要求信任。未驗證的 stop 事件最多重試七天。收件匣已滿時，Settings 會顯示有資料遭到截斷。隱私模式會停止擷取並清空收件匣。先前的桌面版回合不會補錄。
- Library 只會寫入：支援的原生設定檔中選定的 MCP 項目、選定的全域指示檔或它自己的連結、agent 檔案夾中由它建立或經你納入管理的子 agent 與斜線指令檔案（你改過的檔案絕不更動）、你確認完整指令後由它寫入的 hook 項目，以及它在指示檔中自己標記的區塊。它會保留無關的欄位，並將僅擁有者可讀取的私人備份存放在 `~/.vibebar/agent_library/`。盤點作業是唯讀的，不會啟動 MCP 伺服器；連結的技能原始碼目錄仍由原本的擁有者管理。
- 共享記憶只會讀取你綁定的 Obsidian vault（以及 Obsidian 的 vault 清單，以便供你選擇）。它也只會寫入該 vault：`notes/` 底下的新筆記、工具呼叫所指定筆記的 front matter 欄位、hub 中標記的區塊、`_system/BRIEF.md` 與各個隔離網域的 `_BRIEF.md`、`_system/memory.json`，以及初始化空 vault 時的檢視檔案。它絕不會寫入 `.obsidian/` 或任何其他以點開頭的檔案夾，也不會透過符號連結寫入；agent 只有在你允許期間才能寫入。筆記文字絕不會寫入記錄檔。
- Vibe Bar 擁有的 cookie 與服務供應商機密，都存放在同一個具版本的鑰匙圈 Vault 中，而不是每個機密各占一個會跳出提示的項目。
- 電子紙發布會在你加入金鑰並啟用後，傳送你選定的數字。面板沒有本機 API，因此每張算繪好的投影片都會連同你的 Dot. API 金鑰送到 `dot.mindreset.tech`，再由該處繪製到裝置上。金鑰存放在鑰匙圈 Vault；`eink_state.json` 保存上次繪製內容的雜湊值，以及面板上次回報的狀態。
- 模型功能（Settings › Models）預設為關閉。在你開啟它、加入端點、為某項用途選擇端點，並允許某類資料（僅中繼資料、記憶筆記、工作階段摘錄，每一類都要由你開啟）之前，不會傳送任何內容。之後，請求只包含功能放入的文字，只會送到你輸入的 base URL（`https`，或僅限這台 Mac 迴路位址的 `http`），絕不跟隨重新導向，不傳送 cookie，並附上鑰匙圈 Vault 中該端點的金鑰。隱私模式與示範模式會停止所有請求。請求與回應的內文都不會寫入磁碟或記錄檔；`model_usage.json` 只保存當日的請求數與 token 數，以及上次錯誤的類別。**Test Connection**（測試連線）會送出一句固定的文字。各項工作階段智慧功能都有自己的開關（預設關閉）與每日請求上限，而且只會傳送下列內容。工作階段狀態：agent 最後一則訊息的結尾（最多 600 個字元，機密與電子郵件地址已遮蔽），屬於*工作階段摘錄*。工作類別：標題、專案檔案夾名稱、分支名稱與動作次數；技能診斷：技能名稱與說明；專案建議：工作階段的標題與它使用過的路徑（個人專屬目錄寫成 `~`），這三項屬於*僅中繼資料*。記憶引擎：記憶筆記的文字，屬於*記憶筆記*。`session_insights.json` 保存計數、判定結果，以及你接受或忽略的建議，絕不保存傳送過的內容。
- 裝置同步預設為關閉。加入工作區後，會將端對端加密的裝置狀態、用量、額度快照與近期工作階段中繼資料送到該工作區的 Relay。額度記錄以工作區金鑰產生的雜湊值識別帳號。排除某個目錄後，用量記錄會隱藏專案欄位，工作階段同步則會略過整個工作階段。共享對話記錄與預先推送是兩個獨立的選項，都需要由你啟用。餘額、贈送額度、支出、重設點數與以金額計算的額度，是額度同步中另一個需要啟用的選項，在你同意之前都是關閉的；關閉後，會立即發布一份不含這些資料的記錄，同步暫停期間也一樣。共享的摘錄包含去識別化的文字與簡短的工具預覽，90 天後到期。服務供應商憑證、復原金鑰與原始記錄檔都留在本機。另有個別的選項，可允許同步符合資格的技能、共用的全域指示段落，以及允許清單中的顯示偏好設定。新技能必須經過確認才會安裝。Relay 看得到傳輸的中繼資料，並以工作區的 bearer 驗證裝置。用量明細最多保留 400 天。沒有原生用量 ID 的請求，會在每台回報的裝置上各自計數。隱私模式與示範模式會暫停裝置同步。如果 Relay 的營運者暫停了群組，所有資料都會留在你的裝置上，恢復後同步也會自動繼續。
- 是否在 Vibe Bar 中繼伺服器上建立第一個群組由你決定：在你選擇這個方式並按下 **Sign In with GitHub**（以 GitHub 登入）之前，不會向控制平面（`vibebar.aqor.io`，或你在 **Use a different control center**（使用其他控制中心）輸入的位址）傳送任何內容。接著，GitHub 登入會在系統的網頁視窗中進行，控制平面再把它自己的登入 token 交給這台 Mac，存放在鑰匙圈 Vault 中；Vibe Bar 絕不會看到你的 GitHub token。建立群組時會傳送這個 token、這台 Mac 的兩把公開金鑰、你選擇的區域，以及一個隨機的請求 ID。用量、私密金鑰與復原金鑰都不會送到控制平面；之後，你的裝置會如上所述，以端對端加密與中繼伺服器通訊。選擇區域時，會對每個可選的中繼伺服器各送出三次 `/health` 請求來測量回應時間。**Sign Out**（登出）會撤銷並刪除 token；在隱私模式下只會刪除，不會連線到控制平面。
- Vibe Bar 向外傳送的其他內容都很有限，而且每一項都由你啟動：搜尋技能時，會把你的查詢送到 `skills.sh`；Check Updates（檢查更新），或需自行啟用、預設關閉的每日檢查，會向 `api.github.com` 與 `github.com` 詢問每個已安裝技能的儲存庫目前位於哪個 commit，並只下載有變動的封存檔，過程中只會傳送儲存庫名稱與分支；註冊遠端電腦時，會送出它的名稱與公開金鑰；遠端同步會將確認游標送到 Relay，而 Relay 無法讀取它所傳遞的內容。重新整理服務供應商時，只會把你自己的憑證送到你設定的服務供應商，除此之外不會傳送任何內容。
- 額度提醒是選用的系統通知，在你開啟之前都是關閉的；通知由這台 Mac 的 macOS 發出，不會傳到其他地方。內容會列出服務供應商、額度區間與數字，絕不包含電子郵件地址、帳號 ID 或 token；在隱私模式下也會省略金額。`quota_alert_state.json` 會記錄哪些提醒已經送出。
- 如果你為某家服務供應商列出允許的出口地區，Vibe Bar 會先詢問該服務供應商自己的網站看到的國家或地區，請求中不含任何憑證，並且只在結果位於清單內時才重新整理。它只把該國家或地區保存在記憶體中，絕不保存 IP 位址。包括 Google 在內，不提供這項資訊的服務供應商無法驗證，因此會照常重新整理。預設為關閉。
- 隱私模式會清除衍生的費用資料，並在啟用期間不將費用歷史記錄寫入磁碟。保留期限可以設定，Cost Data（費用資料）也可以手動清除。

為了支援瀏覽器匯入與本機 AntiGravity 探測，Vibe Bar 執行時不使用 App Sandbox。檔案存取的詳細資訊請參閱[專案指南](AGENTS.md)。

<a id="cost-data-recovery"></a>

### 復原本機費用資料

與 `scan_cache/` 並列的 `scan-cache-*.seen` 標記，記錄了哪些工具曾有掃描快取。如果刪除了該目錄但標記仍在，Vibe Bar 會進入有損復原狀態，並暫停修正受影響工具的歷史費用。如果遺失了「聊天記錄檔涵蓋哪些工作階段」的記錄，Gemini CLI 也會暫停更新用量。

備份或還原前，請先結束 Vibe Bar，並將 `scan_cache/` 與對應的標記一併處理。若要重新開始，請選擇 **Settings → Cost Data → Clear cost data**（設定 → 費用資料 → 清除費用資料），再選擇 **Rescan cost logs**（重新掃描費用記錄檔）。這會清除衍生的本機費用歷史記錄，只有仍存在於來源記錄檔中的用量才能重建。

<a id="build"></a>

## 從原始碼建置

VibeBarApp 負責原生介面，VibeBarCore 處理統計與儲存。[agent-session-kit](https://github.com/AstroQore/agent-session-kit) 提供工作階段解析與本機 MCP 傳輸。你可以在 **Settings → System → Components**（設定 → 系統 → 元件）查看編譯進目前版本的元件版本。

需求：macOS 26 以上、Xcode 26、Swift 6.2 以上。

```bash
git clone https://github.com/AstroQore/vibe-bar.git
cd vibe-bar
swift test
./Scripts/build_app.sh release
open ".build/Vibe Bar.app"
```

套件包含 `VibeBar` 執行檔與可測試的 `VibeBarCore` 函式庫。封裝指令碼會組合出 `.build/Vibe Bar.app`，複製其資源與 Sparkle framework，並對套件組合進行臨時簽署。

## 參與貢獻

Mac 應用程式採用 CalVer `YY.MMDD.R`（Asia/Shanghai，UTC+8）。Main 與 Dev 共用每天從 1 開始的計數器，只計入已發布的版本。例如，`v26.1226.1-dev.129` 之後可以是 `v26.1226.2`。Sparkle 會比較持續遞增的整數建置編號。共用函式庫則沿用 SemVer。發布檢查清單請參閱 [Releasing](RELEASING.md)。

- [CONTRIBUTING.md](CONTRIBUTING.md) — 給人類貢獻者的精簡指南。
- [AGENTS.md](AGENTS.md) — 給 coding agent 的完整儲存庫規則。
- [AGENT-PR.md](AGENT-PR.md) — 建立分支、驗證、推送並開啟 PR。
- [AGENT-DEPLOY.md](AGENT-DEPLOY.md) — 建置、封裝、驗證，並可選擇安裝到 Mac。
- [SECURITY.md](SECURITY.md) — 在不洩漏機密的情況下回報安全漏洞。

服務供應商的 API 與額度規格變動很快；歡迎提交目標明確的轉接器、測試資料（fixture）與介面改進。

## 致謝

Vibe Bar 是獨立專案，但也建立在 coding agent 社群所分享的成果之上：

- [CodexBar](https://github.com/steipete/CodexBar) 是 macOS 選單列額度體驗的主要技術參考。數個瀏覽器 cookie 與鑰匙圈工具、部分服務供應商的行為，以及 AntiGravity 的本機探測流程，都是改寫自 CodexBar，或參考它重新實作。
- [CC Switch](https://github.com/farion1231/cc-switch) 啟發了統一的技能工作流程，也仍是與現有跨 agent 技能配置互通時的參考。它的用量統計頁面包含附有每次請求速度與首個 token 時間的請求記錄，以及服務供應商／模型的細目，是 Workbench 的 Usage 頁面用來衡量自身的標竿。
- [Magpie](https://github.com/yetone/magpie) 是 Workbench 在額度以外許多部分的參考。它的工作階段閱讀器與跨 agent 的工作階段轉換、Library 的資源模型（來源、agent 指派與每次變更的歸屬，包括 hook、受管理的指示區塊，以及 agent 自帶內容的唯讀清單）、遵守 agent 自身設定鎖並為每個狀態檔保留最後一份正常副本的習慣、MCP 工作階段工具以文字為主的形式、透過 MCP 將共享記憶提供給 agent 的構想，以及用量頁面的版面配置，都啟發了 Vibe Bar 的對應部分；請參閱 [docs/agent-library.md](docs/agent-library.md) 與 [docs/memory-engine.md](docs/memory-engine.md)。Vibe Bar 以原生方式重新實作了這些功能，並在必要之處採取不同做法：記憶存放在使用者綁定的 Obsidian vault 中，也沒有任何內容經由中繼伺服器轉送。
- [CodexBar 相容性說明](docs/CODEXBAR-COMPATIBILITY.md)記錄了服務供應商的移轉範圍、唯讀橋接，以及其 CLI 的作用。
- [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) 及其生態系，幫助我們理解多服務供應商的 CLI 帳號與額度工作流程。Vibe Bar 不內嵌、不啟動，也不需要 CLIProxyAPI。
- [ccusage](https://github.com/ccusage/ccusage) 為本機工作階段的費用解析與計價語意提供了參考。
- [LiteLLM](https://github.com/BerriAI/litellm)、[models.dev](https://github.com/anomalyco/models.dev) 與 [Portkey Models](https://github.com/Portkey-AI/models) 維護公開的模型價格目錄，Vibe Bar 會更新並合併這些目錄，用於費用歸屬。[AstroQore VibeBar Model Pricing](https://github.com/AstroQore/vibebar-model-pricing) 則收錄 Vibe Bar 專用的少量補充資料，以及少數優先於錯誤公開價格的更正。

Vibe Bar 也直接使用 [SweetCookieKit](https://github.com/steipete/SweetCookieKit) 存取本機瀏覽器 cookie，並使用 [Sparkle](https://github.com/sparkle-project/Sparkle) 提供經過簽署的應用程式更新。關係與授權的詳細資訊請參閱 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)；適用的完整授權條款位於 [Resources/ThirdPartyLicenses](Resources/ThirdPartyLicenses)，也會隨附於封裝後的應用程式套件組合中。這些專案都獨立於 Vibe Bar；在此致謝並不代表彼此有隸屬或背書關係。

## 授權條款

Vibe Bar 採用 [GNU Affero General Public License v3.0 only](LICENSE) 授權。

[`Sources/VibeBarSyncKit`](Sources/VibeBarSyncKit) 中的同步核心是唯一的例外：該目錄採用 [Apache License 2.0](Sources/VibeBarSyncKit/LICENSE) 授權，讓其他用戶端可以共用協定層。對該目錄的貢獻採用 Apache-2.0 授權；對其他位置的貢獻則採用 AGPL-3.0 授權。

## Star 歷史

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star 歷史圖表">
  </a>
</p>
