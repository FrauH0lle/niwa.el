/* viewer-github.js -- owner self-service GitHub connect: request client and panel */
'use strict';

/* Requests to the host's `github-onboarding` frames, matched to their replies by
   request id. The viewer's frame sender adds the owner token; this module never
   handles a credential: the host verifies the GitHub user and repository and
   returns only display facts. `send(frame)` returns a boolean or a promise of
   one (false: not sent). `verify` shows the device code to the caller and polls
   at GitHub's interval until the owner finishes, declines or the code expires. */
(() => {
  const STOPS = {
    expired_token: 'The code expired. Start again.',
    access_denied: 'GitHub access was declined.',
    device_flow_disabled: 'This host has not enabled GitHub sign-in yet.',
    incorrect_device_code: 'The code was not accepted. Start again.'
  };

  function create({send, wait = ms => new Promise(resolve => setTimeout(resolve, ms))}) {
    let next = 1;
    const pending = new Map();

    function request(action, extra = {}) {
      const reqId = next++;
      return new Promise((resolve, reject) => {
        pending.set(reqId, {action, resolve, reject});
        Promise.resolve(send({t: 'github-onboarding', action, reqId, ...extra})).then(sent => {
          if (sent === false && pending.delete(reqId)) reject(new Error('Not connected'));
        });
      });
    }

    function onFrame(frame) {
      const entry = frame && frame.t === 'github-onboarding' && pending.get(frame.reqId);
      if (!entry || entry.action !== frame.action) return false;
      pending.delete(frame.reqId);
      // A failed watch that carries `accept` asks the owner to review the connection first.
      if (frame.ok === true || frame.accept) entry.resolve(frame);
      else entry.reject(new Error(frame.error || frame.message || 'GitHub request failed'));
      return true;
    }

    /* Resolves with the verified status, or {stopped} with a reason to show. */
    async function verify({onCode, cancelled = () => false}) {
      const code = await request('begin');
      if (cancelled()) return {stopped: 'Cancelled.'};
      onCode({userCode: code.userCode, uri: code.verificationUri, installUrl: code.installUrl});
      let interval = code.interval || 5;
      while (!cancelled()) {
        await wait(interval * 1000);
        if (cancelled()) break;
        const reply = await request('poll');
        if (reply.status === 'ok') return reply;
        if (reply.status !== 'pending') return {stopped: STOPS[reply.status] || 'GitHub verification stopped.'};
        interval = reply.interval || interval;
      }
      return {stopped: 'Cancelled.'};
    }

    /* Targeted actions name one repository row; `row` carries its ID and the binding
       generation and settings revision the owner saw, so a stale click is refused. */
    const target = (row, extra = {}) => ({repository: row.id, generation: row.generation, rev: row.rev, ...extra});
    return {
      onFrame, verify,
      disconnected() {
        for (const entry of pending.values()) entry.reject(new Error('Disconnected. Try again after reconnecting.'));
        pending.clear();
      },
      status: page => request('status', page ? {page} : {}),
      select: (installation, repository) => request('select', {installation, repository}),
      clone: row => request('clone', target(row)),
      watch: (row, accept) => request('watch', target(row, accept ? {accept} : {})),
      pause: row => request('pause', target(row)),
      resume: row => request('resume', target(row)),
      disconnect: row => request('disconnect', target(row))
    };
  }

  /* The owner's panel: one block per connected repository, then what adds another. */
  function createView({container, send, confirm, notice = () => {}, changed = () => {}, doc = document,
                       clipboard = globalThis.navigator?.clipboard}) {
    const client = create({send});
    let status = null;
    let review = null;
    let code = null;
    let generation = 0;
    let latestStatus = null;
    let requestedPage = 0;
    let message = '';

    const el = (tag, text, attrs = {}) => {
      const node = doc.createElement(tag);
      if (text) node.textContent = text;
      for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
      return node;
    };
    const button = (label, action, quiet) => {
      const node = el('button', label, {type: 'button', class: quiet ? 'btn quiet' : 'btn'});
      node.addEventListener('click', () => run(action));
      return node;
    };
    const link = (label, href) => el('a', label, {href, target: '_blank', rel: 'noopener noreferrer'});

    async function run(action) {
      message = '';
      review = null;
      try { await action(); } catch (error) { message = error.message; notice(error.message); }
      render();
    }
    async function currentReply(request, isCurrent) {
      try {
        const result = await request;
        if (isCurrent()) return result;
      } catch (error) {
        if (isCurrent()) throw error;
      }
    }
    async function reload(page = requestedPage) {
      const flow = generation;
      requestedPage = page;
      const request = client.status(page);
      latestStatus = request;
      const result = await currentReply(request, () => latestStatus === request);
      if (!result) return;
      // Watchers stay live during verification; only choices belong to the flow.
      status = code || flow !== generation ? {...result, verified: null} : result;
      requestedPage = status.verified?.page || 0;
    }
    // A change to one connection also shows in the Connections list below.
    const reloadAll = async () => { await reload(); changed(); };

    async function connect() {
      const flow = ++generation;
      const isCurrent = () => flow === generation;
      requestedPage = 0;
      status = {...status, verified: null};
      code = {};
      render();
      try {
        const result = await currentReply(client.verify({cancelled: () => !isCurrent(),
          onCode: next => { code = next; render(); }}), isCurrent);
        if (!result) return;
        if (result.stopped) message = result.stopped;
      } finally { if (isCurrent()) code = null; }
      await reload();
    }
    async function watch(row, accept) {
      const reply = await client.watch(row, accept);
      if (reply.accept) { review = {row, accept: reply.accept}; return; }
      await reloadAll();
    }
    async function choose(row) {
      try {
        const reply = await client.select(row.installation_id, row.repository_id);
        if (reply.status === 'gaps') message = `The GitHub App still needs: ${reply.gaps.join(', ')}.`;
      } finally { await reloadAll(); }  // A failed checkout still leaves the connection, with Retry checkout.
    }

    function repository(row) {
      const block = el('div', '', {class: 'github-repo', 'data-repository': row.id});
      const add = node => block.append(node);
      add(el('strong', row.repository));
      let state = row.status;
      if (!row.checkout) state = status.restricted ? 'Not checked out yet. The host owner can retry.' : 'Not checked out yet';
      else if (!row.rev) state = status.restricted ? 'Checked out. The host owner starts watching.' : 'Checked out. Not watching yet';
      if (row.watching) state = `Watching · ${state}`;
      add(el('p', state, {class: 'github-state'}));
      if (row.rev) add(el('p', row.admission || 'Admission unavailable. Check connection settings.'));
      if (row.renewal && row.renewal.ok === false) {
        add(el('p', `GitHub access could not be renewed (${row.renewal.error || 'unknown error'}). Polling may fail until access is renewed.`));
      }
      const actions = el('div', '', {class: 'github-actions'});
      // A workspace owner without host authority may only pause and resume what exists.
      if (status.restricted) {
        if (row.rev) actions.append(row.enabled
          ? button('Pause', async () => { await client.pause(row); await reloadAll(); }, true)
          : button('Resume', async () => { await client.resume(row); await reloadAll(); }, true));
        add(actions);
        return block;
      }
      if (!row.checkout) actions.append(button('Retry checkout', async () => { await client.clone(row); await reloadAll(); }));
      else if (!row.rev) actions.append(button('Start watching', () => watch(row)));
      else if (row.enabled) actions.append(button('Pause', async () => { await client.pause(row); await reloadAll(); }, true));
      else actions.append(button('Resume', async () => { await client.resume(row); await reloadAll(); }, true));
      actions.append(button('Disconnect', async () => {
        if (!await confirm({title: `Disconnect ${row.repository}?`, label: 'Disconnect', danger: true,
                            text: `Niwa stops watching ${row.repository}. Its checkout and tasks stay. You can connect it again afterwards.`})) return;
        const reply = await client.disconnect(row);
        message = reply.remains || '';
        await reloadAll();
      }, true));
      add(actions);
      return block;
    }

    function render() {
      const active = doc.activeElement;
      const focused = active && container.contains(active);
      const repositoryId = node => node.closest('.github-repo')?.dataset.repository;
      container.replaceChildren();
      container.hidden = !status || !status.configured;
      if (container.hidden) return;
      const rows = status.rows || [];
      const body = [el('h3', 'GitHub')];
      const line = text => body.push(el('p', text));
      if (status.restricted) {
        line(rows.length ? 'The host owner connects and disconnects repositories. You can pause one and choose who may start tasks under Connections.'
          : 'No repository is connected. The host owner connects one.');
      } else if (!rows.length && !code && !review && !status.verified) {
        line('Connect a repository so that mentioning the Niwa bot in an issue starts a task in this workspace. Access is read-only. Each repository is checked out in its own folder of this workspace.');
      }
      body.push(...rows.map(repository));
      if (status.restricted) {
        // Connecting and checking out belong to the host owner.
      } else if (code && !code.userCode) {
        line('Starting GitHub verification…');
      } else if (code) {
        const step = (label, href) => { const p = el('p'); p.append(link(label, href)); body.push(p); };
        step('First time? Install the Niwa GitHub App on one repository.', code.installUrl);
        step('Open github.com/login/device and enter this code:', code.verificationUri);
        body.push(el('p', code.userCode, {class: 'github-code'}));
        line('This page continues by itself once GitHub confirms. The code is not a password; Niwa never sees your GitHub login.');
        body.push(button('Cancel', () => { generation++; code = null; }, true));
      } else if (review) {
        const {row, accept: {disclosure, changes, digest}} = review;
        line(disclosure || 'Review what this connection may do.');
        for (const change of changes || []) line(`${change.label}: ${change.from} → ${change.to}`);
        body.push(button('Accept and start watching', () => watch(row, digest)), button('Cancel', reload, true));
      } else if (status.verified) {
        const {user, choices, installUrl, page, pages} = status.verified;
        line(`Verified as ${user.login}. Choose a repository:`);
        body.push(button('Check again', connect, true));
        if (pages > 1) {
          line(`Page ${page + 1} of ${pages}`);
          if (page > 0) body.push(button('Previous page', () => reload(page - 1), true));
          if (page + 1 < pages) body.push(button('Next page', () => reload(page + 1), true));
        }
        for (const row of choices) {
          body.push(button(`Connect & check out ${row.full_name}${row.private ? ' (private)' : ''}`, () => choose(row)));
        }
        if (!choices.length) {
          line('The Niwa GitHub App is not installed on another repository you can access.');
          body.push(link('Install the app', installUrl));
        }
      } else {
        body.push(button(rows.length ? 'Add repository' : 'Connect GitHub', connect, rows.length > 0));
      }
      const first = rows.find(row => row.watching);
      if (first && !code && !review && !status.restricted) {
        // The example names the actual bot, so what she copies is what the connector will accept.
        const example = `@${first.bot} Find where the version is defined and suggest one test. Report privately in Niwa. Do not edit files.`;
        line(`Try it: open a new issue in ${first.repository} with this text. The answer appears under Sessions → Automatic in this workspace, marked “Needs you” if it has a question. Nothing is posted to GitHub.`);
        body.push(el('pre', example, {class: 'github-example', style: 'white-space:pre-wrap;overflow-wrap:anywhere'}),
                  button('Copy example', async () => {
                    try { await clipboard.writeText(example); message = 'Copied. Paste it into a new issue.'; }
                    catch { message = 'Select the text above and copy it.'; }
                  }, true));
      }
      if (message) body.push(el('p', message, {role: 'status'}));
      container.append(...body);
      if (focused) {
        Array.from(container.querySelectorAll('button, a')).find(node =>
          node.textContent === active.textContent && repositoryId(node) === repositoryId(active)
        )?.focus({preventScroll: true});
      }
    }

    return {
      refresh: async () => {
        try { await reload(); render(); } catch (error) { notice(error.message); }
      },
      disconnected() {
        generation++;
        latestStatus = null;
        code = null;
        client.disconnected();
        render();
      },
      frame: () => {},
      reply: frame => client.onFrame(frame)
    };
  }

  window.niwaGithub = {create};
  window.niwaGithubView = Object.freeze({create: createView});
})();
