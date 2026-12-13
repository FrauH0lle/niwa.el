/* A saved inherited session link stays dead after its invitation is revoked.
 * Real packaged relay, an isolated Emacs host and fresh Chromium browsers.
 * Run after bootstrap with node --test test/collaboration-host-access.browser.mjs. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {createRequire} from 'node:module';
import {mkdtemp, readFile, readdir, rm} from 'node:fs/promises';
import {createServer} from 'node:net';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';

const root = resolve(import.meta.dirname, '..');
const {chromium} = createRequire(join(root, 'shared-editing/package.json'))('playwright');
const fixture = `(progn
  (require 'niwa)
  (require 'gptel-openai)
  (setq gptel-backend (gptel-make-openai "Offline" :host "127.0.0.1:1" :models '(local))
        gptel-model 'local)
  (setq niwa-user-dir (expand-file-name "~/.niwa/")
        niwa-collaboration-relay-url (getenv "TEST_RELAY"))
  (niwa-install)
  (require 'niwa-collaboration-host)
  (setq niwa-collaboration-host-directory (expand-file-name "~/projects/"))
  (make-directory niwa-collaboration-host-directory t)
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

test('a revoked invitation leaves a saved session link dead; a direct link still opens the workspace',
     {timeout: 110000}, async () => {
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
    await browser.close();
    browser = await chromium.launch();
    const stale = await open(saved);
    await stale.locator('#terminal-state').waitFor();
    assert.equal(await stale.locator('#composer').isVisible(), false);
    assert.equal(await stale.getByText('Test version').count(), 0);

    // Peter's separately issued link to the same workspace is untouched.
    const peter = await open(links.peter);
    await peter.locator('#lobby').waitFor();
    await peter.getByRole('button', {name: /Open .*Test version/}).waitFor();
    assert.deepEqual(errors, []);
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
});
