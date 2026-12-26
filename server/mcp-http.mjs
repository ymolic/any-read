/**
 * Remote Streamable HTTP MCP endpoint handler for Any Read (/read/mcp).
 * Implements MCP JSON-RPC 2.0 over Streamable HTTP (2025-03-26 / 2025-06-18) with
 * standard OAuth 2.1 Bearer authentication & RFC 9728 WWW-Authenticate discovery.
 */
import { randomUUID } from 'node:crypto';
import {
  ALLOWED_CEFR,
  ALLOWED_PLATFORMS,
  INGEST_SPEC_MARKDOWN,
  validateAndNormalizeArticle,
} from './ingest-schema.mjs';
import { DEEPGRAM_VOICE_PRESETS } from './speech-pipeline.mjs';

export const MCP_SERVER_INFO = {
  name: 'anyread-mcp',
  version: '0.5.5',
};

export function buildMcpTools({ includeLocalFilePath = false } = {}) {
  const localFileProp = includeLocalFilePath
    ? {
        file_path: {
          type: 'string',
          description:
            'Local video or audio file path downloaded on the Agent machine (e.g. via yt-dlp / curl). Video frames are stripped locally before upload.',
        },
      }
    : {};

  return [
    {
      name: 'anyread_check_access',
      description:
        'Verify Any Read connectivity, current OAuth/Bearer identity, granted scopes (read/ingest), default submitted_by identity, and server speech capabilities (ASR extraction & Aura-2 neural TTS readiness).',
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
        required: ['title', 'source_platform', 'source_author', 'published_at'],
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
            description: 'Agent or person submitting this document (optional; defaults to authorized agent identity).',
          },
          summary: {
            type: 'string',
            description: '1-2 sentence Chinese summary / reading guide.',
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
            description: 'Stable idempotency key (e.g. "douyin:744123456") so re-uploading updates instead of duplicating.',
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
        'Extract compressed mono audio (stripping all video frames via ffmpeg) and run Groq Whisper / Deepgram Nova-3 word-level ASR on a video or audio stream when the source link has no subtitles. Returns the raw English transcript plus a short-lived staged_audio_id (valid 30 min) so you can clean/translate/upload the article and then call anyread_attach_article_audio with staged_audio_id at zero extra download or ASR cost.',
      inputSchema: {
        type: 'object',
        additionalProperties: false,
        properties: {
          media_url: {
            type: 'string',
            description: 'Direct HTTP/HTTPS video or audio stream URL (e.g. CDN MP4/M4A/MP3/WebM stream).',
          },
          ...localFileProp,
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
            description: 'Alternative base64-encoded audio/video bytes (<= 24 MiB) when the Agent already downloaded/extracted the clip locally.',
          },
        },
      },
    },
    {
      name: 'anyread_attach_article_audio',
      description:
        'Extract original audio track from a video/audio stream (or reuse staged_audio_id from anyread_transcribe_media), run word-level forced alignment against the article sentences, and attach it as the article "original" intensive-listening track with millisecond start_ms/end_ms timestamps. Deduplicated per article (never double-bills). For long clips that exceed the safe wait window (~25s), cleanly returns status "in_progress" with a job_id; poll with anyread_get_audio_job until completed.',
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
            description: 'Direct HTTP/HTTPS video or audio stream URL (server strips video via ffmpeg and extracts <= 25 MiB mono .m4a).',
          },
          ...localFileProp,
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
            description: 'Alternative base64-encoded audio/video bytes (<= 24 MiB) when the Agent extracted/downloaded audio locally.',
          },
          force: {
            type: 'boolean',
            description: 'Set true to overwrite an existing original audio track (defaults to false for idempotency).',
          },
          wait_sec: {
            type: 'number',
            description: 'Optional max seconds to wait synchronously before returning status "in_progress" (0..30, default 25 to stay safely below MCP client timeouts).',
          },
        },
      },
    },
    {
      name: 'anyread_synthesize_article_audio',
      description:
        'Synthesize a realistic studio neural audio track (Deepgram Aura-2 TTS with 350ms natural breath pauses + Groq/Deepgram word-level millisecond forced alignment) for an Any Read article that has no original human audio. Deduplicated per article (re-calling while running attaches to the same job with zero duplicate Deepgram billing). Short/medium articles complete immediately; long articles exceeding ~25s return status "in_progress" with job_id and chunk progress—call anyread_get_audio_job to retrieve the finished result without client timeout.',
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
            description: 'Set true to regenerate/overwrite an existing audio track (defaults to false to prevent duplicate TTS billing or accidental overwrite of original audio).',
          },
          wait_sec: {
            type: 'number',
            description: 'Optional max seconds to wait synchronously before returning status "in_progress" (0..30, default 25 to stay safely below MCP client timeouts).',
          },
        },
      },
    },
    {
      name: 'anyread_get_audio_job',
      description:
        'Check status (and optionally long-poll up to wait_sec) of a background audio synthesis or extraction job returned as "in_progress" by anyread_synthesize_article_audio or anyread_attach_article_audio. Zero extra TTS/ASR billing. Provide job_id and/or article_id.',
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
            description: 'Target Any Read article UUID (can be used alone or alongside job_id; also falls back to checking saved article audio after server restart).',
          },
          wait_sec: {
            type: 'number',
            description: 'Optional seconds to wait for completion before returning current progress (0..25, default 15).',
          },
        },
      },
    },
  ];
}

