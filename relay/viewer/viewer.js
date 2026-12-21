/* viewer.js -- niwa viewer: dependency-free sealed collaboration guest */
'use strict';

(() => {
  const transcript = document.getElementById('transcript');
  const emptyState = document.getElementById('empty-state');
  const connection = document.getElementById('connection');
  const notice = document.getElementById('notice');
  const attention = document.getElementById('attention');
  const liveButton = document.getElementById('live-button');
  const dock = document.querySelector('.dock');
  const composer = document.getElementById('composer');
  const composerInput = document.getElementById('composer-input');
  document.addEventListener('click', window.niwaTranscriptRenderer.messageAction);
  const queueState = document.getElementById('queue-state');
  const steerButton = document.getElementById('steer-button');
  let steeringDraft = null;
  const stopButton = document.getElementById('stop-button');
  const filterNav = document.getElementById('filter');
  const requests = document.getElementById('requests');
  const attachments = document.getElementById('attachments');
  const attachButton = document.getElementById('attach-button');
  const imageInput = document.getElementById('image-input');
  const sessionLabel = document.getElementById('session-label');
  const notifyButton = document.getElementById('notify-button');
  const composerScope = document.getElementById('composer-scope');
  const ownQueue = document.getElementById('own-queue');
  const skillChips = document.getElementById('skill-chips');
  const commandsBox = document.getElementById('commands-box');
  const commandsSummary = document.getElementById('commands-summary');
  const skillSearch = document.getElementById('skill-search');
  const skillsButton = document.getElementById('skills-button');
  const modeline = document.getElementById('modeline');
  const lateDelivery = el('span', 'ml tail');
  lateDelivery.hidden = true;
  const sessionBox = document.getElementById('session-box');
  const sessionSummary = document.getElementById('session-summary');
  const roomButton = document.getElementById('room-button');
  const transportApi = window.niwaViewerTransport;
  const notificationsApi = window.niwaViewerNotifications;
  const {base64urlDecode, base64urlEncode, importKey, parseFragment} = transportApi;

  const PROTO = 5;
  const GIVE_UP_MS = 3 * 60 * 1000;
  // Covers the host's relay dial after it hands out a new room's link.
  const JOIN_GRACE_MS = 5 * 1000;
  const MAX_PROMPT_BYTES = 256 * 1024;

  const state = {
    fragment: null,
    // A loopback URL alone cannot distinguish a local viewer from a relay.
    local: null,
    readOnly: true,
    records: new Map(),
    elements: new Map(),
    staging: null,
    filter: 'main',
    connected: false,
    turnCount: null,
    unseen: new Set(),
    busy: null,
    roster: [],
    armed: [],
    issueContext: [],
    model: null,
    // Models the host offers for a session this guest creates.
    models: [],
    plan: false,
    pending: 0,
    paused: false,
    guestName: null,
    pushSubscribed: false,
    // Whether this link carried the owner token.  Cosmetic only: the
    // host re-checks the token on every owner frame, so a page that
    // sets this by hand gains nothing but buttons that get refused.
    owner: false,
    // Whether this link carried the write token; cosmetic like `owner'.
    writable: false,
    // The project the room belongs to, from the host.
    project: null,
    // Whether the project's lobby runs: the owner link to it, true, or
    // false; undefined until the host says.
    lobby: undefined,
    // The link to the host's page of workspaces, for a tab that came
    // through a host invitation; false or undefined otherwise.
    host: undefined,
  };

  let transport = null;

  const OWNER_FRAMES = ['connections-refresh', 'connection-action', 'account-refresh', 'account-action',
                        'account-usage', 'model-defaults-action', 'github-onboarding'];
  function send(frame) {
    if (OWNER_FRAMES.includes(frame.t) && credentials?.ownerToken) {
      frame = {...frame, ownerToken: base64urlEncode(credentials.ownerToken)};
    }
    return transport ? transport.send(frame) : Promise.resolve(false);
  }

  const notifications = notificationsApi.create({
    state, button: notifyButton, send, flash: flashNotice,
    decode: base64urlDecode,
  });

  function restoreNotifications() {
    if (notifications.enabled()) {
      notifications.persistShare();
      return notifications.syncPush();
    }
  }

  /* -- Small DOM helpers --------------------------------------------- */

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (typeof text === 'string') node.textContent = text;
    return node;
  }

  // Following is reading intent, not a fresh measurement after each layout.
  let followingLive = true;
  let liveFrame = null;
  let lastScrollY = window.scrollY;
  // A programmatic scroll during a touch or its momentum fights the
  // gesture: iOS cancels the fling or bounce and the page jumps. Snaps
  // wait until the reader's own scrolling has settled.
  const SCROLL_SETTLE_MS = 150;
  let touching = false;
  let lastUserScroll = -Infinity;
  let settleTimer = null;

  function atLiveEdge(threshold = 40) {
    return document.documentElement.scrollHeight - window.scrollY
      - window.innerHeight < threshold;
  }

  function scrollToLive() {
    window.scrollTo({top: document.documentElement.scrollHeight, behavior: 'auto'});
    lastScrollY = window.scrollY;
  }

  function scheduleLiveScroll() {
    if (!followingLive || liveFrame !== null || settleTimer !== null) return;
    liveFrame = window.requestAnimationFrame(() => {
      liveFrame = null;
      // The reader can scroll away or switch to a list before this frame.
      if (!followingLive || lobby.active() || hostView.active()) return;
      const wait = touching ? SCROLL_SETTLE_MS
        : lastUserScroll + SCROLL_SETTLE_MS - Date.now();
      if (wait > 0) {
        settleTimer = window.setTimeout(() => { settleTimer = null; scheduleLiveScroll(); }, wait);
        return;
      }
      scrollToLive();
    });
  }

  function trackLiveScroll() {
    // scrollToLive records its own position; only other movement is the
    // reader's.
    if (window.scrollY !== lastScrollY) lastUserScroll = Date.now();
    const movedUp = window.scrollY < lastScrollY;
    const movedDown = window.scrollY > lastScrollY;
    lastScrollY = window.scrollY;
    // Even a small upward gesture releases following. A shorter page can
    // also clamp scrollY upward; keep following when it still ends here.
    if (movedUp && !atLiveEdge(1)) followingLive = false;
    else if (movedDown && atLiveEdge()) followingLive = true;
    updateLiveAffordance();
    scheduleLiveScroll();
  }

  function setConnection(text, className) {
    connection.textContent = text;
    connection.className = `conn ${className || ''}`;
    history.connection(className === 'connected');
    if (className !== 'connected') {
      roomWorkspace = null;
      watchLobbySchedules(null);
      sessions.disconnected();
      lobby.disconnected();
      hostView.disconnected();
      panels.forEach(panel => panel.view.disconnected?.());
      state.connected = false;
      state.lobbyNotifications = false;
      notifications.render();
      state.turnCount = null;
      pendingBackgroundSource = null;
      if (backgroundSourceTimer) clearTimeout(backgroundSourceTimer);
      recoveryFrame = null;
      recoverySignature = '';
      recoveryAuthSignature = '';
      recoveryProvider = '';
      // Settings act through the host; they wait for the next connection.
      if (usageButton) usageButton.hidden = true;
      if (usage?.open) usage.close();
      const settings = document.getElementById('settings');
      if (settings?.open) settings.close();
      const recoveryAuth = document.getElementById('recovery-auth');
      if (recoveryAuth) recoveryAuth.replaceChildren();
      state.busy = null;
      steeringDraft = null;
      state.steerTurn = null;
      editing.connection(false);
    }
    renderModeline();
    background.refresh();
    renderEmptyState();
  }

  function renderEmptyState() {
    emptyState.hidden = !state.connected || !!state.staging || state.records.size > 0;
  }

  function compactLayout() {
    return window.matchMedia?.('(max-width:640px)').matches === true;
  }
  function showNotice(text) {
    notice.textContent = text || '';
    notice.hidden = !text;
    if (document.getElementById('settings')?.open) {
      const message = document.getElementById('settings-notice');
      message.textContent = text || '';
      message.hidden = !text;
      if (text) message.scrollIntoView({block: 'nearest'});
    }
    // On a phone the attention row is the lasting statement of a problem:
    // a notice beside it says its piece and leaves.
    if (text && attention && !attention.hidden && compactLayout()) expireNotice(text);
  }

  // Transient acknowledgements clear themselves; a later persistent
  // notice is never erased by a stale flash timer.
  let flashTimer = null;
  function expireNotice(text) {
    if (flashTimer) clearTimeout(flashTimer);
    flashTimer = window.setTimeout(() => {
      flashTimer = null;
      if (notice.textContent === text) showNotice('');
    }, 4000);
  }
  function flashNotice(text) {
    showNotice(text);
    expireNotice(text);
  }

  // The dock's one menu. Commands, sub-agents, tasks, artifacts and room
  // actions each own a fragment of its summary line and a section inside
  // the disclosure, and the box shows for as long as any has something
  // to offer. Key order is display order.
  const summaryParts = {commands: '', agents: '', tasks: '', artifacts: ''};
  const summaryWarnings = {};
  let localEditingRecovery = false;
  function summarizeSession(key, text, warning, localRecovery) {
    if (key === 'editing') localEditingRecovery = localRecovery;
    summaryParts[key] = text || '';
    summaryWarnings[key] = warning === true;
    const bits = Object.values(summaryParts).filter(Boolean);
    // Hide placeholders before welcome, but an ended room cannot welcome a local recovery.
    sessionBox.hidden = bits.length === 0 || (state.local === null && !localEditingRecovery);
    if (roomButton) roomButton.hidden = sessionBox.hidden;
    sessionSummary.textContent = bits.join(' · ');
    sessionSummary.dataset.warning =
      Object.values(summaryWarnings).some(Boolean) ? 'true' : 'false';
    document.getElementById('activity').hidden = !summaryParts.agents && !summaryParts.tasks;
    // The phone sheet's closed sections say what they hold.
    if (key === 'tasks') document.getElementById('tasks-count').textContent = text || '';
    if (key === 'editing') document.getElementById('editing-count').textContent = parseInt(text, 10) || '';
  }
  function plural(count, noun) {
    return `${count} ${noun}${count === 1 ? '' : 's'}`;
  }

  // The page is an open whiteboard, document or artifact, else the room.
  const presence = window.niwaPresence.create(
    {send, el, page: () => editing.page() || artifacts.page()});
  const artifacts = window.niwaArtifactView.create({
    send, el, href: destinationURL, flash: flashNotice, summarize: summarizeSession,
    openConversation: id => activeStore().conversation(id),
    onPage: () => { agents.cancelArtifactResolution(); presence.report(); },
    // A lobby has no welcome; its link tier decides instead.
    canDiscuss: () => (state.connected && !state.readOnly)
      || (lobby.active() && state.writable),
    canDelete: () => (state.connected && !state.readOnly)
      || (lobby.active() && state.writable),
    busy: () => state.connected && state.busy === true,
    // A project file opened from the lobby can seed a new session; only an
    // owner link may create one there.
    ask: {
      available: () => state.owner && lobby.active(),
      run: path => sessions.openNewSession(
        'Starts a separate session in this project.', `About \`${path}\`: `),
    },
    reveal: id => {
      const turn = state.elements.get(id);
      if (!turn) {
        flashNotice('That request is no longer in the loaded conversation.');
        return;
      }
      if (typeof turn.scrollIntoView === 'function') {
        turn.scrollIntoView({block: 'center', behavior: 'smooth'});
      }
      if (turn.classList) {
        turn.classList.remove('turn-revealed');
        void turn.offsetWidth;
        turn.classList.add('turn-revealed');
        setTimeout(() => turn.classList.remove('turn-revealed'), 2400);
      }
    },
  });
  const history = window.niwaHistoryView.create({
    send, el, onArtifacts:refreshFilter,
    onLoaded: () => pinnedPrompt.refresh(),
    renderRecord:record => window.niwaTranscriptRenderer.renderRecord(
      record, scopeChip, artifacts.open, null, openExecutionResult,
      path => agents.open({path}), destinationURL, state.owner ? openReportTask : null, state.owner ? openOutboxSend : null),
  });
  const agents = window.niwaAgentView.create({
    send, el, scopeChip, openArtifact: artifacts.open, onArtifacts: artifacts.agentRecords,
    openExecution: openExecutionResult, flash: flashNotice, href: destinationURL,
  });
  const background = window.niwaBackgroundView.create({state, send, el, href: destinationURL,
    // Leaving for a transcript or the conversation takes the sheet away.
    openAgent: row => { setActivityOpen(false); agents.open(row); }, openExecution: openExecutionResult,
    showConversation: row => { setActivityOpen(false); locateBackground(row); },
    sheet: () => compactDock.matches, onChange: () => renderStatusLine(),
  });
  let backgroundSourceSequence = 0, pendingBackgroundSource = null, backgroundSourceTimer = null;

  function locateBackground(row) {
    if (backgroundSourceTimer) clearTimeout(backgroundSourceTimer);
    const reqId = ++backgroundSourceSequence;
    pendingBackgroundSource = {reqId, row};
    backgroundSourceTimer = setTimeout(() => {
      pendingBackgroundSource = null;
      flashNotice('Source navigation timed out. Reconnect or try again.');
    }, 20000);
    send(row.kind === 'agent' ? {t: 'background-locate', reqId, path: row.path}
      : {t: 'background-locate', reqId, owner: row.owner, id: row.id}).then(ok => {
      if (!ok && pendingBackgroundSource?.reqId === reqId) {
        pendingBackgroundSource = null;
        clearTimeout(backgroundSourceTimer);
        flashNotice('Source navigation is unavailable while disconnected.');
      }
    });
  }

  async function showBackgroundSource(frame) {
    if (!pendingBackgroundSource || frame.reqId !== pendingBackgroundSource.reqId) return;
    const {row} = pendingBackgroundSource;
    pendingBackgroundSource = null;
    clearTimeout(backgroundSourceTimer);
    if (!state.connected) return;
    if (frame.unavailable) {
      flashNotice(frame.unavailable);
      if (row.kind !== 'agent') openExecutionResult({owner: row.owner, id: row.id});
    } else if (frame.owner && frame.owner !== '/root') {
      agents.open({path: frame.owner, revealTool: frame.toolUseId,
        segment: frame.current ? null : frame.segment});
    } else if (frame.current) {
      selectFilter('all');
      if (!window.niwaTranscriptRenderer.revealTool(transcript, frame.toolUseId)) {
        flashNotice('The located source has not reached the browser yet. Try again after the next update.');
      }
    } else if (!await history.reveal(frame.segment, frame.toolUseId)) {
      flashNotice('Could not load the located source. Reconnect or retry the archive.');
    }
  }
  const tasks = window.niwaTaskView.create({el, summarize: summarizeSession});
  const pinnedPrompt = window.niwaPinnedPrompt.create({pin: document.getElementById('pinned-prompt'),
    transcript, history: document.getElementById('history'), scroll: window,
    edge: [document.querySelector('body > .topbar'), document.getElementById('filter')],
    column: document.getElementById('composer')});
  const goal = window.niwaGoalView.create({el, onChange: renderModeline});
  const editing = window.niwaEditingView.create({state, send, el, href: destinationURL, flash: flashNotice, summarize: summarizeSession,
    onVisibility: () => presence.report(),
    onCatalog: refreshFilter,
    // A docked item is the chat's subject: the chat shows and writes to its
    // discussion, and In this room steps aside behind the header's button.
    onDock: (on, id) => {
      sessionBox.open = !on && window.matchMedia('(min-width:1100px)').matches;
      if (on && id) selectFilter(`item:${id}`);
    },
    // The editor's whole-item row leads to the chat, writing to that item.
    onFocusChat: () => {
      const id = editing.dockedItem();
      if (id) selectFilter(`item:${id}`);
      document.getElementById('composer-input')?.focus();
    }});
  // Creating a guest name already touches storage and contacts other tabs.
  let names;
  async function roomHello({local}) {
    if (local !== true) {
      names ??= window.niwaGuestName.create({
        initials: window.niwaPresence.initials,
        onChange: name => {
          state.guestName = name;
          send({t: 'set-name', name});
          editing.setName(name);
        },
      });
      await names.ready;
      state.guestName = names.current();
    }
    return helloFrame(credentials, {name: names?.current(), guestId: guestId(), ...presence.hello()});
  }
  const sessions = window.niwaSessionView.create(
    {state, send, el, encode: base64urlEncode, decode: base64urlDecode,
     notice: flashNotice, manageInvitations: () => hostView.openInvitations(),
     manageSession: () => hostView.openInvitations({scope: 'session', name: 'this session'})});
  const uploads = window.niwaFilesView.uploader({send});
  const files = window.niwaFilesView.create(
    {send, el, notice: flashNotice, uploads, openFile: artifacts.openFile,
     downloadFile: artifacts.download, href: destinationURL});
  // The workspace artifact store: the room's Project artifacts sheet and
  // the lobby's Artifacts tab; one is active at a time.
  const storeSheet = document.getElementById('store-sheet');
  const inviteToArtifact = row => hostView.openInvitations(
    {scope: 'artifact', id: row.id, name: row.title || row.id});
  const roomStore = window.niwaStoreView.create({
    send, el, state, room: true, notice: flashNotice, href: destinationURL, invite: inviteToArtifact,
    navigate: link => nav.navigate(link),
    open: record => {
      storeSheet.close();
      if (record.item && !record.version) editing.openItem(record.store);
      else artifacts.open(record);
    },
    list: document.getElementById('store-list'),
    empty: document.getElementById('store-empty'),
  });
  function openStore() {
    roomStore.refresh();
    storeSheet.showModal();
    nav.note({view: 'artifacts'});
  }
  storeSheet.addEventListener('close', () => nav.note({view: null}));
  const lobbyStore = window.niwaStoreView.create({
    send, el, state, open: artifacts.open, notice: flashNotice, href: destinationURL,
    invite: inviteToArtifact,
    navigate: link => nav.navigate(link),
    creation: document.getElementById('lobby-store-create'),
    list: document.getElementById('lobby-store-list'),
    empty: document.getElementById('lobby-store-empty'),
  });
  // Panels that render themselves into the host page or the workspace
  // lobby: where each lives, the frame its host pushes and its replies.
  const githubBox = el('div', 'lobby-panel');
  const panels = [
    ['niwaHostAccountView', 'host-account', 'host', 'account', 'account-action', 'account-usage'],
    ['niwaModelDefaultsView', 'host-model-defaults', 'host', 'model-defaults', 'model-defaults-action'],
    ['niwaPublicationView', 'lobby-publications', 'lobby', 'publication-list', 'publication', 'publication-decision'],
    ['niwaGithubView', githubBox, 'connections', null, 'github-onboarding'],
  ].map(([api, container, where, pushed, ...replies]) => ({where, pushed, replies, view: window[api]?.create({
    container: typeof container === 'string' ? document.getElementById(container) : container,
    send, notice: flashNotice, confirm: options => hostView.ask(options),
    changed: () => send({t: 'connections-refresh'})})})).filter(panel => panel.view);
  const refreshPanels = where => panels.forEach(panel => panel.where === where && panel.view.refresh());
  function panelFrame(frame) {
    const panel = panels.find(panel => panel.pushed === frame.t || panel.replies.includes(frame.t));
    if (panel?.pushed === frame.t) panel.view.frame(frame);
    else panel?.view.reply(frame);
    return Boolean(panel);
  }
  const lobby = window.niwaLobbyView.create(
    {state, send, el, notice: flashNotice, sessions, files, store: lobbyStore, confirmInSheet,
     navigate: link => nav.navigate(link),
     onTab: tab => nav.note({tab}), refreshConnections: () => refreshPanels('connections'),
     initialTab: () => nav.entry().tab, connectionsHead: githubBox, touching: () => touching});
  const boardCopy = window.niwaBoardCopy.create({send});
  const hostView = window.niwaHostView.create(
    {state, send, el, notice: flashNotice, navigate: link => nav.navigate(link),
     age: window.niwaLobbyView.age, rowMenu: window.niwaLobbyView.rowMenu,
     copyButton: sessions.copyButton, boards: boardCopy});
  const nav = window.niwaNav.create({
    state, el, parse: parseFragment, sessions, lobby, host: hostView, openStore,
    openRooms: sessions.openRooms,
    panels: [
      {node: document.getElementById('artifact-panel'), describe: artifacts.describe,
       owns: page => Boolean(page.artifact || page.file),
       reopen: page => {
         if (page.file) artifacts.openFile(page.file);
         else if (page.artifact.agent) {
           artifacts.close();
           agents.resolveArtifact(page.artifact);
         } else artifacts.open(page.artifact);
       },
       close: artifacts.close},
      {node: document.getElementById('agent-panel'), describe: agents.describe,
       owns: page => Boolean(page.agent), reopen: page => agents.open(page.agent),
       close: agents.close},
    ],
  });
  const activeStore = () => (lobby.active() ? lobbyStore : roomStore);
  let storeArtifacts = null;

  function openReportTask(id, button) {
    if (typeof state.lobby !== 'string') return flashNotice('The workspace lobby is not running.');
    lobby.open({id}, button);
  }

  let pendingOutboxSend = null;
  function openOutboxSend(id) {
    pendingOutboxSend = id;
    send({t: 'outbox-receipt', id});
  }

  function showOutboxSend(frame) {
    if (!state.owner || frame.id !== pendingOutboxSend || typeof frame.text !== 'string') return;
    pendingOutboxSend = null;
    const dialog = el('dialog', 'execution-result-dialog');
    dialog.setAttribute('aria-label', 'Outbox send');
    const close = el('button', 'btn quiet', 'Close');
    close.addEventListener('click', () => dialog.close());
    dialog.addEventListener('close', () => dialog.remove(), {once: true});
    dialog.append(el('h2', '', 'Outbox send'), el('pre', '', frame.text), close);
    document.body.append(dialog);
    dialog.showModal();
  }

  // Only host-resolved identifiers travel in links, not arbitrary frame
  // payloads. Keep content selectors in the fragment, out of relay requests.
  function destinationURL(destination) {
    const params = {};
    if (destination.shared) params.shared = destination.shared;
    else if (destination.file) params.file = destination.file;
    else if (destination.agent) {
      params.agent = destination.agent.path;
      if (destination.agent.segment) params.segment = destination.agent.segment;
    } else if (destination.artifact) {
      const record = destination.artifact;
      if (record.store && record.id === `artifact:${record.store}`) params.artifact = record.store;
      else params.record = record.id;
      if (record.version) params.version = record.version;
      if (record.agent) {
        params.agent = record.agent.path;
        if (record.agent.segment) params.segment = record.agent.segment;
      }
    }
    return window.niwaNav.roomURL(state.fragment, params);
  }

  // Import a fresh tab's closed destination vocabulary once. Ordinary panel
  // history then owns it after startup scrubs the fragment.
  function routeState(fragment) {
    const separator = fragment.indexOf('?');
    if (separator < 0) return {};
    const params = new URLSearchParams(fragment.slice(separator + 1));
    const positive = key => {
      const value = params.get(key);
      const number = Number(value);
      return /^[1-9][0-9]*$/.test(value || '') && Number.isSafeInteger(number) ? number : null;
    };
    const route = {};
    if (['sessions', 'artifacts', 'files'].includes(params.get('tab'))) route.tab = params.get('tab');
    if (params.get('view') === 'artifacts') route.view = 'artifacts';
    if (params.get('file')) route.panel = {file: params.get('file')};
    else if (params.get('artifact') || params.get('record')) {
      const store = params.get('artifact');
      route.panel = {artifact: {id: store ? `artifact:${store}` : params.get('record'),
        ...(store ? {store} : {}),
        ...(params.get('agent') ? {agent: {path: params.get('agent'),
          ...(positive('segment') ? {segment: positive('segment')} : {})}} : {}),
        ...(positive('version') ? {version: positive('version')} : {})}};
    } else if (params.get('agent')) {
      route.panel = {agent: {path: params.get('agent'), ...(positive('segment') ? {segment: positive('segment')} : {})}};
    }
    return route;
  }

  let destinationRestored = false;
  function restoreDestination() {
    nav.restore();
    if (destinationRestored) return;
    destinationRestored = true;
    if (!lobby.active() && nav.entry().view === 'artifacts' && !nav.entry().panel) openStore();
  }

  let executionResultSequence = 0;
  let pendingExecutionResult = null;
  const executionDialog = el('dialog', 'execution-result-dialog');
  const executionTitle = el('h2');
  const executionBody = el('pre');
  const executionNote = el('p');
  const executionClose = el('button', '', 'Close');
  executionClose.type = 'button';
  executionClose.addEventListener('click', () => executionDialog.close());
  executionDialog.append(executionTitle, executionBody, executionNote, executionClose);
  document.body.append(executionDialog);

  function openExecutionResult(facts) {
    if (typeof facts?.owner !== 'string' || typeof facts.id !== 'string') return;
    const reqId = ++executionResultSequence;
    pendingExecutionResult = {reqId, owner: facts.owner, id: facts.id};
    executionTitle.textContent = facts.command || 'Execution output';
    executionBody.textContent = '';
    executionNote.textContent = 'Loading execution output…';
    if (!executionDialog.open) executionDialog.showModal();
    Promise.resolve(send({t: 'execution-result-get', reqId,
                          owner: facts.owner, executionId: facts.id}))
      .then(ok => {
        if (!ok && pendingExecutionResult?.reqId === reqId) {
          executionNote.textContent = 'Result unavailable while disconnected.';
        }
      });
  }

  function showExecutionResult(frame) {
    if (!pendingExecutionResult || frame.reqId !== pendingExecutionResult.reqId
        || frame.owner !== pendingExecutionResult.owner
        || frame.executionId !== pendingExecutionResult.id) return;
    executionBody.textContent = typeof frame.output === 'string' ? frame.output : '';
    executionNote.textContent = frame.error ||
      (frame.source === 'forwarded'
        ? 'Original child row unavailable; showing forwarded retained evidence.'
        : frame.source === 'live' ? 'Running execution output snapshot.' : 'Execution result.') +
      (frame.truncated ? ' Output truncated for this guest view.' : '');
  }

  function setLiveButton(visible) {
    liveButton.hidden = !visible;
  }

  function updateLiveAffordance() {
    setLiveButton(!followingLive);
    updateReadingMode();
  }

  // Scrolled well back from the live edge, the guest is reading, not
  // typing, and on a phone the full dock costs half the viewport: the
  // status rows fold away until they tap the composer or return to live.
  // Folding shortens the page, so the fold threshold has to clear a
  // dock's worth of scroll -- otherwise folding lands the guest back at
  // the live edge, which unfolds, which scrolls them off it again.
  function updateReadingMode() {
    const distance = document.documentElement.scrollHeight - window.scrollY
      - window.innerHeight;
    const folded = document.body.hasAttribute('data-reading');
    const next = !followingLive
      && (folded ? distance >= 40 : distance > dock.offsetHeight + 80);
    if (next !== folded) document.body.toggleAttribute('data-reading', next);
  }

  // Session settings: one sheet for an owner's session choices and what
  // needs attention.  Recovery never replaces the composer or its draft.
  // Auth challenges remain in memory only and arrive exclusively on the
  // host's owner projection.  The login block renders separately so other
  // updates keep a typed code.  Every control explains itself in a title
  // and, since phones have no hover, in visible help text.
  let recoveryFrame = null;
  let recoverySignature = '';
  let recoveryAuthSignature = '';
  let recoveryProvider = '';
  let readerIssues = [];
  let confirmHistory = null;
  function recoveryAction(action, value, extra = {}) {
    send({t: 'recovery', action, value, ...extra});
  }
  function settingsButton(parent, text, title, action) {
    const node = el('button', 'btn quiet', text);
    node.type = 'button'; node.title = title; node.addEventListener('click', action); parent.append(node);
    return node;
  }
  // A consequential action asks again where it was pressed, never in a
  // native popup over the sheet.  BOX joins HOST until answered.
  function confirmInSheet(host, trigger, question, label, action, onSettle) {
    const box = el('div', 'settings-confirm');
    box.setAttribute('role', 'group');
    const settle = () => { box.remove(); trigger.hidden = false; onSettle?.(); };
    const text = el('p', 'settings-confirm-text', question);
    text.style.whiteSpace = 'pre-line';
    box.append(text);
    settingsButton(box, label, question, () => { settle(); action(); }).className = 'btn';
    settingsButton(box, 'Cancel', 'Leave things as they are', settle);
    trigger.hidden = true;
    host.append(box);
    box.scrollIntoView?.({block: 'nearest'});
    return settle;
  }
  function needsAttention(frame) {
    return Boolean(frame && (frame.paused === true || frame.issues?.length
                             || frame.steering?.length || frame.histories?.length));
  }
  function authActive(frame) {
    return ['login', 'refreshing'].includes(frame?.auth?.status);
  }
  function signInNeeded(frame) {
    const status = frame.auth?.status;
    return Boolean(frame.provider || frame.providers?.length) && status !== 'ready'
      && (status === 'required'
          || (frame.issues || []).some(issue => issue.category === 'authentication'));
  }
  // The owner's choice survives re-renders; otherwise follow the host.
  function chosenProvider(frame) {
    const providers = frame.providers || [];
    return providers.includes(recoveryProvider) ? recoveryProvider
      : frame.provider || providers[0] || null;
  }
  function waiting(suffix) {
    const count = state.pending;
    return count ? `${count} message${count === 1 ? ' waits' : 's wait'} ${suffix}` : '';
  }
  // The one problem that leads, with its consequence and its fix.  The
  // other actions stay in the settings sheet's attention group.
  function leadingAttention() {
    const frame = state.owner ? recoveryFrame : null;
    const issues = (frame ? frame.issues : readerIssues) || [];
    const message = issues.find(issue => typeof issue.message === 'string')?.message;
    if (!frame) return message ? {title: message} : null;
    if (authActive(frame)) {
      return {title: `Signing in to ${frame.provider || 'the provider'}`,
              detail: 'Finish the steps to continue', fix: 'Continue', act: () => openSignin()};
    }
    if (signInNeeded(frame)) {
      const auth = issues.find(issue => issue.category === 'authentication');
      return {title: auth?.message || message || 'Provider sign-in is required',
              detail: waiting('until you sign in') || 'The session cannot continue until you sign in',
              fix: 'Sign in', act: () => openSignin({start: true})};
    }
    if (frame.paused === true) {
      return {title: message || 'Queue paused',
              detail: waiting('for you to resume') || 'Nothing is sent until you resume',
              fix: 'Resume queue', act: () => recoveryAction('retry')};
    }
    if (frame.histories?.length) {
      return {title: message || 'Claude cannot resume its conversation',
              detail: 'A new conversation can start from a transcript excerpt',
              fix: 'Continue from transcript', act: () => openSettings({continueHistory: true})};
    }
    if (frame.steering?.length) {
      const count = frame.steering.length;
      return {title: `${count} message${count === 1 ? ' waits' : 's wait'} for review`,
              detail: 'Queue again or discard', fix: 'Review', act: () => openSettings()};
    }
    return message ? {title: message, fix: 'Settings', act: () => openSettings()} : null;
  }
  function renderAttentionRow() {
    if (!attention) return;
    const lead = leadingAttention();
    attention.replaceChildren();
    attention.hidden = !lead;
    if (!lead) return;
    const text = el('div', 'attention-text');
    text.append(el('b', 'attention-title', lead.title));
    if (lead.detail) text.append(el('small', 'attention-detail', lead.detail));
    attention.append(text);
    if (lead.fix) settingsButton(attention, lead.fix, lead.title, lead.act).className = 'btn';
    if (notice.textContent && compactLayout()) expireNotice(notice.textContent);
  }
  // Both name how many messages wait, so they follow the queue.
  function renderQueueAttention() {
    renderAttentionRow();
    if (state.owner && recoveryFrame) renderAccount(recoveryFrame);
  }
  function renderRecoveryIssues(issues) {
    readerIssues = Array.isArray(issues) ? issues : [];
    renderAttentionRow();
    const node = document.getElementById('recovery-issues');
    if (!node) return;
    node.replaceChildren();
    for (const issue of readerIssues) {
      if (typeof issue.message === 'string') node.append(el('p', 'recovery-issue', issue.message));
    }
    node.hidden = !node.children.length;
  }
  function openSettings({continueHistory = false} = {}) {
    const dialog = document.getElementById('settings');
    if (!dialog || !recoveryFrame) return;
    if (!dialog.open) {
      document.getElementById('settings-notice').hidden = true;
      document.getElementById('settings-name').value = state.sessionName || '';
      dialog.showModal();
    }
    if (continueHistory) confirmHistory?.();
  }
  function openSignin({start = false} = {}) {
    const dialog = document.getElementById('signin');
    if (!dialog || !recoveryFrame) return;
    const settings = document.getElementById('settings');
    if (settings?.open) settings.close();
    if (!dialog.open) dialog.showModal();
    if (start) startSignin();
  }
  function startSignin() {
    const provider = chosenProvider(recoveryFrame);
    if (provider && !authActive(recoveryFrame)) recoveryAction('login', null, {provider});
  }
  function renderAttention(frame) {
    const section = document.getElementById('settings-attention');
    const issues = document.getElementById('settings-issues');
    const actions = document.getElementById('recovery-actions');
    if (!section || !issues || !actions) return;
    issues.replaceChildren();
    actions.replaceChildren();
    confirmHistory = null;
    for (const issue of frame.issues || []) {
      if (typeof issue.message === 'string') issues.append(el('p', 'settings-issue', issue.message));
    }
    if (frame.paused === true) {
      settingsButton(actions, 'Resume queue',
        'Check the provider again and send the messages that waited after the failed turn.',
        () => recoveryAction('retry'));
    }
    for (const scope of frame.histories || []) {
      const what = scope === 'root' ? 'this session' : scope;
      const ask = () => {
        if (!history.hidden) confirmInSheet(actions, history,
          `Continue ${what} from a transcript excerpt in a new Claude conversation?`,
          'Continue', () => recoveryAction('history', scope));
      };
      const history = settingsButton(actions, scope === 'root' ? 'Continue from transcript' : `Continue ${scope} from transcript`,
        'Claude cannot resume its own conversation. Start a new one from an excerpt of the transcript; what the excerpt leaves out is lost to Claude.',
        ask);
      confirmHistory ||= ask;
    }
    for (const entry of frame.steering || []) {
      actions.append(el('p', 'settings-input', `Waiting for review: ${entry.text}`));
      settingsButton(actions, 'Queue again', 'Send this message again, as a new message.',
        () => recoveryAction('input-requeue', entry.id));
      const discard = settingsButton(actions, 'Discard', 'Drop this message without sending it.',
        () => confirmInSheet(actions, discard, `Discard “${entry.text}” without sending it?`,
          'Discard', () => recoveryAction('input-discard', entry.id)));
    }
    section.hidden = !issues.children.length && !actions.children.length;
  }
  function renderModelChoices(frame) {
    const select = document.getElementById('settings-model');
    if (!select) return;
    const models = (frame.models || []).filter(model => typeof model === 'string');
    const options = models.map(model => {
      const option = el('option', '', model); option.value = model; return option;
    });
    // A current model the host no longer offers is shown, never replaced
    // by whichever option happens to come first.
    if (typeof frame.model === 'string' && !models.includes(frame.model)) {
      const current = el('option', '', `${frame.model} (unavailable)`);
      current.value = frame.model; current.disabled = true; options.unshift(current);
    }
    select.replaceChildren(...options);
    select.value = typeof frame.model === 'string' ? frame.model : '';
  }
  function renderEffortChoices(frame) {
    const group = document.getElementById('settings-effort-group');
    const select = document.getElementById('settings-effort');
    if (!group || !select) return;
    const efforts = frame.efforts || [];
    const fallback = el('option', '', 'Default'); fallback.value = '';
    select.replaceChildren(fallback, ...efforts.map(effort => {
      const option = el('option', '', effort); option.value = effort; return option;
    }));
    select.value = efforts.includes(frame.effort) ? frame.effort : '';
    group.hidden = select.disabled = efforts.length === 0;
  }
  function renderPresetChoices(frame) {
    const select = document.getElementById('settings-preset');
    if (!select) return;
    const wanted = select.value;
    const placeholder = el('option', '', 'Choose…'); placeholder.value = '';
    select.replaceChildren(placeholder, ...(frame.presets || []).map(name => {
      const option = el('option', '', name); option.value = name; return option;
    }));
    select.value = (frame.presets || []).includes(wanted) ? wanted : '';
  }
  // Settings keeps one Account row; the sign-in sheet it opens holds the
  // provider choice, the steps and the runtime's update check.
  function renderAccount(frame) {
    const section = document.getElementById('settings-account');
    const row = document.getElementById('settings-account-actions');
    const switcher = document.getElementById('signin-providers');
    const actions = document.getElementById('signin-actions');
    const title = document.getElementById('signin-title');
    if (!section || !row || !switcher || !actions || !title) return;
    const providers = frame.providers || [];
    const provider = chosenProvider(frame);
    const active = authActive(frame);
    row.replaceChildren();
    section.hidden = !provider && !frame.runtime;
    if (!section.hidden) {
      const open = settingsButton(row, '',
        'Sign this Emacs host in to the provider, for example after its login expired.',
        () => openSignin());
      open.className = 'btn quiet settings-open';
      open.append(el('span', 'settings-open-value', provider || 'Claude Code'),
                  el('span', 'settings-open-hint',
                     provider ? (frame.runtime ? 'Sign in, updates' : 'Sign in') : 'Updates'));
    }
    title.textContent = provider && providers.length < 2 ? `Sign in to ${provider}` : 'Sign in';
    switcher.hidden = providers.length < 2;
    switcher.replaceChildren(...(switcher.hidden ? [] : providers).map(name => {
      const node = el('button', 'btn quiet option', name);
      node.type = 'button'; node.title = `Sign in to ${name}`;
      node.setAttribute('aria-pressed', String(name === provider));
      // One sign-in at a time: cancel the running one to change provider.
      node.disabled = active;
      node.addEventListener('click', () => { recoveryProvider = name; renderAccount(recoveryFrame); });
      return node;
    }));
    actions.replaceChildren();
    const resumable = frame.paused === true && !active && !signInNeeded(frame);
    if (resumable) {
      settingsButton(actions, state.pending ? `Resume queue (${state.pending})` : 'Resume queue',
        'Check the provider again and send the messages that waited after the failed turn.',
        () => { recoveryAction('retry'); document.getElementById('signin')?.close(); }).className = 'btn';
    }
    if (provider && !active) {
      settingsButton(actions, frame.auth?.status === 'ready' ? 'Sign in again' : 'Start sign-in',
        'Sign this Emacs host in to the provider, for example after its login expired.',
        startSignin).className = resumable ? 'btn quiet' : 'btn';
    }
    // While the steps are up they are the sheet; updates wait their turn.
    if (frame.runtime && !active) {
      settingsButton(actions, 'Check updates', 'Check whether a newer Claude Code runtime is available.',
        () => recoveryAction('update'));
      if (frame.runtime.message) actions.append(el('p', 'settings-help', frame.runtime.message));
    }
    const cancel = document.getElementById('signin-cancel');
    if (cancel) cancel.hidden = !active;
  }
  function renderRecovery(frame) {
    if (!state.owner) return;
    recoveryFrame = frame;
    if (usageButton) usageButton.hidden = false;
    const {auth: login, ...rest} = frame;
    const authSignature = JSON.stringify([frame.provider, login]);
    const authChanged = authSignature !== recoveryAuthSignature;
    if (authChanged) {
      recoveryAuthSignature = authSignature;
      renderRecoveryAuth(frame);
    }
    renderModeline();
    const signature = JSON.stringify(rest);
    if (signature === recoverySignature && !authChanged) return;
    renderAttentionRow();
    renderAccount(frame);
    if (signature === recoverySignature) return;
    recoverySignature = signature;
    // Owners see the host's details in place of the status frame's
    // category-only list; other readers only the category.
    renderRecoveryIssues(frame.issues);
    renderAttention(frame);
    renderModelChoices(frame);
    renderEffortChoices(frame);
    renderPresetChoices(frame);
  }
  const usageButton = document.getElementById('usage-button');
  const usage = document.getElementById('usage');
  const usageContent = document.getElementById('usage-content');
  usageButton?.addEventListener('click', () => {
    usageContent.textContent = 'Loading…';
    usage.showModal();
    send({t: 'usage'});
  });
  function renderUsage(frame) {
    if (!usage?.open) return;
    const context = frame.context == null ? 'Unavailable'
      : `${frame.context.toLocaleString()}${frame.window ? ' / ' + frame.window.toLocaleString() : ''} tokens`;
    usageContent.replaceChildren(el('h3', 'settings-heading', 'Session'),
      el('p', '', `Context: ${context}`),
      el('p', '', `Estimated cost: ${frame.usd == null ? 'Unavailable' : '$' + frame.usd.toFixed(2)}`),
      el('h3', 'settings-heading', 'Account-wide subscription quotas'));
    if (!frame.providers) usageContent.append(el('p', '', 'Only a host owner can view quotas.'));
    else if (!frame.providers.length) usageContent.append(el('p', '', 'No subscription backend configured.'));
    else window.niwaHostAccountView.appendQuotas(usageContent, frame.providers);
  }
  function initSettings() {
    document.getElementById('settings-rename')?.addEventListener('click', () => {
      const name = document.getElementById('settings-name').value.trim();
      if (name) recoveryAction('rename', name);
    });
    const model = document.getElementById('settings-model');
    const preset = document.getElementById('settings-preset');
    const apply = document.getElementById('settings-preset-apply');
    // Like the mode, the model applies on pick and the sheet keeps showing
    // the current one until the host's recovery frame confirms the change.
    model?.addEventListener('change', () => {
      const wanted = model.value;
      model.value = recoveryFrame?.model || '';
      if (wanted && wanted !== recoveryFrame?.model) recoveryAction('model', wanted);
    });
    const effort = document.getElementById('settings-effort');
    effort?.addEventListener('change', () => {
      const wanted = effort.value || null;
      effort.value = recoveryFrame?.effort || '';
      const efforts = recoveryFrame?.efforts || [];
      if (state.owner && efforts.length && (wanted === null || efforts.includes(wanted))
          && wanted !== (recoveryFrame?.effort || null)) recoveryAction('effort', wanted);
    });
    apply?.addEventListener('click', () => {
      const name = preset.value;
      if (name) {
        confirmInSheet(document.getElementById('settings-preset-group'), apply,
          `Apply preset ${name}? It replaces the model, tools and agents.`,
          'Apply', () => recoveryAction('preset', name));
      }
    });
    document.getElementById('signin-cancel')?.addEventListener('click', () => {
      recoveryAction('cancel-login', null, {provider: recoveryFrame?.provider});
    });
  }
  function renderRecoveryAuth(frame) {
    const auth = document.getElementById('recovery-auth');
    if (!auth) return;
    const status = frame.auth?.status;
    auth.dataset.operation = status === 'login' ? frame.auth.id || '' : '';
    auth.replaceChildren();
    auth.className = `recovery-auth${authActive(frame) ? ' active' : ''}`;
    if (!frame.auth) return;
    // One numbered step per row, in the order the owner takes them, with
    // phone-sized targets: open the page, bring its code back, finish.
    // The primary emphasis sits on the step that is next.
    let steps = 0;
    const step = (...nodes) => auth.append(el('i', 'auth-step', String(++steps)), ...nodes);
    auth.append(el('p', 'auth-message', frame.auth.message || ''));
    let link = null;
    if (frame.auth.url && /^https:\/\/(auth\.openai\.com|claude\.ai|claude\.com|platform\.claude\.com)\//.test(frame.auth.url)) {
      link = el('a', 'btn auth-open', 'Open sign-in page ↗');
      link.href = frame.auth.url; link.target = '_blank'; link.rel = 'noopener noreferrer';
      link.addEventListener('click', () => { link.className = 'btn quiet auth-open'; });
      step(link);
    }
    if (frame.auth.code) {
      const code = el('code', 'auth-code', frame.auth.code);
      step(el('p', 'auth-hint', 'Enter this one-time code there:'));
      auth.append(code);
      if (navigator.clipboard?.writeText) {
        const copy = settingsButton(auth, 'Copy', 'Copy the one-time code', () => {
          navigator.clipboard.writeText(frame.auth.code).then(() => { copy.textContent = 'Copied'; }, () => {});
        });
        copy.className = 'btn quiet auth-aside';
      }
    } else if (status === 'login' && frame.auth.url) {
      const label = el('label', 'auth-hint', 'Then paste the code the page shows you:');
      const input = document.createElement('input');
      input.type = 'password'; input.autocomplete = 'off'; input.className = 'sheet-input';
      input.id = 'recovery-auth-code'; label.htmlFor = input.id;
      input.placeholder = 'Paste the code it shows';
      input.setAttribute('aria-label', 'Full authorization code');
      input.setAttribute('autocapitalize', 'off'); input.spellcheck = false;
      step(label);
      auth.append(input);
      const complete = el('button', 'btn quiet auth-complete', 'Complete sign-in');
      complete.type = 'button'; complete.title = 'Complete sign-in'; complete.disabled = true;
      const typed = () => {
        const ready = Boolean(input.value.trim());
        complete.disabled = !ready;
        complete.className = `btn${ready ? '' : ' quiet'} auth-complete`;
        if (ready && link) link.className = 'btn quiet auth-open';
      };
      input.addEventListener('input', typed);
      if (navigator.clipboard?.readText) {
        settingsButton(auth, 'Paste', 'Paste the code from the clipboard', () => {
          navigator.clipboard.readText().then(text => { input.value = text.trim(); typed(); }, () => input.focus());
        }).className = 'btn quiet auth-aside';
      }
      complete.addEventListener('click', () => {
        const value = input.value.trim(); input.value = ''; typed();
        if (value) recoveryAction('login-code', value, {provider: frame.provider, id: frame.auth.id});
      });
      step(complete);
    }
  }


  /* -- Status strip -------------------------------------------------- */
  const pendingSchedulesButton = document.getElementById('pending-schedules-button');
  const pendingSchedules = document.getElementById('pending-schedules');
  const pendingWakeUpsList = document.getElementById('pending-wake-ups-list');
  const workspaceList = document.getElementById('pending-workspace-list');
  let wakeUps = [], workspaceJobs = [];
  let pendingWakeUpChunks = [];
  let roomWorkspace = null, scheduleFeed = null;
  pendingSchedulesButton.addEventListener('click', () => pendingSchedules.showModal());

  function renderScheduleHint() {
    const rows = [...wakeUps, ...workspaceJobs];
    const next = rows.reduce((a, b) => !a || b.due < a.due ? b : a, null);
    const more = rows.length - 1;
    const label = workspaceJobs.length ? 'Pending schedules' : 'Pending wake-ups';
    pendingSchedulesButton.hidden = !next;
    pendingSchedulesButton.textContent = next ? `◷ ${next.short}${more ? ` +${more}` : ''}` : '';
    pendingSchedulesButton.setAttribute('aria-label', next
      ? `${label}: ${next.short}${more ? ` and ${more} more` : ''}` : label);
    fillActivityRow('activity-schedules', next?.short,
                    next && `${next.note || next.name || label}${more ? ` · +${more} more` : ''}`)
      ?.setAttribute('aria-label', pendingSchedulesButton.getAttribute('aria-label'));
    renderStatusLine();
  }

  function renderPendingWakeUps(rows = []) {
    wakeUps = rows;
    renderScheduleHint();
    pendingWakeUpsList.replaceChildren();
    if (!rows.length) {
      pendingWakeUpsList.append(el('li', '', 'No pending wake-ups.'));
      return;
    }
    for (const row of rows) {
      const item = el('li', '', row.time);
      if (typeof row.note === 'string') item.append(el('p', 'pending-wake-up-note', row.note));
      pendingWakeUpsList.append(item);
    }
  }

  function renderWorkspaceJobs(rows = []) {
    workspaceJobs = rows;
    workspaceList.replaceChildren();
    for (const row of rows) {
      const item = el('li', '', row.time);
      if (typeof row.name === 'string') item.append(el('p', 'pending-wake-up-note', row.name));
      workspaceList.append(item);
    }
    document.getElementById('pending-workspace').hidden = rows.length === 0;
    renderScheduleHint();
  }

  function scheduleRow(row) {
    return Number.isFinite(row?.due) && typeof row.short === 'string' && typeof row.time === 'string';
  }

  function receivePendingWakeUps(frame) {
    if (!Array.isArray(frame.records)) return;
    pendingWakeUpChunks.push(...frame.records.filter(scheduleRow));
    if (frame.final === true) {
      renderPendingWakeUps(pendingWakeUpChunks);
      pendingWakeUpChunks = [];
    }
  }

  function renderSteer() {
    if (!steerButton) return;
    steerButton.hidden = !state.connected || !state.busy || !state.steerTurn || state.readOnly
      || state.armed.length > 0 || !['main', 'all'].includes(state.filter);
    steerButton.disabled = steeringDraft !== null;
  }
  // One home for session state, the way the Emacs mode line reports it,
  // instead of the same facts scattered across three corners.
  function renderModeline() {
    renderSteer();
    stopButton.hidden = !state.connected || !state.busy;
    document.getElementById('assistant-working').hidden = !state.connected || !state.busy;
    if (!modeline) return;
    modeline.replaceChildren();
    modeline.append(connection);
    const add = (text, className, title) => {
      if (!text) return;
      // An owner's model opens the settings that change them.
      const link = Boolean(state.owner && recoveryFrame && title);
      const node = el(link ? 'button' : 'span', link ? 'ml ml-link' : className || 'ml', text);
      if (link) { node.type = 'button'; node.addEventListener('click', openSettings); }
      if (title) node.title = title;
      modeline.append(node);
    };
    add(state.model, 'ml', 'Model this session uses');
    // Plan is a mode a guest can enter from a chip, so it has to be
    // visible afterwards -- otherwise the session silently behaves
    // differently than the transcript suggests.
    if (state.plan) add('plan', 'ml plan');
    goal.renderChip(modeline);
    const tail = el('span', 'ml tail');
    const bits = [];
    if (state.pending) {
      bits.push(`${state.pending} queued${state.paused ? ' · paused' : ''}`);
    }
    tail.textContent = bits.join(' · ');
    if (state.owner && recoveryFrame) {
      const attention = needsAttention(recoveryFrame);
      const settings = el('button', `ml settings-button${attention ? ' attention' : ''}`,
                          attention ? 'Needs attention' : 'Settings');
      settings.type = 'button';
      settings.title = attention
        ? 'Something needs your decision before the session can go on'
        : 'Model, preset and sign-in for this session';
      settings.addEventListener('click', openSettings);
      modeline.append(settings);
    }
    modeline.append(tail, lateDelivery);
    renderStatusLine();
  }

  // A phone's dock keeps one height.  The status line's left half says how
  // the session stands and opens its settings; the right half names the two
  // most urgent things going on and opens the Activity sheet, which holds
  // what a wider window stacks above the composer.
  const compactDock = window.matchMedia('(max-width:640px)');
  const statusSession = document.getElementById('status-session');
  const statusActivity = document.getElementById('status-activity');
  const activitySheet = document.getElementById('activity-sheet');

  // What is going on as [count, words], most urgent first: what waits on a
  // person, then what runs, then what is merely due.
  function activityFacts() {
    const work = background.tally();
    const queued = Math.max(state.pending, state.ownQueue?.length || 0);
    const scheduled = wakeUps.length + workspaceJobs.length;
    return [
      [work.blocked, `${work.blocked} blocked`],
      [state.paused ? queued : 0, `${queued} queued, paused`],
      [lateDelivery.textContent ? 1 : 0, 'late wake-up'],
      [work.running, `${work.running} running`],
      [state.paused ? 0 : queued, `${queued} queued`],
      [scheduled, `${scheduled} scheduled`],
      [goal.summary() ? 1 : 0, goal.summary()?.label.toLowerCase()],
      [work.finished, `${work.finished} finished`],
      [work.omitted ? 1 : 0, 'work not shown'],
    ].filter(([count]) => count);
  }

  // One of the sheet's standing rows: a short LABEL and TEXT, gone without TEXT.
  function fillActivityRow(id, label, text) {
    const row = document.getElementById(id);
    if (!row) return null;
    row.parentElement.hidden = !text;
    row.querySelector('small').textContent = label || '';
    row.querySelector('.activity-text').textContent = text || '';
    return row;
  }

  function setActivityOpen(open) {
    if (!activitySheet || open === activitySheet.hasAttribute('data-open')) return;
    activitySheet.toggleAttribute('data-open', open);
    statusActivity.setAttribute('aria-expanded', String(open));
    // Only an open sheet is a dialog; a wide window shows its parts in the dock.
    const panel = activitySheet.querySelector('.activity-panel');
    if (open) {
      panel.setAttribute('role', 'dialog');
      document.getElementById('activity-close').focus({preventScroll: true});
    } else {
      panel.removeAttribute('role');
      if (activitySheet.contains(document.activeElement)) statusActivity.focus({preventScroll: true});
    }
  }

  function renderStatusLine() {
    if (!statusSession || !statusActivity) return;
    const owner = Boolean(state.owner && recoveryFrame);
    const attention = owner && needsAttention(recoveryFrame);
    const words = state.connected ? [state.model, state.plan && 'plan'].filter(Boolean) : [];
    statusSession.replaceChildren(el('i', state.connected && state.busy ? 'status-spin'
      : `status-dot${connection.classList.contains('connected') ? ' ok' : ''}`));
    if (attention) statusSession.append(el('b', '', recoveryFrame.paused === true ? 'Paused' : 'Attention'));
    // The connection's own words stay the page's one copy of them.
    const said = el('span', '', words.join(' · '));
    said.dataset.state = connection.textContent;
    statusSession.append(said);
    statusSession.classList.toggle('attention', attention);
    statusSession.classList.toggle('ended', connection.classList.contains('ended'));
    statusSession.disabled = !owner;
    statusSession.title = !owner ? ''
      : attention ? 'Something needs your decision before the session can go on'
        : 'Model, preset and sign-in for this session';

    const facts = activityFacts();
    const rest = facts.slice(2).reduce((sum, [count]) => sum + count, 0);
    const summary = facts.slice(0, 2).map(([, text]) => text).join(' · ') + (rest ? ` · +${rest}` : '');
    statusActivity.hidden = !facts.length && !owner;
    const chevron = el('span', 'status-chev', '›');
    chevron.setAttribute('aria-hidden', 'true');
    statusActivity.replaceChildren(el('span', '', summary || 'Settings'), chevron);
    statusActivity.classList.toggle('quiet', !facts.length);
    if (facts.length) statusActivity.setAttribute('aria-label', `Activity: ${summary}`);
    else statusActivity.removeAttribute('aria-label');

    const aim = goal.summary();
    fillActivityRow('activity-late', '', lateDelivery.textContent);
    fillActivityRow('activity-goal', aim?.label, aim?.text);
    document.getElementById('activity-later').hidden =
      !aim && !lateDelivery.textContent && !wakeUps.length && !workspaceJobs.length;
    // The count adds to the listed prompts when others wait too, or none moves.
    const own = state.ownQueue?.length || 0;
    const note = document.getElementById('activity-queue-note');
    note.hidden = !state.pending || (state.pending <= own && !state.paused);
    note.textContent = `${plural(state.pending, 'follow-up')} waiting${state.paused ? ' — delivery paused in Emacs' : ''}`;
    document.getElementById('activity-queue').hidden = !state.pending && !own;
    document.getElementById('activity-empty').hidden = facts.length > 0;
  }

  statusSession?.addEventListener('click', openSettings);
  statusActivity?.addEventListener('click', () => {
    if (activityFacts().length) setActivityOpen(true); else openSettings();
  });
  for (const id of ['activity-close', 'activity-scrim']) {
    document.getElementById(id)?.addEventListener('click', () => setActivityOpen(false));
  }
  activitySheet?.addEventListener('keydown', event => { if (event.key === 'Escape') setActivityOpen(false); });
  document.getElementById('activity-schedules')?.addEventListener('click', () => pendingSchedules.showModal());
  document.getElementById('activity-goal')?.addEventListener('click', goal.open);
  compactDock.addEventListener('change', () => { setActivityOpen(false); background.refresh(); });

  function updateRecordElement(record, previous) {
    const current = state.elements.get(record.id);
    const turn = window.niwaTranscriptRenderer.renderRecord(
      record, scopeChip, artifacts.open, previous || current, openExecutionResult,
      path => agents.open({path}), destinationURL, state.owner ? openReportTask : null, state.owner ? openOutboxSend : null);
    if (current) {
      turn.hidden = current.hidden;
      current.replaceWith(turn);
    } else {
      transcript.append(turn);
    }
    state.elements.set(record.id, turn);
    return turn;
  }

  function replaceSnapshot(records) {
    const previous = new Map(state.elements);
    state.records.clear();
    state.elements.clear();
    state.unseen.clear();
    transcript.replaceChildren();
    records.forEach(record => {
      if (record && typeof record.id === 'string') state.records.set(record.id, record);
    });
    state.records.forEach(record => {
      updateRecordElement(record, previous.get(record.id));
    });
    refreshFilter();
    editing.refreshConversation();
    window.niwaTranscriptRenderer.markContinuations(transcript);
    scheduleLiveScroll();
    updateLiveAffordance();
  }

  function updateRecord(record) {
    if (!record || typeof record.id !== 'string') return;
    state.records.set(record.id, record);
    // Activity outside the selected filter earns its tab an unseen dot.
    if (!recordVisible(record)) state.unseen.add(scopeKey(record) || 'main');
    updateRecordElement(record);
    refreshFilter();
    window.niwaTranscriptRenderer.markContinuations(transcript);
    scheduleLiveScroll();
    updateLiveAffordance();
  }

  function removeRecords(ids) {
    const itemHistoryChanged = (Array.isArray(ids) ? ids : [])
      .some(id => state.records.get(id)?.shared?.itemId);
    (Array.isArray(ids) ? ids : []).forEach(id => {
      state.records.delete(id);
      const turn = state.elements.get(id);
      if (turn) turn.remove();
      state.elements.delete(id);
    });
    refreshFilter();
    if (itemHistoryChanged) editing.refreshConversation();
    window.niwaTranscriptRenderer.markContinuations(transcript);
  }

  /* -- Discussion filter --------------------------------------------- */
  // Shared items (whiteboards, documents, artifacts) are discussions:
  // records carry their scope, the strip lists each one, and the composer
  // replies into the one selected. The menu is derived client-side, so
  // filtering is per-guest and costs no round-trips.
  const scopeKey = record => window.niwaTranscriptRenderer.scopeKey(record);
  const itemScope = key => typeof key === 'string' && key.startsWith('item:');

  function recordVisible(record) {
    if (state.filter === 'all') return true;
    if (state.filter === 'main') return !scopeKey(record);
    return scopeKey(record) === state.filter;
  }

  function itemTitle(key) {
    const id = key.slice('item:'.length);
    const clip = title => (title.length > 32 ? `${title.slice(0, 29)}…` : title);
    // The host's item list names a whiteboard or document as it is now,
    // including one with no turns yet.
    const listed = editing.title(id);
    if (listed) return clip(listed);
    for (const record of state.records.values()) {
      const shared = record.shared;
      if (record.item === id && shared && typeof shared.title === 'string' && shared.title) {
        return clip(shared.title);
      }
    }
    return id.startsWith('artifact:') ? id.slice('artifact:'.length) : 'Shared item';
  }

  // The chip and tab label for a discussion scope.
  const scopeLabel = id => `◇ ${itemTitle(id)}`;

  // A deleted item's turns stay in the room, under All, but it has no
  // discussion left to show or send into: no tab, and a chip that says so.
  let deletedScopes = new Set();
  function scopeChip(scope) {
    return {label: scopeLabel(scope), gone: deletedScopes.has(scope)};
  }

  // Whether SCOPE's discussion still has its item: false once the host has
  // deleted it, null while the host has not yet listed its shared items.
  // CARDS returns the latest artifact card per store artifact.
  function scopePresent(scope, cards) {
    const id = scope.slice('item:'.length);
    if (!id.startsWith('artifact:')) return editing.present(id);
    const artifact = id.slice('artifact:'.length);
    if (storeArtifacts) return storeArtifacts.get(artifact)?.missing === false;
    return cards().get(artifact)?.missing !== true;
  }

  // Send TEXT and attachment IMAGES into item ID's conversation; say why
  // when that fails.
  async function discussItem(id, text, images = []) {
    try {
      if (id.startsWith('artifact:')) {
        await artifacts.discuss(id.slice('artifact:'.length), text, images);
      } else {
        await editing.ask(id, text, images);
      }
      flashNotice(`Sent to ${scopeLabel(`item:${id}`)}.`);
      return true;
    } catch (error) {
      flashNotice(error && error.message ? error.message : 'The message could not be sent.');
      return false;
    }
  }

  function selectFilter(value) {
    state.filter = value;
    // Selecting a tab is looking at it; All shows everything.
    if (value === 'all') state.unseen.clear();
    else state.unseen.delete(value);
    refreshFilter();
  }
  // A turn's discussion chip switches the room into that discussion.
  if (transcript) {
    transcript.addEventListener('click', event => {
      const chip = event.target && typeof event.target.closest === 'function'
        ? event.target.closest('.dirchip[data-scope]') : null;
      if (chip) selectFilter(chip.dataset.scope);
      const fork = event.target && typeof event.target.closest === 'function'
        ? event.target.closest('.forkbtn[data-fork-point]') : null;
      if (fork) sessions.fork(fork.dataset.forkPoint);
      const history = event.target && typeof event.target.closest === 'function'
        ? event.target.closest('.message-action[data-history-id]') : null;
      if (history) sessions.historyAction(
        history.dataset.messageAction, history.dataset.historyId, history,
        history.dataset.historyTurn === undefined ? null : Number(history.dataset.historyTurn));
    });
  }

  function refreshFilter() {
    renderEmptyState();
    if (filterNav) {
      const ids = [];
      const counts = {all: 0, main: 0};
      state.records.forEach(record => {
        counts.all++;
        const scope = scopeKey(record);
        if (scope) {
          if (!ids.includes(scope)) ids.push(scope);
          counts[scope] = (counts[scope] || 0) + 1;
        } else {
          counts.main++;
        }
      });
      let cards = null;
      const latestCards = () => {
        if (!cards) {
          cards = new Map();
          for (const record of [...history.artifacts(), ...state.records.values()]) {
            if (record.artifact) cards.set(record.store || record.artifact, record);
          }
        }
        return cards;
      };
      // The docked item is the chat's subject before its first turn, too,
      // and its tab stays chosen after the item closes.
      const dockedItem = editing.dockedItem();
      for (const scope of [dockedItem && `item:${dockedItem}`, itemScope(state.filter) && state.filter]) {
        if (scope && !ids.includes(scope)) ids.push(scope);
      }
      const presence = new Map(ids.map(id => [id, scopePresent(id, latestCards)]));
      const deleted = new Set(ids.filter(id => presence.get(id) === false));
      const changed = [...deleted, ...deletedScopes].filter(id => deleted.has(id) !== deletedScopes.has(id));
      deletedScopes = deleted;
      if (changed.length) {
        state.records.forEach(record => {
          if (changed.includes(scopeKey(record))) updateRecordElement(record);
        });
      }
      // A shared item's tab waits for the host's item list, so a deleted
      // item's tab does not flash up while a reload replays its turns.
      const listed = ids.filter(id => presence.get(id) === true);
      // All earns its tab only when it shows more than Main chat.
      const all = counts.all > counts.main;
      // The strip is part of the surface once connected, even with no
      // discussion yet: an always-present control needs no discovering.
      filterNav.hidden = !state.connected;
      // Main chat is the room's home: a lost tab falls back to it.
      if (state.filter === 'all' ? !all
          : state.filter !== 'main' && !listed.includes(state.filter)) {
        state.filter = 'main';
      }
      filterNav.replaceChildren();
      const add = (value, label, dir) => {
        const unseen = state.unseen.has(value);
        const button = el('button',
                          `${dir ? 'dir' : ''}${value === 'all' ? 'all' : ''}${unseen ? ' unseen' : ''}`,
                          label);
        button.type = 'button';
        button.setAttribute('aria-pressed',
                            state.filter === value ? 'true' : 'false');
        button.setAttribute(
          'title',
          value === 'all' ? 'Show every turn'
            : value === 'main' ? 'Show only the main conversation'
              : `Show and reply in ${scopeLabel(value)}`);
        if (counts[value]) {
          button.append(el('span', 'cnt', String(counts[value])));
        }
        button.addEventListener('click', () => selectFilter(value));
        filterNav.append(button);
      };
      add('main', 'Main chat');
      listed.forEach(id => add(id, scopeLabel(id), true));
      if (all) add('all', 'All');
    }
    state.records.forEach(record => {
      const turn = state.elements.get(record.id);
      if (turn) turn.hidden = !recordVisible(record);
    });
    window.niwaTranscriptRenderer.groupActivity(transcript);
    artifacts.render([...history.artifacts(), ...state.records.values()]);
    editing.conversation();
    // The composer follows the filter, so say where a prompt will land.
    if (composerInput && !state.armed.length) {
      composerInput.placeholder = placeholderForFilter();
    }
    renderComposerScope();
    // Every transcript, filter and history change passes through here.
    pinnedPrompt.refresh();
  }

  function placeholderForFilter() {
    if (itemScope(state.filter)) return `Message ${scopeLabel(state.filter)}…`;
    if (state.owner && state.roomKind === 'workspace') return 'Ask or delegate…';
    if (state.owner && state.roomKind === 'task') return 'Steer this task…';
    return 'Queue a follow-up for the session…';
  }

  // Show the next send's invocation and audience without touching its draft.
  function renderComposerScope() {
    renderSteer();
    if (!composerScope) return;
    composerScope.replaceChildren();
    const scoped = state.filter !== 'all' && state.filter !== 'main';
    const guidance = !scoped && state.issueContext.length
      ? `Private guidance · ${state.issueContext.join(', ')}` : '';
    if (state.armed.length) {
      composerScope.hidden = false;
      composerScope.className = 'composer-scope armed';
      state.armed.forEach(entry => {
        const chip = el('span', 'scope-selection',
          `${entry.kind === 'skill' ? 'Uses' : 'Runs'} ${sigilFor(entry.kind)}${entry.name}`);
        const clear = el('button', 'scope-clear', '✕');
        clear.type = 'button';
        clear.setAttribute('aria-label', `Remove ${sigilFor(entry.kind)}${entry.name}`);
        clear.addEventListener('click', () => {
          setArmedInvocation(state.armed.filter(item => item !== entry));
          composerInput.focus();
        });
        chip.append(clear);
        composerScope.append(chip);
      });
      if (guidance) composerScope.append(el('span', 'scope-selection', guidance));
      return;
    }
    composerScope.className = 'composer-scope';
    composerScope.hidden = !scoped && !guidance;
    if (scoped) {
      composerScope.append(`Sends to ${scopeLabel(state.filter)} · its own conversation`);
    } else if (guidance) {
      composerScope.append(guidance);
    }
  }

  /* -- Pending interactions ------------------------------------------ */
  // The host presents permission/patch/plan prompts to full-link guests;
  // the first answer (here or in Emacs) settles them everywhere.

  const requestView = window.niwaRequestView.create({requests, el, send, state});
  const renderRequest = requestView.render;
  const removeRequest = requestView.remove;
  const clearRequests = requestView.clear;

  /* -- Attachments --------------------------------------------------- */

  const tray = window.niwaAttachments.create(
    {list: attachments, notice: flashNotice, shareable: true});
  // Attachments marked for the project go there as their original files,
  // beside the prompt, which carries its own copies.
  function shareToProject(items) {
    items.filter(item => item.share && item.file).forEach(item => {
      uploads.upload(item.file, '', {rename: true})
        .then(path => flashNotice(`${path} added to the project.`))
        .catch(error => flashNotice(error.message));
    });
  }
  const addFiles = files => tray.add(files);
  let submitting = false;

  /* -- Composer ------------------------------------------------------ */

  // One random id per browser, minted on first use. It lets the host
  // match this guest's own queued entries across reconnects and page
  // reloads; peer numbers cannot, because the relay reassigns them.
  function guestId() {
    let id = null;
    try { id = localStorage.getItem('niwa-guest-id'); }
    catch (_error) { /* storage unavailable */ }
    if (id && /^[A-Za-z0-9_-]{8,64}$/.test(id)) return id;
    const bytes = crypto.getRandomValues(new Uint8Array(12));
    id = base64urlEncode(bytes);
    try { localStorage.setItem('niwa-guest-id', id); }
    catch (_error) { /* per-page id then */ }
    return id;
  }

  function setComposerVisible(visible) {
    if (composer) composer.hidden = !visible;
    // Any writable guest may ask for a session; an owner link is what
    // decides whether asking is granted outright or put to the host.
    // A grant to this one session cannot ask for another.
    sessions.setVisible(visible && !state.scoped);
  }

  // The host roster is the discovery surface. Skills combine in one
  // message; a slash command is a single action. Selection never sends.
  function sigilFor(kind) {
    return kind === 'skill' ? '$' : '/';
  }

  function setArmedInvocation(entries) {
    // Roster updates change hints, not the selection or its focused Remove button.
    if (entries !== state.armed) {
      state.armed = entries || [];
      renderComposerScope();
    }
    if (composerInput) {
      const entry = state.armed[0];
      composerInput.placeholder = state.armed.length > 1
        ? 'Message for the selected skills…'
        : entry
          ? (entry.hint
             ? `Arguments for ${sigilFor(entry.kind)}${entry.name} — ${entry.hint}`
             : `${sigilFor(entry.kind)}${entry.name} — no arguments needed`)
          : placeholderForFilter();
    }
    renderSkillChips();
  }

  function renderSkillChips() {
    if (!skillChips) return;
    skillChips.replaceChildren();
    if (commandsBox) commandsBox.hidden = state.roster.length === 0;
    if (commandsSummary) {
      commandsSummary.textContent = plural(state.roster.length, 'command');
    }
    skillsButton.hidden = !state.roster.length;
    state.roster.forEach(entry => {
      const armed = state.armed.includes(entry);
      const chip = el('button', `skill-chip${armed ? ' armed' : ''}`,
                      `${sigilFor(entry.kind)}${entry.name}`);
      chip.type = 'button';
      chip.hidden = !`${entry.name} ${entry.hint || ''}`.toLowerCase().includes(skillSearch.value.toLowerCase().trim());
      chip.setAttribute('aria-pressed', armed ? 'true' : 'false');
      chip.setAttribute(
        'title',
        `${armed ? 'Cancel' : 'Prepare'} ${sigilFor(entry.kind)}${entry.name}`
        + (entry.hint ? ` — arguments: ${entry.hint}` : ' — takes no arguments'));
      chip.addEventListener('click', () => {
        const selected = state.armed.filter(item => item.kind === 'skill');
        if (!armed && entry.kind === 'skill' && selected.length >= 6) {
          flashNotice('Select up to six skills for one message.');
          return;
        }
        setArmedInvocation(armed
          ? state.armed.filter(item => item !== entry)
          : entry.kind === 'skill' ? [...selected, entry] : [entry]);
        skillChips.children[state.roster.indexOf(entry)].focus({preventScroll: true});
      });
      skillChips.append(chip);
    });
  }

  function showSkillChips(entries, refresh = false) {
    const armed = refresh ? state.armed : [];
    const focused = refresh && skillChips
      ? state.roster[Array.from(skillChips.children).indexOf(document.activeElement)]
      : null;
    state.roster = (Array.isArray(entries) ? entries : [])
      .filter(entry => entry && typeof entry.name === 'string' && entry.name)
      .map(entry => {
        const kind = entry.kind === 'skill' ? 'skill' : 'command';
        const existing = armed.find(item => item.name === entry.name && item.kind === kind);
        return Object.assign(existing || {}, {
          name: entry.name, kind, hint: typeof entry.hint === 'string' ? entry.hint : null,
        });
      });
    // Keep an unavailable selection explicit until it returns or is removed.
    setArmedInvocation(armed);
    if (focused) {
      const index = state.roster.findIndex(item => item.name === focused.name && item.kind === focused.kind);
      const chip = skillChips.children[index];
      (chip && !chip.hidden ? chip : state.roster.length ? skillSearch : composerInput)
        .focus({preventScroll: true});
    }
    summarizeSession('commands',
      state.roster.length ? plural(state.roster.length, 'command') : '');
  }

  // The guest's own pending prompts, echoed back per-peer by the host:
  // a persistent card with live position and a retract control, so a
  // queued prompt never reads as swallowed.
  function showOwnQueue(entries) {
    state.ownQueue = entries;
    artifacts.queue(entries);
    editing.conversation();
    if (!ownQueue) return;
    ownQueue.replaceChildren();
    ownQueue.hidden = entries.length === 0;
    // The same prompts as rows of the phone's Activity sheet.
    const rows = document.getElementById('activity-queue-list');
    rows?.replaceChildren();
    entries.forEach(entry => {
      if (!entry || typeof entry.id !== 'number') return;
      const text = typeof entry.shared?.text === 'string' ? entry.shared.text
        : typeof entry.text === 'string' ? entry.text : '';
      const retractButton = () => {
        const retract = el('button', 'btn quiet', 'Retract');
        retract.type = 'button';
        retract.setAttribute('title', 'Take this prompt back out of the queue');
        retract.addEventListener('click', () => {
          send({t: 'retract', id: entry.id});
        });
        return retract;
      };
      const card = el('section', 'own-entry');
      card.append(el('span', 'rhead',
                     typeof entry.position === 'number'
                     ? `Your queued prompt · #${entry.position} in line`
                     : 'Your queued prompt'));
      card.append(el('p', 'own-text', text));
      const controls = el('div', 'request-controls');
      controls.append(retractButton());
      card.append(controls);
      ownQueue.append(card);
      if (!rows) return;
      const row = el('li');
      row.append(el('span', 'activity-glyph', typeof entry.position === 'number' ? String(entry.position) : '·'),
                 el('span', 'activity-text', text), retractButton());
      rows.append(row);
    });
    renderStatusLine();
  }

  // How many follow-ups are waiting, and whether the host has delivery
  // paused -- otherwise a queued prompt on a busy session looks dropped.
  function showQueueState(frame) {
    state.pending = typeof frame.pending === 'number' ? frame.pending : 0;
    state.paused = frame.paused === true;
    editing.conversation();
    renderModeline();
    renderQueueAttention();
    if (!queueState) return;
    const pending = state.pending;
    queueState.hidden = pending === 0;
    queueState.className = `queue-state${frame.paused === true ? ' paused' : ''}`;
    if (pending === 0) return;
    queueState.textContent =
      `${pending} follow-up${pending === 1 ? '' : 's'} waiting`
      + (frame.paused === true ? ' — delivery paused in Emacs' : '');
  }

  /* -- Frame handling ------------------------------------------------ */

  function showLateDelivery(text) {
    lateDelivery.textContent = typeof text === 'string' ? text : '';
    lateDelivery.hidden = !lateDelivery.textContent;
    renderStatusLine();
  }

  // Request ids already notified about, so a re-sent card stays silent.
  const notifiedRequests = new Set();

  // Navigation reloads the document. Save the text and caret in the tab,
  // not in the host or alongside the browser's saved room links.
  let draftKey = null;
  function restoreDraft() {
    if (draftKey || !composerInput || !state.owner || state.readOnly
        || !(state.local || state.roomKind)) return;
    draftKey = `niwa-owner-draft:${nav.entry().room}`;
    try {
      const draft = JSON.parse(sessionStorage.getItem(draftKey));
      if (typeof draft?.text !== 'string') return;
      composerInput.value = draft.text;
      composerInput.setSelectionRange(draft.start, draft.end, draft.direction);
    } catch (_error) { /* storage unavailable */ }
  }

  function saveDraft(forget = false) {
    if (!draftKey) return;
    try {
      if (!forget && composerInput.value) {
        sessionStorage.setItem(draftKey, JSON.stringify({
          text: composerInput.value, start: composerInput.selectionStart,
          end: composerInput.selectionEnd, direction: composerInput.selectionDirection,
        }));
      } else sessionStorage.removeItem(draftKey);
    } catch (_error) { /* storage unavailable */ }
  }

  // A room the host re-keyed reloads into its successor at LINK; the text
  // being typed goes along once, whatever the guest's tier.
  const MOVED_DRAFT = 'niwa-moved-draft';
  function carryDraft(link) {
    const next = parseFragment(`#${String(link).split('#')[1] || ''}`);
    saveDraft(true);
    draftKey = null;
    try {
      if (next && composerInput.value) {
        sessionStorage.setItem(MOVED_DRAFT, JSON.stringify({room: next.roomId, text: composerInput.value}));
      }
    } catch (_error) { /* storage unavailable */ }
  }

  function restoreMovedDraft() {
    try {
      const moved = JSON.parse(sessionStorage.getItem(MOVED_DRAFT));
      if (!moved) return;
      sessionStorage.removeItem(MOVED_DRAFT);
      if (moved.room === nav.entry().room && typeof moved.text === 'string' && !composerInput.value) {
        composerInput.value = moved.text;
      }
    } catch (_error) { /* storage unavailable */ }
  }

  window.addEventListener('pagehide', () => saveDraft());

  function showRoomName() {
    const name = state.sessionName;
    const label = state.roomKind === 'workspace' ? `Workspace · ${state.project || 'project'}`
      : name && state.roomKind === 'task' ? `Task · ${name}` : name;
    if (!label || label === state.roomLabel) return;
    state.roomLabel = label;
    if (sessionLabel) sessionLabel.textContent = label;
    if (!state.editorTitle) {
      const marker = document.title.startsWith('● ') ? '● ' : '';
      document.title = `${marker}${label} · niwa`;
    }
    // Owner navigation links belong to the lobby/tab, not the browser-wide
    // Rooms list, whose links can be presented at a lower tier in other tabs.
    if (!state.owner || !state.roomKind) sessions.rememberCurrent(name);
    nav.render();
  }

  function localAccessEnded() {
    showTerminal('Local access ended', 'Run /browser in the Emacs session to open it again.');
  }

  function showTerminal(connectionText, noticeText, {label, href, keepShare = false} = {}) {
    followingLive = false;
    pendingWakeUpChunks = [];
    if (pendingSchedules.open) pendingSchedules.close();
    renderPendingWakeUps();
    if (transport) transport.end();
    state.connected = false;
    showLateDelivery('');
    if (!keepShare) {
      saveDraft(true);
      draftKey = null;
      notifications.forget();
      try { sessionStorage.removeItem('niwa-tab-share'); }
      catch (_error) { /* storage unavailable */ }
      nav.leave();
    }
    notifications.render();
    tray.clear();
    clearRequests();
    showOwnQueue([]);
    agents.close();
    artifacts.close();
    agents.show([]);
    background.reset();
    tasks.show();
    goal.show();
    showQueueState({pending: 0});
    showSkillChips([]);
    setComposerVisible(false);
    sessions.setInviteVisible(false);
    document.getElementById('lobby').hidden = true;
    document.getElementById('host').hidden = true;
    refreshFilter();
    renderModeline();
    setConnection(connectionText, 'ended');
    showNotice('');
    document.getElementById('terminal-title').textContent = connectionText;
    document.getElementById('terminal-message').textContent = noticeText;
    const actionLink = document.getElementById('terminal-action');
    actionLink.hidden = !href;
    actionLink.textContent = label || '';
    if (href) actionLink.href = href;
    else actionLink.removeAttribute('href');
    document.getElementById('terminal-state').hidden = false;
    // Keep the editor and its pending changes in place when the room ends.
    const banner = document.getElementById('editing-terminal');
    banner.replaceChildren(el('strong', '', connectionText), ` — ${noticeText}`);
    if (href) {
      const link = el('a', '', label);
      link.href = href;
      link.target = '_blank';
      link.rel = 'noopener';
      banner.append(' ', link);
    }
    banner.hidden = false;
    window.scrollTo({top: 0, behavior: 'instant'});
  }

  // VALUE is the host's word on the project's lobby: an owner's link to it,
  // true while it runs, or false. A link is kept with this browser's rooms.
  function showLobbyState(value) {
    if (typeof value === 'string' && value) {
      state.lobby = value;
      sessions.rememberLobby(value, `Lobby · ${state.project || 'project'}`);
    } else if (value === true || value === false) {
      state.lobby = value;
    }
    syncScheduleFeed();
    nav.render();
  }

  function syncScheduleFeed() {
    const link = roomWorkspace && state.lobby && (typeof state.lobby === 'string' && state.owner
      ? state.lobby : sessions.lobbyLink());
    watchLobbySchedules(link || null);
  }

  window.addEventListener('storage', event => {
    if (!event.key || event.key === 'niwa-rooms') syncScheduleFeed();
  });

  async function watchLobbySchedules(link) {
    if (scheduleFeed?.link === link && scheduleFeed.workspace === roomWorkspace) return;
    if (scheduleFeed) {
      scheduleFeed.transport?.end();
      scheduleFeed = null;
      renderWorkspaceJobs();
    }
    if (!link) return;
    const held = parseFragment(link.split('#')[1]);
    if (!held) return;
    const feed = scheduleFeed = {link, workspace: roomWorkspace};
    try {
      const key = await importKey(held.keyBytes);
      if (scheduleFeed !== feed) return;
      feed.transport = transportApi.create({
        roomId: held.roomId, key, giveUpMs: GIVE_UP_MS, joinGraceMs: JOIN_GRACE_MS,
        // A name needs write access to both rooms; reads never need an owner token.
        hello: () => helloFrame({writeToken: !state.readOnly && held.writeToken},
                                {scheduleWorkspace: feed.workspace}),
        onOpen() {}, onConnection: () => renderWorkspaceJobs(),
        onGiveUp: () => watchLobbySchedules(null),
        onFrame(frame) {
          if (frame.t === 'bye') watchLobbySchedules(null);
          if (frame.t !== 'workspace-schedules' || !frame.nonce) return;
          // Transport checked this socket's nonce; a stored workspace label is not proof.
          if (frame.workspace !== feed.workspace) { watchLobbySchedules(null); return; }
          renderWorkspaceJobs(Array.isArray(frame.records) ? frame.records.filter(scheduleRow) : []);
        },
      });
      feed.transport.connect();
    } catch (_error) {
      if (scheduleFeed === feed) watchLobbySchedules(null);
    }
  }

  function handleFrame(frame) {
    if (!frame || typeof frame.t !== 'string') return;
    if (state.local === null && ['welcome', 'lobby', 'host'].includes(frame.t)) {
      state.local = frame.local === true;
      sessions.setInviteVisible(!state.local);
      if (state.local) {
        document.querySelector('#privacy-box p').textContent =
          'Keep this local link private. It grants owner access to your Emacs session, '
          + 'including prompts and tool results. Desktop alerts work only while this tab is open. '
          + 'Run /browser stop in Emacs to end local access.';
        document.querySelector('#rooms .sheet-note').textContent =
          'This tab remembers local links across reloads. Forget removes a link from this list. '
          + 'Run /browser stop in the corresponding Emacs session to revoke access.';
      } else if (state.writable) restoreNotifications();
    }
    if (frame.t === 'usage') {
      renderUsage(frame);
    } else if (frame.t === 'recovery') {
      renderRecovery(frame);
    } else if (frame.t === 'welcome' && frame.room === 'artifact') {
      // An artifact link reaches one artifact for an agent, not a room
      // this viewer can show; say where it belongs and leave the room.
      showTerminal('Artifact link', 'Paste this link into niwa or an MCP client.');
    } else if (frame.t === 'welcome') {
      showLateDelivery(frame.lateDelivery);
      state.readOnly = frame.readOnly !== false;
      state.scoped = frame.scoped === true;
      state.staging = {records: [], live: []};
      pendingWakeUpChunks = [];
      state.connected = true;
      state.busy = null;
      notifications.render();
      if (!state.writable) restoreNotifications();
      setComposerVisible(!state.readOnly);
      showSkillChips(state.readOnly ? [] : frame.commands);
      state.models = Array.isArray(frame.models) ? frame.models : [];
      sessions.setWorkspace(frame.workspace);
      roomWorkspace = frame.nonce && typeof frame.workspace === 'string' ? frame.workspace : null;
      if (typeof frame.project === 'string' && frame.project) state.project = frame.project;
      state.roomKind = frame.roomKind === 'task' || (state.owner && frame.roomKind === 'workspace')
        ? frame.roomKind : null;
      state.workspaceLink = state.owner && state.roomKind === 'task' ? frame.workspaceLink : null;
      state.host = typeof frame.host === 'string' && frame.host ? frame.host : false;
      state.issueContext = [];
      renderComposerScope();
      showLobbyState(frame.lobby);
      showRoomName();
      restoreDraft();
      restoreMovedDraft();
      // Active ui-requests are re-sent after the snapshot on every hello.
      clearRequests();
      // The host sends `queue' only when it changes, so a reconnect
      // starts empty rather than showing the previous socket's count;
      // the own-entry card is rebuilt by the hello reply's echo.
      showQueueState({pending: 0});
      showOwnQueue([]);
      // The host re-sends the roster and task list right after this
      // hello's status, so a reconnect starts clean instead of keeping
      // stale chips.
      agents.show([]);
      tasks.show();
      goal.show();
      setConnection('Loading…', 'connected');
      editing.welcome();
      restoreDestination();
    } else if (frame.t === 'editing' || frame.t === 'editing-event' || frame.t === 'editing-presence') {
      editing.receive(frame);
    } else if (frame.t === 'snapshot-chunk') {
      if (!state.staging) return;
      if (Array.isArray(frame.records)) state.staging.records.push(...frame.records);
      if (frame.final === true) {
        const staged = state.staging;
        state.staging = null;
        replaceSnapshot(staged.records);
        staged.live.forEach(update => {
          if (update.t === 'record') updateRecord(update.record);
          else removeRecords(update.ids);
        });
        setConnection('Connected', 'connected');
        showNotice('');
      }
    } else if (frame.t === 'record') {
      if (state.staging) state.staging.live.push({t: 'record', record: frame.record});
      else updateRecord(frame.record);
    } else if (frame.t === 'remove') {
      if (state.staging) state.staging.live.push({t: 'remove', ids: frame.ids});
      else removeRecords(frame.ids);
    } else if (frame.t === 'late-delivery') {
      showLateDelivery(frame.text);
    } else if (frame.t === 'composer-context' && state.owner && !state.readOnly) {
      state.issueContext = Array.isArray(frame.issues) ? frame.issues.filter(issue => typeof issue === 'string') : [];
      renderComposerScope();
    } else if (frame.t === 'commands' && state.connected && !state.readOnly && Array.isArray(frame.commands)) {
      showSkillChips(frame.commands, true);
    } else if (frame.t === 'queued') {
      flashNotice(typeof frame.position === 'number'
                  ? `Queued — #${frame.position} in line.`
                  : 'Follow-up queued for the session.');
    } else if (frame.t === 'queue') {
      showQueueState(frame);
      showOwnQueue(Array.isArray(frame.own) ? frame.own : []);
    } else if (frame.t === 'agents') {
      agents.show(Array.isArray(frame.agents) ? frame.agents : []);
    } else if (frame.t === 'background-work') {
      background.show(frame);
    } else if (frame.t === 'background-source') {
      showBackgroundSource(frame);
    } else if (frame.t === 'tasks') {
      tasks.show(frame);
    } else if (frame.t === 'goal') {
      goal.show(frame);
    } else if (frame.t === 'pending-wake-ups') {
      receivePendingWakeUps(frame);
    } else if (frame.t === 'agent') {
      agents.handle(frame);
    } else if (frame.t === 'execution-result') {
      showExecutionResult(frame);
    } else if (frame.t === 'history-index' || frame.t === 'history') {
      history.handle(frame);
    } else if (frame.t === 'artifact') {
      artifacts.handle(frame);
    } else if (frame.t === 'discussion') {
      artifacts.handleDiscussion(frame);
    } else if (frame.t === 'artifact-delete') {
      artifacts.handleDelete(frame);
    } else if (frame.t === 'discussions') {
      artifacts.storedDiscussions(frame);
    } else if (frame.t === 'store-artifacts') {
      activeStore().show(frame);
      // An open artifact learns of its new revisions in the lobby too.
      artifacts.storeRows(frame.artifacts);
      if (!lobby.active()) {
        storeArtifacts = new Map(activeStore().rows().map(row => [row.id, row]));
        artifacts.attachedRows(frame.artifacts);
        editing.attachedItems((Array.isArray(frame.artifacts) ? frame.artifacts : [])
          .filter(row => row && row.attached === true && row.item === true).map(row => row.id));
        refreshFilter();
      }
    } else if (frame.t === 'store-action') {
      activeStore().handle(frame);
    } else if (frame.t === 'ui-request') {
      renderRequest(frame);
      // The host re-sends the same request id on every head redraw and
      // re-hello; one interaction earns one notification.
      if (!notifiedRequests.has(frame.reqId)) {
        notifiedRequests.add(frame.reqId);
        notifications.maybeNotify(
          'Pending interaction',
          typeof frame.body === 'string' ? frame.body.slice(0, 120) : '');
      }
    } else if (frame.t === 'ui-request-end') {
      removeRequest(frame.reqId);
      notifiedRequests.delete(frame.reqId);
    } else if (frame.t === 'status') {
      state.turnCount = Number.isInteger(frame.turnCount) ? frame.turnCount : null;
      // Once an owner has the detailed recovery frame, it owns the list.
      if (!state.owner || !recoverySignature) renderRecoveryIssues(frame.issues);
      state.busy = frame.busy === true;
      state.steerTurn = frame.steerTurn;
      if (typeof frame.model === 'string') state.model = frame.model;
      state.plan = frame.plan === true;
      // The session's name heads the room and follows a rename, including
      // the title an unnamed session is given after its first prompt.
      if (typeof frame.name === 'string' && frame.name
          && frame.name !== state.sessionName) {
        state.sessionName = frame.name;
        showRoomName();
      }
      renderModeline();
      editing.conversation();
      artifacts.activity();
    } else if (frame.t === 'lobby') {
      state.models = Array.isArray(frame.models) ? frame.models : [];
      sessions.setWorkspace(frame.workspace);
      if (typeof frame.project === 'string' && frame.project) state.project = frame.project;
      state.host = typeof frame.host === 'string' && frame.host ? frame.host : false;
      const arrived = !lobby.active();
      lobby.show(frame);
      hostView.workspaceSharing(frame.sharing, state.project);
      if (arrived && state.owner) refreshPanels('lobby');
      state.lobbyNotifications = true;
      notifications.render();
      if (sessionLabel && typeof frame.project === 'string') {
        sessionLabel.textContent = `Lobby · ${frame.project}`;
      }
      setConnection('Connected', 'connected');
      nav.render();
      restoreDestination();
    } else if (frame.t === 'host') {
      // The host's word on this link's tier replaces the page's own guess.
      if (typeof frame.owner === 'boolean') state.owner = frame.owner;
      if (typeof frame.writable === 'boolean') state.writable = frame.writable;
      document.body.toggleAttribute('data-owner-link', state.owner);
      const arrived = !hostView.active();
      hostView.show(frame);
      if (sessionLabel) sessionLabel.textContent = hostView.name();
      setConnection('Connected', 'connected');
      nav.render();
      if (arrived && state.owner) refreshPanels('host');
    } else if (['open-workspace', 'workspace-action', 'invitation-action'].includes(frame.t)) {
      hostView.result(frame);
    } else if (frame.t === 'board-list' || frame.t === 'board-copy') {
      boardCopy.onFrame(frame);
    } else if (panelFrame(frame)) {
      // Handled by the panel that owns the frame type.
    } else if (frame.t === 'lobby-session-patch') {
      lobby.patchSession(frame);
    } else if (frame.t === 'lobby-state') {
      showLobbyState(frame.lobby);
    } else if (frame.t === 'presence') {
      presence.show(frame);
      lobby.counts(frame.sessions);
      lobbyStore.counts(frame.artifacts);
    } else if (frame.t === 'open-session') {
      lobby.opened(frame);
    } else if (frame.t === 'delete-session') {
      lobby.deleted(frame);
    } else if (frame.t === 'rename-session') {
      lobby.renamed(frame);
    } else if (frame.t === 'schedule-action') {
      lobby.scheduleResult(frame);
    } else if (frame.t === 'connections-changed') {
      if (state.owner && lobby.active() && lobby.tab() === 'connections') lobby.reload();
    } else if (frame.t === 'connections') {
      lobby.connections(frame.rows, frame.connectors, frame.restricted);
    } else if (frame.t === 'outbox-receipt') {
      showOutboxSend(frame);
    } else if (frame.t === 'connection-action') {
      lobby.connectionResult(frame);
      refreshPanels('connections');
    } else if (frame.t === 'files') {
      files.listed(frame);
    } else if (frame.t === 'file') {
      artifacts.handle(frame);
    } else if (frame.t === 'file-upload') {
      uploads.handle(frame);
    } else if (frame.t === 'file-remove') {
      files.removed(frame);
    } else if (frame.t === 'files-changed') {
      files.changed(frame);
    } else if (frame.t === 'session-models') {
      sessions.showModels(frame.models, frame.efforts);
    } else if (frame.t === 'history-action') {
      sessions.historyResult({reqId: frame.reqId, ok: frame.ok === true, message: frame.message});
    } else if (frame.t === 'new-session') {
      sessions.showResult({
        reqId: frame.reqId, ok: frame.ok === true, message: frame.message,
        link: frame.link, name: frame.name,
      });
      lobby.created(frame);
    } else if (frame.t === 'room') {
      sessions.offerRoom({name: frame.name, link: frame.link});
    } else if (frame.t === 'bye' && frame.reason === 'artifact-deleted') {
      showTerminal('Artifact deleted', 'This artifact was deleted together with '
                   + 'its conversation. Its project lobby lists the others.');
    } else if (frame.t === 'bye' && frame.reason === 'session-deleted') {
      showTerminal('Session deleted', 'This session was deleted from its '
                   + 'project lobby. The lobby lists the others.');
    } else if (frame.t === 'bye' && frame.reason === 'workspace-deleted') {
      showTerminal('Workspace deleted', 'This workspace was deleted from its host.');
    } else if (frame.t === 'bye' && frame.reason === 'revoked') {
      showTerminal('Access ended', 'The invitation that opened this page was revoked, or its '
                   + 'workspace is no longer shared with it. Ask an owner for a new invitation.');
    } else if (frame.t === 'bye' && frame.reason === 'rekeyed' && typeof frame.link === 'string') {
      // Another invitation to this room was revoked: the host moved those
      // who stay to a new room at the tier each holds. The old room is
      // dead, so the new one takes its history entry.
      carryDraft(frame.link);
      nav.leave();
      nav.navigate(frame.link, {}, false);
    } else if (frame.t === 'bye' && frame.reason === 'handoff'
               && typeof frame.link === 'string') {
      // The work moved on, such as a plan accepted into a Worktree fork;
      // the host hands every guest the new room at the tier it holds.
      // An unnamed successor is known only by its ID, which says nothing.
      const name = typeof frame.name === 'string' && frame.name ? frame.name : null;
      // This page offers the room itself; a dock notice would repeat it.
      sessions.offerRoom({name: name || 'New session', link: frame.link},
                         {notice: false});
      showTerminal(name ? `Continued in ${name}` : 'Continued in a new session',
                   'The host moved this work to a new session. Open it to '
                   + 'follow along.',
                   {label: name ? `Open ${name}` : 'Open the new session',
                    href: frame.link});
    } else if (frame.t === 'bye' && frame.reason === 'handoff-failed') {
      showTerminal('Continued in Emacs', state.local
        ? 'The new session could not open here. Run /browser in the new Emacs session.'
        : 'The host moved this work to a new session but could not share it. '
          + 'Ask the host for an invitation to follow along.');
    } else if (frame.t === 'bye' && state.local) {
      localAccessEnded();
    } else if (frame.t === 'bye') {
      showTerminal('Session ended', 'The host has ended this shared session. '
                   + 'Ask the host for a new invitation to continue.');
    } else if (frame.t === 'steer' && steeringDraft !== null) {
      if (frame.ok && composerInput.value === steeringDraft) {
        composerInput.value = '';
        window.niwaComposer.setExpanded(composerInput, false);
      }
      flashNotice(frame.ok ? 'Steering queued for this turn.' : 'Could not steer this turn. Draft kept; use Send for a follow-up.');
      steeringDraft = null;
      renderSteer();
    } else if (frame.t === 'notice') {
      if (frame.kind === 'push-refused') {
        state.pushSubscribed = false;
        notifications.render();
      }
      if (frame.kind === 'completion') {
        if (frame.outcome === 'error') {
          notifications.maybeNotify('Turn failed', 'Open the session for the failure and recovery actions.');
        } else {
          const interrupted = ['aborted', 'lost'].includes(frame.outcome);
          notifications.maybeNotify(interrupted ? 'Turn interrupted' : 'Turn finished',
                                    'The niwa session is idle again.');
        }
      } else if (['notify', 'goal', 'failure'].includes(frame.kind)) {
        notifications.maybeNotify('New niwa activity', 'Open niwa to see the encrypted session update.');
      } else if (typeof frame.message === 'string') showNotice(frame.message);
    } else if (frame.t === 'error') {
      showTerminal(
        'Rejected',
        typeof frame.message === 'string' ? frame.message + (frame.code ? ''
          : '. If the protocol differs, update niwa on the host and reload the viewer.')
          : 'The host rejected this connection.');
    }
    // Unknown frame types from a newer host are tolerated silently.
  }

  if (composer) {
    window.niwaComposer.bind(composerInput, document.getElementById('send-button'));
    composer.addEventListener('submit', async event => {
      event.preventDefault();
      if (submitting || steeringDraft !== null) return;
      submitting = true;
      const text = composerInput.value;
      const armed = state.armed;
      const filter = state.filter;
      const name = names?.current();
      try {
        await tray.settled();
        if (armed.some(entry => !state.roster.includes(entry))) {
          flashNotice('A selected command or skill is no longer available. Remove it to send.');
          return;
        }
        const submittedFiles = tray.items();
        // An armed invocation may legitimately carry no arguments.
        if (!text.trim() && !submittedFiles.length && !armed.length) return;
        if (new TextEncoder().encode(text).length > MAX_PROMPT_BYTES) {
          flashNotice('Prompt too large.');
          return;
        }
        if (itemScope(filter)) {
          // An item discussion is its own conversation about that item;
          // commands belong to the main chat.
          if (armed.length) {
            flashNotice('Commands go to the main chat; select Main chat to send them.');
            return;
          }
          if (!text.trim()) return;
          const sent = await discussItem(filter.slice('item:'.length), text.trim(),
                                         tray.frame(submittedFiles));
          if (sent) {
            if (composerInput.value === text) {
              composerInput.value = '';
              window.niwaComposer.setExpanded(composerInput, false);
            }
            tray.remove(submittedFiles);
            shareToProject(submittedFiles);
          }
          return;
        }
        const frame = {t: 'prompt', name};
        if (armed.length) {
          // The name travels as its own field; the host resolves the
          // sigil and validates against its allowlist. Text is arguments.
          if (armed[0].kind === 'skill') frame.skills = armed.map(entry => entry.name);
          else frame.invoke = armed[0].name;
          frame.text = text.trim();
        } else {
          frame.text = text.trim() || 'See the attached file.';
        }
        if (submittedFiles.length) frame.images = tray.frame(submittedFiles);
        if (!await send(frame)) {
          flashNotice('Connection lost; prompt kept.');
          return;
        }
        if (composerInput.value === text) {
          composerInput.value = '';
          window.niwaComposer.setExpanded(composerInput, false);
        }
        tray.remove(submittedFiles);
        shareToProject(submittedFiles);
        // One tap, one invocation: disarm so the next send is a prompt.
        if (state.armed === armed && armed.length) setArmedInvocation(null);
      } finally {
        submitting = false;
      }
    });
    // The Send button is type="submit", so the form's submit event already
    // covers it; a click handler here would double-send every prompt.
    steerButton?.addEventListener('click', async () => {
      const text = composerInput.value;
      if (submitting || steeringDraft !== null || !text.trim()) return;
      const turn = state.steerTurn;
      submitting = true;
      try { await tray.settled(); } finally { submitting = false; }
      if (turn !== state.steerTurn || steerButton.hidden) return;
      if (tray.items().length) return flashNotice('Steering is text only. Use Send for attachments.');
      if (new TextEncoder().encode(text).length > MAX_PROMPT_BYTES) return flashNotice('Prompt too large.');
      steeringDraft = text;
      renderSteer();
      if (!await send({t: 'steer', text, steerTurn: state.steerTurn})) {
        steeringDraft = null;
        renderSteer();
        flashNotice('Connection lost; draft kept.');
      }
    });
    stopButton.addEventListener('click', () => send({t: 'abort'}));
    window.niwaAttachments.bind(tray, {
      target: composer, input: composerInput, button: attachButton, picker: imageInput});
    window.niwaComposer.compact({
      form: composer, input: composerInput, more: document.getElementById('composer-more'),
      menu: document.getElementById('composer-menu'),
      items: () => [
        {label: 'Attach files', run: () => attachButton.click()},
        !skillsButton.hidden && {label: 'Skills and commands', detail: String(state.roster.length),
                                 run: () => skillsButton.click()},
        names && {label: `Posting as ${names.current()}`, detail: 'Change',
                  run: () => document.getElementById('composer-identity').click()},
        {label: 'Expand editor', run: () => {
          window.niwaComposer.setExpanded(composerInput, true);
          composerInput.focus({preventScroll: true});
        }},
      ]});
  }

  window.niwaHeader.create({shared: [document.getElementById('you-menu'),
                                         document.getElementById('appearance-menu')]});
  window.niwaAppearance.bind(value => {
    artifacts.setTheme(value.theme);
    editing.setAppearance(value);
  });
  const desktopSidebar = window.matchMedia('(min-width:1100px)');
  sessionBox.open = desktopSidebar.matches;
  desktopSidebar.addEventListener('change', event => { sessionBox.open = event.matches; });
  // On a phone In this room opens as a sheet: the header's button on a short
  // screen opens it, and a tap outside closes it.
  const phone = window.matchMedia('(max-width:640px)');
  roomButton?.addEventListener('click', () => { sessionBox.open = !sessionBox.open; });
  // The sheet is an accordion: Progress leads, and opening a section closes
  // the others. Wider windows keep every section's own state, and Progress
  // stays open there as the plain list it was.
  const sections = ['activity', 'artifacts-box', 'editing-box', 'commands-box', 'privacy-box']
    .map(id => document.getElementById(id));
  const [progress, artifactsBox, editingBox] = sections;
  const keepOne = keep => sections.forEach(section => { section.open = section === keep; });
  const arrange = () => {
    if (phone.matches) keepOne(progress);
    else [progress, artifactsBox, editingBox].forEach(section => { section.open = true; });
  };
  sections.forEach(section => section.addEventListener('toggle', () => {
    if (phone.matches && section.open) keepOne(section);
    else if (section === progress && !phone.matches) section.open = true;
  }));
  phone.addEventListener('change', arrange);
  if (phone.matches) arrange();
  sessionBox.addEventListener('toggle', () => {
    roomButton?.setAttribute('aria-expanded', String(sessionBox.open));
    // An opened sheet shows something: the first section with content.
    if (phone.matches && sessionBox.open && !sections.some(section => section.open && !section.hidden)) {
      keepOne(sections.find(section => !section.hidden));
    }
  });
  document.addEventListener('pointerdown', event => {
    if (phone.matches && sessionBox.open && !sessionBox.contains(event.target)
        && !roomButton?.contains(event.target)) sessionBox.open = false;
  });
  // Every sheet closes from its corner on a phone, where it is a bottom sheet.
  document.querySelectorAll('dialog.sheet > form').forEach(form => {
    const close = el('button', 'sheet-close', '×');
    close.type = 'button';
    close.setAttribute('aria-label', 'Close');
    close.addEventListener('click', () => form.parentElement.close('cancel'));
    form.prepend(close);
  });
  skillSearch.addEventListener('input', renderSkillChips);
  initSettings();
  skillsButton.addEventListener('click', () => {
    sessionBox.open = commandsBox.open = true;
    skillSearch.focus();
  });

  notifications.bind();

  liveButton.addEventListener('click', () => {
    followingLive = true;
    // An explicit jump is not a gesture to wait out.
    lastUserScroll = -Infinity;
    document.body.removeAttribute('data-reading');
    scrollToLive();
    updateLiveAffordance();
    scheduleLiveScroll();
  });
  window.addEventListener('scroll', trackLiveScroll, {passive: true});
  window.addEventListener('touchstart', () => { touching = true; }, {passive: true});
  for (const type of ['touchend', 'touchcancel']) {
    window.addEventListener(type, event => {
      touching = event.touches.length > 0;
      // Momentum scrolling, if any, starts after this; give it a moment.
      lastUserScroll = Date.now();
    }, {passive: true});
  }
  // Images, status rows and the composer can resize between host records.
  const liveLayout = new ResizeObserver(scheduleLiveScroll);
  [document.body, transcript, dock].forEach(node => liveLayout.observe(node));
  window.addEventListener('resize', scheduleLiveScroll);
  window.visualViewport?.addEventListener('resize', scheduleLiveScroll);
  function helloFrame(held, fields) {
    const hello = {t: 'hello', proto: PROTO, ...fields};
    if (held.writeToken) hello.writeToken = base64urlEncode(held.writeToken);
    if (held.ownerToken) hello.ownerToken = base64urlEncode(held.ownerToken);
    return hello;
  }

  const linkFragment = notificationsApi.resolveShare(parseFragment,
                                                     window.niwaNav.historyShare());
  const rawFragment = linkFragment.split('?')[0];
  const credentials = parseFragment(`#${rawFragment}`);
  if (!credentials) {
    setConnection('Invalid link', 'ended');
    showNotice('This link is missing or malformed. Run /browser in Emacs '
               + 'for local access or reopen the link from the host.');
  } else if (!(crypto && crypto.subtle)) {
    setConnection('Insecure context', 'ended');
    showNotice('This page needs HTTPS (or localhost) to unseal the session.');
  } else {
    state.fragment = rawFragment;
    state.owner = Boolean(credentials.ownerToken);
    document.body.toggleAttribute('data-owner-link', state.owner);
    state.writable = Boolean(credentials.writeToken);
    try { sessionStorage.setItem('niwa-tab-share', rawFragment); }
    catch (_error) { /* storage unavailable */ }
    sessions.useCredentials(credentials);
    if (sessionLabel) sessionLabel.textContent = credentials.roomId.slice(0, 8);
    // The key remains only in this page's and tab's memory; the history
    // entry names the room alone, and the URL loses the key before the
    // socket opens.
    nav.enter(credentials.roomId, rawFragment);
    if (linkFragment.includes('?')) nav.note({panel: null, tab: null, view: null, ...routeState(linkFragment)});
    nav.render();
    importKey(credentials.keyBytes).then(key => {
      transport = transportApi.create({
        roomId: credentials.roomId,
        key,
        giveUpMs: GIVE_UP_MS,
        joinGraceMs: JOIN_GRACE_MS,
        hello: roomHello,
        onConnection: setConnection,
        onFrame: handleFrame,
        onGiveUp: () => {
          if (state.local) return localAccessEnded();
          if (lobby.active() || hostView.active() || sessions.knownLobby()) {
            showTerminal(hostView.active() ? 'Host unavailable' : 'Lobby unavailable',
                         'Reload to reconnect when the host is back.', {keepShare: true});
            return;
          }
          showTerminal(
            'Room closed', 'This room is no longer available. '
              + 'Run /browser in Emacs for local access or ask the host for a new link.');
        },
        // On reconnect the first welcome has already identified the room.
        onOpen: () => state.local === false && state.writable && restoreNotifications(),
      });
      transport.connect();
    });
  }
  // A share link differs from this page's only in its fragment, which
  // the browser treats as an in-page jump, so opening another link in
  // this tab -- from the address bar, outside, or the lobby -- reloads
  // to join the room it names. The wipe above fires no hashchange.
  window.addEventListener('hashchange', () => {
    if (parseFragment(window.location.hash)) window.location.reload();
  });

  window.niwaViewer = Object.freeze({
    parseFragment, atLiveEdge, base64urlDecode, base64urlEncode, addFiles,
  });
})();
