// ==============================================================================
// GunplaSet Cloudflare Worker Backend API (v2.0 - Hardened Security & Privacy)
// Security: Local RS256 JWKS Verification (aud/iss/exp/email_verified),
//           Strict Origin Allowlist CORS, Parameterized D1 SQL, Atomic Deletion,
//           Constant-Time Admin Secret Auth, CSV Formula Injection Sanitization.
// ==============================================================================

const DEFAULT_GOOGLE_CLIENT_ID = '60160807090-q7io7t68gef3k64hd9pcdfsl5hc2pnhi.apps.googleusercontent.com';
const PRIVACY_POLICY_VERSION = 'v2.0';

const ALLOWED_ORIGINS = new Set([
  'https://gunplaset.arglobe.workers.dev',
  'https://gunplaset.com',
  'https://www.gunplaset.com',
  'http://localhost:8787',
  'http://127.0.0.1:8787'
]);

const ALLOWED_COUNTRIES = new Set(['KR', 'JP', 'US', 'CA', 'GB', 'FR', 'DE', 'TW', 'HK', 'SG', 'AU', 'OT']);
const ALLOWED_AGE_GROUPS = new Set(['10s', '20s', '30s', '40s', '50s', '50s+', '60s+']);
const ALLOWED_GENDERS = new Set(['M', 'F', 'U']);

let cachedJwks = null;
let cachedJwksExpiresAt = 0;
let schemaInitialized = false;

function getCorsHeaders(request) {
  const origin = request.headers.get('Origin') || '';
  const headers = {
    'Access-Control-Allow-Methods': 'GET, POST, DELETE, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, Authorization',
    'Vary': 'Origin',
    'X-Content-Type-Options': 'nosniff'
  };
  if (ALLOWED_ORIGINS.has(origin)) {
    headers['Access-Control-Allow-Origin'] = origin;
  }
  return headers;
}

function isOriginAllowedForMutation(request) {
  const origin = request.headers.get('Origin');
  // Same-origin or non-browser direct calls without Origin header
  if (!origin) return true;
  return ALLOWED_ORIGINS.has(origin);
}

function jsonResponse(request, bodyObj, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(bodyObj), {
    status,
    headers: {
      ...getCorsHeaders(request),
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ...extraHeaders
    }
  });
}

function base64UrlToUint8Array(b64url) {
  const b64 = b64url.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (b64url.length % 4)) % 4);
  const raw = atob(b64);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

function base64UrlToJson(b64url) {
  const bytes = base64UrlToUint8Array(b64url);
  return JSON.parse(new TextDecoder().decode(bytes));
}

async function getGoogleJwks() {
  const now = Date.now();
  if (cachedJwks && now < cachedJwksExpiresAt) {
    return cachedJwks;
  }
  const res = await fetch('https://www.googleapis.com/oauth2/v3/certs');
  if (!res.ok) throw new Error('Failed to fetch Google JWKS');
  const data = await res.json();
  const cc = res.headers.get('Cache-Control') || '';
  const maxAgeMatch = cc.match(/max-age=(\d+)/i);
  const maxAgeSec = maxAgeMatch ? Math.min(Math.max(parseInt(maxAgeMatch[1], 10), 300), 86400) : 3600;
  cachedJwks = data.keys || [];
  cachedJwksExpiresAt = now + maxAgeSec * 1000;
  return cachedJwks;
}