export const MCP_TOOLS = buildMcpTools({ includeLocalFilePath: false });

export const MCP_RESOURCES = [
  {
    uri: 'anyread://spec/ingest-contract',
    name: 'Any Read Ingest Contract',
    description: 'Canonical required fields and formatting rules for uploading subtitles/articles to Any Read.',
    mimeType: 'text/markdown',
  },
];

export const MCP_PROMPTS = [
  {
    name: 'prepare_video_subtitle_for_anyread',
    description: 'Guide an AI agent through cleaning a raw video transcript (Douyin/YouTube/Bilibili) and uploading it to Any Read.',
    arguments: [
      { name: 'source_platform', description: 'douyin / youtube / bilibili / podcast / web', required: true },
      { name: 'source_author', description: 'Creator or channel name', required: true },
      { name: 'published_at', description: 'Original publish date YYYY-MM-DD', required: true },
      { name: 'submitted_by', description: 'Submitting agent name (optional; defaults to authorized agent identity)', required: false },
    ],
  },
];

export function buildPrepareVideoSubtitlePrompt(args = {}, fallbackSubmittedBy = 'agent') {
  const a = args || {};
  return {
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
            `- submitted_by: ${a.submitted_by || fallbackSubmittedBy || 'agent'}`,
            '',
            '要求：补全英文主标题与中文副标题、修复语音转写标点与自然分句分段（每段 2-5 句）、每句附自然中文意译并标出 0-3 个精确匹配的地道短语（phrases），上传成功后汇报 article_id 与词句统计。',
          ].join('\n'),
        },
      },
    ],
  };
}

function hasScope(principal, scope) {
  return principal.scopes.includes('admin') || principal.scopes.includes(scope);
}

function isValidJsonRpcId(id) {
  return typeof id === 'string' || (typeof id === 'number' && Number.isFinite(id));
}

const REMOTE_FILE_PATH_ERROR_TEXT =
  '参数 file_path 仅支持本地 stdio MCP 模式（mcp/server.mjs）；当前连接为远程 Streamable HTTP MCP，服务端无法读取客户端本机文件路径。请改传直链 media_url，或在本地提取音频（<= 24 MiB）后通过 media_base64 传入。';

