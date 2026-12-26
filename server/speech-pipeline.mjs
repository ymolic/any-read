/**
 * Any Read Server Speech Pipeline (Zero npm dependencies, Node 24 + optional ffmpeg/ffprobe).
 *
 * Powers Remote HTTP MCP (`/mcp`) and stdio MCP (`mcp/server.mjs`) so AI Agents
 * can directly:
 *   1. Extract & compress audio from remote video/audio links or uploaded media (`ffmpeg` mono AAC .m4a, <= 25 MiB)
 *      with DNS-pinned SSRF protection and zero video retention;
 *   2. Transcribe & word-align via Groq `whisper-large-v3-turbo` (primary) + Deepgram `nova-3` (automatic fallback)
 *      using deterministic Anchor-LIS + Banded Fuzzy Needleman-Wunsch forced alignment;
 *   3. Synthesize natural multi-chunk neural audio via Deepgram `Aura-2` (`/v1/speak`) + 350ms breath concatenation
 *      + word-level timestamp alignment;
 *   4. Store Groq & Deepgram API keys encrypted at rest (AES-256-GCM with 0600 host master key).
 */
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { lookup as dnsLookup } from 'node:dns/promises';
import {
  chmodSync,
  closeSync,
  copyFileSync,
  createWriteStream,
  existsSync,
  lstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { isIP } from 'node:net';
import { join } from 'node:path';

export const DEFAULT_GROQ_MODEL = 'whisper-large-v3-turbo';
export const DEFAULT_DEEPGRAM_ASR_MODEL = 'nova-3';
export const DEFAULT_DEEPGRAM_VOICE_ID = 'aura-2-thalia-en';
export const GROQ_MAX_SAFE_BYTES = 24 * 1024 * 1024; // 24 MiB threshold before automatic Deepgram fallback
export const MAX_HOSTED_AUDIO_BYTES = 25 * 1024 * 1024; // 25 MiB hard ceiling for stored audio
export const MAX_REMOTE_MEDIA_DOWNLOAD_BYTES = 200 * 1024 * 1024; // 200 MiB max source container download before audio strip
export const STAGED_AUDIO_TTL_MS = 30 * 60 * 1000; // 30 minutes
export const STAGED_AUDIO_MAX_ITEMS = 12;

export const OFFICIAL_ENDPOINTS = Object.freeze({
  groqTranscriptions: 'https://api.groq.com/openai/v1/audio/transcriptions',
  deepgramSpeak: 'https://api.deepgram.com/v1/speak',
  deepgramListen: 'https://api.deepgram.com/v1/listen',
});

export const DEEPGRAM_VOICE_PRESETS = Object.freeze([
  { id: 'aura-2-thalia-en', label: 'Thalia · 清亮自然女声（默认）', gender: 'female' },
  { id: 'aura-2-andromeda-en', label: 'Andromeda · 温暖叙事女声', gender: 'female' },
  { id: 'aura-2-helena-en', label: 'Helena · 柔和知性女声', gender: 'female' },
  { id: 'aura-2-asteria-en', label: 'Asteria · 明快播客女声', gender: 'female' },
  { id: 'aura-2-cora-en', label: 'Cora · 沉稳亲切女声', gender: 'female' },
  { id: 'aura-2-apollo-en', label: 'Apollo · 自然磁性男声', gender: 'male' },
  { id: 'aura-2-orion-en', label: 'Orion · 清晰新闻男声', gender: 'male' },
  { id: 'aura-2-arcas-en', label: 'Arcas · 轻快对话男声', gender: 'male' },
  { id: 'aura-2-zeus-en', label: 'Zeus · 低沉纪录片男声', gender: 'male' },
]);

export function sanitizeVoiceId(raw) {
  const cleaned = String(raw ?? '').trim().toLowerCase();
  if (/^aura-[a-z0-9-]{3,48}$/.test(cleaned)) {
    return cleaned;
  }
  return DEFAULT_DEEPGRAM_VOICE_ID;
}

export function sanitizeAlignmentPriority(raw) {
  return String(raw ?? '').trim().toLowerCase() === 'deepgram_first' ? 'deepgram_first' : 'groq_first';
}

function pipelineError(status, message, code = 'speech_pipeline_error') {
  const err = new Error(message);
  err.status = status;
  err.code = code;
  return err;
}

// --- 1. AES-256-GCM Secret Vault (0600 host master key, zero plaintext keys in SQLite) ---

export class SpeechSecretVault {
  constructor(masterKeyPath) {
    this.masterKeyPath = masterKeyPath;
    this.key = this.#loadOrCreateKey(masterKeyPath);
  }

  #loadOrCreateKey(filePath) {
    if (existsSync(filePath)) {
      const raw = readFileSync(filePath);
      if (raw.length === 32) {
        try { chmodSync(filePath, 0o600); } catch {}
        return raw;
      }
    }
    const generated = randomBytes(32);
    const tmpPath = `${filePath}.${process.pid}.tmp`;
    writeFileSync(tmpPath, generated, { mode: 0o600 });
    try { chmodSync(tmpPath, 0o600); } catch {}
    renameSync(tmpPath, filePath);
    try { chmodSync(filePath, 0o600); } catch {}
    return generated;
  }

  encrypt(plaintext) {
    const clean = String(plaintext ?? '').trim();
    if (!clean) return '';
    const iv = randomBytes(12);
    const cipher = createCipheriv('aes-256-gcm', this.key, iv);
    const ct = Buffer.concat([cipher.update(clean, 'utf8'), cipher.final()]);
    const tag = cipher.getAuthTag();
    return `v1:${iv.toString('base64url')}:${tag.toString('base64url')}:${ct.toString('base64url')}`;
  }

  decrypt(payload) {
    const raw = String(payload ?? '').trim();
    if (!raw) return '';
    const parts = raw.split(':');
    if (parts.length !== 4 || parts[0] !== 'v1') return '';
    try {
      const iv = Buffer.from(parts[1], 'base64url');
      const tag = Buffer.from(parts[2], 'base64url');
      const ct = Buffer.from(parts[3], 'base64url');
      if (iv.length !== 12 || tag.length !== 16) return '';
      const decipher = createDecipheriv('aes-256-gcm', this.key, iv);
      decipher.setAuthTag(tag);
      return Buffer.concat([decipher.update(ct), decipher.final()]).toString('utf8');
    } catch {
      return '';
    }
  }
}

// --- 2. SSRF-Hardened Public IP Validator & DNS-Pinned Stream Downloader ---

function parseIPv4Octets(ip) {
  const parts = ip.split('.');
  if (parts.length !== 4) return null;
  const nums = parts.map(p => (/^\d{1,3}$/.test(p) ? Number(p) : NaN));
  if (nums.some(n => !Number.isInteger(n) || n < 0 || n > 255)) return null;
  return nums;
}

function isPublicIPv4Octets([a, b, c]) {
  if (a === 0) return false; // 0.0.0.0/8
  if (a === 10) return false; // 10.0.0.0/8 RFC1918
  if (a === 100 && b >= 64 && b <= 127) return false; // 100.64.0.0/10 CGNAT
  if (a === 127) return false; // 127.0.0.0/8 Loopback
  if (a === 169 && b === 254) return false; // 169.254.0.0/16 Link-local & Cloud IMDS
  if (a === 172 && b >= 16 && b <= 31) return false; // 172.16.0.0/12 RFC1918 (incl. Docker bridges)
  if (a === 192 && b === 0 && (c === 0 || c === 2)) return false; // 192.0.0.0/24, 192.0.2.0/24
  if (a === 192 && b === 88 && c === 99) return false; // 192.88.99.0/24 6to4 Relay Anycast
  if (a === 192 && b === 168) return false; // 192.168.0.0/16 RFC1918
  if (a === 198 && (b === 18 || b === 19)) return false; // 198.18.0.0/15 Benchmarking
  if (a === 198 && b === 51 && c === 100) return false; // 198.51.100.0/24 TEST-NET-2
  if (a === 203 && b === 0 && c === 113) return false; // 203.0.113.0/24 TEST-NET-3
  if (a >= 224) return false; // Multicast & Reserved 224.0.0.0/3
  return true;
}

function expandIPv6Groups(rawIp) {
  let ip = rawIp.toLowerCase().split('%')[0]; // strip zone id
  // Handle embedded dotted-quad IPv4 suffix (e.g. ::ffff:127.0.0.1)
  const lastColon = ip.lastIndexOf(':');
  if (lastColon >= 0 && ip.slice(lastColon + 1).includes('.')) {
    const v4 = parseIPv4Octets(ip.slice(lastColon + 1));
    if (!v4) return null;
    const hi = ((v4[0] << 8) | v4[1]).toString(16);
    const lo = ((v4[2] << 8) | v4[3]).toString(16);
    ip = `${ip.slice(0, lastColon)}:${hi}:${lo}`;
  }
  const halves = ip.split('::');
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - (left.length + right.length);
  if (halves.length === 1 && missing !== 0) return null;
  if (halves.length === 2 && missing < 1) return null;
  const full = [...left, ...Array(Math.max(0, missing)).fill('0'), ...right];
  if (full.length !== 8) return null;
  const nums = full.map(g => (/^[0-9a-f]{1,4}$/.test(g) ? parseInt(g, 16) : NaN));
  if (nums.some(n => Number.isNaN(n))) return null;
  return nums;
}

export function isPublicRoutableIp(ip) {
  const clean = String(ip ?? '').trim().replace(/^\[|\]$/g, '');
  const family = isIP(clean.split('%')[0]);
  if (family === 4) {
    const octets = parseIPv4Octets(clean);
    return octets ? isPublicIPv4Octets(octets) : false;
  }
  if (family === 6) {
    if (clean.includes('%')) return false; // reject scoped link-local addresses
    const g = expandIPv6Groups(clean);
    if (!g) return false;
    const allZeroPrefix = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0;
    if (allZeroPrefix && g[5] === 0 && g[6] === 0 && (g[7] === 0 || g[7] === 1)) return false; // :: and ::1
    // IPv4-mapped ::ffff:a.b.c.d or IPv4-compatible ::a.b.c.d
    if (allZeroPrefix && (g[5] === 0xffff || g[5] === 0)) {
      const octets = [(g[6] >> 8) & 0xff, g[6] & 0xff, (g[7] >> 8) & 0xff, g[7] & 0xff];
      return isPublicIPv4Octets(octets);
    }
    // SIIT IPv4-translated ::ffff:0:a.b.c.d (RFC 2765)
    if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0xffff && g[5] === 0) {
      const octets = [(g[6] >> 8) & 0xff, g[6] & 0xff, (g[7] >> 8) & 0xff, g[7] & 0xff];
      return isPublicIPv4Octets(octets);
    }
    // NAT64: allow ONLY RFC 6052 Well-Known Prefix 64:ff9b::/96 with a public embedded IPv4;
    // reject RFC 8215 local-use 64:ff9b:1::/48 and all non-/96 variants.
    if (g[0] === 0x0064 && g[1] === 0xff9b) {
      if (g[2] !== 0 || g[3] !== 0 || g[4] !== 0 || g[5] !== 0) return false;
      const octets = [(g[6] >> 8) & 0xff, g[6] & 0xff, (g[7] >> 8) & 0xff, g[7] & 0xff];
      return isPublicIPv4Octets(octets);
    }
    // 6to4 2002::/16 embeds IPv4 in groups 1..2
    if (g[0] === 0x2002) {
      const octets = [(g[1] >> 8) & 0xff, g[1] & 0xff, (g[2] >> 8) & 0xff, g[2] & 0xff];
      return isPublicIPv4Octets(octets);
    }
    if (g[0] === 0x0100 && g[1] === 0 && g[2] === 0 && g[3] === 0) return false; // 100::/64 Discard-Only
    if (g[0] === 0x2001 && g[1] === 0x0000) return false; // 2001:0000::/32 Teredo
    if (g[0] === 0x2001 && g[1] === 0x0002 && g[2] === 0x0000) return false; // 2001:2::/48 Benchmarking
    if (g[0] === 0x2001 && ((g[1] & 0xfff0) === 0x0010 || (g[1] & 0xfff0) === 0x0020)) return false; // ORCHID / ORCHIDv2
    if (g[0] === 0x2001 && g[1] === 0x0db8) return false; // 2001:db8::/32 Documentation
    if ((g[0] & 0xfe00) === 0xfc00) return false; // fc00::/7 Unique Local
    if ((g[0] & 0xffc0) === 0xfe80) return false; // fe80::/10 Link-Local
    if ((g[0] & 0xff00) === 0xff00) return false; // ff00::/8 Multicast
    return true;
  }
  return false;
}

