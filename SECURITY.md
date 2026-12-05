# Security Policy

## Security Architecture Overview

Any Read is designed for privacy-first offline reading and single-owner self-hosted synchronization:

1. **Client Credential Isolation (`ios/`)**
   - All translation API keys, LLM provider API keys, speech keys, and server session tokens are stored exclusively in the iOS/iPadOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) via `KeychainStore`.
   - On-device OCR (`VisionKit` / `Vision`) and local video-to-audio extraction (`AVAssetReader` / `AVAssetWriter`) process raw camera frames and video files strictly locally; source images and raw videos are never uploaded.
   - By default, `serverBaseURL` is empty and remote diagnostic collection is disabled—no external network requests are made until you explicitly configure a provider or self-hosted server.
   - **Origin-Bound Session & Sync Isolation**: Every stored server `app_session` token, logged-in identity, and offline sync queue (`pending_article_deletes.json` / `pending_vocab_sync.json`) is strictly bound to its canonical `(scheme, host, port)` server origin, with monotonic session-epoch guards preventing stale async responses from crossing server switches.
   - **Strict Same-Origin Audio Auth Guard & Transport Security**: `AudioTrackPlayer`, `AudioDiskCache`, and `AnyReadAPIClient` attach `Authorization: Bearer` **only** when the request URL matches the exact `(scheme, host, port)` origin of `serverBaseURL`, strip `Authorization` on cross-origin redirects, and refuse to transmit credentials over plaintext `http://` to non-local hosts (`ios/Info.plist` restricts ATS exceptions strictly to `NSAllowsLocalNetworking`).

2. **Server & MCP Hardening (`server/` & `mcp/`)**
   - **Zero Third-Party npm Dependencies**: Eliminates supply-chain risk from transitive npm packages; built directly on Node.js native `http`, `crypto`, and `node:sqlite`.
   - **Hashed Tokens & Least-Privilege OAuth 2.1**: Access tokens, OAuth refresh/authorization codes, and CLI-armed password reset tokens (`token-cli.mjs arm-reset`) store only `SHA-256` digests in SQLite (`0600` file permissions) with atomic single-use consumption. Agents authenticate via OAuth 2.1 + PKCE (`S256`), HMAC-signed authorization context, and strict user-approved scope subsetting (`read` vs `ingest`).
   - **Default Anti-Takeover & Trusted-Proxy Hardening**: Anonymous `/v1/health` exposes no library counts or initialization state; all non-loopback, Docker, and reverse-proxied deployments require a first-boot setup token by default (`READ_SETUP_TOKEN` or a one-time `arsetup_...` token printed at startup); `X-Forwarded-*` headers are honored only from trusted local/configured proxy peers.
   - **Encrypted Speech Vault**: Groq and Deepgram keys configured for server-side MCP audio pipelines are encrypted at rest using **AES-256-GCM** with a host-only `0600` `.speech_master.key` and are write-only (never returned in plaintext to Web UI or MCP agents).
   - **DNS-Pinned SSRF Protection**: Remote media downloads triggered by MCP tools resolve DNS once, reject loopback/RFC1918/link-local/cloud-IMDS IPv4 & IPv6 ranges on every redirect hop, and pin the socket connection to the validated IP.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities. Instead, report suspected vulnerabilities privately via GitHub Security Advisories on this repository, including reproduction steps and affected component (`ios`, `server`, or `mcp`).
