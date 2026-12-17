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
const people = 'body > .topbar .presence-chip';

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

function localBrowserTest(name, exercise) {
  test(name, { timeout: 180000 }, withLocalBrowser(exercise));
}

function withLocalBrowser(exercise) {
  return async t => {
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

    async function open(link, page) {
      page ??= await browser.newPage();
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

    async function selectHeading(link, id) {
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
      return {page, thread};
    }

    async function discuss(link, id) {
      const {page, thread} = await selectHeading(link, id);
      const text = `Rewrite the ${id} heading`;
      await thread.locator('.ds-input').fill(text);
      await thread.locator('.ds-send').click();
      const input = await queued(text);
      assert.match(input, /Selector in the rendered page: #lead/);
      assert.match(input, /Forecast/);
      await page.close();
    }

    async function create(kind) {
      await origin('artifact-create', { kind, title: `Local ${kind}` });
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

    async function startRelay() {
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
      const links = await origin('StartRelayShare', { port });
      assert.equal(new URL(links.full).origin, `http://${address}`);
      return { ...links, port };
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
      await exercise(t, { local, browser, open, startRelay, origin, send, queued, discuss, selectHeading,
                          create, editor, content });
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
  };
}

localBrowserTest('a managed local HTML patch refreshes the panel and separate tab',
  async (_, {local, open, origin}) => {
    await origin('HtmlFile', {id: 'weather', file: 'index.html', title: 'Weather',
      content: '<!doctype html>\n<h1>Forecast</h1>\n'});
    const page = await open(`${local}?artifact=weather`);
    const panel = page.frameLocator('#artifact-body iframe');
    await panel.getByText('Forecast').waitFor();
    const popup = page.waitForEvent('popup');
    await page.locator('#artifact-tab').click();
    const tab = (await popup).frameLocator('iframe');
    await tab.getByText('Forecast').waitFor();
    await origin('apply-patch', {patch: ['*** Begin Patch',
      '*** Update File: .niwa/artifacts/weather/index.html', '@@',
      '-<h1>Forecast</h1>', '+<h1>Outlook</h1>', '*** End Patch'].join('\n')});
    assert.equal((await origin('HtmlFile', {id: 'weather', file: 'index.html'})).text,
      '<!doctype html>\n<h1>Outlook</h1>\n');
    await panel.getByText('Outlook').waitFor();
    await tab.getByText('Outlook').waitFor();
  });

localBrowserTest('editing attached HTML does not join the origin chat',
  async (t, {origin, startRelay}) => {
    await startRelay();
    await origin('HtmlFile', {id: 'source', file: 'index.html', title: 'Source',
      content: '<!doctype html>\n<h1>Forecast</h1>\n'});
    const {edit} = await origin('ArtifactSharing', {id: 'source', operation: 'share'});
    await t.test('independent viewing host', withLocalBrowser(async (_, viewer) => {
      await viewer.origin('AttachRemote', {link: edit, name: 'weather'});
      const page = await viewer.open(`${viewer.local}?artifact=weather`);
      await page.frameLocator('#artifact-body iframe').getByText('Forecast').waitFor();
      await viewer.origin('apply-patch', {patch: ['*** Begin Patch',
        '*** Update File: artifact://weather/files/index.html', '@@',
        '-<h1>Forecast</h1>', '+<h1>Outlook</h1>', '*** End Patch'].join('\n')});
      assert.equal((await origin('HtmlFile', {id: 'source', file: 'index.html'})).text,
        '<!doctype html>\n<h1>Outlook</h1>\n');
      await page.locator('#artifact-close').click();
      await viewer.send(page, 'Check this edit in my own chat');
      assert.deepEqual((await origin('InspectTest')).queue, []);
    }));
  });

localBrowserTest('local HTML note stays between people; a retried question reaches the viewing chat once',
  async (t, { local, open, origin, selectHeading }) => {
    const chat = await open(local);
    await origin('EmacsPrompt', {text: 'Viewing chat'});
    await chat.getByText('Received: Viewing chat', {exact: true}).waitFor();
    const {page, thread} = await selectHeading(local, 'weather');
    const ask = thread.getByLabel('Ask assistant');
    const input = thread.locator('.ds-input');
    const post = thread.locator('.ds-send');
    const note = 'For the team only';
    const question = 'Improve this heading';
    await ask.uncheck();
    await input.fill(note);
    await post.click();
    await thread.locator('.ds-who').getByText('Host', {exact: true}).waitFor();
    assert.deepEqual((await origin('InspectTest')).queue, []);
    assert.equal(await chat.locator('#transcript .prose.prompt').count(), 1);

    await origin('LoseDiscussionReply');
    await ask.check();
    await input.fill(question);
    await post.click();
    await chat.locator('#filter .all').click();
    const answer = thread.locator('.ds-answers .turn.ai .prose');
    await answer.waitFor();
    assert.match(await answer.innerText(), /Received: Improve this heading/);
    await page.getByText(/The host did not answer\. Check the discussion/).waitFor({timeout: 20000});
    assert.equal(await input.inputValue(), question);
    await post.click();
    await until('acknowledged retry', async () => await input.inputValue() === '');
    await origin('EmacsPrompt', {text: 'After retry'});
    await chat.getByText('Received: After retry', {exact: true}).waitFor();
    assert.deepEqual(await thread.locator('.ds-text').allInnerTexts(), [note, question]);
    assert.deepEqual(await thread.locator('.ds-who').allInnerTexts(), ['Host', 'Host']);
    assert.equal(await answer.count(), 1);
    const turns = chat.locator('#transcript .turn:has(.prose.prompt)');
    assert.deepEqual(await turns.locator('.prose.prompt > p').allInnerTexts(), ['Viewing chat', question, 'After retry']);
    assert.match(await turns.nth(1).locator('.shared-context summary').innerText(), /weather.*Forecast/);
    assert.equal(await turns.nth(1).locator('.who .name').innerText(), 'Host');
    assert.deepEqual((await origin('InspectTest')).queue, []);
  });

localBrowserTest('Emacs and local prompts show Host live and on replay, even to a relay owner',
  async (t, { local, open, startRelay, origin }) => {
    const chat = await open(local);
    const prompts = [];
    async function transcript(page) {
      // The offline provider echoes the actual last user message.
      const replies = page.locator('.turn.ai .prose');
      await replies.nth(prompts.length - 1).waitFor();
      assert.deepEqual(await replies.allInnerTexts(), prompts.map(text => `Received: ${text}`));
      const turns = page.locator('.turn:has(.prose.prompt)');
      assert.deepEqual(await turns.locator('.prose.prompt').allInnerTexts(), prompts);
      assert.deepEqual(await turns.locator('.who .name:visible').allTextContents(),
        ['Host', 'Host', 'Host', 'Host', 'Rae'].slice(0, prompts.length));
      assert.deepEqual(await turns.filter({has: page.locator('.who .badge:visible')})
        .locator('.prose.prompt').allInnerTexts(), prompts.slice(4));
    }
    async function alternate(phase, ...pages) {
      prompts.push(`Emacs ${phase}`);
      await origin('EmacsPrompt', {text: prompts.at(-1)});
      for (const page of pages) await transcript(page);
      prompts.push(`Local ${phase}`);
      await chat.locator('#composer-input').fill(prompts.at(-1));
      await chat.locator('#send-button').click();
      for (const page of pages) await transcript(page);
    }
    await alternate('before sharing', chat);
    const peer = await open((await startRelay()).owner);
    await transcript(peer);
    await peer.locator('#composer-identity').click();
    await peer.locator('#you-name:focus').fill('Rae');
    await peer.locator('#you-form button[type="submit"]').click();
    await chat.locator(`${people}[title="Rae"]`).waitFor();
    await alternate('during sharing', chat, peer);
    prompts.push('Relay owner');
    await peer.locator('#composer-input').fill(prompts.at(-1));
    await peer.locator('#send-button').click();
    for (const page of [chat, peer]) {
      await transcript(page);
      await page.reload();
      await page.locator('#connection.connected').waitFor({ state: 'attached' });
      await transcript(page);
    }
  });

localBrowserTest('local chat, editors and HTML Discuss work without a relay and survive sharing',
  async (t, { local, browser, open, startRelay, origin, send, queued, discuss, create, editor, content }) => {
      await t.test('local startup and reload never display or exchange guest names', async () => {
        const page = await browser.newPage();
        await page.addInitScript(() => {
          window.nameEvents = [];
          new BroadcastChannel('niwa-guest-name').onmessage = event => nameEvents.push(event.data.t);
          new MutationObserver((_, observer) => {
            if (document.querySelector('#you-menu:not([hidden]), #composer-identity:not([hidden])')) {
              nameEvents.push('name control');
              observer.disconnect();
            }
          }).observe(document, {subtree: true, childList: true, attributeFilter: ['hidden']});
        });
        await open(local, page);
        for (const reload of [false, true]) {
          if (reload) {
            await page.reload();
            await page.locator('#connection.connected').waitFor({ state: 'attached' });
          }
          assert.deepEqual(await page.evaluate(() => nameEvents), []);
          assert.equal(await page.evaluate(() => sessionStorage.getItem('niwa-random-name')), null);
          assert.equal(await page.locator('#attach-button').isVisible(), true);
        }
        await page.close();
      });
      await t.test('local phone offers attachments and the editor without a posting name', async () => {
        const page = await open(local, await browser.newPage({
          viewport: {width: 375, height: 629}, hasTouch: true,
        }));
        assert.equal(await page.locator('#you-menu').isVisible(), false);
        await page.locator('#composer-more').tap();
        const menu = page.locator('#composer-menu');
        assert.equal(await menu.isVisible(), true);
        assert.doesNotMatch(await menu.innerText(), /Posting as/);
        assert.equal(await menu.getByText('Expand editor').isVisible(), true);
        const chooser = page.waitForEvent('filechooser');
        await menu.getByText('Attach files').tap();
        await chooser;
        await send(page, 'Local phone');
        await page.close();
      });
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
      await t.test('local full-screen and docked laser pointers say Host', async () => {
        async function point(page) {
          const frame = page.frameLocator('#editing-body iframe');
          await frame.locator('[data-tool="laser"]').click();
          await frame.locator('#canvas').hover({position: {x: 300, y: 200}});
          const label = frame.locator('[data-peer="self"] .pointer-label text');
          await label.waitFor();
          assert.equal(await label.textContent(), 'Host');
          assert.equal(await page.locator('#you-menu').isVisible(), false);
        }
        await point(board.page);
        const wide = await open(local, await browser.newPage({viewport: {width: 1920, height: 900}}));
        await wide.locator('#editing-items a').getByText('Local whiteboard').click();
        await wide.locator('#editing-full').waitFor();
        await point(wide);
        await wide.close();
      });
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
      const { full, owner, port } = await startRelay();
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
      await t.test('relay owners keep their name across tabs and see just one local Host', async t => {
        const second = await open(local);
        const context = await browser.newContext();
        t.after(() => context.close());
        t.after(() => second.close());
        const desktop = await open(owner, await context.newPage());
        const phone = await open(owner, await context.newPage());
        await phone.setViewportSize({width: 375, height: 629});
        const random = await desktop.locator('#you-label').textContent();
        assert.match(random, /^\w+ \w+$/);
        await phone.locator('#composer-more').click();
        await phone.getByText(`Posting as ${random}`).click();
        await phone.locator('#you-name:focus').fill('Rae');
        await phone.locator('#you-form button[type="submit"]').click();
        assert.equal(await phone.evaluate(() => localStorage.getItem('niwa-chosen-name')), 'Rae');
        await desktop.locator('#composer-identity', {hasText: 'as Rae'}).waitFor();
        for (const page of [chat, second]) {
          await page.locator(`${people}[title="Rae"]`).waitFor();
          assert.equal(await page.locator(people).count(), 1);
        }
        await desktop.locator(`${people}[title="Host"]`).waitFor();
        assert.equal(await desktop.locator(people).count(), 1);
        await desktop.locator('#composer-identity').click();
        await desktop.locator('#you-random').click();
        await until('random name on both tabs', async () => {
          const next = await desktop.locator('#you-label').textContent();
          return next !== 'Rae' && next !== random && next === await phone.locator('#you-label').textContent();
        });
      });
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
      await peer.frame.locator('.collaboration-carets__caret').getByText('Host').waitFor();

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
  });
