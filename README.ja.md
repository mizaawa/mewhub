<!--
NOTE FOR AI AGENTS & MAINTAINERS:
Do NOT append changelogs, release notes, or per-version history to README.md / README.zh-CN.md / README.ja.md.
Put release notes exclusively in docs/releases/vX.Y.Z.md and GitHub Releases.
Only make lightweight updates here if architecture, supported platforms, or deployment methods change, and keep EN / ZH / JA in sync.
See AGENTS.md for full documentation rules.
-->

<p align="center">
  <a href="README.md">English</a> &nbsp;·&nbsp; <a href="README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <strong>🌐 日本語</strong>
</p>

<p align="center">
  <a href="https://zakoapi.ai/">
    <img width="100%" alt="ZaKoAPI · 1つのAPIキーで、500+の最先端AIモデルへ · GPT · Claude · Gemini · Grok" src="docs/assets/zakoapi-banner-ja.png" />
  </a>
</p>

<h2 align="center">
  <img src="assets/providers/zako.png" width="30" height="30" align="absmiddle" alt="ZaKoAPI" />
  &nbsp;<a href="https://zakoapi.ai/">ZaKoAPI · 公式パートナー AI ゲートウェイ — zakoapi.ai ↗</a>
</h2>

<p align="center">
  <strong>1つのAPIキーで、世界トップクラスの500+ AIモデルを自在に。</strong><br />
  複数の月額サブスクリプションや、単一アカウントのレート制限から解放されます。<br />
  <strong>40以上の厳選プール・500以上のモデル</strong>（GPT、Claude、Gemini、Grok、DeepSeek、Kimi、MiniMax、GLM、Qwen、さらに110+の画像・動画生成モデル）を完全従量課金で統合利用できます。
</p>

<p align="center">
  <a href="https://zakoapi.ai/"><img src="https://img.shields.io/badge/%E5%85%AC%E5%BC%8F%E3%82%B5%E3%82%A4%E3%83%88_zakoapi.ai-3F3420?style=for-the-badge&amp;logo=rocket&amp;logoColor=white" alt="公式サイト zakoapi.ai" /></a>
  &nbsp;
  <a href="https://zakoapi.ai/model-plaza"><img src="https://img.shields.io/badge/%E3%83%A2%E3%83%87%E3%83%AB%E4%B8%80%E8%A6%A7_%C2%B7_500%2B_%E3%83%A2%E3%83%87%E3%83%AB-7E5600?style=for-the-badge&amp;logo=googlegemini&amp;logoColor=white" alt="モデル一覧・料金" /></a>
  &nbsp;
  <a href="https://zakoapi.ai/keys"><img src="https://img.shields.io/badge/API%E3%82%AD%E3%83%BC%E3%82%92%E7%99%BA%E8%A1%8C-B8860B?style=for-the-badge&amp;logo=keycdn&amp;logoColor=white" alt="APIキーを発行" /></a>
</p>

<table>
  <thead>
    <tr>
      <th>比較項目</th>
      <th>各社の公式サブスクリプション</th>
      <th>ZaKoAPI (<a href="https://zakoapi.ai/">zakoapi.ai</a>)</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><strong>💰 料金体系</strong></td>
      <td>使わない月も固定の月額課金</td>
      <td><strong>完全従量課金</strong>——手軽な低倍率プール（<code>0.03×</code>〜）から高キャッシュ安定プール・公式キー枠まで柔軟に選択可能</td>
    </tr>
    <tr>
      <td><strong>🧠 対応モデル</strong></td>
      <td>単一プロバイダーに固定</td>
      <td><strong>40+プール / 500+モデル</strong>：GPT、Claude、Gemini、Grok、DeepSeek、Kimi、MiniMax、GLM、Qwen、さらに110+の画像・動画生成モデル</td>
    </tr>
    <tr>
      <td><strong>⚡ 安定性・キャッシュ</strong></td>
      <td>単一アカウントのレート制限で停止しがち</td>
      <td><strong>マルチアカウントプール・高キャッシュヒット・自動フェイルオーバー</strong>で、高負荷なコーディングエージェントにも最適</td>
    </tr>
    <tr>
      <td><strong>🔌 プロトコル・連携</strong></td>
      <td>ツールごとにキーと管理画面が分散</td>
      <td><strong>1つのキー・1つのダッシュボード</strong>で上限と利用統計を一元管理。<strong>OpenAI</strong>（<code>/v1/responses</code>・<code>/v1/chat/completions</code>）・<strong>Anthropic</strong>・<strong>Gemini</strong> にネイティブ対応し、MewHub、Claude Code、Codex CLI、Gemini CLI、OpenCode、Cursor、Windsurf、Cline、Roo Code、Cherry Studio、Dify、Coze ですぐに利用可能</td>
    </tr>
  </tbody>
