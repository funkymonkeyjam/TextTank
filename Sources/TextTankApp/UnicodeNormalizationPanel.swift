// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canNormalizeUnicode: Bool {
        let editor = activeEditor
        return isActiveTab && viewMode != .preview && !statusClosed && !editor.readOnly
            && editor.selectionCount == 1 && editor.byteLength > 0 && hostWindow?.attachedSheet == nil
            && !CompareCommandScope.blocksWorkspace && !(NSApp.keyWindow?.firstResponder is NSTextView)
    }

    @objc func normalizeUnicode(_ sender: Any?) {
        guard canNormalizeUnicode, let window = hostWindow else { return }
        let editor = activeEditor
        let length = editor.selectionEnd - editor.selectionStart
        guard (length > 0 ? length : editor.byteLength) <= SizePolicy.standard.editorTransform else {
            showTransientStatus(DocumentActionError.selectionTooLarge.localizedDescription)
            return
        }
        UnicodeNormalizationPanel(pane: self, editor: editor).show(in: window)
    }
}

/// A document sheet owns its preview only until Apply, Cancel or closing the sheet.
@MainActor private final class UnicodeNormalizationPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var pane: EditorWindowController?
    private weak var editor: TTEditor?
    private let revision: UInt
    private let epoch: UInt?
    private let anchor: Int
    private let caret: Int
    private let input: String
    private let form = FormPanel(
        title: "Normalize Unicode", identifier: "unicode.normalize", size: NSSize(width: 650, height: 454))
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let status = AnnouncingLabel(labelWithString: "")
    private let table = NSTableView()
    private let context = NSTextField(labelWithString: "")
    private var preview: UnicodeNormalization.Preview?
    private var work: Task<UnicodeNormalization.Preview, Error>?

    init(pane: EditorWindowController, editor: TTEditor) {
        self.pane = pane
        self.editor = editor
        revision = editor.revision
        epoch = (pane.document as? TextDocument)?.loadEpoch
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
        input = anchor == caret ? editor.text : editor.selectedText
        super.init()
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        picker.addItems(withTitles: UnicodeNormalization.allCases.map(\.rawValue))
        picker.setAccessibilityLabel("Unicode normalization form")
        picker.target = self
        picker.action = #selector(refresh)
        let scope = NSTextField(labelWithString: anchor == caret ? "Entire document" : "Selected text")
        scope.textColor = .secondaryLabelColor
        let row = NSStackView(views: [NSTextField(labelWithString: "Normalize to"), picker, NSView(), scope])
        picker.widthAnchor.constraint(equalToConstant: 122).isActive = true
        form.add(row)
        form.add(explanation)
        form.add(status)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        for (key, title) in [("before", "Original"), ("after", "Replacement"), ("count", "Count")] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.width = key == "count" ? 74 : 250
            column.minWidth = key == "count" ? 58 : 130
            if key == "count" { column.resizingMask = [] }
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 32
        table.setAccessibilityLabel("Symbols and code points that will change")
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        form.add(scroll)
        context.lineBreakMode = .byTruncatingMiddle
        context.setAccessibilityLabel("First occurrence in context")
        form.add(context)
        form.note("Apply changes every occurrence shown. You can undo the changes in one step.")
        let cancel = form.button("Cancel", cancel: true) { [weak self] in self?.form.close() }
        let apply = form.button("Apply", identifier: "unicode.apply") { [weak self] in self?.apply() }
        form.cycleTab(through: [picker, table, cancel, apply])
        form.window.initialFirstResponder = picker
        form.onClose = { [weak self] in self?.work?.cancel() }
        form.show(parent: parent)
        refresh()
    }

    @objc private func refresh() {
        work?.cancel()
        let mode = UnicodeNormalization.allCases[picker.indexOfSelectedItem]
        switch mode {
        case .nfc:
            explanation.stringValue =
                "Combine equivalent letters and accents where possible. Recommended for most text."
        case .nfd: explanation.stringValue = "Separate letters from their combining marks and keep the accents."
        case .nfkc:
            explanation.stringValue =
                "Simplify special forms such as ① → 1 and ² → 2, then combine letters and accents. This can change meaning."
        case .nfkd:
            explanation.stringValue =
                "Simplify special forms such as ① → 1 and ² → 2, then separate letters and accents. This can change meaning."
        }
        preview = nil
        form.clearValidation()
        table.reloadData()
        context.stringValue = ""
        status.stringValue = "Checking text…"
        form.setActionEnabled("unicode.apply", false)
        let task = Task.detached(priority: .userInitiated) { [input] in try mode.preview(input) }
        work = task
        Task { [weak self] in
            let result = await task.result
            guard !task.isCancelled, let self, self.form.acceptsActions else { return }
            self.work = nil
            switch result {
            case .failure(let error):
                self.status.stringValue = "Preview unavailable"
                self.form.showValidation(error)
            case .success(let plan):
                self.preview = plan
                self.table.reloadData()
                let count = plan.count
                self.status.stringValue =
                    count == 0
                    ? "The text is already in \(mode.rawValue)."
                    : (count == 1 ? "1 change" : "\(count.formatted()) changes")
                if count > 0 {
                    self.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    self.showContext()
                    self.form.setActionEnabled("unicode.apply", true)
                }
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { preview?.changes.count ?? 0 }

    private func symbol(_ text: String) -> String {
        let codes = text.unicodeScalars.prefix(12).map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
        let glyph = text.allSatisfy(\.isWhitespace) ? (text.unicodeScalars.first?.properties.name ?? "Space") : text
        return "\(glyph)    \(codes)"
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let changes = preview?.changes, changes.indices.contains(row) else { return nil }
        let change = changes[row]
        let label = NSTextField(labelWithString: "")
        switch tableColumn?.identifier.rawValue {
        case "before": label.stringValue = symbol(change.before)
        case "after": label.stringValue = symbol(change.after)
        default: label.stringValue = change.count.formatted()
        }
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = label.stringValue
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showContext() }

    private func showContext() {
        guard let changes = preview?.changes, changes.indices.contains(table.selectedRow) else {
            context.stringValue = ""
            return
        }
        let change = changes[table.selectedRow]
        let sample = change.prefix + "⟦" + change.before + "⟧" + change.suffix
        context.stringValue = sample.replacingOccurrences(of: "\r\n", with: " ↵ ")
            .replacingOccurrences(of: "\n", with: " ↵ ").replacingOccurrences(of: "\r", with: " ↵ ")
        context.toolTip = context.stringValue
    }

    private func apply() {
        guard let preview, !preview.changes.isEmpty else { return }
        guard let pane, let editor, pane.isActiveTab, !pane.statusClosed, pane.activeEditor === editor,
            EditorLifetime.isOpen(editor), (pane.document as? TextDocument)?.loadEpoch == epoch,
            editor.revision == revision, editor.selectionCount == 1, editor.selectionAnchor == anchor,
            editor.selectionCaret == caret, !editor.readOnly, pane.viewMode != .preview
        else {
            form.showValidation(FormFailure.documentChanged)
            form.setActionEnabled("unicode.apply", false)
            return
        }
        let name = "Normalize Unicode"
        let capture = BulkChangeCapture(editor, name: name)
        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor, reason: "Unicode normalization is not recorded in macros.")
        editor.beginUndoGroup(named: name)
        let changed =
            anchor == caret
            ? editor.replaceDocumentText(preview.output, expectedRevision: revision)
            : editor.replaceSelection(preview.output)
        if changed && anchor != caret {
            let start = min(anchor, caret), end = start + preview.output.utf8.count
            _ = editor.setSelectionAnchor(anchor < caret ? start : end, caret: anchor < caret ? end : start)
        }
        editor.endUndoGroup()
        finish?(changed)
        guard changed else {
            form.showValidation(DocumentActionError.changeRejected)
            return
        }
        capture?.finish()
        form.close()
    }
}
