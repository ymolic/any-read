# Security Policy

## Security Architecture Overview

Any Read is designed for privacy-first offline reading and single-owner self-hosted synchronization:

1. **Client Credential Isolation (`ios/`)**
   - All translation API keys, LLM provider API keys, speech keys, and server session tokens are stored exclusively in the iOS/iPadOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) via `KeychainStore`.
   - On-device OCR (`VisionKit` / `Vision`) and local video-to-audio extraction (`AVAssetReader` / `AVAssetWriter`) process raw camera frames and video files strictly locally; source images and raw videos are never uploaded.
   - By default, `serverBaseURL` is empty and remote diagnostic collection is disabled—no external network requests are made until you explicitly configure a provider or self-hosted server.
   - **Origin-Bound Session, Disk & Audio Cache Isolation**: Every stored server `app_session` token, logged-in identity, cached remote library snapshot (`origin_<hex>.json` + ownership manifest `library_manifest.json`), offline sync queue (`pending_article_deletes.json` / `pending_vocab_sync.json`), and cached audio track (`AudioDiskCache` `o_<hex>__` namespace) is strictly isolated by canonical `(scheme, host, port)` server origin. `AnyReadAPIClient` enforces **fail-closed** token-to-origin verification on every authenticated request, and monotonic session-epoch guards prevent stale async responses from crossing server switches.
   - **Per-Origin Speech Key Sync Consent**: Groq and Deepgram API keys stored in the device Keychain are **never** automatically uploaded when logging into a new server; uploading encrypted speech keys to a server's `/v1/speech/config` requires explicit per-origin user authorization.
   - **Strict Same-Origin Audio Auth Guard & Transport Security**: `AudioTrackPlayer`, `AudioDiskCache`, and `AnyReadAPIClient` attach `Authorization: Bearer` **only** when the request URL matches the exact `(scheme, host, port)` origin of `serverBaseURL`, strip `Authorization` on cross-origin redirects, and refuse to transmit credentials over plaintext `http://` to non-local hosts (`ios/Info.plist` restricts ATS exceptions strictly to `NSAllowsLocalNetworking`).

2. **Server & MCP Hardening (`server/` & `mcp/`)**
   - **Zero Third-Party npm Dependencies**: Eliminates supply-chain risk from transitive npm packages; built directly on Node.js native `http`, `crypto`, and `node:sqlite`.
   - **Hashed Tokens, RFC 8707 Resource Binding & Full Reset Revocation**: Access tokens, OAuth refresh/authorization codes, and CLI-armed password reset tokens (`token-cli.mjs arm-reset`) store only `SHA-256` digests in SQLite (`0600` file permissions) with atomic single-use consumption. Agents authenticate via OAuth 2.1 + PKCE (`S256`), HMAC-signed authorization context, strict user-approved scope subsetting (`read` vs `ingest`), and RFC 8707 `resource` indicator validation/audience binding. Executing a password reset atomically revokes **all** `web_sessions`, `app_session` tokens, OAuth access tokens, OAuth refresh tokens, unconsumed authorization codes, and (by default) manual static API keys (`--keep-manual-tokens` in `token-cli.mjs arm-reset` may be passed explicitly by the host administrator when preserving CLI/bootstrap static keys is desired).
   - **Default Anti-Takeover & Trusted-Proxy Hardening**: Anonymous `/v1/health` exposes no library counts or initialization state; all non-loopback, Docker, and reverse-proxied deployments require a first-boot setup token by default (`READ_SETUP_TOKEN` or a one-time `arsetup_...` token printed at startup); `X-Forwarded-*` headers are honored only from trusted local/RFC1918 or `READ_TRUSTED_PROXIES` (IP/CIDR) proxy peers.
   - **Encrypted Speech Vault & FFmpeg Container Isolation**: Groq and Deepgram keys configured for server-side MCP audio pipelines are encrypted at rest using **AES-256-GCM** with a host-only `0600` `.speech_master.key` and are write-only (never returned in plaintext to Web UI or MCP agents). `ffmpeg` and `ffprobe` enforce both `-protocol_whitelist file,pipe` and `-format_whitelist` container demuxer restrictions (rejecting HLS/DASH/concat/SDP/XML playlists before spawning).
   - **DNS-Pinned SSRF Protection**: Remote media downloads triggered by MCP tools resolve DNS once, reject loopback/RFC1918/link-local/cloud-IMDS IPv4 & IPv6 ranges on every redirect hop, and pin the socket connection to the validated IP.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities. Instead, report suspected vulnerabilities privately via GitHub Security Advisories on this repository, including reproduction steps and affected component (`ios`, `server`, or `mcp`).
