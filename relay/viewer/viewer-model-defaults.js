/* viewer-model-defaults.js -- host owner's default models, with advanced per-role settings */
'use strict';

(() => {
  // The host sends one "model-defaults" frame per change and answers each
  // action with "model-defaults-action".  The host rechecks every choice, so
  // this only offers what it listed: a provider that is not signed in is
  // shown but cannot be picked, and a model is never guessed.
  const LABELS = {
    default: 'All roles',
    chat: 'New chats',
    router: 'Workspace chat (Router)',
    task: 'Delegated tasks',
    worker: 'Delegated workers',
  };
  const ADVANCED = ['chat', 'router', 'task', 'worker'];

  function create({container, send, notice = () => {}}) {
    const el = (tag, className, text) => {
      const node = document.createElement(tag);
      if (className) node.className = className;
      if (typeof text === 'string') node.textContent = text;
      return node;
    };
    let state = null;
    let advancedOpen = false;
    let sequence = 0;
    const pending = new Map();   // request id -> role
    const errors = new Map();    // role -> last refusal
    const drafts = new Map();    // role -> {backend, model, effort, edited}

    const split = label => {
      const at = typeof label === 'string' ? label.indexOf(':') : -1;
      return at < 0 ? {backend: '', model: ''} : {backend: label.slice(0, at), model: label.slice(at + 1)};
    };
    const provider = backend => state.providers.find(entry => entry.backend === backend);
    const remembered = (row, backend) => (row.remembered || []).find(entry => entry.backend === backend);

    function draft(row) {
      if (!drafts.has(row.role)) {
        const now = split(row.provider);
        drafts.set(row.role, {backend: now.backend, model: now.model, effort: row.effort || '', edited: false});
      }
      return drafts.get(row.role);
    }

    function act(role, action, extra = {}) {
      const reqId = ++sequence;
      pending.set(reqId, role);
      errors.delete(role);
      Promise.resolve(send({t: 'model-defaults-action', reqId, action, role, ...extra}))
        .then(sent => {
          if (sent !== false || !pending.delete(reqId)) return;
          errors.set(role, 'Not connected to the host. Try again.');
          render();
        });
      render();
    }

    function select(parent, label, options, value, onChange) {
      const wrap = el('label', 'sheet-label', label);
      const node = el('select', 'sheet-input');
      for (const [optionValue, text, disabled] of options) {
        const option = el('option', '', text);
        option.value = optionValue;
        option.disabled = Boolean(disabled);
        node.append(option);
      }
      node.value = value;
      node.addEventListener('change', () => onChange(node.value));
      wrap.append(node);
      parent.append(wrap);
      return node;
    }

    function button(parent, text, className, onClick, disabled = false) {
      const node = el('button', className, text);
      node.type = 'button';
      node.disabled = disabled;
      node.addEventListener('click', onClick);
      parent.append(node);
    }

    // A browser owner cannot run M-x or set a variable: say the host needs setup.
    const hostSetup = reason => /M-x|`[\w-]+'/.test(reason) ? 'needs setup on the host' : reason;

    function launchLine(row) {
      const launch = row.launch;
      if (!launch) return null;
      if (typeof launch.summary === 'string') return el('p', 'sheet-note', launch.summary);
      const effort = launch.effort ? ` (${launch.effort})` : '';
      return el('p', 'sheet-note', launch.blocked
        ? `New launches are blocked: ${hostSetup(launch.blocked)}`
        : `A new launch would use ${launch.provider}${effort}.`);
    }

    function renderRow(row) {
      const section = el('div', 'model-defaults-row');
      section.append(el('strong', '', LABELS[row.role] || row.role));
      section.append(el('p', 'lobby-meta', row.effective
        ? `${row.effective}${row.explain ? ` · ${row.explain}` : ''}`
        : 'No provider is configured.'));
      if (row.available === false && row.reason) {
        const note = el('p', 'sheet-note', hostSetup(row.reason));
        note.title = row.reason;
        section.append(note);
      }
      const launch = launchLine(row);
      if (launch) section.append(launch);
      if (errors.has(row.role)) section.append(el('p', 'sheet-note', errors.get(row.role)));

      const chosen = draft(row);
      const providers = state.providers.map(entry => [
        entry.backend, entry.available === false ? `${entry.backend} (${hostSetup(entry.reason || 'unavailable')})` : entry.backend,
        entry.available === false]);
      select(section, 'Provider', providers, chosen.backend, backend => {
        const saved = remembered(row, backend);
        Object.assign(drafts.get(row.role), {backend, model: saved?.model || '', effort: saved?.effort || '', edited: true});
        render();
      });
      const models = provider(chosen.backend)?.models || [];
      select(section, 'Model', [['', 'Choose a model', true], ...models.map(model => [model.id, model.id])],
        chosen.model, model => {
          Object.assign(drafts.get(row.role), {model, effort: '', edited: true});
          render();
        });
      const efforts = models.find(model => model.id === chosen.model)?.efforts || [];
      select(section, 'Reasoning effort', [['', 'Provider default'], ...efforts.map(name => [name, name])],
        chosen.effort, effort => Object.assign(drafts.get(row.role), {effort, edited: true}));

      const actions = el('div', 'model-defaults-actions');
      const waiting = [...pending.values()].includes(row.role);
      button(actions, 'Apply', 'btn', () => act(row.role, 'select',
        {provider: chosen.backend, model: chosen.model, effort: chosen.effort || 'default'}),
      waiting || !chosen.backend || !chosen.model);
      if (row.role !== 'default' && row.source === row.role) {
        button(actions, 'Use the default', 'btn quiet', () => { drafts.delete(row.role); act(row.role, 'clear'); }, waiting);
      }
      section.append(actions);
      return section;
    }

    function render() {
      container.replaceChildren();
      if (!state) return;
      const heading = el('h3', '', 'Models');
      container.append(heading);
      const byRole = new Map(state.roles.map(row => [row.role, row]));
      if (byRole.has('default')) container.append(renderRow(byRole.get('default')));
      if (state.launchProviders?.length) {
        container.append(el('p', 'sheet-note',
          `Delegate menu (default or first destination): ${state.launchProviders.join(', ')}.`));
      }
      const details = el('details', 'model-defaults-advanced');
      details.open = advancedOpen;
      details.addEventListener('toggle', () => { advancedOpen = details.open; });
      details.append(el('summary', '', 'Advanced: a different model per role'));
      details.append(el('p', 'sheet-note', 'Role settings are baselines. Previews are for new launches, subject to availability. Running sessions keep their settings.'));
      for (const role of ADVANCED) if (byRole.has(role)) details.append(renderRow(byRole.get(role)));
      container.append(details);
    }

    return {
      frame(next) {
        if (!Array.isArray(next?.roles) || !Array.isArray(next?.providers)) return;
        // An untouched dropdown follows the host (a sign-in can change the default); an edit stays.
        for (const [role, entry] of drafts) if (!entry.edited) drafts.delete(role);
        state = {
          roles: next.roles.filter(row => row && typeof row.role === 'string'),
          providers: next.providers.filter(entry => entry && typeof entry.backend === 'string'),
          launchProviders: Array.isArray(next.launchProviders) ? next.launchProviders : [],
        };
        render();
      },
      reply(answer) {
        const role = pending.get(answer?.reqId);
        if (role === undefined) return;
        pending.delete(answer.reqId);
        if (answer.ok !== true) {
          const message = typeof answer.message === 'string' ? answer.message : 'The model change failed.';
          errors.set(role, message);
          notice(message);
        } else {
          // The state frame the host sent first already shows the choice.
          drafts.delete(role);
        }
        render();
      },
      refresh() { return send({t: 'model-defaults-action', reqId: ++sequence, action: 'refresh'}); },
    };
  }

  window.niwaModelDefaultsView = Object.freeze({create});
})();
