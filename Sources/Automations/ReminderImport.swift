// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Read-only boundary. A second read verifies the exact snapshot before a draft can open.
@MainActor package protocol ReminderImportSource {
    func listsAfterConsent() async throws -> [ReminderDestination]
    func read(_ list: ReminderDestination) async throws -> [ImportedReminder]
    func validate(_ list: ReminderDestination) throws
}

@MainActor struct ReminderListReader: ReminderImportSource {
    let connector: RemindersConnector
    func listsAfterConsent() async throws -> [ReminderDestination] {
        do { try await connector.requestAccess() } catch { throw ReminderImportError.access }
        try Task.checkCancellation()
        return try connector.importLists()
    }
    func read(_ list: ReminderDestination) async throws -> [ImportedReminder] {
        try await connector.importItems(from: list)
    }
    func validate(_ list: ReminderDestination) throws { try connector.validateImport(list) }
}

enum ReminderChecklist {
    // Escape Markdown punctuation including @ for Daily Tasks. Never split a title into new tasks.
    static func line(_ item: ImportedReminder) -> String? {
        let title = item.title
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !title.unicodeScalars.contains(where: {
                $0.value < 32 || (127...159).contains($0.value) || (0x2028...0x202E).contains($0.value)
                    || (0x2066...0x2069).contains($0.value)
            })
        else { return nil }
        var bytes = Array((item.completed ? "- [x] " : "- [ ] ").utf8)
        for byte in title.utf8 {
            if PreviewByte.isPunctuation(byte) { bytes.append(92) }
            bytes.append(byte)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// DS-42–45, 52, 70–74, 95–97, 107. No preselection, export or journal. Browsing only changes detail.
@MainActor package final class ReminderImport: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let form = FormPanel(
        title: Strings.text("reminders.import.title", "Import a Reminders List"),
        identifier: "reminderImport", size: NSSize(width: 760, height: 640))
    private let begin: () -> ReminderImportSource
    private let current: () -> Bool
    private let draft: (String) -> Void
    private var source: ReminderImportSource?
    private var task: Task<Void, Never>?
    private let table = NSTableView()
    private let detail = NSTextView()
    private let preview = NSTextView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let include = NSButton(
        checkboxWithTitle: Strings.text("reminders.import.include", "Include This Reminder"), target: nil, action: nil)
    private weak var cancelControl: NSButton?
    private var lists: [ReminderDestination] = []
    private var list: ReminderDestination?
    private var items: [ImportedReminder] = []
    private var lines: [String?] = []
    private var included = IndexSet()

    package static func openDraft(_ text: String) {
        DocumentFactory.makeUntitled(populate: { doc in
            doc.editor.text = text
            doc.editor.setLineEndingMode(LineEnding.lf.nativeMode)
            _ = doc.applyLanguage("markdown", using: EditorServices.current?.languages)
        })
    }

    package init(
        begin: @escaping () -> ReminderImportSource, current: @escaping () -> Bool, draft: @escaping (String) -> Void
    ) {
        self.begin = begin
        self.current = current
        self.draft = draft
        super.init()
    }

    package func show(from parent: NSWindow, onClose: @escaping () -> Void) {
        guard form.acceptsActions, !form.window.isVisible, parent.attachedSheet == nil else { return }
        let focus = parent.firstResponder
        form.onClose = { [weak self, weak parent, weak focus] in
            self?.task?.cancel()
            if let parent, let view = focus as? NSView, view.window === parent { parent.makeFirstResponder(view) }
            onClose()
        }
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 660, height: 572)
        form.body.spacing = 8
        form.note(
            Strings.text(
                "reminders.import.disclose",
                "TextTank needs full access to show your Reminders lists and accounts. It reads titles and completion from the list you choose, including shared items, and checks again before creating a draft. Import skips notes and makes no changes in Reminders."
            ))
        table.identifier = .init("reminderImport.rows")
        table.setAccessibilityLabel(Strings.text("reminders.import.rows", "Reminders lists and items"))
        table.rowHeight = 26
        table.allowsColumnResizing = false
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for name in ["name", "state"] {
            let column = NSTableColumn(identifier: .init(name))
            column.width = name == "name" ? 420 : 175
            column.resizingMask = name == "name" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        let rows = NSScrollView()
        rows.borderType = .bezelBorder
        rows.hasVerticalScroller = true
        rows.documentView = table
        form.add(rows)
        let selected = scroll(detail, "detail", Strings.text("reminders.import.detail", "Selected list or reminder"))
        selected.heightAnchor.constraint(equalToConstant: 52).isActive = true
        form.add(selected)
        include.identifier = .init("reminderImport.include")
        include.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        include.target = self
        include.action = #selector(toggle)
        form.add(include)
        status.identifier = .init("reminderImport.status")
        form.add(status)
        let label = Strings.text("reminders.import.preview", "Markdown Preview")
        form.add(NSTextField(labelWithString: label))
        let output = scroll(preview, "preview", label)
        form.add(output)
        rows.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        output.heightAnchor.constraint(equalTo: rows.heightAnchor, constant: -25).isActive = true
        form.note(
            Strings.text(
                "reminders.import.recovery",
                "Only included titles go into a separate unsaved draft. TextTank may store it on this Mac for recovery. Markdown punctuation is escaped to keep titles literal."
            ))
        let cancel = form.button(
            Strings.text("form.cancel", "Cancel"), identifier: "reminderImport.cancel", cancel: true
        ) { [weak self] in self?.form.close() }
        let show = form.button(Strings.text("reminders.import.show", "Show Lists"), identifier: "reminderImport.show") {
            [weak self] in self?.loadLists()
        }
        let read = form.button(Strings.text("reminders.import.read", "Read List"), identifier: "reminderImport.read") {
            [weak self] in self?.loadItems()
        }
        let create = form.button(
            Strings.text("reminders.import.create", "Create Draft"), identifier: "reminderImport.create"
        ) { [weak self] in self?.create() }
        cancelControl = cancel
        form.cycleTab(through: [show, table, detail, read, include, preview, cancel, create])
        let cycle = form.window.localKeyDown
        form.window.localKeyDown = { [weak self] event in
            if cycle?(event) == true { return true }
            guard let self, event.keyCode == 49,
                event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                self.form.window.firstResponder === self.table, self.include.isEnabled
            else { return false }
            if !event.isARepeat { self.toggle() }
            return true
        }
        reset()
        status.stringValue = Strings.text(
            "reminders.import.start", "Choose Show Lists to begin. Nothing has been read.")
        form.window.initialFirstResponder = show
        form.show(parent: parent)
    }

    private func scroll(_ text: NSTextView, _ id: String, _ label: String) -> NSScrollView {
        text.identifier = .init("reminderImport." + id)
        text.setAccessibilityLabel(label)
        text.isEditable = false
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.writingToolsBehavior = .none
        text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        let view = NSScrollView()
        view.documentView = text
        view.hasVerticalScroller = true
        view.borderType = .bezelBorder
        return view
    }

    private func reset() {
        list = nil
        lists = []
        items = []
        lines = []
        included = []
        preview.string = ""
        table.deselectAll(nil)
        table.tableColumns[0].title = Strings.text("reminders.import.list", "List")
        table.tableColumns[1].title = Strings.text("reminders.import.account", "Account")
        table.reloadData()
        update()
    }

    private func update() {
        let row = table.selectedRow
        let idle = task == nil
        table.isEnabled = idle
        let browsing = list == nil
        form.setActionEnabled("reminderImport.show", idle)
        form.setActionEnabled("reminderImport.read", idle && browsing && lists.indices.contains(row))
        form.setActionEnabled("reminderImport.create", idle && !included.isEmpty)
        include.isEnabled = idle && lines.indices.contains(row) && lines[row] != nil
        include.state = included.contains(row) ? .on : .off
        if browsing, lists.indices.contains(row) {
            detail.string = listLabel(lists[row])
        } else {
            detail.string = lines.indices.contains(row) && lines[row] != nil ? items[row].title : ""
        }
    }

    private func listLabel(_ value: ReminderDestination) -> String { value.title + " — " + value.source }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard task == nil, form.acceptsActions else { return }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.task = nil
                if self.form.acceptsActions {
                    self.update()
                    self.form.window.makeFirstResponder(self.table)
                }
            }
            do {
                try self.check()
                try await work()
            } catch {
                guard self.form.acceptsActions, !Task.isCancelled else { return }
                self.reset()
                self.status.stringValue = (error as? ReminderImportError ?? .unavailable).localizedDescription
            }
        }
        update()
        status.stringValue = Strings.text("reminders.import.wait", "Waiting for Reminders. You can cancel at any time.")
        form.window.makeFirstResponder(cancelControl)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard form.acceptsActions, current(), form.window.sheetParent?.attachedSheet === form.window else {
            throw ReminderImportError.changed
        }
    }

    private func loadLists() {
        guard task == nil else { return }
        reset()
        perform { [weak self] in
            guard let self else { return }
            let reader = self.begin()
            let values = try await reader.listsAfterConsent()
            try self.check()
            self.source = reader
            self.lists = values
            self.table.reloadData()
            self.status.stringValue =
                values.isEmpty
                ? Strings.text("reminders.import.none", "No lists are available.")
                : Strings.text("reminders.import.choose", "Select one list, then choose Read List.")
        }
    }

    private func loadItems() {
        let row = table.selectedRow
        guard let source, list == nil, lists.indices.contains(row) else { return }
        let selected = lists[row]
        guard lists.filter({ listLabel($0) == listLabel(selected) }).count == 1 else {
            status.stringValue = Strings.text(
                "reminders.import.duplicate",
                "These lists have the same name and account. Rename one in Reminders before importing.")
            return
        }
        perform { [weak self] in
            let result = try await source.read(selected)
            guard let self else { return }
            try self.check()
            self.table.deselectAll(nil)
            self.list = selected
            self.items = result
            self.lines = result.map(ReminderChecklist.line)
            self.table.tableColumns[0].title = Strings.text("reminders.import.item", "Reminder")
            self.table.tableColumns[1].title = Strings.text("reminders.import.state", "Draft")
            self.table.reloadData()
            if !result.isEmpty { self.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
            self.refresh()
        }
    }

    @objc private func toggle() {
        let row = table.selectedRow
        guard task == nil, form.acceptsActions, lines.indices.contains(row), lines[row] != nil else { return }
        if included.contains(row) { included.remove(row) } else { included.insert(row) }
        table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 1))
        refresh()
        update()
    }

    private func refresh() {
        preview.string = included.compactMap { lines[$0] }.joined(separator: "\n")
        status.stringValue =
            items.isEmpty
            ? Strings.text("reminders.import.empty", "This list is empty.")
            : String(
                format: Strings.text(
                    "reminders.import.count",
                    "Included %@ · Omitted %@ (invalid %@). Press Space in the table to toggle a reminder."),
                Strings.number(included.count), Strings.number(items.count - included.count),
                Strings.number(lines.filter { $0 == nil }.count))
    }

    private func create() {
        guard let source, let list, !included.isEmpty else { return }
        let value = included.compactMap { lines[$0] }.joined(separator: "\n")
        guard !value.isEmpty, value.utf8.elementsEqual(preview.string.utf8) else {
            refresh()
            return
        }
        perform { [weak self] in
            let result = try await source.read(list)
            guard let self else { return }
            try self.check()
            guard result == self.items else { throw ReminderImportError.changed }
            try source.validate(list)
            self.form.close()
            if self.current() { self.draft(value) }
        }
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { list == nil ? lists.count : items.count }
    package func tableViewSelectionDidChange(_ notification: Notification) { update() }
    package func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let first = column?.identifier.rawValue == "name"
        let value: String
        if list == nil, lists.indices.contains(row) {
            value = first ? lists[row].title : lists[row].source
        } else if items.indices.contains(row) {
            if lines[row] == nil {
                value =
                    first
                    ? Strings.text("reminders.import.invalid", "Blank, multiline or unsupported title")
                    : Strings.text("reminders.import.skip", "Skipped")
            } else if first {
                value = items[row].title
            } else {
                value =
                    included.contains(row)
                    ? Strings.text("reminders.import.yes", "Included") : Strings.text("reminders.import.no", "Omitted")
            }
        } else {
            return nil
        }
        let field = NSTextField(labelWithString: value)
        if first, items.indices.contains(row), lines[row] != nil {
            let prefix =
                items[row].completed
                ? Strings.text("reminders.import.done", "Completed") : Strings.text("reminders.import.open", "Open")
            field.stringValue = prefix + " · " + value
        }
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }
}
