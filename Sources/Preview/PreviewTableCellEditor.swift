// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import WebKit

/// The browser supplies table coordinates. Only the native Markdown parse supplies an edit range.
@MainActor final class PreviewTableCellEditor: NSObject, WKScriptMessageHandlerWithReply {
    weak var presenter: PreviewWebPresenter?
    private weak var sourceEditor: TTEditor?
    private var pending: (key: String, page: URL, revision: UInt, cell: MarkdownTableSource.Cell)?
    static let name = "textTankTableCell"

    private var opening: UUID?
    func invalidate() {
        pending = nil
        opening = nil
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let args = message.body as? [String: Any], message.frameInfo.isMainFrame,
            let url = message.frameInfo.request.url, let presenter,
            let page = presenter.tablePage(at: url), let revision = page.sourceRevision,
            let source = page.selectionSource, let editor = presenter.tableEditor?(),
            editor.revision == revision, !editor.readOnly
        else {
            replyHandler(nil, "This table is unavailable for editing.")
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
                guard let self, self.pending?.key == key, presenter.tablePage(at: url) != nil,
                    presenter.tableEditor?() === editor, editor.revision == revision, !editor.readOnly,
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
            guard let self, self.opening == ticket, let cell, presenter.tablePage(at: url) != nil,
                presenter.tableEditor?() === editor,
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
        globalThis.textTankEditTables = function () {
          const tables = Array.from(document.querySelectorAll('table'));
          let active = null, opening = 0;
          const send = args => window.webkit.messageHandlers.textTankTableCell.postMessage(args);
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
            if (e.key === 'Enter' || e.key === 'F2') { e.preventDefault(); open(cell); return; }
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
