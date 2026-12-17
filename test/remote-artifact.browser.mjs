/* End-to-end acceptance for artifact links: a real relay built from
 * relay/ (so it embeds the current viewer), an isolated origin Emacs, the
 * remote-artifact package's own CLI and stdio MCP server, and Chromium,
 * and a second Emacs with conflicting local artwork. The browser joins through the origin's session
 * room; the package through the artifact's edit link.  The package then
 * edits an HTML artifact's files through its own link, checked at the
 * origin; the browser follows HTML edits unless it would lose user input.
 *
 * The origin is shared-editing/test/room.el: it runs real tools and the
 * real sharing operation on request through files in its directory.
 *
 * Run: node --test test/remote-artifact.browser.mjs
 * Needs Go, Emacs with the Eask dependencies, and Playwright Chromium
 * from shared-editing/node_modules. */
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { createInterface } from 'node:readline';
import { mkdir, mkdtemp, readdir, readFile, writeFile, rename, rm } from 'node:fs/promises';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const root = resolve(import.meta.dirname, '..');
const require = createRequire(resolve(root, 'shared-editing/package.json'));
const { chromium } = require('playwright');
const cli = join(root, 'remote-artifact/bin/niwa-remote-artifact.mjs');
const delay = (ms) => new Promise((r) => setTimeout(r, ms));

async function until(fn, ms = 20000) {
  const deadline = Date.now() + ms;
  let error;
  while (Date.now() < deadline) {
    try {
      const result = await fn();
      if (result) return result;
    } catch (e) {
      error = e;
    }
    await delay(50);
  }
  throw error || new Error('Timed out');
}

async function freePort() {
  const server = createServer();
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();
  await new Promise((r) => server.close(r));
  return port;
}

/* A minimal MCP client over the package's stdio server. */
function mcpClient(env, logs) {
  const child = spawn(process.execPath, [cli, 'mcp'], { env });
  child.stderr.on('data', (d) => logs.push(String(d)));
  const waiting = new Map();
  let next = 1;
  createInterface({ input: child.stdout }).on('line', (line) => {
    const message = JSON.parse(line);
    waiting.get(message.id)?.(message);
    waiting.delete(message.id);
  });
  const request = (method, params) => new Promise((resolve, reject) => {
    const id = next++;
    const timer = setTimeout(() => reject(new Error(`MCP ${method} timed out`)), 20000);
    waiting.set(id, (message) => {
      clearTimeout(timer);
      if (message.error) reject(new Error(message.error.message));
      else resolve(message.result);
    });
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
  });
  return {
    child,
    async initialize() {
      await request('initialize', { protocolVersion: '2025-06-18', capabilities: {},
        clientInfo: { name: 'acceptance', version: '0' } });
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);
    },
    /* Call tool NAME; return { text, isError }. */
    async call(name, args) {
      const result = await request('tools/call', { name, arguments: args });
      return { text: result.content.filter((c) => c.type === 'text').map((c) => c.text).join('\n'),
        isError: result.isError === true };
    },
  };
}

