/* Chromium at phone size, with a sealed D05 carrier and an independent gateway oracle. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash, createHmac, createPublicKey, generateKeyPairSync, verify, webcrypto} from 'node:crypto';
import {readFile, writeFile} from 'node:fs/promises';
import {createServer} from 'node:http';
import {createRequire} from 'node:module';

const {chromium} = createRequire(new URL('../shared-editing/package.json', import.meta.url))('playwright');
const types = {html: 'text/html', css: 'text/css', js: 'text/javascript'};
const hostId = Buffer.alloc(32, 10).toString('base64url');
const bootstrap = Buffer.alloc(32, 20).toString('base64url');
const code = 'ashbank bluebell brightbird claybrook cloudcliff dawnfield duskfish fernhill '
  + 'frostleaf goldmoon greenpeak greypine oakreed redrock snowshore whitestone';
const tuple = (action, host, challenge, key) =>
  Buffer.from(`niwa-owner-device-v1\n${action}\n${host}\n${challenge}\n${key}`);
const fingerprint = key => createHash('sha256').update(Buffer.from(key, 'base64url'))
  .digest('hex').slice(0, 32).toUpperCase().match(/.{4}/g).join('-');
function randomKey() {
  const {x, y} = generateKeyPairSync('ec', {namedCurve: 'prime256v1'}).publicKey.export({format: 'jwk'});
  return Buffer.concat([Buffer.of(4), Buffer.from(x, 'base64url'), Buffer.from(y, 'base64url')]).toString('base64url');
}

async function fixture(t) {
  const server = createServer(async (req, res) => {
    const path = new URL(req.url, 'http://localhost').pathname;
    const asset = path === '/' ? '/index.html' : path;
    const type = types[asset.split('.').pop()];
    try {
      const body = type ? await readFile(new URL(`../relay/viewer${asset}`, import.meta.url)) : '';
      res.writeHead(type ? 200 : 204, type ? {'content-type': type} : {}).end(body);
    } catch { res.writeHead(404).end(); }
  }).unref().listen(0, '127.0.0.1');
  await new Promise(done => server.once('listening', done));
  t.after(() => server.close());
  const browser = await chromium.launch();
  t.after(() => browser.close());
  return async (answer, {owner = true, room = 'hosthosthosthost'} = {}) => {
    const context = await browser.newContext({viewport: {width: 375, height: 629}, hasTouch: true});
    const page = await context.newPage();
    page.setDefaultTimeout(3000);
    const secret = Buffer.alloc(owner ? 64 : 48, 7);
    const key = await webcrypto.subtle.importKey('raw', secret.subarray(0, 32), 'AES-GCM', false,
                                               ['encrypt', 'decrypt']);
    const requests = [];
    let reply;
    await page.routeWebSocket('**/r/*?role=guest', socket => {
      let nonce, last = 0;
      let inbound = Promise.resolve(), outbound = Promise.resolve();
      const push = frame => outbound = outbound.then(async () => {
        const iv = webcrypto.getRandomValues(new Uint8Array(12));
        const sealed = await webcrypto.subtle.encrypt({name: 'AES-GCM', iv}, key,
                                                     Buffer.from(JSON.stringify(frame)));
        socket.send(Buffer.concat([Buffer.alloc(4), iv, Buffer.from(sealed)]));
      });
      push({t: 'challenge', challenge: 'connection'});
      socket.onMessage(message => {
        inbound = inbound.then(async () => {
          const plain = await webcrypto.subtle.decrypt(
            {name: 'AES-GCM', iv: message.subarray(4, 16)}, key, message.subarray(16));
          const frame = JSON.parse(Buffer.from(plain));
          assert.equal(frame.challenge, 'connection');
          assert.ok(frame.seq > last);
          last = frame.seq;
          if (!nonce) {
            assert.equal(frame.t, 'hello');
            nonce = frame.nonce;
            assert.equal(Boolean(frame.ownerToken), owner);
            reply = frame => push({...frame, nonce});
          }
          assert.equal(frame.nonce, nonce);
          if (frame.t === 'owner-device') requests.push(frame.request);
          await answer(frame, reply);
        });
      });
    });
    const base = `http://127.0.0.1:${server.address().port}/`;
    await page.goto(`${base}#${room}.${secret.toString('base64url')}`);
    return {page, requests, push: frame => reply(frame)};
  };
}

const overview = {t: 'host-overview', host: 'Test host', projects: [], ownerDevices: true};
const response = (frame, result) => ({t: 'owner-device', ok: true, reqId: frame.reqId, result});
const deviceButton = page => page.getByRole('button', {name: 'Owner devices'});
const panel = page => page.getByRole('dialog', {name: 'Owner devices'});

test('first device submits the word code MAC, compares the shell fingerprint, and keeps its key on reload', async t => {
  const open = await fixture(t);
  let host = hostId;
  let enrolled;
  const {page, requests} = await open((frame, reply) => {
    if (frame.t === 'hello') return reply(overview);
    if (frame.request?.action === 'state') {
      return reply(response(frame, {host, devices: [], pending: [],
        ...(enrolled ? {} : {bootstrap})}));
    }
    if (frame.request?.action === 'bootstrap') {
      const {key, challenge, proof} = frame.request;
      const raw = Buffer.from(key, 'base64url');
      assert.equal(raw.length, 65);
      assert.equal(raw[0], 4);
      assert.equal(challenge, bootstrap);
      assert.equal(proof, createHmac('sha256', Buffer.from('00112233445566778899aabbccddeeff', 'hex'))
        .update(tuple('bootstrap', hostId, bootstrap, key)).digest('base64url'));
      enrolled = key;
      return reply(response(frame, {}));
    }
  });
  await deviceButton(page).waitFor();
  assert.deepEqual(requests, [], 'receiving overview does not start enrollment');
  await deviceButton(page).tap();
  await panel(page).getByRole('textbox', {name: 'Enrollment code'}).fill(code);
  await panel(page).getByRole('button', {name: 'Enroll with server code'}).tap();
  await panel(page).getByText(/activate it on the server shell/i).waitFor();
  await panel(page).getByText(fingerprint(enrolled), {exact: true}).waitFor();
  await page.reload();
  await deviceButton(page).tap();
  await panel(page).getByText(fingerprint(enrolled), {exact: true}).waitFor();
  assert.deepEqual(requests.map(({action}) => action), ['state', 'bootstrap', 'state']);
  host = Buffer.alloc(32, 99).toString('base64url');
  await panel(page).getByRole('button', {name: 'Refresh'}).tap();
  await panel(page).getByText(/gateway identity changed/i).waitFor();
  assert.equal(await panel(page).getByText(fingerprint(enrolled), {exact: true}).count(), 0);
});

test('one trusted tap adds or removes the exact displayed device key', async t => {
  const open = await fixture(t);
  const devices = [];
  const pending = [];
  const challenge = Buffer.alloc(32, 30).toString('base64url');
  const removal = Buffer.alloc(32, 40).toString('base64url');
  const answer = (frame, reply) => {
    if (frame.t === 'hello') return reply(overview);
    const request = frame.request;
    if (!request) return;
    if (request.action === 'state') {
      return reply(response(frame, {host: hostId, devices, pending, ...(devices.length ? {} : {bootstrap})}));
    }
    if (request.action === 'bootstrap') devices.push({key: request.key}); // The shell activates it below.
    if (request.action === 'request') pending.push({key: request.key, challenge});
    if (request.action === 'add') {
      assert.deepEqual({key: request.key, challenge: request.challenge}, pending[0]);
      checkSignature(request, devices[0].key);
      devices.push({key: pending.shift().key});
    }
    if (request.action === 'prepare-remove') {
      assert.deepEqual(request, {action: 'prepare-remove', key: devices[1].key, signer: devices[0].key});
      return reply(response(frame, {challenge: removal}));
    }
    if (request.action === 'remove') {
      assert.equal(request.key, devices[1].key);
      assert.equal(request.challenge, removal);
      checkSignature(request, devices[0].key);
      devices.pop();
    }
    return reply(response(frame, {}));
  };
  const first = await open(answer);
  await deviceButton(first.page).tap();
  await panel(first.page).getByRole('textbox', {name: 'Enrollment code'}).fill(code);
  await panel(first.page).getByRole('button', {name: 'Enroll with server code'}).tap();
  await panel(first.page).getByText(/activate it on the server shell/i).waitFor();
  // Reload proves the first device can sign with its persisted private key.
  await first.page.reload();
  const second = await open(answer);
  await deviceButton(second.page).tap();
  await panel(second.page).getByRole('button', {name: 'Request pairing'}).tap();
  await panel(second.page).getByText(/compare this fingerprint on an enrolled device/i).waitFor();
  const shown = fingerprint(pending[0].key);
  await panel(second.page).getByText(shown, {exact: true}).waitFor();
  await deviceButton(first.page).tap();
  await panel(first.page).getByText(shown, {exact: true}).waitFor();
  assert.equal(await panel(first.page).evaluate(node => {
    const box = node.getBoundingClientRect();
    return box.x >= 0 && box.right <= innerWidth && box.y >= 0 && box.bottom <= innerHeight;
  }), true, 'the device panel fits the phone viewport');
  const approve = panel(first.page).getByRole('button', {name: 'Add this device'});
  await approve.dispatchEvent('click');
  const substitute = {key: randomKey(), challenge};
  const invitation = {t: 'owner-device', ok: true, reqId: 1,
    result: {host: hostId, devices, pending: [substitute]}};
  await first.push(invitation);
  const delivered = await first.page.evaluate(message => new Promise(resolve => {
    const frame = Object.assign(document.createElement('iframe'), {
      sandbox: 'allow-scripts', srcdoc: `<script>parent.postMessage(${JSON.stringify(message)}, '*')</script>`,
    });
    const listener = event => {
      if (event.source !== frame.contentWindow) return;
      removeEventListener('message', listener);
      frame.remove();
      resolve({origin: event.origin, message: event.data});
    };
    addEventListener('message', listener);
    document.body.append(frame);
  }), invitation);
  assert.deepEqual(delivered, {origin: 'null', message: invitation});
  await first.push({...overview, host: 'Frame processed'});
  await first.page.waitForFunction(() => document.title.includes('Frame processed'));
  assert.ok(!first.requests.some(({action}) => action === 'add'));
  assert.equal(await panel(first.page).getByText(fingerprint(substitute.key), {exact: true}).count(), 0);
  await approve.tap();
  await panel(first.page).getByText('Device added.', {exact: true}).waitFor();
  assert.equal(first.requests.filter(({action}) => action === 'add').length, 1);
  await panel(second.page).getByRole('button', {name: 'Refresh'}).tap();
  await panel(second.page).getByText('This browser is enrolled.', {exact: true}).waitFor();
  const target = panel(first.page).getByRole('group', {name: shown});
  await target.getByRole('button', {name: 'Remove device'}).tap();
  await panel(first.page).getByText('Device removed.', {exact: true}).waitFor();
  assert.deepEqual(first.requests.filter(({action}) => action.endsWith('remove')).map(({action}) => action),
    ['prepare-remove', 'remove']);
  assert.equal(await panel(first.page).getByRole('button', {name: 'Remove device'}).count(), 0,
               'the last enrolled device cannot remove itself');
  await panel(second.page).getByRole('button', {name: 'Refresh'}).tap();
  await panel(second.page).getByRole('button', {name: 'Request pairing'}).waitFor();
});

test('a fresh browser can recover from the shell while lost device keys remain active', async t => {
  const open = await fixture(t);
  const lost = {key: randomKey()};
  const {page, requests} = await open((frame, reply) => {
    if (frame.t === 'hello') return reply(overview);
    if (frame.request?.action === 'state') {
      return reply(response(frame, {host: hostId, devices: [lost], pending: [], bootstrap}));
    }
    if (frame.request?.action === 'bootstrap') return reply(response(frame, {}));
  });
  await deviceButton(page).tap();
  await panel(page).getByRole('textbox', {name: 'Enrollment code'}).fill(code);
  await panel(page).getByRole('button', {name: 'Enroll with server code'}).tap();
  await panel(page).getByText(/activate it on the server shell/i).waitFor();
  await panel(page).getByText(fingerprint(requests[1].key), {exact: true}).waitFor();
});

test('guest and workspace owner connections do not expose the device panel or send requests', async t => {
  const open = await fixture(t);
  for (const owner of [false, true]) {
    const {page, requests, push} = await open((frame, reply) => {
      if (frame.t === 'hello') reply({t: 'lobby', project: 'Workspace', sessions: []});
    }, {owner, room: 'lobbylobbylobby1'});
    await page.waitForFunction(() => document.title.includes('Workspace'));
    await push(overview);
    await page.waitForFunction(() => document.title.includes('Test host'));
    assert.equal(await deviceButton(page).count(), 0);
    assert.equal(await panel(page).count(), 0);
    assert.deepEqual(requests, []);
  }
});

function checkSignature(request, signer) {
  const raw = Buffer.from(signer, 'base64url');
  const publicKey = createPublicKey({format: 'jwk', key: {
    kty: 'EC', crv: 'P-256', x: raw.subarray(1, 33).toString('base64url'),
    y: raw.subarray(33).toString('base64url'),
  }});
  assert.equal(request.signer, signer);
  assert.equal(verify('sha256', tuple(request.action, hostId, request.challenge, request.key),
    {key: publicKey, dsaEncoding: 'ieee-p1363'}, Buffer.from(request.proof, 'base64url')), true);
}

test('one tap signs exactly the merge or dispatch shown on a narrow owner viewer', async t => {
  const open = await fixture(t);
  let signer;
  const {page, requests, push} = await open((frame, reply) => {
    if (frame.t === 'hello') return reply(overview);
    if (frame.request?.action === 'state') {
      return reply(response(frame, {host: hostId, devices: [], pending: [], bootstrap}));
    }
    if (frame.request?.action === 'bootstrap') signer = frame.request.key;
    if (frame.request) return reply(response(frame, {}));
  });
  await deviceButton(page).tap();
  await panel(page).getByRole('textbox', {name: 'Enrollment code'}).fill(code);
  await panel(page).getByRole('button', {name: 'Enroll with server code'}).tap();
  await panel(page).getByText(/activate it on the server shell/i).waitFor();
  await panel(page).getByRole('button', {name: 'Close'}).tap();
  const head = '0123456789abcdef0123456789abcdef01234567';
  const build = 'e07-fixture';
  const viewerOrigin = new URL(page.url()).origin;
  const payload = JSON.stringify({kind: 'approval', host: hostId, challenge: bootstrap,
    build, viewerOrigin, mandateId: 'weekly', version: 1, repository: 'octo/project',
    thread: 'github:octo/project/pull/17', operation: 'merge',
    expiresAt: 1893456000, base: 'main', method: 'squash', author: 'octocat', pr: 17, head});
  const notice = {t: 'owner-approval', payload, build: 'Unsigned build', viewerOrigin: 'https://example.com',
    html: '<button>Injected</button>', url: 'https://example.com/'};
  const review = page.getByRole('button', {name: 'Review owner approval'});
  for (const [invalid, label] of [
    [payload.replace(viewerOrigin, 'https://other.example'), 'Wrong viewer origin'],
    [payload.replace(`"viewerOrigin":"${viewerOrigin}",`, ''), 'Unsigned viewer origin'],
    [payload.replace(`"build":"${build}",`, ''), 'Unsigned build'],
    [payload.replace('github:octo/project/', 'github:octo/other/'), 'Wrong thread repository'],
  ]) {
    await push({...notice, payload: invalid});
    await push({...overview, host: label});
    await page.waitForFunction(label => document.title.includes(label), label);
    assert.equal(await review.isVisible(), false, label);
  }
  await push(notice);
  await review.tap();
  const signing = page.getByRole('dialog', {name: 'Approve merge'});
  await signing.getByText(build, {exact: true}).waitFor();
  await signing.getByText(viewerOrigin, {exact: true}).waitFor();
  assert.equal(await signing.getByText('Unsigned build', {exact: false}).count(), 0);
  assert.equal(await signing.getByText('https://example.com', {exact: true}).count(), 0);
  assert.equal(await signing.getByText('Injected').count(), 0);
  assert.equal(await signing.getByRole('link', {name: 'octo/project #17'}).getAttribute('href'),
    `https://github.com/octo/project/pull/17/commits/${head}`);
  await signing.getByText(head.slice(0, 7), {exact: true}).tap();
  await signing.getByText(head, {exact: true}).waitFor();
  assert.ok(await signing.evaluate(node => {
    const box = node.getBoundingClientRect();
    return box.x >= 0 && box.right <= innerWidth && box.y >= 0 && box.bottom <= innerHeight;
  }), 'the signing sheet fits 375 × 629');
  const approve = signing.getByRole('button', {name: 'Sign approval'});
  await approve.dispatchEvent('click');
  // Mount the production preview and editor controllers while the signing sheet is open.
  await page.evaluate(async () => {
    const el = (tag, cls, value) => {
      const node = document.createElement(tag);
      if (cls) node.className = cls;
      if (value) node.textContent = value;
      return node;
    };
    const preview = window.niwaArtifactView.create({el, flash() {}, send: async () => true});
    preview.openFile('preview.html');
    preview.handle({reqId: 1, mime: 'text/html', final: true, data: btoa('<p>Artifact preview</p>')});
    const editor = window.niwaEditingView.create({el, state: {readOnly: true, records: new Map()}, send: async () => true});
    await editor.open('doc', {kind: 'document', title: 'Document'});
    window.testFrameOrigins = [];
    addEventListener('message', event => {
      if (event.data?.t === 'owner-approval') window.testFrameOrigins.push(event.origin);
    });
  });
  for (const selector of ['#artifact-panel iframe', '#editing-body iframe']) {
    assert.ok(await page.locator(selector).getAttribute('sandbox'));
    await page.frameLocator(selector).locator('body').evaluate((_, frame) => parent.postMessage(frame, '*'), notice);
  }
  await page.waitForFunction(() => window.testFrameOrigins.length === 2);
  assert.deepEqual(await page.evaluate(() => window.testFrameOrigins), ['null', 'null']);
  await push({...notice, payload: payload.replace('octo/project', 'octo/other')});
  await push({t: 'owner-device', ok: true, reqId: 3, result: {payload}});
  await push({...overview, host: 'Approval frames processed'});
  await page.waitForFunction(() => document.title.includes('Approval frames processed'));
  assert.equal(requests.filter(({action}) => action === 'submit-sign').length, 0);
  assert.equal(await signing.getByText('octo/other').count(), 0);
  await approve.tap();
  await signing.getByText('Approval signed.').waitFor();
  const signed = requests.filter(({action}) => action === 'submit-sign');
  assert.equal(signed.length, 1);
  assert.equal(signed[0].payload, payload);
  assert.equal(signed[0].signer, signer);
  const raw = Buffer.from(signer, 'base64url');
  const publicKey = createPublicKey({format: 'jwk', key: {
    kty: 'EC', crv: 'P-256', x: raw.subarray(1, 33).toString('base64url'),
    y: raw.subarray(33).toString('base64url'),
  }});
  const verifies = (bytes, proof) => verify('sha256', Buffer.from(`niwa-owner-approval-v1\n${bytes}`),
    {key: publicKey, dsaEncoding: 'ieee-p1363'}, Buffer.from(proof, 'base64url'));
  assert.ok(verifies(payload, signed[0].proof));
  assert.equal(verifies(payload.replace('octo/project', 'octo/other'), signed[0].proof), false);

  await page.evaluate(() => {
    document.getElementById('editing-panel').hidden = true;
    document.getElementById('artifact-panel').hidden = true;
  });
  await signing.getByRole('button', {name: 'Close'}).tap();
  const mandate = String.raw`{"kind":"mandate","format":2,"binding":{"name":"github","kind":"github","baseUrl":"https://github.com"},"host":"${hostId}","challenge":"${bootstrap}","build":"${build}","viewerOrigin":"${viewerOrigin}","mandateId":"weekly","version":2,"repository":"octo/project","thread":"deps","operation":"dispatch","expiresAt":1893456000,"workflows":[`
    + `{"workflow":"run.yml","ref":"main","refKind":"branch","refMode":"evolving","inputs":{"dryRun":true,"target":["1",1,false]}},`
    + String.raw`{"workflow":"Deploy.yml","ref":"v2","refKind":"tag","refMode":"reviewed","inputs":{"label":"\u003cb\u003eplain  text\u003c/b\u003e"}}]}`;
  await push({t: 'owner-approval', payload: mandate});
  await review.tap();
  const mandateSheet = page.getByRole('dialog', {name: 'Sign dispatch mandate'});
  await mandateSheet.getByText('github (https://github.com)', {exact: true}).waitFor();
  await mandateSheet.getByText('Each workflow dispatch requires a separate signed approval.', {exact: true}).waitFor();
  for (const [workflow, ref, mode] of [
    ['run.yml', 'main (branch)', 'evolving'], ['Deploy.yml', 'v2 (tag)', 'reviewed'],
  ]) {
    const scope = mandateSheet.getByRole('group', {name: `Workflow ${workflow}`});
    assert.equal(await scope.getByRole('link', {name: workflow}).getAttribute('href'),
      `https://github.com/octo/project/actions/workflows/${workflow}`);
    await scope.getByText(ref, {exact: true}).waitFor();
    await scope.getByText(mode, {exact: true}).waitFor();
  }
  await mandateSheet.getByText('Input: target (allowed choices)', {exact: true}).waitFor();
  await mandateSheet.getByText('["1",1,false]', {exact: true}).waitFor();
  assert.equal(await mandateSheet.getByText('"<b>plain text</b>"', {exact: true}).innerText(), '"<b>plain  text</b>"');
  await mandateSheet.getByText('true', {exact: true}).waitFor();
  assert.equal(await mandateSheet.locator('b').count(), 0);
  assert.equal(requests.filter(({action}) => action === 'submit-sign').length, 1);
  await mandateSheet.getByRole('button', {name: 'Sign mandate'}).tap();
  await mandateSheet.getByText('Mandate signed.').waitFor();
  const signedMandate = requests.filter(({action}) => action === 'submit-sign')[1];
  assert.equal(signedMandate.payload, mandate);
  assert.ok(verifies(mandate, signedMandate.proof));
  await mandateSheet.getByRole('button', {name: 'Close'}).tap();

  const standing = {kinds: ['pr_opened', 'pr_updated'], authors: [49699333, 42], dailyCap: 7};
  const standingMandate = JSON.stringify({...JSON.parse(mandate), standing})
    .replace(/[<>]/g, c => `\\u00${c.charCodeAt(0).toString(16)}`);
  await push({t: 'owner-approval', payload: standingMandate});
  await review.tap();
  await mandateSheet.getByText('Event kinds', {exact: true}).waitFor();
  await mandateSheet.getByText('pr_opened, pr_updated', {exact: true}).waitFor();
  await mandateSheet.getByText('Event senders (GitHub account IDs)', {exact: true}).waitFor();
  await mandateSheet.getByText('49699333, 42', {exact: true}).waitFor();
  await mandateSheet.getByText('Daily cap (UTC)', {exact: true}).waitFor();
  await mandateSheet.getByText('7', {exact: true}).waitFor();
  assert.equal(requests.filter(({action}) => action === 'submit-sign').length, 2);
  await mandateSheet.getByRole('button', {name: 'Sign mandate'}).tap();
  await mandateSheet.getByText('Mandate signed.').waitFor();
  const signedStanding = requests.filter(({action}) => action === 'submit-sign')[2];
  assert.equal(signedStanding.payload, standingMandate);
  assert.ok(verifies(standingMandate, signedStanding.proof));
  await mandateSheet.getByRole('button', {name: 'Close'}).tap();

  const dispatch = JSON.stringify({kind: 'approval', host: hostId, challenge: bootstrap,
    build, viewerOrigin, mandateId: 'weekly', version: 2, repository: 'octo/project',
    thread: 'deps', operation: 'dispatch', expiresAt: 1893456000,
    workflow: 'run.yml', ref: 'main', refKind: 'branch', refMode: 'evolving', inputs: {dryRun: true, target: 1}});
  for (const [invalid, label] of [
    [mandate.replace('Deploy.yml","ref":"v2","refKind":"tag","refMode":"reviewed',
      'run.yml","ref":"main","refKind":"branch","refMode":"evolving'), 'Duplicate workflow scope'],
    [mandate.replace('["1",1,false]', '["1",1,1]'), 'Duplicate input choice'],
    [dispatch.replace('"evolving"', '"reviewed"'), 'Reviewed branch'],
    [dispatch.replace('"target":1', '"target":[1]'), 'Approval with choices'],
    [dispatch.replace('"target":1', '"niwa_op":1'), 'Reserved input'],
    [JSON.stringify({...JSON.parse(dispatch), standing}), 'Single approval with standing scope'],
    [standingMandate.replace('"dailyCap":7', '"dailyCap":0'), 'Invalid standing cap'],
    [standingMandate.replace('[49699333,42]', '["49699333",42]'), 'Standing sender is not an account ID'],
  ]) {
    await push({t: 'owner-approval', payload: invalid});
    await push({...overview, host: label});
    await page.waitForFunction(label => document.title.includes(label), label);
    assert.equal(await review.isVisible(), false, label);
  }
  await push({t: 'owner-approval', payload: dispatch});
  await review.tap();
  const dispatchSheet = page.getByRole('dialog', {name: 'Approve dispatch'});
  const selected = dispatchSheet.getByRole('group', {name: 'Workflow run.yml'});
  await selected.getByText('main (branch)', {exact: true}).waitFor();
  await selected.getByText('evolving', {exact: true}).waitFor();
  await selected.getByText('1', {exact: true}).waitFor();
  assert.equal(await dispatchSheet.getByRole('group', {name: /^Workflow /}).count(), 1);
  assert.equal(requests.filter(({action}) => action === 'submit-sign').length, 3);
  await dispatchSheet.getByRole('button', {name: 'Sign approval'}).tap();
  await dispatchSheet.getByText('Approval signed.').waitFor();
  const signedDispatch = requests.filter(({action}) => action === 'submit-sign')[3];
  assert.equal(signedDispatch.payload, dispatch);
  assert.ok(verifies(dispatch, signedDispatch.proof));

  if (process.env.NIWA_WRITE_APPROVAL_GOLDEN) {
    const golden = new URL('../gateway/testdata/owner-approval-viewer.json', import.meta.url);
    const vectors = JSON.parse(await readFile(golden, 'utf8'));
    // Keep the original approval and legacy mandate as historical wire proofs.
    vectors[2] = signedMandate;
    await writeFile(golden, JSON.stringify(vectors, null, 2) + '\n');
  }
});

test('a GitLab card shows and signs its instance and destination, and refuses unbound or GitHub forms', async t => {
  const open = await fixture(t);
  let signer;
  const {page, requests, push} = await open((frame, reply) => {
    if (frame.t === 'hello') return reply(overview);
    if (frame.request?.action === 'state') {
      return reply(response(frame, {host: hostId, devices: [], pending: [], bootstrap}));
    }
    if (frame.request?.action === 'bootstrap') signer = frame.request.key;
    if (frame.request) return reply(response(frame, {}));
  });
  await deviceButton(page).tap();
  await panel(page).getByRole('textbox', {name: 'Enrollment code'}).fill(code);
  await panel(page).getByRole('button', {name: 'Enroll with server code'}).tap();
  await panel(page).getByText(/activate it on the server shell/i).waitFor();
  await panel(page).getByRole('button', {name: 'Close'}).tap();
  const head = '0123456789abcdef0123456789abcdef01234567';
  const build = 'e07-fixture';
  const viewerOrigin = new URL(page.url()).origin;
  const binding = {name: 'lab', kind: 'gitlab', baseUrl: 'https://lab.example.test/gitlab'};
  const common = {host: hostId, challenge: bootstrap, build, viewerOrigin, mandateId: 'weekly', version: 1,
    repository: 'team/nested/project', thread: 'lab:team/nested/project/merge_requests/7'};
  // Field order is the broker's canonical (Go struct) order, as prepared payloads arrive.
  const mandate = JSON.stringify({kind: 'mandate', format: 2, binding, ...common, operation: 'merge',
    expiresAt: 1893456000, base: 'main', method: 'squash', authors: ['555', '556']});
  const approval = JSON.stringify({kind: 'approval', format: 2, binding, ...common, operation: 'merge',
    expiresAt: 1893456000, base: 'main', method: 'squash', author: '555', pr: 7, head});
  const pipeline = JSON.stringify({kind: 'approval', format: 2, binding, ...common, operation: 'dispatch',
    expiresAt: 1893456000, ref: 'main', refKind: 'branch', refMode: 'evolving', inputs: {TARGET: 'staging'}});
  const review = page.getByRole('button', {name: 'Review owner approval'});
  const unbound = approval.replace(`"format":2,"binding":${JSON.stringify(binding)},`, '');
  for (const [invalid, label] of [
    [unbound, 'Unbound GitLab approval'],
    [approval.replace('"name":"lab"', '"name":"other"'), 'Thread of another instance'],
    [approval.replaceAll('"lab', '"github.com'), 'GitHub name on GitLab'],
    [approval.replace('"kind":"gitlab"', '"kind":"github"'), 'GitHub binding on an approval'],
    [approval.replace('"author":"555"', '"author":"someone"'), 'Username author'],
    [approval.replace('"squash"', '"rebase"'), 'GitLab rebase'],
    [approval.replace('team/nested/project"', 'Team/Nested/Project"'), 'Uppercase GitLab path'],
    [pipeline.replace('"ref":"main"', '"workflow":"ci.yml","ref":"main"'), 'Workflow on GitLab'],
    [pipeline.replace('"branch"', '"tag"'), 'GitLab tag'],
    [pipeline.replace('"staging"', 'true'), 'Non-string variable'],
    [pipeline.replace('TARGET', 'NIWA_OP'), 'Reserved variable'],
  ]) {
    await push({t: 'owner-approval', payload: invalid});
    await push({...overview, host: label});
    await page.waitForFunction(label => document.title.includes(label), label);
    assert.equal(await review.isVisible(), false, label);
  }
  const raw = Buffer.from(signer, 'base64url');
  const publicKey = createPublicKey({format: 'jwk', key: {
    kty: 'EC', crv: 'P-256', x: raw.subarray(1, 33).toString('base64url'),
    y: raw.subarray(33).toString('base64url'),
  }});
  const verifies = (bytes, proof) => verify('sha256', Buffer.from(`niwa-owner-approval-v1\n${bytes}`),
    {key: publicKey, dsaEncoding: 'ieee-p1363'}, Buffer.from(proof, 'base64url'));
  const signed = [];
  for (const [payload, title, button] of [
    [mandate, 'Sign merge mandate', 'Sign mandate'], [approval, 'Approve merge', 'Sign approval'],
    [pipeline, 'Approve dispatch', 'Sign approval'],
  ]) {
    await push({t: 'owner-approval', payload});
    await review.tap();
    const sheet = page.getByRole('dialog', {name: title});
    await sheet.getByText('lab (https://lab.example.test/gitlab)', {exact: true}).waitFor();
    if (payload === approval) {
      assert.equal(await sheet.getByRole('link', {name: 'team/nested/project !7'}).getAttribute('href'),
        'https://lab.example.test/gitlab/team/nested/project/-/merge_requests/7');
      await sheet.getByText('Author (GitLab user IDs)', {exact: true}).waitFor();
    }
    if (payload === pipeline) {
      const scope = sheet.getByRole('group', {name: 'Pipeline on main'});
      await scope.getByText('Variable: TARGET', {exact: true}).waitFor();
      assert.equal(await sheet.getByRole('link', {name: /\.yml$/}).count(), 0);
    }
    await sheet.getByRole('button', {name: button}).tap();
    await sheet.getByText(/signed\.$/).waitFor();
    const request = requests.filter(({action}) => action === 'submit-sign').at(-1);
    assert.equal(request.payload, payload);
    assert.ok(verifies(payload, request.proof));
    // Moving the signed destination breaks the signature.
    assert.equal(verifies(payload.replace('lab.example.test', 'other.example.test'), request.proof), false);
    signed.push(request);
    await sheet.getByRole('button', {name: 'Close'}).tap();
  }

  if (process.env.NIWA_WRITE_APPROVAL_GOLDEN) {
    const golden = new URL('../gateway/testdata/owner-approval-viewer.json', import.meta.url);
    const vectors = JSON.parse(await readFile(golden, 'utf8'));
    vectors[3] = signed[0];
    await writeFile(golden, JSON.stringify(vectors, null, 2) + '\n');
  }
});
