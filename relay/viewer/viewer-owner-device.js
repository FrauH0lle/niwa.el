/* Owner-device custody and enrollment, confined to the host overview. */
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
    const dialog = document.getElementById('owner-device-panel');
    const status = document.getElementById('owner-device-status');
    const content = document.getElementById('owner-device-content');
    const refresh = document.getElementById('owner-device-refresh');
    const close = document.getElementById('owner-device-close');
    let view, room, panel, pending, serial = 0;

    function live(session) {
      return session === panel && !!room && dialog.open;
    }

    function request(session, fields) {
      if (!live(session)) throw new Error('Owner devices is no longer open.');
      const reqId = ++serial;
      return new Promise((resolve, reject) => {
        const fail = () => reject(new Error('Device request failed. Refresh its state and try again.'));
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
      if (!room) hide();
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
      dialog.showModal();
      run(session, event, () => load(session));
    });
    refresh.addEventListener('click', event => {
      if (panel) run(panel, event, () => load(panel));
    });
    close.addEventListener('click', hide);
    dialog.addEventListener('cancel', hide);

    return {
      scope,
      receive(frame) { if (room && pending?.reqId === frame.reqId) pending.finish(frame); },
      disconnect() { view = null; scope(null, null, false); },
    };
  }

  window.niwaOwnerDevices = {create};
})();
