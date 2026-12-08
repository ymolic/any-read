import http from 'node:http';
import { isIP } from 'node:net';
import { DatabaseSync } from 'node:sqlite';
import { createHash, createHmac, randomBytes, randomUUID, scryptSync, timingSafeEqual } from 'node:crypto';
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
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { ALLOWED_SCOPES, validateAndNormalizeArticle } from './ingest-schema.mjs';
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
const MAX_CONCURRENT_AUDIO_JOBS = Math.max(1, Math.min(8, Number(process.env.READ_MAX_AUDIO_JOBS || 2)));
const MAX_BODY_BYTES = 4 * 1024 * 1024;
const MAX_AUDIO_BYTES = 25 * 1024 * 1024;
const MAX_LIMIT_ENTRIES = 2000;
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
    throw new Error('Unsafe database directory');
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

ensurePrivateDirectory(dirname(file));
ensurePrivateDirectory(audioDir);
for (const entry of readdirSync(audioDir)) {
  if (entry.startsWith('.tmp_')) {
    try { unlinkSync(join(audioDir, entry)); } catch {}
  }
}
protectDatabaseFiles();
const speechVault = new SpeechSecretVault(join(dirname(file), '.speech_master.key'));
const stagedAudioStore = new StagedAudioStore(
  join(tmpdir(), `anyread-staged-${createHash('sha256').update(file).digest('hex').slice(0, 16)}`),
);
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
  const pRaw = raw.paragraph_index;
  const paragraphIndex = pRaw !== undefined && pRaw !== null && Number.isInteger(Number(pRaw)) && Number(pRaw) >= 0
    ? Number(pRaw)
    : undefined;
  const seenNum = Number(raw.seen_at);
  const seenAt = Number.isFinite(seenNum) && seenNum > 0 ? Math.round(seenNum) : fallbackSeenAt;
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
protectDatabaseFiles();

const stmt = sql => db.prepare(sql);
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

function hashPassword(password) {
  const salt = randomBytes(16).toString('hex');
  const derived = scryptSync(password, salt, 64).toString('hex');
  return `scrypt$${salt}$${derived}`;
}

