#!/usr/bin/env node
/**
 * Access Token management CLI for anyread-server.
 * Stores ONLY sha256(token) in SQLite. Plaintext token is printed once on creation.
 *
 * Usage:
 *   node token-cli.mjs create --label claude-agent --scopes ingest,read --submitted-by claude [--db ./data/anyread.sqlite]
 *   node token-cli.mjs list [--active-only] [--db ./data/anyread.sqlite]
 *   node token-cli.mjs revoke --id <token-or-refresh-id> [--db ./data/anyread.sqlite]
 *   node token-cli.mjs arm-reset [--minutes 20] [--keep-manual-tokens] [--db ./data/anyread.sqlite]
 *   node token-cli.mjs arm-setup [--db ./data/anyread.sqlite]
 */
import { DatabaseSync } from 'node:sqlite';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { parseArgs as utilParseArgs } from 'node:util';
import { withImmediateTx } from './ingest-schema.mjs';

process.umask(0o077);

const BOOL_FLAG_NAMES = new Set(['json', 'keep-manual-tokens', 'active-only']);

function parseCliArgs(argv) {
  const raw = argv.slice(2);
  const normalized = [];
  for (let i = 0; i < raw.length; i++) {
    const cur = raw[i];
    const eqMatch = /^--([a-z0-9-]+)=(.*)$/i.exec(cur);
    if (eqMatch && BOOL_FLAG_NAMES.has(eqMatch[1])) {
      const name = eqMatch[1];
      const val = eqMatch[2].trim().toLowerCase();
      if (val === '1' || val === 'true') {
        normalized.push(`--${name}`);
      } else if (val === '0' || val === 'false') {
        // omit false boolean flag
      } else {
        throw new Error(`Invalid boolean value "${eqMatch[2]}" for --${name}`);
      }
      continue;
    }
    if (cur.startsWith('--') && BOOL_FLAG_NAMES.has(cur.slice(2))) {
      const next = raw[i + 1];
      if (next !== undefined && !next.startsWith('--')) {
        const lower = next.trim().toLowerCase();
        if (lower === '1' || lower === 'true') {
          normalized.push(cur);
          i++;
          continue;
        }
        if (lower === '0' || lower === 'false') {
          i++;
          continue;
        }
      }
    }
    normalized.push(cur);
  }

  const { values, positionals } = utilParseArgs({
    args: normalized,
    allowPositionals: true,
    strict: true,
    options: {
      db: { type: 'string' },
      label: { type: 'string' },
      scopes: { type: 'string' },
      'submitted-by': { type: 'string' },
      id: { type: 'string' },
      minutes: { type: 'string' },
      json: { type: 'boolean', default: false },
      'keep-manual-tokens': { type: 'boolean', default: false },
      'active-only': { type: 'boolean', default: false },
    },
  });

  return { cmd: positionals[0] || '', flags: values };
}

