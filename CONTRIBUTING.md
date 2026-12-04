# Contributing to Any Read

Thank you for your interest in contributing to Any Read!

## Prerequisites

- **Python 3.10+** (dictionary builder & verification runner)
- **Node.js 22.13+ or 24+** (native `node:sqlite` support for `server/` and `mcp/`)
- **FFmpeg / FFprobe** (optional in production, recommended for full audio-extraction & TTS concatenation E2E tests)
- **Swift 6.0+** (macOS Xcode 16+ or Linux Swift 6 toolchain for offline Swift unit tests; `xtool` or XcodeGen for iOS app builds)

## Running the Verification Suite

Before submitting a pull request, run the full offline verification gate from the repository root:

```bash
python3 tests/run-tests.py
```

This single command verifies:
1. Open-source hygiene & secret/path leak checks across all tracked text files;
2. Bundled `ecdict_core.sqlite` schema, lemmatization, and phrase index integrity;
3. `AnyDiagnostics` vendored snapshot SHA-256 integrity;
4. Swift static hygiene & structured diagnostic privacy contracts (ensuring zero sensitive field keys or raw `localizedDescription` leaks);
5. Swift 6 unit tests (`AppUpdatePolicy`, `AppDiagnostics`, `FSRSEngine`, `OCRTextPostProcessor`, `TranscriptAligner`, `TTSChunkPlanner`, `AudioDiskCache`);
6. End-to-end Node.js HTTP server, OAuth 2.1, AES-256-GCM vault, SSRF guard, and MCP tests (`server/test.mjs` + `mcp/test.mjs`).

If developing on a machine without the Swift 6 CLI installed, you can run the server and MCP test suites directly:

```bash
node --test server/test.mjs mcp/test.mjs
```

## Coding Conventions

- Keep `server/` and `mcp/` **zero-dependency** (Node.js built-in modules only).
- Never log raw URLs with query strings, article bodies, user prompts, or credentials in `AppDiagnostics` or server logs.
- Do not modify files inside `ios/Vendor/AnyDiagnostics/` directly without updating `UPSTREAM.json` SHA-256 checksums.
- Avoid regenerating and committing `ios/Sources/any_read_ios/Resources/ecdict_core.sqlite` (~26 MiB) in routine pull requests unless the PR specifically updates dictionary schema or curated phrase rules (`dict/build_ecdict.py`), keeping Git history lean.
- Default iOS builds exclude non-public selectors (`ENABLE_ADHOC_OTA` is off by default for App Store compatibility). Self-hosted Ad Hoc `itms-services://` builders who want automatic Home Screen handoff may pass `-Xswiftc -DENABLE_ADHOC_OTA`.
