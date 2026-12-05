#!/usr/bin/env node
/**
 * Any Read MCP Server (zero third-party dependencies, standard MCP JSON-RPC 2.0 over stdio).
 *
 * Designed for Claude, Cursor, Codex, ChatGPT, and any MCP-capable Agent
 * to upload structured English video subtitles / reading materials into Any Read with
 * strict schema validation and scoped Access Token authentication.
 *
 * Required environment variables:
 *   ANYREAD_API_URL        Base URL of anyread-server (e.g. https://read.example.com/v1)
 *   ANYREAD_ACCESS_TOKEN   Scoped Bearer Access Token (never passed as a tool parameter!)
 *
 * Optional environment variables:
 *   ANYREAD_SUBMITTED_BY   Default submitter tag (e.g. "claude", "codex", "cursor")
 *   ANYREAD_TIMEOUT_MS     HTTP timeout in milliseconds (default 15000)
 */
import { existsSync, lstatSync, mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { extname, join, relative, resolve, sep } from 'node:path';
import {
  ALLOWED_CEFR,
  ALLOWED_PLATFORMS,
  INGEST_SPEC_MARKDOWN,
  validateAndNormalizeArticle,
} from '../server/ingest-schema.mjs';
import {
  DEEPGRAM_VOICE_PRESETS,
  detectMediaBinaries,
  extractNormalizedAudioTrack,
  isAllowedPlaintextHttpHost,
  MAX_HOSTED_AUDIO_BYTES,
  MAX_REMOTE_MEDIA_DOWNLOAD_BYTES,
  sniffSupportedAudioHeader,
} from '../server/speech-pipeline.mjs';

const SERVER_INFO = {
  name: 'anyread-mcp',
  version: '0.5.4',
};

const API_URL = (process.env.ANYREAD_API_URL || '').trim().replace(/\/+$/, '');
const ACCESS_TOKEN = (process.env.ANYREAD_ACCESS_TOKEN || '').trim();
const DEFAULT_SUBMITTED_BY = (process.env.ANYREAD_SUBMITTED_BY || '').trim();
const MEDIA_ROOT = (process.env.ANYREAD_MCP_MEDIA_ROOT || '').trim();
const TIMEOUT_MS = Math.max(2000, Math.min(60000, Number(process.env.ANYREAD_TIMEOUT_MS || 15000)));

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

const TOOLS = [
  {
    name: 'anyread_check_access',
    description:
      'Verify Any Read API connectivity, current Access Token validity, granted scopes (read/ingest/admin), and default submitted_by identity. Call this before uploading if unsure about access.',
    inputSchema: {
      type: 'object',
      properties: {},
      additionalProperties: false,
    },
  },
  {
    name: 'anyread_get_upload_spec',
    description:
      'Return the complete Any Read ingest contract, required metadata fields (title, source_platform, source_author, published_at, submitted_by), structured paragraph/sentence/phrase format, and quality checklist.',
    inputSchema: {
      type: 'object',
      properties: {},
      additionalProperties: false,
    },
  },
  {
    name: 'anyread_upload_article',
    description:
      'Upload or idempotently update a structured English subtitle/reading article in Any Read. Enforces required metadata (title, source_platform, source_author, published_at, submitted_by) and clean paragraph/sentence/phrase structure so every word, phrase, sentence, and paragraph is tappable in the iOS app.',
    inputSchema: {
      type: 'object',
      required: ['title', 'source_platform', 'source_author', 'published_at', 'submitted_by'],
      additionalProperties: false,
      properties: {
        title: {
          type: 'string',
          description: 'Primary title of the video/article (English title preferred, clear and concise).',
        },
        title_zh: {
          type: 'string',
          description: 'Natural Chinese subtitle / translation of the title (recommended).',
        },
        source_platform: {
          type: 'string',
          enum: [...ALLOWED_PLATFORMS],
          description: 'Origin platform: douyin, youtube, bilibili, tiktok, podcast, web, book, photo, or manual.',
        },
        source_author: {
          type: 'string',
          description: 'Creator, channel, or author name. Use "Unknown" explicitly if truly unavailable.',
        },
        source_url: {
          type: 'string',
          description: 'Original HTTPS video or webpage URL (recommended for one-tap jump-back).',
        },
        published_at: {
          type: 'string',
          description: 'Original publish date/time in YYYY-MM-DD or ISO-8601 format (e.g. "2026-11-27").',
        },
        submitted_by: {
          type: 'string',
          description: 'Agent or person submitting this document (e.g. "claude", "codex", "cursor", "reader").',
        },
        summary: {
          type: 'string',
          description: '1-2 sentence Chinese summary / reading guide shown at the top of the article.',
        },
        cefr_level: {
          type: 'string',
          enum: ALLOWED_CEFR.filter(Boolean),
          description: 'Estimated English CEFR difficulty level (A1..C2).',
        },
        tags: {
          type: 'array',
          items: { type: 'string' },
          description: '2-5 topical tags (e.g. ["ai", "spoken-english", "douyin"]).',
        },
        external_id: {
          type: 'string',
          description: 'Stable idempotency key (e.g. "douyin:744123456" or "youtube:dQw4w9WgXcQ") so re-uploading updates instead of duplicating.',
        },
        duration_sec: {
          type: 'number',
          description: 'Original video/audio duration in seconds.',
        },
        audio_url: {
          type: 'string',
          description:
            'Optional permanent direct audio URL (http:// or https://, e.g. podcast MP3/M4A permalink). Omit when unavailable; re-uploading by external_id without audio_url preserves any existing audio track.',
        },
        language: {
          type: 'string',
          description: 'Source language code, defaults to "en".',
        },
        paragraphs: {
          type: 'array',
          description: 'Strongly recommended structured paragraphs (2-5 clean sentences per paragraph).',
          items: {
            type: 'object',
            required: ['sentences'],
            properties: {
              zh: { type: 'string', description: 'Optional natural Chinese translation of the whole paragraph.' },
              sentences: {
                type: 'array',
                items: {
                  type: 'object',
                  required: ['text'],
                  properties: {
                    text: { type: 'string', description: 'Clean, punctuated English sentence.' },
                    zh: { type: 'string', description: 'Optional natural Chinese translation of the sentence.' },
                    start_ms: { type: 'number', description: 'Optional subtitle start time in ms.' },
                    end_ms: { type: 'number', description: 'Optional subtitle end time in ms.' },
                    phrases: {
                      type: 'array',
                      description: '0-3 idiomatic phrases/collocations present as exact substrings of sentence.text.',
                      items: {
                        type: 'object',
                        required: ['text'],
                        properties: {
                          text: { type: 'string', description: 'Exact substring appearing in sentence.text.' },
                          zh: { type: 'string', description: 'Context-aware Chinese meaning of this phrase.' },
                          note: { type: 'string', description: 'Brief usage or tone note.' },
                        },
                      },
                    },
                  },
                },
              },
            },
          },
        },
        raw_text: {
          type: 'string',
          description: 'Fallback plain English text (blank lines separate paragraphs) used only if paragraphs is omitted.',
        },
      },
    },
  },
  {
    name: 'anyread_list_articles',
    description:
      'List recent articles in Any Read (supports filtering by source_platform, submitted_by, or search query q) to check for duplicates or review existing uploads.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      properties: {
        platform: { type: 'string', enum: [...ALLOWED_PLATFORMS] },
        submitted_by: { type: 'string' },
        q: { type: 'string', description: 'Search keyword matching title, author, summary, or tags.' },
        limit: { type: 'number', description: 'Max items to return (1..50, default 20).' },
      },
    },
  },
  {
    name: 'anyread_get_article',
    description: 'Fetch full metadata and structured paragraphs for a specific Any Read article by ID.',
    inputSchema: {
      type: 'object',
      required: ['id'],
      additionalProperties: false,
      properties: {
        id: { type: 'string', description: 'Article UUID.' },
      },
    },
  },
  {
    name: 'anyread_transcribe_media',
    description:
      'Extract compressed mono audio (stripping all video frames) and run Groq Whisper / Deepgram Nova-3 word-level ASR on a video/audio stream URL or local file when the source link has no subtitles. Returns the raw English transcript plus a short-lived staged_audio_id (valid 30 min) so you can clean/translate/upload the article and then call anyread_attach_article_audio with staged_audio_id at zero extra download or ASR cost.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      properties: {
        media_url: {
          type: 'string',
          description: 'Direct HTTP/HTTPS video or audio stream URL (e.g. CDN MP4/M4A/MP3/WebM stream).',
        },
        file_path: {
          type: 'string',
          description: 'Local video or audio file path downloaded on the Agent machine (e.g. via yt-dlp / curl). Video frames are stripped locally before upload.',
        },
        referer: {
          type: 'string',
          description: 'Optional HTTP Referer header required by some video CDNs (e.g. "https://videos.example.com/").',
        },
        user_agent: {
          type: 'string',
          description: 'Optional custom User-Agent header when fetching media_url.',
        },
        media_base64: {
          type: 'string',
          description: 'Alternative base64-encoded audio/video bytes (<= 24 MiB).',
        },
      },
    },
  },
  {
    name: 'anyread_attach_article_audio',
    description:
      'Extract original audio track from a video/audio URL, local file_path, or staged_audio_id, run word-level forced alignment against the article sentences, and attach it as the article "original" intensive-listening track with millisecond start_ms/end_ms timestamps. Deduplicated per article; long clips return status "in_progress" with job_id for polling via anyread_get_audio_job.',
    inputSchema: {
      type: 'object',
      required: ['article_id'],
      additionalProperties: false,
      properties: {
        article_id: {
          type: 'string',
          description: 'Target Any Read article UUID returned by anyread_upload_article.',
        },
        staged_audio_id: {
          type: 'string',
          description: 'Short-lived staged_audio_id from anyread_transcribe_media (instant alignment, zero re-download or second ASR call).',
        },
        media_url: {
          type: 'string',
          description: 'Direct HTTP/HTTPS video or audio stream URL.',
        },
        file_path: {
          type: 'string',
          description: 'Local video or audio file path downloaded on the Agent machine.',
        },
        referer: {
          type: 'string',
          description: 'Optional HTTP Referer header required by some video CDNs.',
        },
        user_agent: {
          type: 'string',
          description: 'Optional User-Agent header when fetching media_url.',
        },
        media_base64: {
          type: 'string',
          description: 'Alternative base64-encoded audio/video bytes (<= 24 MiB).',
        },
        force: {
          type: 'boolean',
          description: 'Set true to overwrite an existing original audio track (defaults to false).',
        },
        wait_sec: {
          type: 'number',
          description: 'Optional max seconds to wait synchronously before returning status "in_progress" (0..30, default 25).',
        },
      },
    },
  },
  {
    name: 'anyread_synthesize_article_audio',
    description:
      'Synthesize a realistic studio neural audio track (Deepgram Aura-2 TTS with 350ms natural breath pauses + Groq/Deepgram word-level millisecond forced alignment) for an Any Read article that has no original human audio. Deduplicated per article (zero duplicate Deepgram billing). Long articles exceeding ~25s return status "in_progress" with job_id and chunk progress—poll via anyread_get_audio_job.',
    inputSchema: {
      type: 'object',
      required: ['article_id'],
      additionalProperties: false,
      properties: {
        article_id: {
          type: 'string',
          description: 'Target Any Read article UUID returned by anyread_upload_article.',
        },
        voice_id: {
          type: 'string',
          description: `Optional Deepgram Aura-2 English voice ID (default "aura-2-thalia-en"). Presets: ${DEEPGRAM_VOICE_PRESETS.map(v => v.id).join(', ')}.`,
        },
        force: {
          type: 'boolean',
          description: 'Set true to regenerate/overwrite an existing audio track (defaults to false).',
        },
        wait_sec: {
          type: 'number',
          description: 'Optional max seconds to wait synchronously before returning status "in_progress" (0..30, default 25).',
        },
      },
    },
  },
  {
    name: 'anyread_get_audio_job',
    description:
      'Check status (and optionally long-poll up to wait_sec) of a background audio synthesis or extraction job returned as "in_progress". Zero extra TTS/ASR billing. Provide job_id and/or article_id.',
    inputSchema: {
      type: 'object',
      additionalProperties: false,
      properties: {
        job_id: {
          type: 'string',
          description: 'Audio job ID (ajob_...) returned when synthesis or extraction continued in background.',
        },
        article_id: {
          type: 'string',
          description: 'Target Any Read article UUID (can be used alone or alongside job_id).',
        },
        wait_sec: {
          type: 'number',
          description: 'Optional seconds to wait for completion before returning current progress (0..25, default 15).',
        },
      },
    },
  },
];

