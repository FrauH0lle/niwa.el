/* A phone's dock: a one-row composer over one status line at one height,
 * with the Activity sheet holding what a wider window stacks above it.
 *
 * The real viewer runs with every script against a stand-in host that
 * seals frames with the room's key.
 *
 * Run: node --test test/collaboration-viewer-dock.browser.mjs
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
const {chromium} = createRequire(resolve(root, 'shared-editing/package.json'))('playwright');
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

const ROOM = 'sessionsession01';
const secret = new Uint8Array(64).map((_, index) => (62 + index) % 256);
const key = await crypto.subtle.importKey('raw', secret.slice(0, 32), 'AES-GCM', false, ['encrypt', 'decrypt']);
const records = Array.from({length: 12}, (_, n) => ({id: `r${n}`, kind: n % 2 ? 'assistant' : 'user',
  text: `Turn ${n}. ` + 'The quick brown fox jumps over the lazy dog. '.repeat(n % 2 ? 14 : 1)}));
const work = {t: 'background-work', rows: [
  {key: 'blocked', kind: 'agent', path: '/root/verifier', status: 'blocked', statusLabel: 'Blocked', description: 'Verify the dock'},
  {key: 'agent', kind: 'agent', path: '/root/worker', status: 'running', statusLabel: 'Running', description: 'Audit the layout', toolUseId: 't1'},
  {key: 'bash', kind: 'bash', owner: '/root', id: 'x1', status: 'running', statusLabel: 'Running', description: 'Run tests',
    previewAvailable: true, preview: ['ok 1', 'ok 2', ''], toolUseId: 't2'},
  {key: 'monitor', kind: 'monitor', owner: '/root', id: 'x2', status: 'running', statusLabel: 'Watching', description: 'Watch CI'}]};
const goal = {t: 'goal', goal: {id: 'g', objective: 'Calm the phone viewer', status: 'active', turns: 3,
  tokenBudget: 100000, tokensUsed: 40210, seconds: 250}};
const wakeUps = {t: 'pending-wake-ups', final: true, records: [{due: 20, short: '10:38', time: '10:38 UTC', note: 'Check CI'}]};
const queue = {t: 'queue', pending: 2, paused: false, own: [{id: 7, position: 2, text: 'Also check the lobby'}]};

// A page in the room at SECRET's first LENGTH bytes: 64 owner, 48 full, 32 view.
async function room(browser, viewport, length = 64) {
  const context = await browser.newContext({viewport, hasTouch: viewport.width < 700});
  const page = await context.newPage();
  page.received = [];
  await context.routeWebSocket(/\/r\//, socket => {
    let outbound = Promise.resolve(), last = 0;
    const seal = async frame => {
      const nonce = crypto.getRandomValues(new Uint8Array(12));
      const sealed = new Uint8Array(await crypto.subtle.encrypt({name: 'AES-GCM', iv: nonce}, key,
        new TextEncoder().encode(JSON.stringify(frame))));
      const envelope = new Uint8Array(16 + sealed.length);
      envelope.set(nonce, 4);
      envelope.set(sealed, 16);
      return Buffer.from(envelope);
    };
    const send = frame => (outbound = outbound.then(async () => socket.send(await seal(frame))));
    page.push = send;
    send({t: 'challenge', challenge: 'c'});
    socket.onMessage(async message => {
      if (typeof message === 'string') return;
      const {challenge, seq, nonce, ...frame} = JSON.parse(new TextDecoder().decode(await crypto.subtle.decrypt(
        {name: 'AES-GCM', iv: message.subarray(4, 16)}, key, message.subarray(16))));
      if (challenge !== 'c' || !(seq > last)) return;
      last = seq;
      page.received.push(frame);
      if (frame.t !== 'hello') return;
      send({t: 'welcome', proto: 5, readOnly: !frame.writeToken, workspace: 'ws', project: 'general', nonce,
        recordCount: records.length, commands: [{name: 'tdd', kind: 'skill'}, {name: 'compact', kind: 'command'}]});
      send({t: 'snapshot-chunk', records, final: true, nonce});
      send({t: 'status', name: 'Feature work', busy: false, mode: 'edits', model: 'opus', turnCount: 6, nonce});
      if (frame.ownerToken) send({t: 'recovery', models: ['opus'], model: 'opus', presets: [], providers: [], nonce});
    });
  });
  await page.goto(`http://127.0.0.1:${viewer.address().port}/#${ROOM}.${Buffer.from(secret.slice(0, length)).toString('base64url')}`);
  await page.locator('#status-session').getByText('opus · edits').waitFor();
  return page;
}
const sent = (page, type) => page.received.filter(frame => frame.t === type);
const until = async (check, what) => {
  for (let n = 0; n < 200; n++) { if (check()) return; await new Promise(done => setTimeout(done, 10)); }
  assert.fail(`timed out waiting for ${what}`);
};
const dock = page => page.evaluate(() => ({
  height: document.querySelector('.dock').getBoundingClientRect().height,
  composer: document.getElementById('composer').getBoundingClientRect().top,
  line: document.querySelector('.modeline').getBoundingClientRect().height,
  fits: document.documentElement.scrollWidth <= innerWidth}));

test('a phone dock keeps one height while work starts, queues and ends', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser, {width: 375, height: 629});
    const idle = await dock(page);
    assert.ok(idle.height <= 116, `idle dock is ${idle.height}px`);
    assert.equal(await page.locator('#status-activity').textContent(), 'Settings›');
    await page.push({t: 'status', name: 'Feature work', busy: true, mode: 'edits', model: 'opus', turnCount: 6});
    await page.locator('#status-session .status-spin').waitFor();
    assert.equal(await page.locator('#stop-button').isVisible(), true);
    for (const frame of [work, goal, wakeUps, queue]) await page.push(frame);
    await page.locator('#status-activity').getByText('1 blocked · 3 running · +4').waitFor();
    assert.deepEqual(await dock(page), idle, 'work, queue, goal and wake-up leave the dock as it was');
    assert.ok(idle.line < 50 && idle.fits, 'the status line is one line that fits');
    for (const id of ['#background-work', '#own-queue', '#assistant-working', '#queue-state', '#pending-schedules-button']) {
      assert.equal(await page.locator(id).isVisible(), false, `${id} leaves the dock`);
    }
    await page.push({t: 'background-work', rows: [{...work.rows[0]}]});
    await page.push({t: 'queue', pending: 2, paused: true, own: queue.own});
    await page.locator('#status-activity').getByText('1 blocked · 2 queued, paused · +2').waitFor();
    assert.deepEqual(await dock(page), idle);

    // A wider window keeps the stacked dock and none of the phone's controls.
    await page.setViewportSize({width: 1200, height: 800});
    for (const id of ['#background-work', '#own-queue', '#modeline', '#attach-button']) {
      assert.equal(await page.locator(id).isVisible(), true, `${id} shows on a wide window`);
    }
    for (const id of ['#status-session', '#status-activity', '#composer-more', '#activity-close']) {
      assert.equal(await page.locator(id).isVisible(), false, `${id} is the phone's`);
    }
  } finally { await browser.close(); }
});

test('the Activity sheet holds work, queued prompts, schedules and the goal with their actions', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser, {width: 375, height: 629});
    for (const frame of [work, goal, wakeUps, queue]) await page.push(frame);
    await page.locator('#status-activity').getByText('1 blocked').waitFor();
    await page.locator('#status-activity').tap();
    const sheet = page.getByRole('dialog', {name: 'Activity'});
    assert.deepEqual(await sheet.locator('.background-row').evaluateAll(rows => rows.map(row => row.dataset.key)),
      ['blocked', 'agent', 'bash', 'monitor']);
    assert.equal(await sheet.evaluate(node => node.scrollHeight <= node.clientHeight
      && node.getBoundingClientRect().top >= 0), true, 'the staged sheet fits without scrolling');
    await sheet.locator('[data-key="bash"] .background-toggle').tap();
    assert.equal(await sheet.locator('[data-key="bash"] .background-preview').innerText(), 'ok 1\nok 2\n');
    await sheet.locator('[data-key="bash"] [data-stop]').tap();
    await until(() => sent(page, 'background-stop').length, 'the stop request');
    assert.equal(sent(page, 'background-stop')[0].id, 'x1');
    await sheet.getByRole('button', {name: 'Retract'}).tap();
    await until(() => sent(page, 'retract').length, 'the retraction');
    assert.equal(sent(page, 'retract')[0].id, 7);
    assert.equal(await sheet.getByText('2 follow-ups waiting').isVisible(), true);

    await sheet.getByRole('button', {name: /Goal active/}).tap();
    const goalSheet = page.getByRole('dialog', {name: 'Session Goal'});
    await goalSheet.getByText('Calm the phone viewer').waitFor();
    await goalSheet.getByRole('button', {name: 'Close'}).tap();
    await sheet.getByRole('button', {name: /Pending wake-ups/}).tap();
    const schedules = page.getByRole('dialog', {name: 'Pending schedules'});
    await schedules.getByText('10:38 UTC').waitFor();
    await schedules.getByRole('button', {name: 'Close'}).tap();
    assert.equal(await sheet.isVisible(), true, 'the sheets it opens return to it');

    // Going to the conversation takes the sheet out of the way.
    await sheet.locator('[data-key="bash"]').getByRole('button', {name: 'Show in conversation'}).tap();
    await until(() => sent(page, 'background-locate').length, 'the locate request');
    assert.equal(await page.locator('.activity-panel').isVisible(), false);
    await page.locator('#status-activity').tap();
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('.activity-panel').isVisible(), false);
    assert.equal(await page.evaluate(() => document.activeElement.id), 'status-activity');
  } finally { await browser.close(); }
});

test('the composer rests as one row whose menu reaches attach, skills, identity and the editor', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser, {width: 375, height: 629});
    const tops = () => page.locator('#composer-more, #composer-input, #send-button').evaluateAll(nodes =>
      nodes.map(node => { const box = node.getBoundingClientRect(); return Math.round(box.top + box.height / 2); }));
    const row = await tops();
    assert.equal(new Set(row).size, 1, `menu, field and Send share a row: ${row}`);
    assert.equal(await page.locator('#stop-button').isVisible(), false, 'Interrupt shows only while busy');
    const more = page.locator('#composer-more');
    const items = page.getByRole('menuitem');
    await more.tap();
    assert.match((await items.allInnerTexts()).join('|').replace(/\s+/g, ' '),
      /^Attach files\|Skills and commands 2\|Posting as .+ Change\|Expand editor$/);
    const chooser = page.waitForEvent('filechooser');
    await items.nth(0).tap();
    await chooser;
    await more.tap();
    await items.nth(2).tap();
    assert.equal(await page.locator('#you-menu').evaluate(node => node.open), true);
    await page.locator('#you-menu > summary').tap();
    await more.tap();
    await items.nth(3).tap();
    assert.equal(await page.locator('#composer .expandable-input').evaluate(node => node.classList.contains('expanded')), true);
    assert.equal(await page.locator('#attach-button').isVisible(), true, 'the expanded editor is the full form');
    await page.locator('#composer .input-expand').tap();

    // A draft of several lines has the full form while it is being written.
    const input = page.locator('#composer-input');
    await input.fill('one line');
    assert.equal(await page.locator('#attach-button').isVisible(), false);
    await input.fill('first\nsecond');
    assert.equal(await page.locator('#attach-button').isVisible(), true);
    assert.ok(await input.evaluate(node => node.getBoundingClientRect().height) > 50);
    await page.locator('body > .topbar .wordmark').tap();
    await more.waitFor();
    assert.equal(await input.inputValue(), 'first\nsecond');
    assert.equal(new Set(await tops()).size, 1, 'left alone, the draft rests as one row again');
    await more.tap();
    await items.nth(1).tap();
    assert.equal(await page.locator('#session-box').evaluate(node => node.open), true);

    // The left half opens an owner's settings; a guest's only reports.
    await page.locator('#room-button').tap();
    await page.locator('#status-session').tap();
    await page.getByRole('dialog', {name: 'Session settings'}).waitFor();
    const guest = await room(browser, {width: 375, height: 629}, 48);
    assert.equal(await guest.locator('#status-session').isDisabled(), true);
    assert.equal(await guest.locator('#status-activity').isVisible(), false, 'a guest with nothing going on has no right half');
  } finally { await browser.close(); }
});
