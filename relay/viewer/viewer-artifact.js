/* viewer-artifact.js -- artifact panel and transfer */
'use strict';

(() => {
  const MAX_BASE64 = 24 * 1024 * 1024;
  const TRANSFER_TIMEOUT_MS = 30000;
  // niwa-collaboration-artifact.el measures one second from host admission,
  // not browser send. The first reply confirms admission; if lost, fall
  // back to send time so later opens and reloads are not blocked forever.
  const FETCH_SPACING_MS = 1100;
  const REVISION_BURST_MS = 100;

  // Panel previews and direct downloads consume the same bounded transfer.
  function receive(transfer, frame) {
    if (typeof frame.error === 'string') throw new Error(frame.error);
    if (!transfer.staging) return null;
    if (!transfer.meta) {
      transfer.meta = {
        name: typeof frame.name === 'string' ? frame.name : null,
        mime: typeof frame.mime === 'string' ? frame.mime : 'application/octet-stream',
        size: typeof frame.size === 'number' ? frame.size : 0,
      };
    }
    if (typeof frame.data === 'string') {
      transfer.staging.push(frame.data);
      transfer.collected = (transfer.collected || 0) + frame.data.length;
    }
    if (transfer.collected > MAX_BASE64) {
      throw new Error('Too large for this viewer; open it on the host.');
    }
    if (frame.final !== true) return null;
    let binary;
    try { binary = atob(transfer.staging.join('')); }
    catch (_error) { throw new Error('The transfer was corrupted; try again.'); }
    transfer.staging = null;
    const bytes = new Uint8Array(binary.length);
    for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
    return bytes;
  }

  function saveBytes(bytes, mime, filename) {
    const url = URL.createObjectURL(new Blob([bytes], {type: mime}));
    const link = document.createElement('a');
    link.href = url;
    link.download = filename.split('/').pop();
    link.click();
    // Let the browser start reading before releasing the URL, independently
    // of the preview panel's lifetime.
    setTimeout(() => URL.revokeObjectURL(url), TRANSFER_TIMEOUT_MS);
  }

  // The frame is sandboxed without allow-same-origin, so the artifact cannot
  // read the viewer's root stamp. This prelude bakes the theme in force when
  // the frame is built and follows later toggles over postMessage; a page
  // themes itself off html[data-theme] alongside prefers-color-scheme.
  // It also reports the page's scroll position, and a reloaded page starts
  // at SCROLL, the position its predecessor last reported.
  function themePrelude(theme, scroll) {
    const restore = scroll && Number.isFinite(scroll.x) && Number.isFinite(scroll.y)
      ? `addEventListener("load", () => scrollTo(${Math.round(scroll.x)},${Math.round(scroll.y)}));` : '';
    return '<script>(() => {const root = document.documentElement;'
      + 'const set = t => {if (t === "light" || t === "dark") '
      + 'root.setAttribute("data-theme", t); '
      + 'else root.removeAttribute("data-theme");};'
      + `set(${JSON.stringify(theme)});`
      + 'addEventListener("message", e => {if (e.source === parent && e.data '
      + '&& e.data.t === "theme") set(e.data.theme);});'
      // Only signal that replacement could lose input; never send its value.
      // A change event on blur can arrive after the click that authorized reload.
      + 'addEventListener("input", e => {'
      + 'if (e.isTrusted) parent.postMessage({t:"artifact-dirty"}, "*");}, true);'
      + 'document.addEventListener("selectionchange", () => parent.postMessage('
      + '{t:"artifact-selection", active: !getSelection().isCollapsed}, "*"));'
      + 'for (const type of ["focusin", "focusout"]) addEventListener(type, () => {'
      + 'parent.postMessage({t:"artifact-focus", active:type === "focusin"}, "*");}, true);'
      + 'let pending = 0;addEventListener("scroll", () => {if (pending) return;'
      + 'pending = requestAnimationFrame(() => {pending = 0;'
      + 'parent.postMessage({t: "artifact-scroll", x: scrollX, y: scrollY}, "*");});'
      + '}, {passive: true});'
      + restore
      // Scroll within the artifact instead of navigating its shell.
      + 'addEventListener("click", e => {'
      + 'const link = e.target.closest?.("a[href]");'
      + 'const href = link?.getAttribute("href");'
      + 'if (e.defaultPrevented || e.button !== 0 || e.ctrlKey || e.metaKey '
      + '|| e.shiftKey || e.altKey || !href?.startsWith("#")) return;'
      + 'e.preventDefault(); let id;'
      + 'try {id = decodeURIComponent(href.slice(1));} catch {id = href.slice(1);}'
      + 'const target = document.getElementById(id) || document.getElementsByName(id)[0];'
      + 'if (target) {target.scrollIntoView(); target.focus({preventScroll:true});}'
      + 'else if (!id) scrollTo(0,0);'
      + '});})()<\/script>';
  }

  function create({send, el, flash, summarize, reveal, canDiscuss, canDelete, busy, ask, openConversation, href,
                   onPage = () => {}}) {
    const nav = document.getElementById('artifacts');
    const box = document.getElementById('artifacts-box');
    const boxSummary = document.getElementById('artifacts-summary');
    const panel = document.getElementById('artifact-panel');
    const title = document.getElementById('artifact-title');
    const metaEl = document.getElementById('artifact-meta');
    const tab = document.getElementById('artifact-tab');
    const download = document.getElementById('artifact-download');
    const remove = document.getElementById('artifact-delete');
    const closeButton = document.getElementById('artifact-close');
    const body = document.getElementById('artifact-body');
    const discussToggle = document.getElementById('artifact-discussion');
    const sidebarToggle = document.getElementById('artifact-discussions');
    const askButton = document.getElementById('artifact-ask');
    const reloadButton = document.getElementById('artifact-reload');
    // KIND is 'artifact' for an artifact card or 'file' for a project file,
    // which has no discussions and is removed from the file tree instead.
    // STORE is the artifact store id discussions belong to, if any.
    // MARKER is the open artifact's revision when it was fetched, undefined
    // while none is known; PENDING is a reload's transfer in flight, FRAME
    // the panel's HTML frame and SCROLL the position it last reported.
    const view = {id: null, name: null, filename: null, store: null, kind: 'artifact', record: null, reqId: 0,
                  staging: null, meta: null, bytes: null, urls: [], reloadButton,
                  marker: undefined, pending: null, frame: null, scroll: null};
    const surfaces = new Set([view]); // The panel and each open tab, independently.
    let requestSequence = 0;
    let lastFetch = 0;
    let awaitingFirstReply = null;
    // Each store artifact's revision, from the latest listing.
    let storeMarkers = new Map();
    let agentMarkers = new Map();
    const downloads = new Map();
    let theme = null;
    const discussionKit = window.niwaArtifactDiscussions;
    const side = document.getElementById('artifact-side');
    const discussions = discussionKit && side ? discussionKit.create({
      send, el, toggle: discussToggle, sidebarToggle, side,
      onInteract: () => { view.manual = false; },
      sideRoot: document.getElementById('artifact-discussion-sidebar'),
      count: document.getElementById('artifact-discussion-count'),
      close: document.getElementById('artifact-side-close'),
      peek: document.getElementById('artifact-peek'),
      // The panel covers the conversation, so showing a discussion's turn
      // closes the artifact first.
      reveal: typeof reveal === 'function' ? id => {
        close();
        reveal(id);
      } : null,
      canDiscuss: typeof canDiscuss === 'function' ? canDiscuss : () => false,
      busy: typeof busy === 'function' ? busy : () => false,
      openConversation,
    }) : null;

    function note(text) {
      if (!body) return;
      body.replaceChildren(el('p', 'panel-note', text));
    }

    // Only the panel frame carries the discussion picker: its parent is this
    // viewer. A separate tab's frame answers to a shell with no room.
    function sandboxedFrame(doc, html, discussable, scroll) {
      const frame = doc.createElement('iframe');
      frame.setAttribute('sandbox', 'allow-scripts');
      frame.className = 'artifact-frame';
      // srcdoc inherits the viewer's script restrictions. Load the opaque
      // sandbox with its own CSP; never resend the bytes on later navigations.
      frame.src = '/artifact-frame.html';
      frame.addEventListener('load', () => {
        frame.contentWindow.postMessage({t: 'artifact-html', html: themePrelude(theme, scroll)
          + (discussable && discussions ? discussionKit.script() : '') + html}, '*');
      }, {once: true});
      return frame;
    }

    // The viewer's explicit theme ('light' | 'dark') or null for system.
    function setTheme(next) {
      theme = next === 'light' || next === 'dark' ? next : null;
      for (const {frame} of surfaces) {
        const target = frame?.contentWindow;
        if (target && typeof target.postMessage === 'function') {
          target.postMessage({t: 'theme', theme}, '*');
        }
      }
    }

    function text() {
      return new TextDecoder().decode(view.bytes);
    }

    function close() {
      clearTimeout(view.timer);
      view.id = null;
      view.name = null;
      view.filename = null;
      view.store = null;
      view.record = null;
      view.staging = null;
      view.meta = null;
      view.bytes = null;
      view.urls.splice(0).forEach(url => URL.revokeObjectURL(url));
      view.marker = undefined;
      stopReload(view);
      view.frame = null;
      view.scroll = null;
      if (discussions) discussions.detach();
      if (panel) panel.hidden = true;
      if (body) body.replaceChildren();
      if (tab) tab.hidden = true;
      if (download) download.hidden = true;
      if (remove) remove.hidden = true;
      if (askButton) askButton.hidden = true;
      if (reloadButton) reloadButton.hidden = true;
      onPage();
    }

    // Deleting removes the artifact for everyone, with its versions and
    // discussions; the host resolves it from its own record of the card or
    // from its store id, and the card then reads as deleted.
    const deletions = new Map();
    let deleteSequence = 0;
    if (remove) {
      remove.addEventListener('click', async () => {
        if (!view.id || !window.confirm(`Delete ${view.name} for everyone, with its versions and discussions? This cannot be undone.`)) return;
        const reqId = ++deleteSequence;
        deletions.set(reqId, {identity: view.store || view.filename, name: view.name});
        if (!await send({t: 'artifact-delete', reqId, id: view.id})) {
          deletions.delete(reqId);
          flash('Connection lost; nothing was deleted.');
        }
      });
    }
    function handleDelete(frame) {
      const deleted = deletions.get(frame.reqId);
      if (!deleted) return;
      deletions.delete(frame.reqId);
      if (typeof frame.error === 'string') {
        flash(frame.error);
        return;
      }
      if ((view.store || view.filename) === deleted.identity) close();
      flash(`${deleted.name} deleted.`);
    }

    function scheduleFetch(transfer, start, delay = 0) {
      const earliest = Date.now() + delay;
      function attempt() {
        const wait = Math.max(earliest, lastFetch + FETCH_SPACING_MS) - Date.now();
        if (wait > 0) transfer.timer = setTimeout(attempt, wait);
        else {
          lastFetch = Date.now();
          awaitingFirstReply = transfer.reqId;
          start();
        }
      }
      attempt();
    }

    function fetch(kind, id, name, frame) {
      close();
      view.id = id;
      view.name = name;
      view.filename = name;
      view.kind = kind;
      view.reqId = ++requestSequence;
      view.staging = [];
      view.collected = 0;
      if (title) title.textContent = view.name;
      if (metaEl) metaEl.textContent = 'Loading…';
      note('Loading…');
      panel.hidden = false;
      const reqId = view.reqId;
      const start = () => send({...frame, reqId}).then(ok => {
        if (!ok && view.reqId === reqId && metaEl) {
          metaEl.textContent = 'Connection lost';
        }
      });
      if (frame.t === 'artifact-get') scheduleFetch(view, () => {
        view.marker = currentMarker(view);
        start();
      });
      else start();
    }

    function open(record) {
      if (!panel || !record || typeof record.id !== 'string') return;
      const version = Number.isSafeInteger(record.version) && record.version > 0;
      fetch(version ? 'version' : 'artifact', record.id,
            (record.title || record.artifact || 'artifact') + (version ? ` · Version ${record.version}` : ''),
            {t: 'artifact-get', id: record.id, ...(version ? {version: record.version} : {})});
      view.filename = record.artifact || 'artifact';
      view.store = typeof record.store === 'string' ? record.store : null;
      // What reopens this page after Back, Forward or a reload.
      view.record = {id: record.id};
      for (const key of ['artifact', 'title', 'store', 'version', 'size', 'item', 'agent']) {
        if (record[key] !== undefined) view.record[key] = record[key];
      }
      hydratePublished();
      onPage();
    }

    // The open artifact's revision as the latest listing or card reports
    // it: a store artifact's from its listing row, a card's from the card.
    // Undefined when nothing reports one, or for a version, which stays.
    function currentMarker({id, kind}) {
      if (!id || kind !== 'artifact') return undefined;
      if (id.startsWith('artifact:')) return storeMarkers.get(id.slice(9));
      if (agentMarkers.has(id)) return agentMarkers.get(id);
      return published.find(candidate => candidate.id === id)?.artifactRevision;
    }

    function interacting(surface) {
      const {frame} = surface;
      return frame?.dirty || frame?.selected || frame?.focused || (surface === view && discussions?.interacting());
    }

    function checkMarkers() {
      for (const surface of surfaces) {
        const marker = currentMarker(surface);
        if (marker === undefined) continue;
        if (surface.marker === undefined) surface.marker = marker;
        if (marker === surface.marker || surface.pending || !surface.reloadButton?.hidden
            || (surface === view && !view.bytes)) continue;
        if (surface.frame && !interacting(surface)) reload(surface);
        else surface.reloadButton.hidden = false;
      }
    }

    function storeRows(rows) {
      storeMarkers = new Map((Array.isArray(rows) ? rows : [])
        .filter(row => row && typeof row.id === 'string' && row.revision !== undefined)
        .map(row => [row.id, row.revision]));
      checkMarkers();
    }

    // Agent cards have host-namespaced IDs and never join the room's sidebar.
    function agentRecords(records) {
      // Switching agents replaces the snapshot, not revisions already seen by open readers.
      const next = new Map();
      for (const {id} of surfaces) if (agentMarkers.has(id)) next.set(id, agentMarkers.get(id));
      for (const row of records) {
        if (row?.artifact && row.artifactRevision !== undefined) next.set(row.id, row.artifactRevision);
      }
      agentMarkers = next;
      checkMarkers();
    }

    // Share a transfer across readers of one file, not their scroll or drafts.
    function reload(surface, manual = false) {
      const {id} = surface;
      if (!id || surface.kind !== 'artifact' || surface.pending) return;
      surface.manual = manual;
      surface.reloadButton.hidden = true;
      if (surface === view && !view.bytes) note('Loading…');
      if (surface !== view) surface.reloadButton.textContent = 'Updated · Reload';
      const active = [...surfaces].find(other => other.id === id && other.pending?.staging);
      if (active) {
        surface.pending = active.pending;
        return;
      }
      const reqId = ++requestSequence;
      const pending = surface.pending = {staging: [], collected: 0, reqId};
      scheduleFetch(pending, () => {
        const reader = [...surfaces].find(other => other.pending === pending);
        if (!reader) return;
        pending.marker = currentMarker(reader);
        watchReload(pending);
        send({t: 'artifact-get', reqId, id}).then(ok => {
          if (!ok) failReload(pending, 'Connection lost; reload again when it is back.');
        }).catch(error => failReload(pending, error.message));
      }, manual ? 0 : REVISION_BURST_MS);
    }

    function watchReload(pending) {
      clearTimeout(pending.timer);
      pending.timer = setTimeout(() => failReload(pending, 'The host did not finish the reload.'),
                                 TRANSFER_TIMEOUT_MS);
    }

    function stopReload(surface) {
      const {pending} = surface;
      surface.pending = null;
      if (pending && ![...surfaces].some(other => other.pending === pending)) clearTimeout(pending.timer);
    }

    function failReload(pending, message) {
      for (const surface of surfaces) {
        if (surface.pending !== pending) continue;
        stopReload(surface);
        surface.reloadButton.hidden = false;
        if (surface !== view) surface.reloadButton.textContent = `${message} · Reload`;
        else if (view.bytes) flash(message);
        else {
          if (metaEl) metaEl.textContent = '';
          note(message);
        }
      }
    }

    // A project file, named by its path in the project.
    function openFile(path) {
      if (!panel || typeof path !== 'string') return;
      fetch('file', path, path, {t: 'file-get', path});
    }

    // Fetch without opening or replacing the preview. Sharing its request
    // sequence keeps interleaved file replies with their intended consumer.
    function downloadPath(path) {
      const reqId = ++requestSequence;
      return new Promise((resolve, reject) => {
        const transfer = {staging: [], collected: 0, filename: path};
        transfer.finish = error => {
          if (!downloads.delete(reqId)) return;
          clearTimeout(transfer.timer);
          if (error) reject(error);
          else resolve();
        };
        transfer.touch = () => {
          clearTimeout(transfer.timer);
          transfer.timer = setTimeout(() => transfer.finish(
            new Error('The host did not finish the download.')), TRANSFER_TIMEOUT_MS);
        };
        downloads.set(reqId, transfer);
        transfer.touch();
        send({t: 'file-get', reqId, path}).then(ok => {
          if (!ok) transfer.finish(new Error('Connection lost; the download stopped.'));
        }).catch(error => transfer.finish(error));
      });
    }

    // The open page, as {artifact: RECORD} or {file: PATH}, or null.
    function describe() {
      if (!panel || panel.hidden || !view.id) return null;
      if (view.kind === 'file') return {file: view.id};
      return view.record ? {artifact: view.record} : null;
    }

    // RESTORE, after a reload, is where the reader was: the HTML frame's
    // reported scroll position or the panel body's.
    function renderContent(restore = null) {
      if (!body || !view.bytes) return;
      const {mime} = view.meta;
      const {formatBytes, renderMarkdown} = window.niwaTranscriptRenderer;
      if (metaEl) metaEl.textContent = `${formatBytes(view.bytes.length)} · ${mime}`;
      body.replaceChildren();
      view.frame = null;
      view.scroll = restore?.scroll || null;
      const artifact = view.kind === 'artifact';
      if (download) download.hidden = false;
      if (remove) remove.hidden = !(artifact && typeof canDelete === 'function' && canDelete());
      if (askButton) askButton.hidden = view.kind !== 'file' || !ask || !ask.available();
      // Discussions belong to a store artifact; the host keeps them on its
      // main file.
      const discussable = artifact && view.store !== null;
      if (mime === 'text/html') {
        if (tab) tab.hidden = false;
        const frame = sandboxedFrame(document, text(), discussable, restore?.scroll);
        view.frame = frame;
        body.append(frame);
        if (discussions && discussable) discussions.attach(frame, view.id, view.store);
      } else if (mime === 'text/markdown') {
        const prose = renderMarkdown(text());
        prose.className = 'prose artifact-prose';
        body.append(prose);
      } else if (mime.startsWith('image/')) {
        const url = URL.createObjectURL(new Blob([view.bytes], {type: mime}));
        view.urls.push(url);
        const image = el('img', 'artifact-image');
        image.src = url;
        image.alt = view.name;
        body.append(image);
      } else if (mime === 'text/plain' || mime === 'text/csv'
                 || mime === 'application/json') {
        body.append(el('pre', 'result artifact-text', text()));
      } else {
        note('This file type does not preview here — download it.');
      }
      if (restore && restore.top) body.scrollTop = restore.top;
    }

    function handle(frame) {
      if (awaitingFirstReply !== null && frame.reqId === awaitingFirstReply) {
        lastFetch = Date.now();
        awaitingFirstReply = null;
      }
      const transfer = downloads.get(frame.reqId);
      if (transfer) {
        try {
          const bytes = receive(transfer, frame);
          if (bytes) {
            saveBytes(bytes, transfer.meta.mime, transfer.filename);
            transfer.finish();
          } else transfer.touch();
        } catch (error) { transfer.finish(error); }
        return;
      }
      const pending = [...surfaces].find(s => s.pending?.reqId === frame.reqId)?.pending;
      if (pending) {
        let bytes;
        try { bytes = receive(pending, frame); }
        catch (error) {
          failReload(pending, error.message);
          return;
        }
        if (!bytes) return watchReload(pending);
        for (const surface of surfaces) {
          if (surface.pending !== pending) continue;
          stopReload(surface);
          if (!surface.manual && interacting(surface)) {
            surface.reloadButton.hidden = false;
            continue;
          }
          const latest = currentMarker(surface);
          if (latest !== undefined && latest !== pending.marker) {
            if (latest !== surface.marker || (surface === view && !view.bytes)) reload(surface, surface.manual);
            continue;
          }
          if (pending.marker !== undefined) surface.marker = pending.marker;
          if (surface === view) {
            view.bytes = bytes;
            view.meta = pending.meta;
            renderContent({scroll: view.scroll, top: body?.scrollTop});
          } else renderTab(surface, bytes);
        }
        checkMarkers();
        return;
      }
      if (!view.id || frame.reqId !== view.reqId) return;
      let bytes;
      try { bytes = receive(view, frame); }
      catch (error) {
        view.staging = null;
        if (metaEl) metaEl.textContent = '';
        note(error.message);
        return;
      }
      if (bytes) {
        if (view.record && view.meta.name) {
          view.filename = view.meta.name;
          if (!view.record.title && !view.record.artifact) {
            view.name = view.filename + (view.kind === 'version' ? ` · Version ${view.record.version}` : '');
            if (title) title.textContent = view.name;
          }
          view.record.artifact = view.filename;
        }
        const latest = currentMarker(view);
        if (view.meta.mime === 'text/html' && latest !== undefined && latest !== view.marker) {
          reload(view);
          return;
        }
        view.bytes = bytes;
        renderContent();
        checkMarkers();
      } else if (view.staging && metaEl && view.meta.size > 0) {
        const percent = Math.min(
          99, Math.round((view.collected * 0.75 * 100) / view.meta.size));
        metaEl.textContent = `Loading… ${percent}%`;
      }
    }

    function openTab() {
      if (!view.bytes || !view.meta) return;
      const opened = window.open('', '_blank');
      if (!opened) {
        flash('Popup blocked — the artifact stays in this panel.');
        return;
      }
      const doc = opened.document;
      doc.title = view.name;
      doc.body.setAttribute('style', 'margin:0');
      const button = doc.createElement('button');
      button.textContent = 'Updated · Reload';
      button.hidden = true;
      button.setAttribute('style', 'position:fixed;top:8px;right:8px;padding:8px;cursor:pointer');
      const surface = {id: view.id, kind: view.kind, marker: view.marker, doc, reloadButton: button};
      surfaces.add(surface);
      opened.addEventListener('pagehide', () => {
        stopReload(surface);
        surfaces.delete(surface);
      }, {once: true});
      listen(opened, surface);
      renderTab(surface, view.bytes);
      checkMarkers();
    }

    function renderTab(surface, bytes) {
      const {doc, scroll} = surface;
      const frame = sandboxedFrame(doc, new TextDecoder().decode(bytes), false, scroll);
      frame.setAttribute('style', 'border:0;width:100vw;height:100vh;display:block');
      doc.body.replaceChildren(frame, surface.reloadButton);
      surface.frame = frame;
    }

    function downloadFile() {
      if (!view.bytes || !view.meta) return;
      saveBytes(view.bytes, view.meta.mime, view.filename);
    }

    // The room's cards, and the store artifacts attached to its session:
    // both list in the sidebar, once per artifact file.
    let published = [];
    let attached = [];
    function hydratePublished() {
      if (!view.record || view.record.agent) return;
      const record = published.find(record => record.id === view.record.id && record.artifact);
      if (!record) return;
      const hadStore = view.store !== null;
      for (const key of ['artifact', 'title', 'store', 'size', 'item']) {
        if (record[key] !== undefined) view.record[key] = record[key];
      }
      view.filename = view.record.artifact || view.filename;
      view.store = typeof view.record.store === 'string' ? view.record.store : null;
      view.name = (view.record.title || view.filename)
        + (view.kind === 'version' ? ` · Version ${view.record.version}` : '');
      if (title) title.textContent = view.name;
      // A record-only route can finish loading before its snapshot metadata.
      // Enable missing discussion wiring once; normal snapshots must not reset
      // the artifact's iframe, scroll position, or in-frame drafts.
      if (!hadStore && view.store !== null && view.kind === 'artifact'
          && view.bytes && view.meta?.mime === 'text/html' && discussions) renderContent();
      return !hadStore && view.store !== null;
    }

    function render(records) {
      published = records;
      if (discussions) discussions.records(records);
      const pageChanged = hydratePublished();
      paint();
      checkMarkers();
      if (pageChanged) onPage();
    }

    // Whiteboards and documents list under Shared work, in their editor.
    function attachedRows(rows) {
      attached = Array.isArray(rows)
        ? rows.filter(row => row && row.attached === true && row.item !== true) : [];
      paint();
    }

    function paint() {
      if (!nav) return;
      const byName = new Map();
      attached.forEach(row => byName.set(row.artifact, {
        id: `artifact:${row.id}`, artifact: row.artifact, title: row.title, store: row.id,
        size: row.size, missing: row.missing === true,
      }));
      published.forEach(record => {
        if (record.artifact) byName.set(record.artifact, record);
      });
      nav.replaceChildren();
      const label = `${byName.size} artifact${byName.size === 1 ? '' : 's'}`;
      if (box) box.hidden = byName.size === 0;
      if (boxSummary) boxSummary.textContent = label;
      if (summarize) summarize('artifacts', byName.size ? label : '');
      byName.forEach(record => {
        const missing = record.missing === true;
        const chip = el(missing ? 'button' : 'a', `dock-chip${missing ? ' stuck' : ''}`);
        if (missing) {
          chip.type = 'button';
          chip.disabled = true;
        }
        chip.title = missing
          ? `${record.artifact} was deleted on the host`
          : `Open ${record.title || record.artifact}`;
        chip.append(el('span', 'dock-chip-name', record.title || record.artifact));
        const size = missing ? 'deleted'
          : typeof record.size === 'number'
            ? window.niwaTranscriptRenderer.formatBytes(record.size) : '';
        if (size) chip.append(el('span', 'dock-chip-meta', size));
        if (!missing) window.niwaNav.link(chip, href({artifact: record}), () => open(record));
        nav.append(chip);
      });
    }

    if (closeButton) closeButton.addEventListener('click', close);
    function listen(shell, surface) {
      surface.reloadButton?.addEventListener('click', () => reload(surface, true));
      shell.addEventListener?.('message', event => {
        const data = event.data;
        if (!surface.frame || event.source !== surface.frame.contentWindow || !data) return;
        if (data.t === 'artifact-scroll' && Number.isFinite(data.x) && Number.isFinite(data.y)) {
          surface.scroll = {x: data.x, y: data.y};
        } else if (data.t === 'artifact-dirty') {
          surface.frame.dirty = true;
          surface.manual = false; // Reload only discards edits made before the click.
        } else if (data.t === 'artifact-selection' || data.t === 'artifact-focus') {
          surface.frame[data.t === 'artifact-selection' ? 'selected' : 'focused'] = data.active === true;
          if (data.active === true) surface.manual = false;
        }
      });
    }
    listen(window, view);
    if (tab) tab.addEventListener('click', openTab);
    if (download) download.addEventListener('click', downloadFile);
    // ASK is {available, run}: whether a file can start a session here,
    // and starting one about the file at a path.
    if (askButton && ask) {
      askButton.addEventListener('click', () => {
        const path = view.name;
        close();
        ask.run(path);
      });
    }
    function queue(entries) {
      if (discussions) discussions.queue(entries);
    }

    function handleDiscussion(frame) {
      if (discussions) discussions.handle(frame);
    }

    function storedDiscussions(frame) {
      if (discussions) discussions.stored(frame);
    }

    // The session started or finished a turn: markers show whether the
    // assistant is still working on their threads.
    function activity() {
      if (discussions) discussions.activity();
    }

    // A room message about store artifact STORE as a whole, with attachment
    // IMAGES, sent into the artifact's conversation.
    function discuss(store, text, images = []) {
      if (!discussions) return Promise.reject(new Error('Artifact messages are unavailable.'));
      return discussions.discuss(`artifact:${store}`, text, images);
    }

    return Object.freeze({open, openFile, download: downloadPath, render, attachedRows, storeRows, handle,
                          agentRecords, handleDelete, close, describe,
                          page: () => (panel && !panel.hidden ? view.store : null),
                          setTheme, queue, handleDiscussion, storedDiscussions, discuss, activity});
  }

  window.niwaArtifactView = Object.freeze({create});
})();