function openDb(dbPath) {
  const full = resolve(dbPath || process.env.READ_DB || './data/anyread.sqlite');
  mkdirSync(dirname(full), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(full);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA busy_timeout = 5000;
    PRAGMA foreign_keys = ON;
    CREATE TABLE IF NOT EXISTS server_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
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
      revoked_at INTEGER,
      kind TEXT NOT NULL DEFAULT 'manual_agent',
      client_id TEXT,
      user_id TEXT,
      expires_at INTEGER
    );
  `);
  const cols = new Set(db.prepare('PRAGMA table_info(access_tokens)').all().map(c => c.name));
  if (!cols.has('kind')) db.exec("ALTER TABLE access_tokens ADD COLUMN kind TEXT NOT NULL DEFAULT 'manual_agent'");
  if (!cols.has('client_id')) db.exec('ALTER TABLE access_tokens ADD COLUMN client_id TEXT');
  if (!cols.has('user_id')) db.exec('ALTER TABLE access_tokens ADD COLUMN user_id TEXT');
  if (!cols.has('expires_at')) db.exec('ALTER TABLE access_tokens ADD COLUMN expires_at INTEGER');
  if (!cols.has('resource')) db.exec("ALTER TABLE access_tokens ADD COLUMN resource TEXT NOT NULL DEFAULT ''");
  try { chmodSync(full, 0o600); } catch {}
  return db;
}

function parseScopesField(raw) {
  if (Array.isArray(raw)) return raw;
  try {
    const parsed = JSON.parse(raw || '[]');
    if (Array.isArray(parsed)) return parsed;
  } catch {}
  return String(raw || '').split(',').map(s => s.trim()).filter(Boolean);
}

function isOwnerInitializedInDb(dbHandle) {
  const hasUsersTable = Boolean(
    dbHandle.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'users'").get(),
  );
  if (!hasUsersTable) return false;
  const row = dbHandle.prepare('SELECT COUNT(*) AS cnt FROM users').get();
  return Number(row?.cnt || 0) > 0;
}

let parsedArgs;
try {
  parsedArgs = parseCliArgs(process.argv);
} catch (err) {
  console.error(`Argument error: ${err?.message || err}`);
  console.error('Usage: node token-cli.mjs <create|list|revoke|arm-reset|arm-setup> [options]');
  process.exit(1);
}

const { cmd, flags } = parsedArgs;
if (!cmd || !['create', 'list', 'revoke', 'arm-reset', 'arm-setup'].includes(cmd)) {
  console.error('Usage: node token-cli.mjs <create|list|revoke|arm-reset|arm-setup> [options]');
  process.exit(1);
}

const db = openDb(flags.db);

if (cmd === 'create') {
  const label = (flags.label || '').trim();
  if (!label) {
    console.error('--label is required');
    process.exit(1);
  }
  const scopes = (flags.scopes || 'read,ingest').split(',').map(s => s.trim()).filter(Boolean);
  const validScopes = new Set(['read', 'ingest', 'admin']);
  if (scopes.length === 0 || scopes.some(s => !validScopes.has(s))) {
    console.error('--scopes must be comma-separated subset of read,ingest,admin');
    process.exit(1);
  }
  const submittedBy = (flags['submitted-by'] || label).trim();
  const rawToken = `ar_${randomBytes(32).toString('base64url')}`;
  const tokenHash = createHash('sha256').update(rawToken).digest('hex');
  const id = randomUUID();
  db.prepare(`
    INSERT INTO access_tokens (id, token_hash, label, scopes, default_submitted_by, created_at, kind)
    VALUES (?, ?, ?, ?, ?, ?, 'manual_agent')
  `).run(id, tokenHash, label, JSON.stringify(scopes), submittedBy, Date.now());

  if (flags.json) {
    console.log(JSON.stringify({ id, label, scopes, default_submitted_by: submittedBy, token: rawToken }));
  } else {
    console.log('Created access token:');
    console.log(`  id: ${id}`);
    console.log(`  label: ${label}`);
    console.log(`  scopes: ${scopes.join(',')}`);
    console.log(`  default_submitted_by: ${submittedBy}`);
    console.log(`  token (shown once): ${rawToken}`);
  }
} else if (cmd === 'list') {
  const now = Date.now();
  const hasRefreshTable = Boolean(
    db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'oauth_refresh_tokens'").get(),
  );
  const rtByAccessId = new Map();
  const orphanRefreshRows = [];
  if (hasRefreshTable) {
    const rtCols = new Set(db.prepare('PRAGMA table_info(oauth_refresh_tokens)').all().map(c => c.name));
    const resCol = rtCols.has('resource') ? 'resource' : "'' AS resource";
    const rts = db.prepare(`
      SELECT id, access_token_id, client_id, user_id, label, scopes_json, default_submitted_by, ${resCol},
             created_at, expires_at, revoked_at
      FROM oauth_refresh_tokens
      ORDER BY created_at DESC
    `).all();
    const knownAccessIds = new Set(db.prepare('SELECT id FROM access_tokens').all().map(r => r.id));
    for (const rt of rts) {
      if (rt.access_token_id && knownAccessIds.has(rt.access_token_id)) {
        const existing = rtByAccessId.get(rt.access_token_id);
        const rtActive = rt.revoked_at === null && rt.expires_at > now;
        const existingActive = existing && existing.revoked_at === null && existing.expires_at > now;
        if (!existing || (rtActive && !existingActive)) {
          rtByAccessId.set(rt.access_token_id, rt);
        }
      } else {
        orphanRefreshRows.push(rt);
      }
    }
  }

  const accessRows = db.prepare(`
    SELECT id, label, kind, scopes, default_submitted_by, client_id, user_id, resource,
           created_at, last_used_at, expires_at, revoked_at
    FROM access_tokens
    ORDER BY created_at DESC
  `).all();

  const merged = [];
  for (const row of accessRows) {
    const rt = rtByAccessId.get(row.id) || null;
    const accessActive = row.revoked_at === null && (row.expires_at === null || row.expires_at > now);
    const refreshActive = Boolean(rt && rt.revoked_at === null && rt.expires_at > now);
    const active = accessActive || refreshActive;
    const status = accessActive
      ? 'active'
      : refreshActive
        ? 'active_refresh_only'
        : row.revoked_at !== null
          ? 'revoked'
          : 'expired';
    const combinedScopes = refreshActive
      ? [...new Set([...parseScopesField(row.scopes), ...parseScopesField(rt.scopes_json)])]
      : parseScopesField(row.scopes);
    merged.push({
      id: row.id,
      kind: row.kind || 'manual_agent',
      label: row.label,
      scopes: combinedScopes,
      default_submitted_by: row.default_submitted_by,
      client_id: row.client_id || null,
      user_id: row.user_id || null,
      resource: row.resource || '',
      created_at: row.created_at,
      last_used_at: row.last_used_at ?? null,
      expires_at: row.expires_at ?? null,
      revoked_at: row.revoked_at ?? null,
      refresh_token_id: rt ? rt.id : null,
      refresh_expires_at: rt ? rt.expires_at : null,
      refresh_revoked_at: rt ? rt.revoked_at : null,
      active,
      status,
    });
  }

  for (const rt of orphanRefreshRows) {
    const refreshActive = rt.revoked_at === null && rt.expires_at > now;
    merged.push({
      id: rt.id,
      kind: 'oauth_agent',
      label: rt.label,
      scopes: parseScopesField(rt.scopes_json),
      default_submitted_by: rt.default_submitted_by,
      client_id: rt.client_id || null,
      user_id: rt.user_id || null,
      resource: rt.resource || '',
      created_at: rt.created_at,
      last_used_at: null,
      expires_at: null,
      revoked_at: rt.revoked_at ?? null,
      refresh_token_id: rt.id,
      refresh_expires_at: rt.expires_at,
      refresh_revoked_at: rt.revoked_at ?? null,
      active: refreshActive,
      status: refreshActive ? 'active_refresh_only' : (rt.revoked_at !== null ? 'revoked' : 'expired'),
    });
  }

  merged.sort((a, b) => Number(b.created_at || 0) - Number(a.created_at || 0));
  const output = flags['active-only'] ? merged.filter(r => r.active) : merged;
  console.log(JSON.stringify(output, null, 2));
} else if (cmd === 'revoke') {
  const id = (flags.id || '').trim();
  if (!id) {
    console.error('--id is required');
    process.exit(1);
  }
  const now = Date.now();
  const hasRefreshTable = Boolean(
    db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'oauth_refresh_tokens'").get(),
  );
  const outcome = withImmediateTx(db, () => {
    let accessRevoked = db.prepare('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, id).changes;
    let refreshRevoked = 0;
    if (hasRefreshTable) {
      const linked = db.prepare(
        'SELECT access_token_id FROM oauth_refresh_tokens WHERE (id = ? OR access_token_id = ?) AND access_token_id IS NOT NULL',
      ).all(id, id);
      refreshRevoked = db.prepare(
        'UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE (access_token_id = ? OR id = ?) AND revoked_at IS NULL',
      ).run(now, id, id).changes;
      const revokeLinkedAccess = db.prepare('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL');
      for (const row of linked) {
        if (row.access_token_id && row.access_token_id !== id) {
          accessRevoked += revokeLinkedAccess.run(now, row.access_token_id).changes;
        }
      }
    }
    return {
      ok: accessRevoked > 0 || refreshRevoked > 0,
      id,
      access_tokens_revoked: accessRevoked,
      refresh_tokens_revoked: refreshRevoked,
    };
  });
  console.log(JSON.stringify(outcome));
} else if (cmd === 'arm-reset') {
  if (!isOwnerInitializedInDb(db)) {
    db.close();
    console.error('Error: cannot arm-reset before owner account is initialized (use arm-setup for first-boot setup).');
    process.exit(1);
  }
  const parsedMin = Number(flags.minutes ?? 20);
  const minutes = Number.isFinite(parsedMin) ? Math.max(1, Math.min(60, parsedMin)) : 20;
  const keepManualTokens = Boolean(flags['keep-manual-tokens']);
  const expiresAt = Date.now() + Math.round(minutes * 60 * 1000);
  const rawResetToken = `arrst_${randomBytes(32).toString('base64url')}`;
  const tokenHash = createHash('sha256').update(rawResetToken).digest('hex');
  withImmediateTx(db, () => {
    const upsertMeta = db.prepare(`
      INSERT INTO server_meta (key, value) VALUES (?, ?)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value
    `);
    upsertMeta.run('owner_password_reset_expires_at', String(expiresAt));
    upsertMeta.run('owner_password_reset_token_hash', tokenHash);
    upsertMeta.run('owner_password_reset_attempts', '0');
    upsertMeta.run('owner_password_reset_keep_manual_tokens', keepManualTokens ? '1' : '0');
  });
  console.log(JSON.stringify({
    ok: true,
    mode: 'single_use_web_reset',
    expires_at: expiresAt,
    minutes,
    manual_token_policy: keepManualTokens ? 'keep' : 'revoke',
    reset_token: rawResetToken,
  }));
} else if (cmd === 'arm-setup') {
  if (isOwnerInitializedInDb(db)) {
    db.close();
    console.error('Error: owner account is already initialized; arm-setup is only valid before first-boot registration (use arm-reset to reset password).');
    process.exit(1);
  }
  const rawSetupToken = `arsetup_${randomBytes(32).toString('base64url')}`;
  const tokenHash = createHash('sha256').update(rawSetupToken).digest('hex');
  db.prepare(`
    INSERT INTO server_meta (key, value) VALUES ('owner_setup_token_hash', ?)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value
  `).run(tokenHash);
  console.log(JSON.stringify({
    ok: true,
    mode: 'first_boot_setup_token',
    setup_token: rawSetupToken,
  }));
}

db.close();
