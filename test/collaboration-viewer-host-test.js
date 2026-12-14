/* Focused host page assertions: workspaces, publication, invitations.
 * Run: node test/collaboration-viewer-host-test.js
 */
'use strict';

const assert = require('node:assert/strict');
const {Element, element, load, textOf} = require('./collaboration-viewer-dom');

const plain = value => JSON.parse(JSON.stringify(value));
// Lets the promise chain behind a sheet's answer or a reply run.
const settle = () => new Promise(resolve => setImmediate(resolve));

function all(node, test, found = []) {
  if (typeof node === 'string') return found;
  if (test(node)) found.push(node);
  node.children.forEach(child => all(child, test, found));
  return found;
}
const labelled = (node, label) => all(node, item => item.attributes['aria-label'] === label)[0];
const tagged = (node, tag) => all(node, item => item.tagName === tag);

function build({owner = true, boardRows = [{id: 'b1', title: 'Design'}]} = {}) {
  const ids = ['host', 'host-list', 'host-empty', 'host-new', 'host-refresh'];
  const nodes = Object.fromEntries(ids.map(id => [id, new Element('div')]));
  nodes.host.hidden = true;
  const body = new Element('body');
  const document = {body, title: '', getElementById: id => nodes[id],
                    createElement: tag => new Element(tag)};
  const window = {niwaQr: {svg: link => `<svg>${link}</svg>`}};
  const context = {window, document, console};
  // The host page borrows the lobby's row menu.
  load('relay/viewer/viewer-lobby.js', context);
  load('relay/viewer/viewer-host.js', context);
  const sent = [];
  const notices = [];
  const followed = [];
  const copies = [];
  const up = {value: true};
  const el = (tag, className, text) => element(document, tag, className, text);
  const boards = {
    list: async workspace => { copies.push(['list', workspace]); return boardRows; },
    copy: async options => { copies.push(['copy', options]); },
    close: () => copies.push(['close']),
  };
  const host = window.niwaHostView.create({
    state: {owner}, el, boards,
    send: async frame => { sent.push(frame); return up.value; },
    notice: text => notices.push(text),
    navigate: link => followed.push(link),
    age: seconds => (typeof seconds === 'number' ? 'recently' : ''),
    rowMenu: window.niwaLobbyView.rowMenu,
    copyButton: (label, text) => Object.assign(el('button', 'btn quiet', label), {copies: text}),
  });
  // The sheet on top: the last dialog still in the page.
  const sheet = () => body.children.at(-1);
  const answer = async value => { sheet().close(value); await settle(); };
  return {host, nodes, body, document, sent, notices, followed, copies, up, sheet, answer};
}

const invitations = [
  {id: 'h1', label: 'Anna', scope: 'host', tier: 'owner', created: 1},
  {id: 'h2', label: 'Peter', scope: 'host', tier: 'view', created: 1},
  {id: 'w1', label: 'Reviewers', scope: 'workspace', workspace: 'mal', tier: 'full', created: 1},
];
const listing = {
  t: 'host', name: 'Anna’s niwa', canCreate: true, invitations,
  workspaces: [
    {id: 'personal', name: 'Personal', published: false, managed: false, updated: 1},
    {id: 'mal', name: 'MalReBay', published: true, managed: true, updated: 1, generation: 'lobbyroom1'},
  ],
};
const row = (nodes, index) => nodes['host-list'].children[index];

