/* Focused host model-defaults view: node test/collaboration-viewer-model-defaults-test.js */
'use strict';
const assert = require('node:assert/strict');
const {Element, load, textOf} = require('./collaboration-viewer-dom');

const context = {window: {}, document: {createElement: tag => new Element(tag)}};
load('relay/viewer/viewer-model-defaults.js', context);

const walk = (node, found = []) => {
  if (typeof node === 'string') return found;
  found.push(node);
  node.children.forEach(child => walk(child, found));
  return found;
};
const roleRow = (container, title) => walk(container).find(node =>
  node.className === 'model-defaults-row' && textOf(node.children[0]) === title);
const control = (row, label) =>
  row.children.find(child => child.tagName === 'label' && child.textContent === label).children[0];
const button = (row, text) => walk(row).find(node => node.tagName === 'button' && node.textContent === text);

const frame = {
  t: 'model-defaults', hosted: true,
  roles: [
    {role: 'default', provider: 'Claude Code:opus', effort: 'high', source: 'default', available: true,
     effective: 'Claude Code:opus (high)', explain: 'Set for this role', remembered: []},
    {role: 'chat', launch: {summary: 'New chat: review (custom) - Codex:x (low effort; chat)'}},
    {role: 'task', provider: 'Claude Code:opus', source: 'default', available: true,
     effective: 'Claude Code:opus (default effort)', explain: 'Follows the default',
     remembered: [{backend: 'Codex', model: 'gpt-6.2-sol', effort: 'high'}],
     launch: {provider: 'Claude Code:opus', reason: 'default'}},
    {role: 'worker', provider: 'Claude Code:opus', source: 'default', available: true,
     explain: 'Follows the default', effective: 'Claude Code:opus (default effort)',
     launch: {blocked: 'Provider Codex:x is not allowed'}},
  ],
  providers: [
    {backend: 'Claude Code', available: true, models: [{id: 'opus', efforts: ['low', 'high']}]},
    {backend: 'ACP', available: false, reason: 'Run M-x niwa-claude-code-install-adapter to install it', models: []},
    {backend: 'Codex', available: false, reason: 'Not signed in',
     models: [{id: 'gpt-6.2-sol', efforts: ['high']}]},
  ],
  launchProviders: ['Claude Code:opus'],
};

(async () => {
  const sent = [];
  const notices = [];
  const container = new Element('div');
  const view = context.window.niwaModelDefaultsView.create(
    {container, send: f => (sent.push(f), true), notice: m => notices.push(m)});

  assert.equal(container.children.length, 0, 'nothing renders before the host speaks');
  view.frame({t: 'model-defaults', roles: 'nope'});
  assert.equal(container.children.length, 0, 'a malformed frame is ignored');
  view.frame(frame);
  const text = textOf(container);
  assert.match(text, /Claude Code:opus \(high\)/);
  assert.match(text, /New chat: review \(custom\) - Codex:x \(low effort; chat\)/);
  assert.match(text, /A new launch would use Claude Code:opus/);
  assert.match(text, /New launches are blocked: Provider Codex:x is not allowed/);
  assert.match(text, /Delegate menu \(default or first destination\): Claude Code:opus/);
  assert.match(text, /Codex \(Not signed in\)/, 'a signed-out provider is shown');
  assert.match(text, /ACP \(needs setup on the host\)/, 'Emacs-only instructions stay off the browser');
  assert.equal(text.includes('M-x'), false);

  const task = roleRow(container, 'Delegated tasks');
  const provider = control(task, 'Provider');
  const codex = provider.children.find(option => option.value === 'Codex');
  assert.equal(codex.disabled, true, 'a signed-out provider cannot be picked');
  assert.equal(button(task, 'Apply').disabled, false, 'current choice can be applied');

  // Switching back to a remembered provider restores its model and effort; a
  // provider with nothing remembered asks for a model.
  provider.value = 'Codex';
  provider.dispatch('change');
  let again = roleRow(container, 'Delegated tasks');
  assert.equal(control(again, 'Model').value, 'gpt-6.2-sol');
  assert.equal(control(again, 'Reasoning effort').value, 'high');
  const fresh = control(roleRow(container, 'Delegated tasks'), 'Provider');
  fresh.value = 'Claude Code';
  fresh.dispatch('change');
  again = roleRow(container, 'Delegated tasks');
  assert.equal(button(again, 'Apply').disabled, true, 'no model is guessed');

  control(again, 'Model').value = 'opus';
  control(again, 'Model').dispatch('change');
  again = roleRow(container, 'Delegated tasks');
  control(again, 'Reasoning effort').value = 'low';
  control(again, 'Reasoning effort').dispatch('change');
  button(roleRow(container, 'Delegated tasks'), 'Apply').dispatch('click');
  assert.deepEqual({...sent[0]},
    {t: 'model-defaults-action', reqId: 1, action: 'select', role: 'task',
     provider: 'Claude Code', model: 'opus', effort: 'low'});
  assert.equal(button(roleRow(container, 'Delegated tasks'), 'Apply').disabled, true, 'one request at a time');

  view.reply({reqId: 1, ok: false, message: 'Claude Code: Not signed in'});
  assert.deepEqual(notices, ['Claude Code: Not signed in']);
  assert.match(textOf(container), /Claude Code: Not signed in/);

  view.reply({reqId: 99, ok: false, message: 'someone else'});
  assert.equal(notices.length, 1, 'unknown replies are ignored');

  assert.deepEqual({...(await view.refresh() && sent.at(-1))},
    {t: 'model-defaults-action', reqId: 2, action: 'refresh'});
  // A frame that changes a role the owner did not touch moves its dropdowns;
  // one the owner edited keeps the edit.
  const follow = new Element('div');
  const view2 = context.window.niwaModelDefaultsView.create({container: follow, send: () => true});
  const codexDefault = {role: 'default', provider: 'Codex:gpt-6.2-sol', source: 'host', available: false,
    reason: 'Not signed in', effective: 'Codex:gpt-6.2-sol (default effort)'};
  view2.frame({...frame, roles: [codexDefault]});
  assert.equal(control(roleRow(follow, 'All roles'), 'Provider').value, 'Codex');
  view2.frame({...frame, roles: [frame.roles[0]]});
  let row = roleRow(follow, 'All roles');
  assert.equal(control(row, 'Provider').value, 'Claude Code', 'an untouched dropdown follows the new default');
  assert.equal(control(row, 'Model').value, 'opus');
  assert.equal(control(row, 'Reasoning effort').value, 'high');
  control(row, 'Reasoning effort').value = 'low';
  control(row, 'Reasoning effort').dispatch('change');
  view2.frame({...frame, roles: [codexDefault]});
  row = roleRow(follow, 'All roles');
  assert.equal(control(row, 'Reasoning effort').value, 'low', 'an edited draft survives a new frame');
  console.log('model defaults view ok');
})();
