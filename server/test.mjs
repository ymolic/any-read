import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { DatabaseSync } from 'node:sqlite';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  alignTranscript,
  detectMediaBinaries,
  isPublicRoutableIp,
  planTTSChunks,
  SpeechSecretVault,
} from './speech-pipeline.mjs';

const __dirname = resolve(fileURLToPath(new URL('.', import.meta.url)));

function startServer(env) {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(process.execPath, [join(__dirname, 'server.mjs')], {
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stderr = '';
    child.stderr.on('data', d => { stderr += d.toString(); });
    child.stdout.on('data', d => {
      const text = d.toString();
      if (text.includes('listening on')) {
        resolvePromise(child);
      }
    });
    child.on('exit', code => {
      reject(new Error(`Server exited early with code ${code}: ${stderr}`));
    });
  });
}

// Build synthetic valid M4A (ftyp M4A ) and MP3 (ID3v2) buffers
const makeFakeM4A = size => {
  const buf = Buffer.alloc(size, 0x11);
  buf.writeUInt32BE(24, 0);
  buf.write('ftypM4A ', 4, 'ascii');
  for (let i = 16; i < size; i++) buf[i] = i & 0xff;
  return buf;
};
const makeFakeMP3 = size => {
  const buf = Buffer.alloc(size, 0x22);
  buf.write('ID3', 0, 'ascii');
  buf[3] = 4;
  buf[4] = 0;
  for (let i = 10; i < size; i++) buf[i] = (i * 7) & 0xff;
  return buf;
};

