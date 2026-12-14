/* The host page in a real browser: workspaces, sharing, invitations and the
 * way to a workspace's lobby and back, at phone and wider sizes.
 *
 * The real viewer runs with every script against a stand-in host that seals
 * frames with each room's key.
 *
 * Run: node --test test/collaboration-viewer-host.browser.mjs
 * Requires `npm ci --prefix shared-editing` and Playwright Chromium.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {webcrypto as crypto} from 'node:crypto';

const root = resolve(import.meta.dirname, '..');
const require = createRequire(resolve(root, 'shared-editing/package.json'));
const {chromium} = require('playwright');
const TYPES = {html: 'text/html', css: 'text/css', js: 'text/javascript'};
const viewer = createServer(async (request, response) => {
  let path = new URL(request.url, 'http://localhost').pathname;
  if (path === '/') path = '/index.html';
  const type = TYPES[path.split('.').pop()];
  try {
    const body = type ? await readFile(resolve(root, 'relay/viewer', `.${path}`)) : '';
    response.writeHead(type ? 200 : 204, type ? {'content-type': type} : {}).end(body);
  } catch { response.writeHead(404).end(); }
}).unref().listen(0, '127.0.0.1');
await new Promise(done => viewer.once('listening', done));

const PHONE = {width: 375, height: 629};
const MIDDLE = {width: 800, height: 700};
const WIDE = {width: 1200, height: 800};
const base64url = bytes => Buffer.from(bytes).toString('base64')
  .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
// A link at TIER bytes: 32 view, 48 full, 64 owner.
function makeRoom(id, seed, tier = 64) {
  const secret = new Uint8Array(64).map((_, index) => (seed * 31 + index) % 256);
  return {id, secret, link: `http://localhost:${viewer.address().port}/#${id}.${base64url(secret.slice(0, tier))}`};
}
const hostRoom = makeRoom('hosthosthosthost', 1);
const guestRoom = makeRoom('guestguestguest1', 2, 32);
const lobbyRoom = makeRoom('lobbylobbylobby1', 3);

const invitations = [
  {id: 'h1', label: 'Anna', scope: 'host', tier: 'owner', created: 1},
  {id: 'h2', label: 'Peter', scope: 'host', tier: 'view', created: 1},
  {id: 'w1', label: 'Reviewers', scope: 'workspace', workspace: 'mal', tier: 'full', created: 1},
];
const workspaces = [
  {id: 'personal', name: 'Personal', published: false, managed: false, updated: 1},
  {id: 'mal', name: 'MalReBay', published: true, managed: true, updated: 1, generation: 'g1'},
  {id: 'long', name: 'A workspace with a deliberately long display name to wrap', published: false, managed: true, updated: 1},
];
const listing = {t: 'host', name: 'Anna’s niwa', owner: true, writable: true, canCreate: true, workspaces, invitations};
const answers = {
  [hostRoom.id]: (frame, reply) => {
    if (frame.t === 'hello' || frame.t === 'host-refresh') reply(listing);
    else if (frame.t === 'open-workspace') reply({t: 'open-workspace', reqId: frame.reqId, ok: true, link: lobbyRoom.link});
    else if (frame.t === 'invitation-action' && frame.action === 'create') {
      reply({t: 'invitation-action', reqId: frame.reqId, ok: true, id: 'h3', link: guestRoom.link});
    }
  },
  [guestRoom.id]: (frame, reply) => {
    if (frame.t === 'hello') reply({...listing, owner: false, writable: false, canCreate: false,
                                    workspaces: [workspaces[1]], invitations: undefined});
  },
  [lobbyRoom.id]: (frame, reply) => {
    if (frame.t === 'hello') reply({t: 'lobby', project: 'MalReBay', workspace: 'mal', omitted: 0, sessions: [],
                                    host: hostRoom.link, sharing: {id: 'mal', invitations: [invitations[2]]}});
  },
};

async function open(browser, viewport) {
  const context = await browser.newContext({viewport, hasTouch: viewport === PHONE});
  const page = await context.newPage();
  // Every script of the page, the self-rendering panels included, must load.
  page.errors = [];
  page.on('pageerror', error => page.errors.push(error.message));
  page.on('response', response => { if (response.status() === 404) page.errors.push(`404 ${response.url()}`); });
  // Every frame the page sent, as the host unsealed it.
  page.seen = [];
  const keys = {};
  for (const room of [hostRoom, guestRoom, lobbyRoom]) {
    keys[room.id] = await crypto.subtle.importKey('raw', room.secret.slice(0, 32), 'AES-GCM', false, ['encrypt', 'decrypt']);
  }
  page.push = {};
  await context.routeWebSocket(/\/r\//, socket => {
    const id = new URL(socket.url()).pathname.split('/').pop();
    // Crypto completion order is not wire order; queue both directions.
    let inbound = Promise.resolve(), outbound = Promise.resolve(), last = 0;
    const send = frame => (outbound = outbound.then(async () => {
      const nonce = crypto.getRandomValues(new Uint8Array(12));
      const sealed = new Uint8Array(await crypto.subtle.encrypt(
        {name: 'AES-GCM', iv: nonce}, keys[id], new TextEncoder().encode(JSON.stringify(frame))));
      const envelope = new Uint8Array(16 + sealed.length);
      envelope.set(nonce, 4);
      envelope.set(sealed, 16);
      socket.send(Buffer.from(envelope));
    }));
    page.push[id] = send;
    send({t: 'challenge', challenge: 'c'});
    socket.onMessage(message => {
      if (typeof message === 'string') return;
      inbound = inbound.then(async () => {
        const {challenge, seq, nonce, ...frame} = JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt(
          {name: 'AES-GCM', iv: message.subarray(4, 16)}, keys[id], message.subarray(16))));
        if (challenge !== 'c' || !(seq > last)) return;
        last = seq;
        page.seen.push(frame);
        page.emit('host-frame', frame);
        answers[id](frame, response => send({...response, nonce}));
      });
    });
  });
  return page;
}
const sent = (page, type) => page.waitForEvent('host-frame', {predicate: frame => frame.t === type, timeout: 3000});
const rect = locator => locator.evaluate(node => {
  const {top, bottom, left, right, width, height} = node.getBoundingClientRect();
  return {top, bottom, left, right, width, height};
});
const fits = page => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth);
// Waits until the page has sent a frame of TYPE, and returns it.
async function seen(page, type) {
  for (let tries = 0; tries < 60; tries++) {
    const frame = page.seen.find(item => item.t === type);
    if (frame) return frame;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.fail(`the page never sent ${type}`);
}

test('a phone host page: a row opens its workspace; sharing and deleting ask in a bottom sheet', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, PHONE);
    await page.goto(hostRoom.link);
    const rows = page.locator('#host-list > li');
    await rows.nth(2).waitFor();
    assert.equal(await page.locator('#session-label').innerText(), 'Anna’s niwa');
    assert.equal(await page.locator('#room-back').isVisible(), false);
    assert.equal(await page.locator('#composer').isVisible(), false);
    assert.ok(await fits(page), 'no sideways scroll');
    // The host page's own panels are asked once, with the owner's token,
    // and what the host pushes back reaches the panel that owns it.
    assert.equal(typeof (await seen(page, 'account-refresh')).ownerToken, 'string');
    assert.equal(typeof (await seen(page, 'model-defaults-action')).ownerToken, 'string');
    await page.push[hostRoom.id]({t: 'account', configured: false, providers: []});
    await page.locator('#host-account').getByRole('button', {name: 'Sign in'}).waitFor();
    assert.ok(await fits(page));
    // Opening the account panel asks the owner-only host for quota readings,
    // which show as compact bars that fit the phone.
    await page.locator('#host-account').getByRole('button', {name: 'Sign in'}).tap();
    const asked = await seen(page, 'account-usage');
    assert.equal(typeof asked.ownerToken, 'string');
    await page.push[hostRoom.id]({t: 'account-usage', reqId: asked.reqId, providers: [
      {name: 'Codex', readings: [
        {quota: 'Codex', window: '5 hours', usedPercent: 42, resets: new Date(Date.now() + 125 * 60000).toISOString()},
        {quota: 'Codex', window: '7 days', usedPercent: 93, resets: new Date(Date.now() + 3 * 86400000).toISOString()}]},
      {name: 'Claude Code', readings: [
        {quota: 'Weekly · Claude Sonnet and a long model name', window: '7 days', usedPercent: 7, resets: '3pm (Europe/Zurich)'}]}]});
    const bars = page.locator('#host-account progress');
    await bars.nth(2).waitFor();
    assert.ok(await fits(page), 'quota rows do not scroll sideways');
    for (let index = 0; index < 3; index++) assert.ok((await rect(bars.nth(index))).height <= 10, 'bars are thin');
    assert.ok((await rect(bars.nth(0))).width >= 150, 'a bar has room to read');
    for (let index = 0; index < 3; index++) assert.ok((await rect(rows.nth(index))).height <= 70, `row ${index} is compact`);
    assert.match(await rows.nth(1).innerText(), /MalReBay\s+shared with host guests · 1 direct invitation/);
    // Row actions wait behind its ⋯; the row itself opens the workspace.
    const share = rows.nth(0).getByRole('button', {name: 'Share Personal with host guests'});
    assert.equal(await share.isVisible(), false);
    await rows.nth(0).getByRole('button', {name: 'More actions for Personal'}).tap();
    await share.waitFor();
    assert.ok((await rect(share)).height >= 44);
    assert.equal(await rows.nth(0).getByRole('button', {name: 'Delete Personal'}).count(), 0);
    await share.tap();
    const sheet = page.locator('dialog.sheet[open]');
    await sheet.waitFor();
    const box = await rect(sheet);
    assert.ok(Math.abs(box.bottom - PHONE.height) <= 1 && box.width === PHONE.width, 'a bottom sheet');
    assert.match(await sheet.innerText(), /Host invitations: Anna \(owner\), Peter \(view\)\./);
    const [shared] = await Promise.all([sent(page, 'workspace-action'), sheet.getByRole('button', {name: 'Share', exact: true}).tap()]);
    assert.deepEqual({action: shared.action, id: shared.id}, {action: 'share', id: 'personal'});
    assert.equal(await page.locator('dialog.sheet').count() - await page.locator('dialog.sheet:not([open])').count(), 0);

    // Deleting needs the exact name typed.
    await rows.nth(1).getByRole('button', {name: 'More actions for MalReBay'}).tap();
    await rows.nth(1).getByRole('button', {name: 'Delete MalReBay'}).tap();
    await sheet.waitFor();
    const confirm = sheet.getByRole('button', {name: 'Delete workspace'});
    assert.equal(await confirm.isDisabled(), true);
    await sheet.locator('input').fill('malrebay');
    assert.equal(await confirm.isDisabled(), true);
    await sheet.locator('input').fill('MalReBay');
    const [deleted] = await Promise.all([sent(page, 'workspace-action'), confirm.tap()]);
    assert.deepEqual({action: deleted.action, id: deleted.id, confirm: deleted.confirm, name: deleted.name, generation: deleted.generation},
                     {action: 'delete', id: 'mal', confirm: true, name: 'MalReBay', generation: 'g1'});

    // Invite, from the header's menu, creates a labelled link shown once.
    await page.locator('body > .topbar .head-more > summary').tap();
    await page.locator('#invite-button').tap();
    await sheet.waitFor();
    assert.match(await sheet.innerText(), /Invite to this host/);
    await sheet.getByLabel('Label').fill('Field team');
    const [created] = await Promise.all([sent(page, 'invitation-action'), sheet.getByRole('button', {name: 'Create invitation'}).tap()]);
    assert.deepEqual({action: created.action, scope: created.scope, tier: created.tier, label: created.label},
                     {action: 'create', scope: 'host', tier: 'view', label: 'Field team'});
    const fresh = sheet.locator('.host-fresh');
    await fresh.getByRole('button', {name: 'Copy link'}).waitFor();
    assert.match(await fresh.innerText(), /“Field team” \(view\) is ready/);
    assert.equal(await fresh.locator('.invite-qr').isVisible(), false);
    assert.equal(await sheet.isVisible(), true, 'creating keeps the sheet open');
    assert.ok(await fits(page));
    await sheet.getByRole('button', {name: 'Done'}).tap();

    // A tap on the row, here over its name, opens the workspace's lobby,
    // whose back button and browser Back both return to the host page.
    await Promise.all([sent(page, 'open-workspace'), rows.nth(1).tap({position: {x: 60, y: 20}})]);
    await page.locator('#lobby-tabs').waitFor();
    assert.equal(await page.locator('#session-label').innerText(), 'Lobby · MalReBay');
    assert.equal(await page.locator('#room-back').getAttribute('aria-label'), 'Back to all workspaces');
    // The lobby's panels: drafts awaiting review, and GitHub in Connections.
    await seen(page, 'publication-list');
    await page.locator('#lobby-tab-connections').tap();
    assert.equal(typeof (await seen(page, 'github-onboarding')).ownerToken, 'string');
    await page.locator('#lobby-tab-sessions').tap();
    await page.locator('#room-back').tap();
    await rows.nth(2).waitFor();
    await page.goBack();
    await page.locator('#lobby-tabs').waitFor();
    // There the owner's Invite manages the workspace's direct invitations.
    await page.locator('body > .topbar .head-more > summary').tap();
    await page.locator('#invite-button').tap();
    await sheet.waitFor();
    assert.match(await sheet.innerText(), /Invite to MalReBay/);
    assert.match(await sheet.innerText(), /Reviewers/);
    assert.deepEqual(page.errors, []);
  } finally { await browser.close(); }
});

test('wider, a workspace row shows its actions; between, they wrap under the name', async () => {
  const browser = await chromium.launch();
  try {
    const wide = await open(browser, WIDE);
    await wide.goto(hostRoom.link);
    const row = wide.locator('#host-list > li').nth(1);
    await row.waitFor();
    for (const name of ['Open MalReBay', 'Unshare MalReBay', 'Invite to MalReBay', 'Copy a board from MalReBay',
                        'Rename MalReBay', 'Delete MalReBay']) {
      assert.equal(await row.getByRole('button', {name, exact: true}).isVisible(), true, name);
    }
    assert.equal(await row.locator('.lobby-more').isVisible(), false);
    const name = await rect(row.locator('.lobby-name')), open_ = await rect(row.getByRole('button', {name: 'Open MalReBay'}));
    assert.ok(open_.top < name.bottom + 8 && name.right <= open_.left, 'actions sit beside the name');
    assert.ok(await fits(wide));
    // Sheets are centered dialogs, and the question reads one fact per line.
    await row.getByRole('button', {name: 'Unshare MalReBay'}).click();
    const sheet = wide.locator('dialog.sheet[open]');
    await sheet.waitFor();
    const box = await rect(sheet);
    assert.ok(box.left > 100 && box.bottom < WIDE.height - 50, 'a centered dialog');
    assert.ok((await rect(sheet.locator('.host-note'))).height > 50, 'lines break');
    await sheet.getByRole('button', {name: 'Cancel'}).click();
    await wide.locator('#host-new').click();
    assert.equal(await sheet.getByRole('button', {name: 'Create', exact: true}).isDisabled(), true);
    await sheet.getByRole('button', {name: 'Cancel'}).click();

    const middle = await open(browser, MIDDLE);
    await middle.goto(hostRoom.link);
    const long = middle.locator('#host-list > li').nth(2);
    await long.waitFor();
    const title = await rect(long.locator('.lobby-name')), button = await rect(long.getByRole('button', {name: /^Open /}));
    assert.ok(button.top >= title.bottom, 'actions take their own line');
    assert.ok(await fits(middle));
  } finally { await browser.close(); }
});

test('a host guest sees shared workspaces only and loses the page when revoked', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, WIDE);
    await page.goto(guestRoom.link);
    const rows = page.locator('#host-list > li');
    await rows.first().waitFor();
    assert.equal(await rows.count(), 1);
    assert.deepEqual(await rows.first().getByRole('button').allInnerTexts(), ['Open']);
    assert.equal(await page.locator('#host-new').isVisible(), false);
    // Invite hands on this guest's own link; it manages nothing.
    await page.locator('#invite-button').click();
    await page.locator('#invite[open]').waitFor();
    assert.equal(await page.locator('#invite-tiers .invite-tier').count(), 1);
    await page.keyboard.press('Escape');
    await page.push[guestRoom.id]({t: 'bye', reason: 'revoked'});
    await page.locator('#terminal-state').waitFor();
    assert.equal(await page.locator('#terminal-title').innerText(), 'Access ended');
    assert.equal(await page.locator('#host').isVisible(), false);
  } finally { await browser.close(); }
});
