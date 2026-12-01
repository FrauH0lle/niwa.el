/* Pending interactions stay reachable over the viewer's panels.
 *
 * The real room page and stylesheets load without their scripts; a panel
 * is opened and a request card placed the way the viewer places them. The
 * real header script marks an open panel for the dock's styles.
 *
 * Run: node --test test/collaboration-viewer-requests.browser.mjs
 * Requires `npm ci --prefix shared-editing` and Playwright Chromium.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdir, readFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {resolve} from 'node:path';

const root = resolve(import.meta.dirname, '..');
const require = createRequire(resolve(root, 'shared-editing/package.json'));
const {chromium} = require('playwright');

async function room(browser) {
  const page = await browser.newPage({viewport: {width: 1000, height: 700}});
  await page.route('http://viewer.test/**', async route => {
    const path = new URL(route.request().url()).pathname;
    if (!path.endsWith('.html') && !path.endsWith('.css')) {
      return route.fulfill({status: 204, body: ''});
    }
    const body = await readFile(resolve(root, 'relay/viewer', `.${path}`));
    return route.fulfill({body, contentType: path.endsWith('.css') ? 'text/css' : 'text/html'});
  });
  await page.goto('http://viewer.test/index.html');
  await page.evaluate(() => {
    document.getElementById('composer').hidden = false;
  });
  return page;
}

// Whether a pointer at the centre of SELECTOR lands on it.
function reachable(page, selector) {
  return page.evaluate(selector => {
    const node = document.querySelector(selector);
    const box = node.getBoundingClientRect();
    if (!box.width || !box.height) return false;
    const hit = document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2);
    return node.contains(hit);
  }, selector);
}

function ask(page) {
  return page.evaluate(() => {
    const card = document.createElement('section');
    card.className = 'request-card';
    card.id = 'card';
    card.innerHTML = '<span class="rhead">Needs your decision</span>'
      + '<div class="request-controls"><button class="btn">Allow once</button></div>';
    document.getElementById('requests').append(card);
  });
}

async function requestRenderer(page) {
  await page.addScriptTag({content: await readFile(
    resolve(root, 'relay/viewer/composer.js'), 'utf8')});
  await page.addScriptTag({content: await readFile(
    resolve(root, 'relay/viewer/viewer-requests.js'), 'utf8')});
  await page.addScriptTag({content: `(() => {
    const requests = document.getElementById('requests');
    const el = (tag, className = '', text = '') => {
      const node = document.createElement(tag);
      node.className = className; node.textContent = text; return node;
    };
    window.requestSent = [];
    window.requestState = {owner: false};
    const send = frame => window.requestSent.push(frame);
    window.requestView = window.niwaRequestView.create({requests, el, send, state: window.requestState});
  })();`});
}

test('an owner reviews the complete proposal before publishing on phone or desktop', async () => {
  const browser = await chromium.launch();
  try {
    for (const viewport of [{width: 375, height: 629}, {width: 1000, height: 800}]) {
      const page = await room(browser);
      await page.setViewportSize(viewport);
      for (const script of ['markdown.js', 'renderer.js']) {
        await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer', script), 'utf8')});
      }
      await requestRenderer(page);
      const disclosure = [
        'Open a pull request', 'Destination: agent:niwa/s/abc -> owner/project:main',
        'Fork: agent/project', 'Base tip: 123abc', 'Author: Owner <owner@example.org>',
        'Committer: Agent <agent@example.org>', 'Title: Fix footer links', '',
        'PR body:', '<draft> with literal markup', '', 'Inherited commits: 2',
        'Warning: GitHub workflow files change.', 'Excluded from publication:',
        'Staged: none', 'Unstaged: draft.txt', 'Untracked: notes.txt', '',
        'Complete PR diff:', '  +100 -1  .github/workflows/check.yml', '',
        'Complete PR diff:', 'diff --git a/.github/workflows/check.yml b/.github/workflows/check.yml',
        '--- a/.github/workflows/check.yml', '+++ b/.github/workflows/check.yml', '@@ -1 +1,100 @@',
        '-old job', ...Array.from({length: 99}, (_, n) => `+  job-${n}`), `+  ${'x'.repeat(160)}`,
      ].join('\n');
      await page.evaluate(body => {
        requestState.owner = true;
        requestView.render({t: 'ui-request', reqId: 7, proposal: true, optionsOwnerOnly: true,
          bodyKind: 'diff', body, allowFeedback: true,
          options: [{id: 0, label: 'Publish PR', role: 'allow'}, {id: 1, label: 'Deny', role: 'deny'}]});
      }, disclosure);
      const card = page.locator('[data-req-id="7"]');
      assert.match(await card.innerText(), /Propose: publish a pull request/);
      assert.match(await card.innerText(), /agent:niwa\/s\/abc -> owner\/project:main/);
      assert.equal(await card.getByRole('button', {name: 'Publish PR'}).count(), 0);
      await card.getByRole('button', {name: 'Review…', exact: true}).click();
      const sheet = page.getByRole('dialog', {name: 'Review proposal'});
      const scroll = sheet.locator('.request-sheet-body');
      assert.deepEqual(await scroll.locator('.diff .line').allTextContents(), disclosure.split('\n'));
      assert.ok(await scroll.evaluate(node => node.scrollHeight > node.clientHeight));
      assert.ok(await scroll.evaluate(node => node.scrollWidth <= node.clientWidth));
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
      const box = await sheet.boundingBox();
      assert.ok(box.x >= 0 && box.x + box.width <= viewport.width);
      assert.ok(box.y >= 0 && box.y + box.height <= viewport.height);
      await scroll.evaluate(node => { node.scrollTop = node.scrollHeight; });
      assert.ok(await reachable(page, '#request-sheet .request-primary'));
      await sheet.getByRole('button', {name: 'Publish PR'}).click();
      assert.deepEqual(await page.evaluate(() => requestSent), [{t: 'ui-response', reqId: 7, option: 0}]);
      const url = 'https://github.com/owner/project/pull/42';
      await page.evaluate(url => {
        requestView.remove(7);
        document.getElementById('transcript').append(niwaTranscriptRenderer.renderRecord({
          id: 'tool-propose', kind: 'tool', presentation: {name: 'Propose',
            header: 'Propose: Pull request published', format: 'markdown', body: `<${url}>`},
        }));
      }, url);
      await page.locator('#transcript summary').filter({hasText: 'Pull request published'}).click();
      assert.equal(await page.getByRole('link', {name: url}).getAttribute('href'), url);
      await page.close();
    }
  } finally { await browser.close(); }
});

// The real header, which marks a full-screen panel open for the dock.
async function header(page) {
  await page.addScriptTag({content: await readFile(
    resolve(root, 'relay/viewer/viewer-header.js'), 'utf8')});
  await page.evaluate(() => window.niwaHeader.create());
}

// A phone questionnaire is a one-line card whose Answer opens the sheet.
async function openAsk(page) {
  if (await page.evaluate(() => innerWidth <= 640)) {
    await page.getByRole('button', {name: 'Answer', exact: true}).click();
  }
}

// The questionnaire's box: its card on a desktop, its form in the phone sheet.
function askBox(page, reqId) {
  return page.evaluate(() => innerWidth <= 640).then(phone => phone
    ? page.locator('#request-sheet .questionnaire') : page.locator(`[data-req-id="${reqId}"]`));
}

test('a blocked phone proposal explains what is missing and offers only Deny and Feedback', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.setViewportSize({width: 375, height: 629});
    await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/renderer.js'), 'utf8')});
    await requestRenderer(page);
    await page.evaluate(() => {
      requestState.owner = true;
      requestView.render({t: 'ui-request', reqId: 7, proposal: true, optionsOwnerOnly: true,
        bodyKind: 'diff', body: 'The proposal diff exceeds the remote review limit; full review in Emacs required.',
        notice: 'The proposal diff exceeds the remote review limit; full review in Emacs required.',
        allowFeedback: true, options: [{id: 0, label: 'Deny', role: 'deny'}]});
    });
    const card = '[data-req-id="7"]';
    assert.match(await page.locator(card).innerText(), /diff exceeds the remote review limit; full review in Emacs required/);
    assert.deepEqual(await visibleButtons(page, card), ['Deny']);
    await page.locator(`${card} summary`).filter({hasText: 'Feedback'}).click();
    await page.getByRole('textbox', {name: 'Feedback'}).fill('Split this change.');
    await page.getByRole('button', {name: 'Send feedback', exact: true}).click();
    assert.deepEqual(await page.evaluate(() => requestSent),
      [{t: 'ui-response', reqId: 7, feedback: 'Split this change.'}]);
  } finally { await browser.close(); }
});

test('room composer starts at one line and grows and shrinks with its draft', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 800, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 800});
      const input = page.locator('#composer-input');
      const measure = () => input.evaluate(node => {
        const style = getComputedStyle(node);
        return {height: node.getBoundingClientRect().height, line: parseFloat(style.lineHeight),
          padding: parseFloat(style.paddingTop) + parseFloat(style.paddingBottom)};
      });
      const empty = await measure();
      const minimum = width <= 640 ? 44 : empty.line + empty.padding;
      assert.ok(empty.height <= minimum + 1,
        `${width}px: empty composer should start compact: ${JSON.stringify(empty)}`);
      await input.fill('> First line\nSecond line\nThird line');
      const multiline = await measure();
      assert.ok(multiline.height >= empty.line * 3 + empty.padding - 1);
      await input.fill('');
      assert.equal((await measure()).height, empty.height);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('plan cards render Markdown and expose full implementation instructions', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/markdown.js'), 'utf8')});
    await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/renderer.js'), 'utf8')});
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 1, bodyKind: 'markdown',
      body: '# Implementation plan\n\n## Instructions\n\nKeep **all checks** enabled.\n\n<script>unsafe()</script>', options: []}));
    assert.equal(await page.getByRole('heading', {name: 'Implementation plan', exact: true}).count(), 1);
    assert.equal(await page.locator('.request-card strong').innerText(), 'all checks');
    assert.equal(await page.locator('.request-card script').count(), 0);
  } finally { await browser.close(); }
});

test('only owners receive Worktree acceptance with a retained branch input', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 812});
      await requestRenderer(page);
      await page.evaluate(() => {
        window.planFrame = {reqId: 1, body: 'Worktree plan', optionsOwnerOnly: true,
          optionInput: {label: 'Worktree branch', value: 'plan/default'},
          options: [{id: 0, label: 'Implement plan'}], allowFeedback: true};
        requestView.render(planFrame);
      });
      assert.equal(await page.getByRole('button', {name: 'Implement plan', exact: true}).count(), 0);
      assert.equal(await page.getByRole('textbox', {name: 'Worktree branch', exact: true}).count(), 0);
      assert.equal(await page.getByText('Suggest a change', {exact: true}).count(), 1);
      await page.evaluate(() => { requestState.owner = true; requestView.render(planFrame); });
      const branch = page.getByRole('textbox', {name: 'Worktree branch', exact: true});
      assert.equal(await branch.inputValue(), 'plan/default');
      await branch.fill('plan/phone-choice');
      await page.evaluate(() => requestView.render({...planFrame, body: 'Updated settings'}));
      assert.equal(await branch.inputValue(), 'plan/phone-choice');
      assert.equal(await branch.evaluate(node => document.activeElement === node), true);
      await page.getByRole('button', {name: 'Implement plan', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
        {t: 'ui-response', reqId: 1, option: 0, value: 'plan/phone-choice'});
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('changed pending cards keep their original arrival order', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await requestRenderer(page);
    await page.evaluate(() => {
      requestView.render({reqId: 1, body: 'First', options: []});
      requestView.render({reqId: 2, body: 'Second', options: []});
      requestView.render({reqId: 1, body: 'First updated', options: []});
    });
    assert.deepEqual(await page.locator('.request-card').evaluateAll(
      cards => cards.map(card => card.dataset.reqId)), ['1', '2']);
  } finally { await browser.close(); }
});

test('changed pending cards preserve feedback text, disclosure and focused selection', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 1, body: 'Original', allowFeedback: true}));
    await page.getByText('Suggest a change', {exact: true}).click();
    const input = page.locator('.request-feedback');
    await input.fill('> keep this draft');
    await input.evaluate(node => node.setSelectionRange(2, 6));
    await page.evaluate(() => requestView.render({reqId: 1, body: 'Updated', allowFeedback: true}));
    assert.equal(await input.inputValue(), '> keep this draft');
    assert.equal(await input.isVisible(), true);
    assert.deepEqual(await input.evaluate(node => [document.activeElement === node,
      node.selectionStart, node.selectionEnd]), [true, 2, 6]);
    await page.locator('#composer-input').focus();
    await page.evaluate(() => requestView.render({reqId: 1, body: 'Updated again', allowFeedback: true}));
    assert.equal(await page.locator('#composer-input').evaluate(node => document.activeElement === node), true);
    assert.match(await page.getByRole('button', {name: 'Send feedback', exact: true}).getAttribute('title'),
      /Ctrl\+Enter|⌘\+Enter/);
    await input.focus();
    await input.press('Control+Enter');
    assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
      {t: 'ui-response', reqId: 1, feedback: '> keep this draft'});
  } finally { await browser.close(); }
});

test('pending patch notices precede the diff and update safely in place', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 812});
      await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/markdown.js'), 'utf8')});
      await page.addScriptTag({content: await readFile(
        resolve(root, 'relay/viewer/renderer.js'), 'utf8')});
      await requestRenderer(page);
      await page.evaluate(() => {
        requestView.render({reqId: 1, bodyKind: 'diff', body: '+selected change',
          notice: 'Current host selection. Warning: parent request is still active.', options: []});
        requestView.render({reqId: 2, body: 'Later request', options: []});
      });
      const notice = page.locator('[data-req-id="1"] .request-notice');
      assert.match(await notice.innerText(), /parent request is still active/);
      // A phone shows the diff's preview, a desktop the whole diff.
      assert.ok((await notice.boundingBox()).y < (await page.locator('[data-req-id="1"] .diff:visible').boundingBox()).y);
      await page.evaluate(() => requestView.render({reqId: 1, bodyKind: 'diff',
        body: '+selected change', notice: '<img src=x onerror="alert(1)"> Conflict: file changed.', options: []}));
      assert.match(await notice.innerText(), /<img src=x.*Conflict: file changed/);
      assert.equal(await notice.locator('img').count(), 0);
      assert.deepEqual(await page.locator('.request-card').evaluateAll(
        cards => cards.map(card => card.dataset.reqId)), ['1', '2']);
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('Ask focuses one question with inspectable samples and stable phone geometry', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 812});
      await requestRenderer(page);
      await page.evaluate(() => requestView.render({reqId: 3, allowCancel: true,
        questions: [
          {question: 'Which implementation?', options: [
            {label: 'Small', description: 'Ship the smallest useful implementation.',
             sample: 'short sample'},
            {label: 'Long', sample: 'long wrapped sample '.repeat(90)},
            {label: 'No sample'}]},
          {question: 'Which branch?', options: [{label: 'main'}]},
        ]}));
      await openAsk(page);
      assert.equal(await page.locator('.question-panel:not([inert])').count(), 1);
      assert.equal(await page.getByText('Ship the smallest useful implementation.').isVisible(), true);
      await page.waitForFunction(() => document.querySelector('.questionnaire').style.height);
      const box = await askBox(page, 3);
      const height = () => box.evaluate(node => node.getBoundingClientRect().height);
      const before = await height();
      await page.getByRole('button', {name: 'Long', exact: true}).focus();
      assert.match(await page.locator('.question-sample:visible').innerText(), /long wrapped/);
      assert.equal(await height(), before, 'inspecting a longer sample holds height');
      await page.getByRole('button', {name: 'No sample', exact: true}).focus();
      assert.match(await page.locator('.question-sample:visible').innerText(), /long wrapped/);
      await page.getByRole('button', {name: 'Small', exact: true}).click();
      assert.equal(await page.getByRole('button', {name: 'main', exact: true}).isVisible(), true);
      assert.equal(await height(), before, 'advancing to a short question holds height');
      await page.getByRole('textbox', {name: 'Custom answer 2'}).fill('topic/browser');
      await page.getByRole('textbox', {name: 'Custom answer 2'}).press('Control+Enter');
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), ['Small', 'topic/browser']);
      assert.equal(await height(), before, 'reviewing answers holds height');
      await page.getByRole('button', {name: 'Previous question', exact: true}).click();
      assert.equal(await page.getByRole('button', {name: 'main', exact: true}).isVisible(), true);
      assert.equal(await page.getByRole('button', {name: 'Next question', exact: true}).isDisabled(), true);
      assert.equal(await height(), before, 'reopening answers holds height');
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
        {t: 'ui-response', reqId: 3, answers: ['Small', 'topic/browser']});
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('Ask custom answers expand, preserve multiline drafts on refresh and use the sending shortcut', async () => {
  const browser = await chromium.launch();
  try {
    for (const viewport of [{width: 1440, height: 900}, {width: 375, height: 667}]) {
      const page = await room(browser);
      await page.setViewportSize(viewport);
      await requestRenderer(page);
      await page.evaluate(() => {
        document.documentElement.dataset.theme = 'light';
        window.askFrame = {reqId: 10, questions: [
          {question: 'What should we implement?', options: [{label: 'Suggested approach'}]},
          {question: 'How should we verify it?', options: [{label: 'Browser tests'}]},
        ]};
        requestView.render(askFrame);
      });
      await openAsk(page);
      const custom = page.getByRole('textbox', {name: 'Custom answer 1'});
      assert.equal(await custom.evaluate(node => node.tagName), 'TEXTAREA');
      if (viewport.width === 375) {
        assert.ok(await custom.evaluate(node => parseFloat(getComputedStyle(node).fontSize)) >= 16,
                  'a phone custom answer does not zoom on focus');
      }
      await custom.fill('Keep the existing API.');
      await custom.press('Enter');
      await custom.pressSequentially('Add regression coverage.');
      const text = 'Keep the existing API.\nAdd regression coverage.';
      assert.equal(await custom.inputValue(), text);
      assert.equal(await page.evaluate(() => requestSent.length), 0);
      const collapsed = (await custom.boundingBox()).height;
      const normalHeight = await page.locator('.questionnaire').evaluate(node => node.getBoundingClientRect().height);
      if (process.env.NIWA_CAPTURE_SCREENSHOTS) {
        await mkdir(process.env.NIWA_CAPTURE_SCREENSHOTS, {recursive: true});
        await page.screenshot({path: resolve(process.env.NIWA_CAPTURE_SCREENSHOTS,
          `ask-custom-collapsed-${viewport.width}x${viewport.height}-light.png`)});
      }
      const toggle = page.locator('.question-panel:not([inert]) .input-expand');
      await toggle.click();
      assert.equal(await toggle.getAttribute('aria-pressed'), 'true');
      assert.ok((await custom.boundingBox()).height > collapsed + 30);
      assert.ok((await custom.boundingBox()).height > viewport.height * .5);
      await custom.evaluate(node => node.setSelectionRange(3, 8));
      await page.evaluate(() => requestView.render({...askFrame, notice: 'The host updated this request.'}));
      assert.equal(await custom.inputValue(), text);
      assert.equal(await toggle.getAttribute('aria-pressed'), 'true');
      assert.deepEqual(await custom.evaluate(node => [document.activeElement === node,
        node.selectionStart, node.selectionEnd]), [true, 3, 8]);
      const box = await custom.boundingBox();
      const header = await page.locator('body > .topbar').boundingBox();
      assert.ok(box.y >= header.y + header.height, 'expanded answer stays below the header');
      const submit = await page.getByRole('button', {name: 'Submit answers', exact: true}).boundingBox();
      assert.ok(submit.y + submit.height <= viewport.height, 'Submit stays in the viewport');
      if (process.env.NIWA_CAPTURE_SCREENSHOTS) {
        await mkdir(process.env.NIWA_CAPTURE_SCREENSHOTS, {recursive: true});
        await page.screenshot({path: resolve(process.env.NIWA_CAPTURE_SCREENSHOTS,
          `ask-custom-expanded-${viewport.width}x${viewport.height}-light.png`)});
      }
      if (viewport.width < 640) {
        await page.evaluate(() => {
          Object.defineProperty(visualViewport, 'height', {configurable: true, value: 420});
          visualViewport.dispatchEvent(new Event('resize'));
        });
        const keyboardSubmit = await page.getByRole('button', {name: 'Submit answers', exact: true}).boundingBox();
        assert.ok(keyboardSubmit.y + keyboardSubmit.height <= 420, 'Submit stays above the keyboard');
        assert.ok((await custom.boundingBox()).y >= header.y + header.height, 'answer stays below the header with a keyboard');
        await page.evaluate(() => { delete visualViewport.height; visualViewport.dispatchEvent(new Event('resize')); });
      }
      await custom.press('Meta+Enter');
      assert.equal(await page.getByRole('textbox', {name: 'Custom answer 2'}).isVisible(), true);
      assert.equal(await page.locator('#request-10-answer-0 + .input-expand').getAttribute('aria-pressed'), 'false');
      assert.equal(await page.locator('.questionnaire').evaluate(node => node.getBoundingClientRect().height), normalHeight);
      assert.equal(await page.locator('#composer').isVisible(), true);
      assert.equal(await page.evaluate(() => requestSent.length), 0);
      const second = page.getByRole('textbox', {name: 'Custom answer 2'});
      await second.fill('Run browser tests.\nReview both sizes.');
      await second.press('Control+Enter');
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers),
        [text, 'Run browser tests.\nReview both sizes.']);
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('multi-select keeps choices and custom text together without advancing or resizing', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 812});
      await requestRenderer(page);
      await page.evaluate(() => requestView.render({reqId: 7, questions: [
        {question: 'Which checks?', multiSelect: true, answer: [], options: [
          {label: 'Desktop', sample: 'Desktop checks'},
          {label: 'Phone', sample: 'Phone checks '.repeat(30)}]},
        {question: 'When?', options: [{label: 'Before shipping'}]},
        {question: 'Anything unknown?', multiSelect: true, answer: [], options: [{label: 'Uncertain'}]},
      ]}));
      await openAsk(page);
      await page.waitForFunction(() => document.querySelector('.questionnaire').style.height);
      const box = await askBox(page, 7);
      const height = () => box.evaluate(node => node.getBoundingClientRect().height);
      const before = await height();
      const phone = page.getByRole('button', {name: 'Phone', exact: true});
      const desktop = page.getByRole('button', {name: 'Desktop', exact: true});
      await phone.click();
      assert.equal(await phone.isVisible(), true, 'multi choice stays on this question');
      assert.equal(await phone.getAttribute('aria-pressed'), 'true');
      await desktop.click();
      await phone.click();
      assert.equal(await phone.getAttribute('aria-pressed'), 'false');
      await phone.click();
      const custom = page.getByRole('textbox', {name: 'Custom answer 1'});
      await custom.fill('Keyboard');
      await custom.press('Enter');
      assert.equal(await desktop.isVisible(), true, 'multi custom stays on this question');
      assert.equal(await desktop.getAttribute('aria-pressed'), 'true');
      assert.equal(await phone.getAttribute('aria-pressed'), 'true');
      assert.equal(await height(), before);
      await page.getByRole('button', {name: 'Next question', exact: true}).click();
      assert.match(await page.locator('.question-summary-answer').first().innerText(), /Desktop, Phone, Keyboard/);
      await page.getByRole('button', {name: 'Before shipping', exact: true}).click();
      assert.equal(await height(), before);
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
        {t: 'ui-response', reqId: 7, answers: [['Desktop', 'Phone', 'Keyboard'], 'Before shipping', []]});
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('Ask host updates preserve dirty answers and focused drafts but refresh untouched answers', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 812});
      await requestRenderer(page);
      await page.evaluate(() => {
        window.askFrame = {reqId: 8, questions: [
          {question: 'Checks?', multiSelect: true, answer: [], options: [{label: 'A'}, {label: 'B'}]},
          {question: 'When?', answer: '', options: [{label: 'Now'}, {label: 'Later'}]},
        ]};
        requestView.render(askFrame);
      });
      await openAsk(page);
      await page.getByRole('button', {name: 'A', exact: true}).click();
      const custom = page.getByRole('textbox', {name: 'Custom answer 1'});
      await custom.fill('My local draft');
      await custom.evaluate(node => node.setSelectionRange(3, 8));
      await page.evaluate(() => requestView.render({...askFrame, questions: askFrame.questions.map(
        (q, i) => ({...q, answer: i === 0 ? ['B'] : 'Later'}))}));
      assert.equal(await custom.inputValue(), 'My local draft');
      assert.deepEqual(await custom.evaluate(node => [document.activeElement === node,
        node.selectionStart, node.selectionEnd]), [true, 3, 8]);
      assert.equal(await page.getByRole('button', {name: 'A', exact: true}).getAttribute('aria-pressed'), 'true');
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), [['A', 'My local draft'], 'Later']);
      await page.getByRole('button', {name: 'Next question', exact: true}).click();
      await page.getByRole('textbox', {name: 'Custom answer 2'}).fill('Not yet');
      await page.getByRole('textbox', {name: 'Custom answer 2'}).fill('');
      await page.evaluate(() => requestView.render({...askFrame, questions: askFrame.questions.map(
        (q, i) => ({...q, answer: i === 0 ? [] : 'Now'}))}));
      assert.equal(await page.getByRole('textbox', {name: 'Custom answer 2'}).isVisible(), true);
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), [['A', 'My local draft'], '']);
      await page.getByRole('button', {name: 'Previous question', exact: true}).click();
      await page.getByRole('button', {name: 'A', exact: true}).click();
      await custom.fill('');
      // The phone sheet is modal; the composer is reachable once it closes.
      if (width <= 640) await page.getByRole('button', {name: 'Answer later'}).click();
      await page.locator('#composer-input').fill('Independent composer draft');
      await page.evaluate(() => requestView.render({...askFrame, questions: askFrame.questions.map(
        (q, i) => ({...q, answer: i === 0 ? ['B'] : 'Later'}))}));
      assert.equal(await page.locator('#composer-input').evaluate(node => document.activeElement === node), true);
      assert.equal(await page.locator('#request-sheet').evaluate(node => node.open), false, 'an update opens no sheet');
      await openAsk(page);
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), [[], '']);
      await custom.fill('Old question draft');
      await page.evaluate(() => requestView.render({...askFrame, questions: askFrame.questions.map(
        q => ({...q, question: `New ${q.question}`}))}));
      assert.equal(await custom.inputValue(), '');
      await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), [[], '']);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('custom option commits survive further editing and whitespace stays unanswered', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 9, questions: [
      {question: 'Checks?', multiSelect: true, options: [{label: 'A'}]},
      {question: 'When?', options: [{label: 'Now'}]},
    ]}));
    const custom = page.getByRole('textbox', {name: 'Custom answer 1'});
    await custom.fill(' A ');
    await custom.press('Control+Enter');
    await page.getByRole('button', {name: 'Previous question', exact: true}).click();
    assert.equal(await custom.inputValue(), '');
    await custom.fill('Other');
    assert.equal(await page.getByRole('button', {name: 'A', exact: true}).getAttribute('aria-pressed'), 'true');
    await page.getByRole('button', {name: 'Next question', exact: true}).click();
    const single = page.getByRole('textbox', {name: 'Custom answer 2'});
    await single.fill('   ');
    await single.press('Control+Enter');
    assert.equal(await single.isVisible(), true, 'blank answer remains the unanswered question');
    await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
    assert.deepEqual(await page.evaluate(() => requestSent.at(-1).answers), [['A', 'Other'], '']);
    await single.fill('  Tomorrow  ');
    await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
    assert.equal(await page.evaluate(() => requestSent.at(-1).answers[1]), 'Tomorrow');
  } finally { await browser.close(); }
});

test('a long closed question keeps its answer visible on a phone', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.setViewportSize({width: 375, height: 812});
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 5, questions: [
      {question: 'A very long question '.repeat(20), options: [{label: 'Chosen answer'}]},
      {question: 'Second?', options: [{label: 'Next'}]},
    ]}));
    await openAsk(page);
    await page.getByRole('button', {name: 'Chosen answer', exact: true}).click();
    // The sheet pages one question at a time; the review page summarises.
    await page.getByRole('button', {name: 'Next', exact: true}).click();
    assert.equal(await page.locator('#request-sheet-title').innerText(), 'Review answers');
    const answer = page.locator('.question-summary-answer').first();
    assert.equal(await answer.isVisible(), true);
    assert.match(await answer.innerText(), /Chosen answer/);
    assert.ok((await answer.boundingBox()).width >= 100);
  } finally { await browser.close(); }
});

// What a person sees of a card's buttons: visible labels in reading order.
function visibleButtons(page, selector) {
  return page.locator(`${selector} button:visible`).evaluateAll(buttons => buttons
    .map(button => ({box: button.getBoundingClientRect(), label: button.textContent.trim()}))
    .sort((a, b) => Math.round(a.box.top - b.box.top) || a.box.left - b.box.left)
    .map(({label}) => label));
}

test('a phone decision shows the allow and deny answers by role and folds the rest', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 629});
      await requestRenderer(page);
      // Roles, not positions: the refusal comes first and the allow third.
      await page.evaluate(() => requestView.render({reqId: 1, allowFeedback: true,
        body: 'Permission Request\nRequested by /root/worker\n\nTool: Bash\nCommand: git push\n'
          + 'Justification: publish\n\nApproval required: network authority is missing.\nmore prose',
        options: [{id: 0, label: 'Deny', role: 'deny'},
          {id: 1, label: 'Allow for this session', role: 'allow-wider'},
          {id: 2, label: 'Allow once', role: 'allow'}, {id: 3, label: 'Ask later'}]}));
      const card = '[data-req-id="1"]';
      if (width <= 640) {
        assert.deepEqual(await visibleButtons(page, card), ['Allow once', 'Deny', 'More']);
        assert.equal(await page.getByText('Command: git push').isVisible(), true, 'the command stays visible');
        assert.equal(await page.getByText('Suggest a change', {exact: true}).isVisible(), false);
        for (const name of ['Allow once', 'Deny', 'More']) {
          const box = await page.getByRole('button', {name, exact: true}).boundingBox();
          assert.ok(box.height >= 44, `${name} is a 44px target: ${box.height}`);
        }
        await page.getByRole('button', {name: 'More', exact: true}).click();
        assert.deepEqual(await visibleButtons(page, card),
          ['Allow once', 'Deny', 'Less', 'Allow for this session', 'Ask later']);
        assert.equal(await page.getByText('Suggest a change', {exact: true}).isVisible(), true);
        // An update keeps More open.
        await page.evaluate(() => requestView.render({reqId: 1, allowFeedback: true, body: 'Updated',
          options: [{id: 0, label: 'Deny', role: 'deny'}, {id: 1, label: 'Allow once', role: 'allow'},
            {id: 2, label: 'Ask later'}]}));
        assert.deepEqual(await visibleButtons(page, card), ['Allow once', 'Deny', 'Less', 'Ask later']);
      } else {
        assert.deepEqual(await visibleButtons(page, card),
          ['Deny', 'Allow for this session', 'Allow once', 'Ask later']);
      }
      await page.getByRole('button', {name: 'Allow once', exact: true}).click();
      assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
        {t: 'ui-response', reqId: 1, option: width <= 640 ? 1 : 2});
      // Without both roles every answer stays on the card.
      await page.evaluate(() => requestView.render({reqId: 2, body: 'Old host',
        options: [{id: 0, label: 'Approve'}, {id: 1, label: 'Maybe'}, {id: 2, label: 'Deny'}]}));
      await page.evaluate(() => requestView.remove(1));
      assert.deepEqual(await visibleButtons(page, '[data-req-id="2"]'), ['Approve', 'Maybe', 'Deny']);
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('several phone decisions page one at a time', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 629});
      await requestRenderer(page);
      await page.evaluate(() => {
        requestView.render({reqId: 1, body: 'First', options: []});
        requestView.render({reqId: 2, body: 'Second', options: []});
      });
      const shown = () => page.locator('.request-card:visible').evaluateAll(
        cards => cards.map(card => card.dataset.reqId));
      if (width > 640) {
        assert.deepEqual(await shown(), ['1', '2']);
        assert.equal(await page.locator('.request-pager:visible').count(), 0);
        await page.close();
        continue;
      }
      assert.deepEqual(await shown(), ['1']);
      assert.equal(await page.locator('.request-pager-label:visible').innerText(), '1 of 2');
      await page.getByRole('button', {name: 'Next decision'}).click();
      assert.deepEqual(await shown(), ['2']);
      assert.equal(await page.locator('.request-pager-label:visible').innerText(), '2 of 2');
      // An arrival does not move the page; settling it moves to what remains.
      await page.evaluate(() => requestView.render({reqId: 3, body: 'Third', options: []}));
      assert.deepEqual(await shown(), ['2']);
      await page.evaluate(() => requestView.remove(2));
      assert.deepEqual(await shown(), ['1']);
      await page.evaluate(() => requestView.remove(3));
      assert.equal(await page.locator('.request-pager:visible').count(), 0, 'a lone decision has no pager');
      await page.close();
    }
  } finally { await browser.close(); }
});

test('a phone diff previews its first hunk and Review pins the answers under the full diff', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.setViewportSize({width: 375, height: 629});
    await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/markdown.js'), 'utf8')});
    await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/renderer.js'), 'utf8')});
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 4, bodyKind: 'diff', allowFeedback: true,
      notice: 'Current host selection.',
      body: 'UPDATE relay/viewer/viewer.css\n@@ -1,2 +1,3 @@\n a\n-b\n+c\n+d\n@@ -9 +10 @@\n-late\n+later\n\nADD two.txt\n+new',
      options: [{id: 0, label: 'Apply 3 changes in 2 files', role: 'allow'}, {id: 1, label: 'Reject patch', role: 'deny'}]}));
    const card = '[data-req-id="4"]';
    assert.equal(await page.locator(`${card} .request-diff-path`).innerText(), 'relay/viewer/viewer.css and 1 more');
    assert.equal(await page.locator(`${card} .request-diff-size`).innerText(), '+4 −2');
    const preview = await page.locator(`${card} .request-diff-summary .diff`).innerText();
    assert.match(preview, /@@ -1,2 \+1,3 @@/);
    assert.doesNotMatch(preview, /later/, 'only the first hunk is previewed');
    assert.deepEqual(await visibleButtons(page, card), ['Apply 3 changes in 2 files', 'Reject patch', 'Review…']);
    await page.locator('#composer-input').fill('composer draft');
    await page.getByRole('button', {name: 'Review…', exact: true}).click();
    const sheet = page.locator('#request-sheet');
    assert.equal(await sheet.evaluate(node => node.open), true);
    assert.match(await sheet.locator('.request-sheet-body .diff').innerText(), /later[\s\S]*ADD two.txt/);
    assert.equal(await sheet.getByText('Current host selection.').isVisible(), true);
    await sheet.getByText('Suggest a change', {exact: true}).click();
    await sheet.locator('.request-feedback').fill('keep b');
    // A host update while reviewing keeps the sheet, its draft and its answers.
    await page.evaluate(() => requestView.render({reqId: 4, bodyKind: 'diff', allowFeedback: true,
      notice: 'Updated selection.', body: 'UPDATE one.txt\n@@ -1 +1 @@\n-b\n+c',
      options: [{id: 0, label: 'Apply 1 change in 1 file', role: 'allow'}, {id: 1, label: 'Reject patch', role: 'deny'}]}));
    assert.equal(await sheet.evaluate(node => node.open), true);
    assert.equal(await sheet.locator('.request-feedback').inputValue(), 'keep b');
    assert.deepEqual(await visibleButtons(page, '#request-sheet .request-sheet-foot'),
      ['Apply 1 change in 1 file', 'Reject patch']);
    const footer = await sheet.locator('.request-sheet-foot').boundingBox();
    assert.ok(footer.y + footer.height <= 629, 'the answers stay on screen');
    await sheet.getByRole('button', {name: 'Reject patch', exact: true}).click();
    assert.deepEqual(await page.evaluate(() => requestSent.at(-1)), {t: 'ui-response', reqId: 4, option: 1});
    await page.evaluate(() => requestView.remove(4));
    assert.equal(await sheet.evaluate(node => node.open), false, 'a settled decision closes its sheet');
    assert.equal(await page.locator('#composer-input').inputValue(), 'composer draft');
  } finally { await browser.close(); }
});

test('a phone questionnaire opens its sheet on request and keeps the draft when closed', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.setViewportSize({width: 375, height: 629});
    await requestRenderer(page);
    await page.evaluate(() => requestView.render({reqId: 6, allowCancel: true, body: 'Ask · 2 questions',
      questions: [{question: 'Which layout?', options: [{label: 'Single bar'}, {label: 'Two rows'}]},
        {question: 'When?', options: [{label: 'Now'}]}]}));
    const sheet = page.locator('#request-sheet');
    assert.equal(await sheet.evaluate(node => node.open), false, 'no popup on arrival');
    const card = await page.locator('[data-req-id="6"]').boundingBox();
    assert.ok(card.height < 120, `the card is one line: ${card.height}`);
    await page.getByRole('button', {name: 'Answer', exact: true}).click();
    assert.equal(await page.locator('#request-sheet-title').innerText(), 'Question 1 of 2');
    assert.equal(await page.getByText('When?', {exact: true}).isVisible(), false, 'one question per page');
    await page.getByRole('button', {name: 'Two rows', exact: true}).click();
    assert.equal(await page.locator('#request-sheet-title').innerText(), 'Question 2 of 2');
    await page.getByRole('button', {name: 'Answer later'}).click();
    assert.equal(await sheet.evaluate(node => node.open), false);
    await page.getByRole('button', {name: 'Answer', exact: true}).click();
    assert.equal(await page.locator('#request-sheet-title').innerText(), 'Question 2 of 2');
    await page.getByRole('button', {name: 'Now', exact: true}).click();
    await page.getByRole('button', {name: 'Submit answers', exact: true}).click();
    assert.deepEqual(await page.evaluate(() => requestSent.at(-1)),
      {t: 'ui-response', reqId: 6, answers: ['Two rows', 'Now']});
    await page.getByRole('button', {name: 'Dismiss', exact: true}).click();
    assert.deepEqual(await page.evaluate(() => requestSent.at(-1)), {t: 'ui-response', reqId: 6, cancel: true});
  } finally { await browser.close(); }
});

test('an open sheet names a pending decision and closes to reveal it', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [375, 1200]) {
      const page = await room(browser);
      await page.setViewportSize({width, height: 629});
      await requestRenderer(page);
      const settings = page.locator('#settings');
      await settings.evaluate(node => node.showModal());
      assert.equal(await page.locator('.request-banner').count(), 0, 'nothing pending, no banner');
      await page.evaluate(() => requestView.render({reqId: 1, body: 'Run tests?',
        options: [{id: 0, label: 'Allow once', role: 'allow'}, {id: 1, label: 'Deny', role: 'deny'}]}));
      const banner = page.locator('#settings .request-banner');
      assert.equal(await banner.innerText(), 'A decision is waiting · Show');
      assert.equal(await reachable(page, '#settings .request-banner'), true);
      await page.evaluate(() => requestView.render({reqId: 2, body: 'Second', options: []}));
      assert.equal(await banner.innerText(), '2 decisions are waiting · Show');
      await banner.click();
      assert.equal(await settings.evaluate(node => node.open), false);
      assert.equal(await page.evaluate(() => document.activeElement.textContent), 'Allow once');
      // Reopening finds it again; settling everything removes it.
      await settings.evaluate(node => node.showModal());
      assert.equal(await banner.count(), 1);
      await page.evaluate(() => { requestView.remove(1); requestView.remove(2); });
      assert.equal(await page.locator('.request-banner').count(), 0);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('a pending interaction rises above every open panel', async () => {
  const browser = await chromium.launch();
  try {
    for (const panel of ['editing-panel', 'artifact-panel', 'agent-panel']) {
      const page = await room(browser);
      await header(page);
      assert.equal(await reachable(page, '#composer'), true, 'the room shows its composer');
      await page.evaluate(id => { document.getElementById(id).hidden = false; }, panel);
      // Without a decision pending the panel takes every pointer.
      assert.equal(await page.evaluate(() => {
        const hit = document.elementFromPoint(500, 690);
        return Boolean(hit.closest('.viewer-panel'));
      }), true, `${panel} takes the dock's strip`);
      await ask(page);
      assert.equal(await reachable(page, '#card button'), true, `card over ${panel}`);
      // The rest of the dock stays under the panel.
      assert.equal(await reachable(page, '#composer'), false, `composer under ${panel}`);
      // A sheet the panel opens, such as deleting its item, shows over it.
      await page.evaluate(() => document.getElementById('delete-shared').showModal());
      assert.equal(await reachable(page, '#delete-shared button[value="delete"]'), true,
                   `delete sheet over ${panel}`);
      await page.evaluate(() => document.getElementById('delete-shared').close());
      await page.evaluate(id => { document.getElementById(id).hidden = true; }, panel);
      assert.equal(await reachable(page, '#composer'), true, 'the room returns');
      assert.equal(await reachable(page, '#card button'), true, 'card in the room');
      await page.close();
    }
  } finally {
    await browser.close();
  }
});

// The room's sidebar and conversation with a turn holding a paragraph, a
// long code line and a table.
async function wideRoom(browser, width) {
  const page = await room(browser);
  await page.setViewportSize({width, height: 1300});
  await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/markdown.js'), 'utf8')});
  await page.addScriptTag({content: await readFile(resolve(root, 'relay/viewer/renderer.js'), 'utf8')});
  await page.evaluate(() => {
    const box = document.getElementById('session-box');
    box.hidden = false;
    box.open = true;
    const turn = document.createElement('article');
    turn.className = 'turn ai';
    const rail = document.createElement('div');
    rail.className = 'rail';
    const content = document.createElement('div');
    content.className = 'content';
    content.append(window.niwaTranscriptRenderer.renderMarkdown([
      'A paragraph keeps its reading measure. '.repeat(12), '',
      '```', 'GET /api/v1/indicators?region=TZ-07&from=2019-01 '.repeat(8), '```', '',
      '| Block | Before | After |', '| --- | --- | --- |', '| Request context | release_id, region | region |',
    ].join('\n')));
    turn.append(rail, content);
    document.getElementById('transcript').replaceChildren(turn);
  });
  await header(page);
  return page;
}
const box = (page, selector) => page.locator(selector).evaluate(node => {
  const {left, right, width} = node.getBoundingClientRect();
  return {left: Math.round(left), right: Math.round(right), width: Math.round(width)};
});

test('a wide room keeps its sidebar at the edge and gives blocks the column', async () => {
  const browser = await chromium.launch();
  try {
    for (const width of [2560, 1400]) {
      const page = await wideRoom(browser, width);
      const side = await box(page, '#session-box');
      const ledger = await box(page, '#transcript');
      assert.equal(side.right, width, `sidebar at the right edge at ${width}`);
      assert.equal(side.width, width >= 1600 ? 360 : 304);
      assert.ok(ledger.right <= side.left, 'the conversation stays left of the sidebar');
      assert.equal(ledger.width, Math.min(1148, side.left - 64), `column width at ${width}`);
      const paragraph = await box(page, '.prose p');
      const code = await box(page, '.codeblock');
      assert.ok(paragraph.width < 720, 'prose keeps its measure');
      assert.equal(code.width, ledger.width - 48 - 44, 'code takes the column beside the rail');
      assert.equal((await box(page, '.tablewrap')).width, code.width);
      assert.equal((await box(page, '#composer')).width, ledger.width - 48);
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
      await page.close();
    }
  } finally { await browser.close(); }
});

test('a docked item leaves the chat, its decisions and a room drawer reachable', async () => {
  const browser = await chromium.launch();
  try {
    const page = await wideRoom(browser, 2560);
    await page.evaluate(() => {
      document.getElementById('room-button').hidden = false;
      const panel = document.getElementById('editing-panel');
      panel.hidden = false;
      panel.classList.add('docked');
      // The room hands In this room to the header's button while docked.
      document.getElementById('session-box').open = false;
    });
    const panel = await box(page, '#editing-panel');
    assert.deepEqual([panel.left, panel.right], [860, 2560]);
    assert.ok((await box(page, '#composer')).right <= 860, 'the chat stays beside the item');
    assert.equal(await reachable(page, '#composer'), true);
    await ask(page);
    assert.equal(await reachable(page, '#card button'), true);
    assert.equal(await page.locator('#session-box').isVisible(), false);
    assert.equal(await reachable(page, '#room-button'), true);
    assert.equal(await page.locator('#editing-panel .wordmark').isVisible(), false);
    await page.evaluate(() => { document.getElementById('session-box').open = true; });
    const drawer = await box(page, '#session-box');
    assert.deepEqual([drawer.left, drawer.right], [2200, 2560]);
    assert.equal(await reachable(page, '#session-box > summary'), true, 'the drawer is over the item');
    await page.evaluate(() => document.getElementById('editing-panel').classList.remove('docked'));
    assert.equal(await reachable(page, '#composer'), false, 'undocked, the panel is full screen again');
    assert.equal(await reachable(page, '#card button'), true, 'its decisions stay above it');
  } finally { await browser.close(); }
});

test('store refresh keeps the open artifact menu actionable', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.addScriptTag({content: await readFile(
      resolve(root, 'relay/viewer/viewer-nav.js'), 'utf8')});
    await page.addScriptTag({content: await readFile(
      resolve(root, 'relay/viewer/viewer-store.js'), 'utf8')});
    await page.evaluate(() => {
      window.storeSent = [];
      window.storeRows = {artifacts: [{id: 'page', title: 'Page', kind: 'html',
        artifact: 'page/index.html', versions: 1, modified: 1, attached: true}]};
      window.niwaTranscriptRenderer = {formatBytes: bytes => `${bytes} B`};
      window.storeView = window.niwaStoreView.create({
        href: destination => '#room.secret?artifact=' + encodeURIComponent(destination.artifact.id),
        send: frame => window.storeSent.push(frame),
        el: (tag, className, text) => {
          const node = document.createElement(tag);
          node.className = className || '';
          node.textContent = text || '';
          return node;
        },
        list: document.getElementById('store-list'),
        empty: document.getElementById('store-empty'),
        state: {writable: true}, room: true, open() {}, notice() {},
      });
      window.storeView.show(window.storeRows);
      document.getElementById('store-sheet').showModal();
      // Reproduce a refresh in the gap before the browser's toggle task.
      document.querySelector('.store-menu').showPopover();
      window.storeView.show(window.storeRows);
    });
    await page.locator('.store-menu:popover-open').getByRole('button', {name: 'Conversation', exact: true}).click();
    assert.equal(await page.evaluate(() => window.storeSent.at(-1).action), 'conversation');
  } finally {
    await browser.close();
  }
});

test('phone text fields are at least 16px, so Safari does not zoom on focus', async () => {
  const browser = await chromium.launch();
  try {
    const page = await room(browser);
    await page.setViewportSize({width: 375, height: 629});
    const sizes = await page.evaluate(() => Object.fromEntries(
      ['editing-title', 'you-name', 'skill-search'].map(id => {
        const field = document.getElementById(id);
        field.readOnly = false;
        return [id, parseFloat(getComputedStyle(field).fontSize)];
      })));
    for (const [id, size] of Object.entries(sizes)) assert.ok(size >= 16, `${id} is ${size}px`);
  } finally { await browser.close(); }
});
