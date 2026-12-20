'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const context = {window: {}, setTimeout};
vm.runInNewContext(fs.readFileSync('relay/viewer/viewer-github.js', 'utf8'), context);

(async () => {
  const sent = [];
  let up = true;
  const client = context.window.niwaGithub.create({send: frame => (sent.push(frame), up), wait: async () => {}});

  const status = client.status();
  assert.deepEqual({...sent[0]}, {t: 'github-onboarding', action: 'status', reqId: 1});
  assert.equal(client.onFrame({t: 'github-onboarding', action: 'select', reqId: 1, ok: true}), false, 'action must match');
  assert.equal(client.onFrame({t: 'connection-action', action: 'status', reqId: 1, ok: true}), false, 'type must match');
  assert.equal(client.onFrame({t: 'github-onboarding', action: 'status', reqId: 1, ok: true, configured: true}), true);
  assert.equal((await status).configured, true);
  assert.equal(client.onFrame({t: 'github-onboarding', action: 'status', reqId: 1, ok: true}), false, 'settled once');

  const row = {id: 400, generation: 'g1', rev: 'r1'};
  const failed = client.clone(row);
  assert.deepEqual({...sent[sent.length - 1]},
                   {t: 'github-onboarding', action: 'clone', reqId: 2, repository: 400, generation: 'g1', rev: 'r1'});
  client.onFrame({t: 'github-onboarding', action: 'clone', reqId: 2, ok: false, error: 'Connect a repository first'});
  await assert.rejects(failed, /Connect a repository first/);
  up = false;
  await assert.rejects(client.select(42, 400), /Not connected/);
  up = true;

  // Device verification: show the code, poll until verified; never sends a code or token back.
  const answers = [{status: 'pending'}, {status: 'pending', interval: 10}, {status: 'ok', ok: true, verified: {user: {id: 11}}}];
  const respond = setInterval(() => {
    const frame = sent[sent.length - 1];
    if (!frame || frame.answered || frame.t !== 'github-onboarding') return;
    frame.answered = true;
    if (frame.action === 'begin') {
      client.onFrame({t: 'github-onboarding', action: 'begin', reqId: frame.reqId, ok: true,
                      userCode: 'ABCD-1234', verificationUri: 'https://github.com/login/device', interval: 5});
    } else if (frame.action === 'poll') {
      client.onFrame({t: 'github-onboarding', action: 'poll', reqId: frame.reqId, ok: true, ...answers.shift()});
    }
  }, 1);
  let shown;
  const verified = await client.verify({onCode: code => { shown = code; }});
  assert.equal(shown.userCode, 'ABCD-1234');
  assert.equal(verified.status, 'ok');
  assert.equal(sent.filter(frame => frame.action === 'poll').length, 3);
  for (const frame of sent) assert.equal(JSON.stringify(frame).includes('device'), false);

  answers.push({status: 'access_denied'});
  const denied = client.verify({onCode() {}});
  assert.match((await denied).stopped, /declined/);
  clearInterval(respond);

  // Every row action names its repository, the binding generation and the settings revision it saw.
  for (const action of ['watch', 'pause', 'resume', 'disconnect']) {
    client[action](row).catch(() => {});
    assert.deepEqual({...sent[sent.length - 1]},
                     {t: 'github-onboarding', action, reqId: sent[sent.length - 1].reqId, repository: 400, generation: 'g1', rev: 'r1'});
  }
  console.log('viewer-github ok');
  await viewSmokeTest();
  await viewRaces();
  await duringVerification();
})().catch(error => { console.error(error); process.exit(1); });

// A minimal DOM: enough to render the panel, read its text and press its buttons.
class Node {
  constructor(tag) { this.tag = tag; this.children = []; this.attrs = {}; this.text = ''; this.listeners = {}; }
  set textContent(value) { this.text = value; }
  get textContent() { return this.text + this.children.map(child => child.textContent).join(' '); }
  setAttribute(key, value) { this.attrs[key] = value; }
  addEventListener(type, fn) { this.listeners[type] = fn; }
  append(...nodes) { this.children.push(...nodes); }
  replaceChildren() { this.children = []; }
  find(label) {
    if (this.tag === 'button' && this.text === label) return this;
    for (const child of this.children) { const hit = child.find(label); if (hit) return hit; }
    return null;
  }
}

