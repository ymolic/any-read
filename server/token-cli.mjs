#!/usr/bin/env node
/**
 * Access Token management CLI for anyread-server.
 * Stores ONLY sha256(token) in SQLite. Plaintext token is printed once on creation.
 *
 * Usage:
 *   node token-cli.mjs create --label claude-agent --scopes ingest,read --submitted-by claude [--db ./data/anyread.sqlite]
 *   node token-cli.mjs list [--db ./data/anyread.sqlite]
 *   node token-cli.mjs revoke --id <token-id> [--db ./data/anyread.sqlite]
 *   node token-cli.mjs arm-reset [--minutes 20] [--keep-manual-tokens] [--db ./data/anyread.sqlite]
 *   node token-cli.mjs arm-setup [--db ./data/anyread.sqlite]
 */
import { DatabaseSync } from 'node:sqlite';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';

process.umask(0o077);

function parseArgs(argv) {
  const cmd = argv[2];
  const flags = {};
  for (let i = 3; i < argv.length; i++) {
    if (argv[i].startsWith('--')) {
      const k = argv[i].slice(2);
      const v = argv[i + 1] && !argv[i + 1].startsWith('--') ? argv[++i] : '1';
      flags[k] = v;
    }
  }
  return { cmd, flags };
}

function openDb(dbPath) {
  const full = resolve(dbPath || process.env.READ_DB || './data/anyread.sqlite');
  mkdirSync(dirname(full), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(full);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA busy_timeout = 5000;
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
      created_at INTEGER NOT NULL,
      last_used_at INTEGER,
      revoked_at INTEGER,
      kind TEXT NOT NULL DEFAULT 'manual_agent'
    );
  `);
  try { chmodSync(full, 0o600); } catch {}
  return db;
}

const { cmd, flags } = parseArgs(process.argv);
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
    INSERT INTO access_tokens (id, token_hash, label, scopes, default_submitted_by, created_at)
    VALUES (?, ?, ?, ?, ?, ?)
  `).run(id, tokenHash, label, JSON.stringify(scopes), submittedBy, Date.now());

  if (flags.json === '1') {
    console.log(JSON.stringify({ id, label, scopes, default_submitted_by: submittedBy, token: rawToken }));
  } else {
    console.log(`Created access token:`);
    console.log(`  id: ${id}`);
    console.log(`  label: ${label}`);
    console.log(`  scopes: ${scopes.join(',')}`);
    console.log(`  default_submitted_by: ${submittedBy}`);
    console.log(`  token (shown once): ${rawToken}`);
  }
} else if (cmd === 'list') {
  const rows = db.prepare(`
    SELECT id, label, scopes, default_submitted_by, created_at, last_used_at, revoked_at
    FROM access_tokens ORDER BY created_at DESC
  `).all();
  console.log(JSON.stringify(rows, null, 2));
} else if (cmd === 'revoke') {
  const id = (flags.id || '').trim();
  if (!id) {
    console.error('--id is required');
    process.exit(1);
  }
  const now = Date.now();
  const r = db.prepare('UPDATE access_tokens SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, id);
  const hasRefreshTable = Boolean(
    db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'oauth_refresh_tokens'").get(),
  );
  let refreshRevoked = 0;
  if (hasRefreshTable) {
    refreshRevoked = db.prepare(
      'UPDATE oauth_refresh_tokens SET revoked_at = ? WHERE (access_token_id = ? OR id = ?) AND revoked_at IS NULL',
    ).run(now, id, id).changes;
  }
  console.log(JSON.stringify({ ok: r.changes > 0 || refreshRevoked > 0, id, refresh_tokens_revoked: refreshRevoked }));
} else if (cmd === 'arm-reset') {
  const minutes = Math.max(1, Math.min(60, Number(flags.minutes || 20)));
  const keepManualTokens = flags['keep-manual-tokens'] === '1' || flags['keep-manual-tokens'] === 'true';
  const expiresAt = Date.now() + Math.round(minutes * 60 * 1000);
  const rawResetToken = `arrst_${randomBytes(32).toString('base64url')}`;
  const tokenHash = createHash('sha256').update(rawResetToken).digest('hex');
  db.exec('BEGIN IMMEDIATE');
  try {
    const upsertMeta = db.prepare(`
      INSERT INTO server_meta (key, value) VALUES (?, ?)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value
    `);
    upsertMeta.run('owner_password_reset_expires_at', String(expiresAt));
    upsertMeta.run('owner_password_reset_token_hash', tokenHash);
    upsertMeta.run('owner_password_reset_attempts', '0');
    upsertMeta.run('owner_password_reset_keep_manual_tokens', keepManualTokens ? '1' : '0');
    db.exec('COMMIT');
  } catch (err) {
    try { db.exec('ROLLBACK'); } catch {}
    throw err;
  }
  console.log(JSON.stringify({
    ok: true,
    mode: 'single_use_web_reset',
    expires_at: expiresAt,
    minutes,
    manual_token_policy: keepManualTokens ? 'keep' : 'revoke',
    reset_token: rawResetToken,
  }));
} else if (cmd === 'arm-setup') {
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
} else {
  console.error('Unknown command. Expected: create | list | revoke | arm-reset | arm-setup');
  process.exit(1);
}

db.close();