async function req(baseUrl, path, { method = 'GET', token, body, headers: extraHeaders = {} } = {}) {
  const headers = { ...extraHeaders };
  if (token) headers.authorization = `Bearer ${token}`;
  if (body !== undefined) headers['content-type'] = 'application/json';
  const res = await fetch(`${baseUrl}${path}`, {
    method,
    headers,
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const data = await res.json();
  return { status: res.status, data, headers: res.headers };
}

test('anyread-server end-to-end contract, auth scopes, annotations & vocab', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-srv-test-'));
  const port = 19620 + Math.floor(Math.random() * 400);
  const baseUrl = `http://127.0.0.1:${port}/read/v1`;
  const claudeToken = 'ar_test_claude_token_1234567890abcdef';
  const readerToken = 'ar_test_reader_token_1234567890abcd';
  const readOnlyToken = 'ar_test_readonly_token_1234567890ab';

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'test.sqlite'),
    READ_SEED_DEMO: '1',
    READ_BOOTSTRAP_TOKENS: [
      `claude-agent|ingest,read|claude|${claudeToken}`,
      `iphone-reader|ingest,read|alex|${readerToken}`,
      `readonly-viewer|read|viewer|${readOnlyToken}`,
    ].join(';'),
  });

  try {
    const anonHealth = await req(baseUrl, '/health');
    assert.equal(anonHealth.status, 200);
    assert.equal(anonHealth.data.ok, true);
    assert.equal(anonHealth.data.articles, undefined, 'Anonymous /health must not leak library counts');
    assert.equal(anonHealth.data.initialized, undefined, 'Anonymous /health must not leak initialization state');

    const health = await req(baseUrl, '/health', { token: readerToken });
    assert.equal(health.status, 200);
    assert.equal(health.data.ok, true);
    assert.equal(health.data.articles, 2);

    const noAuth = await req(baseUrl, '/articles');
    assert.equal(noAuth.status, 401);

    const whoClaude = await req(baseUrl, '/whoami', { token: claudeToken });
    assert.equal(whoClaude.status, 200);
    assert.equal(whoClaude.data.label, 'claude-agent');
    assert.equal(whoClaude.data.default_submitted_by, 'claude');
    assert.deepEqual(whoClaude.data.scopes, ['ingest', 'read']);

    const forbidden = await req(baseUrl, '/articles', {
      method: 'POST',
      token: readOnlyToken,
      body: { title: 'Test' },
    });
    assert.equal(forbidden.status, 403);

    const forbiddenVocab = await req(baseUrl, '/vocab', {
      method: 'POST',
      token: readOnlyToken,
      body: { term: 'unauthorized-write', meaning: 'nope' },
    });
    assert.equal(forbiddenVocab.status, 403, 'read-only scope must be blocked from mutating vocab');

    const invalid = await req(baseUrl, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: { title: 'Missing Metadata Only' },
    });
    assert.equal(invalid.status, 400);
    assert.ok(Array.isArray(invalid.data.details));
    assert.ok(invalid.data.details.length >= 3);

    const uploadRes = await req(baseUrl, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        external_id: 'douyin:test-video-001',
        title: 'Why Small Tools Beat Bloated Apps',
        title_zh: '为什么小工具胜过臃肿软件',
        source_platform: 'douyin',
        source_author: 'TechMinimalist',
        source_url: 'https://videos.example.com/video/7440000001',
        published_at: '2026-11-27',
        submitted_by: 'claude',
        summary: '一段关于极简个人工具价值的英语口播。',
        cefr_level: 'B2',
        tags: ['ai', 'tools', 'douyin'],
        paragraphs: [
          {
            zh: '归根结底，大多数人只需要软件里 5% 的核心功能。',
            sentences: [
              {
                text: 'At the end of the day, most people only figure out five percent of a complex tool.',
                zh: '归根结底，大多数人只用得上复杂工具里 5% 的功能。',
                phrases: [
                  { text: 'At the end of the day', zh: '归根结底' },
                  { text: 'figure out', zh: '弄明白；掌握' },
                ],
              },
            ],
          },
        ],
      },
    });
    assert.equal(uploadRes.status, 201);
    const articleId = uploadRes.data.article.id;

    const upsertRes = await req(baseUrl, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        external_id: 'douyin:test-video-001',
        title: 'Why Small Tools Beat Bloated Apps (Updated)',
        source_platform: 'douyin',
        source_author: 'TechMinimalist',
        published_at: '2026-11-27',
        submitted_by: 'claude',
        raw_text: 'At the end of the day, small focused tools win. They strip away all the noise.',
      },
    });
    assert.equal(upsertRes.status, 200);
    assert.equal(upsertRes.data.action, 'updated');
    assert.equal(upsertRes.data.article.id, articleId);

    const ann1 = await req(baseUrl, `/articles/${articleId}/annotations`, {
      method: 'PUT',
      token: readerToken,
      body: {
        scope_type: 'sentence',
        range_key: 'p0_s0',
        kind: 'translation',
        engine_id: 'deepl',
        source_text: 'At the end of the day, small focused tools win.',
        result_text: '归根结底，小而专注的工具才会胜出。',
      },
    });
    assert.equal(ann1.status, 200);

    const detail = await req(baseUrl, `/articles/${articleId}`, { token: readerToken });
    assert.equal(detail.status, 200);
    assert.equal(detail.data.article.annotations.length, 1);

    const prog = await req(baseUrl, `/articles/${articleId}/progress`, {
      method: 'PUT',
      token: readerToken,
      body: { read_progress: 0.75, last_paragraph_index: 0, is_starred: true },
    });
    assert.equal(prog.status, 200);
    assert.equal(prog.data.article.is_starred, true);

    const v1 = await req(baseUrl, '/vocab', {
      method: 'POST',
      token: readerToken,
      body: {
        term: 'strip away',
        item_type: 'phrase',
        meaning: '剥离；去除',
        context_sentence: 'They strip away all the noise.',
        source_article_id: articleId,
        source_title: 'Why Small Tools Beat Bloated Apps (Updated)',
        source_platform: 'douyin',
        source_author: 'TechMinimalist',
      },
    });
    assert.equal(v1.status, 201);
    const vocabId = v1.data.item.id;

    const vPatch = await req(baseUrl, `/vocab/${vocabId}`, {
      method: 'PATCH',
      token: readerToken,
      body: { status: 'learning', increment_review: true },
    });
    assert.equal(vPatch.status, 200);
    assert.equal(vPatch.data.item.review_count, 1);

    const vList = await req(baseUrl, '/vocab', { token: readerToken });
    assert.equal(vList.status, 200);
    assert.equal(vList.data.items.length, 1);
    assert.equal(vList.data.items[0].encounters.length, 1);
    assert.equal(vList.data.items[0].encounters[0].article_id, articleId);

    // Upload a photo-OCR article (`source_platform: 'photo'`) and append a cross-article encounter + FSRS review
    const photoArt = await req(baseUrl, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        title: 'Scanned Book Page on Calm Software',
        source_platform: 'photo',
        source_author: 'Paperback Scan',
        published_at: '2026-11-28',
        submitted_by: 'alex',
        raw_text: 'Calm editors strip away visual clutter so deep reading feels effortless.',
      },
    });
    assert.equal(photoArt.status, 201);
    assert.equal(photoArt.data.article.source_platform, 'photo');

    const vAppend = await req(baseUrl, '/vocab', {
      method: 'POST',
      token: readerToken,
      body: {
        term: 'strip away',
        item_type: 'phrase',
        context_sentence: 'Calm editors strip away visual clutter so deep reading feels effortless.',
        source_article_id: photoArt.data.article.id,
        source_title: 'Scanned Book Page on Calm Software',
        source_platform: 'photo',
        source_author: 'Paperback Scan',
        paragraph_index: 0,
      },
    });
    assert.equal(vAppend.status, 200);
    assert.equal(vAppend.data.item.encounters.length, 2);
    assert.equal(vAppend.data.item.encounters[1].source_platform, 'photo');
    assert.equal(vAppend.data.item.encounters[1].paragraph_index, 0);

    // FSRS-5 review state update and timestamp-safe conflict protection
    const reviewNow = Date.now();
    const vFsrs = await req(baseUrl, `/vocab/${vocabId}`, {
      method: 'PATCH',
      token: readerToken,
      body: {
        status: 'mastered',
        review_count: 5,
        fsrs_state: 'review',
        stability: 28.4,
        difficulty: 4.35,
        reps: 5,
        lapses: 1,
        scheduled_days: 28,
        due_at: reviewNow + 28 * 86_400_000,
        last_reviewed_at: reviewNow,
      },
    });
    assert.equal(vFsrs.status, 200);
    assert.equal(vFsrs.data.item.fsrs_state, 'review');
    assert.equal(vFsrs.data.item.stability, 28.4);
    assert.equal(vFsrs.data.item.reps, 5);
    assert.equal(vFsrs.data.item.lapses, 1);
    assert.equal(vFsrs.data.item.status, 'mastered');
    assert.equal(vFsrs.data.item.encounters.length, 2);

    // Stale FSRS update with older last_reviewed_at must NOT overwrite newer review state, while still allowing ai_note update
    const vStale = await req(baseUrl, `/vocab/${vocabId}`, {
      method: 'PATCH',
      token: readerToken,
      body: {
        ai_note: '### Note\nUpdated explanation without rolling back FSRS.',
        fsrs_state: 'learning',
        stability: 1.2,
        reps: 1,
        last_reviewed_at: reviewNow - 60_000,
      },
    });
    assert.equal(vStale.status, 200);
    assert.equal(vStale.data.item.fsrs_state, 'review');
    assert.equal(vStale.data.item.stability, 28.4);
    assert.equal(vStale.data.item.reps, 5);
    assert.match(vStale.data.item.ai_note, /Updated explanation/);

    const db = new DatabaseSync(join(workDir, 'test.sqlite'));
    const insertWord = db.prepare('INSERT INTO vocab (id,term,normalized_term,created_at,updated_at) VALUES (?,?,?,0,0)');
    const insertArticle = db.prepare("INSERT INTO articles (id,title,source_platform,source_author,published_at,submitted_by,paragraphs_json,created_at,updated_at) VALUES (?,'a','web','a','2026-01-01','a','[]',0,0)");
    db.exec('BEGIN');
    for (let i = 0; i < 2001; i++) insertWord.run('test_' + i, 'word' + i, 'word' + i);
    for (let i = 0; i < 101; i++) insertArticle.run('test_' + i);
    db.exec('COMMIT');
    for (const [resource, field] of [['articles', 'articles'], ['vocab', 'items']]) {
      const expected = db.prepare('SELECT COUNT(*) AS count FROM ' + resource).get().count;
      const ids = [];
      let cursor = '';
      do {
        const page = await req(baseUrl, '/' + resource + '?sync_after=' + cursor, { token: readerToken });
        assert.equal(page.status, 200);
        ids.push(...page.data[field].map(item => item.id));
        cursor = page.data.next_cursor;
      } while (cursor);
      assert.equal(ids.length, expected);
      assert.equal(new Set(ids).size, expected);
    }
    db.close();
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('online SQLite schema & data migration from pre-v0.4.0 vocab table preserves 100% of rows', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-mig-test-'));
  const dbPath = join(workDir, 'legacy.sqlite');
  const port = 20600 + Math.floor(Math.random() * 300);
  const baseUrl = `http://127.0.0.1:${port}/read/v1`;
  const readerToken = 'ar_test_mig_reader_token_1234567890abcd';

  // Build an authentic pre-v0.4.0 SQLite database lacking encounters_json & FSRS columns
  {
    const legacyDb = new DatabaseSync(dbPath);
    legacyDb.exec(`
      CREATE TABLE vocab (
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
        review_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    `);
    const t0 = 1_760_000_000_000;
    const ins = legacyDb.prepare(`
      INSERT INTO vocab (
        id, term, normalized_term, item_type, phonetic, meaning, ai_note, status,
        context_sentence, source_article_id, source_title, source_platform, source_author,
        review_count, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    ins.run(
      randomUUID(), 'resonate', 'resonate', 'word', 'ˈrezəneɪt', 'v. 引起共鸣', '',
      'mastered', 'Great essays resonate across decades.', 'art_legacy_1',
      'Timeless Writing', 'web', 'Paul Graham', 4, t0, t0 + 86_400_000,
    );
    ins.run(
      randomUUID(), 'grain of salt', 'grain of salt', 'phrase', '', '半信半疑', '',
      'new', 'Take bold predictions with a grain of salt.', 'art_legacy_2',
      'AI Hype Cycle', 'podcast', 'Lex', 0, t0, t0,
    );
    legacyDb.close();
  }

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: dbPath,
    READ_SEED_DEMO: '0',
    READ_BOOTSTRAP_TOKENS: `mig-reader|read,ingest|alex|${readerToken}`,
  });

  try {
    const health = await req(baseUrl, '/health', { token: readerToken });
    assert.equal(health.status, 200);
    assert.equal(health.data.version, '0.5.4');
    assert.equal(health.data.vocab, 2);

    const list = await req(baseUrl, '/vocab', { token: readerToken });
    assert.equal(list.status, 200);
    assert.equal(list.data.items.length, 2);

    const mastered = list.data.items.find(i => i.normalized_term === 'resonate');
    assert.ok(mastered);
    assert.equal(mastered.status, 'mastered');
    assert.equal(mastered.fsrs_state, 'review');
    assert.ok(mastered.stability >= 28);
    assert.equal(mastered.reps, 4);
    assert.equal(mastered.encounters.length, 1);
    assert.equal(mastered.encounters[0].article_id, 'art_legacy_1');
    assert.equal(mastered.encounters[0].sentence, 'Great essays resonate across decades.');

    const fresh = list.data.items.find(i => i.normalized_term === 'grain of salt');
    assert.ok(fresh);
    assert.equal(fresh.fsrs_state, 'new');
    assert.equal(fresh.reps, 0);
    assert.equal(fresh.encounters.length, 1);
    assert.equal(fresh.encounters[0].source_platform, 'podcast');
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('article audio hosting (PUT/GET/HEAD Range 206/416/401/413/415/DELETE), safe timestamps PATCH, cascade cleanup & pre-v0.5.0 articles migration', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-audio-test-'));
  const dbPath = join(workDir, 'audio_legacy.sqlite');
  const audioDirPath = join(workDir, 'audio');
  const port = 21100 + Math.floor(Math.random() * 300);
  const origin = `http://127.0.0.1:${port}`;
  const apiBase = `${origin}/v1`;
  const claudeToken = 'ar_test_audio_claude_token_1234567890abcdef';
  const readerToken = 'ar_test_audio_reader_token_1234567890abcd';
  const readOnlyAudioToken = 'ar_test_audio_readonly_token_1234567890';

  // Seed a pre-v0.5.0 articles table WITHOUT audio_source column to verify online idempotent migration
  const legacyArtId = 'art_legacy_audio_01';
  {
    const legacyDb = new DatabaseSync(dbPath);
    legacyDb.exec(`
      CREATE TABLE articles (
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
        paragraphs_json TEXT NOT NULL,
        word_count INTEGER NOT NULL DEFAULT 0,
        sentence_count INTEGER NOT NULL DEFAULT 0,
        read_progress REAL NOT NULL DEFAULT 0.42,
        last_paragraph_index INTEGER NOT NULL DEFAULT 1,
        is_archived INTEGER NOT NULL DEFAULT 0,
        is_starred INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    `);
    const t0 = 1_760_000_000_000;
    const paras = [
      {
        id: 'p0',
        index: 0,
        zh: '第一段中文译文不应丢失。',
        sentences: [
          {
            id: 'p0_s0',
            index: 0,
            text: 'High-agency builders strip away noise.',
            zh: '高能动性的创造者会剥离噪音。',
            phrases: [{ text: 'strip away', start_char: 21, end_char: 31, zh: '剥离', note: '核心短语' }],
          },
          {
            id: 'p0_s1',
            index: 1,
            text: 'Small daily sessions compound fast.',
            zh: '每天微小的投入会迅速复利。',
            phrases: [],
          },
        ],
      },
    ];
    legacyDb.prepare(`
      INSERT INTO articles (
        id, external_id, title, title_zh, source_platform, source_author, source_url,
        published_at, submitted_by, summary, language, cefr_level, tags_json,
        duration_sec, audio_url, paragraphs_json, word_count, sentence_count,
        read_progress, last_paragraph_index, is_archived, is_starred, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      legacyArtId, 'youtube:legacy-01', 'Legacy Article Before Audio Column', '旧库文章',
      'youtube', 'Alex', 'https://example.com/watch?v=1', '2026-11-28', 'claude',
      '摘要保持完好', 'en', 'B2', '["focus"]', null, '', JSON.stringify(paras),
      11, 2, 0.42, 1, 0, 1, t0, t0,
    );
    legacyDb.close();
  }

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: dbPath,
    READ_SEED_DEMO: '0',
    READ_BOOTSTRAP_TOKENS: [
      `claude-agent|ingest,read|claude|${claudeToken}`,
      `iphone-reader|ingest,read|alex|${readerToken}`,
      `readonly-audio|read|viewer|${readOnlyAudioToken}`,
    ].join(';'),
  });

  try {
    // 1. Verify legacy article survived migration with audio_source === ''
    const get0 = await req(apiBase, `/articles/${legacyArtId}`, { token: readerToken });
    assert.equal(get0.status, 200);
    assert.equal(get0.data.article.audio_source, '');
    assert.equal(get0.data.article.read_progress, 0.42);
    assert.equal(get0.data.article.is_starred, true);
    assert.ok(existsSync(audioDirPath));
    if (process.platform !== 'win32') {
      assert.equal(statSync(audioDirPath).mode & 0o777, 0o700);
    }

    // Add an annotation to verify PATCH /timestamps never touches annotations
    const savedAnn = await req(apiBase, `/articles/${legacyArtId}/annotations`, {
      method: 'PUT',
      token: readerToken,
      body: {
        scope_type: 'phrase',
        range_key: 'p0_s0_ph:strip_away',
        kind: 'ai_explain',
        engine_id: 'openai',
        source_text: 'strip away',
        result_text: '剥离掉不必要的外壳。',
      },
    });
    assert.equal(savedAnn.status, 200);

    // 2. Unauthenticated access to PUT / GET / HEAD / DELETE / PATCH must return 401
    const m4aPayload = makeFakeM4A(4096);
    for (const [m, p] of [
      ['GET', `/articles/${legacyArtId}/audio`],
      ['HEAD', `/articles/${legacyArtId}/audio`],
      ['PUT', `/articles/${legacyArtId}/audio`],
      ['DELETE', `/articles/${legacyArtId}/audio`],
      ['PATCH', `/articles/${legacyArtId}/timestamps`],
    ]) {
      const unauth = await fetch(`${apiBase}${p}`, {
        method: m,
        headers: m === 'PUT' ? { 'content-type': 'audio/mp4' } : (m === 'PATCH' ? { 'content-type': 'application/json' } : {}),
        body: m === 'PUT' ? m4aPayload : (m === 'PATCH' ? '{}' : undefined),
      });
      assert.equal(unauth.status, 401, `Expected 401 on unauthenticated ${m} ${p}`);
    }

    // 3. Reject invalid MIME and fake magic bytes (415) & path traversal (404/400)
    const badMime = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: { authorization: `Bearer ${readerToken}`, 'content-type': 'text/plain' },
      body: 'not audio at all',
    });
    assert.equal(badMime.status, 415);

    const fakeMagic = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: { authorization: `Bearer ${readerToken}`, 'content-type': 'audio/mp4' },
      body: Buffer.from('0123456789abcdef_not_an_ftyp_header_at_all'),
    });
    assert.equal(fakeMagic.status, 415);

    const badSource = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: {
        authorization: `Bearer ${readerToken}`,
        'content-type': 'audio/mp4',
        'x-audio-source': 'evil_source',
      },
      body: m4aPayload,
    });
    assert.equal(badSource.status, 400);

    // 4. Reject > 25 MiB upload with 413 Payload Too Large and leave zero temp files behind
    const oversized = makeFakeM4A(25 * 1024 * 1024 + 1024);
    const tooLargeRes = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: {
        authorization: `Bearer ${readerToken}`,
        'content-type': 'audio/mp4',
        'x-audio-source': 'original',
      },
      body: oversized,
    });
    assert.equal(tooLargeRes.status, 413);
    assert.deepEqual(readdirSync(audioDirPath), [], 'Oversized upload must clean up temporary files');

    // 5. Valid PUT /v1/articles/:id/audio (M4A original)
    const putM4A = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: {
        authorization: `Bearer ${readerToken}`,
        'content-type': 'audio/x-m4a',
        'x-audio-source': 'original',
        'x-audio-duration-sec': '84',
      },
      body: m4aPayload,
    });
    assert.equal(putM4A.status, 200);
    const putM4AData = await putM4A.json();
    assert.equal(putM4AData.audio_bytes, 4096);
    assert.equal(putM4AData.article.audio_url, `/v1/articles/${legacyArtId}/audio`);
    assert.equal(putM4AData.article.audio_source, 'original');
    assert.equal(putM4AData.article.duration_sec, 84);
    if (process.platform !== 'win32') {
      assert.equal(statSync(join(audioDirPath, `${legacyArtId}.m4a`)).mode & 0o777, 0o600);
    }

    // 6. HEAD, full GET 200, HTTP Range 206 (middle slice, open-ended slice, suffix slice), and invalid Range 416
    const headRes = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'HEAD',
      headers: { authorization: `Bearer ${readerToken}` },
    });
    assert.equal(headRes.status, 200);
    assert.equal(headRes.headers.get('accept-ranges'), 'bytes');
    assert.equal(headRes.headers.get('content-length'), '4096');
    assert.equal(headRes.headers.get('content-type'), 'audio/mp4');
    const etag = headRes.headers.get('etag');
    assert.ok(etag);

    const fullGet = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      headers: { authorization: `Bearer ${readerToken}` },
    });
    assert.equal(fullGet.status, 200);
    const fullBytes = Buffer.from(await fullGet.arrayBuffer());
    assert.equal(fullBytes.equals(m4aPayload), true);

    const rangeMid = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      headers: { authorization: `Bearer ${readerToken}`, range: 'bytes=100-299' },
    });
    assert.equal(rangeMid.status, 206);
    assert.equal(rangeMid.headers.get('content-range'), 'bytes 100-299/4096');
    assert.equal(rangeMid.headers.get('content-length'), '200');
    const midBytes = Buffer.from(await rangeMid.arrayBuffer());
    assert.equal(midBytes.equals(m4aPayload.subarray(100, 300)), true);

    const rangeSuffix = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      headers: { authorization: `Bearer ${readerToken}`, range: 'bytes=-64' },
    });
    assert.equal(rangeSuffix.status, 206);
    assert.equal(rangeSuffix.headers.get('content-range'), 'bytes 4032-4095/4096');
    const suffixBytes = Buffer.from(await rangeSuffix.arrayBuffer());
    assert.equal(suffixBytes.equals(m4aPayload.subarray(4032, 4096)), true);

    const range416 = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      headers: { authorization: `Bearer ${readerToken}`, range: 'bytes=5000-6000' },
    });
    assert.equal(range416.status, 416);
    assert.equal(range416.headers.get('content-range'), 'bytes */4096');

    // 7. Atomic replacement with MP3 (`deepgram_tts`) removes previous `.m4a` cleanly
    const mp3Payload = makeFakeMP3(2048);
    const putMP3 = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: {
        authorization: `Bearer ${readerToken}`,
        'content-type': 'audio/mpeg',
        'x-audio-source': 'deepgram_tts',
        'x-audio-duration-sec': '12',
      },
      body: mp3Payload,
    });
    assert.equal(putMP3.status, 200);
    const putMP3Data = await putMP3.json();
    assert.equal(putMP3Data.article.audio_source, 'deepgram_tts');
    assert.equal(putMP3Data.article.duration_sec, 12);
    assert.deepEqual(readdirSync(audioDirPath), [`${legacyArtId}.mp3`]);

    // 8. PATCH /v1/articles/:id/timestamps updates ONLY start_ms/end_ms while preserving text, zh, phrases, annotations & progress!
    const tsPatch = await req(apiBase, `/articles/${legacyArtId}/timestamps`, {
      method: 'PATCH',
      token: readerToken,
      body: {
        duration_sec: 14,
        sentences: [
          { id: 'p0_s0', start_ms: 80, end_ms: 4620 },
          { paragraph_index: 0, sentence_index: 1, start_ms: 4700, end_ms: 9850 },
        ],
      },
    });
    assert.equal(tsPatch.status, 200);
    assert.equal(tsPatch.data.updated_sentences, 2);
    const artAfterTs = tsPatch.data.article;
    assert.equal(artAfterTs.duration_sec, 14);
    assert.equal(artAfterTs.read_progress, 0.42);
    assert.equal(artAfterTs.last_paragraph_index, 1);
    assert.equal(artAfterTs.is_starred, true);
    assert.equal(artAfterTs.annotations.length, 1);
    assert.equal(artAfterTs.paragraphs[0].zh, '第一段中文译文不应丢失。');
    assert.equal(artAfterTs.paragraphs[0].sentences[0].text, 'High-agency builders strip away noise.');
    assert.equal(artAfterTs.paragraphs[0].sentences[0].zh, '高能动性的创造者会剥离噪音。');
    assert.equal(artAfterTs.paragraphs[0].sentences[0].phrases.length, 1);
    assert.equal(artAfterTs.paragraphs[0].sentences[0].start_ms, 80);
    assert.equal(artAfterTs.paragraphs[0].sentences[0].end_ms, 4620);
    assert.equal(artAfterTs.paragraphs[0].sentences[1].start_ms, 4700);
    assert.equal(artAfterTs.paragraphs[0].sentences[1].end_ms, 9850);

    // Reject inverted timestamps
    const badTs = await req(apiBase, `/articles/${legacyArtId}/timestamps`, {
      method: 'PATCH',
      token: readerToken,
      body: { sentences: [{ id: 'p0_s0', start_ms: 5000, end_ms: 1000 }] },
    });
    assert.equal(badTs.status, 400);

    // 9. Re-upserting article by external_id without audio_url preserves hosted & external audio_url, audio_source & duration_sec!
    const reUpsert = await req(apiBase, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        external_id: 'youtube:legacy-01',
        title: 'Legacy Article Updated Title',
        source_platform: 'youtube',
        source_author: 'Alex',
        published_at: '2026-11-28',
        submitted_by: 'claude',
        raw_text: 'High-agency builders strip away noise. Small daily sessions compound fast.',
      },
    });
    assert.equal(reUpsert.status, 200);
    assert.equal(reUpsert.data.article.audio_source, 'deepgram_tts');
    assert.equal(reUpsert.data.article.audio_url, `/v1/articles/${legacyArtId}/audio`);
    assert.equal(reUpsert.data.article.duration_sec, 14);

    // 9b. External podcast audio_url + duration_sec also preserved on idempotent re-upsert without audio_url
    const podCreated = await req(apiBase, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        external_id: 'podcast:ep-42',
        title: 'Deep Work in the Age of Agents',
        source_platform: 'podcast',
        source_author: 'Cal & Sam',
        published_at: '2026-11-29',
        submitted_by: 'claude',
        audio_url: 'https://cdn.example.com/podcasts/ep-42.mp3',
        duration_sec: 1845,
        raw_text: 'Focus remains the scarcest resource. Deliberate listening sharpens thought.',
      },
    });
    assert.equal(podCreated.status, 201);
    assert.equal(podCreated.data.article.audio_url, 'https://cdn.example.com/podcasts/ep-42.mp3');
    assert.equal(podCreated.data.article.audio_source, 'external');
    assert.equal(podCreated.data.article.duration_sec, 1845);

    const podReUpsert = await req(apiBase, '/articles', {
      method: 'POST',
      token: claudeToken,
      body: {
        external_id: 'podcast:ep-42',
        title: 'Deep Work in the Age of Agents (Refined Notes)',
        title_zh: '智能体时代的深度工作（精修版）',
        source_platform: 'podcast',
        source_author: 'Cal & Sam',
        published_at: '2026-11-29',
        submitted_by: 'claude',
        raw_text: 'Focus remains the scarcest resource. Deliberate listening sharpens thought.',
      },
    });
    assert.equal(podReUpsert.status, 200);
    assert.equal(podReUpsert.data.action, 'updated');
    assert.equal(podReUpsert.data.article.audio_url, 'https://cdn.example.com/podcasts/ep-42.mp3');
    assert.equal(podReUpsert.data.article.audio_source, 'external');
    assert.equal(podReUpsert.data.article.duration_sec, 1845);

    // 10. Read-only token can GET audio (200) but is strictly forbidden (403) from DELETE/PUT audio or PATCH timestamps!
    const roGetAudio = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      headers: { authorization: `Bearer ${readOnlyAudioToken}` },
    });
    assert.equal(roGetAudio.status, 200);
    await roGetAudio.arrayBuffer();

    const roDelAudio = await req(apiBase, `/articles/${legacyArtId}/audio`, {
      method: 'DELETE',
      token: readOnlyAudioToken,
    });
    assert.equal(roDelAudio.status, 403);

    const roPatchTs = await req(apiBase, `/articles/${legacyArtId}/timestamps`, {
      method: 'PATCH',
      token: readOnlyAudioToken,
      body: { duration_sec: 99 },
    });
    assert.equal(roPatchTs.status, 403);

    // 10b. DELETE /v1/articles/:id/audio clears audio file & metadata with ingest/owner token
    const delAudio = await req(apiBase, `/articles/${legacyArtId}/audio`, {
      method: 'DELETE',
      token: readerToken,
    });
    assert.equal(delAudio.status, 200);
    assert.equal(delAudio.data.article.audio_url, '');
    assert.equal(delAudio.data.article.audio_source, '');
    assert.equal(delAudio.data.article.duration_sec, null);
    assert.deepEqual(readdirSync(audioDirPath), []);

    // 11. Re-upload audio and verify DELETE /v1/articles/:id cascade-deletes disk audio file
    const rePut = await fetch(`${apiBase}/articles/${legacyArtId}/audio`, {
      method: 'PUT',
      headers: {
        authorization: `Bearer ${readerToken}`,
        'content-type': 'audio/mp4',
        'x-audio-source': 'original',
      },
      body: m4aPayload,
    });
    assert.equal(rePut.status, 200);
    assert.deepEqual(readdirSync(audioDirPath), [`${legacyArtId}.m4a`]);

    const delArticle = await req(apiBase, `/articles/${legacyArtId}`, {
      method: 'DELETE',
      token: claudeToken,
    });
    assert.equal(delArticle.status, 200);
    assert.deepEqual(readdirSync(audioDirPath), [], 'Deleting article must cascade-delete hosted audio file');
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('single-owner account auth + OAuth 2.1 DCR/PKCE web consent + Remote Streamable HTTP MCP', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-oauth-test-'));
  const port = 20100 + Math.floor(Math.random() * 400);
  const origin = `http://127.0.0.1:${port}`;
  const apiBase = `${origin}/v1`;

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'oauth.sqlite'),
    READ_SEED_DEMO: '0',
    READ_PUBLIC_ORIGIN: origin,
  });

  try {
    // 1. Account status starts uninitialized
    const st0 = await req(apiBase, '/auth/status');
    assert.equal(st0.status, 200);
    assert.equal(st0.data.initialized, false);
    assert.equal(st0.data.remote_mcp_url, `${origin}/mcp`);

    // 2. Owner registers via iOS App API (zero manual CLI token!)
    const reg = await req(apiBase, '/auth/register', {
      method: 'POST',
      body: { username: 'alex', password: 'StrongTestPassword!1', device_name: 'iPhone 16 Pro Max' },
    });
    assert.equal(reg.status, 201);
    assert.ok(reg.data.token.startsWith('ars_'));
    assert.equal(reg.data.user.username, 'alex');

    // 3. Second registration strictly rejected (single-owner lock)
    const reg2 = await req(apiBase, '/auth/register', {
      method: 'POST',
      body: { username: 'stranger', password: 'StrongTestPassword!2' },
    });
    assert.equal(reg2.status, 403);

    // 4. iOS App session works immediately on /whoami and /articles
    const whoApp = await req(apiBase, '/whoami', { token: reg.data.token });
    assert.equal(whoApp.status, 200);
    assert.equal(whoApp.data.username, 'alex');
    assert.equal(whoApp.data.kind, 'app_session');

    // 5. Unauthenticated Remote MCP returns 401 + RFC 9728 WWW-Authenticate header
    const mcpUnauth = await fetch(`${origin}/mcp`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {} }),
    });
    assert.equal(mcpUnauth.status, 401);
    const wwwAuth = mcpUnauth.headers.get('www-authenticate') || '';
    assert.match(wwwAuth, /resource_metadata=/);
    assert.match(wwwAuth, /\.well-known\/oauth-protected-resource\/mcp/);

    // 6. RFC 9728 & RFC 8414 discovery endpoints
    const prm = await (await fetch(`${origin}/.well-known/oauth-protected-resource/mcp`)).json();
    assert.equal(prm.resource, `${origin}/mcp`);
    assert.deepEqual(prm.authorization_servers, [origin]);

    const asMeta = await (await fetch(`${origin}/.well-known/oauth-authorization-server`)).json();
    assert.equal(asMeta.authorization_endpoint, `${origin}/oauth/authorize`);
    assert.equal(asMeta.token_endpoint, `${origin}/oauth/token`);
    assert.equal(asMeta.registration_endpoint, `${origin}/oauth/register`);

    // 7. Dynamic Client Registration (RFC 7591) for Claude Agent
    const dcrRes = await fetch(`${origin}/oauth/register`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        client_name: 'Claude Agent',
        redirect_uris: ['http://127.0.0.1:49152/callback'],
        token_endpoint_auth_method: 'none',
      }),
    });
    assert.equal(dcrRes.status, 201);
    const client = await dcrRes.json();
    assert.ok(client.client_id.startsWith('ar_cli_'));

    // 8. Start OAuth 2.1 Authorization Code + PKCE S256 flow
    const verifier = randomBytes(32).toString('base64url');
    const challenge = createHash('sha256').update(verifier).digest('base64url');
    const state = 'st_abc_123';
    const redirectUri = 'http://127.0.0.1:49152/callback';
    const authQs = new URLSearchParams({
      response_type: 'code',
      client_id: client.client_id,
      redirect_uri: redirectUri,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      scope: 'read ingest',
      state,
    });

    // Step 8a: GET /oauth/authorize renders login page with CSRF token & HMAC-signed auth_req_sig
    const authPageRes = await fetch(`${origin}/oauth/authorize?${authQs.toString()}`);
    assert.equal(authPageRes.status, 200);
    const loginHtml = await authPageRes.text();
    const loginCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(loginHtml)?.[1];
    const loginAuthSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(loginHtml)?.[1];
    assert.ok(loginCsrf, 'login page must embed csrf_token');
    assert.ok(loginAuthSig, 'login page must embed HMAC auth_req_sig');

    // Step 8b: POST login on /oauth/authorize sets HttpOnly cookie & renders Consent page
    const loginForm = new URLSearchParams({
      csrf_token: loginCsrf,
      auth_action: 'login',
      username: 'alex',
      password: 'StrongTestPassword!1',
      client_id: client.client_id,
      redirect_uri: redirectUri,
      response_type: 'code',
      state,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      requested_scope: 'read ingest',
      auth_req_sig: loginAuthSig,
    });
    const consentRes = await fetch(`${origin}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: loginForm.toString(),
    });
    assert.equal(consentRes.status, 200);
    const cookieHeader = (consentRes.headers.get('set-cookie') || '').split(';')[0];
    assert.match(cookieHeader, /^anyread_web_session=/);
    const consentHtml = await consentRes.text();
    const consentCsp = consentRes.headers.get('content-security-policy') || '';
    assert.ok(!consentCsp.includes("form-action 'self'"), 'CSP must not set form-action self (blocks WebKit/Safari OAuth 302 callback redirect)');
    assert.match(consentHtml, /Claude Agent/);
    assert.match(consentHtml, /允许访问/);
    const consentCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(consentHtml)?.[1];
    const consentAuthSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(consentHtml)?.[1];
    assert.ok(consentCsrf);
    assert.ok(consentAuthSig);

    // Step 8c: User clicks "允许访问" (Approve) -> 302 redirect with ?code=...&state=...
    const approveForm = new URLSearchParams({
      csrf_token: consentCsrf,
      decision: 'approve',
      client_id: client.client_id,
      redirect_uri: redirectUri,
      response_type: 'code',
      state,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      requested_scope: 'read ingest',
      auth_req_sig: consentAuthSig,
      submitted_by: 'claude',
    });
    approveForm.append('approved_scope', 'read');
    approveForm.append('approved_scope', 'ingest');
    const approveRes = await fetch(`${origin}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: cookieHeader },
      body: approveForm.toString(),
      redirect: 'manual',
    });
    assert.equal(approveRes.status, 302);
    const loc = new URL(approveRes.headers.get('location') || '');
    assert.equal(loc.searchParams.get('state'), state);
    const code = loc.searchParams.get('code');
    assert.ok(code && code.startsWith('ar_code_'));

    // 9. PKCE verification: wrong verifier rejected, valid verifier issues tokens, replay rejected
    const badExchange = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: client.client_id,
        redirect_uri: redirectUri,
        code,
        code_verifier: 'wrong_verifier_value_that_must_fail_pkce_check',
      }).toString(),
    });
    assert.equal(badExchange.status, 400);

    const goodExchange = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: client.client_id,
        redirect_uri: redirectUri,
        code,
        code_verifier: verifier,
      }).toString(),
    });
    assert.equal(goodExchange.status, 200);
    const tokens = await goodExchange.json();
    assert.ok(tokens.access_token.startsWith('aro_'));
    assert.ok(tokens.refresh_token.startsWith('arr_'));

    // Replay same code must fail
    const replay = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: client.client_id,
        redirect_uri: redirectUri,
        code,
        code_verifier: verifier,
      }).toString(),
    });
    assert.equal(replay.status, 400);

    // 10. Remote Streamable HTTP MCP full workflow using OAuth access_token
    const mcpCall = async (body, token = tokens.access_token) => {
      const r = await fetch(`${origin}/mcp`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          authorization: `Bearer ${token}`,
        },
        body: JSON.stringify(body),
      });
      return { status: r.status, headers: r.headers, data: r.status === 202 ? null : await r.json() };
    };

    const init = await mcpCall({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } });
    assert.equal(init.status, 200);
    assert.equal(init.data.result.serverInfo.name, 'anyread-mcp');
    assert.ok(init.headers.get('mcp-session-id'));

    const notif = await mcpCall({ jsonrpc: '2.0', method: 'notifications/initialized' });
    assert.equal(notif.status, 202);

    const checkAcc = await mcpCall({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'anyread_check_access', arguments: {} } });
    assert.equal(checkAcc.status, 200);
    const checkObj = JSON.parse(checkAcc.data.result.content[0].text);
    assert.equal(checkObj.connected, true);
    assert.equal(checkObj.agent_label, 'Claude Agent');
    assert.equal(checkObj.default_submitted_by, 'claude');

    const toolsList = await mcpCall({ jsonrpc: '2.0', id: 25, method: 'tools/list', params: {} });
    assert.equal(toolsList.status, 200);
    const mcpUploadSchema = toolsList.data.result.tools.find(t => t.name === 'anyread_upload_article')?.inputSchema;
    assert.equal(mcpUploadSchema?.additionalProperties, false);
    assert.equal(mcpUploadSchema?.properties?.audio_url?.type, 'string');
    assert.equal(mcpUploadSchema?.required?.includes('audio_url'), false);

    const up = await mcpCall({
      jsonrpc: '2.0',
      id: 3,
      method: 'tools/call',
      params: {
        name: 'anyread_upload_article',
        arguments: {
          external_id: 'podcast:oauth-e2e-1',
          title: 'How OAuth MCP Makes Agent Setup Effortless',
          title_zh: 'OAuth MCP 如何让 Agent 一键网页授权接入',
          source_platform: 'podcast',
          source_author: 'Alex',
          published_at: '2026-11-27',
          audio_url: 'https://cdn.example.com/podcasts/oauth-e2e-1.mp3',
          duration_sec: 1620,
          raw_text: 'Just paste one remote MCP URL and click Allow Access in your browser. It works out of the box.',
        },
      },
    });
    assert.equal(up.status, 200);
    assert.ok(!up.data.result.isError);
    const upObj = JSON.parse(up.data.result.content[0].text);
    assert.equal(upObj.submitted_by, 'claude');
    assert.equal(upObj.action, 'created');
    assert.equal(upObj.audio_url, 'https://cdn.example.com/podcasts/oauth-e2e-1.mp3');
    assert.equal(upObj.audio_source, 'external');
    assert.equal(upObj.duration_sec, 1620);

    // Re-upload same external_id via Remote MCP without audio_url / duration_sec -> must preserve existing audio track!
    const up2 = await mcpCall({
      jsonrpc: '2.0',
      id: 31,
      method: 'tools/call',
      params: {
        name: 'anyread_upload_article',
        arguments: {
          external_id: 'podcast:oauth-e2e-1',
          title: 'How OAuth MCP Makes Agent Setup Effortless (v2)',
          title_zh: 'OAuth MCP 如何让 Agent 一键网页授权接入（修订版）',
          source_platform: 'podcast',
          source_author: 'Alex',
          published_at: '2026-11-27',
          raw_text: 'Just paste one remote MCP URL and click Allow Access in your browser. It works out of the box.',
        },
      },
    });
    assert.equal(up2.status, 200);
    assert.ok(!up2.data.result.isError);
    const up2Obj = JSON.parse(up2.data.result.content[0].text);
    assert.equal(up2Obj.action, 'updated');
    assert.equal(up2Obj.audio_url, 'https://cdn.example.com/podcasts/oauth-e2e-1.mp3');
    assert.equal(up2Obj.audio_source, 'external');
    assert.equal(up2Obj.duration_sec, 1620);

    const fetchedMcp = await mcpCall({
      jsonrpc: '2.0',
      id: 32,
      method: 'tools/call',
      params: { name: 'anyread_get_article', arguments: { id: upObj.article_id } },
    });
    const fetchedMcpObj = JSON.parse(fetchedMcp.data.result.content[0].text);
    assert.equal(fetchedMcpObj.audio_url, 'https://cdn.example.com/podcasts/oauth-e2e-1.mp3');
    assert.equal(fetchedMcpObj.audio_source, 'external');
    assert.equal(fetchedMcpObj.duration_sec, 1620);

    // 11. Refresh token rotation & revoke invalidation
    const refRes = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        client_id: client.client_id,
        refresh_token: tokens.refresh_token,
      }).toString(),
    });
    assert.equal(refRes.status, 200);
    const nextTokens = await refRes.json();
    assert.ok(nextTokens.access_token.startsWith('aro_'));
    assert.notEqual(nextTokens.access_token, tokens.access_token);

    // Revoke new token -> MCP immediately returns 401
    const revRes = await fetch(`${origin}/oauth/revoke`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ token: nextTokens.access_token }).toString(),
    });
    assert.equal(revRes.status, 200);
    const afterRev = await mcpCall({ jsonrpc: '2.0', id: 4, method: 'ping' }, nextTokens.access_token);
    assert.equal(afterRev.status, 401);

    // 12. Web Console accessible with session cookie (and root / redirects to /console)
    const rootRedir = await fetch(`${origin}/`, { redirect: 'manual' });
    assert.equal(rootRedir.status, 302);
    assert.equal(rootRedir.headers.get('location'), '/console');
    const consoleRes = await fetch(`${origin}/console`, { headers: { cookie: cookieHeader } });
    assert.equal(consoleRes.status, 200);
    const consoleHtml = await consoleRes.text();
    assert.match(consoleHtml, /Remote MCP/);
    assert.match(consoleHtml, /iPhone 16 Pro Max/);
    assert.match(consoleHtml, /语音与音轨引擎/);

    // 13. Single-use armed web password reset requires high-entropy CLI reset_token, stores only SHA-256,
    //     atomically consumes token, and revokes ALL previous web_sessions AND app_session tokens!
    const armProc = spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'arm-reset',
      '--minutes', '15',
      '--db', join(workDir, 'oauth.sqlite'),
    ], { encoding: 'utf8' });
    assert.equal(armProc.status, 0);
    const armData = JSON.parse(armProc.stdout.trim());
    assert.ok(armData.reset_token && armData.reset_token.startsWith('arrst_') && armData.reset_token.length >= 48);

    const checkMetaDb = new DatabaseSync(join(workDir, 'oauth.sqlite'));
    const storedResetHash = checkMetaDb.prepare("SELECT value FROM server_meta WHERE key = 'owner_password_reset_token_hash'").get()?.value;
    checkMetaDb.close();
    assert.equal(storedResetHash, createHash('sha256').update(armData.reset_token).digest('hex'));
    assert.notEqual(storedResetHash, armData.reset_token, 'server_meta must NEVER store plaintext reset_token');

    const resetPageRes = await fetch(`${origin}/console`);
    assert.equal(resetPageRes.status, 200);
    const resetPageHtml = await resetPageRes.text();
    assert.match(resetPageHtml, /重设主账号密码/);
    assert.match(resetPageHtml, /name="reset_token"/);
    const resetCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(resetPageHtml)?.[1];
    assert.ok(resetCsrf);

    // Submitting without reset_token or with wrong reset_token must fail with 403!
    const missingTokenReset = await fetch(`${origin}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        csrf_token: resetCsrf,
        auth_action: 'reset',
        username: 'alex',
        password: 'HijackedPassword!9',
        password_confirm: 'HijackedPassword!9',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(missingTokenReset.status, 403);

    const retryResetHtml = await missingTokenReset.text();
    const retryResetCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(retryResetHtml)?.[1];
    assert.ok(retryResetCsrf);

    const doResetRes = await fetch(`${origin}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        csrf_token: retryResetCsrf,
        auth_action: 'reset',
        reset_token: armData.reset_token,
        username: 'alex',
        password: 'BrandNewTestPassword!9',
        password_confirm: 'BrandNewTestPassword!9',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(doResetRes.status, 302);
    assert.match(doResetRes.headers.get('location') || '', /^\/console\?msg=/);

    // Immediately locked after first use: anonymous GET /console returns normal login, NOT reset form
    const afterLockHtml = await (await fetch(`${origin}/console`)).text();
    assert.doesNotMatch(afterLockHtml, /重设主账号密码/);
    assert.match(afterLockHtml, /登录 Any Read/);

    // Previous web session cookie AND previous app_session token (`reg.data.token`) MUST both be revoked!
    const oldConsoleAfterReset = await fetch(`${origin}/console`, { headers: { cookie: cookieHeader } });
    assert.match(await oldConsoleAfterReset.text(), /登录 Any Read/, 'Old web_session cookie must be invalidated on password reset');

    const oldAppSessionAfterReset = await req(apiBase, '/whoami', { token: reg.data.token });
    assert.equal(oldAppSessionAfterReset.status, 401, 'Old app_session Bearer token must be revoked on password reset');

    const newAppLogin = await req(apiBase, '/auth/login', {
      method: 'POST',
      body: { username: 'alex', password: 'BrandNewTestPassword!9', device_name: 'iPhone Reset Check' },
    });
    assert.equal(newAppLogin.status, 200);
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('MCP speech pipeline: AES-256-GCM vault, SSRF guard, video-link extraction, staged ASR & Aura-2 TTS synthesis', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-mcp-speech-test-'));

  // 1. Unit assertions: AES-256-GCM vault, SSRF IP classifier, TTSChunkPlanner & TranscriptAligner
  const vault = new SpeechSecretVault(join(workDir, '.test_master.key'));
  const sampleSecret = 'test_dummy_provider_key_987654321';
  const enc = vault.encrypt(sampleSecret);
  assert.ok(enc.startsWith('v1:'));
  assert.equal(enc.includes(sampleSecret), false, 'Ciphertext must never contain plaintext secret');
  assert.equal(vault.decrypt(enc), sampleSecret);
  assert.equal(vault.decrypt(`${enc}tampered`), '');

  assert.equal(isPublicRoutableIp('127.0.0.1'), false);
  assert.equal(isPublicRoutableIp('10.24.0.5'), false);
  assert.equal(isPublicRoutableIp('172.19.0.1'), false);
  assert.equal(isPublicRoutableIp('192.168.1.1'), false);
  assert.equal(isPublicRoutableIp('169.254.169.254'), false);
  assert.equal(isPublicRoutableIp('100.64.10.2'), false);
  assert.equal(isPublicRoutableIp('::1'), false);
  assert.equal(isPublicRoutableIp('::ffff:127.0.0.1'), false);
  assert.equal(isPublicRoutableIp('fe80::1'), false);
  assert.equal(isPublicRoutableIp('fd12:3456::1'), false);
  assert.equal(isPublicRoutableIp('64:ff9b::a00:1'), false);
  assert.equal(isPublicRoutableIp('192.88.99.1'), false);
  assert.equal(isPublicRoutableIp('::ffff:0:127.0.0.1'), false);
  assert.equal(isPublicRoutableIp('2002:7f00:0001::1'), false);
  assert.equal(isPublicRoutableIp('2002:0a00:0001::1'), false);
  assert.equal(isPublicRoutableIp('2001:0000:4136:e378::1'), false);
  assert.equal(isPublicRoutableIp('2001:0002:0000::1'), false);
  assert.equal(isPublicRoutableIp('2001:0020::1'), false);
  assert.equal(isPublicRoutableIp('2002:0808:0808::1'), true);
  assert.equal(isPublicRoutableIp('1.1.1.1'), true);
  assert.equal(isPublicRoutableIp('8.8.8.8'), true);
  assert.equal(isPublicRoutableIp('2606:4700:4700::1111'), true);

  const chunks = planTTSChunks([
    {
      index: 0,
      sentences: [
        { id: 'p0_s0', index: 0, text: "Don't overcomplicate daily practice; 5% better compounds fast." },
        { id: 'p0_s1', index: 1, text: 'High-agency builders ship calm tools.' },
      ],
    },
  ]);
  assert.equal(chunks.length, 1);
  assert.ok(chunks[0].text.length <= 1800);

  const alignedUnit = alignTranscript({
    paragraphs: [
      {
        id: 'p0',
        index: 0,
        sentences: [
          { id: 'p0_s0', index: 0, text: "Don't overcomplicate daily practice; 5% better compounds fast." },
          { id: 'p0_s1', index: 1, text: 'High-agency builders ship calm tools.' },
        ],
      },
    ],
    asrWords: [
      { word: 'do', startSec: 0.1, endSec: 0.22 },
      { word: 'not', startSec: 0.22, endSec: 0.38 },
      { word: 'overcomplicate', startSec: 0.4, endSec: 0.95 },
      { word: 'daily', startSec: 0.98, endSec: 1.25 },
      { word: 'practice', startSec: 1.26, endSec: 1.7 },
      { word: 'five', startSec: 1.8, endSec: 2.0 },
      { word: 'percent', startSec: 2.01, endSec: 2.35 },
      { word: 'better', startSec: 2.36, endSec: 2.65 },
      { word: 'compounds', startSec: 2.66, endSec: 3.1 },
      { word: 'fast', startSec: 3.12, endSec: 3.45 },
      { word: 'high', startSec: 3.7, endSec: 3.92 },
      { word: 'agency', startSec: 3.93, endSec: 4.3 },
      { word: 'builders', startSec: 4.32, endSec: 4.75 },
      { word: 'ship', startSec: 4.76, endSec: 5.02 },
      { word: 'calm', startSec: 5.04, endSec: 5.32 },
      { word: 'tools', startSec: 5.34, endSec: 5.8 },
    ],
    audioDurationSec: 6.0,
  });
  assert.equal(alignedUnit.matchedRatio, 1);
  assert.ok(alignedUnit.timestamps[0].end_ms <= alignedUnit.timestamps[1].start_ms);

  // 2. Build synthetic video (.mp4 with video + audio) and synthetic MP3 chunk for mock providers
  const bins = detectMediaBinaries();
  const sampleVideoPath = join(workDir, 'sample_video.mp4');
  const sampleMp3Path = join(workDir, 'sample_tts.mp3');
  if (bins.ffmpeg) {
    const rVid = spawnSync('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'lavfi', '-i', 'color=c=black:s=64x64:d=2.2',
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2.2',
      '-shortest', '-c:v', 'mpeg4', '-c:a', 'aac', '-b:a', '48k',
      sampleVideoPath,
    ]);
    assert.equal(rVid.status, 0, `ffmpeg sample video failed: ${rVid.stderr?.toString()}`);
    const rMp3 = spawnSync('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'lavfi', '-i', 'sine=frequency=520:duration=1.4',
      '-c:a', 'libmp3lame', '-b:a', '64k',
      sampleMp3Path,
    ]);
    assert.equal(rMp3.status, 0, `ffmpeg sample mp3 failed: ${rMp3.stderr?.toString()}`);
  }

  const videoPayload = bins.ffmpeg ? readFileSync(sampleVideoPath) : makeFakeM4A(4096);
  const ttsMp3Payload = bins.ffmpeg ? readFileSync(sampleMp3Path) : makeFakeMP3(2048);

  let groqCalls = 0;
  let forceGroq429Once = false;
  let deepgramListenCalls = 0;
  let deepgramSpeakCalls = 0;

  const mockProviderServer = http.createServer((req, res) => {
    const u = new URL(req.url || '/', 'http://127.0.0.1');
    if (u.pathname === '/cdn/clip.mp4') {
      res.writeHead(200, { 'content-type': bins.ffmpeg ? 'video/mp4' : 'audio/mp4', 'content-length': String(videoPayload.length) });
      return res.end(videoPayload);
    }
    if (u.pathname === '/groq/transcriptions' && req.method === 'POST') {
      groqCalls += 1;
      req.resume();
      req.on('end', () => {
        if (forceGroq429Once) {
          forceGroq429Once = false;
          res.writeHead(429, { 'content-type': 'application/json' });
          return res.end(JSON.stringify({ error: { message: 'rate limit exceeded' } }));
        }
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            text: 'Deliberate listening turns raw video links into lasting fluency. Short daily sessions compound fast.',
            duration: 2.2,
            segments: [
              { text: 'Deliberate listening turns raw video links into lasting fluency.', start: 0.05, end: 1.15 },
              { text: 'Short daily sessions compound fast.', start: 1.2, end: 2.15 },
            ],
            words: [
              { word: 'Deliberate', start: 0.05, end: 0.25 },
              { word: 'listening', start: 0.26, end: 0.48 },
              { word: 'turns', start: 0.49, end: 0.62 },
              { word: 'raw', start: 0.63, end: 0.75 },
              { word: 'video', start: 0.76, end: 0.88 },
              { word: 'links', start: 0.89, end: 1.0 },
              { word: 'into', start: 1.01, end: 1.06 },
              { word: 'lasting', start: 1.07, end: 1.11 },
              { word: 'fluency.', start: 1.11, end: 1.15 },
              { word: 'Short', start: 1.22, end: 1.42 },
              { word: 'daily', start: 1.43, end: 1.62 },
              { word: 'sessions', start: 1.63, end: 1.85 },
              { word: 'compound', start: 1.86, end: 2.02 },
              { word: 'fast.', start: 2.03, end: 2.15 },
            ],
          }),
        );
      });
      return;
    }
    if (u.pathname === '/deepgram/listen' && req.method === 'POST') {
      deepgramListenCalls += 1;
      req.resume();
      req.on('end', () => {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(
          JSON.stringify({
            metadata: { duration: 2.2 },
            results: {
              channels: [
                {
                  alternatives: [
                    {
                      transcript: 'Deliberate listening turns raw video links into lasting fluency. Short daily sessions compound fast.',
                      words: [
                        { word: 'deliberate', punctuated_word: 'Deliberate', start: 0.06, end: 0.26 },
                        { word: 'listening', punctuated_word: 'listening', start: 0.27, end: 0.49 },
                        { word: 'fluency', punctuated_word: 'fluency.', start: 0.9, end: 1.15 },
                        { word: 'short', punctuated_word: 'Short', start: 1.22, end: 1.44 },
                        { word: 'fast', punctuated_word: 'fast.', start: 1.95, end: 2.16 },
                      ],
                    },
                  ],
                },
              ],
            },
          }),
        );
      });
      return;
    }
    if (u.pathname === '/deepgram/speak' && req.method === 'POST') {
      deepgramSpeakCalls += 1;
      req.resume();
      req.on('end', () => {
        res.writeHead(200, { 'content-type': 'audio/mpeg', 'content-length': String(ttsMp3Payload.length) });
        res.end(ttsMp3Payload);
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise(r => mockProviderServer.listen(0, '127.0.0.1', r));
  const mockPort = mockProviderServer.address().port;
  const mockOrigin = `http://127.0.0.1:${mockPort}`;

  const srvPort = 20550 + Math.floor(Math.random() * 300);
  const srvOrigin = `http://127.0.0.1:${srvPort}`;
  const srvApi = `${srvOrigin}/v1`;
  const dbPath = join(workDir, 'speech_e2e.sqlite');
  const agentToken = 'ar_mcp_speech_agent_token_abcdef123456';

  // 3. First verify default SSRF blocks loopback/IMDS media_url when READ_ALLOW_LOOPBACK_MEDIA is unset!
  const ssrfChild = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(srvPort),
    READ_DB: join(workDir, 'ssrf_guard.sqlite'),
    READ_SEED_DEMO: '0',
    READ_BOOTSTRAP_TOKENS: `claude|ingest,read|claude|${agentToken}`,
    READ_GROQ_API_KEY: 'dummy_groq_for_ssrf_test',
  });
  try {
    const blocked1 = await req(srvApi, '/media/transcribe', {
      method: 'POST',
      token: agentToken,
      body: { media_url: `${mockOrigin}/cdn/clip.mp4` },
    });
    assert.equal(blocked1.status, 400);
    assert.match(blocked1.data.error, /安全策略拒绝/);

    const blocked2 = await req(srvApi, '/media/transcribe', {
      method: 'POST',
      token: agentToken,
      body: { media_url: 'http://169.254.169.254/latest/meta-data/' },
    });
    assert.equal(blocked2.status, 400);
  } finally {
    ssrfChild.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
  }

  // 4. Launch server with mock Groq/Deepgram endpoints and run full Remote MCP E2E pipeline
  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(srvPort + 1),
    READ_DB: dbPath,
    READ_SEED_DEMO: '0',
    READ_PUBLIC_ORIGIN: `http://127.0.0.1:${srvPort + 1}`,
    READ_BOOTSTRAP_TOKENS: `claude|ingest,read|claude|${agentToken}`,
    READ_GROQ_ENDPOINT: `${mockOrigin}/groq/transcriptions`,
    READ_DEEPGRAM_LISTEN_ENDPOINT: `${mockOrigin}/deepgram/listen`,
    READ_DEEPGRAM_SPEAK_ENDPOINT: `${mockOrigin}/deepgram/speak`,
    READ_ALLOW_LOOPBACK_MEDIA: '1',
  });
  const liveOrigin = `http://127.0.0.1:${srvPort + 1}`;
  const liveApi = `${liveOrigin}/v1`;

  try {
    // Register owner app_session and sync speech keys write-only via PUT /v1/speech/config
    const reg = await req(liveApi, '/auth/register', {
      method: 'POST',
      body: { username: 'alex', password: 'StrongTestPassword!1', device_name: 'iPhone 16 Pro Max' },
    });
    assert.equal(reg.status, 201);
    const ownerToken = reg.data.token;

    // Agent token MUST be rejected (403) on /v1/speech/config
    const agentForbidden = await req(liveApi, '/speech/config', { token: agentToken });
    assert.equal(agentForbidden.status, 403);

    const testGroqVal = 'test_groq_placeholder_val_01';
    const testDgVal = 'test_deepgram_placeholder_val_02';
    const putCfg = await req(liveApi, '/speech/config', {
      method: 'PUT',
      token: ownerToken,
      body: {
        groq_enabled: true,
        groq_api_key: testGroqVal,
        deepgram_enabled: true,
        deepgram_api_key: testDgVal,
        default_voice_id: 'aura-2-apollo-en',
        alignment_priority: 'groq_first',
      },
    });
    assert.equal(putCfg.status, 200);
    assert.equal(putCfg.data.config.groq_configured, true);
    assert.equal(putCfg.data.config.deepgram_configured, true);
    assert.equal(putCfg.data.config.asr_ready, true);
    assert.equal(putCfg.data.config.tts_ready, true);
    assert.equal(JSON.stringify(putCfg.data).includes(testGroqVal), false, 'API must never echo raw key');
    assert.equal(JSON.stringify(putCfg.data).includes(testDgVal), false, 'API must never echo raw key');

    // Verify SQLite stores AES-256-GCM ciphertext, never plaintext
    const inspectDb = new DatabaseSync(dbPath, { readOnly: true });
    const secretRow = inspectDb.prepare('SELECT groq_api_key_enc, deepgram_api_key_enc FROM speech_settings WHERE id = 1').get();
    inspectDb.close();
    assert.ok(secretRow.groq_api_key_enc.startsWith('v1:'));
    assert.equal(secretRow.groq_api_key_enc.includes(testGroqVal), false);
    assert.equal(secretRow.deepgram_api_key_enc.includes(testDgVal), false);

    const mcpCall = async (id, method, params = {}) => {
      const r = await fetch(`${liveOrigin}/mcp`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          authorization: `Bearer ${agentToken}`,
        },
        body: JSON.stringify({ jsonrpc: '2.0', id, method, params }),
      });
      return { status: r.status, data: await r.json() };
    };

    // Verify Remote MCP exposes all 9 tools (incl. async audio job status poller)
    const listRes = await mcpCall(1, 'tools/list');
    const toolNames = listRes.data.result.tools.map(t => t.name);
    assert.ok(toolNames.includes('anyread_transcribe_media'));
    assert.ok(toolNames.includes('anyread_attach_article_audio'));
    assert.ok(toolNames.includes('anyread_synthesize_article_audio'));
    assert.ok(toolNames.includes('anyread_get_audio_job'));

    // Workflow A: No-subtitle video link -> anyread_transcribe_media -> upload -> anyread_attach_article_audio(staged_audio_id)
    const transRes = await mcpCall(2, 'tools/call', {
      name: 'anyread_transcribe_media',
      arguments: { media_url: `${mockOrigin}/cdn/clip.mp4`, referer: 'https://videos.example.com/' },
    });
    assert.ok(!transRes.data.result.isError, transRes.data.result.content?.[0]?.text);
    const transObj = JSON.parse(transRes.data.result.content[0].text);
    assert.ok(transObj.staged_audio_id.startsWith('stg_'));
    assert.equal(transObj.provider_used, 'groq');
    assert.match(transObj.transcript_text, /Deliberate listening/);
    assert.equal(groqCalls, 1);

    const upVideoArt = await mcpCall(3, 'tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'douyin:link-direct-01',
        title: 'Deliberate Listening from Raw Video Links',
        source_platform: 'douyin',
        source_author: 'FluentLab',
        published_at: '2026-11-29',
        paragraphs: [
          {
            zh: '精听能将原始视频链接转化为持久语感。每天短时高频练习会快速产生复利。',
            sentences: [
              { text: 'Deliberate listening turns raw video links into lasting fluency.', zh: '精听将原始视频链接转化为持久流利度。' },
              { text: 'Short daily sessions compound fast.', zh: '每天简短的练习会快速复利。' },
            ],
          },
        ],
      },
    });
    const videoArtId = JSON.parse(upVideoArt.data.result.content[0].text).article_id;

    const attachStaged = await mcpCall(4, 'tools/call', {
      name: 'anyread_attach_article_audio',
      arguments: { article_id: videoArtId, staged_audio_id: transObj.staged_audio_id },
    });
    assert.ok(!attachStaged.data.result.isError);
    const attachObj = JSON.parse(attachStaged.data.result.content[0].text);
    assert.equal(attachObj.action, 'attached_from_staged');
    assert.equal(attachObj.audio_source, 'original');
    assert.equal(attachObj.matched_ratio, 1);
    assert.equal(groqCalls, 1, 'Attaching staged_audio_id must NOT trigger a second ASR request!');

    // Verify hosted audio is playable (.m4a) and sentences have aligned monotonic timestamps
    const audioStream = await fetch(`${liveApi}/articles/${videoArtId}/audio`, {
      headers: { authorization: `Bearer ${ownerToken}` },
    });
    assert.equal(audioStream.status, 200);
    const audioBuf = Buffer.from(await audioStream.arrayBuffer());
    assert.equal(audioBuf.subarray(4, 8).toString('ascii'), 'ftyp');

    const artDetail = await req(liveApi, `/articles/${videoArtId}`, { token: ownerToken });
    const sents = artDetail.data.article.paragraphs[0].sentences;
    assert.equal(typeof sents[0].start_ms, 'number');
    assert.ok(sents[0].end_ms > sents[0].start_ms);
    assert.ok(sents[1].start_ms >= sents[0].end_ms);

    // Protecting original human audio against accidental neural TTS overwrite unless force=true
    const blockedOverwrite = await mcpCall(5, 'tools/call', {
      name: 'anyread_synthesize_article_audio',
      arguments: { article_id: videoArtId },
    });
    assert.equal(blockedOverwrite.data.result.isError, true);
    assert.match(blockedOverwrite.data.result.content[0].text, /已绑定真人原声音轨/);

    // Workflow B: Groq 429 -> seamless fallback to Deepgram Nova-3 on direct media_url extraction
    forceGroq429Once = true;
    const attachFallback = await mcpCall(6, 'tools/call', {
      name: 'anyread_attach_article_audio',
      arguments: { article_id: videoArtId, media_url: `${mockOrigin}/cdn/clip.mp4`, force: true },
    });
    assert.ok(!attachFallback.data.result.isError);
    const fbObj = JSON.parse(attachFallback.data.result.content[0].text);
    assert.equal(fbObj.provider_used, 'deepgram');
    assert.equal(fbObj.did_fallback, true);
    assert.equal(deepgramListenCalls, 1);

    // Workflow C: Web article -> anyread_synthesize_article_audio (Deepgram Aura-2 + 350ms breath + Groq word alignment + idempotency)
    const upWebArt = await mcpCall(7, 'tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'web:calm-essay-01',
        title: 'Why Calm Reading Wins',
        source_platform: 'web',
        source_author: 'Paul',
        published_at: '2026-11-29',
        paragraphs: [
          {
            sentences: [
              { text: 'Deliberate listening turns raw video links into lasting fluency.' },
              { text: 'Short daily sessions compound fast.' },
            ],
          },
        ],
      },
    });
    const webArtId = JSON.parse(upWebArt.data.result.content[0].text).article_id;

    const synthRes = await mcpCall(8, 'tools/call', {
      name: 'anyread_synthesize_article_audio',
      arguments: { article_id: webArtId, voice_id: 'aura-2-thalia-en' },
    });
    assert.ok(!synthRes.data.result.isError, synthRes.data.result.content?.[0]?.text);
    const synthObj = JSON.parse(synthRes.data.result.content[0].text);
    assert.equal(synthObj.action, 'synthesized');
    assert.equal(synthObj.audio_source, 'deepgram_tts');
    assert.equal(synthObj.voice_id, 'aura-2-thalia-en');
    assert.equal(synthObj.alignment_engine, 'groq_word_dp');
    const speakCallsAfterFirst = deepgramSpeakCalls;
    assert.ok(speakCallsAfterFirst >= 1);

    // Calling synthesize again without force=true returns already_exists with 0 extra Deepgram TTS calls!
    const synthIdempotent = await mcpCall(9, 'tools/call', {
      name: 'anyread_synthesize_article_audio',
      arguments: { article_id: webArtId },
    });
    const synthIdemObj = JSON.parse(synthIdempotent.data.result.content[0].text);
    assert.equal(synthIdemObj.action, 'already_exists');
    assert.equal(deepgramSpeakCalls, speakCallsAfterFirst, 'Idempotent TTS call must charge zero extra Deepgram requests');
  } finally {
    child.kill('SIGTERM');
    mockProviderServer.close();
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('long-article async audio synthesis: bounded wait, strict in-flight deduplication (zero duplicate TTS billing), concurrency 4 & job polling', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-async-tts-test-'));
  const bins = detectMediaBinaries();
  const sampleMp3Path = join(workDir, 'chunk_sample.mp3');
  if (bins.ffmpeg) {
    const rMp3 = spawnSync('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-y',
      '-f', 'lavfi', '-i', 'sine=frequency=480:duration=0.6',
      '-c:a', 'libmp3lame', '-b:a', '64k',
      sampleMp3Path,
    ]);
    assert.equal(rMp3.status, 0);
  }
  const makeTinyMp3 = () => {
    const buf = Buffer.alloc(1024, 0x22);
    buf.write('ID3', 0, 'ascii');
    buf[3] = 4;
    buf[4] = 0;
    return buf;
  };
  const ttsMp3Payload = bins.ffmpeg ? readFileSync(sampleMp3Path) : makeTinyMp3();

  let speakCalls = 0;
  let inFlightSpeak = 0;
  let maxConcurrentSpeak = 0;
  let groqCalls = 0;

  const mockProvider = http.createServer((req, res) => {
    const u = new URL(req.url || '/', 'http://127.0.0.1');
    if (u.pathname === '/deepgram/speak' && req.method === 'POST') {
      speakCalls += 1;
      inFlightSpeak += 1;
      if (inFlightSpeak > maxConcurrentSpeak) maxConcurrentSpeak = inFlightSpeak;
      req.resume();
      req.on('end', () => {
        setTimeout(() => {
          inFlightSpeak -= 1;
          res.writeHead(200, { 'content-type': 'audio/mpeg', 'content-length': String(ttsMp3Payload.length) });
          res.end(ttsMp3Payload);
        }, 180);
      });
      return;
    }
    if (u.pathname === '/groq/transcriptions' && req.method === 'POST') {
      groqCalls += 1;
      req.resume();
      req.on('end', () => {
        setTimeout(() => {
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(
            JSON.stringify({
              text: 'Critical thinking stays essential when agents write code at scale.',
              duration: 3.6,
              words: [
                { word: 'Critical', start: 0.05, end: 0.45 },
                { word: 'thinking', start: 0.46, end: 0.9 },
                { word: 'stays', start: 0.92, end: 1.25 },
                { word: 'essential', start: 1.26, end: 1.8 },
                { word: 'when', start: 1.82, end: 2.05 },
                { word: 'agents', start: 2.06, end: 2.55 },
                { word: 'write', start: 2.56, end: 2.85 },
                { word: 'code', start: 2.86, end: 3.2 },
                { word: 'scale.', start: 3.22, end: 3.55 },
              ],
            }),
          );
        }, 120);
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise(r => mockProvider.listen(0, '127.0.0.1', r));
  const mockOrigin = `http://127.0.0.1:${mockProvider.address().port}`;
  const srvPort = 21500 + Math.floor(Math.random() * 300);
  const srvOrigin = `http://127.0.0.1:${srvPort}`;
  const agentToken = 'ar_async_tts_agent_token_1234567890ab';

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(srvPort),
    READ_DB: join(workDir, 'async_tts.sqlite'),
    READ_SEED_DEMO: '0',
    READ_PUBLIC_ORIGIN: srvOrigin,
    READ_BOOTSTRAP_TOKENS: `secondary-agent|ingest,read|claude|${agentToken}`,
    READ_GROQ_API_KEY: 'test_async_groq_dummy_val',
    READ_DEEPGRAM_API_KEY: 'test_async_dg_dummy_val',
    READ_GROQ_ENDPOINT: `${mockOrigin}/groq/transcriptions`,
    READ_DEEPGRAM_SPEAK_ENDPOINT: `${mockOrigin}/deepgram/speak`,
  });

  const mcpCall = async (id, method, params = {}) => {
    const r = await fetch(`${srvOrigin}/mcp`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: `Bearer ${agentToken}`,
      },
      body: JSON.stringify({ jsonrpc: '2.0', id, method, params }),
    });
    return { status: r.status, data: await r.json() };
  };

  try {
    // Build a multi-chunk long article (~9,500 chars -> 6 chunks of <= 1,800 chars)
    const longParagraphs = Array.from({ length: 18 }, (_, pIdx) => ({
      sentences: [
        {
          text: `Paragraph ${pIdx + 1}: Critical thinking stays essential when agents write code at scale across complex production systems and subtle edge cases.`,
        },
        {
          text: `Engineers who verify assumptions carefully catch quiet regressions long before users ever encounter broken timeouts or duplicate billing in live tools.`,
        },
        {
          text: `Building calm, deterministic workflows with bounded waits and idempotent background jobs keeps every long-form reading session dependable and fast.`,
        },
      ],
    }));

    const upLong = await mcpCall(1, 'tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'web:long-critical-thinking',
        title: 'Critical Thinking When Agents Do the Work',
        source_platform: 'web',
        source_author: 'Addy Osmani',
        published_at: '2026-11-03',
        paragraphs: longParagraphs,
      },
    });
    assert.ok(!upLong.data.result.isError);
    const articleId = JSON.parse(upLong.data.result.content[0].text).article_id;

    // 1. Idle job status before synthesis starts
    const idleJob = await mcpCall(2, 'tools/call', {
      name: 'anyread_get_audio_job',
      arguments: { article_id: articleId, wait_sec: 0 },
    });
    assert.ok(!idleJob.data.result.isError);
    assert.equal(JSON.parse(idleJob.data.result.content[0].text).status, 'idle');

    // 2. First call with tiny wait_sec=0.08 returns in_progress cleanly instead of hanging/timing out
    const first = await mcpCall(3, 'tools/call', {
      name: 'anyread_synthesize_article_audio',
      arguments: { article_id: articleId, voice_id: 'aura-2-thalia-en', wait_sec: 0.08 },
    });
    assert.ok(!first.data.result.isError, first.data.result.content?.[0]?.text);
    const firstObj = JSON.parse(first.data.result.content[0].text);
    assert.equal(firstObj.status, 'in_progress');
    assert.equal(firstObj.action, 'in_progress');
    assert.match(firstObj.job_id, /^ajob_[a-f0-9]{20}$/);
    assert.ok(firstObj.progress.total_chunks >= 5);

    // 3. Re-calling synthesize (even with force=true!) while in_progress MUST deduplicate to the EXACT same job_id
    const [retryNormal, retryForced, articleDuringJob, conflictingAttach] = await Promise.all([
      mcpCall(4, 'tools/call', {
        name: 'anyread_synthesize_article_audio',
        arguments: { article_id: articleId, wait_sec: 0.05 },
      }),
      mcpCall(5, 'tools/call', {
        name: 'anyread_synthesize_article_audio',
        arguments: { article_id: articleId, force: true, wait_sec: 0.05 },
      }),
      mcpCall(6, 'tools/call', {
        name: 'anyread_get_article',
        arguments: { id: articleId },
      }),
      mcpCall(7, 'tools/call', {
        name: 'anyread_attach_article_audio',
        arguments: { article_id: articleId, media_url: `${mockOrigin}/missing.mp4`, wait_sec: 0.05 },
      }),
    ]);

    const retryNormalObj = JSON.parse(retryNormal.data.result.content[0].text);
    const retryForcedObj = JSON.parse(retryForced.data.result.content[0].text);
    assert.equal(retryNormalObj.job_id, firstObj.job_id);
    assert.equal(retryNormalObj.deduplicated, true);
    assert.equal(retryForcedObj.job_id, firstObj.job_id);
    assert.equal(retryForcedObj.deduplicated, true);

    const artDuringObj = JSON.parse(articleDuringJob.data.result.content[0].text);
    assert.equal(artDuringObj.audio_job?.job_id, firstObj.job_id);
    assert.equal(artDuringObj.audio_job?.status, 'in_progress');

    assert.equal(conflictingAttach.data.result.isError, true);
    assert.match(conflictingAttach.data.result.content[0].text, /已有进行中的音轨合成任务/);

    // 4. Long-poll via anyread_get_audio_job waits cleanly for completion
    const finished = await mcpCall(8, 'tools/call', {
      name: 'anyread_get_audio_job',
      arguments: { job_id: firstObj.job_id, article_id: articleId, wait_sec: 10 },
    });
    assert.ok(!finished.data.result.isError, finished.data.result.content?.[0]?.text);
    const finishedObj = JSON.parse(finished.data.result.content[0].text);
    assert.equal(finishedObj.status, 'completed');
    assert.equal(finishedObj.action, 'synthesized');
    assert.equal(finishedObj.audio_source, 'deepgram_tts');
    assert.equal(finishedObj.job_id, firstObj.job_id);
    assert.ok(finishedObj.chunk_count >= 5);
    assert.ok(finishedObj.audio_bytes > 0);

    // 5. CRITICAL: Exactly 1 Deepgram call per chunk and 1 Groq call total across ALL 3 synthesize attempts, with concurrency >= 3!
    assert.equal(speakCalls, finishedObj.chunk_count, 'In-flight dedup must prevent duplicate Deepgram TTS billing');
    assert.equal(groqCalls, 1, 'In-flight dedup must prevent duplicate ASR alignment calls');
    assert.ok(maxConcurrentSpeak >= 3 && maxConcurrentSpeak <= 4, `Expected Deepgram concurrency 3..4, got ${maxConcurrentSpeak}`);

    // 6. After completion, get_article exposes the attached audio and clears active audio_job
    const artAfter = await mcpCall(9, 'tools/call', {
      name: 'anyread_get_article',
      arguments: { id: articleId },
    });
    const artAfterObj = JSON.parse(artAfter.data.result.content[0].text);
    assert.equal(artAfterObj.audio_source, 'deepgram_tts');
    assert.equal(artAfterObj.audio_url, `/v1/articles/${articleId}/audio`);
    assert.equal(artAfterObj.audio_job, undefined);

    const uploadBody = paragraphs => mcpCall(10, 'tools/call', {
      name: 'anyread_upload_article',
      arguments: { external_id: 'web:long-critical-thinking', title: 'Updated title', source_platform: 'web',
        source_author: 'Editor', published_at: '2026-11-03', paragraphs },
    });
    const detail = async () => (await req(srvOrigin + '/v1', '/articles/' + articleId, { token: agentToken })).data.article;
    const timings = a => a.paragraphs.flatMap(p => p.sentences.map(s => [s.start_ms, s.end_ms]));
    assert.ok(timings(artAfterObj).every(([a,b]) => Number.isFinite(a) && b > a));
    assert.ok(!(await uploadBody(longParagraphs)).data.result.isError);
    assert.deepEqual(timings(await detail()), timings(artAfterObj));

    const before = (await detail()).audio_revision;
    const retry = await mcpCall(11, 'tools/call', {
      name: 'anyread_synthesize_article_audio', arguments: { article_id: articleId, force: true, wait_sec: 0 },
    });
    const pending = JSON.parse(retry.data.result.content[0].text);
    assert.equal(pending.status, 'in_progress');
    assert.ok(!(await uploadBody([{ sentences: [{ text: 'Revised sentence.' }] }])).data.result.isError);
    const poll = await req(srvOrigin + '/v1', '/audio-jobs/' + pending.job_id + '?wait_sec=10', { token: agentToken });
    assert.equal(poll.data.status, 'failed');
    const revised = await detail();
    assert.equal(revised.paragraphs[0].sentences[0].text, 'Revised sentence.');
    assert.equal(revised.audio_revision, before);

    // Two bodies overlap while the first upload is still arriving.
    const extract = () => new Promise((resolve, reject) => {
      const upload = http.request(srvOrigin + '/v1/articles/' + articleId + '/audio/extract?wait_sec=10', {
        method: 'POST', headers: { 'content-type': 'application/octet-stream', authorization: 'Bearer ' + agentToken },
      }, response => {
        const parts = [];
        response.on('data', part => parts.push(part));
        response.on('end', () => resolve(JSON.parse(Buffer.concat(parts).toString())));
        response.on('error', reject);
      });
      upload.on('error', reject);
      upload.write(ttsMp3Payload.subarray(0, 64));
      setTimeout(() => upload.end(ttsMp3Payload.subarray(64)), 150);
    });
    const callsBefore = groqCalls;
    const [firstUpload, secondUpload] = await Promise.all([extract(), extract()]);
    assert.equal(firstUpload.status, 'completed');
    assert.equal(secondUpload.status, 'completed');
    assert.equal(firstUpload.job_id, secondUpload.job_id);
    assert.equal(groqCalls - callsBefore, 1);
    assert.ok((await detail()).audio_revision > before);
  } finally {
    child.kill('SIGTERM');
    mockProvider.close();
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('security hardening: READ_SETUP_TOKEN anti-takeover & Host header poisoning guard', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-sec-test-'));
  const port = 20500 + Math.floor(Math.random() * 300);
  const originUrl = `http://127.0.0.1:${port}`;
  const v1Base = `${originUrl}/v1`;

  const child = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'sec.sqlite'),
    READ_SEED_DEMO: '0',
    READ_TRUST_PROXY: '1',
    READ_SETUP_TOKEN: 'sec_install_token_987654321',
  });

  try {
    // 1. Auth status advertises setup_token_required before owner registration
    const st0 = await req(v1Base, '/auth/status');
    assert.equal(st0.status, 200);
    assert.equal(st0.data.initialized, false);
    assert.equal(st0.data.setup_token_required, true);

    // 2. Host / X-Forwarded-Host poisoning with path/userinfo characters is neutralized
    const poisonedMeta = await fetch(`${originUrl}/.well-known/oauth-authorization-server`, {
      headers: {
        'x-forwarded-proto': 'javascript',
        'x-forwarded-host': 'evil.example/hijack@attacker.test',
      },
    });
    assert.equal(poisonedMeta.status, 200);
    const metaJson = await poisonedMeta.json();
    assert.equal(metaJson.issuer, `http://127.0.0.1:${port}`, 'Poisoned X-Forwarded-Host must fall back to safe local host');

    // 3. Opportunistic attacker without READ_SETUP_TOKEN cannot hijack uninitialized instance
    const hijack = await req(v1Base, '/auth/register', {
      method: 'POST',
      body: { username: 'attacker', password: 'AttackerPassword!1' },
    });
    assert.equal(hijack.status, 403);

    const wrongSetup = await req(v1Base, '/auth/register', {
      method: 'POST',
      body: { username: 'attacker', password: 'AttackerPassword!1', setup_token: 'wrong_token' },
    });
    assert.equal(wrongSetup.status, 403);

    // 4. Legitimate owner with valid READ_SETUP_TOKEN succeeds and locks instance
    const okReg = await req(v1Base, '/auth/register', {
      method: 'POST',
      body: { username: 'alex', password: 'OwnerStrongPassword!1', setup_token: 'sec_install_token_987654321' },
    });
    assert.equal(okReg.status, 201);
    assert.equal(okReg.data.user.username, 'alex');

    const st1 = await req(v1Base, '/auth/status');
    assert.equal(st1.data.initialized, true);
    assert.equal(st1.data.setup_token_required, false);
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('remediation regressions: OAuth scope boundaries, confidential client auth, reset brute-force burn, default 0.0.0.0 setup gate, XFF spoofing & .env start', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-remediation-'));
  const port = 20810 + Math.floor(Math.random() * 250);
  const originUrl = `http://127.0.0.1:${port}`;
  const v1Base = `${originUrl}/v1`;
  const dbPath = join(workDir, 'remediation.sqlite');

  // 1. Verify default anti-takeover on non-loopback bind (READ_HOST=0.0.0.0, NO READ_SETUP_TOKEN env!)
  //    AND verify --env-file-if-exists=.env loads bare-metal .env variables cleanly!
  const envFilePath = join(workDir, '.env');
  const fileFromEnvContent = [
    `READ_HOST=0.0.0.0`,
    `READ_PORT=${port}`,
    `READ_DB=${dbPath}`,
    `READ_SEED_DEMO=0`,
    `READ_TRUST_PROXY=1`,
  ].join('\n');
  spawnSync(process.execPath, ['-e', `require('node:fs').writeFileSync(${JSON.stringify(envFilePath)}, ${JSON.stringify(fileFromEnvContent)}, { mode: 0o600 })`]);

  let startupOutput = '';
  const child = await new Promise((resolvePromise, reject) => {
    const cleanEnv = { ...process.env };
    delete cleanEnv.READ_HOST;
    delete cleanEnv.READ_PORT;
    delete cleanEnv.READ_DB;
    delete cleanEnv.READ_SETUP_TOKEN;
    delete cleanEnv.READ_TRUST_PROXY;
    delete cleanEnv.READ_PUBLIC_ORIGIN;

    const proc = spawn(process.execPath, ['--env-file-if-exists=.env', join(__dirname, 'server.mjs')], {
      cwd: workDir,
      env: cleanEnv,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stderr = '';
    proc.stderr.on('data', d => { stderr += d.toString(); });
    proc.stdout.on('data', d => {
      startupOutput += d.toString();
      if (startupOutput.includes('listening on')) {
        resolvePromise(proc);
      }
    });
    proc.on('exit', code => reject(new Error(`Server exited early (${code}): ${stderr}`)));
  });

  try {
    const printedSetupToken = /First-boot setup token[^:]*:\s*(arsetup_[A-Za-z0-9_-]+)/.exec(startupOutput)?.[1];
    assert.ok(printedSetupToken && printedSetupToken.length >= 48, 'Non-loopback first boot must print auto-generated arsetup_ token');

    // Status reports setup_token_required: true by default even without READ_SETUP_TOKEN!
    const st0 = await req(v1Base, '/auth/status');
    assert.equal(st0.status, 200);
    assert.equal(st0.data.initialized, false);
    assert.equal(st0.data.setup_token_required, true);

    // Unauthenticated registration takeover attempt is strictly blocked (403)
    const blockedReg = await req(v1Base, '/auth/register', {
      method: 'POST',
      body: { username: 'bot_hijacker', password: 'HijackPassword!123' },
    });
    assert.equal(blockedReg.status, 403);

    // X-Forwarded-For spoofing resistance: rotating fake leftmost XFF IPs while real rightmost untrusted IP stays 203.0.113.77
    for (let i = 0; i < 12; i++) {
      const r = await fetch(`${v1Base}/auth/register`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'x-forwarded-for': `198.51.100.${i + 1}, 203.0.113.77`,
        },
        body: JSON.stringify({ username: 'bot_hijacker', password: 'HijackPassword!123', setup_token: 'bad_token' }),
      });
      assert.equal(r.status, 403);
    }
    const rateLimitedDespiteFakeLeftXff = await fetch(`${v1Base}/auth/register`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        'x-forwarded-for': '198.51.100.250, 203.0.113.77',
      },
      body: JSON.stringify({ username: 'bot_hijacker', password: 'HijackPassword!123', setup_token: printedSetupToken }),
    });
    assert.equal(rateLimitedDespiteFakeLeftXff.status, 429, 'Spoofed leftmost X-Forwarded-For must not bypass IP rate limiting');

    // Legitimate owner from clean IP registers with printed arsetup_... token
    const ownerReg = await req(v1Base, '/auth/register', {
      method: 'POST',
      body: { username: 'owner', password: 'OwnerStrongPassword!1', setup_token: printedSetupToken },
    });
    assert.equal(ownerReg.status, 201);

    const roDb = new DatabaseSync(dbPath);
    const setupHashAfterInit = roDb.prepare("SELECT value FROM server_meta WHERE key = 'owner_setup_token_hash'").get();
    roDb.close();
    assert.equal(setupHashAfterInit, undefined, 'Bootstrap setup token hash must be erased once owner registers');

    // 2. Password reset brute-force auto-burn after 5 failed token guesses
    const armOut = JSON.parse(spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'arm-reset',
      '--minutes', '10',
      '--db', dbPath,
    ], { encoding: 'utf8' }).stdout.trim());
    assert.ok(armOut.reset_token.startsWith('arrst_'));

    for (let attempt = 1; attempt <= 5; attempt++) {
      const pageHtml = await (await fetch(`${originUrl}/console`)).text();
      assert.match(pageHtml, /重设主账号密码/);
      const csrf = /name="csrf_token"\s+value="([^"]+)"/.exec(pageHtml)?.[1];
      const badRes = await fetch(`${originUrl}/console/auth`, {
        method: 'POST',
        headers: {
          'content-type': 'application/x-www-form-urlencoded',
          'x-forwarded-for': `203.0.113.${100 + attempt}`,
        },
        body: new URLSearchParams({
          csrf_token: csrf,
          auth_action: 'reset',
          reset_token: `wrong_guess_${attempt}`,
          username: 'owner',
          password: 'AttemptPassword!123',
          password_confirm: 'AttemptPassword!123',
        }).toString(),
        redirect: 'manual',
      });
      assert.equal(badRes.status, 403);
    }
    const burnedPageHtml = await (await fetch(`${originUrl}/console`)).text();
    assert.doesNotMatch(burnedPageHtml, /重设主账号密码/, 'Reset token must auto-burn after 5 failed attempts');

    // 3. OAuth 2.1 scope privilege escalation & protocol compliance regressions
    // Register a public client AND a confidential client_secret_basic client
    const pubClient = await (await fetch(`${originUrl}/oauth/register`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        client_name: 'ReadOnly Reader Agent',
        redirect_uris: ['http://127.0.0.1:51234/cb'],
        token_endpoint_auth_method: 'none',
      }),
    })).json();

    const confClient = await (await fetch(`${originUrl}/oauth/register`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        client_name: 'Confidential Sync Agent',
        redirect_uris: ['https://agent.example.com/oauth/cb'],
        token_endpoint_auth_method: 'client_secret_basic',
      }),
    })).json();
    assert.ok(confClient.client_secret && confClient.client_secret.startsWith('ar_sec_'));

    const verifier = randomBytes(32).toString('base64url');
    const challenge = createHash('sha256').update(verifier).digest('base64url');
    const cbUri = 'http://127.0.0.1:51234/cb';

    // 3a. Unknown scope (`scope=admin`) and empty scope (`scope=`) must redirect with error=invalid_scope (never fallback to read+ingest!)
    for (const badScope of ['admin', 'unknown_perm', '   ']) {
      const badScopeRes = await fetch(`${originUrl}/oauth/authorize?` + new URLSearchParams({
        response_type: 'code',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        scope: badScope,
        state: 'st_bad',
      }).toString(), { redirect: 'manual' });
      assert.equal(badScopeRes.status, 302);
      const errUrl = new URL(badScopeRes.headers.get('location') || '');
      assert.equal(errUrl.searchParams.get('error'), 'invalid_scope');
    }

    // Obtain web session cookie by logging in on /console
    const consoleLoginHtml = await (await fetch(`${originUrl}/console`)).text();
    const consoleLoginCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(consoleLoginHtml)?.[1];
    const consoleLoginRes = await fetch(`${originUrl}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        csrf_token: consoleLoginCsrf,
        auth_action: 'login',
        username: 'owner',
        password: 'OwnerStrongPassword!1',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(consoleLoginRes.status, 302);
    const webCookie = (consoleLoginRes.headers.get('set-cookie') || '').split(';')[0];

    // 3b. Client requests ONLY `scope=read`: consent page must NOT show `ingest` checkbox
    const narrowGet = await fetch(`${originUrl}/oauth/authorize?` + new URLSearchParams({
      response_type: 'code',
      client_id: pubClient.client_id,
      redirect_uri: cbUri,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      scope: 'read',
      state: 'st_narrow',
    }).toString(), { headers: { cookie: webCookie } });
    assert.equal(narrowGet.status, 200);
    const narrowHtml = await narrowGet.text();
    assert.match(narrowHtml, /name="approved_scope"\s+value="read"/);
    assert.doesNotMatch(narrowHtml, /name="approved_scope"\s+value="ingest"/, 'Consent UI must not offer unrequested ingest scope');
    const narrowCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(narrowHtml)?.[1];
    const narrowSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(narrowHtml)?.[1];

    // 3c. Unchecking ALL checkboxes (`decision=approve` with zero `approved_scope`) MUST fail with 400 (NEVER grant read+ingest!)
    const emptyApproveRes = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: narrowCsrf,
        decision: 'approve',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        response_type: 'code',
        state: 'st_narrow',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read',
        auth_req_sig: narrowSig,
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(emptyApproveRes.status, 400, 'Approving with zero checked scopes must return 400, never issue a code');

    // 3d. Tampering POST to approve `ingest` when client only requested `read` MUST fail with 400!
    const escalatedApproveRes = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: narrowCsrf,
        decision: 'approve',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        response_type: 'code',
        state: 'st_narrow',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read',
        auth_req_sig: narrowSig,
        approved_scope: 'ingest',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(escalatedApproveRes.status, 400, 'Approving scope outside requested_scope must be rejected');

    // 3e. Tampering `requested_scope` without valid HMAC `auth_req_sig` MUST fail with 403!
    const forgedReqScopeRes = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: narrowCsrf,
        decision: 'approve',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        response_type: 'code',
        state: 'st_narrow',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read ingest',
        auth_req_sig: narrowSig,
        approved_scope: 'ingest',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(forgedReqScopeRes.status, 403, 'Forged requested_scope must fail HMAC verification');

    // 3f. Client requests `read ingest`, user unchecks `ingest` and approves ONLY `read` -> token is strictly read-only!
    const fullGetHtml = await (await fetch(`${originUrl}/oauth/authorize?` + new URLSearchParams({
      response_type: 'code',
      client_id: confClient.client_id,
      redirect_uri: 'https://agent.example.com/oauth/cb',
      code_challenge: challenge,
      code_challenge_method: 'S256',
      scope: 'read ingest',
      state: 'st_conf',
    }).toString(), { headers: { cookie: webCookie } })).text();
    const confCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(fullGetHtml)?.[1];
    const confSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(fullGetHtml)?.[1];

    const partialApproveRes = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: confCsrf,
        decision: 'approve',
        client_id: confClient.client_id,
        redirect_uri: 'https://agent.example.com/oauth/cb',
        response_type: 'code',
        state: 'st_conf',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read ingest',
        auth_req_sig: confSig,
        approved_scope: 'read',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(partialApproveRes.status, 302);
    const confCode = new URL(partialApproveRes.headers.get('location') || '').searchParams.get('code');
    assert.ok(confCode);

    const basicHeader = 'Basic ' + Buffer.from(`${encodeURIComponent(confClient.client_id)}:${encodeURIComponent(confClient.client_secret)}`).toString('base64');

    // Missing confidential client secret -> 401 with WWW-Authenticate: Basic (and MUST NOT burn single-use code!)
    const unauthExchange = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: confClient.client_id,
        redirect_uri: 'https://agent.example.com/oauth/cb',
        code: confCode,
        code_verifier: verifier,
      }).toString(),
    });
    assert.equal(unauthExchange.status, 401);
    assert.match(unauthExchange.headers.get('www-authenticate') || '', /^Basic /);

    // Missing redirect_uri on token exchange -> 400 invalid_request (MUST NOT burn code!)
    const noRedirExchange = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', authorization: basicHeader },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        code: confCode,
        code_verifier: verifier,
      }).toString(),
    });
    assert.equal(noRedirExchange.status, 400);

    // Valid confidential exchange -> granted scope is strictly 'read' (not 'read ingest'!)
    const validConfExchange = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', authorization: basicHeader },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        redirect_uri: 'https://agent.example.com/oauth/cb',
        code: confCode,
        code_verifier: verifier,
      }).toString(),
    });
    assert.equal(validConfExchange.status, 200);
    const confTokens = await validConfExchange.json();
    assert.equal(confTokens.scope, 'read');

    const whoConf = await req(v1Base, '/whoami', { token: confTokens.access_token });
    assert.deepEqual(whoConf.data.scopes, ['read']);
    const deniedWrite = await req(v1Base, '/articles', {
      method: 'POST',
      token: confTokens.access_token,
      body: { title: 'Should Fail' },
    });
    assert.equal(deniedWrite.status, 403, 'User-narrowed read-only OAuth token must be forbidden from ingest');

    // Refresh token scope escalation attempt (`scope=read ingest` on `read` refresh_token) -> 400 invalid_scope without burning refresh token!
    const escalatedRefresh = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', authorization: basicHeader },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        refresh_token: confTokens.refresh_token,
        scope: 'read ingest',
      }).toString(),
    });
    assert.equal(escalatedRefresh.status, 400);
    assert.equal((await escalatedRefresh.json()).error, 'invalid_scope');

    // Unauthenticated /oauth/revoke on confidential client's token -> 401 invalid_client
    const unauthRevoke = await fetch(`${originUrl}/oauth/revoke`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ token: confTokens.refresh_token }).toString(),
    });
    assert.equal(unauthRevoke.status, 401);

    // Legitimate refresh still succeeds because neither invalid_scope nor unauthenticated revoke burned it
    const okRefresh = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', authorization: basicHeader },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        refresh_token: confTokens.refresh_token,
      }).toString(),
    });
    assert.equal(okRefresh.status, 200);
    const rotatedConf = await okRefresh.json();
    assert.equal(rotatedConf.scope, 'read');

    // 4. RFC 8707 OAuth `resource` indicator validation & audience enforcement
    for (const invalidRes of [
      'https://evil.example/mcp',
      `${originUrl}/mcp#frag`,
      `${originUrl}/mcp?foo=bar`,
      `${originUrl}/console`,
      'javascript:alert(1)',
    ]) {
      const badResAuth = await fetch(`${originUrl}/oauth/authorize?` + new URLSearchParams({
        response_type: 'code',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        scope: 'read',
        resource: invalidRes,
        state: 'st_res_bad',
      }).toString(), { redirect: 'manual' });
      assert.equal(badResAuth.status, 302);
      assert.equal(new URL(badResAuth.headers.get('location') || '').searchParams.get('error'), 'invalid_target');
    }

    // Authorize with explicit `resource=${originUrl}/mcp`
    const mcpResGetHtml = await (await fetch(`${originUrl}/oauth/authorize?` + new URLSearchParams({
      response_type: 'code',
      client_id: pubClient.client_id,
      redirect_uri: cbUri,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      scope: 'read',
      resource: `${originUrl}/mcp/`,
      state: 'st_res_ok',
    }).toString(), { headers: { cookie: webCookie } })).text();
    const mcpResCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(mcpResGetHtml)?.[1];
    const mcpResSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(mcpResGetHtml)?.[1];

    const mcpResApprove = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: mcpResCsrf,
        decision: 'approve',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        response_type: 'code',
        state: 'st_res_ok',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read',
        resource: `${originUrl}/mcp`,
        auth_req_sig: mcpResSig,
        approved_scope: 'read',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(mcpResApprove.status, 302);
    const mcpBoundCode = new URL(mcpResApprove.headers.get('location') || '').searchParams.get('code');
    assert.ok(mcpBoundCode);

    // Mismatched `resource=${originUrl}/v1` at /oauth/token MUST fail with 400 invalid_target without burning code!
    const mismatchResToken = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        code: mcpBoundCode,
        code_verifier: verifier,
        resource: `${originUrl}/v1`,
      }).toString(),
    });
    assert.equal(mismatchResToken.status, 400);
    assert.equal((await mismatchResToken.json()).error, 'invalid_target');

    // Matching `resource=${originUrl}/mcp` succeeds and binds token strictly to /mcp audience
    const okResToken = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        code: mcpBoundCode,
        code_verifier: verifier,
        resource: `${originUrl}/mcp`,
      }).toString(),
    });
    assert.equal(okResToken.status, 200);
    const mcpScopedTokens = await okResToken.json();

    const mcpInitOk = await fetch(`${originUrl}/mcp`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: `Bearer ${mcpScopedTokens.access_token}`,
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'ping', params: {} }),
    });
    assert.equal(mcpInitOk.status, 200, 'Token bound to /mcp resource must succeed on /mcp');

    const replayOnRest = await req(v1Base, '/articles', { token: mcpScopedTokens.access_token });
    assert.equal(replayOnRest.status, 403, 'Token bound to /mcp resource MUST be rejected when replayed on /v1 REST endpoints');

    // Refreshing with mismatched resource fails with invalid_target without burning refresh_token
    const badRefreshRes = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        client_id: pubClient.client_id,
        refresh_token: mcpScopedTokens.refresh_token,
        resource: `${originUrl}/v1`,
      }).toString(),
    });
    assert.equal(badRefreshRes.status, 400);
    assert.equal((await badRefreshRes.json()).error, 'invalid_target');

    // 5. Password reset revokes ALL OAuth Access Tokens, Refresh Tokens, unconsumed Auth Codes, Web/App Sessions,
    //    AND manual static API tokens by default (plus explicit `--keep-manual-tokens` host policy)
    const appLoginBeforeReset = await req(v1Base, '/auth/login', {
      method: 'POST',
      body: { username: 'owner', password: 'OwnerStrongPassword!1', device_name: 'iPhone Before Reset' },
    });
    assert.equal(appLoginBeforeReset.status, 200);
    const preResetAppToken = appLoginBeforeReset.data.token;

    // Issue an unconsumed authorization code right before reset
    const preResetUnconsumedApprove = await fetch(`${originUrl}/oauth/authorize`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', cookie: webCookie },
      body: new URLSearchParams({
        csrf_token: mcpResCsrf,
        decision: 'approve',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        response_type: 'code',
        state: 'st_res_ok',
        code_challenge: challenge,
        code_challenge_method: 'S256',
        requested_scope: 'read',
        resource: `${originUrl}/mcp`,
        auth_req_sig: mcpResSig,
        approved_scope: 'read',
      }).toString(),
      redirect: 'manual',
    });
    const unconsumedCode = new URL(preResetUnconsumedApprove.headers.get('location') || '').searchParams.get('code');
    assert.ok(unconsumedCode);

    // Mint a manual static API key via CLI
    const manualKey1 = JSON.parse(spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'create',
      '--label', 'cli-static-1',
      '--scopes', 'read,ingest',
      '--json', '1',
      '--db', dbPath,
    ], { encoding: 'utf8' }).stdout.trim()).token;
    assert.equal((await req(v1Base, '/whoami', { token: manualKey1 })).status, 200);

    // Execute default password reset (manual_token_policy = 'revoke')
    const armFull = JSON.parse(spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'arm-reset',
      '--minutes', '10',
      '--db', dbPath,
    ], { encoding: 'utf8' }).stdout.trim());
    assert.equal(armFull.manual_token_policy, 'revoke');

    const resetPage1 = await (await fetch(`${originUrl}/console`)).text();
    const resetCsrf1 = /name="csrf_token"\s+value="([^"]+)"/.exec(resetPage1)?.[1];
    const execReset1 = await fetch(`${originUrl}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        csrf_token: resetCsrf1,
        auth_action: 'reset',
        reset_token: armFull.reset_token,
        username: 'owner',
        password: 'NewOwnerPassword!2',
        password_confirm: 'NewOwnerPassword!2',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(execReset1.status, 302);

    // Verify ALL previous credentials (app_session, oauth access, oauth refresh, unconsumed oauth code, web cookie, AND manual key) are revoked!
    assert.equal((await req(v1Base, '/whoami', { token: preResetAppToken })).status, 401, 'Old app_session must be revoked');
    assert.equal((await req(v1Base, '/whoami', { token: rotatedConf.access_token })).status, 401, 'OAuth access_token must be revoked on password reset');
    assert.equal((await req(v1Base, '/whoami', { token: manualKey1 })).status, 401, 'Manual API token must be revoked by default on password reset');
    const oldWebCheck = await (await fetch(`${originUrl}/console`, { headers: { cookie: webCookie } })).text();
    assert.match(oldWebCheck, /登录 Any Read/, 'Old web session cookie must be invalidated');

    const revokedRefreshAttempt = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', authorization: basicHeader },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        refresh_token: rotatedConf.refresh_token,
      }).toString(),
    });
    assert.equal(revokedRefreshAttempt.status, 400, 'OAuth refresh_token must be revoked on password reset');

    const revokedCodeAttempt = await fetch(`${originUrl}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: pubClient.client_id,
        redirect_uri: cbUri,
        code: unconsumedCode,
        code_verifier: verifier,
        resource: `${originUrl}/mcp`,
      }).toString(),
    });
    assert.equal(revokedCodeAttempt.status, 400, 'Unconsumed OAuth authorization code must be purged on password reset');

    // Verify explicit `--keep-manual-tokens` policy preserves manual CLI keys while still revoking OAuth & sessions
    const manualKey2 = JSON.parse(spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'create',
      '--label', 'cli-static-keep',
      '--scopes', 'read',
      '--json', '1',
      '--db', dbPath,
    ], { encoding: 'utf8' }).stdout.trim()).token;
    const appLogin2 = await req(v1Base, '/auth/login', {
      method: 'POST',
      body: { username: 'owner', password: 'NewOwnerPassword!2', device_name: 'iPad Pro' },
    });
    assert.equal(appLogin2.status, 200);

    const armKeep = JSON.parse(spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'arm-reset',
      '--minutes', '10',
      '--keep-manual-tokens',
      '--db', dbPath,
    ], { encoding: 'utf8' }).stdout.trim());
    assert.equal(armKeep.manual_token_policy, 'keep');

    const resetPage2 = await (await fetch(`${originUrl}/console`)).text();
    const resetCsrf2 = /name="csrf_token"\s+value="([^"]+)"/.exec(resetPage2)?.[1];
    const execReset2 = await fetch(`${originUrl}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        csrf_token: resetCsrf2,
        auth_action: 'reset',
        reset_token: armKeep.reset_token,
        username: 'owner',
        password: 'NewOwnerPassword!3',
        password_confirm: 'NewOwnerPassword!3',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(execReset2.status, 302);
    assert.equal((await req(v1Base, '/whoami', { token: appLogin2.data.token })).status, 401);
    assert.equal((await req(v1Base, '/whoami', { token: manualKey2 })).status, 200, '--keep-manual-tokens must preserve manual_agent keys');

    // 6. FFmpeg input container restriction: reject HLS #EXTM3U & ffconcat playlists disguised as media streams
    const appLogin3 = await req(v1Base, '/auth/login', {
      method: 'POST',
      body: { username: 'owner', password: 'NewOwnerPassword!3', device_name: 'Owner Test' },
    });
    const activeOwnerToken = appLogin3.data.token;
    await req(v1Base, '/speech/config', {
      method: 'PUT',
      token: activeOwnerToken,
      body: {
        groq_enabled: true,
        groq_api_key: 'gsk_dummy_key_for_format_rejection_check',
        groq_model: 'whisper-large-v3-turbo',
        deepgram_enabled: false,
        default_voice_id: 'aura-2-thalia-en',
        alignment_priority: 'groq_first',
      },
    });
    for (const evilPayload of [
      Buffer.from('#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1.0,\nfile:///etc/passwd\n', 'utf8'),
      Buffer.from("ffconcat version 1.0\nfile '/etc/hostname'\n", 'utf8'),
    ]) {
      const evilRes = await req(v1Base, '/media/transcribe', {
        method: 'POST',
        token: activeOwnerToken,
        body: { media_base64: evilPayload.toString('base64') },
      });
      assert.equal(evilRes.status, 422, 'Disguised HLS/ffconcat playlist must be rejected with 422 before FFmpeg demuxing');
    }
  } finally {
    child.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('trusted proxy CIDR matching: READ_TRUSTED_PROXIES blocks untrusted socket peers and accepts CIDR subnets', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-proxy-cidr-'));
  const portUntrusted = 21100 + Math.floor(Math.random() * 150);
  const portTrusted = portUntrusted + 160;

  const srvUntrusted = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(portUntrusted),
    READ_DB: join(workDir, 'u.sqlite'),
    READ_SEED_DEMO: '0',
    READ_TRUST_PROXY: '1',
    READ_TRUSTED_PROXIES: '10.250.0.0/16',
    READ_SETUP_TOKEN: 'proxy_test_setup_tok',
  });
  const srvTrusted = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(portTrusted),
    READ_DB: join(workDir, 't.sqlite'),
    READ_SEED_DEMO: '0',
    READ_TRUST_PROXY: '1',
    READ_TRUSTED_PROXIES: '127.0.0.0/8,::1/128',
    READ_SETUP_TOKEN: 'proxy_test_setup_tok',
  });

  try {
    const spoofHeaders = {
      'x-forwarded-proto': 'https',
      'x-forwarded-host': 'proxied.example.com',
    };
    const untrustedMeta = await (await fetch(`http://127.0.0.1:${portUntrusted}/.well-known/oauth-authorization-server`, {
      headers: spoofHeaders,
    })).json();
    assert.equal(untrustedMeta.issuer, `http://127.0.0.1:${portUntrusted}`, 'Untrusted peer outside READ_TRUSTED_PROXIES CIDR must have X-Forwarded-* ignored');

    const trustedMeta = await (await fetch(`http://127.0.0.1:${portTrusted}/.well-known/oauth-authorization-server`, {
      headers: spoofHeaders,
    })).json();
    assert.equal(trustedMeta.issuer, 'https://proxied.example.com', 'Peer matching READ_TRUSTED_PROXIES CIDR 127.0.0.0/8 must honor X-Forwarded-*');
  } finally {
    srvUntrusted.kill('SIGTERM');
    srvTrusted.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('pre-open-source security regressions: compressed IPv6 /64 rate-limit bucket, POST /v1/auth/password session-kind & brute-force guard, and token-cli OAuth refresh cascade', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-sec-regressions-'));
  const port = 21450 + Math.floor(Math.random() * 200);
  const dbPath = join(workDir, 'sec.sqlite');
  const setupTok = 'sec_regression_setup_tok_12345';

  const srv = await startServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: dbPath,
    READ_SEED_DEMO: '0',
    READ_TRUST_PROXY: '1',
    READ_TRUSTED_PROXIES: '127.0.0.0/8,::1/128',
    READ_SETUP_TOKEN: setupTok,
  });

  const origin = `http://127.0.0.1:${port}`;
  const v1Base = `${origin}/v1`;

  try {
    // Register owner account from clean IPv4
    const reg = await req(v1Base, '/auth/register', {
      method: 'POST',
      headers: { 'x-forwarded-for': '198.51.100.10' },
      body: {
        username: 'secowner',
        password: 'InitialStrongPassword!8',
        setup_token: setupTok,
        device_name: 'iPhone Audit',
      },
    });
    assert.equal(reg.status, 201);
    const appSessionToken = reg.data.token;

    // 1. Compressed IPv6 addresses within the same /64 MUST share one rate-limit bucket (no :: host-bit rotation bypass)
    for (let i = 1; i <= 15; i++) {
      const hostHex = i.toString(16);
      const variantIp = i % 2 === 0
        ? `2001:db8::${hostHex}`
        : `2001:0db8:0000:0000:0000:0000:0000:${hostHex}`;
      const badLogin = await req(v1Base, '/auth/login', {
        method: 'POST',
        headers: { 'x-forwarded-for': variantIp },
        body: { username: 'secowner', password: `WrongPass_${i}` },
      });
      assert.equal(badLogin.status, 401, `Expected 401 on attempt ${i}`);
    }
    const blocked16th = await req(v1Base, '/auth/login', {
      method: 'POST',
      headers: { 'x-forwarded-for': '2001:db8::9999' },
      body: { username: 'secowner', password: 'InitialStrongPassword!8' },
    });
    assert.equal(blocked16th.status, 429, '16th login from rotated compressed IPv6 host in same /64 MUST hit 429!');

    // Distinct /64 subnet must remain unaffected
    const otherSubnetOk = await req(v1Base, '/auth/login', {
      method: 'POST',
      headers: { 'x-forwarded-for': '2001:db8:0:1::1' },
      body: { username: 'secowner', password: 'InitialStrongPassword!8' },
    });
    assert.equal(otherSubnetOk.status, 200);

    // 2. POST /v1/auth/password MUST reject non-app_session tokens (even admin manual keys or user-bound oauth_agent tokens)
    const cliKeyProc = spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'create',
      '--label', 'StaticAdminAgent',
      '--scopes', 'read,ingest,admin',
      '--json', '1',
      '--db', dbPath,
    ], { encoding: 'utf8' });
    assert.equal(cliKeyProc.status, 0);
    const manualAdminToken = JSON.parse(cliKeyProc.stdout.trim()).token;

    const manualPwAttempt = await req(v1Base, '/auth/password', {
      method: 'POST',
      token: manualAdminToken,
      headers: { 'x-forwarded-for': '198.51.100.25' },
      body: { old_password: 'InitialStrongPassword!8', new_password: 'HijackedByStaticKey!9' },
    });
    assert.equal(manualPwAttempt.status, 403, 'Static manual_agent token must never be allowed to change owner password');

    // Issue an OAuth 2.1 access + refresh token pair bound to secowner (`user_id` populated, `kind = oauth_agent`)
    const dcrRes = await fetch(`${origin}/oauth/register`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-forwarded-for': '198.51.100.30' },
      body: JSON.stringify({
        client_name: 'Regression Agent',
        redirect_uris: ['http://127.0.0.1:43999/cb'],
        token_endpoint_auth_method: 'none',
      }),
    });
    assert.equal(dcrRes.status, 201);
    const oauthClient = await dcrRes.json();

    // Web login to authorize OAuth code
    const loginPageHtml = await (await fetch(`${origin}/console`, { headers: { 'x-forwarded-for': '198.51.100.30' } })).text();
    const loginCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(loginPageHtml)?.[1];
    const webLoginRes = await fetch(`${origin}/console/auth`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '198.51.100.30' },
      body: new URLSearchParams({
        csrf_token: loginCsrf,
        auth_action: 'login',
        username: 'secowner',
        password: 'InitialStrongPassword!8',
      }).toString(),
      redirect: 'manual',
    });
    assert.equal(webLoginRes.status, 302);
    const webCookie = (webLoginRes.headers.get('set-cookie') || '').split(';')[0];

    const verifier = 'regression_pkce_verifier_0123456789abcdef0123456789abcdef';
    const challenge = createHash('sha256').update(verifier).digest('base64url');
    const targetResource = `${origin}/v1`;
    const authUrl = `${origin}/oauth/authorize?` + new URLSearchParams({
      response_type: 'code',
      client_id: oauthClient.client_id,
      redirect_uri: 'http://127.0.0.1:43999/cb',
      code_challenge: challenge,
      code_challenge_method: 'S256',
      scope: 'read ingest',
      state: 'st_reg',
      resource: targetResource,
    }).toString();
    const consentHtml = await (await fetch(authUrl, { headers: { cookie: webCookie, 'x-forwarded-for': '198.51.100.30' } })).text();
    const consentCsrf = /name="csrf_token"\s+value="([^"]+)"/.exec(consentHtml)?.[1];
    const consentAuthSig = /name="auth_req_sig"\s+value="([^"]+)"/.exec(consentHtml)?.[1];
    assert.ok(consentCsrf && consentAuthSig);
    const approveForm = new URLSearchParams({
      csrf_token: consentCsrf,
      decision: 'approve',
      client_id: oauthClient.client_id,
      redirect_uri: 'http://127.0.0.1:43999/cb',
      response_type: 'code',
      code_challenge: challenge,
      code_challenge_method: 'S256',
      requested_scope: 'read ingest',
      auth_req_sig: consentAuthSig,
      state: 'st_reg',
      resource: targetResource,
      submitted_by: 'reg-agent',
    });
    approveForm.append('approved_scope', 'read');
    approveForm.append('approved_scope', 'ingest');
    const approveRes = await fetch(`${origin}/oauth/authorize`, {
      method: 'POST',
      headers: {
        'content-type': 'application/x-www-form-urlencoded',
        cookie: webCookie,
        'x-forwarded-for': '198.51.100.30',
      },
      body: approveForm.toString(),
      redirect: 'manual',
    });
    assert.equal(approveRes.status, 302);
    const authCode = new URL(approveRes.headers.get('location')).searchParams.get('code');
    assert.ok(authCode);

    const tokExchange = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '198.51.100.30' },
      body: new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: oauthClient.client_id,
        code: authCode,
        redirect_uri: 'http://127.0.0.1:43999/cb',
        code_verifier: verifier,
        resource: targetResource,
      }).toString(),
    });
    assert.equal(tokExchange.status, 200);
    const oauthTokens = await tokExchange.json();

    // Even though oauth_agent has user_id populated, POST /v1/auth/password MUST reject it with 403!
    const oauthPwAttempt = await req(v1Base, '/auth/password', {
      method: 'POST',
      token: oauthTokens.access_token,
      headers: { 'x-forwarded-for': '198.51.100.30' },
      body: { old_password: 'InitialStrongPassword!8', new_password: 'HijackedByOAuthAgent!9' },
    });
    assert.equal(oauthPwAttempt.status, 403, 'oauth_agent token must be blocked from POST /v1/auth/password');
    assert.equal(oauthPwAttempt.data.error, '仅账号登录会话支持修改密码');

    // Rate-limit brute-force wrong old_password on POST /v1/auth/password
    for (let i = 1; i <= 15; i++) {
      const badOld = await req(v1Base, '/auth/password', {
        method: 'POST',
        token: appSessionToken,
        headers: { 'x-forwarded-for': '198.51.100.88' },
        body: { old_password: `WrongOld_${i}`, new_password: 'ValidNewPassword!9' },
      });
      assert.equal(badOld.status, 401);
    }
    const throttledPw = await req(v1Base, '/auth/password', {
      method: 'POST',
      token: appSessionToken,
      headers: { 'x-forwarded-for': '198.51.100.88' },
      body: { old_password: 'InitialStrongPassword!8', new_password: 'ValidNewPassword!9' },
    });
    assert.equal(throttledPw.status, 429, 'POST /v1/auth/password must rate-limit repeated wrong old_password guesses');

    // 3. token-cli.mjs revoke MUST cascade to oauth_refresh_tokens so revoked OAuth agents cannot mint new access tokens
    const whoOAuth = await req(v1Base, '/whoami', { token: oauthTokens.access_token });
    assert.equal(whoOAuth.status, 200);
    const oauthAccessId = whoOAuth.data.token_id;
    assert.ok(oauthAccessId);

    const cliRevokeProc = spawnSync(process.execPath, [
      join(__dirname, 'token-cli.mjs'),
      'revoke',
      '--id', oauthAccessId,
      '--db', dbPath,
    ], { encoding: 'utf8' });
    assert.equal(cliRevokeProc.status, 0);
    const cliRevokeOut = JSON.parse(cliRevokeProc.stdout.trim());
    assert.equal(cliRevokeOut.ok, true);
    assert.equal(cliRevokeOut.refresh_tokens_revoked, 1, 'token-cli revoke must cascade to oauth_refresh_tokens');

    const refreshAfterCliRevoke = await fetch(`${origin}/oauth/token`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': '198.51.100.30' },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        client_id: oauthClient.client_id,
        refresh_token: oauthTokens.refresh_token,
      }).toString(),
    });
    assert.equal(refreshAfterCliRevoke.status, 400, 'Refresh token must be rejected after token-cli revoke');
  } finally {
    srv.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});
