import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { detectMediaBinaries } from '../server/speech-pipeline.mjs';

const __dirname = resolve(fileURLToPath(new URL('.', import.meta.url)));
const rootDir = resolve(__dirname, '..');

function startApiServer(env) {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(process.execPath, [join(rootDir, 'server', 'server.mjs')], {
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stderr = '';
    child.stderr.on('data', d => { stderr += d.toString(); });
    child.stdout.on('data', d => {
      if (d.toString().includes('listening on')) resolvePromise(child);
    });
    child.on('exit', code => reject(new Error(`API server exited ${code}: ${stderr}`)));
  });
}

class McpTestClient {
  constructor(env) {
    this.proc = spawn(process.execPath, [join(__dirname, 'server.mjs')], {
      env: { ...process.env, ...env },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    this.nextId = 1;
    this.pending = new Map();
    this.buf = '';
    this.proc.stdout.setEncoding('utf8');
    this.proc.stdout.on('data', chunk => {
      this.buf += chunk;
      let idx;
      while ((idx = this.buf.indexOf('\n')) >= 0) {
        const line = this.buf.slice(0, idx).trim();
        this.buf = this.buf.slice(idx + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        const resolver = this.pending.get(msg.id);
        if (resolver) {
          this.pending.delete(msg.id);
          resolver(msg);
        }
      }
    });
  }

  call(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolvePromise, reject) => {
      const timer = setTimeout(() => reject(new Error(`MCP timeout for ${method}`)), 5000);
      this.pending.set(id, msg => {
        clearTimeout(timer);
        resolvePromise(msg);
      });
      this.proc.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });
  }

  close() {
    this.proc.kill('SIGTERM');
  }
}

test('anyread-mcp stdio protocol: handshake, access check, validation, upload & query', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-mcp-test-'));
  const port = 19720 + Math.floor(Math.random() * 500);
  const apiUrl = `http://127.0.0.1:${port}/read/v1`;
  const token = 'ar_mcp_test_token_1234567890abcdef';

  const mockGroq = http.createServer((req, res) => {
    req.resume();
    req.on('end', () => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(
        JSON.stringify({
          text: 'Stop translating every single sentence in your head word by word. Instead, narrate what you are doing right now, and it will pay off fast.',
          duration: 3.6,
          words: [
            { word: 'Stop', start: 0.08, end: 0.3 },
            { word: 'translating', start: 0.31, end: 0.72 },
            { word: 'word.', start: 1.5, end: 1.8 },
            { word: 'Instead,', start: 1.9, end: 2.2 },
            { word: 'fast.', start: 3.2, end: 3.55 },
          ],
        }),
      );
    });
  });
  await new Promise(r => mockGroq.listen(0, '127.0.0.1', r));
  const mockGroqUrl = `http://127.0.0.1:${mockGroq.address().port}/transcriptions`;

