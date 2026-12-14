/* Draft pull request review assertions.
 * Run: node test/collaboration-viewer-publication-test.js
 */
'use strict';

const assert = require('node:assert/strict');
const {Element, load, textOf} = require('./collaboration-viewer-dom');

const plain = value => JSON.parse(JSON.stringify(value));

function find(root, predicate, found = []) {
  if (!root || typeof root === 'string') return found;
  if (predicate(root)) found.push(root);
  root.children.forEach(child => find(child, predicate, found));
  return found;
}

const byText = (root, text) => find(root, node => node.tagName === 'button' && textOf(node) === text)[0];

function build() {
  const container = new Element('div');
  const body = new Element('body');
  const document = {createElement: tag => new Element(tag), activeElement: null, body};
  const window = {};
  load('relay/viewer/viewer-publication.js', {window, document, console, Promise});
  const sent = [];
  const notices = [];
  const view = window.niwaPublicationView.create({
    container, send: frame => { sent.push(plain(frame)); return true; },
    notice: message => notices.push(message),
  });
  return {container, body, view, sent, notices};
}

const item = {id: 'p1', status: 'pending', repository: 'owner/repo', branch: 'niwa/feature', title: 'Add version', open: true};
const exact = {id: 'p1', status: 'pending', title: 'Add version', repository: 'owner/repo', branch: 'niwa/feature',
  baseBranch: 'main', baseSha: 'a'.repeat(40), headSha: 'b'.repeat(40), treeSha: 'c'.repeat(40),
  commits: ['bbbbbbb add version'], stat: ' hello.py | 2 +-', diff: '+VERSION = 1 <img src=x onerror=alert(1)>',
  diffSha: 'd'.repeat(64), tests: 'unittest OK', body: 'Adds VERSION.', hash: 'hash-1', open: true,
  disclosure: 'Approving opens a DRAFT pull request.'};

// The list shows only open requests, and collapses when none remain.
{
  const {container, view, sent} = build();
  view.frame({t: 'publication-list', items: [item, {...item, id: 'p2', open: false, status: 'rejected'}]});
  assert.match(textOf(container), /Add version[\s\S]*owner\/repo · niwa\/feature · pending/);
  assert.equal(find(container, node => node.tagName === 'button').length, 1);
  byText(container, 'Review draft PR').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'publication-view', id: 'p1'});
  view.frame({t: 'publication-list', items: []});
  assert.equal(container.children.length, 0);
}

// An owner who may decide sees everything and approves the exact hash; markup is text.
{
  const {body, view, sent, notices} = build();
  view.reply({t: 'publication', ok: true, canDecide: true, view: exact});
  const text = textOf(body);
  for (const needle of ['DRAFT', 'owner/repo', 'new branch', 'bbbbbbb add version', 'hello.py', 'unittest OK',
                        'Niwa did not run or verify', 'Adds VERSION.', exact.diff, `sha256 ${exact.diffSha.slice(0, 12)})`]) {
    assert.ok(text.includes(needle), needle);
  }
  assert.equal(find(body, node => node.tagName === 'img').length, 0);
  byText(body, 'Approve and open draft PR').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'publication-approve', id: 'p1', reqId: 1, hash: 'hash-1'});
  view.reply({t: 'publication-decision', reqId: 1, ok: true, status: 'published'});
  assert.deepEqual(notices, ['Draft pull request opened.']);
  assert.equal(body.children.length, 0, 'the dialog closes');
}

// A refused approval keeps the dialog, shows why and re-reads the current request.
{
  const {body, view, sent} = build();
  view.reply({t: 'publication', ok: true, canDecide: true, view: exact});
  byText(body, 'Approve and open draft PR').dispatch('click');
  view.reply({t: 'publication-decision', reqId: 1, ok: false, message: 'Publication p1 changed since it was shown'});
  assert.deepEqual(sent.at(-1), {t: 'publication-view', id: 'p1'});
  view.reply({t: 'publication', ok: true, canDecide: true, view: {...exact, hash: 'hash-2'}});
  assert.match(textOf(body), /changed since it was shown/);
  byText(body, 'Approve and open draft PR').dispatch('click');
  assert.equal(sent.at(-1).hash, 'hash-2');
}

// A direct owner link reads the request but is offered no decision.
{
  const {body, view} = build();
  view.reply({t: 'publication', ok: true, canDecide: false, view: exact});
  assert.match(textOf(body), /Approval needs the host owner link/);
  assert.equal(byText(body, 'Approve and open draft PR'), undefined);
  assert.equal(byText(body, 'Reject'), undefined);
  assert.ok(byText(body, 'Close'));
}

// Rejecting says nothing was sent.
{
  const {body, view, sent, notices} = build();
  view.reply({t: 'publication', ok: true, canDecide: true, view: exact});
  byText(body, 'Reject').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'publication-reject', id: 'p1', reqId: 1});
  view.reply({t: 'publication-decision', reqId: 1, ok: true, status: 'rejected'});
  assert.deepEqual(notices, ['Rejected. Nothing was sent.']);
}

