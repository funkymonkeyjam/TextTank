// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import WebKit

/// The browser identifies a rendered control. Only the native Markdown parse supplies an edit range.
@MainActor final class PreviewMarkdownEditor: NSObject, WKScriptMessageHandlerWithReply, NSMenuItemValidation {
    weak var presenter: PreviewWebPresenter?
    private weak var sourceEditor: TTEditor?
    private enum Target: Sendable {
        case cell(MarkdownTableSource.Cell)
        case task(MarkdownTaskSource.Label)

        var text: String {
            switch self {
            case .cell(let cell): cell.text
            case .task(let label): label.text
            }
        }

        var range: Range<Int> {
            switch self {
            case .cell(let cell): cell.range
            case .task(let label): label.range
            }
        }

        var undoName: String {
            switch self {
            case .cell: "Edit Table Cell"
            case .task: "Edit Task Text"
            }
        }

        func replacement(for draft: String) -> String? {
            switch self {
            case .cell(let cell): cell.replacement(for: draft)
            case .task(let label): label.replacement(for: draft)
            }
        }
    }
    private var pending: (key: String, page: URL, revision: UInt, target: Target)?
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
            let tasks = page.scrollMap?.tasks, tasks.indices.contains(index),
            let source = page.selectionSource, (try? editor.requireWritable()) != nil
        else { return false }
        let byte = tasks[index].marker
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

    private struct TableHit {
        weak var editor: TTEditor?
        let url: URL
        let revision: UInt
        let index: Int
        let header: Bool
        let row: Int
        let column: Int
    }

    private struct TableCommand {
        let hit: TableHit
        let action: MarkdownTableSource.Action
    }

    private var menuHit: TableHit?

    private func tableContext(_ hit: TableHit, requiresWrite: Bool = true) -> (
        TTEditor, PreviewPage, MarkdownTableSource, Int
    )? {
        guard pending == nil, let editor = hit.editor, !requiresWrite || !editor.readOnly,
            editor.revision == hit.revision,
            presenter?.sourceEditorForEdits?() === editor, let page = presenter?.editablePage(at: hit.url),
            page.sourceRevision == hit.revision, let map = page.scrollMap,
            map.editableTables.indices.contains(hit.index)
        else { return nil }
        return (editor, page, map.editableTables[hit.index], map.tableCellCount)
    }

    func addTableCommands(to menu: NSMenu) {
        guard let hit = menuHit else { return }
        menuHit = nil
        addTableCommands(to: menu, hit: hit)
    }

