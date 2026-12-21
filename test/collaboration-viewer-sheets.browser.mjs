/* Phone sheets: the lobby's rows and menus, In this room as an accordion,
 * Invite at one level, and dialogs as bottom sheets, beside the unchanged
 * wide layouts.
 *
 * The real viewer runs with every script against a stand-in host that seals
 * frames with the room's key.
 *
 * Run: node --test test/collaboration-viewer-sheets.browser.mjs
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
const WIDE = {width: 1200, height: 800};
const isolation = 'credential isolation: not verified; same-account tools may have access';
const base64url = bytes => Buffer.from(bytes).toString('base64')
  .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
// An owner link: key, write token, owner token.
function makeRoom(id, seed) {
  const secret = new Uint8Array(64).map((_, index) => (seed * 31 + index) % 256);
  return {id, secret, link: `http://localhost:${viewer.address().port}/#${id}.${base64url(secret)}`};
}
const lobbyRoom = makeRoom('lobbylobbylobby1', 1);
const sessionRoom = makeRoom('sessionsession01', 2);

const sessions = ['Release prep', 'Phone audit', 'Reconnect bug', 'Docs sweep', 'Quota review', 'Import']
  .map((name, index) => ({id: `s${index}`, name, updated: 1, preview: 'The quick brown fox jumps over the lazy dog. '.repeat(3),
    ...(index ? {} : {wakeUp: {due: '2026-11-30T07:00:00Z', label: '30 Nov 07:00', count: 2}})}));
const listing = {t: 'lobby', project: 'proj', workspace: 'ws', omitted: 0, sessions,
  schedules: [{id: 'ci', name: 'Check CI', timing: 'daily', status: 'active'}]};
const tasks = {t: 'tasks', total: 5, completed: 2, omitted: 0, omittedActive: 0, tasks: [
  {id: 3, subject: 'Restructure the dock', status: 'in-progress', owner: '/root/worker-1'},
  {id: 4, subject: 'Shorten the settings sheet', status: 'pending', blockedBy: [3]},
  {id: 5, subject: 'Re-run the renders', status: 'pending'},
  {id: 1, subject: 'Measure the screens', status: 'completed'},
  {id: 2, subject: 'Draft the mockup', status: 'completed'}]};
const commands = ['frontend', 'tdd', 'compact'].map(name => ({name, kind: 'skill'}));
const answers = {
  [lobbyRoom.id]: (frame, reply) => {
    if (frame.t === 'hello' || frame.t === 'lobby-refresh') reply(listing);
  },
  [sessionRoom.id]: (frame, reply) => {
    if (frame.t !== 'hello') return;
    reply({t: 'welcome', proto: 5, readOnly: false, workspace: 'ws', project: 'proj', lobby: true, recordCount: 1, commands});
    reply({t: 'snapshot-chunk', records: [{id: 'u', kind: 'user', text: 'Hello'}], final: true});
    reply({t: 'status', name: 'Feature work', busy: false, model: 'm', turnCount: 1});
    reply(tasks);
  },
};

async function open(browser, viewport) {
  const context = await browser.newContext({viewport, hasTouch: viewport === PHONE});
  const page = await context.newPage();
  const keys = {};
  for (const room of [lobbyRoom, sessionRoom]) {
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
    page.dropConnection = () => socket.close({code: 1001});
    send({t: 'challenge', challenge: 'c'});
    socket.onMessage(message => {
      if (typeof message === 'string') return;
      inbound = inbound.then(async () => {
        const {challenge, seq, nonce, ...frame} = JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt(
          {name: 'AES-GCM', iv: message.subarray(4, 16)}, keys[id], message.subarray(16))));
        if (challenge !== 'c' || !(seq > last)) return;
        last = seq;
        page.emit('host-frame', frame);
        answers[id](frame, response => send({...response, nonce}));
      });
    });
  });
  return page;
}
const sent = (page, type) => page.waitForEvent('host-frame', {predicate: frame => frame.t === type, timeout: 3000});
const rect = locator => locator.evaluate(node => {
  const {top, bottom, left, width, height} = node.getBoundingClientRect();
  return {top, bottom, left, width, height};
});

for (const promote of [false, true]) {
  test(`${promote ? 'promotion' : 'an identical listing'} does not pull the menu back during a drag`, async () => {
    const browser = await chromium.launch();
    try {
      const page = await open(browser, PHONE);
      await page.goto(lobbyRoom.link);
      await page.locator('#lobby-list > li').first().waitFor();
      const long = Array.from({length: 29}, (_, i) => ({id: `row${i}`, name: `Job ${i}`}));
      const job = {id: 'row29', name: 'Job 29'};
      const initial = {...listing, sessions: [...long, {...job, sessionOrigin: 'auto'}]};
      await page.push[lobbyRoom.id](initial);
      await page.locator('#lobby-automatic summary').tap();
      const row = page.locator('[data-id=row29]');
      await row.getByRole('button', {name: 'More actions for Job 29'}).tap();
      await row.locator(':popover-open').waitFor();
      const cdp = await page.context().newCDPSession(page);
      const drag = (type, y) => cdp.send('Input.dispatchTouchEvent', {type, touchPoints: y ? [{x: 40, y}] : []});
      const start = await page.evaluate(() => scrollY);
      await drag('touchStart', 90);
      await drag('touchMove', 250);
      await drag('touchMove', 510);
      await page.waitForFunction(y => scrollY < y - 250, start);
      assert.ok((await rect(row)).top > PHONE.height);
      assert.equal(await row.locator(':popover-open').count(), 1);
      const before = await row.evaluate(node => { node.dataset.stale = ''; return scrollY; });
      await page.push[lobbyRoom.id](promote ? {...listing, sessions: [job, ...long]} : initial);
      await page.waitForFunction(() => !('stale' in document.querySelector('[data-id=row29]').dataset));
      assert.equal(await page.evaluate(() => scrollY), before);
      await drag('touchEnd');
    } finally { await browser.close(); }
  });
}

test('a phone lobby row opens its session; Rename, Delete and Refresh wait in menus', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    const rows = page.locator('#lobby-list > li');
    await rows.nth(5).waitFor();
    // Tabs and New share one line, and six sessions fit the first screen.
    const tab = await rect(page.locator('#lobby-tab-sessions')), create = await rect(page.locator('#lobby-new'));
    assert.ok(create.top < tab.bottom && tab.top < create.bottom, 'New sits beside the tabs');
    assert.equal(await page.locator('#lobby-new').innerText(), '+ New');
    assert.equal(await page.locator('#lobby-new').getAttribute('aria-label'), 'New session');
    assert.equal(await page.locator('#lobby-refresh').isVisible(), false);
    assert.ok((await rect(rows.nth(0))).top <= 112, 'the first row leads the page');
    for (let index = 0; index < 6; index++) assert.ok((await rect(rows.nth(index))).height <= 88, `row ${index} is compact`);
    assert.ok((await rect(rows.nth(5))).bottom <= PHONE.height, 'six sessions fit');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    // A closed group still receives live patches, and expanding it exposes the row.
    const longList = Array.from({length: 30}, (_, i) => ({...sessions[i % sessions.length], id: `row${i}`}));
    await page.push[lobbyRoom.id]({...listing, sessions: [...longList,
      {id: 'job', name: 'Scheduled check', sessionOrigin: 'auto'}]});
    const automatic = page.locator('#lobby-automatic');
    await automatic.waitFor();
    const job = automatic.locator('.lobby-row');
    assert.equal(await job.isVisible(), false);
    await page.push[lobbyRoom.id]({t: 'lobby-session-patch', id: 'job', lateDelivery: 'Arrived late'});
    await automatic.locator('summary').tap();
    await job.getByText('Arrived late').waitFor();
    assert.ok((await rect(job)).height <= 88);
    await job.getByRole('button', {name: 'More actions for Scheduled check'}).tap();
    const action = page.getByRole('button', {name: 'Rename Scheduled check'});
    await action.focus();
    await page.push[lobbyRoom.id]({...listing, sessions: [
      {id: 'job', name: 'Scheduled check', sessionOrigin: 'user'}, ...longList]});
    await automatic.waitFor({state: 'hidden'});
    assert.equal(await action.isVisible(), true);
    assert.equal(await action.evaluate(node => node === document.activeElement), true);
    const menu = await rect(page.locator('.lobby-row-menu:popover-open'));
    assert.ok(menu.top >= 0 && menu.bottom <= PHONE.height, `menu bounds: ${menu.top}..${menu.bottom}`);
    await action.tap({trial: true});
    await page.push[lobbyRoom.id](listing);
    await page.locator('#lobby-list > li[data-id=job]').waitFor({state: 'detached'});
    // Rename and Delete appear only from the row's menu, which a pushed listing leaves open.
    const rename = rows.nth(1).getByRole('button', {name: 'Rename Phone audit'});
    assert.equal(await rename.isVisible(), false);
    await rows.nth(1).getByRole('button', {name: 'More actions for Phone audit'}).tap();
    await rename.waitFor();
    assert.ok((await rect(rename)).height >= 44);
    await rows.nth(1).evaluate(node => { node.dataset.stale = ''; });
    await page.push[lobbyRoom.id](listing);
    await page.waitForFunction(() => !('stale' in document.querySelector('#lobby-list > li:nth-child(2)').dataset));
    await rename.waitFor();
    page.once('dialog', dialog => dialog.accept());
    const [deleted] = await Promise.all([
      sent(page, 'delete-session'), rows.nth(1).getByRole('button', {name: 'Delete Phone audit'}).tap()]);
    assert.equal(deleted.id, 's1');
    assert.equal(await page.locator('.lobby-row-menu:popover-open').count(), 0, 'a chosen action closes the menu');
    // The header's menu refreshes.
    await page.locator('body > .topbar .head-more > summary').tap();
    await Promise.all([
      sent(page, 'lobby-refresh'), page.locator('.head-more-body').getByRole('button', {name: 'Refresh'}).tap()]);
    // A tap on the row, here over its name, opens its session.
    const [opened] = await Promise.all([sent(page, 'open-session'), rows.nth(2).tap({position: {x: 60, y: 20}})]);
    assert.equal(opened.id, 's2');
    await rows.nth(2).getByText('Opening…').waitFor();

    // Wider, the row keeps its three buttons and the lobby its Refresh.
    const wide = await open(browser, WIDE);
    await wide.goto(lobbyRoom.link);
    const row = wide.locator('#lobby-list > li').first();
    await row.waitFor();
    for (const name of ['Open', 'Rename', 'Delete']) {
      assert.equal(await row.getByRole('button', {name: `${name} Release prep`, exact: true}).isVisible(), true, name);
    }
    assert.equal(await row.locator('.lobby-more').isVisible(), false);
    assert.equal(await wide.locator('#lobby-refresh').isVisible(), true);
    assert.equal(await wide.locator('#lobby-refresh-menu').isVisible(), false);
    assert.equal(await wide.locator('#lobby-new').innerText(), '+ New session');
  } finally { await browser.close(); }
});

test('a bound follow-up fits before a long Inbox origin on phones', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    await page.locator('#lobby-list > li').first().waitFor();
    const origin = 'Inbox · bound follow-up · github-123456789 · rule Allowed mention · started directly';
    await page.push[lobbyRoom.id]({...listing, sessions: [{...sessions[0], kind: 'task', origin}]});
    const label = page.locator('.lobby-meta', {hasText: 'bound follow-up'});
    assert.ok(await label.evaluate(node => {
      const range = document.createRange();
      const start = node.textContent.indexOf('bound follow-up');
      range.setStart(node.firstChild, start);
      range.setEnd(node.firstChild, start + 'bound follow-up'.length);
      return range.getBoundingClientRect().right < node.closest('.lobby-facts').getBoundingClientRect().right - 12;
    }));
  } finally { await browser.close(); }
});

test('Connections follows the watcher after startup without reopening the tab', async () => {
  const browser = await chromium.launch();
  const original = answers[lobbyRoom.id];
  const row = {id: 400, repository: 'acme/widget', checkout: 'github-400', rev: 'r1', enabled: true,
    status: 'Connecting', admission: 'Allowed account IDs: 11'};
  answers[lobbyRoom.id] = (frame, reply) => {
    original(frame, reply);
    if (frame.t === 'github-onboarding') {
      if (frame.action === 'begin') {
        reply({t: frame.t, reqId: frame.reqId, action: frame.action, ok: false, error: 'Verification unavailable'});
        return;
      }
      const page = frame.page || 0;
      reply({t: frame.t, reqId: frame.reqId, action: frame.action, ok: true, configured: true,
        rows: [{...row, id: 401, repository: 'acme/other'}, row],
        verified: {user: {login: 'tester'}, page, pages: 2,
          choices: [{installation_id: 42, repository_id: page + 1, full_name: `acme/choice-${page + 1}`}]}});
    }
  };
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    await page.getByRole('tab', {name: 'Connections'}).click();
    await page.getByRole('button', {name: 'Next page'}).click();
    const last = page.getByRole('button', {name: 'Connect & check out acme/choice-2'});
    await last.waitFor();
    const pause = page.locator('.github-repo', {hasText: 'acme/widget'}).getByRole('button', {name: 'Pause'});
    await pause.focus();
    Object.assign(row, {watching: true, status: 'Ready'});
    await page.push[lobbyRoom.id]({t: 'connections-changed'});
    await page.getByText('Watching · Ready').first().waitFor();
    assert.ok(await pause.evaluate(node => node === document.activeElement));
    assert.ok(await last.isVisible());
    Object.assign(row, {watching: false, status: 'Last poll failed. Retrying.'});
    await page.push[lobbyRoom.id]({t: 'connections-changed'});
    await page.getByText('Last poll failed. Retrying.').first().waitFor();
    assert.equal(await page.getByRole('button', {name: 'Copy example'}).count(), 0);
    await page.getByRole('button', {name: 'Previous page'}).click();
    await page.getByText('Page 1 of 2').waitFor();
    row.admission = 'Allowed account IDs: 15';
    page.dropConnection();
    await page.getByText('Allowed account IDs: 15').first().waitFor({timeout: 10000});
    await page.getByRole('button', {name: 'Check again'}).click();
    await page.getByText('Verification unavailable').first().waitFor();
    assert.equal(await page.getByRole('button', {name: /Connect & check out/}).count(), 0);
  } finally {
    answers[lobbyRoom.id] = original;
    await browser.close();
  }
});

test('owner edits and confirms pending connection settings at phone size', async () => {
  const browser = await chromium.launch();
  const original = answers[lobbyRoom.id];
  const changes = [{label: 'Watch issues', from: 'Off', to: 'On'}];
  const row = {name: 'docs', connector: 'github', version: '1.0', status: 'Stopped', rev: 'r1',
    fields: [{key: 'issues', type: 'boolean', label: 'Watch issues', default: true},
      {key: 'token', label: 'Token', secret: true}], values: {}, pending: changes};
  answers[lobbyRoom.id] = (frame, reply) => {
    original(frame, reply);
    const result = values => reply({t: frame.t, reqId: frame.reqId, ...values});
    if (frame.t === 'connections-refresh') reply({t: 'connections', rows: [row]});
    if (frame.action === 'test') result({ok: true,
      test: {ok: true, account: '@doc-bot', canRead: null, canPost: false, credentialIsolation: isolation}});
    if (frame.action === 'save' && !frame.accept && !frame.values?.outbox?.reply_guidance) {
      result({accept: {digest: 'checked', disclosure: 'Matching messages start work without asking you.', changes}});
    } else if (frame.action === 'save') {
      result({ok: true});
      delete row.pending;
      reply({t: 'connections', rows: [row]});
    }
  };
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    const tab = page.getByRole('tab', {name: /Connections/});
    const refresh = sent(page, 'connections-refresh');
    await tab.click();
    assert.equal((await refresh).ownerToken, base64url(lobbyRoom.secret.slice(48)));
    const bounds = await rect(tab);
    assert.ok(bounds.left + bounds.width <= PHONE.width);
    await page.getByRole('button', {name: /docs.*Settings pending/}).click();
    const sheet = page.getByRole('dialog', {name: /docs.*github/});
    assert.ok(await sheet.getByText('Watch issues: Off → On', {exact: true}).isVisible());
    assert.equal((await rect(sheet)).bottom, PHONE.height);
    await sheet.getByRole('checkbox', {name: 'Watch issues'}).uncheck();
    let action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Test connection'}).click();
    assert.deepEqual((await action).values, {issues: false});
    await sheet.getByText('✓ @doc-bot · read unknown · post ✗').waitFor();
    await sheet.getByRole('button', {name: 'Reset to default'}).click();
    action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Accept', exact: true}).click();
    assert.equal((await action).accept, undefined);
    await sheet.getByText(/Matching messages start work/).waitFor();
    action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Accept and save'}).click();
    const accepted = await action;
    assert.equal(accepted.accept, 'checked');
    assert.equal(accepted.ownerToken, base64url(lobbyRoom.secret.slice(48)));
    assert.equal(accepted.rev, 'r1');
    assert.deepEqual(accepted.values, {});
    await sheet.waitFor({state: 'hidden'});
    await page.getByRole('tab', {name: 'Connections', exact: true}).waitFor();
    await page.getByRole('button', {name: /docs.*Stopped/}).click();
    const criterion = 'The event describes a search regression.';
    await sheet.getByRole('textbox', {name: 'Semantic criterion'}).fill(criterion);
    action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Save', exact: true}).click();
    assert.deepEqual((await action).values, {inbox: {semantic: criterion}});
    await sheet.getByRole('button', {name: 'Accept and save'}).waitFor();
    action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Accept and save'}).click();
    assert.deepEqual((await action).values, {inbox: {semantic: criterion}});
    await sheet.waitFor({state: 'hidden'});
    await page.getByRole('button', {name: /docs.*Stopped/}).click();
    const guidance = 'Use the team voice.\nDo not promise a release date.';
    await sheet.getByRole('textbox', {name: 'Public reply guidance'}).fill(guidance);
    action = sent(page, 'connection-action');
    await sheet.getByRole('button', {name: 'Save', exact: true}).click();
    assert.deepEqual((await action).values, {outbox: {reply_guidance: guidance}});
    await sheet.waitFor({state: 'hidden'});
  } finally {
    answers[lobbyRoom.id] = original;
    await browser.close();
  }
});

test('an owner adds a connection from an installed connector, phone and desktop', async () => {
  const browser = await chromium.launch();
  const original = answers[lobbyRoom.id];
  const gitlab = schema => ({name: 'gitlab', version: '1.0.0', schema, outbox: {reply_permission: 'draft_only'}, fields: [
    {key: 'host', type: 'string', label: 'GitLab origin', default: 'https://gitlab.com', choices: ['https://gitlab.example.org']},
    // Defined only by the package description; the viewer has no list of its own.
    {key: 'poll_seconds', type: 'integer', label: 'Poll interval', minimum: 5, default: 60},
    {key: 'project', type: 'string', label: 'Project', required: true},
    {key: 'token', label: 'Token', secret: true}]});
  const github = {name: 'github', version: '1.0.0', schema: 'g1', fields: [
    {key: 'repository', type: 'string', label: 'Repository', required: true}]};
  let host;
  answers[lobbyRoom.id] = (frame, reply) => {
    original(frame, reply);
    const list = () => reply({t: 'connections', rows: host.rows, connectors: host.connectors});
    if (frame.t === 'connections-refresh') list();
    if (frame.t !== 'connection-action') return;
    reply({t: frame.t, reqId: frame.reqId, ...host.replies.shift()(frame)});
    list();
  };
  try {
    for (const viewport of [PHONE, WIDE]) {
      host = {rows: [], connectors: [], replies: []};
      const page = await open(browser, viewport);
      await page.goto(lobbyRoom.link);
      await page.getByRole('tab', {name: 'Connections'}).click();
      const pane = page.locator('#lobby-connections');
      await pane.getByText('The host admin must install a connector first.', {exact: false}).waitFor();
      await page.getByRole('button', {name: '+ Add connection'}).click();
      const sheet = page.getByRole('dialog', {name: 'Add connection'});
      await sheet.getByText('No connectors are installed. Ask the host admin to install one.').waitFor();
      assert.equal(await sheet.getByRole('button', {name: 'Save', exact: true}).count(), 0);
      await sheet.getByRole('button', {name: 'Close', exact: true}).click();

      host.connectors = [github, gitlab('s1')];
      await page.push[lobbyRoom.id]({t: 'connections', rows: [], connectors: host.connectors});
      await pane.getByText('No connections yet.').waitFor();
      await page.getByRole('button', {name: '+ Add connection'}).click();
      await sheet.getByRole('textbox', {name: 'Repository'}).waitFor();
      await sheet.getByRole('textbox', {name: 'Connection name'}).fill('work');
      await sheet.getByRole('combobox', {name: 'Connector'}).selectOption('gitlab');
      const origin = sheet.getByRole('combobox', {name: 'GitLab origin'});
      // gitlab.com is the package default, but this host approves only its work origin.
      assert.equal(await origin.inputValue(), '');
      assert.equal(await sheet.getByRole('textbox', {name: 'Connection name'}).inputValue(), 'work');
      await sheet.getByRole('textbox', {name: 'Project'}).fill('group/subgroup/project');
      await sheet.getByText('Read only by the connector. Never stored in Niwa.').waitFor();
      await sheet.getByText('Saving enables the connection.', {exact: false}).waitFor();
      if (viewport === PHONE) {
        assert.equal((await rect(sheet)).bottom, PHONE.height);
        assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      }
      const test = sheet.getByRole('button', {name: 'Test connection'});
      await test.click();
      assert.equal(await origin.evaluate(node => node.validity.valid), false, 'an origin must be chosen');
      await origin.selectOption('https://gitlab.example.org');
      host.replies.push(() => ({ok: false, code: 'connection-destination',
        message: 'GitLab origin is not a host-approved destination for the connector\'s credential (connection-destination).'}));
      let action = sent(page, 'connection-action');
      await test.click();
      const probe = await action;
      assert.deepEqual({...probe, reqId: 0, ownerToken: 0}, {t: 'connection-action', reqId: 0, ownerToken: 0, action: 'test',
        name: 'work', connector: 'gitlab', schema: 's1', values: {host: 'https://gitlab.example.org', project: 'group/subgroup/project'}});
      await sheet.getByRole('status').getByText(/host-approved destination/).waitFor();

      // A connector updated on the host refuses the stale draft and reloads it, keeping what was typed.
      host.replies.push(() => { host.connectors = [github, gitlab('s2')];
        return {ok: false, stale: true, message: 'The connector changed on the host. Review the form and try again.'}; });
      action = sent(page, 'connection-action');
      await sheet.getByRole('button', {name: 'Save', exact: true}).click();
      assert.equal((await action).action, 'create');
      await sheet.getByRole('status').getByText('The connector changed on the host. Review the form.').waitFor();
      assert.equal(await sheet.getByRole('textbox', {name: 'Project'}).inputValue(), 'group/subgroup/project');
      assert.equal(await origin.inputValue(), 'https://gitlab.example.org');

      // Creation always asks; Cancel leaves the draft unsaved.
      const offer = () => ({ok: false, accept: {digest: 'd2', disclosure: 'Matching messages start work without asking you.',
        changes: [{label: 'Project', from: 'Not set', to: 'group/subgroup/project'}]}});
      host.replies.push(offer);
      action = sent(page, 'connection-action');
      await sheet.getByRole('button', {name: 'Save', exact: true}).click();
      const offered = await action;
      assert.equal(offered.schema, 's2');
      assert.equal(offered.rev, undefined);
      await sheet.getByText(/Project: Not set → group\/subgroup\/project/).waitFor();
      await sheet.getByRole('button', {name: 'Cancel'}).click();
      host.replies.push(offer, frame => {
        host.rows = [{name: frame.name, connector: 'gitlab', version: '1.0.0', status: 'Connecting', rev: 'r1', values: frame.values, fields: []}];
        return {ok: true};
      });
      action = sent(page, 'connection-action');
      await sheet.getByRole('button', {name: 'Save', exact: true}).click();
      assert.equal((await action).accept, undefined);
      action = sent(page, 'connection-action');
      await sheet.getByRole('button', {name: 'Accept and save'}).click();
      assert.equal((await action).accept, 'd2');
      await sheet.waitFor({state: 'hidden'});
      await page.getByRole('button', {name: /work · gitlab · 1\.0\.0.*Connecting/}).waitFor();
      await page.getByRole('button', {name: '+ Add connection'}).waitFor();
      await page.context().close();
    }
    // A full link without the owner token has no Connections tab and no Add.
    const full = await open(browser, WIDE);
    await full.goto(lobbyRoom.link.split('.')[0] + '.' + base64url(lobbyRoom.secret.slice(0, 48)));
    await full.locator('#lobby-list > li').first().waitFor();
    assert.equal(await full.getByRole('tab', {name: /Connections/}).count(), 0);
    assert.equal(await full.locator('#connection-add').count(), 0);
  } finally {
    answers[lobbyRoom.id] = original;
    await browser.close();
  }
});

test('a shared receipt opens the exact Outbox send only for an owner', async () => {
  const browser = await chromium.launch();
  const original = answers[sessionRoom.id];
  const text = 'EXACT REPLY FOR THE SECOND SEND';
  const receipt = id => ({id, kind: 'agent-notice', mailType: 'report', sender: '/outbox',
    outboxId: id, text: 'Public reply sent.'});
  answers[sessionRoom.id] = (frame, reply) => {
    if (frame.t === 'hello') {
      reply({t: 'welcome', proto: 5, readOnly: !frame.ownerToken, recordCount: 2});
      reply({t: 'snapshot-chunk', records: [receipt('send-1'), receipt('send-2')], final: true});
    } else if (frame.t === 'outbox-receipt' && frame.id === 'send-2') {
      reply({t: frame.t, id: frame.id, text});
    }
  };
  try {
    const guest = await open(browser, PHONE);
    await guest.goto(sessionRoom.link.split('.')[0] + '.' + base64url(sessionRoom.secret.slice(0, 32)));
    await guest.getByText('Public reply sent.', {exact: true}).last().waitFor({state: 'visible', timeout: 3000});
    assert.equal(await guest.getByRole('button', {name: 'Open Outbox send'}).count(), 0);
    assert.equal(await guest.getByRole('button', {name: 'Open transcript'}).count(), 0);
    assert.equal(await guest.getByText(text).count(), 0);

    const owner = await open(browser, PHONE);
    await owner.goto(sessionRoom.link);
    const button = owner.getByRole('button', {name: 'Open Outbox send'}).last();
    await button.waitFor({timeout: 3000});
    assert.equal(await owner.getByText(text).count(), 0);
    const [frame] = await Promise.all([sent(owner, 'outbox-receipt'), button.click()]);
    assert.equal(frame.id, 'send-2');
    const dialog = owner.getByRole('dialog', {name: 'Outbox send'});
    await dialog.getByText(text).waitFor();
    // At phone size the exact sent text sits inside the viewport, not clipped at an edge.
    const box = await dialog.boundingBox();
    assert.ok(box.x >= 0 && box.y >= 0 && box.x + box.width <= PHONE.width && box.y + box.height <= PHONE.height,
              `Outbox dialog is clipped: ${JSON.stringify(box)}`);
    assert.doesNotMatch(await owner.locator('#transcript').innerText(), new RegExp(text));
    assert.equal(await guest.getByText(text).count(), 0);
  } finally {
    answers[sessionRoom.id] = original;
    await browser.close();
  }
});

test('a task owner sees private issue guidance while typing and keeps the draft on release', async () => {
  const browser = await chromium.launch();
  const original = answers[sessionRoom.id];
  answers[sessionRoom.id] = (frame, reply) => {
    original(frame, response => reply(response.t === 'welcome' ? {...response, roomKind: 'task'} : response));
    if (frame.t === 'hello') reply({t: 'composer-context', issues: ['forge / issue:7']});
  };
  try {
    const page = await open(browser, PHONE);
    await page.goto(sessionRoom.link);
    const label = page.locator('#composer-scope');
    const draft = page.locator('#composer-input');
    await label.getByText('Private guidance · forge / issue:7').waitFor({timeout: 3000});
    await draft.fill('>Draft guidance\nDo not post.');
    assert.equal(await label.isVisible(), true);
    await page.push[sessionRoom.id]({t: 'composer-context', issues: []});
    await label.waitFor({state: 'hidden', timeout: 3000});
    assert.equal(await draft.inputValue(), '>Draft guidance\nDo not post.');
    assert.equal(await draft.evaluate(node => node === document.activeElement), true);
  } finally {
    answers[sessionRoom.id] = original;
    await browser.close();
  }
});

test('Inbox settings render semantic and default new threads to Start task without an override', async () => {
  const browser = await chromium.launch();
  const original = answers[lobbyRoom.id];
  const row = {name: 'docs', status: 'Stopped', rev: 'r1', fields: [], inbox: {semantic: 'Package criterion'},
    values: {inbox: {semantic: 'Owner criterion', future_key: 1}}};
  answers[lobbyRoom.id] = (frame, reply) => {
    original(frame, reply);
    if (frame.t === 'connections-refresh') reply({t: 'connections', rows: [row]});
    if (frame.action === 'test') reply({t: frame.t, reqId: frame.reqId, ok: true,
      test: {ok: true, canRead: true, canPost: true, credentialIsolation: isolation}});
  };
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    await page.getByRole('tab', {name: 'Connections'}).click();
    await page.getByRole('button', {name: /docs.*Stopped/}).click();
    const sheet = page.getByRole('dialog', {name: 'docs'});
    const criterion = sheet.getByRole('textbox', {name: 'Semantic criterion'});
    const routing = sheet.getByRole('combobox', {name: 'New threads'});
    assert.ok(await sheet.getByText('With Ask router, Workspace chat also routes incoming work.').isVisible());
    const tested = async () => {
      const action = sent(page, 'connection-action');
      await sheet.getByRole('button', {name: 'Test connection'}).click();
      return (await action).values;
    };
    assert.equal(await criterion.inputValue(), 'Owner criterion');
    assert.equal(await routing.inputValue(), 'start_task');
    assert.equal(await sheet.getByRole('button', {name: 'Save', exact: true}).isDisabled(), true);
    assert.deepEqual(await tested(), {inbox: {semantic: 'Owner criterion', future_key: 1}});
    await sheet.getByRole('status').getByText(isolation, {exact: false}).waitFor({timeout: 3000});
    // Only the semantic override is explicit, so its reset is the one visible.
    await sheet.getByRole('button', {name: 'Reset to default'}).click();
    assert.equal(await criterion.inputValue(), '');
    assert.equal(await criterion.getAttribute('placeholder'), 'Package criterion');
    await routing.selectOption('ask_router');
    assert.deepEqual(await tested(), {inbox: {future_key: 1, on_new_thread: 'ask_router'}});
  } finally {
    answers[lobbyRoom.id] = original;
    await browser.close();
  }
});

test('a busy connection keeps the phone draft until the listed revision changes', async () => {
  const browser = await chromium.launch();
  const original = answers[lobbyRoom.id];
  const row = {name: 'docs', status: 'Stopped', rev: 'r1', values: {}, fields: []};
  const refusals = [
    {code: 'connection-busy', message: 'Connection is busy in Emacs. Try again.'},
    // The file can change and then be restored before the refresh is sent.
    {stale: true, message: 'Connection changed in Emacs.'},
    {stale: true, message: 'Connection changed in Emacs.'},
  ];
  answers[lobbyRoom.id] = (frame, reply) => {
    original(frame, reply);
    if (frame.t === 'connection-action') {
      reply({t: frame.t, reqId: frame.reqId, ok: false, ...refusals.shift()});
      row.status += '.';
      if (!refusals.length) {
        row.rev = 'r2';
        row.values = {inbox: {semantic: 'New in Emacs'}};
      }
    }
    if (frame.t === 'connections-refresh' || frame.t === 'connection-action') reply({t: 'connections', rows: [row]});
  };
  try {
    const page = await open(browser, PHONE);
    await page.goto(lobbyRoom.link);
    await page.getByRole('tab', {name: 'Connections'}).click();
    await page.getByRole('button', {name: /docs.*Stopped/}).click();
    const sheet = page.getByRole('dialog', {name: 'docs'});
    const input = sheet.getByRole('textbox', {name: 'Semantic criterion'});
    const save = sheet.getByRole('button', {name: 'Save', exact: true});
    await input.fill('My unsaved criterion');
    for (const [index, status] of ['Stopped.', 'Stopped..', 'Stopped...'].entries()) {
      const request = sent(page, 'connection-action');
      await save.click();
      assert.equal((await request).values.inbox.semantic, 'My unsaved criterion');
      // Wait until the listing that follows the refusal has been rendered.
      await page.locator('#lobby-connections').getByText(status, {exact: true}).waitFor({state: 'attached'});
      if (index === 0) assert.match(await sheet.getByRole('status').innerText(), /busy.*try again/i);
      assert.equal(await input.inputValue(), index === 2 ? 'New in Emacs' : 'My unsaved criterion');
    }
    assert.match(await sheet.getByRole('status').innerText(), /reloaded/i);
  } finally {
    answers[lobbyRoom.id] = original;
    await browser.close();
  }
});

test('In this room is an accordion on a phone and the plain sidebar when wide', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, PHONE);
    await page.goto(sessionRoom.link);
    await page.locator('#room-button').tap();
    const open_ = () => page.evaluate(() => [...document.querySelectorAll('#session-box .dock-disclosure-body > details')]
      .filter(node => node.open && !node.hidden).map(node => node.id));
    await page.locator('#tasks-list .task').first().waitFor();
    assert.deepEqual(await open_(), ['activity']);
    // Closed sections say what they hold; completed tasks fold to a count.
    assert.equal(await page.locator('#tasks-count').innerText(), '2/5 tasks');
    assert.equal(await page.locator('#commands-summary').innerText(), '3 commands');
    assert.equal(await page.locator('#tasks-list .task:visible').count(), 3);
    const fold = page.getByRole('button', {name: '✓ 2 completed'});
    await fold.tap();
    assert.equal(await page.locator('#tasks-list .task:visible').count(), 5);
    await fold.tap();
    // The sheet ends at the screen's bottom edge and shows the whole room.
    const sheet = await rect(page.locator('#session-box'));
    assert.equal(sheet.bottom, PHONE.height);
    assert.ok(sheet.top >= 16);
    assert.ok(await page.locator('#session-box').evaluate(node => node.scrollHeight <= node.clientHeight), 'nothing is below the fold');
    for (const summary of await page.locator('#session-box .dock-disclosure-body summary:visible').all()) {
      assert.ok((await rect(summary)).height >= 44);
    }
    // Opening a section closes the one that was open.
    await page.locator('#commands-box > summary').tap();
    await page.waitForFunction(() => !document.getElementById('activity').open);
    assert.deepEqual(await open_(), ['commands-box']);
    await page.locator('#privacy-box > summary').tap();
    await page.waitForFunction(() => !document.getElementById('commands-box').open);
    assert.deepEqual(await open_(), ['privacy-box']);

    const wide = await open(browser, WIDE);
    await wide.goto(sessionRoom.link);
    await wide.locator('#tasks-list .task').nth(4).waitFor();
    assert.equal(await wide.locator('#tasks-list .task:visible').count(), 5);
    assert.equal(await wide.locator('.task-fold').isVisible(), false);
    assert.equal(await wide.locator('#tasks-count').isVisible(), false);
    // Sections keep their own state, and Progress cannot be collapsed.
    await wide.locator('#commands-box > summary').click();
    await wide.evaluate(() => document.querySelector('#activity > summary').click());
    await wide.waitForTimeout(100);
    assert.deepEqual(await wide.evaluate(() => ['activity', 'commands-box'].map(id => document.getElementById(id).open)), [true, true]);
  } finally { await browser.close(); }
});

test('phone sheets rise from the bottom inside the safe areas; Invite shows one level', async () => {
  const browser = await chromium.launch();
  try {
    const page = await open(browser, PHONE);
    await page.goto(sessionRoom.link);
    await page.locator('#tasks-list .task').first().waitFor({state: 'attached'});
    await page.addStyleTag({content: ':root{--safe-top:47px;--safe-bottom:34px}'});
    await page.evaluate(() => {
      window.copied = [];
      Object.defineProperty(navigator, 'clipboard', {configurable: true, value: {writeText: async text => window.copied.push(text)}});
    });
    await page.locator('body > .topbar .head-more > summary').tap();
    await page.locator('#invite-button').tap();
    const invite = page.locator('#invite');
    const box = await rect(invite);
    assert.deepEqual([box.left, box.width, box.bottom], [0, PHONE.width, PHONE.height]);
    assert.equal(await invite.locator('.sheet-title').evaluate(node => getComputedStyle(node).fontSize), '17px');
    assert.equal(await invite.locator('.sheet-form').evaluate(node => getComputedStyle(node).paddingLeft), '16px');
    assert.equal(await invite.locator('.sheet-form').evaluate(node => getComputedStyle(node).paddingBottom), '48px');
    // The least access leads; its code is on screen without scrolling.
    const levels = invite.getByRole('group', {name: 'Access'}).getByRole('button');
    assert.deepEqual(await levels.allInnerTexts(), ['View', 'Full', 'Owner']);
    assert.deepEqual(await levels.evaluateAll(nodes => nodes.map(node => node.getAttribute('aria-pressed'))), ['true', 'false', 'false']);
    assert.ok(await invite.evaluate(node => node.scrollHeight <= node.clientHeight));
    assert.ok((await rect(invite.locator('#invite-qr svg'))).bottom <= PHONE.height);
    const code = () => invite.locator('#invite-qr svg').evaluate(node => node.outerHTML);
    const viewCode = await code();
    await levels.nth(1).tap();
    assert.notEqual(await code(), viewCode);
    assert.match(await invite.locator('#invite-tiers .sheet-note').innerText(), /^Full: prompt, interrupt, answer\. Each link is a bearer credential/);
    // One button copies the chosen level's link: the key and write token.
    const copy = invite.getByRole('button', {name: /^Cop/});
    assert.deepEqual(await copy.allInnerTexts(), ['Copy full link']);
    await copy.tap();
    assert.deepEqual(await page.evaluate(() => window.copied),
                     [`${sessionRoom.link.split('#')[0]}#${sessionRoom.id}.${base64url(sessionRoom.secret.slice(0, 48))}`]);
    assert.equal(await invite.getByRole('button', {name: 'Done'}).isVisible(), false);
    await invite.getByRole('button', {name: 'Close'}).tap();
    assert.equal(await invite.evaluate(node => node.open), false);
    // A sheet taller than the screen stops below the status bar and scrolls.
    await page.evaluate(() => {
      const sheet = document.getElementById('rooms');
      sheet.querySelector('.sheet-note').append(...Array.from({length: 60}, () => document.createElement('br')));
      sheet.showModal();
    });
    const tall = await rect(page.locator('#rooms'));
    assert.deepEqual([tall.top, tall.bottom], [47 + 16, PHONE.height]);
    await page.locator('#rooms').evaluate(node => { node.scrollTop = 400; });
    const close = await rect(page.locator('#rooms .sheet-close'));
    assert.ok(close.top >= tall.top && close.bottom <= tall.top + 60, 'the close control stays in reach');
    assert.ok(close.width >= 44 && close.height >= 44);

    // Wider, sheets stay centered dialogs and Invite lists every level.
    const wide = await open(browser, WIDE);
    await wide.goto(sessionRoom.link);
    await wide.locator('#invite-button').click();
    const dialog = await rect(wide.locator('#invite'));
    assert.ok(dialog.left > 300 && dialog.bottom < WIDE.height && dialog.width <= 540);
    assert.equal(await wide.locator('#invite .sheet-close').isVisible(), false);
    assert.equal(await wide.locator('#invite .invite-tier').count(), 3);
    assert.equal(await wide.locator('#invite-qr').isVisible(), false, 'a code shows only when asked for');
    assert.equal(await wide.locator('#invite').getByRole('button', {name: 'Done'}).isVisible(), true);
  } finally { await browser.close(); }
});
