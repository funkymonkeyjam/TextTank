// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// 031 Conflict queue. One review list of the open documents whose saved copy changed outside
/// TextTank. A row is one document, however many views of it are open, and every row reuses that
/// document's own notice, Compare, Keep Both and Reload actions. Nothing is applied in bulk, and
/// no action runs without the person choosing it for that row.
@MainActor final class ConflictQueue: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let id: DocumentID
        let title: String
        let path: String
        let notice: String
        let offersCompare: Bool
        let offersKeepBoth: Bool
        let offersReload: Bool
    }
    private weak var app: AppDelegate?
    private let form = FormPanel(
        title: "Changed Files", identifier: "conflictQueue", size: NSSize(width: 800, height: 430))
    private let table = NSTableView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let showButton = NSButton(title: "Show Document", target: nil, action: nil)
    private let compareButton = NSButton(title: "Compare…", target: nil, action: nil)
    private let keepBothButton = NSButton(title: "Keep Both…", target: nil, action: nil)
    private let reloadButton = NSButton(title: "Reload…", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private var rows: [Row] = []
    private var observer: NSObjectProtocol?
    private var busy = false
    /// Bumped whenever the panel closes, so a check that finishes afterwards cannot act.
    private var session = 0
    var onClose: (() -> Void)?
    private var selectedRow: Row? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    init(app: AppDelegate) {
        self.app = app
        super.init()
    }

    /// The documents the queue lists now: open, saved, and carrying an external-change notice.
    static func rows() -> [Row] {
        let documents = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        var seen = Set<DocumentID>()
        return
            documents
            .filter { document in
                guard document.isOpen, document.diskURL != nil, let notice = document.externalFile.notice,
                    !notice.isEmpty, seen.insert(document.runtimeID).inserted
                else { return false }
                return true
            }
            .sorted { ($0.displayName ?? "").localizedStandardCompare($1.displayName ?? "") == .orderedAscending }
            .map { document in
                let edited = document.isDocumentEdited || document.editor.modified
                return Row(
                    id: document.runtimeID,
                    title: (document.displayName ?? "Untitled") + (edited ? " · Edited" : ""),
                    path: document.diskURL?.path ?? "",
                    notice: document.externalFile.notice ?? "",
                    offersCompare: document.externalFile.offersComparison,
                    offersKeepBoth: document.externalFile.offersKeepingBoth,
                    offersReload: document.externalFile.actionTitle != nil)
            }
    }

    var isVisible: Bool { form.window.isVisible }

    func show() {
        if form.window.isVisible {
            form.window.makeKeyAndOrderFront(nil)
            refresh()
            return
        }
        build()
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            guard let self else { return }
            self.session &+= 1
            self.busy = false
            if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
            self.observer = nil
            self.rows = []
            self.onClose?()
        }
        // A notice that appears, clears or changes while the list is open updates it in place.
        observer = NotificationCenter.default.addObserver(
            forName: .textTankExternalNoticesDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
        // A modeless owned panel: reviewing several files must not block the editor, and Show
        // Document has to be able to bring its tab forward while the list stays open (DS-44).
        form.show()
        form.window.makeKeyAndOrderFront(nil)
        form.window.makeFirstResponder(table)
        announceSummary()
    }

    private func build() {
        guard form.body.arrangedSubviews.isEmpty else { return }
        for (column, title, width) in [
            ("document", "Document", CGFloat(230)), ("file", "File", CGFloat(330)),
            ("status", "Status", CGFloat(170))
        ] {
            let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("conflictQueue." + column))
            value.title = title
            value.width = width
            value.minWidth = 110
            table.addTableColumn(value)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.allowsEmptySelection = true
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 24
        table.identifier = NSUserInterfaceItemIdentifier("conflictQueue.list")
        table.setAccessibilityLabel("Files changed outside TextTank")
        table.doubleAction = #selector(showSelected)
        table.target = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        status.identifier = NSUserInterfaceItemIdentifier("conflictQueue.status")
        form.add(status)
        for button in [showButton, compareButton, keepBothButton, reloadButton] {
            button.target = self
            button.bezelStyle = .rounded
        }
        showButton.action = #selector(showSelected)
        showButton.identifier = NSUserInterfaceItemIdentifier("conflictQueue.show")
        showButton.setAccessibilityLabel("Show the changed document in its tab")
        compareButton.action = #selector(compareSelected)
        compareButton.identifier = NSUserInterfaceItemIdentifier("conflictQueue.compare")
        compareButton.setAccessibilityLabel("Compare the document with its changed saved file")
        keepBothButton.action = #selector(keepBothSelected)
        keepBothButton.identifier = NSUserInterfaceItemIdentifier("conflictQueue.keepBoth")
        keepBothButton.setAccessibilityLabel("Keep the changed saved file as a separate unsaved copy")
        reloadButton.action = #selector(reloadSelected)
        reloadButton.identifier = NSUserInterfaceItemIdentifier("conflictQueue.reload")
        reloadButton.setAccessibilityLabel("Reload the document from its changed saved file")
        refreshButton.target = self
        refreshButton.action = #selector(refreshNotices)
        refreshButton.identifier = NSUserInterfaceItemIdentifier("conflictQueue.refresh")
        refreshButton.setAccessibilityLabel("Check every open document's saved file again")
        let actions = NSStackView(views: [showButton, compareButton, keepBothButton, reloadButton, refreshButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        form.add(actions)
        form.button("Done", identifier: "conflictQueue.done", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [table, showButton, compareButton, keepBothButton, reloadButton, refreshButton])
        form.window.initialFirstResponder = table
    }

    private func document(_ id: DocumentID) -> TextDocument? {
        NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.first {
            $0.runtimeID == id && $0.isOpen
        }
    }

    /// Re-reads each listed document's notice without applying anything, so a row always shows
    /// the state its action will be checked against.
    @objc func refreshNotices(_ sender: Any?) {
        guard !busy else { return }
        busy = true
        let listed = rows.map(\.id)
        let documents = listed.compactMap(document)
        guard !documents.isEmpty else {
            busy = false
            refresh()
            return
        }
        let remaining = Counter(documents.count) { [weak self] in
            self?.busy = false
            self?.refresh()
        }
        for document in documents {
            document.externalFile.check(prioritized: true) { remaining.reached() }
        }
        refresh()
    }

    private func refresh() {
        let selected = selectedRow?.id
        rows = Self.rows()
        table.reloadData()
        if let selected, let index = rows.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if !rows.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        let hasRows = !rows.isEmpty
        if !hasRows {
            status.stringValue = "No open file has changed on disk."
        } else if status.stringValue.hasPrefix("No open file") {
            status.stringValue = ""
        }
        updateButtons()
        if !hasRows, form.window.isVisible { announceSummary() }
    }

    private func updateButtons() {
        let row = selectedRow
        showButton.isEnabled = row != nil
        compareButton.isEnabled = !busy && row?.offersCompare == true
        keepBothButton.isEnabled = !busy && row?.offersKeepBoth == true
        reloadButton.isEnabled = !busy && row?.offersReload == true
        refreshButton.isEnabled = !busy && !rows.isEmpty
        table.toolTip = row?.path
    }

    private func announceSummary() {
        let text =
            rows.isEmpty
            ? "No open file has changed on disk."
            : (rows.count == 1
                ? "1 changed file is waiting for review." : "\(rows.count) changed files are waiting for review.")
        status.stringValue = rows.isEmpty ? text : status.stringValue
        Announce.say(text, from: form.window)
    }

    /// Runs one action only after a fresh check of that document, and only when the action is
    /// still offered. A row that went stale is corrected in place; the document keeps its edits.
    private func perform(_ action: @escaping (ExternalFileObservation) -> Void, for row: Row, label: String) {
        guard !busy, let document = document(row.id) else {
            stale()
            return
        }
        guard document.windowForSheet?.attachedSheet == nil else {
            status.stringValue = "Finish the open sheet for this document first."
            return
        }
        let token = session
        busy = true
        updateButtons()
        document.externalFile.check(prioritized: true) { [weak self, weak document] in
            guard let self, self.session == token, self.form.window.isVisible else { return }
            self.busy = false
            guard let document, document.isOpen else {
                self.stale()
                return
            }
            let fresh = document.externalFile
            let offered: Bool
            switch label {
            case "compare": offered = fresh.offersComparison
            case "keepBoth": offered = fresh.offersKeepingBoth
            default: offered = fresh.actionTitle != nil
            }
            guard offered else {
                self.stale()
                return
            }
            guard document.windowForSheet?.attachedSheet == nil else {
                self.busy = false
                self.status.stringValue = "Finish the open sheet for this document first."
                self.updateButtons()
                return
            }
            self.refresh()
            action(fresh)
        }
    }

    private func stale() {
        busy = false
        refresh()
        status.stringValue = "That file is no longer waiting for review. The list is up to date."
        Announce.say(status.stringValue, from: form.window)
        updateButtons()
    }

    @objc private func showSelected() {
        guard let row = selectedRow, let document = document(row.id), let pane = document.presentation else {
            stale()
            return
        }
        // The tab takes the keyboard; the queue stays open behind it without becoming key.
        pane.host.activate(pane)
    }

    @objc private func compareSelected() {
        guard let row = selectedRow else { return }
        perform({ $0.compare(nil) }, for: row, label: "compare")
    }

    @objc private func keepBothSelected() {
        guard let row = selectedRow else { return }
        perform({ $0.keepBoth() }, for: row, label: "keepBoth")
    }

    @objc private func reloadSelected() {
        guard let row = selectedRow else { return }
        perform({ $0.reload(nil) }, for: row, label: "reload")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let value = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "conflictQueue.document": text = value.title
        case "conflictQueue.file": text = value.path
        default: text = value.notice
        }
        let label = NSTextField(labelWithString: text)
        label.identifier = NSUserInterfaceItemIdentifier(
            column.identifier.rawValue + "." + value.id.rawValue.uuidString)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        label.setAccessibilityLabel(text)
        if column.identifier.rawValue == "conflictQueue.file" { label.textColor = .secondaryLabelColor }
        return label
    }

    /// Counts down the asynchronous checks of a Refresh so the list updates once, at the end.
    @MainActor private final class Counter {
        private var remaining: Int
        private let done: () -> Void
        init(_ count: Int, done: @escaping () -> Void) {
            remaining = count
            self.done = done
        }
        func reached() {
            remaining -= 1
            guard remaining <= 0 else { return }
            done()
        }
    }
}
