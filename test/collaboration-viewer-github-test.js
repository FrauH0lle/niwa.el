'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const context = {window: {}};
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

  const failed = client.clone();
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

  const step = status => client.nextStep(status);
  assert.equal(step({configured: false}), 'unavailable');
  assert.equal(step({configured: true}), 'connect');
  assert.equal(step({configured: true, verified: {}}), 'choose');
  assert.equal(step({configured: true, binding: {}}), 'clone');
  assert.equal(step({configured: true, binding: {checkout: {}}}), 'watch');
  assert.equal(step({configured: true, binding: {checkout: {}}, watching: true}), 'watching');
  console.log('viewer-github ok');
  await viewSmokeTest();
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
  const status = {configured: true, verified: null, binding: null};
  const copied = [];
  const clipboard = {writeText: async text => { copied.push(text); }};
  const answer = async frame => {
    sent.push(frame);
    const reply = {t: 'github-onboarding', reqId: frame.reqId, action: frame.action, ok: true};
    if (frame.action === 'watch') {
      if (!frame.accept) {
        reply.ok = false;
        reply.accept = {digest: 'reviewed', disclosure: 'Watch issues on acme/widget'};
      } else {
        assert.equal(frame.accept, 'reviewed');
        status.watching = true;
      }
    }
    if (frame.action === 'disconnect') {
      status.binding = null;
      status.watching = false;
      reply.remains = 'Watching is paused. The checkout, tasks and history stay.';
    }
    setImmediate(() => view.reply({...reply, ...status}));
    return true;
  };
  view = context.window.niwaGithubView.create({container, send: answer, notice() {}, doc, clipboard});
  await view.refresh();
  assert.match(container.textContent, /Connect one repository/);
  assert.ok(container.find('Connect GitHub'));
  status.binding = {repository: 'acme/widget', user: 'tester', bot: 'garden[bot]', checkout: {status: 'ready'}};
  await view.refresh();
  assert.match(container.textContent, /Not watching yet/);
  await container.find('Start watching').listeners.click();
  assert.match(container.textContent, /Watch issues on acme\/widget/);
  assert.equal(status.watching, undefined);
  await container.find('Accept and start watching').listeners.click();
  assert.equal(status.watching, true);
  assert.match(container.textContent, /mention garden\[bot\]/);
  // The example copies the actual bot's mention and says where the private result appears.
  const example = '@garden[bot] Find where the version is defined and suggest one test. Report privately in Niwa. Do not edit files.';
  assert.match(container.textContent, new RegExp(example.replace(/[[\]]/g, '\\$&')));
  assert.match(container.textContent, /task here in Niwa, not as a GitHub comment/);
  await container.find('Copy example').listeners.click();
  assert.deepEqual(copied, [example]);
  assert.match(container.textContent, /Copied/);
  assert.equal(container.textContent.includes('token'), false);
  assert.equal(sent.every(frame => frame.t === 'github-onboarding'), true);
  await container.find('Disconnect').listeners.click();
  assert.match(container.textContent, /Watching is paused\. The checkout, tasks and history stay/);
  assert.ok(container.find('Connect GitHub'));
  status.configured = false;
  await view.refresh();
  assert.equal(container.hidden, true);
  assert.throws(() => { context.window.niwaGithubView.create = null; }, TypeError, 'frozen');
  console.log('viewer-github view ok');
}
