/* viewer-task.js -- session task list */
'use strict';

(() => {
  const GLYPH = {'pending': '○', 'in-progress': '◐', 'completed': '✓'};

  function create({el, summarize}) {
    const list = document.getElementById('tasks-list');
    // Whether the phone sheet shows its completed tasks, across updates.
    let doneShown = false;

    function show(frame) {
      const valid = frame && frame.t === 'tasks'
        && Array.isArray(frame.tasks)
        && [frame.total, frame.completed, frame.omitted, frame.omittedActive]
          .every(value => Number.isInteger(value) && value >= 0)
        && frame.completed <= frame.total
        && frame.omitted <= frame.total
        && frame.omittedActive <= frame.omitted
        && frame.tasks.length + frame.omitted === frame.total
        && frame.tasks.every(task => task
          && Number.isInteger(task.id)
          && typeof task.subject === 'string'
          && Object.hasOwn(GLYPH, task.status)
          && (task.owner === undefined || typeof task.owner === 'string')
          && (task.activeForm === undefined || typeof task.activeForm === 'string')
          && (task.note === undefined || typeof task.note === 'string')
          && (task.blockedBy === undefined
            || (Array.isArray(task.blockedBy)
              && task.blockedBy.every(Number.isInteger))));
      if (!valid) {
        if (list) list.replaceChildren();
        if (summarize) summarize('tasks', '', false);
        return;
      }
      const tasks = frame.tasks;
      const total = frame.total;
      const completed = frame.completed;
      const omitted = frame.omitted;
      const omittedActive = frame.omittedActive;
      if (list) list.replaceChildren();
      if (summarize) {
        let text = '';
        if (total) {
          text = `${completed}/${total} tasks`;
          if (omitted) text += ` · ${omitted} omitted`;
          if (omittedActive) text += ` · ⚠ ${omittedActive} active omitted`;
        }
        summarize('tasks', text, omittedActive > 0);
      }
      if (total === 0) return;
      if (!list) return;
      let fold = null;
      tasks.forEach(task => {
        const status = task.status;
        if (status === 'completed' && !fold) {
          fold = foldRow(tasks.filter(each => each.status === 'completed').length);
          list.append(fold);
        }
        const item = el('li', `task ${status}`);
        const glyph = el('span', 'task-st', GLYPH[status]);
        glyph.setAttribute('aria-label', status);
        const subject = el('span', 'task-subject', task.activeForm || task.subject);
        subject.title = task.subject;
        item.append(glyph, el('span', 'task-id', `#${task.id}`), subject);
        const bits = [];
        if (typeof task.owner === 'string' && task.owner) bits.push(task.owner);
        if (Array.isArray(task.blockedBy) && task.blockedBy.length) {
          bits.push(`blocked by #${task.blockedBy.join(' #')}`);
        }
        if (bits.length) item.append(el('span', 'task-meta', bits.join(' · ')));
        if (task.note) item.append(el('span', 'task-note', task.note));
        list.append(item);
      });
    }

    // On a phone the completed tasks, which come last, fold to this row
    // (viewer-sheets.css); wider windows list them and hide the row.
    function foldRow(count) {
      const row = el('li', 'task-fold');
      const toggle = el('button', '', `✓ ${count} completed`);
      toggle.type = 'button';
      const apply = () => {
        list.toggleAttribute?.('data-done', doneShown);
        toggle.setAttribute('aria-expanded', String(doneShown));
      };
      toggle.addEventListener('click', () => {
        doneShown = !doneShown;
        apply();
      });
      apply();
      row.append(toggle);
      return row;
    }

    return Object.freeze({show});
  }

  window.niwaTaskView = Object.freeze({create});
})();
