/* viewer-lobby.js -- a workspace's sessions, artifacts and files, from its lobby link */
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
    return Number.isFinite(date.getTime()) ? (format ? format(date) : iso) : '';
  }

  function scheduleFormat(timeZone) {
    if (typeof timeZone !== 'string') return null;
    try {
      return new Intl.DateTimeFormat('en-GB', {
        dateStyle: 'medium', timeStyle: 'short', hourCycle: 'h23', timeZone,
      }).format;
    } catch (error) {
      // Keep the host's offset-bearing stamp if this browser doesn't know its zone.
      if (!(error instanceof RangeError)) throw error;
      return null;
    }
  }

  const stateLabels = new Map([
    ['needs-you', 'Needs you'], ['needs-emacs', 'Needs Emacs'],
    ['working', 'Working'], ['finished', 'Finished'],
  ]);

  // NAVIGATE opens a room in this tab as a history entry. ON-TAB hears
  // the tab shown, so a reload or Back comes back to it, and INITIAL-TAB
  // names the tab the entry asks for first.
  function create({state, send, el, notice, sessions, files, store, navigate,
                   onTab = () => {}, initialTab = () => null,
                   confirm = text => window.confirm(text)}) {
    const section = document.getElementById('lobby');
    const tabs = document.getElementById('lobby-tabs');
    const sessionsTab = document.getElementById('lobby-tab-sessions');
    const artifactsTab = document.getElementById('lobby-tab-artifacts');
    const filesTab = document.getElementById('lobby-tab-files');
    const sessionsPane = document.getElementById('lobby-sessions');
    const artifactsPane = document.getElementById('lobby-artifacts');
    const filesPane = document.getElementById('lobby-files');
    const list = document.getElementById('lobby-list');
    const empty = document.getElementById('lobby-empty');
    const omitted = document.getElementById('lobby-omitted');
    const schedules = document.getElementById('lobby-schedules');
    const scheduleHeading = document.getElementById('lobby-schedule-heading');
    const scheduleList = document.getElementById('lobby-schedule-list');
    const scheduleEmpty = document.getElementById('lobby-schedule-empty');
    const scheduleLegacyAcp = document.getElementById('lobby-schedule-legacy-acp');
    const gatewayStatus = document.getElementById('lobby-gateway');
    const ownerNotices = document.getElementById('lobby-notices');
    const noticeHeading = document.getElementById('lobby-notice-heading');
    const noticeGroups = document.getElementById('lobby-notice-groups');
    const waitingList = document.getElementById('lobby-needs-sessions');
    const needCount = document.getElementById('lobby-need-count');
    const title = document.getElementById('lobby-title');
    const projectsHeading = document.getElementById('lobby-projects');
    const cloneAction = document.getElementById('lobby-clone-action');
    const cloneDialog = document.getElementById('clone-project');
    const cloneUrl = document.getElementById('clone-project-url');
    const cloneSubmit = document.getElementById('clone-project-submit');
    const cloneStatus = document.getElementById('clone-project-status');
    const newButton = document.getElementById('lobby-new');
    const uploadButton = document.getElementById('files-upload');
    const createButtons = document.getElementById('lobby-store-create');
    const refresh = document.getElementById('lobby-refresh');
    const menuRefresh = document.getElementById('lobby-refresh-menu');
    const phone = window.matchMedia?.('(max-width:640px)');

    let active = false;
    // A host link's overview reuses this page: its notices and a project list.
    let hosted = false;
    // This lobby's opaque workspace key, as its listing names it.
    let tab = 'sessions';
    let requestSequence = 0;
    let cloneRequest = null;
    const opening = new Map();
    const sessionOpening = new Map();
    const deleting = new Map();
    const renaming = new Map();
    const scheduleActions = new Map();
    const noticeActions = new Map();
    let noticeCount = 0;
    let timeZone;
    // How many browsers are in each live session, by session id.
    let here = new Map();
    let shown = [];
    // The row menu open on a phone, kept open across pushed listings.
    let shownMenu = null;
    let hostTimeFormat = null;

    // The header already names the project, and the tabs, when shown,
    // stand in for this heading on screen; it labels the section for
    // assistive technology and heads a view link's tab-less list.
    function retitle() {
      title.textContent = {files: 'Files', artifacts: 'Artifacts'}[tab] || 'Sessions';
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
      else if (next === 'artifacts') tab = 'artifacts';
      else tab = 'sessions';
      sessionsTab.setAttribute('aria-selected', String(tab === 'sessions'));
      artifactsTab.setAttribute('aria-selected', String(tab === 'artifacts'));
      filesTab.setAttribute('aria-selected', String(tab === 'files'));
      sessionsPane.hidden = tab !== 'sessions';
      artifactsPane.hidden = tab !== 'artifacts';
      filesPane.hidden = tab !== 'files';
      retitle();
      if (tab === 'files') files.show();
      if (tab === 'artifacts') store.refresh();
      onTab(tab);
    }

    function reload() {
      if (hosted) send({t: 'host-refresh'});
      else if (tab === 'files') files.refresh();
      else if (tab === 'artifacts') store.refresh();
      else send({t: 'lobby-refresh'});
    }

    // On a phone Refresh sits in the header's ⋯ menu, not the lobby's head.
    function placeRefresh() {
      if (menuRefresh) menuRefresh.hidden = !(active && phone?.matches);
    }

    function openProject(row, button) {
      const reqId = ++requestSequence;
      opening.set(reqId, {id: row.id, button, label: button.textContent});
      button.disabled = true;
      button.textContent = 'Opening…';
      send({t: 'host-open', reqId, id: row.id});
    }

    function setClonePending(request, status) {
      cloneRequest = request;
      cloneUrl.readOnly = cloneSubmit.disabled = request !== null;
      cloneStatus.textContent = status;
    }

    document.getElementById('lobby-clone').addEventListener('click', () => cloneDialog.showModal());
    document.getElementById('clone-project-form').addEventListener('submit', event => {
      if (event.submitter?.value !== 'clone') return;
      event.preventDefault();
      if (!hosted || cloneAction.hidden || cloneRequest !== null) return;
      const reqId = ++requestSequence;
      setClonePending(reqId, 'Sending clone request…');
      send({t: 'host-clone', reqId, url: cloneUrl.value.trim()}).then(sent => {
        if (!sent && cloneRequest === reqId) setClonePending(null, 'Could not reach the host. Try again when connected.');
      });
    });

    function cloned(frame) {
      if (!hosted || cloneRequest === null || frame.reqId !== cloneRequest) return;
      if (frame.status === 'pending') {
        setClonePending(cloneRequest, 'Cloning on the host…');
      } else if (frame.status === 'done' && typeof frame.link === 'string') {
        setClonePending(null, 'Project cloned.');
        cloneUrl.value = '';
        if (cloneDialog.open) {
          cloneDialog.close();
          navigate(frame.link);
        } else {
          notice('Project cloned. Open it from Projects.');
          reload();
        }
      } else if (frame.status === 'failed') {
        const message = typeof frame.message === 'string' ? frame.message : 'The clone failed.';
        setClonePending(null, message);
        if (!cloneDialog.open) notice(message);
      }
    }

    function setOpening(id, pending) {
      for (const target of [list, waitingList]) {
        const row = Array.from(target.children).find(item => item.dataset.id === id);
        const button = row?.querySelector('.lobby-open');
        if (!button) continue;
        button.disabled = pending;
        button.textContent = pending ? 'Opening…' : 'Open';
      }
    }

    function openButton(row) {
      const pending = Array.from(sessionOpening.values()).includes(row.id);
      const button = el('button', 'btn quiet lobby-open', pending ? 'Opening…' : 'Open');
      button.type = 'button';
      button.disabled = pending;
      button.setAttribute('aria-label', `Open ${row.name || 'session'}`);
      button.addEventListener('click', () => {
        if (button.disabled) return;
        const reqId = ++requestSequence;
        sessionOpening.set(reqId, row.id);
        setOpening(row.id, true);
        send({t: 'open-session', reqId, id: row.id});
      });
      return button;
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
        button.disabled = true;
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

    function renderState(slot, value) {
      const label = value !== 'needs-emacs' || state.owner ? stateLabels.get(value) : undefined;
      slot.textContent = label || '';
      slot.dataset.state = label ? value : '';
      slot.hidden = !label;
    }

    function updateNeedCount() {
      const waiting = state.owner ? waitingList.children.length
        : state.writable ? shown.filter(row => row.state === 'needs-you').length : 0;
      const count = waiting + (state.owner ? noticeCount : 0);
      ownerNotices.hidden = !state.owner || !count;
      const text = count ? `${count} need you` : '';
      if (needCount.textContent !== text) needCount.textContent = text;
    }

    function showWaitingSessions() {
      if (state.owner) showRows(waitingList, shown.filter(row => row.state === 'needs-you'), row => {
        const item = el('li', 'lobby-row');
        item.append(el('span', 'lobby-name', row.name || 'Untitled'), openButton(row));
        return item;
      });
      updateNeedCount();
    }

    function renderRow(row) {
      const item = el('li', 'lobby-row');
      const main = el('div', 'lobby-main');
      const heading = el('div', 'lobby-row-title');
      heading.append(el('span', 'lobby-name', row.name || 'Untitled'));
      if (state.writable) {
        const chip = el('span', 'lobby-state-chip');
        renderState(chip, row.state);
        heading.append(chip);
      }
      main.append(heading);
      const meta = [age(row.updated)];
      if (row.shared === true) meta.push('shared');
      else if (row.live === true) meta.push('open in Emacs');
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
      if (row.preview) main.append(el('p', 'lobby-preview', row.preview));
      item.append(main);
      if (state.writable) {
        // On a phone this button covers the row: a tap on the row opens it.
        item.append(openButton(row));
      }
      if (state.owner) {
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
        // Rename and Delete lie in the row, and on a phone behind its ⋯ as
        // a popover placed beside it (viewer-sheets.css).
        const more = el('button', 'btn quiet lobby-more', '⋯');
        more.type = 'button';
        more.setAttribute('aria-label', `More actions for ${row.name || 'session'}`);
        const menu = el('span', 'lobby-row-menu');
        menu.popover = 'auto';
        more.popoverTargetElement = menu;
        menu.addEventListener('beforetoggle', event => {
          if (event.newState !== 'open') {
            if (shownMenu === menu) shownMenu = null;
            return;
          }
          shownMenu = menu;
          const at = more.getBoundingClientRect?.();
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
        menu.append(rename, button);
        item.append(more, menu);
      }
      return item;
    }

    function renderProject(row) {
      const item = el('li', 'lobby-row');
      const main = el('div', 'lobby-main');
      const name = row.project || row.id;
      main.append(el('span', 'lobby-name', name),
                  el('span', 'lobby-meta', row.running ? 'lobby running' : 'lobby not running'));
      item.append(main);
      // The host starts a recorded lobby that is not running before handing its link.
      const label = row.running ? 'Open' : 'Start';
      // Not a phone's whole-row overlay: Start has an effect, so it stays visible.
      const button = el('button', 'btn quiet', label);
      button.type = 'button';
      button.setAttribute('aria-label', `${label} ${name}`);
      button.addEventListener('click', () => openProject(row, button));
      restorePending(opening, row.id, button);
      item.append(button);
      return item;
    }

    function showNotices(frame) {
      const groups = active && state.owner && Array.isArray(frame.groups) ? frame.groups : [];
      noticeCount = groups.reduce((count, group) => count + group.notices.length, 0);
      const format = groups.length && scheduleFormat(timeZone);
      noticeHeading.textContent = format ? `Needs you · ${timeZone}` : 'Needs you';
      const labels = new Map([['open', 'Open'], ['open-in-emacs', 'Open in Emacs'],
        ['clear', 'Clear'], ['start', 'Start'],
        ['start-acp', 'Start with Claude Code (scoped API key and budget)'],
        ['start-gptel', 'Start with gptel'],
        ['dismiss', 'Dismiss'], ['release', 'Release'],
        ['publish', 'Publish'], ['discard', 'Discard proposal'], ['forge-approve', 'Approve'],
        ['forge-reconcile', 'Reconcile'], ['forge-close', 'Close without retry']]);
      noticeGroups.replaceChildren(...groups.map(({workspace, notices}) => {
        const group = el('div');
        group.append(el('h3', 'lobby-name', workspace || 'Unassigned repository'));
        const rows = el('ul', 'lobby-list');
        for (const row of notices) {
          const item = el('li', 'lobby-row');
          const main = el('div', 'lobby-main');
          const time = el('time', 'lobby-meta', scheduleTime(row.createdAt, format));
          time.dateTime = row.createdAt;
          main.append(time);
          for (const cause of row.causes) {
            main.append(el('div', 'lobby-notice-text', cause.text));
            const buttons = el('div');
            for (const action of cause.actions) {
              if (!labels.has(action)) continue;
              const label = labels.get(action);
              const button = el('button', 'btn quiet', label);
              button.type = 'button';
              button.setAttribute('aria-label', `${label}: ${cause.text}`);
              button.addEventListener('click', async () => {
                if (action === 'open-in-emacs') {
                  notice('In Emacs on the host, run M-x niwa-notices and choose Open.');
                  return;
                }
                if (button.disabled) return;
                const reqId = ++requestSequence;
                button.disabled = true;
                noticeActions.set(reqId, button);
                if (await send({t: 'notice-action', reqId, workspace, id: row.id,
                                cause: cause.key, action}) === false) {
                  noticeResult({reqId, message: 'Not connected; reconnect to act on this notice'});
                }
              });
              buttons.append(button);
            }
            const url = cause.changeRequestUrl;
            if (typeof url === 'string'
                && /^https:\/\/github\.com\/[a-zA-Z0-9-]+\/[a-zA-Z0-9._-]+\/pull\/[1-9][0-9]*$/.test(url)
                && !/\/\.\.?\//.test(url)) {
              const link = el('a', 'btn quiet', 'Open change request');
              link.href = url;
              link.target = '_blank';
              link.rel = 'noopener noreferrer';
              buttons.append(link);
            }
            main.append(buttons);
          }
          item.append(main);
          rows.append(item);
        }
        group.append(rows);
        return group;
      }));
      updateNeedCount();
    }

    function noticeResult(frame) {
      const button = noticeActions.get(frame.reqId);
      if (!button) return;
      noticeActions.delete(frame.reqId);
      button.disabled = false;
      if (frame.ok !== true) notice(frame.message || 'Notice action refused');
      else if (typeof frame.link === 'string') navigate(frame.link);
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
      main.append(el('span', 'lobby-meta', [row.eventTrigger || timing, row.status].filter(Boolean).join(' · ')));
      if (next) main.append(el('span', 'lobby-meta', `Next: ${next}`));
      if (expires) main.append(el('span', 'lobby-meta', `Expires: ${expires}`));
      if (row.lastOutcome) main.append(el('span', 'lobby-meta', `Last run: ${row.lastOutcome}`));
      if (row.legacyAcp === true) main.append(el('span', 'lobby-meta', 'Unrestricted until Claude Code self-test'));
      if (state.owner && typeof row.pauseReason === 'string') main.append(el('span', 'lobby-meta', row.pauseReason));
      if (row.eventTrigger && state.owner) {
        const counts = el('span', 'lobby-meta lobby-thread-counts');
        counts.hidden = true;
        main.append(counts);
      }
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

    function renderGateway(gateway) {
      const label = {up: 'up', down: 'down', missing: 'missing',
        unsupported: 'unsupported schema', unreadable: 'unreadable heartbeat'}[gateway?.state];
      const credentials = gateway?.credentials || [];
      gatewayStatus.hidden = !label && !credentials.length;
      gatewayStatus.replaceChildren();
      if (label) {
        const poll = scheduleTime(gateway.lastPoll, hostTimeFormat);
        const rejected = Number.isInteger(gateway.rejected) ? `${gateway.rejected} rejected` : 'Rejected count unavailable';
        gatewayStatus.append(el('div', 'lobby-meta',
          [`Gateway: ${label}`, poll && `Last poll: ${poll}`, rejected].filter(Boolean).join(' · ')));
      }
      for (const repo of gateway?.repositories || []) {
        const success = scheduleTime(repo.lastSuccess, hostTimeFormat);
        gatewayStatus.append(el('div', 'lobby-meta', [repo.repo,
          success && `Last success: ${success}`, repo.lastError && `Last error: ${repo.lastError}`,
          Number.isInteger(repo.rateRemaining) && `${repo.rateRemaining} requests remaining`,
        ].filter(Boolean).join(' · ')));
      }
      for (const credential of credentials) {
        gatewayStatus.append(el('div', 'lobby-meta',
          [`${credential.instance}: ${credential.role} credential`,
            `Expiry: ${credential.expiresAt}`, credential.status].filter(Boolean).join(' · ')));
      }
    }

    function patchDispatcher(frame) {
      if (!active || !state.owner) return;
      renderGateway(frame.gateway);
      const byId = Array.isArray(frame.threadCounts)
        ? new Map(frame.threadCounts.map(row => [row.id, row])) : null;
      for (const row of scheduleList.children) {
        const slot = row.querySelector('.lobby-thread-counts');
        if (!slot) continue;
        const counts = byId?.get(row.dataset.id);
        slot.hidden = !frame.gateway;
        slot.textContent = byId
          ? `${counts?.waiting ?? 0} waiting · ${counts?.running ?? 0} running · ${counts?.held ?? 0} held`
          : 'Thread counts unavailable';
      }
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
        item.dataset.id = data.id;
        return item;
      }));
      const replacing = id => Array.from(target.children).find(item => item.dataset.id === id);
      // An open row menu opens again on its new row, before focus returns to it.
      if (reopen) replacing(reopen)?.querySelector('.lobby-row-menu')?.showPopover();
      if (retain) replacing(row.dataset.id)?.querySelectorAll('button')[index]?.focus({preventScroll: true});
    }

    function show(frame) {
      timeZone = frame.timeZone;
      if (!active) {
        active = true;
        document.body.dataset.lobby = '';
        section.hidden = false;
        // The lobby is the way back from every room it opens, so it is
        // kept where those rooms list the others.
        sessions.rememberCurrent(`Lobby · ${frame.project || 'project'}`, true,
                                 state.owner && typeof frame.host === 'string' ? frame.host : null);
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
      shown = rows;
      showRows(list, rows, renderRow);
      showWaitingSessions();
      empty.hidden = rows.length > 0;
      const more = typeof frame.omitted === 'number' ? frame.omitted : 0;
      omitted.hidden = more === 0;
      omitted.textContent = more ? `${more} older sessions not shown.` : '';
      schedules.hidden = !Array.isArray(frame.schedules);
      const jobs = Array.isArray(frame.schedules) ? frame.schedules : [];
      hostTimeFormat = scheduleFormat(frame.timeZone);
      const format = jobs.length && hostTimeFormat;
      scheduleHeading.textContent = format ? `Schedules · ${frame.timeZone}` : 'Schedules';
      showRows(scheduleList, jobs, row => scheduleRow(row, format));
      scheduleLegacyAcp.hidden = !jobs.some(row => row.legacyAcp === true);
      if (state.owner) patchDispatcher(frame);
      else renderGateway(null);
      scheduleEmpty.hidden = jobs.length > 0;
    }

    function showHost(frame) {
      timeZone = frame.timeZone;
      if (!active) {
        active = hosted = true;
        document.body.dataset.lobby = '';
        document.body.dataset.host = '';
        section.hidden = false;
        placeRefresh();
      }
      document.title = `Host · ${frame.host || 'host'} · niwa`;
      // The header names the page; the list's heading follows the notices.
      title.textContent = 'Host overview';
      title.hidden = true;
      projectsHeading.hidden = false;
      tabs.hidden = true;
      newButton.hidden = true;
      cloneAction.hidden = frame.cloneEnabled !== true || !state.owner;
      schedules.hidden = true;
      const rows = Array.isArray(frame.projects) ? frame.projects : [];
      showRows(list, rows, renderProject);
      empty.textContent = 'No recorded projects on this host.';
      empty.hidden = rows.length > 0;
    }

    function patchSession(frame) {
      if (!active || !state.writable) return;
      const index = shown.findIndex(row => row.id === frame.id);
      if (index < 0) return;
      const item = list.children[index];
      if (Object.hasOwn(frame, 'wakeUp')) {
        shown[index].wakeUp = frame.wakeUp;
        renderWakeUp(item.querySelector('.lobby-wake-up'), frame.wakeUp);
      }
      if (Object.hasOwn(frame, 'lateDelivery')) {
        shown[index].lateDelivery = frame.lateDelivery;
        renderLateDelivery(item.querySelector('.lobby-late-delivery'), frame.lateDelivery);
      }
      if (Object.hasOwn(frame, 'state') && shown[index].state !== frame.state) {
        const wasWaiting = shown[index].state === 'needs-you';
        shown[index].state = frame.state;
        renderState(item.querySelector('.lobby-state-chip'), frame.state);
        if (wasWaiting !== (frame.state === 'needs-you')) showWaitingSessions();
      }
    }

    function opened(frame) {
      const request = opening.get(frame.reqId);
      if (!request && !sessionOpening.has(frame.reqId)) return;
      const id = sessionOpening.get(frame.reqId);
      opening.delete(frame.reqId);
      sessionOpening.delete(frame.reqId);
      if (frame.ok === true && typeof frame.link === 'string') {
        navigate(frame.link);
        return;
      }
      if (request) {
        request.button.disabled = false;
        request.button.textContent = request.label;
      } else setOpening(id, false);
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
      if (active && !hosted) showRows(list, shown, renderRow);
    }

    return Object.freeze({show, showHost, patchSession, patchDispatcher, opened, cloned, deleted, renamed, created, counts, select, scheduleResult,
                          showNotices, noticeResult,
                          disconnected: () => {
                            if (!active) return;
                            if (cloneRequest !== null) {
                              setClonePending(null, 'Connection lost. The clone may still finish; check Projects after reconnecting.');
                            }
                            for (const requests of [opening, sessionOpening, deleting, renaming, scheduleActions, noticeActions]) requests.clear();
                            shown.forEach((row, index) => {
                              if (row.state == null) return;
                              row.state = null;
                              const chip = list.children[index].querySelector('.lobby-state-chip');
                              if (chip) renderState(chip, null);
                            });
                            showWaitingSessions();
                            showNotices({});
                          },
                          tab: () => tab, active: () => active, host: () => hosted});
  }

  window.niwaLobbyView = Object.freeze({create, age});
})();