    private func addTableCommands(to menu: NSMenu, hit: TableHit) {
        guard let (editor, _, table, total) = tableContext(hit, requiresWrite: false) else { return }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let copy = menu.addItem(withTitle: "Copy Table for Excel", action: #selector(copyTable(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = hit
        guard !editor.readOnly else { return }
        let paste = menu.addItem(
            withTitle: Strings.text("preview.block.menu", "Paste Table Range…"),
            action: #selector(pasteTableRange(_:)), keyEquivalent: "")
        paste.target = self
        paste.representedObject = hit
        menu.addItem(.separator())
        for action in MarkdownTableSource.Action.allCases {
            if action == .deleteRow { menu.addItem(.separator()) }
            let item = menu.addItem(
                withTitle: action.rawValue, action: #selector(editTable(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = TableCommand(hit: hit, action: action)
            item.isEnabled = table.canPerform(action, header: hit.header, documentCells: total)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let hit = item.representedObject as? TableHit {
            if item.action == #selector(pasteTableRange(_:)) { return pasteTarget(hit) != nil }
            return tableContext(hit, requiresWrite: false) != nil
        }
        guard let command = item.representedObject as? TableCommand,
            let (_, _, table, total) = tableContext(command.hit)
        else { return false }
        return table.canPerform(command.action, header: command.hit.header, documentCells: total)
    }

    /// Copy rendered text so links, escaped pipes and formatted cells paste as the user sees them.
    /// Serialize in the isolated preview world to transfer a single string even for large tables.
    @objc private func copyTable(_ sender: NSMenuItem) {
        guard let hit = sender.representedObject as? TableHit, tableContext(hit, requiresWrite: false) != nil,
            let web = presenter?.webView, let board = RuntimeEnvironment.current.generalPasteboard()
        else { return }
        let changeCount = board.changeCount
        let script = #"""
            const table = document.querySelectorAll('table')[index];
            if (!table || table.querySelector('.markdown-editor')) return null;
            function quote(cell) {
              const value = cell.textContent;
              return /["\t\r\n]/.test(value) ? '"' + value.replaceAll('"', '""') + '"' : value;
            }
            return Array.from(table.rows, row => Array.from(row.cells, quote).join('\t')).join('\n');
            """#
        web.callAsyncJavaScript(script, arguments: ["index": hit.index], in: nil, in: .defaultClient) {
            [weak self] result in
            guard let self, self.tableContext(hit, requiresWrite: false) != nil,
                board.changeCount == changeCount
            else { return }
            guard case .success(let value) = result, let text = value as? String else {
                EditorServices.current?.activePresentation?.showTransientStatus("The table could not be copied.")
                return
            }
            let item = NSPasteboardItem()
            item.setString(text, forType: .tabularText)
            item.setString(text, forType: .string)
            board.clearContents()
            if !board.writeObjects([item]) {
                EditorServices.current?.activePresentation?.showTransientStatus("The table could not be copied.")
            }
        }
    }

    @objc private func editTable(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? TableCommand,
            let (editor, page, table, total) = tableContext(command.hit), let source = page.selectionSource
        else { return }
        let hit = command.hit, action = command.action
        Task {
            let plan = await Task.detached(priority: .userInitiated) {
                table.edits(
                    for: action, in: source, header: hit.header, row: hit.row, column: hit.column,
                    documentCells: total)
            }.value
            guard tableContext(hit) != nil, (try? editor.requireWritable()) != nil else { return }
            guard let plan else {
                EditorServices.current?.activePresentation?.showTransientStatus(
                    "This edit exceeds the Preview table limits.")
                return
            }
            let edits = plan.map {
                TTTextEdit(range: TTByteRange(location: $0.range.lowerBound, length: $0.range.count), text: $0.text)
            }
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor, reason: "Changing a Preview table is not recorded in macros yet.")
            let prior = editor.exchangeNextUndoName(action.rawValue)
            let changed = editor.applyEdits(edits, expectedRevision: hit.revision, expectedLength: source.count)
            _ = editor.exchangeNextUndoName(prior)
            finish?(changed)
        }
    }

    private var opening: UUID?
    func invalidate() {
        pending = nil
        menuHit = nil
        opening = nil
        taskRevision = nil
        taskURL = nil
        flipped.removeAll()
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let contextMenu = (message.body as? [String: Any])?["contextMenu"] as? Bool == true
        if contextMenu { menuHit = nil }
        guard let args = message.body as? [String: Any], message.frameInfo.isMainFrame,
            let url = message.frameInfo.request.url, let presenter,
            let page = presenter.editablePage(at: url), let revision = page.sourceRevision,
            let source = page.selectionSource, let editor = presenter.sourceEditorForEdits?(),
            contextMenu || !editor.readOnly
        else {
            replyHandler(nil, "This preview is unavailable for editing.")
            return
        }

        if let index = args["task"] as? Int, let checked = args["checked"] as? Bool {
            replyHandler(toggle(index, checked: checked, page: page, url: url, editor: editor), nil)
            return
        }
        guard editor.revision == revision else {
            replyHandler(nil, "The Markdown source has changed.")
            return
        }
        if contextMenu {
            if pending == nil, let index = args["table"] as? Int, let row = args["row"] as? Int,
                let column = args["column"] as? Int, let header = args["header"] as? Bool,
                let tables = page.scrollMap?.editableTables, tables.indices.contains(index),
                tables[index].contains(header: header, row: row, column: column)
            {
                let hit = TableHit(
                    editor: editor, url: url, revision: revision, index: index, header: header,
                    row: row, column: column)
                if let x = args["keyboardX"] as? Double, let y = args["keyboardY"] as? Double {
                    if let web = message.webView, let responder = web.window?.firstResponder as? NSView,
                        responder === web || responder.isDescendant(of: web)
                    {
                        let menu = NSMenu(title: "Table Actions")
                        addTableCommands(to: menu, hit: hit)
                        let point = NSPoint(x: x, y: web.isFlipped ? y : web.bounds.height - y)
                        // The web view filters menus that originate in WebKit. Present this native
                        // menu from its containing view, anchored at the keyboard-focused cell.
                        let container = presenter.view
                        menu.popUp(positioning: nil, at: web.convert(point, to: container), in: container)
                    }
                } else {
                    menuHit = hit
                }
            }
            replyHandler(true, nil)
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
                replyHandler(nil, "The edit could not be applied.")
                return
            }
            let target = capture.target
            if target.text.utf8.elementsEqual(draft.utf8) {
                pending = nil
                replyHandler(true, nil)
                return
            }
            Task { @MainActor [weak self] in
                let replacement = await Task.detached(priority: .userInitiated) { target.replacement(for: draft) }.value
                guard let self, self.pending?.key == key, presenter.editablePage(at: url) != nil,
                    presenter.sourceEditorForEdits?() === editor, editor.revision == revision, !editor.readOnly,
                    let replacement
                else {
                    replyHandler(nil, "The edit could not be applied.")
                    return
                }
                self.pending = nil
                let edit = TTTextEdit(
                    range: TTByteRange(location: target.range.lowerBound, length: target.range.count), text: replacement
                )
                let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                    in: editor, reason: "Editing text in Preview is not recorded in macros yet.")
                let prior = editor.exchangeNextUndoName(target.undoName)
                let changed = editor.applyEdits([edit], expectedRevision: revision, expectedLength: source.count)
                _ = editor.exchangeNextUndoName(prior)
                finish?(changed)
                replyHandler(changed, changed ? nil : "The source changed before the edit could be applied.")
            }
            return
        }

        let fieldLabel: String
        let resolve: @Sendable () -> Target?
        if let index = args["label"] as? Int, let tasks = page.scrollMap?.tasks, tasks.indices.contains(index) {
            let task = tasks[index]
            fieldLabel = Strings.text("preview.edit.task", "Edit Markdown task text")
            resolve = { task.label(in: source).map(Target.task) }
        } else if let index = args["table"] as? Int, let row = args["row"] as? Int,
            let column = args["column"] as? Int, let header = args["header"] as? Bool,
            let tables = page.scrollMap?.editableTables, tables.indices.contains(index),
            tables[index].contains(header: header, row: row, column: column)
        {
            let table = tables[index]
            fieldLabel =
                header
                ? String(
                    format: Strings.text("preview.edit.header.column", "Edit table header, column %@"),
                    Strings.number(column + 1))
                : String(
                    format: Strings.text("preview.edit.body.position", "Edit table body, row %@, column %@"),
                    Strings.number(row + 1), Strings.number(column + 1))
            resolve = { table.cell(in: source, header: header, row: row, column: column).map(Target.cell) }
        } else {
            replyHandler(nil, "Unknown Markdown edit target.")
            return
        }
        let ticket = UUID()
        opening = ticket
        Task { @MainActor [weak self] in
            let target = await Task.detached(priority: .userInitiated, operation: resolve).value
            guard let self, self.opening == ticket, let target, presenter.editablePage(at: url) != nil,
                presenter.sourceEditorForEdits?() === editor,
                !editor.readOnly, editor.revision == revision
            else {
                replyHandler(nil, "The Markdown source has changed.")
                return
            }
            let key = UUID().uuidString
            self.sourceEditor = editor
            self.pending = (key, url, revision, target)
            replyHandler(["key": key, "text": target.text, "label": fieldLabel], nil)
        }
    }

    /// Installed only in the isolated application world. The native presenter activates it
    /// only after a real Markdown page loads. Static HTML never gets these controls.
    static let script = """
        globalThis.textTankTasks = (() => {
          let boxes;
          const selector = 'li > input[type=checkbox], li > p > input[type=checkbox]';
          function wrapLabel(box) {
            const label = document.createElement('span');
            label.className = 'task-text';
            box.after(label);
            // The first paragraph of a tight item has no P wrapper. Stop at its
            // next block, including a child list, heading or thematic break.
            while (label.nextSibling) {
              const n = label.nextSibling;
              if (n.nodeType === 1 && !n.matches('a,em,strong,del,code,img,br,s')) break;
              label.append(n);
            }
            return label;
          }
          function configure(count, enabled, focus, focusLabel) {
            if (!boxes) {
              boxes = Array.from(document.querySelectorAll(selector));
              if (boxes.length !== count) { boxes = []; return; }
              boxes.forEach((box, index) => {
                const label = wrapLabel(box);
                label.dataset.task = index;
                const text = label.textContent.trim();
                label.classList.toggle('empty-task', !text && !label.querySelector('img'));
                const name = text.slice(0,256) || 'Task ' + (index + 1);
                box.setAttribute('aria-label', name);
                label.setAttribute('role','group');
                label.setAttribute('aria-label','Edit task text: ' + name);
                let serial = 0;
                box.addEventListener('click', async event => {
                  if (!event.isTrusted) { event.preventDefault(); return; }
                  const draft = document.querySelector('.markdown-editor :is(input,textarea)');
                  if (draft) {
                    event.preventDefault();
                    draft.focus();
                    draft.setCustomValidity('Apply or cancel the current edit first.');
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
            for (const box of boxes) {
              box.disabled = !enabled;
              const label = box.nextElementSibling;
              label.tabIndex = enabled ? 0 : -1;
              label.title = enabled ? 'Edit task text' : '';
              label.setAttribute('aria-disabled', String(!enabled));
            }
            if (enabled && boxes[focus]) (focusLabel ? boxes[focus].nextElementSibling : boxes[focus]).focus({preventScroll:true});
          }
          return {configure, wrapProbe: root => root.querySelectorAll(selector).forEach(wrapLabel),
                  focusIndex: () => document.activeElement.matches('.task-text')
                    ? Number(document.activeElement.dataset.task) : boxes?.indexOf(document.activeElement) ?? -1};
        })();
        globalThis.textTankEditMarkdown = function () {
          const tables = Array.from(document.querySelectorAll('table'));
          let active = null, opening = 0;
          const send = args => window.webkit.messageHandlers.textTankMarkdownEdit.postMessage(args);
          function focusTarget(cell) {
            if (cell.classList.contains('task-text')) { cell.focus({preventScroll:true}); return; }
            const table = cell.closest('table');
            const previous = table.querySelector('[tabindex="0"]');
            if (previous) previous.tabIndex = -1;
            cell.tabIndex = 0;
            cell.focus({preventScroll:true});
          }
          for (const table of tables) {
            table.setAttribute('aria-description', 'Use arrow keys to choose a cell and Control-Return for table actions.');
            const first = table.rows[0]?.cells[0];
            if (first) first.tabIndex = 0;
          }
          function address(cell) {
            return {table:tables.indexOf(cell.closest('table')), row:cell.parentElement.sectionRowIndex,
                    column:cell.cellIndex, header:cell.tagName === 'TH'};
          }
          // WebKit dispatches contextmenu before requesting its native contextual menu.
          // Keep its normal Copy and Copy Link items; only report the clicked cell.
          document.addEventListener('contextmenu', e => {
            if (!e.isTrusted) return;
            const cell = !active && e.target.closest('td,th');
            send({contextMenu:true, ...(cell ? address(cell) : {})}).catch(() => {});
          });
          async function open(cell) {
            if (!cell) return;
            if (active) {
              const field = active.querySelector('input,textarea');
              field.focus();
              field.setCustomValidity('Apply or cancel the current edit first.');
              field.reportValidity();
              return;
            }
            const task = cell.classList.contains('task-text');
            if (task && cell.getAttribute('aria-disabled') === 'true') return;
            const ticket = ++opening;
            let response;
            try {
              response = await send(task ? {label:Number(cell.dataset.task)} : address(cell));
            } catch { return; }
            if (ticket !== opening || !cell.isConnected || active || document.activeElement !== cell) {
              send({key:response.key, cancel:true}).catch(() => {});
              return;
            }
            const field = document.createElement(task ? 'textarea' : 'input'), box = document.createElement('span');
            const apply = document.createElement('button'), cancel = document.createElement('button');
            box.className = 'markdown-editor ' + (task ? 'task-text-editor' : 'table-cell-editor');
            if (task) field.rows = Math.min(6, response.text.split('\\n').length);
            else field.type = 'text';
            field.value = response.text;
            field.setAttribute('aria-label', response.label);
            if (!task && cell.tagName === 'TD') {
              const header = cell.closest('table').tHead?.rows[0]?.cells[cell.cellIndex];
              if (header) {
                if (!header.id) header.id = 'column-' + response.key;
                const position = document.createElement('span');
                position.id = 'position-' + response.key;
                position.textContent = response.label;
                position.hidden = true;
                box.append(position);
                field.setAttribute('aria-labelledby', position.id + ' ' + header.id);
              }
            }
            field.title = task ? 'Return to apply, Shift-Return for a new line, Escape to cancel' : 'Return to apply, Escape to cancel';
            apply.type = 'button';
            apply.textContent = '✓';
            apply.title = task ? 'Apply task edit' : 'Apply cell edit';
            apply.setAttribute('aria-label', apply.title);
            cancel.type = 'button';
            cancel.textContent = '×';
            cancel.title = task ? 'Cancel task edit' : 'Cancel cell edit';
            cancel.setAttribute('aria-label', cancel.title);
            box.append(field, apply, cancel);
            if (task) { cell.after(box); cell.hidden = true; }
            else cell.append(box);
            active = box;
            field.focus();
            field.select();
            function close(restoreFocus, applied = false) {
              if (active !== box) return;
              active = null;
              if (!applied) send({key:response.key,cancel:true}).catch(() => {});
              box.remove();
              if (task) cell.hidden = false;
              if (restoreFocus) focusTarget(cell);
            }
            async function commit() {
              if (active !== box || field.readOnly) return;
              field.readOnly = true;
              try {
                await send({key:response.key, value:field.value});
                close(true, true);
              } catch {
                field.readOnly = false;
                field.setCustomValidity('The source changed or this edit could not be applied.');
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
              if (e.key === 'Enter' && !(task && e.shiftKey) && e.target === field) { e.preventDefault(); e.stopPropagation(); commit(); }
            });
            box.addEventListener('focusout', e => {
              if (!box.contains(e.relatedTarget) && !field.readOnly && field.value === response.text) close(false);
            });
          }
          window.addEventListener('blur', () => { opening++; });
          document.addEventListener('pointerdown', () => { opening++; }, true);
          document.addEventListener('click', e => {
            if (!e.isTrusted || e.button !== 0 || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey ||
                e.target.closest('a,button,input,textarea,.markdown-editor') || !getSelection().isCollapsed) return;
            const cell = e.target.closest('.task-text,td,th');
            if (cell && cell.getAttribute('aria-disabled') !== 'true') { focusTarget(cell); open(cell); }
          });
          document.addEventListener('keydown', e => {
            if (!e.isTrusted || e.isComposing || active || e.metaKey || e.altKey || e.shiftKey) return;
            const cell = e.target.closest('.task-text,td,th');
            if (!cell || cell !== e.target) return;
            if (e.ctrlKey) {
              if (e.key === 'Enter' && cell.matches('td,th')) {
                e.preventDefault();
                if (!e.repeat) {
                  const rect = cell.getBoundingClientRect();
                  send({contextMenu:true, ...address(cell), keyboardX:Math.max(0, Math.min(innerWidth, rect.left)),
                        keyboardY:Math.max(0, Math.min(innerHeight, rect.bottom))}).catch(() => {});
                }
              }
              return;
            }
            if (e.key === 'Escape') { opening++; return; }
            if (e.key === 'Enter') { e.preventDefault(); open(cell); return; }
            if (cell.classList.contains('task-text')) return;
            const rows = cell.closest('table').rows;
            const row = cell.parentElement.rowIndex, col = cell.cellIndex;
            const delta = {ArrowRight:[0,1],ArrowLeft:[0,-1],ArrowDown:[1,0],ArrowUp:[-1,0]}[e.key];
            if (delta && rows[row+delta[0]]?.cells[col+delta[1]]) {
              e.preventDefault();
              const next = rows[row+delta[0]].cells[col+delta[1]];
              focusTarget(next);
              next.scrollIntoView({block:'nearest', inline:'nearest', behavior:'instant'});
            }
          });
        };
        """
}

// DS-20–24, DS-41–45, DS-70–73, DS-90, DS-107. Both pointer and keyboard table
// menus lead here. Read one clipboard publication only after explicit invocation.
extension PreviewMarkdownEditor {
    private func pasteTarget(_ hit: TableHit) -> TextDocument? {
        guard let (editor, page, _, _) = tableContext(hit), page.selectionSource != nil,
            let document = EditorLifetime.document(for: editor), !document.isHeldForQuit,
            !document.hasPendingRelocation
        else { return nil }
        return document
    }

    @objc private func pasteTableRange(_ sender: NSMenuItem) {
        guard let hit = sender.representedObject as? TableHit, let document = pasteTarget(hit),
            let (_, page, table, total) = tableContext(hit), let source = page.selectionSource,
            let parent = presenter?.view.window, parent.attachedSheet == nil,
            let board = RuntimeEnvironment.current.generalPasteboard()
        else { return }
        let generation = board.changeCount, epoch = document.loadEpoch, format = document.format
        guard let items = board.pasteboardItems, items.count == 1, let item = items.first,
            let text = item.string(forType: .tabularText) ?? item.string(forType: .string),
            !text.isEmpty, text.utf8.count <= MarkdownTableSource.BlockPaste.byteLimit
        else {
            EditorServices.current?.activePresentation?.showTransientStatus(
                Strings.text("preview.block.clipboard", "Copy one table range of up to 256 KiB, then try again."))
            return
        }
        let isCurrent = { [weak self, weak document, weak parent] in
            guard let self, let document, let parent else { return false }
            return board.changeCount == generation && self.pasteTarget(hit) === document
                && document.loadEpoch == epoch && document.format == format && self.presenter?.view.window === parent
        }
        guard parent.attachedSheet == nil, isCurrent() else { return }
        let header = hit.header, row = hit.row, column = hit.column
        let worker = Task.detached(priority: .userInitiated) {
            let plan = try table.planPaste(
                text, in: source, header: header, row: row, column: column, documentCells: total)
            for edit in plan.edits {
                try Task.checkCancellation()
                _ = try FileCodec.encode(edit.text, format: format)
            }
            return plan
        }
        let title = Strings.text("preview.block.title", "Paste Table Range")
        let form = FormPanel(title: title, identifier: "preview.block")
        form.window.isRestorable = false
        let summary = NSTextField(
            wrappingLabelWithString: Strings.text("preview.block.preparing", "Checking the copied cells…"))
        form.add(summary)
        let scroll = NSTextView.scrollableTextView()
        let review = scroll.documentView as! NSTextView
        review.identifier = .init("preview.block.review")
        review.isEditable = false
        review.isRichText = false
        review.isAutomaticLinkDetectionEnabled = false
        review.isAutomaticDataDetectionEnabled = false
        review.writingToolsBehavior = .none
        review.isVerticallyResizable = true
        review.autoresizingMask = [.width]
        review.textContainer?.widthTracksTextView = true
        review.textContainerInset = NSSize(width: 6, height: 6)
        review.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        review.setAccessibilityLabel(Strings.text("preview.block.review", "Current and proposed Markdown cells"))
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        let cancel = form.button(
            Strings.text("form.cancel", "Cancel"), identifier: "preview.block.cancel", cancel: true
        ) {
            [weak form] in form?.close()
        }
        var prepared: MarkdownTableSource.BlockPaste?
        let apply = form.button(Strings.text("preview.block.apply", "Paste Cells"), identifier: "preview.block.apply") {
            [weak form] in
            guard let form, form.acceptsActions, let plan = prepared else { return }
            prepared = nil
            form.setActionEnabled("preview.block.apply", false)
            guard isCurrent(), let editor = hit.editor, (try? editor.requireWritable()) != nil else {
                review.string = ""
                form.showValidation(BlockMessage.changed)
                return
            }
            let edits = plan.edits.map {
                TTTextEdit(range: TTByteRange(location: $0.range.lowerBound, length: $0.range.count), text: $0.text)
            }
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor, reason: Strings.text("paste.review.macro", "This paste command is not recorded in macros."))
            let prior = editor.exchangeNextUndoName(title)
            let changed = editor.applyEdits(edits, expectedRevision: hit.revision, expectedLength: source.count)
            _ = editor.exchangeNextUndoName(prior)
            finish?(changed)
            if changed { form.close() } else { form.showValidation(BlockMessage.changed) }
        }
        apply.isEnabled = false
        form.onClose = { [weak parent, weak web = presenter?.webView] in
            worker.cancel()
            if let parent, let web, web.window === parent, !web.isHiddenOrHasHiddenAncestor {
                parent.makeFirstResponder(web)
            }
        }
        form.cycleTab(through: [review, cancel, apply])
        form.window.initialFirstResponder = review
        form.show(parent: parent)
        Task { [weak form] in
            let result = await worker.result
            guard let form, form.acceptsActions else { return }
            guard isCurrent() else {
                summary.stringValue = title
                form.showValidation(BlockMessage.changed)
                return
            }
            switch result {
            case .success(let plan):
                prepared = plan
                summary.stringValue = String(
                    format: Strings.text(
                        "preview.block.summary",
                        "Rows: %1$@   Columns: %2$@   Values replaced: %3$@   Rows added: %4$@\nRow, column    Current Markdown → New Markdown\nYou can undo this paste in one step."
                    ),
                    Strings.number(plan.rows), Strings.number(plan.width), Strings.number(plan.replacements),
                    Strings.number(plan.addedRows))
                review.string = plan.differences
                apply.isEnabled = true
                Announce.say(summary.stringValue, from: form.window)
            case .failure(let error):
                summary.stringValue = title
                if let issue = error as? MarkdownTableSource.PasteIssue {
                    form.showValidation(BlockMessage(issue: issue))
                } else {
                    form.showValidation(error)
                }
            }
        }
    }

    private struct BlockMessage: LocalizedError {
        let issue: MarkdownTableSource.PasteIssue?
        static let changed = BlockMessage(issue: nil)
        var errorDescription: String? {
            switch issue {
            case .tooWide(let copied, let available):
                return String(
                    format: Strings.text(
                        "preview.block.wide",
                        "Columns copied: %1$@. Columns available: %2$@. Add columns or copy a narrower range."),
                    Strings.number(copied), Strings.number(available))
            case .ragged: return Strings.text("preview.block.ragged", "Copy a rectangle with equally wide rows.")
            case .multiLine:
                return Strings.text("preview.block.newlines", "Remove line breaks inside copied cells and try again.")
            case .tooLarge:
                return Strings.text(
                    "preview.block.limit",
                    "This change exceeds table limits. Copy up to 4,096 cells in a smaller range.")
            case .structure:
                return Strings.text(
                    "preview.block.shape", "This would hide the header or break the table. Choose a different range.")
            case .invalid:
                return Strings.text(
                    "preview.block.invalid", "Copy a tab-separated range with matching quotation marks.")
            case .noChange:
                return Strings.text("preview.block.identical", "The copied values already match these cells.")
            case nil:
                return Strings.text(
                    "preview.block.changed", "The table or clipboard changed. Select the first cell and try again.")
            }
        }
    }
}