export function isAllowedPlaintextHttpHost(rawHost) {
  const clean = String(rawHost ?? '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!clean) return false;
  if (clean === 'localhost' || clean.endsWith('.localhost') || clean.endsWith('.local') || clean.endsWith('.internal') || clean.endsWith('.home.arpa')) {
    return true;
  }
  const fam = isIP(clean.split('%')[0]);
  if (fam === 4) {
    const octets = parseIPv4Octets(clean);
    if (!octets) return false;
    const [a, b] = octets;
    return (
      a === 127
      || a === 10
      || (a === 172 && b >= 16 && b <= 31)
      || (a === 192 && b === 168)
      || (a === 169 && b === 254)
      || (a === 100 && b >= 64 && b <= 127)
    );
  }
  if (fam === 6) {
    const g = expandIPv6Groups(clean);
    if (!g) return false;
    const allZeroPrefix = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0;
    if (allZeroPrefix && g[5] === 0 && g[6] === 0 && g[7] === 1) return true; // ::1
    if (allZeroPrefix && g[5] === 0xffff) {
      const octets = [(g[6] >> 8) & 0xff, g[6] & 0xff, (g[7] >> 8) & 0xff, g[7] & 0xff];
      const [a, b] = octets;
      return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
    }
    return (g[0] & 0xfe00) === 0xfc00 || (g[0] & 0xffc0) === 0xfe80;
  }
  // Single-label LAN hostnames without public dots (e.g. "nas", "macmini")
  return !clean.includes('.') && /^[a-z0-9-]+$/.test(clean);
}

function cleanHeaderValue(v, maxLen = 512) {
  return String(v ?? '').replace(/[\r\n\0]+/g, ' ').trim().slice(0, maxLen);
}

async function resolveVerifiedTargetIp(urlObj, allowLoopback = false) {
  const rawHost = urlObj.hostname.replace(/^\[|\]$/g, '');
  if (!rawHost) {
    throw pipelineError(400, '媒体链接缺少有效域名', 'invalid_media_url');
  }
  const directFamily = isIP(rawHost);
  if (directFamily) {
    if (!allowLoopback && !isPublicRoutableIp(rawHost)) {
      throw pipelineError(400, '安全策略拒绝访问内网、本机或保留地址媒体链接', 'ssrf_blocked');
    }
    return { address: rawHost, family: directFamily };
  }
  const lowered = rawHost.toLowerCase();
  if (!allowLoopback && (lowered === 'localhost' || lowered.endsWith('.localhost') || lowered.endsWith('.local') || lowered.endsWith('.internal'))) {
    throw pipelineError(400, '安全策略拒绝访问本地或内网域名', 'ssrf_blocked');
  }
  let records;
  try {
    records = await dnsLookup(rawHost, { all: true, verbatim: true });
  } catch {
    throw pipelineError(400, `无法解析媒体域名：${rawHost}`, 'dns_lookup_failed');
  }
  if (!Array.isArray(records) || records.length === 0) {
    throw pipelineError(400, `媒体域名无有效解析记录：${rawHost}`, 'dns_lookup_failed');
  }
  for (const rec of records) {
    if (!allowLoopback && !isPublicRoutableIp(rec.address)) {
      throw pipelineError(400, '安全策略拒绝访问解析到内网或保留 IP 的媒体链接', 'ssrf_blocked');
    }
  }
  const preferred = records.find(r => r.family === 4) || records[0];
  return { address: preferred.address, family: preferred.family };
}

export async function downloadMediaSafely({
  mediaUrl,
  destPath,
  referer = '',
  userAgent = '',
  maxBytes = MAX_REMOTE_MEDIA_DOWNLOAD_BYTES,
  timeoutMs = 90_000,
  allowLoopback = false,
  signal = undefined,
}) {
  let currentUrl;
  try {
    currentUrl = new URL(String(mediaUrl ?? '').trim());
  } catch {
    throw pipelineError(400, 'media_url 必须是合法的 http:// 或 https:// 链接', 'invalid_media_url');
  }

  const totalTimeoutMs = Math.max(50, Number(timeoutMs) || 90_000);
  const deadlineAt = Date.now() + totalTimeoutMs;
  const maxRedirects = 5;

  for (let hop = 0; hop <= maxRedirects; hop++) {
    if (signal?.aborted) {
      throw pipelineError(499, '媒体下载已取消', 'download_aborted');
    }
    if (Date.now() >= deadlineAt) {
      throw pipelineError(504, '拉取远程媒体超时', 'media_timeout');
    }
    if (currentUrl.protocol !== 'http:' && currentUrl.protocol !== 'https:') {
      throw pipelineError(400, '仅支持 http:// 或 https:// 媒体链接', 'invalid_media_scheme');
    }
    if (currentUrl.username || currentUrl.password) {
      throw pipelineError(400, '媒体链接不得内嵌账号凭据', 'invalid_media_url');
    }

    const pinned = await resolveVerifiedTargetIp(currentUrl, allowLoopback);
    if (signal?.aborted) {
      throw pipelineError(499, '媒体下载已取消', 'download_aborted');
    }
    const remainingMs = deadlineAt - Date.now();
    if (remainingMs <= 0) {
      throw pipelineError(504, '拉取远程媒体超时', 'media_timeout');
    }

    const client = currentUrl.protocol === 'https:' ? https : http;
    const headers = {
      'user-agent': cleanHeaderValue(
        userAgent || 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 AnyReadMediaFetcher/0.5',
        300,
      ),
      accept: '*/*',
    };
    const safeRef = cleanHeaderValue(referer, 512);
    if (safeRef && /^https?:\/\/\S+$/i.test(safeRef)) {
      headers.referer = safeRef;
    }

    const outcome = await new Promise((resolvePromise, rejectPromise) => {
      let settled = false;
      let activeRes = null;
      let activeWs = null;
      let wsClosed = false;
      let hardTimer = null;

      const cleanupWatchers = () => {
        if (hardTimer) {
          clearTimeout(hardTimer);
          hardTimer = null;
        }
        if (signal) {
          signal.removeEventListener('abort', onAbort);
        }
      };

      const fail = err => {
        if (settled) return;
        settled = true;
        cleanupWatchers();
        try { req.destroy(); } catch {}
        try { activeRes?.destroy(); } catch {}
        if (activeWs) {
          const wsRef = activeWs;
          const unlinkAfterClose = () => {
            try { unlinkSync(destPath); } catch {}
            rejectPromise(err);
          };
          if (wsClosed || wsRef.closed) {
            unlinkAfterClose();
          } else {
            wsRef.once('close', unlinkAfterClose);
            try { wsRef.destroy(); } catch {}
          }
        } else {
          rejectPromise(err);
        }
      };

      function onAbort() {
        fail(pipelineError(499, '媒体下载已取消', 'download_aborted'));
      }

      const req = client.request(
        currentUrl,
        {
          method: 'GET',
          headers,
          servername: isIP(currentUrl.hostname.replace(/^\[|\]$/g, '')) ? undefined : currentUrl.hostname,
          lookup: (_hostname, opts, cb) => {
            if (opts && opts.all) {
              cb(null, [{ address: pinned.address, family: pinned.family }]);
            } else {
              cb(null, pinned.address, pinned.family);
            }
          },
        },
        res => {
          activeRes = res;
          if (settled) {
            res.destroy();
            return;
          }
          const status = res.statusCode || 0;
          if ([301, 302, 303, 307, 308].includes(status)) {
            const loc = res.headers.location;
            res.resume();
            settled = true;
            cleanupWatchers();
            if (!loc) {
              rejectPromise(pipelineError(400, `媒体链接重定向 (${status}) 缺少 Location`, 'redirect_error'));
              return;
            }
            let nextTarget;
            try {
              nextTarget = new URL(loc, currentUrl);
            } catch {
              rejectPromise(pipelineError(400, '媒体链接重定向目标 URL 非法', 'redirect_error'));
              return;
            }
            resolvePromise({ redirectTo: nextTarget });
            return;
          }
          if (status < 200 || status >= 300) {
            res.resume();
            settled = true;
            cleanupWatchers();
            rejectPromise(pipelineError(422, `拉取远程媒体失败（HTTP ${status}），请确认直链有效且未过期`, 'media_http_error'));
            return;
          }

          const contentType = String(res.headers['content-type'] || '').toLowerCase();
          if (contentType.startsWith('text/html')) {
            res.resume();
            settled = true;
            cleanupWatchers();
            rejectPromise(
              pipelineError(
                422,
                '该链接返回的是网页 HTML 而非直接视频/音频流（media_url 需为直链流，或由 Agent 下载后通过本地文件/base64 传入）',
                'media_html_page',
              ),
            );
            return;
          }

          const declaredLen = Number(res.headers['content-length'] || 0);
          if (Number.isFinite(declaredLen) && declaredLen > maxBytes) {
            res.destroy();
            settled = true;
            cleanupWatchers();
            rejectPromise(
              pipelineError(413, `远程媒体体积超出上限（${Math.round(maxBytes / (1024 * 1024))} MiB）`, 'media_too_large'),
            );
            return;
          }

          const ws = createWriteStream(destPath, { mode: 0o600 });
          activeWs = ws;
          ws.once('close', () => {
            wsClosed = true;
          });
          let totalBytes = 0;

          res.on('data', chunk => {
            if (settled) return;
            totalBytes += chunk.length;
            if (totalBytes > maxBytes) {
              fail(pipelineError(413, `远程媒体流超出上限（${Math.round(maxBytes / (1024 * 1024))} MiB）`, 'media_too_large'));
              return;
            }
            if (!ws.write(chunk)) {
              res.pause();
              ws.once('drain', () => {
                if (!settled) res.resume();
              });
            }
          });
          res.on('error', err => fail(pipelineError(502, `读取远程媒体流中断：${err.message}`, 'media_stream_error')));
          ws.on('error', err => fail(pipelineError(500, `写入临时媒体失败：${err.message}`, 'disk_error')));
          res.on('end', () => {
            ws.end(() => {
              if (settled) return;
              if (totalBytes < 64) {
                settled = true;
                cleanupWatchers();
                const unlinkShort = () => {
                  try { unlinkSync(destPath); } catch {}
                  rejectPromise(pipelineError(422, '远程媒体响应内容过短或为空', 'media_empty'));
                };
                if (wsClosed || ws.closed) unlinkShort();
                else ws.once('close', unlinkShort);
                return;
              }
              settled = true;
              cleanupWatchers();
              resolvePromise({ done: true, bytes: totalBytes, contentType });
            });
          });
        },
      );

      hardTimer = setTimeout(() => {
        fail(pipelineError(504, '拉取远程媒体超时', 'media_timeout'));
      }, remainingMs);

      if (signal) {
        if (signal.aborted) {
          onAbort();
          return;
        }
        signal.addEventListener('abort', onAbort, { once: true });
      }

      req.setTimeout(Math.min(30_000, remainingMs), () => {
        fail(pipelineError(504, '拉取远程媒体超时', 'media_timeout'));
      });
      req.on('error', err => {
        fail(pipelineError(502, `连接远程媒体失败：${err.message}`, 'media_connect_error'));
      });
      req.end();
    });

    if (outcome.redirectTo) {
      currentUrl = outcome.redirectTo;
      continue;
    }
    return outcome;
  }

  throw pipelineError(400, '远程媒体重定向次数过多（> 5 次）', 'too_many_redirects');
}

// --- 3. FFmpeg / FFprobe Detection, Audio Extraction & Concatenation ---

let cachedBinaries = null;

export function detectMediaBinaries() {
  if (cachedBinaries) return cachedBinaries;
  const check = cmd => {
    try {
      const r = spawnSync(cmd, ['-version'], { stdio: 'ignore', timeout: 3000 });
      return r.status === 0;
    } catch {
      return false;
    }
  };
  cachedBinaries = {
    ffmpeg: check('ffmpeg'),
    ffprobe: check('ffprobe'),
  };
  return cachedBinaries;
}

function runProcess(cmd, args, timeoutMs = 120_000, signal = undefined) {
  return new Promise((resolvePromise, rejectPromise) => {
    if (signal?.aborted) {
      rejectPromise(pipelineError(499, `${cmd} 处理已取消`, 'job_aborted'));
      return;
    }
    const proc = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    let settled = false;
    let pendingKillError = null;
    let killFallbackTimer = null;

    const cleanup = () => {
      clearTimeout(timer);
      if (killFallbackTimer) {
        clearTimeout(killFallbackTimer);
        killFallbackTimer = null;
      }
      if (signal) signal.removeEventListener('abort', onAbort);
    };

    const finishReject = err => {
      if (settled) return;
      settled = true;
      cleanup();
      rejectPromise(err);
    };

    const finishResolve = val => {
      if (settled) return;
      settled = true;
      cleanup();
      resolvePromise(val);
    };

    const killAndAwaitClose = err => {
      if (settled || pendingKillError) return;
      pendingKillError = err;
      clearTimeout(timer);
      if (signal) signal.removeEventListener('abort', onAbort);
      try { proc.kill('SIGKILL'); } catch {}
      if (proc.exitCode !== null || proc.signalCode !== null) {
        finishReject(err);
        return;
      }
      killFallbackTimer = setTimeout(() => {
        finishReject(err);
      }, 300);
      killFallbackTimer.unref?.();
    };

    function onAbort() {
      killAndAwaitClose(pipelineError(499, `${cmd} 处理已取消`, 'job_aborted'));
    }

    const timer = setTimeout(() => {
      killAndAwaitClose(pipelineError(504, `${cmd} 处理超时`, 'ffmpeg_timeout'));
    }, timeoutMs);

    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
    }

    proc.stdout.on('data', d => {
      if (stdout.length < 16384) stdout += d.toString();
    });
    proc.stderr.on('data', d => {
      if (stderr.length < 16384) stderr += d.toString();
    });
    proc.on('error', err => {
      if (pendingKillError) {
        finishReject(pendingKillError);
        return;
      }
      finishReject(pipelineError(500, `无法启动 ${cmd}：${err.message}`, 'ffmpeg_spawn_error'));
    });
    proc.on('close', code => {
      if (pendingKillError) {
        finishReject(pendingKillError);
        return;
      }
      if (code === 0) {
        finishResolve({ stdout, stderr });
      } else {
        const cleanDetail = stderr.trim().split('\n').slice(-3).join(' ').slice(0, 220) || `exit ${code}`;
        finishReject(pipelineError(422, `媒体音轨处理失败：${cleanDetail}`, 'ffmpeg_failed'));
      }
    });
  });
}

