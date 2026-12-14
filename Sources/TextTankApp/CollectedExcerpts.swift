// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// A bounded value snapshot, deliberately absent from saved sessions and recovery.
struct CollectedExcerpts {
    static let byteLimit = 64 * 1024
    static let itemLimit = 64
    private(set) var generation = UUID()
    private(set) var items: [String] = []
    private(set) var bytes = 0

    func accepts(_ size: Int) -> Bool {
        items.count < Self.itemLimit && size > 0 && size <= Self.byteLimit - bytes
    }

    mutating func add(_ text: String) -> Bool {
        let size = text.utf8.count
        guard accepts(size) else { return false }
        items.append(text)
        bytes += size
        generation = UUID()
        return true
    }

    mutating func move(_ row: Int, by offset: Int) {
        items.swapAt(row, row + offset)
        generation = UUID()
    }

    mutating func remove(_ row: Int) {
        bytes -= items.remove(at: row).utf8.count
        generation = UUID()
    }

    func joined(separator: String) -> String? {
        guard !items.isEmpty else { return "" }
        guard items.count == 1 || separator.utf8.count <= (Self.byteLimit - bytes) / (items.count - 1) else {
            return nil
        }
        return items.joined(separator: separator)
    }

    var summary: String { Self.summary(items.count) }

    static func summary(_ count: Int) -> String {
        if count == 1 { return Strings.text("excerpts.one", "1 excerpt") }
        return String(format: Strings.text("excerpts.count", "%ld excerpts"), count)
    }
}

