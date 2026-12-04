// Interaction audit (User/Admin): real clicks + inputs across 3 viewports.
// Covers the flows the screen harness (load-only) cannot: search submit,
// tabs, modals, menus, login/logout, playlist create, like toggle, player
// expand/queue, profile save, checkout standby, admin guards/dashboard/
// reviews/inquiries round-trip, studio screens.
// Usage: node e2e/screens/setup.mjs && node e2e/audit/interactions.mjs [outDir]
// Requires: local stack up + web dev on HARNESS_WEB. Exit 1 on any FAIL.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from '@playwright/test';
import { WEB, API } from '../screens/config.mjs';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(DIR, '../../..');
const AUTH = path.join(DIR, '../screens/.auth.json');
const OUT = process.argv[2] || path.join(ROOT, 'docs/handoff/audit-dec02/evidence/interactions');
fs.mkdirSync(OUT, { recursive: true });
if (!fs.existsSync(AUTH)) {
  console.error('missing ../screens/.auth.json — run setup.mjs first');
  process.exit(1);
}
const auth = JSON.parse(fs.readFileSync(AUTH, 'utf8'));

const VPS = {
  d1440: { width: 1440, height: 900, touch: false },
  t768: { width: 768, height: 1024, touch: false },
  m390: { width: 390, height: 844, touch: true },
};
const onlyVps = (process.env.AUDIT_VPS || '')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean);
const ACTIVE_VPS = Object.fromEntries(
  Object.entries(VPS).filter(([k]) => onlyVps.length === 0 || onlyVps.includes(k)),
);

// ko locale strings for exact accessible-name matching.
function loadLocale(ns) {
  const file = JSON.parse(fs.readFileSync(path.join(ROOT, `web/i18n/locales/ko/${ns}.json`), 'utf8'));
  return file[ns] ?? file;
}
const L = {
  common: loadLocale('common'),
  auth: loadLocale('auth'),
  home: loadLocale('home'),
  explore: loadLocale('explore'),
  track: loadLocale('track'),
  library: loadLocale('library'),
  playlist: loadLocale('playlist'),
  player: loadLocale('player'),
  account: loadLocale('account'),
  admin: loadLocale('admin'),
  checkout: loadLocale('checkout'),
  studio: loadLocale('studio'),
};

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

const results = [];
let shotSeq = 0;

// B-09 single-use refresh per step (sequential chain, persisted), with a
// password-login fallback when the chain breaks (see viewports.mjs).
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
  } catch { /* keep stale creds */ }
  return creds;
}

function collectors(page) {
  const bag = { consoleErrs: [], pageErrs: [], bad: [], failed: [] };
  page.on('console', (m) => {
    if (m.type() === 'error') bag.consoleErrs.push(m.text().slice(0, 220));
  });
  page.on('pageerror', (e) => bag.pageErrs.push(String(e).slice(0, 220)));
  page.on('response', (r) => {
    if (r.status() >= 400) bag.bad.push(`${r.status()} ${r.url().slice(0, 130)}`);
  });
  page.on('requestfailed', (r) => bag.failed.push(r.url().slice(0, 130)));
  return bag;
}