function assertSafeLocalRegularFile(filePath) {
  let info;
  try {
    info = lstatSync(filePath);
  } catch {
    throw pipelineError(400, '本地媒体文件不存在或不可访问', 'invalid_local_file');
  }
  if (!info.isFile() || info.isSymbolicLink()) {
    throw pipelineError(400, '拒绝读取非常规文件或符号链接', 'unsafe_local_file');
  }
  return info;
}

export const ALLOWED_FFMPEG_FORMAT_WHITELIST =
  'mov,mp4,m4a,3gp,3g2,mj2,mp3,aac,wav,flac,ogg,matroska,webm,mpegts,mpeg';

const BLOCKED_PLAYLIST_OR_MANIFEST_RE =
  /^(?:\uFEFF|\s)*(?:#EXTM3U\b|ffconcat\b|\[playlist\]|<(?:\?xml|!DOCTYPE|html|MPD|ASX|smil)\b|v=0\r?\n)/i;

export function assertSafeMediaInputContainer(filePath) {
  const info = assertSafeLocalRegularFile(filePath);
  if (info.size < 16) {
    throw pipelineError(422, '媒体文件内容过短或已损坏', 'media_empty');
  }
  const head = Buffer.alloc(Math.min(512, info.size));
  const fd = openSync(filePath, 'r');
  let bytesRead = 0;
  try {
    bytesRead = readSync(fd, head, 0, head.length, 0);
  } finally {
    try { closeSync(fd); } catch {}
  }
  const sample = head.subarray(0, bytesRead);
  const asciiPrefix = sample.toString('utf8');
  if (BLOCKED_PLAYLIST_OR_MANIFEST_RE.test(asciiPrefix)) {
    throw pipelineError(
      422,
      '安全策略拒绝解析播放列表或清单格式（HLS/DASH/concat/SDP/XML），请传入直接的音视频容器流',
      'disallowed_media_format',
    );
  }
  return info;
}

export async function probeAudioDurationSec(filePath, signal = undefined) {
  if (signal?.aborted) {
    throw pipelineError(499, '音频时长探测已取消', 'job_aborted');
  }
  try {
    assertSafeMediaInputContainer(filePath);
  } catch {
    return null;
  }
  const bins = detectMediaBinaries();
  if (bins.ffprobe) {
    try {
      const { stdout } = await runProcess(
        'ffprobe',
        [
          '-v', 'error',
          '-protocol_whitelist', 'file,pipe',
          '-format_whitelist', ALLOWED_FFMPEG_FORMAT_WHITELIST,
          '-show_entries', 'format=duration',
          '-of', 'default=noprint_wrappers=1:nokey=1',
          '-i', filePath,
        ],
        15_000,
        signal,
      );
      const val = Number(stdout.trim());
      if (Number.isFinite(val) && val > 0) return val;
    } catch (err) {
      if (signal?.aborted || err?.code === 'job_aborted') throw err;
    }
  }
  return null;
}

export function sniffSupportedAudioHeader(headerBuf) {
  if (!headerBuf || headerBuf.length < 12) return null;
  if (headerBuf.subarray(4, 8).toString('ascii') === 'ftyp') {
    return { ext: '.m4a', mimeType: 'audio/mp4' };
  }
  if (headerBuf.subarray(0, 3).toString('ascii') === 'ID3') {
    return { ext: '.mp3', mimeType: 'audio/mpeg' };
  }
  const b0 = headerBuf[0];
  const b1 = headerBuf[1];
  if (b0 === 0xff && (b1 & 0xe0) === 0xe0 && (b1 & 0x18) !== 0x08 && (b1 & 0x06) !== 0x00) {
    return { ext: '.mp3', mimeType: 'audio/mpeg' };
  }
  return null;
}

/**
 * Strips all video/subtitle/data tracks and normalizes audio to mono AAC `.m4a` (`56 kbps` @ 24 kHz,
 * automatically stepping down to `32 kbps` @ 16 kHz if `> 24 MiB`).
 * Falls back cleanly to direct validated `.m4a` / `.mp3` pass-through if `ffmpeg` is absent in minimal test envs.
 */
export async function extractNormalizedAudioTrack({ inputPath, outputDir, baseName, signal = undefined }) {
  if (signal?.aborted) {
    throw pipelineError(499, '音轨抽轨已取消', 'job_aborted');
  }
  assertSafeMediaInputContainer(inputPath);
  if (!/^[A-Za-z0-9._-]{1,80}$/.test(String(baseName || ''))) {
    throw pipelineError(400, '非法输出音轨文件名标识', 'invalid_base_name');
  }
  const bins = detectMediaBinaries();
  if (bins.ffmpeg) {
    const pass1Path = join(outputDir, `${baseName}.p1.m4a`);
    await runProcess('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
      '-protocol_whitelist', 'file,pipe',
      '-format_whitelist', ALLOWED_FFMPEG_FORMAT_WHITELIST,
      '-i', inputPath,
      '-vn', '-sn', '-dn',
      '-map', '0:a:0',
      '-ac', '1',
      '-ar', '24000',
      '-c:a', 'aac',
      '-b:a', '56k',
      '-movflags', '+faststart',
      pass1Path,
    ], 120_000, signal);
    try { chmodSync(pass1Path, 0o600); } catch {}
    let finalPath = pass1Path;
    let sizeBytes = statSync(pass1Path).size;

    if (sizeBytes > GROQ_MAX_SAFE_BYTES) {
      const pass2Path = join(outputDir, `${baseName}.p2.m4a`);
      await runProcess('ffmpeg', [
        '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
        '-protocol_whitelist', 'file,pipe',
        '-format_whitelist', ALLOWED_FFMPEG_FORMAT_WHITELIST,
        '-i', inputPath,
        '-vn', '-sn', '-dn',
        '-map', '0:a:0',
        '-ac', '1',
        '-ar', '16000',
        '-c:a', 'aac',
        '-b:a', '32k',
        '-movflags', '+faststart',
        pass2Path,
      ], 120_000, signal);
      try { chmodSync(pass2Path, 0o600); } catch {}
      try { unlinkSync(pass1Path); } catch {}
      finalPath = pass2Path;
      sizeBytes = statSync(pass2Path).size;
    }

    if (sizeBytes > MAX_HOSTED_AUDIO_BYTES) {
      try { unlinkSync(finalPath); } catch {}
      throw pipelineError(
        413,
        `音频压缩后仍达 ${(sizeBytes / (1024 * 1024)).toFixed(1)} MiB（超出 25 MiB 托管上限），请裁剪片段后重试`,
        'audio_exceeds_25mb',
      );
    }

    const durationSec = await probeAudioDurationSec(finalPath, signal);
    return {
      audioPath: finalPath,
      ext: '.m4a',
      mimeType: 'audio/mp4',
      sizeBytes,
      durationSec,
    };
  }

  // Fallback when ffmpeg is absent (e.g. unit test sandbox): accept already-valid M4A / MP3 <= 25 MiB
  const st = statSync(inputPath);
  if (st.size > MAX_HOSTED_AUDIO_BYTES) {
    throw pipelineError(413, '音频文件超出 25 MiB 上限', 'audio_exceeds_25mb');
  }
  const head = readFileSync(inputPath).subarray(0, 32);
  const sniffed = sniffSupportedAudioHeader(head);
  if (!sniffed) {
    throw pipelineError(422, '当前运行环境未安装 ffmpeg，仅支持直接传入合法 .m4a 或 .mp3 音频流', 'ffmpeg_unavailable');
  }
  const outPath = join(outputDir, `${baseName}${sniffed.ext}`);
  copyFileSync(inputPath, outPath);
  try { chmodSync(outPath, 0o600); } catch {}
  return {
    audioPath: outPath,
    ext: sniffed.ext,
    mimeType: sniffed.mimeType,
    sizeBytes: st.size,
    durationSec: null,
  };
}

// --- 4. Deepgram Aura-2 Natural Sentence/Paragraph Chunker (<= 1,800 chars, strictly < 2,000 limit) ---

export function splitOversizedSentence(raw, limit = 1800) {
  const safeLimit = Math.max(80, limit);
  let remaining = String(raw ?? '').trim();
  const result = [];
  const clauseDelims = new Set([',', ';', ':', '—', '–', '.', '!', '?']);

  while (remaining.length > 0) {
    if (remaining.length <= safeLimit) {
      result.push(remaining);
      break;
    }
    const windowStr = remaining.slice(0, safeLimit);
    const halfOffset = Math.floor(safeLimit / 2);
    let splitIdx = -1;

    for (let i = windowStr.length - 1; i >= halfOffset; i--) {
      if (clauseDelims.has(windowStr[i])) {
        splitIdx = i + 1;
        break;
      }
    }
    if (splitIdx < 0) {
      for (let i = windowStr.length - 1; i >= 1; i--) {
        if (/\s/.test(windowStr[i])) {
          splitIdx = i;
          break;
        }
      }
    }
    const cut = splitIdx > 0 ? splitIdx : safeLimit;
    const piece = remaining.slice(0, cut).trim();
    if (piece) result.push(piece);
    remaining = remaining.slice(cut).trim();
  }
  return result;
}