// Local RS256 Google ID Token Verification (aud, iss, exp, email_verified)
async function verifyGoogleToken(idToken, env) {
  if (!idToken || typeof idToken !== 'string') return null;
  const parts = idToken.split('.');
  if (parts.length !== 3) return null;

  try {
    const header = base64UrlToJson(parts[0]);
    const payload = base64UrlToJson(parts[1]);
    if (header.alg !== 'RS256' || !header.kid) return null;

    const expectedAud = (env && env.GOOGLE_CLIENT_ID) ? env.GOOGLE_CLIENT_ID : DEFAULT_GOOGLE_CLIENT_ID;
    const nowSec = Math.floor(Date.now() / 1000);

    if (payload.aud !== expectedAud) return null;
    if (payload.iss !== 'https://accounts.google.com' && payload.iss !== 'accounts.google.com') return null;
    if (typeof payload.exp !== 'number' || payload.exp <= nowSec) return null;
    if (!payload.sub || payload.email_verified !== true) return null;

    let keys = await getGoogleJwks();
    let jwk = keys.find(k => k.kid === header.kid);
    if (!jwk) {
      // Force refresh once in case Google rotated signing keys
      cachedJwks = null;
      keys = await getGoogleJwks();
      jwk = keys.find(k => k.kid === header.kid);
      if (!jwk) return null;
    }

    const cryptoKey = await crypto.subtle.importKey(
      'jwk',
      jwk,
      { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
      false,
      ['verify']
    );

    const signingInput = new TextEncoder().encode(parts[0] + '.' + parts[1]);
    const signature = base64UrlToUint8Array(parts[2]);
    const valid = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', cryptoKey, signature, signingInput);
    if (!valid) return null;

    return {
      userId: String(payload.sub),
      email: String(payload.email || ''),
      name: String(payload.name || ''),
      picture: String(payload.picture || ''),
      iat: typeof payload.iat === 'number' ? payload.iat : 0
    };
  } catch (err) {
    console.error('Google Token Verification Error:', err);
    return null;
  }
}

function timingSafeStringEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const enc = new TextEncoder();
  const bufA = enc.encode(a);
  const bufB = enc.encode(b);
  if (bufA.byteLength !== bufB.byteLength) return false;
  if (typeof crypto.subtle.timingSafeEqual === 'function') {
    return crypto.subtle.timingSafeEqual(bufA, bufB);
  }
  let diff = 0;
  for (let i = 0; i < bufA.byteLength; i++) diff |= (bufA[i] ^ bufB[i]);
  return diff === 0;
}

// Fail-closed Admin authorization strictly via Cloudflare Worker Secrets
function isAdminUser(verifiedUser, env) {
  if (!verifiedUser || !env) return false;
  const secretEmail = (env.ADMIN_EMAIL || '').trim().toLowerCase();
  const secretSub = (env.ADMIN_GOOGLE_SUB || '').trim();
  if (!secretEmail && !secretSub) return false;

  const emailMatch = secretEmail ? timingSafeStringEqual(verifiedUser.email.trim().toLowerCase(), secretEmail) : true;
  const subMatch = secretSub ? timingSafeStringEqual(verifiedUser.userId.trim(), secretSub) : true;
  return emailMatch && subMatch;
}

function sanitizeText(val, maxLen) {
  if (typeof val !== 'string') return '';
  return val.replace(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/g, '').trim().slice(0, maxLen);
}