const RESOURCES = [
  {
    uri: 'anyread://spec/ingest-contract',
    name: 'Any Read Ingest Contract',
    description: 'Canonical required fields and formatting rules for uploading subtitles/articles to Any Read.',
    mimeType: 'text/markdown',
  },
];

const PROMPTS = [
  {
    name: 'prepare_video_subtitle_for_anyread',
    description: 'Guide an AI agent through cleaning a raw video transcript (Douyin/YouTube/Bilibili) and uploading it to Any Read.',
    arguments: [
      { name: 'source_platform', description: 'douyin / youtube / bilibili / podcast / web', required: true },
      { name: 'source_author', description: 'Creator or channel name', required: true },
      { name: 'published_at', description: 'Original publish date YYYY-MM-DD', required: true },
      { name: 'submitted_by', description: 'Submitting agent name (e.g. claude)', required: true },
    ],
  },
];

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
      rmSync(tmpDir, { recursive: true, force: true });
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
    const payload = {
      ...args,
      submitted_by: args.submitted_by || DEFAULT_SUBMITTED_BY,
    };
    // Client-side pre-validation before hitting network so the agent gets instant actionable feedback
    const checked = validateAndNormalizeArticle(payload, { defaultSubmittedBy: DEFAULT_SUBMITTED_BY });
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

    const result = await apiRequest('/articles', { method: 'POST', body: checked.article });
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
    qs.set('limit', String(Math.max(1, Math.min(50, Number(args.limit || 20)))));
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
    if (args.file_path) {
      const uploaded = await prepareLocalFileUpload(args.file_path);
      const qs = new URLSearchParams();
      if (args.force) qs.set('force', '1');
      if (args.wait_sec !== undefined) qs.set('wait_sec', String(args.wait_sec));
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
          ...(args.wait_sec !== undefined ? { wait_sec: args.wait_sec } : {}),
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
    const result = await apiRequest(`/articles/${encodeURIComponent(articleId)}/audio/synthesize`, {
      method: 'POST',
      body: {
        voice_id: args.voice_id,
        force: Boolean(args.force),
        ...(args.wait_sec !== undefined ? { wait_sec: args.wait_sec } : {}),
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
    const rawWait = args.wait_sec !== undefined ? Math.max(0, Math.min(25, Number(args.wait_sec))) : 15;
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

// --- Standard MCP JSON-RPC 2.0 stdio transport (supports newline-delimited JSON) ---
function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

function sendResult(id, result) {
  send({ jsonrpc: '2.0', id, result });
}

function sendError(id, code, message) {
  send({ jsonrpc: '2.0', id, error: { code, message } });
}

async function handleMessage(msg) {
  if (!msg || msg.jsonrpc !== '2.0') return;
  const { id, method, params } = msg;

  // Notifications have no id
  if (id === undefined || id === null) {
    return;
  }

  try {
    if (method === 'initialize') {
      const protocolVersion = params?.protocolVersion || '2024-11-05';
      return sendResult(id, {
        protocolVersion,
        capabilities: {
          tools: { listChanged: false },
          resources: { subscribe: false, listChanged: false },
          prompts: { listChanged: false },
        },
        serverInfo: SERVER_INFO,
      });
    }

    if (method === 'ping') {
      return sendResult(id, {});
    }

    if (method === 'tools/list') {
      return sendResult(id, { tools: TOOLS });
    }

    if (method === 'tools/call') {
      const toolName = params?.name;
      const toolArgs = params?.arguments || {};
      try {
        const res = await handleToolCall(toolName, toolArgs);
        return sendResult(id, res);
      } catch (err) {
        return sendResult(id, {
          isError: true,
          content: [{ type: 'text', text: String(err?.message || err) }],
        });
      }
    }

    if (method === 'resources/list') {
      return sendResult(id, { resources: RESOURCES });
    }

    if (method === 'resources/read') {
      if (params?.uri === 'anyread://spec/ingest-contract') {
        return sendResult(id, {
          contents: [
            {
              uri: 'anyread://spec/ingest-contract',
              mimeType: 'text/markdown',
              text: INGEST_SPEC_MARKDOWN,
            },
          ],
        });
      }
      return sendError(id, -32602, `Unknown resource URI: ${params?.uri}`);
    }

    if (method === 'prompts/list') {
      return sendResult(id, { prompts: PROMPTS });
    }

    if (method === 'prompts/get') {
      if (params?.name === 'prepare_video_subtitle_for_anyread') {
        const a = params.arguments || {};
        return sendResult(id, {
          description: 'Convert raw video English transcript into a structured Any Read article and upload via MCP.',
          messages: [
            {
              role: 'user',
              content: {
                type: 'text',
                text: [
                  '请将下方英文视频字幕整理并调用 `anyread_upload_article` 上传到 Any Read：',
                  `- source_platform: ${a.source_platform || '<必填: douyin/youtube/bilibili/podcast/web>'}`,
                  `- source_author: ${a.source_author || '<必填: 博主名>'}`,
                  `- published_at: ${a.published_at || '<必填: YYYY-MM-DD>'}`,
                  `- submitted_by: ${a.submitted_by || DEFAULT_SUBMITTED_BY || '<必填: Agent 标识如 claude>'}`,
                  '',
                  '要求：补全英文主标题与中文副标题、修复语音转写标点与自然分句分段（每段 2-5 句）、每句附自然中文意译并标出 0-3 个精确匹配的地道短语（phrases），上传成功后汇报 article_id 与词句统计。',
                ].join('\n'),
              },
            },
          ],
        });
      }
      return sendError(id, -32602, `Unknown prompt: ${params?.name}`);
    }

    return sendError(id, -32601, `Method not found: ${method}`);
  } catch (err) {
    return sendError(id, -32603, String(err?.message || err));
  }
}

let buffer = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', chunk => {
  buffer += chunk;
  let newlineIdx;
  while ((newlineIdx = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0, newlineIdx).trim();
    buffer = buffer.slice(newlineIdx + 1);
    if (!line) continue;
    try {
      const parsed = JSON.parse(line);
      void handleMessage(parsed);
    } catch {
      // Ignore malformed line on stdio
    }
  }
});

process.stdin.on('end', () => process.exit(0));
