// Extra-viewport layout sweep: sizes the screen harness does not cover.
// d1280 (1280x800 desktop), t1024 (1024x768 tablet landscape),
// m375 (375x812 mobile). Guest + listener + admin roles, ko only.
// Collects: console/page errors, 4xx/5xx, broken images, hScroll,
// overflowers, 44px touch targets. Screenshots on defect only.
// Usage: node e2e/screens/setup.mjs && node e2e/audit/viewports.mjs [outDir]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from '@playwright/test';
import { WEB, API, MATRIX } from '../screens/config.mjs';
import { collectMetrics } from '../screens/collect.mjs';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(DIR, '../../..');
const AUTH = path.join(DIR, '../screens/.auth.json');
const OUT = process.argv[2] || path.join(ROOT, 'docs/handoff/audit-dec02/evidence/viewports');
fs.mkdirSync(OUT, { recursive: true });
if (!fs.existsSync(AUTH)) {
  console.error('missing ../screens/.auth.json — run setup.mjs first');
  process.exit(1);
}
const auth = JSON.parse(fs.readFileSync(AUTH, 'utf8'));
const fill = (p) => p
  .replace('{trackShort}', auth.ids.trackShort)
  .replace('{playlistShort}', auth.ids.playlistShort)
  .replace('{track}', auth.ids.track)
  .replace('{playlist}', auth.ids.playlist)
  .replace('{creator}', auth.ids.creator)
  .replace('{cert}', auth.ids.cert);

const VPS = {
  d1280: { width: 1280, height: 800, touch: false, mobile: false },
  t1024: { width: 1024, height: 768, touch: false, mobile: false },
  m375: { width: 375, height: 812, touch: true, mobile: true },
};
const ROLES = ['guest', 'listener', 'admin'];
// AUDIT_ONLY="vp/role/name,vp/role/name" restricts the sweep to flagged
// screens (targeted re-verification without a full re-run).
const ONLY = new Set(
  (process.env.AUDIT_ONLY || '').split(',').map((s) => s.trim()).filter(Boolean),
);
// AUDIT_VPS="d1280,t1024" restricts viewports (chunked runs under load).
const VPS_FILTER = new Set(
  (process.env.AUDIT_VPS || '').split(',').map((s) => s.trim()).filter(Boolean),
);

function chromeExe() {
  const base = path.join(process.env.LOCALAPPDATA || '', 'ms-playwright');
  if (!fs.existsSync(base)) return undefined;
  for (const d of fs.readdirSync(base)) {
    if (!d.startsWith('chromium-')) continue;
    for (const sub of ['chrome-win/chrome.exe', 'chrome-win64/chrome.exe']) {
      const p = path.join(base, d, sub);
      if (fs.existsSync(p)) return p;
    }
  }
  return undefined;
}

async function brokenImages(page) {
  // Truly broken = finished loading but zero pixels (404, corrupt, empty
  // src). Never-started lazy images (carousel/off-screen, no request yet)
  // are not defects: they load when the user scrolls to them.
  return page.evaluate(() => [...document.querySelectorAll('img')]
    .filter((i) => i.complete && i.naturalWidth === 0)
    .slice(0, 8)
    .map((i) => (i.currentSrc || i.src || '(no-src)').slice(0, 120)));
}

const browser = await chromium.launch({ executablePath: chromeExe() });

// B-09 single-use refresh: each context mints the next pair in the chain
// (sequential, persisted — no parallel reuse). If the chain is broken
// (revoked/expired), fall back to a fresh password login (harness PW).
async function freshCreds(role, creds) {
  if (!creds?.refreshToken) return creds;
  const put = (a, r) => {
    const next = { ...creds, accessToken: a, refreshToken: r };
    auth.roles[role] = next;
    fs.writeFileSync(AUTH, JSON.stringify(auth, null, 1));
    return next;
  };
  try {
    const res = await fetch(`${API}/auth/refresh`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ refreshToken: creds.refreshToken }),
    });
    if (res.ok) {
      const t = (await res.json())?.data?.tokens;
      if (t?.accessToken && t?.refreshToken) return put(t.accessToken, t.refreshToken);
    }
  } catch { /* fall through to login */ }
  try {
    const res = await fetch(`${API}/auth/login`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ email: creds.email, password: 'Harness123!x' }),
    });
    if (!res.ok) return creds;
    const t = (await res.json())?.data?.tokens;
    if (t?.accessToken && t?.refreshToken) return put(t.accessToken, t.refreshToken);
  } catch { /* keep stale creds; the page will show the guard */ }
  return creds;
}