export function planTTSChunks(paragraphs, maxChars = 1800) {
  const limit = Math.max(120, Math.min(1950, maxChars));
  const chunks = [];
  let currentText = '';
  let currentSentenceIds = [];

  const flush = () => {
    const trimmed = currentText.trim();
    if (trimmed) {
      chunks.push({
        index: chunks.length,
        text: trimmed,
        sentenceIds: [...currentSentenceIds],
      });
    }
    currentText = '';
    currentSentenceIds = [];
  };

  for (const para of paragraphs || []) {
    const cleanSentences = [];
    for (const s of para.sentences || []) {
      const t = String(s.text ?? '').replace(/\s+/g, ' ').trim();
      if (t) cleanSentences.push({ id: s.id, text: t });
    }
    if (!cleanSentences.length) continue;

    const wholePara = cleanSentences.map(s => s.text).join(' ');
    if (wholePara.length <= limit) {
      if (!currentText) {
        currentText = wholePara;
        currentSentenceIds = cleanSentences.map(s => s.id);
      } else if (currentText.length + 2 + wholePara.length <= limit) {
        currentText += `\n\n${wholePara}`;
        currentSentenceIds.push(...cleanSentences.map(s => s.id));
      } else {
        flush();
        currentText = wholePara;
        currentSentenceIds = cleanSentences.map(s => s.id);
      }
      continue;
    }

    for (let sentPos = 0; sentPos < cleanSentences.length; sentPos++) {
      const sent = cleanSentences[sentPos];
      const sep = !currentText ? '' : sentPos === 0 ? '\n\n' : ' ';
      if (sent.text.length <= limit) {
        if (currentText && currentText.length + sep.length + sent.text.length <= limit) {
          currentText += sep + sent.text;
          currentSentenceIds.push(sent.id);
        } else {
          flush();
          currentText = sent.text;
          currentSentenceIds = [sent.id];
        }
      } else {
        flush();
        const pieces = splitOversizedSentence(sent.text, limit);
        pieces.forEach((piece, subIdx) => {
          chunks.push({
            index: chunks.length,
            text: piece,
            sentenceIds: subIdx === 0 ? [sent.id] : [],
          });
        });
      }
    }
  }

  flush();
  return chunks;
}

// --- 5. ASR Parsers (Groq Whisper verbose_json & Deepgram Nova-3) ---

function parseStrictTimingSec(v) {
  if (v === null || v === undefined || v === '' || typeof v === 'boolean') return NaN;
  if (typeof v === 'number') return Number.isFinite(v) ? v : NaN;
  if (typeof v === 'string') {
    const trimmed = v.trim();
    if (!trimmed) return NaN;
    const n = Number(trimmed);
    return Number.isFinite(n) ? n : NaN;
  }
  return NaN;
}

export function parseGroqVerboseJSON(decoded) {
  if (!decoded || typeof decoded !== 'object') {
    throw pipelineError(502, 'Groq ASR 返回了无效 JSON', 'asr_invalid_json');
  }
  const words = [];
  if (Array.isArray(decoded.words) && decoded.words.length > 0) {
    for (const item of decoded.words) {
      const w = String(item?.word ?? '').trim();
      const st = parseStrictTimingSec(item?.start);
      const en = parseStrictTimingSec(item?.end);
      if (!w || !Number.isFinite(st) || !Number.isFinite(en)) continue;
      const safeStart = Math.max(0, st);
      const safeEnd = Math.max(safeStart, en);
      words.push({ word: w, startSec: safeStart, endSec: safeEnd });
    }
  } else if (Array.isArray(decoded.segments) && decoded.segments.length > 0) {
    for (const seg of decoded.segments) {
      const raw = String(seg?.text ?? '').trim();
      const st = parseStrictTimingSec(seg?.start);
      const en = parseStrictTimingSec(seg?.end);
      if (!raw || !Number.isFinite(st) || !Number.isFinite(en)) continue;
      const parts = raw.split(/\s+/).filter(Boolean);
      if (!parts.length) continue;
      const span = Math.max(0.02, en - st);
      const totalChars = Math.max(1, parts.reduce((acc, p) => acc + p.length, 0));
      let cursor = Math.max(0, st);
      for (const part of parts) {
        const share = span * (Math.max(1, part.length) / totalChars);
        const next = Math.min(Math.max(cursor, en), cursor + share);
        words.push({ word: part, startSec: cursor, endSec: next });
        cursor = next;
      }
    }
  }

  const segments = Array.isArray(decoded.segments)
    ? decoded.segments
        .map(s => {
          const st = parseStrictTimingSec(s?.start);
          const en = parseStrictTimingSec(s?.end);
          return {
            text: String(s?.text ?? '').trim(),
            start_ms: Number.isFinite(st) ? Math.max(0, Math.round(st * 1000)) : 0,
            end_ms: Number.isFinite(en) ? Math.max(0, Math.round(en * 1000)) : 0,
          };
        })
        .filter(s => s.text)
    : [];

  const transcriptText =
    String(decoded.text ?? '').trim() ||
    segments.map(s => s.text).join(' ').trim() ||
    words.map(w => w.word).join(' ').trim();

  const durRaw = Number(decoded.duration);
  const durationSec = Number.isFinite(durRaw) && durRaw > 0 ? durRaw : words.at(-1)?.endSec ?? null;
  return { words, segments, transcriptText, durationSec };
}

export function parseDeepgramListenJSON(decoded) {
  if (!decoded || typeof decoded !== 'object') {
    throw pipelineError(502, 'Deepgram ASR 返回了无效 JSON', 'asr_invalid_json');
  }
  const alt = decoded?.results?.channels?.[0]?.alternatives?.[0];
  const rawWords = Array.isArray(alt?.words) ? alt.words : [];
  const words = [];
  for (const item of rawWords) {
    const w = String(item?.punctuated_word ?? item?.word ?? '').trim();
    const st = parseStrictTimingSec(item?.start);
    const en = parseStrictTimingSec(item?.end);
    if (!w || !Number.isFinite(st) || !Number.isFinite(en)) continue;
    const safeStart = Math.max(0, st);
    const safeEnd = Math.max(safeStart, en);
    words.push({ word: w, startSec: safeStart, endSec: safeEnd });
  }
  const transcriptText = String(alt?.transcript ?? '').trim() || words.map(w => w.word).join(' ').trim();
  const durRaw = Number(decoded?.metadata?.duration);
  const durationSec = Number.isFinite(durRaw) && durRaw > 0 ? durRaw : words.at(-1)?.endSec ?? null;
  return { words, segments: [], transcriptText, durationSec };
}

// --- 6. Deterministic Monotonic Forced Aligner (Anchor LIS + Banded Fuzzy Needleman-Wunsch) ---

const CARDINAL_TO_DIGITS = Object.freeze({
  zero: '0', one: '1', two: '2', three: '3', four: '4',
  five: '5', six: '6', seven: '7', eight: '8', nine: '9',
  ten: '10', eleven: '11', twelve: '12', thirteen: '13', fourteen: '14',
  fifteen: '15', sixteen: '16', seventeen: '17', eighteen: '18', nineteen: '19',
  twenty: '20', thirty: '30', forty: '40', fifty: '50',
  sixty: '60', seventy: '70', eighty: '80', ninety: '90', hundred: '100',
});

const SPECIAL_CONTRACTIONS = Object.freeze({
  "won't": ['will', 'not'],
  "can't": ['can', 'not'],
  cannot: ['can', 'not'],
  "shan't": ['shall', 'not'],
  "ain't": ['is', 'not'],
  "i'm": ['i', 'am'],
  "let's": ['let', 'us'],
  gonna: ['going', 'to'],
  wanna: ['want', 'to'],
  gotta: ['got', 'to'],
  kinda: ['kind', 'of'],
  sorta: ['sort', 'of'],
});

export function canonicalizeToken(raw) {
  const normalized = String(raw ?? '')
    .replace(/[’‘]/g, "'")
    .replace(/[—–]/g, ' ')
    .toLowerCase();

  const roughParts = normalized.split(/[\s\-/]+/);
  const out = [];

  for (const rough of roughParts) {
    if (!rough) continue;
    const hasPercent = rough.includes('%');
    const trimmed = rough.replace(/^[^a-z0-9']+|[^a-z0-9']+$/g, '');
    if (!trimmed) {
      if (hasPercent) out.push('percent');
      continue;
    }

    if (SPECIAL_CONTRACTIONS[trimmed]) {
      out.push(...SPECIAL_CONTRACTIONS[trimmed]);
    } else if (trimmed.endsWith("n't") && trimmed.length > 3) {
      const stem = trimmed.slice(0, -3);
      if (stem) out.push(stem);
      out.push('not');
    } else if (trimmed.endsWith("'re") && trimmed.length > 3) {
      out.push(trimmed.slice(0, -3), 'are');
    } else if (trimmed.endsWith("'ve") && trimmed.length > 3) {
      out.push(trimmed.slice(0, -3), 'have');
    } else if (trimmed.endsWith("'ll") && trimmed.length > 3) {
      out.push(trimmed.slice(0, -3), 'will');
    } else if (trimmed.endsWith("'d") && trimmed.length > 2) {
      out.push(trimmed.slice(0, -2), 'would');
    } else if (trimmed.endsWith("'s") && trimmed.length > 2) {
      const stem = trimmed.slice(0, -2);
      out.push(CARDINAL_TO_DIGITS[stem] ?? stem);
    } else {
      const clean = trimmed.replace(/'/g, '');
      if (clean) out.push(CARDINAL_TO_DIGITS[clean] ?? clean);
    }

    if (hasPercent) out.push('percent');
  }
  return out;
}

let editDistPrevBuf = new Int32Array(64);
let editDistCurBuf = new Int32Array(64);

function asciiEditDistance(a, b, maxAllowed) {
  const la = a.length;
  const lb = b.length;
  if (Math.abs(la - lb) > maxAllowed) return maxAllowed + 1;
  const needed = lb + 1;
  if (editDistPrevBuf.length < needed) {
    let cap = editDistPrevBuf.length;
    while (cap < needed) cap *= 2;
    editDistPrevBuf = new Int32Array(cap);
    editDistCurBuf = new Int32Array(cap);
  }
  let prev = editDistPrevBuf;
  let cur = editDistCurBuf;
  for (let j = 0; j <= lb; j++) prev[j] = j;
  for (let i = 1; i <= la; i++) {
    cur[0] = i;
    let rowMin = i;
    const ca = a.charCodeAt(i - 1);
    for (let j = 1; j <= lb; j++) {
      const cost = ca === b.charCodeAt(j - 1) ? 0 : 1;
      const up = prev[j] + 1;
      const left = cur[j - 1] + 1;
      const diag = prev[j - 1] + cost;
      const v = up < left ? (up < diag ? up : diag) : (left < diag ? left : diag);
      cur[j] = v;
      if (v < rowMin) rowMin = v;
    }
    if (rowMin > maxAllowed) return maxAllowed + 1;
    const tmp = prev;
    prev = cur;
    cur = tmp;
  }
  return prev[lb];
}

function tokenMatchScore(x, y) {
  if (x === y) return 5;
  const lx = x.length;
  const ly = y.length;
  if (lx < 3 || ly < 3 || Math.abs(lx - ly) > 3) return -3;
  let commonPrefix = 0;
  const minLen = Math.min(lx, ly);
  while (commonPrefix < minLen && x.charCodeAt(commonPrefix) === y.charCodeAt(commonPrefix)) {
    commonPrefix++;
  }
  const maxLen = Math.max(lx, ly);
  if (commonPrefix >= 5 || (commonPrefix >= 4 && maxLen <= 6)) return 3;
  const dist = asciiEditDistance(x, y, 2);
  if (dist === 1 && maxLen >= 4) return 3;
  if (dist === 2 && maxLen >= 7) return 2;
  return -3;
}

function runStrictAsrLIS(sortedPairs) {
  if (!sortedPairs.length) return [];
  const tails = [];
  const parent = new Int32Array(sortedPairs.length).fill(-1);
  for (let idx = 0; idx < sortedPairs.length; idx++) {
    const val = sortedPairs[idx].asrIdx;
    let lo = 0;
    let hi = tails.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (sortedPairs[tails[mid]].asrIdx < val) lo = mid + 1;
      else hi = mid;
    }
    if (lo > 0) parent[idx] = tails[lo - 1];
    if (lo === tails.length) tails.push(idx);
    else tails[lo] = idx;
  }
  if (!tails.length) return [];
  const chain = [];
  let cur = tails[tails.length - 1];
  while (cur >= 0) {
    chain.push(sortedPairs[cur]);
    cur = parent[cur];
  }
  chain.reverse();
  return chain;
}