extension EditorWindowController {
    private var excerptSource: Bool {
        guard !isRetired, !statusClosed, isPresented, isActiveTab, sourceOwnsCommandFocus,
            !host.isMutatingGroups, viewMode != .preview, !previewHasFocus, !CompareCommandScope.blocksWorkspace,
            let doc = document as? TextDocument, doc.isOpen, !doc.isHeldForQuit, !doc.hasPendingRelocation,
            EditorLifetime.isOpen(activeEditor)
        else { return false }
        return hostWindow?.firstResponder === activeEditor.rotorTextView
            && (activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
    }

    var canCollectExcerpt: Bool {
        guard excerptSource else { return false }
        let editor = activeEditor
        return editor.selectionCount == 1 && !editor.selectionIsRectangular
            && host.excerpts.accepts(editor.selectionEnd - editor.selectionStart)
    }

    var canReviewExcerpts: Bool { !host.excerpts.items.isEmpty && excerptSource }

    @objc func collectExcerpt(_ sender: Any?) {
        guard matchesSourceContext(sender), canCollectExcerpt else { return }
        guard let text = activeEditor.selectedText(upToBytes: UInt(CollectedExcerpts.byteLimit)),
            host.excerpts.add(text)
        else {
            showTransientStatus(
                Strings.text("excerpts.failed", "Couldn’t collect this selection. Choose a shorter passage."))
            return
        }
        let count = host.excerpts.summary
        showTransientStatus(
            String(
                format: Strings.text("excerpts.added", "Collected Excerpts now holds %@ until cleared or you quit."),
                count),
            compactMessage: count)
    }

    @objc func reviewExcerpts(_ sender: Any?) {
        guard matchesSourceContext(sender), canReviewExcerpts, let parent = hostWindow else { return }
        ExcerptReview(self).show(in: parent)
    }
}

/// Stage the list separately from the edit. Escape, close and failed insertions publish nothing.
@MainActor private final class ExcerptReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private weak var owner: EditorWindowController?
    private let target: PasteInsertion?
    private let generation: UUID
    private var draft: CollectedExcerpts
    private let newline: String
    private let originalCount: Int
    private let notice = NSTextField(wrappingLabelWithString: "")
    private weak var doneButton: NSButton?
    private weak var insertButton: NSButton?
    private let replacing: Bool
    private let form = FormPanel(
        title: Strings.text("excerpts.title", "Collected Excerpts"), identifier: "excerpts.review",
        size: NSSize(width: 610, height: 520))
    private let table = NSTableView()
    private let separator = NSPopUpButton()
    private let count = NSTextField(labelWithString: "")
    private let scroll = NSTextView.scrollableTextView()
    private var preview: NSTextView { scroll.documentView as! NSTextView }
    private lazy var up = control(Strings.text("excerpts.up", "Move Up"), "up", #selector(moveUp))
    private lazy var down = control(Strings.text("excerpts.down", "Move Down"), "down", #selector(moveDown))
    private lazy var remove = control(Strings.text("excerpts.remove", "Remove"), "remove", #selector(removeItem))
    private lazy var clear = control(Strings.text("excerpts.clear", "Clear All"), "clear", #selector(clearAll))

    init(_ tab: EditorWindowController) {
        owner = tab
        draft = tab.host.excerpts
        generation = draft.generation
        originalCount = draft.items.count
        target = PasteInsertion(tab, markdown: false)
        newline = target?.newline ?? "\n"
        replacing = tab.activeEditor.selectionEnd != tab.activeEditor.selectionStart
        super.init()
    }

    private func control(_ title: String, _ id: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = .init("excerpts." + id)
        button.setAccessibilityLabel(Strings.formAction(title, scope: form.window.title))
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        return button
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = NSSize(width: 500, height: 440)
        count.font = .preferredFont(forTextStyle: .headline)
        form.add(count)
        notice.identifier = .init("excerpts.notice")
        form.add(notice)
        let list = NSScrollView()
        list.hasVerticalScroller = true
        list.borderType = .bezelBorder
        table.identifier = .init("excerpts.table")
        table.setAccessibilityLabel(Strings.text("excerpts.list", "Excerpts in insertion order"))
        table.headerView = nil
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = false
        table.rowSizeStyle = .medium
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("excerpts.text"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        list.documentView = table
        form.add(list)
        list.heightAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        let controls = NSStackView(views: [up, down, remove, NSView(), clear])
        controls.spacing = 8
        form.add(controls)

        separator.identifier = .init("excerpts.separator")
        separator.addItems(withTitles: [
            Strings.text("excerpts.none", "None"), Strings.text("excerpts.space", "Space"),
            Strings.text("excerpts.line", "New Line"), Strings.text("excerpts.blank", "Blank Line")
        ])
        separator.selectItem(at: 2)
        separator.target = self
        separator.action = #selector(updatePreview)
        let label = NSTextField(labelWithString: Strings.text("excerpts.separator", "Separator"))
        ControlPresentation.label(label.stringValue, control: separator, caption: label)
        let heading = NSTextField(labelWithString: Strings.text("excerpts.preview", "Preview"))
        heading.font = .preferredFont(forTextStyle: .headline)
        form.add(NSStackView(views: [heading, NSView(), label, separator]))
        scroll.borderType = .bezelBorder
        preview.identifier = .init("excerpts.preview")
        preview.setAccessibilityLabel(Strings.text("excerpts.output", "Combined excerpt text"))
        preview.isEditable = false
        preview.isRichText = false
        preview.isAutomaticLinkDetectionEnabled = false
        preview.isAutomaticDataDetectionEnabled = false
        preview.writingToolsBehavior = .none
        preview.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        preview.textContainerInset = NSSize(width: 6, height: 6)
        preview.textContainer?.widthTracksTextView = true
        preview.autoresizingMask = [.width]
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        let balance = scroll.heightAnchor.constraint(equalTo: list.heightAnchor)
        balance.priority = .defaultHigh
        balance.isActive = true

        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "excerpts.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let done = form.button(Strings.text("excerpts.done", "Done"), identifier: "excerpts.done") {
            [weak self] in self?.commit(insert: false)
        }
        let title =
            replacing
            ? Strings.text("excerpts.replace", "Replace Selection") : Strings.text("excerpts.insert", "Insert")
        let insert = form.button(title, identifier: "excerpts.insert") { [weak self] in self?.commit(insert: true) }
        doneButton = done
        insertButton = insert
        form.cycleTab(through: [table, up, down, remove, clear, separator, preview, cancel, done, insert])
        form.window.initialFirstResponder = table
        form.onClose = { [weak owner, weak parent, weak editor = owner?.activeEditor] in
            guard let owner, let parent, let editor, owner.isPresented, owner.isActiveTab,
                owner.activeEditor === editor, editor.window === parent, owner.viewMode != .preview,
                EditorLifetime.isOpen(editor), parent.attachedSheet == nil
            else { return }
            parent.makeFirstResponder(editor.rotorTextView)
        }
        refresh(row: 0)
        form.show(parent: parent)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { draft.items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard draft.items.indices.contains(row) else { return nil }
        let text = draft.items[row]
        let prefix = text.unicodeScalars.prefix(128)
        let sample =
            String(prefix).components(separatedBy: .newlines).joined(separator: " ")
            + (prefix.endIndex < text.endIndex ? "…" : "")
        // Isolate the sample so a right-to-left first word cannot move its list number.
        let label = NSTextField(labelWithString: "\(row + 1).  \u{2068}\(sample)\u{2069}")
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityLabel(label.stringValue)
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }

    private func updateControls() {
        let row = table.selectedRow
        up.isEnabled = row > 0
        down.isEnabled = row >= 0 && row + 1 < draft.items.count
        remove.isEnabled = draft.items.indices.contains(row)
        clear.isEnabled = !draft.items.isEmpty
        separator.isEnabled = draft.items.count > 1
    }

    private func refresh(row: Int) {
        let removed = originalCount - draft.items.count
        doneButton?.hasDestructiveAction = removed > 0
        insertButton?.hasDestructiveAction = removed > 0
        if removed == 0 {
            notice.stringValue = Strings.text(
                "excerpts.note",
                "Excerpts stay available after you close their tabs, until removed or you quit. Done keeps list changes without inserting text."
            )
        } else {
            let message =
                draft.items.isEmpty
                ? Strings.text("excerpts.clearing", "Done permanently removes %@. Cancel keeps the original list.")
                : Strings.text(
                    "excerpts.removing",
                    "Continuing permanently removes %@ from the list. Cancel keeps the original list.")
            notice.stringValue = String(format: message, CollectedExcerpts.summary(removed))
        }
        count.stringValue = draft.summary
        table.reloadData()
        if !draft.items.isEmpty {
            let selection = min(row, draft.items.count - 1)
            table.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
            table.scrollRowToVisible(selection)
        }
        updateControls()
        updatePreview()
        if form.window.isVisible {
            form.window.makeFirstResponder(table)
            Announce.say(removed > 0 ? notice.stringValue : draft.summary, from: form.window)
        }
    }

    @objc private func moveUp() { move(-1) }
    @objc private func moveDown() { move(1) }
    private func move(_ offset: Int) {
        let row = table.selectedRow
        guard draft.items.indices.contains(row), draft.items.indices.contains(row + offset) else { return }
        draft.move(row, by: offset)
        refresh(row: row + offset)
    }
    @objc private func removeItem() {
        let row = table.selectedRow
        guard draft.items.indices.contains(row) else { return }
        draft.remove(row)
        refresh(row: row)
    }
    @objc private func clearAll() {
        draft = CollectedExcerpts()
        refresh(row: 0)
    }

    private var combined: String? {
        let choices = ["", " ", newline, newline + newline]
        guard choices.indices.contains(separator.indexOfSelectedItem) else { return nil }
        return draft.joined(separator: choices[separator.indexOfSelectedItem])
    }

    private var recording: Bool { EditorServices.current?.macros?.recordingStatus == .recording }

    @objc private func updatePreview() {
        let text = combined
        preview.string = text ?? ""
        preview.setSelectedRange(NSRange(location: 0, length: 0))
        preview.scrollToBeginningOfDocument(nil)
        guard currentOwner() != nil else { return }
        let stale = target?.isCurrent == false
        insertButton?.isEnabled = target != nil && !stale && !recording && !draft.items.isEmpty && text != nil
        form.clearValidation()
        if stale {
            form.showValidation(FormFailure.documentChanged)
        } else if text == nil {
            form.showValidation(
                Message(
                    text: Strings.text(
                        "excerpts.overflow",
                        "The result exceeds 64 KiB. Choose a shorter separator or remove an excerpt.")))
        } else if recording {
            form.showValidation(
                Message(text: Strings.text("excerpts.recording", "Stop recording the macro before inserting excerpts."))
            )
        } else if target == nil {
            form.showValidation(
                Message(
                    text: Strings.text(
                        "excerpts.unavailable",
                        "To insert excerpts, reopen this list at a single caret or selection in a writable document.")))
        }
    }

    private struct Message: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    private func currentOwner() -> EditorWindowController? {
        guard let owner, !owner.isRetired, owner.isActiveTab, owner.isPresented,
            owner.host.excerpts.generation == generation
        else {
            doneButton?.isEnabled = false
            insertButton?.isEnabled = false
            form.showValidation(
                Message(
                    text: Strings.text(
                        "excerpts.stale", "The collection changed. Cancel and reopen Collected Excerpts.")))
            return nil
        }
        return owner
    }

    private func commit(insert: Bool) {
        guard form.acceptsActions, let owner = currentOwner(), form.window.sheetParent === owner.hostWindow,
            form.window.attachedSheet == nil
        else { return }
        if insert {
            guard !recording else {
                updatePreview()
                return
            }
            guard let target, target.isCurrent, !draft.items.isEmpty, let text = combined,
                (owner.activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
            else {
                insertButton?.isEnabled = false
                form.showValidation(FormFailure.documentChanged)
                return
            }
            do {
                try target.apply(text, undo: Strings.text("excerpts.undo", "Insert Excerpts"))
            } catch {
                form.showValidation(error)
                return
            }
        }
        owner.host.excerpts = draft
        form.close()
    }
}