async function viewSmokeTest() {
  const doc = {createElement: tag => new Node(tag)};
  const container = new Node('div');
  const sent = [];
  let view;
  // The fake host keeps the rows the real one derives from its bindings and connections.
  const status = {configured: true, rows: [], verified: null};
  const widget = {id: 400, connection: 'github-400', repository: 'acme/widget', user: 'tester', bot: 'garden[bot]',
                  generation: 'g1', watching: false, status: 'Not watching'};
  const copied = [];
  const clipboard = {writeText: async text => { copied.push(text); }};
  let changes = 0;
  const answer = async frame => {
    sent.push(frame);
    const reply = {t: 'github-onboarding', reqId: frame.reqId, action: frame.action, ok: true};
    const row = status.rows.find(candidate => candidate.id === frame.repository);
    if (['watch', 'pause', 'resume', 'disconnect', 'clone'].includes(frame.action)) {
      assert.equal(frame.generation, row.generation, 'actions carry the generation shown');
    }
    if (frame.action === 'watch') {
      if (!frame.accept) {
        reply.ok = false;
        reply.accept = {digest: 'reviewed', disclosure: 'Watch issues on acme/widget'};
      } else {
        assert.equal(frame.accept, 'reviewed');
        Object.assign(row, {enabled: true, watching: true, rev: 'r1', status: 'Ready', admission: 'Allowed account IDs: 11, 12'});
      }
    }
    if (frame.action === 'pause') { assert.equal(frame.rev, 'r1'); Object.assign(row, {enabled: false, watching: false, rev: 'r2', status: 'Paused'}); }
    if (frame.action === 'resume') { assert.equal(frame.rev, 'r2'); Object.assign(row, {enabled: true, watching: false, rev: 'r3', status: 'Connecting'}); }
    if (frame.action === 'clone') row.checkout = 'github-400';
    if (frame.action === 'begin') Object.assign(reply, {userCode: 'ABCD-1234', interval: 0.001,
      verificationUri: 'https://github.com/login/device', installUrl: 'https://github.com/apps/niwa'});
    if (frame.action === 'poll') reply.status = 'pending';
    if (frame.action === 'select') {
      // One click: the host binds and checks out.
      assert.deepEqual([frame.installation, frame.repository], [42, 400]);
      status.verified = null;
      status.rows.push({...widget, checkout: 'github-400'});
    }
    if (frame.action === 'disconnect') {
      status.rows = status.rows.filter(candidate => candidate !== row);
      reply.remains = 'Watching is paused. The checkout, tasks and history stay.';
    }
    setImmediate(() => view.reply({...reply, ...status}));
    return true;
  };
  const asked = [];
  let confirmed = false;
  const confirm = async options => { asked.push(options); return confirmed; };
  view = context.window.niwaGithubView.create({container, send: answer, confirm, notice() {}, doc, clipboard,
                                               changed: () => { changes++; }});
  await view.refresh();
  assert.match(container.textContent, /Connect a repository so that mentioning the Niwa bot in an issue starts a task in this workspace/);
  assert.ok(container.find('Connect GitHub'));
  // The code step: install first, then the code page and the code, then what happens next; Cancel last.
  const connecting = container.find('Connect GitHub').listeners.click();
  await new Promise(resolve => setTimeout(resolve, 50));
  assert.match(container.textContent, /First time\? Install the Niwa GitHub App on one repository\.[\s\S]*Open github\.com\/login\/device and enter this code:[\s\S]*ABCD-1234[\s\S]*This page continues by itself once GitHub confirms\. The code is not a password/);
  await view.refresh();
  assert.match(container.textContent, /ABCD-1234/, 'a refresh keeps the code on screen');
  await container.find('Cancel').listeners.click();
  await connecting;
  // Verified: the choice connects and checks out in one click.
  status.verified = {user: {login: 'tester'}, installUrl: 'https://github.com/apps/niwa',
                     choices: [{installation_id: 42, repository_id: 400, full_name: 'acme/widget', private: true}]};
  await view.refresh();
  assert.match(container.textContent, /Verified as tester/);
  assert.ok(container.find('Check again'));
  await container.find('Connect & check out acme/widget (private)').listeners.click();
  assert.equal(sent.at(-2).action, 'select');
  assert.equal(sent.at(-1).action, 'status');
  assert.match(container.textContent, /acme\/widget[\s\S]*Checked out\. Not watching yet/);
  assert.ok(container.find('Add repository'));
  assert.ok(changes > 0, 'the Connections list is refreshed too');
  await container.find('Start watching').listeners.click();
  assert.match(container.textContent, /Watch issues on acme\/widget/);
  assert.equal(widget.watching, false);
  await container.find('Accept and start watching').listeners.click();
  assert.match(container.textContent, /acme\/widget[\s\S]*Watching/);
  assert.match(container.textContent, /Allowed account IDs: 11, 12/);
  assert.doesNotMatch(container.textContent, /Only you/);
  // The example names the actual bot's mention and says where the private result appears.
  const example = '@garden[bot] Find where the version is defined and suggest one test. Report privately in Niwa. Do not edit files.';
  assert.match(container.textContent, new RegExp(example.replace(/[[\]]/g, '\\$&')));
  assert.match(container.textContent, /under Sessions → Automatic in this workspace, marked “Needs you”[\s\S]*Nothing is posted to GitHub/);
  await container.find('Copy example').listeners.click();
  assert.deepEqual(copied, [example]);
  assert.match(container.textContent, /Copied/);
  assert.equal(container.textContent.includes('token'), false);
  assert.equal(sent.every(frame => frame.t === 'github-onboarding'), true);
  // Pause and Resume are targeted; each result is the next revision.
  await container.find('Pause').listeners.click();
  assert.match(container.textContent, /Paused/);
  assert.equal(container.find('Pause'), null);
  await container.find('Resume').listeners.click();
  assert.match(container.textContent, /Connecting/);
  assert.ok(container.find('Pause'));
  assert.equal(container.find('Copy example'), null);
  Object.assign(status.rows[0], {watching: true, status: 'Ready'});
  await view.refresh();
  assert.match(container.textContent, /Watching · Ready/);
  // Disconnect asks first, through the viewer's confirmation helper; declining changes nothing.
  const sentBefore = sent.length;
  await container.find('Disconnect').listeners.click();
  assert.equal(asked.length, 1);
  assert.match(asked[0].title, /Disconnect acme\/widget\?/);
  assert.equal(asked[0].danger, true);
  assert.equal(sent.length, sentBefore, 'declining sends no disconnect');
  assert.equal(status.rows.length, 1);
  confirmed = true;
  await container.find('Disconnect').listeners.click();
  assert.match(container.textContent, /Watching is paused\. The checkout, tasks and history stay/);
  assert.ok(container.find('Connect GitHub'));
  // An interrupted checkout is retried from its row.
  status.rows.push({...widget, rev: undefined});
  await view.refresh();
  assert.match(container.textContent, /Not checked out yet/);
  await container.find('Retry checkout').listeners.click();
  assert.equal(status.rows[0].checkout, 'github-400');
  // A workspace owner without host authority can pause and resume, nothing else.
  Object.assign(status, {restricted: true, verified: {user: {login: 'host'}, choices: []}});
  Object.assign(status.rows[0], {checkout: 'github-400', rev: 'r1', enabled: true, watching: true, status: 'Ready'});
  await view.refresh();
  assert.ok(container.find('Pause'));
  for (const label of ['Disconnect', 'Retry checkout', 'Start watching', 'Add repository', 'Connect GitHub']) {
    assert.equal(container.find(label), null, `${label} stays with the host owner`);
  }
  assert.equal(container.textContent.includes('Verified as'), false);
  status.rows = [];
  await view.refresh();
  assert.match(container.textContent, /No repository is connected\. The host owner connects one\./);
  status.restricted = false;
  status.configured = false;
  await view.refresh();
  assert.equal(container.hidden, true);
  assert.throws(() => { context.window.niwaGithubView.create = null; }, TypeError, 'frozen');
  console.log('viewer-github view ok');
}

