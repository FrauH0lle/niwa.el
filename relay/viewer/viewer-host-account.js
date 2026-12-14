/* viewer-host-account.js -- host owner sign-in, status, sign-out and API keys */
'use strict';

(() => {
  // The host lobby's Account control.  The host sends one "account" frame
  // per change and answers each action with "account-action"; keys, login
  // codes and tokens go only to the host, are cleared from their fields once
  // sent, and are never stored here or echoed back.
  function create({container, send, notice = () => {}}) {
    const el = (tag, className, text) => {
      const node = document.createElement(tag);
      if (className) node.className = className;
      if (typeof text === 'string') node.textContent = text;
      return node;
    };
    let state = null;
    let open = false;
    let sequence = 0;
    const pending = new Map();   // request id -> provider id
    const errors = new Map();    // provider id -> last refusal
    const drafts = new Map();    // "provider:field" -> unsent text
    const confirming = new Set();
    let fields = new Map();

    const busy = id => [...pending.values()].includes(id);

    function act(provider, action, extra = {}) {
      const reqId = ++sequence;
      pending.set(reqId, provider.id);
      errors.delete(provider.id);
      confirming.delete(provider.id);
      Promise.resolve(send({t: 'account-action', reqId, action, provider: provider.id, ...extra}))
        .then(sent => {
          if (sent !== false || !pending.delete(reqId)) return;
          errors.set(provider.id, 'Not connected to the host. Try again.');
          render();
        });
      render();
    }

    function button(parent, text, className, onClick, disabled = false) {
      const node = el('button', className, text);
      node.type = 'button';
      node.disabled = disabled;
      node.addEventListener('click', onClick);
      parent.append(node);
      return node;
    }

    // A secret field: kept only until sent, and never autofilled or remembered.
    function field(parent, provider, name, label, type) {
      const key = `${provider.id}:${name}`;
      const input = el('input', 'host-account-input');
      input.type = type;
      input.value = drafts.get(key) || '';
      input.setAttribute('aria-label', label);
      input.placeholder = label;
      input.autocomplete = 'off';
      input.spellcheck = false;
      input.dataset.draft = key;
      input.addEventListener('input', () => drafts.set(key, input.value));
      fields.set(key, input);
      parent.append(input);
      return {read: () => input.value.trim(),
              clear: () => { drafts.delete(key); input.value = ''; }};
    }

    function statusText(provider) {
      if (provider.status === 'login') return provider.message || 'Waiting for authorization';
      if (provider.status === 'refreshing') return provider.message || 'Working…';
      if (provider.status === 'failed') return provider.message || 'Sign-in failed';
      if (provider.kind === 'api-key') return provider.signedIn ? 'API key stored' : 'No key stored here';
      return provider.signedIn ? 'Signed in' : 'Not signed in';
    }

    function loginControls(box, provider) {
      if (provider.status === 'login') {
        if (/^https:\/\//.test(provider.url || '')) {
          const link = el('a', 'host-account-link', 'Open the sign-in page');
          link.href = provider.url; link.target = '_blank'; link.rel = 'noopener noreferrer';
          box.append(link);
        }
        if (provider.code) {
          box.append(el('p', 'panel-note', 'Enter this code on that page:'),
                     el('code', 'host-account-code', provider.code));
        } else if (provider.opId) {
          const code = field(box, provider, 'code', 'Paste the returned code', 'password');
          button(box, 'Submit code', 'btn', () => {
            const value = code.read();
            if (!value) return;
            code.clear();
            act(provider, 'login-code', {id: provider.opId, value});
          }, busy(provider.id));
        }
        button(box, 'Cancel', 'btn quiet', () => act(provider, 'cancel-login'));
      } else if (provider.status !== 'refreshing') {
        button(box, provider.signedIn ? 'Sign in again' : 'Sign in', provider.signedIn ? 'btn quiet' : 'btn',
               () => act(provider, 'login'), busy(provider.id));
      }
    }

    function keyControls(box, provider) {
      const key = field(box, provider, 'key', `${provider.name} API key`, 'password');
      button(box, provider.signedIn ? 'Replace key' : 'Save key', 'btn', () => {
        const value = key.read();
        if (!value) { errors.set(provider.id, 'Paste an API key first.'); render(); return; }
        key.clear();
        act(provider, 'api-key-set', {value});
      }, busy(provider.id));
    }

    function signOutControls(box, provider) {
      const noun = provider.kind === 'api-key' ? 'Remove key' : 'Sign out';
      if (!confirming.has(provider.id)) {
        button(box, noun, 'btn quiet', () => { confirming.add(provider.id); render(); }, busy(provider.id));
        return;
      }
      box.append(el('p', 'panel-note',
        `${noun} for ${provider.name}? This applies to the whole Niwa instance, including background tasks. ` +
        'Work already running is not undone.'));
      button(box, noun, 'btn', () => act(provider, 'sign-out'));
      button(box, 'Keep', 'btn quiet', () => { confirming.delete(provider.id); render(); });
    }

    function renderProvider(provider) {
      const box = el('div', 'host-account-provider');
      box.dataset.provider = provider.id;
      box.append(el('strong', '', provider.name), el('p', 'panel-note', statusText(provider)));
      if (errors.has(provider.id)) {
        const error = el('p', 'panel-note host-account-error', errors.get(provider.id));
        error.setAttribute('role', 'alert');
        box.append(error);
      }
      if (provider.kind === 'api-key') keyControls(box, provider);
      else loginControls(box, provider);
      if (provider.signedIn && provider.status !== 'login' && provider.status !== 'refreshing') {
        signOutControls(box, provider);
      }
      return box;
    }

    function render() {
      const focused = document.activeElement?.dataset?.draft;
      fields = new Map();
      if (!state) { container.replaceChildren(); return; }
      const toggle = el('button', state.configured ? 'btn quiet' : 'btn',
                       state.configured ? 'Model account' : 'Sign in to a model provider');
      toggle.type = 'button';
      toggle.setAttribute('aria-expanded', String(open));
      toggle.addEventListener('click', () => { open = !open; render(); });
      const parts = [toggle];
      if (open) {
        const panel = el('div', 'host-account-panel');
        panel.append(el('p', '', 'This account is used across your Niwa instance, including background tasks. ' +
                                  'Credentials stay on the host and never appear in chat.'));
        if (!state.providers.length) {
          panel.append(el('p', 'panel-note', 'No sign-in providers are configured on this host.'));
        }
        state.providers.forEach(provider => panel.append(renderProvider(provider)));
        parts.push(panel);
      }
      container.replaceChildren(...parts);
      fields.get(focused)?.focus();
    }

    return {
      // The host's current account state.
      frame(next) {
        if (!next || !Array.isArray(next.providers)) return;
        state = {configured: next.configured === true, providers: next.providers.filter(
          provider => provider && typeof provider.id === 'string' && typeof provider.name === 'string')};
        render();
      },
      reply(answer) {
        const id = pending.get(answer?.reqId);
        if (id === undefined) return;
        pending.delete(answer.reqId);
        if (answer.ok !== true) {
          const message = typeof answer.message === 'string' ? answer.message : 'The account change failed.';
          errors.set(id, message);
          notice(message);
        }
        render();
      },
      refresh() { return send({t: 'account-refresh'}); },
    };
  }

  window.niwaHostAccountView = Object.freeze({create});
})();
