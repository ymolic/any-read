/**
 * Canonical Any Read article ingest contract & validator.
 * Shared by anyread-server (HTTP API) and anyread-mcp (MCP Server)
 * so every AI agent (Claude, Cursor, Codex, ChatGPT, or custom MCP clients) obeys the exact same schema.
 */

export const ALLOWED_PLATFORMS = Object.freeze([
  'douyin',
  'youtube',
  'bilibili',
  'tiktok',
  'podcast',
  'web',
  'book',
  'photo',
  'manual',
]);

export const ALLOWED_CEFR = Object.freeze(['', 'A1', 'A2', 'B1', 'B2', 'C1', 'C2']);

export const ALLOWED_SCOPES = Object.freeze(['word', 'phrase', 'sentence', 'paragraph']);

const MAX_TIMING_MS = 86_400_000 * 7;

/**
 * Strict optional finite number parser.
 * Returns `undefined` for `undefined | null | ""`, and `NaN` for booleans, objects, arrays, or non-numeric strings.
 */
export function parseOptionalFiniteNumber(v) {
  if (v === undefined || v === null || v === '') return undefined;
  if (typeof v === 'number') return Number.isFinite(v) ? v : NaN;
  if (typeof v === 'string') {
    const trimmed = v.trim();
    if (!trimmed) return NaN;
    const n = Number(trimmed);
    return Number.isFinite(n) ? n : NaN;
  }
  return NaN;
}

const activeImmediateTxDbs = new WeakSet();

/**
 * Execute synchronous multi-statement SQLite mutations atomically inside `BEGIN IMMEDIATE ... COMMIT` / `ROLLBACK`.
 * Re-entrant when nested on the same `DatabaseSync` handle.
 */
export function withImmediateTx(db, fn) {
  if (activeImmediateTxDbs.has(db)) {
    return fn();
  }
  db.exec('BEGIN IMMEDIATE');
  activeImmediateTxDbs.add(db);
  try {
    const result = fn();
    if (result && typeof result.then === 'function') {
      throw new Error('withImmediateTx callback must be synchronous');
    }
    db.exec('COMMIT');
    return result;
  } catch (err) {
    try { db.exec('ROLLBACK'); } catch {}
    throw err;
  } finally {
    activeImmediateTxDbs.delete(db);
  }
}

const ISO_DATE_RE = /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,3})?)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

export function splitRawTextToParagraphs(rawText) {
  const normalized = String(rawText || '')
    .replace(/\r\n?/g, '\n')
    .trim();
  if (!normalized) return [];

  // Split by blank lines; if no blank lines, group every 3-4 sentences into paragraphs
  let blocks = normalized.split(/\n\s*\n+/).map(b => b.replace(/\s*\n\s*/g, ' ').trim()).filter(Boolean);
  if (blocks.length === 1 && blocks[0].length > 420) {
    const allSents = splitSentences(blocks[0]);
    blocks = [];
    for (let i = 0; i < allSents.length; i += 3) {
      blocks.push(allSents.slice(i, i + 3).join(' '));
    }
  }

  return blocks.map((block, pIdx) => {
    const sentences = splitSentences(block).map((text, sIdx) => ({
      id: `p${pIdx}_s${sIdx}`,
      index: sIdx,
      text,
      zh: '',
      phrases: [],
    }));
    return {
      id: `p${pIdx}`,
      index: pIdx,
      zh: '',
      sentences,
    };
  }).filter(p => p.sentences.length > 0);
}

