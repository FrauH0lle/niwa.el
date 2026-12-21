/* viewer-lobby.js -- a workspace's sessions, artifacts, files and connections */
'use strict';

(() => {
  // Rough ages read faster than timestamps in a list of conversations.
  function age(seconds, now = Date.now()) {
    if (typeof seconds !== 'number') return '';
    const elapsed = Math.max(0, now / 1000 - seconds);
    if (elapsed < 60) return 'just now';
    if (elapsed < 3600) return `${Math.floor(elapsed / 60)}m ago`;
    if (elapsed < 86400) return `${Math.floor(elapsed / 3600)}h ago`;
    if (elapsed < 172800) return 'yesterday';
    if (elapsed < 604800) return `${Math.floor(elapsed / 86400)}d ago`;
    return new Date(seconds * 1000).toLocaleDateString(
      undefined, {month: 'short', day: 'numeric'});
  }

  function scheduleTime(iso, format) {
    if (typeof iso !== 'string') return '';
    const date = new Date(iso);
    return Number.isFinite(date.getTime()) ? format(date) : '';
  }

  // A row's secondary ACTIONS lie in the row, and on a phone behind its ⋯
  // as a popover placed beside it (viewer-sheets.css). ON-TOGGLE hears the
  // menu open and close.
  function rowMenu(el, label, actions, onToggle = () => {}) {
    const more = el('button', 'btn quiet lobby-more', '⋯');
    more.type = 'button';
    more.setAttribute('aria-label', label);
    const menu = el('span', 'lobby-row-menu');
    menu.popover = 'auto';
    more.popoverTargetElement = menu;
    menu.addEventListener('beforetoggle', event => {
      const open = event.newState === 'open';
      onToggle(menu, open);
      const at = open && more.getBoundingClientRect?.();
      if (!at) return;
      // Below the trigger, or above it in the window's lower half.
      const below = at.bottom < window.innerHeight / 2;
      menu.style.top = below ? `${at.bottom + 4}px` : 'auto';
      menu.style.bottom = below ? 'auto' : `${window.innerHeight - at.top + 4}px`;
      menu.style.right = `${document.documentElement.clientWidth - at.right}px`;
    });
    menu.addEventListener('click', () => {
      if (menu.matches?.(':popover-open')) menu.hidePopover();
    });
    menu.append(...actions);
    return [more, menu];
  }

  // NAVIGATE opens a room in this tab as a history entry. ON-TAB hears
  // the tab shown, so a reload or Back comes back to it, and INITIAL-TAB
  // names the tab the entry asks for first. CONNECTIONS-HEAD is an element
  // that heads the owner's Connections pane.
  function create({state, send, el, notice, sessions, files, store, navigate,
                   onTab = () => {}, initialTab = () => null,
                   confirm = text => window.confirm(text), confirmInSheet,
                   connectionsHead = null, refreshConnections = () => {}, touching = () => false}) {
    const section = document.getElementById('lobby');
    const tabs = document.getElementById('lobby-tabs');
    const sessionsTab = document.getElementById('lobby-tab-sessions');
    const artifactsTab = document.getElementById('lobby-tab-artifacts');
    const filesTab = document.getElementById('lobby-tab-files');
    const sessionsPane = document.getElementById('lobby-sessions');
    const artifactsPane = document.getElementById('lobby-artifacts');
    const filesPane = document.getElementById('lobby-files');
    const list = document.getElementById('lobby-list');
    const automatic = document.getElementById('lobby-automatic');
    const autoList = document.getElementById('lobby-auto-list');
    const empty = document.getElementById('lobby-empty');
    const omitted = document.getElementById('lobby-omitted');
    const schedules = document.getElementById('lobby-schedules');
    const scheduleList = document.getElementById('lobby-schedule-list');
    const scheduleEmpty = document.getElementById('lobby-schedule-empty');
    const title = document.getElementById('lobby-title');
    const newButton = document.getElementById('lobby-new');
    const uploadButton = document.getElementById('files-upload');
    const createButtons = document.getElementById('lobby-store-create');
    const refresh = document.getElementById('lobby-refresh');
    const menuRefresh = document.getElementById('lobby-refresh-menu');
    const phone = window.matchMedia?.('(max-width:640px)');

    let active = false;
    let connectionsStale = false;
    let tab = 'sessions';
    let requestSequence = 0;
    const opening = new Map();
    const deleting = new Map();
    const renaming = new Map();
    const scheduleActions = new Map();
    // How many browsers are in each live session, by session id.
    let here = new Map();
    let shown = [], autoRows = [];
    const sessionItems = new Map();
    // The row menu open on a phone, kept open across pushed listings.
    let shownMenu = null;
    let pointerDown = false;
    document.addEventListener('pointerdown', () => { pointerDown = true; }, true);
    for (const type of ['pointerup', 'pointercancel']) {
      document.addEventListener(type, () => { pointerDown = false; }, true);
    }
    let connectionsTab, connectionsPane, connectionList, addConnection, sheet, editing, request;
    // Installed connectors the host offers for a new connection.
    let connectors = [];

    // The header already names the project, and the tabs, when shown,
    // stand in for this heading on screen; it labels the section for
    // assistive technology and heads a view link's tab-less list.
    function retitle() {
      title.textContent = {files: 'Files', artifacts: 'Artifacts', connections: 'Connections'}[tab] || 'Sessions';
      newButton.hidden = !state.owner || tab !== 'sessions';
      uploadButton.hidden = tab !== 'files';
      createButtons.hidden = tab !== 'artifacts';
    }

    // Project files are a full-link feature; a view link sees sessions and
    // artifacts only.
    function filesAllowed() {
      return Boolean(state.writable);
    }

    function select(next) {
      if (next === 'files' && filesAllowed()) tab = 'files';
      else if (next === 'connections' && state.owner) tab = 'connections';
      else if (next === 'artifacts') tab = 'artifacts';
      else tab = 'sessions';
      sessionsTab.setAttribute('aria-selected', String(tab === 'sessions'));
      artifactsTab.setAttribute('aria-selected', String(tab === 'artifacts'));
      filesTab.setAttribute('aria-selected', String(tab === 'files'));
      sessionsPane.hidden = tab !== 'sessions';
      artifactsPane.hidden = tab !== 'artifacts';
      filesPane.hidden = tab !== 'files';
      if (connectionsTab) {
        connectionsTab.setAttribute('aria-selected', String(tab === 'connections'));
        connectionsPane.hidden = tab !== 'connections';
      }
      retitle();
      if (tab === 'files') files.show();
      if (tab === 'artifacts') store.refresh();
      if (tab === 'connections') reload();
      onTab(tab);
    }

    function reload() {
      if (tab === 'files') files.refresh();
      else if (tab === 'artifacts') store.refresh();
      else if (tab === 'connections' && state.owner) {
        send({t: 'connections-refresh'});
        refreshConnections();
      }
      else send({t: 'lobby-refresh'});
    }

    // On a phone Refresh sits in the header's ⋯ menu, not the lobby's head.
    function placeRefresh() {
      if (menuRefresh) menuRefresh.hidden = !(active && phone?.matches);
    }

    function open(row, button) {
      // Keep the task in the focus order while the host resumes it.
      if (button.ariaDisabled === 'true') return;
      const reqId = ++requestSequence;
      opening.set(reqId, {id: row.id, button, label: button.textContent});
      button.ariaDisabled = 'true';
      button.textContent = 'Opening…';
      send({t: 'open-session', reqId, id: row.id});
    }

    function remove(row, button) {
      const name = row.name || 'Untitled';
      if (!confirm(`Delete ${name}? Its saved conversation is gone for good.`)) return;
      const reqId = ++requestSequence;
      deleting.set(reqId, {id: row.id, button});
      button.disabled = true;
      send({t: 'delete-session', reqId, id: row.id});
    }

    // Listings and presence updates replace rows before their replies can arrive.
    function restorePending(requests, id, button) {
      for (const request of requests.values()) {
        if (request.id !== id) continue;
        button.disabled = request.button.disabled;
        button.ariaDisabled = request.button.ariaDisabled;
        button.textContent = request.button.textContent;
        request.button = button;
        break;
      }
    }

    function renderWakeUp(slot, wakeUp) {
      slot.replaceChildren();
      if (typeof wakeUp?.due !== 'string' || typeof wakeUp.label !== 'string') return;
      const more = wakeUp.count > 1 ? ` +${wakeUp.count - 1}` : '';
      const badge = el('time', '', `◷ ${wakeUp.label}${more}`);
      badge.dateTime = wakeUp.due;
      badge.title = `Next wake-up: ${wakeUp.due.replace('T', ' ')}`;
      slot.append(badge);
    }

    function renderLateDelivery(slot, notice) {
      slot.textContent = typeof notice === 'string' ? notice : '';
      slot.title = slot.textContent;
    }

    function renderRow(row) {
      if (row.heading) {
        const divider = el('li', '', '');
        divider.append(el('h3', 'lobby-empty', row.heading));
        return divider;
      }
      const item = el('li', 'lobby-row');
      sessionItems.set(row.id, {row, item});
      const main = el('div', 'lobby-main');
      const name = row.name || 'Untitled';
      const label = state.owner && row.kind === 'workspace' ? 'Workspace chat'
        : state.owner && row.kind === 'task' ? `Task · ${name}` : name;
      main.append(el('span', 'lobby-name', label));
      const meta = [age(row.updated)];
      if (typeof row.origin === 'string') meta.push(row.origin.startsWith('Inbox · ') ? `via ${row.origin.slice(8)}` : `from ${row.origin}`);
      if (row.shared === true) meta.push('shared');
      else if (row.live === true) meta.push('active on host');
      if (here.get(row.id)) meta.push(`${here.get(row.id)} here`);
      // One line on a phone, the wake-up after the meta; grid rows when wider.
      const facts = el('span', 'lobby-facts');
      facts.append(el('span', 'lobby-meta', meta.filter(Boolean).join(' · ')));
      main.append(facts);
      if (state.writable) {
        const wakeUp = el('span', 'lobby-meta lobby-wake-up');
        const lateDelivery = el('span', 'lobby-meta lobby-late-delivery');
        renderWakeUp(wakeUp, row.wakeUp);
        renderLateDelivery(lateDelivery, row.lateDelivery);
        facts.append(wakeUp);
        main.append(lateDelivery);
      }
      // A task's report takes the preview's line: its open question first.
      const text = value => (typeof value === 'string' && value ? value : '');
      const question = row.report?.needsYou === true && text(row.report.question);
      const line = question ? `Needs you: ${question}`
        : [text(row.report?.state), text(row.report?.summary)].filter(Boolean).join(' · ') || row.preview;
      if (line) main.append(el('p', question ? 'lobby-preview lobby-needs-you' : 'lobby-preview', line));
      item.append(main);
      if (state.writable) {
        // On a phone this button covers the row: a tap on the row opens it.
        const button = el('button', 'btn quiet lobby-open', 'Open');
        button.type = 'button';
        button.setAttribute('aria-label', `Open ${label}`);
        button.addEventListener('click', () => open(row, button));
        restorePending(opening, row.id, button);
        item.append(button);
      }
      // The chat's placeholder has nothing to rename or delete until it is opened.
      if (state.owner && row.id !== 'workspace-chat') {
        const rename = el('button', 'btn quiet', 'Rename');
        rename.type = 'button';
        rename.setAttribute('aria-label', `Rename ${row.name || 'session'}`);
        rename.addEventListener('click', () => {
          const name = window.prompt('Session name', row.name || '');
          if (!name?.trim()) return;
          const reqId = ++requestSequence;
          renaming.set(reqId, {id: row.id, button: rename});
          rename.disabled = true;
          send({t: 'rename-session', reqId, id: row.id, name: name.trim()});
        });
        restorePending(renaming, row.id, rename);
        const button = el('button', 'btn quiet danger', 'Delete');
        button.type = 'button';
        button.setAttribute('aria-label', `Delete ${row.name || 'session'}`);
        button.addEventListener('click', () => remove(row, button));
        restorePending(deleting, row.id, button);
        item.append(...rowMenu(el, `More actions for ${row.name || 'session'}`, [rename, button], (menu, open) => {
          if (open) shownMenu = menu;
          else if (shownMenu === menu) shownMenu = null;
        }));
      }
      return item;
    }

    function scheduleRow(row, format) {
      const item = el('li', 'lobby-row');
      const main = el('div', 'lobby-main');
      const name = row.name || row.id;
      const once = scheduleTime(row.onceAt, format);
      const next = scheduleTime(row.nextRun, format);
      const expires = scheduleTime(row.expiresAt, format);
      const timing = [row.timing, once].filter(Boolean).join(', ');
      main.append(el('span', 'lobby-name', name));
      main.append(el('span', 'lobby-meta', [timing, row.status].filter(Boolean).join(' · ')));
      if (next) main.append(el('span', 'lobby-meta', `Next: ${next}`));
      if (expires) main.append(el('span', 'lobby-meta', `Expires: ${expires}`));
      if (row.lastOutcome) main.append(el('span', 'lobby-meta', `Last run: ${row.lastOutcome}`));
      item.append(main);
      if (state.owner && (row.status === 'active' || row.status === 'paused')) {
        const action = row.status === 'active' ? 'pause' : 'resume';
        const label = action === 'pause' ? 'Pause' : 'Resume';
        const button = el('button', 'btn quiet', label);
        button.type = 'button';
        button.dataset.schedule = row.id;
        button.setAttribute('aria-label', `${label} ${name}`);
        button.setAttribute('aria-disabled', String(scheduleActions.has(row.id)));
        button.addEventListener('click', async () => {
          if (scheduleActions.has(row.id)) return;
          const reqId = ++requestSequence;
          scheduleActions.set(row.id, reqId);
          button.setAttribute('aria-disabled', 'true');
          if (!await send({t: 'schedule-action', action, id: row.id, reqId})) {
            scheduleResult({reqId, ok: false, message: 'Schedule action not sent. Reconnect and try again.'});
          }
        });
        item.append(button);
      }
      return item;
    }

    function scheduleResult(frame) {
      for (const [id, reqId] of scheduleActions) {
        if (reqId !== frame.reqId) continue;
        scheduleActions.delete(id);
        scheduleList.querySelector(`[data-schedule="${CSS.escape(id)}"]`)?.setAttribute('aria-disabled', 'false');
        if (frame.ok !== true) notice(frame.message || 'The schedule could not be changed.');
        break;
      }
    }

    function setupConnections() {
      connectionsTab = el('button', 'lobby-tab', 'Connections');
      connectionsTab.id = 'lobby-tab-connections';
      connectionsTab.type = 'button';
      connectionsTab.setAttribute('role', 'tab');
      connectionsTab.setAttribute('aria-selected', 'false');
      connectionsTab.setAttribute('aria-controls', 'lobby-connections');
      connectionsTab.addEventListener('click', () => select('connections'));
      tabs.append(connectionsTab);
      connectionsPane = el('div');
      connectionsPane.id = 'lobby-connections';
      connectionsPane.setAttribute('role', 'tabpanel');
      connectionsPane.setAttribute('aria-labelledby', connectionsTab.id);
      connectionsPane.hidden = true;
      connectionList = el('ul', 'lobby-list');
      addConnection = el('button', 'btn quiet', '+ Add connection');
      addConnection.type = 'button';
      addConnection.id = 'connection-add';
      addConnection.addEventListener('click', () => openAdd());
      connectionsPane.append(...(connectionsHead ? [connectionsHead] : []), addConnection, connectionList);
      section.append(connectionsPane);
    }

    const changeText = changes => (changes || []).map(({label, from, to}) => `${label}: ${from} → ${to}`);
    const connectionTitle = row => row.create ? 'Add connection' : [row.name, row.connector, row.version].filter(Boolean).join(' · ');
    function connections(rows, installed, restricted) {
      if (!connectionList || !state.owner || !Array.isArray(rows)) return;
      connectors = Array.isArray(installed) ? installed : [];
      addConnection.hidden = Boolean(restricted);
      connectionsTab.textContent = rows.some(row => row.pending || row.error) ? 'Connections •' : 'Connections';
      showRows(connectionList, rows.map(row => ({...row, id: row.name})), row => {
        const item = el('li', 'lobby-row');
        const open = el('button', 'btn quiet lobby-main');
        open.type = 'button';
        open.append(el('span', 'lobby-name', connectionTitle(row)),
                    el('span', 'lobby-meta', row.error || (row.pending ? 'Settings pending' : row.status)));
        open.addEventListener('click', () => openConnection(row));
        item.append(open);
        return item;
      });
      if (!rows.length) {
        connectionList.append(el('li', 'lobby-empty', restricted ? 'No connections yet. The host owner adds them.'
          : connectors.length ? 'No connections yet.'
          : 'No connections. The host admin must install a connector first.'));
      }
      if (sheet?.open && editing?.row.create) {
        // Keep the draft when the host's connector description changed under it.
        const latest = connectors.find(c => c.name === editing.row.connector);
        if (editing.row.connector && !request && latest?.schema !== editing.row.schema) {
          openAdd(latest?.name, editing.draft(), 'The connector changed on the host. Review the form.');
        }
      } else if (sheet?.open && editing) {
        const latest = rows.find(row => row.name === editing.row.name);
        if (!latest) sheet.close();
        else if (typeof latest.rev === 'string' && latest.rev !== editing.row.rev) {
          openConnection(latest, 'Changed in Emacs. Reloaded.');
        }
      }
    }

    // A new connection is a draft row built from the installed connector's description.
    function openAdd(name, draft = {name: '', values: {}}, message) {
      const connector = connectors.find(c => c.name === name) || connectors[0];
      openConnection(connector
        ? {...connector, create: true, connector: connector.name, name: draft.name, values: draft.values,
           status: 'Saving enables the connection. It watches from now under these rules.'}
        : {create: true, status: 'No connectors are installed. Ask the host admin to install one.'}, message);
    }

    function openConnection(row, message) {
      if (!sheet?.open) {
        sheet?.remove();
        sheet = el('dialog', 'sheet');
        sheet.id = 'connection-sheet';
        sheet.setAttribute('aria-labelledby', 'connection-title');
        section.append(sheet);
      }
      const form = el('form', 'sheet-form');
      form.method = 'dialog';
      const heading = el('h2', 'sheet-title', connectionTitle(row));
      heading.id = 'connection-title';
      const status = el('p', 'sheet-note', row.error || message || row.status);
      status.setAttribute('role', 'status');
      const button = (label, action, css = 'btn quiet') => {
        const node = el('button', css, label);
        node.type = 'button';
        node.addEventListener('click', action);
        return node;
      };
      const close = button('×', () => sheet.close(), 'sheet-close');
      close.setAttribute('aria-label', 'Close connection settings');
      form.append(close, heading, status);
      const actions = el('div', 'sheet-actions');
      const cancel = button('Close', () => sheet.close());
      const values = Object.assign(Object.create(null), row.values);
      const fresh = {row, status};
      editing = fresh;
      let nameInput;
      if (row.create && row.connector) {
        const pick = el('select', 'sheet-input');
        pick.id = 'connection-connector';
        for (const c of connectors) {
          const option = el('option', '', [c.name, c.version].filter(Boolean).join(' '));
          option.value = c.name;
          pick.append(option);
        }
        pick.value = row.connector;
        pick.addEventListener('change', () => openAdd(pick.value, {name: nameInput.value, values: {}}));
        const pickLabel = el('label', 'sheet-label', 'Connector');
        pickLabel.htmlFor = pick.id;
        nameInput = el('input', 'sheet-input');
        nameInput.id = 'connection-name';
        nameInput.required = true;
        nameInput.pattern = '[A-Za-z0-9][A-Za-z0-9_.\\-]*';
        nameInput.setAttribute('autocapitalize', 'off');
        nameInput.setAttribute('autocorrect', 'off');
        nameInput.spellcheck = false;
        nameInput.value = row.name || '';
        nameInput.addEventListener('input', () => dismiss?.());
        const nameLabel = el('label', 'sheet-label', 'Connection name');
        nameLabel.htmlFor = nameInput.id;
        form.append(pickLabel, pick, nameLabel, nameInput,
                    el('span', 'sheet-hint', 'A new name for this workspace. Letters, digits, ".", "_" or "-".'));
        fresh.draft = () => ({name: nameInput.value, values: {...values}});
      }
      let dismiss, pending;
      async function act(trigger, action, extra = {}) {
        if (request || dismiss || !sheet.open) return;
        const target = row.create
          ? {action: action === 'save' ? 'create' : action, name: nameInput.value, connector: row.connector, schema: row.schema}
          : {action, name: row.name, rev: row.rev};
        const frame = {t: 'connection-action', reqId: ++requestSequence, ...target, ...extra};
        const label = trigger.textContent;
        request = {frame, trigger, label, editing: fresh, confirm: offer => {
          if (action === 'save' && extra.values !== row.values && JSON.stringify(extra.values) !== JSON.stringify(values)) {
            status.textContent = 'The draft changed. Save it again to review the current changes.';
            return;
          }
          dismiss = confirmInSheet(actions, trigger, [...changeText(offer.changes), offer.disclosure].join('\n'),
                                   'Accept and save', () => act(trigger, action, {...extra, accept: offer.digest}),
                                   () => { dismiss = null; });
        }};
        trigger.setAttribute('aria-disabled', 'true');
        if (action === 'test') trigger.textContent = 'Testing…';
        if (!await send(frame)) connectionResult({reqId: frame.reqId, message: 'Not sent. Reconnect and try again.'});
      }
      const draft = () => ({values: {...values}});
      const test = button('Test connection', () => { if (form.reportValidity()) act(test, 'test', draft()); });
      const save = button('Save', () => { if (form.reportValidity()) act(save, 'save', draft()); }, 'btn');
      const changed = () => {
        dismiss?.();
        save.disabled = !row.create && JSON.stringify(values) === JSON.stringify(row.values);
        if (pending) pending.disabled = !save.disabled;
      };
      function field({key, label = key, help, type, items, required, minimum, default: fallback, secret},
                     source = values, write = (value, reset) => { if (reset) delete values[key]; else values[key] = value; },
                     choices, resettable = true) {
        const caption = el('label', 'sheet-label', label);
        form.append(caption);
        if (secret || (!choices && !['string', 'text', 'integer', 'boolean', 'array'].includes(type))) {
          form.append(el('p', 'sheet-note', secret ? 'Read only by the connector. Never stored in Niwa.' : 'Edit in Emacs.'));
        } else {
          const input = el(choices ? 'select' : type === 'text' ? 'textarea' : 'input', type === 'boolean' ? '' : 'sheet-input');
          const id = `connection-field-${form.children.length}`;
          input.id = id;
          caption.htmlFor = id;
          if (choices) {
            // A default the host does not offer must not look selected.
            if (fallback == null || !choices.some(([value]) => value === fallback)) {
              input.append(el('option', '', 'Choose…'));
              input.firstChild.value = '';
              input.required = true;
            }
            for (const [value, name] of choices) {
              const option = el('option', '', name);
              option.value = value;
              input.append(option);
            }
          } else if (type === 'boolean') {
            input.type = 'checkbox';
            caption.prepend(input);
            caption.style.minHeight = '44px';
          } else {
            if (type === 'integer') { input.inputMode = 'numeric'; input.pattern = '[0-9]*'; }
            input.setAttribute('autocapitalize', 'off');
            input.setAttribute('autocorrect', 'off');
            input.spellcheck = false;
            input.required = Boolean(required && fallback == null);
            input.placeholder = Array.isArray(fallback) ? fallback.join(', ') : fallback ?? '';
          }
          if (type !== 'boolean') form.append(input);
          const reset = button('Reset to default', () => { write(undefined, true); paint(false); changed(); });
          const paint = explicit => {
            reset.hidden = !explicit;
            if (type === 'boolean') input.checked = (explicit ? source[key] : fallback) === true;
            else input.value = explicit ? (Array.isArray(source[key]) ? source[key].join(', ') : source[key]) : choices ? fallback : '';
            if (choices && input.selectedIndex < 0) input.value = '';
          };
          paint(Object.hasOwn(source, key));
          input.addEventListener('input', () => {
            const number = text => /^\d+$/.test(text) && Number.isSafeInteger(Number(text)) ? Number(text) : text;
            const text = input.value;
            const empty = !choices && type !== 'boolean' && type !== 'array' && text === '';
            write(type === 'boolean' ? input.checked : type === 'integer' ? number(text)
              : type === 'array' ? text.split(/[,\s]+/).filter(Boolean).map(items === 'integer' ? number : x => x) : text, empty);
            reset.hidden = empty;
            changed();
          });
          if (resettable) form.append(reset);
        }
        const hint = [help, minimum != null && `At least ${minimum}.`].filter(Boolean).join(' ');
        if (hint) form.append(el('span', 'sheet-hint', hint));
      }
      // A workspace owner may only pause and change who may start tasks; the host owner reviews the rest.
      if (row.pending && !row.restricted) {
        pending = el('fieldset');
        pending.append(el('legend', '', 'Unaccepted settings'), el('p', 'sheet-note', 'Current permissions are unchanged.'),
                       ...changeText(row.pending).map(text => el('p', 'sheet-note', text)));
        const accept = button('Accept', () => act(accept, 'save', {values: row.values}));
        pending.append(accept);
        if (row.canKeep) {
          const keep = button('Keep current', () => act(keep, 'keep'));
          pending.append(keep);
        }
        form.append(pending);
      }
      if (row.fields) {
        if (row.restricted) form.append(el('p', 'sheet-note', 'These decide who may start tasks. The host owner manages the other settings.'));
        (row.restricted ? row.fields.filter(spec => spec.admission) : row.fields)
          .forEach(spec => field(spec, values, undefined, spec.choices?.map(value => [value, value])));
        if (!row.restricted) {
          const permissions = [['draft_only', 'Draft only'], ['reviewed', 'Reviewed'], ['allow', 'Allow']];
          const section = (name, key) => (value, reset) => {
            const next = {...values[name]};
            if (reset) delete next[key]; else next[key] = value;
            if (Object.keys(next).length) values[name] = next; else delete values[name];
          };
          const inbox = {...row.inbox, ...values.inbox};
          const matcher = object => Object.entries(object).map(([key, value]) => `${key} = ${JSON.stringify(value)}`).join(' · ');
          if (inbox.start_rules?.length) form.append(el('h3', 'sheet-title', 'Start rules'));
          inbox.start_rules?.forEach((rule, i, rules) => field(
            {key: 'reply_permission', label: rule.name, help: matcher(rule.when), default: 'inherit'}, rule,
            value => section('inbox', 'start_rules')((values.inbox?.start_rules || rules)
              .map((r, j) => i === j ? {...r, reply_permission: value} : r)), [['inherit', 'Inherit'], ...permissions], false));
          for (const [key, label] of [['follow_up_when', 'Follow-ups'], ['close_when', 'Close'], ['notify_owner_when', 'Notify owner']]) {
            if (inbox[key]) form.append(el('p', 'sheet-hint', `${label}: ${matcher(inbox[key])} (edit matchers in Emacs)`));
          }
          for (const [key, label, type, minimum] of [['semantic', 'Semantic criterion', 'string'], ['inactivity_seconds', 'Inactivity (seconds)', 'integer', 1]]) {
            field({key, label, type, minimum, default: row.inbox?.[key]}, values.inbox || {}, section('inbox', key));
          }
          // Absent means the host default; untouched, the select writes no override.
          field({key: 'on_new_thread', label: 'New threads',
                 help: 'With Ask router, Workspace chat also routes incoming work.',
                 default: row.inbox?.on_new_thread || 'start_task'},
                values.inbox || {}, section('inbox', 'on_new_thread'), [['start_task', 'Start task'], ['ask_router', 'Ask router']]);
          field({key: 'reply_permission', label: 'Reply permission', default: row.outbox?.reply_permission || 'draft_only'},
                values.outbox || {}, section('outbox', 'reply_permission'), permissions);
          // Only a connector that reports it can publish gets the setting; one already set stays visible.
          if (row.canPublish === true || values.outbox?.publish_permission) {
            field({key: 'publish_permission', label: 'Draft pull request permission',
                   help: 'Reviewed asks you to approve each draft pull request. Allow opens and updates draft pull requests without asking. Drafts only; Niwa never merges.',
                   default: row.outbox?.publish_permission || 'reviewed'},
                  values.outbox || {}, section('outbox', 'publish_permission'), [['reviewed', 'Reviewed'], ['allow', 'Allow']]);
          }
          field({key: 'reply_guidance', label: 'Public reply guidance', type: 'text', default: row.outbox?.reply_guidance},
                values.outbox || {}, section('outbox', 'reply_guidance'));
        }
        changed();
        actions.append(...(row.restricted ? [save] : [test, save]));
      }
      // Pausing stops watching and keeps the connection, its settings and its history.
      if (!row.create && typeof row.rev === 'string' && typeof row.enabled === 'boolean') {
        const pause = button(row.enabled ? 'Pause' : 'Resume', () => act(pause, row.enabled ? 'pause' : 'resume'));
        actions.append(pause);
      }
      actions.append(cancel);
      form.append(actions);
      sheet.replaceChildren(form);
      if (!sheet.open) sheet.showModal();
      else sheet.scrollTop = 0;
    }

    function connectionResult(frame) {
      if (!state.owner || frame.reqId !== request?.frame.reqId) return;
      const current = request;
      request = null;
      if (!sheet?.open || current.editing !== editing) return;
      current.trigger.setAttribute('aria-disabled', 'false');
      current.trigger.textContent = current.label;
      if (frame.accept) current.confirm(frame.accept);
      else if (frame.test) {
        const {ok, account, canRead, canPost, credentialIsolation, error} = frame.test;
        editing.status.textContent = ok ? `✓ ${account || 'Configured'} · read ${canRead === null ? 'unknown' : canRead ? '✓' : '✗'} · post ${canPost ? '✓' : '✗'} · ${credentialIsolation}` : `✗ ${error}`;
      } else if (frame.ok) sheet.close();
      else editing.status.textContent = frame.message || 'The connection could not be changed.';
    }

    // A pushed listing must not drop keyboard focus or scroll a phone to the new button.
    function showRows(target, rows, render) {
      const focused = document.activeElement;
      const row = focused?.closest?.('li');
      const retain = row?.parentElement === target;
      const index = retain ? Array.from(row.querySelectorAll('button')).indexOf(focused) : -1;
      const menuRow = shownMenu?.parentElement;
      const reopen = menuRow?.parentElement === target ? menuRow.dataset.id : null;
      target.replaceChildren(...rows.map(data => {
        const item = render(data);
        if (data.id) item.dataset.id = data.id;
        return item;
      }));
      // A promoted session has already moved from Automatic into the main list.
      const replacing = id => target === autoList ? sessionItems.get(id)?.item
        : Array.from(target.children).find(item => item.dataset.id === id);
      // An open row menu opens again on its new row, before focus returns to it.
      if (reopen) {
        const item = replacing(reopen);
        const bounds = item?.getBoundingClientRect();
        if (bounds && (bounds.bottom <= 0 || bounds.top >= window.innerHeight)) {
          // A promotion can move the trigger several screens. Never undo a drag.
          if (pointerDown || touching() || item.parentElement === target) return;
          item.scrollIntoView({block: 'nearest', behavior: 'instant'});
        }
        item?.querySelector('.lobby-row-menu')?.showPopover();
      }
      if (retain) replacing(row.dataset.id)?.querySelectorAll('button')[index]?.focus({preventScroll: true});
    }

    function show(frame) {
      if (connectionsStale) {
        connectionsStale = false;
        if (tab === 'connections') reload();
      }
      if (!active) {
        active = true;
        if (state.owner) setupConnections();
        document.body.dataset.lobby = '';
        section.hidden = false;
        // The lobby is the way back from every room it opens, so it is
        // kept where those rooms list the others.
        sessions.rememberCurrent(`Lobby · ${frame.project || 'project'}`, true);
        placeRefresh();
        const wanted = initialTab();
        if (wanted && wanted !== tab) select(wanted);
      }
      const project = typeof frame.project === 'string' && frame.project ? frame.project : null;
      document.title = project ? `${project} · niwa` : 'niwa';
      tabs.hidden = false;
      filesTab.hidden = !filesAllowed();
      retitle();
      const rows = Array.isArray(frame.sessions) ? frame.sessions : [];
      autoRows = rows.filter(row => row.sessionOrigin === 'auto');
      shown = rows.filter(row => row.sessionOrigin !== 'auto');
      if (state.owner && shown.some(row => row.kind === 'workspace' || row.kind === 'task')) {
        const workspaces = shown.filter(row => row.kind === 'workspace');
        const tasks = shown.filter(row => row.kind === 'task');
        const sessions = shown.filter(row => row.kind !== 'workspace' && row.kind !== 'task');
        shown = [...workspaces, ...(tasks.length ? [{heading: 'Tasks'}, ...tasks] : []),
                 ...(sessions.length ? [{heading: 'Sessions'}, ...sessions] : [])];
      }
      showSessions();
      empty.hidden = rows.length > 0;
      const more = typeof frame.omitted === 'number' ? frame.omitted : 0;
      omitted.hidden = more === 0;
      omitted.textContent = more ? `${more} older sessions not shown.` : '';
      schedules.hidden = !Array.isArray(frame.schedules);
      const jobs = Array.isArray(frame.schedules) ? frame.schedules : [];
      // Capture the browser's current zone on each listing, not at page load.
      const format = jobs.length && new Intl.DateTimeFormat('en-GB', {
        dateStyle: 'medium', timeStyle: 'short', hourCycle: 'h23',
      }).format;
      showRows(scheduleList, jobs, row => scheduleRow(row, format));
      scheduleEmpty.hidden = jobs.length > 0;
    }

    function showSessions() {
      sessionItems.clear();
      showRows(list, shown, renderRow);
      showRows(autoList, autoRows, renderRow);
      automatic.hidden = !autoRows.length;
    }

    function patchSession(frame) {
      if (!active || !state.writable) return;
      const entry = sessionItems.get(frame.id);
      if (!entry) return;
      const {row, item} = entry;
      if (Object.hasOwn(frame, 'wakeUp')) {
        row.wakeUp = frame.wakeUp;
        renderWakeUp(item.querySelector('.lobby-wake-up'), frame.wakeUp);
      }
      if (Object.hasOwn(frame, 'lateDelivery')) {
        row.lateDelivery = frame.lateDelivery;
        renderLateDelivery(item.querySelector('.lobby-late-delivery'), frame.lateDelivery);
      }
    }

    function opened(frame) {
      const pending = opening.get(frame.reqId);
      if (!pending) return;
      const {button, label} = pending;
      opening.delete(frame.reqId);
      if (frame.ok === true && typeof frame.link === 'string') {
        navigate(frame.link);
        return;
      }
      button.ariaDisabled = null;
      button.textContent = label;
      notice(typeof frame.message === 'string' ? frame.message
             : 'The session could not be opened.');
    }

    // A deletion's success arrives as a fresh listing for every guest.
    function deleted(frame) {
      const button = deleting.get(frame.reqId)?.button;
      if (!button) return;
      deleting.delete(frame.reqId);
      if (frame.ok === true) return;
      button.disabled = false;
      notice(typeof frame.message === 'string' ? frame.message
             : 'The session could not be deleted.');
    }

    function renamed(frame) {
      const button = renaming.get(frame.reqId)?.button;
      if (!button) return;
      renaming.delete(frame.reqId);
      button.disabled = false;
      if (frame.ok !== true) notice(frame.message || 'The session could not be renamed.');
    }

    // A session created from the lobby is joined straight away; its
    // refusal is already reported by the request notice.
    function created(frame) {
      if (active && frame.ok === true && typeof frame.link === 'string') {
        navigate(frame.link);
      }
    }

    newButton.addEventListener('click', () => {
      sessions.openNewSession('Starts a separate session in this project.');
    });
    refresh.addEventListener('click', reload);
    menuRefresh?.addEventListener('click', reload);
    phone?.addEventListener('change', placeRefresh);
    sessionsTab.addEventListener('click', () => select('sessions'));
    artifactsTab.addEventListener('click', () => select('artifacts'));
    filesTab.addEventListener('click', () => select('files'));
    // A phone tab returning to the foreground is the moment the list may
    // be stale: sessions were opened or created while it slept.
    document.addEventListener('visibilitychange', () => {
      if (active && document.visibilityState === 'visible') reload();
    });

    function counts(entries) {
      if (!Array.isArray(entries)) return;
      here = new Map(entries.filter(entry => entry && typeof entry.id === 'string')
        .map(entry => [entry.id, entry.n]));
      if (active) showSessions();
    }

    return Object.freeze({show, patchSession, open, opened, deleted, renamed, created, counts, select, scheduleResult,
                          connections, connectionResult, reload,
                          disconnected: () => {
                            connectionsStale = tab === 'connections';
                            if (request) connectionResult({reqId: request.frame.reqId, message: 'Disconnected. Try again after reconnecting.'});
                            for (const requests of [opening, deleting, renaming, scheduleActions]) requests.clear();
                          },
                          tab: () => tab, active: () => active});
  }

  window.niwaLobbyView = Object.freeze({create, age, rowMenu});
})();
