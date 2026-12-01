/* Pending host interactions. Answers remain atomic; presentation is local. */
(() => {
  'use strict';

  // A phone card offers the narrowest acceptance and the refusal, named by
  // the host's option roles; position says nothing about either.
  function roleAnswers(options) {
    const primary = options.find(option => option.role === 'allow');
    const refusal = options.find(option => option.role === 'deny');
    return primary && refusal ? {primary, refusal} : null;
  }

  // File, size and first hunk of a review body: "KIND path" headers (or
  // unified headers) followed by their diffs.
  function diffSummary(text) {
    const files = [];
    const hunk = [];
    let adds = 0;
    let dels = 0;
    let state = 'before';
    const lines = String(text || '').split('\n');
    for (const line of lines) {
      const header = /^(?:ADD|UPDATE|MODIFY|DELETE|MOVE) (.+)$/.exec(line)
        || /^\+\+\+ (?:b\/)?(.+)$/.exec(line) || /^\*\*\* (?:Add|Update|Delete) File: (.+)$/.exec(line);
      if (header) {
        files.push(header[1]);
        if (state === 'hunk') state = 'done';
        continue;
      }
      if (/^(---|\*\*\*|diff |Index:)/.test(line)) continue;
      if (/^\+/.test(line)) adds += 1;
      else if (/^-/.test(line)) dels += 1;
      if (/^@@/.test(line)) {
        if (state === 'hunk') state = 'done';
        else if (state !== 'done') { state = 'hunk'; hunk.length = 0; }
      }
      if (state === 'before' && files.length && line) state = 'hunk';
      if (state === 'hunk' && hunk.length < 8) hunk.push(line);
    }
    // A bare diff without headers or hunk markers previews its head.
    return {files, adds, dels, hunk: (hunk.length ? hunk : lines.slice(0, 8)).join('\n').trimEnd()};
  }

  function create({requests, el, send, state}) {
    const sheet = document.getElementById('request-sheet');
    const sheetTitle = sheet?.querySelector('.request-sheet-title');
    const sheetBody = sheet?.querySelector('.request-sheet-body');
    const sheetFoot = sheet?.querySelector('.request-sheet-foot');
    // The card whose parts the sheet holds, and where they came from.
    let hosted = null;
    // The phone shows one card at a time; desktop shows them all.
    let current = null;
    const cards = () => [...requests.children].filter(card => card.classList.contains('request-card'));

    function unhost() {
      if (!hosted) return;
      hosted.moved.reverse().forEach(([node, parent, next]) => {
        parent.insertBefore(node, next && next.parentNode === parent ? next : null);
      });
      sheetBody.replaceChildren();
      sheetFoot.replaceChildren();
      hosted = null;
    }

    // Lend a card's parts to the sheet. Moving the live nodes keeps every
    // draft, selection and handler; closing gives them back.
    function host(card) {
      if (!sheet || !card.sheetParts) return;
      unhost();
      hosted = {card, moved: []};
      const {title, body, foot} = card.sheetParts();
      sheetTitle.textContent = title;
      const move = target => node => {
        if (!node) return;
        if (node.parentNode) hosted.moved.push([node, node.parentNode, node.nextSibling]);
        target.append(node);
      };
      body.forEach(move(sheetBody));
      foot.forEach(move(sheetFoot));
      if (!sheet.open) sheet.showModal();
    }

    if (sheet) {
      // Escape also closes it; the close event that reports either is queued.
      sheet.addEventListener('close', unhost);
      sheet.querySelector('.request-sheet-close').addEventListener('click', () => {
        unhost();
        sheet.close();
      });
    }

    // Another open sheet would hide a new decision behind its backdrop.
    const banner = el('button', 'request-banner');
    banner.type = 'button';
    banner.addEventListener('click', () => {
      banner.closest('dialog')?.close();
      banner.remove();
      const card = cards().find(c => c.dataset.reqId === current) || cards()[0];
      if (!card) return;
      card.scrollIntoView({block: 'nearest'});
      const answer = [...card.querySelectorAll('.request-controls button')]
        .find(button => button.offsetParent !== null && !button.disabled);
      answer?.focus({preventScroll: true});
    });

    function updateBanner() {
      const count = cards().length;
      const open = count && [...document.querySelectorAll('dialog.sheet[open]')].find(d => d !== sheet);
      if (!open) {
        banner.remove();
        return;
      }
      banner.textContent = count === 1 ? 'A decision is waiting · Show'
        : `${count} decisions are waiting · Show`;
      const target = open.querySelector('.sheet-form') || open;
      if (target.firstElementChild !== banner) target.prepend(banner);
    }
    if (typeof MutationObserver === 'function') {
      new MutationObserver(records => {
        if (records.some(record => record.target.tagName === 'DIALOG')) updateBanner();
      }).observe(document.body, {subtree: true, attributes: true, attributeFilter: ['open']});
    }

    function page() {
      const all = cards();
      if (!all.some(card => card.dataset.reqId === current)) current = all[0]?.dataset.reqId ?? null;
      all.forEach((card, index) => {
        card.classList.toggle('request-current', card.dataset.reqId === current);
        if (!card.pager) return;
        card.pager.hidden = all.length < 2;
        card.pager.label.textContent = `${index + 1} of ${all.length}`;
        card.pager.previous.disabled = index === 0;
        card.pager.next.disabled = index === all.length - 1;
      });
      updateBanner();
    }

    function pager(card) {
      const box = el('span', 'request-pager');
      const previous = el('button', '', '‹');
      const next = el('button', '', '›');
      const label = el('span', 'request-pager-label');
      previous.setAttribute('aria-label', 'Previous decision');
      next.setAttribute('aria-label', 'Next decision');
      [[previous, -1], [next, 1]].forEach(([button, step]) => {
        button.type = 'button';
        button.addEventListener('click', () => {
          const all = cards();
          current = all[all.indexOf(card) + step]?.dataset.reqId ?? current;
          page();
        });
      });
      box.append(previous, label, next);
      Object.assign(box, {previous, next, label});
      return box;
    }

    function remove(reqId) {
      const card = [...requests.children].find(c => c.dataset.reqId === String(reqId));
      if (card) {
        if (hosted?.card === card) {
          unhost();
          sheet.close();
        }
        if (card.dispose) card.dispose();
        card.querySelectorAll('.expanded > textarea').forEach(input => window.niwaComposer.setExpanded(input, false));
        card.remove();
      }
      page();
    }

    function questionnaire(card, frame, draft) {
      const questions = frame.questions;
      const definition = JSON.stringify(questions.map(({answer, ...question}) => question));
      if (draft && draft.definition !== definition) draft = null;
      const dirty = new Set(draft ? draft.dirty : []);
      const answers = questions.map(q => q.multiSelect
        ? (Array.isArray(q.answer) ? q.answer.slice() : [])
        : (typeof q.answer === 'string' ? q.answer : ''));
      dirty.forEach(index => { answers[index] = draft.answers[index]; });
      const answered = answer => Array.isArray(answer) ? answer.length > 0 : Boolean(answer);
      const selected = (index, label) => Array.isArray(answers[index])
        ? answers[index].includes(label) : answers[index] === label;
      const form = el('div', 'questionnaire');
      if (draft) form.style.height = draft.height;
      const rows = [];
      let open = 0;
      const controls = el('div', 'request-controls question-navigation');
      const previous = el('button', 'btn quiet', 'Previous question');
      const next = el('button', 'btn quiet', 'Next question');
      const submitRow = el('div', 'request-controls');
      const submit = el('button', 'btn', 'Submit answers');
      [previous, next, submit].forEach(button => { button.type = 'button'; });

      function show(index, focus = true) {
        open = index;
        form.classList.toggle('reviewing', open === null);
        if (hosted?.card === card) sheetTitle.textContent = card.sheetParts().title;
        rows.forEach((row, i) => {
          if (i !== open && row.custom.parentElement.classList.contains('expanded')) {
            window.niwaComposer.setExpanded(row.custom, false);
          }
          row.heading.hidden = i === open;
          row.panel.inert = i !== open;
          row.panel.setAttribute('aria-hidden', i === open ? 'false' : 'true');
          const summary = Array.isArray(answers[i]) ? answers[i].join(', ') : answers[i];
          row.summaryAnswer.textContent = answered(answers[i]) ? ` → ${summary}` : '';
          row.summaryAnswer.hidden = !answered(answers[i]);
          row.heading.title = `${i + 1}. ${questions[i].question || ''}`
            + row.summaryAnswer.textContent;
          row.buttons.forEach((button, j) => button.setAttribute('aria-pressed',
            selected(i, questions[i].options[j].label) ? 'true' : 'false'));
        });
        previous.disabled = open === 0;
        next.disabled = open === null || open === rows.length - 1;
        if (focus) {
          if (open === null) submit.focus();
          else (rows[open].buttons[0] || rows[open].custom).focus();
        }
      }

      function advance(index, submitComplete = false) {
        const unanswered = questions.map((_, step) => (index + step + 1) % questions.length)
          .find(i => !answered(answers[i]));
        show(unanswered === undefined ? null : unanswered);
        if (unanswered === undefined && submitComplete) submit.click();
      }

      questions.forEach((q, index) => {
        const block = el('div', 'question');
        const heading = el('button', 'question-heading');
        const summaryTitle = el('span', 'question-summary-title', `${index + 1}. ${q.question || ''}`);
        const summaryAnswer = el('span', 'question-summary-answer');
        heading.append(summaryTitle, summaryAnswer);
        heading.type = 'button';
        heading.addEventListener('click', () => show(index));
        const panel = el('div', 'question-panel');
        panel.append(el('p', 'question-text', `${index + 1}. ${q.question || ''}`));
        const options = Array.isArray(q.options) ? q.options : [];
        const chosen = new Set(q.multiSelect ? (dirty.has(index) ? draft.chosen[index]
          : answers[index].filter(label => options.some(option => option.label === label))) : []);
        if (q.multiSelect) {
          panel.append(el('p', 'question-description',
            'Choose any options, then Next question or Submit answers.'));
        }
        function updateMulti() {
          const text = custom.value.trim();
          const labels = options.filter(option => chosen.has(option.label) || option.label === text)
            .map(option => option.label);
          if (text && !labels.includes(text)) labels.push(text);
          answers[index] = labels;
          show(open, false);
        }
        const sampleBox = el('div', 'question-samples');
        const samples = new Map();
        let inspected;
        options.forEach(option => {
          if (typeof option.sample !== 'string' || !option.sample) return;
          const sample = el('div', 'question-sample-option');
          sample.append(el('div', 'question-sample-label', option.label),
            el('pre', 'request-body question-sample', option.sample));
          sample.inert = true;
          sample.setAttribute('aria-hidden', 'true');
          samples.set(option, sample);
          sampleBox.append(sample);
        });
        function inspect(option) {
          if (!samples.has(option)) return;
          inspected = options.indexOf(option);
          samples.forEach((sample, entry) => {
            sample.inert = entry !== option;
            sample.setAttribute('aria-hidden', entry === option ? 'false' : 'true');
          });
        }
        inspect((draft && options[draft.inspected[index]])
          || options.find(option => selected(index, option.label) && samples.has(option))
          || [...samples.keys()][0]);
        const buttons = options.map(option => {
          const row = el('div', 'question-option');
          const button = el('button', 'btn quiet option', option.label || '');
          button.type = 'button';
          button.addEventListener('focus', () => inspect(option));
          button.addEventListener('pointerenter', () => inspect(option));
          button.addEventListener('click', () => {
            dirty.add(index);
            if (q.multiSelect) {
              if (selected(index, option.label)) {
                chosen.delete(option.label);
                if (custom.value.trim() === option.label) custom.value = '';
              } else chosen.add(option.label);
              updateMulti();
            } else {
              answers[index] = option.label || '';
              custom.value = '';
              advance(index);
            }
          });
          row.append(button);
          if (option.description) row.append(el('span', 'question-description', option.description));
          // Touch users need to inspect a sample without committing an answer.
          if (samples.has(option)) {
            const preview = el('button', 'btn quiet question-preview', 'Sample');
            preview.type = 'button';
            preview.setAttribute('aria-label', `Show sample for ${option.label}`);
            preview.addEventListener('click', () => inspect(option));
            row.append(preview);
          }
          panel.append(row);
          return button;
        });
        const custom = el('textarea', 'request-feedback');
        custom.id = `request-${frame.reqId}-answer-${index}`;
        custom.rows = 2;
        custom.autocomplete = 'off';
        custom.placeholder = 'Custom answer…';
        custom.setAttribute('aria-label', `Custom answer ${index + 1}`);
        if (q.multiSelect) {
          custom.value = answers[index].find(label => !options.some(option => option.label === label)) || '';
        } else if (answers[index] && !options.some(option => option.label === answers[index])) {
          custom.value = answers[index];
        }
        if (dirty.has(index)) custom.value = draft.custom[index];
        custom.addEventListener('input', () => {
          dirty.add(index);
          if (q.multiSelect) updateMulti();
          else {
            answers[index] = custom.value.trim();
            show(open, false);
          }
        });
        custom.addEventListener('keydown', event => {
          if (event.defaultPrevented || event.isComposing || event.key !== 'Enter'
              || !(event.ctrlKey || event.metaKey) || event.altKey || event.shiftKey) return;
          event.preventDefault();
          if (event.repeat || custom.disabled || custom.readOnly) return;
          if (q.multiSelect && options.some(option => option.label === custom.value.trim())) {
            chosen.add(custom.value.trim());
            custom.value = '';
            updateMulti();
          }
          advance(index, true);
        });
        panel.append(custom);
        window.niwaComposer.expandable(custom);
        custom.setAttribute('aria-keyshortcuts', 'Control+Enter Meta+Enter');
        custom.title = 'Enter for a new line; Ctrl+Enter or ⌘+Enter to advance or submit answers';
        if (samples.size) panel.append(sampleBox);
        block.append(heading, panel);
        form.append(block);
        rows.push({heading, summaryAnswer, panel, buttons, custom, chosen, inspected: () => inspected});
      });
      previous.addEventListener('click', () => show(open === null ? rows.length - 1 : open - 1));
      next.addEventListener('click', () => show(open + 1));
      controls.append(previous, next);
      submit.addEventListener('click', async () => {
        if (await send({t: 'ui-response', reqId: frame.reqId, answers}) !== false) {
          rows.forEach(row => window.niwaComposer.setExpanded(row.custom, false));
        }
      });
      submitRow.append(submit);
      if (frame.allowCancel === true) {
        const dismiss = el('button', 'btn quiet', 'Dismiss');
        dismiss.type = 'button';
        dismiss.title = 'Decline the questionnaire; the turn keeps running';
        dismiss.addEventListener('click', () => send({t: 'ui-response', reqId: frame.reqId, cancel: true}));
        submitRow.append(dismiss);
      }
      card.append(form, controls, submitRow);
      // On a phone the questions open in the sheet, one per page.
      card.sheetParts = () => ({
        title: open === null ? 'Review answers' : `Question ${open + 1} of ${rows.length}`,
        body: [form], foot: [controls, submitRow]});
      // Focus is found among the parts, wherever the sheet has them.
      const focusables = () => [form, controls, submitRow]
        .flatMap(part => [...part.querySelectorAll('button,input,textarea')]);
      show(draft ? draft.open : 0, false);
      // Host answer updates merge into untouched questions only. Keep local
      // edits, navigation and focus until the atomic response settles.
      card.questionDraft = () => ({definition, dirty: [...dirty], answers,
        custom: rows.map(row => row.custom.value), open, height: form.style.height,
        chosen: rows.map(row => [...row.chosen]),
        expanded: rows.map(row => row.custom.parentElement.classList.contains('expanded')),
        inspected: rows.map(row => row.inspected()),
        focus: focusables().indexOf(document.activeElement),
        scrollTop: document.activeElement?.scrollTop,
        selection: document.activeElement && document.activeElement.matches('input,textarea')
          ? [document.activeElement.selectionStart, document.activeElement.selectionEnd,
            document.activeElement.selectionDirection] : null});
      if (draft) card.restoreQuestionFocus = () => {
        rows.forEach((row, i) => {
          if (draft.expanded[i]) window.niwaComposer.setExpanded(row.custom, true);
        });
        const node = focusables()[draft.focus];
        if (!node) return;
        node.focus({preventScroll: true});
        if (draft.selection && node.matches('input,textarea')) node.setSelectionRange(...draft.selection);
        if (draft.scrollTop) node.scrollTop = draft.scrollTop;
      };
      // Inactive panels remain measurable but inert. Reserve the tallest open
      // question plus the other summaries once per width, never on focus/input.
      let width;
      const observer = new ResizeObserver(() => {
        if (form.classList.contains('input-expanded')) return;
        const current = form.getBoundingClientRect().width;
        if (!current || current === width) return;
        width = current;
        let closed = 0;
        let extra = 0;
        // The sheet hides the summaries while a question is open; measure
        // them anyway so its review page fits the same height.
        form.classList.add('measuring');
        rows.forEach(row => {
          const hidden = row.heading.hidden;
          row.heading.hidden = false;
          const height = row.heading.getBoundingClientRect().height;
          closed += height;
          extra = Math.max(extra, row.panel.getBoundingClientRect().height - height);
          row.heading.hidden = hidden;
        });
        form.classList.remove('measuring');
        form.style.height = `${Math.ceil(closed + extra)}px`;
      });
      observer.observe(form);
      card.dispose = () => observer.disconnect();
    }

    function render(frame) {
      const proposal = frame.proposal === true;
      if (proposal && !state.owner) return remove(frame.reqId);
      const mayChoose = !frame.optionsOwnerOnly || state.owner;
      const options = mayChoose && Array.isArray(frame.options) ? frame.options : [];
      const blockedProposal = proposal && !options.some(option => option.role === 'allow');
      const key = JSON.stringify([frame.body, frame.bodyKind, frame.notice, frame.options,
        frame.questions, frame.allowFeedback, frame.allowCancel,
        frame.optionsOwnerOnly, frame.optionInput, proposal, state.owner]);
      const existing = [...requests.children].find(c => c.dataset.reqId === String(frame.reqId));
      if (existing && existing.frameKey === key) return;
      const scrolled = existing && existing.bodyEl ? existing.bodyEl.scrollTop : 0;
      const previousFeedback = existing && existing.feedbackEl;
      const feedbackExpanded = previousFeedback?.parentElement.classList.contains('expanded');
      const feedbackFocused = previousFeedback && document.activeElement === previousFeedback;
      const previousInput = existing && existing.optionInputEl;
      const inputFocused = previousInput && document.activeElement === previousInput;
      const card = el('section', 'request-card');
      card.frameKey = key;
      card.dataset.reqId = String(frame.reqId);
      const head = el('span', 'rhead');
      card.pager = pager(card);
      head.append(el('span', 'rhead-label', proposal ? 'Propose: publish a pull request' : 'Needs your decision'),
        card.pager);
      card.append(head);
      if (typeof frame.notice === 'string' && frame.notice) {
        card.noticeEl = el('div', 'request-body request-notice', frame.notice);
        card.append(card.noticeEl);
      }
      const isAsk = Array.isArray(frame.questions) && frame.questions.length > 0;
      const isDiff = !isAsk && !blockedProposal && frame.bodyKind === 'diff';
      card.classList.add(isAsk ? 'request-ask' : 'request-decision');
      if (proposal) card.classList.add(blockedProposal ? 'request-proposal-blocked' : 'request-proposal');
      if (isDiff) card.classList.add('request-diff');
      if (!blockedProposal && frame.bodyKind === 'diff') {
        card.bodyEl = window.niwaTranscriptRenderer.renderDiff(frame.body || '');
        card.bodyEl.classList.add('request-full-diff');
        card.append(card.bodyEl);
        if (proposal) {
          card.bodyEl.classList.add('request-proposal-disclosure');
          // The host's opening lines name the action and destination, before any PR text.
          card.append(el('div', 'request-body request-notice', (frame.body || '').split('\n', 2).join('\n')));
        } else if (isDiff) {
          // The phone card previews; Review lends the full diff to the sheet.
          const summary = diffSummary(frame.body);
          const preview = el('div', 'request-diff-summary');
          const line = el('div', 'request-diff-file');
          const more = summary.files.length > 1 ? ` and ${summary.files.length - 1} more` : '';
          line.append(el('span', 'request-diff-path', (summary.files[0] || 'Changes') + more),
            el('span', 'request-diff-size', `+${summary.adds} −${summary.dels}`));
          preview.append(line, window.niwaTranscriptRenderer.renderDiff(summary.hunk));
          card.append(preview);
        }
      } else if (frame.bodyKind === 'markdown') {
        card.bodyEl = window.niwaTranscriptRenderer.renderMarkdown(frame.body || '');
        card.bodyEl.classList.add('request-body');
        card.append(card.bodyEl);
      } else if (!blockedProposal && frame.body) {
        card.bodyEl = el('div', 'request-body', typeof frame.body === 'string' ? frame.body : '');
        card.append(card.bodyEl);
      }
      if (isAsk) {
        const row = el('div', 'request-controls request-sheet-open');
        const answer = el('button', 'btn', 'Answer');
        answer.type = 'button';
        answer.addEventListener('click', () => host(card));
        row.append(answer);
        card.append(row);
        questionnaire(card, frame, existing && existing.questionDraft && existing.questionDraft());
      } else {
        const controls = el('div', 'request-controls');
        if (mayChoose && frame.optionInput) {
          const label = el('label', 'request-option-label', frame.optionInput.label);
          const input = el('input', 'request-option-input');
          input.type = 'text';
          input.autocomplete = 'off';
          input.required = true;
          input.value = previousInput ? previousInput.value : frame.optionInput.value;
          card.optionInputEl = input;
          label.append(input);
          controls.append(label);
        }
        const pair = roleAnswers(options);
        const answers = options.map(option => {
          const button = el('button', 'btn', option.label);
          button.type = 'button';
          button.title = `Answer with "${option.label}"`;
          if (pair) {
            button.classList.add(option === pair.primary ? 'request-primary'
              : option === pair.refusal ? 'request-refusal' : 'request-secondary');
          }
          button.addEventListener('click', () => {
            const response = {t: 'ui-response', reqId: frame.reqId, option: option.id};
            if (card.optionInputEl) {
              if (!card.optionInputEl.reportValidity()) return;
              response.value = card.optionInputEl.value;
            }
            send(response);
          });
          // Publication is offered alongside the full disclosure, not its preview.
          if (!proposal || option.role !== 'allow') controls.append(button);
          return button;
        });
        if (isDiff) {
          const review = el('button', 'btn quiet request-review', 'Review…');
          review.type = 'button';
          review.addEventListener('click', () => host(card));
          controls.append(review);
        }
        // More folds what a phone card leaves out: other answers, the rest of
        // the request text and feedback. A diff keeps those in its Review.
        const folded = !isDiff && !blockedProposal && ((pair && options.length > 2) || frame.allowFeedback === true
          || (typeof frame.body === 'string' && (frame.body.split('\n').length > 6 || frame.body.length > 320)));
        if (folded) {
          const more = el('button', 'btn quiet request-more', 'More');
          more.type = 'button';
          const expand = open => {
            card.classList.toggle('request-more-open', open);
            more.setAttribute('aria-expanded', String(open));
            more.textContent = open ? 'Less' : 'More';
          };
          expand(Boolean(existing?.classList.contains('request-more-open')));
          more.addEventListener('click', () => expand(!card.classList.contains('request-more-open')));
          controls.append(more);
        }
        card.append(controls);
        if (frame.allowFeedback === true) {
          const row = el('div', 'request-controls');
          const feedback = el('textarea', 'request-feedback');
          feedback.id = `request-feedback-${frame.reqId}`;
          feedback.rows = 2;
          feedback.autocomplete = 'off';
          feedback.placeholder = 'Feedback…';
          feedback.setAttribute('aria-label', 'Feedback');
          if (previousFeedback) feedback.value = previousFeedback.value;
          card.feedbackEl = feedback;
          const button = el('button', 'btn quiet', 'Send feedback');
          button.type = 'button';
          button.title = 'Answer with a comment instead of choosing an option';
          button.addEventListener('click', async () => {
            if (feedback.value.trim()
                && await send({t: 'ui-response', reqId: frame.reqId, feedback: feedback.value}) !== false) {
              window.niwaComposer.setExpanded(feedback, false);
            }
          });
          row.append(feedback, button);
          window.niwaComposer.bind(feedback, button);
          const disclosure = el('details', 'decision-feedback');
          if (existing && existing.feedbackDisclosure) disclosure.open = existing.feedbackDisclosure.open;
          card.feedbackDisclosure = disclosure;
          disclosure.append(el('summary', '', proposal ? 'Feedback' : 'Suggest a change'), row);
          card.append(disclosure);
        }
        if (isDiff) {
          card.sheetParts = () => ({title: proposal ? 'Review proposal' : 'Review changes',
            body: [card.noticeEl, card.bodyEl, card.feedbackDisclosure],
            // Answers stay pinned in the footer while the diff scrolls.
            foot: answers.map(button => {
              const copy = el('button', button.className, button.textContent);
              copy.type = 'button';
              copy.title = button.title;
              // The refusal and other answers stay quiet beside the primary.
              if (pair && !button.classList.contains('request-primary')) copy.classList.add('quiet');
              copy.addEventListener('click', () => button.click());
              return copy;
            })});
        }
      }
      // A sheet closed since the last update hosts nothing, whether or not
      // its queued close event has run yet.
      if (hosted && !sheet.open) unhost();
      const rehost = hosted && hosted.card === existing;
      if (rehost) unhost();
      if (existing) {
        if (existing.dispose) existing.dispose();
        existing.querySelectorAll('.expanded > textarea').forEach(input => window.niwaComposer.setExpanded(input, false));
        existing.replaceWith(card);
      } else requests.append(card);
      if (rehost) {
        if (card.sheetParts) host(card);
        else sheet.close();
      }
      page();
      if (feedbackExpanded && card.feedbackEl) window.niwaComposer.setExpanded(card.feedbackEl, true);
      if (card.restoreQuestionFocus) card.restoreQuestionFocus();
      if (scrolled && card.bodyEl) card.bodyEl.scrollTop = scrolled;
      if (feedbackFocused && card.feedbackEl) {
        card.feedbackEl.focus({preventScroll: true});
        card.feedbackEl.setSelectionRange(previousFeedback.selectionStart,
          previousFeedback.selectionEnd, previousFeedback.selectionDirection);
      } else if (inputFocused && card.optionInputEl) {
        card.optionInputEl.focus({preventScroll: true});
        card.optionInputEl.setSelectionRange(previousInput.selectionStart,
          previousInput.selectionEnd, previousInput.selectionDirection);
      }
    }

    function clear() {
      [...requests.children].forEach(card => remove(card.dataset.reqId));
    }
    return {render, remove, clear};
  }
  window.niwaRequestView = {create};
})();