async function viewRaces() {
  const doc = {createElement: tag => new Node(tag)};
  const container = new Node('div');
  const sent = [];
  const view = context.window.niwaGithubView.create({container, doc, send: frame => sent.push(frame)});
  const reply = (frame, data) => view.reply({...frame, ok: true, configured: true, ...data});
  const choices = page => ({verified: {page, pages: 2, user: {login: 'tester'},
    choices: [{full_name: `acme/repo-${page}`, repository_id: page + 1, installation_id: 42}]}});
  const initial = view.refresh();
  reply(sent.shift(), choices(0));
  await initial;

  // An automatic refresh overtakes the page request, not the user's intended page.
  const next = container.find('Next page').listeners.click();
  const refresh = view.refresh();
  const [first, second] = sent.splice(0);
  assert.deepEqual([first.page, second.page], [1, 1]);
  reply(second, choices(1));
  await refresh;
  reply(first, choices(0));
  await next;
  assert.ok(container.find('Connect & check out acme/repo-1'));

  const old = view.refresh();
  const check = container.find('Check again').listeners.click();
  const [stale, begin] = sent.splice(0);
  reply(begin, {ok: false, error: 'Verification failed'});
  await check;
  reply(stale, choices(1));
  await old;
  assert.match(container.textContent, /Verification failed/);
  assert.doesNotMatch(container.textContent, /Connect & check out/);

  const starting = container.find('Connect GitHub').listeners.click();
  const lost = sent.shift();
  assert.equal(lost.action, 'begin');
  view.disconnected();
  await Promise.race([starting, new Promise((_, reject) => setImmediate(() => reject(new Error('begin not retired'))))]);
  assert.equal(reply(lost, {userCode: 'STALE'}), false);
  assert.doesNotMatch(container.textContent, /Starting GitHub verification|STALE/);
  assert.ok(container.find('Connect GitHub'));
}

