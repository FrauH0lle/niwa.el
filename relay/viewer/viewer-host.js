/* viewer-host.js -- a host's workspaces, their publication and invitations */
'use strict';

/* A host link opens the host's workspaces instead of one workspace's lobby.
   A host owner shares a workspace with the host's invitations or takes it
   back, and hands out invitations: labelled links the host revokes one at
   a time. The same invitation sheet serves a workspace lobby, whose owner
   manages that workspace's direct invitations. The page only asks: the
   host decides, and answers every change with a fresh listing. */
(() => {
  // What each level adds, by what an invitation opens.
  const TIERS = {
    host: [['view', 'read the workspaces shared with host guests'],
           ['full', 'also prompt, interrupt, answer and change files in them'],
           ['owner', 'also manage the whole host: every workspace, unshared ones too, its invitations and its account']],
    workspace: [['view', 'read this workspace'],
                ['full', 'also prompt, interrupt, answer and change its files'],
                ['owner', 'also manage its sessions and invitations, as an equal owner']],
    session: [['view', 'read this session'],
              ['full', 'also prompt, interrupt and answer in it'],
              ['owner', 'also invite and revoke other owners of this session']],
    // An artifact has view and edit; edit is the full tier the host knows.
    artifact: [['view', 'read only'], ['full', 'also change it', 'edit']],
  };
  const TOOLS = 'Prompts from full and owner invitations run with this host’s tools: files, shell and '
    + 'network on the whole host, not only the workspaces an invitation lists.';

  const tierName = inv => (inv.scope === 'artifact' && inv.tier === 'full' ? 'edit' : inv.tier);
  const named = invitations => invitations.map(inv => `${inv.label || 'Unlabelled'} (${tierName(inv)})`).join(', ');

  // BOARDS is the board-copy client; COPY-BUTTON builds a button copying a
  // link; AGE and ROW-MENU are the lobby's, whose rows these resemble.
  function create({state, send, el, notice, navigate, age, rowMenu, copyButton, boards = null,
                   qr = window.niwaQr}) {
    const section = document.getElementById('host');
    const list = document.getElementById('host-list');
    const empty = document.getElementById('host-empty');
    const newButton = document.getElementById('host-new');
    const refresh = document.getElementById('host-refresh');

    let active = false;
    // The host's last word: its workspaces and, for an owner, its invitations.
    let listing = {name: 'Host', workspaces: [], invitations: []};
    // A workspace lobby's direct invitations, for its owner.
    let sharing = null;
    let requestSequence = 0;
    let sheetSequence = 0;
    const pending = new Map();
    // The open invitation sheet repaints when a listing arrives.
    let inviting = null;

    // BUTTON stays in the focus order while the host answers. A refusal
    // goes to FAIL, for a sheet that covers the page's notice.
    async function request(frame, button, done, busy, fail = notice) {
      if (button?.ariaDisabled === 'true') return;
      const reqId = ++requestSequence;
      pending.set(reqId, {button, done, fail, label: button?.textContent});
      if (button) button.ariaDisabled = 'true';
      if (button && busy) button.textContent = busy;
      if (!await send({...frame, reqId})) {
        result({reqId, ok: false, message: 'Not sent. Reconnect and try again.'});
      }
    }

    function result(frame) {
      const entry = pending.get(frame.reqId);
      if (!entry) return;
      pending.delete(frame.reqId);
      if (entry.button) {
        entry.button.ariaDisabled = null;
        entry.button.textContent = entry.label;
      }
      if (frame.ok === true) entry.done?.(frame);
      else entry.fail(typeof frame.message === 'string' ? frame.message : 'The host refused this change.');
    }

    function button(label, description, action, css = 'btn quiet') {
      const node = el('button', css, label);
      node.type = 'button';
      node.setAttribute('aria-label', description);
      node.addEventListener('click', () => action(node));
      return node;
    }

    // A sheet built for one use: it leaves the page when it closes.
    function openSheet(title) {
      const sheet = el('dialog', 'sheet');
      const form = el('form', 'sheet-form');
      form.method = 'dialog';
      const close = button('×', 'Close', () => sheet.close('cancel'), 'sheet-close');
      const heading = el('h2', 'sheet-title', title);
      heading.id = `host-sheet-${++sheetSequence}`;
      sheet.setAttribute('aria-labelledby', heading.id);
      form.append(close, heading);
      sheet.append(form);
      sheet.addEventListener('close', () => sheet.remove());
      document.body.append(sheet);
      return {sheet, form, id: heading.id};
    }

    function field(form, id, label, node) {
      const caption = el('label', 'sheet-label', label);
      caption.htmlFor = node.id = id;
      form.append(caption, node);
      return node;
    }

    // One question in a sheet. Resolves true, or the text typed into INPUT,
    // and null when dismissed. INPUT.expect must be typed exactly.
    function ask({title, text, label, danger = false, input = null}) {
      return new Promise(resolve => {
        const {sheet, form, id} = openSheet(title);
        form.append(el('p', 'sheet-note host-note', text));
        const ok = el('button', danger ? 'btn danger' : 'btn', label);
        ok.type = 'submit';
        ok.value = 'ok';
        let typed = null;
        const valid = () => !typed
          || (input.expect ? typed.value === input.expect : typed.value.trim() !== '');
        if (input) {
          typed = field(form, `${id}-input`, input.label, el('input', 'sheet-input'));
          typed.maxLength = 80;
          typed.value = input.value || '';
          typed.setAttribute('autocomplete', 'off');
          typed.spellcheck = false;
          typed.addEventListener('input', () => { ok.disabled = !valid(); });
          ok.disabled = !valid();
        }
        const cancel = el('button', 'btn quiet', 'Cancel');
        cancel.type = 'submit';
        cancel.value = 'cancel';
        cancel.formNoValidate = true;
        const actions = el('menu', 'sheet-actions');
        actions.append(cancel, ok);
        form.append(actions);
        sheet.addEventListener('close', () => {
          resolve(sheet.returnValue === 'ok' && valid() ? (typed ? typed.value.trim() : true) : null);
        });
        sheet.showModal();
      });
    }

    /* -- Who a workspace reaches ---------------------------------------- */

    // Invitations of SCOPE: the host's own, or workspace ID's direct ones.
    function invitationsFor(scope, id) {
      if (!active) return scope === 'workspace' && sharing?.id === id ? sharing.invitations : [];
      return listing.invitations.filter(inv => inv && inv.scope === scope
                                        && (scope === 'host' || inv.workspace === id));
    }

    // The invitations that reach ROW, were it SHARED. Host owners always
    // do, and links handed out for it directly are not the host's to list.
    function audience(row, shared = row.published === true) {
      const guests = invitationsFor('host').filter(inv => shared || inv.tier === 'owner');
      const direct = invitationsFor('workspace', row.id);
      return [guests.length ? `Host invitations: ${named(guests)}.` : '',
              direct.length ? `Direct invitations: ${named(direct)}.` : '',
              guests.length || direct.length ? '' : 'No invitation listed here reaches it.']
        .filter(Boolean).join('\n');
    }

    /* -- Workspace actions ---------------------------------------------- */

    const act = (row, action, node, extra = {}) =>
      request({t: 'workspace-action', action, id: row.id, ...extra}, node);

    async function share(row, node) {
      const name = row.name || 'Untitled';
      const text = `Everyone holding a host invitation can open ${name} at the invitation’s own level, `
        + `and so can every host invitation made later.\nWho gets access now:\n${audience(row, true)}\n${TOOLS}`;
      if (await ask({title: `Share ${name} with host guests?`, text, label: 'Share'})) act(row, 'share', node);
    }

    async function unshare(row, node) {
      const name = row.name || 'Untitled';
      const text = 'Host guests lose this workspace and their tabs close. Host owners keep access. '
        + `Its files and sessions stay.\nWho can still open it:\n${audience(row, false)}\n`
        + 'Links handed out for it or its sessions directly are separate and keep working.';
      if (await ask({title: `Unshare ${name}?`, text, label: 'Unshare'})) act(row, 'unshare', node);
    }

    async function rename(row, node) {
      const name = await ask({
        title: `Rename ${row.name || 'workspace'}`, label: 'Rename',
        text: 'Changes the name shown here and in its lobby. Its folder on the host and its links stay the same.',
        input: {label: 'Workspace name', value: row.name}});
      if (name && name !== row.name) act(row, 'rename', node, {name});
    }

    // The host deletes only on the exact name and the generation this row
    // showed, so a stale row cannot delete what took its place.
    async function remove(row, node) {
      const name = row.name || '';
      const text = 'This removes the workspace and everything in it from this host for good: its sessions, '
        + 'artifacts and files. A remote Git repository it was cloned from is not touched.\n'
        + `It ends for everyone, links handed out for it directly included:\n${audience(row)}`;
      const typed = await ask({title: `Delete ${name}?`, text, label: 'Delete workspace', danger: true,
                               input: {label: `Type ${name} to confirm`, expect: name}});
      if (typed) {
        act(row, 'delete', node, {confirm: true, name,
                                  ...(row.generation === undefined ? {} : {generation: row.generation})});
      }
    }

    async function createWorkspace() {
      const name = await ask({
        title: 'New workspace', label: 'Create',
        text: 'A workspace is a project folder on the host with its own sessions, files and tasks. A new one starts unshared. Only host owners see it until you share it or invite someone.',
        input: {label: 'Workspace name'}});
      if (name) request({t: 'workspace-action', action: 'create', name}, newButton);
    }

    // A copy is its own board in the destination; the owner sees who can
    // open that workspace before anything is copied.
    function copyBoard(row) {
      const {sheet, form, id} = openSheet(`Copy a board from ${row.name || 'Untitled'}`);
      const status = el('p', 'sheet-note', 'Loading boards…');
      status.setAttribute('role', 'status');
      const board = field(form, `${id}-board`, 'Board', el('select', 'sheet-input'));
      const to = field(form, `${id}-to`, 'Copy to', el('select', 'sheet-input'));
      const others = listing.workspaces.filter(other => other.id !== row.id);
      for (const other of others) {
        const option = el('option', '', other.name || 'Untitled');
        option.value = other.id;
        to.append(option);
      }
      if (others.length) to.value = others[0].id;
      const who = el('p', 'sheet-note host-note');
      const copy = button('Copy board', 'Copy board', async () => {
        const target = others.find(other => other.id === to.value);
        if (copy.ariaDisabled === 'true' || !board.value || !target) return;
        copy.ariaDisabled = 'true';
        try {
          await boards.copy({from: row.id, id: board.value, to: target.id, confirm: true});
          sheet.close('ok');
          notice(`Board copied to ${target.name || 'Untitled'}.`);
        } catch (error) {
          copy.ariaDisabled = null;
          status.textContent = error.message;
        }
      }, 'btn');
      const describe = () => {
        const target = others.find(other => other.id === to.value);
        who.textContent = target
          ? `Everyone who can open ${target.name || 'Untitled'} can see the copy, including host owners and `
            + `anyone with a direct workspace link. Only full and owner links can edit it.\n${audience(target)}\n`
            + 'The copy is a separate board with the drawing, its images and its title only: no discussions, '
            + 'comments, contributor names or history come along, and later edits to either do not reach the other.'
          : 'This host has no other workspace to copy to.';
      };
      to.addEventListener('change', describe);
      describe();
      copy.ariaDisabled = 'true';
      const cancel = button('Cancel', 'Cancel', () => sheet.close('cancel'));
      const actions = el('menu', 'sheet-actions');
      actions.append(cancel, copy);
      form.append(who, status, actions);
      sheet.showModal();
      boards.list(row.id).then(rows => {
        const found = Array.isArray(rows) ? rows.filter(item => item && typeof item.id === 'string') : [];
        for (const item of found) {
          const option = el('option', '', item.title || item.name || item.id);
          option.value = item.id;
          board.append(option);
        }
        if (found.length) board.value = found[0].id;
        status.textContent = found.length ? '' : 'This workspace has no boards.';
        if (found.length && others.length) copy.ariaDisabled = null;
      }, error => { status.textContent = error.message; });
    }

    /* -- Invitations ---------------------------------------------------- */

    async function revoke(inv, node, fail, done = null) {
      const name = inv.label || 'this invitation';
      const text = 'Its link and every copy of it stop working, and tabs opened with it close. Other invitations '
        + 'keep working' + (inv.tier === 'owner' ? ', including those its holder created.' : '.');
      if (!await ask({title: `Revoke ${name}?`, text, label: 'Revoke', danger: true})) return;
      request({t: 'invitation-action', action: 'revoke', id: inv.id, scope: inv.scope,
               ...(inv.workspace ? {workspace: inv.workspace} : {})}, node, done, null, fail);
    }

    // TARGET is {scope: 'host'}, {scope: 'workspace', id, name}, {scope: 'session', name} for
    // the room this tab is in, or {scope: 'artifact', id, name}; without one, the page's own.
    // Returns false where this tab has none to manage.
    function openInvitations(target) {
      target ||= active ? {scope: 'host'} : sharing && {scope: 'workspace', id: sharing.id, name: sharing.name};
      if (!state.owner || !target) return false;
      const host = target.scope === 'host';
      // A session's or artifact's invitations are listed by its own room, never pushed.
      const direct = target.scope === 'session' || target.scope === 'artifact';
      const where = {scope: target.scope,
                     ...(target.scope === 'workspace' ? {workspace: target.id} : {}),
                     ...(target.scope === 'artifact' ? {artifact: target.id} : {})};
      let listed = [];
      const {sheet, form, id} = openSheet(target.scope === 'session' ? 'Named invitations: this session'
        : target.scope === 'artifact' ? `Named invitations: ${target.name}`
        : host ? 'Invite to this host' : `Invite to ${target.name}`);
      const scope = el('p', 'sheet-note');
      const fresh = el('div', 'host-fresh');
      fresh.hidden = true;
      const rows = el('div', 'invite-tiers');
      const status = el('p', 'sheet-note');
      status.setAttribute('role', 'status');
      const fail = message => { status.textContent = message; };
      form.append(scope, el('p', 'sheet-note', 'An invitation is a link, not a person: whoever holds it has its '
        + 'access. Revoking one ends that link and its copies; the others keep working.'), fresh, rows);
      const label = field(form, `${id}-label`, 'Label', el('input', 'sheet-input'));
      label.maxLength = 48;
      label.required = true;
      label.placeholder = 'Who or what it is for';
      label.setAttribute('autocomplete', 'off');
      const tier = field(form, `${id}-tier`, 'Access', el('select', 'sheet-input'));
      for (const [value, what, name = value] of TIERS[target.scope]) {
        const option = el('option', '', `${name}: ${what}`);
        option.value = value;
        tier.append(option);
      }
      // The least access first: more is a choice, never the default.
      tier.value = TIERS[target.scope][0][0];
      // The link shows here only on request: the host sends it to the asking tab alone.
      // The invitation whose link `fresh' shows: revoking it clears the result.
      let shownId = null;
      const clearShown = id => {
        if (id !== shownId) return;
        shownId = null;
        fresh.hidden = true;
        fresh.replaceChildren();
      };
      const created = (text, chosen, link, id) => {
        shownId = id || null;
        chosen = tierName({scope: target.scope, tier: chosen});
        const figure = el('figure', 'invite-qr');
        figure.hidden = true;
        const code = el('div', 'invite-qr-code');
        figure.append(code);
        const show = button('QR code', `Show a QR code for ${text}`, node => {
          figure.hidden = !figure.hidden;
          node.setAttribute('aria-pressed', String(!figure.hidden));
          if (!figure.hidden) code.innerHTML = qr.svg(link);
        });
        show.setAttribute('aria-pressed', 'false');
        fresh.replaceChildren(
          el('p', 'sheet-note', `“${text}” (${chosen}) is ready. Copy the link now, or later with Copy link on its row.`),
          copyButton('Copy link', link), ...(qr ? [show, figure] : []));
        fresh.hidden = false;
      };
      const submit = el('button', 'btn', 'Create invitation');
      submit.type = 'submit';
      form.addEventListener('submit', event => {
        // Enter in the label creates; only Done closes the sheet.
        event.preventDefault();
        const text = label.value.trim();
        if (!text) return;
        status.textContent = '';
        // The select may change while the host answers; the result names what was asked for.
        const asked = tier.value;
        request({t: 'invitation-action', action: 'create', ...where, tier: asked, label: text},
                submit, frame => {
                  label.value = '';
                  if (typeof frame.link === 'string') created(text, asked, frame.link, frame.id);
                  relist();
                }, 'Creating…', fail);
      });
      const done = button('Done', 'Done', () => sheet.close('close'));
      const actions = el('menu', 'sheet-actions');
      actions.append(done, submit);
      if (target.scope !== 'artifact') form.append(el('p', 'sheet-note', TOOLS));
      form.append(status, actions);
      // A leaked link is replaced by revoking it and creating one with the same scope, tier and label.
      const replace = async (inv, node) => {
        const name = inv.label || 'this invitation';
        const text = 'Its link and every copy of it stop working and tabs opened with it close. '
          + `A new ${tierName(inv)} link with the same label replaces it; other invitations keep working.`;
        if (!await ask({title: `Replace ${name}?`, text, label: 'Replace'})) return;
        request({t: 'invitation-action', action: 'replace', id: inv.id, scope: inv.scope,
                 ...(inv.workspace ? {workspace: inv.workspace} : {})}, node,
                frame => {
                  if (typeof frame.link === 'string') created(name, inv.tier, frame.link, frame.id);
                  relist();
                }, null, fail);
      };
      const recopy = (inv, node) => request(
        {t: 'invitation-action', action: 'copy', id: inv.id, scope: inv.scope,
         ...(inv.workspace ? {workspace: inv.workspace} : {})}, node,
        frame => { if (typeof frame.link === 'string') created(inv.label || 'Invitation', inv.tier, frame.link, inv.id); },
        null, fail);
      // A direct grant's rows come from its own room, without links, on opening and after each change.
      const relist = () => {
        if (direct) request({t: 'invitation-action', action: 'list', ...where}, null,
                            frame => { listed = Array.isArray(frame.invitations) ? frame.invitations : []; paint(); },
                            null, fail);
      };
      const SCOPES = {
        session: 'A session invitation opens this session only, while it is shared. It shows no lobby, other session '
          + 'or workspace, and ends when sharing of this session stops, is handed on or is restarted.',
        artifact: 'An artifact invitation opens this artifact only. Revoking the artifact’s links or deleting '
          + 'the artifact ends it; replacing its links does not.',
        workspace: 'A workspace invitation opens this workspace only. It shows neither the host’s list nor any other workspace.',
      };
      const paint = () => {
        const shared = listing.workspaces.filter(row => row.published === true).map(row => row.name || 'Untitled');
        scope.textContent = SCOPES[target.scope]
          || 'A host invitation opens every workspace shared with host guests, now and later; the others stay '
            + `hidden from it. Shared now: ${shared.join(', ') || 'none yet'}.`;
        const known = direct ? listed : invitationsFor(target.scope, target.id);
        rows.replaceChildren(...known.map(inv => {
          const row = el('div', 'invite-tier room-entry');
          const name = inv.label || 'Unlabelled';
          row.append(el('span', 'invite-name', name),
                     el('span', 'invite-what', [tierName(inv), age(inv.created),
                                                inv.issuerLabel && `by ${inv.issuerLabel}`].filter(Boolean).join(' · ')));
          const revoking = el('span', 'room-actions');
          revoking.append(button('Copy link', `Copy the link of ${name}`, node => recopy(inv, node)),
                          button('Replace', `Replace ${name}`, node => replace(inv, node)));
          revoking.append(button('Revoke', `Revoke ${name}`, node => revoke(inv, node, fail, () => { clearShown(inv.id); relist(); }), 'btn quiet danger'));
          row.append(revoking);
          return row;
        }));
        if (!known.length) rows.append(el('p', 'lobby-empty', 'No invitations yet.'));
      };
      inviting = {paint};
      sheet.addEventListener('close', () => { inviting = null; });
      paint();
      sheet.showModal();
      relist();
      return true;
    }

    /* -- The workspace list --------------------------------------------- */

    function renderRow(row) {
      const item = el('li', 'lobby-row');
      item.dataset.id = row.id;
      const name = row.name || 'Untitled';
      const direct = invitationsFor('workspace', row.id).length;
      const meta = state.owner
        ? [row.published === true ? 'shared with host guests' : 'not shared',
           direct ? `${direct} direct invitation${direct === 1 ? '' : 's'}` : '']
        : [];
      const main = el('div', 'lobby-main');
      const facts = el('span', 'lobby-facts');
      facts.append(el('span', 'lobby-meta', [...meta, age(row.updated)].filter(Boolean).join(' · ')));
      main.append(el('span', 'lobby-name', name), facts);
      // On a phone this button covers the row: a tap on the row opens it.
      const open = button('Open', `Open ${name}`, node => request(
        {t: 'open-workspace', id: row.id}, node,
        frame => { if (typeof frame.link === 'string') navigate(frame.link); },
        'Opening…'), 'btn quiet lobby-open');
      item.append(main, open);
      if (!state.owner) return item;
      const actions = [
        row.published === true ? button('Unshare', `Unshare ${name}`, node => unshare(row, node))
          : button('Share', `Share ${name} with host guests`, node => share(row, node)),
        button('Invite', `Invite to ${name}`, () => openInvitations({scope: 'workspace', id: row.id, name})),
        ...(boards ? [button('Copy board…', `Copy a board from ${name}`, () => copyBoard(row))] : []),
        button('Rename', `Rename ${name}`, node => rename(row, node)),
        // A folder that was on the host before niwa is not the browser's to delete.
        ...(row.managed === true
          ? [button('Delete', `Delete ${name}`, node => remove(row, node), 'btn quiet danger')] : []),
      ];
      item.append(...rowMenu(el, `More actions for ${name}`, actions));
      return item;
    }

    function show(frame) {
      if (!active) {
        active = true;
        document.body.dataset.lobby = '';
        section.hidden = false;
      }
      const rows = (Array.isArray(frame.workspaces) ? frame.workspaces : [])
        .filter(row => row && typeof row.id === 'string');
      listing = {name: typeof frame.name === 'string' && frame.name ? frame.name : 'Host',
                 workspaces: rows,
                 invitations: state.owner && Array.isArray(frame.invitations) ? frame.invitations : []};
      document.title = `${listing.name} · niwa`;
      newButton.hidden = !(state.owner && frame.canCreate === true);
      // A pushed listing must not drop keyboard focus from the row it replaces.
      const focused = document.activeElement;
      const from = focused?.closest?.('li');
      const index = from?.parentElement === list ? Array.from(from.querySelectorAll('button')).indexOf(focused) : -1;
      list.replaceChildren(...rows.map(renderRow));
      if (index >= 0) {
        Array.from(list.children).find(item => item.dataset.id === from.dataset.id)
          ?.querySelectorAll('button')[index]?.focus({preventScroll: true});
      }
      empty.hidden = rows.length > 0;
      empty.textContent = state.owner ? 'No workspaces on this host yet.'
        : 'No workspace is shared with this invitation yet. Ask a host owner to share one.';
      inviting?.paint();
    }

    // A workspace lobby's owner listing carries its direct invitations.
    function workspaceSharing(info, name) {
      sharing = state.owner && info && typeof info.id === 'string'
        ? {id: info.id, name: name || 'this workspace',
           invitations: Array.isArray(info.invitations) ? info.invitations : []}
        : null;
      inviting?.paint();
    }

    function disconnected() {
      for (const reqId of Array.from(pending.keys())) {
        result({reqId, ok: false, message: 'Disconnected. Try again after reconnecting.'});
      }
      boards?.close();
    }

    newButton.addEventListener('click', createWorkspace);
    refresh.addEventListener('click', () => send({t: 'host-refresh'}));

    return Object.freeze({show, result, workspaceSharing, openInvitations, disconnected, ask,
                          active: () => active, name: () => listing.name});
  }

  window.niwaHostView = Object.freeze({create});
})();