  const apiProc = await startApiServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'mcp.sqlite'),
    READ_SEED_DEMO: '0',
    READ_BOOTSTRAP_TOKENS: `claude-mcp|ingest,read|claude|${token}`,
    READ_GROQ_API_KEY: 'test_stdio_groq_dummy_val',
    READ_GROQ_ENDPOINT: mockGroqUrl,
  });

  const mcp = new McpTestClient({
    ANYREAD_API_URL: apiUrl,
    ANYREAD_ACCESS_TOKEN: token,
    ANYREAD_SUBMITTED_BY: 'claude',
  });

  try {
    // 1. Initialize
    const init = await mcp.call('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'test', version: '1.0' } });
    assert.equal(init.result.serverInfo.name, 'anyread-mcp');

    // 2. Tools list (verify optional audio_url exposed in strict inputSchema)
    const tools = await mcp.call('tools/list');
    const names = tools.result.tools.map(t => t.name);
    assert.ok(names.includes('anyread_check_access'));
    assert.ok(names.includes('anyread_get_upload_spec'));
    assert.ok(names.includes('anyread_upload_article'));
    assert.ok(names.includes('anyread_list_articles'));
    assert.ok(names.includes('anyread_get_article'));
    assert.ok(names.includes('anyread_transcribe_media'));
    assert.ok(names.includes('anyread_attach_article_audio'));
    assert.ok(names.includes('anyread_synthesize_article_audio'));
    assert.ok(names.includes('anyread_get_audio_job'));
    const synthTool = tools.result.tools.find(t => t.name === 'anyread_synthesize_article_audio');
    assert.equal(synthTool.inputSchema.properties.wait_sec?.type, 'number');
    const uploadTool = tools.result.tools.find(t => t.name === 'anyread_upload_article');
    assert.equal(uploadTool.inputSchema.additionalProperties, false);
    assert.equal(uploadTool.inputSchema.properties.audio_url?.type, 'string');
    assert.equal(uploadTool.inputSchema.required.includes('audio_url'), false);

    // 3. Check access
    const access = await mcp.call('tools/call', { name: 'anyread_check_access', arguments: {} });
    assert.ok(!access.result.isError);
    const accessData = JSON.parse(access.result.content[0].text);
    assert.equal(accessData.connected, true);
    assert.equal(accessData.token_label, 'claude-mcp');
    assert.equal(accessData.default_submitted_by, 'claude');

    // 4. Reject incomplete payload before network call
    const bad = await mcp.call('tools/call', {
      name: 'anyread_upload_article',
      arguments: { title: 'Incomplete Only' },
    });
    assert.equal(bad.result.isError, true);
    assert.match(bad.result.content[0].text, /source_platform/);
    assert.match(bad.result.content[0].text, /published_at/);

    // 5. Upload full structured Douyin transcript
    const uploaded = await mcp.call('tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'douyin:mcp-999',
        title: 'How to Think in English Every Day',
        title_zh: '如何每天用英语思考',
        source_platform: 'douyin',
        source_author: 'EnglishWithSam',
        source_url: 'https://videos.example.com/video/744999',
        published_at: '2026-11-27',
        submitted_by: 'claude',
        summary: '3 个简单技巧帮你在日常碎片时间建立英语思维。',
        cefr_level: 'B1',
        tags: ['douyin', 'thinking-in-english'],
        paragraphs: [
          {
            zh: '别再把每句话先在脑子里逐字翻译成中文了。',
            sentences: [
              {
                text: 'Stop translating every single sentence in your head word by word.',
                zh: '别再在脑子里逐字翻译每一句话了。',
                phrases: [{ text: 'word by word', zh: '逐字地' }],
              },
              {
                text: 'Instead, narrate what you are doing right now, and it will pay off fast.',
                zh: '相反，试着用英语旁白你此刻正在做的事，这会很快见效。',
                phrases: [{ text: 'pay off', zh: '见效；得到回报' }],
              },
            ],
          },
        ],
      },
    });
    assert.ok(!uploaded.result.isError);
    const upData = JSON.parse(uploaded.result.content[0].text);
    assert.equal(upData.ok, true);
    assert.equal(upData.action, 'created');
    assert.equal(upData.sentence_count, 2);

    // 6. List and verify uploaded article
    const listed = await mcp.call('tools/call', {
      name: 'anyread_list_articles',
      arguments: { platform: 'douyin', submitted_by: 'claude' },
    });
    const listData = JSON.parse(listed.result.content[0].text);
    assert.equal(listData.total, 1);
    assert.equal(listData.articles[0].id, upData.article_id);

    // 7. Upload podcast with permanent audio_url + duration_sec, then idempotent re-upload without audio_url preserves track
    const podUp = await mcp.call('tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'podcast:stdio-ep-7',
        title: 'Building Calm Software',
        source_platform: 'podcast',
        source_author: 'CalmCast',
        published_at: '2026-11-29',
        submitted_by: 'claude',
        audio_url: 'https://cdn.example.com/podcast/stdio-ep-7.mp3',
        duration_sec: 1520,
        raw_text: 'Calm software respects human attention. Good defaults eliminate configuration fatigue.',
      },
    });
    assert.ok(!podUp.result.isError);
    const podUpData = JSON.parse(podUp.result.content[0].text);
    assert.equal(podUpData.action, 'created');
    assert.equal(podUpData.audio_url, 'https://cdn.example.com/podcast/stdio-ep-7.mp3');
    assert.equal(podUpData.audio_source, 'external');
    assert.equal(podUpData.duration_sec, 1520);

    const podReUp = await mcp.call('tools/call', {
      name: 'anyread_upload_article',
      arguments: {
        external_id: 'podcast:stdio-ep-7',
        title: 'Building Calm Software (Polished Transcript)',
        source_platform: 'podcast',
        source_author: 'CalmCast',
        published_at: '2026-11-29',
        submitted_by: 'claude',
        raw_text: 'Calm software respects human attention. Good defaults eliminate configuration fatigue.',
      },
    });
    assert.ok(!podReUp.result.isError);
    const podReUpData = JSON.parse(podReUp.result.content[0].text);
    assert.equal(podReUpData.action, 'updated');
    assert.equal(podReUpData.audio_url, 'https://cdn.example.com/podcast/stdio-ep-7.mp3');
    assert.equal(podReUpData.audio_source, 'external');
    assert.equal(podReUpData.duration_sec, 1520);

    const podFetched = await mcp.call('tools/call', {
      name: 'anyread_get_article',
      arguments: { id: podUpData.article_id },
    });
    const podFetchedData = JSON.parse(podFetched.result.content[0].text);
    assert.equal(podFetchedData.audio_url, 'https://cdn.example.com/podcast/stdio-ep-7.mp3');
    assert.equal(podFetchedData.audio_source, 'external');
    assert.equal(podFetchedData.duration_sec, 1520);

    // 8. Local file_path video/audio extraction & forced alignment via stdio MCP
    const localMediaPath = join(workDir, detectMediaBinaries().ffmpeg ? 'local_clip.mp4' : 'local_clip.m4a');
    if (detectMediaBinaries().ffmpeg) {
      const gen = spawnSync('ffmpeg', [
        '-hide_banner', '-loglevel', 'error', '-y',
        '-f', 'lavfi', '-i', 'color=c=black:s=64x64:d=1.8',
        '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1.8',
        '-shortest', '-c:v', 'mpeg4', '-c:a', 'aac', '-b:a', '48k',
        localMediaPath,
      ]);
      assert.equal(gen.status, 0);
    } else {
      const fakeM4a = Buffer.alloc(1024, 0x11);
      Buffer.from('00000018667479704d34412000000000', 'hex').copy(fakeM4a, 0);
      writeFileSync(localMediaPath, fakeM4a);
    }

    const attachedLocal = await mcp.call('tools/call', {
      name: 'anyread_attach_article_audio',
      arguments: {
        article_id: upData.article_id,
        file_path: localMediaPath,
      },
    });
    assert.ok(!attachedLocal.result.isError, attachedLocal.result.content?.[0]?.text);
    const attachedObj = JSON.parse(attachedLocal.result.content[0].text);
    assert.equal(attachedObj.audio_source, 'original');
    assert.equal(attachedObj.provider_used, 'groq');
    assert.equal(attachedObj.status, 'completed');

    // 9. Query audio job via stdio MCP (completed article & idle external-only article)
    const jobDone = await mcp.call('tools/call', {
      name: 'anyread_get_audio_job',
      arguments: { article_id: upData.article_id, wait_sec: 0 },
    });
    assert.ok(!jobDone.result.isError, jobDone.result.content?.[0]?.text);
    const jobDoneObj = JSON.parse(jobDone.result.content[0].text);
    assert.equal(jobDoneObj.status, 'completed');
    assert.equal(jobDoneObj.audio_source, 'original');

    const jobIdle = await mcp.call('tools/call', {
      name: 'anyread_get_audio_job',
      arguments: { article_id: podUpData.article_id, wait_sec: 0 },
    });
    assert.ok(!jobIdle.result.isError);
    assert.equal(JSON.parse(jobIdle.result.content[0].text).status, 'idle');

    // 10. Security regressions: non-media local file & symlink rejection + plaintext public HTTP refusal
    const secretEnvPath = join(workDir, 'fake_secret.env');
    writeFileSync(secretEnvPath, 'TOP_SECRET_VALUE=12345');
    const nonMediaAttempt = await mcp.call('tools/call', {
      name: 'anyread_transcribe_media',
      arguments: { file_path: secretEnvPath },
    });
    assert.equal(nonMediaAttempt.result.isError, true);
    assert.match(nonMediaAttempt.result.content[0].text, /扩展名/);

    if (process.platform !== 'win32') {
      const symlinkMp3 = join(workDir, 'symlink_trick.mp3');
      symlinkSync(secretEnvPath, symlinkMp3);
      const symlinkAttempt = await mcp.call('tools/call', {
        name: 'anyread_transcribe_media',
        arguments: { file_path: symlinkMp3 },
      });
      assert.equal(symlinkAttempt.result.isError, true);
      assert.match(symlinkAttempt.result.content[0].text, /符号链接/);
    }

    const mediaJailDir = join(workDir, 'allowed_media');
    const jailedMcp = new McpTestClient({
      ANYREAD_API_URL: apiUrl,
      ANYREAD_ACCESS_TOKEN: token,
      ANYREAD_MCP_MEDIA_ROOT: mediaJailDir,
    });
    spawnSync(process.execPath, ['-e', `require('node:fs').mkdirSync(${JSON.stringify(mediaJailDir)}, { recursive: true })`]);
    try {
      const outsideJailAttempt = await jailedMcp.call('tools/call', {
        name: 'anyread_transcribe_media',
        arguments: { file_path: localMediaPath },
      });
      assert.equal(outsideJailAttempt.result.isError, true);
      assert.match(outsideJailAttempt.result.content[0].text, /ANYREAD_MCP_MEDIA_ROOT/);
    } finally {
      jailedMcp.close();
    }

    const insecureHttpMcp = new McpTestClient({
      ANYREAD_API_URL: 'http://read.example.com/v1',
      ANYREAD_ACCESS_TOKEN: token,
    });
    try {
      const insecureCheck = await insecureHttpMcp.call('tools/call', {
        name: 'anyread_check_access',
        arguments: {},
      });
      assert.equal(insecureCheck.result.isError, true);
      assert.match(insecureCheck.result.content[0].text, /plaintext http:\/\//i);
    } finally {
      insecureHttpMcp.close();
    }
  } finally {
    mcp.close();
    mockGroq.close();
    apiProc.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 200));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('anyread-mcp round-1 regressions: bare ANYREAD_API_URL auto-/v1, optional submitted_by fallback, JSON-RPC batch, -32700/-32600 errors & 40 MiB stdin guard', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-mcp-r1-'));
  const port = 22550 + Math.floor(Math.random() * 300);
  // Bare origin URL without /v1 (pathname === '/')
  const bareOriginUrl = `http://127.0.0.1:${port}`;
  const token = 'ar_mcp_r1_bare_token_1234567890abcdef';

  const apiProc = await startApiServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'mcp_r1.sqlite'),
    READ_SEED_DEMO: '0',
    READ_BOOTSTRAP_TOKENS: `codex-bridge|ingest,read|codex-token-owner|${token}`,
  });

  // Spawn stdio MCP server WITHOUT ANYREAD_SUBMITTED_BY and WITH bare origin URL
  const cleanEnv = { ...process.env, ANYREAD_API_URL: bareOriginUrl, ANYREAD_ACCESS_TOKEN: token };
  delete cleanEnv.ANYREAD_SUBMITTED_BY;
  const proc = spawn(process.execPath, [join(__dirname, 'server.mjs')], {
    env: cleanEnv,
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const lineQueue = [];
  const lineWaiters = [];
  let stdoutBuf = '';
  proc.stdout.setEncoding('utf8');
  proc.stdout.on('data', chunk => {
    stdoutBuf += chunk;
    let nl;
    while ((nl = stdoutBuf.indexOf('\n')) >= 0) {
      const line = stdoutBuf.slice(0, nl).trim();
      stdoutBuf = stdoutBuf.slice(nl + 1);
      if (!line) continue;
      const parsed = JSON.parse(line);
      if (lineWaiters.length > 0) {
        const w = lineWaiters.shift();
        w(parsed);
      } else {
        lineQueue.push(parsed);
      }
    }
  });

  const nextResponse = (timeoutMs = 8000) => {
    if (lineQueue.length > 0) return Promise.resolve(lineQueue.shift());
    return new Promise((resolvePromise, rejectPromise) => {
      const t = setTimeout(() => rejectPromise(new Error('Timed out waiting for stdio MCP response')), timeoutMs);
      lineWaiters.push(msg => {
        clearTimeout(t);
        resolvePromise(msg);
      });
    });
  };

  try {
    // 1. Malformed JSON -> -32700 Parse error
    proc.stdin.write('{not valid json\n');
    const parseErr = await nextResponse();
    assert.equal(parseErr.error?.code, -32700);

    // 2. Invalid single JSON-RPC object & empty batch [] -> -32600 Invalid Request
    proc.stdin.write('{"jsonrpc":"2.0","id":77}\n');
    const invalidReq = await nextResponse();
    assert.equal(invalidReq.id, 77);
    assert.equal(invalidReq.error?.code, -32600);

    proc.stdin.write('[]\n');
    const emptyBatchErr = await nextResponse();
    assert.equal(emptyBatchErr.error?.code, -32600);

    // 3. JSON-RPC batch array (2 requests + 1 notification -> array of 2 responses)
    proc.stdin.write(
      JSON.stringify([
        { jsonrpc: '2.0', id: 101, method: 'ping' },
        { jsonrpc: '2.0', method: 'notifications/initialized' },
        { jsonrpc: '2.0', id: 102, method: 'tools/call', params: { name: 'anyread_check_access', arguments: {} } },
      ]) + '\n',
    );
    const batchOut = await nextResponse();
    assert.equal(Array.isArray(batchOut), true);
    assert.equal(batchOut.length, 2);
    const checkResp = batchOut.find(item => item.id === 102);
    const checkJson = JSON.parse(checkResp.result.content[0].text);
    assert.equal(checkJson.connected, true);
    assert.equal(checkJson.api_url, `${bareOriginUrl}/v1`, 'Bare ANYREAD_API_URL must auto-append /v1');
    assert.equal(checkJson.default_submitted_by, 'codex-token-owner');

    // 4. Upload article WITHOUT submitted_by -> falls back cleanly to server token's default_submitted_by
    proc.stdin.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 103,
        method: 'tools/call',
        params: {
          name: 'anyread_upload_article',
          arguments: {
            external_id: 'web:bare-url-optional-submitter',
            title: 'Optional Submitter over Stdio MCP',
            source_platform: 'web',
            source_author: 'Bridge Tester',
            published_at: '2026-12-02',
            raw_text: 'Omitting submitted_by uses the scoped server token identity.',
          },
        },
      }) + '\n',
    );
    const uploadResp = await nextResponse();
    assert.ok(!uploadResp.result.isError, uploadResp.result?.content?.[0]?.text);
    const uploadJson = JSON.parse(uploadResp.result.content[0].text);
    assert.equal(uploadJson.submitted_by, 'codex-token-owner');

    // 5. > 40 MiB stdin frame guard rejects oversized line with -32600 without crashing, and keeps stdio session healthy!
    const chunk1MB = 'x'.repeat(1024 * 1024);
    proc.stdin.write('{"jsonrpc":"2.0","id":999,"pad":"');
    for (let i = 0; i < 41; i++) {
      proc.stdin.write(chunk1MB);
    }
    proc.stdin.write('"}\n');
    const frameLimitErr = await nextResponse(10_000);
    assert.equal(frameLimitErr.error?.code, -32600);
    assert.match(frameLimitErr.error?.message || '', /40 MiB/);

    // Subsequent ping on the same stdio session still works!
    proc.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 104, method: 'ping' }) + '\n');
    const postGuardPing = await nextResponse();
    assert.equal(postGuardPing.id, 104);
    assert.deepEqual(postGuardPing.result, {});
  } finally {
    proc.kill('SIGTERM');
    apiProc.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});

