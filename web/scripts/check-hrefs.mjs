// Guard: localePath() returns '' for app-only routes (defineI18nRoute
// false), rendering href-less links / dead navigations (P0 2026-12-02).
// App-only targets must use raw strings or { path } objects instead.
// Chained into `npm run i18n:check` (CI runs it).
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '../app');
const APP_PREFIXES = [
  '/login', '/signup', '/forgot-password', '/reset-password',
  '/verify-email', '/oauth', '/library', '/my-library', '/me',
  '/account', '/rights-center', '/checkout', '/partner', '/studio',
  '/admin', '/store', '/business/console', '/disputes', '/500',
];
const strCall = /localePath\((['"`])(\/[^'"`]*?)\1\)/g;
const namedCall = /localePath\(\{\s*name:\s*'(login|checkout)'/g;

function isAppOnly(p) {
  if (p === '/' || p === '/business') return false;
  return APP_PREFIXES.some(
    (x) => p === x || p.startsWith(x + '/') || p.startsWith(x + '?'),
  );
}

function* files(dir) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) yield* files(p);
    else if (/\.(vue|ts)$/.test(e.name)) yield p;
  }
}

let bad = 0;
for (const f of files(ROOT)) {
  const text = fs.readFileSync(f, 'utf8');
  // Skip intentional fallback idiom: localePath(x) || x.
  const clean = text.replace(/localePath\(([^()]|\([^()]*\))*\)\s*\|\|/g, '');
  for (const m of clean.matchAll(strCall)) {
    if (!m[2].includes('${') && isAppOnly(m[2])) {
      console.error(`HREF ${path.relative(ROOT, f)}: localePath('${m[2]}')`);
      bad += 1;
    }
  }
  for (const m of clean.matchAll(namedCall)) {
    console.error(`HREF ${path.relative(ROOT, f)}: localePath({ name: '${m[1]}' })`);
    bad += 1;
  }
}
if (bad > 0) {
  console.error(`check-hrefs FAIL: ${bad} raw localePath call(s) on app-only routes`);
  process.exit(1);
}
console.log('check-hrefs PASS');
