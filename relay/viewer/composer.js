/* composer.js -- shared browser message inputs and submission shortcut */
'use strict';

(() => {
  function viewport() {
    const height = window.visualViewport?.height || window.innerHeight;
    const top = window.visualViewport?.offsetTop || 0;
    // A changed root property restyles the whole page, and Safari reports
    // a resize on every scroll while its toolbars move.
    const root = document.documentElement.style;
    const set = (name, value) => { if (root.getPropertyValue(name) !== value) root.setProperty(name, value); };
    set('--input-viewport', `${height}px`);
    set('--input-keyboard-inset', `${Math.max(0, window.innerHeight - height - top)}px`);
    const header = document.querySelector('body > .topbar')?.getBoundingClientRect().bottom || top;
    document.querySelectorAll('.expandable-input.expanded').forEach(box => {
      const input = box.firstElementChild;
      const container = input.closest('.dock, .ds-view');
      if (!container) return;
      const bounds = container.getBoundingClientRect();
      const chrome = Math.max(bounds.height, container.scrollHeight) - input.getBoundingClientRect().height;
      const start = container.classList.contains('dock') ? Math.max(top, header + 8)
        : Math.max(top, header + 8, bounds.top);
      const available = Math.min(top + height, bounds.bottom) - start - chrome;
      box.style.setProperty('--input-expanded-max', `${Math.max(80, available)}px`);
    });
  }
  // Safari's keyboard resizes the visual viewport, not necessarily dvh.
  window.visualViewport?.addEventListener('resize', viewport);

  // Inputs whose form rests as one row, by the check that reopens it.
  const resting = new WeakMap();

  function setExpanded(input, expanded) {
    const box = input.parentElement;
    if (!box?.classList.contains('expandable-input')) return;
    box.classList.toggle('expanded', expanded);
    for (const container of [input.closest('.dock'), input.closest('.requests'), input.closest('.questionnaire')]) {
      container?.classList.toggle('input-expanded', Boolean(container.querySelector('.expandable-input.expanded')));
    }
    const requests = input.closest('.requests');
    requests?.classList.toggle('question-expanded', Boolean(requests.querySelector('.questionnaire.input-expanded')));
    const toggle = box.lastElementChild;
    toggle.setAttribute('aria-label', expanded ? 'Collapse' : 'Expand');
    toggle.setAttribute('aria-pressed', String(expanded));
    toggle.title = expanded ? 'Collapse' : 'Expand';
    if (expanded) viewport();
    resting.get(input)?.();
  }

  function expandable(input) {
    if (input.parentElement?.classList.contains('expandable-input')) return;
    const box = document.createElement('div');
    box.className = 'expandable-input';
    input.replaceWith(box);
    const toggle = document.createElement('button');
    toggle.type = 'button';
    toggle.className = 'input-expand';
    toggle.setAttribute('aria-controls', input.id);
    toggle.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="expand-icon" d="M14 4h6v6M20 4l-7 7M10 20H4v-6M4 20l7-7"/><path class="collapse-icon" d="M20 4l-7 7m0-6v6h6M4 20l7-7m-6 0h6v6"/></svg>';
    box.append(input, toggle);
    setExpanded(input, false);
    toggle.addEventListener('click', () => {
      setExpanded(input, toggle.getAttribute('aria-pressed') !== 'true');
      input.focus({preventScroll: true});
    });
  }

  function bind(input, button) {
    if (input.tagName === 'TEXTAREA') expandable(input);
    const shortcut = /Mac|iPhone|iPad|iPod/.test(navigator.platform) ? '⌘+Enter' : 'Ctrl+Enter';
    button.title = `${button.title || 'Send message'} (${shortcut})`;
    button.setAttribute('aria-keyshortcuts', 'Control+Enter Meta+Enter');
    input.addEventListener('keydown', event => {
      if (event.defaultPrevented || event.isComposing || event.key !== 'Enter'
          || !(event.ctrlKey || event.metaKey) || event.altKey || event.shiftKey) return;
      event.preventDefault();
      if (event.repeat || input.disabled || input.readOnly || button.disabled) return;
      // Use the same validation, attachments and in-flight guards as a click.
      button.click();
    });
  }

  // A phone's room composer rests as one row, its secondary controls behind
  // MORE's menu; `compact' on FORM says so to the style sheet, which leaves a
  // form nobody tends as it was. It is the full form while FORM has `composing':
  // INPUT has focus with the keyboard up or a draft of several lines, or the
  // editor is expanded.
  // ITEMS returns the menu's {label, detail, run} entries, falsy ones skipped.
  function compact({form, input, more, menu, items}) {
    if (!form || !input || !more || !menu) return;
    const keyboard = () => {
      const view = window.visualViewport;
      return Boolean(view) && window.innerHeight - view.height - view.offsetTop > 120;
    };
    const close = () => { menu.hidden = true; more.setAttribute('aria-expanded', 'false'); };
    const sync = () => {
      const composing = input.parentElement.classList.contains('expanded')
        || (document.activeElement === input && (keyboard() || input.value.includes('\n')));
      if (composing !== form.classList.contains('composing')) form.classList.toggle('composing', composing);
      if (composing) close();
    };
    resting.set(input, sync);
    form.classList.add('compact');
    more.addEventListener('click', () => {
      if (!menu.hidden) { close(); return; }
      menu.replaceChildren(...items().filter(Boolean).map(({label, detail, run}) => {
        const item = document.createElement('button');
        item.type = 'button';
        item.setAttribute('role', 'menuitem');
        item.append(Object.assign(document.createElement('span'), {textContent: label}));
        if (detail) item.append(Object.assign(document.createElement('small'), {textContent: detail}));
        item.addEventListener('click', () => { close(); run(); });
        return item;
      }));
      menu.hidden = false;
      more.setAttribute('aria-expanded', 'true');
    });
    menu.addEventListener('keydown', event => {
      if (event.key === 'Escape') { close(); more.focus({preventScroll: true}); }
    });
    document.addEventListener('pointerdown', event => {
      if (!menu.contains(event.target) && !more.contains(event.target)) close();
    });
    input.addEventListener('focus', sync);
    input.addEventListener('input', sync);
    // A press on one of the form's own buttons blurs the field first; the form
    // must hold still until that press has landed, so only a delay folds it.
    input.addEventListener('blur', () => window.setTimeout(sync, 250));
    window.visualViewport?.addEventListener('resize', sync);
  }

  window.niwaComposer = Object.freeze({bind, compact, expandable, setExpanded});
})();