export function createMcpRpcProcessor(ops) {
  async function executeTool(principal, name, args = {}) {
    if (name === 'anyread_get_upload_spec') {
      return { content: [{ type: 'text', text: INGEST_SPEC_MARKDOWN }] };
    }

    if (name === 'anyread_check_access') {
      const counts = ops.getCounts();
      const speechCaps = ops.getSpeechCapabilities ? ops.getSpeechCapabilities() : null;
      return {
        content: [
          {
            type: 'text',
            text: JSON.stringify(
              {
                connected: true,
                transport: 'streamable-http',
                service: 'anyread-server',
                version: MCP_SERVER_INFO.version,
                total_articles: counts.articles,
                total_vocab: counts.vocab,
                agent_label: principal.label,
                scopes: principal.scopes,
                default_submitted_by: principal.defaultSubmittedBy,
                speech_capabilities: speechCaps,
              },
              null,
              2,
            ),
          },
        ],
      };
    }

    if (name === 'anyread_upload_article') {
      if (!hasScope(principal, 'ingest')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "ingest" 权限。` }],
        };
      }
      const checked = validateAndNormalizeArticle(args, {
        defaultSubmittedBy: principal.defaultSubmittedBy,
      });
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
      const saved = ops.upsertArticle(checked.article, checked.warnings);
      return {
        content: [
          {
            type: 'text',
            text: JSON.stringify(
              {
                ok: true,
                action: saved.action,
                article_id: saved.article.id,
                title: saved.article.title,
                title_zh: saved.article.title_zh,
                source_platform: saved.article.source_platform,
                source_author: saved.article.source_author,
                published_at: saved.article.published_at,
                submitted_by: saved.article.submitted_by,
                audio_url: saved.article.audio_url || '',
                audio_source: saved.article.audio_source || '',
                duration_sec: saved.article.duration_sec ?? null,
                word_count: saved.article.word_count,
                sentence_count: saved.article.sentence_count,
                warnings: saved.warnings || [],
              },
              null,
              2,
            ),
          },
        ],
      };
    }

    if (name === 'anyread_list_articles') {
      if (!hasScope(principal, 'read')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "read" 权限。` }],
        };
      }
      const parsedLimit =
        args.limit !== undefined && args.limit !== null && args.limit !== '' && typeof args.limit !== 'boolean'
          ? Number(args.limit)
          : NaN;
      const safeLimit = Number.isFinite(parsedLimit) ? Math.max(1, Math.min(50, Math.trunc(parsedLimit))) : 20;
      const res = ops.listArticles({
        platform: args.platform,
        submittedBy: args.submitted_by,
        q: args.q,
        limit: safeLimit,
      });
      return {
        content: [
          {
            type: 'text',
            text: JSON.stringify(
              {
                total: res.total,
                articles: res.articles.map(a => ({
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
      if (!hasScope(principal, 'read')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "read" 权限。` }],
        };
      }
      const id = String(args.id || '').trim();
      if (!id) {
        return { isError: true, content: [{ type: 'text', text: '缺少必填参数 id' }] };
      }
      const detail = ops.getArticle(id);
      if (!detail) {
        return { isError: true, content: [{ type: 'text', text: '文章不存在' }] };
      }
      return {
        content: [{ type: 'text', text: JSON.stringify(detail, null, 2) }],
      };
    }

    if (name === 'anyread_transcribe_media') {
      if (!hasScope(principal, 'ingest')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "ingest" 权限。` }],
        };
      }
      if (args.file_path !== undefined && args.file_path !== null) {
        return {
          isError: true,
          content: [{ type: 'text', text: REMOTE_FILE_PATH_ERROR_TEXT }],
        };
      }
      try {
        const res = await ops.transcribeMedia({
          mediaUrl: args.media_url,
          referer: args.referer,
          userAgent: args.user_agent,
          mediaBase64: args.media_base64,
        });
        return {
          content: [{ type: 'text', text: JSON.stringify({ ok: true, ...res }, null, 2) }],
        };
      } catch (err) {
        return {
          isError: true,
          content: [{ type: 'text', text: `媒体抽轨转写失败：${err?.message || String(err)}` }],
        };
      }
    }

    if (name === 'anyread_attach_article_audio') {
      if (!hasScope(principal, 'ingest')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "ingest" 权限。` }],
        };
      }
      if (args.file_path !== undefined && args.file_path !== null) {
        return {
          isError: true,
          content: [{ type: 'text', text: REMOTE_FILE_PATH_ERROR_TEXT }],
        };
      }
      const articleId = String(args.article_id || '').trim();
      if (!articleId) {
        return { isError: true, content: [{ type: 'text', text: '缺少必填参数 article_id' }] };
      }
      try {
        const res = await ops.attachArticleAudio({
          articleId,
          stagedAudioId: args.staged_audio_id,
          mediaUrl: args.media_url,
          referer: args.referer,
          userAgent: args.user_agent,
          mediaBase64: args.media_base64,
          force: Boolean(args.force),
          waitSec: args.wait_sec,
        });
        return {
          content: [{ type: 'text', text: JSON.stringify({ ok: true, ...res }, null, 2) }],
        };
      } catch (err) {
        return {
          isError: true,
          content: [{ type: 'text', text: `原声音轨抽轨对齐失败：${err?.message || String(err)}` }],
        };
      }
    }

    if (name === 'anyread_synthesize_article_audio') {
      if (!hasScope(principal, 'ingest')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "ingest" 权限。` }],
        };
      }
      const articleId = String(args.article_id || '').trim();
      if (!articleId) {
        return { isError: true, content: [{ type: 'text', text: '缺少必填参数 article_id' }] };
      }
      try {
        const res = await ops.synthesizeArticleAudio({
          articleId,
          voiceId: args.voice_id,
          force: Boolean(args.force),
          waitSec: args.wait_sec,
        });
        return {
          content: [{ type: 'text', text: JSON.stringify({ ok: true, ...res }, null, 2) }],
        };
      } catch (err) {
        return {
          isError: true,
          content: [{ type: 'text', text: `拟真音轨合成失败：${err?.message || String(err)}` }],
        };
      }
    }

    if (name === 'anyread_get_audio_job') {
      if (!hasScope(principal, 'read')) {
        return {
          isError: true,
          content: [{ type: 'text', text: `权限不足：当前授权 (${principal.label}) 缺少 "read" 权限。` }],
        };
      }
      const jobId = String(args.job_id || '').trim();
      const articleId = String(args.article_id || '').trim();
      if (!jobId && !articleId) {
        return { isError: true, content: [{ type: 'text', text: '请至少提供 job_id 或 article_id' }] };
      }
      try {
        const hasWaitSec =
          args.wait_sec !== undefined && args.wait_sec !== null && args.wait_sec !== '' && typeof args.wait_sec !== 'boolean';
        const rawWait = hasWaitSec ? Math.max(0, Math.min(25, Number(args.wait_sec))) : 15;
        const waitSec = Number.isFinite(rawWait) ? rawWait : 15;
        const res = await ops.getAudioJob({ jobId, articleId, waitSec });
        return {
          content: [{ type: 'text', text: JSON.stringify({ ok: true, ...res }, null, 2) }],
        };
      } catch (err) {
        return {
          isError: true,
          content: [{ type: 'text', text: `查询音轨任务失败：${err?.message || String(err)}` }],
        };
      }
    }

    return {
      isError: true,
      content: [{ type: 'text', text: `Unknown tool: ${name}` }],
    };
  }

  return async function processJsonRpc(principal, msg) {
    if (!msg || typeof msg !== 'object' || Array.isArray(msg) || msg.jsonrpc !== '2.0' || typeof msg.method !== 'string' || !msg.method.trim()) {
      const errId = msg && !Array.isArray(msg) && isValidJsonRpcId(msg.id) ? msg.id : null;
      return { response: { jsonrpc: '2.0', id: errId, error: { code: -32600, message: 'Invalid Request' } } };
    }
    const hasId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== undefined;
    // Notification (omitted id): respond with 202 Accepted
    if (!hasId) {
      return { notification: true };
    }
    if (!isValidJsonRpcId(msg.id)) {
      return {
        response: {
          jsonrpc: '2.0',
          id: null,
          error: { code: -32600, message: 'Invalid Request: id must be a string or finite number' },
        },
      };
    }
    const { id, method, params } = msg;

    if (method === 'initialize') {
      const protocolVersion = typeof params?.protocolVersion === 'string' && params.protocolVersion.trim()
        ? params.protocolVersion.trim()
        : '2025-03-26';
      return {
        sessionId: randomUUID(),
        response: {
          jsonrpc: '2.0',
          id,
          result: {
            protocolVersion,
            capabilities: {
              tools: { listChanged: false },
              resources: { subscribe: false, listChanged: false },
              prompts: { listChanged: false },
            },
            serverInfo: MCP_SERVER_INFO,
          },
        },
      };
    }

    if (method === 'ping') {
      return { response: { jsonrpc: '2.0', id, result: {} } };
    }

    if (method === 'tools/list') {
      return { response: { jsonrpc: '2.0', id, result: { tools: MCP_TOOLS } } };
    }

    if (method === 'tools/call') {
      try {
        const res = await executeTool(principal, params?.name, params?.arguments || {});
        return { response: { jsonrpc: '2.0', id, result: res } };
      } catch (err) {
        return {
          response: {
            jsonrpc: '2.0',
            id,
            result: {
              isError: true,
              content: [{ type: 'text', text: String(err?.message || err) }],
            },
          },
        };
      }
    }

    if (method === 'resources/list') {
      return { response: { jsonrpc: '2.0', id, result: { resources: MCP_RESOURCES } } };
    }

    if (method === 'resources/read') {
      if (params?.uri === 'anyread://spec/ingest-contract') {
        return {
          response: {
            jsonrpc: '2.0',
            id,
            result: {
              contents: [
                {
                  uri: 'anyread://spec/ingest-contract',
                  mimeType: 'text/markdown',
                  text: INGEST_SPEC_MARKDOWN,
                },
              ],
            },
          },
        };
      }
      return { response: { jsonrpc: '2.0', id, error: { code: -32602, message: `Unknown resource URI: ${params?.uri}` } } };
    }

    if (method === 'prompts/list') {
      return { response: { jsonrpc: '2.0', id, result: { prompts: MCP_PROMPTS } } };
    }

    if (method === 'prompts/get') {
      if (params?.name === 'prepare_video_subtitle_for_anyread') {
        return {
          response: {
            jsonrpc: '2.0',
            id,
            result: buildPrepareVideoSubtitlePrompt(params.arguments || {}, principal.defaultSubmittedBy || 'agent'),
          },
        };
      }
      return { response: { jsonrpc: '2.0', id, error: { code: -32602, message: `Unknown prompt: ${params?.name}` } } };
    }

    return { response: { jsonrpc: '2.0', id, error: { code: -32601, message: `Method not found: ${method}` } } };
  };
}