test('anyread-mcp round-2 regressions: bare /read ANYREAD_API_URL -> /read/v1, invalid ANYREAD_TIMEOUT_MS fallback, float/null limit & wait_sec, JSON-RPC id:null/-32600 & >32 batch cap', async () => {
  const workDir = mkdtempSync(join(tmpdir(), 'anyread-mcp-r2-'));
  const port = 23150 + Math.floor(Math.random() * 250);
  // Sub-path bare /read URL WITHOUT /v1
  const bareReadSubpathUrl = `http://127.0.0.1:${port}/read/`;
  const token = 'ar_mcp_r2_subpath_token_1234567890abcdef';

  const apiProc = await startApiServer({
    READ_HOST: '127.0.0.1',
    READ_PORT: String(port),
    READ_DB: join(workDir, 'mcp_r2.sqlite'),
    READ_SEED_DEMO: '1',
    READ_BOOTSTRAP_TOKENS: `stdio-r2|ingest,read|claude-r2|${token}`,
  });

  const proc = spawn(process.execPath, [join(__dirname, 'server.mjs')], {
    env: {
      ...process.env,
      ANYREAD_API_URL: bareReadSubpathUrl,
      ANYREAD_ACCESS_TOKEN: token,
      ANYREAD_TIMEOUT_MS: 'invalid_timeout_value',
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const lineQueue = [];
  const lineWaiters = [];
  let stdoutBuf = '';
  proc.stdout.setEncoding('utf8');
  proc.stdout.on('data', chunk => {
    stdoutBuf += chunk;
    let nl;
    while ((nl = stdoutBuf.indexOf('\n')) >= 0) {
      const line = stdoutBuf.slice(0, nl).trim();
      stdoutBuf = stdoutBuf.slice(nl + 1);
      if (!line) continue;
      const parsed = JSON.parse(line);
      if (lineWaiters.length > 0) {
        const w = lineWaiters.shift();
        w(parsed);
      } else {
        lineQueue.push(parsed);
      }
    }
  });

  const nextResponse = (timeoutMs = 8000) => {
    if (lineQueue.length > 0) return Promise.resolve(lineQueue.shift());
    return new Promise((resolvePromise, rejectPromise) => {
      const t = setTimeout(() => rejectPromise(new Error('Timed out waiting for stdio MCP response')), timeoutMs);
      lineWaiters.push(msg => {
        clearTimeout(t);
        resolvePromise(msg);
      });
    });
  };

  try {
    // 1. Bare /read/ ANYREAD_API_URL normalizes to /read/v1 and invalid ANYREAD_TIMEOUT_MS falls back cleanly to 15000ms
    proc.stdin.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 201,
        method: 'tools/call',
        params: { name: 'anyread_check_access', arguments: {} },
      }) + '\n',
    );
    const checkResp = await nextResponse();
    assert.ok(!checkResp.result.isError, checkResp.result?.content?.[0]?.text);
    const checkJson = JSON.parse(checkResp.result.content[0].text);
    assert.equal(checkJson.connected, true);
    assert.equal(checkJson.api_url, `http://127.0.0.1:${port}/read/v1`);

    // 2. Float / null limit in anyread_list_articles & null / empty wait_sec in anyread_get_audio_job
    proc.stdin.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 202,
        method: 'tools/call',
        params: { name: 'anyread_list_articles', arguments: { limit: 1.7, q: '   ' } },
      }) + '\n',
    );
    const listFloatResp = await nextResponse();
    assert.ok(!listFloatResp.result.isError, listFloatResp.result?.content?.[0]?.text);
    const listFloatJson = JSON.parse(listFloatResp.result.content[0].text);
    assert.equal(listFloatJson.articles.length, 1);

    const demoArticleId = listFloatJson.articles[0].id;
    proc.stdin.write(
      JSON.stringify({
        jsonrpc: '2.0',
        id: 203,
        method: 'tools/call',
        params: { name: 'anyread_get_audio_job', arguments: { article_id: demoArticleId, wait_sec: null } },
      }) + '\n',
    );
    const jobNullWait = await nextResponse();
    assert.ok(!jobNullWait.result.isError, jobNullWait.result?.content?.[0]?.text);
    assert.equal(JSON.parse(jobNullWait.result.content[0].text).status, 'idle');

    // 3. JSON-RPC id: null, id: {}, id: true MUST return -32600 Invalid Request (id: null), NOT silent notification
    for (const badId of [null, {}, true]) {
      proc.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: badId, method: 'ping' }) + '\n');
      const errResp = await nextResponse();
      assert.equal(errResp.id, null);
      assert.equal(errResp.error?.code, -32600);
    }

    // 4. JSON-RPC batch > 32 items rejected with -32600, while 32 items succeeds
    const batch33 = Array.from({ length: 33 }, (_, i) => ({ jsonrpc: '2.0', id: 300 + i, method: 'ping' }));
    proc.stdin.write(JSON.stringify(batch33) + '\n');
    const batch33Err = await nextResponse();
    assert.equal(batch33Err.error?.code, -32600);
    assert.match(batch33Err.error?.message || '', /32/);

    const batch32 = batch33.slice(0, 32);
    proc.stdin.write(JSON.stringify(batch32) + '\n');
    const batch32Ok = await nextResponse();
    assert.equal(Array.isArray(batch32Ok), true);
    assert.equal(batch32Ok.length, 32);
  } finally {
    proc.kill('SIGTERM');
    apiProc.kill('SIGTERM');
    await new Promise(r => setTimeout(r, 150));
    rmSync(workDir, { recursive: true, force: true });
  }
});
