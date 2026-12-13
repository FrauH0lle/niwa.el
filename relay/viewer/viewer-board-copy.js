/* viewer-board-copy.js -- explicit board copy between workspaces (host owner) */
'use strict';

/* Requests to the host's `board-list` and `board-copy` frames, matched to
   their replies by request id. `send(frame)` resolves to false when the
   connection is down. The caller shows the destination audience and passes
   `confirm: true` only after the owner has seen it. A copy is an independent
   item, not a live link. */
(() => {
  function create({send}) {
    let next = 1;
    const pending = new Map();

    function request(frame) {
      const reqId = next++;
      return new Promise((resolve, reject) => {
        pending.set(reqId, {frame, resolve, reject});
        Promise.resolve(send({...frame, reqId})).catch(() => false).then(sent => {
          if (!sent && pending.delete(reqId)) reject(new Error('Not connected'));
        });
      });
    }

    const list = workspace => request({t: 'board-list', workspace}).then(reply => reply.boards);

    /* options: from, id, to, confirm, and optionally session (a task of `to`). */
    const copy = ({from, id, to, session, confirm}) => confirm === true
      ? request({t: 'board-copy', from, id, to, confirm: true, ...(session ? {session} : {})})
      : Promise.reject(new Error('Confirm the destination audience first'));

    function onFrame(frame) {
      const entry = pending.get(frame?.reqId);
      if (!entry || entry.frame.t !== frame.t) return false;
      pending.delete(frame.reqId);
      if (frame.ok === true) entry.resolve(frame);
      else entry.reject(new Error(frame.message || 'Board could not be copied'));
      return true;
    }

    /* shortcut: no per-request timeout; the host layer calls close() when the
       connection drops, which settles everything still waiting. */
    function close() {
      for (const entry of pending.values()) entry.reject(new Error('Connection closed'));
      pending.clear();
    }

    return Object.freeze({list, copy, onFrame, close});
  }

  window.niwaBoardCopy = Object.freeze({create});
})();
