// SPDX-License-Identifier: GPL-3.0-or-later
// Runs in WKContentWorld.defaultClient. The page never sees the query or owns the result.
(() => {
  const highlightName = 'texttank-preview-find';
  const ownerSelector = 'p,li,pre,th,td,h1,h2,h3,h4,h5,h6,blockquote';
  const excludeSelector = '.section-disclosure,.markdown-editor,.task-text[hidden],script,style,template,input,textarea';
  const limits = { query: 256, units: 2 * 1024 * 1024, nodes: 250000, matches: 1000, partsPerRun: 65536 };
  const chunkSize = 4096;
  let generation = 0;
  let matches = [];

  function pageIsCurrent(path) {
    return location.pathname === path && document.body?.classList.contains('markdown');
  }

  function clear(token, path) {
    if (!pageIsCurrent(path) || !Number.isSafeInteger(token) || token < generation) return false;
    generation = token;
    matches = [];
    CSS.highlights.delete(highlightName);
    return true;
  }

  function newRun() {
    return { parts: [], spans: [], length: 0, pending: null, partial: false };
  }

  // Each span describes a contiguous 1:1 interval or one normalized space. Adjacent 1:1
  // spans merge, so ordinary text and its spaces need only one mapping per text node.
  function append(run, text, from, to) {
    if (!text.length) return;
    if (run.parts.length >= limits.partsPerRun) {
      run.partial = true;
      return;
    }
    const start = run.length;
    run.parts.push(text);
    run.length += text.length;
    const direct = from.node === to.node && from.offset >= 0 && to.offset - from.offset === text.length;
    const tail = run.spans[run.spans.length - 1];
    if (direct && tail?.direct && tail.to.node === from.node && tail.to.offset === from.offset) {
      tail.end = run.length;
      tail.to = to;
    } else {
      run.spans.push({ start, end: run.length, from, to, direct });
    }
  }

  function space(run, from, to) {
    if (!run.length) return;
    if (run.pending) run.pending.to = to;
    else run.pending = { from, to };
  }

  function text(run, node, start, end, preformatted) {
    const raw = node.data.slice(start, end);
    if (preformatted) {
      append(run, raw, { node, offset: start }, { node, offset: end });
      return;
    }

    function visible(left, right) {
      if (left === right) return;
      if (run.pending) {
        append(run, ' ', run.pending.from, run.pending.to);
        run.pending = null;
      }
      append(run, raw.slice(left, right), { node, offset: start + left }, { node, offset: start + right });
    }

    let kept = 0;
    for (const hit of raw.matchAll(/[ \t\n\r\f]+/g)) {
      const left = hit.index, right = left + hit[0].length;
      if (hit[0] === ' ' && left > 0 && right < raw.length) continue;
      visible(kept, left);
      space(run, { node, offset: start + left }, { node, offset: start + right });
      kept = right;
    }
    visible(kept, raw.length);
  }

  function nextInBlock(node, root, descend) {
    if (descend && node.firstChild) return node.firstChild;
    while (node !== root) {
      if (node.nextSibling) return node.nextSibling;
      node = node.parentNode;
    }
    return null;
  }

  function endpoint(spans, offset, isEnd) {
    const unit = isEnd ? offset - 1 : offset;
    let low = 0, high = spans.length - 1;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (unit < spans[middle].end) high = middle;
      else low = middle + 1;
    }
    const span = spans[low];
    if (!span.direct) return isEnd ? span.to : span.from;
    return { node: span.from.node, offset: span.from.offset + offset - span.start };
  }

  async function start(token, path, query) {
    const reply = (state, count = 0) => ({ state, count, generation: token });
    if (token <= generation || !clear(token, path)) return reply('stale');
    if (typeof query !== 'string' || query.length > limits.query) return reply('queryLimit');
    if (!query.length) return reply('empty');
    if (!globalThis.textTankSections || !globalThis.textTankPreviewSync?.withoutFollowing) {
      return reply('unavailable');
    }

    const current = () => token === generation && pageIsCurrent(path);
    const proseQuery = query.replace(/[ \t\n\r\f]+/g, ' ');
    let units = 0, visited = 0, work = 0;
    let run = newRun(), owner = null, block = 0;
    const found = [];

    function cooperate(cost) {
      work += cost;
      if (work < chunkSize) return null;
      work = 0;
      return new Promise(resolve => {
        const channel = new MessageChannel();
        channel.port1.onmessage = () => {
          channel.port1.close();
          channel.port2.close();
          resolve();
        };
        channel.port2.postMessage(0);
      });
    }

    async function finishRun() {
      if (!run.length) return 'complete';
      const value = run.parts.join('');
      const needle = owner?.tagName === 'PRE' ? query : proseQuery;
      const edge = needle.length - 1;
      let cursor = 0;
      while (cursor < value.length) {
        const end = Math.min(value.length, cursor + chunkSize);
        const windowText = value.slice(cursor, end + edge);
        let offset = windowText.indexOf(needle), next = end;
        while (offset >= 0 && cursor + offset < end) {
          if (found.length >= limits.matches) return 'partial';
          const left = cursor + offset;
          found.push({
            start: endpoint(run.spans, left, false),
            end: endpoint(run.spans, left + needle.length, true),
            block
          });
          offset += needle.length;
          next = Math.max(next, cursor + offset);
          offset = windowText.indexOf(needle, offset);
        }
        cursor = next;
        const pause = cooperate(windowText.length);
        if (pause) await pause;
        if (!current()) return 'stale';
      }
      const partial = run.partial;
      run = newRun();
      return partial ? 'partial' : 'complete';
    }

    async function scan() {
      // Keep Markdown navigation's indices. Walk individual nodes and skip app-added editor
      // subtrees while charging even a block with no text against the budget.
      for (let top = document.body.firstElementChild; top; top = top.nextElementSibling, ++block) {
        if (++visited > limits.nodes) return 'partial';
        const pause = cooperate(32);
        if (pause) await pause;
        if (!current()) return 'stale';
        if (top.matches(excludeSelector)) continue;
        owner = top;
        for (let node = top.firstChild; node;) {
          if (++visited > limits.nodes) return (await finishRun()) === 'stale' ? 'stale' : 'partial';
          const pause = cooperate(32);
          if (pause) await pause;
          if (!current()) return 'stale';

          const candidate = node;
          const excluded = candidate.nodeType === Node.ELEMENT_NODE && candidate.matches(excludeSelector);
          node = nextInBlock(candidate, top, !excluded);
          if (excluded) continue;
          const isText = candidate.nodeType === Node.TEXT_NODE;
          if (!isText && candidate.tagName !== 'BR') continue;
          if (isText && !candidate.length) continue;
          const element = isText ? candidate.parentElement : candidate;
          const nextOwner = element.closest(ownerSelector) || top;
          if (owner !== nextOwner) {
            const state = await finishRun();
            if (state !== 'complete') return state;
            owner = nextOwner;
          }
          if (!isText) {
            space(run, { node: candidate, offset: -1 }, { node: candidate, offset: -2 });
            continue;
          }

          const preformatted = owner.tagName === 'PRE';
          const available = Math.min(candidate.length, limits.units - units);
          for (let start = 0; start < available; start += chunkSize) {
            const end = Math.min(available, start + chunkSize);
            text(run, candidate, start, end, preformatted);
            if (run.partial) return finishRun();
            units += end - start;
            const pause = cooperate(end - start);
            if (pause) await pause;
            if (!current()) return 'stale';
          }
          if (available < candidate.length) return (await finishRun()) === 'stale' ? 'stale' : 'partial';
        }
        const state = await finishRun();
        if (state !== 'complete') return state;
      }
      return 'complete';
    }

    const state = await scan();
    if (!current() || state === 'stale') return reply('stale');
    matches = found;
    return reply(state, matches.length);
  }

  function putEndpoint(range, point, isEnd) {
    if (point.offset >= 0) {
      if (isEnd) range.setEnd(point.node, point.offset);
      else range.setStart(point.node, point.offset);
    } else if (isEnd) {
      range.setEndAfter(point.node);
    } else {
      range.setStartBefore(point.node);
    }
  }

  function delta(start, end, low, high) {
    if (start < low) return start - low;
    if (end > high) return end - high;
    return 0;
  }

  function scrollToRange(range, hit) {
    const near = hit.start.node.parentElement?.closest('pre,table');
    let rect = range.getClientRects()[0];
    if (!rect) return;
    if (near && near.clientWidth < near.scrollWidth) {
      const edge = near.getBoundingClientRect().left + near.clientLeft;
      near.scrollBy({ left: delta(rect.left, rect.right, edge, edge + near.clientWidth), behavior: 'instant' });
      rect = range.getClientRects()[0];
    }
    if (rect) window.scrollBy({ top: delta(rect.top, rect.bottom, 0, window.innerHeight), behavior: 'instant' });
  }

  function reveal(token, path, index) {
    if (token !== generation || !pageIsCurrent(path) || !Number.isInteger(index)) return false;
    const hit = matches[index];
    if (!hit || !hit.start.node.isConnected || !hit.end.node.isConnected) return false;
    globalThis.textTankPreviewSync.withoutFollowing(() => {
      globalThis.textTankSections.reveal(hit.block);
      const range = document.createRange();
      putEndpoint(range, hit.start, false);
      putEndpoint(range, hit.end, true);
      // Remove the old registry entry so WebKit invalidates its painted range.
      CSS.highlights.delete(highlightName);
      CSS.highlights.set(highlightName, new Highlight(range));
      scrollToRange(range, hit);
    });
    return true;
  }

  globalThis.textTankMarkdownFind = { start, clear, reveal };
})();
