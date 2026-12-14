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
      onCode({userCode: code.userCode, uri: code.verificationUri, installUrl: code.installUrl});
      let interval = code.interval || 5;
      while (!cancelled()) {
        await wait(interval * 1000);
        const reply = await request('poll');
        if (reply.status === 'ok') return reply;
        if (reply.status !== 'pending') return {stopped: STOPS[reply.status] || 'GitHub verification stopped.'};
        interval = reply.interval || interval;
      }
      return {stopped: 'Cancelled.'};
    }

    /* Which step the lobby should offer next, from a status reply. */
    function nextStep(status) {
      if (!status.configured) return 'unavailable';
      if (!status.binding) return status.verified ? 'choose' : 'connect';
      if (!status.binding.checkout) return 'clone';
      return status.watching ? 'watching' : 'watch';
    }

    return {
      onFrame, verify, nextStep,
      status: () => request('status'),
      select: (installation, repository) => request('select', {installation, repository}),
      clone: () => request('clone'),
      watch: accept => request('watch', accept ? {accept} : {}),
      disconnect: () => request('disconnect')
    };
  }

  /* The owner's panel: one step at a time, text only. */
  function createView({container, send, confirm, notice = () => {}, doc = document, clipboard = globalThis.navigator?.clipboard}) {
    const client = create({send});
    let status = null;
    let review = null;
    let cancelled = false;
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
    const reload = async () => { status = await client.status(); };

    async function connect() {
      cancelled = false;
      const result = await client.verify({cancelled: () => cancelled, onCode: code => render(code)});
      if (result.stopped) message = result.stopped;
      await reload();
    }
    async function watch(accept) {
      const reply = await client.watch(accept);
      if (reply.accept) { review = reply.accept; return; }
      await reload();
    }

    function render(code) {
      container.replaceChildren();
      const step = status ? client.nextStep(status) : 'loading';
      container.hidden = step === 'unavailable';
      const body = [el('h3', 'GitHub')];
      let disconnect = '';
      const line = text => body.push(el('p', text));
      if (code) {
        const step = (label, href) => { const p = el('p'); p.append(link(label, href)); body.push(p); };
        step('First time? Install the Niwa GitHub App on one repository.', code.installUrl);
        step('Open github.com/login/device and enter this code:', code.uri);
        body.push(el('p', code.userCode, {class: 'github-code'}));
        line('This page continues by itself once GitHub confirms. The code is not a password; Niwa never sees your GitHub login.');
        body.push(button('Cancel', async () => { cancelled = true; }, true));
      } else if (review) {
        const {disclosure, changes, digest} = review;
        line(disclosure || 'Review what this connection may do.');
        for (const change of changes || []) line(`${change.label}: ${change.from} → ${change.to}`);
        body.push(button('Accept and start watching', () => watch(digest)), button('Cancel', reload, true));
      } else if (step === 'connect') {
        line('Connect one repository so that mentioning the Niwa bot in an issue starts a task in this workspace. Access is read-only.');
        body.push(button('Connect GitHub', connect));
      } else if (step === 'choose') {
        const {user, choices, installUrl} = status.verified;
        line(`Verified as ${user.login}. Choose a repository:`);
        for (const row of choices) {
          body.push(button(row.full_name + (row.private ? ' (private)' : ''), async () => {
            const reply = await client.select(row.installation_id, row.repository_id);
            if (reply.status === 'gaps') message = `The GitHub App still needs: ${reply.gaps.join(', ')}.`;
            await reload();
          }));
        }
        if (!choices.length) {
          line('The Niwa GitHub App is not installed on a repository you can access.');
          body.push(link('Install the app', installUrl), button('Check again', connect, true));
        }
      } else if (step === 'clone') {
        line(`Connected to ${status.binding.repository} as ${status.binding.user}. No code is checked out yet.`);
        body.push(button('Check out repository', async () => { await client.clone(); await reload(); }));
        disconnect = status.binding.repository;
      } else if (step === 'watch' || step === 'watching') {
        const {repository, bot} = status.binding;
        line(step === 'watching'
          ? `Watching ${repository}. Only you can start work: begin an issue or comment with @${bot}.`
          : `Checked out ${repository}. Not watching yet.`);
        const renewal = status.renewal;
        if (renewal && renewal.ok === false) {
          line(`GitHub access could not be renewed (${renewal.error || 'unknown error'}). Watching stops when the current access expires.`);
        }
        if (step === 'watching') {
          // The example names the actual bot, so what she copies is what the connector will accept.
          const example = `@${bot} Find where the version is defined and suggest one test. Report privately in Niwa. Do not edit files.`;
          line('Try it: open a new issue in this repository with this text. The answer appears under Sessions → Tasks in this workspace, marked “Needs you” if it has a question. Nothing is posted to GitHub.');
          body.push(el('pre', example, {class: 'github-example', style: 'white-space:pre-wrap;overflow-wrap:anywhere'}),
                    button('Copy example', async () => {
                      try { await clipboard.writeText(example); message = 'Copied. Paste it into a new issue.'; }
                      catch { message = 'Select the text above and copy it.'; }
                    }, true));
        }
        if (step === 'watch') body.push(button('Start watching', () => watch()));
        disconnect = repository;
      }
      if (message) body.push(el('p', message, {role: 'status'}));
      if (disconnect) {
        // Last and on its own line, so a tap meant for the primary button cannot undo the setup.
        const own = el('p');
        own.append(button('Disconnect', async () => {
          if (!await confirm({title: `Disconnect ${disconnect}?`, label: 'Disconnect', danger: true,
                              text: `Niwa stops watching ${disconnect}. You can connect it again afterwards.`})) return;
          const reply = await client.disconnect();
          message = reply.remains || '';
          await reload();
        }, true));
        body.push(own);
      }
      container.append(...body);
    }

    return {
      refresh: () => run(reload),
      frame: () => {},
      reply: frame => client.onFrame(frame)
    };
  }

  window.niwaGithub = {create};
  window.niwaGithubView = Object.freeze({create: createView});
})();
