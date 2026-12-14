/* viewer-publication.js -- exact review, approval and rejection of draft pull requests and public replies */
'use strict';

(() => {
  // The workspace lobby's list of staged draft pull requests and public
  // reply drafts, and the exact review dialog.  The host sends
  // "publication-list" whenever the set
  // changes, answers a view with "publication" and a decision with
  // "publication-decision".  Approving sends back the hash of the request
  // the owner was shown, so the host refuses anything that changed since.
  // Only an owner reached through the host may decide (`canDecide`); other
  // owner links read the same text.  Everything is rendered as text.
  function create({container, send, notice = () => {}, body}) {
    const el = (tag, className, text) => {
      const node = document.createElement(tag);
      if (className) node.className = className;
      if (typeof text === 'string') node.textContent = text;
      return node;
    };
    let items = [];
    let review = null;        // {view, canDecide, error, busy} while the dialog is open
    let dialog = null;
    let sequence = 0;
    const pending = new Map(); // request id -> exact review that sent the decision

    const post = frame => Promise.resolve(send(frame)).then(sent => sent !== false);

    function button(parent, text, className, onClick, disabled = false) {
      const node = el('button', className, text);
      node.type = 'button';
      node.disabled = disabled;
      node.addEventListener('click', onClick);
      parent.append(node);
      return node;
    }

    function section(parent, label, text, mono = true) {
      parent.append(el('h3', '', label), el(mono ? 'pre' : 'p', mono ? 'sheet-pre' : 'sheet-note', text || '(none)'));
    }

    function decide(kind) {
      const reqId = ++sequence;
      const current = review;
      pending.set(reqId, current);
      review.busy = true;
      review.error = '';
      post({t: `publication-${kind}`, id: review.view.id, reqId,
            ...(kind === 'approve' ? {hash: review.view.hash} : {})}).then(sent => {
        if (sent || !pending.delete(reqId) || review !== current) return;
        review.busy = false;
        review.error = 'Not connected to the host. Try again.';
        renderDialog();
      });
      renderDialog();
    }

    // Open at the heading, not at the focused action at the end of a long sheet:
    // the disclosure and destination are read before Enter can approve.
    function present(form) {
      dialog.replaceChildren(form);
      if (dialog.open) return;
      const heading = form.children[0];  // the h2 both reviews open with
      heading.tabIndex = -1;
      dialog.showModal();
      heading.focus();
      dialog.scrollTop = 0;
    }

    // A reply draft: the exact text, where it goes and that it will be public.
    function renderReply(form, v, actions) {
      form.append(el('h2', '', `Public reply: ${v.title || v.threadId || ''}`), el('p', 'sheet-note', v.disclosure));
      section(form, 'Status', v.status === 'draft-only' ? 'waiting for your approval' : v.status, false);
      if (v.status === 'unknown') form.append(el('p', 'sheet-note',
        'Posting could not be confirmed. Check the thread before trying again.'));
      section(form, 'Destination', `${(v.threadId || '').replace(/^(\w+):/, '$1 #')} via ${v.connection}`);
      section(form, 'Exact text to post', v.text);
      if (review.error) {
        const error = el('p', 'sheet-note', review.error);
        error.setAttribute('role', 'alert');
        form.append(error);
      }
      if (v.open && review.canDecide) {
        if (v.canPost) button(actions, 'Approve and post this reply publicly', 'btn',
                              () => decide('approve'), review.busy);
        else form.append(el('p', 'sheet-note', 'This reply cannot be posted now. You can reject it.'));
        button(actions, 'Reject', 'btn danger', () => decide('reject'), review.busy);
      } else if (v.open) {
        form.append(el('p', 'sheet-note', 'Approval needs the host owner link. You can read the exact reply here.'));
      }
    }

    function renderDialog() {
      if (!review) { dialog?.remove(); dialog = null; return; }
      const v = review.view;
      const reply = v.kind === 'reply';
      if (dialog && dialog.reply !== reply) { dialog.remove(); dialog = null; }
      if (!dialog) {
        dialog = el('dialog', 'sheet');
        dialog.reply = reply;
        dialog.setAttribute('aria-label', reply ? 'Public reply review' : 'Draft pull request review');
        dialog.addEventListener('close', event => {
          if (event.target === dialog) { review = null; renderDialog(); }
        });
        (body || document.body).append(dialog);
      }
      const form = el('form', 'sheet-form');
      form.addEventListener('submit', event => event.preventDefault());
      if (reply) {
        const actions = el('div', 'sheet-actions');
        renderReply(form, v, actions);
        button(actions, 'Close', 'btn quiet', () => dialog.close());
        form.append(actions);
        present(form);
        return;
      }
      form.append(el('h2', '', `${v.expectedRemoteHead ? 'Draft PR update' : 'Draft pull request'}: ${v.title || ''}`),
                  el('p', 'sheet-note', v.disclosure));
      section(form, 'Status', v.reason ? `${v.status} (${v.reason})` : v.status, false);
      if (v.status === 'unknown') form.append(el('p', 'sheet-note',
        'Publication could not be confirmed. Check the remote branch and pull requests before trying again.'));
      if (/^https:\/\//.test(v.receipt?.url)) {
        const link = el('a', '', v.receipt.url);
        link.href = v.receipt.url;
        link.target = '_blank';
        link.rel = 'noopener noreferrer';
        form.append(el('h3', '', 'Receipt'), link);
      } else if (v.receipt) section(form, 'Receipt', v.receipt.url || v.receipt.threadId || v.receipt.remoteId);
      if (v.followUpFailed) form.append(el('p', 'sheet-note', 'Published, but review comments are not reaching the task.'));
      if (v.standing) form.append(el('p', 'sheet-note', 'Approved under the connection’s standing Allow for draft pull requests, not by a person.'));
      section(form, 'Destination',
              `${v.repository}, branch ${v.branch} (${v.expectedRemoteHead
                ? `update, fast-forward from ${v.expectedRemoteHead.slice(0, 12)}` : 'new branch'}), ` +
              `base ${v.baseBranch} at ${(v.baseSha || '').slice(0, 12)}\n` +
              `Head: commit ${v.headSha}, tree ${v.treeSha}`);
      section(form, 'Commits', (v.commits || []).join('\n'));
      section(form, 'Changed files', v.stat);
      section(form, 'Tests, as reported by the session for this exact commit (Niwa did not run or verify them)', v.tests);
      if (!v.expectedRemoteHead) section(form, 'Title', v.title, false);
      section(form, v.expectedRemoteHead ? 'Update notes (not posted)' : 'Description', v.body);
      section(form, `Diff (sha256 ${(v.diffSha || '').slice(0, 12)})`, v.diff);
      if (review.error) {
        const error = el('p', 'sheet-note', review.error);
        error.setAttribute('role', 'alert');
        form.append(error);
      }
      const actions = el('div', 'sheet-actions');
      if (v.open && review.canDecide) {
        if (v.status === 'pending') button(actions,
          v.expectedRemoteHead ? 'Approve and update draft PR' : 'Approve and open draft PR',
          'btn', () => decide('approve'), review.busy);
        button(actions, 'Reject', 'btn danger', () => decide('reject'), review.busy);
      } else if (v.open) {
        form.append(el('p', 'sheet-note', 'Approval needs the host owner link. You can read the exact request here.'));
      }
      button(actions, 'Close', 'btn quiet', () => dialog.close());
      form.append(actions);
      present(form);
    }

    function renderList() {
      const visible = items.filter(item => item.open ||
        ['publishing', 'unknown', 'published', 'sending', 'sent', 'refused', 'gone'].includes(item.status));
      if (!visible.length) { container.replaceChildren(); return; }
      const rows = visible.map(item => {
        const reply = item.kind === 'reply';
        const row = el('div', 'lobby-row');
        const text = el('div', '');
        text.append(el('div', 'lobby-name', item.title || item.branch),
                    el('div', 'lobby-meta', reply ? `Public reply · ${item.connection} · ${item.threadId} · ${item.status}`
                      : `${item.repository} · ${item.branch} · ${item.status}${item.standing ? ' · under Allow' : ''}`));
        row.append(text);
        button(row, item.open ? (reply ? 'Review draft reply' : 'Review draft PR') : 'View details', 'btn',
               () => post({t: 'publication-view', id: item.id}));
        return row;
      });
      const replies = visible.filter(item => item.kind === 'reply').length;
      container.replaceChildren(el('h2', 'lobby-heading', !replies ? 'Draft pull requests'
        : replies === visible.length ? 'Draft replies' : 'Drafts awaiting review'), ...rows);
    }

    return {
      // The host's current list.
      frame(next) {
        if (!next || !Array.isArray(next.items)) return;
        items = next.items.filter(item => item && typeof item.id === 'string');
        renderList();
      },
      // An answer to a view or a decision.
      reply(answer) {
        if (answer?.t === 'publication') {
          if (answer.ok !== true || !answer.view) { notice(answer.message || 'This draft is unavailable.'); return; }
          const kept = review?.view.id === answer.view.id ? review.error : '';
          review = {view: answer.view, canDecide: answer.canDecide === true, error: kept, busy: false};
          renderDialog();
          return;
        }
        const current = pending.get(answer?.reqId);
        if (!current) return;
        const id = current.view.id;
        pending.delete(answer.reqId);
        if (answer.ok === true) {
          if (review === current) { review = null; renderDialog(); }
          if (answer.status === 'rejected') notice('Rejected. Nothing was sent.');
          else if (current.view.kind === 'reply') notice(answer.status === 'sent' ? 'Reply posted.'
            : 'Approved. Waiting for confirmation that the reply was posted.');
          else if (answer.status === 'published') notice(current.view.expectedRemoteHead
            ? 'Draft pull request updated.' : 'Draft pull request opened.');
          else notice('Approved. Waiting for confirmation from the publisher.');
          return;
        }
        if (review === current) {
          review.busy = false;
          review.error = typeof answer.message === 'string' ? answer.message : 'The decision failed.';
          renderDialog();
          // Show what is current: the request may have changed since it was read.
          post({t: 'publication-view', id});
        } else notice(answer.message || 'Check the publication status.');
      },
      disconnected() {
        pending.clear();
        items = [];
        review = null;
        renderDialog();
        renderList();
      },
      refresh() { return post({t: 'publication-list'}); },
    };
  }

  window.niwaPublicationView = Object.freeze({create});
})();
