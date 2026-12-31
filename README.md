<!--
NOTE FOR AI AGENTS & MAINTAINERS:
Do NOT append changelogs, release notes, or per-version history to README.md / README.zh-CN.md / README.ja.md.
Put release notes exclusively in docs/releases/vX.Y.Z.md and GitHub Releases.
Only make lightweight updates here if architecture, supported platforms, or deployment methods change, and keep EN / ZH / JA in sync.
See AGENTS.md for full documentation rules.
-->

<p align="center">
  <strong>🌐 English</strong> &nbsp;·&nbsp; <a href="README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="README.ja.md">日本語</a>
</p>

<p align="center">
  <a href="https://zakoapi.ai/">
    <img width="100%" alt="ZaKoAPI · One Key, 500+ Frontier AI Models · GPT · Claude · Gemini · Grok" src="docs/assets/zakoapi-banner-en.png" />
  </a>
</p>

<h2 align="center">
  <img src="assets/providers/zako.png" width="30" height="30" align="absmiddle" alt="ZaKoAPI" />
  &nbsp;<a href="https://zakoapi.ai/">ZaKoAPI · Official Partner AI Gateway — zakoapi.ai ↗</a>
</h2>

<p align="center">
  <strong>One Key, All Frontier AI Models.</strong><br />
  Stop paying five idle monthly subscriptions or slamming into single-account rate limits.<br />
  Unlock <strong>500+ models across 40+ curated pools</strong> — GPT, Claude, Gemini, Grok, DeepSeek, Kimi, MiniMax, GLM, Qwen, plus 110+ image &amp; video generation models — all pure pay-as-you-go under a single API key.
</p>

<p align="center">
  <a href="https://zakoapi.ai/"><img src="https://img.shields.io/badge/Visit_zakoapi.ai-3F3420?style=for-the-badge&amp;logo=rocket&amp;logoColor=white" alt="Visit zakoapi.ai" /></a>
  &nbsp;
  <a href="https://zakoapi.ai/model-plaza"><img src="https://img.shields.io/badge/Model_Plaza_%C2%B7_500%2B_Models-7E5600?style=for-the-badge&amp;logo=googlegemini&amp;logoColor=white" alt="Model Plaza" /></a>
  &nbsp;
  <a href="https://zakoapi.ai/keys"><img src="https://img.shields.io/badge/Get_API_Key-B8860B?style=for-the-badge&amp;logo=keycdn&amp;logoColor=white" alt="Get API Key" /></a>
</p>

<table>
  <thead>
    <tr>
      <th>Dimension</th>
      <th>Official Subscriptions</th>
      <th>ZaKoAPI (<a href="https://zakoapi.ai/">zakoapi.ai</a>)</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><strong>💰 Pricing</strong></td>
      <td>Fixed monthly fees even when unused</td>
      <td><strong>Pure pay-as-you-go</strong> — tiered pools from budget rates (<code>0.03×</code> up) to high-cache stable &amp; official-key channels</td>
    </tr>
    <tr>
      <td><strong>🧠 Model Breadth</strong></td>
      <td>Locked to a single provider</td>
      <td><strong>500+ models across 40+ pools</strong>: GPT, Claude, Gemini, Grok, DeepSeek, Kimi, MiniMax, GLM, Qwen, plus 110+ image &amp; video generation models</td>
    </tr>
    <tr>
      <td><strong>⚡ Stability &amp; Caching</strong></td>
      <td>Single-account rate limits &amp; throttling</td>
      <td><strong>Multi-account pools, native high prompt caching &amp; auto-failover</strong> built for heavy coding agents</td>
    </tr>
    <tr>
      <td><strong>🔌 Protocols &amp; Clients</strong></td>
      <td>Fragmented keys and dashboards per tool</td>
      <td><strong>One key, one dashboard</strong> with quotas &amp; analytics; native <strong>OpenAI</strong> (<code>/v1/responses</code> &amp; <code>/v1/chat/completions</code>), <strong>Anthropic</strong> &amp; <strong>Gemini</strong> — plug-and-play with MewHub, Claude Code, Codex CLI, Gemini CLI, OpenCode, Cursor, Windsurf, Cline, Roo Code, Cherry Studio, Dify &amp; Coze</td>
    </tr>
  </tbody>
</table>