function findUniqueSingleWordAnchorsInGap(articleNorms, asrNorms, artLo, artHi, asrLo, asrHi) {
  const artUnique = new Map();
  for (let i = artLo; i < artHi; i++) {
    const w = articleNorms[i];
    if (w.length < 5) continue;
    artUnique.set(w, artUnique.has(w) ? -1 : i);
  }
  if (!artUnique.size) return [];

  const asrUnique = new Map();
  for (let j = asrLo; j < asrHi; j++) {
    const w = asrNorms[j];
    if (w.length < 5 || (artUnique.get(w) ?? -1) < 0) continue;
    asrUnique.set(w, asrUnique.has(w) ? -1 : j);
  }
  if (!asrUnique.size) return [];

  const singlePairs = [];
  for (const [w, ai] of artUnique.entries()) {
    if (ai < 0) continue;
    const bj = asrUnique.get(w);
    if (bj !== undefined && bj >= 0) {
      singlePairs.push({ artIdx: ai, asrIdx: bj });
    }
  }
  if (!singlePairs.length) return [];
  singlePairs.sort((lhs, rhs) => lhs.artIdx - rhs.artIdx);
  return runStrictAsrLIS(singlePairs);
}

function findMonotonicAnchors(articleNorms, asrNorms) {
  const n = articleNorms.length;
  const m = asrNorms.length;
  if (n < 12 || m < 12) return [];

  const artBigrams = new Map();
  const asrBigrams = new Map();
  for (let i = 0; i < n - 1; i++) {
    const k = `${articleNorms[i]}|${articleNorms[i + 1]}`;
    const arr = artBigrams.get(k);
    if (arr) arr.push(i);
    else artBigrams.set(k, [i]);
  }
  for (let j = 0; j < m - 1; j++) {
    const k = `${asrNorms[j]}|${asrNorms[j + 1]}`;
    const arr = asrBigrams.get(k);
    if (arr) arr.push(j);
    else asrBigrams.set(k, [j]);
  }

  const pairs = [];
  for (const [k, aList] of artBigrams.entries()) {
    if (aList.length > 2) continue;
    const bList = asrBigrams.get(k);
    if (!bList || bList.length > 2) continue;
    for (const ai of aList) {
      for (const bj of bList) {
        pairs.push({ artIdx: ai, asrIdx: bj });
      }
    }
  }

  const bigramAnchors = [];
  if (pairs.length > 0) {
    // Sort ties in artIdx by asrIdx DESC so identical artIdx rows never chain inside 1D LIS
    pairs.sort((lhs, rhs) => (lhs.artIdx !== rhs.artIdx ? lhs.artIdx - rhs.artIdx : rhs.asrIdx - lhs.asrIdx));
    const chain = runStrictAsrLIS(pairs);
    for (const item of chain) {
      const prev = bigramAnchors.at(-1);
      if (prev && (item.artIdx <= prev.artIdx + 1 || item.asrIdx <= prev.asrIdx + 1)) continue;
      bigramAnchors.push(item);
    }
  }

  // Refine any large gap (> 512 tokens on both sides) using unique single-word anchors (count === 1 && length >= 5)
  const refined = [];
  for (let k = 0; k <= bigramAnchors.length; k++) {
    const artLo = k === 0 ? 0 : bigramAnchors[k - 1].artIdx + 2;
    const asrLo = k === 0 ? 0 : bigramAnchors[k - 1].asrIdx + 2;
    const artHi = k === bigramAnchors.length ? n : bigramAnchors[k].artIdx;
    const asrHi = k === bigramAnchors.length ? m : bigramAnchors[k].asrIdx;
    if (artHi - artLo > 512 && asrHi - asrLo > 512) {
      const secondary = findUniqueSingleWordAnchorsInGap(articleNorms, asrNorms, artLo, artHi, asrLo, asrHi);
      if (secondary.length > 0) refined.push(...secondary);
    }
    if (k < bigramAnchors.length) {
      refined.push(bigramAnchors[k]);
    }
  }
  return refined;
}

function bandedFuzzyDP(a, b) {
  const n = a.length;
  const m = b.length;
  if (!n || !m) return new Array(n).fill(null);

  const minStepBand = Math.ceil(m / Math.max(1, n)) + 16;
  const band = Math.min(
    Math.max(384, minStepBand),
    Math.max(96, Math.floor(Math.abs(m - n) / 4) + Math.floor(Math.max(n, m) / 4)),
  );
  const negInf = -536870912;
  const gapPenalty = -2;

  const rowMinArr = new Int32Array(n + 1);
  const rowMaxArr = new Int32Array(n + 1);
  const ptrRows = new Array(n + 1);

  const row0Max = Math.min(m, band);
  rowMinArr[0] = 0;
  rowMaxArr[0] = row0Max;
  const row0Ptr = new Uint8Array(row0Max + 1).fill(2);
  row0Ptr[0] = 0;
  ptrRows[0] = row0Ptr;

  let prevScores = new Int32Array(row0Max + 1);
  for (let j = 0; j <= row0Max; j++) prevScores[j] = j * gapPenalty;

  for (let i = 1; i <= n; i++) {
    const pMin = rowMinArr[i - 1];
    const pMax = rowMaxArr[i - 1];
    const center = Math.floor((i * m) / Math.max(1, n));
    const jMin = Math.min(pMax, Math.max(0, center - band));
    const jMax = Math.max(pMin, Math.min(m, center + band));
    const width = jMax - jMin + 1;
    const curScores = new Int32Array(width).fill(negInf);
    const curPtrs = new Uint8Array(width).fill(1);

    const prevAt = j => (j >= pMin && j <= pMax ? prevScores[j - pMin] : negInf);

    for (let j = jMin; j <= jMax; j++) {
      const offset = j - jMin;
      if (j === 0) {
        curScores[offset] = prevAt(0) + gapPenalty;
        curPtrs[offset] = 1;
        continue;
      }
      let best = prevAt(j) + gapPenalty;
      let bestDir = 1;

      if (offset > 0) {
        const left = curScores[offset - 1] + gapPenalty;
        if (left > best) {
          best = left;
          bestDir = 2;
        }
      }

      const diagBase = prevAt(j - 1);
      if (diagBase > negInf / 2) {
        const diag = diagBase + tokenMatchScore(a[i - 1], b[j - 1]);
        if (diag >= best) {
          best = diag;
          bestDir = 0;
        }
      }
      curScores[offset] = best;
      curPtrs[offset] = bestDir;
    }

    rowMinArr[i] = jMin;
    rowMaxArr[i] = jMax;
    ptrRows[i] = curPtrs;
    prevScores = curScores;
  }

  const aligned = new Array(n).fill(null);
  let ci = n;
  let cj = Math.min(m, rowMaxArr[n]);

  while (ci > 0 || cj > 0) {
    if (ci === 0) break;
    const rMin = rowMinArr[ci];
    const rMax = rowMaxArr[ci];
    if (cj < rMin || cj > rMax) {
      if (cj > rMax) cj--;
      else ci--;
      continue;
    }
    const dir = ptrRows[ci][cj - rMin];
    if (dir === 0 && cj > 0) {
      if (tokenMatchScore(a[ci - 1], b[cj - 1]) > 0) {
        aligned[ci - 1] = cj - 1;
      }
      ci--;
      cj--;
    } else if (dir === 1) {
      ci--;
    } else {
      cj--;
    }
  }
  return aligned;
}

function alignTokenSequences(articleNorms, asrNorms) {
  const n = articleNorms.length;
  const m = asrNorms.length;
  if (!n || !m) return new Array(n).fill(null);

  const result = new Array(n).fill(null);
  const anchors = findMonotonicAnchors(articleNorms, asrNorms);

  let prevArt = 0;
  let prevAsr = 0;
  for (const anchor of anchors) {
    if (anchor.artIdx > prevArt && anchor.asrIdx > prevAsr) {
      const sub = bandedFuzzyDP(articleNorms.slice(prevArt, anchor.artIdx), asrNorms.slice(prevAsr, anchor.asrIdx));
      for (let i = 0; i < sub.length; i++) {
        if (sub[i] !== null) result[prevArt + i] = prevAsr + sub[i];
      }
    }
    result[anchor.artIdx] = anchor.asrIdx;
    prevArt = anchor.artIdx + 1;
    prevAsr = anchor.asrIdx + 1;
  }

  if (prevArt < n && prevAsr < m) {
    const tail = bandedFuzzyDP(articleNorms.slice(prevArt, n), asrNorms.slice(prevAsr, m));
    for (let i = 0; i < tail.length; i++) {
      if (tail[i] !== null) result[prevArt + i] = prevAsr + tail[i];
    }
  }
  return result;
}

function distributeProportionally(weights, windowStartMs, windowEndMs) {
  if (!weights.length) return [];
  const safeStart = Math.max(0, Math.round(windowStartMs));
  const safeEnd = Math.max(safeStart + weights.length, Math.round(windowEndMs));
  const span = safeEnd - safeStart;
  const totalWeight = Math.max(1, weights.reduce((acc, w) => acc + Math.max(1, w), 0));

  const out = [];
  let accWeight = 0;
  let prevEnd = safeStart;
  for (let idx = 0; idx < weights.length; idx++) {
    accWeight += Math.max(1, weights[idx]);
    let nextEnd;
    if (idx + 1 === weights.length) {
      nextEnd = safeEnd;
    } else {
      const target = safeStart + Math.floor((span * accWeight) / totalWeight);
      const maxAllowed = safeEnd - (weights.length - 1 - idx);
      nextEnd = Math.min(maxAllowed, Math.max(prevEnd + 1, target));
    }
    const item = { startMs: prevEnd, endMs: Math.max(prevEnd + 1, nextEnd) };
    out.push(item);
    prevEnd = item.endMs;
  }
  return out;
}

function applyBuffersAndEnforceMonotonicity(bounds, totalDurationMs, leadPadMs, tailPadMs) {
  const count = bounds.length;
  if (!count) return [];
  const ceilMs = Math.max(count, Math.round(totalDurationMs));

  const mono = bounds.map(b => ({ startMs: b.startMs, endMs: b.endMs }));
  let runningFloor = 0;
  for (let idx = 0; idx < count; idx++) {
    const maxStart = Math.max(runningFloor, ceilMs - (count - idx));
    const st = Math.min(maxStart, Math.max(runningFloor, mono[idx].startMs));
    const maxEnd = Math.max(st + 1, ceilMs - (count - 1 - idx));
    const en = Math.min(maxEnd, Math.max(st + 1, mono[idx].endMs));
    mono[idx] = { startMs: st, endMs: en };
    runningFloor = en;
  }

  const padded = new Array(count);
  for (let idx = 0; idx < count; idx++) {
    const prevEnd = idx === 0 ? 0 : padded[idx - 1].endMs;
    const newStart = Math.max(prevEnd, mono[idx].startMs - leadPadMs);
    const nextRawStart = idx + 1 < count ? mono[idx + 1].startMs : ceilMs;
    const gapToNext = Math.max(0, nextRawStart - mono[idx].endMs);
    const allowedTail = idx + 1 < count ? Math.min(tailPadMs, Math.floor(gapToNext / 2)) : Math.min(tailPadMs, gapToNext);
    const newEnd = Math.min(ceilMs - (count - 1 - idx), Math.max(newStart + 1, mono[idx].endMs + allowedTail));
    padded[idx] = { startMs: newStart, endMs: newEnd };
  }
  return padded;
}

function buildFinalAlignmentResult({ paragraphs, flatSentences, bounds, matchedWords, totalArticleWords, matchedRatioOverride, durationSec }) {
  const updatedParagraphs = paragraphs.map(p => ({
    ...p,
    sentences: p.sentences.map(s => ({ ...s })),
  }));
  const timestamps = [];

  for (let flatIdx = 0; flatIdx < flatSentences.length && flatIdx < bounds.length; flatIdx++) {
    const entry = flatSentences[flatIdx];
    const b = bounds[flatIdx];
    const targetSent = updatedParagraphs[entry.paragraphPos].sentences[entry.sentencePos];
    targetSent.start_ms = b.startMs;
    targetSent.end_ms = b.endMs;
    timestamps.push({
      id: targetSent.id,
      paragraph_index: entry.paragraphIndex,
      sentence_index: targetSent.index,
      start_ms: b.startMs,
      end_ms: b.endMs,
    });
  }

  const matchedRatio =
    matchedRatioOverride !== undefined
      ? matchedRatioOverride
      : totalArticleWords > 0
        ? Math.min(1, Math.max(0, matchedWords / totalArticleWords))
        : 0;

  return {
    paragraphs: updatedParagraphs,
    timestamps,
    matchedWords,
    totalArticleWords,
    matchedRatio: Number(matchedRatio.toFixed(4)),
    durationSec,
  };
}

