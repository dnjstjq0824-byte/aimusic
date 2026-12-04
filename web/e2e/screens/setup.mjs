// Provisions 5 harness roles on the LOCAL stack and resolves dynamic route ids.
// Writes web/e2e/screens/.auth.json (gitignored, local-only tokens). Never run against prod.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { API } from './config.mjs';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(DIR, '../../..');
const OUT = path.join(DIR, '.auth.json');
const PW = 'Harness123!x';
const STAMP = Date.now().toString(36);

async function api(method, p, token, body) {
  const res = await fetch(API + p, {
    method,
    headers: {
      'Content-Type': 'application/json',
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const json = await res.json().catch(() => ({}));
  return { status: res.status, json };
}

function psql(sql) {
  return execFileSync(
    'docker',
    ['compose', '-f', 'docker-compose.local.yml', 'exec', '-T', 'postgres', 'psql', '-U', 'avibe', '-d', 'avibe', '-At', '-c', sql],
    { cwd: ROOT, encoding: 'utf8' },
  ).trim();
}

async function clearGates(token) {
  await api('POST', '/auth/age-confirm', token, { ageConfirmed: true, birthYear: 1990 });
  const pend = await api('GET', '/legal/consents/pending', token);
  const items = pend.json?.data ?? [];
  for (const t of items) await api('POST', '/legal/consents', token, { termsId: t.id });
}

async function registerListener(tag) {
  const email = `harness-${STAMP}-${tag}@local.test`;
  const r = await api('POST', '/auth/register', null, {
    email, password: PW, displayName: `harness-${tag}`, ageConfirmed: true,
  });
  if (r.status !== 201) throw new Error(`register ${tag}: ${r.status} ${JSON.stringify(r.json)}`);
  psql(`UPDATE users SET email_verified_at=NOW() WHERE email='${email}';`);
  const l = await api('POST', '/auth/login', null, { email, password: PW });
  if (l.status !== 200) throw new Error(`login ${tag}: ${l.status}`);
  await clearGates(l.json.data.tokens.accessToken);
  return { email, id: l.json.data.user?.id ?? r.json.data?.id, tokens: l.json.data.tokens };
}

async function registerPartner(tag) {
  const email = `harness-${STAMP}-${tag}@local.test`;
  const r = await api('POST', '/auth/register/partner', null, {
    email, password: PW, displayName: `harness-${tag}`, company: `Harness ${tag}`, ageConfirmed: true,
  });
  if (r.status !== 201) throw new Error(`register ${tag}: ${r.status} ${JSON.stringify(r.json)}`);
  psql(`UPDATE users SET email_verified_at=NOW() WHERE email='${email}';`);
  const l = await api('POST', '/auth/login', null, { email, password: PW });
  if (l.status !== 200) throw new Error(`login ${tag}: ${l.status}`);
  await clearGates(l.json.data.tokens.accessToken);
  return { email, id: l.json.data.user?.id ?? r.json.data?.id, tokens: l.json.data.tokens };
}

function genBizno() {
  const w = [1, 3, 7, 1, 3, 7, 1, 3];
  const d = [1, 2, ...Array.from({ length: 7 }, () => Math.floor(Math.random() * 10))];
  let s = d.slice(0, 8).reduce((acc, v, i) => acc + v * w[i], 0);
  const p = d[8] * 5;
  s += Math.floor(p / 10) + (p % 10);
  d.push((10 - (s % 10)) % 10);
  return d.join('');
}

async function registerBusiness(tag) {
  // WI-N6: BUSINESS role + APPROVED profile (KR bizNo auto-approves).
  const email = `harness-${STAMP}-${tag}@local.test`;
  const r = await api('POST', '/auth/register/business', null, {
    email, password: PW, displayName: `harness-${tag}`, company: `Harness ${tag}`,
    bizNo: genBizno(), ageConfirmed: true,
  });
  if (r.status !== 201) throw new Error(`register ${tag}: ${r.status} ${JSON.stringify(r.json)}`);
  psql(`UPDATE users SET email_verified_at=NOW() WHERE email='${email}';`);
  const l = await api('POST', '/auth/login', null, { email, password: PW });
  if (l.status !== 200) throw new Error(`login ${tag}: ${l.status}`);
  await clearGates(l.json.data.tokens.accessToken);
  return { email, id: l.json.data.user?.id ?? r.json.data?.user?.id, tokens: l.json.data.tokens };
}

const listener = await registerListener('listener');
const creator = await registerPartner('creator');
const storePartner = await registerPartner('store');
const st = await api('POST', '/partner/stores', storePartner.tokens.accessToken, {
  businessNumber: genBizno(), storeName: 'Harness Store',
});
if (![200, 201].includes(st.status)) throw new Error(`store create: ${st.status} ${JSON.stringify(st.json)}`);
const business = await registerBusiness('business');
const bst = await api('POST', '/business/stores', business.tokens.accessToken, {
  businessNumber: genBizno(), storeName: 'Harness Biz Store', licenseCount: 2,
});
if (![200, 201].includes(bst.status)) throw new Error(`business store create: ${bst.status} ${JSON.stringify(bst.json)}`);
const admin = await registerListener('admin');
psql(`UPDATE users SET role='ADMIN' WHERE email='${admin.email}';`);
const relogin = await api('POST', '/auth/login', null, { email: admin.email, password: PW });
admin.tokens = relogin.json.data.tokens;

// Resolve dynamic ids from real local data.
const tracks = await api('GET', '/tracks?limit=50', listener.tokens.accessToken);
const items = tracks.json?.data?.items ?? tracks.json?.data ?? [];
// Prefer a READY track whose HLS objects really exist: psql-inserted
// fixtures (T14/T20) are READY but have no HLS, and bucket wipes orphan
// older SUCCEEDED jobs — either turns player evidence into 404 noise.
function s3info() {
  let port = '4566';
  let bucket = 'local-hls';
  try {
    for (const line of fs.readFileSync(path.join(ROOT, '.env'), 'utf8').split('\n')) {
      const m = line.match(/^(S3_PORT|S3_PUBLIC_HLS_BUCKET)=(.*)$/);
      if (m?.[1] === 'S3_PORT') port = m[2].trim() || port;
      if (m?.[1] === 'S3_PUBLIC_HLS_BUCKET') bucket = m[2].trim() || bucket;
    }
  } catch { /* defaults */ }
  return { port, bucket };
}
async function hasHls(trackId, prefix) {
  const jobs = psql(`SELECT COUNT(*) FROM transcoding_jobs WHERE track_id='${trackId}'::uuid AND status='SUCCEEDED';`);
  if (jobs === '0') return false;
  const { port, bucket } = s3info();
  const key = `${String(prefix || `hls/${trackId}`).replace(/^\/+|\/+$/g, '')}/master.m3u8`;
  try {
    const res = await fetch(`http://localhost:${port}/${bucket}/${key}`, { method: 'HEAD' });
    return res.ok;
  } catch {
    return false;
  }
}
let ready = null;
for (const t of items.filter((c) => c.status === 'READY')) {
  const prefix = psql(`SELECT COALESCE(hls_prefix,'') FROM tracks WHERE id='${t.id}'::uuid;`);
  if (await hasHls(t.id, prefix)) { ready = t; break; }
}
ready = ready ?? items.find((t) => t.status === 'READY') ?? items[0];
if (!ready) throw new Error('no tracks in local DB');
console.log(`track pick: ${ready.slug ?? ''}-${ready.shortId ?? ''} (${ready.title ?? ''})`);
const pl = await api('POST', '/playlists', listener.tokens.accessToken, { title: `Harness Pub ${STAMP}`, isPublic: true });
if (![200, 201].includes(pl.status)) throw new Error(`playlist create: ${pl.status}`);
const cert = psql('SELECT cert_number FROM track_certificates LIMIT 1;');
// S1 canonical params (slug-shortId) + bare short IDs for embeds.
const trackRow = psql(`SELECT slug || '|' || short_id FROM tracks WHERE id = '${ready.id}'::uuid;`).split('|');
const plRow = psql(`SELECT slug || '|' || short_id FROM playlists WHERE id = '${pl.json.data.id}'::uuid;`).split('|');
const creatorHandle = psql(`SELECT handle FROM users WHERE email = '${creator.email}';`);
if (!creatorHandle) throw new Error('creator handle missing (S1 auto-assign)');

const auth = {
  createdAt: new Date().toISOString(),
  roles: {
    listener: { email: listener.email, ...listener.tokens },
    creator: { email: creator.email, ...creator.tokens },
    storePartner: { email: storePartner.email, ...storePartner.tokens },
    business: { email: business.email, ...business.tokens },
    admin: { email: admin.email, ...admin.tokens },
  },
  ids: {
    track: `${trackRow[0]}-${trackRow[1]}`,
    trackShort: trackRow[1],
    playlist: `${plRow[0]}-${plRow[1]}`,
    playlistShort: plRow[1],
    creator: creatorHandle,
    cert: cert || 'AVB-0000',
  },
};
fs.writeFileSync(OUT, JSON.stringify(auth, null, 1));
console.log(`auth written: 5 roles, track=${auth.ids.track} playlist=${auth.ids.playlist} creator=${auth.ids.creator} cert=${auth.ids.cert}`);