// A host guest sees the shared workspaces and can open them, nothing else.
(async () => {
  {
    const {host, nodes, body, document, sent, notices, followed} = build({owner: false});
    assert.equal(host.active(), false);
    assert.equal(host.openInvitations(), false);
    host.show({...listing, workspaces: [listing.workspaces[1]], invitations});
    assert.equal(host.active(), true);
    assert.equal(body.dataset.lobby, '');
    assert.equal(nodes.host.hidden, false);
    assert.equal(document.title, 'Anna’s niwa · niwa');
    assert.equal(nodes['host-new'].hidden, true);
    // No publication state, invitation count or management for a guest,
    // even if a host sent them.
    assert.equal(textOf(row(nodes, 0).children[0]), 'MalReBayrecently');
    assert.deepEqual(tagged(row(nodes, 0), 'button').map(node => node.textContent), ['Open']);
    assert.equal(host.openInvitations(), false);
    const open = labelled(row(nodes, 0), 'Open MalReBay');
    open.dispatch('click');
    await settle();
    assert.deepEqual(plain(sent), [{t: 'open-workspace', id: 'mal', reqId: 1}]);
    assert.equal(open.textContent, 'Opening…');
    // A second press while the host resumes the lobby asks nothing more.
    open.dispatch('click');
    await settle();
    assert.equal(sent.length, 1);
    host.result({t: 'open-workspace', reqId: 1, ok: false, message: 'Its folder is gone.'});
    assert.deepEqual(notices, ['Its folder is gone.']);
    assert.equal(open.textContent, 'Open');
    open.dispatch('click');
    await settle();
    host.result({t: 'open-workspace', reqId: 2, ok: true, link: 'https://relay.example/#lobby.key'});
    assert.deepEqual(followed, ['https://relay.example/#lobby.key']);
    // Nothing shared reads as such, not as an empty host.
    host.show({t: 'host', name: 'Anna’s niwa', workspaces: []});
    assert.equal(nodes['host-empty'].hidden, false);
    assert.match(nodes['host-empty'].textContent, /No workspace is shared with this invitation/);
  }

  // An owner sees each workspace's reach and shares it only after seeing
  // which invitations gain it.
  {
    const {host, nodes, body, sent, sheet, answer} = build();
    host.show(listing);
    assert.equal(nodes['host-new'].hidden, false);
    assert.equal(textOf(row(nodes, 0).children[0]), 'Personalnot shared · recently');
    assert.equal(textOf(row(nodes, 1).children[0]),
                 'MalReBayshared with host guests · 1 direct invitation · recently');
    // A folder niwa did not create has no Delete; a managed workspace does.
    assert.equal(labelled(row(nodes, 0), 'Delete Personal'), undefined);
    assert.ok(labelled(row(nodes, 1), 'Delete MalReBay'));
    labelled(row(nodes, 0), 'Share Personal with host guests').dispatch('click');
    const question = textOf(sheet());
    assert.match(question, /Share Personal with host guests\?/);
    assert.match(question, /Host invitations: Anna \(owner\), Peter \(view\)\./);
    assert.match(question, /every host invitation made later/);
    assert.match(question, /on the whole host, not only the workspaces/);
    await answer('cancel');
    assert.equal(sent.length, 0);
    assert.equal(body.children.length, 0, 'a dismissed sheet leaves the page');
    labelled(row(nodes, 0), 'Share Personal with host guests').dispatch('click');
    await answer('ok');
    assert.deepEqual(plain(sent), [{t: 'workspace-action', action: 'share', id: 'personal', reqId: 1}]);

    // Unsharing says who still reaches the workspace afterwards.
    labelled(row(nodes, 1), 'Unshare MalReBay').dispatch('click');
    assert.match(textOf(sheet()), /Its files and sessions stay\.\nWho can still open it:\nHost invitations: Anna \(owner\)\.\nDirect invitations: Reviewers \(full\)\./);
    assert.match(textOf(sheet()), /Links handed out for it or its sessions directly are separate and keep working\./);
    assert.doesNotMatch(textOf(sheet()), /Peter/);
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'workspace-action', action: 'unshare', id: 'mal', reqId: 2});
    // No listed invitation is not a claim that nobody else holds a link.
    host.show({...listing, workspaces: [{id: 'mal', name: 'MalReBay', published: true, managed: true}],
               invitations: invitations.slice(1, 2)});
    labelled(row(nodes, 0), 'Unshare MalReBay').dispatch('click');
    assert.match(textOf(sheet()), /No invitation listed here reaches it\./);
    assert.doesNotMatch(textOf(sheet()), /only host owners/);
    await answer('cancel');
  }

  // Deleting takes the workspace's exact name, and says what goes and stays.
  {
    const {host, nodes, sent, sheet, answer} = build();
    host.show(listing);
    labelled(row(nodes, 1), 'Delete MalReBay').dispatch('click');
    assert.match(textOf(sheet()), /for good: its sessions, artifacts and files/);
    assert.match(textOf(sheet()), /remote Git repository it was cloned from is not touched/);
    assert.match(textOf(sheet()), /links handed out for it directly included/);
    assert.match(textOf(sheet()), /Host invitations: Anna \(owner\), Peter \(view\)\.\nDirect invitations: Reviewers \(full\)\./);
    const typed = tagged(sheet(), 'input')[0];
    const confirm = tagged(sheet(), 'button').find(node => node.textContent === 'Delete workspace');
    assert.equal(confirm.disabled, true);
    typed.value = 'malrebay';
    typed.dispatch('input');
    assert.equal(confirm.disabled, true);
    // Even a forced submission with the wrong name deletes nothing.
    await answer('ok');
    assert.equal(sent.length, 0);
    labelled(row(nodes, 1), 'Delete MalReBay').dispatch('click');
    const again = tagged(sheet(), 'input')[0];
    again.value = 'MalReBay';
    again.dispatch('input');
    assert.equal(tagged(sheet(), 'button').find(node => node.textContent === 'Delete workspace').disabled, false);
    await answer('ok');
    assert.deepEqual(plain(sent), [{t: 'workspace-action', action: 'delete', id: 'mal',
                                    confirm: true, name: 'MalReBay', generation: 'lobbyroom1', reqId: 1}]);

    // Rename sends a changed name only; a new workspace needs one.
    labelled(row(nodes, 0), 'Rename Personal').dispatch('click');
    assert.equal(tagged(sheet(), 'input')[0].value, 'Personal');
    await answer('ok');
    assert.equal(sent.length, 1);
    labelled(row(nodes, 0), 'Rename Personal').dispatch('click');
    tagged(sheet(), 'input')[0].value = ' Notes ';
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'workspace-action', action: 'rename', id: 'personal', name: 'Notes', reqId: 2});
    nodes['host-new'].dispatch('click');
    assert.match(textOf(sheet()), /starts unshared/);
    await answer('ok');
    assert.equal(sent.length, 2);
    nodes['host-new'].dispatch('click');
    tagged(sheet(), 'input')[0].value = 'Field trial';
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'workspace-action', action: 'create', name: 'Field trial', reqId: 3});
    nodes['host-refresh'].dispatch('click');
    assert.deepEqual(plain(sent.at(-1)), {t: 'host-refresh'});
  }

  // Host invitations are created labelled, shown once, and revoked singly.
  {
    const {host, sent, notices, sheet, answer, body, up} = build();
    host.show(listing);
    assert.equal(host.openInvitations(), true);
    const invite = sheet();
    assert.match(textOf(invite), /Invite to this host/);
    assert.match(textOf(invite), /Shared now: MalReBay\./);
    assert.match(textOf(invite), /An invitation is a link, not a person/);
    const names = () => all(invite, node => node.className === 'invite-name').map(node => node.textContent);
    assert.deepEqual(names(), ['Anna', 'Peter']);
    const form = tagged(invite, 'form')[0];
    const [label] = tagged(invite, 'input');
    const [tier] = tagged(invite, 'select');
    assert.deepEqual(tier.children.map(option => option.value), ['view', 'full', 'owner']);
    const submit = event => { form.dispatch('submit', {preventDefault() { event.prevented = true; }}); return settle(); };
    // Enter never closes the sheet, and an unlabelled invitation is not made.
    const blank = {};
    await submit(blank);
    assert.equal(blank.prevented, true);
    assert.equal(sent.length, 0);
    label.value = ' Field team ';
    tier.value = 'full';
    await submit({});
    assert.deepEqual(plain(sent), [{t: 'invitation-action', action: 'create', scope: 'host',
                                    tier: 'full', label: 'Field team', reqId: 1}]);
    host.result({t: 'invitation-action', reqId: 1, ok: true, id: 'h3', link: 'https://relay.example/#inv.key'});
    assert.equal(label.value, '');
    const fresh = all(invite, node => node.className === 'host-fresh')[0];
    assert.equal(fresh.hidden, false);
    assert.match(textOf(fresh), /“Field team” \(full\) is ready\. Copy the link now, or later with Copy link on its row\./);
    assert.equal(all(fresh, node => node.copies)[0].copies, 'https://relay.example/#inv.key');
    const qr = labelled(fresh, 'Show a QR code for Field team');
    const code = all(fresh, node => node.className === 'invite-qr-code')[0];
    assert.equal(code.parent.hidden, true, 'a code shows only when asked for');
    qr.dispatch('click');
    assert.equal(code.innerHTML, '<svg>https://relay.example/#inv.key</svg>');
    // The host's fresh listing repaints the open sheet and keeps the link.
    host.show({...listing, invitations: [...invitations, {id: 'h3', label: 'Field team', scope: 'host', tier: 'full'}]});
    assert.deepEqual(names(), ['Anna', 'Peter', 'Field team']);
    assert.equal(fresh.hidden, false);

    // Revoking names what ends and what stays; a refusal shows in the sheet.
    labelled(invite, 'Revoke Anna').dispatch('click');
    assert.match(textOf(sheet()), /every copy of it stop working/);
    assert.match(textOf(sheet()), /including those its holder created/);
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'revoke', id: 'h1', scope: 'host', reqId: 2});
    host.result({t: 'invitation-action', reqId: 2, ok: false, message: 'This is the last owner invitation.'});
    assert.deepEqual(notices, []);
    assert.match(textOf(invite), /This is the last owner invitation\./);
    // Copy link asks the host again; Replace revokes and recreates, after a confirmation.
    labelled(invite, 'Copy the link of Peter').dispatch('click');
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'copy', id: 'h2', scope: 'host', reqId: 3});
    host.result({t: 'invitation-action', reqId: 3, ok: true, link: 'https://relay.example/#peter.key'});
    assert.equal(all(fresh, node => node.copies)[0].copies, 'https://relay.example/#peter.key');
    labelled(invite, 'Replace Peter').dispatch('click');
    assert.match(textOf(sheet()), /stop working.*same label replaces it/s);
    await answer('cancel');
    assert.equal(sent.at(-1).reqId, 3, 'a cancelled replacement sends nothing');
    labelled(invite, 'Replace Peter').dispatch('click');
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'replace', id: 'h2', scope: 'host', reqId: 4});
    host.result({t: 'invitation-action', reqId: 4, ok: true, id: 'h4', link: 'https://relay.example/#new.key'});
    assert.equal(all(fresh, node => node.copies)[0].copies, 'https://relay.example/#new.key');
    // A frame that never left reads as such.
    up.value = false;
    labelled(invite, 'Revoke Peter').dispatch('click');
    await answer('ok');
    assert.match(textOf(invite), /Not sent\. Reconnect and try again\./);
    invite.close('close');
    assert.equal(body.children.length, 0);
  }

  // A row's Invite manages that workspace's direct invitations.
  {
    const {host, nodes, sent, sheet} = build();
    host.show(listing);
    labelled(row(nodes, 1), 'Invite to MalReBay').dispatch('click');
    const invite = sheet();
    assert.match(textOf(invite), /Invite to MalReBay/);
    assert.match(textOf(invite), /opens this workspace only/);
    assert.deepEqual(all(invite, node => node.className === 'invite-name').map(node => node.textContent), ['Reviewers']);
    tagged(invite, 'input')[0].value = 'Peter';
    tagged(invite, 'form')[0].dispatch('submit', {preventDefault() {}});
    await settle();
    assert.deepEqual(plain(sent), [{t: 'invitation-action', action: 'create', scope: 'workspace',
                                    workspace: 'mal', tier: 'view', label: 'Peter', reqId: 1}]);
  }

  // A workspace lobby's owner manages its direct invitations from Invite;
  // without them the page keeps its own-link sheet.
  {
    const {host, sent, sheet, answer} = build();
    assert.equal(host.openInvitations(), false);
    host.workspaceSharing({id: 'mal', invitations: [invitations[2]]}, 'MalReBay');
    assert.equal(host.openInvitations(), true);
    const invite = sheet();
    assert.match(textOf(invite), /Invite to MalReBay/);
    labelled(invite, 'Revoke Reviewers').dispatch('click');
    await answer('ok');
    assert.deepEqual(plain(sent), [{t: 'invitation-action', action: 'revoke', id: 'w1',
                                    scope: 'workspace', workspace: 'mal', reqId: 1}]);
    // The lobby's next listing repaints the open sheet.
    host.workspaceSharing({id: 'mal', invitations: []}, 'MalReBay');
    assert.match(textOf(invite), /No invitations yet\./);
  }
  {
    const {host} = build({owner: false});
    host.workspaceSharing({id: 'mal', invitations: [invitations[2]]}, 'MalReBay');
    assert.equal(host.openInvitations(), false);
  }

  // A session's and an artifact's named invitations come from their own room's
  // list, never with a link, and are fetched again after each change.
  {
    const {host, sent, sheet, answer} = build();
    assert.equal(host.openInvitations({scope: 'session', name: 'this session'}), true);
    const invite = sheet();
    assert.match(textOf(invite), /Named invitations: this session/);
    assert.match(textOf(invite), /shows no lobby, other session or workspace/);
    assert.deepEqual(plain(sent), [{t: 'invitation-action', action: 'list', scope: 'session', reqId: 1}]);
    host.result({t: 'invitation-action', reqId: 1, ok: true,
                 invitations: [{id: 's1', label: 'Peter', scope: 'session', tier: 'owner', issuerLabel: 'Anna'}]});
    const names = () => all(invite, node => node.className === 'invite-name').map(node => node.textContent);
    assert.deepEqual(names(), ['Peter']);
    assert.match(textOf(invite), /owner · by Anna/, 'a grant names its issuer, even a revoked one');
    const [tier] = tagged(invite, 'select');
    assert.deepEqual(tier.children.map(option => option.value), ['view', 'full', 'owner']);
    assert.equal(tier.value, 'view', 'the least access is the default');
    tagged(invite, 'input')[0].value = 'Kai';
    tagged(invite, 'form')[0].dispatch('submit', {preventDefault() {}});
    await settle();
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'create', scope: 'session',
                                          tier: 'view', label: 'Kai', reqId: 2});
    host.result({t: 'invitation-action', reqId: 2, ok: true, id: 's2', link: 'https://relay.example/#kai.key'});
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'list', scope: 'session', reqId: 3});
    host.result({t: 'invitation-action', reqId: 3, ok: true,
                 invitations: [{id: 's1', label: 'Peter', scope: 'session', tier: 'owner'},
                               {id: 's2', label: 'Kai', scope: 'session', tier: 'view'}]});
    assert.deepEqual(names(), ['Peter', 'Kai']);
    assert.match(textOf(invite), /“Kai” \(view\) is ready/);
    labelled(invite, 'Revoke Kai').dispatch('click');
    await answer('ok');
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'revoke', id: 's2',
                                          scope: 'session', reqId: 4});
    host.result({t: 'invitation-action', reqId: 4, ok: true});
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'list', scope: 'session', reqId: 5});
    assert.doesNotMatch(textOf(invite), /is ready/, 'a revoked invitation offers no link');
    assert.equal(all(invite, node => node.copies === 'https://relay.example/#kai.key').length, 0);
  }
  {
    const {host, sent, sheet} = build();
    assert.equal(host.openInvitations({scope: 'artifact', id: 'plan', name: 'Plan'}), true);
    const invite = sheet();
    assert.match(textOf(invite), /Named invitations: Plan/);
    assert.match(textOf(invite), /Revoking the artifact’s links or deleting the artifact ends it; replacing its links does not/);
    assert.doesNotMatch(textOf(invite), /run with this host’s tools/, 'an artifact has no tools to warn about');
    assert.deepEqual(plain(sent), [{t: 'invitation-action', action: 'list', scope: 'artifact',
                                    artifact: 'plan', reqId: 1}]);
    const [tier] = tagged(invite, 'select');
    assert.deepEqual(tier.children.map(option => option.value), ['view', 'full'], 'no owner tier');
    assert.deepEqual(tier.children.map(option => option.textContent.split(':')[0]), ['view', 'edit']);
    tagged(invite, 'input')[0].value = 'Eve';
    tier.value = 'full';
    tagged(invite, 'form')[0].dispatch('submit', {preventDefault() {}});
    await settle();
    tier.value = 'view';  // changed while the host is still answering
    assert.deepEqual(plain(sent.at(-1)), {t: 'invitation-action', action: 'create', scope: 'artifact',
                                          artifact: 'plan', tier: 'full', label: 'Eve', reqId: 2});
    host.result({t: 'invitation-action', reqId: 2, ok: true, id: 'a1', link: 'https://relay.example/#eve.key'});
    assert.match(textOf(invite), /“Eve” \(edit\) is ready/);
  }
  {
    const {host} = build({owner: false});
    assert.equal(host.openInvitations({scope: 'session', name: 'this session'}), false);
  }

  // A board is copied only after its destination's audience is on screen.
  {
    const {host, nodes, copies, notices, sheet} = build();
    host.show(listing);
    labelled(row(nodes, 0), 'Copy a board from Personal').dispatch('click');
    const copy = sheet();
    const button = tagged(copy, 'button').find(node => node.textContent === 'Copy board');
    assert.equal(button.ariaDisabled, 'true');
    await settle();
    assert.deepEqual(copies, [['list', 'personal']]);
    const [board, to] = tagged(copy, 'select');
    assert.deepEqual(board.children.map(option => [option.value, option.textContent]), [['b1', 'Design']]);
    assert.deepEqual(to.children.map(option => option.value), ['mal']);
    board.value = 'b1';
    to.value = 'mal';
    to.dispatch('change');
    assert.match(textOf(copy), /Everyone who can open MalReBay can see the copy/);
    assert.match(textOf(copy), /Only full and owner links can edit it/);
    assert.match(textOf(copy), /Host invitations: Anna \(owner\), Peter \(view\)\.\nDirect invitations: Reviewers \(full\)\./);
    assert.match(textOf(copy), /no discussions, comments, contributor names or history come along/);
    assert.equal(button.ariaDisabled, null);
    button.dispatch('click');
    await settle();
    assert.deepEqual(plain(copies.at(-1)), ['copy', {from: 'personal', id: 'b1', to: 'mal', confirm: true}]);
    assert.deepEqual(notices, ['Board copied to MalReBay.']);
    assert.equal(copy.open, false);
  }

  // A dropped connection frees what was waiting on the host.
  {
    const {host, nodes, notices, copies} = build();
    host.show(listing);
    const open = labelled(row(nodes, 0), 'Open Personal');
    open.dispatch('click');
    await settle();
    host.disconnected();
    assert.equal(open.ariaDisabled, null);
    assert.equal(open.textContent, 'Open');
    assert.deepEqual(notices, ['Disconnected. Try again after reconnecting.']);
    assert.deepEqual(copies, [['close']]);
    // Its late reply is nobody's.
    host.result({t: 'open-workspace', reqId: 1, ok: true, link: 'https://relay.example/#x.y'});
  }

  console.log('viewer host page passed');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