test(
  'artifact link: MCP and browser edit one whiteboard live, and revoking cuts the package off',
  { timeout: 180000 },
  async () => {
    const directory = await mkdtemp(join(tmpdir(), 'niwa-remote-artifact-')),
      port = await freePort();
    const logs = [],
      errors = [];
    const callerDir = await mkdtemp(join(tmpdir(), 'niwa-library-caller-'));
    let relay, host, caller, browser, mcp;
    try {
      execFileSync('go', ['build', '-o', join(directory, 'relay'), '.'], {
        cwd: join(root, 'relay'),
        stdio: 'pipe',
      });
      relay = spawn(join(directory, 'relay'), [
        '-addr', `127.0.0.1:${port}`,
        '-vapid-key-file', join(directory, 'vapid.pem'),
      ]);
      relay.stderr.on('data', (d) => logs.push(String(d)));
      await until(async () => {
        try {
          return (await fetch(`http://127.0.0.1:${port}/healthz`)).ok;
        } catch {
          return false;
        }
      });
      // The relay serves the working tree's viewer, not an older build's.
      assert.equal(await (await fetch(`http://127.0.0.1:${port}/viewer.js`)).text(),
        await readFile(join(root, 'relay/viewer/viewer.js'), 'utf8'));
      const elpa = join(root, '.eask/31.1/elpa');
      const deps = (await readdir(elpa, { withFileTypes: true }))
        .filter((d) => d.isDirectory())
        .flatMap((d) => ['-L', join(elpa, d.name)]);
      const isolated = {
        ...process.env,
        HOME: directory,
        XDG_CONFIG_HOME: join(directory, 'config'),
        XDG_CACHE_HOME: join(directory, 'cache'),
        XDG_DATA_HOME: join(directory, 'data'),
        XDG_STATE_HOME: join(directory, 'state'),
      };
      function startHost(home) {
        const child = spawn('emacs', [
          '-Q', '--batch', '-L', root, '-L', join(root, 'test'), ...deps,
          '-l', join(root, 'shared-editing/test/room.el'),
        ], { env: { ...isolated, HOME: home, NIWA_EDITING_TEST_ROOT: home,
          NIWA_EDITING_RELAY: `ws://127.0.0.1:${port}` } });
        child.stdout.on('data', (d) => logs.push(String(d)));
        child.stderr.on('data', (d) => logs.push(String(d)));
        return child;
      }
      host = startHost(directory);
      caller = startHost(callerDir);
      const links = await until(async () => {
        if (host.exitCode !== null) throw new Error(logs.join(''));
        return JSON.parse(await readFile(join(directory, 'links.json'), 'utf8'));
      });
      async function request(directory, tool, args = {}) {
        await writeFile(join(directory, 'request.tmp'), JSON.stringify({ tool, args }));
        await rename(join(directory, 'request.tmp'), join(directory, 'request.json'));
        const reply = await until(async () =>
          JSON.parse(await readFile(join(directory, 'reply.json'), 'utf8')));
        await rm(join(directory, 'reply.json'));
        assert.equal(reply.error, undefined, JSON.stringify(reply));
        return reply;
      }
      const origin = request.bind(null, directory), client = request.bind(null, callerDir);
      const created = await origin('artifact-create', { kind: 'whiteboard', title: 'Acceptance board' });
      assert.equal(created.status, 'success', JSON.stringify(created));
      const boardId = JSON.parse((await origin('ReadShared')).result)
        .find((i) => i.kind === 'whiteboard').id;
      const elements = async () =>
        JSON.parse((await origin('ReadShared', { id: boardId })).result).content;
      const shared = await origin('ArtifactSharing', { id: boardId, operation: 'share' });
      assert.match(shared.edit, /^http:\/\/127\.0\.0\.1:\d+\/#/);

      // The package side: attach the edit link with the CLI, then serve MCP.
      const consumer = { ...isolated, XDG_CONFIG_HOME: join(directory, 'consumer') };
      const attached = execFileSync(process.execPath,
        [cli, 'attach', shared.edit, '--name', 'board', '--as', 'Acceptance'],
        { env: consumer, encoding: 'utf8' });
      assert.match(attached, /Attached board: Acceptance board \(whiteboard, edit link\)/);
      mcp = mcpClient(consumer, logs);
      await mcp.initialize();
      assert.match((await mcp.call('read_artifact', { name: 'board' })).text,
        /whiteboard "Acceptance board"/);

      // The browser side: the origin's room, with the board open.
      browser = await chromium.launch({ headless: true });
      const page = await browser.newPage();
      page.on('pageerror', (e) => errors.push(e.message));
      page.on('console', (m) => {
        if (m.type() === 'error') logs.push(m.text());
      });
      const url = new URL(links.full);
      url.searchParams.set('shared', '');
      await page.goto(url.href);
      await page.waitForFunction(() => !document.getElementById('editing-box').hidden);
      await page.locator('#editing-box').evaluate((e) => (e.open = true));
      await page.locator(`#editing-items [data-item-id="${boardId}"]`).click();
      const frame = page.frameLocator('#editing-body iframe');
      await frame.locator('#canvas').waitFor({ state: 'visible' });
      // A reload of the page or the editor would lose these markers.
      await page.evaluate(() => (window.acceptanceLoaded = true));
      await frame.locator('body').evaluate(() => (window.acceptanceLoaded = true));

      // An MCP edit appears in the browser without a reload.
      const box = { id: 'mcp_box', type: 'rectangle', x: 600, y: 80, width: 140, height: 70 };
      const edited = await mcp.call('edit_artifact',
        { name: 'board', action: 'patch', changes: [{ id: box.id, after: box }] });
      assert.equal(edited.isError, false, edited.text);
      await until(async () => (await frame.locator('[data-shape="mcp_box"]').count()) === 1);
      assert.equal(await page.evaluate(() => window.acceptanceLoaded), true);
      assert.equal(await frame.locator('body').evaluate(() => window.acceptanceLoaded), true);

      // A browser edit is visible in the next MCP read.
      await frame.locator('[data-tool="rectangle"]').click();
      const canvas = await frame.locator('#canvas').boundingBox();
      await page.mouse.move(canvas.x + 330, canvas.y + 120);
      await page.mouse.down();
      await page.mouse.move(canvas.x + 430, canvas.y + 180);
      await page.mouse.up();
      const drawn = await until(async () => {
        const content = await elements();
        return content.length === 2 && content.find((e) => e.id !== box.id);
      });
      const mcpRead = await mcp.call('read_artifact', { name: 'board' });
      assert.equal(mcpRead.isError, false, mcpRead.text);
      assert.ok(mcpRead.text.includes(`"id":"${drawn.id}"`), mcpRead.text);
      assert.ok(mcpRead.text.includes('"id":"mcp_box"'), mcpRead.text);

      // The origin id is a real local board here. A misdirected link would
      // still open, even after revocation, but bypass the attachment.
      await origin('ArtifactSharing', { id: boardId, operation: 'share', alias: 'guest' });
      async function tool(name, args) {
        const reply = await origin(name, args);
        assert.equal(reply.status, 'success', JSON.stringify(reply));
        return reply.result;
      }
      const open = file_path => tool('read', { file_path });
      await tool('artifact-create', {kind: 'document', title: 'Snapshots'});
      const doc = JSON.parse((await origin('ReadShared')).result).find(i => i.kind === 'document').id;
      for (const id of [boardId, 'guest']) {
        const root = `artifact://${id}`;
        const overview = await open(root);
        const link = label => overview.match(new RegExp(`${label}: (artifact://[^\\s]+)`))[1];
        const index = link('Elements');
        if (id === boardId) {
          for (const [label, part] of [['Discussions \\(\\d+\\)', 'discussions/'], ['Versions', 'versions/']]) {
            assert.equal(link(label), `${root}/${part}`);
            await open(link(label));
          }
        } else {
          assert.doesNotMatch(overview, /Discussions|Versions|\/(discussions|versions)\//);
          for (const part of ['discussions/', 'versions/']) {
            const denied = await origin('read', {file_path: root + '/' + part});
            assert.equal(denied.status, 'error');
            assert.match(denied.result, /Unsupported/);
          }
        }
        for (const [label, part] of Object.entries({Elements: 'elements/', Images: 'images/',
          Rendering: 'view.png', Library: 'library/', History: 'history'})) {
          assert.equal(link(label), `${root}/${part}`);
          if (label === 'Rendering') await tool('artifact-edit', {artifact: `artifact://${doc}`, action: 'image', source: link(label)});
          else await open(link(label));
        }
        const [first, second] = (await open(index)).match(/artifact:\/\/[^\s]+/g);
        assert.deepEqual([first, second], [index + box.id, index + drawn.id]);
        assert.equal((await tool('glob', {path: index, pattern: 'mcp_*'})).trim(), first);
        const hash = (await open(first)).match(/hash ([a-f0-9]{12})/)[1];
        assert.ok((await tool('grep', {path: index, pattern: 'rectangle'})).includes(first));
        if (id === 'guest') {
          const edit = {artifact: root, action: 'patch', changes: [{id: box.id, hash, set: {width: 99}}]};
          await tool('artifact-edit', edit);
          assert.match((await origin('artifact-edit', edit)).result, /stale/);
          const saved = await elements();
          assert.equal(saved.find(e => e.id === box.id).width, 99);
          assert.deepEqual(saved.find(e => e.id === drawn.id), drawn);
          const source = (await open(`artifact://${doc}/images/`)).match(/artifact:\/\/[^\s]+/)[0];
          const {contribution} = JSON.parse(await tool('artifact-edit', {artifact: root, action: 'image', source}));
          const embedded = (await open(link('Images'))).match(/artifact:\/\/[^\s]+/)[0];
          assert.ok(embedded.startsWith(link('Images')));
          await tool('artifact-edit', {artifact: root, action: 'revert', transaction: contribution});
          assert.match(await open(link('Images')), /No images/);
          const before = await open(`artifact://${doc}`);
          const refused = await origin('artifact-edit', {artifact: `artifact://${doc}`, action: 'image', source: embedded});
          assert.equal(refused.status, 'error');
          assert.match(refused.result, /No image/);
          assert.equal(await open(`artifact://${doc}`), before);
        }
      }

      // The same ref has different artwork on the two machines.
      const kit = async (home, name, backgroundColor) => {
        const dir = join(home, '.niwa', 'whiteboard-libraries');
        await mkdir(dir, {recursive: true});
        const path = join(dir, 'My library.excalidrawlib');
        await writeFile(path, JSON.stringify({type: 'excalidrawlib', version: 2, libraryItems: [
          {id: 'cube', name, elements: [{...box, id: 'template', backgroundColor, fillStyle: 'solid'}]},
        ]}));
        return path;
      };
      const file = await kit(directory, 'Origin cube', '#00ff00');
      const original = await readFile(file, 'utf8');
      await kit(callerDir, 'Caller cube', '#ff0000');
      const second = JSON.parse(await tool('artifact-create', {kind: 'whiteboard', title: 'Second'})).id;
      const other = await origin('ArtifactSharing', {id: second, operation: 'share'});
      await client('AttachArtifact', {link: shared.view, alias: 'library'});
      await client('AttachArtifact', {link: other.edit, alias: 'private'});
      assert.equal((await client('HtmlFile', {id: boardId, file: 'index.html', content: 'local namesake'})).text,
        'local namesake');
      const local = JSON.parse((await client('artifact-create', {kind: 'whiteboard', title: 'Local'})).result).id;
      const read = async file_path => {
        const reply = await client('read', {file_path});
        assert.equal(reply.status, 'success', reply.result);
        return reply.result;
      };
      assert.match(await read(`artifact://${local}/library/`), /Caller cube/);
      const link = (text, label) => text.match(new RegExp(`${label}: (artifact://[^\\s]+)`))[1];
      const png = async (file_path, alias, id) => {
        const reply = await client('read', {file_path});
        assert.equal(reply.status, 'success', reply.result);
        assert.ok(reply.image, reply.result);
        const direct = await origin('read', {file_path: file_path.replace(`://${alias}/`, `://${id}/`)});
        assert.ok(reply.image === direct.image, `wrong picture for ${file_path}`);
        return page.evaluate(async data => {
          const bitmap = await createImageBitmap(new Blob([Uint8Array.fromBase64(data)], {type: 'image/png'}));
          const {width, height} = bitmap;
          const ctx = new OffscreenCanvas(width, height).getContext('2d');
          ctx.drawImage(bitmap, 0, 0);
          const pixels = ctx.getImageData(0, 0, width, height).data;
          let green = 0;
          for (let i = 0; i < pixels.length; i += 4)
            if (pixels[i] === 0 && pixels[i + 1] === 255 && pixels[i + 2] === 0) green++;
          return {width, height, green};
        }, reply.image);
      };
      for (const [alias, id] of [['library', boardId], ['private', second]]) {
        const base = `artifact://${alias}`, before = await open(`artifact://${id}`);
        const overview = await read(base), catalog = link(overview, 'Library');
        assert.equal(catalog, base + '/library/');
        assert.equal(link(overview, 'Rendering'), base + '/view.png');
        const board = await png(link(overview, 'Rendering'), alias, id);
        assert.ok(board.width <= 2048 && board.height <= 2048 && !board.green);
        const listing = await read(catalog), name = link(listing, 'Library');
        assert.match(listing, /Origin cube/);
        assert.doesNotMatch(listing, /Caller cube/);
        assert.equal(name, catalog + 'My%20library');
        const named = await read(name), item = link(named, 'Preview');
        assert.equal(item, name + '/cube/view.png');
        assert.equal((await client('glob', {path: catalog, pattern: 'My*'})).result.trim(), name);
        assert.equal((await client('glob', {path: name, pattern: 'cub*'})).result.trim(), item);
        assert.equal((await client('grep', {path: name, pattern: 'Origin cube'})).result.trim(), name);
        const combined = await png(link(listing, 'Sheet'), alias, id);
        const sheet = await png(link(named, 'Sheet'), alias, id);
        const single = await png(item, alias, id);
        assert.ok(combined.width > sheet.width && sheet.width === 200 && sheet.height === 170);
        assert.ok(single.width <= 400 && single.height <= 400 && single.width !== sheet.width);
        assert.ok([combined, sheet, single].every(({green}) => green > 100));
        if (id === second) {
          await page.locator('#editing-close').click();
          await page.locator(`#editing-items [data-item-id="${id}"]`).click();
        }
        await frame.locator('#library-toggle').click();
        await frame.getByRole('button', {name: 'Insert Origin cube'}).waitFor();
        assert.equal(await frame.getByRole('button', {name: 'Insert Caller cube'}).count(), 0);
        assert.equal(await open(`artifact://${id}`), before);
      }
      const insert = (id, item = 'My library/cube') => client('artifact-edit', {artifact: `artifact://${id}`, action: 'insert', item, x: 0, y: 0});
      const beforeInsert = await open(`artifact://${second}`);
      const absent = `gone; Read artifact://${second}/library/ for current refs`;
      const noItem = await insert('private', `My library/${absent}`);
      assert.equal(noItem.status, 'error');
      assert.ok(noItem.result.includes(`No library item ${absent}; Read `), noItem.result);
      const recovery = noItem.result.match(/; Read (artifact:\/\/\S+) for current refs$/)[1];
      assert.equal(recovery, 'artifact://private/library/');
      assert.match(await read(recovery), /Origin cube/);
      assert.equal(await open(`artifact://${second}`), beforeInsert);
      assert.equal(await readFile(file, 'utf8'), original);
      assert.equal((await insert('library')).status, 'error');
      assert.equal((await insert('private')).status, 'success');
      const [copy] = JSON.parse((await origin('ReadShared', {id: second})).result).content;
      assert.notEqual(copy.id, 'template');
      assert.equal(copy.backgroundColor, '#00ff00');
      await frame.locator(`[data-shape="${copy.id}"]`).waitFor();
      assert.ok((await png('artifact://private/view.png', 'private', second)).green > 100);
      assert.equal(await readFile(file, 'utf8'), original);
      await rm(file);
      assert.doesNotMatch(await read('artifact://private/library/'), /Caller cube|Origin cube/);
      for (const suffix of ['', '/sheet.png', '/cube/view.png']) {
        const missing = await client('read', {file_path: 'artifact://private/library/My%20library' + suffix});
        assert.equal(missing.status, 'error');
        assert.match(missing.result, /No element library/);
      }
      const noLibrary = await insert('private');
      assert.equal(noLibrary.status, 'error');
      assert.match(noLibrary.result, /No element library My library/);
      assert.ok(!noLibrary.result.includes(second));
      assert.deepEqual(JSON.parse((await origin('ReadShared', {id: second})).result).content, [copy]);
      assert.ok((await png('artifact://private/view.png', 'private', second)).green > 100);
      await writeFile(file, original);

      // Revoking at the origin cuts the package off, saying why.
      await origin('ArtifactSharing', { id: boardId, operation: 'revoke' });
      for (const part of ['view.png', 'library/', 'library/sheet.png', 'library/My%20library/cube/view.png']) {
        const denied = await client('read', {file_path: `artifact://library/${part}`});
        assert.equal(denied.status, 'error');
        assert.match(denied.result, /revoked|unavailable/i);
        assert.ok(!denied.image);
      }
      assert.equal((await origin('read', {file_path: `artifact://guest/elements/${box.id}`})).status, 'error');
      const after = await mcp.call('read_artifact', { name: 'board' });
      assert.equal(after.isError, true, after.text);
      assert.match(after.text, /revoked this artifact link/);
      assert.equal((await elements()).length, 2);

      // Round-trip a document's generated image address. The same bytes
      // in authored alt text, even JSON-looking prose, are not a link slot.
      const localImage = (await open(`artifact://${doc}/images/`)).match(/artifact:\/\/[^\s]+/)[0];
      const alt = `{"src":"${localImage}"}`;
      await origin('ArtifactSharing', {id: doc, operation: 'share', alias: 'snap'});
      const remoteImage = localImage.replace(doc, 'snap');
      assert.equal((await tool('glob', {path: 'artifact://snap/images/', pattern: 'img-*'})).trim(), remoteImage);
      const source = (await open('artifact://snap/images/')).match(/artifact:\/\/[^\s]+/)[0];
      assert.equal(source, remoteImage);
      const image = {artifact: 'artifact://snap', action: 'image', source, alt};
      const added = await tool('artifact-edit', image);
      const line = JSON.parse(added).changed[0];
      const node = JSON.parse(line.slice(13));
      assert.equal(node.attrs.src, source);
      assert.equal(node.attrs.alt, alt);
      assert.ok((await open('artifact://snap')).includes(line));
      const block = `artifact://snap/elements/${node.attrs.id}`;
      assert.ok((await open(block)).includes(`"src": "${source}"`));
      assert.ok((await tool('grep', {path: 'artifact://snap/elements/', pattern: source})).includes(block));
      const patchImage = {artifact: 'artifact://snap', action: 'patch', changes: [{id: node.attrs.id,
        hash: line.slice(0, 12), set: {attrs: {...node.attrs, alt: 'Updated'}}}]};
      const updated = await tool('artifact-edit', patchImage);
      assert.ok(updated.includes(source));
      const refused = await origin('artifact-edit', patchImage);
      assert.equal(refused.status, 'error');
      assert.ok(refused.result.includes(source));
      assert.ok((await open(block.replace('snap', doc))).includes(`"src": "${localImage}"`));
      // A nested image link may fit in the preview or straddle its cutoff.
      for (const [id, pad] of [['list', ''], ['padded', 'x'.repeat(65)]]) {
        const after = {type: 'bulletList', content: [{type: 'listItem', content: [
          {type: 'paragraph', attrs: {id: `${id}head`}},
          {type: 'image', attrs: {id: `${id}pic`, src: source, alt: `chart${pad}`}},
          {type: 'paragraph', attrs: {id: `${id}tail`}, content: [{type: 'text', text: 'B'.repeat(2000)}]},
        ]}]};
        await tool('artifact-edit', {artifact: 'artifact://snap', action: 'patch', changes: [{id, after}]});
        const row = (await open('artifact://snap')).split('\n').find(s => s.includes(`"id":"${id}"`));
        const [, hash, json] = row.match(/([a-f0-9]{12}) (\{.*\})$/);
        const {abbreviated, preview} = JSON.parse(json);
        assert.equal(abbreviated, `Read artifact://snap/elements/${id}`);
        const exact = await open(abbreviated.slice(5));
        assert.ok(exact.includes(`hash ${hash}\n`));
        assert.ok(exact.includes(`"src": "${source}"`));
        assert.doesNotMatch(preview, /artifact:|data:/);
      }
      const missing = await origin('read', {file_path: 'artifact://snap/elements/missing'});
      assert.equal(missing.status, 'error');
      assert.match(missing.result, /Read artifact:\/\/snap /);
      const start = `See ${localImage} `;
      const prose = start + 'λ'.repeat(798 * 4 - start.length - 3) + 'TARGET';
      await tool('artifact-edit', {artifact: 'artifact://snap', action: 'patch', changes: [{id: 'long', after: {
        type: 'paragraph', content: [{type: 'text', text: prose}]}}]});
      const abbreviated = await open('artifact://snap');
      assert.ok(abbreviated.includes(start), 'the preview preserves authored addresses');
      const longBlock = abbreviated.match(/Read (artifact:\/\/[^" ]+\/elements\/long)/)[1];
      assert.equal(longBlock, 'artifact://snap/elements/long');
      const full = await open(longBlock);
      assert.ok(full.includes(localImage));
      assert.match(full, /TAR"\n.*"GET/);
      assert.equal((await tool('grep', {path: 'artifact://snap', pattern: 'TARGET'})).trim(), longBlock);
      const matches = await tool('grep', {path: 'artifact://snap/elements/', pattern: 'TARGET', output_mode: 'content'});
      const numbers = [...matches.matchAll(/elements\/long:(\d+):/g)].map(m => Number(m[1]));
      assert.equal(numbers.length, 2, matches);
      assert.equal(numbers[1], numbers[0] + 1);
      const chunk = await tool('read', {file_path: longBlock, offset: numbers[0], limit: 2});
      assert.match(chunk, /TAR"\n.*"GET/);
      const missingSource = await origin('artifact-edit', {...image, source: 'artifact://snap/images/missing'});
      assert.equal(missingSource.status, 'error');
      assert.match(missingSource.result, /No image missing/);
      const before = await open(`artifact://${doc}`);
      await origin('ArtifactSharing', {id: doc, operation: 'revoke'});
      assert.equal((await origin('artifact-edit', {...image, artifact: `artifact://${doc}`})).status, 'error');
      assert.equal(await open(`artifact://${doc}`), before);

      // An HTML artifact through its edit link: the primary file reads,
      // an edit lands at the origin, and a write after an origin-side
      // change is refused as stale with the current content.
      const html = '<!doctype html>\n<h1>Hello</h1>\n<input><button>Next</button><div style="height:2000px"></div>';
      await origin('HtmlFile', { id: 'landing', file: 'index.html', title: 'Landing', content: html });
      const shareSite = { id: 'landing', operation: 'share' };
      const site = await origin('ArtifactSharing', shareSite);
      assert.match(site.edit, /^http:\/\/127\.0\.0\.1:\d+\/#/);
      // Open the panel while the origin connects the new artifact room.
      await page.goto(`${links.full}?artifact=landing`);
      assert.match(execFileSync(process.execPath, [cli, 'attach', site.edit, '--name', 'site'],
        { env: consumer, encoding: 'utf8' }), /Attached site: Landing \(html, edit link\)/);
      // The CLI received the origin's welcome. Attach Emacs to that same live room.
      const alias = await origin('ArtifactSharing', { ...shareSite, alias: 'outside' });
      assert.ok(alias.edit === site.edit, 'Emacs attached to a different share');
      const listed = await mcp.call('list_artifacts', {});
      assert.match(listed.text, /^site: "Landing" html from 127\.0\.0\.1, edit link, origin reachable$/m, listed.text);
      const primary = await mcp.call('read_artifact', { name: 'site' });
      assert.equal(primary.isError, false, primary.text);
      assert.equal(primary.text, html);
      const files = await mcp.call('list_artifact_files', { name: 'site' });
      assert.equal(files.text, `index.html (${Buffer.byteLength(html)} bytes, primary)`);
      // The origin's browser has the page open in its panel, through the
      // link Project artifacts `o' opens.
      const panelFrame = page.frameLocator('#artifact-body iframe');
      const heading = () => panelFrame.locator('h1').textContent();
      await until(async () => (await heading()) === 'Hello');
      // Exercise the picker under the actual HTTP policy, not just a static fixture.
      assert.equal(await panelFrame.locator('body').evaluate(() => self.origin), 'null');
      // Replacing the bootstrap document must retain the network restriction.
      const blocked = await panelFrame.locator('body').evaluate(() => new Promise(resolve => {
        addEventListener('securitypolicyviolation', event => resolve(event.effectiveDirective), { once: true });
        fetch('/healthz', { mode: 'no-cors' }).catch(() => {});
        setTimeout(() => resolve('no policy violation'), 2000);
      }));
      assert.equal(blocked, 'connect-src');
      const popup = page.waitForEvent('popup');
      await page.locator('#artifact-tab').click();
      const tab = await popup;
      const tabFrame = tab.frameLocator('iframe');
      assert.equal(await tabFrame.locator('h1').innerText({ timeout: 5000 }), 'Hello');
      await tabFrame.locator('body').evaluate(() => scrollTo(0, 360));
      await page.locator('#artifact-discussion').click();
      await panelFrame.locator('h1').click({ position: { x: 12, y: 16 } });
      const target = page.locator('#artifact-side .ds-thread:not([hidden]) .ds-target');
      assert.match(await target.innerText({ timeout: 5000 }), /Hello/);
      const draft = page.locator('#artifact-side textarea');
      await draft.fill('Keep this discussion draft');
      await panelFrame.locator('body').evaluate(() => (window.beforeReload = true));
      const reloadButton = page.locator('#artifact-reload');
      assert.equal(await reloadButton.isHidden(), true);
      const fileEdit = await mcp.call('edit_artifact_file', { name: 'site', file: 'index.html',
        old_string: '<h1>Hello</h1>', new_string: '<h1>Hello, world</h1>' });
      assert.equal(fileEdit.isError, false, fileEdit.text);
      assert.match(fileEdit.text, /^Edited index\.html/);
      const htmlEdited = html.replace('Hello', 'Hello, world');
      assert.equal((await origin('HtmlFile', { id: 'landing', file: 'index.html' })).text, htmlEdited);
      // Selecting a discussion target and drafting on it blocks replacement.
      await reloadButton.waitFor({ state: 'visible', timeout: 5000 });
      await tabFrame.getByText('Hello, world').waitFor({ timeout: 5000 });
      assert.equal(await tabFrame.locator('body').evaluate(() => scrollY), 360);
      assert.equal(await draft.inputValue(), 'Keep this discussion draft');
      await draft.evaluate(input => {
        document.querySelector('#artifact-reload').click();
        input.value += ' after reload';
        input.dispatchEvent(new Event('input', { bubbles: true }));
      });
      await reloadButton.waitFor({ state: 'visible', timeout: 5000 });
      assert.equal(await draft.inputValue(), 'Keep this discussion draft after reload');
      await page.locator('#artifact-side-close').click();
      assert.equal(await heading(), 'Hello');
      assert.equal(await panelFrame.locator('body').evaluate(() => window.beforeReload), true);
      await reloadButton.click();
      await until(async () => (await heading()) === 'Hello, world');
      assert.equal(await reloadButton.isHidden(), true);
      const address = 'artifact://landing/files/index.html';
      assert.match((await origin('read', {file_path: address})).result, /Hello, world/);
      await origin('apply-patch', {patch: `*** Begin Patch\n*** Update File: ${address}\n@@\n-<h1>Hello, world</h1>\n+<h1>Authored</h1>\n*** End Patch`});
      assert.equal((await origin('HtmlFile', {id: 'landing', file: 'index.html'})).text,
        html.replace('Hello', 'Authored'));
      await until(async () => (await heading()) === 'Authored');
      const remote = 'artifact://outside/files/index.html';
      const patch = `*** Begin Patch\n*** Update File: ${remote}\n@@\n-<h1>Authored</h1>\n+<h1>Attached</h1>\n*** End Patch`;
      assert.match((await origin('read', { file_path: remote })).result, /Authored/);
      assert.equal((await origin('apply-patch', { patch })).status, 'success');
      assert.equal((await origin('HtmlFile', { id: 'landing', file: 'index.html' })).text,
        html.replace('Hello', 'Attached'));
      await until(async () => (await heading()) === 'Attached');
      // The origin's two patches superseded the MCP client's last read.
      assert.equal((await mcp.call('read_artifact', { name: 'site' })).text,
        html.replace('Hello', 'Attached'));
      const editHeading = async (before, after) => {
        const edit = await mcp.call('edit_artifact_file', { name: 'site', file: 'index.html',
          old_string: `<h1>${before}</h1>`, new_string: `<h1>${after}</h1>` });
        assert.equal(edit.isError, false, edit.text);
      };
      await panelFrame.locator('input').fill('unsaved');
      await panelFrame.locator('input').blur();
      await editHeading('Attached', 'Second edit');
      await reloadButton.waitFor({ state: 'visible', timeout: 5000 });
      assert.equal(await panelFrame.locator('input').inputValue(), 'unsaved');
      await reloadButton.click();
      await until(async () => (await heading()) === 'Second edit');
      const tabReload = tab.getByRole('button', { name: 'Updated · Reload' });
      await tabFrame.getByText('Second edit').selectText();
      await panelFrame.locator('input').focus();
      await editHeading('Second edit', 'Focus protected');
      await Promise.all([tabReload.waitFor({ timeout: 5000 }),
        reloadButton.waitFor({ state: 'visible', timeout: 5000 })]);
      assert.equal(await panelFrame.locator('input').evaluate(e => document.activeElement === e), true);
      assert.equal(await tabFrame.locator('body').evaluate(() => String(getSelection())), 'Second edit');
      await tabReload.click();
      await tabFrame.getByText('Focus protected').waitFor({ timeout: 5000 });
      await page.locator('#artifact-close').click();
      await tabFrame.getByRole('button').focus();
      await editHeading('Focus protected', 'Panel closed');
      await tabReload.waitFor({ timeout: 5000 });
      assert.equal(await tabFrame.getByRole('button').evaluate(e => document.activeElement === e), true);
      await tabReload.click();
      await tabFrame.getByText('Panel closed').waitFor({ timeout: 5000 });
      assert.equal(await tabFrame.locator('body').evaluate(() => self.origin), 'null');
      await tabFrame.locator('input').fill('tab draft');
      await editHeading('Panel closed', 'Tab edit');
      await tabReload.waitFor({ timeout: 5000 });
      assert.equal(await tabFrame.locator('input').inputValue(), 'tab draft');
      await tabReload.click();
      await tabFrame.getByText('Tab edit').waitFor({ timeout: 5000 });
      await tab.close();
      const changed = '<!doctype html>\n<h1>Changed at the origin</h1>\n';
      await origin('HtmlFile', { id: 'landing', file: 'index.html', content: changed });
      const stale = await mcp.call('write_artifact_file', { name: 'site', file: 'index.html',
        content: '<!doctype html>\n<h1>Overwritten</h1>\n' });
      assert.equal(stale.isError, true, stale.text);
      assert.equal(stale.text, 'index.html changed since it was read; redo the change on its current '
        + `content.\nCurrent content of index.html:\n${changed}`);
      assert.equal((await origin('HtmlFile', { id: 'landing', file: 'index.html' })).text, changed);
      await origin('ArtifactSharing', { id: 'landing', operation: 'revoke' });
      for (const result of [await origin('read', { file_path: remote }), await origin('apply-patch', { patch })]) {
        assert.equal(result.status, 'error');
        assert.ok(!JSON.stringify(result).includes(site.edit));
        assert.match(result.result, /revoked|unavailable/i);
      }
      assert.equal((await origin('HtmlFile', { id: 'landing', file: 'index.html' })).text, changed);
      assert.deepEqual(errors, []);
      await writeFile(join(directory, 'stop'), '');
      await until(() => host.exitCode !== null);
      const offline = await client('read', {file_path: 'artifact://private/library/My%20library/cube/view.png'});
      assert.equal(offline.status, 'error');
      assert.match(offline.result, /unavailable|offline/i);
      assert.ok(!offline.image);
    } catch (error) {
      throw new Error(`${error.stack}\n${errors.join('\n')}\n${logs.join('\n').slice(-10000)}`
        .replace(/https?:\/\/127\.0\.0\.1:\d+\/#[^\s]+/g, '[private link]'));
    } finally {
      mcp?.child.stdin.end();
      mcp?.child.kill();
      await browser?.close();
      for (const [child, home] of [[caller, callerDir], [host, directory]]) {
        if (!child || child.exitCode !== null) continue;
        await writeFile(join(home, 'stop'), '');
        await until(() => child.exitCode !== null, 10000).catch(() => child.kill());
      }
      relay?.kill();
      await rm(callerDir, { recursive: true, force: true });
      await rm(directory, { recursive: true, force: true });
    }
  },
);
