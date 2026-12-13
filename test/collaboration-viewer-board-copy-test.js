/* Focused board copy client: node test/collaboration-viewer-board-copy-test.js */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const context = {window: {}};
vm.runInNewContext(fs.readFileSync('relay/viewer/viewer-board-copy.js', 'utf8'), context);

(async () => {
  const sent = [];
  let up = true;
  const client = context.window.niwaBoardCopy.create({send: async frame => (sent.push(frame), up)});

  const listing = client.list('a');
  assert.deepEqual({...sent[0]}, {t: 'board-list', workspace: 'a', reqId: 1});
  assert.equal(client.onFrame({t: 'board-copy', reqId: 1, ok: true}), false, 'type must match');
  assert.equal(client.onFrame({t: 'board-list', reqId: 1, ok: true, boards: [{id: 'b'}]}), true);
  assert.deepEqual(await listing, [{id: 'b'}]);
  assert.equal(client.onFrame({t: 'board-list', reqId: 1, ok: true}), false, 'settled once');

  await assert.rejects(client.copy({from: 'a', id: 'b', to: 'c'}), /Confirm the destination/);
  assert.equal(sent.length, 1, 'unconfirmed copy sends nothing');

  const copied = client.copy({from: 'a', id: 'b', to: 'c', session: 't1', confirm: true});
  assert.deepEqual({...sent[1]},
    {t: 'board-copy', from: 'a', id: 'b', to: 'c', confirm: true, session: 't1', reqId: 2});
  client.onFrame({t: 'board-copy', reqId: 2, ok: true, id: 'b-copy', workspace: 'c', attached: true});
  assert.equal((await copied).id, 'b-copy');

  const refused = client.copy({from: 'a', id: 'b', to: 'c', confirm: true});
  assert.equal('session' in sent[2], false);
  client.onFrame({t: 'board-copy', reqId: 3, ok: false, message: 'No such board: b'});
  await assert.rejects(refused, /No such board/);

  const waiting = client.list('a');
  client.close();
  await assert.rejects(waiting, /Connection closed/);
  assert.equal(client.onFrame({t: 'board-list', reqId: 4, ok: true, boards: []}), false);
  up = false;
  await assert.rejects(client.list('a'), /Not connected/);
  const failing = context.window.niwaBoardCopy.create({send: async () => { throw new Error('offline'); }});
  await assert.rejects(failing.list('a'), /Not connected/);
  assert.equal(failing.onFrame({t: 'board-list', reqId: 1, ok: true, boards: []}), false);
  console.log('viewer board copy passed');
})();