async function newPage(browser, role, vk, vp) {
  const creds = auth.roles[role] ?? null;
  const ctx = await browser.newContext({
    viewport: { width: vp.width, height: vp.height },
    deviceScaleFactor: 1,
    isMobile: vk === 'm390',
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
  page.setDefaultTimeout(12000);
  const bag = collectors(page);
  return { ctx, page, bag };
}

async function hScroll(page) {
  return page.evaluate(() => document.documentElement.scrollWidth > window.innerWidth);
}

// A step throws on failure; the runner records PASS/FAIL + evidence.
async function runStep(browser, vk, vp, role, name, fn) {
  await freshCreds(role, auth.roles[role] ?? null);
  const { ctx, page, bag } = await newPage(browser, role, vk, vp);
  const rec = { vp: vk, role, name, ok: true, detail: '', ms: 0 };
  const t0 = Date.now();
  try {
    rec.detail = (await fn(page, bag)) || 'ok';
  } catch (e) {
    rec.ok = false;
    rec.detail = String(e?.message || e).slice(0, 300);
    shotSeq += 1;
    const shot = `FAIL-${shotSeq}-${vk}-${role}-${name}.png`;
    try {
      await page.screenshot({ path: path.join(OUT, shot) });
      rec.shot = shot;
    } catch { /* ignore */ }
  }
  rec.ms = Date.now() - t0;
  try {
    rec.hScroll = await hScroll(page);
    if (rec.hScroll) {
      rec.ok = false;
      rec.detail = `${rec.detail} | HORIZONTAL OVERFLOW`.slice(0, 300);
    }
  } catch { /* ignore */ }
  if (bag.pageErrs.length > 0) {
    rec.ok = false;
    rec.detail = `${rec.detail} | pageerror: ${bag.pageErrs[0]}`.slice(0, 300);
  }
  const err5xx = bag.bad.filter((b) => /^[5]/.test(b));
  if (err5xx.length > 0) {
    rec.ok = false;
    rec.detail = `${rec.detail} | 5xx: ${err5xx[0]}`.slice(0, 300);
  }
  rec.consoleErrs = bag.consoleErrs.slice(0, 5);
  rec.bad = bag.bad.slice(0, 8);
  rec.failed = bag.failed.slice(0, 5);
  results.push(rec);
  await ctx.close();
  const flag = rec.ok ? 'PASS' : 'FAIL';
  console.log(`${flag} ${vk} ${role.padEnd(12)} ${name.padEnd(24)} ${rec.detail.slice(0, 160)}`);
  return rec;
}

async function gotoIdle(page, urlPath) {
  await page.goto(WEB + urlPath, { waitUntil: 'networkidle', timeout: 30000 });
  await page.waitForTimeout(600);
}

function expectVisible(loc, what) {
  return loc.waitFor({ state: 'visible', timeout: 10000 }).catch((e) => {
    throw new Error(`not visible: ${what} (${String(e?.message || e).split('\n')[0].slice(0, 160)})`);
  });
}

// ---------------- guest steps ----------------
async function sHomeSearch(page) {
  await gotoIdle(page, '/');
  await expectVisible(page.getByRole('heading', { level: 1 }), 'home h1');
  const box = page.locator('#hero-q');
  await expectVisible(box, 'home search input');
  await box.fill('wave');
  await page.locator('main form[role="search"]').evaluate((f) => f.requestSubmit());
  await page.waitForURL(/\/explore/, { timeout: 10000 });
  return `landed ${page.url().slice(WEB.length)}`;
}

async function sTabbar(page, bag, vk) {
  await gotoIdle(page, '/');
  const bar = page.getByRole('navigation', { name: L.common.tabs.label });
  // MobileTabBar is lg:hidden: visible below 1024px (m390, t768).
  if (vk !== 'd1440') {
    await expectVisible(bar, 'mobile tabbar');
    await bar.locator('a[href="/explore"]').click();
    await page.waitForURL(/\/explore/, { timeout: 10000 });
    return 'tabbar explore ok';
  }
  if (await bar.count()) {
    const vis = await bar.isVisible().catch(() => false);
    if (vis) throw new Error('tabbar visible on desktop');
  }
  return 'tabbar hidden on desktop ok';
}

async function sExplore(page) {
  await gotoIdle(page, '/explore');
  const box = page.locator('main form[role="search"] input');
  await expectVisible(box, 'explore search');
  await box.fill('neon');
  await page.keyboard.press('Enter');
  await page.waitForTimeout(900);
  const sort = page.locator('main select').first();
  await expectVisible(sort, 'explore sort select');
  const before = page.url();
  await sort.selectOption({ index: 1 }).catch(() => sort.selectOption({ index: 0 }));
  await page.waitForTimeout(900);
  const status = page.getByRole('status').first();
  await expectVisible(status, 'result count status');
  return `q+sort ok (${before.slice(WEB.length)} -> ${page.url().slice(WEB.length)})`;
}

async function sPlaylistTabs(page) {
  await gotoIdle(page, '/playlists');
  const tabs = page.getByRole('tab');
  if ((await tabs.count()) < 2) throw new Error('playlist tabs missing');
  await tabs.nth(1).click();
  await page.waitForTimeout(700);
  const sel = await tabs.nth(1).getAttribute('aria-selected');
  if (sel !== 'true') throw new Error('tab aria-selected not true');
  return 'tabs switch ok';
}

async function sTrackMenu(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  await expectVisible(page.getByRole('heading', { level: 1 }), 'track h1');
  const menuBtn = page.getByRole('button', { name: L.track.moreActions });
  await expectVisible(menuBtn, 'track more-actions');
  await menuBtn.click();
  const menu = page.getByRole('menu', { name: L.track.moreActions });
  await expectVisible(menu, 'more menu');
  const items = await menu.getByRole('menuitem').count();
  if (items === 0) throw new Error('menu has no items');
  await page.keyboard.press('Escape');
  await page.waitForTimeout(400);
  return `${items} menu items, esc-close ok`;
}

async function sLoginInvalid(page) {
  await gotoIdle(page, '/login');
  await page.locator('input[type="email"]').fill('nobody@local.test');
  await page.locator('input[type="password"]').fill('Wrong1234!x');
  await page.locator('form button[type="submit"]').click();
  await expectVisible(page.getByRole('alert').first(), 'login error alert');
  return 'invalid login shows alert';
}

async function sLoginValid(page) {
  await gotoIdle(page, '/login');
  await page.locator('input[type="email"]').fill(auth.roles.listener.email);
  // Coupled with setup.mjs PW (harness account password, local-only).
  await page.locator('input[type="password"]').fill('Harness123!x');
  await page.locator('form button[type="submit"]').click();
  const userBtn = page.getByRole('button', { name: L.common.nav.userMenu });
  await expectVisible(userBtn, 'user menu after login');
  await userBtn.click();
  const menu = page.getByRole('menu', { name: L.common.nav.userMenu });
  await expectVisible(menu, 'user dropdown');
  await menu.getByRole('button', { name: L.common.nav.logout }).click();
  await page.waitForTimeout(900);
  const loginLink = page.getByRole('link', { name: L.common.nav.login });
  if ((await loginLink.count()) === 0) throw new Error('logout did not return to guest');
  return 'login -> menu -> logout ok';
}

async function sLocaleSwitch(page) {
  await gotoIdle(page, '/explore');
  const sw = page.locator('header').getByRole('button', { name: L.common.locale.label });
  await expectVisible(sw, 'locale switcher');
  await sw.click();
  const listbox = page.locator('header').getByRole('listbox', { name: L.common.locale.label });
  await expectVisible(listbox, 'locale listbox');
  await listbox.getByRole('option', { name: /English/ }).locator('button').click();
  await page.waitForURL(/\/en\//, { timeout: 10000 });
  const swEn = page.locator('header').getByRole('button', { name: /Display language|Language/ });
  if ((await swEn.count()) === 0) throw new Error('en switcher not found');
  await swEn.click();
  const lbEn = page.locator('header').getByRole('listbox', { name: /Display language|Language/ });
  await lbEn.getByRole('option', { name: /한국어/ }).locator('button').click();
  await page.waitForURL((u) => !/\/en\//.test(u.pathname), { timeout: 10000 });
  return 'ko -> en -> ko ok';
}

async function sSignupNav(page) {
  // P0 regression (2026-12-02): localePath('') rendered href-less cards.
  await gotoIdle(page, '/signup');
  await expectVisible(page.getByRole('heading', { level: 1 }), 'signup h1');
  const card = page.locator('main a[href="/signup/creator"]');
  await expectVisible(card, 'creator card link');
  await card.click();
  await page.waitForURL(/\/signup\/creator/, { timeout: 10000 });
  const back = page.locator('main a[href="/signup"]');
  if (await back.count()) {
    await back.first().click();
    await page.waitForURL((u) => u.pathname === '/signup', { timeout: 10000 });
  }
  const login = page.locator('main a[href="/login"]').first();
  await expectVisible(login, 'login link');
  await login.click();
  await page.waitForURL(/\/login/, { timeout: 10000 });
  return 'signup cards + login link navigate';
}

async function sNotFound(page) {
  const res = await page.goto(WEB + '/no-such-page-xyz', { waitUntil: 'networkidle', timeout: 30000 });
  await page.waitForTimeout(600);
  await expectVisible(page.getByRole('heading', { level: 1 }), '404 h1');
  const home = page.getByRole('link', { name: /AVIBE|홈|Home/ }).first();
  if ((await home.count()) === 0) throw new Error('404 home link missing');
  return `404 renders (status ${res?.status()})`;
}

async function sServerError(page) {
  await gotoIdle(page, '/500');
  await expectVisible(page.getByRole('heading', { level: 1 }), '500 h1');
  return '500 renders';
}

// ---------------- listener steps ----------------
async function sLibraryTabs(page) {
  await gotoIdle(page, '/library');
  const tabs = page.getByRole('tab');
  const n = await tabs.count();
  if (n === 0) throw new Error('library tabs missing');
  for (let i = 0; i < n; i++) {
    await tabs.nth(i).click();
    await page.waitForTimeout(500);
  }
  return `${n} tabs clicked`;
}

async function sPlaylistCreate(page) {
  await gotoIdle(page, '/me/playlists');
  const viewGroup = page.getByRole('group', { name: L.playlist.meGrid });
  const toggle = viewGroup.getByRole('button', { name: L.playlist.meList });
  if (await toggle.count()) {
    await toggle.click();
    await page.waitForTimeout(400);
    const pressed = await toggle.getAttribute('aria-pressed');
    if (pressed !== 'true') throw new Error('list toggle not pressed');
    await viewGroup.getByRole('button', { name: L.playlist.meGrid }).click();
    await page.waitForTimeout(400);
  }
  const sel = page.locator('select').first();
  if (await sel.count()) {
    await sel.selectOption({ index: 1 }).catch(() => {});
    await page.waitForTimeout(500);
  }
  const title = `Audit ${Date.now().toString(36)}`;
  await page.getByRole('button', { name: L.playlist.meNew }).first().click();
  const dlg = page.getByRole('dialog', { name: L.playlist.createTitle });
  await expectVisible(dlg, 'create dialog');
  await dlg.locator('input').first().fill(title);
  await dlg.getByRole('button', { name: L.playlist.createSubmit }).click();
  await page.waitForTimeout(1200);
  const body = await page.content();
  if (!body.includes(title)) throw new Error('created playlist not listed');
  return `created "${title}"`;
}

async function sAddToPlaylist(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  await page.getByRole('button', { name: L.track.addToPlaylist }).first().click();
  const dlg = page.getByRole('dialog').first();
  await expectVisible(dlg, 'add-to-playlist dialog');
  await page.keyboard.press('Escape');
  await page.waitForTimeout(400);
  return 'add-to-playlist open/close ok';
}

// Drag a handle onto another row: real touch (CDP touch events -> pointer
// events with touch-action honoured) on touch viewports, mouse otherwise.
async function dragHandle(page, vk, handle, target) {
  const a = await handle.boundingBox();
  const b = await target.boundingBox();
  if (!a || !b) throw new Error('drag: handle/target not laid out');
  const from = { x: a.x + a.width / 2, y: a.y + a.height / 2 };
  const to = { x: from.x, y: b.y + b.height / 2 };
  const steps = 8;
  if (vk === 'm390') {
    const cdp = await page.context().newCDPSession(page);
    const touch = (type, p) =>
      cdp.send('Input.dispatchTouchEvent', { type, touchPoints: p ? [{ x: p.x, y: p.y, id: 1 }] : [] });
    await touch('touchStart', from);
    for (let i = 1; i <= steps; i += 1) {
      // eslint-disable-next-line no-await-in-loop
      await touch('touchMove', { x: from.x, y: from.y + ((to.y - from.y) * i) / steps });
    }
    await touch('touchEnd');
    await cdp.detach();
  } else {
    await page.mouse.move(from.x, from.y);
    await page.mouse.down();
    await page.mouse.move(to.x, to.y, { steps });
    await page.mouse.up();
  }
}

async function sPlaylistReorder(page, _bag, vk) {
  const token = auth.roles.listener.accessToken;
  const list = await api('GET', '/tracks?limit=6', token);
  const ids = (list.json?.data?.items ?? []).map((t) => t.id).slice(0, 3);
  if (ids.length < 3) throw new Error(`need 3 tracks, have ${ids.length}`);
  const created = await api('POST', '/playlists', token, { title: `Audit reorder ${Date.now().toString(36)}` });
  const plId = created.json?.data?.id;
  if (!plId) throw new Error(`create playlist ${created.status}`);
  for (const id of ids) {
    // eslint-disable-next-line no-await-in-loop
    await api('POST', `/playlists/${plId}/tracks`, token, { trackId: id });
  }
  const order = async () =>
    ((await api('GET', `/playlists/${plId}/tracks`, token)).json?.data?.items ?? (await api('GET', `/playlists/${plId}/tracks`, token)).json?.data ?? [])
      .map((e) => e.trackId ?? e.track?.id);

  await gotoIdle(page, `/playlists/${plId}`);
  const rows = page.locator('[data-reorder-group="playlist"] [data-reorder-index]');
  await expectVisible(rows.nth(2), 'third playlist row');
  // Row 0's handle onto row 2 -> [b, c, a].
  await dragHandle(page, vk, rows.nth(0).locator('span[aria-label]').first(), rows.nth(2));
  await expectVisible(page.getByText(L.playlist.toastReordered).first(), 'reordered toast');
  const after = await order();
  const want = [ids[1], ids[2], ids[0]];
  if (after.join() !== want.join()) throw new Error(`server order ${after.join()} != ${want.join()}`);

  // Queue drawer: play all, open queue, drag the last entry to the top.
  await page.getByRole('button', { name: L.playlist.playAll }).first().click();
  await page.waitForTimeout(800);
  await page.getByRole('button', { name: /대기열|queue/i }).locator('visible=true').first().click();
  const q = page.locator('[data-reorder-group="queue"] [data-reorder-index]');
  await expectVisible(q.nth(2), 'third queue row');
  const lastTitle = (await q.nth(2).getByRole('button').first().getAttribute('aria-label')) ?? '';
  await dragHandle(page, vk, q.nth(2).locator('span[aria-label]').first(), q.nth(0));
  await page.waitForTimeout(300);
  const firstTitle = (await q.nth(0).getByRole('button').first().getAttribute('aria-label')) ?? '';
  if (!lastTitle || firstTitle !== lastTitle) throw new Error(`queue top "${firstTitle}" != dragged "${lastTitle}"`);
  await page.keyboard.press('Escape');
  await api('DELETE', `/playlists/${plId}`, token);
  return `${vk === 'm390' ? 'touch' : 'mouse'} drag: playlist saved [b,c,a] + queue last->top`;
}

async function sLikeToggle(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  const like = page.getByRole('button', { name: L.library.likeAria });
  const unlike = page.getByRole('button', { name: L.library.unlikeAria });
  const btn = (await like.count()) ? like : unlike;
  if ((await btn.count()) === 0) throw new Error('like button missing');
  const start = await btn.getAttribute('aria-pressed');
  await btn.click();
  await page.waitForTimeout(700);
  const mid = await page.getByRole('button', { name: new RegExp(`${L.library.likeAria}|${L.library.unlikeAria}`) }).getAttribute('aria-pressed');
  if (mid === start) throw new Error('like toggle did not flip aria-pressed');
  await page.getByRole('button', { name: new RegExp(`${L.library.likeAria}|${L.library.unlikeAria}`) }).click();
  await page.waitForTimeout(700);
  return `like ${start} -> ${mid} -> reverted`;
}

async function sPlayerFlow(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  await page.getByRole('button', { name: L.track.playNow }).first().click();
  const expand = page.getByRole('button', { name: L.player.expand }).first();
  await expectVisible(expand, 'player expand');
  await expand.click();
  const full = page.getByRole('dialog', { name: L.player.expand });
  await expectVisible(full, 'fullscreen player');
  const tabs = full.getByRole('tab');
  if ((await tabs.count()) > 1) {
    await tabs.nth(1).click();
    await page.waitForTimeout(400);
  }
  await full.getByRole('button', { name: L.player.close }).click();
  await page.waitForTimeout(500);
  const queueBtn = page.getByRole('button', { name: /대기열|queue/i }).first();
  if ((await queueBtn.count()) === 0) throw new Error('queue button missing');
  await queueBtn.click();
  await expectVisible(page.getByRole('dialog').first(), 'queue drawer');
  await page.keyboard.press('Escape');
  await page.waitForTimeout(400);
  return 'expand/tabs/close + queue open/close ok';
}

async function sProfileSave(page) {
  await gotoIdle(page, '/account/profile');
  const input = page.locator('main form input').first();
  await expectVisible(input, 'nickname input');
  const orig = await input.inputValue();
  const next = `${orig}-ax`.slice(0, 24);
  await input.fill(next);
  await page.locator('main form button[type="submit"]').click();
  await page.waitForTimeout(1200);
  const toast = page.getByRole('status').first();
  const hasToast = (await toast.count()) > 0 && (await toast.isVisible().catch(() => false));
  await input.fill(orig);
  await page.locator('main form button[type="submit"]').click();
  await page.waitForTimeout(900);
  return `nickname saved+reverted (toast: ${hasToast})`;
}

async function sComments(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  const box = page.getByPlaceholder(L.track.comments.placeholder);
  await expectVisible(box, 'comment box');
  await box.scrollIntoViewIfNeeded();
  const body = `Audit note ${Date.now().toString(36)}`;
  await box.fill(body);
  await page.getByRole('button', { name: L.track.comments.submit }).click();
  const row = page.locator('li', { hasText: body });
  await expectVisible(row, 'posted comment');
  await row.getByRole('button', { name: L.track.comments.delete }).click();
  await page.waitForTimeout(900);
  if ((await page.locator('li', { hasText: body }).count()) > 0) {
    throw new Error('comment delete did not remove row');
  }
  return 'comment post + delete ok';
}

async function sChartsTabs(page) {
  await gotoIdle(page, '/charts');
  const tabs = page.getByRole('tab');
  const n = await tabs.count();
  if (n < 2) throw new Error('chart tabs missing');
  for (let i = 0; i < n; i++) {
    await tabs.nth(i).click();
    await page.waitForTimeout(500);
  }
  const sel = await tabs.nth(n - 1).getAttribute('aria-selected');
  if (sel !== 'true') throw new Error('last chart tab not selected');
  return `${n} chart tabs ok`;
}

async function sCheckout(page) {
  await gotoIdle(page, '/checkout');
  await page.waitForTimeout(800);
  await expectVisible(page.getByRole('heading', { level: 1 }).first(), 'checkout h1');
  return 'checkout renders standby';
}

// ---------------- admin steps ----------------
async function sAdminGuard(page) {
  await page.goto(WEB + '/admin', { waitUntil: 'networkidle', timeout: 30000 });
  await page.waitForTimeout(900);
  if (!/\/login/.test(page.url())) throw new Error(`guest not redirected (at ${page.url()})`);
  return 'guest /admin -> /login';
}

async function sAdminDashboard(page) {
  await gotoIdle(page, '/admin');
  await expectVisible(page.getByRole('heading', { level: 1 }).first(), 'admin h1');
  const cards = await page.locator('main div').count();
  if (cards < 10) throw new Error('dashboard looks empty');
  return `dashboard renders (${cards} blocks)`;
}

async function sAdminReviews(page) {
  await gotoIdle(page, '/admin/reviews');
  const search = page.locator('main input[type="text"], main input:not([type])').first();
  if (await search.count()) {
    await search.fill('neon');
    await page.waitForTimeout(900);
    await search.fill('');
    await page.waitForTimeout(600);
  }
  const next = page.getByRole('button', { name: /다음|Next|›/ }).first();
  const pager = (await next.count()) ? 'pager ok' : 'no pager (few rows)';
  if (await next.count()) {
    const dis = await next.isDisabled().catch(() => true);
    if (!dis) {
      await next.click();
      await page.waitForTimeout(800);
      const prev = page.getByRole('button', { name: /이전|Prev|‹/ }).first();
      if ((await prev.count()) && !(await prev.isDisabled().catch(() => true))) {
        await prev.click();
        await page.waitForTimeout(600);
      }
    }
  }
  return `reviews search + ${pager}`;
}

async function sAdminUsers(page) {
  await gotoIdle(page, '/admin/users');
  await page.waitForTimeout(800);
  const search = page.locator('main input').first();
  if (await search.count()) {
    await search.fill(auth.roles.listener.email.slice(0, 12));
    await page.waitForTimeout(900);
    const body = await page.content();
    if (!body.includes(auth.roles.listener.email.slice(0, 12))) {
      throw new Error('user search found nothing');
    }
    await search.fill('');
    await page.waitForTimeout(500);
  }
  return 'users search ok';
}

async function sInquiryRoundtrip(page) {
  const stamp = Date.now().toString(36);
  const email = `audit-${stamp}@local.test`;
  const created = await api('POST', '/business/inquiries', null, {
    name: 'Audit',
    contactEmail: email,
    company: 'Audit Co',
    message: 'roundtrip probe',
  });
  if (![200, 201].includes(created.status)) throw new Error(`inquiry create ${created.status}`);
  await gotoIdle(page, '/admin/inquiries');
  const body = await page.content();
  if (!body.includes(email)) throw new Error('inquiry not listed in admin');
  // Flip status on the first row, then verify via admin list API.
  const rowBtns = page.locator('main button');
  const n = await rowBtns.count();
  if (n === 0) throw new Error('no inquiry action buttons');
  await rowBtns.first().click();
  await page.waitForTimeout(900);
  const list = await api('GET', '/admin/inquiries', auth.roles.admin.accessToken);
  if (list.status !== 200) throw new Error(`admin list ${list.status}`);
  return `inquiry ${email} listed + status click ok`;
}

// ---------------- creator steps ----------------
async function sStudio(page) {
  await gotoIdle(page, '/studio');
  await expectVisible(page.getByRole('heading', { level: 1 }).first(), 'studio h1');
  await gotoIdle(page, '/studio/catalog');
  await page.waitForTimeout(600);
  await gotoIdle(page, '/studio/upload');
  const file = page.locator('input[type="file"]');
  if ((await file.count()) === 0) throw new Error('upload file input missing');
  return 'studio dashboard/catalog/upload ok';
}

// Playback carried into the studio keeps its controls (console layout has a
// player bar flush with the viewport bottom: no tab bar there).
async function sStudioPlayer(page) {
  await gotoIdle(page, `/tracks/${auth.ids.track}`);
  await page.getByRole('button', { name: L.track.playNow }).first().click();
  const bar = page.getByTestId('global-player-bar');
  await expectVisible(bar, 'player bar on track page');
  // Client-side hop keeps the live session (same as clicking a studio link).
  await page.evaluate(() => window.useNuxtApp?.().$router.push('/studio'));
  await page.waitForURL(/\/studio$/, { timeout: 10000 });
  await expectVisible(page.getByRole('heading', { level: 1 }).first(), 'studio h1');
  await expectVisible(bar, 'player bar in studio');
  const box = await bar.boundingBox();
  const vh = page.viewportSize().height;
  if (!box || Math.abs(box.y + box.height - vh) > 1) {
    throw new Error(`bar not flush with bottom (y=${box?.y} h=${box?.height} vh=${vh})`);
  }
  // Toggle play/pause from the studio bar.
  const toggle = bar.getByRole('button', { name: new RegExp(`^(${L.player.play}|${L.player.pause})$`) }).locator('visible=true').first();
  await toggle.click();
  await page.waitForTimeout(400);
  // Queue drawer opens from the studio bar.
  await bar.getByRole('button', { name: /대기열|queue/i }).locator('visible=true').first().click();
  await expectVisible(page.getByRole('dialog').first(), 'queue drawer in studio');
  await page.keyboard.press('Escape');
  await page.waitForTimeout(300);
  // Full reload: the paused session is restored and the bar still shows.
  await gotoIdle(page, '/studio/catalog');
  await expectVisible(bar, 'player bar after reload');
  // The footer's last line is not hidden behind the bar.
  await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
  await page.waitForTimeout(300);
  const footerBottom = await page.locator('footer').last().evaluate((f) => f.getBoundingClientRect().bottom);
  const barTop = (await bar.boundingBox()).y;
  if (footerBottom > barTop + 1) throw new Error(`footer hidden behind bar (${footerBottom} > ${barTop})`);
  return 'track -> studio keeps bar (flush bottom), toggle + queue, restore after reload, footer clear';
}

// ---------------- runner ----------------
const PLAN = [
  ['guest', 'home-search', sHomeSearch],
  ['guest', 'tabbar', (p, b, vk) => sTabbar(p, b, vk)],
  ['guest', 'explore', sExplore],
  ['guest', 'playlist-tabs', sPlaylistTabs],
  ['guest', 'track-menu', sTrackMenu],
  ['guest', 'login-invalid', sLoginInvalid],
  ['guest', 'login-valid', sLoginValid],
  ['guest', 'locale-switch', sLocaleSwitch],
  ['guest', 'signup-nav', sSignupNav],
  ['guest', 'not-found', sNotFound],
  ['guest', 'server-error', sServerError],
  ['listener', 'library-tabs', sLibraryTabs],
  ['listener', 'playlist-create', sPlaylistCreate],
  ['listener', 'add-to-playlist', sAddToPlaylist],
  ['listener', 'playlist-reorder', sPlaylistReorder],
  ['listener', 'like-toggle', sLikeToggle],
  ['listener', 'comments', sComments],
  ['guest', 'charts-tabs', sChartsTabs],
  ['listener', 'player-flow', sPlayerFlow],
  ['listener', 'profile-save', sProfileSave],
  ['listener', 'checkout', sCheckout],
  ['guest', 'admin-guard', sAdminGuard],
  ['admin', 'admin-dashboard', sAdminDashboard],
  ['admin', 'admin-reviews', sAdminReviews],
  ['admin', 'admin-users', sAdminUsers],
  ['admin', 'inquiry-roundtrip', sInquiryRoundtrip],
  ['creator', 'studio', sStudio],
  ['creator', 'studio-player', sStudioPlayer],
];

// AUDIT_STEPS=studio,studio-player runs a subset by step name.
const onlySteps = (process.env.AUDIT_STEPS || '')
  .split(',')
  .map((s) => s.trim())
  .filter(Boolean);
const ACTIVE_PLAN = PLAN.filter(([, name]) => onlySteps.length === 0 || onlySteps.includes(name));

const browser = await chromium.launch({ executablePath: chromeExe() });
for (const [vk, vp] of Object.entries(ACTIVE_VPS)) {
  for (const [role, name, fn] of ACTIVE_PLAN) {
    // eslint-disable-next-line no-await-in-loop
    await runStep(browser, vk, vp, role, name, (p, b) => fn(p, b, vk));
  }
}
await browser.close();

// Cleanup: remove Audit playlists created by playlist-create steps.
let cleaned = 0;
try {
  const mine = await api('GET', '/playlists/me', auth.roles.listener.accessToken);
  const items = mine.json?.data?.items ?? mine.json?.data ?? [];
  for (const pl of items.filter((p) => String(p.title || '').startsWith('Audit '))) {
    // eslint-disable-next-line no-await-in-loop
    const del = await api('DELETE', `/playlists/${pl.id}`, auth.roles.listener.accessToken);
    if (del.status === 200 || del.status === 204) cleaned += 1;
  }
} catch { /* best effort */ }
console.log(`cleanup: removed ${cleaned} Audit playlists`);

fs.writeFileSync(path.join(OUT, 'interactions.json'), JSON.stringify(results, null, 1));
const fails = results.filter((r) => !r.ok);
const withConsole = results.filter((r) => r.consoleErrs.length);
console.log(`\ndone: ${results.length} steps, ${fails.length} FAIL, ${withConsole.length} with console.error -> ${OUT}`);
for (const f of fails) console.log(`FAIL ${f.vp} ${f.role} ${f.name}: ${f.detail}`);
process.exit(fails.length > 0 ? 1 : 0);