</table>

> [!TIP]
> **MewHub なら設定ゼロで即利用：** Zako AI は**公式パートナー**として標準組み込み済みです（エンドポイントは `https://api.zakoapi.ai`、`/v1` サフィックス不要、`/usage` 残高表示対応）。**初回オンボーディング3ページ目**または**「設定 → プロバイダー → Zako AI」**にAPIキーを貼り付けるだけで、**AIチャット**と**リモートクラウド開発エージェント**の両方をすぐ動かせます。
>
> **他のクライアントで使う場合：** OpenAI互換クライアントの Base URL に `https://api.zakoapi.ai/v1` を設定し（Anthropic / Gemini 用エンドポイントはコンソールで確認可能）、[zakoapi.ai/keys](https://zakoapi.ai/keys) で発行したキーを入力してください。

---

<div align="center">
  <img src="assets/images/icon.png" width="108" alt="MewHub" />
  <h1>MewHub</h1>
  <p>
    <strong>全プラットフォーム対応 AI チャット＆リモートクラウド開発スタジオ</strong><br />
    <em>柔らかなミルクホワイトの空間で、深い思考とリモート開発をひとつに。</em>
  </p>
  <p>
    <a href="https://github.com/mizaawa/mewhub/actions/workflows/ci.yml"><img src="https://github.com/mizaawa/mewhub/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
    <a href="https://github.com/mizaawa/mewhub/releases/latest"><img src="https://img.shields.io/github/v/release/mizaawa/mewhub?include_prereleases&amp;style=flat-square&amp;color=B87B5A" alt="Release" /></a>
    <img src="https://img.shields.io/badge/%E5%AF%BE%E5%BF%9C%E7%92%B0%E5%A2%83-Android%20%7C%20iOS%20%7C%20Windows%20%7C%20Linux%20%7C%20macOS-6E5A4F?style=flat-square" alt="対応プラットフォーム" />
    <img src="https://img.shields.io/badge/%E6%8A%80%E8%A1%93%E6%A7%8B%E6%88%90-Flutter%20%26%20Go-02569B?style=flat-square" alt="Flutter and Go" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/%E3%83%A9%E3%82%A4%E3%82%BB%E3%83%B3%E3%82%B9-AGPL--3.0-4A7C59?style=flat-square" alt="AGPL-3.0" /></a>
  </p>
  <p>
    <a href="#mewhub-の強み"><strong>強み</strong></a> ·
    <a href="#アーキテクチャ"><strong>構成</strong></a> ·
    <a href="#主な機能"><strong>主な機能</strong></a> ·
    <a href="#リモートワークモード"><strong>ワークモード</strong></a> ·
    <a href="#セキュリティとプライバシー"><strong>安全性</strong></a> ·
    <a href="#クイックスタート・インストール"><strong>インストール</strong></a> ·
    <a href="#開発ガイド"><strong>開発</strong></a>
  </p>
</div>

---

## MewHub の強み

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🎨 5プラットフォーム統一の洗練されたネイティブ体験</h3>
      <a href="https://github.com/rikkahub/rikkahub">RikkaHub</a> に着想を得て Flutter で独立開発した、<strong>Android・iOS・Windows・Linux・macOS</strong> 対応クライアント。温かみのあるミルクホワイト調と6種のアクセントカラー、滑らかなアニメーション、モバイルジェスチャー、タブレット2ペイン、デスクトップ折りたたみ3ペインを備えています。
    </td>
    <td width="50%" valign="top">
      <h3>💻 チャットとクラウド開発エージェントを瞬時に切替</h3>
      <kbd>Ctrl/Cmd</kbd>+<kbd>Shift</kbd>+<kbd>W</kbd> で<strong>リモートワークモード</strong>へ移行。自分の VPS・NAS・Docker 上で独立稼働する <strong>Codex CLI</strong>・<strong>Claude Code</strong>・<strong>OpenCode</strong> を遠隔操作でき、SSH 自動デプロイ、Diff レビュー、Shadow Git ロールバックまで完結します。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🔐 ゼロリーク暗号化ボールト＆ローカルファースト</h3>
      ローカルの認証情報は OS キーチェーン / Android Keystore に保存し、解析・広告は一切なし。リモート連携は <strong>X25519 + HKDF-SHA256 + AES-256-GCM + Ed25519</strong> でエンドツーエンド暗号化され、サンドボックス内のエージェントは一時擬似トークン（<code>mht_v1.*</code>）しか受け取りません。
    </td>
    <td width="50%" valign="top">
      <h3>🧠 4プロトコル完全対応＆繊細な推論強度コントロール</h3>
      <strong>OpenAI Chat</strong>・<strong>OpenAI Responses</strong>・<strong>Anthropic Messages</strong>・<strong>Google Gemini</strong> のストリーミングをネイティブ実装。モデルごとの推論強度（<code>Auto</code> → <code>Max</code>、GPT 専用 <code>Persistent</code>）を各ベンダー仕様へ自動変換し、複数ターンのツール呼び出しでも署名・暗号化推論を維持します。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🧩 拡張性の高いエージェント基盤＆ローカル2D/3D描画</h3>
      キーレス Bing を含む 11種以上の Web 検索・ページ取得・長期記憶を備えたツールループ、チャット内からライブ操作できる <strong>Streamable HTTP / SSE 対応 MCP</strong>、外部サービス不要の<strong>2D/3D 座標プロット</strong>、SillyTavern V1–V3 カード・ワールドブック取り込みに対応。
    </td>
    <td width="50%" valign="top">
      <h3>⚡ 読書体験と日常の快適さを追求した設計</h3>
      約 42fps の文字単位ストリーミング表示、左スワイプで開く検索可能な<strong>会話マップ</strong>、インライン選択＆ Markdown / PNG 書き出し、バックグラウンド並列生成、SQLite WAL＋O(1) 差分リデューサー、選択式 WebDAV / 複数QRコード移行を搭載。
    </td>
  </tr>
</table>

---

## アーキテクチャ

```mermaid
flowchart LR
    Client["MewHub クライアント (Android / iOS / Desktop)"]

    subgraph Chat["チャットモード"]
        Proto["4種ネイティブプロトコル (OpenAI / Responses / Claude / Gemini)"]
        Tools["ローカルツール＆2D/3Dプロッター"]
        MCP["リモート MCP (Streamable HTTP / SSE)"]
    end

    subgraph Work["リモートワークモード (セルフホスト)"]
        Daemon["mewhubd ゼロリークボールト＆ブリッジ"]
        Codex["Codex CLI (:8443)"]
        Claude["Claude Code (:8445)"]
        OpenCode["OpenCode (:8447)"]
    end

    Client --> Proto
    Client --> Tools
    Client --> MCP
    Client -- "X25519 + AES-256-GCM (E2EE)" --> Daemon
    Daemon -- "mht_v1.* 擬似トークン" --> Codex
    Daemon -- "mht_v1.* 擬似トークン" --> Claude
    Daemon -- "mht_v1.* 擬似トークン" --> OpenCode
```

---

## 主な機能

### 💬 マルチプロトコルチャット＆推論コントロール
- **4種のネイティブストリーミング**：OpenAI Chat Completions、OpenAI Responses、Anthropic Messages、Google Gemini。
- **あらゆる互換ゲートウェイに対応**：Base URL・パス・ヘッダー・ボディの自由カスタマイズ、複数キーのローテーション、残高照会に対応。Zako AI・OpenAI・Anthropic・Gemini・DeepSeek・OpenRouter・SiliconFlow・Moonshot・Bailian・Volcengine・Zhipu・xAI の **12種のプリセット**とローカル Ollama を標準内蔵。
- **モデル別推論強度**：6段階スライダー（`Auto` / `Low` / `Medium` / `High` / `XHigh` / `Max`）と GPT 専用 `Persistent` モードを搭載（非対応段階は自動フォールバック）。Claude adaptive thinking、OpenAI `reasoning.effort` / `experimental.persistent`、Gemini `thinkingConfig`、DeepSeek/Qwen/GLM/Kimi の切替を自動変換し、思考ログの折りたたみと暗号化推論・署名の保持を実現。
- **モデル組み込み機能**：OpenAI / Claude / Gemini ネイティブ Web 検索、Gemini URL コンテキスト、画像生成。

### 🧰 ツールループ・MCP・2D/3D描画・マルチモーダル
- **エージェントツールループ**：実行前確認のオン・オフが可能。**11種以上の検索エンジン**（キーレス Bing、Tavily、Exa、Brave、Serper、Jina、Zhipu、Bocha、Perplexity、SearXNG、LinkUp）、Web ページ読み取り、長期記憶、計算機、時刻、クリップボード、デバイス情報に対応。
- **リモート MCP**：Streamable HTTP / SSE サーバーのツール単位トグル、入力欄「+」内のライブ接続状態ドロワー、セッション期限切れ時の自動再接続。
- **デバイス内 2D/3D 座標プロット**：外部画像APIを使わず、関数・円錐曲線・漸近線・線分・3D 曲面・座標点を端末側で深度ソート描画。全画面で回転・平行移動・ピンチ拡大・数式/範囲編集が可能。
- **マルチモーダル＆ドキュメント**：画像・カメラ・PDF / Word / PPT / Excel / EPUB / ソースコード（ローカルテキスト抽出）に対応。自由/原寸/1:1/4:3/3:4/16:9/9:16 比率・回転・ピンチズーム対応の画像クロッパーを搭載。

### 📖 快適な読書体験・アシスタント・バックアップ・デスクトップ
- **読書＆表示体験**：入力欄の背後まで広がる本文、フローティング追従サジェスト、サブタイトルタップでのモデル切替、約 42fps の滑らかなストリーミング描画（途中停止とシームレスな続行に対応）、バックグラウンド並列生成と Android 完了通知。長押しでインライン選択（表示文字の**コピー** / Markdown 全体の**すべてコピー** / **すべて選択**）、左スワイプで検索可能な全画面**会話マップ**、Markdown / PNG 書き出し（思考過程は既定で除外）。
- **会話・ストレージ管理**：ピン留め、スワイプ削除＆元に戻す、アシスタント別ハイライト検索、分岐・フォーク・お気に入り・コンテキスト圧縮・会話別使用量パネル、およびストレージ管理（一括削除・孤立添付ファイル整理・キャッシュリセット・SQLite `VACUUM`）。
- **アシスタント＆ SillyTavern**：システムプロンプト変数、挨拶・プリセットメッセージ、正規表現置換、ワールドブック、モード注入、定型文ドロワー、**SillyTavern V1–V3 キャラクターカード（PNG / JSON）とワールドブックのインポート**。
- **バックアップ＆設定移行**：選択式 **WebDAV** バックアップ（フル / ライトプリセット、Isolate ZIP 圧縮、一時エラー自動リトライ）と複数枚 `MEWCFG1` QR コード移行（RikkaHub `ai-provider:v1:` 形式互換、デスクトップではテキスト貼付 / JSON インポート対応）。
- **デスクトップ3ペイン＆ショートカット**：Windows / Linux / macOS 向け折りたたみ3ペインレイアウト、読みやすい中央カラム幅、ネイティブスクロールバー、右クリックメニュー、IME 対応の `Enter` 送信 / `Shift+Enter` 改行。

| ショートカット | 動作 |
| :--- | :--- |
| <kbd>Ctrl/Cmd</kbd> + <kbd>Shift</kbd> + <kbd>W</kbd> | チャットモード / リモートワークモード切替 |
| <kbd>Ctrl/Cmd</kbd> + <kbd>N</kbd> | 新規チャット / タスク作成 |
| <kbd>Ctrl/Cmd</kbd> + <kbd>,</kbd> | 設定を開く |
| <kbd>Enter</kbd> / <kbd>Shift</kbd> + <kbd>Enter</kbd> | 送信 / 改行（IME 安全） |

---

## リモートワークモード

**自分の Linux / macOS VPS・NAS・Docker ホスト**上で稼働する AI コーディングエージェントを、スマホやデスクトップから直接操作できます。ソースコードと計算資源はすべて自分のサーバーに留まります。

| エージェント | 既定 HTTPS/WSS | Watchdog (ローカル) | 既定ディレクトリ (Linux root) | 管理 CLI | マルチエージェント |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OpenAI Codex CLI** (`--agent codex`) | `:8443` | `127.0.0.1:8444` | `/opt/mewhub` | `mewhubctl` | `✦ Ultra` ＋ `Persistent` |
| **Anthropic Claude Code** (`--agent claude`) | `:8445` | `127.0.0.1:8446` | `/opt/mewhub-claude` | `mewhubctl-claude` | 独立 `UltraCode` トグル |
| **OpenCode** (`--agent opencode`) | `:8447` | `127.0.0.1:8448` | `/opt/mewhub-opencode` | `mewhubctl-opencode` | 独立 `UltraCode` トグル |

3つのエージェントはポート・データディレクトリ・systemd / launchd サービス・ペアリングカードが完全に分離されており、同一ホストで同時稼働できます。

- **ワンクリック SSH 自動デプロイ（`/work/deploy`）**：3エージェント切替カプセル、依存関係・CLI 自動導入、ファイアウォール遮断時の自動フォールバック保存、`MewHub-WorkPack` の A/B アトミック更新＆ロールバック保護に対応。
- **ゼロリーク E2EE ボールト＆ブリッジ**：プロバイダー、モデル別推論/能力設定、MCP、Skills、GitHub PAT を `X25519 + AES-256-GCM + Ed25519` でワンクリック同期。エージェントが実キーに触れることはありません。
- **開発フローを一貫支援**：プロジェクト/ブランチ切替、`_none` 一時ワークスペース、L0–L3 リスク承認（任意の `full_bypass` 含む）、サーバー管理 FIFO キュー＆全エンジン共通ステアリング、インライン状態表示、統合 **Project Changes** Diff サマリー、Shadow Git ワンクリック巻き戻し、ポートリバースプロキシプレビュー、ノード CPU / メモリ監視、3エンジン共通 AI タイトル自動生成。

📘 デプロイ・設計・運用の詳細ガイド：**[docs/work-mode.md](docs/work-mode.md#english-guide)**（英語 / 中国語）  
📋 更新履歴とリリースノートは **[GitHub Releases](https://github.com/mizaawa/mewhub/releases)** および **[docs/releases/](docs/releases/)** をご確認ください。

---

## セキュリティとプライバシー

- **OS レベルの秘密情報保護**：API キー、WebDAV パスワード、MCP ヘッダーは OS キーチェーン / Android Keystore に保存され、平文ファイルへ書き込まれません。
- **ローカルファースト＆ゼロテレメトリ**：データはすべてアプリサンドボックス内に保持されます。解析・広告はなく、通信先は設定したエンドポイントのみです。
- **厳格な通信保護＆ E2EE**：既定で HTTPS のみ許可（HTTP はローカルモデル用のループバックのみ）。自己署名ノードは TLS SPKI TOFU フィンガープリント検証と E2EE 同期に対応します。
- **必要な時だけ権限を要求**：カメラ・フォトライブラリ・通知は、該当機能を利用するタイミングでのみ確認します。

---

## クイックスタート・インストール

1. **ダウンロード**：**[GitHub Releases](https://github.com/mizaawa/mewhub/releases/latest)** から各プラットフォーム用パッケージを取得します。
2. **ゲートウェイ接続**：オンボーディング3ページ目に [ZaKoAPI](https://zakoapi.ai/keys) のキーを貼り付けるか、**「設定 → プロバイダー」**から任意のプロバイダーを追加します。
3. **利用開始**：すぐにチャットを始められるほか、<kbd>Ctrl/Cmd</kbd>+<kbd>Shift</kbd>+<kbd>W</kbd> で**ワークモード**へ切り替えて SSH からリモートエージェントを構築できます。

| プラットフォーム | リリースファイル形式 | 備考 |
| :--- | :--- | :--- |
| **Android** | `MewHub-<version>-android-arm64-v8a.apk` | 大多数の端末向け。迷ったら `*-universal.apk`（`.aab` も配布） |
| **iOS** | `MewHub-<version>-ios-unsigned.ipa` | 未署名。AltStore / SideStore / Sideloadly / TrollStore で署名して導入 |
| **Windows x64** | `MewHub-<version>-windows-x64.zip` | ポータブル ZIP（展開してそのまま起動） |
| **Linux x64** | `MewHub-<version>-linux-amd64.deb` / `MewHub-<version>-linux-x64.tar.gz` | Debian/Ubuntu 用 `.deb` パッケージ、または `mewhub` ランチャー・`install.sh`・`mewhub.desktop`・アイコン同梱のポータブル版 |
| **macOS** | `MewHub-<version>-macos.zip` | 未署名 `MewHub.app`。初回起動は右クリック → **開く**、または `xattr -cr MewHub.app` を実行 |

**リモートワークモードサーバー（Linux / macOS）：** アプリ内の **SSH 自動デプロイ** を推奨しますが、サーバー上で直接実行することも可能です：

```bash
# Codex CLI (:8443) を配置（--agent claude --port 8445 / --agent opencode --port 8447 にも対応）
curl -fsSL https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh | bash -s -- --agent codex --port 8443
```

---

## 開発ガイド

**必要環境：** Flutter `3.47+`、Dart `3.13+`、Go `1.24+`（`server/`）。Android 7.0+（API 24）、iOS 15.0+、Windows x64、Linux x64、macOS に対応（Windows / Linux のローカル DB には `sqflite_common_ffi` を使用）。

```bash
# Flutter クライアント
flutter pub get
flutter analyze
flutter test
flutter run

# Go リモートワークサーバー
cd server && go test -race ./...
```

<details>
<summary><strong>📦 メンテナー向けリリース手順・署名 Secrets</strong></summary>

> [!NOTE]
> **ドキュメント方針：** リリースノートやバージョン別ファイル一覧は `docs/releases/vX.Y.Z.md` と GitHub Releases のみに記載し、README には**追記しないでください**。アーキテクチャ・対応環境・デプロイ手順が変わったときだけ軽量に更新します（詳細は [AGENTS.md](AGENTS.md)）。

1. `pubspec.yaml` の `version` を更新します。
2. タグを作成してプッシュ：`git tag vX.Y.Z && git push origin vX.Y.Z`。
3. `Release` ワークフローが Android / iOS / Windows / Linux / macOS と4アーキテクチャの `MewHub-WorkPack`（Linux / macOS）をビルドし、統合 `SHA256SUMS.txt` と共にドラフトへアップロードしてサーバー側ダイジェストを検証後、自動公開します。WorkPack 単体のホットフィックスは `work-vX.Y.Z.N` タグで公開できます（`--latest=false` でアプリ側の更新判定には影響しません）。

特定プラットフォームのジョブだけ失敗した場合は Actions で再実行してください。ドラフトを手動で先行公開しないでください。公開済みアセットはワークフローから上書きされません。

初回リリース前に **Settings → Secrets and variables → Actions** へ以下の Secrets を登録してください（`main` ブランチ CI APK と Release APK / AAB は同一 JKS を共有し、必須項目のいずれかが欠けるとビルドは失敗します）：

| Secret | 説明 |
| :--- | :--- |
| `ANDROID_KEYSTORE_BASE64` | JKS ファイルの1行 Base64（PowerShell: `[Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path .\release.jks)))`） |
| `ANDROID_KEYSTORE_PASSWORD` | keystore パスワード |
| `ANDROID_KEY_ALIAS` | key エイリアス |
| `ANDROID_KEY_PASSWORD` | key パスワード |
| `WORKPACK_ED25519_PRIVATE_KEY` | *（任意）* WorkPack マニフェスト署名用 Ed25519 秘密鍵（Base64 または Hex）。未設定時は `.sig` 生成を自動スキップし、厳格な SHA-256 検証のみ維持します |

元の JKS とパスワードは必ずバックアップし、以降のリリースでも同一鍵を使い続けてください。一時的な debug 署名 APK からの移行時は一度だけアンインストールが必要ですが、その後は同一署名かつ `versionCode` が同等以上であれば上書き更新できます。PR では debug 署名のビルドチェックのみ実行され、配布用 APK はアップロードされません。

新規に JKS を作成する場合：

```bash
keytool -genkeypair -keystore release.jks -storetype JKS -alias mewhub -keyalg RSA -keysize 4096 -validity 10000
```

CI と Release ではビルド番号が別管理のため、チャネルをまたぐ更新時は新しい APK の `versionCode` がより大きいことを確認してください。

</details>

---

## ライセンスと謝辞

**[AGPL-3.0](LICENSE)** ライセンスの下で公開されています。

MewHub の機能設計は **[RikkaHub](https://github.com/rikkahub/rikkahub)**（AGPL-3.0）に着想を得ており、本リポジトリは独立したクロスプラットフォーム Flutter & Go 実装です。
