# Security Policy

## Security Architecture Overview

Any Read is designed for privacy-first offline reading and single-owner self-hosted synchronization:

1. **Client Credential Isolation (`ios/`)**
   - All translation API keys, LLM provider API keys, speech keys, and server session tokens are stored exclusively in the iOS/iPadOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) via `KeychainStore`.
   - On-device OCR (`VisionKit` / `Vision`) and local video-to-audio extraction (`AVAssetReader` / `AVAssetWriter`) process raw camera frames and video files strictly locally; source images and raw videos are never uploaded.
   - By default, `serverBaseURL` is empty and remote diagnostic collection is disabled—no external network requests are made until you explicitly configure a provider or self-hosted server.
   - **Strict Same-Origin Audio Auth Guard**: `AudioTrackPlayer` and `AudioDiskCache` attach your `Authorization: Bearer` session token **only** when the resolved audio URL matches the exact `(scheme, host, port)` origin of your configured `serverBaseURL`, and strip `Authorization` on any cross-origin HTTP redirect—ensuring owner tokens are never leaked to external third-party podcast CDNs.
   - `NSAllowsArbitraryLoads` is enabled in `ios/Info.plist` solely so users can connect to local loopback (`http://127.0.0.1:1188` DeepLX) or private LAN self-hosted instances during development; production deployments should always terminate TLS (`https://`) via a reverse proxy.

2. **Server & MCP Hardening (`server/` & `mcp/`)**
   - **Zero Third-Party npm Dependencies**: Eliminates supply-chain risk from transitive npm packages; built directly on Node.js native `http`, `crypto`, and `node:sqlite`.
   - **Hashed Tokens & Least-Privilege OAuth 2.1**: Access tokens and OAuth refresh/authorization codes store only `SHA-256` digests in SQLite (`0600` file permissions). Agents authenticate via OAuth 2.1 + PKCE (`S256`) with strict scope isolation (`read` is strictly read-only; all article/audio/annotation/vocabulary mutations require `ingest` or owner `admin`).
   - **Anti-Takeover & Host-Header Hardening**: Anonymous `/v1/health` exposes no library counts or initialization state; optional `READ_SETUP_TOKEN` protects first-boot owner registration on internet-facing deployments; `publicOriginFor` validates `Host` / `X-Forwarded-Host` against header poisoning.
   - **Encrypted Speech Vault**: Groq and Deepgram keys configured for server-side MCP audio pipelines are encrypted at rest using **AES-256-GCM** with a host-only `0600` `.speech_master.key` and are write-only (never returned in plaintext to Web UI or MCP agents).
   - **DNS-Pinned SSRF Protection**: Remote media downloads triggered by MCP tools resolve DNS once, reject loopback/RFC1918/link-local/cloud-IMDS IPv4 & IPv6 ranges on every redirect hop, and pin the socket connection to the validated IP.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities. Instead, report suspected vulnerabilities privately via GitHub Security Advisories on this repository, including reproduction steps and affected component (`ios`, `server`, or `mcp`).
