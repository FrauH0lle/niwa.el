/* Owner-device custody and signing, confined to the host overview. */
(() => {
  'use strict';

  const curve = {name: 'ECDSA', namedCurve: 'P-256'};
  const prefix = 'ash blue bright clay cloud dawn dusk fern frost gold green grey oak red snow white'.split(' ');
  const suffix = 'bank bell bird brook cliff field fish hill leaf moon peak pine reed rock shore stone'.split(' ');
  const words = prefix.flatMap(first => suffix.map(last => first + last));

  function decodeCode(text) {
    const bytes = text.trim().split(/\s+/).map(word => words.indexOf(word));
    if (bytes.length !== 16 || bytes.includes(-1)) throw new Error('Enter the 16 words from the server shell.');
    return Uint8Array.from(bytes);
  }

  function authenticated(action, host, challenge, key) {
    return new TextEncoder().encode(`niwa-owner-device-v1\n${action}\n${host}\n${challenge}\n${key}`);
  }

  function approvalPayload(raw) {
    if (typeof raw !== 'string' || raw.length > 4096) return;
    let p;
    try { p = JSON.parse(raw); } catch { return; }
    if (!p || typeof p !== 'object') return;
    // Match Go's JSON escaping and refuse ambiguous JSON (including duplicate fields).
    if (JSON.stringify(p).replace(/[<>&]/g, c => `\\u00${c.charCodeAt(0).toString(16)}`) !== raw) return;
    const text = (value, re) => typeof value === 'string' && re.test(value);
    const positive = n => Number.isSafeInteger(n) && n > 0;
    const ref = value => text(value, /^[A-Za-z0-9_-][A-Za-z0-9_./-]{0,127}$/);
    const hasFields = (object, names) => Object.keys(object).length === names.length &&
      names.every(name => Object.hasOwn(object, name));
    // Unbound (legacy) payloads are GitHub's. A GitLab binding is shown and signed, and names its thread's instance.
    const gitlab = p.format === 2 && p.binding && typeof p.binding === 'object' &&
      hasFields(p.binding, ['name', 'kind', 'baseUrl']) && p.binding.kind === 'gitlab' &&
      text(p.binding.name, /^[a-z0-9][a-z0-9.-]*$/) && !['github', 'github.com'].includes(p.binding.name) &&
      text(p.binding.baseUrl, /^https:\/\/[a-z0-9.-]+(:[0-9]{1,5})?(\/[A-Za-z0-9._~-]+)*$/);
    const author = value => gitlab ? text(value, /^[1-9][0-9]{0,15}$/) : text(value, /^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?$/);
    const repositoryOk = gitlab
      ? text(p.repository, /^[a-z0-9_][a-z0-9_.-]*(\/[a-z0-9_][a-z0-9_.-]*)+$/)
      : text(p.repository, /^[A-Za-z0-9][A-Za-z0-9-]{0,38}\/[A-Za-z0-9_-][A-Za-z0-9_.-]{0,99}$/);
    const thread = (value, repository) => typeof value === 'string' && (gitlab
      ? value.length <= 512 && value.startsWith(`${p.binding.name}:`) &&
        /^[a-z0-9][a-z0-9.-]*:(.+)\/(?:merge_requests|issues)\/[1-9][0-9]*$/.exec(value)?.[1].toLowerCase() === repository
      : value.length <= 128 && (/^[A-Za-z0-9_-]+(\/[A-Za-z0-9_-]+)*$/.test(value) ||
        /^github:([A-Za-z0-9-]+\/[A-Za-z0-9_.-]+)(?:\/(?:pull|issues)\/|:)[1-9][0-9]*$/.exec(value)?.[1].toLowerCase() ===
          repository.toLowerCase()));
    const fields = ['kind', 'host', 'challenge', 'build', 'viewerOrigin', 'mandateId', 'version',
      'repository', 'thread', 'operation', 'expiresAt'];
    if (gitlab) {
      fields.push('format', 'binding');
    } else if (p.kind === 'mandate') {
      if (p.format !== 2 || !p.binding || !hasFields(p.binding, ['name', 'kind', 'baseUrl']) ||
          p.binding.name !== 'github' || p.binding.kind !== 'github' || p.binding.baseUrl !== 'https://github.com') return;
      fields.push('format', 'binding');
    }
    if (!['mandate', 'approval'].includes(p.kind) ||
        !text(p.build, /^[A-Za-z0-9._:+-]{1,128}$/) ||
        p.viewerOrigin !== window.location.origin || p.viewerOrigin === 'null' ||
        !text(p.mandateId, /^[A-Za-z0-9_-]{1,128}$/) || !positive(p.version) ||
        !repositoryOk || !thread(p.thread, p.repository) ||
        !positive(p.expiresAt) || p.expiresAt > 253402300799 || p.expiresAt <= Date.now() / 1000) return;
    if (p.operation === 'merge') {
      fields.push('base', 'method');
      if (!ref(p.base) || !(gitlab ? ['merge', 'squash'] : ['merge', 'squash', 'rebase']).includes(p.method)) return;
      if (p.kind === 'mandate') {
        fields.push('authors');
        if (!Array.isArray(p.authors) || !p.authors.length || p.authors.length > 16 || !p.authors.every(author)) return;
      } else {
        fields.push('pr', 'head', 'author');
        if (!positive(p.pr) || !text(p.head, /^[0-9a-f]{40}$/) || !author(p.author)) return;
      }
    } else if (p.operation === 'dispatch') {
      const mandate = p.kind === 'mandate';
      // A GitLab pipeline runs the project's CI configuration on a protected branch, with string variables.
      const scopeFields = gitlab ? ['ref', 'refKind', 'refMode', 'inputs'] : ['workflow', 'ref', 'refKind', 'refMode', 'inputs'];
      fields.push(...(mandate ? ['workflows'] : scopeFields));
      const scopes = mandate ? p.workflows : [p];
      if (!Array.isArray(scopes) || scopes.length < 1 || scopes.length > 8) return;
      const scalar = value => (!gitlab && (typeof value === 'boolean' || Number.isSafeInteger(value))) || text(value, /^[ -~]{0,256}$/);
      const seen = new Set();
      for (const scope of scopes) {
        if (!scope || (mandate && !hasFields(scope, scopeFields))) return;
        const {workflow, ref: name, refKind, refMode, inputs} = scope;
        if ((gitlab ? workflow !== undefined || refKind !== 'branch' || refMode !== 'evolving'
          : !text(workflow, /^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,123}\.ya?ml$/) || !['branch', 'tag'].includes(refKind) ||
            !(refMode === 'evolving' || (refMode === 'reviewed' && refKind === 'tag'))) || !ref(name) ||
            !inputs || typeof inputs !== 'object' || Array.isArray(inputs)) return;
        const tuple = JSON.stringify([workflow, name, refKind]);
        if (seen.has(tuple)) return;
        seen.add(tuple);
        const entries = Object.entries(inputs);
        const inputNames = new Set(entries.map(([key]) => key.toLowerCase()));
        if (entries.length > 9 || inputNames.size !== entries.length || inputNames.has('niwa_op') ||
            !entries.every(([key, value]) => (gitlab ? /^[A-Za-z_][A-Za-z0-9_]{0,63}$/ : /^[A-Za-z_][A-Za-z0-9_-]{0,63}$/).test(key) &&
            (scalar(value) || (mandate && Array.isArray(value) && value.length >= 1 &&
              value.length <= 16 && value.every(scalar) && new Set(value).size === value.length)))) return;
      }
    } else return;
    if (Object.hasOwn(p, 'standing')) {
      const {standing} = p;
      if (p.kind !== 'mandate' || !standing || typeof standing !== 'object') return;
      const {kinds, authors} = standing;
      const scopeFields = ['kinds', 'authors'];
      if (Object.hasOwn(standing, 'dailyCap')) {
        scopeFields.push('dailyCap');
        if (!positive(standing.dailyCap)) return;
      }
      if (!hasFields(standing, scopeFields) || !Array.isArray(kinds) || !kinds.length ||
          !kinds.every(kind => ['pr_opened', 'pr_updated', 'pr_closed', 'check_failed', 'comment'].includes(kind)) ||
          !Array.isArray(authors) || !authors.length || !authors.every(positive)) return;
      fields.push('standing');
    }
    if (hasFields(p, fields)) return p;
  }

  function openStore() {
    return new Promise((resolve, reject) => {
      const request = indexedDB.open('niwa-owner-devices', 1);
      request.onupgradeneeded = () => request.result.createObjectStore('rooms');
      request.onerror = () => reject(new Error('Device storage is unavailable in this browser.'));
      request.onsuccess = () => resolve(request.result);
    });
  }

  async function stored(room, entry) {
    const db = await openStore();
    try {
      return await new Promise((resolve, reject) => {
        const tx = db.transaction('rooms', entry ? 'readwrite' : 'readonly');
        const store = tx.objectStore('rooms');
        // Never replace another tab's key or pinned host.
        const request = entry ? store.add(entry, room) : store.get(room);
        tx.oncomplete = () => resolve(entry || request.result);
        tx.onabort = () => reject(new Error('Could not access the device key. Refresh and try again.'));
      });
    } finally { db.close(); }
  }

  function create({send, el, encode, decode}) {
    const button = document.getElementById('owner-devices');
    const review = document.getElementById('owner-approval');
    const dialog = document.getElementById('owner-device-panel');
    const title = document.getElementById('owner-device-title');
    const status = document.getElementById('owner-device-status');
    const content = document.getElementById('owner-device-content');
    const refresh = document.getElementById('owner-device-refresh');
    const close = document.getElementById('owner-device-close');
    let view, room, panel, pending, offered, serial = 0;

    function live(session) {
      return session === panel && !!room && dialog.open;
    }

    function request(session, fields) {
      if (!live(session)) throw new Error('Owner devices is no longer open.');
      const reqId = ++serial;
      return new Promise((resolve, reject) => {
        const fail = () => reject(new Error(session.approval
          ? 'Signing request refused or expired. Ask for a fresh approval.'
          : 'Device request failed. Refresh its state and try again.'));
        const timer = setTimeout(() => pending?.reqId === reqId && pending.finish(), 10000);
        pending = {reqId, finish(frame) {
          pending = null;
          clearTimeout(timer);
          if (frame?.ok === true && frame.result && typeof frame.result === 'object') resolve(frame.result);
          else fail();
        }};
        const failed = () => { if (pending?.reqId === reqId) pending.finish(); };
        send({t: 'owner-device', reqId, request: fields}).then(ok => { if (!ok) failed(); }, failed);
      });
    }

    function hide() {
      panel = null;
      pending?.finish();
      if (dialog.open) dialog.close();
      content.replaceChildren();
    }

    function scope(type, id, enabled) {
      if (type !== 'host-overview') view = type;
      else if (!view) view = type;
      room = view === type && type === 'host-overview' && enabled && window === window.top ? id : null;
      button.hidden = !room;
      if (!room) {
        offered = null;
        review.hidden = true;
        hide();
      }
    }

    function bytes(value, length) {
      const data = typeof value === 'string' && value.length === Math.ceil(length * 4 / 3) && decode(value);
      if (!data || data.length !== length || encode(data) !== value) throw new Error('Invalid device data received.');
      return data;
    }

    async function fingerprint(key) {
      const raw = bytes(key, 65);
      if (raw[0] !== 4) throw new Error('Invalid device key received.');
      await crypto.subtle.importKey('raw', raw, curve, false, ['verify']);
      const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', raw));
      return Array.from(hash.slice(0, 16), n => n.toString(16).padStart(2, '0')).join('')
        .toUpperCase().match(/.{4}/g).join('-');
    }

    async function run(session, event, task) {
      if (!event.isTrusted || !live(session) || session.busy) return;
      session.busy = refresh.disabled = true;
      try { await task(); }
      catch (error) { if (live(session)) status.textContent = error.message; }
      finally { if (live(session)) session.busy = refresh.disabled = false; }
    }

    function action(session, label, work) {
      const control = el('button', 'btn', label);
      control.type = 'button';
      control.addEventListener('click', event => run(session, event, work));
      return control;
    }

    function deviceRow(value, control) {
      const row = el('div', 'owner-device-row');
      row.setAttribute('role', 'group');
      row.setAttribute('aria-label', value);
      row.append(el('code', '', value), control);
      return row;
    }

    async function localKey(session, host) {
      if (session.key) return session.key;
      const pair = await crypto.subtle.generateKey(curve, false, ['sign', 'verify']);
      const key = encode(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
      if (!live(session)) throw new Error('Owner devices is no longer open.');
      session.key = await stored(session.room, {host, key, privateKey: pair.privateKey});
      return session.key;
    }

    async function sign(session, action, host, {key, challenge}) {
      if (!live(session)) throw new Error('Owner devices is no longer open.');
      const {key: signer, privateKey} = session.key;
      const payload = authenticated(action, host, challenge, key);
      const proof = encode(new Uint8Array(await crypto.subtle.sign({name: 'ECDSA', hash: 'SHA-256'}, privateKey, payload)));
      await request(session, {action, key, signer, challenge, proof});
    }

    async function renderApproval(session, raw, p) {
      const key = await stored(session.room);
      if (!live(session)) return;
      if (!key || key.host !== p.host) throw new Error('Use an enrolled device for this gateway.');
      const mandate = p.kind === 'mandate';
      const merge = p.operation === 'merge';
      const gitlab = p.binding?.kind === 'gitlab';
      const base = gitlab ? `${p.binding.baseUrl}/${p.repository}` : `https://github.com/${p.repository}`;
      function link(label, path = '') {
        const node = el('a', '', label);
        node.href = `${base}${path}`;
        node.target = '_blank';
        node.rel = 'noopener noreferrer';
        return node;
      }
      const fields = el('dl', 'owner-approval-fields');
      function field(label, value, list = fields) {
        const cell = el('dd', '');
        cell.append(value);
        list.append(el('dt', '', label), cell);
      }
      field('Destination', !p.pr ? link(p.repository)
        : gitlab ? link(`${p.repository} !${p.pr}`, `/-/merge_requests/${p.pr}`)
          : link(`${p.repository} #${p.pr}`, `/pull/${p.pr}/commits/${p.head}`));
      field('Assignment / version', `${p.mandateId} / ${p.version}`);
      if (mandate || gitlab) field('Forge instance', `${p.binding.name} (${p.binding.baseUrl})`);
      field('Thread', p.thread);
      if (merge) {
        field('Base', p.base);
        field('Merge method', p.method);
        field(`${mandate ? 'Allowed authors' : 'Author'}${gitlab ? ' (GitLab user IDs)' : ''}`, mandate ? p.authors.join(', ') : p.author);
        if (!mandate) {
          const head = el('details', '');
          head.append(el('summary', '', p.head.slice(0, 7)), el('code', '', p.head));
          field('Head SHA', head);
        }
      }
      const workflows = (merge ? [] : mandate ? p.workflows : [p]).map(({workflow, ref, refKind, refMode, inputs}) => {
        const group = el('div', '');
        group.setAttribute('role', 'group');
        group.setAttribute('aria-label', gitlab ? `Pipeline on ${ref}` : `Workflow ${workflow}`);
        const list = el('dl', 'owner-approval-fields');
        if (gitlab) field('Pipeline', 'Project CI configuration', list);
        else field('Workflow', link(workflow, `/actions/workflows/${workflow}`), list);
        field('Ref', `${ref} (${refKind})`, list);
        field('Ref mode', refMode, list);
        const entries = Object.entries(inputs);
        if (!entries.length) field(gitlab ? 'Variables' : 'Inputs', 'None', list);
        for (const [name, value] of entries) {
          const label = `${gitlab ? 'Variable' : 'Input'}: ${name}${Array.isArray(value) ? ' (allowed choices)' : ''}`;
          field(label, el('code', 'owner-approval-input', JSON.stringify(value)), list);
        }
        group.append(list);
        return group;
      });
      if (p.standing) {
        field('Event kinds', p.standing.kinds.join(', '));
        field(`Event senders (${gitlab ? 'GitLab user' : 'GitHub account'} IDs)`, p.standing.authors.join(', '));
        field('Daily cap (UTC)', String(p.standing.dailyCap ?? 'No cap'));
      }
      field('Expires (UTC)', new Date(p.expiresAt * 1000).toISOString());
      field('Viewer origin', p.viewerOrigin);
      field('Build', p.build);
      const details = el('details', 'owner-approval-technical');
      details.append(el('summary', '', 'Signing details'), el('p', '', `Gateway: ${p.host}`),
        el('p', '', `Challenge: ${p.challenge}`));
      const approve = action(session, mandate ? 'Sign mandate' : 'Sign approval', async () => {
        if (p.expiresAt <= Date.now() / 1000) throw new Error('This approval expired. Ask for a fresh approval.');
        const message = new TextEncoder().encode(`niwa-owner-approval-v1\n${raw}`);
        const proof = encode(new Uint8Array(await crypto.subtle.sign({name: 'ECDSA', hash: 'SHA-256'}, key.privateKey, message)));
        await request(session, {action: 'submit-sign', payload: raw, signer: key.key, proof});
        if (!live(session)) return;
        approve.disabled = true;
        if (offered === raw) {
          offered = null;
          review.hidden = true;
        }
        status.textContent = mandate ? 'Mandate signed.' : 'Approval signed.';
      });
      status.textContent = '';
      if (mandate) content.append(el('p', '', p.standing
        ? `Allow ${merge ? 'merge' : gitlab ? 'pipeline runs' : 'workflow dispatch'} without asking for matching gateway events within these limits. Other requests still need approval.`
        : `Each ${merge ? 'merge' : gitlab ? 'pipeline run' : 'workflow dispatch'} requires a separate signed approval.`));
      content.append(fields, ...workflows, details, approve);
    }

    async function render(session, state, message) {
      const {host, devices, pending, bootstrap} = state;
      const mine = session.key?.key;
      const own = mine && await fingerprint(mine);
      if (!live(session)) return;
      content.replaceChildren();
      if (own) content.append(el('p', '', 'This browser’s fingerprint:'), el('code', '', own));
      if (state.awaitingShell) {
        status.textContent = 'Compare this fingerprint and activate it on the server shell.';
        return;
      }
      if (devices.some(device => device.key === mine)) {
        status.textContent = message || 'This browser is enrolled.';
        if (pending.length) content.append(el('h3', '', 'Pairing requests'));
        for (const row of pending) {
          if (row.key === mine) continue;
          content.append(deviceRow(row.fingerprint, action(session, 'Add this device', async () => {
            await sign(session, 'add', host, row);
            await load(session, 'Device added.');
          })));
        }
        if (devices.length > 1) content.append(el('h3', '', 'Other enrolled devices'));
        for (const {key, fingerprint: value} of devices) {
          if (key === mine) continue;
          content.append(deviceRow(value, action(session, 'Remove device', async () => {
            const {challenge} = await request(session, {action: 'prepare-remove', key, signer: mine});
            bytes(challenge, 32);
            await sign(session, 'remove', host, {key, challenge});
            await load(session, 'Device removed.');
          })));
        }
        return;
      }
      if (devices.length && bootstrap === undefined) {
        status.textContent = pending.some(row => row.key === mine) || message
          ? 'Compare this fingerprint on an enrolled device, then tap Add this device there.'
          : 'To enroll this browser, request pairing and approve it on an enrolled device.';
        content.append(action(session, 'Request pairing', async () => {
          const {key} = await localKey(session, host);
          await request(session, {action: 'request', key});
          await render(session, state, 'Pairing requested.');
        }));
        return;
      }
      if (bootstrap === undefined) {
        status.textContent = mine ? 'Compare this fingerprint and activate it on the server shell.'
          : 'Start first-device enrollment on the server shell, then refresh here.';
        return;
      }
      status.textContent = 'Paste the enrollment words shown on the server shell or copied from its QR code.';
      const label = el('label', '', 'Enrollment code');
      const input = el('textarea', 'sheet-input');
      input.rows = 3;
      input.autocomplete = 'off';
      input.autocapitalize = 'none';
      input.spellcheck = false;
      label.append(input);
      content.append(label, action(session, 'Enroll with server code', async () => {
        const code = decodeCode(input.value);
        input.value = '';
        const {key} = await localKey(session, host);
        const mac = await crypto.subtle.importKey('raw', code, {name: 'HMAC', hash: 'SHA-256'}, false, ['sign']);
        const payload = authenticated('bootstrap', host, bootstrap, key);
        const proof = encode(new Uint8Array(await crypto.subtle.sign('HMAC', mac, payload)));
        await request(session, {action: 'bootstrap', key, challenge: bootstrap, proof});
        await render(session, {...state, awaitingShell: true});
      }));
    }

    async function load(session, message) {
      content.replaceChildren();
      status.textContent = 'Loading device state…';
      const {host, bootstrap, devices, pending} = await request(session, {action: 'state'});
      bytes(host, 32);
      if (bootstrap !== undefined) bytes(bootstrap, 32);
      session.key = await stored(session.room);
      if (session.key && session.key.host !== host) {
        throw new Error('Gateway identity changed. This browser will not use its device key for another gateway.');
      }
      if (!Array.isArray(devices) || !Array.isArray(pending)) throw new Error('Invalid device data received.');
      const validate = async ({key, challenge}, needsChallenge) => {
        if (needsChallenge) bytes(challenge, 32);
        return {key, challenge, fingerprint: await fingerprint(key)};
      };
      await render(session, {
        host, bootstrap,
        devices: await Promise.all(devices.map(row => validate(row, false))),
        pending: await Promise.all(pending.map(row => validate(row, true))),
      }, message);
    }

    button.addEventListener('click', event => {
      if (!event.isTrusted || !room || dialog.open) return;
      const session = panel = {room};
      title.textContent = 'Owner devices';
      refresh.hidden = false;
      dialog.showModal();
      run(session, event, () => load(session));
    });
    review.addEventListener('click', event => {
      if (!event.isTrusted || !room || dialog.open) return;
      const raw = offered;
      const p = approvalPayload(raw);
      if (!p) {
        offered = null;
        review.hidden = true;
        return;
      }
      const session = panel = {room, approval: true};
      title.textContent = p.kind === 'mandate' ? `Sign ${p.operation} mandate` : `Approve ${p.operation}`;
      refresh.hidden = true;
      status.textContent = 'Loading device key…';
      dialog.showModal();
      run(session, event, () => renderApproval(session, raw, p));
    });
    refresh.addEventListener('click', event => {
      if (panel) run(panel, event, () => load(panel));
    });
    close.addEventListener('click', hide);
    dialog.addEventListener('cancel', hide);

    return {
      scope,
      offer(raw) {
        if (!room) return;
        const p = approvalPayload(raw);
        if (!p) return;
        try { bytes(p.host, 32); bytes(p.challenge, 32); } catch { return; }
        offered = raw;
        review.hidden = false;
      },
      receive(frame) { if (room && pending?.reqId === frame.reqId) pending.finish(frame); },
      disconnect() { view = null; scope(null, null, false); },
    };
  }

  window.niwaOwnerDevices = {create};
})();
