// Run: node --test test/installed-browser.browser.mjs
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {once} from 'node:events';
import {existsSync} from 'node:fs';
import {cp, mkdir, mkdtemp, readdir, readFile, rm} from 'node:fs/promises';
import {homedir, tmpdir} from 'node:os';
import {basename, join, resolve} from 'node:path';
import test from 'node:test';
import {setTimeout as delay} from 'node:timers/promises';
import {chromium} from '../shared-editing/node_modules/playwright/index.mjs';
import {viewerOpener} from './browser-viewer.mjs';
import {easkElpa} from './browser-eask.mjs';

const root = resolve(import.meta.dirname, '..');

test('installed /browser serves chat and HTML without Node and stops listening', async t => {
  const home = await mkdtemp(join(tmpdir(), 'niwa-installed-'));
  const env = {HOME: home, XDG_RUNTIME_DIR: home, PATH: process.env.PATH, LANG: 'C.UTF-8'};
  const options = {cwd: home, env, timeout: 120000, encoding: 'utf8', stdio: 'pipe'};
  let daemon, browser, log = '';
  try {
    // Eask otherwise installs its own package-build from the archives on demand.
    const elpa = easkElpa('.');
    const cache = join(homedir(), elpa);
    const builders = (existsSync(cache) ? await readdir(cache) : [])
      .filter(name => /^package-build-\d/.test(name));
    assert.ok(builders.length, 'Run eask package once to cache package-build before offline acceptance');
    for (const name of builders) {
      await cp(join(cache, name), join(home, elpa, name), {recursive: true});
    }
    execFileSync('eask', ['package', home, '--quick', '--proxy', '127.0.0.1:1'], {...options, cwd: root});
    const archives = (await readdir(home)).filter(name => /^niwa-.*\.tar$/.test(name));
    assert.equal(archives.length, 1);
    await cp(join(root, elpa), join(home, '.emacs.d/elpa'), {
      recursive: true, filter: path => !/^niwa-\d/.test(basename(path)),
    });
    execFileSync('emacs', ['-Q', '--batch', '--eval', `(progn
      (require 'package)
      (setq package-archives nil native-comp-jit-compilation nil)
      (package-initialize)
      (package-install-file ${JSON.stringify(join(home, archives[0]))}))`], options);

    const bin = join(home, 'bin');
    await mkdir(bin);
    // Keep the host's storage utilities but not the driver's Node runtime.
    execFileSync('sh', ['-ec', `
      for tool in emacs git sh bash python3 base64 cat chmod cp dd find flock grep ln mkdir \
                  mktemp mv readlink rm rmdir sed sha256sum sleep sort stat tail tar tr; do
        path=$(command -v "$tool")
        ln -s "$path" "$tool"
      done
    `], {...options, cwd: bin});
    const name = basename(home);
    const socket = join(home, 'emacs', name);
    daemon = spawn('emacs', ['-Q', `--fg-daemon=${name}`], {
      cwd: home, env: {...env, PATH: bin},
    });
    daemon.stderr.on('data', data => { log += data; });
    await once(daemon, 'spawn');
    const deadline = Date.now() + 15000;
    while (!existsSync(socket)) {
      assert.equal(daemon.exitCode, null, 'daemon exited');
      assert.ok(Date.now() < deadline, 'daemon socket did not appear');
      await delay(50);
    }
    function evaluate(form) {
      return execFileSync('emacsclient', ['-s', socket, '-e', form], {...options, timeout: 20000}).trim();
    }
    // A normal niwa-install can load collaboration before the first slash command.
    // Set up only the transcript and its live view to exercise the autoload itself.
    const link = JSON.parse(evaluate(`(progn
      (setq native-comp-jit-compilation nil native-comp-enable-subr-trampolines nil)
      (package-initialize)
      (cl-assert (and (daemonp) (not (executable-find "node"))))
      (dolist (command '(niwa-install niwa-browser niwa-browser-stop))
        (cl-assert (autoloadp (symbol-function command))))
      (require 'niwa)
      (require 'niwa-view)
      (require 'niwa-skills-ui)
      (require 'niwa-chat)
      (setq installed-chat (get-buffer-create " *installed chat*"))
      (defun installed-command (command)
        (with-current-buffer (buffer-local-value 'niwa--view-buffer installed-chat)
          (niwa-view-composer-insert command)
          (with-current-buffer (niwa-view-composer-buffer)
            (niwa-view-send))))
      (with-current-buffer installed-chat
        (niwa-chat-prepare-transcript-buffer)
        (setq-local niwa--session (niwa-session-create "Installed" (niwa-workspace)))
        (niwa-session-set-root-buffer niwa--session installed-chat)
        (niwa-view--ensure installed-chat)
        (niwa-session-set-pending-input-paused niwa--session t))
      (cl-assert (autoloadp (symbol-function 'niwa-browser)))
      (let ((browse-url-browser-function (lambda (url &rest _) (setq installed-url url))))
        (installed-command "/browser"))
      (let ((source (symbol-file 'niwa-browser)))
        (cl-assert (and (file-in-directory-p source package-user-dir)
                        (string-suffix-p ".elc" source))))
      (require 'niwa-artifact-store)
      (let ((workspace (niwa-workspace installed-chat)))
        (niwa-artifact-store-create-meta workspace "weather" "index.html" 'html "Weather")
        (with-temp-file (niwa-artifact-store-file-path workspace "weather" "index.html")
          (insert "<!doctype html><h1>Forecast</h1>")))
      installed-url)`));
    assert.match(link, /^http:\/\/127\.0\.0\.1:\d+\/#/);
    const viewer = join(root, 'relay/viewer');
    const assets = execFileSync('git', ['ls-files', '.'], {cwd: viewer, encoding: 'utf8'});
    for (const asset of assets.trim().split('\n')) {
      const response = await fetch(new URL(asset, link));
      assert.equal(response.status, 200, asset);
      assert.ok(Buffer.from(await response.arrayBuffer()).equals(await readFile(join(viewer, asset))), asset);
    }
    browser = await chromium.launch({env});
    const open = viewerOpener(t, browser);
    const page = await open(link);
    await page.locator('#composer-input').fill('Installed chat');
    await page.locator('#send-button').click();
    await page.locator('#own-queue').getByText('Installed chat').waitFor();
    assert.match(evaluate(`(with-current-buffer installed-chat
      (plist-get (car (niwa-session-pending-inputs niwa--session 'follow-up)) :input))`), /Installed chat/);
    const artifact = await open(`${link}?artifact=weather`);
    await artifact.frameLocator('#artifact-body iframe').getByText('Forecast').waitFor();
    evaluate('(installed-command "/browser stop")');
    await assert.rejects(fetch(new URL('/', link)), error => error.cause?.code === 'ECONNREFUSED');
    assert.equal(evaluate('(emacs-pid)'), String(daemon.pid));
  } catch (error) {
    if (log) console.error(log);
    throw error;
  } finally {
    try {
      await browser?.close();
    } finally {
      try {
        if (daemon?.pid && daemon.exitCode === null && daemon.signalCode === null) {
          daemon.kill('SIGKILL');
          await once(daemon, 'exit');
        }
      } finally {
        await rm(home, {recursive: true, force: true});
      }
    }
  }
});
