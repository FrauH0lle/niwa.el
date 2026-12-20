/* Real packaged relay, an isolated Emacs and independent browser profiles.
 * Run after bootstrap with node --test test/collaboration-host.browser.mjs.
 * NIWA_NARROW=1 keeps every profile, the task board and its popup at 375×629. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {createRequire} from 'node:module';
import {mkdtemp, readFile, readdir, rm} from 'node:fs/promises';
import {createServer} from 'node:net';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {easkElpa} from './browser-eask.mjs';

const root = resolve(import.meta.dirname, '..');
const narrow = process.env.NIWA_NARROW === '1';
const phone = {width: 375, height: 629};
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
  (require 'niwa-coordination)
  (require 'niwa-workspace-inbox)
  (require 'niwa-connector)
  (require 'niwa-tool-editing)
  (require 'niwa-tool-outbox)
  (require 'niwa-publication-test-support)
  (require 'niwa-board-copy)
  (setq niwa-collaboration-host-directory (expand-file-name "~/projects/"))
  (make-directory niwa-collaboration-host-directory t)
  (let* ((host (niwa-collaboration-host-start))
         (personal (niwa-collaboration-host-create "Personal"))
         (admin (niwa-collaboration-invitation-create :scope 'host :tier 'owner :label "Co-owner"))
         (guest (niwa-collaboration-invitation-create :scope 'host :tier 'full :label "Anna"))
         (direct (niwa-collaboration-invitation-create :scope 'workspace :tier 'owner
                   :root (plist-get personal :directory) :label "Peter")))
    (let* ((ws (plist-get personal :workspace))
           (task (niwa--chat-buffer "Test version" t ws (niwa-workspace-root ws)))
           (session (buffer-local-value 'niwa--session task))
           (dir (niwa-workspace-root ws))
           (remote (getenv "NIWA_FAKE_REMOTE"))
           (connection "recording-01")
           board)
      (niwa-session-artifacts-save session task nil t)
      (let ((id (niwa-session-session-id session)))
        (niwa-coordination-register-task ws id)
        ;; An already admitted assignment, without starting a model request.
        (niwa-coordination--with-store ws
          (lambda (store)
            (niwa-coordination--update-in-store ws store "review-version"
              (lambda (_) (list :id "review-version" :recipient-id id :status 'awaiting)))))
        (niwa-coordination-report session "Awaiting guidance" 'blocked "Which version?")
        (niwa-workspace-inbox-commit-settings ws connection '(:source ("publication")))
        (niwa-workspace-inbox-bind-owner-task ws connection "issue:1" id)
        (make-directory remote t)
        (niwa-pub-test--git remote "init" "-q" "--bare")
        (niwa-pub-test--git dir "init" "-q" "-b" "main")
        (niwa-pub-test--commit dir "hello.py" "VERSION = 0\\n" "seed")
        (niwa-pub-test--git dir "push" "-q" remote "main")
        (niwa-pub-test--git dir "checkout" "-q" "-b" "niwa/feature")
        (niwa-pub-test--commit dir "hello.py" "VERSION = 1\\n" "add version")
        (niwa-connector-start ws connection (niwa-connector-read-package (getenv "TEST_CONNECTOR"))
                              (make-hash-table :test #'equal))
        (while (not (niwa-workspace-outbox-adapter ws connection)) (accept-process-output nil 0.05))
        (dolist (title '("Discard version" "Add version"))
          (niwa-publication-stage ws connection id "issue:1" dir
            (list :branch "niwa/feature" :title title :body "Adds VERSION." :tests "Local test report")))
        (cl-labels ((trace (line) (with-temp-file "~/trace" (when (file-exists-p "~/trace") (insert-file-contents "~/trace") (goto-char (point-max))) (insert line "\n")))
                    (delivered-p ()
                      (equal id (plist-get (niwa-workspace-inbox-find-receipt ws connection "review-1") :recipient)))
                    ;; Stand in for the model: use the attached board's saved revision as VERSION.
                    (work (record)
                      (trace "worker")
                      (with-temp-file "~/bound" (insert "same task"))
                      (with-current-buffer task
                        (unless (member "design" (niwa-session-attached-artifacts session))
                          (error "Board missing from the original task"))
                        (niwa-tool-editing-view '("design")
                          (lambda (reply)
                            (with-current-buffer task
                              (let ((text (plist-get reply :text)))
                                (unless (and (string-search "rectangle" text) (string-match "revision [0-9]+" text))
                                  (error "Expected a saved rectangle"))
                                (let ((revision (match-string 0 text)))
                                  (with-temp-file "~/board-read" (insert text))
                                  (niwa-pub-test--commit dir "hello.py"
                                    (format "VERSION = %s\\n" (substring revision 9)) "review fix")
                                  (unless (zerop (process-file "python3" nil nil nil "-B" "-c"
                                                   "from hello import VERSION; assert VERSION == 2"))
                                    (error "Version test failed"))
                                  (niwa-tool-outbox--handle #'ignore
                                    (list :operation "pull_request"
                                          :thread (niwa-resource-inbox-address connection "threads" "pr:2")
                                          :update_of (plist-get record :id)
                                          :title "Review fix" :body (concat "Use board " revision)
                                          :tests "python3: VERSION == 2 passed"))
                                  (niwa-coordination-report session "Review fix staged" 'progress nil)))))))))
          (let (published ran)
            ;; Only a delivered review wakes the task; nothing starts the worker at publication.
            (advice-add 'niwa-pending-inputs-offer-root-event :override
              (lambda (woken &rest _)
                (when (and (eq woken session) published (not ran) (delivered-p))
                  (setq ran t)
                  (trace "delivered")
                  (work published))))
            (add-hook 'niwa-publication-published-functions
              (lambda (workspace record)
                (when (and (not (plist-get record :update-of))
                           (equal id (niwa-workspace-inbox-route workspace connection "pr:2")))
                  (setq published record)
                  (trace "published")
                  ;; The review names no bot: the PR thread already belongs to the task.
                  (run-at-time 0 nil
                    (lambda ()
                      (trace "review-comment")
                      (niwa-workspace-inbox-submit workspace connection
                        '(:thread-id "pr:2" :event-id "review-1"
                          :facts (:author "alice" :kind "review-comment" :surface "pr"
                                  :body "Please use the board's revision as VERSION."))
                        #'ignore)))))))))
      (niwa-shared-editing-call ws '(:action "create" :id "design" :kind "whiteboard"
                                       :title "Version plan" :actor "Anna" :opId "create")
                                (lambda (reply) (setq board reply)))
      (while (not board) (accept-process-output nil 0.05))
      (when (plist-get board :error) (error "Board failed: %S" board))
      ;; The task's first read, before any browser edit: this is the revision it must not stage from.
      (let (first)
        (with-current-buffer task
          (niwa-tool-editing-view '("design") (lambda (reply) (setq first reply))))
        (while (not first) (accept-process-output nil 0.05))
        (with-temp-file "~/board-first" (insert (or (plist-get first :text) (format "%S" first))))))
    (with-file-modes #o600
      (with-temp-file "~/links.json"
        (insert (json-serialize (list :owner (plist-get host :link-owner)
                                     :admin (cdr admin) :guest (cdr guest) :direct (cdr direct)))))))
  (while t (accept-process-output nil 0.05)))`;

test('host publication is live; unshare closes inherited access but preserves a direct grant',
     {timeout: 110000}, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'niwa-host-'));
  const probe = createServer();
  await new Promise(resolve => probe.listen(0, '127.0.0.1', resolve));
  const address = `127.0.0.1:${probe.address().port}`;
  await new Promise(resolve => probe.close(resolve));
  let relay, host, browser;
  const errors = [], pages = [];
  let logs = '';
  try {
    execFileSync('go', ['build', '-o', join(dir, 'relay'), '.'], {cwd: join(root, 'relay')});
    relay = spawn(join(dir, 'relay'), ['-addr', address, '-vapid-key-file', join(dir, 'vapid.pem')]);
    relay.stderr.on('data', data => { logs += data; });
    const elpa = easkElpa(root);
    const deps = (await readdir(elpa, {withFileTypes: true})).filter(d => d.isDirectory())
      .flatMap(d => ['-L', join(elpa, d.name)]);
    host = spawn('emacs', ['-Q', '--batch', '-L', root, '-L', join(root, 'test'), ...deps, '--eval', fixture], {
      cwd: dir, env: {HOME: dir, TMPDIR: dir, PATH: process.env.PATH, LANG: 'C.UTF-8', TEST_RELAY: `ws://${address}`,
        TEST_CONNECTOR: join(root, 'test/fixtures/publication-connector'),
        NIWA_TEST_PUBLISH_HELPER: join(root, 'connectors/github/connector'),
        NIWA_FAKE_LOG: join(dir, 'published'), NIWA_FAKE_REMOTE: join(dir, 'owner/repo.git')},
    });
    host.stderr.on('data', data => { logs += data; });
    let links;
    for (let n = 0; n < 400 && host.exitCode === null; ++n) {
      try { links = JSON.parse(await readFile(join(dir, 'links.json'), 'utf8')); break; }
      catch { await delay(50); }
    }
    assert.ok(links, 'Host did not start');
    browser = await chromium.launch();
    async function open(url, viewport) {
      const page = await browser.newPage({viewport});
      pages.push(page);
      page.setDefaultTimeout(10000);
      page.on('pageerror', err => errors.push(err.message));
      await page.goto(url);
      return page;
    }
    // On screen in the phone viewport: not clipped at an edge. Vertical fit only where asked, as pages scroll.
    const fits = async (locator, vertical = false) => {
      const box = await locator.boundingBox();
      return !!box && box.x >= 0 && box.y >= 0 && box.x + box.width <= phone.width &&
        (!vertical || box.y + box.height <= phone.height);
    };
    // No sideways scrolling.  Opening a workspace or task reloads the page, so a
    // navigation can still be landing; measure the document it lands on.
    const noSideScroll = async (page, width = null) => {
      for (let tries = 3; ; tries--) {
        try {
          return await page.evaluate(max => (max === null || innerWidth <= max) && document.documentElement.scrollWidth <= innerWidth, width);
        } catch (err) {
          if (!tries || !/context was destroyed/.test(err.message)) throw err;
          await page.waitForLoadState();
        }
      }
    };
    const owner = await open(links.owner, narrow ? phone : {width: 1440, height: 900});
    const admin = await open(links.admin, phone);
    const guest = await open(links.guest, phone);
    const direct = await open(links.direct, phone);
    await owner.locator('#host-new').waitFor();
    await admin.locator('#host-new').waitFor();
    await admin.locator('#host-account').getByRole('button', {name: 'Sign in to a model provider', exact: true}).first().waitFor();
    await admin.locator('#host-model-defaults').getByText('Models', {exact: true}).waitFor();
    assert.equal(await guest.locator('#host-model-defaults').textContent(), '');
    assert.ok(await noSideScroll(admin));
    // Opening the account panel only discloses it; no provider button is pressed (sign-in is simulated).
    const signIn = admin.locator('#host-account').getByRole('button', {name: 'Sign in to a model provider', exact: true}).first();
    await signIn.click();
    const panel = admin.locator('.host-account-panel');
    await panel.waitFor();
    // The usage reply replaces the panel; let the resulting resize and scroll frame run.
    await panel.getByRole('button', {name: 'Updating…'}).waitFor({state: 'hidden'});
    await admin.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))));
    assert.ok(await fits(panel, true), 'sign-in panel is clipped');
    await signIn.click();
    await panel.waitFor({state: 'detached'});
    await guest.locator('#host-empty').waitFor();
    // A phone folds a row's actions behind its "More actions" button.
    const rowAction = async (workspace, name) => {
      if (narrow) await owner.getByRole('button', {name: `More actions for ${workspace}`}).click();
      await owner.getByRole('button', {name, exact: true}).click();
    };
    const newChat = '#lobby-list [data-id="workspace-chat"]';
    await direct.locator(newChat).waitFor();
    await direct.getByText('Needs you: Which version?', {exact: true}).waitFor();
    const proposal = (page, title) => page.locator('#lobby-publications .lobby-row').filter({hasText: title});
    await proposal(direct, 'Add version').getByRole('button').click();
    await direct.getByText(/Approval needs the host owner link/).waitFor();
    assert.equal(await direct.locator('dialog[open]').getByText('Reject').count(), 0);
    await direct.keyboard.press('Escape');
    assert.equal(await guest.locator('#host-new').isVisible(), false);
    assert.equal(await guest.locator('#host-list li').count(), 0);
    await admin.locator('#host-new').click();
    await admin.locator('dialog[open] input').fill('Research');
    await admin.getByRole('button', {name: 'Create', exact: true}).click();
    await owner.getByRole('button', {name: 'Open Research'}).waitFor();
    await admin.getByRole('button', {name: 'Open Research'}).click();
    await admin.locator(newChat).waitFor();
    await admin.reload();
    await admin.locator(newChat).waitFor();
    await owner.locator('#invite-button').click();
    await owner.getByRole('button', {name: 'Revoke Co-owner'}).click();
    await owner.getByRole('button', {name: 'Revoke', exact: true}).click();
    await admin.getByText('Access ended', {exact: true}).first().waitFor();
    await owner.keyboard.press('Escape');
    await rowAction('Personal', 'Copy a board from Personal');
    await owner.locator('dialog[open] option').filter({hasText: 'Version plan'}).waitFor({state: 'attached'});
    await owner.getByText(/Everyone who can open Research/).waitFor();
    await owner.getByRole('button', {name: 'Copy board', exact: true}).click();
    await owner.locator('dialog[open]').waitFor({state: 'hidden'});
    await rowAction('Personal', 'Share Personal with host guests');
    await owner.getByRole('button', {name: 'Share', exact: true}).click();
    await guest.getByRole('button', {name: 'Open Personal'}).waitFor();
    assert.equal(await guest.locator('#host-list li').count(), 1);
    assert.ok(await noSideScroll(guest));
    await guest.getByRole('button', {name: 'Open Personal'}).click();
    await guest.locator('#lobby').waitFor();
    assert.equal(await guest.locator('#lobby-publications').textContent(), '');
    await rowAction('Personal', 'Unshare Personal');
    await owner.getByRole('button', {name: 'Unshare', exact: true}).click();
    await guest.getByText('Access ended', {exact: true}).first().waitFor();
    await direct.reload();
    await direct.locator(newChat).waitFor();
    const {taskBoard, originalId} = await editTaskBoard();
    await direct.goto(links.direct);
    await direct.getByText('Needs you: Which version?', {exact: true}).waitFor();
    await owner.getByRole('button', {name: 'Open Personal'}).click();
    await proposal(owner, 'Discard version').getByRole('button').click();
    await owner.getByRole('button', {name: 'Reject', exact: true}).click();
    await proposal(direct, 'Discard version').waitFor({state: 'detached'});
    await proposal(owner, 'Add version').getByRole('button').click();
    const review = owner.getByRole('dialog', {name: 'Draft pull request review'});
    if (narrow) {
      // The approval dialog fits the phone, and its actions scroll into view inside it.
      assert.ok(await fits(review, true), 'review dialog is clipped');
      for (const name of ['Reject', 'Approve and open draft PR']) {
        const action = review.getByRole('button', {name, exact: true});
        await action.scrollIntoViewIfNeeded();
        assert.ok(await fits(action, true), `${name} is not reachable`);
      }
      assert.ok(await noSideScroll(owner));
    }
    assert.match(await review.innerText(), /owner\/repo[\s\S]*Local test report[\s\S]*\+VERSION = 1/);
    await review.getByRole('button', {name: 'Approve and open draft PR'}).click();
    await review.waitFor({state: 'hidden'});
    const published = async () => (await readFile(join(dir, 'published'), 'utf8')).trim().split('\n').map(JSON.parse);
    await proposal(direct, 'Add version').filter({hasText: 'published'}).getByRole('button', {name: 'View details'}).click();
    await direct.getByText('https://github.com/owner/repo/pull/2', {exact: true}).waitFor();
    await proposal(owner, 'Review fix').getByRole('button').click();
    assert.match(await review.innerText(), /DRAFT pull request #2[\s\S]*Update notes \(not posted\)[\s\S]*\+VERSION = 2/);
    assert.match(await review.innerText(), /Use board revision 2/);
    assert.match(await review.innerText(), /VERSION == 2 passed/);
    // Revision 1 was read before the browser edit. The worker reread revision 2 (the drawn
    // rectangle) before staging, and the reviewed body names 2, never the stale 1.
    const first = await readFile(join(dir, 'board-first'), 'utf8');
    const reread = await readFile(join(dir, 'board-read'), 'utf8');
    assert.match(first, /revision 1\b/);
    assert.doesNotMatch(first, /rectangle/);
    assert.match(reread, /revision 2\b/);
    assert.ok(reread.includes(originalId));
    assert.doesNotMatch(await review.innerText(), /board revision 1\b/);
    assert.deepEqual((await published()).map(p => p.title), ['Add version']);
    await review.getByRole('button', {name: 'Approve and update draft PR'}).click();
    await proposal(owner, 'Review fix').filter({hasText: 'published'}).waitFor();
    const pushes = await published();
    assert.deepEqual(pushes.map(p => p.title), ['Add version', 'Review fix']);
    assert.equal(pushes[0].branch, pushes[1].branch);
    assert.equal(pushes[1].expected_remote_id, '2');
    assert.equal(pushes[1].expected_remote_head, pushes[0].head_sha);
    assert.notEqual(pushes[0].head_sha, pushes[1].head_sha);
    assert.equal(JSON.parse(await readFile(join(dir, 'owner/pulls.json'), 'utf8')).length, 1);
    assert.equal(await readFile(join(dir, 'bound'), 'utf8'), 'same task');
    // The review reached the task through the Inbox; only then did the worker run, once.
    assert.deepEqual((await readFile(join(dir, 'trace'), 'utf8')).trim().split('\n'),
                     ['published', 'review-comment', 'delivered', 'worker']);
    await direct.keyboard.press('Escape');
    await direct.getByText(/progress · Review fix staged/).waitFor();
    assert.equal(await direct.getByText(/Needs you:/).count(), 0);
    async function editTaskBoard() {
      if (!narrow) await direct.setViewportSize({width: 1280, height: 800});
      // Opening a task reloads the page; a crumb clicked before that dies with the old document.
      const loaded = direct.waitForEvent('load');
      await direct.getByRole('button', {name: /Open Task · Test version/}).click();
      await loaded;
      await direct.locator('#room-crumbs .crumb').click();
      await direct.getByRole('menuitem', {name: narrow ? 'Artifacts' : 'Project artifacts'}).click();
      const original = direct.locator('#store-list [data-store-id="design"]');
      await original.locator('.store-more').click();
      await original.getByRole('button', {name: 'Attach', exact: true}).click();
      await original.getByText(/in this session/).waitFor();
      const opened = direct.context().waitForEvent('page');
      await original.getByText('Open', {exact: true}).click();
      const taskBoard = await opened;
      pages.push(taskBoard);
      taskBoard.setDefaultTimeout(10000);
      taskBoard.on('pageerror', err => errors.push(err.message));
      // The popup keeps the phone viewport and does not scroll sideways.
      if (narrow) assert.ok(await noSideScroll(taskBoard, 375));
      return {taskBoard, originalId: await drawAndReload(taskBoard)};
    }
    async function drawAndReload(page) {
      const frame = page.frameLocator('#editing-body iframe');
      const shape = frame.locator('#scene [data-shape]');
      await frame.locator('[data-tool="rectangle"]').click();
      assert.equal(await shape.count(), 0);
      const {x, y, width, height} = await frame.locator('#canvas').boundingBox();
      await page.mouse.move(x + width / 2, y + height / 2);
      await page.mouse.down();
      await page.mouse.move(x + width / 2 + 100, y + height / 2 + 60);
      await page.mouse.up();
      const id = await shape.getAttribute('data-shape');
      await frame.locator('html[data-save-state=saved]').waitFor();
      await page.reload();
      assert.equal(await shape.getAttribute('data-shape'), id);
      return id;
    }
    await owner.locator('#room-back').click();
    await owner.getByRole('button', {name: 'Open Research'}).waitFor();
    await owner.reload();
    await owner.getByRole('button', {name: 'Open Research'}).click();
    await owner.locator(newChat).waitFor();
    await owner.locator('#lobby-tab-artifacts').click();
    await owner.locator('#lobby-store-list li', {hasText: 'Version plan'})
      .getByRole('button', {name: 'Open', exact: true}).click();
    assert.notEqual(await drawAndReload(owner), originalId);
    await taskBoard.reload();
    assert.equal(await taskBoard.frameLocator('#editing-body iframe').locator('#scene [data-shape]')
      .getAttribute('data-shape'), originalId);
    assert.deepEqual(errors, []);
  } catch (error) {
    const text = await Promise.all(pages.map(page => page.locator('body').innerText({timeout: 500}).catch(() => '')));
    throw new Error([error.stack, ...errors, ...text, logs.slice(-2500)].join('\n')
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
