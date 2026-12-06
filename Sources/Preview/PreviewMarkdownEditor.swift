// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import WebKit

/// The browser identifies a rendered control. Only the native Markdown parse supplies an edit range.
@MainActor final class PreviewMarkdownEditor: NSObject, WKScriptMessageHandlerWithReply {
    weak var presenter: PreviewWebPresenter?
    private weak var sourceEditor: TTEditor?
    private var pending: (key: String, page: URL, revision: UInt, cell: MarkdownTableSource.Cell)?
    static let name = "textTankMarkdownEdit"

    // Checkbox edits preserve all byte offsets. Accept consecutive clicks on one rendering
    // until another edit, editor or page invalidates its coordinates.
    private weak var taskEditor: TTEditor?
    private var taskRevision: UInt?
    private var taskURL: URL?
    private var flipped = Set<Int>()

    func canToggle(page: PreviewPage, url: URL, editor: TTEditor) -> Bool {
        !editor.readOnly
            && (page.sourceRevision == editor.revision
                || (taskEditor === editor && taskURL == url && taskRevision == editor.revision))
    }

    private func toggle(_ index: Int, checked: Bool, page: PreviewPage, url: URL, editor: TTEditor) -> Bool {
        guard canToggle(page: page, url: url, editor: editor),
            let markers = page.scrollMap?.taskMarkers, markers.indices.contains(index),
            let source = page.selectionSource, (try? editor.requireWritable()) != nil
        else { return false }
        let byte = markers[index]
        guard source.indices.contains(byte), [32, 88, 120].contains(source[byte]) else { return false }
        let current = (source[byte] != 32) != flipped.contains(index)
        guard checked != current else { return true }
        let edit = TTTextEdit(range: TTByteRange(location: byte, length: 1), text: checked ? "x" : " ")
        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor, reason: "Changing a task in Preview is not recorded in macros yet.")
        let prior = editor.exchangeNextUndoName(checked ? "Check Task" : "Uncheck Task")
        let changed = editor.applyEdits([edit], expectedRevision: editor.revision, expectedLength: source.count)
        _ = editor.exchangeNextUndoName(prior)
        finish?(changed)
        if changed {
            taskEditor = editor
            taskURL = url
            taskRevision = editor.revision
            if checked == (source[byte] != 32) { flipped.remove(index) } else { flipped.insert(index) }
        }
        return changed
    }

    private var opening: UUID?
    func invalidate() {
        pending = nil
        opening = nil
        taskRevision = nil
        taskURL = nil
        flipped.removeAll()
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let args = message.body as? [String: Any], message.frameInfo.isMainFrame,
            let url = message.frameInfo.request.url, let presenter,
            let page = presenter.editablePage(at: url), let revision = page.sourceRevision,
            let source = page.selectionSource, let editor = presenter.sourceEditorForEdits?(),
            !editor.readOnly
        else {
            replyHandler(nil, "This preview is unavailable for editing.")
            return
        }

        if let index = args["task"] as? Int, let checked = args["checked"] as? Bool {
            replyHandler(toggle(index, checked: checked, page: page, url: url, editor: editor), nil)
            return
        }
        guard editor.revision == revision else {
            replyHandler(nil, "The table has changed.")
            return
        }
        if let key = args["key"] as? String, let capture = pending, capture.key == key {
            if args["cancel"] as? Bool == true {
                pending = nil
                replyHandler(true, nil)
                return
            }
            guard capture.page == url, sourceEditor === editor, capture.revision == revision,
                let draft = args["value"] as? String, draft.utf8.count <= PreviewLimits.standard.maxSourceBytes,
                (try? editor.requireWritable()) != nil
            else {
                replyHandler(nil, "The cell could not be updated.")
                return
            }
            let cell = capture.cell
            if cell.text.utf8.elementsEqual(draft.utf8) {
                pending = nil
                replyHandler(true, nil)
                return
            }
            Task { @MainActor [weak self] in
                let replacement = await Task.detached(priority: .userInitiated) { cell.replacement(for: draft) }.value
                guard let self, self.pending?.key == key, presenter.editablePage(at: url) != nil,
                    presenter.sourceEditorForEdits?() === editor, editor.revision == revision, !editor.readOnly,
                    let replacement
                else {
                    replyHandler(nil, "The cell could not be updated.")
                    return
                }
                self.pending = nil
                let edit = TTTextEdit(
                    range: TTByteRange(location: cell.range.lowerBound, length: cell.range.count), text: replacement)
                let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                    in: editor, reason: "Editing a Preview table cell is not recorded in macros yet.")
                let prior = editor.exchangeNextUndoName("Edit Table Cell")
                let changed = editor.applyEdits([edit], expectedRevision: revision, expectedLength: source.count)
                _ = editor.exchangeNextUndoName(prior)
                finish?(changed)
                replyHandler(changed, changed ? nil : "The table changed before the edit could be applied.")
            }
            return
        }

        guard let index = args["table"] as? Int, let row = args["row"] as? Int,
            let column = args["column"] as? Int, let header = args["header"] as? Bool,
            let tables = page.scrollMap?.editableTables, tables.indices.contains(index)
        else {
            replyHandler(nil, "Unknown table cell.")
            return
        }
        let ticket = UUID()
        opening = ticket
        let table = tables[index]
        Task { @MainActor [weak self] in
            let cell = await Task.detached(priority: .userInitiated) {
                table.cell(in: source, header: header, row: row, column: column)
            }.value
            guard let self, self.opening == ticket, let cell, presenter.editablePage(at: url) != nil,
                presenter.sourceEditorForEdits?() === editor,
                !editor.readOnly, editor.revision == revision
            else {
                replyHandler(nil, "The table has changed.")
                return
            }
            let key = UUID().uuidString
            self.sourceEditor = editor
            self.pending = (key, url, revision, cell)
            replyHandler(["key": key, "text": cell.text], nil)
        }
    }

    /// Installed only in the isolated application world. The native presenter activates it
    /// only after a real Markdown page loads. Static HTML never gets these controls.
    static let script = """
        globalThis.textTankTasks = (() => {
          let boxes;
          function configure(count, enabled, focus) {
            if (!boxes) {
              boxes = Array.from(document.querySelectorAll('li > input[type=checkbox], li > p > input[type=checkbox]'));
              if (boxes.length !== count) { boxes = []; return; }
              boxes.forEach((box, index) => {
                let label = '';
                for (let n = box.nextSibling; n && label.length < 256; n = n.nextSibling) {
                  if (n.nodeType === 1 && /^(UL|OL|P|BLOCKQUOTE|PRE|TABLE)$/.test(n.tagName)) break;
                  label += n.textContent.slice(0, 256 - label.length);
                }
                box.setAttribute('aria-label', label.trim() || 'Task ' + (index + 1));
                let serial = 0;
                box.addEventListener('click', async event => {
                  if (!event.isTrusted) { event.preventDefault(); return; }
                  const draft = document.querySelector('.table-cell-editor input');
                  if (draft) {
                    event.preventDefault();
                    draft.focus();
                    draft.setCustomValidity('Apply or cancel the current cell edit first.');
                    draft.reportValidity();
                    return;
                  }
                  const desired = box.checked, request = ++serial;
                  let applied = false;
                  try { applied = await window.webkit.messageHandlers.textTankMarkdownEdit.postMessage({task:index, checked:desired}); }
                  catch { /* The page was closed or replaced. */ }
                  if (!applied && request === serial) box.checked = !desired;
                });
              });
            }
            for (const box of boxes) box.disabled = !enabled;
            if (enabled && boxes[focus]) boxes[focus].focus({preventScroll:true});
          }
          return {configure, focusIndex: () => boxes?.indexOf(document.activeElement) ?? -1};
        })();
        globalThis.textTankEditTables = function () {
          const tables = Array.from(document.querySelectorAll('table'));
          let active = null, opening = 0;
          const send = args => window.webkit.messageHandlers.textTankMarkdownEdit.postMessage(args);
          function focusCell(cell) {
            const table = cell.closest('table');
            const previous = table.querySelector('[tabindex="0"]');
            if (previous) previous.tabIndex = -1;
            cell.tabIndex = 0;
            cell.focus({preventScroll:true});
          }
          for (const table of tables) {
            const first = table.rows[0]?.cells[0];
            if (first) first.tabIndex = 0;
          }
          async function open(cell) {
            if (!cell) return;
            if (active) {
              const field = active.querySelector('input');
              field.focus();
              field.setCustomValidity('Apply or cancel the current cell edit first.');
              field.reportValidity();
              return;
            }
            const ticket = ++opening, row = cell.parentElement, table = cell.closest('table');
            let response;
            try {
              response = await send({table:tables.indexOf(table), row:row.sectionRowIndex,
                                     column:cell.cellIndex, header:cell.tagName === 'TH'});
            } catch { return; }
            if (ticket !== opening || !cell.isConnected || active) return;
            const field = document.createElement('input'), box = document.createElement('span');
            const apply = document.createElement('button'), cancel = document.createElement('button');
            box.className = 'table-cell-editor';
            field.type = 'text';
            field.value = response.text;
            field.setAttribute('aria-label', 'Edit Markdown table cell');
            field.title = 'Return to apply, Escape to cancel';
            apply.type = 'button';
            apply.textContent = '✓';
            apply.setAttribute('aria-label','Apply cell edit');
            apply.title = 'Apply cell edit';
            cancel.type = 'button';
            cancel.textContent = '×';
            cancel.setAttribute('aria-label','Cancel cell edit');
            cancel.title = 'Cancel cell edit';
            box.append(field, apply, cancel);
            cell.append(box);
            active = box;
            field.focus();
            field.select();
            function close(restoreFocus, applied = false) {
              if (active !== box) return;
              active = null;
              if (!applied) send({key:response.key,cancel:true}).catch(() => {});
              box.remove();
              if (restoreFocus) focusCell(cell);
            }
            async function commit() {
              if (active !== box || field.readOnly) return;
              field.readOnly = true;
              try {
                await send({key:response.key, value:field.value});
                close(true, true);
              } catch {
                field.readOnly = false;
                field.setCustomValidity('The table changed or this edit could not be applied.');
                field.reportValidity();
              }
            }
            box.addEventListener('pointerdown', e => { if (e.target.tagName === 'BUTTON') e.preventDefault(); });
            field.addEventListener('input', () => field.setCustomValidity(''));
            apply.addEventListener('click', commit);
            cancel.addEventListener('click', () => close(true));
            box.addEventListener('keydown', e => {
              if (e.isComposing) return;
              if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); close(true); }
              if (e.key === 'Enter' && e.target === field) { e.preventDefault(); e.stopPropagation(); commit(); }
            });
            box.addEventListener('focusout', e => {
              if (!box.contains(e.relatedTarget) && !field.readOnly && field.value === response.text) close(false);
            });
          }
          document.addEventListener('pointerdown', () => { opening++; }, true);
          document.addEventListener('click', e => {
            if (!e.isTrusted || e.button !== 0 || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey ||
                e.target.closest('a,button,input,.table-cell-editor') || !getSelection().isCollapsed) return;
            const cell = e.target.closest('td,th');
            if (cell) { focusCell(cell); open(cell); }
          });
          document.addEventListener('keydown', e => {
            if (!e.isTrusted || active || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
            const cell = e.target.closest('td,th');
            if (!cell || cell !== e.target) return;
            if (e.key === 'Enter') { e.preventDefault(); open(cell); return; }
            const rows = cell.closest('table').rows;
            const row = cell.parentElement.rowIndex, col = cell.cellIndex;
            const delta = {ArrowRight:[0,1],ArrowLeft:[0,-1],ArrowDown:[1,0],ArrowUp:[-1,0]}[e.key];
            if (delta && rows[row+delta[0]]?.cells[col+delta[1]]) {
              e.preventDefault(); focusCell(rows[row+delta[0]].cells[col+delta[1]]);
            }
          });
        };
        """
}
