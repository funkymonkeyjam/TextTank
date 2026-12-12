// SPDX-License-Identifier: GPL-3.0-or-later
(() => {
  const maxBytes = 256 * 1024, maxVisits = 16384, maxDepth = 64;
  const supported = new Set('P H1 H2 H3 H4 H5 H6 STRONG B EM I DEL S PRE CODE BLOCKQUOTE OL UL LI TABLE THEAD TBODY TFOOT TR TH TD BR HR A'.split(' '));
  const voidTags = new Set(['BR', 'HR']);
  const blockSelector = 'p,h1,h2,h3,h4,h5,h6,pre,blockquote,li,table';
  const excluded = '[hidden],.section-disclosure,.markdown-editor,button,input,textarea,select,img,svg,style,script,template,iframe,object';
  const encode = new TextEncoder();
  const bytes = text => encode.encode(text).length;
  const isText = node => node.nodeType === Node.TEXT_NODE;
  const elementOf = node => isText(node) ? node.parentElement : node;

  function portable(raw) {
    if (!raw || raw.length > 2047 || !/^https?:\/\/[^/?#]+/i.test(raw)
      || /[\\\s\u0000-\u001f\u007f]/u.test(raw) || /%(?![a-f\d]{2})/i.test(raw)) return null;
    const authority = raw.slice(raw.indexOf('://') + 3).split(/[/?#]/, 1)[0];
    if (authority.includes('@')) return null;
    try {
      const url = new URL(raw);
      return url.hostname && !url.username && !url.password ? raw : null;
    } catch {
      return null;
    }
  }

  function halves(code, start) {
    return start > 0 && start < code.length
      && /[\ud800-\udbff]/.test(code[start - 1]) && /[\udc00-\udfff]/.test(code[start]);
  }

  function formattedCopy(path, ticket) {
    if (location.pathname !== path || !document.body?.classList.contains('markdown')) return {state: 'stale'};
    if (!globalThis.textTankFormattedSelectionMatches(ticket)) return {state: 'stale'};
    const selected = getSelection();
    if (!selected || selected.rangeCount !== 1 || selected.isCollapsed) return {state: 'empty'};
    const range = selected.getRangeAt(0);
    const {startContainer, startOffset, endContainer, endOffset} = range;
    if (!document.body.contains(startContainer) || !document.body.contains(endContainer)) return {state: 'stale'};
    if ((isText(startContainer) && halves(startContainer.data, startOffset))
      || (isText(endContainer) && halves(endContainer.data, endOffset))) return {state: 'invalidBoundary'};

    // Extend the root to structural context while still clipping every descendant to the Range.
    let root = elementOf(range.commonAncestorContainer);
    let boundary = root.closest(blockSelector);
    if (boundary) root = boundary;
    // Preserve selected list context even in a loose item's paragraph or a nested item.
    let list = root.closest('li')?.parentElement;
    while (list?.matches('ol,ul')) {
      root = list;
      list = list.parentElement?.closest('li')?.parentElement;
    }
    const startCell = elementOf(startContainer).closest('th,td');
    const endCell = elementOf(endContainer).closest('th,td');
    if (startCell && startCell === endCell) root = startCell;
    else root = root.closest('table') || root;
    if (root.closest(excluded)) return {state: 'empty'};

    const staged = document.implementation.createHTMLDocument('');
    const output = staged.createDocumentFragment();
    const limit = Symbol();
    let visits = 0, rawBytes = 0, projectedBytes = 32;
    function visit() {
      if (++visits > maxVisits) throw limit;
    }
    function charge(size) {
      projectedBytes += size;
      if (projectedBytes > maxBytes) throw limit;
    }

    function edgeChild(parent, node, offset, starting) {
      if (node === parent) return parent.childNodes[starting ? offset : offset - 1] || null;
      if (!parent.contains(node)) return starting ? parent.firstChild : parent.lastChild;
      while (node.parentNode !== parent) {
        visit();
        node = node.parentNode;
      }
      return node;
    }
    function copyChildren(from, into, depth) {
      let firstSelectedItem = null;
      const last = edgeChild(from, endContainer, endOffset, false);
      if (!last) return null;
      for (let child = edgeChild(from, startContainer, startOffset, true); child; child = child.nextSibling) {
        if (copy(child, into, depth) && child.nodeName === 'LI' && !firstSelectedItem) firstSelectedItem = child;
        if (child === last) break;
      }
      return firstSelectedItem;
    }
    function listStart(list, first) {
      let value = list.start;
      for (let item = list.firstElementChild; item; item = item.nextElementSibling) {
        visit();
        if (item.nodeName !== 'LI') continue;
        if (item.hasAttribute('value')) value = item.value;
        if (item === first) return value;
        value += 1;
      }
      return value;
    }
    function copy(node, into, depth, transparent = false) {
      visit();
      if (depth > maxDepth) throw limit;
      if (!range.intersectsNode(node)) return false;
      if (isText(node)) {
        const start = node === startContainer ? startOffset : 0;
        const end = node === endContainer ? endOffset : node.length;
        if (end <= start) return false;
        if (end - start > maxBytes - rawBytes) throw limit;
        const text = node.data.slice(start, end);
        if (text.includes('\0')) throw limit;
        rawBytes += bytes(text);
        if (rawBytes > maxBytes) throw limit;
        charge(bytes(text) + 4 * (text.match(/[&<>\u00a0]/gu)?.length || 0));
        into.append(staged.createTextNode(text));
        return true;
      }
      if (node.nodeType !== Node.ELEMENT_NODE || node.matches(excluded)) return false;
      const tag = node.tagName;
      const href = tag === 'A' ? portable(node.getAttribute('href')) : null;
      const useTag = !transparent && supported.has(tag) && (tag !== 'A' || href);
      if (!useTag) {
        const before = into.childNodes.length;
        copyChildren(node, into, depth + 1);
        return before < into.childNodes.length;
      }

      const element = staged.createElement(tag.toLowerCase());
      if (voidTags.has(tag)) {
        charge(tag.length + 3);
        into.append(element);
        return true;
      }
      const firstItem = copyChildren(node, element, depth + 1);
      const emptySelectedCell = (tag === 'TD' || tag === 'TH') && node !== startContainer && node !== endContainer;
      if (!element.hasChildNodes() && !emptySelectedCell) return false;
      charge(tag.length * 2 + 5);
      if (href) {
        charge(8 + bytes(href) + 5 * (href.match(/["&<>]/gu)?.length || 0));
        element.setAttribute('href', href);
      }
      if (tag === 'OL' && firstItem) {
        const value = listStart(node, firstItem);
        if (value !== 1) {
          charge(16 + String(value).length);
          element.start = value;
        }
      }
      if (tag === 'LI' && node.hasAttribute('value')) {
        charge(16 + String(node.value).length);
        element.value = node.value;
      }
      into.append(element);
      return true;
    }

    try {
      const transparent = root === document.body || root === startCell;
      copy(root, output, 0, transparent);
      staged.body.append(output);
    } catch (error) {
      if (error === limit) return {state: 'limit'};
      throw error;
    }

    const chunks = [];
    let lineStart = true, plainBytes = 0;
    const put = (text, boundary = false) => {
      if (!text) return;
      plainBytes += bytes(text);
      if (plainBytes > maxBytes) throw limit;
      chunks.push({text, boundary});
      lineStart = text.endsWith('\n');
    };
    const line = () => {
      if (!lineStart) put('\n', true);
    };
    function plain(node, depth = 0, pre = false) {
      if (isText(node)) {
        const value = node.data;
        if (/^\s*$/u.test(value) && /^(BODY|OL|UL|TABLE|THEAD|TBODY|TR)$/.test(node.parentElement.tagName)) return;
        if (pre) {
          put(value);
        } else {
          const next = node.nextSibling;
          const normalized = value.replace(/[ \t\n\r\f]+/g, ' ');
          // A renderer newline before a selected block collapses at the visible line boundary.
          const beforeBlock = next?.nodeType === Node.ELEMENT_NODE && next.matches(blockSelector + ',ol,ul,hr');
          put(beforeBlock ? normalized.replace(/ $/, '') : normalized);
        }
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      switch (node.tagName) {
        case 'BR':
          put('\n');
          return;
        case 'OL':
        case 'UL': {
          line();
          let value = node.start || 0;
          for (const item of node.children) {
            if (item.tagName !== 'LI') continue;
            if (item.hasAttribute('value')) value = item.value;
            put('  '.repeat(depth) + (node.tagName === 'OL' ? String(value++) + '. ' : '• '));
            let paragraph = false;
            for (const child of item.childNodes) {
              if (child.nodeName === 'P') {
                if (paragraph) {
                  line();
                  put('  '.repeat(depth + 1));
                }
                for (const nested of child.childNodes) plain(nested, depth + 1);
                paragraph = true;
              } else if (!isText(child) || child.data.trim()) {
                plain(child, depth + 1);
              }
            }
            line();
          }
          return;
        }
        case 'TABLE':
          line();
          for (const row of node.rows) {
            for (let i = 0; i < row.cells.length; ++i) {
              if (i > 0) put('\t');
              for (const child of row.cells[i].childNodes) plain(child, depth);
            }
            line();
          }
          return;
        default:
          for (const child of node.childNodes) plain(child, depth, pre || node.tagName === 'PRE');
          if (node.matches('p,h1,h2,h3,h4,h5,h6,blockquote,pre,hr')) line();
      }
    }
    try {
      plain(staged.body);
    } catch (error) {
      if (error === limit) return {state: 'limit'};
      throw error;
    }
    if (chunks[chunks.length - 1]?.boundary) chunks.pop();
    const text = chunks.map(chunk => chunk.text).join('');
    if (!text.trim().length) return {state: 'empty'};
    const html = '<!doctype html><meta charset="utf-8"><body>' + staged.body.innerHTML + '</body>';
    // The external UTF-16 flavor includes a byte-order mark.
    if (text.length * 2 + 2 > maxBytes || bytes(html) > maxBytes) return {state: 'limit'};
    return {state: 'complete', html, text};
  }
  globalThis.textTankFormattedCopy = formattedCopy;
})();