> [!TIP]
> **Built into MewHub with zero setup:** Zako AI is pre-configured as the **official partner** (`https://api.zakoapi.ai` — no `/v1` suffix needed, with native `/usage` balance tracking). Paste your key on **Onboarding Page 3** or **Settings → Providers → Zako AI** to power both **AI Chat** and **Remote Cloud Coding Agents** right away.
>
> **Using another client?** Point any OpenAI-compatible tool to `https://api.zakoapi.ai/v1` (or grab Anthropic / Gemini endpoints from the console) with a key from [zakoapi.ai/keys](https://zakoapi.ai/keys).

---

<div align="center">
  <img src="assets/images/icon.png" width="108" alt="MewHub" />
  <h1>MewHub</h1>
  <p>
    <strong>All-Platform AI Chat &amp; Remote Cloud Coding Studio</strong><br />
    <em>Fluid reasoning and remote engineering in one warm, milk-white space.</em>
  </p>
  <p>
    <a href="https://github.com/mizaawa/mewhub/actions/workflows/ci.yml"><img src="https://github.com/mizaawa/mewhub/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
    <a href="https://github.com/mizaawa/mewhub/releases/latest"><img src="https://img.shields.io/github/v/release/mizaawa/mewhub?include_prereleases&amp;style=flat-square&amp;color=B87B5A" alt="Release" /></a>
    <img src="https://img.shields.io/badge/Platforms-Android%20%7C%20iOS%20%7C%20Windows%20%7C%20Linux%20%7C%20macOS-6E5A4F?style=flat-square" alt="Platforms" />
    <img src="https://img.shields.io/badge/Stack-Flutter%20%26%20Go-02569B?style=flat-square" alt="Flutter and Go" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0-4A7C59?style=flat-square" alt="AGPL-3.0" /></a>
  </p>
  <p>
    <a href="#why-mewhub"><strong>Why MewHub</strong></a> ·
    <a href="#architecture"><strong>Architecture</strong></a> ·
    <a href="#features"><strong>Features</strong></a> ·
    <a href="#remote-work-mode"><strong>Work Mode</strong></a> ·
    <a href="#security--privacy"><strong>Security</strong></a> ·
    <a href="#quick-start--installation"><strong>Install</strong></a> ·
    <a href="#development"><strong>Development</strong></a>
  </p>
</div>

---

## Why MewHub?

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🎨 One Warm Native App Across 5 Platforms</h3>
      Independently built in Flutter (inspired by <a href="https://github.com/rikkahub/rikkahub">RikkaHub</a>) for <strong>Android, iOS, Windows, Linux, and macOS</strong>. Features a serene milk-white palette with six accent themes, fluid motion, mobile gestures, tablet 2-pane, and a collapsible 3-pane desktop layout.
    </td>
    <td width="50%" valign="top">
      <h3>💻 Chat + Cloud Coding Studio in One Keystroke</h3>
      Hit <kbd>Ctrl/Cmd</kbd>+<kbd>Shift</kbd>+<kbd>W</kbd> to switch from AI Chat to <strong>Remote Work Mode</strong>, driving isolated <strong>Codex CLI</strong>, <strong>Claude Code</strong>, and <strong>OpenCode</strong> instances on your own VPS, NAS, or Docker host with SSH auto-deploy, live Diff review, and Shadow Git rollback.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🔐 Zero-Leak Vault &amp; Local-First Privacy</h3>
      Secrets stay in your OS Keychain / Android Keystore with zero analytics or ads. Remote Work Mode syncs API keys and GitHub tokens over <strong>X25519 + HKDF-SHA256 + AES-256-GCM + Ed25519</strong>; sandboxed agents only receive ephemeral <code>mht_v1.*</code> pseudo-tokens.
    </td>
    <td width="50%" valign="top">
      <h3>🧠 4 Native Protocols &amp; Granular Reasoning</h3>
      Native streaming for <strong>OpenAI Chat</strong>, <strong>OpenAI Responses</strong>, <strong>Anthropic Messages</strong>, and <strong>Google Gemini</strong>. Per-model thinking effort (<code>Auto</code> → <code>Max</code> + GPT <code>Persistent</code>) maps accurately per vendor while preserving thought signatures across tool loops.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🧩 Deep Agentic Ecosystem &amp; 2D/3D Plots</h3>
      Built-in tool loop (11+ search engines including keyless Bing, web reader, long-term memory), remote <strong>Streamable HTTP &amp; SSE MCP</strong> with a live in-chat drawer, on-device <strong>interactive 2D/3D coordinate plotting</strong>, and SillyTavern V1–V3 card &amp; lorebook import.
    </td>
    <td width="50%" valign="top">
      <h3>⚡ Built for Reading Flow &amp; Everyday Speed</h3>
      Character-by-character streaming reveal (~42fps), swipe-left searchable <strong>Conversation Map</strong>, in-place selection &amp; Markdown/PNG export, parallel background chats, SQLite WAL with O(1) incremental event reduction, plus selective WebDAV &amp; multi-frame QR backup.
    </td>
  </tr>
</table>

---

## Architecture

```mermaid
flowchart LR
    Client["MewHub Client (Android / iOS / Desktop)"]

    subgraph Chat["Chat Mode"]
        Proto["4 Native Protocols (OpenAI / Responses / Claude / Gemini)"]
        Tools["Local Agent Tools & 2D/3D Plotter"]
        MCP["Remote MCP (Streamable HTTP / SSE)"]
    end

    subgraph Work["Remote Work Mode (Your Server)"]
        Daemon["mewhubd Zero-Leak Vault & Bridge"]
        Codex["Codex CLI (:8443)"]
        Claude["Claude Code (:8445)"]
        OpenCode["OpenCode (:8447)"]
    end

    Client --> Proto
    Client --> Tools
    Client --> MCP
    Client -- "X25519 + AES-256-GCM (E2EE)" --> Daemon
    Daemon -- "mht_v1.* pseudo-tokens" --> Codex
    Daemon -- "mht_v1.* pseudo-tokens" --> Claude
    Daemon -- "mht_v1.* pseudo-tokens" --> OpenCode
```

---

## Features

### 💬 Multi-Protocol Chat & Adaptive Reasoning
- **Four Native Streaming Protocols**: OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, and Google Gemini.
- **Any Compatible Gateway**: Custom Base URL, path, headers, and request body; multi-key rotation and balance queries; **12 built-in presets** (Zako AI, OpenAI, Anthropic, Gemini, DeepSeek, OpenRouter, SiliconFlow, Moonshot, Bailian, Volcengine, Zhipu, xAI) plus custom and local/Ollama endpoints.
- **Per-Model Reasoning Control**: Six-step slider (`Auto` / `Low` / `Medium` / `High` / `XHigh` / `Max`) with automatic fallback and GPT-exclusive `Persistent` mode. Maps natively to Claude adaptive thinking, OpenAI `reasoning.effort` / `experimental.persistent`, Gemini `thinkingConfig`, and DeepSeek/Qwen/GLM/Kimi switches. Collapsible thoughts with preserved signatures and encrypted reasoning across multi-turn tool calls.
- **Built-In Model Capabilities**: Native OpenAI / Claude / Gemini web search, Gemini URL context, and image generation.

### 🧰 Tools, MCP, 2D/3D Plotting & Multimodal
- **Agent Tool Loop**: Optional run confirmation; **11+ web search providers** (keyless Bing, Tavily, Exa, Brave, Serper, Jina, Zhipu, Bocha, Perplexity, SearXNG, LinkUp), web page reader, long-term memory, calculator, time, clipboard, and device info.
- **Remote MCP**: Streamable HTTP and SSE servers with per-tool toggles, live connection status drawer inside the composer `+` menu, and automatic reconnection on session expiry.
- **On-Device 2D & 3D Coordinate Plotting**: Opt-in local renderer for functions, circles, conics, asymptotes, segments, 3D surfaces, and points with depth-sorted projection — no external image service required. Rotate, pan, zoom, and edit surfaces/ranges in full screen.
- **Multimodal & Documents**: Camera, gallery, PDF, Word, PPT, Excel, EPUB, and source code with local text extraction, plus an interactive RikkaHub-style image cropper (free/original/1:1/4:3/3:4/16:9/9:16 ratios, pinch zoom, rotation).

### 📖 Reading Craft, Assistants, Backup & Desktop
- **Reading & Flow**: Edge-to-edge scrolling with floating follow-up chips, tap-subtitle model switcher, smooth ~42fps streaming reveal (stop mid-stream and seamlessly continue), parallel background chats with Android completion notifications, in-place text selection (**Copy** visible text / **Copy All** Markdown / **Select All**), swipe-left full-screen searchable **Conversation Map**, and Markdown / PNG export (reasoning opt-in).
- **Conversation & Storage Management**: Pinning, swipe-to-delete with undo, scoped search with highlighting, branches, forks, favorites, context compression, per-chat usage dashboard, and a Storage Management suite (batch delete, orphan attachment cleanup, export cleanup, cache reset, SQLite `VACUUM`).
- **Assistants & SillyTavern**: System prompt variables, greetings, preset messages, message templates, regex replacements, lorebooks, mode injections, per-assistant parameters & backgrounds, quick-message drawer, and **SillyTavern V1–V3 character card (PNG / JSON) & lorebook import**.
- **Sync & Config Transfer**: Selective **WebDAV** backup center (Full/Lite presets, Isolate ZIP compression, streaming uploads with transient retry) and multi-frame `MEWCFG1` QR transfer (compatible with RikkaHub `ai-provider:v1:` codes, plus desktop paste / JSON fallback).
- **Desktop Layout & Shortcuts**: Windows / Linux / macOS collapsible **3-pane PC layout**, centered readable columns, native scrollbars, right-click context menus, and IME-safe `Enter` send / `Shift+Enter` newline.

| Shortcut | Action |
| :--- | :--- |
| <kbd>Ctrl/Cmd</kbd> + <kbd>Shift</kbd> + <kbd>W</kbd> | Toggle Chat Mode / Remote Work Mode |
| <kbd>Ctrl/Cmd</kbd> + <kbd>N</kbd> | New chat or work task |
| <kbd>Ctrl/Cmd</kbd> + <kbd>,</kbd> | Open Settings |
| <kbd>Enter</kbd> / <kbd>Shift</kbd> + <kbd>Enter</kbd> | Send message / Insert newline (IME-safe) |

---

## Remote Work Mode

Drive isolated AI coding agents running on **your own Linux or macOS VPS, NAS, or Docker host** from phone or desktop — your code and compute stay completely under your control.

| Agent Instance | Default HTTPS/WSS | Watchdog (Loopback) | Default Home (Linux root) | CLI Tool | Multi-Agent Mode |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **OpenAI Codex CLI** (`--agent codex`) | `:8443` | `127.0.0.1:8444` | `/opt/mewhub` | `mewhubctl` | `✦ Ultra` + `Persistent` effort |
| **Anthropic Claude Code** (`--agent claude`) | `:8445` | `127.0.0.1:8446` | `/opt/mewhub-claude` | `mewhubctl-claude` | Orthogonal `UltraCode` toggle |
| **OpenCode** (`--agent opencode`) | `:8447` | `127.0.0.1:8448` | `/opt/mewhub-opencode` | `mewhubctl-opencode` | Orthogonal `UltraCode` toggle |

All three single-agent instances coexist cleanly on the same host with separate ports, data directories, systemd/launchd services, and pairing cards.

- **One-Click SSH Auto-Deploy** (`/work/deploy`): Three-agent capsule selector, automatic dependency & CLI installation, firewall fallback saving, and `MewHub-WorkPack` A/B atomic hot-updates with rollback protection.
- **Zero-Leak E2EE Vault & Bridge**: Sync providers, per-model reasoning/capability profiles, MCP servers, Skills, and GitHub PATs (`X25519 + AES-256-GCM + Ed25519`) with one-click cloud sync; agents never touch raw upstream keys.
- **Complete Engineering Loop**: Project/branch selector, `_none` scratch workspaces, L0–L3 risk approvals (plus optional `full_bypass`), server-backed FIFO message queue & cross-engine steering, live inline status indicator, consolidated **Project Changes** Diff summary, Shadow Git one-click rollback, port reverse-proxy preview, live Node CPU/RAM telemetry, engine-aware slash commands, and universal 3-engine AI conversation title generation.

📘 Full deployment, architecture, and operations guide: **[docs/work-mode.md](docs/work-mode.md#english-guide)**  
📋 Release notes and version history live exclusively in **[GitHub Releases](https://github.com/mizaawa/mewhub/releases)** and **[docs/releases/](docs/releases/)**.

---

## Security & Privacy

- **OS-Level Secret Storage**: API keys, WebDAV passwords, and MCP headers live in your OS Keychain / Android Keystore (non-data-protection keychain on unsigned macOS builds), never in plain files.
- **Local-First & Zero Telemetry**: All data stays inside the app sandbox; no analytics, no ads, and requests go only to endpoints you explicitly configure.
- **Strict Transport & E2EE**: HTTPS-only by default (plaintext HTTP is restricted to `localhost` / loopback for local models). Self-signed remote nodes use TLS SPKI TOFU fingerprint pinning and end-to-end encrypted vault sync.
- **On-Demand Permissions**: Camera, photo library, and notifications are requested only when you actively use them.

---

## Quick Start & Installation

1. **Download** the package for your platform from **[GitHub Releases](https://github.com/mizaawa/mewhub/releases/latest)**.
2. **Connect a gateway** — paste your [ZaKoAPI](https://zakoapi.ai/keys) key on Onboarding Page 3 (or add any custom provider under **Settings → Providers**).
3. **Start creating** — chat right away, or switch to **Work Mode** (<kbd>Ctrl/Cmd</kbd>+<kbd>Shift</kbd>+<kbd>W</kbd>) to deploy a remote coding agent over SSH.

| Platform | Release Asset Pattern | Notes |
| :--- | :--- | :--- |
| **Android** | `MewHub-<version>-android-arm64-v8a.apk` | Most modern phones; use `*-universal.apk` if unsure (`.aab` also published) |
| **iOS** | `MewHub-<version>-ios-unsigned.ipa` | Unsigned — sideload via AltStore, SideStore, Sideloadly, or TrollStore |
| **Windows x64** | `MewHub-<version>-windows-x64.zip` | Portable ZIP — extract and run |
| **Linux x64** | `MewHub-<version>-linux-amd64.deb` / `MewHub-<version>-linux-x64.tar.gz` | Debian/Ubuntu `.deb` package, or portable bundle with `mewhub` launcher, `install.sh`, `mewhub.desktop`, and icon |
| **macOS** | `MewHub-<version>-macos.zip` | Unsigned `MewHub.app` — first launch: right-click → **Open**, or run `xattr -cr MewHub.app` |

**Remote Work Mode Server (Linux / macOS):** Recommended via in-app **SSH Auto-Deploy**, or install directly on your server:

```bash
# Deploy Codex CLI (:8443) — also supports --agent claude --port 8445 or --agent opencode --port 8447
curl -fsSL https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh | bash -s -- --agent codex --port 8443
```

---

## Development

**Prerequisites:** Flutter `3.47+`, Dart `3.13+`, Go `1.24+` (for `server/`). Targets Android 7.0+ (API 24), iOS 15.0+, Windows x64, Linux x64, and macOS (Windows/Linux local SQLite uses `sqflite_common_ffi`).

```bash
# Flutter client
flutter pub get
flutter analyze
flutter test
flutter run

# Go Work Mode server
cd server && go test -race ./...
```

<details>
<summary><strong>📦 Maintainer Release Workflow &amp; Signing Secrets</strong></summary>

> [!NOTE]
> **Documentation rule:** Write changelogs and version-specific asset lists only in `docs/releases/vX.Y.Z.md` and GitHub Releases. Do **not** append release logs to the README files — update them lightly only when architecture, supported platforms, or deployment methods change (see [AGENTS.md](AGENTS.md)).

1. Bump `version` in `pubspec.yaml`.
2. Tag and push: `git tag vX.Y.Z && git push origin vX.Y.Z`.
3. The `Release` workflow builds Android, iOS, Windows, Linux, macOS, and four-architecture `MewHub-WorkPack` bundles (Linux/macOS), uploads everything with merged `SHA256SUMS.txt` to a draft release, verifies every server-side digest, and publishes only after all checks pass. For a standalone WorkPack hotfix, push `work-vX.Y.Z.N` (published with `--latest=false` so app update checks stay unaffected).

If a single platform job fails, re-run only the failed job in GitHub Actions; do not publish the draft early. Already-published release assets are never overwritten by the workflow.

Before your first release, configure these Secrets under **Settings → Secrets and variables → Actions** (main-branch CI APKs and Release APK/AAB share the same JKS; missing any required secret fails the build to avoid shipping incompatible signatures):

| Secret | Description |
| :--- | :--- |
| `ANDROID_KEYSTORE_BASE64` | Single-line Base64 of your JKS file (PowerShell: `[Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path .\release.jks)))`) |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Key alias |
| `ANDROID_KEY_PASSWORD` | Key password |
| `WORKPACK_ED25519_PRIVATE_KEY` | *(Optional)* Ed25519 private key (Base64 or Hex) for signing WorkPack manifests; skipped automatically if unset while keeping strict SHA-256 verification |

Back up the original JKS and passwords safely and reuse them for all future releases. Moving from a temporary debug-signed APK requires a one-time uninstall; subsequent releases with the same key and equal/higher `versionCode` upgrade in place. Pull requests build debug-signed checks only and do not upload installable APKs.

To create a new JKS once:

```bash
keytool -genkeypair -keystore release.jks -storetype JKS -alias mewhub -keyalg RSA -keysize 4096 -validity 10000
```

CI and Release use separate build numbers; when switching between channels, verify the target APK has a higher `versionCode`.

</details>

---

## License & Acknowledgments

Licensed under **[AGPL-3.0](LICENSE)**.

MewHub's feature set is inspired by **[RikkaHub](https://github.com/rikkahub/rikkahub)** (AGPL-3.0); this repository is an independent cross-platform Flutter & Go implementation.
