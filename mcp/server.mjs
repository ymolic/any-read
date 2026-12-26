#!/usr/bin/env node
/**
 * Any Read MCP Server (zero third-party dependencies, standard MCP JSON-RPC 2.0 over stdio).
 *
 * Designed for Claude, Cursor, Codex, ChatGPT, and any MCP-capable Agent
 * to upload structured English video subtitles / reading materials into Any Read with
 * strict schema validation and scoped Access Token authentication.
 *
 * Required environment variables:
 *   ANYREAD_API_URL        Base URL of anyread-server (e.g. https://read.example.com/v1 or https://read.example.com)
 *   ANYREAD_ACCESS_TOKEN   Scoped Bearer Access Token (never passed as a tool parameter!)
 *
 * Optional environment variables:
 *   ANYREAD_SUBMITTED_BY   Default submitter tag (falls back to server token's default_submitted_by when omitted)
 *   ANYREAD_TIMEOUT_MS     HTTP timeout in milliseconds (default 15000)
 */
import { existsSync, lstatSync, mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { extname, join, relative, resolve, sep } from 'node:path';
import { INGEST_SPEC_MARKDOWN, validateAndNormalizeArticle } from '../server/ingest-schema.mjs';
import {
  buildMcpTools,
  buildPrepareVideoSubtitlePrompt,
  MCP_PROMPTS,
  MCP_RESOURCES,
  MCP_SERVER_INFO,
} from '../server/mcp-http.mjs';
import {
  detectMediaBinaries,
  extractNormalizedAudioTrack,
  isAllowedPlaintextHttpHost,
  MAX_HOSTED_AUDIO_BYTES,
  MAX_REMOTE_MEDIA_DOWNLOAD_BYTES,
  sniffSupportedAudioHeader,
} from '../server/speech-pipeline.mjs';

function normalizeApiBaseUrl(rawUrl) {
  const trimmed = String(rawUrl || '').trim();
  if (!trimmed) return '';
  let u;
  try {
    u = new URL(trimmed);
  } catch {
    return trimmed.replace(/\/+$/, '');
  }
  const cleanPath = (u.pathname || '').replace(/\/+$/, '');
  if (!cleanPath) {
    u.pathname = '/v1';
  } else if (cleanPath === '/read') {
    u.pathname = '/read/v1';
  } else {
    u.pathname = cleanPath;
  }
  return u.toString().replace(/\/+$/, '');
}

const API_URL = normalizeApiBaseUrl(process.env.ANYREAD_API_URL);
const ACCESS_TOKEN = (process.env.ANYREAD_ACCESS_TOKEN || '').trim();
const DEFAULT_SUBMITTED_BY = (process.env.ANYREAD_SUBMITTED_BY || '').trim();
const MEDIA_ROOT = (process.env.ANYREAD_MCP_MEDIA_ROOT || '').trim();
const TIMEOUT_MS = Math.max(2000, Math.min(60000, Math.trunc(Number(process.env.ANYREAD_TIMEOUT_MS) || 15000)));
const MAX_STDIN_LINE_BYTES = 40 * 1024 * 1024;
const MAX_BATCH_PAYLOAD_BYTES = 4 * 1024 * 1024;
const MAX_MCP_BATCH_SIZE = 32;
const SERVER_DEFAULT_SUBMITTER_SENTINEL = '__anyread_server_token_default__';

const TOOLS = buildMcpTools({ includeLocalFilePath: true });

const ALLOWED_LOCAL_MEDIA_EXTS = new Set([
  '.mp3', '.m4a', '.mp4', '.mov', '.mkv', '.webm', '.wav', '.aac', '.flac', '.ogg', '.opus', '.mpeg', '.mpg', '.ts', '.m4v',
]);

function validateApiBaseUrl(rawUrl) {
  let u;
  try {
    u = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid ANYREAD_API_URL: ${rawUrl}`);
  }
  if (u.username || u.password) {
    throw new Error('ANYREAD_API_URL must not embed credentials in URL userinfo.');
  }
  const proto = u.protocol.toLowerCase();
  if (proto === 'https:') return u;
  if (proto === 'http:' && isAllowedPlaintextHttpHost(u.hostname)) {
    return u;
  }
  throw new Error(
    'Refusing to transmit ANYREAD_ACCESS_TOKEN over plaintext http:// to non-local host. Configure an https:// ANYREAD_API_URL (plaintext http:// is restricted to loopback and private LAN).',
  );
}

async function apiRequest(path, { method = 'GET', body, rawBuffer, contentType, timeoutMs } = {}) {
  if (!API_URL) {
    throw new Error('MCP server missing environment variable ANYREAD_API_URL (e.g. https://read.example.com/v1).');
  }
  if (!ACCESS_TOKEN) {
    throw new Error('MCP server missing environment variable ANYREAD_ACCESS_TOKEN. Configure a scoped Bearer Access Token in MCP env.');
  }
  validateApiBaseUrl(API_URL);

  const effectiveTimeout = timeoutMs || TIMEOUT_MS;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), effectiveTimeout);
  try {
    const headers = {
      authorization: `Bearer ${ACCESS_TOKEN}`,
      accept: 'application/json',
    };
    let reqBody;
    if (rawBuffer !== undefined) {
      headers['content-type'] = contentType || 'application/octet-stream';
      reqBody = rawBuffer;
    } else if (body !== undefined) {
      headers['content-type'] = 'application/json';
      reqBody = JSON.stringify(body);
    }
    const res = await fetch(`${API_URL}${path}`, {
      method,
      headers,
      body: reqBody,
      signal: controller.signal,
    });
    const text = await res.text();
    let parsed;
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = { raw: text.slice(0, 500) };
    }
    if (!res.ok) {
      const detail = Array.isArray(parsed?.details) ? ` (${parsed.details.join('; ')})` : '';
      const msg = parsed?.error || `HTTP ${res.status}`;
      throw new Error(`Any Read API ${res.status}: ${msg}${detail}`);
    }
    return parsed;
  } finally {
    clearTimeout(timer);
  }
}

async function prepareLocalFileUpload(rawFilePath) {
  const trimmedInput = String(rawFilePath || '').trim();
  if (!trimmedInput || trimmedInput.includes('\0')) {
    throw new Error('file_path 不能为空或包含非法字符');
  }
  const fullPath = resolve(trimmedInput);
  if (!existsSync(fullPath)) {
    throw new Error(`本地媒体文件不存在：${fullPath}`);
  }
  const info = lstatSync(fullPath);
  if (!info.isFile() || info.isSymbolicLink()) {
    throw new Error('file_path 必须是常规本地媒体文件（拒绝目录与符号链接）');
  }
  const realPath = realpathSync(fullPath);
  const realInfo = lstatSync(realPath);
  if (!realInfo.isFile() || realInfo.isSymbolicLink()) {
    throw new Error('file_path 真实路径必须是常规本地媒体文件');
  }
  if (MEDIA_ROOT) {
    const allowedRoot = realpathSync(resolve(MEDIA_ROOT));
    const rel = relative(allowedRoot, realPath);
    if (!rel || rel.startsWith('..') || rel.includes(`..${sep}`) || resolve(allowedRoot, rel) !== realPath) {
      throw new Error('file_path 超出 ANYREAD_MCP_MEDIA_ROOT 允许目录边界');
    }
  }
  const ext = extname(realPath).toLowerCase();
  const reqExt = extname(fullPath).toLowerCase();
  if (!ALLOWED_LOCAL_MEDIA_EXTS.has(ext) || !ALLOWED_LOCAL_MEDIA_EXTS.has(reqExt)) {
    throw new Error(`file_path 仅允许音视频媒体扩展名（不支持 ${reqExt || ext || '无扩展名'}）`);
  }
  if (realInfo.size > MAX_REMOTE_MEDIA_DOWNLOAD_BYTES) {
    throw new Error('本地媒体文件超过 200 MiB 上限');
  }

  // Strip video frames locally via ffmpeg when available so we only upload compact mono .m4a
  if (detectMediaBinaries().ffmpeg) {
    const tmpDir = mkdtempSync(join(tmpdir(), 'anyread-mcp-extract-'));
    try {
      const extracted = await extractNormalizedAudioTrack({
        inputPath: realPath,
        outputDir: tmpDir,
        baseName: 'local_audio',
      });
      return {
        buffer: readFileSync(extracted.audioPath),
        contentType: extracted.mimeType,
      };
    } finally {
      rmSync(tmpDir, { recursive: true, force: true, maxRetries: 3, retryDelay: 50 });
    }
  }

  if (realInfo.size > MAX_HOSTED_AUDIO_BYTES) {
    throw new Error('本机未检测到 ffmpeg，直接上传音频不得超过 25 MiB');
  }
  const buf = readFileSync(realPath);
  const sniffed = sniffSupportedAudioHeader(buf.subarray(0, 32));
  if (!sniffed) {
    throw new Error('本机未检测到 ffmpeg，仅支持直接上传合法的 .m4a 或 .mp3 音频文件');
  }
  return {
    buffer: buf,
    contentType: sniffed.mimeType,
  };
}

let cachedServerSubmittedBy = '';

async function handleToolCall(name, args = {}) {
  if (name === 'anyread_get_upload_spec') {
    return {
      content: [{ type: 'text', text: INGEST_SPEC_MARKDOWN }],
    };
  }

  if (name === 'anyread_check_access') {
    const [health, whoami] = await Promise.all([
      apiRequest('/health'),
      apiRequest('/whoami'),
    ]);
    if (whoami?.default_submitted_by) {
      cachedServerSubmittedBy = String(whoami.default_submitted_by).trim();
    }
    return {
      content: [
        {
          type: 'text',
          text: JSON.stringify(
            {
              connected: true,
              api_url: API_URL,
              service: health.service,
              version: health.version,
              total_articles: health.articles,
              total_vocab: health.vocab,
              token_label: whoami.label,
              scopes: whoami.scopes,
              default_submitted_by: DEFAULT_SUBMITTED_BY || whoami.default_submitted_by,
              speech_capabilities: whoami.speech_capabilities || null,
            },
            null,
            2,
          ),
        },
      ],
    };
  }

  if (name === 'anyread_upload_article') {
    const explicitSubmitter = String(args.submitted_by ?? args.submittedBy ?? '').trim();
    const localDefault = explicitSubmitter || DEFAULT_SUBMITTED_BY || cachedServerSubmittedBy || SERVER_DEFAULT_SUBMITTER_SENTINEL;
    const payload = {
      ...args,
      submitted_by: localDefault,
    };
    // Client-side pre-validation before hitting network so the agent gets instant actionable feedback
    const checked = validateAndNormalizeArticle(payload, { defaultSubmittedBy: localDefault });
    if (!checked.ok) {
      return {
        isError: true,
        content: [
          {
            type: 'text',
            text: `上传前格式校验失败，请补全/修正以下字段后重试：\n- ${checked.errors.join('\n- ')}\n\n提示：可调用 anyread_get_upload_spec 查看完整字段定义与示例。`,
          },
        ],
      };
    }

    const requestBody = { ...checked.article };
    if (requestBody.submitted_by === SERVER_DEFAULT_SUBMITTER_SENTINEL) {
      delete requestBody.submitted_by;
    }

    const result = await apiRequest('/articles', { method: 'POST', body: requestBody });
    return {
      content: [
        {
          type: 'text',
          text: JSON.stringify(
            {
              ok: true,
              action: result.action,
              article_id: result.article?.id,
              title: result.article?.title,
              title_zh: result.article?.title_zh,
              source_platform: result.article?.source_platform,
              source_author: result.article?.source_author,
              published_at: result.article?.published_at,
              submitted_by: result.article?.submitted_by,
              audio_url: result.article?.audio_url || '',
              audio_source: result.article?.audio_source || '',
              duration_sec: result.article?.duration_sec ?? null,
              word_count: result.article?.word_count,
              sentence_count: result.article?.sentence_count,
              warnings: [...(checked.warnings || []), ...(result.warnings || [])],
            },
            null,
            2,
          ),
        },
      ],
    };
  }

  if (name === 'anyread_list_articles') {
    const qs = new URLSearchParams();
    if (args.platform) qs.set('platform', String(args.platform));
    if (args.submitted_by) qs.set('submitted_by', String(args.submitted_by));
    if (args.q) qs.set('q', String(args.q));
    const parsedLimit =
      args.limit !== undefined && args.limit !== null && args.limit !== '' && typeof args.limit !== 'boolean'
        ? Number(args.limit)
        : NaN;
    const safeLimit = Number.isFinite(parsedLimit) ? Math.max(1, Math.min(50, Math.trunc(parsedLimit))) : 20;
    qs.set('limit', String(safeLimit));
    const result = await apiRequest(`/articles?${qs.toString()}`);
    return {
      content: [
        {
          type: 'text',
          text: JSON.stringify(
            {
              total: result.total,
              articles: (result.articles || []).map(a => ({
                id: a.id,
                external_id: a.external_id,
                title: a.title,
                title_zh: a.title_zh,
                source_platform: a.source_platform,
                source_author: a.source_author,
                published_at: a.published_at,
                submitted_by: a.submitted_by,
                audio_source: a.audio_source || '',
                duration_sec: a.duration_sec ?? null,
                word_count: a.word_count,
                sentence_count: a.sentence_count,
                tags: a.tags,
              })),
            },
            null,
            2,
          ),
        },
      ],
    };
  }

  if (name === 'anyread_get_article') {
    const id = String(args.id || '').trim();
    if (!id) throw new Error('Missing required parameter: id');
    const result = await apiRequest(`/articles/${encodeURIComponent(id)}`);
    return {
      content: [{ type: 'text', text: JSON.stringify(result.article, null, 2) }],
    };
  }

  if (name === 'anyread_transcribe_media') {
    let result;
    if (args.file_path) {
      const uploaded = await prepareLocalFileUpload(args.file_path);
      result = await apiRequest('/media/transcribe', {
        method: 'POST',
        rawBuffer: uploaded.buffer,
        contentType: uploaded.contentType,
        timeoutMs: 180_000,
      });
    } else {
      result = await apiRequest('/media/transcribe', {
        method: 'POST',
        body: {
          media_url: args.media_url,
          referer: args.referer,
          user_agent: args.user_agent,
          media_base64: args.media_base64,
        },
        timeoutMs: 180_000,
      });
    }
    return {
      content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
    };
  }

  if (name === 'anyread_attach_article_audio') {
    const articleId = String(args.article_id || '').trim();
    if (!articleId) throw new Error('Missing required parameter: article_id');
    const encodedId = encodeURIComponent(articleId);
    let result;
    const hasWaitArg =
      args.wait_sec !== undefined && args.wait_sec !== null && args.wait_sec !== '' && typeof args.wait_sec !== 'boolean';
    if (args.file_path) {
      const uploaded = await prepareLocalFileUpload(args.file_path);
      const qs = new URLSearchParams();
      if (args.force) qs.set('force', '1');
      if (hasWaitArg) qs.set('wait_sec', String(args.wait_sec));
      const suffix = qs.toString() ? `?${qs.toString()}` : '';
      result = await apiRequest(`/articles/${encodedId}/audio/extract${suffix}`, {
        method: 'POST',
        rawBuffer: uploaded.buffer,
        contentType: uploaded.contentType,
        timeoutMs: 180_000,
      });
    } else {
      result = await apiRequest(`/articles/${encodedId}/audio/extract`, {
        method: 'POST',
        body: {
          staged_audio_id: args.staged_audio_id,
          media_url: args.media_url,
          referer: args.referer,
          user_agent: args.user_agent,
          media_base64: args.media_base64,
          force: Boolean(args.force),
          ...(hasWaitArg ? { wait_sec: args.wait_sec } : {}),
        },
        timeoutMs: 180_000,
      });
    }
    return {
      content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
    };
  }

  if (name === 'anyread_synthesize_article_audio') {
    const articleId = String(args.article_id || '').trim();
    if (!articleId) throw new Error('Missing required parameter: article_id');
    const hasWaitArg =
      args.wait_sec !== undefined && args.wait_sec !== null && args.wait_sec !== '' && typeof args.wait_sec !== 'boolean';
    const result = await apiRequest(`/articles/${encodeURIComponent(articleId)}/audio/synthesize`, {
      method: 'POST',
      body: {
        voice_id: args.voice_id,
        force: Boolean(args.force),
        ...(hasWaitArg ? { wait_sec: args.wait_sec } : {}),
      },
      timeoutMs: 180_000,
    });
    return {
      content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
    };
  }

  if (name === 'anyread_get_audio_job') {
    const jobId = String(args.job_id || '').trim();
    const articleId = String(args.article_id || '').trim();
    if (!jobId && !articleId) throw new Error('Missing required parameter: job_id or article_id');
    const hasWaitArg =
      args.wait_sec !== undefined && args.wait_sec !== null && args.wait_sec !== '' && typeof args.wait_sec !== 'boolean';
    const rawWait = hasWaitArg ? Math.max(0, Math.min(25, Number(args.wait_sec))) : 15;
    const waitSec = Number.isFinite(rawWait) ? rawWait : 15;
    const qs = new URLSearchParams();
    qs.set('wait_sec', String(waitSec));
    let reqPath;
    if (jobId) {
      if (articleId) qs.set('article_id', articleId);
      reqPath = `/audio-jobs/${encodeURIComponent(jobId)}?${qs.toString()}`;
    } else {
      reqPath = `/articles/${encodeURIComponent(articleId)}/audio/job?${qs.toString()}`;
    }
    const result = await apiRequest(reqPath, {
      method: 'GET',
      timeoutMs: 45_000,
    });
    return {
      content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
    };
  }

  throw new Error(`Unknown tool: ${name}`);
}

// --- Standard MCP JSON-RPC 2.0 stdio transport (single & batch, bounded 40 MiB frame guard) ---
function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

function makeRpcResult(id, result) {
  return { jsonrpc: '2.0', id, result };
}

function makeRpcError(id, code, message) {
  return { jsonrpc: '2.0', id, error: { code, message } };
}

function isValidJsonRpcId(id) {
  return typeof id === 'string' || (typeof id === 'number' && Number.isFinite(id));
}

async function evaluateSingleMessage(msg) {
  if (!msg || typeof msg !== 'object' || Array.isArray(msg) || msg.jsonrpc !== '2.0' || typeof msg.method !== 'string' || !msg.method.trim()) {
    const errId = msg && !Array.isArray(msg) && isValidJsonRpcId(msg.id) ? msg.id : null;
    return makeRpcError(errId, -32600, 'Invalid Request');
  }
  const hasId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== undefined;
  // Notifications omit id
  if (!hasId) {
    return null;
  }
  if (!isValidJsonRpcId(msg.id)) {
    return makeRpcError(null, -32600, 'Invalid Request: id must be a string or finite number');
  }
  const { id, method, params } = msg;

  try {
    if (method === 'initialize') {
      const protocolVersion = typeof params?.protocolVersion === 'string' && params.protocolVersion.trim()
        ? params.protocolVersion.trim()
        : '2024-11-05';
      return makeRpcResult(id, {
        protocolVersion,
        capabilities: {
          tools: { listChanged: false },
          resources: { subscribe: false, listChanged: false },
          prompts: { listChanged: false },
        },
        serverInfo: MCP_SERVER_INFO,
      });
    }

    if (method === 'ping') {
      return makeRpcResult(id, {});
    }

    if (method === 'tools/list') {
      return makeRpcResult(id, { tools: TOOLS });
    }

    if (method === 'tools/call') {
      const toolName = params?.name;
      const toolArgs = params?.arguments || {};
      try {
        const res = await handleToolCall(toolName, toolArgs);
        return makeRpcResult(id, res);
      } catch (err) {
        return makeRpcResult(id, {
          isError: true,
          content: [{ type: 'text', text: String(err?.message || err) }],
        });
      }
    }

    if (method === 'resources/list') {
      return makeRpcResult(id, { resources: MCP_RESOURCES });
    }

    if (method === 'resources/read') {
      if (params?.uri === 'anyread://spec/ingest-contract') {
        return makeRpcResult(id, {
          contents: [
            {
              uri: 'anyread://spec/ingest-contract',
              mimeType: 'text/markdown',
              text: INGEST_SPEC_MARKDOWN,
            },
          ],
        });
      }
      return makeRpcError(id, -32602, `Unknown resource URI: ${params?.uri}`);
    }

    if (method === 'prompts/list') {
      return makeRpcResult(id, { prompts: MCP_PROMPTS });
    }

    if (method === 'prompts/get') {
      if (params?.name === 'prepare_video_subtitle_for_anyread') {
        if (!cachedServerSubmittedBy && !DEFAULT_SUBMITTED_BY && API_URL && ACCESS_TOKEN) {
          try {
            const whoami = await apiRequest('/whoami');
            if (whoami?.default_submitted_by) cachedServerSubmittedBy = String(whoami.default_submitted_by).trim();
          } catch {}
        }
        return makeRpcResult(
          id,
          buildPrepareVideoSubtitlePrompt(params.arguments || {}, DEFAULT_SUBMITTED_BY || cachedServerSubmittedBy || 'agent'),
        );
      }
      return makeRpcError(id, -32602, `Unknown prompt: ${params?.name}`);
    }

    return makeRpcError(id, -32601, `Method not found: ${method}`);
  } catch (err) {
    return makeRpcError(id, -32603, String(err?.message || err));
  }
}

async function handleParsedPayload(parsed, payloadBytes = 0) {
  if (Array.isArray(parsed)) {
    if (parsed.length === 0) {
      send(makeRpcError(null, -32600, 'Invalid Request: empty batch'));
      return;
    }
    if (parsed.length > MAX_MCP_BATCH_SIZE) {
      send(makeRpcError(null, -32600, `Invalid Request: batch size exceeds ${MAX_MCP_BATCH_SIZE}`));
      return;
    }
    if (payloadBytes > MAX_BATCH_PAYLOAD_BYTES) {
      send(makeRpcError(null, -32600, 'Invalid Request: batch payload exceeds 4 MiB; send large media_base64 as a single request'));
      return;
    }
    const responses = (await Promise.all(parsed.map(item => evaluateSingleMessage(item)))).filter(Boolean);
    if (responses.length > 0) {
      send(responses);
    }
    return;
  }
  const single = await evaluateSingleMessage(parsed);
  if (single) send(single);
}

function dispatchLine(rawLine) {
  const line = rawLine.trim();
  if (!line) return;
  const lineBytes = Buffer.byteLength(line, 'utf8');
  if (lineBytes > MAX_STDIN_LINE_BYTES) {
    send(makeRpcError(null, -32600, 'Request exceeds 40 MiB stdio frame limit'));
    return;
  }
  let parsed;
  try {
    parsed = JSON.parse(line);
  } catch {
    send(makeRpcError(null, -32700, 'Parse error'));
    return;
  }
  void handleParsedPayload(parsed, lineBytes);
}

let buffer = '';
let bufferBytes = 0;
let discardingOversizedLine = false;

process.stdin.setEncoding('utf8');
process.stdin.on('data', chunk => {
  let cursor = chunk;
  while (cursor.length > 0) {
    if (discardingOversizedLine) {
      const nl = cursor.indexOf('\n');
      if (nl < 0) {
        return;
      }
      cursor = cursor.slice(nl + 1);
      discardingOversizedLine = false;
      send(makeRpcError(null, -32600, 'Request exceeds 40 MiB stdio frame limit'));
      continue;
    }

    const nl = cursor.indexOf('\n');
    if (nl < 0) {
      const addBytes = Buffer.byteLength(cursor, 'utf8');
      if (bufferBytes + addBytes > MAX_STDIN_LINE_BYTES) {
        buffer = '';
        bufferBytes = 0;
        discardingOversizedLine = true;
        return;
      }
      buffer += cursor;
      bufferBytes += addBytes;
      return;
    }

    const head = cursor.slice(0, nl);
    cursor = cursor.slice(nl + 1);
    const headBytes = Buffer.byteLength(head, 'utf8');
    if (bufferBytes + headBytes > MAX_STDIN_LINE_BYTES) {
      buffer = '';
      bufferBytes = 0;
      send(makeRpcError(null, -32600, 'Request exceeds 40 MiB stdio frame limit'));
      continue;
    }
    const fullLine = buffer ? buffer + head : head;
    buffer = '';
    bufferBytes = 0;
    dispatchLine(fullLine);
  }
});

process.stdin.on('end', () => process.exit(0));