export function alignTranscript({
  paragraphs,
  asrWords,
  audioDurationSec = null,
  leadPadMs = 60,
  tailPadMs = 70,
}) {
  const minSentenceSpanMs = 120;
  const articleTokens = [];
  const flatSentences = [];

  (paragraphs || []).forEach((para, pPos) => {
    (para.sentences || []).forEach((sent, sPos) => {
      const startTok = articleTokens.length;
      const roughWords = String(sent.text ?? '').trim().split(/\s+/).filter(Boolean);
      for (const rw of roughWords) {
        for (const norm of canonicalizeToken(rw)) {
          articleTokens.push({ norm, sentenceOrdinal: flatSentences.length });
        }
      }
      const endTok = articleTokens.length;
      const weight = Math.max(4, String(sent.text ?? '').trim().length);
      flatSentences.push({
        paragraphPos: pPos,
        sentencePos: sPos,
        paragraphIndex: para.index ?? pPos,
        sentence: sent,
        tokenStart: startTok,
        tokenEnd: endTok,
        weight,
      });
    });
  });

  const asrTokens = [];
  for (const w of asrWords || []) {
    const norms = canonicalizeToken(w.word);
    if (!norms.length) continue;
    const stMs = Math.max(0, Math.round(Number(w.startSec || 0) * 1000));
    const enMs = Math.max(stMs + 10, Math.round(Number(w.endSec || 0) * 1000));
    if (norms.length === 1) {
      asrTokens.push({ norm: norms[0], startMs: stMs, endMs: enMs });
    } else {
      const totalChars = Math.max(1, norms.reduce((acc, p) => acc + Math.max(1, p.length), 0));
      const span = Math.max(norms.length, enMs - stMs);
      let cursor = stMs;
      norms.forEach((part, idx) => {
        const next =
          idx + 1 === norms.length
            ? enMs
            : Math.min(enMs, cursor + Math.max(1, Math.floor((span * Math.max(1, part.length)) / totalChars)));
        asrTokens.push({ norm: part, startMs: cursor, endMs: Math.max(cursor, next) });
        cursor = next;
      });
    }
  }

  const inferredMaxMs = Math.max(
    asrTokens.at(-1)?.endMs ?? 0,
    audioDurationSec && Number.isFinite(audioDurationSec) ? Math.round(audioDurationSec * 1000) : 0,
  );
  const totalDurationMs = Math.max(flatSentences.length * minSentenceSpanMs, inferredMaxMs, 500);
  const durationSec = Math.max(1, Math.round(totalDurationMs / 1000));

  if (!flatSentences.length) {
    return { paragraphs, timestamps: [], matchedWords: 0, totalArticleWords: 0, matchedRatio: 0, durationSec };
  }

  if (!asrTokens.length || !articleTokens.length) {
    const fallbackBounds = distributeProportionally(
      flatSentences.map(f => f.weight),
      0,
      totalDurationMs,
    );
    return buildFinalAlignmentResult({
      paragraphs,
      flatSentences,
      bounds: fallbackBounds,
      matchedWords: 0,
      totalArticleWords: articleTokens.length,
      durationSec,
    });
  }

  const matchedASR = alignTokenSequences(
    articleTokens.map(t => t.norm),
    asrTokens.map(t => t.norm),
  );
  const matchedWords = matchedASR.reduce((acc, v) => acc + (v !== null ? 1 : 0), 0);
  const matchedRatio = Math.min(1, Math.max(0, matchedWords / Math.max(1, articleTokens.length)));

  const sCount = flatSentences.length;
  const rawBounds = new Array(sCount).fill(null);

  for (let sIdx = 0; sIdx < sCount; sIdx++) {
    const { tokenStart, tokenEnd } = flatSentences[sIdx];
    if (tokenEnd <= tokenStart) continue;
    let firstHit = null;
    let lastHit = null;
    for (let tIdx = tokenStart; tIdx < tokenEnd; tIdx++) {
      const asrIdx = matchedASR[tIdx];
      if (asrIdx !== null) {
        if (!firstHit) firstHit = { artPos: tIdx, asrIdx };
        lastHit = { artPos: tIdx, asrIdx };
      }
    }
    if (!firstHit || !lastHit) continue;

    let stMs = asrTokens[firstHit.asrIdx].startMs;
    let enMs = Math.max(stMs + 40, asrTokens[lastHit.asrIdx].endMs);

    const leadingUnmatched = firstHit.artPos - tokenStart;
    if (leadingUnmatched > 0) {
      const floorMs = firstHit.asrIdx > 0 ? asrTokens[firstHit.asrIdx - 1].endMs : 0;
      stMs = Math.max(floorMs, stMs - leadingUnmatched * 240);
    }
    const trailingUnmatched = tokenEnd - 1 - lastHit.artPos;
    if (trailingUnmatched > 0) {
      const ceilMs = lastHit.asrIdx + 1 < asrTokens.length ? asrTokens[lastHit.asrIdx + 1].startMs : totalDurationMs;
      enMs = Math.max(enMs, Math.min(Math.max(enMs, ceilMs), enMs + trailingUnmatched * 240));
    }
    rawBounds[sIdx] = {
      startMs: Math.max(0, stMs),
      endMs: Math.min(totalDurationMs, Math.max(stMs + 40, enMs)),
    };
  }

  const filledBounds = new Array(sCount);
  let i = 0;
  while (i < sCount) {
    if (rawBounds[i]) {
      filledBounds[i] = rawBounds[i];
      i++;
    } else {
      let j = i;
      while (j < sCount && !rawBounds[j]) j++;
      const windowStart = i > 0 ? filledBounds[i - 1].endMs : 0;
      const rawWindowEnd = j < sCount ? rawBounds[j].startMs : totalDurationMs;
      const windowEnd = Math.max(windowStart + (j - i) * 60, Math.min(totalDurationMs, rawWindowEnd));
      const interpolated = distributeProportionally(
        flatSentences.slice(i, j).map(f => f.weight),
        windowStart,
        windowEnd,
      );
      for (let k = 0; k < j - i; k++) filledBounds[i + k] = interpolated[k];
      i = j;
    }
  }

  const finalizedBounds = applyBuffersAndEnforceMonotonicity(
    filledBounds,
    totalDurationMs,
    Math.max(0, leadPadMs),
    Math.max(0, tailPadMs),
  );

  return buildFinalAlignmentResult({
    paragraphs,
    flatSentences,
    bounds: finalizedBounds,
    matchedWords,
    totalArticleWords: articleTokens.length,
    matchedRatioOverride: matchedRatio,
    durationSec,
  });
}

export function alignFromSynthesizedChunks({ paragraphs, chunks, chunkTimingsMs, totalDurationMs }) {
  const flatSentences = [];
  const ordinalById = new Map();
  let totalWords = 0;

  (paragraphs || []).forEach((para, pPos) => {
    (para.sentences || []).forEach((sent, sPos) => {
      ordinalById.set(sent.id, flatSentences.length);
      const text = String(sent.text ?? '');
      totalWords += text.trim().split(/\s+/).filter(Boolean).length;
      const pauseCount = (text.match(/[,;:—]/g) || []).length;
      const weight = Math.max(8, text.length + pauseCount * 12 + 18);
      flatSentences.push({
        paragraphPos: pPos,
        sentencePos: sPos,
        paragraphIndex: para.index ?? pPos,
        sentence: sent,
        weight,
      });
    });
  });

  const safeTotalMs = Math.max(flatSentences.length * 120, totalDurationMs || 0, chunkTimingsMs.at(-1)?.endMs ?? 500);
  const durationSec = Math.max(1, Math.round(safeTotalMs / 1000));
  if (!flatSentences.length) {
    return { paragraphs, timestamps: [], matchedWords: 0, totalArticleWords: 0, matchedRatio: 1, durationSec };
  }

  const assigned = new Array(flatSentences.length).fill(null);
  const pairCount = Math.min(chunks.length, chunkTimingsMs.length);
  let idx = 0;
  while (idx < pairCount) {
    const sids = chunks[idx].sentenceIds || [];
    let endChunkIdx = idx;
    while (endChunkIdx + 1 < pairCount && !(chunks[endChunkIdx + 1].sentenceIds || []).length) {
      endChunkIdx++;
    }
    const spanStart = chunkTimingsMs[idx].startMs;
    const spanEnd = Math.max(spanStart + 80, chunkTimingsMs[endChunkIdx].endMs);
    const ordinals = sids.map(id => ordinalById.get(id)).filter(v => v !== undefined);
    if (ordinals.length) {
      const parts = distributeProportionally(
        ordinals.map(o => flatSentences[o].weight),
        spanStart,
        spanEnd,
      );
      ordinals.forEach((ord, pos) => {
        assigned[ord] = parts[pos];
      });
    }
    idx = endChunkIdx + 1;
  }

  const rawBounds = assigned.every(Boolean)
    ? assigned
    : distributeProportionally(
        flatSentences.map(f => f.weight),
        0,
        safeTotalMs,
      );

  const finalized = applyBuffersAndEnforceMonotonicity(rawBounds, safeTotalMs, 0, 0);
  return buildFinalAlignmentResult({
    paragraphs,
    flatSentences,
    bounds: finalized,
    matchedWords: totalWords,
    totalArticleWords: totalWords,
    matchedRatioOverride: 1,
    durationSec,
  });
}

// --- 7. Groq & Deepgram HTTP Clients (Zero-Dependency Multipart & Retries) ---

function extractProviderErrorMessage(rawText, status) {
  try {
    const obj = JSON.parse(rawText);
    const msg = obj?.error?.message || obj?.err_msg || obj?.message;
    if (msg) return String(msg).slice(0, 180);
  } catch {}
  return `HTTP ${status}`;
}

function makeTimeoutSignal(timeoutMs, externalSignal) {
  const t = AbortSignal.timeout(timeoutMs);
  return externalSignal ? AbortSignal.any([t, externalSignal]) : t;
}

