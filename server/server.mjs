import http from 'node:http';
import { isIP } from 'node:net';
import { DatabaseSync } from 'node:sqlite';
import { createHash, createHmac, randomBytes, randomUUID, scrypt as scryptCb, scryptSync, timingSafeEqual } from 'node:crypto';
import {
  chmodSync,
  closeSync,
  copyFileSync,
  createReadStream,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readdirSync,
  renameSync,
  rmSync,
  unlinkSync,
  writeFileSync,
  writeSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { pipeline } from 'node:stream/promises';
import {
  ALLOWED_SCOPES,
  parseOptionalFiniteNumber,
  validateAndNormalizeArticle,
  withImmediateTx,
} from './ingest-schema.mjs';
import { createMcpRpcProcessor } from './mcp-http.mjs';
import { renderAuthPage, renderConsolePage, renderConsentPage, renderErrorPage } from './oauth-ui.mjs';
import {
  alignTranscript,
  DEEPGRAM_VOICE_PRESETS,
  DEFAULT_DEEPGRAM_ASR_MODEL,
  DEFAULT_DEEPGRAM_VOICE_ID,
  DEFAULT_GROQ_MODEL,
  detectMediaBinaries,
  downloadMediaSafely,
  extractNormalizedAudioTrack,
  isAllowedPlaintextHttpHost,
  OFFICIAL_ENDPOINTS,
  sanitizeAlignmentPriority,
  sanitizeVoiceId,
  SpeechSecretVault,
  StagedAudioStore,
  synthesizeAuraAudio,
  transcribeAudioWords,
} from './speech-pipeline.mjs';

process.umask(0o077);

const host = process.env.READ_HOST || '127.0.0.1';
const port = Number(process.env.READ_PORT || 9620);
const file = resolve(process.env.READ_DB || './data/anyread.sqlite');
const audioDir = resolve(process.env.READ_AUDIO_DIR || join(dirname(file), 'audio'));
const prefix = '/read/v1';
const trustProxy = process.env.READ_TRUST_PROXY === '1';
const rawTrustedProxies = (process.env.READ_TRUSTED_PROXIES || '')
  .split(',')
  .map(s => s.trim().replace(/^::ffff:/i, ''))
  .filter(Boolean);
const seedDemo = process.env.READ_SEED_DEMO === '1';
const rawConfiguredPublicOrigin = (process.env.READ_PUBLIC_ORIGIN || '').trim().replace(/\/+$/, '');
const setupToken = (process.env.READ_SETUP_TOKEN || '').trim();

function isLoopbackHostname(rawHost) {
  const clean = String(rawHost || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  return clean === 'localhost' || clean === '::1' || clean === '127.0.0.1' || /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(clean);
}

function normalizeConfiguredPublicOrigin(rawOrigin) {
  if (!rawOrigin) return '';
  let parsed;
  try {
    parsed = new URL(rawOrigin);
  } catch {
    throw new Error('Invalid READ_PUBLIC_ORIGIN: must be a valid https:// (or loopback http://) origin');
  }
  const proto = parsed.protocol.toLowerCase();
  if (proto !== 'https:' && !(proto === 'http:' && isLoopbackHostname(parsed.hostname))) {
    throw new Error('Invalid READ_PUBLIC_ORIGIN: non-loopback public origin must use https://');
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash || (parsed.pathname && parsed.pathname !== '/')) {
    throw new Error('Invalid READ_PUBLIC_ORIGIN: must be a bare origin without path, query, or credentials');
  }
  return parsed.origin;
}

const configuredPublicOrigin = normalizeConfiguredPublicOrigin(rawConfiguredPublicOrigin);
const MAX_CONCURRENT_AUDIO_JOBS = Math.max(1, Math.min(8, Math.trunc(Number(process.env.READ_MAX_AUDIO_JOBS) || 2)));
const MAX_BODY_BYTES = 4 * 1024 * 1024;
const MAX_HEAVY_MEDIA_JSON_BYTES = 36 * 1024 * 1024;
const MAX_AUDIO_BYTES = 25 * 1024 * 1024;
const MAX_EARLY_DRAIN_BYTES = 64 * 1024;
const MAX_MCP_BATCH_SIZE = 32;
const MAX_LIMIT_ENTRIES = 2000;
const RM_WORKDIR_OPTS = Object.freeze({ recursive: true, force: true, maxRetries: 3, retryDelay: 50 });
const SAFE_ARTICLE_ID_RE = /^[A-Za-z0-9_-]{8,64}$/;
const ALLOWED_AUDIO_SOURCES = new Set(['', 'original', 'deepgram_tts', 'external']);
const ALLOWED_UPLOAD_AUDIO_SOURCES = new Set(['original', 'deepgram_tts']);

const APP_SESSION_TTL_MS = 180 * 24 * 60 * 60 * 1000;
const WEB_SESSION_TTL_MS = 30 * 24 * 60 * 60 * 1000;
const OAUTH_CODE_TTL_MS = 5 * 60 * 1000;
const OAUTH_ACCESS_TTL_SEC = 30 * 24 * 60 * 60;
const OAUTH_REFRESH_TTL_MS = 180 * 24 * 60 * 60 * 1000;
const CSRF_ANON_TTL_MS = 30 * 60 * 1000;

if (!Number.isInteger(port) || port < 0 || port > 65535) {
  throw new Error('Invalid READ_PORT configuration');
}

function ensurePrivateDirectory(dir) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const info = lstatSync(dir);
  if (!info.isDirectory() || info.isSymbolicLink()) {
    throw new Error('Unsafe private directory');
  }
  if (typeof process.getuid === 'function' && info.uid !== process.getuid()) {
    throw new Error('Unsafe private directory owner');
  }
  chmodSync(dir, 0o700);
}

function protectDatabaseFiles() {
  for (const p of [file, file + '-wal', file + '-shm', file + '-journal']) {
    try {
      const info = lstatSync(p);
      if (!info.isFile() || info.isSymbolicLink() || info.nlink !== 1) {
        throw new Error('Unsafe database file');
      }
      chmodSync(p, 0o600);
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  }
}

const stagedAudioDir = join(audioDir, '.staged');
const audioWorkRootDir = join(audioDir, '.work');

ensurePrivateDirectory(dirname(file));
ensurePrivateDirectory(audioDir);
for (const entry of readdirSync(audioDir)) {
  if (entry.startsWith('.tmp_')) {
    try { unlinkSync(join(audioDir, entry)); } catch {}
  }
}
ensurePrivateDirectory(stagedAudioDir);
ensurePrivateDirectory(audioWorkRootDir);
for (const entry of readdirSync(audioWorkRootDir)) {
  rmSync(join(audioWorkRootDir, entry), RM_WORKDIR_OPTS);
}

function createAudioJobWorkDir(prefixStr) {
  ensurePrivateDirectory(audioWorkRootDir);
  const dir = mkdtempSync(join(audioWorkRootDir, `${prefixStr}-`));
  ensurePrivateDirectory(dir);
  return dir;
}

protectDatabaseFiles();
const speechVault = new SpeechSecretVault(join(dirname(file), '.speech_master.key'));
const stagedAudioStore = new StagedAudioStore(stagedAudioDir);
stagedAudioStore.sweepExpired();

const db = new DatabaseSync(file);
db.exec(`
  PRAGMA journal_mode = WAL;
  PRAGMA busy_timeout = 5000;
  PRAGMA foreign_keys = ON;

  CREATE TABLE IF NOT EXISTS server_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
  );

  CREATE TABLE IF NOT EXISTS speech_settings (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    groq_enabled INTEGER NOT NULL DEFAULT 1,
    groq_api_key_enc TEXT NOT NULL DEFAULT '',
    groq_model TEXT NOT NULL DEFAULT 'whisper-large-v3-turbo',
    deepgram_enabled INTEGER NOT NULL DEFAULT 1,
    deepgram_api_key_enc TEXT NOT NULL DEFAULT '',
    deepgram_voice_id TEXT NOT NULL DEFAULT 'aura-2-thalia-en',
    deepgram_asr_model TEXT NOT NULL DEFAULT 'nova-3',
    alignment_priority TEXT NOT NULL DEFAULT 'groq_first',
    updated_at INTEGER NOT NULL DEFAULT 0
  );

  CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY,
    username TEXT UNIQUE NOT NULL,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );

  CREATE TABLE IF NOT EXISTS web_sessions (
    id TEXT PRIMARY KEY,
    token_hash TEXT UNIQUE NOT NULL,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    csrf_token TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_web_sessions_exp ON web_sessions(expires_at);

  CREATE TABLE IF NOT EXISTS oauth_clients (
    client_id TEXT PRIMARY KEY,
    client_secret_hash TEXT,
    client_name TEXT NOT NULL,
    redirect_uris_json TEXT NOT NULL,
    token_endpoint_auth_method TEXT NOT NULL DEFAULT 'none',
    created_at INTEGER NOT NULL,
    last_used_at INTEGER
  );

  CREATE TABLE IF NOT EXISTS oauth_codes (
    code_hash TEXT PRIMARY KEY,
    client_id TEXT NOT NULL REFERENCES oauth_clients(client_id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    redirect_uri TEXT NOT NULL,
    code_challenge TEXT NOT NULL,
    code_challenge_method TEXT NOT NULL,
    scopes_json TEXT NOT NULL,
    default_submitted_by TEXT NOT NULL,
    resource TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    used_at INTEGER
  );

  CREATE TABLE IF NOT EXISTS oauth_refresh_tokens (
    id TEXT PRIMARY KEY,
    token_hash TEXT UNIQUE NOT NULL,
    access_token_id TEXT,
    client_id TEXT NOT NULL REFERENCES oauth_clients(client_id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    label TEXT NOT NULL,
    scopes_json TEXT NOT NULL,
    default_submitted_by TEXT NOT NULL,
    resource TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    revoked_at INTEGER
  );

  CREATE TABLE IF NOT EXISTS access_tokens (
    id TEXT PRIMARY KEY,
    token_hash TEXT UNIQUE NOT NULL,
    label TEXT NOT NULL,
    scopes TEXT NOT NULL,
    default_submitted_by TEXT NOT NULL,
    resource TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    last_used_at INTEGER,
    revoked_at INTEGER
  );

  CREATE TABLE IF NOT EXISTS articles (
    id TEXT PRIMARY KEY,
    external_id TEXT UNIQUE,
    title TEXT NOT NULL,
    title_zh TEXT NOT NULL DEFAULT '',
    source_platform TEXT NOT NULL,
    source_author TEXT NOT NULL,
    source_url TEXT NOT NULL DEFAULT '',
    published_at TEXT NOT NULL,
    submitted_by TEXT NOT NULL,
    summary TEXT NOT NULL DEFAULT '',
    language TEXT NOT NULL DEFAULT 'en',
    cefr_level TEXT NOT NULL DEFAULT '',
    tags_json TEXT NOT NULL DEFAULT '[]',
    duration_sec INTEGER,
    audio_url TEXT NOT NULL DEFAULT '',
    audio_source TEXT NOT NULL DEFAULT '',
    paragraphs_json TEXT NOT NULL,
    word_count INTEGER NOT NULL DEFAULT 0,
    sentence_count INTEGER NOT NULL DEFAULT 0,
    read_progress REAL NOT NULL DEFAULT 0,
    last_paragraph_index INTEGER NOT NULL DEFAULT 0,
    is_archived INTEGER NOT NULL DEFAULT 0,
    is_starred INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_articles_updated ON articles(updated_at DESC);
  CREATE INDEX IF NOT EXISTS idx_articles_platform ON articles(source_platform, updated_at DESC);

  CREATE TABLE IF NOT EXISTS annotations (
    id TEXT PRIMARY KEY,
    article_id TEXT NOT NULL REFERENCES articles(id) ON DELETE CASCADE,
    scope_type TEXT NOT NULL,
    range_key TEXT NOT NULL,
    kind TEXT NOT NULL,
    engine_id TEXT NOT NULL,
    source_text TEXT NOT NULL,
    result_text TEXT NOT NULL,
    meta_json TEXT NOT NULL DEFAULT '{}',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    UNIQUE(article_id, scope_type, range_key, kind, engine_id)
  );
  CREATE INDEX IF NOT EXISTS idx_annotations_article ON annotations(article_id, updated_at DESC);

  CREATE TABLE IF NOT EXISTS vocab (
    id TEXT PRIMARY KEY,
    term TEXT NOT NULL,
    normalized_term TEXT UNIQUE NOT NULL,
    item_type TEXT NOT NULL DEFAULT 'word',
    phonetic TEXT NOT NULL DEFAULT '',
    meaning TEXT NOT NULL DEFAULT '',
    ai_note TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'new',
    context_sentence TEXT NOT NULL DEFAULT '',
    source_article_id TEXT,
    source_title TEXT NOT NULL DEFAULT '',
    source_platform TEXT NOT NULL DEFAULT '',
    source_author TEXT NOT NULL DEFAULT '',
    encounters_json TEXT NOT NULL DEFAULT '[]',
    review_count INTEGER NOT NULL DEFAULT 0,
    fsrs_state TEXT NOT NULL DEFAULT 'new',
    stability REAL NOT NULL DEFAULT 0,
    difficulty REAL NOT NULL DEFAULT 0,
    reps INTEGER NOT NULL DEFAULT 0,
    lapses INTEGER NOT NULL DEFAULT 0,
    due_at INTEGER NOT NULL DEFAULT 0,
    last_reviewed_at INTEGER,
    scheduled_days REAL NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_vocab_updated ON vocab(updated_at DESC);
  CREATE INDEX IF NOT EXISTS idx_vocab_status ON vocab(status, updated_at DESC);
`);

const DAY_MS = 86_400_000;
const ALLOWED_FSRS_STATES = new Set(['new', 'learning', 'review', 'relearning']);

function makeDeterministicEncounterId(articleId, sentence, paragraphIndex) {
  const norm = `${articleId || 'none'}|${Number.isInteger(paragraphIndex) ? paragraphIndex : -1}|${String(sentence || '').trim().toLowerCase()}`;
  return 'enc_' + createHash('sha256').update(norm).digest('hex').slice(0, 12);
}

function normalizeEncounterObject(raw, fallbackSeenAt = Date.now()) {
  if (!raw || typeof raw !== 'object') return null;
  const articleIdRaw = typeof raw.article_id === 'string' ? raw.article_id.trim().slice(0, 64) : '';
  const articleId = articleIdRaw || null;
  const articleTitle = typeof raw.article_title === 'string' ? raw.article_title.trim().slice(0, 240) : '';
  const sourcePlatform = typeof raw.source_platform === 'string' ? raw.source_platform.trim().slice(0, 32) : '';
  const sourceAuthor = typeof raw.source_author === 'string' ? raw.source_author.trim().slice(0, 120) : '';
  const sentence = typeof raw.sentence === 'string' ? raw.sentence.trim().slice(0, 2000) : '';
  if (!sentence && !articleTitle && !articleId) return null;
  const pParsed = parseOptionalFiniteNumber(raw.paragraph_index);
  const paragraphIndex = pParsed !== undefined && !Number.isNaN(pParsed) && Number.isInteger(pParsed) && pParsed >= 0
    ? pParsed
    : undefined;
  const seenParsed = parseOptionalFiniteNumber(raw.seen_at);
  const seenAt = seenParsed !== undefined && !Number.isNaN(seenParsed) && seenParsed > 0
    ? Math.round(seenParsed)
    : fallbackSeenAt;
  const rawId = typeof raw.id === 'string' ? raw.id.trim().slice(0, 64) : '';
  const id = rawId || makeDeterministicEncounterId(articleId, sentence, paragraphIndex);
  const out = {
    id,
    article_id: articleId,
    article_title: articleTitle,
    source_platform: sourcePlatform,
    source_author: sourceAuthor,
    sentence,
    seen_at: seenAt,
  };
  if (paragraphIndex !== undefined) out.paragraph_index = paragraphIndex;
  return out;
}

function encountersMatchSameContext(a, b) {
  const sA = String(a.sentence || '').trim().toLowerCase();
  const sB = String(b.sentence || '').trim().toLowerCase();
  if (!sA || !sB || sA !== sB) return false;
  const aidA = a.article_id || null;
  const aidB = b.article_id || null;
  if (aidA && aidB) return aidA === aidB;
  return true;
}

function mergeEncountersList(existingList, incomingList, maxCount = 30) {
  const result = [];
  for (const item of [...existingList, ...incomingList]) {
    if (!item) continue;
    const matchIdx = result.findIndex(r => encountersMatchSameContext(r, item));
    if (matchIdx >= 0) {
      const cur = result[matchIdx];
      if (cur.paragraph_index === undefined && item.paragraph_index !== undefined) {
        cur.paragraph_index = item.paragraph_index;
      }
      if (!cur.article_id && item.article_id) cur.article_id = item.article_id;
      if (!cur.article_title && item.article_title) cur.article_title = item.article_title;
      if (!cur.source_platform && item.source_platform) cur.source_platform = item.source_platform;
      if (!cur.source_author && item.source_author) cur.source_author = item.source_author;
    } else {
      result.push({ ...item });
    }
  }
  return result.length > maxCount ? result.slice(result.length - maxCount) : result;
}

function deriveVocabStatusFromFSRS(fsrsState, stability, scheduledDays) {
  if (fsrsState === 'new') return 'new';
  if (fsrsState === 'review' && (stability >= 21 || scheduledDays >= 21)) return 'mastered';
  return 'learning';
}

function migrateLegacyVocabFSRS({ status, reviewCount, createdAt, updatedAt }) {
  const anchor = updatedAt > 0 ? updatedAt : (createdAt > 0 ? createdAt : Date.now());
  const rev = Math.max(0, Number(reviewCount || 0));
  if (status === 'mastered') {
    const reps = Math.max(3, rev);
    const stability = Math.max(28, Math.min(180, reps * 8));
    return {
      fsrs_state: 'review',
      stability,
      difficulty: 4.2,
      reps,
      lapses: 0,
      scheduled_days: stability,
      due_at: anchor + Math.round(stability * DAY_MS),
      last_reviewed_at: anchor,
    };
  }
  if (status === 'learning') {
    const reps = Math.max(1, rev);
    const stability = Math.max(1, Math.min(14, reps * 2));
    return {
      fsrs_state: reps >= 2 ? 'review' : 'learning',
      stability,
      difficulty: 5.6,
      reps,
      lapses: 0,
      scheduled_days: stability,
      due_at: anchor + Math.round(stability * DAY_MS),
      last_reviewed_at: anchor,
    };
  }
  if (rev > 0) {
    const stability = Math.max(1, Math.min(7, rev));
    return {
      fsrs_state: 'learning',
      stability,
      difficulty: 6.2,
      reps: rev,
      lapses: 0,
      scheduled_days: stability,
      due_at: anchor + Math.round(stability * DAY_MS),
      last_reviewed_at: anchor,
    };
  }
  return {
    fsrs_state: 'new',
    stability: 0,
    difficulty: 0,
    reps: 0,
    lapses: 0,
    scheduled_days: 0,
    due_at: createdAt > 0 ? createdAt : anchor,
    last_reviewed_at: null,
  };
}

// Safe online schema migration for access_tokens (v0.2.0), vocab FSRS-5 fields (v0.4.0), and articles audio_source (v0.5.0)
{
  const articleCols = new Set(db.prepare('PRAGMA table_info(articles)').all().map(c => c.name));
  if (!articleCols.has('audio_revision')) {
    db.exec("ALTER TABLE articles ADD COLUMN audio_revision INTEGER NOT NULL DEFAULT 1");
  }
  if (!articleCols.has('audio_source')) {
    db.exec("ALTER TABLE articles ADD COLUMN audio_source TEXT NOT NULL DEFAULT ''");
    db.exec("UPDATE articles SET audio_source = 'external' WHERE audio_source = '' AND audio_url LIKE 'http%'");
  }

  const tokenCols = new Set(db.prepare('PRAGMA table_info(access_tokens)').all().map(c => c.name));
  if (!tokenCols.has('kind')) db.exec("ALTER TABLE access_tokens ADD COLUMN kind TEXT NOT NULL DEFAULT 'manual_agent'");
  if (!tokenCols.has('client_id')) db.exec('ALTER TABLE access_tokens ADD COLUMN client_id TEXT');
  if (!tokenCols.has('user_id')) db.exec('ALTER TABLE access_tokens ADD COLUMN user_id TEXT');
  if (!tokenCols.has('expires_at')) db.exec('ALTER TABLE access_tokens ADD COLUMN expires_at INTEGER');
  if (!tokenCols.has('resource')) db.exec("ALTER TABLE access_tokens ADD COLUMN resource TEXT NOT NULL DEFAULT ''");

  const rtCols = new Set(db.prepare('PRAGMA table_info(oauth_refresh_tokens)').all().map(c => c.name));
  if (!rtCols.has('resource')) db.exec("ALTER TABLE oauth_refresh_tokens ADD COLUMN resource TEXT NOT NULL DEFAULT ''");

  const vocabCols = new Set(db.prepare('PRAGMA table_info(vocab)').all().map(c => c.name));
  if (!vocabCols.has('encounters_json')) db.exec("ALTER TABLE vocab ADD COLUMN encounters_json TEXT NOT NULL DEFAULT '[]'");
  if (!vocabCols.has('fsrs_state')) db.exec("ALTER TABLE vocab ADD COLUMN fsrs_state TEXT NOT NULL DEFAULT 'new'");
  if (!vocabCols.has('stability')) db.exec('ALTER TABLE vocab ADD COLUMN stability REAL NOT NULL DEFAULT 0');
  if (!vocabCols.has('difficulty')) db.exec('ALTER TABLE vocab ADD COLUMN difficulty REAL NOT NULL DEFAULT 0');
  if (!vocabCols.has('reps')) db.exec('ALTER TABLE vocab ADD COLUMN reps INTEGER NOT NULL DEFAULT 0');
  if (!vocabCols.has('lapses')) db.exec('ALTER TABLE vocab ADD COLUMN lapses INTEGER NOT NULL DEFAULT 0');
  if (!vocabCols.has('due_at')) db.exec('ALTER TABLE vocab ADD COLUMN due_at INTEGER NOT NULL DEFAULT 0');
  if (!vocabCols.has('last_reviewed_at')) db.exec('ALTER TABLE vocab ADD COLUMN last_reviewed_at INTEGER');
  if (!vocabCols.has('scheduled_days')) db.exec('ALTER TABLE vocab ADD COLUMN scheduled_days REAL NOT NULL DEFAULT 0');
  db.exec('CREATE INDEX IF NOT EXISTS idx_vocab_due ON vocab(due_at ASC)');

  const legacyRows = db.prepare(`
    SELECT * FROM vocab
    WHERE encounters_json = '[]'
       OR due_at = 0
       OR (reps = 0 AND stability <= 0 AND (status != 'new' OR review_count > 0))
  `).all();
  if (legacyRows.length > 0) {
    const updateMigrated = db.prepare(`
      UPDATE vocab SET
        encounters_json = ?,
        fsrs_state = ?,
        stability = ?,
        difficulty = ?,
        reps = ?,
        lapses = ?,
        due_at = ?,
        last_reviewed_at = ?,
        scheduled_days = ?
      WHERE id = ?
    `);
    db.exec('BEGIN IMMEDIATE');
    try {
      for (const row of legacyRows) {
        let parsedEnc = [];
        try { parsedEnc = JSON.parse(row.encounters_json || '[]'); } catch { parsedEnc = []; }
        let normalizedEnc = Array.isArray(parsedEnc)
          ? parsedEnc.map(e => normalizeEncounterObject(e, row.created_at || row.updated_at)).filter(Boolean)
          : [];
        if (normalizedEnc.length === 0 && (row.context_sentence || row.source_article_id || row.source_title)) {
          const initial = normalizeEncounterObject({
            article_id: row.source_article_id,
            article_title: row.source_title,
            source_platform: row.source_platform,
            source_author: row.source_author,
            sentence: row.context_sentence,
            seen_at: row.created_at || row.updated_at || Date.now(),
          }, row.created_at || row.updated_at || Date.now());
          if (initial) normalizedEnc = [initial];
        }

        const needsFsrsBackfill = Number(row.reps || 0) === 0 && Number(row.stability || 0) <= 0;
        const mig = needsFsrsBackfill
          ? migrateLegacyVocabFSRS({
              status: row.status,
              reviewCount: row.review_count,
              createdAt: row.created_at,
              updatedAt: row.updated_at,
            })
          : {
              fsrs_state: ALLOWED_FSRS_STATES.has(row.fsrs_state) ? row.fsrs_state : 'new',
              stability: Number(row.stability || 0),
              difficulty: Number(row.difficulty || 0),
              reps: Number(row.reps || 0),
              lapses: Number(row.lapses || 0),
              scheduled_days: Number(row.scheduled_days || 0),
              due_at: Number(row.due_at || 0) > 0 ? Number(row.due_at) : (row.created_at || row.updated_at || Date.now()),
              last_reviewed_at: row.last_reviewed_at ?? null,
            };

        updateMigrated.run(
          JSON.stringify(normalizedEnc),
          mig.fsrs_state,
          mig.stability,
          mig.difficulty,
          mig.reps,
          mig.lapses,
          mig.due_at,
          mig.last_reviewed_at,
          mig.scheduled_days,
          row.id,
        );
      }
      db.exec('COMMIT');
    } catch (e) {
      try { db.exec('ROLLBACK'); } catch {}
      throw e;
    }
  }
}

db.exec(`
  CREATE INDEX IF NOT EXISTS idx_articles_list ON articles(is_archived, is_starred DESC, updated_at DESC, id DESC);
  CREATE INDEX IF NOT EXISTS idx_access_tokens_client ON access_tokens(client_id);
  CREATE INDEX IF NOT EXISTS idx_access_tokens_user ON access_tokens(user_id);
  CREATE INDEX IF NOT EXISTS idx_refresh_tokens_access ON oauth_refresh_tokens(access_token_id);
  CREATE INDEX IF NOT EXISTS idx_refresh_tokens_client ON oauth_refresh_tokens(client_id);
  CREATE INDEX IF NOT EXISTS idx_oauth_codes_client ON oauth_codes(client_id);
  CREATE INDEX IF NOT EXISTS idx_oauth_codes_exp ON oauth_codes(expires_at);
`);
protectDatabaseFiles();

const ARTICLE_SUMMARY_COLS = [
  'id',
  'external_id',
  'title',
  'title_zh',
  'source_platform',
  'source_author',
  'source_url',
  'published_at',
  'submitted_by',
  'summary',
  'language',
  'cefr_level',
  'tags_json',
  'duration_sec',
  'audio_url',
  'audio_revision',
  'audio_source',
  'word_count',
  'sentence_count',
  'read_progress',
  'last_paragraph_index',
  'is_archived',
  'is_starred',
  'created_at',
  'updated_at',
].join(', ');

const stmtCache = new Map();
const MAX_STMT_CACHE_SIZE = 256;
function stmt(sql) {
  let prepared = stmtCache.get(sql);
  if (!prepared) {
    if (stmtCache.size >= MAX_STMT_CACHE_SIZE) {
      stmtCache.clear();
    }
    prepared = db.prepare(sql);
    stmtCache.set(sql, prepared);
  }
  return prepared;
}
const sha256 = value => createHash('sha256').update(value).digest('hex');
const sha256Base64Url = value => createHash('sha256').update(value).digest('base64url');
const randomToken = (prefixStr, byteLen = 32) => `${prefixStr}${randomBytes(byteLen).toString('base64url')}`;

function getOrCreateCsrfSecret() {
  const row = stmt('SELECT value FROM server_meta WHERE key = ?').get('csrf_secret');
  if (row?.value) return row.value;
  const secret = randomBytes(32).toString('hex');
  stmt('INSERT OR REPLACE INTO server_meta (key, value) VALUES (?, ?)').run('csrf_secret', secret);
  return secret;
}
const CSRF_SECRET = getOrCreateCsrfSecret();

function mintAnonCsrf() {
  const ts = String(Date.now());
  const nonce = randomBytes(12).toString('base64url');
  const sig = createHmac('sha256', CSRF_SECRET).update(`${ts}.${nonce}`).digest('base64url');
  return `${ts}.${nonce}.${sig}`;
}

function verifyAnonCsrf(token) {
  const parts = String(token || '').split('.');
  if (parts.length !== 3) return false;
  const [ts, nonce, sig] = parts;
  const tsNum = Number(ts);
  if (!Number.isFinite(tsNum) || Date.now() - tsNum > CSRF_ANON_TTL_MS || Date.now() + 60_000 < tsNum) return false;
  const expected = createHmac('sha256', CSRF_SECRET).update(`${ts}.${nonce}`).digest('base64url');
  const a = Buffer.from(sig);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

function scryptAsync(password, salt, keylen) {
  return new Promise((resolvePromise, rejectPromise) => {
    scryptCb(password, salt, keylen, (err, derivedKey) => {
      if (err) rejectPromise(err);
      else resolvePromise(derivedKey);
    });
  });
}

const DUMMY_PASSWORD_HASH = (() => {
  const dummySalt = randomBytes(16).toString('hex');
  const dummyDerived = scryptSync(randomBytes(32), dummySalt, 64).toString('hex');
  return `scrypt$${dummySalt}$${dummyDerived}`;
})();

async function hashPassword(password) {
  const salt = randomBytes(16).toString('hex');
  const derived = (await scryptAsync(password, salt, 64)).toString('hex');
  return `scrypt$${salt}$${derived}`;
}

async function verifyPassword(password, stored) {
  const parts = String(stored || '').split('$');
  if (parts.length !== 3 || parts[0] !== 'scrypt' || !/^[0-9a-f]{128}$/i.test(parts[2])) return false;
  const [, salt, hex] = parts;
  const derived = await scryptAsync(password, salt, 64);
  const target = Buffer.from(hex, 'hex');
  return derived.length === target.length && timingSafeEqual(derived, target);
}

function normalizeUsername(raw) {
  return String(raw || '').trim();
}

function validateCredentials(username, password) {
  if (!/^[A-Za-z0-9_.-]{2,32}$/.test(username)) {
    return '用户名需为 2–32 位字母、数字或 _ . -';
  }
  if (typeof password !== 'string' || password.length < 8 || password.length > 128) {
    return '密码长度需为 8–128 位';
  }
  return null;
}

function isOwnerInitialized() {
  const row = stmt('SELECT COUNT(*) AS cnt FROM users').get();
  return Number(row?.cnt || 0) > 0;
}

const MAX_PASSWORD_RESET_ATTEMPTS = 5;

function clearArmedPasswordReset() {
  stmt(`
    DELETE FROM server_meta
    WHERE key IN (
      'owner_password_reset_expires_at',
      'owner_password_reset_token_hash',
      'owner_password_reset_attempts',
      'owner_password_reset_keep_manual_tokens'
    )
  `).run();
}

function isOwnerPasswordResetArmed() {
  if (!isOwnerInitialized()) {
    clearArmedPasswordReset();
    return false;
  }
  const expRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_expires_at'").get();
  const hashRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_token_hash'").get();
  const attRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_attempts'").get();
  if (!expRow || !hashRow) {
    if (expRow || hashRow || attRow) clearArmedPasswordReset();
    return false;
  }
  const exp = Number(expRow.value || 0);
  const attempts = Number(attRow?.value || 0);
  if (!Number.isFinite(exp) || exp <= Date.now() || !/^[0-9a-f]{64}$/.test(String(hashRow.value || '')) || attempts >= MAX_PASSWORD_RESET_ATTEMPTS) {
    clearArmedPasswordReset();
    return false;
  }
  return true;
}

async function resetArmedOwnerPassword(username, newPassword, providedResetToken, ip) {
  if (isAuthAttemptRateLimited(ip, 8)) {
    throw httpError(429, '尝试次数过多，请 10 分钟后再试');
  }
  const err = validateCredentials(username, newPassword);
  if (err) throw httpError(400, err);
  const cleanResetToken = String(providedResetToken || '').trim();
  const candHashBuf = Buffer.from(sha256(cleanResetToken || '__missing_reset_token__'), 'hex');
  const pwHash = await hashPassword(newPassword);
  const now = Date.now();

  const txOutcome = withImmediateTx(db, () => {
    if (!isOwnerInitialized()) {
      clearArmedPasswordReset();
      return { ok: false, recordFail: false, error: httpError(400, '尚未创建主账号，请先完成初始安装') };
    }
    const expRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_expires_at'").get();
    const hashRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_token_hash'").get();
    const attRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_attempts'").get();
    const keepManualRow = stmt("SELECT value FROM server_meta WHERE key = 'owner_password_reset_keep_manual_tokens'").get();
    const exp = Number(expRow?.value || 0);
    const storedHex = String(hashRow?.value || '');
    const attempts = Number(attRow?.value || 0);
    const preserveManualTokens = String(keepManualRow?.value || '0') === '1';
    if (!Number.isFinite(exp) || exp <= now || !/^[0-9a-f]{64}$/.test(storedHex) || attempts >= MAX_PASSWORD_RESET_ATTEMPTS) {
      clearArmedPasswordReset();
      return { ok: false, recordFail: false, error: httpError(403, '单次密码重设窗口已过期或已使用，请重新执行 arm-reset') };
    }

    const storedBuf = Buffer.from(storedHex, 'hex');
    const tokenValid = cleanResetToken.length > 0 && cleanResetToken.length <= 200
      && candHashBuf.length === storedBuf.length
      && timingSafeEqual(candHashBuf, storedBuf);
    const user = stmt('SELECT id, username FROM users WHERE LOWER(username) = LOWER(?)').get(username);

    if (!tokenValid || !user) {
      const nextAttempts = attempts + 1;
      if (nextAttempts >= MAX_PASSWORD_RESET_ATTEMPTS) {
        clearArmedPasswordReset();
      } else {
        stmt(`
          INSERT INTO server_meta (key, value) VALUES ('owner_password_reset_attempts', ?)
          ON CONFLICT(key) DO UPDATE SET value = excluded.value
        `).run(String(nextAttempts));
      }
      return { ok: false, recordFail: true, error: httpError(403, '一次性重设凭证无效或主账号用户名不匹配') };
    }

    const consumed = stmt("DELETE FROM server_meta WHERE key = 'owner_password_reset_token_hash' AND value = ?").run(storedHex);
    clearArmedPasswordReset();
    if (consumed.changes !== 1) {
      throw httpError(403, '单次密码重设凭证已被消费');
    }

    stmt('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?').run(pwHash, now, user.id);
    stmt('DELETE FROM web_sessions').run();
    stmt('DELETE FROM oauth_codes WHERE used_at IS NULL').run();
    stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE revoked_at IS NULL').run(now);
    if (preserveManualTokens) {
      stmt(`
        UPDATE access_tokens
        SET revoked_at = ?
        WHERE kind IN ('app_session', 'oauth_agent') AND revoked_at IS NULL
      `).run(now);
    } else {
      stmt('UPDATE access_tokens SET revoked_at = ? WHERE revoked_at IS NULL').run(now);
    }
    return { ok: true, id: user.id, username: user.username, manualTokensPreserved: preserveManualTokens };
  });

  if (!txOutcome.ok) {
    if (txOutcome.recordFail) recordAuthFailure(ip);
    throw txOutcome.error;
  }
  return txOutcome;
}

function isPrivateOrLoopbackIp(rawIp) {
  const clean = String(rawIp || '').trim().replace(/^::ffff:/i, '').split('%')[0];
  const fam = isIP(clean);
  if (fam === 4) {
    const parts = clean.split('.').map(Number);
    if (parts.length !== 4 || parts.some(n => !Number.isInteger(n) || n < 0 || n > 255)) return false;
    const [a, b] = parts;
    return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
  }
  if (fam === 6) {
    const lower = clean.toLowerCase();
    return lower === '::1' || lower.startsWith('fc') || lower.startsWith('fd') || lower.startsWith('fe8') || lower.startsWith('fe9') || lower.startsWith('fea') || lower.startsWith('feb');
  }
  return false;
}

function isLoopbackSocketAddress(rawIp) {
  const clean = String(rawIp || '').trim().replace(/^::ffff:/i, '').split('%')[0];
  if (clean === '::1') return true;
  if (isIP(clean) === 4) {
    return clean.startsWith('127.');
  }
  return false;
}

function ipToBigInt(rawIp) {
  const clean = String(rawIp || '').trim().replace(/^::ffff:/i, '').split('%')[0];
  const fam = isIP(clean);
  if (fam === 4) {
    const parts = clean.split('.').map(Number);
    if (parts.length !== 4 || parts.some(n => !Number.isInteger(n) || n < 0 || n > 255)) return null;
    return {
      family: 4,
      bits: 32n,
      value: (BigInt(parts[0]) << 24n) | (BigInt(parts[1]) << 16n) | (BigInt(parts[2]) << 8n) | BigInt(parts[3]),
    };
  }
  if (fam === 6) {
    let ip = clean.toLowerCase();
    const lastColon = ip.lastIndexOf(':');
    if (lastColon >= 0 && ip.slice(lastColon + 1).includes('.')) {
      const v4 = ipToBigInt(ip.slice(lastColon + 1));
      if (!v4 || v4.family !== 4) return null;
      const hi = Number((v4.value >> 16n) & 0xffffn).toString(16);
      const lo = Number(v4.value & 0xffffn).toString(16);
      ip = `${ip.slice(0, lastColon)}:${hi}:${lo}`;
    }
    const halves = ip.split('::');
    if (halves.length > 2) return null;
    const left = halves[0] ? halves[0].split(':') : [];
    const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
    const missing = 8 - (left.length + right.length);
    if ((halves.length === 1 && missing !== 0) || (halves.length === 2 && missing < 1)) return null;
    const groups = [...left, ...Array(Math.max(0, missing)).fill('0'), ...right];
    if (groups.length !== 8) return null;
    let acc = 0n;
    for (const g of groups) {
      if (!/^[0-9a-f]{1,4}$/.test(g)) return null;
      acc = (acc << 16n) | BigInt(parseInt(g, 16));
    }
    return { family: 6, bits: 128n, value: acc };
  }
  return null;
}

function buildTrustedProxyMatchers(entries) {
  const matchers = [];
  for (const entry of entries) {
    const slashIdx = entry.indexOf('/');
    if (slashIdx < 0) {
      const parsed = ipToBigInt(entry);
      if (!parsed) {
        throw new Error(`Invalid READ_TRUSTED_PROXIES entry: "${entry}"`);
      }
      matchers.push({ family: parsed.family, prefix: parsed.bits, network: parsed.value, mask: (1n << parsed.bits) - 1n });
      continue;
    }
    const addrPart = entry.slice(0, slashIdx).trim();
    const prefixPart = entry.slice(slashIdx + 1).trim();
    const parsed = ipToBigInt(addrPart);
    const maxBits = parsed ? Number(parsed.bits) : -1;
    const prefixNum = /^\d{1,3}$/.test(prefixPart) ? Number(prefixPart) : NaN;
    if (!parsed || !Number.isInteger(prefixNum) || prefixNum < 0 || prefixNum > maxBits) {
      throw new Error(`Invalid READ_TRUSTED_PROXIES CIDR: "${entry}"`);
    }
    const shift = parsed.bits - BigInt(prefixNum);
    const mask = prefixNum === 0 ? 0n : (((1n << BigInt(prefixNum)) - 1n) << shift);
    matchers.push({ family: parsed.family, prefix: BigInt(prefixNum), network: parsed.value & mask, mask });
  }
  return matchers;
}

const trustedProxyMatchers = buildTrustedProxyMatchers(rawTrustedProxies);

function isTrustedProxyPeer(rawIp) {
  const clean = String(rawIp || '').trim().replace(/^::ffff:/i, '').split('%')[0];
  if (!clean) return false;
  if (trustedProxyMatchers.length > 0) {
    const parsed = ipToBigInt(clean);
    if (!parsed) return false;
    return trustedProxyMatchers.some(m => m.family === parsed.family && (parsed.value & m.mask) === m.network);
  }
  return isPrivateOrLoopbackIp(clean);
}

function shouldTrustProxyHeaders(req) {
  return trustProxy && isTrustedProxyPeer(req.socket?.remoteAddress);
}

function isLoopbackHostHeader(rawHostHeader) {
  const trimmed = String(rawHostHeader || '').trim();
  if (!trimmed) return false;
  try {
    const u = new URL(`http://${trimmed}`);
    return isLoopbackHostname(u.hostname);
  } catch {
    return false;
  }
}

function hasForwardingHeaders(req) {
  return Boolean(
    req.headers['x-forwarded-for']
      || req.headers['x-forwarded-host']
      || req.headers['x-forwarded-proto']
      || req.headers.forwarded
      || req.headers['cf-connecting-ip']
      || req.headers['x-real-ip'],
  );
}

function isDirectLocalLoopbackRequest(req) {
  if (!isLoopbackHostname(host)) return false;
  if (trustProxy) return false;
  if (configuredPublicOrigin) {
    try {
      if (!isLoopbackHostname(new URL(configuredPublicOrigin).hostname)) return false;
    } catch {
      return false;
    }
  }
  if (!isLoopbackSocketAddress(req.socket?.remoteAddress)) return false;
  if (!isLoopbackHostHeader(req.headers.host)) return false;
  if (hasForwardingHeaders(req)) return false;
  return true;
}

function isSetupTokenRequiredFor(req) {
  if (isOwnerInitialized()) return false;
  if (setupToken) return true;
  return !isDirectLocalLoopbackRequest(req);
}

async function registerOwnerUser(username, password, providedSetupToken = '', ip = 'unknown', requireSetupToken = true) {
  if (isAuthAttemptRateLimited(ip, 12)) {
    throw httpError(429, '尝试次数过多，请 10 分钟后再试');
  }
  const cleanProvided = String(providedSetupToken || '').trim();
  const mustVerifySetupToken = Boolean(setupToken) || Boolean(requireSetupToken) || cleanProvided.length > 0;
  if (mustVerifySetupToken) {
    const expectedHex = setupToken
      ? sha256(setupToken)
      : String(stmt("SELECT value FROM server_meta WHERE key = 'owner_setup_token_hash'").get()?.value || '');
    const candBuf = Buffer.from(sha256(cleanProvided || '__missing_setup_token__'), 'hex');
    const expBuf = /^[0-9a-f]{64}$/.test(expectedHex) ? Buffer.from(expectedHex, 'hex') : null;
    if (!cleanProvided || !expBuf || candBuf.length !== expBuf.length || !timingSafeEqual(candBuf, expBuf)) {
      recordAuthFailure(ip);
      throw httpError(403, '需要正确的初始安装口令（Setup Token），请查看服务端启动日志或 READ_SETUP_TOKEN');
    }
  }
  const err = validateCredentials(username, password);
  if (err) throw httpError(400, err);
  const now = Date.now();
  const id = randomUUID();
  const pwHash = await hashPassword(password);
  withImmediateTx(db, () => {
    const cnt = Number(stmt('SELECT COUNT(*) AS cnt FROM users').get()?.cnt || 0);
    if (cnt > 0) {
      throw httpError(403, '主账号已存在（单人私有模式），请直接登录');
    }
    stmt('INSERT INTO users (id, username, password_hash, created_at, updated_at) VALUES (?, ?, ?, ?, ?)').run(
      id, username, pwHash, now, now,
    );
    stmt("DELETE FROM server_meta WHERE key = 'owner_setup_token_hash'").run();
  });
  return { id, username };
}

async function authenticateOwnerUser(username, password, ip) {
  if (isAuthAttemptRateLimited(ip, 15)) {
    throw httpError(429, '登录失败次数过多，请 10 分钟后再试');
  }
  const user = stmt('SELECT id, username, password_hash FROM users WHERE LOWER(username) = LOWER(?)').get(username);
  const passwordOk = await verifyPassword(password, user ? user.password_hash : DUMMY_PASSWORD_HASH);
  if (!user || !passwordOk) {
    recordAuthFailure(ip);
    throw httpError(401, '用户名或密码错误');
  }
  return { id: user.id, username: user.username };
}

function issueAccessToken({ kind, label, scopes, defaultSubmittedBy, clientId = null, userId = null, ttlMs = null, resource = '' }) {
  const raw = randomToken(kind === 'app_session' ? 'ars_' : (kind === 'oauth_agent' ? 'aro_' : 'ark_'), 32);
  const id = randomUUID();
  const now = Date.now();
  const expiresAt = ttlMs ? now + ttlMs : null;
  stmt(`
    INSERT INTO access_tokens (id, token_hash, label, scopes, default_submitted_by, created_at, kind, client_id, user_id, expires_at, resource)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `).run(id, sha256(raw), label, JSON.stringify(scopes), defaultSubmittedBy, now, kind, clientId, userId, expiresAt, String(resource || ''));
  return { id, raw, expiresAt };
}

function createWebSession(userId) {
  const raw = randomToken('arw_', 32);
  const csrfToken = randomBytes(24).toString('base64url');
  const id = randomUUID();
  const now = Date.now();
  const expiresAt = now + WEB_SESSION_TTL_MS;
  stmt('DELETE FROM web_sessions WHERE expires_at < ?').run(now);
  stmt('INSERT INTO web_sessions (id, token_hash, user_id, csrf_token, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)').run(
    id, sha256(raw), userId, csrfToken, now, expiresAt,
  );
  return { id, raw, csrfToken, expiresAt };
}

function parseCookies(req) {
  const out = {};
  const header = String(req.headers.cookie || '');
  for (const part of header.split(';')) {
    const idx = part.indexOf('=');
    if (idx <= 0) continue;
    const k = part.slice(0, idx).trim();
    const v = part.slice(idx + 1).trim();
    if (!k) continue;
    try {
      out[k] = decodeURIComponent(v);
    } catch {
      out[k] = v;
    }
  }
  return out;
}

function getWebSession(req) {
  const cookies = parseCookies(req);
  const raw = cookies.anyread_web_session;
  if (!raw || raw.length < 16) return null;
  const row = stmt(`
    SELECT ws.id, ws.user_id, ws.csrf_token, ws.expires_at, u.username
    FROM web_sessions ws
    JOIN users u ON u.id = ws.user_id
    WHERE ws.token_hash = ?
  `).get(sha256(raw));
  if (!row || row.expires_at < Date.now()) return null;
  return {
    id: row.id,
    userId: row.user_id,
    username: row.username,
    csrfToken: row.csrf_token,
  };
}

function buildSessionCookie(raw, origin, clear = false) {
  const secure = origin.startsWith('https://') ? '; Secure' : '';
  if (clear) {
    return `anyread_web_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0${secure}`;
  }
  return `anyread_web_session=${encodeURIComponent(raw)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${Math.floor(WEB_SESSION_TTL_MS / 1000)}${secure}`;
}

const SAFE_ORIGIN_HOST_RE = /^(?:\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]{1,253})(?::\d{1,5})?$/;

function publicOriginFor(req) {
  if (configuredPublicOrigin) return configuredPublicOrigin;
  const trusted = shouldTrustProxyHeaders(req);
  const localPort = req.socket?.localPort || port;
  const boundHostFallback = host === '0.0.0.0' || host === '::'
    ? (() => {
        const sockLocal = String(req.socket?.localAddress || '').trim().replace(/^::ffff:/i, '').split('%')[0];
        if (sockLocal && isIP(sockLocal) === 4 && isPrivateOrLoopbackIp(sockLocal)) return sockLocal;
        if (sockLocal === '::1') return '[::1]';
        return '127.0.0.1';
      })()
    : (isIP(host) === 6 && !host.startsWith('[') ? `[${host}]` : host);
  const fallbackHost = `${boundHostFallback}:${localPort}`;

  if (trusted) {
    const rawProto = String(req.headers['x-forwarded-proto'] || '').split(',')[0].trim().toLowerCase();
    const proto = rawProto === 'https' ? 'https' : 'http';
    const candidateHost =
      String(req.headers['x-forwarded-host'] || '').split(',')[0].trim() || String(req.headers.host || '').trim();
    if (SAFE_ORIGIN_HOST_RE.test(candidateHost)) {
      try {
        const parsed = new URL(`${proto}://${candidateHost}`);
        if (parsed.host.toLowerCase() === candidateHost.toLowerCase()) {
          return parsed.origin;
        }
      } catch {}
    }
    return `${proto}://${fallbackHost}`;
  }

  // When !trusted and READ_PUBLIC_ORIGIN is unset: reflect ONLY loopback (or private LAN if bound non-loopback)
  // matching the server's actual listening port, defeating Host-header poisoning.
  const rawHost = String(req.headers.host || '').trim();
  if (SAFE_ORIGIN_HOST_RE.test(rawHost)) {
    try {
      const parsed = new URL(`http://${rawHost}`);
      const effectivePort = parsed.port ? Number(parsed.port) : 80;
      const hostAllowed = isLoopbackHostname(host)
        ? isLoopbackHostname(parsed.hostname)
        : isAllowedPlaintextHttpHost(parsed.hostname);
      if (hostAllowed && effectivePort === localPort && parsed.host.toLowerCase() === rawHost.toLowerCase()) {
        return parsed.origin;
      }
    } catch {}
  }
  return `http://${fallbackHost}`;
}

// Optional env bootstrap tokens (format: label|scopes|default_submitted_by|raw_token;...)
function bootstrapTokensFromEnv() {
  const raw = (process.env.READ_BOOTSTRAP_TOKENS || '').trim();
  if (!raw) return;
  const now = Date.now();
  for (const part of raw.split(';')) {
    const trimmed = part.trim();
    if (!trimmed) continue;
    const pieces = trimmed.split('|');
    if (pieces.length < 4) continue;
    const label = pieces[0].trim();
    const scopes = pieces[1].split(',').map(s => s.trim()).filter(Boolean);
    const submitter = pieces[2].trim() || label;
    const token = pieces.slice(3).join('|').trim();
    if (!label || !token || token.length < 16 || scopes.length === 0) continue;
    const tokenHash = sha256(token);
    const existing = stmt('SELECT id FROM access_tokens WHERE token_hash = ?').get(tokenHash);
    if (!existing) {
      stmt(`
        INSERT INTO access_tokens (id, token_hash, label, scopes, default_submitted_by, created_at, kind)
        VALUES (?, ?, ?, ?, ?, ?, 'manual_agent')
      `).run(randomUUID(), tokenHash, label, JSON.stringify(scopes), submitter, now);
    }
  }
}

function seedDemoArticlesIfEmpty() {
  if (!seedDemo) return;
  const row = stmt('SELECT COUNT(*) AS cnt FROM articles').get();
  if (row && Number(row.cnt) > 0) return;

  const demos = [
    {
      external_id: 'demo:ai-delete-slop-2026',
      title: 'How High-Agency People Use AI to Delete Slop',
      title_zh: '高能动性的人如何用 AI 删除信息垃圾',
      source_platform: 'youtube',
      source_author: 'Tech Essays',
      source_url: 'https://example.com/videos/high-agency-ai',
      published_at: '2026-11-02',
      submitted_by: 'claude',
      summary: '拆解为什么真正会用 AI 的人不是用它制造内容垃圾，而是反过来过滤噪音、定制极简个人软件。',
      cefr_level: 'B2',
      tags: ['ai', 'productivity', 'spoken-english'],
      duration_sec: 742,
      paragraphs: [
        {
          zh: '大家都在抱怨 AI 在互联网上制造垃圾，但实际上，最高能动性的一群人正在用 AI 删除生活里的垃圾。',
          sentences: [
            {
              text: 'Everyone complains that AI is flooding the internet with slop, yet high-agency people are quietly doing the exact opposite.',
              zh: '大家都在抱怨 AI 正让互联网充斥着垃圾内容，但高能动性的人却在悄悄做着完全相反的事。',
              phrases: [
                { text: 'high-agency', zh: '高能动性的；主动掌控局面的', note: '硅谷科技圈高频赞誉词' },
                { text: 'the exact opposite', zh: '截然相反的事', note: '口语强调对比时常用' },
              ],
            },
            {
              text: 'At the end of the day, they use AI to delete bloat, strip away ads, and keep only the tiny slice of features they actually care about.',
              zh: '归根结底，他们用 AI 删掉臃肿功能、剥离广告，只保留自己真正关心的那一小块核心体验。',
              phrases: [
                { text: 'At the end of the day', zh: '归根结底；说到底', note: '极高频口语总结过渡词' },
                { text: 'strip away', zh: '剥离；去除', note: '去掉多余装饰或繁杂功能' },
              ],
            },
          ],
        },
        {
          zh: '想想看，你每天打开的那些订阅软件里，真正高频用到的功能可能只占 5%，却要为剩下 95% 的噪音买单。',
          sentences: [
            {
              text: 'Think about it: you probably rely on less than five percent of the tools packed into a bloated subscription app.',
              zh: '想想看：一款臃肿的订阅 App 里塞满的功能，你真正依赖的可能不到 5%。',
              phrases: [
                { text: 'rely on', zh: '依赖；依靠', note: '常见动词短语' },
                { text: 'packed into', zh: '塞进；集成在……里面', note: '形容软件堆砌过多功能' },
              ],
            },
            {
              text: 'Once you figure out how to build tiny personal tools over a weekend, it becomes a total game changer.',
              zh: '一旦你摸清了怎么在周末随手做出极简私人工具，整个体验就会彻底改变。',
              phrases: [
                { text: 'figure out', zh: '弄明白；搞清楚', note: '英语口语最高频短语之一' },
                { text: 'game changer', zh: '改变局面的关键；颠覆性突破', note: '科技与商业评论常用表达' },
              ],
            },
          ],
        },
      ],
    },
    {
      external_id: 'demo:douyin-english-commute-2026',
      title: 'Why Most People Never Actually Finish Learning English',
      title_zh: '为什么大多数人学英语总半途而废',
      source_platform: 'douyin',
      source_author: 'Alex Talks Tech',
      source_url: 'https://example.com/clips/english-input',
      published_at: '2026-11-26',
      submitted_by: 'claude',
      summary: '一条简短地道的抖音英文口语切片：对比死背单词表与在真实兴趣语境下反复复现的区别。',
      cefr_level: 'B1',
      tags: ['douyin', 'english-learning', 'habits'],
      duration_sec: 165,
      paragraphs: [
        {
          zh: '老实说，大部分人放弃学英语并不是因为不够聪明，而是因为孤立背单词表实在太枯燥了。',
          sentences: [
            {
              text: 'To be honest, most learners do not give up because English is impossible; they burn out because memorizing isolated word lists feels meaningless.',
              zh: '老实说，大多数学习者放弃并不是因为英语学不会，而是因为死记孤立的单词表毫无意义，让人筋疲力尽。',
              phrases: [
                { text: 'To be honest', zh: '老实说；说实话', note: '短视频开场常用语' },
                { text: 'give up', zh: '放弃', note: '基础高频动词短语' },
                { text: 'burn out', zh: '精疲力竭；失去热情', note: '指长期耗尽精力' },
              ],
            },
            {
              text: 'It all boils down to one simple rule of thumb: read and listen to videos you would watch anyway in your native language.',
              zh: '一切归根结底就一条简单的经验法则：去读、去听那些就算用母语你本来也会刷的视频。',
              phrases: [
                { text: 'boils down to', zh: '归结为；核心在于', note: '原形 boil down to' },
                { text: 'rule of thumb', zh: '经验法则；实用准则', note: '地道习惯表达' },
              ],
            },
          ],
        },
        {
          zh: '当你在一个真正关心的视频里连续三次遇见同一个短语，根本不需要刻意背诵，它自然就长进脑子里了。',
          sentences: [
            {
              text: 'When the same phrase shows up three times across clips you genuinely enjoy, it sticks without forcing yourself to cram.',
              zh: '当同一个短语在你真心喜欢的视频切片里反复出现三次，你根本不用逼自己硬背，它自然就刻在脑子里了。',
              phrases: [
                { text: 'shows up', zh: '出现；露面', note: '比 appear 更口语自然' },
                { text: 'stick', zh: '（记忆）牢牢记住', note: '不及物动词用法' },
              ],
            },
            {
              text: 'Take every overnight fluency hack with a grain of salt, and keep in mind that small daily frictionless sessions pay off in the long run.',
              zh: '对那些号称一夜流利的速成套路要半信半疑，记住：每天轻松无摩擦的小段输入，从长远来看才会真正给你回报。',
              phrases: [
                { text: 'with a grain of salt', zh: '半信半疑；持保留态度', note: '常与 take 搭配' },
                { text: 'keep in mind', zh: '牢记；记住', note: '高频提醒短语' },
                { text: 'pay off', zh: '得到回报；奏效', note: '努力最终见效' },
                { text: 'in the long run', zh: '从长远来看', note: '经典时间状语短语' },
              ],
            },
          ],
        },
      ],
    },
  ];

  const now = Date.now();
  for (let i = 0; i < demos.length; i++) {
    const checked = validateAndNormalizeArticle(demos[i]);
    if (!checked.ok) continue;
    const a = checked.article;
    stmt(`
      INSERT INTO articles (
        id, external_id, title, title_zh, source_platform, source_author, source_url,
        published_at, submitted_by, summary, language, cefr_level, tags_json,
        duration_sec, audio_url, paragraphs_json, word_count, sentence_count,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      randomUUID(), a.external_id, a.title, a.title_zh, a.source_platform, a.source_author, a.source_url,
      a.published_at, a.submitted_by, a.summary, a.language, a.cefr_level, JSON.stringify(a.tags),
      a.duration_sec, a.audio_url, JSON.stringify(a.paragraphs), a.word_count, a.sentence_count,
      now - (demos.length - i) * 60_000, now - (demos.length - i) * 60_000,
    );
  }
}

let startupBootstrapSetupToken = '';
function prepareRuntimeSetupTokenIfNeeded() {
  if (isOwnerInitialized()) {
    stmt("DELETE FROM server_meta WHERE key = 'owner_setup_token_hash'").run();
    return;
  }
  clearArmedPasswordReset();
  if (setupToken) return;
  const generated = randomToken('arsetup_', 32);
  stmt(`
    INSERT INTO server_meta (key, value) VALUES ('owner_setup_token_hash', ?)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value
  `).run(sha256(generated));
  startupBootstrapSetupToken = generated;
}

bootstrapTokensFromEnv();
seedDemoArticlesIfEmpty();
prepareRuntimeSetupTokenIfNeeded();

// --- Rate limiters & global failed-auth circuit breaker ---
const AUTH_FAIL_WINDOW_MS = 10 * 60_000;
const DCR_WINDOW_MS = 60 * 60_000;
const GLOBAL_AUTH_FAIL_WINDOW_MS = 60_000;
const GLOBAL_AUTH_FAIL_LIMIT = Math.max(10, Math.trunc(Number(process.env.READ_GLOBAL_AUTH_FAIL_LIMIT) || 200));

const authFailBuckets = new Map();
const dcrBuckets = new Map();
let globalAuthFailState = { count: 0, windowStart: 0 };

function sweepExpiredBuckets(map, windowMs, now = Date.now()) {
  for (const [k, v] of map.entries()) {
    if (now - v.windowStart > windowMs) {
      map.delete(k);
    }
  }
}

function normalizeRateLimitIp(rawIp) {
  const parsed = ipToBigInt(rawIp);
  if (!parsed) return 'unknown';
  if (parsed.family === 6) {
    const prefix64 = parsed.value >> 64n;
    const g0 = Number((prefix64 >> 48n) & 0xffffn).toString(16);
    const g1 = Number((prefix64 >> 32n) & 0xffffn).toString(16);
    const g2 = Number((prefix64 >> 16n) & 0xffffn).toString(16);
    const g3 = Number(prefix64 & 0xffffn).toString(16);
    return `${g0}:${g1}:${g2}:${g3}::/64`;
  }
  if (parsed.family === 4) {
    const v = parsed.value;
    return `${Number((v >> 24n) & 0xffn)}.${Number((v >> 16n) & 0xffn)}.${Number((v >> 8n) & 0xffn)}.${Number(v & 0xffn)}`;
  }
  return 'unknown';
}

function clientIp(req) {
  if (shouldTrustProxyHeaders(req)) {
    const xff = String(req.headers['x-forwarded-for'] || '');
    const hops = xff
      .split(',')
      .map(s => s.trim().replace(/^::ffff:/i, '').split('%')[0])
      .filter(s => isIP(s) !== 0);
    if (hops.length > 0) {
      for (let i = hops.length - 1; i >= 0; i--) {
        if (!isTrustedProxyPeer(hops[i])) {
          return normalizeRateLimitIp(hops[i]);
        }
      }
      return normalizeRateLimitIp(hops[0]);
    }
  }
  return normalizeRateLimitIp(req.socket?.remoteAddress);
}

function isGlobalAuthCircuitOpen(now = Date.now()) {
  if (now - globalAuthFailState.windowStart > GLOBAL_AUTH_FAIL_WINDOW_MS) {
    globalAuthFailState = { count: 0, windowStart: now };
    return false;
  }
  return globalAuthFailState.count >= GLOBAL_AUTH_FAIL_LIMIT;
}

function isRateLimited(ip, limit = 30) {
  const now = Date.now();
  const entry = authFailBuckets.get(ip);
  if (!entry) return false;
  if (now - entry.windowStart > AUTH_FAIL_WINDOW_MS) {
    authFailBuckets.delete(ip);
    return false;
  }
  return entry.count >= limit;
}

function isAuthAttemptRateLimited(ip, limit = 15) {
  return isRateLimited(ip, limit) || isGlobalAuthCircuitOpen();
}

function recordAuthFailure(ip) {
  const now = Date.now();
  if (now - globalAuthFailState.windowStart > GLOBAL_AUTH_FAIL_WINDOW_MS) {
    globalAuthFailState = { count: 1, windowStart: now };
  } else {
    globalAuthFailState.count += 1;
  }

  const entry = authFailBuckets.get(ip);
  if (!entry || now - entry.windowStart > AUTH_FAIL_WINDOW_MS) {
    if (authFailBuckets.size >= MAX_LIMIT_ENTRIES) {
      sweepExpiredBuckets(authFailBuckets, AUTH_FAIL_WINDOW_MS, now);
      if (authFailBuckets.size >= MAX_LIMIT_ENTRIES) {
        const oldestKey = authFailBuckets.keys().next().value;
        if (oldestKey) authFailBuckets.delete(oldestKey);
      }
    }
    authFailBuckets.set(ip, { count: 1, windowStart: now });
  } else {
    entry.count += 1;
  }
}

function consumeDcrQuota(ip) {
  const now = Date.now();
  const entry = dcrBuckets.get(ip);
  if (!entry || now - entry.windowStart > DCR_WINDOW_MS) {
    if (dcrBuckets.size >= MAX_LIMIT_ENTRIES) {
      sweepExpiredBuckets(dcrBuckets, DCR_WINDOW_MS, now);
      if (dcrBuckets.size >= MAX_LIMIT_ENTRIES) {
        const oldestKey = dcrBuckets.keys().next().value;
        if (oldestKey) dcrBuckets.delete(oldestKey);
      }
    }
    dcrBuckets.set(ip, { count: 1, windowStart: now });
    return true;
  }
  if (entry.count >= 40) return false;
  entry.count += 1;
  return true;
}

function corsHeaders(extra = {}) {
  return {
    'access-control-allow-origin': '*',
    'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
    'access-control-allow-headers': 'Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version',
    'access-control-expose-headers': 'Mcp-Session-Id, WWW-Authenticate',
    ...extra,
  };
}

function scheduleSocketCloseAfterResponse(req, res) {
  if (res._socketCloseScheduled) return;
  res._socketCloseScheduled = true;
  res.shouldKeepAlive = false;
  let destroyed = false;
  const destroySock = () => {
    if (destroyed) return;
    destroyed = true;
    setImmediate(() => {
      try { req?.socket?.destroy(); } catch {}
    });
  };
  res.once('finish', destroySock);
  setTimeout(destroySock, 250).unref();
}

function prepareEarlyErrorConnection(req, res, status, extraHeaders = {}, forceClose = false) {
  const headers = { ...extraHeaders };
  if (status < 400 && !forceClose) return headers;
  const mustForceClose = status === 413 || forceClose || String(headers.connection || '').toLowerCase() === 'close';
  if (!req) {
    if (mustForceClose) headers.connection = 'close';
    return headers;
  }
  if (!mustForceClose && req.complete) {
    return headers;
  }
  const hasTe = req.headers['transfer-encoding'] !== undefined;
  const rawCl = req.headers['content-length'];
  let canDrainKeepAlive = false;
  if (!mustForceClose && !hasTe) {
    if (rawCl === undefined) {
      canDrainKeepAlive = true;
    } else if (/^\d+$/.test(String(rawCl).trim())) {
      const parsedCl = Number(String(rawCl).trim());
      if (Number.isSafeInteger(parsedCl) && parsedCl >= 0 && parsedCl <= MAX_EARLY_DRAIN_BYTES) {
        canDrainKeepAlive = true;
      }
    }
  }
  if (canDrainKeepAlive) {
    req.resume();
    return headers;
  }
  headers.connection = 'close';
  scheduleSocketCloseAfterResponse(req, res);
  return headers;
}

function json(res, status, data, extraHeaders = {}) {
  const finalHeaders = prepareEarlyErrorConnection(res.req, res, status, extraHeaders);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...finalHeaders,
  });
  res.end(JSON.stringify(data));
}

function html(res, status, markup, extraHeaders = {}) {
  const finalHeaders = prepareEarlyErrorConnection(res.req, res, status, extraHeaders);
  res.writeHead(status, {
    'content-type': 'text/html; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    'x-frame-options': 'DENY',
    'referrer-policy': 'no-referrer',
    'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'self'; frame-ancestors 'none'",
    ...finalHeaders,
  });
  res.end(markup);
}

function redirect(res, location, extraHeaders = {}, status = 302) {
  res.writeHead(status, {
    location,
    'cache-control': 'no-store',
    'referrer-policy': 'no-referrer',
    ...extraHeaders,
  });
  res.end();
}

function fail(res, status, error, details = undefined, extraHeaders = {}, forceClose = false) {
  const finalHeaders = prepareEarlyErrorConnection(res.req, res, status, extraHeaders, forceClose);
  const payload = details ? { error, details } : { error };
  json(res, status, payload, finalHeaders);
}

const httpError = (status, message, details = undefined) => Object.assign(new Error(message), { status, details });
const oversizedError = message => Object.assign(httpError(413, message), { closeConnection: true });

async function readRawBody(req, maxBytes = MAX_BODY_BYTES, { softLimitBytes = 0, onCrossSoftLimit = null } = {}) {
  const declaredLen = req.headers['content-length'] !== undefined ? Number(req.headers['content-length']) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen > maxBytes)) {
    throw oversizedError('请求体过大');
  }
  let bytes = 0;
  let softCrossed = false;
  const chunks = [];
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    bytes += chunk.length;
    if (bytes > maxBytes) {
      throw oversizedError('请求体过大');
    }
    if (!softCrossed && softLimitBytes > 0 && bytes > softLimitBytes) {
      softCrossed = true;
      if (onCrossSoftLimit) onCrossSoftLimit();
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

async function readJSONBufferAndParse(req, maxBytes = MAX_BODY_BYTES, options = undefined) {
  if (!/^application\/json(?:\s*;[^\r\n]*)?$/i.test(req.headers['content-type'] || '')) {
    throw httpError(415, '需要 Content-Type: application/json');
  }
  const buf = await readRawBody(req, maxBytes, options);
  try {
    return { parsed: JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(buf)), byteLength: buf.length };
  } catch {
    throw httpError(400, '无效 JSON 请求体');
  }
}

async function readJSON(req, maxBytes = MAX_BODY_BYTES) {
  const { parsed } = await readJSONBufferAndParse(req, maxBytes);
  return parsed;
}

async function readHeavyCapableJSON(req, { allowHeavy = true } = {}) {
  if (!allowHeavy) {
    return readJSONBufferAndParse(req, MAX_BODY_BYTES);
  }
  const rawCl = req.headers['content-length'];
  const declaredLen = rawCl !== undefined ? Number(rawCl) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen < 0 || declaredLen > MAX_HEAVY_MEDIA_JSON_BYTES)) {
    throw oversizedError('请求体过大');
  }
  if (declaredLen !== null && declaredLen <= MAX_BODY_BYTES) {
    return readJSONBufferAndParse(req, MAX_BODY_BYTES);
  }
  if (declaredLen !== null && declaredLen > MAX_BODY_BYTES) {
    const releaseHeavy = reserveHeavyBodySlot();
    try {
      return await readJSONBufferAndParse(req, MAX_HEAVY_MEDIA_JSON_BYTES);
    } finally {
      releaseHeavy();
    }
  }
  let releaseHeavy = null;
  try {
    return await readJSONBufferAndParse(req, MAX_HEAVY_MEDIA_JSON_BYTES, {
      softLimitBytes: MAX_BODY_BYTES,
      onCrossSoftLimit: () => {
        releaseHeavy = reserveHeavyBodySlot();
      },
    });
  } finally {
    releaseHeavy?.();
  }
}

async function readFormOrJSON(req, maxBytes = 64 * 1024) {
  const ct = String(req.headers['content-type'] || '').toLowerCase();
  const buf = await readRawBody(req, maxBytes);
  const text = new TextDecoder('utf-8', { fatal: false }).decode(buf);
  if (ct.includes('application/json')) {
    try {
      return JSON.parse(text || '{}');
    } catch {
      throw httpError(400, '无效 JSON 请求体');
    }
  }
  const params = new URLSearchParams(text);
  const obj = {};
  for (const [k, v] of params.entries()) {
    if (Object.prototype.hasOwnProperty.call(obj, k)) {
      if (Array.isArray(obj[k])) obj[k].push(v);
      else obj[k] = [obj[k], v];
    } else {
      obj[k] = v;
    }
  }
  return obj;
}

const tokenLastUsedTouchMap = new Map();
const TOKEN_LAST_USED_THROTTLE_MS = 60_000;

function authenticateBearer(req) {
  const ip = clientIp(req);
  if (isRateLimited(ip)) {
    throw httpError(429, '认证失败次数过多，请稍后再试');
  }
  const auth = String(req.headers.authorization || '');
  const m = /^Bearer\s+([A-Za-z0-9._~-]{16,160})$/.exec(auth);
  if (!m) {
    if (isGlobalAuthCircuitOpen()) {
      throw httpError(429, '认证失败次数过多，请稍后再试');
    }
    recordAuthFailure(ip);
    throw httpError(401, '未登录或缺少有效凭证');
  }
  const tokenHash = sha256(m[1]);
  const row = stmt(`
    SELECT id, token_hash, label, scopes, default_submitted_by, last_used_at, revoked_at, expires_at, kind, client_id, user_id, resource
    FROM access_tokens
    WHERE token_hash = ?
  `).get(tokenHash);

  const now = Date.now();
  if (!row || row.revoked_at !== null || (row.expires_at && row.expires_at < now)) {
    if (isGlobalAuthCircuitOpen(now)) {
      recordAuthFailure(ip);
      throw httpError(429, '认证失败次数过多，请稍后再试');
    }
    recordAuthFailure(ip);
    throw httpError(401, '凭证无效、已过期或已吊销');
  }
  const a = Buffer.from(row.token_hash);
  const b = Buffer.from(tokenHash);
  if (a.length !== b.length || !timingSafeEqual(a, b)) {
    recordAuthFailure(ip);
    throw httpError(401, '凭证校验失败');
  }

  let scopes = [];
  try { scopes = JSON.parse(row.scopes); } catch { scopes = []; }

  const prevTouch = Math.max(Number(row.last_used_at || 0), tokenLastUsedTouchMap.get(row.id) || 0);
  if (!row.last_used_at || now - prevTouch >= TOKEN_LAST_USED_THROTTLE_MS) {
    stmt('UPDATE access_tokens SET last_used_at = ? WHERE id = ?').run(now, row.id);
    if (tokenLastUsedTouchMap.size >= 2048) tokenLastUsedTouchMap.clear();
    tokenLastUsedTouchMap.set(row.id, now);
  }

  return {
    id: row.id,
    label: row.label,
    scopes,
    defaultSubmittedBy: row.default_submitted_by,
    kind: row.kind || 'manual_agent',
    clientId: row.client_id || null,
    userId: row.user_id || null,
    resource: String(row.resource || ''),
  };
}

function hasValidBearerQuiet(req) {
  const auth = String(req.headers.authorization || '');
  const m = /^Bearer\s+([A-Za-z0-9._~-]{16,160})$/.exec(auth);
  if (!m) return false;
  const tokenHash = sha256(m[1]);
  const row = stmt('SELECT token_hash, revoked_at, expires_at FROM access_tokens WHERE token_hash = ?').get(tokenHash);
  if (!row || row.revoked_at !== null || (row.expires_at && row.expires_at < Date.now())) return false;
  const a = Buffer.from(row.token_hash);
  const b = Buffer.from(tokenHash);
  return a.length === b.length && timingSafeEqual(a, b);
}

function requireScope(principal, scope) {
  if (principal.scopes.includes('admin') || principal.scopes.includes(scope)) return;
  throw httpError(403, `当前授权 (${principal.label}) 缺少 "${scope}" 权限`);
}

function parseJsonSafe(raw, fallback) {
  try { return JSON.parse(raw); } catch { return fallback; }
}

function formatArticleSummary(row) {
  return {
    id: row.id,
    external_id: row.external_id,
    title: row.title,
    title_zh: row.title_zh,
    source_platform: row.source_platform,
    source_author: row.source_author,
    source_url: row.source_url,
    published_at: row.published_at,
    submitted_by: row.submitted_by,
    summary: row.summary,
    language: row.language,
    cefr_level: row.cefr_level,
    tags: parseJsonSafe(row.tags_json, []),
    duration_sec: row.duration_sec,
    audio_url: row.audio_url,
    audio_revision: Number(row.audio_revision || 1),
    audio_source: row.audio_source || '',
    word_count: row.word_count,
    sentence_count: row.sentence_count,
    read_progress: row.read_progress,
    last_paragraph_index: row.last_paragraph_index,
    is_archived: Boolean(row.is_archived),
    is_starred: Boolean(row.is_starred),
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

function formatArticleDetail(row, annotations = []) {
  return {
    ...formatArticleSummary(row),
    paragraphs: parseJsonSafe(row.paragraphs_json, []),
    annotations: annotations.map(formatAnnotation),
  };
}

function formatAnnotation(row) {
  return {
    id: row.id,
    article_id: row.article_id,
    scope_type: row.scope_type,
    range_key: row.range_key,
    kind: row.kind,
    engine_id: row.engine_id,
    source_text: row.source_text,
    result_text: row.result_text,
    meta: parseJsonSafe(row.meta_json, {}),
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

function parseEncountersFromRow(row) {
  const rawList = parseJsonSafe(row.encounters_json || '[]', []);
  const fallbackTime = Number(row.created_at || row.updated_at || Date.now());
  const normalized = Array.isArray(rawList)
    ? rawList.map(e => normalizeEncounterObject(e, fallbackTime)).filter(Boolean)
    : [];
  if (normalized.length > 0) return normalized;
  if (row.context_sentence || row.source_article_id || row.source_title) {
    const single = normalizeEncounterObject({
      article_id: row.source_article_id,
      article_title: row.source_title,
      source_platform: row.source_platform,
      source_author: row.source_author,
      sentence: row.context_sentence,
      seen_at: fallbackTime,
    }, fallbackTime);
    if (single) return [single];
  }
  return [];
}

function formatVocab(row) {
  const encounters = parseEncountersFromRow(row);
  return {
    id: row.id,
    term: row.term,
    normalized_term: row.normalized_term,
    item_type: row.item_type,
    phonetic: row.phonetic,
    meaning: row.meaning,
    ai_note: row.ai_note,
    status: row.status,
    context_sentence: row.context_sentence || (encounters[0]?.sentence ?? ''),
    source_article_id: row.source_article_id || (encounters[0]?.article_id ?? null),
    source_title: row.source_title || (encounters[0]?.article_title ?? ''),
    source_platform: row.source_platform || (encounters[0]?.source_platform ?? ''),
    source_author: row.source_author || (encounters[0]?.source_author ?? ''),
    encounters,
    review_count: Number(row.review_count || 0),
    fsrs_state: ALLOWED_FSRS_STATES.has(row.fsrs_state) ? row.fsrs_state : 'new',
    stability: Number(row.stability || 0),
    difficulty: Number(row.difficulty || 0),
    reps: Number(row.reps || 0),
    lapses: Number(row.lapses || 0),
    due_at: Number(row.due_at || row.created_at || 0),
    last_reviewed_at: row.last_reviewed_at === null || row.last_reviewed_at === undefined
      ? null
      : Number(row.last_reviewed_at),
    scheduled_days: Number(row.scheduled_days || 0),
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

// --- Shared DB Operations (used by both REST /read/v1 and Remote Streamable HTTP MCP /read/mcp) ---
const RELATIVE_HOSTED_AUDIO_RE = /^\/(?:read\/)?v1\/articles\/([A-Za-z0-9_-]{8,64})\/audio$/i;

function upsertNormalizedArticle(a, warnings = []) {
  const now = Date.now();
  const relMatch = RELATIVE_HOSTED_AUDIO_RE.exec(a.audio_url || '');
  let audioCleanupTargetId = null;

  const outcome = withImmediateTx(db, () => {
    let existing = null;
    if (a.external_id) {
      existing = stmt('SELECT id, created_at, duration_sec, audio_url, audio_source, paragraphs_json FROM articles WHERE external_id = ?').get(a.external_id);
    }
    if (relMatch && (!existing || relMatch[1] !== existing.id)) {
      throw httpError(400, '字段 audio_url 不得引用其他文章的受管音轨路径');
    }

    if (existing) {
      const normalizedNewAudioUrl = relMatch ? `/v1/articles/${existing.id}/audio` : a.audio_url;
      const hasNewAudioUrl = Boolean(normalizedNewAudioUrl);
      const existingAudioUrl = existing.audio_url || '';
      const existingAudioSource = ALLOWED_AUDIO_SOURCES.has(existing.audio_source || '')
        ? (existing.audio_source || (/^https?:\/\//i.test(existingAudioUrl) ? 'external' : ''))
        : (/^https?:\/\//i.test(existingAudioUrl) ? 'external' : '');
      const hasExistingAudio = Boolean(existingAudioUrl || existingAudioSource);

      const nextAudioUrl = hasNewAudioUrl ? normalizedNewAudioUrl : existingAudioUrl;
      const rawCandidateSource = hasNewAudioUrl
        ? (a.audio_source || (/^https?:\/\//i.test(normalizedNewAudioUrl) ? 'external' : existingAudioSource))
        : existingAudioSource;
      const nextAudioSource = ALLOWED_AUDIO_SOURCES.has(rawCandidateSource) ? rawCandidateSource : '';
      const nextDurationSec = hasNewAudioUrl
        ? (a.duration_sec ?? existing.duration_sec ?? null)
        : hasExistingAudio
          ? (existing.duration_sec ?? a.duration_sec ?? null)
          : (a.duration_sec ?? existing.duration_sec ?? null);

      const paragraphsToSave = a.paragraphs.map(p => ({
        ...p,
        sentences: p.sentences.map(s => ({ ...s })),
      }));
      if (hasExistingAudio && nextAudioUrl === existingAudioUrl) {
        const oldSentences = parseJsonSafe(existing.paragraphs_json, []).flatMap(p => p.sentences || []);
        const newSentences = paragraphsToSave.flatMap(p => p.sentences);
        if (oldSentences.length === newSentences.length && newSentences.every((v, i) => v.text === oldSentences[i].text)) {
          for (const [i, sentence] of newSentences.entries()) {
            const old = oldSentences[i];
            if (sentence.start_ms == null && sentence.end_ms == null && old.start_ms != null && old.end_ms != null) {
              sentence.start_ms = old.start_ms;
              sentence.end_ms = old.end_ms;
            }
          }
        }
      }

      const hadHostedAudio = existingAudioSource === 'original' || existingAudioSource === 'deepgram_tts';
      if (hasNewAudioUrl && hadHostedAudio && nextAudioUrl !== existingAudioUrl) {
        audioCleanupTargetId = existing.id;
      }

      stmt(`
        UPDATE articles SET
          title = ?, title_zh = ?, source_platform = ?, source_author = ?, source_url = ?,
          published_at = ?, submitted_by = ?, summary = ?, language = ?, cefr_level = ?,
          tags_json = ?, duration_sec = ?, audio_revision = audio_revision + (audio_url <> ?), audio_url = ?, audio_source = ?, paragraphs_json = ?,
          word_count = ?, sentence_count = ?, updated_at = ?
        WHERE id = ?
      `).run(
        a.title, a.title_zh, a.source_platform, a.source_author, a.source_url,
        a.published_at, a.submitted_by, a.summary, a.language, a.cefr_level,
        JSON.stringify(a.tags), nextDurationSec, nextAudioUrl, nextAudioUrl, nextAudioSource, JSON.stringify(paragraphsToSave),
        a.word_count, a.sentence_count, now, existing.id,
      );
      const updated = stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(existing.id);
      return { action: 'updated', status: 200, warnings, article: formatArticleSummary(updated) };
    }

    const id = randomUUID();
    const initAudioSource = ALLOWED_AUDIO_SOURCES.has(a.audio_source || '')
      ? (a.audio_source || (a.audio_url ? 'external' : ''))
      : '';
    stmt(`
      INSERT INTO articles (
        id, external_id, title, title_zh, source_platform, source_author, source_url,
        published_at, submitted_by, summary, language, cefr_level, tags_json,
        duration_sec, audio_url, audio_source, paragraphs_json, word_count, sentence_count,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      id, a.external_id, a.title, a.title_zh, a.source_platform, a.source_author, a.source_url,
      a.published_at, a.submitted_by, a.summary, a.language, a.cefr_level, JSON.stringify(a.tags),
      a.duration_sec, a.audio_url, initAudioSource, JSON.stringify(a.paragraphs), a.word_count, a.sentence_count,
      now, now,
    );
    const created = stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(id);
    return { action: 'created', status: 201, warnings, article: formatArticleSummary(created) };
  });

  if (audioCleanupTargetId) {
    deleteArticleAudioFiles(audioCleanupTargetId);
  }
  return outcome;
}

function resolveSafeAudioFilePath(articleId, ext) {
  if (!SAFE_ARTICLE_ID_RE.test(articleId)) {
    throw httpError(400, '非法 article_id');
  }
  if (ext !== '.m4a' && ext !== '.mp3') {
    throw httpError(400, '非法音频扩展名');
  }
  const dirInfo = lstatSync(audioDir);
  if (!dirInfo.isDirectory() || dirInfo.isSymbolicLink()) {
    throw httpError(500, '音频存储目录不安全');
  }
  const candidate = resolve(audioDir, `${articleId}${ext}`);
  if (dirname(candidate) !== audioDir) {
    throw httpError(400, '非法音频路径');
  }
  return candidate;
}

function findHostedAudioOnDisk(articleId) {
  for (const [ext, contentType] of [['.m4a', 'audio/mp4'], ['.mp3', 'audio/mpeg']]) {
    const filePath = resolveSafeAudioFilePath(articleId, ext);
    try {
      const info = lstatSync(filePath);
      if (info.isSymbolicLink() || !info.isFile() || info.nlink !== 1) {
        throw httpError(403, '检测到不安全的音频文件链接');
      }
      return { filePath, ext, contentType, size: info.size, mtimeMs: info.mtimeMs };
    } catch (err) {
      if (err?.code === 'ENOENT') continue;
      throw err;
    }
  }
  return null;
}

function deleteArticleAudioFiles(articleId) {
  if (!SAFE_ARTICLE_ID_RE.test(articleId)) return;
  for (const ext of ['.m4a', '.mp3']) {
    try {
      const filePath = resolveSafeAudioFilePath(articleId, ext);
      unlinkSync(filePath);
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
  }
}

function classifyDeclaredAudioMime(rawHeader) {
  const base = String(rawHeader || '').split(';')[0].trim().toLowerCase();
  if (base === 'audio/mp4' || base === 'audio/x-m4a') {
    return { family: 'mp4', ext: '.m4a', canonicalMime: 'audio/mp4' };
  }
  if (base === 'audio/mpeg') {
    return { family: 'mp3', ext: '.mp3', canonicalMime: 'audio/mpeg' };
  }
  return null;
}

function matchesAudioMagicBytes(headBuf, family) {
  if (!Buffer.isBuffer(headBuf) || headBuf.length < 12) return false;
  if (family === 'mp4') {
    return headBuf.subarray(4, 8).toString('ascii') === 'ftyp';
  }
  if (family === 'mp3') {
    if (headBuf[0] === 0x49 && headBuf[1] === 0x44 && headBuf[2] === 0x33) {
      return true; // ID3v2 header
    }
    // MPEG ADTS frame sync (11 set bits, valid MPEG version, valid layer, non-0xF bitrate, non-reserved sample rate)
    return (
      headBuf[0] === 0xff &&
      (headBuf[1] & 0xe0) === 0xe0 &&
      (headBuf[1] & 0x18) !== 0x08 &&
      (headBuf[1] & 0x06) !== 0x00 &&
      (headBuf[2] & 0xf0) !== 0xf0 &&
      (headBuf[2] & 0x0c) !== 0x0c
    );
  }
  return false;
}

async function streamAudioUploadToStagedTemp(req, articleId, declaredMime) {
  const declaredLen = req.headers['content-length'] !== undefined ? Number(req.headers['content-length']) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen > MAX_AUDIO_BYTES)) {
    throw oversizedError('音频文件超过 25 MiB 上限');
  }
  if (declaredLen !== null && declaredLen < 16) {
    throw httpError(400, '音频文件过小或为空');
  }

  // Validate articleId and audioDir upfront before opening any file handle
  resolveSafeAudioFilePath(articleId, declaredMime.ext);
  const tmpPath = resolve(audioDir, `.tmp_${articleId}_${randomUUID()}`);
  if (dirname(tmpPath) !== audioDir) {
    throw httpError(400, '非法临时文件路径');
  }

  let fd = openSync(tmpPath, 'wx', 0o600);
  let totalBytes = 0;
  let headBuf = Buffer.alloc(0);
  let magicChecked = false;

  const cleanupTmp = () => {
    if (fd !== null) {
      try { closeSync(fd); } catch {}
      fd = null;
    }
    try { unlinkSync(tmpPath); } catch {}
  };

  try {
    for await (const chunk of req.iterator({ destroyOnReturn: false })) {
      totalBytes += chunk.length;
      if (totalBytes > MAX_AUDIO_BYTES) {
        cleanupTmp();
        throw oversizedError('音频文件超过 25 MiB 上限');
      }
      if (!magicChecked) {
        headBuf = headBuf.length === 0 ? Buffer.from(chunk.subarray(0, 16)) : Buffer.concat([headBuf, chunk]).subarray(0, 16);
        if (headBuf.length >= 12) {
          magicChecked = true;
          if (!matchesAudioMagicBytes(headBuf, declaredMime.family)) {
            cleanupTmp();
            throw httpError(415, '音频文件魔数校验未通过（非合法 M4A/MP4 或 MP3）');
          }
        }
      }
      writeSync(fd, chunk);
    }

    if (totalBytes < 16 || !matchesAudioMagicBytes(headBuf, declaredMime.family)) {
      cleanupTmp();
      throw httpError(415, '音频文件过小或魔数不合法');
    }

    closeSync(fd);
    fd = null;
    chmodSync(tmpPath, 0o600);

    return {
      stagePath: tmpPath,
      ext: declaredMime.ext,
      totalBytes,
      contentType: declaredMime.canonicalMime,
    };
  } catch (err) {
    cleanupTmp();
    throw err;
  }
}

async function pipeAudioStream(_req, res, filePath, options = undefined) {
  try {
    await pipeline(createReadStream(filePath, options), res);
  } catch (err) {
    if (err?.code === 'ERR_STREAM_PREMATURE_CLOSE' || res.destroyed) {
      return;
    }
    throw err;
  }
}

// ID ordering stays stable when progress, stars, or review timestamps change between pages.
function sendSyncPage(res, table, cursor) {
  const articles = table === 'articles';
  const rows = articles
    ? stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE is_archived = 0 AND id > ? ORDER BY id LIMIT 101`).all(cursor)
    : stmt('SELECT * FROM vocab WHERE id > ? ORDER BY id LIMIT 101').all(cursor);
  const page = rows.slice(0, 100);
  return json(res, 200, {
    ok: true,
    [articles ? 'articles' : 'items']: page.map(articles ? formatArticleSummary : formatVocab),
    next_cursor: rows.length > page.length ? page.at(-1).id : null,
  });
}

function sanitizeIntParam(raw, fallback, min, max) {
  if (raw === undefined || raw === null || typeof raw === 'boolean') return fallback;
  if (typeof raw === 'string' && raw.trim() === '') return fallback;
  const parsed = Number(raw);
  if (!Number.isFinite(parsed)) return fallback;
  return Math.max(min, Math.min(max, Math.trunc(parsed)));
}

function queryArticles({ platform = '', submittedBy = '', q = '', includeArchived = false, updatedAfter = 0, limit = 50, offset = 0 }) {
  const safeLimit = sanitizeIntParam(limit, 50, 1, 200);
  const safeOffset = sanitizeIntParam(offset, 0, 0, 1_000_000_000);
  const where = [];
  const params = [];
  if (!includeArchived) where.push('is_archived = 0');
  const trimmedPlatform = String(platform || '').trim().toLowerCase();
  if (trimmedPlatform) { where.push('source_platform = ?'); params.push(trimmedPlatform); }
  const trimmedSubmittedBy = String(submittedBy || '').trim();
  if (trimmedSubmittedBy) { where.push('submitted_by = ?'); params.push(trimmedSubmittedBy); }
  const parsedUpdatedAfter = Number(updatedAfter);
  if (Number.isFinite(parsedUpdatedAfter) && parsedUpdatedAfter > 0) {
    where.push('updated_at > ?');
    params.push(Math.floor(parsedUpdatedAfter));
  }
  const trimmedQ = String(q || '').trim();
  if (trimmedQ) {
    where.push('(title LIKE ? OR title_zh LIKE ? OR source_author LIKE ? OR summary LIKE ? OR tags_json LIKE ?)');
    const pat = `%${trimmedQ}%`;
    params.push(pat, pat, pat, pat, pat);
  }
  const whereSql = where.length ? `WHERE ${where.join(' AND ')}` : '';
  const rows = stmt(`
    SELECT ${ARTICLE_SUMMARY_COLS} FROM articles ${whereSql}
    ORDER BY is_starred DESC, updated_at DESC, id DESC
    LIMIT ? OFFSET ?
  `).all(...params, safeLimit, safeOffset);
  const totalRow = stmt(`SELECT COUNT(*) AS cnt FROM articles ${whereSql}`).get(...params);
  return { total: Number(totalRow?.cnt || 0), articles: rows.map(formatArticleSummary) };
}

// --- Server Speech Settings & MCP Audio Pipeline Operations ---

function getSpeechEndpoints() {
  return {
    groqTranscriptions: (process.env.READ_GROQ_ENDPOINT || '').trim() || OFFICIAL_ENDPOINTS.groqTranscriptions,
    deepgramSpeak: (process.env.READ_DEEPGRAM_SPEAK_ENDPOINT || '').trim() || OFFICIAL_ENDPOINTS.deepgramSpeak,
    deepgramListen: (process.env.READ_DEEPGRAM_LISTEN_ENDPOINT || '').trim() || OFFICIAL_ENDPOINTS.deepgramListen,
  };
}

function getEffectiveSpeechConfig() {
  const row = stmt('SELECT * FROM speech_settings WHERE id = 1').get();
  const dbGroqKey = row ? speechVault.decrypt(row.groq_api_key_enc) : '';
  const dbDgKey = row ? speechVault.decrypt(row.deepgram_api_key_enc) : '';
  const envGroqKey = (process.env.READ_GROQ_API_KEY || '').trim();
  const envDgKey = (process.env.READ_DEEPGRAM_API_KEY || '').trim();

  return {
    groqEnabled: row ? Boolean(row.groq_enabled) : true,
    groqApiKey: dbGroqKey || envGroqKey,
    groqDbConfigured: Boolean(dbGroqKey),
    groqEnvConfigured: Boolean(envGroqKey),
    groqKeySource: dbGroqKey ? 'db' : (envGroqKey ? 'env' : 'none'),
    groqModel: (row?.groq_model || DEFAULT_GROQ_MODEL).trim() || DEFAULT_GROQ_MODEL,
    deepgramEnabled: row ? Boolean(row.deepgram_enabled) : true,
    deepgramApiKey: dbDgKey || envDgKey,
    deepgramDbConfigured: Boolean(dbDgKey),
    deepgramEnvConfigured: Boolean(envDgKey),
    deepgramKeySource: dbDgKey ? 'db' : (envDgKey ? 'env' : 'none'),
    defaultVoiceId: sanitizeVoiceId(row?.deepgram_voice_id || DEFAULT_DEEPGRAM_VOICE_ID),
    deepgramAsrModel: (row?.deepgram_asr_model || DEFAULT_DEEPGRAM_ASR_MODEL).trim() || DEFAULT_DEEPGRAM_ASR_MODEL,
    alignmentPriority: sanitizeAlignmentPriority(row?.alignment_priority),
    updatedAt: Number(row?.updated_at || 0),
  };
}

function getPublicSpeechCapabilities() {
  const cfg = getEffectiveSpeechConfig();
  const bins = detectMediaBinaries();
  const groqConfigured = Boolean(cfg.groqApiKey);
  const deepgramConfigured = Boolean(cfg.deepgramApiKey);
  return {
    ffmpeg_available: bins.ffmpeg,
    ffprobe_available: bins.ffprobe,
    groq_enabled: cfg.groqEnabled,
    groq_configured: groqConfigured,
    groq_db_configured: cfg.groqDbConfigured,
    groq_env_configured: cfg.groqEnvConfigured,
    groq_key_source: cfg.groqKeySource,
    groq_model: cfg.groqModel,
    deepgram_enabled: cfg.deepgramEnabled,
    deepgram_configured: deepgramConfigured,
    deepgram_db_configured: cfg.deepgramDbConfigured,
    deepgram_env_configured: cfg.deepgramEnvConfigured,
    deepgram_key_source: cfg.deepgramKeySource,
    default_voice_id: cfg.defaultVoiceId,
    alignment_priority: cfg.alignmentPriority,
    asr_ready: (cfg.groqEnabled && groqConfigured) || (cfg.deepgramEnabled && deepgramConfigured),
    tts_ready: cfg.deepgramEnabled && deepgramConfigured,
    updated_at: cfg.updatedAt,
  };
}

function updateSpeechSettings(patch = {}) {
  const existing = stmt('SELECT * FROM speech_settings WHERE id = 1').get();
  let groqEnc = existing?.groq_api_key_enc || '';
  let dgEnc = existing?.deepgram_api_key_enc || '';

  if (patch.clear_all_keys === true) {
    groqEnc = '';
    dgEnc = '';
  } else {
    if (patch.clear_groq_key === true) {
      groqEnc = '';
    } else if (typeof patch.groq_api_key === 'string' && patch.groq_api_key.trim().length > 0) {
      groqEnc = speechVault.encrypt(patch.groq_api_key.trim().slice(0, 256));
    }

    if (patch.clear_deepgram_key === true) {
      dgEnc = '';
    } else if (typeof patch.deepgram_api_key === 'string' && patch.deepgram_api_key.trim().length > 0) {
      dgEnc = speechVault.encrypt(patch.deepgram_api_key.trim().slice(0, 256));
    }
  }

  const groqEnabled =
    typeof patch.groq_enabled === 'boolean'
      ? patch.groq_enabled ? 1 : 0
      : existing ? Number(existing.groq_enabled) : 1;
  const dgEnabled =
    typeof patch.deepgram_enabled === 'boolean'
      ? patch.deepgram_enabled ? 1 : 0
      : existing ? Number(existing.deepgram_enabled) : 1;
  const groqModel =
    typeof patch.groq_model === 'string' && patch.groq_model.trim()
      ? patch.groq_model.trim().slice(0, 64)
      : existing?.groq_model || DEFAULT_GROQ_MODEL;
  const voiceId = sanitizeVoiceId(patch.default_voice_id ?? patch.deepgram_voice_id ?? existing?.deepgram_voice_id);
  const priority = sanitizeAlignmentPriority(patch.alignment_priority ?? existing?.alignment_priority);
  const now = Date.now();

  stmt(`
    INSERT INTO speech_settings (
      id, groq_enabled, groq_api_key_enc, groq_model,
      deepgram_enabled, deepgram_api_key_enc, deepgram_voice_id, deepgram_asr_model,
      alignment_priority, updated_at
    ) VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
      groq_enabled = excluded.groq_enabled,
      groq_api_key_enc = excluded.groq_api_key_enc,
      groq_model = excluded.groq_model,
      deepgram_enabled = excluded.deepgram_enabled,
      deepgram_api_key_enc = excluded.deepgram_api_key_enc,
      deepgram_voice_id = excluded.deepgram_voice_id,
      alignment_priority = excluded.alignment_priority,
      updated_at = excluded.updated_at
  `).run(groqEnabled, groqEnc, groqModel, dgEnabled, dgEnc, voiceId, DEFAULT_DEEPGRAM_ASR_MODEL, priority, now);

  return getPublicSpeechCapabilities();
}

async function streamRawMediaToFile(req, destPath, maxBytes = 120 * 1024 * 1024, signal = undefined) {
  const declaredLen = req.headers['content-length'] !== undefined ? Number(req.headers['content-length']) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen > maxBytes)) {
    throw oversizedError(`上传媒体超出 ${Math.round(maxBytes / (1024 * 1024))} MiB 上限`);
  }
  let fd = openSync(destPath, 'wx', 0o600);
  let totalBytes = 0;
  try {
    for await (const chunk of req.iterator({ destroyOnReturn: false })) {
      if (signal?.aborted) {
        throw httpError(499, '上传已取消');
      }
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        throw oversizedError(`上传媒体超出 ${Math.round(maxBytes / (1024 * 1024))} MiB 上限`);
      }
      writeSync(fd, chunk);
    }
    closeSync(fd);
    fd = null;
    if (totalBytes < 32) {
      throw httpError(400, '媒体内容过小或为空');
    }
    return totalBytes;
  } catch (err) {
    if (fd !== null) {
      try { closeSync(fd); } catch {}
    }
    try { unlinkSync(destPath); } catch {}
    throw err;
  }
}

async function acquireSourceMediaIntoDir({ workDir, mediaUrl, referer, userAgent, mediaBase64, rawStreamReq, signal }) {
  const sourcePath = join(workDir, 'input_media.bin');
  if (rawStreamReq) {
    await streamRawMediaToFile(rawStreamReq, sourcePath, 120 * 1024 * 1024, signal);
    return sourcePath;
  }
  const cleanB64 = String(mediaBase64 ?? '').trim().replace(/^data:[^;]+;base64,/i, '');
  if (cleanB64) {
    if (cleanB64.length > 34 * 1024 * 1024) {
      throw oversizedError('media_base64 超过 25 MiB 体积上限');
    }
    const buf = Buffer.from(cleanB64, 'base64');
    if (buf.length < 32) {
      throw httpError(400, 'media_base64 解码后数据为空或过短');
    }
    if (buf.length > MAX_AUDIO_BYTES) {
      throw oversizedError('media_base64 解码后超过 25 MiB 体积上限');
    }
    writeFileSync(sourcePath, buf, { mode: 0o600 });
    return sourcePath;
  }
  const cleanUrl = String(mediaUrl ?? '').trim();
  if (cleanUrl) {
    const dlTimeoutMs = Number(process.env.READ_MEDIA_DOWNLOAD_TIMEOUT_MS) || 90_000;
    await downloadMediaSafely({
      mediaUrl: cleanUrl,
      destPath: sourcePath,
      referer,
      userAgent,
      timeoutMs: Number.isFinite(dlTimeoutMs) && dlTimeoutMs > 0 ? dlTimeoutMs : 90_000,
      allowLoopback: process.env.READ_ALLOW_LOOPBACK_MEDIA === '1',
      signal,
    });
    return sourcePath;
  }
  throw httpError(400, '请提供 media_url、staged_audio_id 或本地媒体文件');
}

function stageHostedAudioTempFile(articleId, srcPath, ext) {
  const safeExt = ext === '.mp3' ? '.mp3' : '.m4a';
  resolveSafeAudioFilePath(articleId, safeExt);
  const stagePath = resolve(audioDir, `.tmp_${articleId}_${randomUUID()}`);
  if (dirname(stagePath) !== audioDir) {
    throw httpError(400, '非法音频暂存路径');
  }
  copyFileSync(srcPath, stagePath);
  chmodSync(stagePath, 0o600);
  return {
    stagePath,
    ext: safeExt,
    totalBytes: statSyncSafeSize(stagePath),
  };
}

function commitStagedHostedAudioInTx(articleId, stagePath, ext) {
  const safeExt = ext === '.mp3' ? '.mp3' : '.m4a';
  const finalPath = resolveSafeAudioFilePath(articleId, safeExt);
  const otherPath = resolveSafeAudioFilePath(articleId, safeExt === '.m4a' ? '.mp3' : '.m4a');
  renameSync(stagePath, finalPath);
  chmodSync(finalPath, 0o600);
  try {
    unlinkSync(otherPath);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
}

function statSyncSafeSize(filePath) {
  try {
    return lstatSync(filePath).size;
  } catch {
    return 0;
  }
}

let preBodyHeavyInflight = 0;
const inFlightHeavyJobs = new Set();
const activeAudioUploadByArticle = new Set();

function assertHeavyAudioCapacity() {
  sweepAudioJobs();
  if (inFlightHeavyJobs.size + preBodyHeavyInflight >= MAX_CONCURRENT_AUDIO_JOBS) {
    throw httpError(429, `当前已有 ${MAX_CONCURRENT_AUDIO_JOBS} 个进行中的音轨抽轨或合成任务，请稍后重试`);
  }
}

function reserveHeavyBodySlot() {
  assertHeavyAudioCapacity();
  preBodyHeavyInflight += 1;
  let released = false;
  return () => {
    if (!released) {
      released = true;
      preBodyHeavyInflight = Math.max(0, preBodyHeavyInflight - 1);
    }
  };
}

async function transcribeMediaOp({ mediaUrl, referer, userAgent, mediaBase64, rawStreamReq }) {
  assertHeavyAudioCapacity();
  const speechConfig = getEffectiveSpeechConfig();
  const workDir = createAudioJobWorkDir('transcribe');
  const abortController = new AbortController();
  const { signal } = abortController;
  const heavyEntry = { abortController, promise: null };
  inFlightHeavyJobs.add(heavyEntry);

  const runPromise = (async () => {
    try {
      const sourcePath = await acquireSourceMediaIntoDir({
        workDir,
        mediaUrl,
        referer,
        userAgent,
        mediaBase64,
        rawStreamReq,
        signal,
      });
      const extracted = await extractNormalizedAudioTrack({
        inputPath: sourcePath,
        outputDir: workDir,
        baseName: 'extracted',
        signal,
      });
      try { unlinkSync(sourcePath); } catch {}

      const asr = await transcribeAudioWords({
        audioPath: extracted.audioPath,
        mimeType: extracted.mimeType,
        speechConfig,
        endpoints: getSpeechEndpoints(),
        signal,
      });
      const finalDur = extracted.durationSec ?? asr.durationSec ?? null;
      const staged = stagedAudioStore.save({
        audioPath: extracted.audioPath,
        ext: extracted.ext,
        mimeType: extracted.mimeType,
        sizeBytes: extracted.sizeBytes,
        durationSec: finalDur,
        providerUsed: asr.providerUsed,
        words: asr.words,
        segments: asr.segments,
        transcriptText: asr.transcriptText,
      });

      return {
        staged_audio_id: staged.id,
        expires_at: staged.expiresAt,
        provider_used: asr.providerUsed,
        did_fallback: asr.didFallback,
        duration_sec: finalDur ? Math.max(1, Math.round(finalDur)) : null,
        audio_bytes: extracted.sizeBytes,
        word_count: asr.words.length,
        transcript_text: asr.transcriptText,
        segments: asr.segments,
      };
    } finally {
      try {
        rmSync(workDir, RM_WORKDIR_OPTS);
      } finally {
        inFlightHeavyJobs.delete(heavyEntry);
      }
    }
  })();

  heavyEntry.promise = runPromise;
  return runPromise;
}

const AUDIO_JOB_TTL_MS = 30 * 60 * 1000;
const AUDIO_JOB_MAX_HISTORY = 120;
const MAX_AUDIO_WAIT_MS = 30_000;
const DEFAULT_AUDIO_WAIT_MS = (() => {
  const raw = process.env.READ_AUDIO_WAIT_MS;
  if (raw === undefined || raw === '') return 25_000;
  const n = Number(raw);
  return Number.isFinite(n) ? Math.max(0, Math.min(MAX_AUDIO_WAIT_MS, Math.round(n))) : 25_000;
})();

const audioJobsById = new Map();
const activeAudioJobByArticle = new Map();
const latestAudioJobByArticle = new Map();

function logAudioJob(event, fields = {}) {
  const safeParts = Object.entries(fields)
    .filter(([, v]) => v !== undefined && v !== null && v !== '')
    .map(([k, v]) => `${k}=${String(v).replace(/[\r\n\s]+/g, '_').slice(0, 80)}`);
  process.stdout.write(
    `[anyread-server] ${new Date().toISOString()} audio_job event=${event}${safeParts.length ? ` ${safeParts.join(' ')}` : ''}\n`,
  );
}

function resolveAudioWaitMs(rawWaitSec, fallbackMs = DEFAULT_AUDIO_WAIT_MS) {
  if (rawWaitSec === undefined || rawWaitSec === null || rawWaitSec === '' || typeof rawWaitSec === 'boolean') return fallbackMs;
  const sec = Number(rawWaitSec);
  if (!Number.isFinite(sec)) return fallbackMs;
  return Math.max(0, Math.min(MAX_AUDIO_WAIT_MS, Math.round(sec * 1000)));
}

function sweepAudioJobs(now = Date.now()) {
  for (const [id, job] of audioJobsById.entries()) {
    if (job.status === 'in_progress') continue;
    const refTime = job.finishedAt || job.updatedAt || job.createdAt;
    if (now - refTime > AUDIO_JOB_TTL_MS) {
      audioJobsById.delete(id);
      if (latestAudioJobByArticle.get(job.articleId)?.id === id) {
        latestAudioJobByArticle.delete(job.articleId);
      }
    }
  }
  if (audioJobsById.size > AUDIO_JOB_MAX_HISTORY) {
    const finished = [...audioJobsById.values()]
      .filter(j => j.status !== 'in_progress')
      .sort((a, b) => (a.finishedAt || a.updatedAt) - (b.finishedAt || b.updatedAt));
    const excess = audioJobsById.size - AUDIO_JOB_MAX_HISTORY;
    for (const old of finished.slice(0, excess)) {
      audioJobsById.delete(old.id);
      if (latestAudioJobByArticle.get(old.articleId)?.id === old.id) {
        latestAudioJobByArticle.delete(old.articleId);
      }
    }
  }
}

function formatAudioJob(job, { includeResult = false, deduplicated = false } = {}) {
  const endRef = job.finishedAt || Date.now();
  const elapsedSec = Number(Math.max(0, (endRef - job.createdAt) / 1000).toFixed(1));
  const base = {
    job_id: job.id,
    article_id: job.articleId,
    kind: job.kind,
    status: job.status,
    stage: job.stage,
    elapsed_sec: elapsedSec,
    created_at: job.createdAt,
    updated_at: job.updatedAt,
  };
  if (job.finishedAt) base.finished_at = job.finishedAt;
  if (deduplicated) base.deduplicated = true;
  if (job.voiceId) base.voice_id = job.voiceId;
  if (job.totalChunks > 0) {
    base.progress = {
      completed_chunks: job.completedChunks,
      total_chunks: job.totalChunks,
    };
  }
  if (job.status === 'in_progress') {
    base.action = 'in_progress';
    base.retry_after_sec = 15;
    const progressHint = job.totalChunks > 0
      ? `（阶段：${job.stage}，进度 ${job.completedChunks}/${job.totalChunks} 块，已耗时 ${elapsedSec}s）`
      : `（阶段：${job.stage}，已耗时 ${elapsedSec}s）`;
    base.message = `音轨正在后台处理中${progressHint}，无需重发计费；请调用 anyread_get_audio_job({ job_id: "${job.id}", article_id: "${job.articleId}" }) 获取完成结果。`;
  } else if (job.status === 'failed') {
    base.action = 'failed';
    base.error = job.error?.message || '音轨后台任务失败';
    if (job.error?.code) base.error_code = job.error.code;
  } else if (job.status === 'completed' && includeResult && job.result) {
    return {
      ...job.result,
      status: 'completed',
      job_id: job.id,
      elapsed_sec: elapsedSec,
      ...(deduplicated ? { deduplicated: true } : {}),
    };
  }
  return base;
}

function getArticleAudioJobSummary(articleId) {
  sweepAudioJobs();
  const active = activeAudioJobByArticle.get(articleId);
  if (active) return formatAudioJob(active, { includeResult: false });
  const latest = latestAudioJobByArticle.get(articleId);
  if (latest && latest.status === 'failed' && !findHostedAudioOnDisk(articleId)) {
    return formatAudioJob(latest, { includeResult: false });
  }
  return null;
}

async function waitForAudioJob(job, waitMs) {
  if (!job || job.status !== 'in_progress' || waitMs <= 0) return job;
  let timer = null;
  try {
    await Promise.race([
      job.promise,
      new Promise(resolveWait => {
        timer = setTimeout(resolveWait, waitMs);
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
  return job;
}

function startTrackedAudioJob({ articleId, kind, voiceId = '', initialStage = 'queued', runner }) {
  assertHeavyAudioCapacity();
  const now = Date.now();
  const abortController = new AbortController();
  const job = {
    id: `ajob_${randomBytes(10).toString('hex')}`,
    articleId,
    kind,
    voiceId,
    status: 'in_progress',
    stage: initialStage,
    completedChunks: 0,
    totalChunks: 0,
    createdAt: now,
    updatedAt: now,
    finishedAt: null,
    result: null,
    error: null,
    promise: null,
    abortController,
    signal: abortController.signal,
  };

  const updateProgress = patch => {
    if (job.status !== 'in_progress') return;
    if (patch.stage) job.stage = patch.stage;
    if (Number.isInteger(patch.completedChunks)) job.completedChunks = patch.completedChunks;
    if (Number.isInteger(patch.totalChunks)) job.totalChunks = patch.totalChunks;
    if (patch.voiceId) job.voiceId = patch.voiceId;
    job.updatedAt = Date.now();
  };

  const heavyEntry = { abortController, promise: null };
  inFlightHeavyJobs.add(heavyEntry);
  audioJobsById.set(job.id, job);
  activeAudioJobByArticle.set(articleId, job);
  latestAudioJobByArticle.set(articleId, job);
  logAudioJob('started', { job_id: job.id, article_id: articleId, kind, voice_id: voiceId || undefined });

  job.promise = (async () => {
    try {
      const result = await runner(updateProgress, job);
      job.status = 'completed';
      job.stage = 'completed';
      job.result = result;
      job.finishedAt = Date.now();
      job.updatedAt = job.finishedAt;
      logAudioJob('completed', {
        job_id: job.id,
        article_id: articleId,
        kind,
        voice_id: job.voiceId || undefined,
        chunks: job.totalChunks || undefined,
        duration_sec: result?.duration_sec,
        audio_bytes: result?.audio_bytes,
        engine: result?.alignment_engine || result?.provider_used,
        elapsed_ms: job.finishedAt - job.createdAt,
      });
    } catch (err) {
      const failedStage = job.stage;
      job.status = 'failed';
      job.stage = 'failed';
      job.error = {
        status: Number.isInteger(err?.status) ? err.status : 500,
        message: err?.message || String(err),
        code: err?.code || 'audio_job_failed',
      };
      job.finishedAt = Date.now();
      job.updatedAt = job.finishedAt;
      logAudioJob('failed', {
        job_id: job.id,
        article_id: articleId,
        kind,
        stage: failedStage,
        status: job.error.status,
        code: job.error.code,
        elapsed_ms: job.finishedAt - job.createdAt,
      });
    } finally {
      inFlightHeavyJobs.delete(heavyEntry);
      if (activeAudioJobByArticle.get(articleId)?.id === job.id) {
        activeAudioJobByArticle.delete(articleId);
      }
    }
  })();
  heavyEntry.promise = job.promise;

  return job;
}

function finalizeOrReturnAudioJob(job, { deduplicated = false, throwOnFailure = true } = {}) {
  if (job.status === 'completed') {
    return formatAudioJob(job, { includeResult: true, deduplicated });
  }
  if (job.status === 'failed') {
    if (throwOnFailure) {
      throw httpError(job.error?.status || 500, job.error?.message || '音轨处理失败');
    }
    return formatAudioJob(job, { includeResult: false, deduplicated });
  }
  return formatAudioJob(job, { includeResult: false, deduplicated });
}

async function getAudioJobOp({ jobId, articleId, waitSec } = {}) {
  sweepAudioJobs();
  const cleanJobId = String(jobId ?? '').trim();
  const cleanArticleId = String(articleId ?? '').trim();
  if (!cleanJobId && !cleanArticleId) {
    throw httpError(400, '请提供 job_id 或 article_id');
  }
  if (cleanArticleId && !SAFE_ARTICLE_ID_RE.test(cleanArticleId)) {
    throw httpError(400, '非法 article_id');
  }
  if (cleanJobId && !/^ajob_[a-f0-9]{20}$/.test(cleanJobId)) {
    throw httpError(400, '非法 job_id 格式');
  }

  let job = cleanJobId ? audioJobsById.get(cleanJobId) : null;
  if (!job && cleanArticleId) {
    job = activeAudioJobByArticle.get(cleanArticleId) || latestAudioJobByArticle.get(cleanArticleId) || null;
  }
  if (job && cleanArticleId && job.articleId !== cleanArticleId) {
    throw httpError(404, '未找到匹配该文章的音轨任务');
  }

  if (job) {
    const waitMs = resolveAudioWaitMs(waitSec, 0);
    await waitForAudioJob(job, waitMs);
    return finalizeOrReturnAudioJob(job, { throwOnFailure: false });
  }

  // Fallback across server restarts / TTL expiry: inspect SQLite & disk for the target article
  if (cleanArticleId) {
    const row = stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(cleanArticleId);
    if (!row) throw httpError(404, '文章不存在');
    const existingDisk = findHostedAudioOnDisk(cleanArticleId);
    if (existingDisk && (row.audio_source === 'original' || row.audio_source === 'deepgram_tts')) {
      return {
        status: 'completed',
        action: 'already_exists',
        article_id: cleanArticleId,
        audio_source: row.audio_source,
        duration_sec: row.duration_sec,
        audio_bytes: existingDisk.size,
        article: formatArticleSummary(row),
      };
    }
    return {
      status: 'idle',
      action: 'idle',
      article_id: cleanArticleId,
      audio_source: row.audio_source || '',
      message: '当前文章没有正在进行的音轨任务，且尚未生成托管音轨。',
    };
  }

  throw httpError(404, '音轨任务不存在或已过期（保留 30 分钟）；可传入 article_id 查询文章当前音轨状态');
}

function verifyAudioJobInput(original) {
  const current = stmt('SELECT paragraphs_json, audio_revision FROM articles WHERE id = ?').get(original.id);
  if (!current) throw httpError(404, '文章已被删除，已中止音轨写入');
  if (current.paragraphs_json !== original.paragraphs_json || current.audio_revision !== original.audio_revision) {
    throw httpError(409, '制作期间正文或音轨已更新，请重新制作');
  }
}

async function attachArticleAudioOp({
  articleId,
  stagedAudioId,
  mediaUrl,
  referer,
  userAgent,
  mediaBase64,
  force = false,
  waitSec,
  rawStreamReq,
}) {
  if (!SAFE_ARTICLE_ID_RE.test(articleId)) {
    throw httpError(400, '非法 article_id');
  }
  if (activeAudioUploadByArticle.has(articleId)) {
    throw httpError(409, '该文章正在接收音轨上传，请稍后重试');
  }
  const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
  if (!row) {
    throw httpError(404, '文章不存在');
  }

  sweepAudioJobs();
  const activeJob = activeAudioJobByArticle.get(articleId);
  if (activeJob) {
    if (activeJob.kind !== 'extract') {
      throw httpError(
        409,
        `该文章已有进行中的音轨合成任务（job_id=${activeJob.id}），请先调用 anyread_get_audio_job 等待其完成后再操作`,
      );
    }
    if (rawStreamReq) rawStreamReq.resume();
    logAudioJob('dedup_attach', { job_id: activeJob.id, article_id: articleId, kind: 'extract' });
    await waitForAudioJob(activeJob, resolveAudioWaitMs(waitSec));
    return finalizeOrReturnAudioJob(activeJob, { deduplicated: true, throwOnFailure: true });
  }

  const existingDisk = findHostedAudioOnDisk(articleId);
  if (!force && row.audio_source === 'original' && existingDisk) {
    if (rawStreamReq) rawStreamReq.resume();
    return {
      status: 'completed',
      action: 'already_exists',
      article_id: articleId,
      audio_source: 'original',
      duration_sec: row.duration_sec,
      audio_bytes: existingDisk.size,
      sentence_count: Number(row.sentence_count || 0),
      article: formatArticleSummary(row),
    };
  }

  const paragraphs = parseJsonSafe(row.paragraphs_json, []);
  if (!paragraphs.length) {
    throw httpError(400, '该文章无有效段落，无法执行句子时间轴对齐');
  }

  // Fast path: reuse staged_audio_id from anyread_transcribe_media (0 network download, 0 extra ASR quota!)
  if (stagedAudioId && String(stagedAudioId).trim()) {
    if (rawStreamReq) rawStreamReq.resume();
    const staged = stagedAudioStore.consume(stagedAudioId);
    const alignment = alignTranscript({
      paragraphs,
      asrWords: staged.meta.words,
      audioDurationSec: staged.meta.durationSec,
    });
    const stagedTmp = stageHostedAudioTempFile(articleId, staged.audioPath, staged.meta.ext);

    let updated;
    try {
      updated = withImmediateTx(db, () => {
        verifyAudioJobInput(row);
        const now = Date.now();
        const canonicalPath = `/v1/articles/${articleId}/audio`;
        const upd = stmt(`
          UPDATE articles SET
            audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'original', duration_sec = ?, paragraphs_json = ?, updated_at = ?
          WHERE id = ?
        `).run(canonicalPath, alignment.durationSec, JSON.stringify(alignment.paragraphs), now, articleId);
        if (upd.changes === 0) {
          throw httpError(404, '文章已被删除，已中止音轨写入');
        }
        commitStagedHostedAudioInTx(articleId, stagedTmp.stagePath, stagedTmp.ext);
        return stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
      });
    } finally {
      try { unlinkSync(stagedTmp.stagePath); } catch {}
    }
    staged.cleanup();

    return {
      status: 'completed',
      action: 'attached_from_staged',
      article_id: articleId,
      audio_source: 'original',
      provider_used: staged.meta.providerUsed,
      matched_words: alignment.matchedWords,
      total_words: alignment.totalArticleWords,
      matched_ratio: alignment.matchedRatio,
      duration_sec: alignment.durationSec,
      audio_bytes: stagedTmp.totalBytes,
      sentence_count: alignment.timestamps.length,
      article: formatArticleSummary(updated),
    };
  }

  const speechConfig = getEffectiveSpeechConfig();
  const canGroq = speechConfig?.groqEnabled !== false && Boolean(String(speechConfig?.groqApiKey ?? '').trim());
  const canDeepgram = speechConfig?.deepgramEnabled !== false && Boolean(String(speechConfig?.deepgramApiKey ?? '').trim());
  if (!canGroq && !canDeepgram) {
    const consoleHint = configuredPublicOrigin ? `${configuredPublicOrigin}/console` : '服务端网页控制台 (/console)';
    throw httpError(
      400,
      `服务端尚未配置 Groq 或 Deepgram 密钥。请在 iOS App「设置 → 语音与音轨」开启「同步语音密钥至当前服务端」并保存，或前往 ${consoleHint} 填写密钥后重试。`,
    );
  }

  const hasBase64 = Boolean(String(mediaBase64 ?? '').trim());
  const hasUrl = Boolean(String(mediaUrl ?? '').trim());
  if (!rawStreamReq && !hasBase64 && !hasUrl) {
    throw httpError(400, '请提供 media_url、staged_audio_id 或本地媒体文件');
  }

  assertHeavyAudioCapacity();

  const workDir = createAudioJobWorkDir('attach');
  // Register the job before awaiting the upload. Keep the initiating HTTP request
  // open until its body has been consumed, even when wait_sec is zero.
  let finishUpload;
  const uploadRead = rawStreamReq ? new Promise(resolve => { finishUpload = resolve; }) : null;

  let job;
  try {
    job = startTrackedAudioJob({
      articleId,
      kind: 'extract',
      initialStage: 'downloading',
      runner: async (updateProgress, trackedJob) => {
        try {
          const sourcePath = await acquireSourceMediaIntoDir({
            workDir,
            mediaUrl,
            referer,
            userAgent,
            mediaBase64,
            rawStreamReq,
            signal: trackedJob.signal,
          }).finally(() => finishUpload?.());
          updateProgress({ stage: 'extracting' });
          const extracted = await extractNormalizedAudioTrack({
            inputPath: sourcePath,
            outputDir: workDir,
            baseName: 'extracted',
            signal: trackedJob.signal,
          });
          try { unlinkSync(sourcePath); } catch {}

          updateProgress({ stage: 'aligning' });
          const asr = await transcribeAudioWords({
            audioPath: extracted.audioPath,
            mimeType: extracted.mimeType,
            speechConfig,
            endpoints: getSpeechEndpoints(),
            signal: trackedJob.signal,
          });
          if (trackedJob.signal.aborted) {
            throw httpError(499, '原声抽轨任务已取消');
          }
          const alignment = alignTranscript({
            paragraphs,
            asrWords: asr.words,
            audioDurationSec: extracted.durationSec ?? asr.durationSec,
          });

          updateProgress({ stage: 'saving' });
          if (trackedJob.signal.aborted) {
            throw httpError(499, '原声抽轨任务已取消');
          }
          verifyAudioJobInput(row);
          const stagedTmp = stageHostedAudioTempFile(articleId, extracted.audioPath, extracted.ext);

          let updated;
          try {
            updated = withImmediateTx(db, () => {
              verifyAudioJobInput(row);
              const now = Date.now();
              const canonicalPath = `/v1/articles/${articleId}/audio`;
              const upd = stmt(`
                UPDATE articles SET
                  audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'original', duration_sec = ?, paragraphs_json = ?, updated_at = ?
                WHERE id = ?
              `).run(canonicalPath, alignment.durationSec, JSON.stringify(alignment.paragraphs), now, articleId);
              if (upd.changes === 0) {
                throw httpError(404, '文章已被删除，已中止音轨写入');
              }
              commitStagedHostedAudioInTx(articleId, stagedTmp.stagePath, stagedTmp.ext);
              return stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
            });
          } finally {
            try { unlinkSync(stagedTmp.stagePath); } catch {}
          }

          return {
            action: 'extracted_and_aligned',
            article_id: articleId,
            audio_source: 'original',
            provider_used: asr.providerUsed,
            did_fallback: asr.didFallback,
            matched_words: alignment.matchedWords,
            total_words: alignment.totalArticleWords,
            matched_ratio: alignment.matchedRatio,
            duration_sec: alignment.durationSec,
            audio_bytes: stagedTmp.totalBytes,
            sentence_count: alignment.timestamps.length,
            article: formatArticleSummary(updated),
          };
        } finally {
          rmSync(workDir, RM_WORKDIR_OPTS);
        }
      },
    });
  } catch (err) {
    rmSync(workDir, RM_WORKDIR_OPTS);
    throw err;
  }

  if (uploadRead) await uploadRead;
  await waitForAudioJob(job, resolveAudioWaitMs(waitSec));
  return finalizeOrReturnAudioJob(job, { throwOnFailure: true });
}

async function synthesizeArticleAudioOp({ articleId, voiceId, force = false, waitSec }) {
  if (!SAFE_ARTICLE_ID_RE.test(articleId)) {
    throw httpError(400, '非法 article_id');
  }
  if (activeAudioUploadByArticle.has(articleId)) {
    throw httpError(409, '该文章正在接收音轨上传，请稍后重试');
  }
  const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
  if (!row) {
    throw httpError(404, '文章不存在');
  }

  // Deduplicate in-flight synthesis per article BEFORE touching Deepgram or disk (prevents duplicate TTS billing!)
  sweepAudioJobs();
  const activeJob = activeAudioJobByArticle.get(articleId);
  if (activeJob) {
    if (activeJob.kind !== 'synthesize') {
      throw httpError(
        409,
        `该文章已有进行中的原声抽轨任务（job_id=${activeJob.id}），请先调用 anyread_get_audio_job 等待其完成后再操作`,
      );
    }
    logAudioJob('dedup_attach', { job_id: activeJob.id, article_id: articleId, kind: 'synthesize' });
    await waitForAudioJob(activeJob, resolveAudioWaitMs(waitSec));
    return finalizeOrReturnAudioJob(activeJob, { deduplicated: true, throwOnFailure: true });
  }

  const existingDisk = findHostedAudioOnDisk(articleId);
  if (!force && existingDisk) {
    if (row.audio_source === 'original') {
      throw httpError(409, '该文章已绑定真人原声音轨；如需用拟真神经合成覆盖原声，请显式指定 force: true');
    }
    if (row.audio_source === 'deepgram_tts') {
      return {
        status: 'completed',
        action: 'already_exists',
        article_id: articleId,
        audio_source: 'deepgram_tts',
        duration_sec: row.duration_sec,
        audio_bytes: existingDisk.size,
        sentence_count: Number(row.sentence_count || 0),
        article: formatArticleSummary(row),
      };
    }
  }

  const paragraphs = parseJsonSafe(row.paragraphs_json, []);
  if (!paragraphs.length) {
    throw httpError(400, '该文章无有效正文段落，无法合成拟真音轨');
  }

  const speechConfig = getEffectiveSpeechConfig();
  const dgKey = String(speechConfig?.deepgramApiKey ?? '').trim();
  if (!dgKey || speechConfig?.deepgramEnabled === false) {
    const consoleHint = configuredPublicOrigin ? `${configuredPublicOrigin}/console` : '服务端网页控制台 (/console)';
    throw httpError(
      400,
      `服务端尚未配置 Deepgram API Key。请在 iOS App「设置 → 语音与音轨」开启「同步语音密钥至当前服务端」并保存，或前往 ${consoleHint} 填写密钥后重试。`,
    );
  }

  const resolvedVoice = sanitizeVoiceId(voiceId || speechConfig?.defaultVoiceId);
  const job = startTrackedAudioJob({
    articleId,
    kind: 'synthesize',
    voiceId: resolvedVoice,
    initialStage: 'tts',
    runner: async (updateProgress, trackedJob) => {
      const workDir = createAudioJobWorkDir('tts');
      try {
        const synth = await synthesizeAuraAudio({
          paragraphs,
          voiceId: resolvedVoice,
          speechConfig,
          workDir,
          endpoints: getSpeechEndpoints(),
          onProgress: updateProgress,
          signal: trackedJob.signal,
        });

        updateProgress({ stage: 'saving' });
        if (trackedJob.signal.aborted) {
          throw httpError(499, '拟真音轨合成任务已取消');
        }
        verifyAudioJobInput(row);
        const stagedTmp = stageHostedAudioTempFile(articleId, synth.audioPath, synth.ext);

        let updated;
        try {
          updated = withImmediateTx(db, () => {
            verifyAudioJobInput(row);
            const now = Date.now();
            const canonicalPath = `/v1/articles/${articleId}/audio`;
            const upd = stmt(`
              UPDATE articles SET
                audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'deepgram_tts', duration_sec = ?, paragraphs_json = ?, updated_at = ?
              WHERE id = ?
            `).run(canonicalPath, synth.alignment.durationSec, JSON.stringify(synth.alignment.paragraphs), now, articleId);
            if (upd.changes === 0) {
              throw httpError(404, '文章已被删除，已中止音轨写入');
            }
            commitStagedHostedAudioInTx(articleId, stagedTmp.stagePath, synth.ext);
            return stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
          });
        } finally {
          try { unlinkSync(stagedTmp.stagePath); } catch {}
        }

        return {
          action: 'synthesized',
          article_id: articleId,
          audio_source: 'deepgram_tts',
          voice_id: synth.voiceId,
          chunk_count: synth.chunkCount,
          alignment_engine: synth.alignmentEngine,
          matched_ratio: synth.alignment.matchedRatio,
          duration_sec: synth.alignment.durationSec,
          audio_bytes: stagedTmp.totalBytes,
          sentence_count: synth.alignment.timestamps.length,
          article: formatArticleSummary(updated),
        };
      } finally {
        rmSync(workDir, RM_WORKDIR_OPTS);
      }
    },
  });

  await waitForAudioJob(job, resolveAudioWaitMs(waitSec));
  return finalizeOrReturnAudioJob(job, { throwOnFailure: true });
}

const processMcpJsonRpc = createMcpRpcProcessor({
  getCounts: () => {
    const c = stmt('SELECT (SELECT COUNT(*) FROM articles) AS articles, (SELECT COUNT(*) FROM vocab) AS vocab').get();
    return { articles: Number(c?.articles || 0), vocab: Number(c?.vocab || 0) };
  },
  getSpeechCapabilities: getPublicSpeechCapabilities,
  upsertArticle: upsertNormalizedArticle,
  listArticles: queryArticles,
  getArticle: id => {
    const row = stmt('SELECT * FROM articles WHERE id = ?').get(id);
    if (!row) return null;
    const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(id);
    const detail = formatArticleDetail(row, anns);
    const audioJob = getArticleAudioJobSummary(id);
    if (audioJob) detail.audio_job = audioJob;
    return detail;
  },
  transcribeMedia: transcribeMediaOp,
  attachArticleAudio: attachArticleAudioOp,
  synthesizeArticleAudio: synthesizeArticleAudioOp,
  getAudioJob: getAudioJobOp,
});

// --- OAuth 2.1 Helpers ---
const OAUTH_ALLOWED_SCOPES = new Set(['read', 'ingest']);
const PKCE_S256_CHALLENGE_RE = /^[A-Za-z0-9_-]{43}$/;
const PKCE_VERIFIER_RE = /^[A-Za-z0-9._~-]{43,128}$/;

function isAllowedRedirectUri(uriStr) {
  let u;
  try { u = new URL(uriStr); } catch { return false; }
  if (u.hash || u.username || u.password) return false;
  const proto = u.protocol.toLowerCase();
  if (['javascript:', 'data:', 'vbscript:', 'file:', 'blob:'].includes(proto)) return false;
  if (proto === 'https:') return Boolean(u.hostname);
  if (proto === 'http:') {
    const h = u.hostname.toLowerCase();
    return h === 'localhost' || h === '127.0.0.1' || h === '[::1]';
  }
  // Allow native desktop/mobile custom URI schemes (cursor://, claude://, vscode://, raycast://, etc.)
  return /^[a-z][a-z0-9+.-]*:$/.test(proto);
}

function redirectUriMatches(registeredList, candidate) {
  if (registeredList.includes(candidate)) return true;
  // RFC 8252 Section 7.3: loopback redirect URIs may vary port number
  let cand;
  try { cand = new URL(candidate); } catch { return false; }
  if (cand.hash || cand.username || cand.password) return false;
  const isLoopback = cand.protocol === 'http:' && ['localhost', '127.0.0.1', '[::1]'].includes(cand.hostname.toLowerCase());
  if (!isLoopback) return false;
  return registeredList.some(reg => {
    try {
      const r = new URL(reg);
      return r.protocol === 'http:' && r.hostname.toLowerCase() === cand.hostname.toLowerCase() && r.pathname === cand.pathname;
    } catch {
      return false;
    }
  });
}

function deriveSubmittedBy(clientName) {
  const cleaned = String(clientName || '').toLowerCase().replace(/[^a-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 32);
  return cleaned || 'agent';
}

function parseRequestedOAuthScopes(raw) {
  if (raw === undefined || raw === null) {
    return { ok: true, scopes: ['read', 'ingest'] };
  }
  const joined = Array.isArray(raw) ? raw.join(' ') : String(raw);
  const trimmed = joined.trim();
  if (!trimmed) {
    return { ok: false, error: 'invalid_scope', description: 'Requested scope must not be empty' };
  }
  const tokens = trimmed.split(/[\s,]+/).map(s => s.trim().toLowerCase()).filter(Boolean);
  if (tokens.length === 0 || tokens.some(t => !OAUTH_ALLOWED_SCOPES.has(t))) {
    return { ok: false, error: 'invalid_scope', description: 'Unsupported scope; supported scopes are read and ingest' };
  }
  return { ok: true, scopes: [...new Set(tokens)] };
}

function parseApprovedOAuthScopes(rawApproved, requestedScopes) {
  if (rawApproved === undefined || rawApproved === null) {
    return { ok: false, reason: 'empty' };
  }
  const list = Array.isArray(rawApproved) ? rawApproved : [rawApproved];
  const tokens = list
    .flatMap(v => String(v).split(/[\s,]+/))
    .map(s => s.trim().toLowerCase())
    .filter(Boolean);
  if (tokens.length === 0) {
    return { ok: false, reason: 'empty' };
  }
  const allowedByRequest = new Set(requestedScopes);
  if (tokens.some(t => !OAUTH_ALLOWED_SCOPES.has(t) || !allowedByRequest.has(t))) {
    return { ok: false, reason: 'exceeds_requested' };
  }
  return { ok: true, scopes: [...new Set(tokens)] };
}

function parseStoredOAuthScopesStrict(rawJson) {
  const arr = parseJsonSafe(rawJson, null);
  if (!Array.isArray(arr) || arr.length === 0) return null;
  const normalized = [...new Set(arr.map(v => String(v || '').trim().toLowerCase()).filter(Boolean))];
  if (normalized.length === 0 || normalized.some(s => !OAUTH_ALLOWED_SCOPES.has(s))) return null;
  return normalized;
}

const ALLOWED_OAUTH_RESOURCE_PATHS = new Set(['/', '/mcp', '/read/mcp', '/v1', '/read/v1']);

function validateOAuthResourceIndicator(rawResource, expectedServerOrigin) {
  if (rawResource === undefined || rawResource === null) {
    return { ok: true, resource: '' };
  }
  if (Array.isArray(rawResource)) {
    return { ok: false, error: 'invalid_target', description: 'Multiple resource parameters are not supported' };
  }
  const trimmed = String(rawResource).trim();
  if (!trimmed) {
    return { ok: true, resource: '' };
  }
  let parsed;
  let expected;
  try {
    parsed = new URL(trimmed);
    expected = new URL(expectedServerOrigin);
  } catch {
    return { ok: false, error: 'invalid_target', description: 'Invalid resource indicator URI' };
  }
  const proto = parsed.protocol.toLowerCase();
  if ((proto !== 'https:' && proto !== 'http:') || parsed.hash || parsed.username || parsed.password || parsed.search) {
    return { ok: false, error: 'invalid_target', description: 'Resource indicator must be a bare HTTP(S) URI without fragment, query, or userinfo' };
  }
  if (parsed.origin !== expected.origin) {
    return { ok: false, error: 'invalid_target', description: 'Resource indicator origin does not match this server' };
  }
  const cleanPath = parsed.pathname.length > 1 ? parsed.pathname.replace(/\/+$/, '') : parsed.pathname;
  if (!ALLOWED_OAUTH_RESOURCE_PATHS.has(cleanPath)) {
    return { ok: false, error: 'invalid_target', description: 'Unsupported protected resource path' };
  }
  const canonical = cleanPath === '/' ? parsed.origin : `${parsed.origin}${cleanPath}`;
  return { ok: true, resource: canonical };
}

function enforceOAuthResourceAudience(principal, expectedServerOrigin, endpointGroup) {
  if (!principal || principal.kind !== 'oauth_agent' || !principal.resource) return;
  let bound;
  let expected;
  try {
    bound = new URL(principal.resource);
    expected = new URL(expectedServerOrigin);
  } catch {
    throw httpError(401, 'OAuth 令牌目标资源 (resource) 元数据无效');
  }
  if (bound.origin !== expected.origin) {
    throw httpError(401, 'OAuth 令牌目标资源 (resource) 与当前服务源不匹配');
  }
  const cleanPath = bound.pathname.length > 1 ? bound.pathname.replace(/\/+$/, '') : bound.pathname;
  if (endpointGroup === 'mcp' && (cleanPath === '/v1' || cleanPath === '/read/v1')) {
    throw httpError(403, '该 OAuth 令牌仅限访问 REST API 资源，不可用于 /mcp');
  }
  if (endpointGroup === 'v1' && (cleanPath === '/mcp' || cleanPath === '/read/mcp')) {
    throw httpError(403, '该 OAuth 令牌已绑定至 /mcp 资源，不可跨端点调用 REST API');
  }
}

function signOAuthAuthRequest(fields) {
  const canonical = JSON.stringify([
    fields.clientId,
    fields.redirectUri,
    fields.responseType,
    fields.state,
    fields.codeChallenge,
    fields.codeChallengeMethod,
    fields.requestedScopes.join(' '),
    fields.resource,
  ]);
  return createHmac('sha256', CSRF_SECRET).update(canonical).digest('base64url');
}

function verifyOAuthAuthRequestSig(sig, fields) {
  if (!sig || typeof sig !== 'string') return false;
  const expected = signOAuthAuthRequest(fields);
  const a = Buffer.from(sig);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

function appendQuery(uriStr, params) {
  const u = new URL(uriStr);
  for (const [k, v] of Object.entries(params)) {
    if (v !== undefined && v !== null && v !== '') u.searchParams.set(k, String(v));
  }
  return u.toString();
}

function extractClientAuth(req, body) {
  const auth = String(req.headers.authorization || '');
  const hasBasic = auth.startsWith('Basic ');
  const hasBodySecret = body.client_secret !== undefined && body.client_secret !== '';
  if (hasBasic && hasBodySecret) {
    return { conflict: true, methodUsed: 'conflict', clientId: '', clientSecret: '' };
  }
  if (hasBasic) {
    try {
      const b64 = auth.slice(6).trim();
      if (!b64 || !/^[A-Za-z0-9+/=]+$/.test(b64)) {
        return { malformedBasic: true, methodUsed: 'client_secret_basic', clientId: '', clientSecret: '' };
      }
      const decoded = Buffer.from(b64, 'base64').toString('utf8');
      const idx = decoded.indexOf(':');
      if (idx >= 0) {
        const basicClientId = decodeURIComponent(decoded.slice(0, idx));
        const bodyClientId = String(body.client_id || '').trim();
        if (bodyClientId && bodyClientId !== basicClientId) {
          return { conflict: true, methodUsed: 'conflict', clientId: '', clientSecret: '' };
        }
        return {
          methodUsed: 'client_secret_basic',
          clientId: basicClientId,
          clientSecret: decodeURIComponent(decoded.slice(idx + 1)),
        };
      }
    } catch {}
    return { malformedBasic: true, methodUsed: 'client_secret_basic', clientId: '', clientSecret: '' };
  }
  return {
    methodUsed: hasBodySecret ? 'client_secret_post' : 'none',
    clientId: String(body.client_id || '').trim(),
    clientSecret: hasBodySecret ? String(body.client_secret) : '',
  };
}

function verifyRegisteredOAuthClient(cid, authInfo) {
  if (!cid || authInfo?.conflict || authInfo?.malformedBasic) return null;
  const client = stmt('SELECT * FROM oauth_clients WHERE client_id = ?').get(cid);
  if (!client) return null;
  if (authInfo.clientId && authInfo.clientId !== client.client_id) return null;

  if (client.token_endpoint_auth_method === 'none') {
    if (client.client_secret_hash || authInfo.methodUsed !== 'none' || authInfo.clientSecret) {
      return null;
    }
    return client;
  }

  if (authInfo.methodUsed !== client.token_endpoint_auth_method) return null;
  if (!client.client_secret_hash || !authInfo.clientSecret) return null;
  const cand = Buffer.from(sha256(authInfo.clientSecret), 'hex');
  const stored = Buffer.from(String(client.client_secret_hash), 'hex');
  if (cand.length !== stored.length || !timingSafeEqual(cand, stored)) return null;
  return client;
}

// --- OAuth Discovery, DCR, Consent, Token, Remote MCP & Web Console Handlers ---
const consoleKeyFlashBySession = new Map();
const CONSOLE_KEY_FLASH_TTL_MS = 60_000;

function setConsoleKeyFlash(sessionId, token, label) {
  const now = Date.now();
  for (const [k, v] of consoleKeyFlashBySession.entries()) {
    if (v.expiresAt <= now) consoleKeyFlashBySession.delete(k);
  }
  consoleKeyFlashBySession.set(sessionId, {
    token,
    label,
    expiresAt: now + CONSOLE_KEY_FLASH_TTL_MS,
  });
}

function consumeConsoleKeyFlash(sessionId) {
  const item = consoleKeyFlashBySession.get(sessionId);
  if (!item) return null;
  consoleKeyFlashBySession.delete(sessionId);
  if (item.expiresAt <= Date.now()) return null;
  return item;
}

function resolveMountAndPath(rawPath) {
  if (rawPath === '/read' || rawPath === '/read/') return { mountPrefix: '/read', path: '/' };
  if (rawPath === '/read/mcp') return { mountPrefix: '/read', path: '/mcp' };
  if (
    rawPath === '/.well-known/oauth-protected-resource/read/mcp'
    || rawPath === '/read/.well-known/oauth-protected-resource'
    || rawPath === '/read/.well-known/oauth-protected-resource/mcp'
  ) {
    return { mountPrefix: '/read', path: '/.well-known/oauth-protected-resource/read/mcp' };
  }
  if (
    rawPath === '/.well-known/oauth-authorization-server/read/oauth'
    || rawPath === '/read/.well-known/oauth-authorization-server'
    || rawPath === '/read/.well-known/openid-configuration'
    || rawPath === '/read/oauth/.well-known/oauth-authorization-server'
    || rawPath === '/read/oauth/.well-known/openid-configuration'
  ) {
    return { mountPrefix: '/read', path: '/.well-known/oauth-authorization-server/read/oauth' };
  }
  if (rawPath.startsWith('/read/oauth/')) return { mountPrefix: '/read', path: rawPath.slice('/read'.length) };
  if (rawPath === '/read/console' || rawPath.startsWith('/read/console/')) {
    return { mountPrefix: '/read', path: rawPath.slice('/read'.length) };
  }
  return { mountPrefix: '', path: rawPath };
}

function revokeTokenGrantById(targetId, now = Date.now()) {
  const cleanId = String(targetId || '').trim();
  if (!cleanId) return { accessRevoked: 0, refreshRevoked: 0 };
  return withImmediateTx(db, () => {
    let accessRevoked = stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, cleanId).changes;
    const linked = stmt(
      'SELECT access_token_id FROM oauth_refresh_tokens WHERE (id = ? OR access_token_id = ?) AND access_token_id IS NOT NULL',
    ).all(cleanId, cleanId);
    const refreshRevoked = stmt(
      'UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE (access_token_id = ? OR id = ?) AND revoked_at IS NULL',
    ).run(now, cleanId, cleanId).changes;
    for (const row of linked) {
      if (row.access_token_id && row.access_token_id !== cleanId) {
        accessRevoked += stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, row.access_token_id).changes;
      }
    }
    return { accessRevoked, refreshRevoked };
  });
}

function listActiveConsolePrincipals(now = Date.now()) {
  const rows = stmt(`
    SELECT
      at.id,
      at.label,
      at.scopes,
      at.default_submitted_by,
      at.kind,
      at.created_at,
      at.last_used_at,
      at.expires_at,
      (
        SELECT rt.id
        FROM oauth_refresh_tokens rt
        WHERE rt.access_token_id = at.id
          AND rt.revoked_at IS NULL
          AND rt.expires_at > ?
        ORDER BY rt.expires_at DESC
        LIMIT 1
      ) AS refresh_token_id,
      (
        SELECT rt.scopes_json
        FROM oauth_refresh_tokens rt
        WHERE rt.access_token_id = at.id
          AND rt.revoked_at IS NULL
          AND rt.expires_at > ?
        ORDER BY rt.expires_at DESC
        LIMIT 1
      ) AS refresh_scopes_json,
      0 AS is_orphan_refresh
    FROM access_tokens at
    WHERE at.revoked_at IS NULL
      AND (
        at.expires_at IS NULL
        OR at.expires_at > ?
        OR EXISTS (
          SELECT 1
          FROM oauth_refresh_tokens rt
          WHERE rt.access_token_id = at.id
            AND rt.revoked_at IS NULL
            AND rt.expires_at > ?
        )
      )
  `).all(now, now, now, now);

  const orphanRefreshRows = stmt(`
    SELECT
      rt.id,
      rt.label,
      rt.scopes_json AS scopes,
      rt.default_submitted_by,
      'oauth_agent' AS kind,
      rt.created_at,
      at.last_used_at AS last_used_at,
      at.expires_at AS expires_at,
      rt.id AS refresh_token_id,
      rt.scopes_json AS refresh_scopes_json,
      1 AS is_orphan_refresh
    FROM oauth_refresh_tokens rt
    LEFT JOIN access_tokens at ON at.id = rt.access_token_id
    WHERE rt.revoked_at IS NULL
      AND rt.expires_at > ?
      AND (at.id IS NULL OR at.revoked_at IS NOT NULL)
  `).all(now);

  const combined = [...rows, ...orphanRefreshRows].map(t => {
    const baseScopes = parseJsonSafe(t.scopes, []);
    const rtScopes = t.refresh_scopes_json ? parseJsonSafe(t.refresh_scopes_json, []) : [];
    const mergedScopes = [...new Set([
      ...(Array.isArray(baseScopes) ? baseScopes : []),
      ...(Array.isArray(rtScopes) ? rtScopes : []),
    ])];
    return {
      ...t,
      scopes: mergedScopes,
      access_expired: t.is_orphan_refresh ? true : Boolean(!t.expires_at ? false : t.expires_at <= now),
      refresh_active: Boolean(t.refresh_token_id),
    };
  });
  combined.sort((a, b) => Number(b.last_used_at || b.created_at || 0) - Number(a.last_used_at || a.created_at || 0));
  return combined;
}

async function handleOAuthAndMcp(req, res, url, rawPath, method) {
  const { mountPrefix, path } = resolveMountAndPath(rawPath);
  const origin = publicOriginFor(req);
  const mcpUrl = `${origin}${mountPrefix}/mcp`;
  const prmUrl = `${origin}/.well-known/oauth-protected-resource${mountPrefix}/mcp`;
  const consoleBase = `${mountPrefix}/console`;
  const oauthAuthorizePath = `${mountPrefix}/oauth/authorize`;

  // CORS preflight for well-known, oauth token/register/revoke, and /mcp
  if (method === 'OPTIONS' && (path.startsWith('/.well-known/') || path === '/mcp' || path.startsWith('/oauth/'))) {
    res.writeHead(204, corsHeaders());
    res.end();
    return true;
  }

  // 1. RFC 9728 Protected Resource Metadata
  if (
    method === 'GET' &&
    (path === '/.well-known/oauth-protected-resource' ||
      path === '/.well-known/oauth-protected-resource/mcp' ||
      path === '/.well-known/oauth-protected-resource/read/mcp')
  ) {
    json(res, 200, {
      resource: mcpUrl,
      authorization_servers: [mountPrefix === '/read' ? `${origin}/read/oauth` : origin],
      scopes_supported: ['read', 'ingest'],
      bearer_methods_supported: ['header'],
      resource_name: 'Any Read MCP',
    }, corsHeaders());
    return true;
  }

  // 2. RFC 8414 Authorization Server Metadata (+ OIDC discovery fallback)
  if (
    method === 'GET' &&
    (path === '/.well-known/oauth-authorization-server' ||
      path === '/.well-known/oauth-authorization-server/oauth' ||
      path === '/.well-known/oauth-authorization-server/read/oauth' ||
      path === '/.well-known/openid-configuration')
  ) {
    const asPrefix = mountPrefix;
    const asIssuer = path === '/.well-known/oauth-authorization-server/read/oauth' ? `${origin}/read/oauth` : origin;
    json(res, 200, {
      issuer: asIssuer,
      authorization_endpoint: `${origin}${asPrefix}/oauth/authorize`,
      token_endpoint: `${origin}${asPrefix}/oauth/token`,
      registration_endpoint: `${origin}${asPrefix}/oauth/register`,
      revocation_endpoint: `${origin}${asPrefix}/oauth/revoke`,
      response_types_supported: ['code'],
      response_modes_supported: ['query'],
      grant_types_supported: ['authorization_code', 'refresh_token'],
      token_endpoint_auth_methods_supported: ['none', 'client_secret_post', 'client_secret_basic'],
      code_challenge_methods_supported: ['S256'],
      scopes_supported: ['read', 'ingest'],
      service_documentation: `${origin}${asPrefix}/console`,
    }, corsHeaders());
    return true;
  }

  // 3. RFC 7591 Dynamic Client Registration
  if (method === 'POST' && path === '/oauth/register') {
    const ip = clientIp(req);
    if (!consumeDcrQuota(ip)) {
      json(res, 429, { error: 'too_many_requests', error_description: '动态客户端注册过于频繁' }, corsHeaders());
      return true;
    }
    const body = await readFormOrJSON(req, 64 * 1024);
    const redirectUris = Array.isArray(body.redirect_uris) ? body.redirect_uris.map(String) : [];
    if (redirectUris.length === 0 || redirectUris.length > 10 || !redirectUris.every(isAllowedRedirectUri)) {
      json(res, 400, { error: 'invalid_redirect_uri', error_description: 'redirect_uris 必须为合法 HTTPS、localhost 或应用协议回调地址' }, corsHeaders());
      return true;
    }
    const clientName = String(body.client_name || 'MCP Agent').trim().slice(0, 80) || 'MCP Agent';
    const authMethod = ['none', 'client_secret_post', 'client_secret_basic'].includes(body.token_endpoint_auth_method)
      ? body.token_endpoint_auth_method
      : 'none';
    const clientId = randomToken('ar_cli_', 16);
    const clientSecret = authMethod === 'none' ? undefined : randomToken('ar_sec_', 24);
    const now = Date.now();

    // Keep table bounded: ONLY prune unused clients that have zero active tokens (never cascade-delete authorized agents!)
    let countRow = stmt('SELECT COUNT(*) AS cnt FROM oauth_clients').get();
    if (Number(countRow?.cnt || 0) >= 500) {
      stmt(`
        DELETE FROM oauth_clients WHERE client_id IN (
          SELECT c.client_id FROM oauth_clients c
          WHERE NOT EXISTS (
            SELECT 1 FROM access_tokens at WHERE at.client_id = c.client_id AND at.revoked_at IS NULL
          )
          AND NOT EXISTS (
            SELECT 1 FROM oauth_refresh_tokens rt WHERE rt.client_id = c.client_id AND rt.revoked_at IS NULL
          )
          ORDER BY COALESCE(c.last_used_at, c.created_at) ASC
          LIMIT 150
        )
      `).run();
      countRow = stmt('SELECT COUNT(*) AS cnt FROM oauth_clients').get();
      if (Number(countRow?.cnt || 0) >= 500) {
        json(res, 429, { error: 'too_many_requests', error_description: '已注册客户端数量达到上限，请先在控制台清理不用的授权' }, corsHeaders());
        return true;
      }
    }

    stmt(`
      INSERT INTO oauth_clients (client_id, client_secret_hash, client_name, redirect_uris_json, token_endpoint_auth_method, created_at)
      VALUES (?, ?, ?, ?, ?, ?)
    `).run(clientId, clientSecret ? sha256(clientSecret) : null, clientName, JSON.stringify(redirectUris), authMethod, now);

    const payload = {
      client_id: clientId,
      client_id_issued_at: Math.floor(now / 1000),
      client_name: clientName,
      redirect_uris: redirectUris,
      grant_types: ['authorization_code', 'refresh_token'],
      response_types: ['code'],
      token_endpoint_auth_method: authMethod,
      scope: 'read ingest',
    };
    if (clientSecret) {
      payload.client_secret = clientSecret;
      payload.client_secret_expires_at = 0;
    }
    json(res, 201, payload, corsHeaders());
    return true;
  }

  // 4. OAuth 2.1 Authorization & Browser Consent Page
  if ((method === 'GET' || method === 'POST') && path === '/oauth/authorize') {
    const params = method === 'GET' ? Object.fromEntries(url.searchParams.entries()) : await readFormOrJSON(req, 32 * 1024);
    const clientId = String(params.client_id || '').trim();
    const redirectUri = String(params.redirect_uri || '').trim();
    const responseType = String(params.response_type || '').trim();
    const state = String(params.state || '');
    const codeChallenge = String(params.code_challenge || '').trim();
    const codeChallengeMethod = String(params.code_challenge_method || '').trim();
    const resource = String(params.resource || '').trim();

    const client = clientId ? stmt('SELECT * FROM oauth_clients WHERE client_id = ?').get(clientId) : null;
    if (!client) {
      html(res, 400, renderErrorPage({ title: '未知的 Agent 客户端', message: 'client_id 未注册，请返回客户端重试。', mountPrefix }));
      return true;
    }
    const registeredUris = parseJsonSafe(client.redirect_uris_json, []);
    if (!redirectUri || !redirectUriMatches(registeredUris, redirectUri)) {
      html(res, 400, renderErrorPage({ title: '回调地址不匹配', message: 'redirect_uri 与客户端注册信息不符，已拒绝授权。', mountPrefix }));
      return true;
    }
    if (responseType !== 'code') {
      redirect(res, appendQuery(redirectUri, { error: 'unsupported_response_type', state }));
      return true;
    }
    if (!PKCE_S256_CHALLENGE_RE.test(codeChallenge) || codeChallengeMethod !== 'S256') {
      redirect(res, appendQuery(redirectUri, { error: 'invalid_request', error_description: 'PKCE S256 (43-char base64url challenge) required', state }));
      return true;
    }

    const resourceCheck = validateOAuthResourceIndicator(params.resource, origin);
    if (!resourceCheck.ok) {
      redirect(res, appendQuery(redirectUri, {
        error: resourceCheck.error,
        error_description: resourceCheck.description,
        state,
      }));
      return true;
    }
    const normalizedResource = resourceCheck.resource;

    const rawRequestedScope = method === 'GET'
      ? params.scope
      : (params.requested_scope !== undefined ? params.requested_scope : params.scope);
    const parsedRequested = parseRequestedOAuthScopes(rawRequestedScope);
    if (!parsedRequested.ok) {
      redirect(res, appendQuery(redirectUri, {
        error: parsedRequested.error,
        error_description: parsedRequested.description,
        state,
      }));
      return true;
    }
    const requestedScopes = parsedRequested.scopes;

    const sigFields = {
      clientId,
      redirectUri,
      responseType,
      state,
      codeChallenge,
      codeChallengeMethod,
      requestedScopes,
      resource: normalizedResource,
    };
    if (method === 'POST' && !verifyOAuthAuthRequestSig(params.auth_req_sig, sigFields)) {
      html(res, 403, renderErrorPage({ title: '授权请求校验失败', message: '授权上下文签名无效或已被篡改，请返回客户端重新发起授权。', mountPrefix }));
      return true;
    }
    const authReqSig = signOAuthAuthRequest(sigFields);

    const oauthHidden = {
      client_id: clientId,
      redirect_uri: redirectUri,
      response_type: responseType,
      state,
      code_challenge: codeChallenge,
      code_challenge_method: codeChallengeMethod,
      requested_scope: requestedScopes.join(' '),
      auth_req_sig: authReqSig,
      resource: normalizedResource,
    };

    let redirectHost = redirectUri;
    try {
      const u = new URL(redirectUri);
      redirectHost = `${u.protocol}//${u.host}${u.pathname}`;
    } catch {}

    let session = getWebSession(req);
    let setCookieHeader = null;

    // Handle inline setup/login submission on /oauth/authorize or /read/oauth/authorize
    if (method === 'POST' && (params.auth_action === 'login' || params.auth_action === 'setup')) {
      const needSetupToken = isSetupTokenRequiredFor(req);
      const ownerReady = isOwnerInitialized();
      if (!verifyAnonCsrf(params.csrf_token)) {
        html(res, 403, renderAuthPage({
          initialized: ownerReady,
          setupTokenRequired: needSetupToken,
          actionPath: oauthAuthorizePath,
          hiddenFields: oauthHidden,
          csrfToken: mintAnonCsrf(),
          error: '页面已过期，请重新提交。',
          subtitle: `授权「${client.client_name}」接入 Any Read 前请先验证身份。`,
        }));
        return true;
      }
      const username = normalizeUsername(params.username);
      const password = String(params.password || '');
      try {
        let user;
        if (params.auth_action === 'setup') {
          if (password !== String(params.password_confirm || '')) {
            throw httpError(400, '两次输入的密码不一致');
          }
          user = await registerOwnerUser(username, password, params.setup_token, clientIp(req), needSetupToken);
        } else {
          user = await authenticateOwnerUser(username, password, clientIp(req));
        }
        const created = createWebSession(user.id);
        session = { id: created.id, userId: user.id, username: user.username, csrfToken: created.csrfToken };
        setCookieHeader = buildSessionCookie(created.raw, origin, false);
      } catch (e) {
        const nowInit = isOwnerInitialized();
        html(res, e?.status || 400, renderAuthPage({
          initialized: nowInit,
          setupTokenRequired: isSetupTokenRequiredFor(req),
          actionPath: oauthAuthorizePath,
          hiddenFields: oauthHidden,
          csrfToken: mintAnonCsrf(),
          error: e?.message || '认证失败',
          subtitle: `授权「${client.client_name}」接入 Any Read 前请先验证身份。`,
        }));
        return true;
      }
    }

    // If still not logged in, render setup or login page
    if (!session) {
      const ownerReady = isOwnerInitialized();
      html(res, 200, renderAuthPage({
        initialized: ownerReady,
        setupTokenRequired: isSetupTokenRequiredFor(req),
        actionPath: oauthAuthorizePath,
        hiddenFields: oauthHidden,
        csrfToken: mintAnonCsrf(),
        subtitle: `授权「${client.client_name}」接入 Any Read 前请先验证身份。`,
      }));
      return true;
    }

    // Handle consent approve / deny submission
    if (method === 'POST' && (params.decision === 'approve' || params.decision === 'deny')) {
      const a = Buffer.from(String(params.csrf_token || ''));
      const b = Buffer.from(session.csrfToken);
      if (a.length !== b.length || !timingSafeEqual(a, b)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: 'CSRF 校验未通过，请刷新后重试。', mountPrefix }));
        return true;
      }
      if (params.decision === 'deny') {
        redirect(res, appendQuery(redirectUri, { error: 'access_denied', error_description: 'User denied access', state }));
        return true;
      }
      const approvedCheck = parseApprovedOAuthScopes(params.approved_scope, requestedScopes);
      if (!approvedCheck.ok) {
        if (approvedCheck.reason === 'empty') {
          html(res, 400, renderConsentPage({
            username: session.username,
            clientName: client.client_name,
            redirectHost,
            requestedScopes,
            defaultSubmittedBy: String(params.submitted_by || '').trim().slice(0, 40) || deriveSubmittedBy(client.client_name),
            hiddenFields: oauthHidden,
            csrfToken: session.csrfToken,
            error: '请至少勾选一项要授予的权限，或点击「拒绝」取消授权。',
            mountPrefix,
            actionPath: oauthAuthorizePath,
          }));
          return true;
        }
        html(res, 400, renderErrorPage({ title: '授权范围非法', message: '批准的权限超出了客户端申请的范围，已拒绝授权。', mountPrefix }));
        return true;
      }
      const grantedScopes = approvedCheck.scopes;
      const submittedBy = String(params.submitted_by || '').trim().slice(0, 40) || deriveSubmittedBy(client.client_name);
      const rawCode = randomToken('ar_code_', 24);
      const now = Date.now();
      withImmediateTx(db, () => {
        stmt('DELETE FROM oauth_codes WHERE expires_at < ?').run(now);
        stmt(`
          INSERT INTO oauth_codes (
            code_hash, client_id, user_id, redirect_uri, code_challenge, code_challenge_method,
            scopes_json, default_submitted_by, resource, created_at, expires_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(
          sha256(rawCode), client.client_id, session.userId, redirectUri, codeChallenge, codeChallengeMethod,
          JSON.stringify(grantedScopes), submittedBy, normalizedResource, now, now + OAUTH_CODE_TTL_MS,
        );
        stmt('UPDATE oauth_clients SET last_used_at = ? WHERE client_id = ?').run(now, client.client_id);
      });
      redirect(res, appendQuery(redirectUri, { code: rawCode, state }));
      return true;
    }

    // Render Consent Page
    const headers = setCookieHeader ? { 'set-cookie': setCookieHeader } : {};
    html(res, 200, renderConsentPage({
      username: session.username,
      clientName: client.client_name,
      redirectHost,
      requestedScopes,
      defaultSubmittedBy: deriveSubmittedBy(client.client_name),
      hiddenFields: oauthHidden,
      csrfToken: session.csrfToken,
      mountPrefix,
      actionPath: oauthAuthorizePath,
    }), headers);
    return true;
  }

  // 5. OAuth 2.1 Token Endpoint (authorization_code + refresh_token)
  if (method === 'POST' && path === '/oauth/token') {
    const ip = clientIp(req);
    if (isAuthAttemptRateLimited(ip, 30)) {
      json(res, 429, { error: 'too_many_requests', error_description: 'Too many failed token attempts' }, corsHeaders());
      return true;
    }
    const body = await readFormOrJSON(req, 64 * 1024);
    const grantType = String(body.grant_type || '').trim();
    const authInfo = extractClientAuth(req, body);
    if (authInfo.conflict) {
      json(res, 400, { error: 'invalid_request', error_description: 'Multiple or conflicting client authentication parameters' }, corsHeaders());
      return true;
    }
    if (authInfo.malformedBasic) {
      recordAuthFailure(ip);
      json(
        res,
        401,
        { error: 'invalid_client', error_description: 'Malformed HTTP Basic authentication header' },
        corsHeaders({ 'www-authenticate': 'Basic realm="Any Read OAuth"' }),
      );
      return true;
    }

    const sendInvalidClient = expectedMethod => {
      recordAuthFailure(ip);
      const extra = expectedMethod === 'client_secret_basic' || authInfo.methodUsed === 'client_secret_basic'
        ? { 'www-authenticate': 'Basic realm="Any Read OAuth"' }
        : {};
      json(res, 401, { error: 'invalid_client', error_description: 'Client authentication failed' }, corsHeaders(extra));
    };

    if (grantType === 'authorization_code') {
      const code = String(body.code || '').trim();
      const redirectUri = String(body.redirect_uri || '').trim();
      const codeVerifier = String(body.code_verifier || '').trim();
      if (!code || !redirectUri || !PKCE_VERIFIER_RE.test(codeVerifier)) {
        json(res, 400, { error: 'invalid_request', error_description: 'Missing or invalid code, redirect_uri, or PKCE code_verifier' }, corsHeaders());
        return true;
      }

      const codeHash = sha256(code);
      const row = stmt('SELECT * FROM oauth_codes WHERE code_hash = ?').get(codeHash);
      if (!row || row.used_at !== null || row.expires_at < Date.now()) {
        recordAuthFailure(ip);
        json(res, 400, { error: 'invalid_grant', error_description: 'Authorization code invalid, expired, or already used' }, corsHeaders());
        return true;
      }

      const effectiveClientId = authInfo.clientId || row.client_id;
      if (effectiveClientId !== row.client_id) {
        recordAuthFailure(ip);
        json(res, 400, { error: 'invalid_grant', error_description: 'client_id mismatch' }, corsHeaders());
        return true;
      }
      const clientRow = stmt('SELECT token_endpoint_auth_method FROM oauth_clients WHERE client_id = ?').get(effectiveClientId);
      const client = verifyRegisteredOAuthClient(effectiveClientId, authInfo);
      if (!client) {
        sendInvalidClient(clientRow?.token_endpoint_auth_method);
        return true;
      }
      if (redirectUri !== row.redirect_uri) {
        recordAuthFailure(ip);
        json(res, 400, { error: 'invalid_grant', error_description: 'redirect_uri mismatch' }, corsHeaders());
        return true;
      }

      const tokenResCheck = validateOAuthResourceIndicator(body.resource, origin);
      if (!tokenResCheck.ok) {
        json(res, 400, { error: tokenResCheck.error, error_description: tokenResCheck.description }, corsHeaders());
        return true;
      }
      const authorizedResource = String(row.resource || '');
      if (authorizedResource && tokenResCheck.resource && tokenResCheck.resource !== authorizedResource) {
        json(res, 400, { error: 'invalid_target', error_description: 'Requested resource does not match authorized resource' }, corsHeaders());
        return true;
      }
      const effectiveResource = authorizedResource || tokenResCheck.resource || '';

      // PKCE S256 check
      const computedChallenge = sha256Base64Url(codeVerifier);
      const ca = Buffer.from(computedChallenge);
      const cb = Buffer.from(row.code_challenge);
      if (ca.length !== cb.length || !timingSafeEqual(ca, cb)) {
        recordAuthFailure(ip);
        json(res, 400, { error: 'invalid_grant', error_description: 'PKCE code_verifier mismatch' }, corsHeaders());
        return true;
      }

      const scopes = parseStoredOAuthScopesStrict(row.scopes_json);
      if (!scopes) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Stored authorization scopes invalid' }, corsHeaders());
        return true;
      }

      // Atomically consume single-use code & mint paired access + refresh tokens
      const now = Date.now();
      const minted = withImmediateTx(db, () => {
        const consumed = stmt('UPDATE oauth_codes SET used_at = ? WHERE code_hash = ? AND used_at IS NULL AND expires_at >= ?').run(
          now,
          codeHash,
          now,
        );
        if (consumed.changes !== 1) return null;

        const access = issueAccessToken({
          kind: 'oauth_agent',
          label: client.client_name,
          scopes,
          defaultSubmittedBy: row.default_submitted_by,
          clientId: client.client_id,
          userId: row.user_id,
          ttlMs: OAUTH_ACCESS_TTL_SEC * 1000,
          resource: effectiveResource,
        });
        const rawRefresh = randomToken('arr_', 32);
        stmt(`
          INSERT INTO oauth_refresh_tokens (
            id, token_hash, access_token_id, client_id, user_id, label, scopes_json,
            default_submitted_by, resource, created_at, expires_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(
          randomUUID(), sha256(rawRefresh), access.id, client.client_id, row.user_id, client.client_name,
          JSON.stringify(scopes), row.default_submitted_by, effectiveResource, now, now + OAUTH_REFRESH_TTL_MS,
        );
        stmt('UPDATE oauth_clients SET last_used_at = ? WHERE client_id = ?').run(now, client.client_id);
        return { accessRaw: access.raw, rawRefresh };
      });
      if (!minted) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Authorization code already consumed' }, corsHeaders());
        return true;
      }

      json(res, 200, {
        access_token: minted.accessRaw,
        token_type: 'Bearer',
        expires_in: OAUTH_ACCESS_TTL_SEC,
        refresh_token: minted.rawRefresh,
        scope: scopes.join(' '),
      }, corsHeaders());
      return true;
    }

    if (grantType === 'refresh_token') {
      const rawRefresh = String(body.refresh_token || '').trim();
      if (!rawRefresh) {
        json(res, 400, { error: 'invalid_request', error_description: 'Missing refresh_token' }, corsHeaders());
        return true;
      }
      const rtHash = sha256(rawRefresh);
      const rt = stmt('SELECT * FROM oauth_refresh_tokens WHERE token_hash = ?').get(rtHash);
      if (!rt || rt.revoked_at !== null || rt.expires_at < Date.now()) {
        recordAuthFailure(ip);
        json(res, 400, { error: 'invalid_grant', error_description: 'Refresh token invalid or expired' }, corsHeaders());
        return true;
      }
      const effectiveClientId = authInfo.clientId || rt.client_id;
      const clientRow = stmt('SELECT token_endpoint_auth_method FROM oauth_clients WHERE client_id = ?').get(rt.client_id);
      if (effectiveClientId !== rt.client_id || !verifyRegisteredOAuthClient(rt.client_id, authInfo)) {
        sendInvalidClient(clientRow?.token_endpoint_auth_method);
        return true;
      }

      const grantedScopes = parseStoredOAuthScopesStrict(rt.scopes_json);
      if (!grantedScopes) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Refresh token scopes invalid' }, corsHeaders());
        return true;
      }

      let effectiveScopes = grantedScopes;
      if (body.scope !== undefined) {
        const downscopeCheck = parseRequestedOAuthScopes(body.scope);
        if (!downscopeCheck.ok || downscopeCheck.scopes.some(s => !grantedScopes.includes(s))) {
          json(res, 400, { error: 'invalid_scope', error_description: 'Requested scope exceeds originally granted scope' }, corsHeaders());
          return true;
        }
        effectiveScopes = downscopeCheck.scopes;
      }

      const refreshResCheck = validateOAuthResourceIndicator(body.resource, origin);
      if (!refreshResCheck.ok) {
        json(res, 400, { error: refreshResCheck.error, error_description: refreshResCheck.description }, corsHeaders());
        return true;
      }
      const boundRtResource = String(rt.resource || '');
      if (boundRtResource && refreshResCheck.resource && refreshResCheck.resource !== boundRtResource) {
        json(res, 400, { error: 'invalid_target', error_description: 'Requested resource does not match refresh token resource binding' }, corsHeaders());
        return true;
      }
      const effectiveRtResource = boundRtResource || refreshResCheck.resource || '';

      const now = Date.now();
      const rotatedTokens = withImmediateTx(db, () => {
        const rotated = stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL AND expires_at >= ?').run(
          now,
          rt.id,
          now,
        );
        if (rotated.changes !== 1) return null;
        if (rt.access_token_id) {
          stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, rt.access_token_id);
        }

        const access = issueAccessToken({
          kind: 'oauth_agent',
          label: rt.label,
          scopes: effectiveScopes,
          defaultSubmittedBy: rt.default_submitted_by,
          clientId: rt.client_id,
          userId: rt.user_id,
          ttlMs: OAUTH_ACCESS_TTL_SEC * 1000,
          resource: effectiveRtResource,
        });
        const nextRefresh = randomToken('arr_', 32);
        stmt(`
          INSERT INTO oauth_refresh_tokens (
            id, token_hash, access_token_id, client_id, user_id, label, scopes_json,
            default_submitted_by, resource, created_at, expires_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(
          randomUUID(), sha256(nextRefresh), access.id, rt.client_id, rt.user_id, rt.label,
          JSON.stringify(grantedScopes), rt.default_submitted_by, effectiveRtResource, now, now + OAUTH_REFRESH_TTL_MS,
        );
        stmt('UPDATE oauth_clients SET last_used_at = ? WHERE client_id = ?').run(now, rt.client_id);
        return { accessRaw: access.raw, nextRefresh };
      });
      if (!rotatedTokens) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Refresh token already rotated' }, corsHeaders());
        return true;
      }

      json(res, 200, {
        access_token: rotatedTokens.accessRaw,
        token_type: 'Bearer',
        expires_in: OAUTH_ACCESS_TTL_SEC,
        refresh_token: rotatedTokens.nextRefresh,
        scope: effectiveScopes.join(' '),
      }, corsHeaders());
      return true;
    }

    json(res, 400, { error: 'unsupported_grant_type' }, corsHeaders());
    return true;
  }

  // 6. RFC 7009 Token Revocation
  if (method === 'POST' && path === '/oauth/revoke') {
    const body = await readFormOrJSON(req, 16 * 1024);
    const authInfo = extractClientAuth(req, body);
    if (authInfo.conflict) {
      json(res, 400, { error: 'invalid_request', error_description: 'Multiple client authentication parameters' }, corsHeaders());
      return true;
    }
    if (authInfo.malformedBasic) {
      json(
        res,
        401,
        { error: 'invalid_client', error_description: 'Malformed HTTP Basic authentication header' },
        corsHeaders({ 'www-authenticate': 'Basic realm="Any Read OAuth"' }),
      );
      return true;
    }
    const token = String(body.token || '').trim();
    if (token) {
      const h = sha256(token);
      const now = Date.now();
      const revokeCheck = withImmediateTx(db, () => {
        const at = stmt('SELECT id, client_id FROM access_tokens WHERE token_hash = ?').get(h);
        const rt = stmt('SELECT id, access_token_id, client_id FROM oauth_refresh_tokens WHERE token_hash = ?').get(h);
        const ownerClientId = at?.client_id || rt?.client_id || null;
        if (ownerClientId) {
          const clientRow = stmt('SELECT token_endpoint_auth_method FROM oauth_clients WHERE client_id = ?').get(ownerClientId);
          if (clientRow && clientRow.token_endpoint_auth_method !== 'none') {
            if (!verifyRegisteredOAuthClient(ownerClientId, authInfo)) {
              return { unauthorizedBasic: clientRow.token_endpoint_auth_method === 'client_secret_basic', invalidClient: true };
            }
          } else if (authInfo.clientId && authInfo.clientId !== ownerClientId) {
            return { noop: true };
          }
        }
        if (at) {
          stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, at.id);
          stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE access_token_id = ? AND revoked_at IS NULL').run(now, at.id);
        }
        if (rt) {
          stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, rt.id);
          if (rt.access_token_id) {
            stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, rt.access_token_id);
          }
        }
        return { ok: true };
      });
      if (revokeCheck.invalidClient) {
        const extra = revokeCheck.unauthorizedBasic ? { 'www-authenticate': 'Basic realm="Any Read OAuth"' } : {};
        json(res, 401, { error: 'invalid_client', error_description: 'Client authentication failed' }, corsHeaders(extra));
        return true;
      }
    }
    res.writeHead(200, corsHeaders({ 'cache-control': 'no-store' }));
    res.end();
    return true;
  }

  // 7. Remote Streamable HTTP MCP Endpoint (/mcp & /read/mcp)
  if (path === '/mcp') {
    if (method === 'GET') {
      const hdrs = prepareEarlyErrorConnection(req, res, 405, corsHeaders({ allow: 'POST, DELETE, OPTIONS', 'cache-control': 'no-store' }));
      res.writeHead(405, hdrs);
      res.end();
      return true;
    }
    if (method === 'DELETE') {
      res.writeHead(204, corsHeaders({ 'cache-control': 'no-store' }));
      res.end();
      return true;
    }
    if (method !== 'POST') {
      const hdrs = prepareEarlyErrorConnection(req, res, 405, corsHeaders({ allow: 'POST, DELETE, OPTIONS' }));
      res.writeHead(405, hdrs);
      res.end();
      return true;
    }

    let principal;
    try {
      principal = authenticateBearer(req);
      enforceOAuthResourceAudience(principal, origin, 'mcp');
    } catch (e) {
      const status = e?.status === 429 ? 429 : (e?.status === 403 ? 403 : 401);
      const wwwAuth = `Bearer realm="Any Read MCP", resource_metadata="${prmUrl}", scope="read ingest"`;
      json(
        res,
        status,
        {
          error: status === 429 ? 'too_many_requests' : (status === 403 ? 'insufficient_scope' : 'unauthorized'),
          error_description: e?.message || 'Bearer token required',
        },
        corsHeaders(status === 401 ? { 'www-authenticate': wwwAuth } : {}),
      );
      return true;
    }

    const canIngestMcp = principal.scopes.includes('admin') || principal.scopes.includes('ingest');

    let payload;
    let payloadBytes = 0;
    try {
      ({ parsed: payload, byteLength: payloadBytes } = await readHeavyCapableJSON(req, {
        allowHeavy: canIngestMcp,
      }));
    } catch (e) {
      if (e?.status === 429) {
        json(res, 429, { error: 'too_many_requests', error_description: e.message }, corsHeaders());
        return true;
      }
      throw e;
    }

    if (Array.isArray(payload)) {
      if (payload.length === 0) {
        json(
          res,
          200,
          { jsonrpc: '2.0', id: null, error: { code: -32600, message: 'Invalid Request: empty batch' } },
          corsHeaders(),
        );
        return true;
      }
      if (payload.length > MAX_MCP_BATCH_SIZE) {
        json(
          res,
          200,
          { jsonrpc: '2.0', id: null, error: { code: -32600, message: `Invalid Request: batch size exceeds ${MAX_MCP_BATCH_SIZE}` } },
          corsHeaders(),
        );
        return true;
      }
    }

    const messages = Array.isArray(payload) ? payload : [payload];
    if (payloadBytes > MAX_BODY_BYTES) {
      const allowedHeavyMediaCall =
        !Array.isArray(payload) &&
        payload &&
        typeof payload === 'object' &&
        payload.method === 'tools/call' &&
        (payload.params?.name === 'anyread_transcribe_media' || payload.params?.name === 'anyread_attach_article_audio');
      if (!allowedHeavyMediaCall) {
        throw oversizedError('请求体过大（仅单条媒体抽轨工具调用允许超过 4 MiB 的 media_base64 载荷）');
      }
    }
    const results = [];
    let newSessionId = null;

    for (const msg of messages) {
      const out = await processMcpJsonRpc(principal, msg);
      if (out.sessionId) newSessionId = out.sessionId;
      if (out.response) results.push(out.response);
    }

    if (results.length === 0) {
      res.writeHead(202, corsHeaders({ 'cache-control': 'no-store' }));
      res.end();
      return true;
    }

    const extra = newSessionId ? { 'mcp-session-id': newSessionId } : {};
    json(res, 200, Array.isArray(payload) ? results : results[0], corsHeaders(extra));
    return true;
  }

  // 8. Web Agent & Device Console (/, /console*, /read, /read/console*)
  if (method === 'GET' && path === '/') {
    redirect(res, consoleBase);
    return true;
  }

  if (path === '/console' || path.startsWith('/console/')) {
    const sub = path.slice('/console'.length);

    if (method === 'POST' && sub === '/auth') {
      const body = await readFormOrJSON(req, 16 * 1024);
      const resetArmed = isOwnerPasswordResetArmed();
      const ownerReady = isOwnerInitialized();
      const needSetupToken = isSetupTokenRequiredFor(req);
      if (!verifyAnonCsrf(body.csrf_token)) {
        html(res, 403, renderAuthPage({
          initialized: ownerReady,
          isReset: resetArmed,
          setupTokenRequired: needSetupToken,
          actionPath: `${consoleBase}/auth`,
          csrfToken: mintAnonCsrf(),
          error: '页面已过期，请重试。',
        }));
        return true;
      }
      const username = normalizeUsername(body.username);
      const password = String(body.password || '');
      try {
        let user;
        let targetUrl = consoleBase;
        if (body.auth_action === 'setup') {
          if (password !== String(body.password_confirm || '')) throw httpError(400, '两次输入的密码不一致');
          user = await registerOwnerUser(username, password, body.setup_token, clientIp(req), needSetupToken);
        } else if (body.auth_action === 'reset') {
          if (password !== String(body.password_confirm || '')) throw httpError(400, '两次输入的新密码不一致');
          user = await resetArmedOwnerPassword(username, password, body.reset_token, clientIp(req));
          const resetMsg = user.manualTokensPreserved
            ? '主账号密码已更新；所有旧网页会话、设备会话及 OAuth 令牌/授权码已吊销（按 CLI 指定保留手动静态 API Key）'
            : '主账号密码已更新；所有旧网页会话、设备会话、OAuth 令牌/授权码及手动静态 API Key 已全部吊销';
          targetUrl = `${consoleBase}?msg=${encodeURIComponent(resetMsg)}`;
        } else {
          user = await authenticateOwnerUser(username, password, clientIp(req));
        }
        const sess = createWebSession(user.id);
        redirect(res, targetUrl, { 'set-cookie': buildSessionCookie(sess.raw, origin, false) });
        return true;
      } catch (e) {
        const nowInit = isOwnerInitialized();
        html(res, e?.status || 400, renderAuthPage({
          initialized: nowInit,
          isReset: isOwnerPasswordResetArmed(),
          setupTokenRequired: isSetupTokenRequiredFor(req),
          actionPath: `${consoleBase}/auth`,
          csrfToken: mintAnonCsrf(),
          error: e?.message || '认证失败',
        }));
        return true;
      }
    }

    const session = getWebSession(req);
    if (!session) {
      const resetArmed = isOwnerPasswordResetArmed();
      const ownerReady = isOwnerInitialized();
      html(res, 200, renderAuthPage({
        initialized: ownerReady,
        isReset: resetArmed,
        setupTokenRequired: isSetupTokenRequiredFor(req),
        actionPath: `${consoleBase}/auth`,
        csrfToken: mintAnonCsrf(),
        subtitle: resetArmed
          ? '单次密码重设模式已开启（需输入 CLI 输出的一次性重设凭证；成功后立即锁定，吊销所有旧网页/设备会话、OAuth 授权码/访问与刷新令牌，并默认吊销手动静态 API Key）。'
          : '登录后可查看 Remote MCP 接入地址，管理或吊销已授权的 Agent 与客户端设备。',
      }));
      return true;
    }

    const checkSessionCsrf = token => {
      const a = Buffer.from(String(token || ''));
      const b = Buffer.from(session.csrfToken);
      return a.length === b.length && timingSafeEqual(a, b);
    };

    if (method === 'POST' && sub === '/logout') {
      const body = await readFormOrJSON(req, 8 * 1024);
      if (checkSessionCsrf(body.csrf_token)) {
        stmt('DELETE FROM web_sessions WHERE id = ?').run(session.id);
        consoleKeyFlashBySession.delete(session.id);
      }
      redirect(res, consoleBase, { 'set-cookie': buildSessionCookie('', origin, true) });
      return true;
    }

    if (method === 'POST' && sub === '/revoke') {
      const body = await readFormOrJSON(req, 8 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。', mountPrefix }));
        return true;
      }
      const tokenId = String(body.token_id || '').trim();
      if (tokenId) {
        revokeTokenGrantById(tokenId, Date.now());
      }
      redirect(res, `${consoleBase}?msg=${encodeURIComponent('已吊销该授权')}`);
      return true;
    }

    if (method === 'POST' && sub === '/speech-config') {
      const body = await readFormOrJSON(req, 16 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。', mountPrefix }));
        return true;
      }
      if (body.speech_action === 'clear') {
        const after = updateSpeechSettings({ clear_all_keys: true });
        const envFallbackNote = (after.groq_env_configured || after.deepgram_env_configured)
          ? '（环境变量注入的密钥仍保持生效）'
          : '';
        redirect(res, `${consoleBase}?msg=${encodeURIComponent(`已清除数据库中的语音密钥${envFallbackNote}`)}`);
        return true;
      }
      if (body.speech_action === 'clear_groq') {
        const after = updateSpeechSettings({ clear_groq_key: true });
        const note = after.groq_env_configured ? '（当前仍由环境变量提供 Groq 密钥）' : '';
        redirect(res, `${consoleBase}?msg=${encodeURIComponent(`已清除数据库中的 Groq 密钥${note}`)}`);
        return true;
      }
      if (body.speech_action === 'clear_deepgram') {
        const after = updateSpeechSettings({ clear_deepgram_key: true });
        const note = after.deepgram_env_configured ? '（当前仍由环境变量提供 Deepgram 密钥）' : '';
        redirect(res, `${consoleBase}?msg=${encodeURIComponent(`已清除数据库中的 Deepgram 密钥${note}`)}`);
        return true;
      }
      updateSpeechSettings({
        groq_api_key: body.groq_api_key,
        deepgram_api_key: body.deepgram_api_key,
        default_voice_id: body.default_voice_id,
        alignment_priority: body.alignment_priority,
      });
      redirect(res, `${consoleBase}?msg=${encodeURIComponent('已加密保存语音与音轨配置')}`);
      return true;
    }

    if (method === 'POST' && sub === '/create-key') {
      const body = await readFormOrJSON(req, 8 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。', mountPrefix }));
        return true;
      }
      const label = String(body.label || '').trim().slice(0, 40) || 'legacy-agent';
      const submitter = String(body.submitted_by || '').trim().slice(0, 40) || deriveSubmittedBy(label);
      const created = issueAccessToken({
        kind: 'manual_agent',
        label,
        scopes: ['read', 'ingest'],
        defaultSubmittedBy: submitter,
        userId: session.userId,
      });
      setConsoleKeyFlash(session.id, created.raw, label);
      redirect(res, consoleBase, {}, 303);
      return true;
    }

    const keyFlash = consumeConsoleKeyFlash(session.id);
    const newlyCreatedToken = keyFlash ? keyFlash.token : null;
    const flashMessage = keyFlash
      ? `已为 ${keyFlash.label} 创建静态 Key，请立即复制保存。`
      : (url.searchParams.get('msg') || '');

    const activeTokens = listActiveConsolePrincipals(Date.now());
    const agents = activeTokens.filter(t => t.kind !== 'app_session');
    const devices = activeTokens.filter(t => t.kind === 'app_session');

    html(res, 200, renderConsolePage({
      username: session.username,
      mcpUrl,
      agents,
      devices,
      speechCapabilities: getPublicSpeechCapabilities(),
      voicePresets: DEEPGRAM_VOICE_PRESETS,
      csrfToken: session.csrfToken,
      flashMessage,
      newlyCreatedToken,
      mountPrefix,
    }));
    return true;
  }

  return false;
}

// --- Main HTTP Request Router ---
async function handleRequest(req, res) {
  const url = new URL(req.url || '/', `http://${req.headers.host || '127.0.0.1'}`);
  const path = url.pathname;
  const method = req.method || 'GET';

  if (await handleOAuthAndMcp(req, res, url, path, method)) {
    return;
  }

  const origin = publicOriginFor(req);

  if (method === 'GET' && (path === '/v1/health' || path === `${prefix}/health`)) {
    if (hasValidBearerQuiet(req)) {
      const counts = stmt('SELECT (SELECT COUNT(*) FROM articles) AS articles, (SELECT COUNT(*) FROM vocab) AS vocab').get();
      return json(res, 200, {
        ok: true,
        service: 'anyread-server',
        version: '0.5.5',
        initialized: isOwnerInitialized(),
        articles: Number(counts?.articles || 0),
        vocab: Number(counts?.vocab || 0),
        now: Date.now(),
      });
    }
    return json(res, 200, {
      ok: true,
      service: 'anyread-server',
      version: '0.5.5',
    });
  }

  let sub = null;
  if (path.startsWith('/v1/')) {
    sub = path.slice('/v1'.length);
  } else if (path.startsWith(`${prefix}/`)) {
    sub = path.slice(prefix.length);
  } else {
    return fail(res, 404, 'Not Found');
  }

  // Public account auth endpoints for iOS / iPadOS App (no manual token minting!)
  if (method === 'GET' && sub === '/auth/status') {
    const initialized = isOwnerInitialized();
    const apiMountPrefix = path.startsWith(`${prefix}/`) ? '/read' : '';
    return json(res, 200, {
      ok: true,
      initialized,
      setup_token_required: isSetupTokenRequiredFor(req),
      remote_mcp_url: `${origin}${apiMountPrefix}/mcp`,
      console_url: `${origin}${apiMountPrefix}/console`,
    });
  }

  if (method === 'POST' && sub === '/auth/register') {
    const body = await readJSON(req, 16 * 1024);
    const username = normalizeUsername(body.username);
    const password = String(body.password || '');
    const deviceLabel = String(body.device_name || 'Any Read App').trim().slice(0, 60) || 'Any Read App';
    const user = await registerOwnerUser(username, password, body.setup_token, clientIp(req), isSetupTokenRequiredFor(req));
    const session = issueAccessToken({
      kind: 'app_session',
      label: deviceLabel,
      scopes: ['read', 'ingest', 'admin'],
      defaultSubmittedBy: user.username,
      userId: user.id,
      ttlMs: APP_SESSION_TTL_MS,
    });
    return json(res, 201, {
      ok: true,
      token: session.raw,
      expires_at: session.expiresAt,
      user: { id: user.id, username: user.username },
    });
  }

  if (method === 'POST' && sub === '/auth/login') {
    const body = await readJSON(req, 16 * 1024);
    const username = normalizeUsername(body.username);
    const password = String(body.password || '');
    const deviceLabel = String(body.device_name || 'Any Read App').trim().slice(0, 60) || 'Any Read App';
    const user = await authenticateOwnerUser(username, password, clientIp(req));
    const session = issueAccessToken({
      kind: 'app_session',
      label: deviceLabel,
      scopes: ['read', 'ingest', 'admin'],
      defaultSubmittedBy: user.username,
      userId: user.id,
      ttlMs: APP_SESSION_TTL_MS,
    });
    return json(res, 200, {
      ok: true,
      token: session.raw,
      expires_at: session.expiresAt,
      user: { id: user.id, username: user.username },
    });
  }

  // Authenticated REST endpoints below
  const principal = authenticateBearer(req);
  enforceOAuthResourceAudience(principal, origin, 'v1');

  if (method === 'POST' && sub === '/auth/logout') {
    revokeTokenGrantById(principal.id, Date.now());
    return json(res, 200, { ok: true });
  }

  if (method === 'POST' && sub === '/auth/password') {
    if (principal.kind !== 'app_session' || !principal.userId) {
      return fail(res, 403, '仅账号登录会话支持修改密码');
    }
    const ip = clientIp(req);
    if (isAuthAttemptRateLimited(ip, 15)) {
      return fail(res, 429, '尝试次数过多，请 10 分钟后再试');
    }
    const body = await readJSON(req, 16 * 1024);
    const oldPassword = String(body.old_password || '');
    const newPassword = String(body.new_password || '');
    if (newPassword.length < 8 || newPassword.length > 128) return fail(res, 400, '新密码长度需为 8–128 位');
    const user = stmt('SELECT id, username, password_hash FROM users WHERE id = ?').get(principal.userId);
    const oldOk = await verifyPassword(oldPassword, user ? user.password_hash : DUMMY_PASSWORD_HASH);
    if (!user || !oldOk) {
      recordAuthFailure(ip);
      return fail(res, 401, '原密码不正确');
    }
    const nextPwHash = await hashPassword(newPassword);
    const now = Date.now();
    withImmediateTx(db, () => {
      stmt('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?').run(nextPwHash, now, user.id);
      stmt("UPDATE access_tokens SET revoked_at = ? WHERE user_id = ? AND kind = 'app_session' AND id != ? AND revoked_at IS NULL").run(now, user.id, principal.id);
      stmt('DELETE FROM web_sessions WHERE user_id = ?').run(user.id);
      stmt('DELETE FROM oauth_codes WHERE used_at IS NULL').run();
      if (body.revoke_oauth === true) {
        stmt("UPDATE access_tokens SET revoked_at = ? WHERE kind = 'oauth_agent' AND revoked_at IS NULL").run(now);
        stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE revoked_at IS NULL').run(now);
      }
    });
    return json(res, 200, { ok: true });
  }

  // 1. Whoami / access check
  if (method === 'GET' && sub === '/whoami') {
    const user = principal.userId ? stmt('SELECT username FROM users WHERE id = ?').get(principal.userId) : null;
    const counts = stmt('SELECT (SELECT COUNT(*) FROM articles) AS articles, (SELECT COUNT(*) FROM vocab) AS vocab').get();
    return json(res, 200, {
      ok: true,
      token_id: principal.id,
      kind: principal.kind,
      label: principal.label,
      username: user?.username || principal.defaultSubmittedBy,
      scopes: principal.scopes,
      default_submitted_by: principal.defaultSubmittedBy,
      articles: Number(counts?.articles || 0),
      vocab: Number(counts?.vocab || 0),
      speech_capabilities: getPublicSpeechCapabilities(),
    });
  }

  // 1b. Owner-only encrypted speech provider config sync (never accessible to Agent tokens, never returns raw keys)
  if (sub === '/speech/config') {
    if (principal.kind !== 'app_session') {
      return fail(res, 403, '仅车主设备登录会话可读写语音密钥配置');
    }
    if (method === 'GET') {
      return json(res, 200, { ok: true, config: getPublicSpeechCapabilities() });
    }
    if (method === 'PUT') {
      const body = await readJSON(req, 16 * 1024);
      const updated = updateSpeechSettings(body);
      return json(res, 200, { ok: true, config: updated });
    }
  }

  // 1c. Media audio extraction + word-level ASR staging (for video links without subtitles)
  if (method === 'POST' && sub === '/media/transcribe') {
    requireScope(principal, 'ingest');
    const ctype = String(req.headers['content-type'] || '').toLowerCase();
    let result;
    if (ctype.startsWith('application/json')) {
      const { parsed: body } = await readHeavyCapableJSON(req, { allowHeavy: true });
      result = await transcribeMediaOp({
        mediaUrl: body.media_url,
        referer: body.referer,
        userAgent: body.user_agent,
        mediaBase64: body.media_base64,
      });
    } else {
      result = await transcribeMediaOp({ rawStreamReq: req });
    }
    return json(res, 200, { ok: true, ...result });
  }

  // 1d. Article original audio extraction/alignment, Aura-2 neural TTS synthesis & async job status polling
  const audioJobByIdMatch = /^\/audio-jobs\/(ajob_[a-f0-9]{20})$/.exec(sub);
  if (audioJobByIdMatch && method === 'GET') {
    requireScope(principal, 'read');
    const result = await getAudioJobOp({
      jobId: audioJobByIdMatch[1],
      articleId: url.searchParams.get('article_id') || '',
      waitSec: url.searchParams.get('wait_sec') ?? undefined,
    });
    return json(res, result.status === 'in_progress' ? 202 : 200, { ok: true, ...result });
  }

  const audioJobByArticleMatch = /^\/articles\/([A-Za-z0-9_-]{8,64})\/audio\/job$/.exec(sub);
  if (audioJobByArticleMatch && method === 'GET') {
    requireScope(principal, 'read');
    const result = await getAudioJobOp({
      articleId: audioJobByArticleMatch[1],
      jobId: url.searchParams.get('job_id') || '',
      waitSec: url.searchParams.get('wait_sec') ?? undefined,
    });
    return json(res, result.status === 'in_progress' ? 202 : 200, { ok: true, ...result });
  }

  const audioActionMatch = /^\/articles\/([A-Za-z0-9_-]{8,64})\/audio\/(extract|synthesize)$/.exec(sub);
  if (audioActionMatch && method === 'POST') {
    requireScope(principal, 'ingest');
    const targetArticleId = audioActionMatch[1];
    const actionKind = audioActionMatch[2];
    if (actionKind === 'extract') {
      const ctype = String(req.headers['content-type'] || '').toLowerCase();
      let result;
      if (ctype.startsWith('application/json')) {
        const { parsed: body } = await readHeavyCapableJSON(req, { allowHeavy: true });
        result = await attachArticleAudioOp({
          articleId: targetArticleId,
          stagedAudioId: body.staged_audio_id,
          mediaUrl: body.media_url,
          referer: body.referer,
          userAgent: body.user_agent,
          mediaBase64: body.media_base64,
          force: Boolean(body.force),
          waitSec: body.wait_sec ?? url.searchParams.get('wait_sec') ?? undefined,
        });
      } else {
        result = await attachArticleAudioOp({
          articleId: targetArticleId,
          force: url.searchParams.get('force') === '1' || url.searchParams.get('force') === 'true',
          waitSec: url.searchParams.get('wait_sec') ?? undefined,
          rawStreamReq: req,
        });
      }
      return json(res, result.status === 'in_progress' ? 202 : 200, { ok: true, ...result });
    }
    if (actionKind === 'synthesize') {
      const body = await readJSON(req, 64 * 1024);
      const result = await synthesizeArticleAudioOp({
        articleId: targetArticleId,
        voiceId: body.voice_id,
        force: Boolean(body.force),
        waitSec: body.wait_sec ?? url.searchParams.get('wait_sec') ?? undefined,
      });
      return json(res, result.status === 'in_progress' ? 202 : 200, { ok: true, ...result });
    }
  }

  // 2. Upload / upsert article
  if (method === 'POST' && sub === '/articles') {
    requireScope(principal, 'ingest');
    const body = await readJSON(req);
    const checked = validateAndNormalizeArticle(body, {
      defaultSubmittedBy: principal.defaultSubmittedBy,
    });
    if (!checked.ok) {
      return fail(res, 400, '文章上传校验未通过', checked.errors);
    }
    const saved = upsertNormalizedArticle(checked.article, checked.warnings);
    return json(res, saved.status, {
      ok: true,
      action: saved.action,
      warnings: saved.warnings,
      article: saved.article,
    });
  }

  // 3. List articles
  if (method === 'GET' && sub === '/articles') {
    requireScope(principal, 'read');
    if (url.searchParams.has('sync_after')) return sendSyncPage(res, 'articles', url.searchParams.get('sync_after'));
    const rawUpdatedAfter = url.searchParams.get('updated_after');
    const resList = queryArticles({
      platform: url.searchParams.get('platform') || '',
      submittedBy: url.searchParams.get('submitted_by') || '',
      q: url.searchParams.get('q') || '',
      includeArchived: url.searchParams.get('archived') === '1',
      updatedAfter: rawUpdatedAfter ? Number(rawUpdatedAfter) : 0,
      limit: sanitizeIntParam(url.searchParams.get('limit'), 50, 1, 200),
      offset: sanitizeIntParam(url.searchParams.get('offset'), 0, 0, 1_000_000_000),
    });
    return json(res, 200, { ok: true, ...resList });
  }

  // 4. Single article detail / delete / progress / annotations / audio / timestamps
  const articleMatch = /^\/articles\/([A-Za-z0-9_-]{8,64})(?:\/(progress|annotations|audio|timestamps))?$/.exec(sub);
  if (articleMatch) {
    const articleId = articleMatch[1];
    const subResource = articleMatch[2] || '';

    if (!subResource && method === 'GET') {
      requireScope(principal, 'read');
      const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
      if (!row) return fail(res, 404, '文章不存在');
      const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(articleId);
      const detail = formatArticleDetail(row, anns);
      const audioJob = getArticleAudioJobSummary(articleId);
      if (audioJob) detail.audio_job = audioJob;
      return json(res, 200, { ok: true, article: detail });
    }

    if (!subResource && method === 'DELETE') {
      requireScope(principal, 'ingest');
      const activeJob = activeAudioJobByArticle.get(articleId);
      if (activeJob) {
        try { activeJob.abortController?.abort(new Error('article_deleted')); } catch {}
        activeAudioJobByArticle.delete(articleId);
      }
      const resDel = stmt('DELETE FROM articles WHERE id = ?').run(articleId);
      if (resDel.changes === 0) return fail(res, 404, '文章不存在');
      deleteArticleAudioFiles(articleId);
      latestAudioJobByArticle.delete(articleId);
      return json(res, 200, { ok: true, deleted: articleId });
    }

    if (subResource === 'audio') {
      if (method === 'PUT') {
        requireScope(principal, 'ingest');
        sweepAudioJobs();
        if (activeAudioJobByArticle.has(articleId) || activeAudioUploadByArticle.has(articleId)) {
          return fail(res, 409, '该文章当前有正在进行的音轨任务，请等待完成后再上传');
        }
        const row = stmt('SELECT id, duration_sec FROM articles WHERE id = ?').get(articleId);
        if (!row) {
          return fail(res, 404, '文章不存在');
        }
        const declaredMime = classifyDeclaredAudioMime(req.headers['content-type']);
        if (!declaredMime) {
          return fail(res, 415, '仅支持 audio/mp4、audio/x-m4a 或 audio/mpeg 音频格式');
        }
        const rawSource = String(req.headers['x-audio-source'] || 'original').trim().toLowerCase();
        if (!ALLOWED_UPLOAD_AUDIO_SOURCES.has(rawSource)) {
          return fail(res, 400, '非法 X-Audio-Source（仅支持 original 或 deepgram_tts）');
        }
        let explicitDurationSec;
        const rawDurHdr = req.headers['x-audio-duration-sec'];
        if (rawDurHdr !== undefined && String(rawDurHdr).trim() !== '') {
          const parsedDur = parseOptionalFiniteNumber(String(rawDurHdr));
          if (parsedDur === undefined || Number.isNaN(parsedDur) || parsedDur < 0 || parsedDur > 86400 * 7) {
            return fail(res, 400, '非法 X-Audio-Duration-Sec');
          }
          explicitDurationSec = Math.round(parsedDur);
        }

        activeAudioUploadByArticle.add(articleId);
        let uploaded = null;
        let updated = null;
        try {
          uploaded = await streamAudioUploadToStagedTemp(req, articleId, declaredMime);
          const now = Date.now();
          const canonicalAudioPath = `/v1/articles/${articleId}/audio`;
          updated = withImmediateTx(db, () => {
            const curRow = stmt('SELECT id, duration_sec FROM articles WHERE id = ?').get(articleId);
            if (!curRow) return null;
            const nextDurationSec = explicitDurationSec !== undefined ? explicitDurationSec : curRow.duration_sec;
            const upd = stmt(`
              UPDATE articles SET audio_revision = audio_revision + 1, audio_url = ?, audio_source = ?, duration_sec = ?, updated_at = ?
              WHERE id = ?
            `).run(canonicalAudioPath, rawSource, nextDurationSec, now, articleId);
            if (upd.changes === 0) return null;
            commitStagedHostedAudioInTx(articleId, uploaded.stagePath, uploaded.ext);
            return stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
          });
        } finally {
          activeAudioUploadByArticle.delete(articleId);
          if (uploaded?.stagePath) {
            try { unlinkSync(uploaded.stagePath); } catch {}
          }
        }
        if (!updated) {
          return fail(res, 404, '文章不存在');
        }
        return json(res, 200, {
          ok: true,
          audio_bytes: uploaded.totalBytes,
          content_type: uploaded.contentType,
          article: formatArticleSummary(updated),
        });
      }

      if (method === 'GET' || method === 'HEAD') {
        requireScope(principal, 'read');
        const row = stmt('SELECT id, audio_revision FROM articles WHERE id = ?').get(articleId);
        if (!row) return fail(res, 404, '文章不存在');
        const audio = findHostedAudioOnDisk(articleId);
        if (!audio) return fail(res, 404, '该文章暂无托管音频');

        const rev = Number(row.audio_revision || 1);
        const etag = `"r${rev.toString(16)}-${audio.size.toString(16)}-${Math.trunc(audio.mtimeMs).toString(16)}"`;
        const baseHeaders = {
          'content-type': audio.contentType,
          'accept-ranges': 'bytes',
          etag,
          'cache-control': 'private, max-age=0, must-revalidate',
          'x-content-type-options': 'nosniff',
        };

        // RFC 9110: evaluate If-None-Match BEFORE Range / If-Range
        const rawInm = req.headers['if-none-match'] ? String(req.headers['if-none-match']).trim() : '';
        if (rawInm) {
          const inmHit =
            rawInm === '*' ||
            rawInm
              .split(',')
              .map(s => s.trim().replace(/^W\//i, ''))
              .some(tag => tag === etag);
          if (inmHit) {
            res.writeHead(304, baseHeaders);
            return res.end();
          }
        }

        const rawRange = req.headers.range ? String(req.headers.range).trim() : '';
        const ifRange = req.headers['if-range'] ? String(req.headers['if-range']).trim() : '';
        // RFC 9110 §13.1.5: If-Range MUST use strong ETag comparison; ignore Range on multi-range or unsupported units
        const ifRangeMatches = !ifRange || ifRange === etag;
        const isSingleBytesUnit = Boolean(rawRange) && /^bytes=/i.test(rawRange) && !rawRange.includes(',');

        if (!isSingleBytesUnit || !ifRangeMatches) {
          res.writeHead(200, {
            ...baseHeaders,
            'content-length': String(audio.size),
          });
          if (method === 'HEAD') return res.end();
          await pipeAudioStream(req, res, audio.filePath);
          return;
        }

        const mRange = /^bytes=(\d*)-(\d*)$/i.exec(rawRange);
        if (!mRange || (mRange[1] === '' && mRange[2] === '') || audio.size === 0) {
          res.writeHead(416, {
            'content-range': `bytes */${audio.size}`,
            'accept-ranges': 'bytes',
            'cache-control': 'no-store',
          });
          return res.end();
        }

        let start;
        let end;
        if (mRange[1] === '') {
          const suffixLen = Number(mRange[2]);
          if (!Number.isInteger(suffixLen) || suffixLen <= 0) {
            res.writeHead(416, {
              'content-range': `bytes */${audio.size}`,
              'accept-ranges': 'bytes',
              'cache-control': 'no-store',
            });
            return res.end();
          }
          start = Math.max(0, audio.size - suffixLen);
          end = audio.size - 1;
        } else {
          start = Number(mRange[1]);
          end = mRange[2] === '' ? audio.size - 1 : Number(mRange[2]);
          if (!Number.isInteger(start) || !Number.isInteger(end) || start < 0 || start >= audio.size || end < start) {
            res.writeHead(416, {
              'content-range': `bytes */${audio.size}`,
              'accept-ranges': 'bytes',
              'cache-control': 'no-store',
            });
            return res.end();
          }
          end = Math.min(end, audio.size - 1);
        }

        const chunkLen = end - start + 1;
        res.writeHead(206, {
          ...baseHeaders,
          'content-length': String(chunkLen),
          'content-range': `bytes ${start}-${end}/${audio.size}`,
        });
        if (method === 'HEAD') return res.end();
        await pipeAudioStream(req, res, audio.filePath, { start, end });
        return;
      }

      if (method === 'DELETE') {
        requireScope(principal, 'ingest');
        if (activeAudioJobByArticle.has(articleId) || activeAudioUploadByArticle.has(articleId)) {
          return fail(res, 409, '该文章当前有正在进行的音轨任务，请等待完成后再删除音轨');
        }
        const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
        if (!row) return fail(res, 404, '文章不存在');
        deleteArticleAudioFiles(articleId);
        const now = Date.now();
        stmt(`
          UPDATE articles SET audio_revision = audio_revision + 1, audio_url = '', audio_source = '', duration_sec = NULL, updated_at = ?
          WHERE id = ?
        `).run(now, articleId);
        const updated = stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
        return json(res, 200, { ok: true, article: formatArticleSummary(updated) });
      }
    }

    if (subResource === 'timestamps' && method === 'PATCH') {
      requireScope(principal, 'ingest');
      const body = await readJSON(req, 1024 * 1024);

      const MAX_MS = 86_400_000 * 7;
      const byId = new Map();
      const byCoord = new Map();
      const parseNonNegativeIntIndex = v => {
        const n = parseOptionalFiniteNumber(v);
        return n !== undefined && Number.isInteger(n) && n >= 0 ? n : undefined;
      };

      const registerItem = (rawItem, fallbackPIdx) => {
        if (!rawItem || typeof rawItem !== 'object') return;
        const rawStart = rawItem.start_ms !== undefined ? rawItem.start_ms : rawItem.startMs;
        const rawEnd = rawItem.end_ms !== undefined ? rawItem.end_ms : rawItem.endMs;
        let startMs;
        let endMs;
        if (rawStart === null) {
          startMs = null;
        } else if (rawStart !== undefined && rawStart !== '') {
          const n = parseOptionalFiniteNumber(rawStart);
          if (n === undefined || Number.isNaN(n) || n < 0 || n > MAX_MS) {
            throw httpError(400, '非法 start_ms（需为非负毫秒数或 null）');
          }
          startMs = Math.round(n);
        }
        if (rawEnd === null) {
          endMs = null;
        } else if (rawEnd !== undefined && rawEnd !== '') {
          const n = parseOptionalFiniteNumber(rawEnd);
          if (n === undefined || Number.isNaN(n) || n < 0 || n > MAX_MS) {
            throw httpError(400, '非法 end_ms（需为非负毫秒数或 null）');
          }
          endMs = Math.round(n);
        }
        if (typeof startMs === 'number' && typeof endMs === 'number' && endMs < startMs) {
          throw httpError(400, '非法时间区间：end_ms 不能小于 start_ms');
        }
        if (startMs === undefined && endMs === undefined) return;
        const patch = { startMs, endMs };

        const sid = typeof rawItem.id === 'string' ? rawItem.id.trim() : '';
        if (sid) byId.set(sid, patch);

        const pIdx = parseNonNegativeIntIndex(rawItem.paragraph_index ?? rawItem.paragraphIndex) ?? fallbackPIdx;
        const sIdx = parseNonNegativeIntIndex(rawItem.sentence_index ?? rawItem.sentenceIndex ?? rawItem.index);
        if (pIdx !== undefined && sIdx !== undefined) {
          byCoord.set(`${pIdx}_${sIdx}`, patch);
        }
      };

      if (Array.isArray(body.sentences)) {
        for (const item of body.sentences) registerItem(item, undefined);
      }
      if (Array.isArray(body.paragraphs)) {
        body.paragraphs.forEach((p, pPos) => {
          if (!p || typeof p !== 'object' || !Array.isArray(p.sentences)) return;
          const pIdx = parseNonNegativeIntIndex(p.index) ?? pPos;
          p.sentences.forEach((s, sPos) => {
            if (!s || typeof s !== 'object') return;
            const sIdx = parseNonNegativeIntIndex(s.index) ?? sPos;
            registerItem({ ...s, sentence_index: sIdx }, pIdx);
          });
        });
      }

      const rawDur = body.duration_sec !== undefined ? body.duration_sec : body.durationSec;
      let explicitDurationSec;
      if (rawDur === null) {
        explicitDurationSec = null;
      } else if (rawDur !== undefined && rawDur !== '') {
        const parsed = parseOptionalFiniteNumber(rawDur);
        if (parsed === undefined || Number.isNaN(parsed) || parsed < 0 || parsed > 86400 * 7) {
          return fail(res, 400, '非法 duration_sec');
        }
        explicitDurationSec = Math.round(parsed);
      }

      if (byId.size === 0 && byCoord.size === 0 && rawDur === undefined) {
        return fail(res, 400, '请至少提供 sentences 时间戳数组或 duration_sec');
      }

      const txOut = withImmediateTx(db, () => {
        const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        if (!row) return { notFound: true };

        const nextDurationSec = explicitDurationSec !== undefined ? explicitDurationSec : row.duration_sec;
        const paragraphs = parseJsonSafe(row.paragraphs_json, []);
        let updatedSentences = 0;
        for (let pPos = 0; pPos < paragraphs.length; pPos++) {
          const para = paragraphs[pPos];
          if (!para || !Array.isArray(para.sentences)) continue;
          const pIdx = Number.isInteger(para.index) ? para.index : pPos;
          for (let sPos = 0; sPos < para.sentences.length; sPos++) {
            const sent = para.sentences[sPos];
            if (!sent || typeof sent !== 'object') continue;
            const sIdx = Number.isInteger(sent.index) ? sent.index : sPos;
            const patch = (typeof sent.id === 'string' && byId.get(sent.id)) || byCoord.get(`${pIdx}_${sIdx}`);
            if (!patch) continue;
            if (patch.startMs === null) delete sent.start_ms;
            else if (patch.startMs !== undefined) sent.start_ms = patch.startMs;
            if (patch.endMs === null) delete sent.end_ms;
            else if (patch.endMs !== undefined) sent.end_ms = patch.endMs;
            if (typeof sent.start_ms === 'number' && typeof sent.end_ms === 'number' && sent.end_ms < sent.start_ms) {
              return { badRange: true };
            }
            updatedSentences += 1;
          }
        }

        const now = Date.now();
        const upd = stmt(`
          UPDATE articles SET paragraphs_json = ?, duration_sec = ?, updated_at = ?
          WHERE id = ?
        `).run(JSON.stringify(paragraphs), nextDurationSec, now, articleId);
        if (upd.changes === 0) return { notFound: true };

        const updatedRow = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(articleId);
        return { updatedSentences, article: formatArticleDetail(updatedRow, anns) };
      });

      if (txOut.notFound) return fail(res, 404, '文章不存在');
      if (txOut.badRange) return fail(res, 400, '非法时间区间：end_ms 不能小于 start_ms');
      return json(res, 200, {
        ok: true,
        updated_sentences: txOut.updatedSentences,
        article: txOut.article,
      });
    }

    if (subResource === 'progress' && method === 'PUT') {
      requireScope(principal, 'ingest');
      const body = await readJSON(req, 64 * 1024);
      const progress = body.read_progress !== undefined ? Math.max(0, Math.min(1, Number(body.read_progress) || 0)) : undefined;
      const lastPara = body.last_paragraph_index !== undefined ? Math.max(0, Math.round(Number(body.last_paragraph_index) || 0)) : undefined;
      const isStarred = typeof body.is_starred === 'boolean' ? (body.is_starred ? 1 : 0) : undefined;
      const isArchived = typeof body.is_archived === 'boolean' ? (body.is_archived ? 1 : 0) : undefined;

      const sets = ['updated_at = ?'];
      const vals = [Date.now()];
      if (progress !== undefined) { sets.push('read_progress = ?'); vals.push(progress); }
      if (lastPara !== undefined) { sets.push('last_paragraph_index = ?'); vals.push(lastPara); }
      if (isStarred !== undefined) { sets.push('is_starred = ?'); vals.push(isStarred); }
      if (isArchived !== undefined) { sets.push('is_archived = ?'); vals.push(isArchived); }
      vals.push(articleId);

      const updated = withImmediateTx(db, () => {
        const upd = stmt(`UPDATE articles SET ${sets.join(', ')} WHERE id = ?`).run(...vals);
        if (upd.changes === 0) return null;
        return stmt(`SELECT ${ARTICLE_SUMMARY_COLS} FROM articles WHERE id = ?`).get(articleId);
      });
      if (!updated) return fail(res, 404, '文章不存在');
      return json(res, 200, { ok: true, article: formatArticleSummary(updated) });
    }

    if (subResource === 'annotations' && method === 'GET') {
      requireScope(principal, 'read');
      const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
      if (!row) return fail(res, 404, '文章不存在');
      const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(articleId);
      return json(res, 200, { ok: true, annotations: anns.map(formatAnnotation) });
    }

    if (subResource === 'annotations' && method === 'PUT') {
      requireScope(principal, 'ingest');
      const body = await readJSON(req, 512 * 1024);
      const scopeType = String(body.scope_type || '').trim();
      const rangeKey = String(body.range_key || '').trim().slice(0, 128);
      const kind = String(body.kind || '').trim();
      const engineId = String(body.engine_id || '').trim().slice(0, 80);
      const sourceText = String(body.source_text || '').trim().slice(0, 8000);
      const resultText = String(body.result_text || '').trim().slice(0, 32000);
      const meta = body.meta && typeof body.meta === 'object' ? body.meta : {};

      if (!ALLOWED_SCOPES.includes(scopeType)) return fail(res, 400, '非法 scope_type');
      if (!['translation', 'ai_explain'].includes(kind)) return fail(res, 400, '非法 kind');
      if (!rangeKey || !engineId || !resultText) return fail(res, 400, '缺少 range_key / engine_id / result_text');

      const now = Date.now();
      const saved = withImmediateTx(db, () => {
        const exists = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
        if (!exists) return null;
        const candidateId = randomUUID();
        stmt(`
          INSERT INTO annotations (id, article_id, scope_type, range_key, kind, engine_id, source_text, result_text, meta_json, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(article_id, scope_type, range_key, kind, engine_id) DO UPDATE SET
            source_text = excluded.source_text,
            result_text = excluded.result_text,
            meta_json = excluded.meta_json,
            updated_at = excluded.updated_at
        `).run(candidateId, articleId, scopeType, rangeKey, kind, engineId, sourceText, resultText, JSON.stringify(meta), now, now);
        return stmt(`
          SELECT * FROM annotations
          WHERE article_id = ? AND scope_type = ? AND range_key = ? AND kind = ? AND engine_id = ?
        `).get(articleId, scopeType, rangeKey, kind, engineId);
      });
      if (!saved) return fail(res, 404, '文章不存在');
      return json(res, 200, { ok: true, annotation: formatAnnotation(saved) });
    }
  }

  // 5. Vocabulary endpoints
  if (method === 'GET' && sub === '/vocab') {
    requireScope(principal, 'read');
    if (url.searchParams.has('sync_after')) return sendSyncPage(res, 'vocab', url.searchParams.get('sync_after'));
    const statusFilter = (url.searchParams.get('status') || '').trim();
    const where = statusFilter && ['new', 'learning', 'mastered'].includes(statusFilter) ? 'WHERE status = ?' : '';
    const rows = where
      ? stmt(`SELECT * FROM vocab ${where} ORDER BY updated_at DESC LIMIT 2000`).all(statusFilter)
      : stmt('SELECT * FROM vocab ORDER BY updated_at DESC LIMIT 2000').all();
    return json(res, 200, { ok: true, items: rows.map(formatVocab) });
  }

  const parseVocabNumericFields = body => {
    const nums = {
      stability: parseOptionalFiniteNumber(body.stability),
      difficulty: parseOptionalFiniteNumber(body.difficulty),
      reps: parseOptionalFiniteNumber(body.reps),
      lapses: parseOptionalFiniteNumber(body.lapses),
      scheduled_days: parseOptionalFiniteNumber(body.scheduled_days),
      due_at: parseOptionalFiniteNumber(body.due_at),
      last_reviewed_at: parseOptionalFiniteNumber(body.last_reviewed_at),
      review_count: parseOptionalFiniteNumber(body.review_count),
      updated_at: parseOptionalFiniteNumber(body.updated_at),
      paragraph_index: parseOptionalFiniteNumber(body.paragraph_index),
    };
    for (const [k, v] of Object.entries(nums)) {
      if (v !== undefined && Number.isNaN(v)) {
        throw httpError(400, `生词数值字段 ${k} 格式非法`);
      }
    }
    return nums;
  };

  if (method === 'POST' && sub === '/vocab') {
    requireScope(principal, 'ingest');
    const body = await readJSON(req, 256 * 1024);
    const term = String(body.term || '').trim().slice(0, 120);
    if (!term) return fail(res, 400, '缺少词条 term');
    const nums = parseVocabNumericFields(body);
    const normalized = term.toLowerCase().replace(/\s+/g, ' ');
    const itemType = body.item_type === 'phrase' || normalized.includes(' ') ? 'phrase' : 'word';
    const rawStatus = ['new', 'learning', 'mastered'].includes(body.status) ? body.status : 'new';
    const phonetic = String(body.phonetic || '').trim().slice(0, 120);
    const meaning = typeof body.meaning === 'string' ? body.meaning.trim().slice(0, 1500) : '';
    const aiNote = typeof body.ai_note === 'string' ? body.ai_note.trim().slice(0, 8000) : '';
    const contextSentence = String(body.context_sentence || '').trim().slice(0, 2000);
    const sourceArticleId = body.source_article_id ? String(body.source_article_id).trim().slice(0, 64) : null;
    const sourceTitle = String(body.source_title || '').trim().slice(0, 240);
    const sourcePlatform = String(body.source_platform || '').trim().slice(0, 32);
    const sourceAuthor = String(body.source_author || '').trim().slice(0, 120);
    const now = Date.now();

    const incomingEncounters = [];
    if (Array.isArray(body.encounters)) {
      for (const rawEnc of body.encounters.slice(0, 40)) {
        const normEnc = normalizeEncounterObject(rawEnc, now);
        if (normEnc) incomingEncounters.push(normEnc);
      }
    }
    if (contextSentence || sourceArticleId || sourceTitle) {
      const singleEnc = normalizeEncounterObject({
        article_id: sourceArticleId,
        article_title: sourceTitle,
        source_platform: sourcePlatform,
        source_author: sourceAuthor,
        sentence: contextSentence,
        paragraph_index: nums.paragraph_index,
        seen_at: now,
      }, now);
      if (singleEnc) incomingEncounters.push(singleEnc);
    }

    const hasExplicitFsrs =
      ALLOWED_FSRS_STATES.has(body.fsrs_state)
      || nums.stability !== undefined
      || nums.difficulty !== undefined
      || nums.reps !== undefined
      || nums.lapses !== undefined
      || nums.scheduled_days !== undefined
      || nums.due_at !== undefined
      || nums.last_reviewed_at !== undefined;

    const outcome = withImmediateTx(db, () => {
      const existing = stmt('SELECT * FROM vocab WHERE normalized_term = ?').get(normalized);
      if (existing) {
        const exUpdatedAt = Number(existing.updated_at || 0);
        const isFreshPayload = nums.updated_at === undefined || nums.updated_at >= exUpdatedAt;
        const hasExplicitUpdatedAtFresh = nums.updated_at !== undefined && nums.updated_at >= exUpdatedAt;

        const existingEncounters = parseEncountersFromRow(existing);
        const mergedEncounters = mergeEncountersList(existingEncounters, incomingEncounters);
        const primaryEnc = mergedEncounters[0] || null;

        let nextFsrsState = ALLOWED_FSRS_STATES.has(existing.fsrs_state) ? existing.fsrs_state : 'new';
        let nextStability = Number(existing.stability || 0);
        let nextDifficulty = Number(existing.difficulty || 0);
        let nextReps = Number(existing.reps || 0);
        let nextLapses = Number(existing.lapses || 0);
        let nextDueAt = Number(existing.due_at || existing.created_at || now);
        let nextLastReviewedAt = existing.last_reviewed_at ?? null;
        let nextScheduledDays = Number(existing.scheduled_days || 0);
        let nextReviewCount = Number(existing.review_count || 0);
        let nextStatus = existing.status;

        const exLastRev = nextLastReviewedAt !== null && nextLastReviewedAt !== undefined ? Number(nextLastReviewedAt) : 0;
        const inLastRev = nums.last_reviewed_at !== undefined ? Math.round(nums.last_reviewed_at) : undefined;
        const inReps = nums.reps !== undefined ? Math.max(0, Math.round(nums.reps)) : undefined;
        const isExplicitResetToNew =
          body.fsrs_state === 'new'
          && inReps === 0
          && (body.status === undefined || body.status === 'new')
          && hasExplicitUpdatedAtFresh;

        if (hasExplicitFsrs) {
          if (isExplicitResetToNew) {
            nextFsrsState = 'new';
            nextStability = 0;
            nextDifficulty = 0;
            nextReps = 0;
            nextLapses = nums.lapses !== undefined ? Math.max(0, Math.round(nums.lapses)) : 0;
            nextScheduledDays = 0;
            nextDueAt = nums.due_at !== undefined && nums.due_at > 0 ? Math.round(nums.due_at) : Number(existing.created_at || now);
            nextLastReviewedAt = null;
            nextReviewCount = nums.review_count !== undefined ? Math.max(0, Math.round(nums.review_count)) : 0;
            nextStatus = 'new';
          } else if (exLastRev === 0 || (inLastRev !== undefined && inLastRev > 0 && inLastRev >= exLastRev)) {
            if (ALLOWED_FSRS_STATES.has(body.fsrs_state)) nextFsrsState = body.fsrs_state;
            if (nums.stability !== undefined) nextStability = Math.max(0, Math.min(36500, nums.stability));
            if (nums.difficulty !== undefined) nextDifficulty = Math.max(0, Math.min(10, nums.difficulty));
            if (inReps !== undefined) nextReps = Math.max(nextReps, inReps);
            if (nums.lapses !== undefined) nextLapses = Math.max(0, Math.round(nums.lapses));
            if (nums.scheduled_days !== undefined) nextScheduledDays = Math.max(0, Math.min(36500, nums.scheduled_days));
            if (nums.due_at !== undefined && nums.due_at > 0) {
              nextDueAt = Math.round(nums.due_at);
            }
            if (inLastRev !== undefined && inLastRev > 0) {
              nextLastReviewedAt = inLastRev;
            }
            if (nextFsrsState === 'new' && nextReps === 0 && exLastRev === 0) {
              nextLastReviewedAt = null;
              nextStatus = 'new';
            } else {
              nextReviewCount = Math.max(
                nextReviewCount,
                nums.review_count !== undefined ? Math.round(nums.review_count) : 0,
                nextReps,
              );
              nextStatus = deriveVocabStatusFromFSRS(nextFsrsState, nextStability, nextScheduledDays);
            }
          }
        } else if (body.status === 'new' && hasExplicitUpdatedAtFresh) {
          nextFsrsState = 'new';
          nextStability = 0;
          nextDifficulty = 0;
          nextReps = 0;
          nextLapses = 0;
          nextScheduledDays = 0;
          nextDueAt = Number(existing.created_at || now);
          nextLastReviewedAt = null;
          nextReviewCount = 0;
          nextStatus = 'new';
        } else if (body.status && ['new', 'learning', 'mastered'].includes(body.status) && nextReps === 0 && isFreshPayload) {
          nextStatus = body.status;
        }

        let nextAiNote = existing.ai_note;
        if (typeof body.ai_note === 'string') {
          if (aiNote === '') {
            if (hasExplicitUpdatedAtFresh) nextAiNote = '';
          } else if (isFreshPayload || !existing.ai_note) {
            nextAiNote = aiNote;
          }
        }

        let nextMeaning = existing.meaning;
        if (typeof body.meaning === 'string' && meaning) {
          if (isFreshPayload || !existing.meaning) nextMeaning = meaning;
        }

        const nextUpdatedAt = Math.max(now, exUpdatedAt, nums.updated_at !== undefined ? Math.round(nums.updated_at) : 0);

        stmt(`
          UPDATE vocab SET
            term = ?, phonetic = ?, meaning = ?, ai_note = ?, status = ?,
            context_sentence = ?, source_article_id = ?, source_title = ?,
            source_platform = ?, source_author = ?, encounters_json = ?,
            review_count = ?, fsrs_state = ?, stability = ?, difficulty = ?,
            reps = ?, lapses = ?, due_at = ?, last_reviewed_at = ?, scheduled_days = ?,
            updated_at = ?
          WHERE id = ?
        `).run(
          term,
          phonetic || existing.phonetic,
          nextMeaning,
          nextAiNote,
          nextStatus,
          existing.context_sentence || contextSentence || (primaryEnc?.sentence ?? ''),
          existing.source_article_id || sourceArticleId || (primaryEnc?.article_id ?? null),
          existing.source_title || sourceTitle || (primaryEnc?.article_title ?? ''),
          existing.source_platform || sourcePlatform || (primaryEnc?.source_platform ?? ''),
          existing.source_author || sourceAuthor || (primaryEnc?.source_author ?? ''),
          JSON.stringify(mergedEncounters),
          nextReviewCount,
          nextFsrsState,
          nextStability,
          nextDifficulty,
          nextReps,
          nextLapses,
          nextDueAt,
          nextLastReviewedAt,
          nextScheduledDays,
          nextUpdatedAt,
          existing.id,
        );
        const updated = stmt('SELECT * FROM vocab WHERE id = ?').get(existing.id);
        return { status: 200, action: 'updated', item: formatVocab(updated) };
      }

      const id = randomUUID();
      const dedupedInitialEncounters = mergeEncountersList([], incomingEncounters);
      const primaryEnc = dedupedInitialEncounters[0] || null;
      const baseReviewCount = nums.review_count !== undefined ? Math.max(0, Math.round(nums.review_count)) : 0;
      const migratedInit = migrateLegacyVocabFSRS({
        status: rawStatus,
        reviewCount: baseReviewCount,
        createdAt: now,
        updatedAt: now,
      });
      const initFsrsState = ALLOWED_FSRS_STATES.has(body.fsrs_state) ? body.fsrs_state : migratedInit.fsrs_state;
      const initStability = nums.stability !== undefined
        ? Math.max(0, Math.min(36500, nums.stability))
        : migratedInit.stability;
      const initDifficulty = nums.difficulty !== undefined
        ? Math.max(0, Math.min(10, nums.difficulty))
        : migratedInit.difficulty;
      const initReps = nums.reps !== undefined
        ? Math.max(0, Math.round(nums.reps))
        : migratedInit.reps;
      const initLapses = nums.lapses !== undefined
        ? Math.max(0, Math.round(nums.lapses))
        : migratedInit.lapses;
      const initScheduledDays = nums.scheduled_days !== undefined
        ? Math.max(0, Math.min(36500, nums.scheduled_days))
        : migratedInit.scheduled_days;
      const initDueAt = nums.due_at !== undefined && nums.due_at > 0
        ? Math.round(nums.due_at)
        : migratedInit.due_at;
      const initLastReviewedAt = nums.last_reviewed_at !== undefined && nums.last_reviewed_at > 0
        ? Math.round(nums.last_reviewed_at)
        : (initFsrsState === 'new' && initReps === 0 ? null : migratedInit.last_reviewed_at);
      const initReviewCount = Math.max(0, baseReviewCount, initReps);
      const initStatus = hasExplicitFsrs
        ? deriveVocabStatusFromFSRS(initFsrsState, initStability, initScheduledDays)
        : rawStatus;
      const initUpdatedAt = nums.updated_at !== undefined && nums.updated_at > 0 ? Math.max(now, Math.round(nums.updated_at)) : now;

      stmt(`
        INSERT INTO vocab (
          id, term, normalized_term, item_type, phonetic, meaning, ai_note, status,
          context_sentence, source_article_id, source_title, source_platform, source_author,
          encounters_json, review_count, fsrs_state, stability, difficulty, reps, lapses,
          due_at, last_reviewed_at, scheduled_days, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(
        id,
        term,
        normalized,
        itemType,
        phonetic,
        meaning,
        aiNote,
        initStatus,
        contextSentence || (primaryEnc?.sentence ?? ''),
        sourceArticleId || (primaryEnc?.article_id ?? null),
        sourceTitle || (primaryEnc?.article_title ?? ''),
        sourcePlatform || (primaryEnc?.source_platform ?? ''),
        sourceAuthor || (primaryEnc?.source_author ?? ''),
        JSON.stringify(dedupedInitialEncounters),
        initReviewCount,
        initFsrsState,
        initStability,
        initDifficulty,
        initReps,
        initLapses,
        initDueAt,
        initLastReviewedAt,
        initScheduledDays,
        now,
        initUpdatedAt,
      );
      const created = stmt('SELECT * FROM vocab WHERE id = ?').get(id);
      return { status: 201, action: 'created', item: formatVocab(created) };
    });

    return json(res, outcome.status, { ok: true, action: outcome.action, item: outcome.item });
  }

  const vocabMatch = /^\/vocab\/([A-Za-z0-9_-]{8,64})$/.exec(sub);
  if (vocabMatch) {
    const vocabId = vocabMatch[1];
    if (method === 'PATCH') {
      requireScope(principal, 'ingest');
      const body = await readJSON(req, 256 * 1024);
      const nums = parseVocabNumericFields(body);
      const now = Date.now();

      const updatedItem = withImmediateTx(db, () => {
        const existing = stmt('SELECT * FROM vocab WHERE id = ?').get(vocabId);
        if (!existing) return null;

        const exUpdatedAt = Number(existing.updated_at || 0);
        const isFreshPayload = nums.updated_at === undefined || nums.updated_at >= exUpdatedAt;
        const hasExplicitUpdatedAtFresh = nums.updated_at !== undefined && nums.updated_at >= exUpdatedAt;

        let meaning = existing.meaning;
        if (typeof body.meaning === 'string') {
          const trimmedMeaning = body.meaning.trim().slice(0, 1500);
          if (isFreshPayload || (!existing.meaning && trimmedMeaning)) {
            meaning = trimmedMeaning;
          }
        }

        let aiNote = existing.ai_note;
        if (typeof body.ai_note === 'string') {
          const trimmedNote = body.ai_note.trim().slice(0, 8000);
          if (trimmedNote === '') {
            if (isFreshPayload) aiNote = '';
          } else if (isFreshPayload || !existing.ai_note) {
            aiNote = trimmedNote;
          }
        }

        const existingEncounters = parseEncountersFromRow(existing);
        const incomingEncounters = Array.isArray(body.encounters)
          ? body.encounters.slice(0, 40).map(e => normalizeEncounterObject(e, now)).filter(Boolean)
          : [];
        const mergedEncounters = mergeEncountersList(existingEncounters, incomingEncounters);

        let nextFsrsState = ALLOWED_FSRS_STATES.has(existing.fsrs_state) ? existing.fsrs_state : 'new';
        let nextStability = Number(existing.stability || 0);
        let nextDifficulty = Number(existing.difficulty || 0);
        let nextReps = Number(existing.reps || 0);
        let nextLapses = Number(existing.lapses || 0);
        let nextDueAt = Number(existing.due_at || existing.created_at || now);
        let nextLastReviewedAt = existing.last_reviewed_at ?? null;
        let nextScheduledDays = Number(existing.scheduled_days || 0);
        let nextReviewCount = body.increment_review
          ? Number(existing.review_count || 0) + 1
          : (nums.review_count !== undefined
              ? Math.max(Number(existing.review_count || 0), Math.round(nums.review_count))
              : Number(existing.review_count || 0));
        let nextStatus = existing.status;

        const hasExplicitFsrs =
          ALLOWED_FSRS_STATES.has(body.fsrs_state)
          || nums.stability !== undefined
          || nums.difficulty !== undefined
          || nums.reps !== undefined
          || nums.lapses !== undefined
          || nums.scheduled_days !== undefined
          || nums.due_at !== undefined
          || nums.last_reviewed_at !== undefined;

        const exLastRev = nextLastReviewedAt !== null && nextLastReviewedAt !== undefined ? Number(nextLastReviewedAt) : 0;
        const inLastRev = nums.last_reviewed_at !== undefined ? Math.round(nums.last_reviewed_at) : undefined;
        const inReps = nums.reps !== undefined ? Math.max(0, Math.round(nums.reps)) : undefined;
        const isExplicitResetToNew =
          body.fsrs_state === 'new'
          && inReps === 0
          && (body.status === undefined || body.status === 'new')
          && hasExplicitUpdatedAtFresh;

        if (hasExplicitFsrs) {
          if (isExplicitResetToNew) {
            nextFsrsState = 'new';
            nextStability = 0;
            nextDifficulty = 0;
            nextReps = 0;
            nextLapses = nums.lapses !== undefined ? Math.max(0, Math.round(nums.lapses)) : 0;
            nextScheduledDays = 0;
            nextDueAt = nums.due_at !== undefined && nums.due_at > 0 ? Math.round(nums.due_at) : Number(existing.created_at || now);
            nextLastReviewedAt = null;
            nextReviewCount = nums.review_count !== undefined ? Math.max(0, Math.round(nums.review_count)) : 0;
            nextStatus = 'new';
          } else if (exLastRev === 0 || (inLastRev !== undefined && inLastRev > 0 && inLastRev >= exLastRev)) {
            if (ALLOWED_FSRS_STATES.has(body.fsrs_state)) nextFsrsState = body.fsrs_state;
            if (nums.stability !== undefined) nextStability = Math.max(0, Math.min(36500, nums.stability));
            if (nums.difficulty !== undefined) nextDifficulty = Math.max(0, Math.min(10, nums.difficulty));
            if (inReps !== undefined) nextReps = inReps;
            if (nums.lapses !== undefined) nextLapses = Math.max(0, Math.round(nums.lapses));
            if (nums.scheduled_days !== undefined) nextScheduledDays = Math.max(0, Math.min(36500, nums.scheduled_days));
            if (nums.due_at !== undefined && nums.due_at > 0) nextDueAt = Math.round(nums.due_at);
            if (inLastRev !== undefined && inLastRev > 0) nextLastReviewedAt = inLastRev;
            if (nextFsrsState === 'new' && nextReps === 0 && exLastRev === 0) {
              nextLastReviewedAt = null;
              nextStatus = 'new';
            } else {
              nextReviewCount = Math.max(nextReviewCount, nextReps);
              nextStatus = deriveVocabStatusFromFSRS(nextFsrsState, nextStability, nextScheduledDays);
            }
          }
        } else if (body.status === 'new' && !body.increment_review && (exLastRev === 0 || hasExplicitUpdatedAtFresh)) {
          nextFsrsState = 'new';
          nextStability = 0;
          nextDifficulty = 0;
          nextReps = 0;
          nextLapses = 0;
          nextScheduledDays = 0;
          nextDueAt = Number(existing.created_at || now);
          nextLastReviewedAt = null;
          nextReviewCount = 0;
          nextStatus = 'new';
        } else if (
          body.increment_review
          || (body.status && ['learning', 'mastered'].includes(body.status) && body.status !== existing.status && isFreshPayload)
        ) {
          const requestedStatus = ['new', 'learning', 'mastered'].includes(body.status) ? body.status : existing.status;
          const legacyMig = migrateLegacyVocabFSRS({
            status: requestedStatus,
            reviewCount: nextReviewCount,
            createdAt: existing.created_at,
            updatedAt: now,
          });
          nextStatus = requestedStatus;
          nextFsrsState = legacyMig.fsrs_state;
          nextStability = legacyMig.stability;
          nextDifficulty = legacyMig.difficulty;
          nextReps = legacyMig.reps;
          nextScheduledDays = legacyMig.scheduled_days;
          nextDueAt = legacyMig.due_at;
          nextLastReviewedAt = legacyMig.last_reviewed_at;
        }

        const nextUpdatedAt = Math.max(now, exUpdatedAt, nums.updated_at !== undefined ? Math.round(nums.updated_at) : 0);

        stmt(`
          UPDATE vocab SET
            status = ?, meaning = ?, ai_note = ?, encounters_json = ?,
            review_count = ?, fsrs_state = ?, stability = ?, difficulty = ?,
            reps = ?, lapses = ?, due_at = ?, last_reviewed_at = ?,
            scheduled_days = ?, updated_at = ?
          WHERE id = ?
        `).run(
          nextStatus,
          meaning,
          aiNote,
          JSON.stringify(mergedEncounters),
          nextReviewCount,
          nextFsrsState,
          nextStability,
          nextDifficulty,
          nextReps,
          nextLapses,
          nextDueAt,
          nextLastReviewedAt,
          nextScheduledDays,
          nextUpdatedAt,
          vocabId,
        );
        const updated = stmt('SELECT * FROM vocab WHERE id = ?').get(vocabId);
        return formatVocab(updated);
      });

      if (!updatedItem) return fail(res, 404, '生词不存在');
      return json(res, 200, { ok: true, item: updatedItem });
    }
    if (method === 'DELETE') {
      requireScope(principal, 'ingest');
      const r = stmt('DELETE FROM vocab WHERE id = ?').run(vocabId);
      if (r.changes === 0) return fail(res, 404, '生词不存在');
      return json(res, 200, { ok: true, deleted: vocabId });
    }
  }

  return fail(res, 404, 'Not Found');
}

const PRUNE_TOKEN_RETENTION_MS = 30 * DAY_MS;

function runPeriodicMaintenance(now = Date.now()) {
  const cutoff = now - PRUNE_TOKEN_RETENTION_MS;
  withImmediateTx(db, () => {
    stmt('DELETE FROM web_sessions WHERE expires_at < ?').run(now);
    stmt('DELETE FROM oauth_codes WHERE expires_at < ?').run(now - DAY_MS);
    stmt(
      'DELETE FROM oauth_refresh_tokens WHERE (revoked_at IS NOT NULL AND revoked_at < ?) OR expires_at < ?',
    ).run(cutoff, cutoff);
    stmt(`
      DELETE FROM access_tokens
      WHERE (
        (revoked_at IS NOT NULL AND revoked_at < ?)
        OR (expires_at IS NOT NULL AND expires_at < ?)
      )
      AND NOT EXISTS (
        SELECT 1 FROM oauth_refresh_tokens rt
        WHERE rt.access_token_id = access_tokens.id
          AND rt.revoked_at IS NULL
          AND rt.expires_at > ?
      )
    `).run(cutoff, cutoff, now);
  });
  stagedAudioStore.sweepExpired(now);
  sweepAudioJobs(now);
  sweepExpiredBuckets(authFailBuckets, AUTH_FAIL_WINDOW_MS, now);
  sweepExpiredBuckets(dcrBuckets, DCR_WINDOW_MS, now);
}

runPeriodicMaintenance();
let maintenanceTimer = setInterval(() => {
  try {
    runPeriodicMaintenance();
  } catch {}
}, 15 * 60_000);
maintenanceTimer.unref();

const server = http.createServer(async (req, res) => {
  res.req = req;
  try {
    await handleRequest(req, res);
  } catch (err) {
    const status = Number.isInteger(err?.status) ? err.status : 500;
    if (status >= 500) {
      process.stderr.write(`[anyread-server] ${new Date().toISOString()} internal error: ${err?.message || err}\n`);
    }
    if (!res.headersSent) {
      fail(res, status, status >= 500 ? '服务内部错误' : err.message, err?.details, {}, Boolean(err?.closeConnection));
    } else {
      try { res.destroy(); } catch {}
    }
  }
});

server.headersTimeout = 15_000;
server.requestTimeout = 300_000;
server.keepAliveTimeout = 5_000;

server.listen(port, host, () => {
  if (startupBootstrapSetupToken) {
    process.stdout.write(
      `[anyread-server] First-boot setup token (required for non-loopback / Docker / reverse-proxy setup): ${startupBootstrapSetupToken}\n`,
    );
    startupBootstrapSetupToken = '';
  }
  process.stdout.write(`[anyread-server] listening on http://${host}:${port}${prefix} (mcp=/read/mcp, db=${file})\n`);
});

let shuttingDown = false;
async function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  if (maintenanceTimer) {
    clearInterval(maintenanceTimer);
    maintenanceTimer = null;
  }
  for (const entry of inFlightHeavyJobs) {
    try { entry.abortController?.abort(new Error('server_shutdown')); } catch {}
  }
  for (const job of activeAudioJobByArticle.values()) {
    try { job.abortController?.abort(new Error('server_shutdown')); } catch {}
  }
  if (typeof server.closeIdleConnections === 'function') {
    try { server.closeIdleConnections(); } catch {}
  }
  const closeServerPromise = new Promise(resolveClose => {
    server.close(() => resolveClose());
  });
  const activeJobPromises = [...inFlightHeavyJobs]
    .map(e => e.promise)
    .filter(Boolean);
  await Promise.race([
    Promise.allSettled([closeServerPromise, ...activeJobPromises]),
    new Promise(r => setTimeout(r, 2500).unref()),
  ]);
  if (typeof server.closeAllConnections === 'function') {
    try { server.closeAllConnections(); } catch {}
  }
  try {
    stmtCache.clear();
    db.exec('PRAGMA wal_checkpoint(TRUNCATE)');
    db.close();
  } catch {}
  process.exit(0);
}
process.on('SIGINT', () => { void shutdown(); });
process.on('SIGTERM', () => { void shutdown(); });
