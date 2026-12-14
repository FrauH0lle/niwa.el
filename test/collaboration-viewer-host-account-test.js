/* Host account view assertions.
 * Run: node test/collaboration-viewer-host-account-test.js
 */
'use strict';

const assert = require('node:assert/strict');
const {Element, load, textOf} = require('./collaboration-viewer-dom');

const plain = value => JSON.parse(JSON.stringify(value));

function walk(node, visit) {
  if (!node || typeof node === 'string') return;
  visit(node);
  node.children.forEach(child => walk(child, visit));
}

function find(root, predicate) {
  const found = [];
  walk(root, node => { if (predicate(node)) found.push(node); });
  return found;
}

const byText = (root, text, tag = 'button') =>
  find(root, node => node.tagName === tag && textOf(node) === text)[0];

function build() {
  const container = new Element('div');
  const document = {createElement: tag => new Element(tag), activeElement: null};
  const window = {};
  load('relay/viewer/viewer-host-account.js', {window, document, console, Promise});
  const sent = [];
  const notices = [];
  const view = window.niwaHostAccountView.create({
    container, send: frame => { sent.push(plain(frame)); return true; },
    notice: message => notices.push(message),
  });
  return {container, view, sent, notices, document};
}

const providers = [
  {id: 'Codex', name: 'Codex', kind: 'login', signedIn: false, status: 'signed-out'},
  {id: 'Claude Code', name: 'Claude Code', kind: 'login', signedIn: false, status: 'signed-out'},
  {id: 'OpenAI', name: 'OpenAI', kind: 'api-key', signedIn: false, status: 'signed-out'},
];

// An unconfigured host leads with Sign in; the panel explains the scope and
// lists each provider only once opened.
{
  const {container, view} = build();
  assert.equal(container.children.length, 0);
  view.frame({t: 'account', configured: false, provprovider: 0});
  assert.equal(container.children.length, 0, 'a malformed frame shows nothing');
  view.frame({t: 'account', configured: false, providers});
  assert.equal(textOf(container), 'Sign in to a model provider');
  byText(container, 'Sign in to a model provider').dispatch('click');
  assert.match(textOf(container), /used across your Niwa instance, including background tasks/);
  assert.match(textOf(container), /Codex[\s\S]*Claude Code[\s\S]*OpenAI/);
  view.frame({t: 'account', configured: true, providers});
  assert.ok(byText(container, 'Model account'), 'a configured host offers Model account');
}

// Codex shows its device code and a https page; Claude takes the pasted code,
// which leaves the field when sent; an unsafe URL is never linked.
{
  const {container, view, sent} = build();
  view.frame({t: 'account', configured: false, providers});
  byText(container, 'Sign in to a model provider').dispatch('click');
  const row = name => find(container, node => node.dataset.provider === name)[0];
  byText(row('Codex'), 'Sign in').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'account-action', reqId: 1, action: 'login', provider: 'Codex'});
  view.frame({t: 'account', configured: false, providers: [
    {...providers[0], status: 'login', code: 'ABCD-1234', url: 'https://auth.example/device'},
    {...providers[1], status: 'login', opId: 'op-1', url: 'javascript:alert(1)'}]});
  assert.equal(find(container, node => node.tagName === 'a')[0].href, 'https://auth.example/device');
  assert.equal(find(container, node => node.tagName === 'a').length, 1);
  assert.match(textOf(row('Codex')), /ABCD-1234/);
  const input = find(row('Claude Code'), node => node.tagName === 'input')[0];
  assert.equal(input.type, 'password');
  input.value = ' code-1#state-2 ';
  input.dispatch('input');
  // A host update must not eat what the owner is typing.
  view.frame({t: 'account', configured: false, providers: [
    providers[0], {...providers[1], status: 'login', opId: 'op-1', url: 'https://claude.example/a'}]});
  const again = find(row('Claude Code'), node => node.tagName === 'input')[0];
  assert.equal(again.value, ' code-1#state-2 ');
  byText(row('Claude Code'), 'Submit code').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'account-action', reqId: 2, action: 'login-code',
                                 provider: 'Claude Code', id: 'op-1', value: 'code-1#state-2'});
  assert.equal(find(row('Claude Code'), node => node.tagName === 'input')[0].value, '');
  byText(row('Claude Code'), 'Cancel').dispatch('click');
  assert.equal(sent.at(-1).action, 'cancel-login');
}

