import assert from 'node:assert/strict';

export function viewerOpener(t, browser, logs) {
  const errors = [];
  t.after(() => {
    // Node reports only the body failure when both the body and teardown fail.
    if (errors.length) t.diagnostic(`Viewer errors: ${errors.join('\n')}`);
    assert.deepEqual(errors, []);
  });
  return async function open(link, page) {
    page ??= await browser.newPage();
    page.setDefaultTimeout(15000);
    page.on('pageerror', error => errors.push(error.message));
    page.on('console', message => {
      if (message.type() === 'error') logs?.push(message.text());
    });
    await page.goto(link);
    await page.locator('#connection.connected').waitFor({ state: 'attached' });
    return page;
  };
}
