/* Run: node --test test/local-browser.browser.mjs
 * Real /browser session, then /collab on the same host. Needs Emacs with
 * Eask dependencies, Playwright Chromium in shared-editing, and Go. */
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { chromium } from '../shared-editing/node_modules/playwright/index.mjs';

const root = resolve(import.meta.dirname, '..');

async function until(description, check) {
  const deadline = Date.now() + 15000;
  do {
    const result = await check();
    if (result) return result;
    await delay(50);
  } while (Date.now() < deadline);
  throw new Error(`Timed out waiting for ${description}`);
}

async function freePort() {
  const server = createServer().listen(0, '127.0.0.1');
  await once(server, 'listening');
  const { port } = server.address();
  await new Promise(resolve => server.close(resolve));
  return port;
}

test('local chat, editors and HTML Discuss work without a relay and survive sharing',
  { timeout: 180000 }, async () => {
    const directory = await mkdtemp(join(tmpdir(), 'niwa-local-browser-'));
    const logs = [], errors = [];
    let host, browser, relay;

    function response(name) {
      return until(name, async () => {
        assert.equal(host.exitCode, null, 'Emacs exited');
        try {
          return JSON.parse(await readFile(join(directory, name), 'utf8'));
        } catch (error) {
          // room.el may still be writing the reply.
          if (error.code !== 'ENOENT' && !(error instanceof SyntaxError)) throw error;
        }
      });
    }

    async function origin(tool, args = {}) {
      const request = join(directory, 'request.tmp');
      await writeFile(request, JSON.stringify({ tool, args }));
      await rename(request, join(directory, 'request.json'));
      const reply = await response('reply.json');
      await rm(join(directory, 'reply.json'));
      assert.equal(reply.error, undefined, `${tool}: ${reply.error}`);
      if (reply.status) assert.equal(reply.status, 'success', reply.result);
      return reply;
    }

    async function open(link) {
      const page = await browser.newPage();
      page.setDefaultTimeout(15000);
      page.on('pageerror', error => errors.push(error.message));
      page.on('console', message => {
        if (message.type() === 'error') logs.push(message.text());
      });
      await page.goto(link);
      await page.locator('#connection.connected').waitFor({ state: 'attached' });
      return page;
    }

    // The host pauses follow-ups, so submissions cross the real admission
    // boundary without ever starting a provider request.
    function queued(text) {
      return until(`Emacs to queue ${text}`, async () =>
        (await origin('InspectTest')).queue.find(input => input.includes(text)));
    }

    async function send(page, text) {
      await page.locator('#composer-input').fill(text);
      await page.locator('#send-button').click();
      await queued(text);
    }

    async function discuss(link, id) {
      await origin('HtmlFile', {
        id, file: 'index.html', title: id,
        content: '<!doctype html><h1 id="lead">Forecast</h1><p>Unrelated</p>',
      });
      const page = await open(`${link}?artifact=${id}`);
      const heading = page.frameLocator('#artifact-body iframe').locator('#lead');
      await heading.waitFor();
      await page.locator('#artifact-discussion').click();
      // The picker runs in the actual served frame, under its own policy.
      await until('Discuss mode in the artifact', () =>
        heading.evaluate(node => getComputedStyle(node).cursor === 'crosshair'));
      await heading.click({ position: { x: 25, y: 15 } });
      const thread = page.locator('#artifact-side .ds-thread:not([hidden])');
      assert.match(await thread.locator('.ds-target').textContent(), /Forecast/);
      const text = `Rewrite the ${id} heading`;
      await thread.locator('.ds-input').fill(text);
      await thread.locator('.ds-send').click();
      const input = await queued(text);
      assert.match(input, /Selector in the rendered page: #lead/);
      assert.match(input, /Forecast/);
      await page.close();
    }

    async function create(kind) {
      await origin('SharedCreate', { kind, title: `Local ${kind}` });
      return JSON.parse((await origin('ReadShared')).result).find(item => item.kind === kind).id;
    }

    async function content(id) {
      return JSON.parse((await origin('ReadShared', { id })).result).content;
    }

    async function editor(link, id) {
      const url = new URL(link);
      url.searchParams.set('shared', id);
      const page = await open(url.href);
      return { page, frame: page.frameLocator('#editing-body iframe') };
    }

    try {
      const elpa = join(root, '.eask/31.1/elpa');
      const deps = (await readdir(elpa, { withFileTypes: true }))
        .filter(d => d.isDirectory()).flatMap(d => ['-L', join(elpa, d.name)]);
      const env = {
        ...process.env, HOME: directory,
        XDG_CONFIG_HOME: join(directory, 'config'), XDG_CACHE_HOME: join(directory, 'cache'),
        XDG_DATA_HOME: join(directory, 'data'), XDG_STATE_HOME: join(directory, 'state'),
        NIWA_EDITING_TEST_ROOT: directory, NIWA_EDITING_LOCAL_BROWSER: '1',
        NIWA_EDITING_RELAY: undefined, NIWA_TEST_SSH_ROOT: undefined, NIWA_TEST_SSH_CONFIG: undefined,
      };
      host = spawn('emacs', [
        '-Q', '--batch', '-L', root, '-L', join(root, 'test'), ...deps,
        '-l', join(root, 'shared-editing/test/room.el'),
      ], { cwd: root, env });
      host.stdout.on('data', data => logs.push(String(data)));
      host.stderr.on('data', data => logs.push(String(data)));
      const { local } = await response('links.json');
      assert.match(local, /^http:\/\/127\.0\.0\.1:\d+\/#/);
      browser = await chromium.launch();
      const chat = await open(local);
      await send(chat, 'Local before sharing');
      await discuss(local, 'local-page');

      const boardId = await create('whiteboard');
      const board = await editor(local, boardId);
      await board.frame.locator('[data-tool="rectangle"]').click();
      const canvas = await board.frame.locator('#canvas').boundingBox();
      await board.page.mouse.move(canvas.x + 350, canvas.y + 130);
      await board.page.mouse.down();
      await board.page.mouse.move(canvas.x + 470, canvas.y + 200);
      await board.page.mouse.up();
      await until('rectangle on host', async () =>
        (await content(boardId)).some(shape => shape.type === 'rectangle'));
      await board.page.close();

      const docId = await create('document');
      const doc = await editor(local, docId);
      // Reload may first show the offline, read-only copy.
      const paper = doc.frame.locator('.tiptap[contenteditable="true"]');
      async function append(text, expected) {
        await paper.click();
        await paper.press('Control+End');
        await doc.page.keyboard.type(text);
        await until(`host document: ${expected}`, async () =>
          (await content(docId)).content[0].content?.[0]?.text === expected);
      }
      await append('Before', 'Before');

      // Neither a relay process nor a relay address existed for the local steps.
      const binary = join(directory, 'relay');
      execFileSync('go', ['build', '-o', binary, '.'], { cwd: join(root, 'relay') });
      const port = await freePort();
      const address = `127.0.0.1:${port}`;
      relay = spawn(binary, ['-addr', address, '-vapid-key-file', join(directory, 'vapid.pem')]);
      relay.stderr.on('data', data => logs.push(String(data)));
      await until('localhost relay', async () => {
        assert.equal(relay.exitCode, null, 'Relay exited');
        return fetch(`http://${address}/healthz`).then(r => r.ok, () => false);
      });
      const { full } = await origin('StartRelayShare', { port });
      assert.equal(new URL(full).origin, `http://${address}`);
      for (const path of ['/', '/artifact-frame.html', '/shared-editor.html']) {
        const policies = await Promise.all([local, full].map(async link => {
          const response = await fetch(new URL(path, link));
          assert.equal(response.status, 200);
          await response.body.cancel();
          return response.headers.get('content-security-policy');
        }));
        assert.ok(policies[0]);
        assert.equal(policies[0], policies[1], `local and relay policy for ${path}`);
      }
      const remote = await open(full);
      await send(remote, 'Relay participant');
      await discuss(full, 'relay-page');
      const peer = await editor(full, docId);
      function peerSees(expected) {
        return until(`relay document: ${expected}`, () =>
          peer.frame.locator('.tiptap').evaluate((paper, text) => {
            const copy = paper.cloneNode(true);
            copy.querySelectorAll('.collaboration-carets__caret').forEach(node => node.remove());
            return copy.textContent === text;
          }, expected));
      }
      await peerSees('Before');
      await append(' during', 'Before during');
      await peerSees('Before during');

      const draft = 'Local draft across revocation\nand reload';
      const composer = chat.locator('#composer-input');
      await composer.fill(draft);
      await peer.frame.locator('.tiptap[contenteditable="true"]').click();
      const caret = doc.frame.locator('.collaboration-carets__caret');
      await caret.waitFor({ state: 'attached' });
      await origin('StopRelayShare');
      await caret.waitFor({ state: 'detached' });
      await remote.locator('#connection.ended').waitFor({ state: 'attached' });
      await peer.page.locator('#editing-terminal').getByText('Session ended').waitFor();
      await peerSees('Before during');
      await append(' after', 'Before during after');
      assert.equal(await composer.inputValue(), draft);
      await chat.reload();
      await chat.locator('#connection.connected').waitFor({ state: 'attached' });
      assert.equal(await composer.inputValue(), draft);
      await chat.locator('#send-button').click();
      await queued(draft);
      await doc.page.reload();
      await append(' reconnected', 'Before during after reconnected');

      const restarted = await origin('StartRelayShare', { port });
      const guest = await open(restarted.full);
      await origin('StopBrowser');
      await chat.locator('#connection.ended').waitFor({ state: 'attached' });
      await doc.page.locator('#editing-terminal').getByText('Local access ended').waitFor();
      assert.match(await doc.page.locator('#editing-terminal').innerText(), /\/browser/);
      assert.match(await doc.frame.locator('.tiptap').innerText(), /Before during after reconnected/);
      await send(guest, 'Relay after local stop');
      await origin('StopRelayShare');
      await guest.locator('#connection.ended').waitFor({ state: 'attached' });
      assert.equal((await origin('InspectTest')).draft, '> Host draft\nsecond line');
      assert.deepEqual(errors, []);
    } catch (error) {
      throw new Error(`${error.stack}\n${errors.join('\n')}\n${logs.join('').slice(-10000)}`);
    } finally {
      await browser?.close();
      if (host && host.exitCode === null) {
        await writeFile(join(directory, 'stop'), '');
        await until('Emacs exit', () => host.exitCode !== null).catch(() => host.kill());
      }
      relay?.kill();
      await rm(directory, { recursive: true, force: true });
    }
  });
