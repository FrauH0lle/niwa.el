'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

class Element {
  constructor(tag) {
    this.tagName = tag;
    this.dataset = {};
    this.open = false;
    this.children = [];
    this.listeners = {};
    this.attributes = {};
    this.className = '';
    this.textContent = '';
    this.value = '';
    this.hidden = false;
    this.scrollHeight = 100;
    this.scrollTop = 0;
    this.clientHeight = 100;
  }
  append(...children) {
    children.forEach(child => {
      if (child && typeof child !== 'string') child.parent = this;
    });
    this.children.push(...children);
  }
  replaceChildren(...children) {
    this.children = [];
    this.append(...children);
  }
  setAttribute(name, value) { this.attributes[name] = value; }
  removeAttribute(name) { delete this.attributes[name]; }
  remove() {
    if (this.parent) this.parent.children = this.parent.children.filter(child => child !== this);
  }
  addEventListener(type, callback) {
    (this.listeners[type] ||= []).push(callback);
  }
  dispatch(type, event = {}) {
    if (type === 'click') {
      event.button ??= 0;
      event.defaultPrevented ??= false;
      event.preventDefault ??= function () { this.defaultPrevented = true; };
    }
    (this.listeners[type] || []).forEach(callback => callback(event));
  }
  click() { this.clicked = true; }
  focus() { this.focused = true; }
  showPopover() {
    this.dispatch('beforetoggle', {newState: 'open'});
    this.popoverOpen = true;
  }
  hidePopover() {
    this.dispatch('beforetoggle', {newState: 'closed'});
    this.popoverOpen = false;
  }
  // <dialog> is the whole modal, so the stub carries its three moving
  // parts: open state, a return value, and the close event.
  showModal() { this.open = true; }
  close(value) {
    this.open = false;
    if (value !== undefined) this.returnValue = value;
    this.dispatch('close');
  }
}

function element(document, tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (typeof text === 'string') node.textContent = text;
  return node;
}

function textOf(node) {
  if (typeof node === 'string') return node;
  return (node.textContent || '') + node.children.map(textOf).join('');
}

function load(path, context) {
  if (path.endsWith('/renderer.js')) {
    require('./collaboration-markdown-support').installMarkdown(context, Element);
  }
  vm.runInNewContext(fs.readFileSync(path, 'utf8'), context);
}

function loadFrame(frame, posted = []) {
  assert.equal(frame.src, '/artifact-frame.html');
  frame.contentWindow = {postMessage: data => posted.push(data)};
  const start = posted.length;
  frame.dispatch('load');
  assert.equal(posted[start].t, 'artifact-html');
  return posted[start].html;
}

module.exports = {Element, element, load, loadFrame, textOf};