function escapeCsvCell(val) {
  let str = val === null || val === undefined ? '' : String(val);
  str = str.replace(/\r\n|\r|\n/g, ' ');
  // CSV Formula Injection Defense (DDE / Excel / Sheets)
  if (/^[\s\t\r]*[=+\-@]/.test(str) || str.startsWith('\t') || str.startsWith('\r')) {
    str = "'" + str;
  }
  return '"' + str.replace(/"/g, '""') + '"';
}

async function readJsonWithLimit(request, maxBytes) {
  const raw = await request.text();
  if (new TextEncoder().encode(raw).byteLength > maxBytes) {
    throw new Error('PAYLOAD_TOO_LARGE');
  }
  return raw ? JSON.parse(raw) : {};
}

async function ensureSchema(db) {
  if (schemaInitialized || !db) return;
  await db.batch([
    db.prepare(`CREATE TABLE IF NOT EXISTS users (
      user_id TEXT PRIMARY KEY,
      email TEXT,
      country TEXT DEFAULT 'KR',
      region TEXT DEFAULT '',
      age_group TEXT DEFAULT '30s',
      gender TEXT DEFAULT 'U',
      privacy_agreed_at TIMESTAMP,
      privacy_policy_version TEXT DEFAULT '',
      email_opt_in INTEGER NOT NULL DEFAULT 0,
      email_opt_in_at TIMESTAMP,
      email_opt_out_at TIMESTAMP,
      email_consent_reconfirmed_at TIMESTAMP,
      supporter_note TEXT NOT NULL DEFAULT '',
      supporter_note_updated_at TIMESTAMP,
      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    )`),
    db.prepare(`CREATE TABLE IF NOT EXISTS user_collections (
      user_id TEXT PRIMARY KEY,
      collection_data TEXT NOT NULL,
      total_owned_count INTEGER DEFAULT 0,
      wishlist_count INTEGER DEFAULT 0,
      updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
      FOREIGN KEY(user_id) REFERENCES users(user_id) ON DELETE CASCADE
    )`),
    db.prepare(`CREATE TABLE IF NOT EXISTS global_kit_stats (
      kit_id TEXT PRIMARY KEY,
      owned_user_count INTEGER DEFAULT 0,
      wishlist_user_count INTEGER DEFAULT 0,
      updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
    )`),
    db.prepare(`CREATE INDEX IF NOT EXISTS idx_users_country ON users(country)`),
    db.prepare(`CREATE INDEX IF NOT EXISTS idx_users_age ON users(age_group)`),
    db.prepare(`CREATE INDEX IF NOT EXISTS idx_collections_owned ON user_collections(total_owned_count)`)
  ]);

  // Safe idempotent migration for existing tables missing new v2.0 columns
  const colsRes = await db.prepare('PRAGMA table_info(users)').all();
  const existingCols = new Set((colsRes.results || []).map(c => c.name));
  const migrations = [
    ['privacy_agreed_at', 'ALTER TABLE users ADD COLUMN privacy_agreed_at TIMESTAMP'],
    ['privacy_policy_version', "ALTER TABLE users ADD COLUMN privacy_policy_version TEXT DEFAULT ''"],
    ['email_opt_in', 'ALTER TABLE users ADD COLUMN email_opt_in INTEGER NOT NULL DEFAULT 0'],
    ['email_opt_in_at', 'ALTER TABLE users ADD COLUMN email_opt_in_at TIMESTAMP'],
    ['email_opt_out_at', 'ALTER TABLE users ADD COLUMN email_opt_out_at TIMESTAMP'],
    ['email_consent_reconfirmed_at', 'ALTER TABLE users ADD COLUMN email_consent_reconfirmed_at TIMESTAMP'],
    ['supporter_note', "ALTER TABLE users ADD COLUMN supporter_note TEXT NOT NULL DEFAULT ''"],
    ['supporter_note_updated_at', 'ALTER TABLE users ADD COLUMN supporter_note_updated_at TIMESTAMP']
  ];
  for (const [colName, sql] of migrations) {
    if (!existingCols.has(colName)) {
      await db.prepare(sql).run();
    }
  }
  await db.prepare('CREATE INDEX IF NOT EXISTS idx_users_optin ON users(email_opt_in)').run();
  schemaInitialized = true;
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);

    // Non-API requests fall back cleanly to Cloudflare Static Assets (0ms CDN)
    if (!url.pathname.startsWith('/api/')) {
      if (env && env.ASSETS) {
        return env.ASSETS.fetch(request);
      }
      return new Response('Not Found', { status: 404 });
    }

    // 1. CORS Preflight
    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: getCorsHeaders(request) });
    }

    // Enforce Origin Allowlist on state-changing API calls
    if ((request.method === 'POST' || request.method === 'DELETE') && !isOriginAllowedForMutation(request)) {
      return jsonResponse(request, { error: 'Forbidden Origin' }, 403);
    }

    // 2. Health & Infrastructure Status Check (GET /api/health)
    if (url.pathname === '/api/health' && request.method === 'GET') {
      return jsonResponse(request, {
        status: 'ok',
        dbBound: Boolean(env && env.DB),
        policyVersion: PRIVACY_POLICY_VERSION,
        time: new Date().toISOString()
      });
    }

    // 3. User Authentication & Onboarding (POST /api/auth/google)
    if (url.pathname === '/api/auth/google' && request.method === 'POST') {
      try {
        const body = await readJsonWithLimit(request, 8192);
        const verifiedUser = await verifyGoogleToken(body.id_token, env);
        if (!verifiedUser) {
          return jsonResponse(request, { error: 'Unauthorized: Invalid or Expired Google Token' }, 401);
        }

        const isAdmin = isAdminUser(verifiedUser, env);

        if (!env || !env.DB) {
          return jsonResponse(request, {
            success: true,
            mode: 'local_only',
            isAdmin,
            user: { userId: verifiedUser.userId, email: verifiedUser.email, name: verifiedUser.name, picture: verifiedUser.picture },
            profile: null
          });
        }

        await ensureSchema(env.DB);

        const existing = await env.DB.prepare(
          'SELECT user_id, email, country, region, age_group, gender, privacy_agreed_at, privacy_policy_version, email_opt_in, email_opt_in_at, supporter_note FROM users WHERE user_id = ?'
        ).bind(verifiedUser.userId).first();

        if (body.onboarding && typeof body.onboarding === 'object') {
          const ob = body.onboarding;
          const country = ALLOWED_COUNTRIES.has(ob.country) ? ob.country : 'KR';
          const region = sanitizeText(ob.region || '', 64);
          const ageGroup = ALLOWED_AGE_GROUPS.has(ob.age_group) ? ob.age_group : '30s';
          const gender = ALLOWED_GENDERS.has(ob.gender) ? ob.gender : 'U';
          const privacyAgreed = ob.privacy_agreed === true;
          const emailOptIn = ob.email_opt_in === true ? 1 : 0;
          const supporterNote = sanitizeText(ob.supporter_note || '', 200);

          if (!existing && !privacyAgreed) {
            return jsonResponse(request, { error: 'Privacy policy agreement is required' }, 400);
          }

          const prevOptIn = existing ? Number(existing.email_opt_in || 0) : 0;
          const optInAtSql = (emailOptIn === 1 && prevOptIn === 0)
            ? 'CURRENT_TIMESTAMP'
            : (existing && existing.email_opt_in_at ? '?' : 'NULL');
          const optOutAtSql = (emailOptIn === 0 && prevOptIn === 1) ? 'CURRENT_TIMESTAMP' : 'NULL';

          await env.DB.prepare(`
            INSERT INTO users (
              user_id, email, country, region, age_group, gender,
              privacy_agreed_at, privacy_policy_version,
              email_opt_in, email_opt_in_at, email_opt_out_at,
              supporter_note, supporter_note_updated_at, updated_at
            )
            VALUES (
              ?, ?, ?, ?, ?, ?,
              CASE WHEN ? = 1 THEN CURRENT_TIMESTAMP ELSE NULL END,
              CASE WHEN ? = 1 THEN ? ELSE '' END,
              ?,
              CASE WHEN ? = 1 THEN CURRENT_TIMESTAMP ELSE NULL END,
              NULL,
              ?,
              CASE WHEN ? != '' THEN CURRENT_TIMESTAMP ELSE NULL END,
              CURRENT_TIMESTAMP
            )
            ON CONFLICT(user_id) DO UPDATE SET
              email = excluded.email,
              country = excluded.country,
              region = excluded.region,
              age_group = excluded.age_group,
              gender = excluded.gender,
              privacy_agreed_at = COALESCE(users.privacy_agreed_at, excluded.privacy_agreed_at),
              privacy_policy_version = CASE WHEN excluded.privacy_policy_version != '' THEN excluded.privacy_policy_version ELSE users.privacy_policy_version END,
              email_opt_in = excluded.email_opt_in,
              email_opt_in_at = CASE WHEN excluded.email_opt_in = 1 AND users.email_opt_in = 0 THEN CURRENT_TIMESTAMP ELSE users.email_opt_in_at END,
              email_opt_out_at = CASE WHEN excluded.email_opt_in = 0 AND users.email_opt_in = 1 THEN CURRENT_TIMESTAMP ELSE users.email_opt_out_at END,
              supporter_note = excluded.supporter_note,
              supporter_note_updated_at = CASE WHEN excluded.supporter_note != users.supporter_note THEN CURRENT_TIMESTAMP ELSE users.supporter_note_updated_at END,
              updated_at = CURRENT_TIMESTAMP
          `).bind(
            verifiedUser.userId,
            verifiedUser.email,
            country,
            region,
            ageGroup,
            gender,
            privacyAgreed ? 1 : 0,
            privacyAgreed ? 1 : 0,
            PRIVACY_POLICY_VERSION,
            emailOptIn,
            emailOptIn,
            supporterNote,
            supporterNote
          ).run();
        }

        const profile = await env.DB.prepare(
          'SELECT user_id, email, country, region, age_group, gender, privacy_agreed_at, privacy_policy_version, email_opt_in, email_opt_in_at, supporter_note FROM users WHERE user_id = ?'
        ).bind(verifiedUser.userId).first();

        return jsonResponse(request, {
          success: true,
          mode: 'd1',
          isAdmin,
          profile: profile || null,
          user: { userId: verifiedUser.userId, email: verifiedUser.email, name: verifiedUser.name, picture: verifiedUser.picture }
        });
      } catch (e) {
        if (e && e.message === 'PAYLOAD_TOO_LARGE') {
          return jsonResponse(request, { error: 'Payload Too Large' }, 413);
        }
        console.error('Auth API Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 4. Update Email Opt-In / Supporter Note Preferences (POST /api/user/preferences)
    if (url.pathname === '/api/user/preferences' && request.method === 'POST') {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }

      if (!env || !env.DB) {
        return jsonResponse(request, { success: true, mode: 'local_only' });
      }

      try {
        await ensureSchema(env.DB);
        const body = await readJsonWithLimit(request, 4096);
        const hasOptIn = typeof body.email_opt_in === 'boolean';
        const hasNote = typeof body.supporter_note === 'string';

        if (!hasOptIn && !hasNote) {
          return jsonResponse(request, { error: 'No preference fields provided' }, 400);
        }

        await env.DB.prepare(
          'INSERT OR IGNORE INTO users (user_id, email) VALUES (?, ?)'
        ).bind(verifiedUser.userId, verifiedUser.email).run();

        if (hasOptIn) {
          const optVal = body.email_opt_in ? 1 : 0;
          await env.DB.prepare(`
            UPDATE users
            SET email = ?,
                email_opt_in = ?,
                email_opt_in_at = CASE WHEN ? = 1 THEN CURRENT_TIMESTAMP ELSE email_opt_in_at END,
                email_opt_out_at = CASE WHEN ? = 0 THEN CURRENT_TIMESTAMP ELSE email_opt_out_at END,
                updated_at = CURRENT_TIMESTAMP
            WHERE user_id = ?
          `).bind(verifiedUser.email, optVal, optVal, optVal, verifiedUser.userId).run();
        }

        if (hasNote) {
          const cleanNote = sanitizeText(body.supporter_note, 200);
          await env.DB.prepare(`
            UPDATE users
            SET supporter_note = ?,
                supporter_note_updated_at = CURRENT_TIMESTAMP,
                updated_at = CURRENT_TIMESTAMP
            WHERE user_id = ?
          `).bind(cleanNote, verifiedUser.userId).run();
        }

        const profile = await env.DB.prepare(
          'SELECT user_id, email, country, region, age_group, gender, privacy_agreed_at, privacy_policy_version, email_opt_in, email_opt_in_at, supporter_note FROM users WHERE user_id = ?'
        ).bind(verifiedUser.userId).first();

        return jsonResponse(request, { success: true, mode: 'd1', profile });
      } catch (e) {
        if (e && e.message === 'PAYLOAD_TOO_LARGE') {
          return jsonResponse(request, { error: 'Payload Too Large' }, 413);
        }
        console.error('Preferences API Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 5. Get User Collection (GET /api/collection)
    if (url.pathname === '/api/collection' && request.method === 'GET') {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }

      if (!env || !env.DB) {
        return jsonResponse(request, { success: true, mode: 'local_only', collection: {}, updatedAt: null });
      }

      try {
        await ensureSchema(env.DB);
        const row = await env.DB.prepare(
          'SELECT collection_data, total_owned_count, wishlist_count, updated_at FROM user_collections WHERE user_id = ?'
        ).bind(verifiedUser.userId).first();

        let parsed = {};
        if (row && row.collection_data) {
          try { parsed = JSON.parse(row.collection_data); } catch (_) { parsed = {}; }
        }

        return jsonResponse(request, {
          success: true,
          collection: parsed,
          updatedAt: row ? row.updated_at : null
        });
      } catch (e) {
        console.error('Get Collection Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 6. Sync User Collection (POST /api/collection/sync) - IDOR & FK Immune
    if (url.pathname === '/api/collection/sync' && request.method === 'POST') {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }

      if (!env || !env.DB) {
        return jsonResponse(request, { success: true, mode: 'local_only' });
      }

      try {
        await ensureSchema(env.DB);
        const body = await readJsonWithLimit(request, 262144); // 256 KB cap
        const collection = (body.collection && typeof body.collection === 'object' && !Array.isArray(body.collection)) ? body.collection : {};
        const collectionJson = JSON.stringify(collection);

        let totalOwned = 0;
        let wishlistCount = 0;
        for (const k of Object.keys(collection)) {
          if (!Object.prototype.hasOwnProperty.call(collection, k)) continue;
          const item = collection[k];
          if (item && typeof item === 'object') {
            const b = Number.isInteger(item.backlog) && item.backlog > 0 ? Math.min(item.backlog, 999) : 0;
            const p = Number.isInteger(item.inProgress) && item.inProgress > 0 ? Math.min(item.inProgress, 999) : 0;
            const u = Number.isInteger(item.built) && item.built > 0 ? Math.min(item.built, 999) : 0;
            totalOwned += (b + p + u);
            if (item.wishlist === true) wishlistCount++;
          }
        }

        await env.DB.batch([
          env.DB.prepare('INSERT OR IGNORE INTO users (user_id, email) VALUES (?, ?)').bind(verifiedUser.userId, verifiedUser.email),
          env.DB.prepare(`
            INSERT INTO user_collections (user_id, collection_data, total_owned_count, wishlist_count, updated_at)
            VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP)
            ON CONFLICT(user_id) DO UPDATE SET
              collection_data = excluded.collection_data,
              total_owned_count = excluded.total_owned_count,
              wishlist_count = excluded.wishlist_count,
              updated_at = CURRENT_TIMESTAMP
          `).bind(verifiedUser.userId, collectionJson, totalOwned, wishlistCount)
        ]);

        return jsonResponse(request, { success: true, totalOwned, wishlistCount });
      } catch (e) {
        if (e && e.message === 'PAYLOAD_TOO_LARGE') {
          return jsonResponse(request, { error: 'Payload Too Large' }, 413);
        }
        console.error('Sync Collection Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 7. Atomic Account & Data Deletion (POST/DELETE /api/user/delete) - PIPA / GDPR Compliant
    if (url.pathname === '/api/user/delete' && (request.method === 'POST' || request.method === 'DELETE')) {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }

      if (!env || !env.DB) {
        return jsonResponse(request, { success: true, mode: 'local_only', message: 'Local-only mode' });
      }

      try {
        await ensureSchema(env.DB);
        await env.DB.batch([
          env.DB.prepare('DELETE FROM user_collections WHERE user_id = ?').bind(verifiedUser.userId),
          env.DB.prepare('DELETE FROM users WHERE user_id = ?').bind(verifiedUser.userId)
        ]);

        return jsonResponse(request, { success: true, message: 'Account and all personal data permanently deleted' });
      } catch (e) {
        console.error('Account Deletion Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 8. Admin-Only Opt-In Subscribers & Supporters CSV Export (GET /api/admin/subscribers)
    if (url.pathname === '/api/admin/subscribers' && request.method === 'GET') {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }
      if (!isAdminUser(verifiedUser, env)) {
        return jsonResponse(request, { error: 'Forbidden' }, 403);
      }
      if (!env || !env.DB) {
        return jsonResponse(request, { error: 'Database not bound' }, 503);
      }

      try {
        await ensureSchema(env.DB);
        const rows = await env.DB.prepare(`
          SELECT email, country, region, age_group, email_opt_in, email_opt_in_at, supporter_note, supporter_note_updated_at, created_at
          FROM users
          WHERE email_opt_in = 1 OR (supporter_note IS NOT NULL AND supporter_note != '')
          ORDER BY COALESCE(email_opt_in_at, created_at) DESC
        `).all();

        const headerCols = ['email', 'country', 'region', 'age_group', 'email_opt_in', 'email_opt_in_at', 'supporter_note', 'supporter_note_updated_at', 'created_at'];
        const csvLines = [headerCols.map(escapeCsvCell).join(',')];
        for (const r of (rows.results || [])) {
          csvLines.push([
            r.email,
            r.country,
            r.region,
            r.age_group,
            r.email_opt_in,
            r.email_opt_in_at,
            r.supporter_note,
            r.supporter_note_updated_at,
            r.created_at
          ].map(escapeCsvCell).join(','));
        }

        const dateStamp = new Date().toISOString().slice(0, 10).replace(/-/g, '');
        const csvPayload = '\uFEFF' + csvLines.join('\r\n');

        return new Response(csvPayload, {
          status: 200,
          headers: {
            ...getCorsHeaders(request),
            'Content-Type': 'text/csv; charset=utf-8',
            'Content-Disposition': `attachment; filename="gunplaset_subscribers_${dateStamp}.csv"`,
            'Cache-Control': 'no-store, no-cache, must-revalidate, private'
          }
        });
      } catch (e) {
        console.error('Admin Subscribers Export Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 8.5. Admin-Only Live Member Stats (GET /api/admin/stats) - Zero PII
    if (url.pathname === '/api/admin/stats' && request.method === 'GET') {
      const authHeader = request.headers.get('Authorization') || '';
      const token = authHeader.replace(/^Bearer\s+/i, '');
      const verifiedUser = await verifyGoogleToken(token, env);
      if (!verifiedUser) {
        return jsonResponse(request, { error: 'Unauthorized' }, 401);
      }
      if (!isAdminUser(verifiedUser, env)) {
        return jsonResponse(request, { error: 'Forbidden' }, 403);
      }
      if (!env || !env.DB) {
        return jsonResponse(request, { error: 'Database not bound' }, 503);
      }

      try {
        await ensureSchema(env.DB);
        const [totalRes, recentRes, optInRes, activeRes, countryRes] = await env.DB.batch([
          env.DB.prepare('SELECT COUNT(*) as count FROM users'),
          env.DB.prepare("SELECT COUNT(*) as count FROM users WHERE created_at >= datetime('now', '-7 days')"),
          env.DB.prepare('SELECT COUNT(*) as count FROM users WHERE email_opt_in = 1'),
          env.DB.prepare('SELECT COUNT(*) as count FROM user_collections WHERE total_owned_count > 0'),
          env.DB.prepare('SELECT country, COUNT(*) as count FROM users GROUP BY country ORDER BY count DESC LIMIT 5')
        ]);

        return jsonResponse(request, {
          success: true,
          totalUsers: (totalRes.results && totalRes.results[0]) ? Number(totalRes.results[0].count || 0) : 0,
          recent7dUsers: (recentRes.results && recentRes.results[0]) ? Number(recentRes.results[0].count || 0) : 0,
          optInUsers: (optInRes.results && optInRes.results[0]) ? Number(optInRes.results[0].count || 0) : 0,
          activeCollectors: (activeRes.results && activeRes.results[0]) ? Number(activeRes.results[0].count || 0) : 0,
          countryDistribution: countryRes.results || [],
          checkedAt: new Date().toISOString()
        }, 200, {
          'Cache-Control': 'no-store, no-cache, must-revalidate, private'
        });
      } catch (e) {
        console.error('Admin Stats Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // 9. Global Anonymized Big Data Stats (GET /api/stats/rankings) - Zero PII
    if (url.pathname === '/api/stats/rankings' && request.method === 'GET') {
      if (!env || !env.DB) {
        return jsonResponse(request, {
          success: true,
          mode: 'local_only',
          totalUsers: 1,
          countryDistribution: [{ country: 'KR', count: 1 }],
          ageDistribution: [{ age_group: '30s', count: 1 }]
        });
      }

      try {
        await ensureSchema(env.DB);
        const [totalRes, countryRes, ageRes] = await env.DB.batch([
          env.DB.prepare('SELECT COUNT(*) as count FROM users'),
          env.DB.prepare('SELECT country, COUNT(*) as count FROM users GROUP BY country ORDER BY count DESC LIMIT 10'),
          env.DB.prepare('SELECT age_group, COUNT(*) as count FROM users GROUP BY age_group ORDER BY count DESC')
        ]);

        const totalUsers = (totalRes.results && totalRes.results[0]) ? totalRes.results[0].count : 0;
        return jsonResponse(request, {
          success: true,
          totalUsers,
          countryDistribution: countryRes.results || [],
          ageDistribution: ageRes.results || []
        });
      } catch (e) {
        console.error('Stats Rankings Error:', e);
        return jsonResponse(request, { error: 'Internal Server Error' }, 500);
      }
    }

    // Default API 404
    return jsonResponse(request, { error: 'Endpoint Not Found' }, 404);
  }
};