export function splitSentences(text) {
  const clean = String(text || '').replace(/\s+/g, ' ').trim();
  if (!clean) return [];
  // Respect common abbreviations (Mr., Mrs., Dr., U.S., e.g., i.e., vs.)
  const protectedText = clean.replace(
    /\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc|e\.g|i\.e|U\.S|U\.K)\./gi,
    (_, abbr) => `${abbr}__DOT__`,
  );
  const parts = protectedText
    .split(/(?<=[.!?]["'”’)\]]*)\s+(?=[A-Z0-9"'“‘(\[])/)
    .map(s => s.replace(/__DOT__/g, '.').trim())
    .filter(Boolean);
  return parts.length ? parts : [clean];
}

export function countEnglishWords(paragraphs) {
  let count = 0;
  for (const p of paragraphs) {
    for (const s of p.sentences) {
      const m = s.text.match(/[A-Za-z]+(?:['’-][A-Za-z]+)*/g);
      if (m) count += m.length;
    }
  }
  return count;
}

function cleanString(value, maxLen) {
  if (typeof value !== 'string') return '';
  return value.trim().slice(0, maxLen);
}

/**
 * Validate and normalize an article ingest payload.
 * Returns { ok: true, article, warnings } or { ok: false, errors }.
 */
export function validateAndNormalizeArticle(input, options = {}) {
  const errors = [];
  const warnings = [];
  if (!input || typeof input !== 'object' || Array.isArray(input)) {
    return { ok: false, errors: ['请求体必须是 JSON 对象'] };
  }

  const title = cleanString(input.title, 240);
  if (!title) errors.push('缺少必填字段 `title`（视频/文章英文或主标题，非空）');

  const titleZh = cleanString(input.title_zh ?? input.titleZh ?? '', 240);

  const rawPlatform = cleanString(input.source_platform ?? input.sourcePlatform ?? '', 32).toLowerCase();
  if (!rawPlatform) {
    errors.push(`缺少必填字段 \`source_platform\`，允许值: ${ALLOWED_PLATFORMS.join(', ')}`);
  } else if (!ALLOWED_PLATFORMS.includes(rawPlatform)) {
    errors.push(`字段 \`source_platform\` 值 "${rawPlatform}" 非法，允许值: ${ALLOWED_PLATFORMS.join(', ')}`);
  }

  const sourceAuthor = cleanString(input.source_author ?? input.sourceAuthor ?? '', 120);
  if (!sourceAuthor) {
    errors.push('缺少必填字段 `source_author`（博主/作者/频道名，若确实未知请显式填 "Unknown"）');
  }

  const sourceUrl = cleanString(input.source_url ?? input.sourceUrl ?? '', 1024);
  if (sourceUrl && !/^https?:\/\/\S+$/i.test(sourceUrl)) {
    errors.push('字段 `source_url` 必须是以 http:// 或 https:// 开头的合法 URL');
  }

  const publishedAt = cleanString(input.published_at ?? input.publishedAt ?? '', 64);
  if (!publishedAt) {
    errors.push('缺少必填字段 `published_at`（原视频/文章发布日期或时间，格式 YYYY-MM-DD 或 ISO-8601）');
  } else if (!ISO_DATE_RE.test(publishedAt)) {
    errors.push('字段 `published_at` 格式非法，请使用 YYYY-MM-DD 或 ISO-8601（例如 2026-11-27 或 2026-11-27T14:00:00+08:00）');
  }

  const fallbackSubmitter = cleanString(options.defaultSubmittedBy || '', 64);
  const submittedBy = cleanString(input.submitted_by ?? input.submittedBy ?? fallbackSubmitter, 64);
  if (!submittedBy) {
    errors.push('缺少必填字段 `submitted_by`（提交人或 Agent 标识，例如 claude / codex / cursor / reader）');
  }

  const summary = cleanString(input.summary ?? '', 1000);
  const language = cleanString(input.language ?? 'en', 16).toLowerCase() || 'en';

  const cefrRaw = cleanString(input.cefr_level ?? input.cefrLevel ?? '', 8).toUpperCase();
  if (!ALLOWED_CEFR.includes(cefrRaw)) {
    errors.push(`字段 \`cefr_level\` 非法，允许值: ${ALLOWED_CEFR.filter(Boolean).join(', ')}`);
  }

  const rawTags = Array.isArray(input.tags) ? input.tags : [];
  const tags = [];
  const tagSeen = new Set();
  for (const t of rawTags) {
    const cleanTag = cleanString(String(t || ''), 40).replace(/^#+/, '');
    if (cleanTag && !tagSeen.has(cleanTag.toLowerCase()) && tags.length < 12) {
      tagSeen.add(cleanTag.toLowerCase());
      tags.push(cleanTag);
    }
  }

  const externalId = cleanString(input.external_id ?? input.externalId ?? '', 160) || null;
  const audioUrl = cleanString(input.audio_url ?? input.audioUrl ?? '', 1024);
  if (audioUrl && !/^(?:https?:\/\/\S+|\/(?:read\/)?v1\/articles\/[A-Za-z0-9_-]{8,64}\/audio)$/i.test(audioUrl)) {
    errors.push('字段 `audio_url` 必须是以 http:// 或 https:// 开头的合法 URL（或受管相对路径）');
  }
  const rawAudioSource = cleanString(input.audio_source ?? input.audioSource ?? '', 32).toLowerCase();
  const ALLOWED_AUDIO_SOURCES = ['', 'original', 'deepgram_tts', 'external'];
  if (!ALLOWED_AUDIO_SOURCES.includes(rawAudioSource)) {
    errors.push('字段 `audio_source` 非法，允许值: original, deepgram_tts, external');
  }
  const audioSource = rawAudioSource || (/^https?:\/\//i.test(audioUrl) ? 'external' : '');

  let durationSec = null;
  const rawDur = input.duration_sec !== undefined ? input.duration_sec : input.durationSec;
  const parsedDur = parseOptionalFiniteNumber(rawDur);
  if (parsedDur !== undefined) {
    if (Number.isNaN(parsedDur) || parsedDur < 0 || parsedDur > 86400 * 7) {
      errors.push('字段 `duration_sec` 必须是非负有效秒数');
    } else {
      durationSec = Math.round(parsedDur);
    }
  }

  // Validate content: structured paragraphs OR raw_text
  let normalizedParagraphs = [];
  if (Array.isArray(input.paragraphs) && input.paragraphs.length > 0) {
    if (input.paragraphs.length > 500) {
      errors.push('段落数超过上限（500）');
    } else {
      input.paragraphs.forEach((p, pIdx) => {
        if (!p || typeof p !== 'object') {
          errors.push(`paragraphs[${pIdx}] 必须是对象`);
          return;
        }
        const pZh = cleanString(p.zh ?? '', 4000);
        let rawSents = Array.isArray(p.sentences) ? p.sentences : null;
        if (!rawSents && typeof p.text === 'string' && p.text.trim()) {
          rawSents = splitSentences(p.text).map(t => ({ text: t }));
        }
        if (!rawSents || rawSents.length === 0) {
          errors.push(`paragraphs[${pIdx}] 必须包含非空 \`sentences\` 数组（或 \`text\`）`);
          return;
        }
        const normSents = [];
        rawSents.forEach((s, sIdx) => {
          const sentObj = typeof s === 'string' ? { text: s } : s;
          if (!sentObj || typeof sentObj !== 'object') {
            errors.push(`paragraphs[${pIdx}].sentences[${sIdx}] 必须是对象或字符串`);
            return;
          }
          const sText = cleanString(sentObj.text ?? '', 2000);
          if (!sText) {
            errors.push(`paragraphs[${pIdx}].sentences[${sIdx}].text 不能为空`);
            return;
          }
          const sZh = cleanString(sentObj.zh ?? '', 2000);
          const rawStartMs = sentObj.start_ms !== undefined ? sentObj.start_ms : sentObj.startMs;
          const rawEndMs = sentObj.end_ms !== undefined ? sentObj.end_ms : sentObj.endMs;
          const parsedStartMs = parseOptionalFiniteNumber(rawStartMs);
          const parsedEndMs = parseOptionalFiniteNumber(rawEndMs);
          let startMs;
          let endMs;
          if (parsedStartMs !== undefined) {
            if (Number.isNaN(parsedStartMs) || parsedStartMs < 0 || parsedStartMs > MAX_TIMING_MS) {
              errors.push(`paragraphs[${pIdx}].sentences[${sIdx}].start_ms 必须是非负有效毫秒数`);
            } else {
              startMs = Math.round(parsedStartMs);
            }
          }
          if (parsedEndMs !== undefined) {
            if (Number.isNaN(parsedEndMs) || parsedEndMs < 0 || parsedEndMs > MAX_TIMING_MS) {
              errors.push(`paragraphs[${pIdx}].sentences[${sIdx}].end_ms 必须是非负有效毫秒数`);
            } else {
              endMs = Math.round(parsedEndMs);
            }
          }
          if (startMs !== undefined && endMs !== undefined && endMs < startMs) {
            errors.push(`paragraphs[${pIdx}].sentences[${sIdx}] 时间区间非法：end_ms 不能小于 start_ms`);
          }

          const normPhrases = [];
          if (Array.isArray(sentObj.phrases)) {
            const lowerSentence = sText.toLowerCase();
            for (const ph of sentObj.phrases.slice(0, 12)) {
              if (!ph || typeof ph !== 'object') continue;
              const phText = cleanString(ph.text ?? '', 120);
              if (!phText) continue;
              let startChar = Number.isInteger(ph.start_char) ? ph.start_char : -1;
              let endChar = Number.isInteger(ph.end_char) ? ph.end_char : -1;
              if (startChar < 0 || endChar <= startChar || endChar > sText.length) {
                const found = lowerSentence.indexOf(phText.toLowerCase());
                if (found >= 0) {
                  startChar = found;
                  endChar = found + phText.length;
                } else {
                  warnings.push(`短语 "${phText}" 未精确出现在段落 ${pIdx + 1} 句子 ${sIdx + 1} 中，已跳过标注`);
                  continue;
                }
              }
              normPhrases.push({
                text: sText.slice(startChar, endChar),
                start_char: startChar,
                end_char: endChar,
                zh: cleanString(ph.zh ?? '', 300),
                note: cleanString(ph.note ?? '', 500),
              });
            }
          }

          const sentEntry = {
            id: `p${pIdx}_s${sIdx}`,
            index: sIdx,
            text: sText,
            zh: sZh,
            phrases: normPhrases,
          };
          if (startMs !== undefined) sentEntry.start_ms = startMs;
          if (endMs !== undefined) sentEntry.end_ms = endMs;
          normSents.push(sentEntry);
        });

        if (normSents.length > 0) {
          normalizedParagraphs.push({
            id: `p${pIdx}`,
            index: pIdx,
            zh: pZh,
            sentences: normSents,
          });
        }
      });
    }
  } else if (typeof input.raw_text === 'string' && input.raw_text.trim()) {
    normalizedParagraphs = splitRawTextToParagraphs(input.raw_text);
  } else if (typeof input.rawText === 'string' && input.rawText.trim()) {
    normalizedParagraphs = splitRawTextToParagraphs(input.rawText);
  } else {
    errors.push('缺少正文内容：请提供结构化 `paragraphs` 数组（推荐）或 `raw_text` 字符串');
  }

  const sentenceCount = normalizedParagraphs.reduce((sum, p) => sum + p.sentences.length, 0);
  if (normalizedParagraphs.length > 500) {
    errors.push('段落数超过上限（500）');
  }
  if (errors.length === 0 && sentenceCount === 0) {
    errors.push('解析后正文句子数为 0，请检查 `paragraphs` 或 `raw_text` 内容');
  }
  if (sentenceCount > 4000) {
    errors.push('单篇句子数超过上限（4000），请拆分后上传');
  }

  if (errors.length > 0) {
    return { ok: false, errors };
  }

  return {
    ok: true,
    warnings,
    article: {
      external_id: externalId,
      title,
      title_zh: titleZh,
      source_platform: rawPlatform,
      source_author: sourceAuthor,
      source_url: sourceUrl,
      published_at: publishedAt,
      submitted_by: submittedBy,
      summary,
      language,
      cefr_level: cefrRaw,
      tags,
      duration_sec: durationSec,
      audio_url: audioUrl,
      audio_source: audioSource,
      paragraphs: normalizedParagraphs,
      word_count: countEnglishWords(normalizedParagraphs),
      sentence_count: sentenceCount,
    },
  };
}

export const INGEST_SPEC_MARKDOWN = `# Any Read 文章/字幕上传规范（Ingest Contract v1）

供所有 AI Agent（Claude / Cursor / Codex / ChatGPT 等 MCP 客户端）在整理抖音、YouTube、B站、播客或英文文章字幕后，统一调用 MCP \`anyread_upload_article\` 或 HTTP \`POST /read/v1/articles\` 上传。

## 必填元数据字段

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| \`title\` | string | **是** | 英文主标题（或准确还原的视频主标题），简洁清晰 |
| \`source_platform\` | enum | **是** | \`douyin\` / \`youtube\` / \`bilibili\` / \`tiktok\` / \`podcast\` / \`web\` / \`book\` / \`photo\` / \`manual\` |
| \`source_author\` | string | **是** | 原视频博主/频道/作者名；确实无法获取时显式填 \`"Unknown"\` |
| \`published_at\` | string | **是** | 原内容发布日期或时间，\`YYYY-MM-DD\` 或 ISO-8601（如 \`2026-11-27\`） |
| \`submitted_by\` | string | **是** | 提交人 / Agent 标识，如 \`claude\`、\`codex\`、\`cursor\`、\`reader\` |
| \`paragraphs\` | array | **是**（与 \`raw_text\` 二选一，**强烈推荐**） | 结构化段落与句子数组 |

## 推荐增强字段

| 字段 | 类型 | 说明 |
|---|---|---|
| \`title_zh\` | string | 自然中文副标题 |
| \`source_url\` | string | 原视频或原文 HTTPS 链接 |
| \`summary\` | string | 1–2 句中文内容导读 |
| \`cefr_level\` | enum | 难度评估：\`A1\` / \`A2\` / \`B1\` / \`B2\` / \`C1\` / \`C2\` |
| \`tags\` | string[] | 2–5 个主题标签（如 \`["ai", "workflow", "spoken-english"]\`） |
| \`external_id\` | string | 幂等去重键（如 \`douyin:744123456789\` 或 \`youtube:dQw4w9WgXcQ\`），重复上传自动原位更新（未携带 \`audio_url\` 时自动保留已有音轨） |
| \`audio_url\` | string | 播客等永久音频直链（\`http://\` 或 \`https://\` MP3/M4A 链接）；无永久直链时省略 |
| \`duration_sec\` | number | 原视频/音频时长（秒） |

## 正文结构规范（\`paragraphs\`）

每段是一个对象：\`{ "zh": "可选整段意译", "sentences": [ ... ] }\`。
每句是一个对象：
\`\`\`json
{
  "text": "At the end of the day, high-agency people use AI to delete slop rather than generate it.",
  "zh": "归根结底，高能动性的人用 AI 删除垃圾信息，而不是制造垃圾。",
  "phrases": [
    {
      "text": "At the end of the day",
      "zh": "归根结底；说到底",
      "note": "极高频口语总结过渡语"
    }
  ]
}
\`\`\`

## 加工质量要求

1. **修复语音转写碎片**：补齐缺失标点与大小写，合并被字幕轨切碎的半句，按语义自然分句、每 2–5 句分为一段。
2. **保留原汁原味口语**：不要把自然英文口语改写成死板书面语；仅修正明显语音识别错词。
3. **精准标注短语**：每句挑选 0–3 个值得学习的地道短语/固定搭配/习语放入 \`phrases\`，\`text\` 必须是 \`sentence.text\` 中的精确连续子串。
4. **先查重再上传（可选）**：同一视频尽量生成稳定 \`external_id\`，防止重复导入。

## 原声抽轨对齐与拟真神经新轨合成（MCP 工具链）

当用户直接把视频链接或文章链接发给 Agent（视频未进入手机相册）时，按以下决策链补齐精听音轨：

1. **视频链接且无现成字幕**：
   - 先调用 \`anyread_transcribe_media({ media_url })\`（或本地文件 \`file_path\`（仅本地 stdio 模式） / \`media_base64\`），服务端自动 \`ffmpeg\` 剥离画面压制音轨并经 Groq Whisper / Deepgram 转写，返回原文与有效期 30 分钟的 \`staged_audio_id\`；
   - 将原文加工为结构化 \`paragraphs\`（含中文 \`zh\` 与 \`phrases\`）后调用 \`anyread_upload_article\` 获取 \`article_id\`；
   - 再调用 \`anyread_attach_article_audio({ article_id, staged_audio_id })\`，**零二次下载、零二次 ASR 扣额**毫秒级完成词级时间轴对齐并绑定 \`original\` 原声轨。
2. **视频/音频链接已有现成字幕**：
   - 先调用 \`anyread_upload_article\` 上传结构化文章拿 \`article_id\`；
   - 再调用 \`anyread_attach_article_audio({ article_id, media_url })\`（或 \`file_path\`（仅本地 stdio 模式） / \`media_base64\`）自动抽轨压缩并写入词级 \`start_ms / end_ms\` 原声轨。
3. **网页文章 / 外刊 / 书籍 / 无干净原声内容**：
   - 调用 \`anyread_upload_article\` 后，直接调用 \`anyread_synthesize_article_audio({ article_id, voice_id })\`（默认 \`aura-2-thalia-en\`），服务端调用 Deepgram Aura-2 并发分块合成 + 350ms 自然气口拼接 + Groq/Deepgram 词级对齐，生成全端共享的 \`deepgram_tts\` 拟真精听音轨。
4. **长文章 / 长视频异步续查规范（防 45s 超时与重复扣费）**：
   - \`anyread_synthesize_article_audio\` 与 \`anyread_attach_article_audio\` 默认在安全窗口（约 25s）内同步等待；短/中篇一次返回 \`status: "completed"\`；
   - 长篇若超过 25s 尚未完成，会主动返回 \`status: "in_progress"\`、\`job_id\` 与分块进度（服务端仍在后台继续，**同文章任务自动去重、绝不重复扣费**）；此时调用 \`anyread_get_audio_job({ job_id, article_id })\` 等待完成即可，也可调用 \`anyread_get_article\` 查看 \`audio_job\` 进度，切勿误判失败或反复传 \`force: true\`。
`;