const results = [];
for (const [vk, vp] of Object.entries(VPS)) {
  if (VPS_FILTER.size > 0 && !VPS_FILTER.has(vk)) continue;
  for (const role of ROLES) {
    const creds = await freshCreds(role, auth.roles[role] ?? null);
    const ctx = await browser.newContext({
      viewport: { width: vp.width, height: vp.height },
      deviceScaleFactor: 1,
      isMobile: vp.mobile,
      hasTouch: vp.touch,
      locale: 'ko',
    });
    await ctx.addInitScript(
      ({ a, r }) => {
        localStorage.setItem('avibe.locale', 'ko');
        if (a) {
          localStorage.setItem('avibe.accessToken', a);
          localStorage.setItem('avibe.refreshToken', r);
        }
      },
      { a: creds?.accessToken ?? null, r: creds?.refreshToken ?? null },
    );
    const page = await ctx.newPage();
    for (const [name, raw] of MATRIX[role]) {
      if (ONLY.size > 0 && !ONLY.has(`${vk}/${role}/${name}`)) continue;
      const urlPath = fill(raw);
      const consoleErrs = [];
      const pageErrs = [];
      const bad = [];
      const failed = [];
      page.on('console', (m) => {
        if (m.type() === 'error') consoleErrs.push(m.text().slice(0, 200));
      });
      page.on('pageerror', (e) => pageErrs.push(String(e).slice(0, 200)));
      page.on('response', (r) => {
        if (r.status() >= 400) bad.push(`${r.status()} ${r.url().slice(0, 130)}`);
      });
      page.on('requestfailed', (r) => failed.push(r.url().slice(0, 130)));
      let status = null;
      try {
        const resp = await page.goto(WEB + urlPath, { waitUntil: 'networkidle', timeout: 30000 });
        status = resp?.status() ?? null;
      } catch (e) {
        pageErrs.push('goto: ' + String(e).slice(0, 160));
      }
      await page.waitForTimeout(800);
      let info = {};
      try {
        info = await page.evaluate(collectMetrics);
      } catch (e) {
        pageErrs.push('collect: ' + String(e).slice(0, 160));
      }
      // Scroll through once so loading=lazy images below the fold resolve
      // before the broken-image check (no-scroll = false positives).
      try {
        await page.evaluate(async () => {
          const h = document.documentElement.scrollHeight;
          for (const y of [h * 0.33, h * 0.66, h]) {
            window.scrollTo(0, y);
            await new Promise((r) => setTimeout(r, 250));
          }
          window.scrollTo(0, 0);
        });
        await page.waitForTimeout(700);
      } catch { /* ignore */ }
      let broken = [];
      try {
        broken = await brokenImages(page);
      } catch { /* ignore */ }
      const err5xx = bad.filter((b) => /^[5]/.test(b));
      const defect = pageErrs.length > 0 || err5xx.length > 0 || broken.length > 0 || info.hScroll === true;
      let shot = null;
      if (defect) {
        shot = `DEF-${vk}-${role}-${name}.png`;
        await page.screenshot({ path: path.join(OUT, shot), fullPage: true });
      }
      results.push({
        vp: vk, role, name, path: urlPath, status, shot, defect,
        errors: consoleErrs.slice(0, 8),
        pageErrs: pageErrs.slice(0, 5),
        bad: bad.slice(0, 8),
        failed: failed.slice(0, 5),
        broken,
        ...info,
      });
      page.removeAllListeners();
      if (defect || consoleErrs.length || bad.length) {
        console.log(`${defect ? 'DEFECT' : 'warn'} ${vk} ${role.padEnd(8)} ${name.padEnd(20)} status=${status} hScroll=${info.hScroll} broken=${broken.length} cerr=${consoleErrs.length} bad=${bad.length} perr=${pageErrs.length}`);
      }
    }
    await ctx.close();
  }
}
await browser.close();
fs.writeFileSync(path.join(OUT, 'viewports.json'), JSON.stringify(results, null, 1));
const defects = results.filter((r) => r.defect);
const withConsole = results.filter((r) => r.errors.length);
console.log(`\ndone: ${results.length} screens, ${defects.length} DEFECT, ${withConsole.length} with console.error -> ${OUT}`);
process.exit(defects.length > 0 ? 1 : 0);
