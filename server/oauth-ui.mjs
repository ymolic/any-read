/**
 * Monochrome Apple HIG HTML views for Any Read OAuth 2.1 consent & Agent Console.
 * Zero external CDN dependencies, strict HTML escaping, automatic Light & Dark mode support.
 */

export function escHtml(value) {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function pageShell({ title, bodyHtml }) {
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="color-scheme" content="light dark">
<title>${escHtml(title)} · Any Read</title>
<style>
  :root {
    --bg: #f7f7f8;
    --surface: #ffffff;
    --surface-subtle: #f2f2f4;
    --border: rgba(0, 0, 0, 0.09);
    --text: #111113;
    --muted: #66666e;
    --primary-bg: #111113;
    --primary-fg: #ffffff;
    --danger: #d12e2e;
    --accent: #e2782a;
    --radius: 16px;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #000000;
      --surface: #141416;
      --surface-subtle: #1d1d20;
      --border: rgba(255, 255, 255, 0.11);
      --text: #f3f3f6;
      --muted: #9a9aa4;
      --primary-bg: #ffffff;
      --primary-fg: #0a0a0c;
      --danger: #ff5c5c;
      --accent: #f0954b;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    min-height: 100vh;
    background: var(--bg);
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
    -webkit-font-smoothing: antialiased;
    display: flex;
    justify-content: center;
    padding: 28px 16px 48px;
  }
  .wrap { width: 100%; max-width: 460px; }
  .wrap.wide { max-width: 680px; }
  .brand {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 18px;
    padding: 0 2px;
  }
  .brand-title {
    font-size: 16px;
    font-weight: 700;
    letter-spacing: -0.02em;
    display: flex;
    align-items: center;
    gap: 8px;
  }
  .badge {
    display: inline-block;
    font-size: 11px;
    font-weight: 600;
    padding: 2px 8px;
    border-radius: 999px;
    background: var(--surface-subtle);
    color: var(--muted);
    border: 1px solid var(--border);
  }
  .card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    padding: 22px;
    margin-bottom: 14px;
  }
  h1 {
    margin: 0 0 6px;
    font-size: 20px;
    font-weight: 700;
    letter-spacing: -0.02em;
  }
  h2 {
    margin: 0 0 12px;
    font-size: 14px;
    font-weight: 600;
    color: var(--muted);
  }
  p.sub {
    margin: 0 0 18px;
    font-size: 14px;
    line-height: 1.5;
    color: var(--muted);
  }
  .field { margin-bottom: 14px; }
  .field label {
    display: block;
    font-size: 12px;
    font-weight: 600;
    color: var(--muted);
    margin-bottom: 6px;
  }
  input[type="text"], input[type="password"], select {
    width: 100%;
    height: 42px;
    padding: 0 12px;
    border-radius: 10px;
    border: 1px solid var(--border);
    background: var(--surface-subtle);
    color: var(--text);
    font-size: 15px;
    outline: none;
  }
  input[type="text"]:focus, input[type="password"]:focus, select:focus {
    border-color: var(--text);
  }
  .btn-row { display: flex; gap: 10px; margin-top: 18px; }
  button, .btn {
    appearance: none;
    border: 1px solid var(--border);
    border-radius: 10px;
    height: 42px;
    padding: 0 16px;
    font-size: 14px;
    font-weight: 600;
    cursor: pointer;
    background: var(--surface-subtle);
    color: var(--text);
    text-decoration: none;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex: 1;
  }
  button.primary, .btn.primary {
    background: var(--primary-bg);
    color: var(--primary-fg);
    border-color: transparent;
  }
  button.sm {
    height: 30px;
    padding: 0 12px;
    font-size: 12px;
    flex: 0 0 auto;
    border-radius: 8px;
  }
  button.danger {
    color: var(--danger);
    background: transparent;
  }
  .alert {
    padding: 11px 13px;
    border-radius: 10px;
    font-size: 13px;
    line-height: 1.45;
    margin-bottom: 14px;
    border: 1px solid var(--border);
    background: var(--surface-subtle);
  }
  .alert.err { border-color: var(--danger); color: var(--danger); }
  .alert.ok { border-color: var(--accent); }
  .client-box {
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: 13px 14px;
    border-radius: 12px;
    background: var(--surface-subtle);
    border: 1px solid var(--border);
    margin-bottom: 16px;
  }
  .client-name { font-size: 16px; font-weight: 700; }
  .client-host { font-size: 12px; color: var(--muted); font-family: ui-monospace, SFMono-Regular, Menlo, monospace; word-break: break-all; }
  .scope-list { display: flex; flex-direction: column; gap: 10px; margin-bottom: 16px; }
  .scope-item {
    display: flex;
    align-items: flex-start;
    gap: 10px;
    padding: 11px 12px;
    border: 1px solid var(--border);
    border-radius: 11px;
    cursor: pointer;
  }
  .scope-item input { margin-top: 2px; accent-color: var(--text); width: 16px; height: 16px; }
  .scope-title { font-size: 14px; font-weight: 600; }
  .scope-desc { font-size: 12px; color: var(--muted); margin-top: 2px; }
  .code-bar {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 10px 12px;
    border-radius: 10px;
    background: var(--surface-subtle);
    border: 1px solid var(--border);
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 13px;
    word-break: break-all;
  }
  .code-bar code { flex: 1; user-select: all; }
  .row-item {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    padding: 12px 0;
    border-top: 1px solid var(--border);
  }
  .row-item:first-of-type { border-top: none; padding-top: 2px; }
  .row-meta { font-size: 12px; color: var(--muted); margin-top: 3px; }
  .empty { font-size: 13px; color: var(--muted); padding: 8px 0; }
  details summary {
    cursor: pointer;
    font-size: 13px;
    font-weight: 600;
    color: var(--muted);
    list-style: none;
  }
  details[open] summary { margin-bottom: 14px; }
</style>
</head>
<body>
${bodyHtml}
</body>
</html>`;
}

function hiddenInputs(fields) {
  return Object.entries(fields || {})
    .filter(([, v]) => v !== undefined && v !== null && v !== '')
    .map(([k, v]) => `<input type="hidden" name="${escHtml(k)}" value="${escHtml(v)}">`)
    .join('\n');
}

export function renderAuthPage({ initialized, isReset = false, setupTokenRequired = false, actionPath, hiddenFields, csrfToken, error, heading, subtitle }) {
  const isSetup = !initialized;
  const badgeText = isReset ? '密码重设' : (isSetup ? '首次初始化' : '账号登录');
  const defaultHeading = isReset ? '重设主账号密码' : (isSetup ? '创建个人账号' : '登录 Any Read');
  const authAction = isReset ? 'reset' : (isSetup ? 'setup' : 'login');
  const needConfirm = isSetup || isReset;
  const submitLabel = isReset ? '保存新密码并进入控制台' : (isSetup ? '创建账号并继续' : '登录');

  const bodyHtml = `<div class="wrap">
  <div class="brand">
    <div class="brand-title">Any Read <span class="badge">${badgeText}</span></div>
  </div>
  <div class="card">
    <h1>${escHtml(heading || defaultHeading)}</h1>
    ${subtitle ? `<p class="sub">${escHtml(subtitle)}</p>` : ''}
    ${error ? `<div class="alert err">${escHtml(error)}</div>` : ''}
    <form method="POST" action="${escHtml(actionPath)}">
      <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
      <input type="hidden" name="auth_action" value="${authAction}">
      ${hiddenInputs(hiddenFields)}
      ${(isSetup && setupTokenRequired) ? `<div class="field">
        <label for="setup_token">初始安装口令（Setup Token）</label>
        <input id="setup_token" name="setup_token" type="password" autocomplete="off" required maxlength="160" placeholder="输入 READ_SETUP_TOKEN 或服务端启动日志输出的 arsetup_... 口令">
      </div>` : ''}
      ${isReset ? `<div class="field">
        <label for="reset_token">一次性重设凭证（CLI 输出的 reset_token）</label>
        <input id="reset_token" name="reset_token" type="password" autocomplete="off" required maxlength="160" placeholder="粘贴 token-cli.mjs arm-reset 输出的一次性凭证">
      </div>` : ''}
      <div class="field">
        <label for="username">用户名</label>
        <input id="username" name="username" type="text" autocomplete="username" required minlength="2" maxlength="32" autofocus placeholder="${isReset ? '输入现有主账号用户名以核验' : '例如 admin'}">
      </div>
      <div class="field">
        <label for="password">${isReset ? '新密码' : '密码'}</label>
        <input id="password" name="password" type="password" autocomplete="${needConfirm ? 'new-password' : 'current-password'}" required minlength="8" maxlength="128" placeholder="${needConfirm ? '至少 8 位' : '输入密码'}">
      </div>
      ${needConfirm ? `<div class="field">
        <label for="password_confirm">${isReset ? '确认新密码' : '确认密码'}</label>
        <input id="password_confirm" name="password_confirm" type="password" autocomplete="new-password" required minlength="8" maxlength="128" placeholder="再次输入密码">
      </div>` : ''}
      <div class="btn-row">
        <button class="primary" type="submit">${submitLabel}</button>
      </div>
    </form>
  </div>
</div>`;
  return pageShell({ title: isReset ? '重设密码' : (isSetup ? '初始化账号' : '登录'), bodyHtml });
}

export function renderConsentPage({
  username,
  clientName,
  redirectHost,
  requestedScopes,
  defaultSubmittedBy,
  hiddenFields,
  csrfToken,
  error,
  mountPrefix = '',
  actionPath,
}) {
  const scopeSet = new Set(Array.isArray(requestedScopes) ? requestedScopes : []);
  const formAction = actionPath || `${mountPrefix}/oauth/authorize`;
  const bodyHtml = `<div class="wrap">
  <div class="brand">
    <div class="brand-title">Any Read <span class="badge">MCP OAuth</span></div>
    <span class="badge">${escHtml(username)}</span>
  </div>
  <div class="card">
    <h1>授权 Agent 接入</h1>
    <p class="sub">确认后，该 Agent 可直接向你的 Any Read 上传或检索英文字幕文章，随时可在控制台一键吊销。</p>
    ${error ? `<div class="alert err">${escHtml(error)}</div>` : ''}
    <div class="client-box">
      <div class="client-name">${escHtml(clientName)}</div>
      <div class="client-host">${escHtml(redirectHost)}</div>
    </div>
    <form method="POST" action="${escHtml(formAction)}">
      <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
      ${hiddenInputs(hiddenFields)}
      <div class="scope-list">
        ${scopeSet.has('ingest') ? `<label class="scope-item">
          <input type="checkbox" name="approved_scope" value="ingest" checked>
          <div>
            <div class="scope-title">上传与更新文章（ingest）</div>
            <div class="scope-desc">允许按规范写入抖音 / YouTube / 播客英文字幕</div>
          </div>
        </label>` : ''}
        ${scopeSet.has('read') ? `<label class="scope-item">
          <input type="checkbox" name="approved_scope" value="read" checked>
          <div>
            <div class="scope-title">读取文库与去重检索（read）</div>
            <div class="scope-desc">允许查看已有文章列表与详情，避免重复上传</div>
          </div>
        </label>` : ''}
      </div>
      <div class="field">
        <label for="submitted_by">默认提交署名</label>
        <input id="submitted_by" name="submitted_by" type="text" maxlength="40" value="${escHtml(defaultSubmittedBy)}" placeholder="例如 claude / codex">
      </div>
      <div class="btn-row">
        <button type="submit" name="decision" value="deny">拒绝</button>
        <button class="primary" type="submit" name="decision" value="approve">允许访问</button>
      </div>
    </form>
  </div>
</div>`;
  return pageShell({ title: '授权 Agent 接入', bodyHtml });
}

export function renderErrorPage({ title, message, mountPrefix = '', consolePath }) {
  const targetConsole = consolePath || `${mountPrefix}/console`;
  const bodyHtml = `<div class="wrap">
  <div class="brand"><div class="brand-title">Any Read <span class="badge">OAuth</span></div></div>
  <div class="card">
    <h1>${escHtml(title || '授权请求无效')}</h1>
    <p class="sub">${escHtml(message || '请返回 Agent 客户端重新发起授权。')}</p>
    <div class="btn-row"><a class="btn" href="${escHtml(targetConsole)}">前往控制台</a></div>
  </div>
</div>`;
  return pageShell({ title: title || '错误', bodyHtml });
}

function fmtTime(ts) {
  if (!ts) return '尚未使用';
  const d = new Date(Number(ts));
  if (Number.isNaN(d.getTime())) return '—';
  const pad = n => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function formatSpeechKeyBadge(configured, source, dbConfigured, envConfigured) {
  if (dbConfigured && envConfigured) return '已配置（数据库 · 覆盖环境变量）';
  if (dbConfigured || source === 'db') return '已配置（数据库加密）';
  if (envConfigured || source === 'env') return '已配置（环境变量）';
  return configured ? '已配置' : '未配置';
}

function formatSpeechKeyPlaceholder(providerLabel, configured, source, dbConfigured, envConfigured) {
  if (dbConfigured || source === 'db') {
    return '已加密保存于数据库（留空保持不变，输入可更新）';
  }
  if (envConfigured || source === 'env') {
    return '当前由环境变量提供（输入可写入数据库覆盖）';
  }
  if (configured) {
    return '已加密保存（留空保持不变，输入可更新）';
  }
  return providerLabel === 'groq' ? '粘贴 Groq API Key (gsk_...)' : '粘贴 Deepgram API Key';
}

export function renderConsolePage({
  username,
  mcpUrl,
  agents,
  devices,
  speechCapabilities,
  voicePresets = [],
  csrfToken,
  flashMessage,
  newlyCreatedToken,
  mountPrefix = '',
}) {
  const consoleBase = `${mountPrefix}/console`;
  const groqDbHasKey = speechCapabilities?.groq_db_configured ?? (Boolean(speechCapabilities?.groq_configured) && speechCapabilities?.groq_key_source !== 'env');
  const dgDbHasKey = speechCapabilities?.deepgram_db_configured ?? (Boolean(speechCapabilities?.deepgram_configured) && speechCapabilities?.deepgram_key_source !== 'env');
  const groqBadgeText = formatSpeechKeyBadge(
    speechCapabilities?.groq_configured,
    speechCapabilities?.groq_key_source,
    speechCapabilities?.groq_db_configured,
    speechCapabilities?.groq_env_configured,
  );
  const dgBadgeText = formatSpeechKeyBadge(
    speechCapabilities?.deepgram_configured,
    speechCapabilities?.deepgram_key_source,
    speechCapabilities?.deepgram_db_configured,
    speechCapabilities?.deepgram_env_configured,
  );
  const groqPlaceholder = formatSpeechKeyPlaceholder(
    'groq',
    speechCapabilities?.groq_configured,
    speechCapabilities?.groq_key_source,
    speechCapabilities?.groq_db_configured,
    speechCapabilities?.groq_env_configured,
  );
  const dgPlaceholder = formatSpeechKeyPlaceholder(
    'deepgram',
    speechCapabilities?.deepgram_configured,
    speechCapabilities?.deepgram_key_source,
    speechCapabilities?.deepgram_db_configured,
    speechCapabilities?.deepgram_env_configured,
  );

  const agentRows = agents.length
    ? agents.map(a => `
      <div class="row-item">
        <div>
          <div style="font-size:14px;font-weight:600">${escHtml(a.label)} <span class="badge">${escHtml(a.kind === 'oauth_agent' ? 'OAuth' : 'Key')}</span>${a.access_expired && a.refresh_active ? ' <span class="badge">待刷新</span>' : ''}</div>
          <div class="row-meta">权限：${escHtml(a.scopes.join(', '))} · 署名：${escHtml(a.default_submitted_by)} · 最近活跃：${escHtml(fmtTime(a.last_used_at))}</div>
        </div>
        <form method="POST" action="${escHtml(`${consoleBase}/revoke`)}" style="margin:0">
          <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
          <input type="hidden" name="token_id" value="${escHtml(a.id)}">
          <button class="sm danger" type="submit">吊销</button>
        </form>
      </div>`).join('')
    : '<div class="empty">暂无已授权的 Agent。在 Claude / Cursor / Codex 等客户端添加上方 MCP 地址，按提示在网页点「允许访问」即可接入。</div>';

  const deviceRows = devices.length
    ? devices.map(d => `
      <div class="row-item">
        <div>
          <div style="font-size:14px;font-weight:600">${escHtml(d.label)}</div>
          <div class="row-meta">登录于 ${escHtml(fmtTime(d.created_at))} · 最近同步：${escHtml(fmtTime(d.last_used_at))}</div>
        </div>
        <form method="POST" action="${escHtml(`${consoleBase}/revoke`)}" style="margin:0">
          <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
          <input type="hidden" name="token_id" value="${escHtml(d.id)}">
          <button class="sm danger" type="submit">下线</button>
        </form>
      </div>`).join('')
    : '<div class="empty">暂无已登录的 iOS / iPad 设备。</div>';

  const bodyHtml = `<div class="wrap wide">
  <div class="brand">
    <div class="brand-title">Any Read <span class="badge">控制台</span></div>
    <div style="display:flex;align-items:center;gap:8px">
      <span class="badge">${escHtml(username)}</span>
      <form method="POST" action="${escHtml(`${consoleBase}/logout`)}" style="margin:0">
        <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
        <button class="sm" type="submit">退出</button>
      </form>
    </div>
  </div>

  ${flashMessage ? `<div class="alert ok">${escHtml(flashMessage)}</div>` : ''}
  ${newlyCreatedToken ? `<div class="card">
    <h2>已生成静态 Key（仅显示一次）</h2>
    <div class="code-bar">
      <code id="new-key">${escHtml(newlyCreatedToken)}</code>
      <button class="sm primary" type="button" onclick="copyCode('new-key',this)">复制</button>
    </div>
  </div>` : ''}

  <div class="card">
    <h2>Remote MCP 接入地址（OAuth 2.1 网页点按授权）</h2>
    <div class="code-bar">
      <code id="mcp-url">${escHtml(mcpUrl)}</code>
      <button class="sm primary" type="button" onclick="copyCode('mcp-url',this)">复制</button>
    </div>
    <p class="row-meta" style="margin-top:10px">在 Claude、Cursor、Codex、ChatGPT 等支持远程 MCP OAuth 2.1 的客户端填入此地址，首次连接会自动打开本机浏览器，点击「允许访问」即可完成授权。</p>
  </div>

  <div class="card">
    <h2>语音与音轨引擎（供 MCP Agent 抽轨对齐与拟真合成）</h2>
    <div style="display:flex;flex-wrap:wrap;gap:8px;margin-bottom:14px">
      <span class="badge">Groq 对齐：${escHtml(groqBadgeText)}</span>
      <span class="badge">Deepgram TTS/ASR：${escHtml(dgBadgeText)}</span>
      <span class="badge">FFmpeg 抽轨：${speechCapabilities?.ffmpeg_available ? '就绪' : '未检测到'}</span>
    </div>
    <form method="POST" action="${escHtml(`${consoleBase}/speech-config`)}">
      <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
      <div class="field">
        <label for="groq_api_key">Groq API Key（whisper-large-v3-turbo 词级对齐主引擎）</label>
        <input id="groq_api_key" name="groq_api_key" type="password" autocomplete="off" maxlength="256" placeholder="${escHtml(groqPlaceholder)}">
      </div>
      <div class="field">
        <label for="deepgram_api_key">Deepgram API Key（Aura-2 拟真合成 + Nova-3 备选对齐共用）</label>
        <input id="deepgram_api_key" name="deepgram_api_key" type="password" autocomplete="off" maxlength="256" placeholder="${escHtml(dgPlaceholder)}">
      </div>
      <div class="field">
        <label for="default_voice_id">默认拟真音色（Deepgram Aura-2）</label>
        <select id="default_voice_id" name="default_voice_id">
          ${voicePresets.map(v => `<option value="${escHtml(v.id)}" ${v.id === speechCapabilities?.default_voice_id ? 'selected' : ''}>${escHtml(v.label)} (${escHtml(v.id)})</option>`).join('')}
        </select>
      </div>
      <div class="field">
        <label for="alignment_priority">词级对齐优先顺序</label>
        <select id="alignment_priority" name="alignment_priority">
          <option value="groq_first" ${speechCapabilities?.alignment_priority !== 'deepgram_first' ? 'selected' : ''}>Groq 优先 · Deepgram 自动降级（推荐）</option>
          <option value="deepgram_first" ${speechCapabilities?.alignment_priority === 'deepgram_first' ? 'selected' : ''}>Deepgram 优先 · Groq 备选</option>
        </select>
      </div>
      <div class="btn-row" style="flex-wrap:wrap">
        ${groqDbHasKey ? '<button class="danger" type="submit" name="speech_action" value="clear_groq">清除 Groq 密钥</button>' : ''}
        ${dgDbHasKey ? '<button class="danger" type="submit" name="speech_action" value="clear_deepgram">清除 Deepgram 密钥</button>' : ''}
        ${(groqDbHasKey && dgDbHasKey) ? '<button class="danger" type="submit" name="speech_action" value="clear">清除全部数据库密钥</button>' : ''}
        <button class="primary" type="submit" name="speech_action" value="save">加密保存配置</button>
      </div>
    </form>
    <p class="row-meta" style="margin-top:10px">密钥以 AES-256-GCM 静态加密存放（单向只写、不可读回明文），供 Agent 处理视频链接抽轨对齐与拟真音轨合成；亦可在 iOS App「设置 → 语音与音轨」按当前服务器显式开启语音密钥云同步后推送至此。</p>
  </div>

  <div class="card">
    <h2>已授权的 Agent（${agents.length}）</h2>
    ${agentRows}
  </div>

  <div class="card">
    <h2>已登录设备（${devices.length}）</h2>
    ${deviceRows}
  </div>

  <div class="card">
    <details>
      <summary>兼容不支持 OAuth 的旧版 Agent：手动生成静态 Key</summary>
      <form method="POST" action="${escHtml(`${consoleBase}/create-key`)}">
        <input type="hidden" name="csrf_token" value="${escHtml(csrfToken)}">
        <div class="field">
          <label for="label">Agent 名称</label>
          <input id="label" name="label" type="text" required maxlength="40" placeholder="例如 claude-stdio">
        </div>
        <div class="field">
          <label for="submitted_by">默认提交署名</label>
          <input id="submitted_by" name="submitted_by" type="text" required maxlength="40" placeholder="例如 claude">
        </div>
        <div class="btn-row">
          <button class="primary" type="submit">生成 Key</button>
        </div>
      </form>
    </details>
  </div>
</div>
<script>
function copyCode(id, btn) {
  var el = document.getElementById(id);
  if (!el) return;
  var text = el.textContent || '';
  var done = function() {
    var prev = btn.getAttribute('data-orig') || '复制';
    btn.setAttribute('data-orig', prev);
    btn.textContent = '已复制';
    setTimeout(function() { btn.textContent = prev; }, 1800);
  };
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text).then(done).catch(function() { fallbackCopy(text, el, btn, done); });
  } else {
    fallbackCopy(text, el, btn, done);
  }
}
function fallbackCopy(text, el, btn, done) {
  try {
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    ta.setSelectionRange(0, text.length);
    var ok = document.execCommand('copy');
    document.body.removeChild(ta);
    if (ok) { done(); return; }
  } catch (e) {}
  try {
    var range = document.createRange();
    range.selectNodeContents(el);
    var sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    btn.textContent = '请按 ⌘C / Ctrl+C';
  } catch (e) {}
}
</script>`;
  return pageShell({ title: 'Agent 授权控制台', bodyHtml });
}
