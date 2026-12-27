<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>コーディング向けサブスクリプションとエージェントの利用状況を、macOS のメニューバーで確認できます。</strong><br>
  <sub>リセットまでの残量を確かめ、使用量をモデル、プロジェクト、セッションまでたどれます。</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag" alt="最新リリース"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest">ダウンロード</a> · <a href="#start">クイックスタート</a> · <a href="#tools">対応ツール</a> · <a href="#mcp">MCP</a> · <a href="#privacy">プライバシー</a> · <a href="#build">ビルド</a><br>
  <a href="README.md">English</a> · <strong>日本語</strong> · <a href="README.zh-TW.md">繁體中文</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

Windows と Linux では [Vibe Bar Desktop](https://github.com/AstroQore/vibe-bar-desktop) をご利用ください。機能とリリース時期はクライアントごとに異なります。

> アプリの表示言語は、現在のところ英語と簡体字中国語です。この README では画面上の名称を英語のまま記載し、初出時に日本語訳を括弧で添えています。

![プロバイダごとのクォータ、予測、コスト、サービス状況を表示する Overview](docs/screenshots/popover-overview-light.png)

<a id="start"></a>

## クイックスタート

1. macOS 26 以降を搭載した Apple シリコン Mac で、[リリース版の ZIP](https://github.com/AstroQore/vibe-bar/releases/latest) をダウンロードします。展開した **Vibe Bar.app** を「アプリケーション」フォルダに移動し、起動します。
2. メニューバーのアイコンをクリックし、Settings（設定）を開いてプロバイダを 1 つ接続します。サービスに応じて、既存の CLI ログインを使う、Web コンソールにサインインする、API キーを入力する、のいずれかを選びます。インポートに失敗する場合は[ブラウザの権限](docs/browser-data-permissions.md)を参照してください。
3. Overview（概要）でリセット時刻を確認します。コーディングツールでリクエストを実行してから **Workbench → Usage Stats**（ワークベンチ → 使用統計）を開くと、どのモデルが処理したかがわかります。ツールにローカルのリクエスト履歴がなくても、サブスクリプションのクォータは取得できる場合があります。

アドホック署名のビルドが Gatekeeper にブロックされた場合は、ZIP をリリースのチェックサムと照合し、入手元を確認したうえで、macOS の **システム設定 → プライバシーとセキュリティ** から許可してください。

このガイドは main ブランチの内容に基づいています。一部の機能は、安定版への反映が後になることがあります。

**アップデート：** **Settings → System**（設定 → システム）で、安定版の Main か、プレビュー版の Dev を選びます。Dev には Main のリリースも届きます。手動で確認するには **Check for Updates**（アップデートを確認）を使います。

## リセットまでプランはもつか

プロバイダのカードを開くと、短期と週次のウィンドウを比較できます。予測は、完了したサイクルと、曜日・時間帯ごとの利用傾向から学習します。**Learning**（学習中）と表示されている間は、プロバイダが示す現在の残量とリセット時刻を目安にしてください。履歴が十分にたまると、長時間の実行前に確認したほうがよいウィンドウに **Watch**（注意）または **At risk**（不足のおそれ）が表示されます。

**Quota Alerts**（クォータ通知）を有効にすると、ローカル通知を受け取れます。クレジット残高と追加利用分は、リセットされる割合とは別に表示されます。クォータが残っているのにリクエストが失敗するときは、サービス状況を確認してください。

![OpenAI のクォータウィンドウと使用履歴](docs/screenshots/popover-openai-light.png)

[メニューバー](docs/menu-bar-studio.md)は数値 1 つだけの表示にもカスタマイズでき、フローティングの Mini Window（ミニウィンドウ）を常に表示しておくこともできます。Mini Windows の設定で **Custom → Open Studio**（カスタム → Studio を開く）を選ぶと、[ゲージとテキストを配置](docs/mini-canvas.md)できます。グリッド配置と自由配置に対応しています。[Dot. Quote/0 のグループ](docs/eink-screen-groups.md)を使えば、選んだ指標を電子ペーパーディスプレイに表示できます。

![コンパクトな Mini Window](docs/screenshots/mini-compact-light.png)

## トークンは何に使われたか

**Usage Stats** は、リクエストを実行したツールごとに集計します。Claude Code と Cowork は、同じサブスクリプションを消費しながら、使用記録は別々に残ることがあります。リクエスト一覧を絞り込み、選択した範囲を CSV に書き出せます。API 料金に換算した推定コストは、モデルの比較に役立ちます。実際の支払額はプロバイダの請求書で決まります。

![30 日間の合計使用量、ツール、クォータウィンドウ](docs/screenshots/workbench-usage-light.png)

**Sessions**（セッション）では、ローカルの会話を検索できます。ツール呼び出しの確認、Markdown への書き出し、対応するセッションから新しい Codex または Claude Code セッションへの変換が可能です。変換しても元のトランスクリプトはそのまま残ります。

![検索結果とトランスクリプト](docs/screenshots/workbench-sessions-light.png)

**[Library](docs/agent-library.md)**（ライブラリ）では、各スキル、MCP サーバー、指示ファイルをどのエージェントが使っているかを確認できます。共有リソースを変更する前に、所有元を確かめてください。セッションの自動分類とプロジェクトの提案を使う場合は、**Settings → Models**（設定 → モデル）でエンドポイントと、送信を許可するデータを設定します。

## 複数のマシンで使う

- **Mac** — デバイスをワークスペースにペアリングすると、暗号化された使用量、クォータのスナップショット、最近のセッションのメタデータを共有できます。トランスクリプトの共有は任意です。ネイティブの使用 ID がないリクエストは、報告したデバイスごとに 1 回ずつ数えます。[同期データの種類](docs/device-sync-collections.md)と[ライブラリの同期](docs/device-sync-library.md)を参照してください。
- **最初の Mac の設定** — **Use the Vibe Bar relay**（Vibe Bar のリレーを使う）を選び、GitHub でサインインすると、Vibe Bar が最も近いリージョンを選んでグループを作成します。以降のデバイスはペアリングコードで参加でき、アカウントは不要です。**Use my own relay**（自分のリレーを使う）を選べば、従来どおりセルフホストできます。[Vibe Bar リレー](docs/device-sync-official-relay.md)を参照してください。*プレビュー：* **Use the Vibe Bar relay** で利用するホスト型サービスは早期アクセス中で、承認済みのアカウントに限りグループを作成できます。それ以外のアカウントには未公開である旨が表示され、**Use my own relay** を選べます。iPhone アプリはまだリリースされていません。
- **Linux サーバー** — systemd が動作するホストに [VibeBar Probe](https://github.com/AstroQore/vibebar-probe) をインストールします。`join` コマンドを備えた Probe は、ペアリングコードを使い、書き込み専用デバイスとしてデバイス同期グループに参加します。自身の使用量を送信するだけで、何も読み取りません。*プレビュー：* このコマンドを備えた Probe はまだリリースされていません。以前の Probe は、従来のリモート機能を通じて暗号化された使用量を転送します。対象のマシンごとに **Include in totals**（合計に含める）を選択してください。[セットアップガイド](https://vibebar.aqor.io/docs/guide/remote-probes)

![オフラインのデバイス 2 台と、合計に含めるかどうかの設定](docs/screenshots/popover-machines-light.png)

<a id="mcp"></a>

## エージェントを接続する

Settings で MCP を有効にし、Vibe Bar を起動したままにします。Claude Code では次のコマンドを実行します。その他のクライアントでは[セットアップガイド](docs/agent-setup/prompt.md)を利用できます。

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

「今週いちばんトークンを使ったモデルは？」と聞いてみてください。stdio ブリッジはローカルの Unix ソケットに接続します。セッション検索は個人的なテキストを返すことがあるため、信頼できるクライアントだけを接続してください。クォータの更新、スキルのインストール、メモリへの書き込みは、それぞれ個別に制御できます。

エージェント間でコンテキストを共有するには、**Workbench → Memory**（ワークベンチ → メモリ）で Obsidian の Vault を紐付けます。まず `memory.context` を呼び出し、`memory.search` で検索し、`memory.read` でノートを開きます。メモリへの書き込みは、エージェントに Vault を更新させたい場合にのみ有効にしてください。[メモリガイド](docs/memory-engine.md)

<a id="tools"></a>

## Vibe Bar が読み取るもの

| 対象 | クォータと状況 | コストとアクティビティ |
| --- | --- | --- |
| ChatGPT Agentic (Codex) | Codex のサブスクリプションウィンドウ、Spark、クレジット、リセットクレジット、OpenAI のサービス状況 | `~/.codex/sessions/**/*.jsonl` |
| Claude Code / Cowork | 5 Hours、Weekly、モデル別の週次ウィンドウ、Anthropic のサービス状況 | `~/.claude/projects/**/*.jsonl`、Claude.app の Cowork トランスクリプト |
| Gemini + AntiGravity | Gemini Web のクォータ、ローカルの AntiGravity language server のクォータ | ローカルの Gemini / AntiGravity 使用記録 |
| Grok + Grok Build | Grok のクォータ、Grok Build Models と Other Models、Grok Bot の週次クォータ、SpaceXSI + Grok Build のサービス状況 | ローカルの Grok 記録、Cursor アカウントの使用イベント。Cursor のセッションは `~/.cursor/chats` と `~/.cursor/projects/*/agent-transcripts` 以下のエージェントトランスクリプトから取得。Grok Bot のセッションは読み取り専用 |
| Devin | `devin` CLI のプランキャッシュから取得する Cognition の Daily と Weekly ウィンドウ、Devin のサービス状況 | `~/.local/share/devin/cli/sessions.db`（CLI と Devin アプリ）、モデル別にコストを算出 |
| Mistral Vibe | console.mistral.ai のブラウザセッションから取得する Mistral AI の Monthly ウィンドウ、Mistral のサービス状況 | `~/.vibe/logs/session/*/meta.json`、Mistral の API 料金でコストを算出。Vibe 3.1 の統合ストア（`~/.vibe/logs/session/unified/`）は読み取り専用セッションとして扱う |
| Muse Code | macOS で許可された後、`muse` CLI のログイン情報で読み取る Meta AI の 5 Hours と Weekly ウィンドウ、Meta Model API のサービス状況 | `~/.local/share/muse/sessions/**/session.jsonl` — トークン数。Meta の API 料金でコストを算出（サブスクリプションにトークン単位の請求はありません） |
| Muse | muse.ai のブラウザセッションから取得する Meta AI の Weekly ウィンドウとプラン。Web アプリ自身のサブスクリプションリクエストを使用（デプロイごとに変わる ID は muse.ai の公開スクリプトから見つけてキャッシュ）。公開のステータスページなし | Muse.app がキャッシュしたメインチャット（`~/Library/Caches/ConversationCache/hatch-*.json`）を読み取り専用セッションとして扱う — モデル名とトークン数がないため、コストなし |
| DeepSeek Harness、OpenCode、WorkBuddy、CodeBuddy Code | クォータの追跡なし | ローカルの応答から得たトークン数と、価格がわかる場合の推定コスト。WorkBuddy と CodeBuddy の使用量対応は暫定的なものです。 |
| Misc providers | 各プロバイダのコーディングプランまたはトークンプラン用エンドポイント | アダプタがローカル使用量を提供する場合を除き、クォータのみ |

Overview とプロバイダのページでは、Codex のクレジット残高を制限のリセットとは別に表示します。Claude では、プロモーションとして付与される Cloud と Duet のクレジット（Duet の週次枠に含まれる 24 時間の上限を含む）と、月ごとの追加利用分を取得できる場合があります。Claude Web を使う場合は、同じ組織の米ドル残高も `/prepaid/credits` から読み取ります。残高が空なら 0 と表示し、読み取れない場合は前回の残高を、取得からの経過時間と理由を添えて残します。Privacy Mode（プライバシーモード）では、これらの金額を表示しません。

プロバイダの仕様は予告なく変わります。Vibe Bar は更新エラーを隠さず表示し、最後に正常に取得したスナップショットを保持します。古いデータを更新成功として見せることはありません。

## その他のコーディングプラン

Misc ページでは、プロバイダごとに異なるクォータの意味を保ちながら、簡潔で見やすく表示します。対応するサービスは、Copilot、OpenCode Go、Ollama Cloud、OpenRouter、DeepSeek、Kilo、Kiro、Zhipu GLM、Xiaomi MiMo、Kimi、MiniMax、iFlytek Spark、Alibaba Bailian、Volcengine の Coding Plan と Agent Plan、Tencent Hunyuan、Baidu Qianfan、Warp などです。アプリ内の WebView でのサインイン、ブラウザの cookie のインポート、キーの貼り付けのうち、プロバイダのコンソールが対応している方法を使います。

表示したいプランは **Settings → Misc Providers**（設定 → その他のプロバイダ）で有効にします。

- **OpenCode Go** — サブスクリプションを契約しているワークスペースで、[Console](https://opencode.ai/console) → API → API keys を開きます。Models Read と Usage Read の権限を持つ個人用キーで十分です。デフォルトのカードは `OPENCODE_API_KEY` にも対応しています。キーが拒否された場合と、サブスクリプションが有効でない場合は、区別して表示します。
- **Vercel Token Pass** — 契約しているチームの [AI Gateway キー](https://vercel.com/~/ai-gateway/api-keys)を作成します。Token Pass 専用のキーも使えます。Vibe Bar はキーを[クレジット用エンドポイント](https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api)にのみ送信し、月ごとの付与額と、5 時間のウィンドウがある場合はそれも表示します。Plus には 5 時間の上限がありません。通常の Gateway 残高は別に扱います。
- **Xiaomi MiMo** — [Token Plan のページ](https://mimo.mi.com/platform/console/plan-manage)でサインインし、現在のセッションをインポートします。以前のドメインの cookie では、このコンソールの認証はできません。
- **Ollama** — [Usage](https://ollama.com/settings) でサインインします。週次の上限でセッションがブロックされると、プロバイダが示す再開時刻をカードに表示します。

![Ollama、Zhipu GLM、Kimi、MiniMax のプランウィンドウ](docs/screenshots/popover-misc-light.png)

## スクリーンショットについて

これらのスクリーンショットは 2026 年 12 月 20 日に、リリースビルドの**デモモード**で撮影しました。[`Scripts/demo_home.py`](Scripts/demo_home.py) が生成した専用のホームディレクトリを使用しています。クォータ、予測、コスト、台帳の数値は、メンテナー 1 名の実際の使用量をコピーしたものです。アカウント ID、マシン名、パス、セッション、cookie、キーチェーン項目など、個人の特定につながるものはすべて置き換えるか、架空のものにしています。このディレクトリの外に出る更新処理もすべて無効です。エージェントのセッションとスキルは撮影用に作成しました。[`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh) は、各画面をライトとダークの両方の外観で開き、単色の背景の上で撮影します。切り替えは `DemoMode.swift` が担います。

<a id="privacy"></a>

## プライバシーとローカルデータ

Vibe Bar には、テレメトリの仕組みも、平文データを扱うホスト型の分析バックエンドもありません。ローカルとリモート Probe の使用量分析は、この Mac の中で完結します。任意で利用するホスト型のアカウント／制御サービスが保存するのは、ワークスペース、登録、Relay ディレクトリ、監査のメタデータだけです。派生データは次の場所に保存します。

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
├── sync/               （デバイス同期）
├── cost_history.json
├── eink_state.json
├── memory/             （紐付けた Vault ごとのインデックス、利用回数、状態）
├── model_usage.json
├── session_insights.json
├── quota_alert_state.json
└── mcp.sock            （アプリの実行中のみ存在、モード 0600）
```

- OAuth の更新時に、Codex と Grok の認証情報ファイルを書き換えることがあります。スキャンではトランスクリプトを変更しません。明示的に変換を実行すると、新しいセッションを作成します。削除には可能な限りゴミ箱を使い、完全に削除する前には確認を求めます。書き出したファイルは、指定した場所に保存します。
- スキルマネージャーが書き込むのは、`~/.agents/skills/`、管理対象である 6 つのハーネスのスキルルート、および Codex/Claude/Gemini/Grok/Muse Code/Mistral Vibe のユーザー設定にあるスキル専用の限られたフィールドです。設定を変更する際は、必ず `~/.vibebar/skill_backups/` にバックアップします。
- **Grok Build デスクトップの使用量**は、Settings → SpaceXSI で Cursor の `stop` コマンドを承認した時点から記録を始めます。完了したターンをローカルのキューに記録し、台帳へのコミット後に取り除きます。記録するのは、トークン数、モデル、ターン ID、セッション ID、時刻、状態などです。メッセージ本文とワークスペースのパスは破棄します。不明なモデルはトークン数だけを集計します。フックまたは SpaceXSI をオフにすると、検証済みのターンを処理し終えてから、一意に一致するエントリを `~/.cursor/hooks.json` から削除します。重複して一致するエントリは、確認できるようそのまま残します。CLI の収集は引き続き `usage.json` から行います。Cursor IDE と CLI もこのコマンドを実行しますが、それらのイベントは無視します。ユーザーフックを追加すると、Grok Build が信頼の確認を求めるフォルダが増えます。未検証の stop イベントは最長 7 日間再試行します。受信キューがいっぱいになると、切り捨てが発生したことを Settings に表示します。Privacy Mode では収集を停止し、受信キューを消去します。過去のデスクトップのターンは、さかのぼって取り込みません。
- Library が書き込むのは、対応するネイティブ設定ファイル内で選択した MCP エントリ、選択したグローバル指示ファイルまたは自身が所有するリンク、エージェントのフォルダ内で自身が作成したかユーザーが管理対象に加えたサブエージェントとスラッシュコマンドのファイル（ユーザーが変更したファイルには書き込みません）、正確なコマンドをユーザーが確認した後に書き込んだフックのエントリ、指示ファイル内にある自身のマーク付きブロックだけです。無関係なフィールドは保持し、所有者だけが読める非公開のバックアップを `~/.vibebar/agent_library/` に保存します。一覧の取得は読み取り専用で、MCP サーバーを起動しません。リンクされたスキルのソースツリーは、引き続き元の所有者が管理します。
- 共有メモリが読み取るのは、紐付けた Obsidian Vault だけです（候補を表示するために Obsidian の Vault 一覧も読み取ります）。書き込み先もその Vault に限られます。対象は、`notes/` 以下の新規ノート、ツール呼び出しで指定されたノートの front matter フィールド、ハブのマーク付きブロック、`_system/BRIEF.md` と分離された各ドメインの `_BRIEF.md`、`_system/memory.json`、空の Vault を初期化する際のビューです。`.obsidian/` などのドットフォルダには書き込まず、シンボリックリンクも経由しません。エージェントによる書き込みは、許可している間だけ行えます。ノートの本文はログに残しません。
- Vibe Bar が所有する cookie とプロバイダの秘密情報は、バージョン管理された 1 つのキーチェーン Vault にまとめて保存します。秘密情報ごとに項目を分けて、そのたびに確認を求めることはありません。
- 電子ペーパーへの配信では、キーを追加して有効にすると、選択した数値を送信します。パネルにはローカル API がないため、描画した各スライドを Dot. API キーとともに `dot.mindreset.tech` へ送信し、そこからデバイスに描画します。キーはキーチェーン Vault に保存します。`eink_state.json` に残すのは、最後に描画した内容のハッシュと、パネルが最後に報告した状態です。
- モデル機能（Settings › Models）はデフォルトでオフです。オンにし、エンドポイントを追加して用途に割り当て、データの種類（メタデータのみ、メモリノート、セッションの抜粋。いずれもオンにするまでは無効）を許可するまで、何も送信しません。許可後のリクエストに含まれるのは、各機能が指定したテキストだけです。送信先は入力したベース URL（`https`、またはこの Mac のループバック宛ての `http`）に限られ、リダイレクトには従わず、cookie も送信しません。エンドポイントのキーはキーチェーン Vault から取得して付加します。Privacy Mode とデモモードでは、すべてのリクエストを停止します。リクエストとレスポンスの本文は、ディスクにもログにも書き込みません。`model_usage.json` が保持するのは、当日のリクエスト数とトークン数、最後のエラーの種別だけです。**Test Connection**（接続テスト）は決まった 1 文を送信します。セッションインテリジェンスの各機能には、個別のスイッチ（デフォルトはオフ）と 1 日あたりのリクエスト上限があり、送信する内容は次のものに限られます。セッション状態の判定には、エージェントの最後のメッセージの末尾（最大 600 文字、秘密情報とメールアドレスはマスク済み）を送ります（*セッションの抜粋*）。作業カテゴリの分類にはタイトル、プロジェクトのフォルダ名、ブランチ名、操作回数を、スキルの診断にはスキルの名前と説明を、プロジェクトの提案にはセッションのタイトルと使用したパス（ホームは `~` と表記）を送ります（*メタデータのみ*）。メモリエンジンにはメモリノートのテキストを送ります（*メモリノート*）。`session_insights.json` に保存するのは、件数、判定結果、承認または無視した提案だけで、送信した内容は保存しません。
- デバイス同期はデフォルトでオフです。ワークスペースに参加すると、エンドツーエンドで暗号化したデバイスの状態、使用量、クォータのスナップショット、最近のセッションのメタデータを、そのワークスペースの Relay に送信します。クォータの記録では、ワークスペース固有の鍵によるハッシュでアカウントを識別します。除外したディレクトリは、使用記録のプロジェクト欄を隠し、セッション同期ではセッション全体を送信しません。トランスクリプトの共有と事前送信は、それぞれ個別に有効にします。残高、付与額、支出、リセットクレジット、金額ベースのクォータは、クォータ同期の中でさらに別の設定になっており、同意するまでオフです。オフにすると、これらを含まない記録を直ちに公開します。同期の一時停止中も同様です。共有する抜粋は、秘匿処理済みのテキストと短いツールプレビューで構成され、90 日後に期限切れになります。プロバイダの認証情報、リカバリーキー、生ログはローカルに残ります。対象となるスキル、共有のグローバル指示セクション、許可リストにある表示設定の同期は、それぞれ個別に有効にできます。新しいスキルは、確認してからでないとインストールしません。Relay から見えるのは転送に関するメタデータで、デバイスの認証にはワークスペースの bearer を使います。使用量の明細は最長 400 日間保持します。ネイティブの使用 ID がないリクエストは、報告したデバイスごとに数えます。Privacy Mode とデモモードではデバイス同期を一時停止します。Relay の運営者がグループを一時停止した場合、データはすべて各デバイスに残り、再開されると同期も自動的に続行します。
- Vibe Bar リレーで最初のグループを作成するかどうかは、自分で選べます。この方法を選んで **Sign In with GitHub**（GitHub でサインイン）を押すまで、コントロールプレーン（`vibebar.aqor.io`、または **Use a different control center**（別のコントロールセンターを使う）で入力した接続先）には何も送信しません。GitHub へのサインインはシステムの Web シートで行い、コントロールプレーンが独自のサインイントークンをこの Mac に発行します。Vibe Bar が GitHub のトークンを見ることはありません。発行されたトークンはキーチェーン Vault に保存します。グループの作成時に送信するのは、このトークン、この Mac の公開鍵 2 つ、選択したリージョン、ランダムなリクエスト ID です。使用量、秘密鍵、リカバリーキーをコントロールプレーンに送ることはありません。その後、デバイスは上記のとおりエンドツーエンド暗号化でリレーと通信します。リージョンの選択時には、候補の各リレーに `/health` リクエストを 3 回送って応答時間を測ります。**Sign Out**（サインアウト）はトークンを失効させて削除します。Privacy Mode では、コントロールプレーンに接続せず、削除だけを行います。
- Vibe Bar がこのほかに外部へ送信するものは限られており、いずれもユーザーの操作や設定で始まります。スキルの検索では、検索語を `skills.sh` に送信します。Check Updates（更新を確認）、または任意で有効にする毎日の確認（デフォルトはオフ）では、インストール済みスキルの各リポジトリがどのコミットにあるかを `api.github.com` と `github.com` に問い合わせ、変更のあったアーカイブだけをダウンロードします。送信するのはリポジトリ名とブランチだけです。リモートマシンの登録では、その名前と公開鍵を送信します。リモート同期では受信確認のカーソルを Relay に送信しますが、Relay は転送するペイロードを読み取れません。プロバイダの更新では、設定したプロバイダに自分の認証情報を送信するだけで、それ以外は送りません。
- クォータ通知は任意のシステム通知で、オンにするまで無効です。この Mac の macOS が表示し、ほかの場所には送信しません。通知に含まれるのはプロバイダ、ウィンドウ、数値で、メールアドレス、アカウント ID、トークンは含みません。Privacy Mode では金額も省きます。送信済みの通知は `quota_alert_state.json` に記録します。
- プロバイダに許可する出口リージョンを指定すると、Vibe Bar はまず、そのプロバイダ自身のサイトに、どの国からの接続に見えるかを問い合わせます。このリクエストに認証情報は含めません。その国がリストにある場合だけ更新します。国はメモリ内にのみ保持し、IP アドレスは保持しません。Google など、この情報を提供しないプロバイダは検証できないため、通常どおり更新します。デフォルトはオフです。
- Privacy Mode を有効にすると、派生したコストデータを消去し、有効な間はコスト履歴をディスクに残しません。保持期間は設定でき、Cost Data（コストデータ）は手動でも消去できます。

Vibe Bar は、ブラウザからのインポートとローカルの AntiGravity の検出のため、App Sandbox を使わずに動作します。ファイルアクセスの詳細は[プロジェクトガイド](AGENTS.md)を参照してください。

<a id="cost-data-recovery"></a>

### ローカルのコストデータを復旧する

`scan_cache/` と同じ階層にある `scan-cache-*.seen` マーカーは、どのツールにスキャンキャッシュが存在したかを記録しています。マーカーを残したままディレクトリだけを削除すると、Vibe Bar は一部のデータを失った状態からの復旧モードに入り、該当するツールの過去のコスト補正を一時停止します。チャットログがどのセッションをカバーしていたかの記録が失われた場合は、Gemini CLI の使用量の更新も一時停止します。

`scan_cache/` と対応するマーカーは、Vibe Bar を終了してから、まとめてバックアップまたは復元してください。最初からやり直すには、**Settings → Cost Data → Clear cost data**（設定 → コストデータ → コストデータを消去）を選び、続けて **Rescan cost logs**（コストログを再スキャン）を実行します。この操作は、派生したローカルのコスト履歴を消去します。再構築できるのは、元のログにまだ残っている使用量だけです。

<a id="build"></a>

## ソースからビルドする

VibeBarApp がネイティブの画面を、VibeBarCore が集計と保存を担当します。セッションの解析とローカル MCP の通信には [agent-session-kit](https://github.com/AstroQore/agent-session-kit) を使用しています。ビルドに組み込まれたバージョンは **Settings → System → Components**（設定 → システム → コンポーネント）で確認できます。

必要な環境：macOS 26 以降、Xcode 26、Swift 6.2 以降。

```bash
git clone https://github.com/AstroQore/vibe-bar.git
cd vibe-bar
swift test
./Scripts/build_app.sh release
open ".build/Vibe Bar.app"
```

パッケージには、実行ファイルの `VibeBar` と、テスト可能なライブラリの `VibeBarCore` が含まれます。パッケージングスクリプトは `.build/Vibe Bar.app` を組み立て、リソースと Sparkle フレームワークをコピーし、バンドルにアドホック署名を行います。

## コントリビューション

Mac アプリは CalVer の `YY.MMDD.R` を採用しています（Asia/Shanghai、UTC+8）。Main と Dev は、毎日 1 から始まる共通のカウンターを使い、公開済みのリリースだけを数えます。たとえば、`v26.1226.1-dev.129` の次が `v26.1226.2` になることがあります。Sparkle は、増加していく整数のビルド番号を比較します。共有ライブラリは引き続き SemVer を使います。リリースのチェックリストは [Releasing](RELEASING.md) を参照してください。

- [CONTRIBUTING.md](CONTRIBUTING.md) — 人間のコントリビューター向けの簡潔なガイド。
- [AGENTS.md](AGENTS.md) — コーディングエージェント向けの、リポジトリの完全なルール。
- [AGENT-PR.md](AGENT-PR.md) — ブランチの作成、検証、プッシュ、PR の作成。
- [AGENT-DEPLOY.md](AGENT-DEPLOY.md) — ビルド、パッケージング、検証と、任意で行う Mac へのインストール。
- [SECURITY.md](SECURITY.md) — 秘密情報を公開せずに脆弱性を報告する方法。

プロバイダの API とクォータの仕様は頻繁に変わります。対象を絞ったアダプタ、フィクスチャ、UI の改善を歓迎します。

## 謝辞

Vibe Bar は独立したプロジェクトですが、コーディングエージェントのコミュニティが公開してきた成果に支えられています。

- [CodexBar](https://github.com/steipete/CodexBar) は、macOS のメニューバーでクォータを確認する体験について、主要な技術的参考にしたプロジェクトです。ブラウザの cookie とキーチェーンに関するいくつかのユーティリティ、一部のプロバイダの挙動、AntiGravity のローカル検出の流れは、CodexBar から改変して取り入れるか、参考にして再実装しました。
- [CC Switch](https://github.com/farion1231/cc-switch) は、統合されたスキル管理のワークフローの参考になりました。既存のエージェント横断のスキル配置との相互運用でも、引き続き参考にしています。使用統計のページは、リクエストごとの速度と最初のトークンまでの時間を示すリクエストログ、プロバイダ別・モデル別の内訳を備えており、Workbench の Usage ページが目標とする基準です。
- [Magpie](https://github.com/yetone/magpie) は、Workbench のうちクォータ以外の多くの部分で参考にしたプロジェクトです。セッションの閲覧とエージェント間の変換、Library のリソースモデル（ソース、エージェントへの割り当て、変更ごとの所有者。フック、管理対象の指示ブロック、エージェント自体に付属するものの読み取り専用一覧を含む）、エージェント自身の設定ロックを尊重し、すべての状態ファイルについて最後に正常だったコピーを残す習慣、テキストを優先した MCP セッションツールの形、共有メモリを MCP でエージェントに提供するという発想、使用量ページのレイアウトが、いずれも Vibe Bar の対応する部分に生かされています。[docs/agent-library.md](docs/agent-library.md) と [docs/memory-engine.md](docs/memory-engine.md) を参照してください。Vibe Bar はこれらをネイティブに再実装し、必要なところでは異なる設計を採っています。メモリはユーザーが紐付けた Obsidian Vault に置き、リレーを経由するものはありません。
- [CodexBar との互換性に関するメモ](docs/CODEXBAR-COMPATIBILITY.md)には、プロバイダ移行の範囲、読み取り専用のブリッジ、CLI の役割を記録しています。
- [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) とそのエコシステムは、複数プロバイダの CLI アカウントとクォータのワークフローを理解する助けになりました。Vibe Bar は CLIProxyAPI を組み込まず、起動もせず、必要ともしません。
- [ccusage](https://github.com/ccusage/ccusage) は、ローカルセッションのコスト解析と価格の扱い方の参考になりました。
- [LiteLLM](https://github.com/BerriAI/litellm)、[models.dev](https://github.com/anomalyco/models.dev)、[Portkey Models](https://github.com/Portkey-AI/models) は、Vibe Bar がコストの算出のために取得して統合する、公開のモデル価格カタログを管理しています。[AstroQore VibeBar Model Pricing](https://github.com/AstroQore/vibebar-model-pricing) には、Vibe Bar 固有の小さな補足データと、誤った公開価格より優先する少数の訂正を収録しています。

Vibe Bar は、ローカルのブラウザ cookie へのアクセスに [SweetCookieKit](https://github.com/steipete/SweetCookieKit) を、署名付きのアプリ更新に [Sparkle](https://github.com/sparkle-project/Sparkle) を直接使用しています。関係とライセンスの詳細は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。該当するライセンスの全文は [Resources/ThirdPartyLicenses](Resources/ThirdPartyLicenses) にあり、パッケージ化したアプリバンドルにも含まれます。これらのプロジェクトは Vibe Bar から独立しています。ここでの謝辞は、提携や推奨を意味するものではありません。

## ライセンス

Vibe Bar は [GNU Affero General Public License v3.0 only](LICENSE) の下で提供されています。

[`Sources/VibeBarSyncKit`](Sources/VibeBarSyncKit) の同期カーネルだけは例外です。他のクライアントがプロトコル層を共有できるよう、このディレクトリは [Apache License 2.0](Sources/VibeBarSyncKit/LICENSE) で提供されています。このディレクトリへのコントリビューションには Apache-2.0 が、それ以外の場所へのコントリビューションには AGPL-3.0 が適用されます。

## Star の推移

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star 数の推移グラフ">
  </a>
</p>