// An API key goes to the host once, leaves the page, and a refusal is shown
// without the key; sign-out and key removal ask first.
{
  const {container, view, sent, notices} = build();
  const secret = 'sk-test-secret-0123456789';
  view.frame({t: 'account', configured: false, providers});
  byText(container, 'Sign in to a model provider').dispatch('click');
  const row = name => find(container, node => node.dataset.provider === name)[0];
  byText(row('OpenAI'), 'Save key').dispatch('click');
  assert.match(textOf(row('OpenAI')), /Paste an API key first/);
  assert.equal(sent.length, 0);
  const key = find(row('OpenAI'), node => node.tagName === 'input')[0];
  assert.equal(key.type, 'password');
  assert.equal(key.autocomplete, 'off');
  key.value = secret;
  key.dispatch('input');
  byText(row('OpenAI'), 'Save key').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'account-action', reqId: 1, action: 'api-key-set',
                                 provider: 'OpenAI', value: secret});
  assert.ok(!textOf(container).includes(secret));
  assert.ok(!JSON.stringify(find(container, node => node.tagName === 'input').map(node => node.value))
    .includes(secret));
  view.reply({t: 'account-action', reqId: 1, ok: false, message: 'That does not look like an API key'});
  assert.match(textOf(row('OpenAI')), /does not look like an API key/);
  assert.deepEqual(notices, ['That does not look like an API key']);
  view.reply({t: 'account-action', reqId: 99, ok: false, message: 'stray'});
  assert.equal(notices.length, 1, 'an unknown request id is ignored');

  view.frame({t: 'account', configured: true, providers: [
    {...providers[0], signedIn: true, status: 'ready'},
    {...providers[2], signedIn: true, status: 'ready'}]});
  assert.match(textOf(row('OpenAI')), /API key stored/);
  const before = sent.length;
  byText(row('Codex'), 'Sign out').dispatch('click');
  assert.equal(sent.length, before, 'the first press only asks');
  assert.match(textOf(row('Codex')), /whole Niwa instance, including background tasks/);
  byText(row('Codex'), 'Keep').dispatch('click');
  assert.ok(byText(row('Codex'), 'Sign out'));
  byText(row('Codex'), 'Sign out').dispatch('click');
  byText(row('Codex'), 'Sign out').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'account-action', reqId: 2, action: 'sign-out', provider: 'Codex'});
  byText(row('OpenAI'), 'Remove key').dispatch('click');
  byText(row('OpenAI'), 'Remove key').dispatch('click');
  assert.equal(sent.at(-1).action, 'sign-out');
  assert.equal(sent.at(-1).provider, 'OpenAI');
}

// A refresh asks the host for the state; a send that cannot reach the host
// says so instead of waiting for an answer.
{
  const {view, sent} = build();
  view.refresh();
  assert.deepEqual(sent, [{t: 'account-refresh'}]);
  const container = new Element('div');
  const document = {createElement: tag => new Element(tag)};
  const window = {};
  load('relay/viewer/viewer-host-account.js', {window, document, console, Promise});
  const offline = window.niwaHostAccountView.create({container, send: () => false});
  offline.frame({t: 'account', configured: false, providers});
  byText(container, 'Sign in to a model provider').dispatch('click');
  byText(find(container, node => node.dataset.provider === 'Codex')[0], 'Sign in').dispatch('click');
  Promise.resolve().then(() => Promise.resolve()).then(() => {
    assert.match(textOf(container), /Not connected to the host/);
    console.log('viewer host account passed');
  });
}
