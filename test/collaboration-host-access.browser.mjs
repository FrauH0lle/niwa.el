/* A saved inherited session link stays dead after its invitation is revoked, and
 * named session and artifact invitations are revoked one by one.
 * Real packaged relay, an isolated Emacs host and fresh Chromium browsers.
 * Run after bootstrap with node --test test/collaboration-host-access.browser.mjs. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {createRequire} from 'node:module';
import {mkdtemp, readFile, readdir, rm} from 'node:fs/promises';
import {createServer} from 'node:net';
import {createInterface} from 'node:readline';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';

const root = resolve(import.meta.dirname, '..');
const {chromium} = createRequire(join(root, 'shared-editing/package.json'))('playwright');
const preamble = `(progn
  (require 'niwa)
  (require 'gptel-openai)
  (setq gptel-backend (gptel-make-openai "Offline" :host "127.0.0.1:1" :models '(local))
        gptel-model 'local)
  (setq niwa-user-dir (expand-file-name "~/.niwa/")
        niwa-collaboration-relay-url (getenv "TEST_RELAY"))
  (niwa-install)
  (require 'niwa-collaboration-host)
  (setq niwa-collaboration-host-directory (expand-file-name "~/projects/"))
  (make-directory niwa-collaboration-host-directory t)`;
const accessFixture = `${preamble}
  (let* ((host (niwa-collaboration-host-start))
         (personal (niwa-collaboration-host-create "Personal"))
         (ws (plist-get personal :workspace))
         (anna (niwa-collaboration-invitation-create :scope 'host :tier 'full :label "Anna"))
         (peter (niwa-collaboration-invitation-create :scope 'workspace :tier 'full
                  :root (plist-get personal :directory) :label "Peter"))
         (task (niwa--chat-buffer "Test version" t ws (niwa-workspace-root ws))))
    (niwa-session-artifacts-save (buffer-local-value 'niwa--session task) task nil t)
    (niwa-collaboration-host--publish personal t)
    (with-file-modes #o600
      (with-temp-file "~/links.json"
        (insert (json-serialize (list :owner (plist-get host :link-owner)
                                     :anna (cdr anna) :peter (cdr peter)))))))
  (while t (accept-process-output nil 0.05)))`;

/* Run RUN with the host's links and an `open' that gives each tab a fresh context. */
async function withHost(fixture, run) {
  const dir = await mkdtemp(join(tmpdir(), 'niwa-access-'));
  const probe = createServer();
  await new Promise(resolve => probe.listen(0, '127.0.0.1', resolve));
  const address = `127.0.0.1:${probe.address().port}`;
  await new Promise(resolve => probe.close(resolve));
  let relay, host, browser;
  const errors = [];
  let logs = '';
  try {
    execFileSync('go', ['build', '-o', join(dir, 'relay'), '.'], {cwd: join(root, 'relay')});
    relay = spawn(join(dir, 'relay'), ['-addr', address, '-vapid-key-file', join(dir, 'vapid.pem')]);
    relay.stderr.on('data', data => { logs += data; });
    const version = execFileSync('emacs', ['-Q', '--batch', '--eval',
      '(princ (format "%d.%d" emacs-major-version emacs-minor-version))'], {encoding: 'utf8'});
    const elpa = join(root, '.eask', version, 'elpa');
    const deps = (await readdir(elpa, {withFileTypes: true})).filter(d => d.isDirectory())
      .flatMap(d => ['-L', join(elpa, d.name)]);
    host = spawn('emacs', ['-Q', '--batch', '-L', root, '-L', join(root, 'test'), ...deps, '--eval', fixture], {
      cwd: dir, env: {HOME: dir, TMPDIR: dir, PATH: process.env.PATH, LANG: 'C.UTF-8', TEST_RELAY: `ws://${address}`},
    });
    host.stderr.on('data', data => { logs += data; });
    let links;
    for (let n = 0; n < 400 && host.exitCode === null; ++n) {
      try { links = JSON.parse(await readFile(join(dir, 'links.json'), 'utf8')); break; }
      catch { await delay(50); }
    }
    assert.ok(links, 'Host did not start');
    const open = async (url) => {
      const context = await browser.newContext({viewport: {width: 1200, height: 800},
                                                permissions: ['clipboard-read', 'clipboard-write']});
      const page = await context.newPage();
      page.setDefaultTimeout(15000);
      page.on('pageerror', err => errors.push(err.message));
      await page.goto(url);
      return page;
    };
    browser = await chromium.launch();
    await run({links, open, errors, dir, restart: async () => { await browser.close(); browser = await chromium.launch(); }});
  } catch (error) {
    throw new Error([error.stack, ...errors, logs.slice(-2500)].join('\n')
      .replace(/#[\w-]+\.[\w-]+/g, '#[link]'));
  } finally {
    await browser?.close();
    for (const child of [host, relay]) {
      if (child && child.exitCode === null && child.signalCode === null) {
        const closed = new Promise(resolve => child.once('close', resolve));
        child.kill();
        await closed;
      }
    }
    await rm(dir, {recursive: true, force: true});
  }
}

test('a revoked invitation leaves a saved session link dead; a direct link still opens the workspace',
     {timeout: 110000}, () => withHost(accessFixture, async ({links, open, errors, restart}) => {
  const owner = await open(links.owner);
  const anna = await open(links.anna);
  await anna.getByRole('button', {name: 'Open Personal'}).click();
  await anna.locator('#lobby').waitFor();
  await anna.getByRole('button', {name: /Open .*Test version/}).click();
  await anna.locator('#composer').waitFor();
  // Her own link to this session, as she would bookmark it: her highest tier.
  await anna.locator('#invite-button').click();
  await anna.locator('#invite-tiers .invite-tier').last().getByRole('button', {name: 'Copy', exact: true}).click();
  const saved = await anna.evaluate(() => navigator.clipboard.readText());
  assert.match(saved, /#[\w-]+\./);
  assert.notEqual(saved, links.anna, 'the session link is its own room');

  await owner.locator('#invite-button').click();
  await owner.getByRole('button', {name: 'Revoke Anna'}).click();
  await owner.getByRole('button', {name: 'Revoke', exact: true}).click();
  await anna.getByText('Access ended', {exact: true}).first().waitFor();

  // A fresh browser has no state from the old one; the saved link opens nothing.
  await restart();
  const stale = await open(saved);
  await stale.locator('#terminal-state').waitFor();
  assert.equal(await stale.locator('#composer').isVisible(), false);
  assert.equal(await stale.getByText('Test version').count(), 0);

  // Peter's separately issued link to the same workspace is untouched.
  const peter = await open(links.peter);
  await peter.locator('#lobby').waitFor();
  await peter.getByRole('button', {name: /Open .*Test version/}).waitFor();
  assert.deepEqual(errors, []);
}));

const cli = join(root, 'remote-artifact/bin/niwa-remote-artifact.mjs');

/* An artifact consumer as a person's agent runs it: the remote-artifact package attached
 * with the link, then its stdio MCP server reading the artifact. */
function consumer(dir, name, link) {
  const env = {HOME: dir, PATH: process.env.PATH, XDG_CONFIG_HOME: join(dir, `consumer-${name}`)};
  const attach = () => execFileSync(process.execPath, [cli, 'attach', link, '--name', name, '--as', name],
                                    {env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 30000});
  const serve = () => {
    const child = spawn(process.execPath, [cli, 'mcp'], {env});
    const waiting = new Map();
    let next = 1;
    createInterface({input: child.stdout}).on('line', line => {
      const message = JSON.parse(line);
      waiting.get(message.id)?.(message);
      waiting.delete(message.id);
    });
    const request = (method, params) => new Promise((resolve, reject) => {
      const id = next++;
      const timer = setTimeout(() => reject(new Error(`MCP ${method} timed out`)), 20000);
      waiting.set(id, message => {
        clearTimeout(timer);
        if (message.error) reject(new Error(message.error.message));
        else resolve(message.result);
      });
      child.stdin.write(`${JSON.stringify({jsonrpc: '2.0', id, method, params})}\n`);
    });
    return {
      child,
      initialize: async () => {
        await request('initialize', {protocolVersion: '2025-06-18', capabilities: {},
                                     clientInfo: {name: 'acceptance', version: '0'}});
        child.stdin.write(`${JSON.stringify({jsonrpc: '2.0', method: 'notifications/initialized'})}\n`);
      },
      /* True when the artifact reads; false when the host refuses it. */
      reads: async () => {
        const result = await request('tools/call', {name: 'read_artifact', arguments: {name}});
        return result.isError !== true
          && result.content.some(part => part.type === 'text' && /Landing/.test(part.text));
      },
    };
  };
  return {attach, serve};
}

const namedFixture = `${preamble}
  (niwa-collaboration--load-room-modules)
  (let* ((host (niwa-collaboration-host-start))
         (personal (niwa-collaboration-host-create "Personal"))
         (ws (plist-get personal :workspace))
         (dir (plist-get personal :directory))
         (task (niwa--chat-buffer "Test version" t ws (niwa-workspace-root ws)))
         (room (niwa-collaboration--start (buffer-local-value 'niwa--session task) task))
         (artifact-dir (niwa-artifact-store-artifact-directory ws "site")))
    (make-directory artifact-dir t)
    (write-region "<h1>Landing</h1>" nil (file-name-concat artifact-dir "index.html") nil 'silent)
    (niwa-artifact-store-create-meta ws "site" "index.html" nil "Landing")
    (niwa-collaboration-artifact-room-share dir "site")
    (let* ((share (niwa-collaboration-artifact-room--find dir "site"))
           (kai (niwa-collaboration-invitation-create :scope 'session :tier 'full :label "Kai" :room room))
           (lia (niwa-collaboration-invitation-create :scope 'session :tier 'full :label "Lia" :room room))
           (eve (niwa-collaboration-invitation-create :scope 'artifact :tier 'view :label "Eve" :room share))
           (fay (niwa-collaboration-invitation-create :scope 'artifact :tier 'full :label "Fay" :room share)))
      (with-file-modes #o600
        (with-temp-file "~/links.json"
          (insert (json-serialize (list :owner (plist-get room :link-owner)
                                       :kai (cdr kai) :lia (cdr lia)
                                       :eve (cdr eve) :fay (cdr fay))))))))
  (while t (accept-process-output nil 0.05)))`;

test('named session and artifact invitations are revoked one at a time',
     {timeout: 140000}, () => withHost(namedFixture, async ({links, open, errors, dir, restart}) => {
  const servers = [];
  try {
    // Session: Kai and Lia are in; the owner revokes Kai.
    const kai = await open(links.kai);
    const lia = await open(links.lia);
    await kai.locator('#composer').waitFor();
    await lia.locator('#composer').waitFor();
    // Artifact: Eve and Fay attach as real consumers and read it through a live MCP server.
    const eve = consumer(dir, 'eve', links.eve);
    const fay = consumer(dir, 'fay', links.fay);
    assert.match(eve.attach(), /Attached eve/);
    assert.match(fay.attach(), /Attached fay/);
    const eveLive = eve.serve(), fayLive = fay.serve();
    servers.push(eveLive.child, fayLive.child);
    await eveLive.initialize();
    await fayLive.initialize();
    assert.equal(await eveLive.reads(), true);
    assert.equal(await fayLive.reads(), true);

    const owner = await open(links.owner);
    await owner.locator('#composer').waitFor();
    await owner.locator('#invite-button').click();
    await owner.getByRole('button', {name: /Named invitations/}).click();
    await owner.getByRole('button', {name: 'Revoke Kai'}).click();
    await owner.getByRole('button', {name: 'Revoke', exact: true}).click();
    await kai.getByText('Access ended', {exact: true}).first().waitFor();
    assert.equal(await lia.locator('#composer').isVisible(), true);

    await owner.locator('#invite-button').waitFor();
    await owner.keyboard.press('Escape');
    await owner.locator('#room-crumbs button').first().click();
    await owner.getByRole('menuitem', {name: 'Project artifacts'}).click();
    await owner.getByRole('button', {name: /More actions for Landing/}).click();
    await owner.getByRole('button', {name: /Named invitations/}).click();
    await owner.getByRole('button', {name: 'Revoke Fay'}).click();
    await owner.getByRole('button', {name: 'Revoke', exact: true}).click();
    await owner.getByRole('button', {name: 'Revoke Fay'}).waitFor({state: 'detached'});
    await owner.getByRole('button', {name: 'Revoke Eve'}).waitFor();

    // Fay's connected consumer is cut off; Eve's keeps reading.
    let cutOff = false;
    for (let n = 0; n < 100 && !cutOff; ++n) {
      cutOff = !(await fayLive.reads().catch(() => false));
      if (!cutOff) await delay(100);
    }
    assert.ok(cutOff, 'Fay\'s live consumer still reads after the revoke');
    assert.equal(await eveLive.reads(), true);

    // Fresh clients with no earlier state: the revoked links are refused, the others open.
    await restart();
    assert.throws(() => consumer(dir, 'fay-again', links.fay).attach(), /./);
    assert.match(consumer(dir, 'eve-again', links.eve).attach(), /Attached eve-again/);
    const staleKai = await open(links.kai);
    await staleKai.locator('#terminal-state').waitFor();
    assert.equal(await staleKai.locator('#composer').isVisible(), false);
    const freshLia = await open(links.lia);
    await freshLia.locator('#composer').waitFor();
    assert.deepEqual(errors, []);
  } finally {
    for (const child of servers) child.kill();
  }
}));