function verifyPassword(password, stored) {
  const parts = String(stored || '').split('$');
  if (parts.length !== 3 || parts[0] !== 'scrypt') return false;
  const [, salt, hex] = parts;
  const derived = scryptSync(password, salt, 64);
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

function resetArmedOwnerPassword(username, newPassword, providedResetToken, ip) {
  if (isRateLimited(ip, 8)) {
    throw httpError(429, '尝试次数过多，请 10 分钟后再试');
  }
  const err = validateCredentials(username, newPassword);
  if (err) throw httpError(400, err);
  const cleanResetToken = String(providedResetToken || '').trim();
  const candHashBuf = Buffer.from(sha256(cleanResetToken || '__missing_reset_token__'), 'hex');
  const pwHash = hashPassword(newPassword);
  const now = Date.now();
  db.exec('BEGIN IMMEDIATE');
  let committed = false;
  try {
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
      db.exec('COMMIT');
      committed = true;
      throw httpError(403, '单次密码重设窗口已过期或已使用，请重新执行 arm-reset');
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
      db.exec('COMMIT');
      committed = true;
      recordAuthFailure(ip);
      throw httpError(403, '一次性重设凭证无效或主账号用户名不匹配');
    }

    const consumed = stmt("DELETE FROM server_meta WHERE key = 'owner_password_reset_token_hash' AND value = ?").run(storedHex);
    clearArmedPasswordReset();
    if (consumed.changes !== 1) {
      db.exec('ROLLBACK');
      committed = true;
      throw httpError(403, '单次密码重设凭证已被消费');
    }

    stmt('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?').run(pwHash, now, user.id);
    // Revoke all browser sessions, unconsumed OAuth authorization codes, OAuth refresh tokens,
    // app_session device tokens, oauth_agent access tokens, and (by default) manual_agent static API keys.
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
    db.exec('COMMIT');
    committed = true;
    return { id: user.id, username: user.username, manualTokensPreserved: preserveManualTokens };
  } catch (e) {
    if (!committed) {
      try { db.exec('ROLLBACK'); } catch {}
    }
    throw e;
  }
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

function registerOwnerUser(username, password, providedSetupToken = '', ip = 'unknown', requireSetupToken = true) {
  if (isRateLimited(ip, 12)) {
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
  const pwHash = hashPassword(password);
  db.exec('BEGIN IMMEDIATE');
  let committed = false;
  try {
    const cnt = Number(stmt('SELECT COUNT(*) AS cnt FROM users').get()?.cnt || 0);
    if (cnt > 0) {
      db.exec('ROLLBACK');
      committed = true;
      throw httpError(403, '主账号已存在（单人私有模式），请直接登录');
    }
    stmt('INSERT INTO users (id, username, password_hash, created_at, updated_at) VALUES (?, ?, ?, ?, ?)').run(
      id, username, pwHash, now, now,
    );
    stmt("DELETE FROM server_meta WHERE key = 'owner_setup_token_hash'").run();
    db.exec('COMMIT');
    committed = true;
  } catch (e) {
    if (!committed) {
      try { db.exec('ROLLBACK'); } catch {}
    }
    throw e;
  }
  return { id, username };
}

function authenticateOwnerUser(username, password, ip) {
  if (isRateLimited(ip, 15)) {
    throw httpError(429, '登录失败次数过多，请 10 分钟后再试');
  }
  const user = stmt('SELECT id, username, password_hash FROM users WHERE LOWER(username) = LOWER(?)').get(username);
  if (!user || !verifyPassword(password, user.password_hash)) {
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
    if (k) out[k] = decodeURIComponent(v);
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
  const rawProto = trusted
    ? String(req.headers['x-forwarded-proto'] || '').split(',')[0].trim().toLowerCase()
    : 'http';
  const proto = rawProto === 'https' ? 'https' : 'http';
  const fallbackHost = `${host === '0.0.0.0' || host === '::' ? '127.0.0.1' : host}:${port}`;
  const candidateHost = trusted
    ? (String(req.headers['x-forwarded-host'] || '').split(',')[0].trim() || String(req.headers.host || '').trim())
    : String(req.headers.host || '').trim();
  const safeHost = SAFE_ORIGIN_HOST_RE.test(candidateHost) ? candidateHost : fallbackHost;
  return `${proto}://${safeHost}`;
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

// --- Rate limiters ---
const authFailBuckets = new Map();
const dcrBuckets = new Map();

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
      return normalizeRateLimitIp(hops[hops.length - 1]);
    }
  }
  return normalizeRateLimitIp(req.socket?.remoteAddress);
}

function isRateLimited(ip, limit = 30) {
  const now = Date.now();
  const entry = authFailBuckets.get(ip);
  if (!entry) return false;
  if (now - entry.windowStart > 10 * 60_000) {
    authFailBuckets.delete(ip);
    return false;
  }
  return entry.count >= limit;
}

function recordAuthFailure(ip) {
  const now = Date.now();
  const entry = authFailBuckets.get(ip);
  if (!entry || now - entry.windowStart > 10 * 60_000) {
    if (authFailBuckets.size >= MAX_LIMIT_ENTRIES) {
      const oldestKey = authFailBuckets.keys().next().value;
      if (oldestKey) authFailBuckets.delete(oldestKey);
    }
    authFailBuckets.set(ip, { count: 1, windowStart: now });
  } else {
    entry.count += 1;
  }
}

function consumeDcrQuota(ip) {
  const now = Date.now();
  const entry = dcrBuckets.get(ip);
  if (!entry || now - entry.windowStart > 60 * 60_000) {
    if (dcrBuckets.size >= MAX_LIMIT_ENTRIES) {
      const oldestKey = dcrBuckets.keys().next().value;
      if (oldestKey) dcrBuckets.delete(oldestKey);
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

function json(res, status, data, extraHeaders = {}) {
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...extraHeaders,
  });
  res.end(JSON.stringify(data));
}

function html(res, status, markup, extraHeaders = {}) {
  res.writeHead(status, {
    'content-type': 'text/html; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    'x-frame-options': 'DENY',
    'referrer-policy': 'no-referrer',
    'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'self'; frame-ancestors 'none'",
    ...extraHeaders,
  });
  res.end(markup);
}

function redirect(res, location, extraHeaders = {}) {
  res.writeHead(302, {
    location,
    'cache-control': 'no-store',
    'referrer-policy': 'no-referrer',
    ...extraHeaders,
  });
  res.end();
}

function fail(res, status, error, details = undefined, extraHeaders = {}) {
  const payload = details ? { error, details } : { error };
  json(res, status, payload, extraHeaders);
}

const httpError = (status, message, details = undefined) => Object.assign(new Error(message), { status, details });

async function readRawBody(req, maxBytes = MAX_BODY_BYTES) {
  if (Number(req.headers['content-length']) > maxBytes) {
    req.resume();
    throw httpError(413, '请求体过大');
  }
  let bytes = 0;
  const chunks = [];
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    bytes += chunk.length;
    if (bytes > maxBytes) {
      req.resume();
      throw httpError(413, '请求体过大');
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

async function readJSON(req, maxBytes = MAX_BODY_BYTES) {
  if (!/^application\/json(?:\s*;[^\r\n]*)?$/i.test(req.headers['content-type'] || '')) {
    req.resume();
    throw httpError(415, '需要 Content-Type: application/json');
  }
  const buf = await readRawBody(req, maxBytes);
  try {
    return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(buf));
  } catch {
    throw httpError(400, '无效 JSON 请求体');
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

function authenticateBearer(req) {
  const ip = clientIp(req);
  if (isRateLimited(ip)) {
    throw httpError(429, '认证失败次数过多，请稍后再试');
  }
  const auth = String(req.headers.authorization || '');
  const m = /^Bearer\s+([A-Za-z0-9._~-]{16,160})$/.exec(auth);
  if (!m) {
    recordAuthFailure(ip);
    throw httpError(401, '未登录或缺少有效凭证');
  }
  const tokenHash = sha256(m[1]);
  const row = stmt(`
    SELECT id, token_hash, label, scopes, default_submitted_by, revoked_at, expires_at, kind, client_id, user_id, resource
    FROM access_tokens
    WHERE token_hash = ?
  `).get(tokenHash);

  if (!row || row.revoked_at !== null || (row.expires_at && row.expires_at < Date.now())) {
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
  stmt('UPDATE access_tokens SET last_used_at = ? WHERE id = ?').run(Date.now(), row.id);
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
function upsertNormalizedArticle(a, warnings = []) {
  const now = Date.now();
  let existing = null;
  if (a.external_id) {
    existing = stmt('SELECT id, created_at, duration_sec, audio_url, audio_source, paragraphs_json FROM articles WHERE external_id = ?').get(a.external_id);
  }
  if (existing) {
    const hasNewAudioUrl = Boolean(a.audio_url);
    const existingAudioUrl = existing.audio_url || '';
    const existingAudioSource = ALLOWED_AUDIO_SOURCES.has(existing.audio_source || '')
      ? (existing.audio_source || (/^https?:\/\//i.test(existingAudioUrl) ? 'external' : ''))
      : (/^https?:\/\//i.test(existingAudioUrl) ? 'external' : '');
    const hasExistingAudio = Boolean(existingAudioUrl || existingAudioSource);

    const nextAudioUrl = hasNewAudioUrl ? a.audio_url : existingAudioUrl;
    const rawCandidateSource = hasNewAudioUrl
      ? (a.audio_source || (/^https?:\/\//i.test(a.audio_url) ? 'external' : existingAudioSource))
      : existingAudioSource;
    const nextAudioSource = ALLOWED_AUDIO_SOURCES.has(rawCandidateSource) ? rawCandidateSource : '';
    const nextDurationSec = hasNewAudioUrl
      ? (a.duration_sec ?? existing.duration_sec ?? null)
      : hasExistingAudio
        ? (existing.duration_sec ?? a.duration_sec ?? null)
        : (a.duration_sec ?? existing.duration_sec ?? null);

    if (hasExistingAudio && nextAudioUrl === existingAudioUrl) {
      const oldSentences = JSON.parse(existing.paragraphs_json).flatMap(p => p.sentences);
      const newSentences = a.paragraphs.flatMap(p => p.sentences);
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
      deleteArticleAudioFiles(existing.id);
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
      JSON.stringify(a.tags), nextDurationSec, nextAudioUrl, nextAudioUrl, nextAudioSource, JSON.stringify(a.paragraphs),
      a.word_count, a.sentence_count, now, existing.id,
    );
    const updated = stmt('SELECT * FROM articles WHERE id = ?').get(existing.id);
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
  const created = stmt('SELECT * FROM articles WHERE id = ?').get(id);
  return { action: 'created', status: 201, warnings, article: formatArticleSummary(created) };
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

async function streamAudioUploadToDisk(req, articleId, declaredMime) {
  const declaredLen = req.headers['content-length'] !== undefined ? Number(req.headers['content-length']) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen > MAX_AUDIO_BYTES)) {
    req.resume();
    throw httpError(413, '音频文件超过 25 MiB 上限');
  }
  if (declaredLen !== null && declaredLen < 16) {
    req.resume();
    throw httpError(400, '音频文件过小或为空');
  }

  const dirInfo = lstatSync(audioDir);
  if (!dirInfo.isDirectory() || dirInfo.isSymbolicLink()) {
    req.resume();
    throw httpError(500, '音频存储目录不安全');
  }

  const tmpPath = resolve(audioDir, `.tmp_${articleId}_${randomUUID()}`);
  if (dirname(tmpPath) !== audioDir) {
    req.resume();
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
        req.resume();
        throw httpError(413, '音频文件超过 25 MiB 上限');
      }
      if (!magicChecked) {
        headBuf = headBuf.length === 0 ? Buffer.from(chunk.subarray(0, 16)) : Buffer.concat([headBuf, chunk]).subarray(0, 16);
        if (headBuf.length >= 12) {
          magicChecked = true;
          if (!matchesAudioMagicBytes(headBuf, declaredMime.family)) {
            cleanupTmp();
            req.resume();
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
    const finalPath = resolveSafeAudioFilePath(articleId, declaredMime.ext);
    const otherExt = declaredMime.ext === '.m4a' ? '.mp3' : '.m4a';
    const otherPath = resolveSafeAudioFilePath(articleId, otherExt);

    renameSync(tmpPath, finalPath);
    chmodSync(finalPath, 0o600);
    try { unlinkSync(otherPath); } catch (e) { if (e?.code !== 'ENOENT') throw e; }

    return { totalBytes, contentType: declaredMime.canonicalMime };
  } catch (err) {
    cleanupTmp();
    throw err;
  }
}

async function pipeAudioStream(req, res, filePath, options = undefined) {
  await new Promise((resolvePipe, rejectPipe) => {
    const rs = createReadStream(filePath, options);
    const onClose = () => {
      rs.destroy();
      resolvePipe();
    };
    res.once('close', onClose);
    res.once('finish', () => {
      res.removeListener('close', onClose);
      resolvePipe();
    });
    rs.once('error', err => {
      res.removeListener('close', onClose);
      rejectPipe(err);
    });
    rs.pipe(res);
  });
}

// ID ordering stays stable when progress, stars, or review timestamps change between pages.
function sendSyncPage(res, table, cursor) {
  const articles = table === 'articles';
  const rows = articles
    ? stmt('SELECT * FROM articles WHERE is_archived = 0 AND id > ? ORDER BY id LIMIT 101').all(cursor)
    : stmt('SELECT * FROM vocab WHERE id > ? ORDER BY id LIMIT 101').all(cursor);
  const page = rows.slice(0, 100);
  return json(res, 200, {
    ok: true,
    [articles ? 'articles' : 'items']: page.map(articles ? formatArticleSummary : formatVocab),
    next_cursor: rows.length > page.length ? page.at(-1).id : null,
  });
}

function queryArticles({ platform = '', submittedBy = '', q = '', includeArchived = false, updatedAfter = 0, limit = 50, offset = 0 }) {
  const where = [];
  const params = [];
  if (!includeArchived) where.push('is_archived = 0');
  if (platform) { where.push('source_platform = ?'); params.push(String(platform).trim().toLowerCase()); }
  if (submittedBy) { where.push('submitted_by = ?'); params.push(String(submittedBy).trim()); }
  if (Number.isFinite(updatedAfter) && updatedAfter > 0) {
    where.push('updated_at > ?');
    params.push(Math.floor(updatedAfter));
  }
  if (q) {
    where.push('(title LIKE ? OR title_zh LIKE ? OR source_author LIKE ? OR summary LIKE ? OR tags_json LIKE ?)');
    const pat = `%${String(q).trim()}%`;
    params.push(pat, pat, pat, pat, pat);
  }
  const whereSql = where.length ? `WHERE ${where.join(' AND ')}` : '';
  const rows = stmt(`
    SELECT * FROM articles ${whereSql}
    ORDER BY is_starred DESC, updated_at DESC
    LIMIT ? OFFSET ?
  `).all(...params, limit, offset);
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
    groqModel: (row?.groq_model || DEFAULT_GROQ_MODEL).trim() || DEFAULT_GROQ_MODEL,
    deepgramEnabled: row ? Boolean(row.deepgram_enabled) : true,
    deepgramApiKey: dbDgKey || envDgKey,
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
    groq_model: cfg.groqModel,
    deepgram_enabled: cfg.deepgramEnabled,
    deepgram_configured: deepgramConfigured,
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

async function streamRawMediaToFile(req, destPath, maxBytes = 120 * 1024 * 1024) {
  const declaredLen = req.headers['content-length'] !== undefined ? Number(req.headers['content-length']) : null;
  if (declaredLen !== null && (!Number.isFinite(declaredLen) || declaredLen > maxBytes)) {
    req.resume();
    throw httpError(413, `上传媒体超出 ${Math.round(maxBytes / (1024 * 1024))} MiB 上限`);
  }
  let fd = openSync(destPath, 'wx', 0o600);
  let totalBytes = 0;
  try {
    for await (const chunk of req.iterator({ destroyOnReturn: false })) {
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        req.resume();
        throw httpError(413, `上传媒体超出 ${Math.round(maxBytes / (1024 * 1024))} MiB 上限`);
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

async function acquireSourceMediaIntoDir({ workDir, mediaUrl, referer, userAgent, mediaBase64, rawStreamReq }) {
  const sourcePath = join(workDir, 'input_media.bin');
  if (rawStreamReq) {
    await streamRawMediaToFile(rawStreamReq, sourcePath);
    return sourcePath;
  }
  const cleanB64 = String(mediaBase64 ?? '').trim().replace(/^data:[^;]+;base64,/i, '');
  if (cleanB64) {
    if (cleanB64.length > 34 * 1024 * 1024) {
      throw httpError(413, 'media_base64 超过 25 MiB 体积上限');
    }
    const buf = Buffer.from(cleanB64, 'base64');
    if (buf.length < 32) {
      throw httpError(400, 'media_base64 解码后数据为空或过短');
    }
    writeFileSync(sourcePath, buf, { mode: 0o600 });
    return sourcePath;
  }
  const cleanUrl = String(mediaUrl ?? '').trim();
  if (cleanUrl) {
    await downloadMediaSafely({
      mediaUrl: cleanUrl,
      destPath: sourcePath,
      referer,
      userAgent,
      allowLoopback: process.env.READ_ALLOW_LOOPBACK_MEDIA === '1',
    });
    return sourcePath;
  }
  throw httpError(400, '请提供 media_url、staged_audio_id 或本地媒体文件');
}

function installHostedAudioAtomically(articleId, srcPath, ext) {
  const safeExt = ext === '.mp3' ? '.mp3' : '.m4a';
  const stagePath = resolve(audioDir, `.tmp_${articleId}_${randomUUID()}`);
  if (dirname(stagePath) !== audioDir) {
    throw httpError(400, '非法音频暂存路径');
  }
  copyFileSync(srcPath, stagePath);
  chmodSync(stagePath, 0o600);

  const finalPath = resolveSafeAudioFilePath(articleId, safeExt);
  const otherPath = resolveSafeAudioFilePath(articleId, safeExt === '.m4a' ? '.mp3' : '.m4a');
  renameSync(stagePath, finalPath);
  chmodSync(finalPath, 0o600);
  try {
    unlinkSync(otherPath);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  return statSyncSafeSize(finalPath);
}

function statSyncSafeSize(filePath) {
  try {
    return lstatSync(filePath).size;
  } catch {
    return 0;
  }
}

let activeTranscribeCount = 0;

function assertHeavyAudioCapacity() {
  sweepAudioJobs();
  if (activeAudioJobByArticle.size + activeTranscribeCount >= MAX_CONCURRENT_AUDIO_JOBS) {
    throw httpError(429, `当前已有 ${MAX_CONCURRENT_AUDIO_JOBS} 个进行中的音轨抽轨或合成任务，请稍后重试`);
  }
}

async function transcribeMediaOp({ mediaUrl, referer, userAgent, mediaBase64, rawStreamReq }) {
  assertHeavyAudioCapacity();
  const speechConfig = getEffectiveSpeechConfig();
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-transcribe-'));
  activeTranscribeCount += 1;
  try {
    const sourcePath = await acquireSourceMediaIntoDir({
      workDir,
      mediaUrl,
      referer,
      userAgent,
      mediaBase64,
      rawStreamReq,
    });
    const extracted = await extractNormalizedAudioTrack({
      inputPath: sourcePath,
      outputDir: workDir,
      baseName: 'extracted',
    });
    try { unlinkSync(sourcePath); } catch {}

    const asr = await transcribeAudioWords({
      audioPath: extracted.audioPath,
      mimeType: extracted.mimeType,
      speechConfig,
      endpoints: getSpeechEndpoints(),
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
    activeTranscribeCount = Math.max(0, activeTranscribeCount - 1);
    rmSync(workDir, { recursive: true, force: true });
  }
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
  if (rawWaitSec === undefined || rawWaitSec === null || rawWaitSec === '') return fallbackMs;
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
  };

  const updateProgress = patch => {
    if (job.status !== 'in_progress') return;
    if (patch.stage) job.stage = patch.stage;
    if (Number.isInteger(patch.completedChunks)) job.completedChunks = patch.completedChunks;
    if (Number.isInteger(patch.totalChunks)) job.totalChunks = patch.totalChunks;
    if (patch.voiceId) job.voiceId = patch.voiceId;
    job.updatedAt = Date.now();
  };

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
        stage: job.stage,
        status: job.error.status,
        code: job.error.code,
        elapsed_ms: job.finishedAt - job.createdAt,
      });
    } finally {
      if (activeAudioJobByArticle.get(articleId)?.id === job.id) {
        activeAudioJobByArticle.delete(articleId);
      }
    }
  })();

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
    const row = stmt('SELECT * FROM articles WHERE id = ?').get(cleanArticleId);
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
    if (rawStreamReq) rawStreamReq.resume();
    throw httpError(400, '非法 article_id');
  }
  const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
  if (!row) {
    if (rawStreamReq) rawStreamReq.resume();
    throw httpError(404, '文章不存在');
  }

  sweepAudioJobs();
  const activeJob = activeAudioJobByArticle.get(articleId);
  if (activeJob) {
    if (rawStreamReq) rawStreamReq.resume();
    if (activeJob.kind !== 'extract') {
      throw httpError(
        409,
        `该文章已有进行中的音轨合成任务（job_id=${activeJob.id}），请先调用 anyread_get_audio_job 等待其完成后再操作`,
      );
    }
    logAudioJob('dedup_attach', { job_id: activeJob.id, article_id: articleId, kind: 'extract' });
    await waitForAudioJob(activeJob, resolveAudioWaitMs(waitSec));
    return finalizeOrReturnAudioJob(activeJob, { deduplicated: true, throwOnFailure: true });
  }

  if (!force && row.audio_source === 'original' && findHostedAudioOnDisk(articleId)) {
    if (rawStreamReq) rawStreamReq.resume();
    const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(articleId);
    return {
      status: 'completed',
      action: 'already_exists',
      audio_source: 'original',
      duration_sec: row.duration_sec,
      article: formatArticleDetail(row, anns),
    };
  }

  const paragraphs = parseJsonSafe(row.paragraphs_json, []);
  if (!paragraphs.length) {
    if (rawStreamReq) rawStreamReq.resume();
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
    const audioBytes = installHostedAudioAtomically(articleId, staged.audioPath, staged.meta.ext);
    staged.cleanup();

    const now = Date.now();
    const canonicalPath = `/v1/articles/${articleId}/audio`;
    stmt(`
      UPDATE articles SET
        audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'original', duration_sec = ?, paragraphs_json = ?, updated_at = ?
      WHERE id = ?
    `).run(canonicalPath, alignment.durationSec, JSON.stringify(alignment.paragraphs), now, articleId);

    const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
    return {
      status: 'completed',
      action: 'attached_from_staged',
      audio_source: 'original',
      provider_used: staged.meta.providerUsed,
      matched_words: alignment.matchedWords,
      total_words: alignment.totalArticleWords,
      matched_ratio: alignment.matchedRatio,
      duration_sec: alignment.durationSec,
      audio_bytes: audioBytes,
      sentence_count: alignment.timestamps.length,
      article: formatArticleSummary(updated),
    };
  }

  const speechConfig = getEffectiveSpeechConfig();
  const canGroq = speechConfig?.groqEnabled !== false && Boolean(String(speechConfig?.groqApiKey ?? '').trim());
  const canDeepgram = speechConfig?.deepgramEnabled !== false && Boolean(String(speechConfig?.deepgramApiKey ?? '').trim());
  if (!canGroq && !canDeepgram) {
    if (rawStreamReq) rawStreamReq.resume();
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

  try {
    assertHeavyAudioCapacity();
  } catch (err) {
    if (rawStreamReq) rawStreamReq.resume();
    throw err;
  }

  const workDir = mkdtempSync(join(tmpdir(), 'anyread-attach-'));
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
      runner: async updateProgress => {
      try {
        const sourcePath = await acquireSourceMediaIntoDir({
          workDir,
          mediaUrl,
          referer,
          userAgent,
          mediaBase64,
          rawStreamReq,
        }).finally(() => finishUpload?.());
        updateProgress({ stage: 'extracting' });
        const extracted = await extractNormalizedAudioTrack({
          inputPath: sourcePath,
          outputDir: workDir,
          baseName: 'extracted',
        });
        try { unlinkSync(sourcePath); } catch {}

        updateProgress({ stage: 'aligning' });
        const asr = await transcribeAudioWords({
          audioPath: extracted.audioPath,
          mimeType: extracted.mimeType,
          speechConfig,
          endpoints: getSpeechEndpoints(),
        });
        const alignment = alignTranscript({
          paragraphs,
          asrWords: asr.words,
          audioDurationSec: extracted.durationSec ?? asr.durationSec,
        });

        updateProgress({ stage: 'saving' });
        verifyAudioJobInput(row);
        const audioBytes = installHostedAudioAtomically(articleId, extracted.audioPath, extracted.ext);

        const now = Date.now();
        const canonicalPath = `/v1/articles/${articleId}/audio`;
        stmt(`
          UPDATE articles SET
            audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'original', duration_sec = ?, paragraphs_json = ?, updated_at = ?
          WHERE id = ?
        `).run(canonicalPath, alignment.durationSec, JSON.stringify(alignment.paragraphs), now, articleId);

        const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        return {
          action: 'extracted_and_aligned',
          audio_source: 'original',
          provider_used: asr.providerUsed,
          did_fallback: asr.didFallback,
          matched_words: alignment.matchedWords,
          total_words: alignment.totalArticleWords,
          matched_ratio: alignment.matchedRatio,
          duration_sec: alignment.durationSec,
          audio_bytes: audioBytes,
          sentence_count: alignment.timestamps.length,
          article: formatArticleSummary(updated),
        };
      } finally {
        rmSync(workDir, { recursive: true, force: true });
      }
    },
    });
  } catch (err) {
    rmSync(workDir, { recursive: true, force: true });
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
        audio_source: 'deepgram_tts',
        duration_sec: row.duration_sec,
        audio_bytes: existingDisk.size,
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
    runner: async updateProgress => {
      const workDir = mkdtempSync(join(tmpdir(), 'anyread-tts-'));
      try {
        const synth = await synthesizeAuraAudio({
          paragraphs,
          voiceId: resolvedVoice,
          speechConfig,
          workDir,
          endpoints: getSpeechEndpoints(),
          onProgress: updateProgress,
        });

        updateProgress({ stage: 'saving' });
        verifyAudioJobInput(row);
        const audioBytes = installHostedAudioAtomically(articleId, synth.audioPath, synth.ext);

        const now = Date.now();
        const canonicalPath = `/v1/articles/${articleId}/audio`;
        stmt(`
          UPDATE articles SET
            audio_revision = audio_revision + 1, audio_url = ?, audio_source = 'deepgram_tts', duration_sec = ?, paragraphs_json = ?, updated_at = ?
          WHERE id = ?
        `).run(canonicalPath, synth.alignment.durationSec, JSON.stringify(synth.alignment.paragraphs), now, articleId);

        const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        return {
          action: 'synthesized',
          audio_source: 'deepgram_tts',
          voice_id: synth.voiceId,
          chunk_count: synth.chunkCount,
          alignment_engine: synth.alignmentEngine,
          matched_ratio: synth.alignment.matchedRatio,
          duration_sec: synth.alignment.durationSec,
          audio_bytes: audioBytes,
          sentence_count: synth.alignment.timestamps.length,
          article: formatArticleSummary(updated),
        };
      } finally {
        rmSync(workDir, { recursive: true, force: true });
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
function normalizeDedicatedPath(rawPath) {
  if (rawPath === '/read' || rawPath === '/read/') return '/console';
  if (rawPath === '/read/mcp') return '/mcp';
  if (rawPath.startsWith('/read/oauth/')) return rawPath.slice('/read'.length);
  if (rawPath === '/read/console' || rawPath.startsWith('/read/console/')) return rawPath.slice('/read'.length);
  return rawPath;
}

async function handleOAuthAndMcp(req, res, url, rawPath, method) {
  const path = normalizeDedicatedPath(rawPath);
  const origin = publicOriginFor(req);
  const mcpUrl = `${origin}/mcp`;
  const prmUrl = `${origin}/.well-known/oauth-protected-resource/mcp`;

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
      authorization_servers: [origin],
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
    json(res, 200, {
      issuer: origin,
      authorization_endpoint: `${origin}/oauth/authorize`,
      token_endpoint: `${origin}/oauth/token`,
      registration_endpoint: `${origin}/oauth/register`,
      revocation_endpoint: `${origin}/oauth/revoke`,
      response_types_supported: ['code'],
      response_modes_supported: ['query'],
      grant_types_supported: ['authorization_code', 'refresh_token'],
      token_endpoint_auth_methods_supported: ['none', 'client_secret_post', 'client_secret_basic'],
      code_challenge_methods_supported: ['S256'],
      scopes_supported: ['read', 'ingest'],
      service_documentation: `${origin}/console`,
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
      html(res, 400, renderErrorPage({ title: '未知的 Agent 客户端', message: 'client_id 未注册，请返回客户端重试。' }));
      return true;
    }
    const registeredUris = parseJsonSafe(client.redirect_uris_json, []);
    if (!redirectUri || !redirectUriMatches(registeredUris, redirectUri)) {
      html(res, 400, renderErrorPage({ title: '回调地址不匹配', message: 'redirect_uri 与客户端注册信息不符，已拒绝授权。' }));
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
      html(res, 403, renderErrorPage({ title: '授权请求校验失败', message: '授权上下文签名无效或已被篡改，请返回客户端重新发起授权。' }));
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

    // Handle inline setup/login submission on /read/oauth/authorize
    if (method === 'POST' && (params.auth_action === 'login' || params.auth_action === 'setup')) {
      const needSetupToken = isSetupTokenRequiredFor(req);
      const ownerReady = isOwnerInitialized();
      if (!verifyAnonCsrf(params.csrf_token)) {
        html(res, 403, renderAuthPage({
          initialized: ownerReady,
          setupTokenRequired: needSetupToken,
          actionPath: '/oauth/authorize',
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
          user = registerOwnerUser(username, password, params.setup_token, clientIp(req), needSetupToken);
        } else {
          user = authenticateOwnerUser(username, password, clientIp(req));
        }
        const created = createWebSession(user.id);
        session = { id: created.id, userId: user.id, username: user.username, csrfToken: created.csrfToken };
        setCookieHeader = buildSessionCookie(created.raw, origin, false);
      } catch (e) {
        const nowInit = isOwnerInitialized();
        html(res, e?.status || 400, renderAuthPage({
          initialized: nowInit,
          setupTokenRequired: isSetupTokenRequiredFor(req),
          actionPath: '/oauth/authorize',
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
        actionPath: '/oauth/authorize',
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
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: 'CSRF 校验未通过，请刷新后重试。' }));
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
          }));
          return true;
        }
        html(res, 400, renderErrorPage({ title: '授权范围非法', message: '批准的权限超出了客户端申请的范围，已拒绝授权。' }));
        return true;
      }
      const grantedScopes = approvedCheck.scopes;
      const submittedBy = String(params.submitted_by || '').trim().slice(0, 40) || deriveSubmittedBy(client.client_name);
      const rawCode = randomToken('ar_code_', 24);
      const now = Date.now();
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
    }), headers);
    return true;
  }

  // 5. OAuth 2.1 Token Endpoint (authorization_code + refresh_token)
  if (method === 'POST' && path === '/oauth/token') {
    const ip = clientIp(req);
    if (isRateLimited(ip, 30)) {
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

      // Atomically consume single-use code
      const now = Date.now();
      const consumed = stmt('UPDATE oauth_codes SET used_at = ? WHERE code_hash = ? AND used_at IS NULL').run(now, codeHash);
      if (consumed.changes !== 1) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Authorization code already consumed' }, corsHeaders());
        return true;
      }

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

      json(res, 200, {
        access_token: access.raw,
        token_type: 'Bearer',
        expires_in: OAUTH_ACCESS_TTL_SEC,
        refresh_token: rawRefresh,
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
      const rotated = stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, rt.id);
      if (rotated.changes !== 1) {
        json(res, 400, { error: 'invalid_grant', error_description: 'Refresh token already rotated' }, corsHeaders());
        return true;
      }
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
        JSON.stringify(effectiveScopes), rt.default_submitted_by, effectiveRtResource, now, now + OAUTH_REFRESH_TTL_MS,
      );

      json(res, 200, {
        access_token: access.raw,
        token_type: 'Bearer',
        expires_in: OAUTH_ACCESS_TTL_SEC,
        refresh_token: nextRefresh,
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
      const at = stmt('SELECT id, client_id FROM access_tokens WHERE token_hash = ?').get(h);
      const rt = stmt('SELECT id, access_token_id, client_id FROM oauth_refresh_tokens WHERE token_hash = ?').get(h);
      const ownerClientId = at?.client_id || rt?.client_id || null;
      if (ownerClientId) {
        const clientRow = stmt('SELECT token_endpoint_auth_method FROM oauth_clients WHERE client_id = ?').get(ownerClientId);
        if (clientRow && clientRow.token_endpoint_auth_method !== 'none') {
          if (!verifyRegisteredOAuthClient(ownerClientId, authInfo)) {
            const extra = clientRow.token_endpoint_auth_method === 'client_secret_basic'
              ? { 'www-authenticate': 'Basic realm="Any Read OAuth"' }
              : {};
            json(res, 401, { error: 'invalid_client', error_description: 'Client authentication failed' }, corsHeaders(extra));
            return true;
          }
        } else if (authInfo.clientId && authInfo.clientId !== ownerClientId) {
          res.writeHead(200, corsHeaders({ 'cache-control': 'no-store' }));
          res.end();
          return true;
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
    }
    res.writeHead(200, corsHeaders({ 'cache-control': 'no-store' }));
    res.end();
    return true;
  }

  // 7. Remote Streamable HTTP MCP Endpoint (/mcp & /read/mcp)
  if (path === '/mcp') {
    if (method === 'GET') {
      res.writeHead(405, corsHeaders({ allow: 'POST, DELETE, OPTIONS', 'cache-control': 'no-store' }));
      res.end();
      return true;
    }
    if (method === 'DELETE') {
      res.writeHead(204, corsHeaders({ 'cache-control': 'no-store' }));
      res.end();
      return true;
    }
    if (method !== 'POST') {
      res.writeHead(405, corsHeaders({ allow: 'POST, DELETE, OPTIONS' }));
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

    const payload = await readJSON(req, MAX_BODY_BYTES);
    const messages = Array.isArray(payload) ? payload : [payload];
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
    redirect(res, '/console');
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
          actionPath: '/console/auth',
          csrfToken: mintAnonCsrf(),
          error: '页面已过期，请重试。',
        }));
        return true;
      }
      const username = normalizeUsername(body.username);
      const password = String(body.password || '');
      try {
        let user;
        let targetUrl = '/console';
        if (body.auth_action === 'setup') {
          if (password !== String(body.password_confirm || '')) throw httpError(400, '两次输入的密码不一致');
          user = registerOwnerUser(username, password, body.setup_token, clientIp(req), needSetupToken);
        } else if (body.auth_action === 'reset') {
          if (password !== String(body.password_confirm || '')) throw httpError(400, '两次输入的新密码不一致');
          user = resetArmedOwnerPassword(username, password, body.reset_token, clientIp(req));
          const resetMsg = user.manualTokensPreserved
            ? '主账号密码已更新；所有旧网页会话、设备会话及 OAuth 令牌/授权码已吊销（按 CLI 指定保留手动静态 API Key）'
            : '主账号密码已更新；所有旧网页会话、设备会话、OAuth 令牌/授权码及手动静态 API Key 已全部吊销';
          targetUrl = '/console?msg=' + encodeURIComponent(resetMsg);
        } else {
          user = authenticateOwnerUser(username, password, clientIp(req));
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
          actionPath: '/console/auth',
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
        actionPath: '/console/auth',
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
      }
      redirect(res, '/console', { 'set-cookie': buildSessionCookie('', origin, true) });
      return true;
    }

    if (method === 'POST' && sub === '/revoke') {
      const body = await readFormOrJSON(req, 8 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。' }));
        return true;
      }
      const tokenId = String(body.token_id || '').trim();
      if (tokenId) {
        const now = Date.now();
        stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, tokenId);
        stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE access_token_id = ? AND revoked_at IS NULL').run(now, tokenId);
      }
      redirect(res, '/console?msg=' + encodeURIComponent('已吊销该授权'));
      return true;
    }

    let newlyCreatedToken = null;
    let flashMessage = url.searchParams.get('msg') || '';

    if (method === 'POST' && sub === '/speech-config') {
      const body = await readFormOrJSON(req, 16 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。' }));
        return true;
      }
      if (body.speech_action === 'clear') {
        updateSpeechSettings({ clear_all_keys: true });
        redirect(res, '/console?msg=' + encodeURIComponent('已清除服务端语音密钥'));
        return true;
      }
      updateSpeechSettings({
        groq_api_key: body.groq_api_key,
        deepgram_api_key: body.deepgram_api_key,
        default_voice_id: body.default_voice_id,
        alignment_priority: body.alignment_priority,
      });
      redirect(res, '/console?msg=' + encodeURIComponent('已加密保存语音与音轨配置'));
      return true;
    }

    if (method === 'POST' && sub === '/create-key') {
      const body = await readFormOrJSON(req, 8 * 1024);
      if (!checkSessionCsrf(body.csrf_token)) {
        html(res, 403, renderErrorPage({ title: '安全校验失败', message: '请返回控制台刷新重试。' }));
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
      newlyCreatedToken = created.raw;
      flashMessage = `已为 ${label} 创建静态 Key，请立即复制保存。`;
    }

    const now = Date.now();
    const activeTokens = stmt(`
      SELECT id, label, scopes, default_submitted_by, kind, created_at, last_used_at, expires_at
      FROM access_tokens
      WHERE revoked_at IS NULL AND (expires_at IS NULL OR expires_at > ?)
      ORDER BY COALESCE(last_used_at, created_at) DESC
    `).all(now).map(t => ({
      ...t,
      scopes: parseJsonSafe(t.scopes, []),
    }));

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
        version: '0.5.4',
        initialized: isOwnerInitialized(),
        articles: Number(counts?.articles || 0),
        vocab: Number(counts?.vocab || 0),
        now: Date.now(),
      });
    }
    return json(res, 200, {
      ok: true,
      service: 'anyread-server',
      version: '0.5.4',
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
    return json(res, 200, {
      ok: true,
      initialized,
      setup_token_required: isSetupTokenRequiredFor(req),
      remote_mcp_url: `${origin}/mcp`,
      console_url: `${origin}/console`,
    });
  }

  if (method === 'POST' && sub === '/auth/register') {
    const body = await readJSON(req, 16 * 1024);
    const username = normalizeUsername(body.username);
    const password = String(body.password || '');
    const deviceLabel = String(body.device_name || 'Any Read App').trim().slice(0, 60) || 'Any Read App';
    const user = registerOwnerUser(username, password, body.setup_token, clientIp(req), isSetupTokenRequiredFor(req));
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
    const user = authenticateOwnerUser(username, password, clientIp(req));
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
    stmt('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(Date.now(), principal.id);
    return json(res, 200, { ok: true });
  }

  if (method === 'POST' && sub === '/auth/password') {
    if (principal.kind !== 'app_session' || !principal.userId) {
      return fail(res, 403, '仅账号登录会话支持修改密码');
    }
    const ip = clientIp(req);
    if (isRateLimited(ip, 15)) {
      return fail(res, 429, '尝试次数过多，请 10 分钟后再试');
    }
    const body = await readJSON(req, 16 * 1024);
    const oldPassword = String(body.old_password || '');
    const newPassword = String(body.new_password || '');
    if (newPassword.length < 8 || newPassword.length > 128) return fail(res, 400, '新密码长度需为 8–128 位');
    const user = stmt('SELECT id, username, password_hash FROM users WHERE id = ?').get(principal.userId);
    if (!user || !verifyPassword(oldPassword, user.password_hash)) {
      recordAuthFailure(ip);
      return fail(res, 401, '原密码不正确');
    }
    const now = Date.now();
    stmt('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?').run(hashPassword(newPassword), now, user.id);
    stmt("UPDATE access_tokens SET revoked_at = ? WHERE user_id = ? AND kind = 'app_session' AND id != ? AND revoked_at IS NULL").run(now, user.id, principal.id);
    stmt('DELETE FROM web_sessions WHERE user_id = ?').run(user.id);
    stmt('DELETE FROM oauth_codes WHERE used_at IS NULL').run();
    if (body.revoke_oauth === true) {
      stmt("UPDATE access_tokens SET revoked_at = ? WHERE kind = 'oauth_agent' AND revoked_at IS NULL").run(now);
      stmt('UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE revoked_at IS NULL').run(now);
    }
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
      req.resume();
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
      const body = await readJSON(req, 36 * 1024 * 1024);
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
        const body = await readJSON(req, 36 * 1024 * 1024);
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
    const resList = queryArticles({
      platform: url.searchParams.get('platform') || '',
      submittedBy: url.searchParams.get('submitted_by') || '',
      q: url.searchParams.get('q') || '',
      includeArchived: url.searchParams.get('archived') === '1',
      updatedAfter: Number(url.searchParams.get('updated_after') || 0),
      limit: Math.max(1, Math.min(200, Number(url.searchParams.get('limit') || 50))),
      offset: Math.max(0, Number(url.searchParams.get('offset') || 0)),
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
      const resDel = stmt('DELETE FROM articles WHERE id = ?').run(articleId);
      if (resDel.changes === 0) return fail(res, 404, '文章不存在');
      deleteArticleAudioFiles(articleId);
      latestAudioJobByArticle.delete(articleId);
      return json(res, 200, { ok: true, deleted: articleId });
    }

    if (subResource === 'audio') {
      if (method === 'PUT') {
        requireScope(principal, 'ingest');
        const row = stmt('SELECT id, duration_sec FROM articles WHERE id = ?').get(articleId);
        if (!row) {
          req.resume();
          return fail(res, 404, '文章不存在');
        }
        const declaredMime = classifyDeclaredAudioMime(req.headers['content-type']);
        if (!declaredMime) {
          req.resume();
          return fail(res, 415, '仅支持 audio/mp4、audio/x-m4a 或 audio/mpeg 音频格式');
        }
        const rawSource = String(req.headers['x-audio-source'] || 'original').trim().toLowerCase();
        if (!ALLOWED_UPLOAD_AUDIO_SOURCES.has(rawSource)) {
          req.resume();
          return fail(res, 400, '非法 X-Audio-Source（仅支持 original 或 deepgram_tts）');
        }
        let nextDurationSec = row.duration_sec;
        const rawDurHdr = req.headers['x-audio-duration-sec'];
        if (rawDurHdr !== undefined && String(rawDurHdr).trim() !== '') {
          const parsedDur = Number(rawDurHdr);
          if (!Number.isFinite(parsedDur) || parsedDur < 0 || parsedDur > 86400 * 7) {
            req.resume();
            return fail(res, 400, '非法 X-Audio-Duration-Sec');
          }
          nextDurationSec = Math.round(parsedDur);
        }

        const uploaded = await streamAudioUploadToDisk(req, articleId, declaredMime);
        const now = Date.now();
        const canonicalAudioPath = `/v1/articles/${articleId}/audio`;
        stmt(`
          UPDATE articles SET audio_revision = audio_revision + 1, audio_url = ?, audio_source = ?, duration_sec = ?, updated_at = ?
          WHERE id = ?
        `).run(canonicalAudioPath, rawSource, nextDurationSec, now, articleId);
        const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        return json(res, 200, {
          ok: true,
          audio_bytes: uploaded.totalBytes,
          content_type: uploaded.contentType,
          article: formatArticleSummary(updated),
        });
      }

      if (method === 'GET' || method === 'HEAD') {
        requireScope(principal, 'read');
        const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
        if (!row) return fail(res, 404, '文章不存在');
        const audio = findHostedAudioOnDisk(articleId);
        if (!audio) return fail(res, 404, '该文章暂无托管音频');

        const etag = `"${audio.size.toString(16)}-${Math.trunc(audio.mtimeMs).toString(16)}"`;
        const baseHeaders = {
          'content-type': audio.contentType,
          'accept-ranges': 'bytes',
          etag,
          'cache-control': 'private, max-age=0, must-revalidate',
          'x-content-type-options': 'nosniff',
        };

        const rawRange = req.headers.range ? String(req.headers.range).trim() : '';
        const ifRange = req.headers['if-range'] ? String(req.headers['if-range']).trim() : '';
        const honorRange = Boolean(rawRange) && (!ifRange || !ifRange.startsWith('"') || ifRange === etag);

        if (!honorRange) {
          if (req.headers['if-none-match'] === etag) {
            res.writeHead(304, baseHeaders);
            return res.end();
          }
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
        const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
        if (!row) return fail(res, 404, '文章不存在');
        deleteArticleAudioFiles(articleId);
        const now = Date.now();
        stmt(`
          UPDATE articles SET audio_revision = audio_revision + 1, audio_url = '', audio_source = '', duration_sec = NULL, updated_at = ?
          WHERE id = ?
        `).run(now, articleId);
        const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
        return json(res, 200, { ok: true, article: formatArticleSummary(updated) });
      }
    }

    if (subResource === 'timestamps' && method === 'PATCH') {
      requireScope(principal, 'ingest');
      const row = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
      if (!row) return fail(res, 404, '文章不存在');
      const body = await readJSON(req, 1024 * 1024);

      const MAX_MS = 86_400_000 * 7;
      const byId = new Map();
      const byCoord = new Map();

      const registerItem = (rawItem, fallbackPIdx) => {
        if (!rawItem || typeof rawItem !== 'object') return;
        const rawStart = rawItem.start_ms ?? rawItem.startMs;
        const rawEnd = rawItem.end_ms ?? rawItem.endMs;
        let startMs;
        let endMs;
        if (rawStart === null) {
          startMs = null;
        } else if (rawStart !== undefined) {
          const n = Number(rawStart);
          if (!Number.isFinite(n) || n < 0 || n > MAX_MS) {
            throw httpError(400, '非法 start_ms（需为非负毫秒数或 null）');
          }
          startMs = Math.round(n);
        }
        if (rawEnd === null) {
          endMs = null;
        } else if (rawEnd !== undefined) {
          const n = Number(rawEnd);
          if (!Number.isFinite(n) || n < 0 || n > MAX_MS) {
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

        const pIdx = rawItem.paragraph_index ?? rawItem.paragraphIndex ?? fallbackPIdx;
        const sIdx = rawItem.sentence_index ?? rawItem.sentenceIndex ?? rawItem.index;
        if (Number.isInteger(Number(pIdx)) && Number.isInteger(Number(sIdx)) && Number(pIdx) >= 0 && Number(sIdx) >= 0) {
          byCoord.set(`${Number(pIdx)}_${Number(sIdx)}`, patch);
        }
      };

      if (Array.isArray(body.sentences)) {
        for (const item of body.sentences) registerItem(item, undefined);
      }
      if (Array.isArray(body.paragraphs)) {
        body.paragraphs.forEach((p, pPos) => {
          if (!p || typeof p !== 'object' || !Array.isArray(p.sentences)) return;
          const pIdx = Number.isInteger(Number(p.index)) ? Number(p.index) : pPos;
          p.sentences.forEach((s, sPos) => {
            const sIdx = s && typeof s === 'object' && Number.isInteger(Number(s.index)) ? Number(s.index) : sPos;
            registerItem({ ...s, sentence_index: sIdx }, pIdx);
          });
        });
      }

      let nextDurationSec = row.duration_sec;
      const rawDur = body.duration_sec ?? body.durationSec;
      if (rawDur === null) {
        nextDurationSec = null;
      } else if (rawDur !== undefined) {
        const parsed = Number(rawDur);
        if (!Number.isFinite(parsed) || parsed < 0 || parsed > 86400 * 7) {
          return fail(res, 400, '非法 duration_sec');
        }
        nextDurationSec = Math.round(parsed);
      }

      if (byId.size === 0 && byCoord.size === 0 && rawDur === undefined) {
        return fail(res, 400, '请至少提供 sentences 时间戳数组或 duration_sec');
      }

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
          updatedSentences += 1;
        }
      }

      const now = Date.now();
      stmt(`
        UPDATE articles SET paragraphs_json = ?, duration_sec = ?, updated_at = ?
        WHERE id = ?
      `).run(JSON.stringify(paragraphs), nextDurationSec, now, articleId);

      const updatedRow = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
      const anns = stmt('SELECT * FROM annotations WHERE article_id = ? ORDER BY updated_at DESC').all(articleId);
      return json(res, 200, {
        ok: true,
        updated_sentences: updatedSentences,
        article: formatArticleDetail(updatedRow, anns),
      });
    }

    if (subResource === 'progress' && method === 'PUT') {
      requireScope(principal, 'ingest');
      const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
      if (!row) return fail(res, 404, '文章不存在');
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

      stmt(`UPDATE articles SET ${sets.join(', ')} WHERE id = ?`).run(...vals);
      const updated = stmt('SELECT * FROM articles WHERE id = ?').get(articleId);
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
      const row = stmt('SELECT id FROM articles WHERE id = ?').get(articleId);
      if (!row) return fail(res, 404, '文章不存在');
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
      const existing = stmt(`
        SELECT id FROM annotations
        WHERE article_id = ? AND scope_type = ? AND range_key = ? AND kind = ? AND engine_id = ?
      `).get(articleId, scopeType, rangeKey, kind, engineId);

      const id = existing ? existing.id : randomUUID();
      if (existing) {
        stmt(`
          UPDATE annotations SET source_text = ?, result_text = ?, meta_json = ?, updated_at = ?
          WHERE id = ?
        `).run(sourceText, resultText, JSON.stringify(meta), now, id);
      } else {
        stmt(`
          INSERT INTO annotations (id, article_id, scope_type, range_key, kind, engine_id, source_text, result_text, meta_json, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        `).run(id, articleId, scopeType, rangeKey, kind, engineId, sourceText, resultText, JSON.stringify(meta), now, now);
      }
      const saved = stmt('SELECT * FROM annotations WHERE id = ?').get(id);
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

  if (method === 'POST' && sub === '/vocab') {
    requireScope(principal, 'ingest');
    const body = await readJSON(req, 256 * 1024);
    const term = String(body.term || '').trim().slice(0, 120);
    if (!term) return fail(res, 400, '缺少词条 term');
    const normalized = term.toLowerCase().replace(/\s+/g, ' ');
    const itemType = body.item_type === 'phrase' || normalized.includes(' ') ? 'phrase' : 'word';
    const rawStatus = ['new', 'learning', 'mastered'].includes(body.status) ? body.status : 'new';
    const phonetic = String(body.phonetic || '').trim().slice(0, 120);
    const meaning = String(body.meaning || '').trim().slice(0, 1500);
    const aiNote = String(body.ai_note || '').trim().slice(0, 8000);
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
        paragraph_index: body.paragraph_index,
        seen_at: now,
      }, now);
      if (singleEnc) incomingEncounters.push(singleEnc);
    }

    const hasExplicitFsrs = ALLOWED_FSRS_STATES.has(body.fsrs_state)
      || Number.isFinite(Number(body.stability))
      || Number.isFinite(Number(body.reps));

    const existing = stmt('SELECT * FROM vocab WHERE normalized_term = ?').get(normalized);
    if (existing) {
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

      if (hasExplicitFsrs) {
        const inLastRev = body.last_reviewed_at !== undefined && body.last_reviewed_at !== null
          ? Number(body.last_reviewed_at)
          : 0;
        const exLastRev = nextLastReviewedAt ? Number(nextLastReviewedAt) : 0;
        const inReps = Math.max(0, Math.round(Number(body.reps || 0)));
        if (inLastRev >= exLastRev && (inReps > 0 || nextReps === 0)) {
          nextFsrsState = ALLOWED_FSRS_STATES.has(body.fsrs_state) ? body.fsrs_state : nextFsrsState;
          nextStability = Math.max(0, Math.min(36500, Number(body.stability ?? nextStability) || 0));
          nextDifficulty = Math.max(0, Math.min(10, Number(body.difficulty ?? nextDifficulty) || 0));
          nextReps = Math.max(nextReps, inReps);
          nextLapses = Math.max(0, Math.round(Number(body.lapses ?? nextLapses) || 0));
          nextScheduledDays = Math.max(0, Math.min(36500, Number(body.scheduled_days ?? nextScheduledDays) || 0));
          if (Number.isFinite(Number(body.due_at)) && Number(body.due_at) > 0) {
            nextDueAt = Math.round(Number(body.due_at));
          }
          if (inLastRev > 0) {
            nextLastReviewedAt = Math.round(inLastRev);
          }
          nextReviewCount = Math.max(nextReviewCount, Math.round(Number(body.review_count || 0)), nextReps);
          nextStatus = deriveVocabStatusFromFSRS(nextFsrsState, nextStability, nextScheduledDays);
        }
      } else if (body.status && ['new', 'learning', 'mastered'].includes(body.status) && nextReps === 0) {
        nextStatus = body.status;
      }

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
        meaning || existing.meaning,
        aiNote || existing.ai_note,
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
        now,
        existing.id,
      );
      const updated = stmt('SELECT * FROM vocab WHERE id = ?').get(existing.id);
      return json(res, 200, { ok: true, action: 'updated', item: formatVocab(updated) });
    }

    const id = randomUUID();
    const dedupedInitialEncounters = mergeEncountersList([], incomingEncounters);
    const primaryEnc = dedupedInitialEncounters[0] || null;
    const migratedInit = migrateLegacyVocabFSRS({
      status: rawStatus,
      reviewCount: Number(body.review_count || 0),
      createdAt: now,
      updatedAt: now,
    });
    const initFsrsState = ALLOWED_FSRS_STATES.has(body.fsrs_state) ? body.fsrs_state : migratedInit.fsrs_state;
    const initStability = Number.isFinite(Number(body.stability))
      ? Math.max(0, Math.min(36500, Number(body.stability)))
      : migratedInit.stability;
    const initDifficulty = Number.isFinite(Number(body.difficulty))
      ? Math.max(0, Math.min(10, Number(body.difficulty)))
      : migratedInit.difficulty;
    const initReps = Number.isFinite(Number(body.reps))
      ? Math.max(0, Math.round(Number(body.reps)))
      : migratedInit.reps;
    const initLapses = Number.isFinite(Number(body.lapses))
      ? Math.max(0, Math.round(Number(body.lapses)))
      : migratedInit.lapses;
    const initScheduledDays = Number.isFinite(Number(body.scheduled_days))
      ? Math.max(0, Math.min(36500, Number(body.scheduled_days)))
      : migratedInit.scheduled_days;
    const initDueAt = Number.isFinite(Number(body.due_at)) && Number(body.due_at) > 0
      ? Math.round(Number(body.due_at))
      : migratedInit.due_at;
    const initLastReviewedAt = body.last_reviewed_at !== undefined && body.last_reviewed_at !== null && Number.isFinite(Number(body.last_reviewed_at))
      ? Math.round(Number(body.last_reviewed_at))
      : migratedInit.last_reviewed_at;
    const initReviewCount = Math.max(0, Math.round(Number(body.review_count || 0)), initReps);
    const initStatus = hasExplicitFsrs
      ? deriveVocabStatusFromFSRS(initFsrsState, initStability, initScheduledDays)
      : rawStatus;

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
      now,
    );
    const created = stmt('SELECT * FROM vocab WHERE id = ?').get(id);
    return json(res, 201, { ok: true, action: 'created', item: formatVocab(created) });
  }

  const vocabMatch = /^\/vocab\/([A-Za-z0-9_-]{8,64})$/.exec(sub);
  if (vocabMatch) {
    const vocabId = vocabMatch[1];
    if (method === 'PATCH') {
      requireScope(principal, 'ingest');
      const existing = stmt('SELECT * FROM vocab WHERE id = ?').get(vocabId);
      if (!existing) return fail(res, 404, '生词不存在');
      const body = await readJSON(req, 256 * 1024);
      const now = Date.now();
      const meaning = typeof body.meaning === 'string' ? body.meaning.trim().slice(0, 1500) : existing.meaning;
      const aiNote = typeof body.ai_note === 'string' ? body.ai_note.trim().slice(0, 8000) : existing.ai_note;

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
        : (Number.isFinite(Number(body.review_count)) ? Math.max(Number(existing.review_count || 0), Math.round(Number(body.review_count))) : Number(existing.review_count || 0));
      let nextStatus = ['new', 'learning', 'mastered'].includes(body.status) ? body.status : existing.status;

      const hasExplicitFsrs = ALLOWED_FSRS_STATES.has(body.fsrs_state)
        || Number.isFinite(Number(body.stability))
        || Number.isFinite(Number(body.reps))
        || Number.isFinite(Number(body.due_at));

      if (hasExplicitFsrs) {
        const inLastRev = body.last_reviewed_at !== undefined && body.last_reviewed_at !== null && Number.isFinite(Number(body.last_reviewed_at))
          ? Math.round(Number(body.last_reviewed_at))
          : 0;
        const exLastRev = nextLastReviewedAt ? Number(nextLastReviewedAt) : 0;
        if (exLastRev === 0 || inLastRev === 0 || inLastRev >= exLastRev) {
          if (ALLOWED_FSRS_STATES.has(body.fsrs_state)) nextFsrsState = body.fsrs_state;
          if (Number.isFinite(Number(body.stability))) nextStability = Math.max(0, Math.min(36500, Number(body.stability)));
          if (Number.isFinite(Number(body.difficulty))) nextDifficulty = Math.max(0, Math.min(10, Number(body.difficulty)));
          if (Number.isFinite(Number(body.reps))) nextReps = Math.max(0, Math.round(Number(body.reps)));
          if (Number.isFinite(Number(body.lapses))) nextLapses = Math.max(0, Math.round(Number(body.lapses)));
          if (Number.isFinite(Number(body.scheduled_days))) nextScheduledDays = Math.max(0, Math.min(36500, Number(body.scheduled_days)));
          if (Number.isFinite(Number(body.due_at)) && Number(body.due_at) > 0) nextDueAt = Math.round(Number(body.due_at));
          if (inLastRev > 0) nextLastReviewedAt = inLastRev;
          nextReviewCount = Math.max(nextReviewCount, nextReps);
          nextStatus = deriveVocabStatusFromFSRS(nextFsrsState, nextStability, nextScheduledDays);
        }
      } else if (body.increment_review || (body.status && body.status !== existing.status)) {
        const legacyMig = migrateLegacyVocabFSRS({
          status: nextStatus,
          reviewCount: nextReviewCount,
          createdAt: existing.created_at,
          updatedAt: now,
        });
        nextFsrsState = legacyMig.fsrs_state;
        nextStability = legacyMig.stability;
        nextDifficulty = legacyMig.difficulty;
        nextReps = legacyMig.reps;
        nextScheduledDays = legacyMig.scheduled_days;
        nextDueAt = legacyMig.due_at;
        nextLastReviewedAt = legacyMig.last_reviewed_at;
      }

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
        now,
        vocabId,
      );
      const updated = stmt('SELECT * FROM vocab WHERE id = ?').get(vocabId);
      return json(res, 200, { ok: true, item: formatVocab(updated) });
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

const server = http.createServer(async (req, res) => {
  try {
    await handleRequest(req, res);
  } catch (err) {
    const status = Number.isInteger(err?.status) ? err.status : 500;
    if (status >= 500) {
      process.stderr.write(`[anyread-server] ${new Date().toISOString()} internal error: ${err?.message || err}\n`);
    }
    if (!res.headersSent) {
      fail(res, status, status >= 500 ? '服务内部错误' : err.message, err?.details);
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

function shutdown() {
  server.close(() => {
    try { db.close(); } catch {}
    process.exit(0);
  });
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
