<div align="center">

<img src="ios/Resources/AppIcon-512.png" width="96" height="96" alt="Any Read Icon" />

# Any Read

**Native iOS / iPadOS Intensive English Reader + Zero-Dependency MCP Server**

Turn YouTube, TikTok, Douyin, podcasts, web essays, and book pages into structured, word-aligned intensive reading.

[![Platform](https://img.shields.io/badge/iOS%2015%2B%20%C2%B7%20iPadOS%2015%2B-111827?style=flat-square&logo=apple&logoColor=white)](#build-ios--ipados-app)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](ios/)
[![Node 24](https://img.shields.io/badge/Node%2024-0%20npm%20deps-339933?style=flat-square&logo=nodedotjs&logoColor=white)](server/)
[![MCP](https://img.shields.io/badge/MCP-OAuth%202.1-4F46E5?style=flat-square)](mcp/README.md)
[![License](https://img.shields.io/badge/License-MIT-D97706?style=flat-square)](LICENSE)

**English** · **[简体中文](README.zh-CN.md)**

<br />

<img src="docs/screenshots/hero-showcase.png" width="100%" alt="Any Read Overview" />

</div>

## Overview

Most learners quit reading authentic English because jumping between video players, transcripts, dictionaries, translators, and flashcard apps breaks focus.

**Any Read** unifies the entire reading and retention workflow:

- **100% Standalone Offline Mode** — Install on iPhone or iPad with no server required. Bundled 123,641-word ECDICT SQLite dictionary, on-device Vision book OCR, local video audio extraction, and FSRS-5 spaced repetition all run locally.
- **Self-Hosted Remote MCP Mode** — Launch the zero-dependency Node 24 server with Docker, add `https://read.example.com/mcp` to Claude, Cursor, Codex, or ChatGPT, approve in your browser, and let your AI agent push cleaned bilingual transcripts and aligned audio directly to your devices.

---

## Highlights

### 1. Four-Layer In-Place Tap Reading

<img src="docs/screenshots/feature-lookup-ai.png" width="100%" alt="In-Place Tap Lookup and Streaming AI Explain" />

- **Zero-Jump Glyph Anchoring**: Tap any word to open a floating card anchored directly beneath the glyph via UIKit TextKit `firstRect(for:)` — switch across **Word · Phrase · Sentence · Paragraph** or expand phrase boundaries at **120Hz** without shifting body scroll.
- **0ms Offline Dictionary + Contextual Translation**: Combines a read-only `skywind3000/ECDICT` SQLite (**123,641 entries, 56,578 lemma inflections, 25,000 phrases**) with **DeepL** contextual translation (`context` disambiguation) and Apple's system Oxford dictionary.
- **Streaming AI Contextual Explain**: Built-in `OpenAI-compatible`, `Anthropic`, and `Gemini` SSE adapters with 13 provider presets (OpenAI, DeepSeek, Claude, Gemini, OpenRouter, Groq, LiteLLM, Custom) for nuance, synonyms, and idiomatic examples.

### 2. Word-Aligned Original & Neural Audio Shadowing

<img src="docs/screenshots/feature-audio-tools.png" width="100%" alt="Word-Aligned Neural Audio and In-Article Vocabulary" />

- **Forced Word-Level Alignment**: Extracts mono `.m4a` on-device (`AVAssetReader`) or via server `ffmpeg`, transcribes word timestamps with **Groq `whisper-large-v3-turbo`** (auto-fallback to **Deepgram `nova-3`**), and maps exact sentence `start_ms / end_ms` using a deterministic rare-bigram LIS + banded Needleman-Wunsch DP aligner.
- **Deepgram `Aura-2` Neural Audio**: Synthesizes long articles concurrently in `<= 1,800`-char natural sentence chunks with `350ms` breath gaps — generated once and shared across all devices with a **500 MiB LRU** local cache and `HTTP 206 Range` streaming.
- **Shadowing Controls & Outline Drawer**: Toggle `Original / Neural / System` voice, tap any sentence to seek, adjust `0.75×–1.3×` pitch-preserved speed, loop a single sentence, or inspect curated phrases and cross-article vocabulary re-encounters.

### 3. Cross-Article Vocabulary Network & Pure Swift 6 FSRS-5

<img src="docs/screenshots/feature-vocab-fsrs.png" width="100%" alt="Cross-Article Contexts and FSRS-5 Cloze Review" />

- **Inflection-Aware `O(1)` Highlighting**: Pre-expands 56,578 lemma families in memory (saving `boil` automatically highlights `boils` and `boiled` at zero SQLite cost during scrolling) and aggregates every real sentence where you met a word, with 1-tap jump back to the source paragraph.
- **19-Parameter FSRS-5 Scheduler**: Supports **Recognition** and **Active Cloze** recall (`s _ _ _ _ _ _ _ _ m` masked headword hints with zero layout shift on flip), real interval previews (`Again / Hard / Good / Easy`), iPad keyboard shortcuts (`Space` / `1–4` / `R`), and timestamp-safe sync.
- **On-Device Offline Vision OCR**: Multi-page camera scan (`VisionKit`) and photo import (`PhotosUI`) with smart line-wrap de-hyphenation. Raw camera pixels are destroyed in memory immediately after recognition and never uploaded.

### 4. Zero-Dependency OAuth 2.1 MCP Server

- **Pure Node.js Built-ins + `node:sqlite`**: Zero third-party `npm` packages to audit or maintain.
- **Browser One-Click Consent**: Native Streamable HTTP MCP with RFC 7591 Dynamic Client Registration, OAuth 2.1 + PKCE, and `/console` web management (plus a local `mcp/server.mjs` stdio bridge).
- **Security Hardened**: Single-owner account lock with default first-boot setup token protection (`READ_SETUP_TOKEN` or one-time `arsetup_...` printed on startup), AES-256-GCM speech key vault, DNS-pinned SSRF protection, strict `read` / `ingest` scope isolation, and per-article async audio job deduplication.

---

## Quick Start (Self-Hosted Server + MCP)

> **Only need the standalone offline iOS app?** Jump straight to **[Build iOS / iPadOS App](#build-ios--ipados-app)**.

### 1. Start with Docker Compose (Node 24 + FFmpeg included)

```bash
git clone https://github.com/ymolic/any-read.git
cd any-read

# Listens on 127.0.0.1:9620 and persists data in named volume `anyread-data`
# Optional: set READ_TRUSTED_PROXIES=127.0.0.1,172.16.0.0/12 to restrict trusted reverse-proxy peers
READ_PUBLIC_ORIGIN=https://read.example.com READ_TRUST_PROXY=1 docker compose up -d

curl http://127.0.0.1:9620/read/v1/health
```

Reverse-proxy `127.0.0.1:9620` over HTTPS with Caddy or Nginx (both `/v1/*` and `/read/v1/*` are supported natively):

```caddyfile
read.example.com {
    reverse_proxy 127.0.0.1:9620
}
```

<details>
<summary>Bare-metal Node.js setup (without Docker)</summary>

Requires **Node.js >= 22.13** (**Node.js 24 LTS** recommended) and optional `ffmpeg`:

```bash
cd server
cp .env.example .env && chmod 600 .env
npm start   # or: node --env-file=.env server.mjs
```
</details>

### 2. Create Owner Account & Connect AI Agent

1. Run `docker compose logs anyread-server` (or check terminal output) to copy the one-time `arsetup_...` first-boot setup token (unless `READ_SETUP_TOKEN` was explicitly set), then visit `https://read.example.com/console` or open **Settings → Any Read Account** in the iOS app (`https://read.example.com/v1`) to register the single owner account.
2. Add the remote MCP endpoint in Claude, Cursor, Codex, or ChatGPT and click **Allow Access** in your browser:
   ```text
   https://read.example.com/mcp
   ```
3. Optional: attach [`skill/anyread-ingest/SKILL.md`](skill/anyread-ingest/SKILL.md) to your agent for structured paragraphing, bilingual translation, and idiomatic phrase tagging.

---

## Build iOS / iPadOS App

### macOS + Xcode (via XcodeGen)

```bash
brew install xcodegen
cd ios && xcodegen generate
open AnyRead.xcodeproj
```

Select the **`AnyRead`** and **`AnyReadWidgetExtension`** targets → **Signing & Capabilities** and set your Apple **Team**. To sign for a physical device with your own Bundle ID and shared Widget App Group (`ios/AnyRead.entitlements` & `ios/WidgetExtension/AnyReadWidget.entitlements`), set `ANYREAD_BUNDLE_ID_BASE=com.yourname.anyread` (which automatically configures `com.yourname.anyread`, `com.yourname.anyread.widget`, and `ANYREAD_APP_GROUP_ID=group.com.yourname.anyread`) in `ios/project.yml` or via `xcodebuild` build settings, and enable the matching App Group on both App IDs in Apple Developer.

### Linux / WSL / macOS CLI (via `xtool`)

```bash
cd ios
# Optional: update `bundleID` in ios/xtool.yml (Keychain & local store follow Bundle ID automatically;
# xtool builds the main app without Widget App Group entitlements so free/wildcard signing installs cleanly)
xtool dev build -c release
python3 ../scripts/package-ipa.py
```

---

## MCP Tools

| Tool | Purpose |
|---|---|
| `anyread_check_access` | Check auth scopes, attribution, and speech readiness (`asr_ready` / `tts_ready` / `ffmpeg_available`) |
| `anyread_get_upload_spec` | Read full ingestion schema, CEFR rubric, and audio workflow |
| `anyread_list_articles` | Search existing articles to avoid duplicate uploads |
| `anyread_get_article` | Fetch structured paragraphs, aligned timestamps, and active `audio_job` progress |
| `anyread_upload_article` | Validate and idempotently create/update bilingual articles (`external_id` dedup) |
| `anyread_transcribe_media` | Extract & transcribe raw video/audio URLs via `ffmpeg` + Whisper/Nova-3 (`staged_audio_id`) |
| `anyread_attach_article_audio` | Attach `original` audio from `staged_audio_id`, `media_url`, or stdio `file_path` with word alignment |
| `anyread_synthesize_article_audio` | Generate `deepgram_tts` (`Aura-2`) neural audio with `350ms` breath gaps and word alignment |
| `anyread_get_audio_job` | Poll long-running background audio extraction/synthesis jobs |

See [`mcp/README.md`](mcp/README.md) for local stdio mode and [`docs/DIAGNOSTICS.md`](docs/DIAGNOSTICS.md) for privacy-safe diagnostics.

---

## Project Layout & Verification

```text
any-read/
├── ios/                  # Swift 6 native iOS & iPadOS client (SwiftPM / XcodeGen / xtool)
├── server/               # Node 24 + node:sqlite sync, OAuth 2.1, Remote MCP & speech server
├── mcp/                  # Zero-dependency local stdio MCP bridge
├── skill/anyread-ingest/ # Agent skill for subtitle cleaning, paragraphing & phrase annotation
├── dict/                 # Deterministic ECDICT offline SQLite builder
└── tests/                # Hygiene scan + Swift 6 unit tests + Node/MCP E2E test suite
```

```bash
# Full verification gate (Python 3 + Node 22/24 + Swift 6 + FFmpeg)
python3 tests/run-tests.py
```

---

## Security & License

- **Security**: See [`SECURITY.md`](SECURITY.md) for credential isolation, SSRF protection, and reporting.
- **Third-Party Notices**: Offline dictionary data is built from [`skywind3000/ECDICT`](https://github.com/skywind3000/ECDICT) (MIT) — see [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
- **License**: [MIT License](LICENSE).