async function callGroqASR({ audioBuffer, filename, mimeType, apiKey, model, endpoint, signal }) {
  const boundary = `----AnyReadGroqBoundary${randomBytes(12).toString('hex')}`;
  const parts = [];
  const pushField = (name, value) => {
    parts.push(
      Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${name}"\r\n\r\n${value}\r\n`, 'utf8'),
    );
  };
  pushField('model', model || DEFAULT_GROQ_MODEL);
  pushField('language', 'en');
  pushField('response_format', 'verbose_json');
  pushField('timestamp_granularities[]', 'word');
  pushField('timestamp_granularities[]', 'segment');
  pushField('temperature', '0');

  parts.push(
    Buffer.from(
      `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${filename}"\r\nContent-Type: ${mimeType}\r\n\r\n`,
      'utf8',
    ),
  );
  parts.push(audioBuffer);
  parts.push(Buffer.from(`\r\n--${boundary}--\r\n`, 'utf8'));
  const body = Buffer.concat(parts);

  const res = await fetch(endpoint, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${apiKey}`,
      'content-type': `multipart/form-data; boundary=${boundary}`,
    },
    body,
    signal: makeTimeoutSignal(90_000, signal),
  });
  const text = await res.text();
  if (!res.ok) {
    throw pipelineError(
      res.status === 401 || res.status === 403 ? 502 : 502,
      `Groq ASR 请求失败 (${res.status})：${extractProviderErrorMessage(text, res.status)}`,
      `groq_http_${res.status}`,
    );
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw pipelineError(502, 'Groq ASR 返回了非 JSON 响应', 'groq_invalid_json');
  }
  return parseGroqVerboseJSON(parsed);
}

async function callDeepgramASR({ audioBuffer, mimeType, apiKey, model, endpoint, signal }) {
  const u = new URL(endpoint);
  u.searchParams.set('model', model || DEFAULT_DEEPGRAM_ASR_MODEL);
  u.searchParams.set('smart_format', 'true');
  u.searchParams.set('punctuate', 'true');
  u.searchParams.set('utterances', 'false');
  u.searchParams.set('language', 'en');

  const res = await fetch(u.toString(), {
    method: 'POST',
    headers: {
      authorization: `Token ${apiKey}`,
      'content-type': mimeType,
      accept: 'application/json',
    },
    body: audioBuffer,
    signal: makeTimeoutSignal(90_000, signal),
  });
  const text = await res.text();
  if (!res.ok) {
    throw pipelineError(
      502,
      `Deepgram ASR 请求失败 (${res.status})：${extractProviderErrorMessage(text, res.status)}`,
      `deepgram_asr_http_${res.status}`,
    );
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw pipelineError(502, 'Deepgram ASR 返回了非 JSON 响应', 'deepgram_invalid_json');
  }
  return parseDeepgramListenJSON(parsed);
}

export async function transcribeAudioWords({
  audioPath,
  mimeType = 'audio/mp4',
  speechConfig,
  endpoints = OFFICIAL_ENDPOINTS,
  signal = undefined,
}) {
  if (signal?.aborted) {
    throw pipelineError(499, '语音转写已取消', 'job_aborted');
  }
  const groqKey = String(speechConfig?.groqApiKey ?? '').trim();
  const dgKey = String(speechConfig?.deepgramApiKey ?? '').trim();
  const canGroq = speechConfig?.groqEnabled !== false && Boolean(groqKey);
  const canDeepgram = speechConfig?.deepgramEnabled !== false && Boolean(dgKey);

  if (!canGroq && !canDeepgram) {
    throw pipelineError(
      400,
      '服务端尚未配置 Groq 或 Deepgram 密钥。请在 iOS App「设置 → 语音与音轨」开启「同步语音密钥至当前服务端」并保存，或前往服务端网页控制台 (/console) 填写密钥后重试。',
      'missing_speech_keys',
    );
  }

  const audioBuffer = readFileSync(audioPath);
  const exceedsGroq = audioBuffer.length > GROQ_MAX_SAFE_BYTES;
  const priority = sanitizeAlignmentPriority(speechConfig?.alignmentPriority);

  const plan = [];
  if (priority === 'groq_first') {
    if (canGroq && !exceedsGroq) plan.push('groq');
    if (canDeepgram) plan.push('deepgram');
    if (!plan.length && canGroq) plan.push('groq');
  } else {
    if (canDeepgram) plan.push('deepgram');
    if (canGroq && !exceedsGroq) plan.push('groq');
  }

  const ext = mimeType.includes('mpeg') ? 'mp3' : 'm4a';
  let firstErr = null;

  for (let idx = 0; idx < plan.length; idx++) {
    if (signal?.aborted) {
      throw pipelineError(499, '语音转写已取消', 'job_aborted');
    }
    const step = plan[idx];
    try {
      if (step === 'groq') {
        const out = await callGroqASR({
          audioBuffer,
          filename: `audio.${ext}`,
          mimeType,
          apiKey: groqKey,
          model: speechConfig?.groqModel || DEFAULT_GROQ_MODEL,
          endpoint: endpoints.groqTranscriptions,
          signal,
        });
        return {
          providerUsed: 'groq',
          didFallback: idx > 0 || exceedsGroq,
          ...out,
        };
      } else {
        const out = await callDeepgramASR({
          audioBuffer,
          mimeType,
          apiKey: dgKey,
          model: speechConfig?.deepgramAsrModel || DEFAULT_DEEPGRAM_ASR_MODEL,
          endpoint: endpoints.deepgramListen,
          signal,
        });
        return {
          providerUsed: 'deepgram',
          didFallback: idx > 0 || (priority === 'groq_first' && exceedsGroq && canGroq),
          ...out,
        };
      }
    } catch (err) {
      if (signal?.aborted) {
        throw pipelineError(499, '语音转写已取消', 'job_aborted');
      }
      if (!firstErr) firstErr = err;
      if (idx + 1 < plan.length) continue;
      throw firstErr;
    }
  }

  throw firstErr || pipelineError(502, '语音转写失败', 'asr_failed');
}

function sleepWithSignal(ms, signal) {
  if (!signal) return new Promise(r => setTimeout(r, ms));
  if (signal.aborted) return Promise.resolve();
  return new Promise(resolveSleep => {
    const onAbort = () => {
      clearTimeout(t);
      resolveSleep();
    };
    const t = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolveSleep();
    }, ms);
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

async function synthesizeDeepgramChunk({ text, voiceId, apiKey, endpoint, signal }) {
  const u = new URL(endpoint);
  u.searchParams.set('model', sanitizeVoiceId(voiceId));
  u.searchParams.set('encoding', 'mp3');

  const payload = JSON.stringify({ text });
  const maxAttempts = 3;
  let lastErr = null;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    if (signal?.aborted) {
      throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
    }
    try {
      const res = await fetch(u.toString(), {
        method: 'POST',
        headers: {
          authorization: `Token ${apiKey}`,
          'content-type': 'application/json',
          accept: 'audio/mpeg',
        },
        body: payload,
        signal: makeTimeoutSignal(60_000, signal),
      });
      if (res.ok) {
        const buf = Buffer.from(await res.arrayBuffer());
        if (buf.length >= 64) return buf;
        throw pipelineError(502, 'Deepgram TTS 返回音频数据过短', 'deepgram_tts_short');
      }
      const retryable = res.status === 429 || (res.status >= 500 && res.status <= 599);
      if (retryable && attempt < maxAttempts && !signal?.aborted) {
        await sleepWithSignal(Math.pow(2, attempt - 1) * 900, signal);
        continue;
      }
      const errText = await res.text();
      throw pipelineError(
        502,
        `Deepgram Aura-2 合成失败 (${res.status})：${extractProviderErrorMessage(errText, res.status)}`,
        `deepgram_tts_http_${res.status}`,
      );
    } catch (err) {
      if (signal?.aborted) {
        throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
      }
      lastErr = err;
      if (err?.status && err.status < 500) throw err;
      if (attempt < maxAttempts) {
        await sleepWithSignal(Math.pow(2, attempt - 1) * 900, signal);
        continue;
      }
      throw err;
    }
  }
  throw lastErr || pipelineError(502, 'Deepgram TTS 重试耗尽', 'deepgram_tts_exhausted');
}

/**
 * Pure-JS 16-bit signed mono PCM WAV silence generator (zero FFmpeg lavfi / libmp3lame dependency).
 */
export function buildSilenceWavBuffer(durationMs = 350, sampleRate = 24000) {
  const numSamples = Math.max(1, Math.round((durationMs / 1000) * sampleRate));
  const dataBytes = numSamples * 2;
  const buf = Buffer.alloc(44 + dataBytes);
  buf.write('RIFF', 0, 'ascii');
  buf.writeUInt32LE(36 + dataBytes, 4);
  buf.write('WAVE', 8, 'ascii');
  buf.write('fmt ', 12, 'ascii');
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(1, 22);
  buf.writeUInt32LE(sampleRate, 24);
  buf.writeUInt32LE(sampleRate * 2, 28);
  buf.writeUInt16LE(2, 32);
  buf.writeUInt16LE(16, 34);
  buf.write('data', 36, 'ascii');
  buf.writeUInt32LE(dataBytes, 40);
  return buf;
}

async function muxTtsChunksWithWavSilence({ chunkFiles, silencePath, outPath, sampleRate, bitrate, signal }) {
  if (chunkFiles.length === 1) {
    await runProcess(
      'ffmpeg',
      [
        '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
        '-protocol_whitelist', 'file,pipe',
        '-format_whitelist', 'mp3',
        '-i', chunkFiles[0],
        '-vn', '-sn', '-dn',
        '-ac', '1', '-ar', String(sampleRate),
        '-c:a', 'aac', '-b:a', bitrate,
        '-movflags', '+faststart',
        outPath,
      ],
      120_000,
      signal,
    );
    return;
  }

  // Batch up to 32 chunks per filtergraph so arbitrarily long books never hit OS open-file limits.
  const MAX_GROUP_CHUNKS = 32;
  const buildFilterMuxArgs = (groupFiles, targetOut, encodeAac) => {
    const gapCount = groupFiles.length - 1;
    const inputArgs = ['-i', silencePath];
    for (const f of groupFiles) inputArgs.push('-i', f);

    const filterParts = [];
    if (gapCount > 1) {
      const splitPads = Array.from({ length: gapCount }, (_, idx) => `[s${idx}]`).join('');
      filterParts.push(`[0:a]asplit=${gapCount}${splitPads}`);
    }
    const seqPads = [];
    for (let i = 0; i < groupFiles.length; i++) {
      seqPads.push(`[${i + 1}:a]`);
      if (i < gapCount) {
        seqPads.push(gapCount === 1 ? '[0:a]' : `[s${i}]`);
      }
    }
    filterParts.push(`${seqPads.join('')}concat=n=${groupFiles.length + gapCount}:v=0:a=1[outa]`);

    const codecArgs = encodeAac
      ? ['-c:a', 'aac', '-b:a', bitrate, '-movflags', '+faststart']
      : ['-c:a', 'pcm_s16le'];

    return [
      '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
      '-protocol_whitelist', 'file,pipe',
      '-format_whitelist', 'wav,mp3',
      ...inputArgs,
      '-filter_complex', filterParts.join(';'),
      '-map', '[outa]',
      '-ac', '1', '-ar', String(sampleRate),
      ...codecArgs,
      targetOut,
    ];
  };

  if (chunkFiles.length <= MAX_GROUP_CHUNKS) {
    await runProcess('ffmpeg', buildFilterMuxArgs(chunkFiles, outPath, true), 120_000, signal);
    return;
  }

  const groupWavNames = [];
  const dir = join(outPath, '..');
  for (let start = 0, gIdx = 0; start < chunkFiles.length; start += MAX_GROUP_CHUNKS, gIdx++) {
    const slice = chunkFiles.slice(start, start + MAX_GROUP_CHUNKS);
    const wavName = `tts_group_${gIdx}.wav`;
    const wavPath = join(dir, wavName);
    await runProcess('ffmpeg', buildFilterMuxArgs(slice, wavPath, false), 120_000, signal);
    groupWavNames.push(wavName);
  }

  const listLines = [];
  for (let i = 0; i < groupWavNames.length; i++) {
    listLines.push(`file '${groupWavNames[i]}'`);
    if (i + 1 < groupWavNames.length) {
      listLines.push("file 'silence_350ms.wav'");
    }
  }
  const listPath = join(dir, 'concat_wav_groups.txt');
  writeFileSync(listPath, `${listLines.join('\n')}\n`, { mode: 0o600 });
  await runProcess(
    'ffmpeg',
    [
      '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
      '-protocol_whitelist', 'file,pipe',
      '-format_whitelist', 'concat,wav',
      '-f', 'concat', '-safe', '1', '-i', listPath,
      '-ac', '1', '-ar', String(sampleRate),
      '-c:a', 'aac', '-b:a', bitrate,
      '-movflags', '+faststart',
      outPath,
    ],
    120_000,
    signal,
  );
}

function stripLeadingID3v2(mp3Buf) {
  if (mp3Buf.length < 10 || mp3Buf.subarray(0, 3).toString('ascii') !== 'ID3') return mp3Buf;
  const flags = mp3Buf[5];
  const size =
    ((mp3Buf[6] & 0x7f) << 21) |
    ((mp3Buf[7] & 0x7f) << 14) |
    ((mp3Buf[8] & 0x7f) << 7) |
    (mp3Buf[9] & 0x7f);
  const footer = (flags & 0x10) !== 0 ? 10 : 0;
  const offset = 10 + size + footer;
  return offset < mp3Buf.length ? mp3Buf.subarray(offset) : mp3Buf;
}

export async function synthesizeAuraAudio({
  paragraphs,
  voiceId,
  speechConfig,
  workDir,
  endpoints = OFFICIAL_ENDPOINTS,
  maxConcurrency = 4,
  onProgress = null,
  signal = undefined,
  stepDownThresholdBytes = GROQ_MAX_SAFE_BYTES,
}) {
  if (signal?.aborted) {
    throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
  }
  const dgKey = String(speechConfig?.deepgramApiKey ?? '').trim();
  if (!dgKey || speechConfig?.deepgramEnabled === false) {
    throw pipelineError(
      400,
      '服务端尚未配置 Deepgram API Key。请在 iOS App「设置 → 语音与音轨」开启「同步语音密钥至当前服务端」并保存，或前往服务端网页控制台 (/console) 填写密钥后重试。',
      'missing_deepgram_key',
    );
  }

  const chunks = planTTSChunks(paragraphs, 1800);
  if (!chunks.length) {
    throw pipelineError(400, '文章正文为空，无法合成拟真音轨', 'empty_article_text');
  }

  const resolvedVoice = sanitizeVoiceId(voiceId || speechConfig?.defaultVoiceId);
  const chunkBuffers = new Array(chunks.length);
  const envConcurrency = Number(process.env.READ_TTS_CONCURRENCY) || 0;
  const targetConcurrency = Number.isInteger(envConcurrency) && envConcurrency >= 1
    ? Math.min(6, envConcurrency)
    : Math.max(1, Math.min(6, Number(maxConcurrency) || 4));
  const concurrency = Math.min(targetConcurrency, chunks.length);
  let nextIdx = 0;
  let completedChunks = 0;
  let failed = false;

  onProgress?.({
    stage: 'tts',
    completedChunks: 0,
    totalChunks: chunks.length,
    voiceId: resolvedVoice,
  });

  await Promise.all(
    Array.from({ length: concurrency }, async () => {
      while (!failed && !signal?.aborted) {
        const cur = nextIdx++;
        if (cur >= chunks.length) break;
        try {
          chunkBuffers[cur] = await synthesizeDeepgramChunk({
            text: chunks[cur].text,
            voiceId: resolvedVoice,
            apiKey: dgKey,
            endpoint: endpoints.deepgramSpeak,
            signal,
          });
          completedChunks += 1;
          onProgress?.({
            stage: 'tts',
            completedChunks,
            totalChunks: chunks.length,
            voiceId: resolvedVoice,
          });
        } catch (err) {
          failed = true;
          throw err;
        }
      }
    }),
  );

  if (signal?.aborted) {
    throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
  }

  onProgress?.({
    stage: 'muxing',
    completedChunks: chunks.length,
    totalChunks: chunks.length,
    voiceId: resolvedVoice,
  });

  const bins = detectMediaBinaries();
  const silenceGapMs = 350;
  const chunkFiles = [];

  for (let i = 0; i < chunkBuffers.length; i++) {
    const p = join(workDir, `tts_chunk_${i}.mp3`);
    writeFileSync(p, chunkBuffers[i], { mode: 0o600 });
    chunkFiles.push(p);
  }

  const silencePath = join(workDir, 'silence_350ms.wav');
  writeFileSync(silencePath, buildSilenceWavBuffer(silenceGapMs, 24000), { mode: 0o600 });

  let outputPath;
  let ext;
  let mimeType;
  let sizeBytes;

  if (bins.ffmpeg) {
    const outPass1 = join(workDir, 'synthesized.p1.m4a');
    await muxTtsChunksWithWavSilence({
      chunkFiles,
      silencePath,
      outPath: outPass1,
      sampleRate: 24000,
      bitrate: '56k',
      signal,
    });
    try { chmodSync(outPass1, 0o600); } catch {}
    outputPath = outPass1;
    sizeBytes = statSync(outPass1).size;

    // 2-pass step-down to 32 kbps @ 16 kHz when 56 kbps @ 24 kHz output exceeds 24 MiB
    if (sizeBytes > stepDownThresholdBytes) {
      const outPass2 = join(workDir, 'synthesized.p2.m4a');
      await runProcess(
        'ffmpeg',
        [
          '-hide_banner', '-loglevel', 'error', '-nostdin', '-y',
          '-protocol_whitelist', 'file,pipe',
          '-format_whitelist', 'mov,mp4,m4a',
          '-i', outPass1,
          '-vn', '-sn', '-dn',
          '-ac', '1', '-ar', '16000',
          '-c:a', 'aac', '-b:a', '32k',
          '-movflags', '+faststart',
          outPass2,
        ],
        120_000,
        signal,
      );
      try { chmodSync(outPass2, 0o600); } catch {}
      try { unlinkSync(outPass1); } catch {}
      outputPath = outPass2;
      sizeBytes = statSync(outPass2).size;
    }

    ext = '.m4a';
    mimeType = 'audio/mp4';
  } else {
    // Minimal fallback when ffmpeg is absent: strip ID3v2 on subsequent chunks & concatenate MP3 frames
    const merged = Buffer.concat(
      chunkBuffers.map((buf, idx) => (idx === 0 ? buf : stripLeadingID3v2(buf))),
    );
    const outMp3 = join(workDir, 'synthesized.mp3');
    writeFileSync(outMp3, merged, { mode: 0o600 });
    outputPath = outMp3;
    ext = '.mp3';
    mimeType = 'audio/mpeg';
    sizeBytes = statSync(outMp3).size;
  }

  if (sizeBytes > MAX_HOSTED_AUDIO_BYTES) {
    throw pipelineError(413, '合成音轨超出 25 MiB 上限，请拆分长文后重试', 'audio_exceeds_25mb');
  }

  const probedTotalSec = await probeAudioDurationSec(outputPath, signal);
  const estimatedTotalMs = chunks.reduce(
    (acc, c, idx) => acc + Math.max(400, Math.round((c.text.length / 15.5) * 1000)) + (idx + 1 < chunks.length ? silenceGapMs : 0),
    0,
  );
  const totalDurationMs = probedTotalSec ? Math.round(probedTotalSec * 1000) : estimatedTotalMs;

  onProgress?.({
    stage: 'aligning',
    completedChunks: chunks.length,
    totalChunks: chunks.length,
    voiceId: resolvedVoice,
  });

  // Prefer Groq / Deepgram ASR word-level forced alignment; lazily probe per-chunk durations ONLY on fallback
  let alignment;
  let alignmentEngine = 'chunk_interpolation';
  const hasAnyASR =
    (speechConfig?.groqEnabled !== false && Boolean(String(speechConfig?.groqApiKey ?? '').trim())) ||
    (speechConfig?.deepgramEnabled !== false && Boolean(dgKey));

  if (hasAnyASR) {
    try {
      const asr = await transcribeAudioWords({
        audioPath: outputPath,
        mimeType,
        speechConfig,
        endpoints,
        signal,
      });
      if (asr.words.length > 0) {
        alignment = alignTranscript({
          paragraphs,
          asrWords: asr.words,
          audioDurationSec: probedTotalSec ?? asr.durationSec ?? totalDurationMs / 1000,
        });
        alignmentEngine = `${asr.providerUsed}_word_dp`;
      }
    } catch (err) {
      if (signal?.aborted || err?.code === 'job_aborted') {
        throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
      }
      // Fall through to deterministic chunk timing alignment
    }
  }

  if (!alignment) {
    if (signal?.aborted) {
      throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
    }
    const chunkDurationsMs = new Array(chunkFiles.length);
    const probeConcurrency = Math.min(4, chunkFiles.length);
    let nextProbeIdx = 0;
    await Promise.all(
      Array.from({ length: probeConcurrency }, async () => {
        while (!signal?.aborted) {
          const idx = nextProbeIdx++;
          if (idx >= chunkFiles.length) break;
          const probed = await probeAudioDurationSec(chunkFiles[idx], signal);
          if (probed && probed > 0) {
            chunkDurationsMs[idx] = Math.max(120, Math.round(probed * 1000));
          } else {
            chunkDurationsMs[idx] = Math.max(400, Math.round((chunks[idx].text.length / 15.5) * 1000));
          }
        }
      }),
    );
    if (signal?.aborted) {
      throw pipelineError(499, '拟真音轨合成已取消', 'job_aborted');
    }
    const chunkTimingsMs = [];
    let cursorMs = 0;
    for (let i = 0; i < chunkDurationsMs.length; i++) {
      const startMs = cursorMs;
      const endMs = startMs + chunkDurationsMs[i];
      chunkTimingsMs.push({ startMs, endMs });
      cursorMs = endMs + (i + 1 < chunkDurationsMs.length ? silenceGapMs : 0);
    }
    alignment = alignFromSynthesizedChunks({
      paragraphs,
      chunks,
      chunkTimingsMs,
      totalDurationMs: probedTotalSec ? totalDurationMs : cursorMs,
    });
  }

  return {
    audioPath: outputPath,
    ext,
    mimeType,
    sizeBytes,
    voiceId: resolvedVoice,
    chunkCount: chunks.length,
    alignmentEngine,
    alignment,
  };
}

// --- 8. Short-Lived Staged Audio Cache (for No-Subtitle Video Transcribe -> Upload -> Attach) ---

export class StagedAudioStore {
  constructor(stagingDir) {
    this.stagingDir = stagingDir;
    this.#ensureSafeDir();
  }

  #ensureSafeDir() {
    mkdirSync(this.stagingDir, { recursive: true, mode: 0o700 });
    const info = lstatSync(this.stagingDir);
    if (!info.isDirectory() || info.isSymbolicLink()) {
      throw new Error('Unsafe staged audio directory');
    }
    if (typeof process.getuid === 'function' && info.uid !== process.getuid()) {
      throw new Error('Unsafe staged audio directory owner');
    }
    try { chmodSync(this.stagingDir, 0o700); } catch {}
  }

  sweepExpired(now = Date.now()) {
    let entries;
    try {
      entries = readdirSync(this.stagingDir);
    } catch {
      return;
    }
    const metaFiles = entries.filter(f => f.endsWith('.json'));
    const valid = [];
    for (const mf of metaFiles) {
      const full = join(this.stagingDir, mf);
      try {
        const meta = JSON.parse(readFileSync(full, 'utf8'));
        if (!meta?.createdAt || now - meta.createdAt > STAGED_AUDIO_TTL_MS) {
          this.#removeById(meta?.id || mf.slice(0, -5));
        } else {
          valid.push(meta);
        }
      } catch {
        try { unlinkSync(full); } catch {}
      }
    }
    if (valid.length > STAGED_AUDIO_MAX_ITEMS) {
      valid.sort((a, b) => a.createdAt - b.createdAt);
      for (const old of valid.slice(0, valid.length - STAGED_AUDIO_MAX_ITEMS)) {
        this.#removeById(old.id);
      }
    }
  }

  #removeById(id) {
    if (!/^stg_[a-f0-9]{24}$/.test(String(id || ''))) return;
    for (const suffix of ['.json', '.m4a', '.mp3']) {
      try { unlinkSync(join(this.stagingDir, `${id}${suffix}`)); } catch {}
    }
  }

  save({ audioPath, ext, mimeType, sizeBytes, durationSec, providerUsed, words, segments, transcriptText }) {
    this.#ensureSafeDir();
    this.sweepExpired();
    const id = `stg_${randomBytes(12).toString('hex')}`;
    const safeExt = ext === '.mp3' ? '.mp3' : '.m4a';
    const destAudio = join(this.stagingDir, `${id}${safeExt}`);
    copyFileSync(audioPath, destAudio);
    try { chmodSync(destAudio, 0o600); } catch {}

    const meta = {
      id,
      ext: safeExt,
      mimeType,
      sizeBytes,
      durationSec,
      providerUsed,
      words,
      segments,
      transcriptText,
      createdAt: Date.now(),
      expiresAt: Date.now() + STAGED_AUDIO_TTL_MS,
    };
    const destMeta = join(this.stagingDir, `${id}.json`);
    writeFileSync(destMeta, JSON.stringify(meta), { mode: 0o600 });
    try { chmodSync(destMeta, 0o600); } catch {}
    return meta;
  }

  consume(rawId) {
    this.sweepExpired();
    const id = String(rawId ?? '').trim();
    if (!/^stg_[a-f0-9]{24}$/.test(id)) {
      throw pipelineError(400, '无效的 staged_audio_id 格式', 'invalid_staged_id');
    }
    const metaPath = join(this.stagingDir, `${id}.json`);
    if (!existsSync(metaPath)) {
      throw pipelineError(404, '暂存音轨不存在或已过期（有效期 30 分钟），请重新传入 media_url 抽轨', 'staged_not_found');
    }
    const meta = JSON.parse(readFileSync(metaPath, 'utf8'));
    const audioPath = join(this.stagingDir, `${id}${meta.ext}`);
    if (!existsSync(audioPath)) {
      this.#removeById(id);
      throw pipelineError(404, '暂存音频文件已失效，请重新抽轨', 'staged_not_found');
    }
    return {
      meta,
      audioPath,
      cleanup: () => this.#removeById(id),
    };
  }
}