async function duringVerification() {
  const doc = {createElement: tag => new Node(tag)};
  const container = new Node('div');
  const notices = [];
  let view, polling, begins = 0;
  const firstPoll = new Promise(resolve => { polling = resolve; });
  let row = {id: 400, repository: 'acme/widget', checkout: 'github-400', rev: 'r1', enabled: true, watching: true, status: 'Ready'};
  const reply = (frame, data) => view.reply({...frame, ok: true, configured: true, ...data});
  const send = frame => {
    if (frame.action === 'poll') { polling(frame); return true; }
    if (frame.action === 'pause') row = {...row, enabled: false, watching: false, status: 'Paused'};
    if (frame.action === 'begin') reply(frame, {userCode: `CODE-${++begins}`, interval: 0.001});
    else if (frame.action === 'status' && begins) reply(frame, {rows: [row], verified: {
      user: {login: 'tester'}, choices: [{full_name: 'acme/stale', installation_id: 42, repository_id: 501}]}});
    else reply(frame, {rows: [row]});
    return true;
  };
  view = context.window.niwaGithubView.create({container, doc, send, notice: text => notices.push(text)});
  await view.refresh();
  const first = container.find('Add repository').listeners.click();
  const oldPoll = await firstPoll;
  await container.find('Pause').listeners.click();
  await view.refresh();
  assert.match(container.textContent, /CODE-1/);
  await container.find('Cancel').listeners.click();
  assert.doesNotMatch(container.textContent, /Connect & check out acme\/stale/);
  const showsPause = Boolean(container.find('Resume')) && container.textContent.includes('Paused');
  const second = container.find('Add repository').listeners.click();
  reply(oldPoll, {ok: false, error: 'Another verification replaced this one'});
  await first;
  assert.match(container.textContent, /CODE-2/);
  const staleError = container.textContent.includes('Another verification') || notices.length > 0;
  view.disconnected();
  await second;
  assert.deepEqual({showsPause, staleError}, {showsPause: true, staleError: false});
}