// Approval is not a receipt. A late outcome must still be inspectable on reconnect.
{
  const {container, body, view, notices} = build();
  view.reply({t: 'publication', ok: true, canDecide: true, view: exact});
  byText(body, 'Approve and open draft PR').dispatch('click');
  view.reply({t: 'publication-decision', reqId: 1, ok: true, status: 'publishing'});
  assert.match(notices[0], /waiting for confirmation/i);
  view.frame({items: [{...item, standing: true}]});
  assert.ok(textOf(container).includes('under Allow'));
  for (const status of ['publishing', 'unknown', 'published']) {
    view.frame({items: [{...item, open: false, status}]});
    assert.ok(textOf(container).includes(status));
    assert.ok(byText(container, 'View details'));
  }
  view.reply({t: 'publication', ok: true, view: {...exact, open: false, status: 'unknown'}});
  assert.match(textOf(body), /check the remote/i);
  assert.equal(byText(body, 'Approve and open draft PR'), undefined);
  view.reply({t: 'publication', ok: true, view: {...exact, open: false, status: 'published',
    receipt: {url: 'https://example.invalid/pr/2'}}});
  assert.match(textOf(body), /https:\/\/example.invalid\/pr\/2/);
  assert.equal(find(body, node => node.tagName === 'a')[0].href, 'https://example.invalid/pr/2', 'the receipt is a link');
}

// A reply cannot dismiss another review or carry a pending decision across reconnects.
{
  const {container, body, view, notices} = build();
  view.frame({items: [item]});
  view.reply({t: 'publication', ok: true, canDecide: true, view: exact});
  byText(body, 'Approve and open draft PR').dispatch('click');
  view.reply({t: 'publication', ok: true, canDecide: true, view: {...exact, id: 'p2', expectedRemoteHead: 'abc'}});
  assert.match(textOf(body), /Update notes \(not posted\)/);
  view.reply({t: 'publication-decision', reqId: 1, ok: true, status: 'published'});
  byText(body, 'Approve and update draft PR').dispatch('click');
  view.disconnected();
  assert.equal(body.children.length, 0);
  assert.equal(container.children.length, 0);
  view.reply({t: 'publication-decision', reqId: 2, ok: true, status: 'published'});
  assert.deepEqual(notices, ['Draft pull request opened.']);
}

// A public reply draft shows its exact text, destination and warning; approval carries the hash.
{
  const reply = {id: 'send:1', kind: 'reply', status: 'draft-only', connection: 'github', threadId: 'issue:12',
    title: 'Fixed in the draft PR.', text: 'Fixed in the draft PR. <b>x</b>', hash: 'rh-1', open: true, canPost: true,
    disclosure: 'Approving posts this text PUBLICLY.'};
  const {container, body, view, sent, notices} = build();
  view.frame({items: [item, {id: 'send:1', kind: 'reply', status: 'draft-only', connection: 'github',
    threadId: 'issue:12', title: reply.title, open: true}]});
  assert.match(textOf(container), /Drafts awaiting review/);
  assert.match(textOf(container), /Public reply · github · issue:12 · draft-only/);
  byText(container, 'Review draft reply').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'publication-view', id: 'send:1'});
  view.reply({t: 'publication', ok: true, canDecide: true, view: reply});
  const dialog = find(body, node => node.tagName === 'dialog')[0];
  const heading = find(dialog, node => node.tagName === 'h2')[0];
  assert.equal(heading.focused, true, 'the sheet opens at its heading, not at an action');
  assert.equal(heading.tabIndex, -1);
  assert.equal(dialog.scrollTop, 0);
  assert.match(textOf(body), /waiting for your approval/);
  assert.match(textOf(body), /issue #12 via github/);
  const text = textOf(body);
  for (const needle of ['PUBLICLY', 'issue #12 via github', reply.text]) assert.ok(text.includes(needle), needle);
  assert.equal(find(body, node => node.tagName === 'b').length, 0);
  const sentBefore = sent.length;
  byText(body, 'Close').dispatch('click');
  assert.equal(sent.length, sentBefore, 'closing sends nothing');
  view.reply({t: 'publication', ok: true, canDecide: true, view: reply});
  byText(body, 'Approve and post this reply publicly').dispatch('click');
  assert.deepEqual(sent.at(-1), {t: 'publication-approve', id: 'send:1', reqId: 1, hash: 'rh-1'});
  view.reply({t: 'publication-decision', reqId: 1, ok: true, status: 'sent'});
  assert.deepEqual(notices, ['Reply posted.']);
  // No decision without host authority or when the host says it cannot post.
  view.reply({t: 'publication', ok: true, canDecide: false, view: reply});
  assert.equal(byText(body, 'Approve and post this reply publicly'), undefined);
  view.reply({t: 'publication', ok: true, canDecide: true, view: {...reply, canPost: false}});
  assert.equal(byText(body, 'Approve and post this reply publicly'), undefined);
  assert.ok(byText(body, 'Reject'));
}

console.log('collaboration viewer publication tests passed');
