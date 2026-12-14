// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// A private working copy. No EventKit request or journal write until the person
/// leaves this form to choose a list. DS-41–45, DS-52, DS-70–74, DS-95–97, DS-107.
@MainActor final class ReminderReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Draft {
        var title: String
        var line: Int?
        var included: Bool
        var details: ReminderDetails?
        let sourceSentence: String?

        init(title: String, line: Int? = nil, sourceSentence: String? = nil) {
            self.title = title
            self.line = line
            self.sourceSentence = sourceSentence
            included = sourceSentence == nil
        }
    }

    private final class Checklist: NSTableView {
        var toggle: (() -> Void)?
        override func keyDown(with event: NSEvent) {
            if event.charactersIgnoringModifiers == " ",
                event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            {
                toggle?()
            } else {
                super.keyDown(with: event)
            }
        }
    }

    let form: FormPanel
    private let suggestions: Bool
    private lazy var caption = NSTextField(labelWithString: "")
    private lazy var sentence = NSTextView()
    private let table = Checklist()
    private let count = AnnouncingLabel(labelWithString: "")
    private let due = NSButton(checkboxWithTitle: "Due", target: nil, action: nil)
    private let timed = NSButton(checkboxWithTitle: "Include time", target: nil, action: nil)
    private let date = NSDatePicker()
    private let priority = NSPopUpButton()
    private let link = NSButton(
        checkboxWithTitle: "Include the full path on this Mac in a link that may sync or be shared", target: nil,
        action: nil)
    private lazy var title = form.field("Title", value: "", identifier: "reminders.title")
    private lazy var notes = form.field("Notes", value: "", identifier: "reminders.notes")
    private let priorities = [0, 1, 5, 9]
    private var drafts: [Draft]
    private var current = -1
    private let file: URL?
    private var accepted: [Draft]?

    init(_ drafts: [Draft], file: URL?) {
        self.drafts = drafts
        self.file = file
        suggestions = drafts.contains { $0.sourceSentence != nil }
        form = FormPanel(
            title: "Review Reminders", identifier: "reminders.review",
            size: suggestions ? NSSize(width: 720, height: 650) : NSSize(width: 660, height: 510))
        super.init()
    }

    func present(parent: NSWindow?, scope: String) async -> [Draft]? {
        guard !drafts.isEmpty, parent?.attachedSheet == nil else { return nil }
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 600, height: suggestions ? 600 : 470)
        let source = NSTextField(labelWithString: scope)
        source.lineBreakMode = .byTruncatingMiddle
        source.toolTip = scope
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(source)
        if suggestions {
            form.note(
                Strings.text(
                    "reminders.suggestions.note",
                    "Suggestions use English phrases and may miss or misread tasks. Check each one before choosing a list."
                ))
        }
        count.identifier = .init("reminders.count")
        form.add(count)
        let include = NSTableColumn(identifier: .init("include"))
        include.title = "Include"
        include.width = 74
        include.resizingMask = []
        table.addTableColumn(include)
        let item = NSTableColumn(identifier: .init("item"))
        item.title = "Reminder"
        item.resizingMask = .autoresizingMask
        table.addTableColumn(item)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = false
        table.rowHeight = 28
        table.setAccessibilityLabel(
            suggestions ? Strings.text("reminders.suggestions.table", "Suggested reminders") : "Reminders to send")
        table.setAccessibilityHelp("Select a row to edit it. Press Space to include or exclude it.")
        table.toggle = { [weak self] in
            guard let self, self.current >= 0 else { return }
            self.toggle(self.current)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        if suggestions { addSourceSentence() }
        for field in [title, notes] {
            field.usesSingleLineMode = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        date.datePickerStyle = .textFieldAndStepper
        date.calendar = Calendar(identifier: .gregorian)
        date.setAccessibilityLabel("Reminder due date and optional time")
        priority.addItems(withTitles: ["No Priority", "High", "Medium", "Low"])
        priority.setAccessibilityLabel("Reminder priority")
        due.setAccessibilityLabel("Set a due date for this reminder")
        timed.setAccessibilityLabel("Include a due time for this reminder")
        for control in [due, timed, link, priority, date] {
            control.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        }
        for button in [due, timed] {
            button.target = self
            button.action = #selector(updateDate)
        }
        let fields = NSStackView(views: [due, date, timed, NSView(), priority])
        fields.spacing = 10
        form.add(fields)
        if file != nil { form.add(link) }
        let cancel = form.button("Cancel", identifier: "reminders.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        let next = form.button("Choose List…", identifier: "reminders.next") { [weak self] in self?.finish() }
        if !suggestions { next.keyEquivalent = "\r" }
        let review: [NSView] = suggestions ? [table, sentence] : [table]
        form.cycleTab(
            through: review + [title, notes, due, date, timed, priority] + (file == nil ? [] : [link]) + [cancel, next])
        table.dataSource = self
        table.delegate = self
        table.reloadData()
        select(0)
        updateCount()
        form.window.initialFirstResponder = table
        return await withCheckedContinuation { continuation in
            form.onClose = { [weak self] in continuation.resume(returning: self?.accepted) }
            form.show(parent: parent)
        }
    }

    private func addSourceSentence() {
        form.add(caption)
        sentence.identifier = .init("reminders.source")
        sentence.setAccessibilityLabel(Strings.text("reminders.suggestions.sentence", "Source sentence"))
        sentence.isRichText = false
        sentence.isEditable = false
        sentence.isSelectable = true
        sentence.writingToolsBehavior = .none
        sentence.isAutomaticLinkDetectionEnabled = false
        sentence.isAutomaticDataDetectionEnabled = false
        sentence.font = .preferredFont(forTextStyle: .body)
        sentence.textContainerInset = NSSize(width: 6, height: 6)
        sentence.isVerticallyResizable = true
        sentence.isHorizontallyResizable = false
        sentence.autoresizingMask = [.width]
        sentence.textContainer?.widthTracksTextView = true
        let box = NSScrollView()
        box.borderType = .bezelBorder
        box.hasVerticalScroller = true
        box.documentView = sentence
        form.add(box)
        box.heightAnchor.constraint(equalToConstant: 76).isActive = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { drafts.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let draft = drafts[row]
        if column?.identifier.rawValue == "include" {
            let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(clicked(_:)))
            button.state = draft.included ? .on : .off
            button.tag = row
            button.setAccessibilityLabel("Include reminder \(row + 1)")
            return button
        }
        let prefix = draft.line.map { "Line \($0) — " } ?? ""
        let sample = String(draft.title.prefix(180))
        let label = NSTextField(labelWithString: prefix + (suggestions ? "\u{2068}\(sample)\u{2069}" : sample))
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    @objc private func clicked(_ button: NSButton) {
        if suggestions { table.selectRowIndexes([button.tag], byExtendingSelection: false) }
        toggle(button.tag)
    }
    private func toggle(_ row: Int) {
        drafts[row].included.toggle()
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        updateCount()
    }
    private func updateCount() {
        let n = drafts.lazy.filter(\.included).count
        if suggestions {
            count.stringValue = String(
                format: Strings.text(
                    "reminders.suggestions.count",
                    "%@ of %@ included. Select a row to edit it. Press Space to include or exclude it."),
                Strings.number(n), Strings.number(drafts.count))
        } else {
            count.stringValue = "\(n) of \(drafts.count) selected. Select a row to edit it. Space toggles inclusion."
        }
        form.setActionEnabled("reminders.next", n > 0)
    }

    @objc private func updateDate() {
        date.isEnabled = due.state == .on
        timed.isEnabled = date.isEnabled
        date.datePickerElements = timed.state == .on ? [.yearMonthDay, .hourMinute] : [.yearMonthDay]
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard drafts.indices.contains(row), row != current else { return }
        if current >= 0 { saveCurrent() }
        select(row)
    }
    private func select(_ row: Int) {
        current = row
        let draft = drafts[row], details = draft.details
        if suggestions {
            form.clearValidation()
            caption.stringValue =
                draft.line.map {
                    String(
                        format: Strings.text("reminders.suggestions.source", "Source sentence • Line %@"),
                        Strings.number($0))
                } ?? Strings.text("reminders.suggestions.sentence", "Source sentence")
            sentence.setAccessibilityHelp(caption.stringValue)
            sentence.string = draft.sourceSentence ?? ""
            sentence.setSelectedRange(NSRange(location: 0, length: 0))
            sentence.scrollToBeginningOfDocument(nil)
        }
        title.stringValue = draft.title
        notes.stringValue = details?.notes ?? ""
        priority.selectItem(at: priorities.firstIndex(of: details?.priority ?? 0) ?? 0)
        due.state = details?.due == nil ? .off : .on
        timed.state = details?.due?.hour == nil ? .off : .on
        date.dateValue = details?.due?.date ?? Date()
        link.state = details?.link == nil ? .off : .on
        link.isEnabled = sourceLink != nil
        link.toolTip = sourceLink?.absoluteString
        link.setAccessibilityHelp(link.toolTip)
        updateDate()
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }
    private var sourceLink: URL? {
        guard let file, let line = drafts[current].line,
            let text = TextOpenRequest.link(to: file, line: line, column: 1)
        else { return nil }
        return URL(string: text)
    }

    private func saveCurrent() {
        var details = ReminderDetails()
        if due.state == .on {
            let calendar = Calendar(identifier: .gregorian)
            let keys: Set<Calendar.Component> =
                timed.state == .on ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
            var components = calendar.dateComponents(keys, from: date.dateValue)
            components.calendar = calendar
            if timed.state == .on { components.timeZone = calendar.timeZone }
            details.due = components
        }
        details.priority = priorities[priority.indexOfSelectedItem]
        details.notes = notes.stringValue.isEmpty ? nil : notes.stringValue
        if link.state == .on { details.link = sourceLink }
        drafts[current].details = details == ReminderDetails() ? nil : details
        drafts[current].title = title.stringValue
        table.reloadData(forRowIndexes: [current], columnIndexes: [1])
    }

    private func finish() {
        guard current >= 0, form.commitEditing() else { return }
        saveCurrent()
        for (index, draft) in drafts.enumerated() where draft.included {
            let blank = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if suggestions && blank {
                select(index)
                form.showValidation(
                    AutomationError.invalid(
                        Strings.text("reminders.suggestions.titleRequired", "Enter a title for this reminder.")),
                    field: title)
                return
            }
            if blank || draft.title.utf8.count > SizePolicy.standard.reminderItem {
                select(index)
                form.showValidation(ReminderConnectorError.invalidRow(number: index + 1), field: title)
                return
            }
            if (draft.details?.notes?.utf8.count ?? 0) > SizePolicy.standard.reminderItem {
                select(index)
                form.showValidation(AutomationError.invalid("Shorten these notes to 1 MiB or less."), field: notes)
                return
            }
            if draft.details?.isValid == false {
                select(index)
                form.showValidation(ReminderConnectorError.invalidDetails(number: index + 1), field: date)
                return
            }
        }
        let selected = drafts.filter(\.included)
        guard !selected.isEmpty else { return }
        // Only the explicitly reviewed title and details cross the suggestion review boundary.
        accepted =
            suggestions
            ? selected.map { draft in
                var reviewed = Draft(title: draft.title)
                reviewed.details = draft.details
                return reviewed
            } : selected
        form.close()
    }
}

/// DS-41–44, DS-52, DS-70–73, DS-97, DS-107. Occurrences stay independent, even
/// when every outgoing field matches. No store, receipt or editor access in this form.
@MainActor package final class PreviousExportReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let form = FormPanel(
        title: Strings.text("reminders.previous.title", "Review Previous Exports"), identifier: "reminders.previous",
        size: NSSize(width: 760, height: 570))
    private let rows: [String]
    private let details: [ReminderDetails?]
    private let history: ReminderExportHistory
    private let destination: String
    private let table = NSTableView()
    private let count = AnnouncingLabel(labelWithString: "")
    private let summary = NSTextView()
    private let acknowledge = NSButton(
        checkboxWithTitle: Strings.text(
            "reminders.previous.acknowledge",
            "I understand that export history is incomplete and I may send duplicates."),
        target: nil, action: nil)
    private var included = IndexSet()
    private var accepted: IndexSet?

    package init(rows: [String], details: [ReminderDetails?], history: ReminderExportHistory, destination: String) {
        self.rows = rows
        self.details = details
        self.history = history
        self.destination = destination
        super.init()
    }

    package func present(parent: NSWindow?) async -> IndexSet? {
        guard !rows.isEmpty, rows.count == details.count, rows.count == history.matches.count,
            parent?.attachedSheet == nil, form.acceptsActions, !form.window.isVisible, !Task.isCancelled
        else { return nil }
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 660, height: 520)
        let list = NSTextField(
            labelWithString: String(
                format: Strings.text("reminders.previous.list", "Reminders list — %@"), "\u{2068}\(destination)\u{2069}"
            ))
        list.identifier = .init("reminders.previous.list")
        list.font = .preferredFont(forTextStyle: .headline)
        list.lineBreakMode = .byTruncatingMiddle
        list.toolTip = destination
        list.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(list)
        form.note(
            Strings.text(
                "reminders.previous.help",
                "Export History on this Mac may differ from Reminders. Check uncertain results in Reminders before sending again. Editor Undo can’t remove reminders."
            ))
        count.identifier = .init("reminders.previous.count")
        form.add(count)
        for index in rows.indices where !history.matches[index].hasHistory { included.insert(index) }
        addTable()
        addSummary()
        var controls: [NSView] = [table, summary]
        if history.incomplete {
            acknowledge.identifier = .init("reminders.previous.acknowledge")
            acknowledge.target = self
            acknowledge.action = #selector(updateCount)
            acknowledge.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            form.add(acknowledge)
            controls.append(acknowledge)
        }
        let cancel = form.button("Cancel", identifier: "reminders.previous.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        let send = form.button(Strings.text("reminders.previous.send", "Send"), identifier: "reminders.previous.send") {
            [weak self] in
            guard let self, self.canSend else { return }
            self.accepted = self.included
            self.form.close()
        }
        FormPanel.cycleTab(in: form.window, through: controls + [cancel, send], includeDescendants: true)
        let cycle = form.window.localKeyDown
        form.window.localKeyDown = { [weak self] event in
            if cycle?(event) == true { return true }
            guard let self, let responder = self.form.window.firstResponder else { return false }
            if event.keyCode == 36 || event.keyCode == 76 { return true }
            guard event.charactersIgnoringModifiers == " ",
                event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return false }
            if responder === self.table {
                if !event.isARepeat { self.toggle(self.table.selectedRow) }
                return true
            }
            if let button = responder as? NSButton, button.isEnabled {
                if !event.isARepeat { button.performClick(nil) }
                return true
            }
            return false
        }
        table.dataSource = self
        table.delegate = self
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        showDetails(0)
        updateCount()
        form.window.initialFirstResponder = table
        return await withCheckedContinuation { continuation in
            form.onClose = { [weak self] in continuation.resume(returning: self?.accepted) }
            form.show(parent: parent)
        }
    }

    private func addTable() {
        table.identifier = .init("reminders.previous.table")
        table.setAccessibilityLabel(Strings.text("reminders.previous.table", "Reminders and previous exports"))
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.allowsEmptySelection = false
        table.rowHeight = 28
        let choice = NSTableColumn(identifier: .init("choice"))
        choice.title = Strings.text("reminders.previous.choice", "Send or Skip")
        choice.width = 118
        choice.resizingMask = []
        table.addTableColumn(choice)
        let item = NSTableColumn(identifier: .init("item"))
        item.title = Strings.text("reminders.previous.item", "Reminder")
        item.resizingMask = .autoresizingMask
        table.addTableColumn(item)
        let results = NSTableColumn(identifier: .init("results"))
        results.title = Strings.text("reminders.previous.results", "Previous Exports")
        results.width = 235
        results.resizingMask = []
        table.addTableColumn(results)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
    }

    private func addSummary() {
        summary.identifier = .init("reminders.previous.details")
        summary.setAccessibilityLabel(
            Strings.text("reminders.previous.details", "Previous exports and reminder details"))
        summary.isRichText = false
        summary.isEditable = false
        summary.isSelectable = true
        summary.writingToolsBehavior = .none
        summary.isAutomaticLinkDetectionEnabled = false
        summary.isAutomaticDataDetectionEnabled = false
        summary.font = .preferredFont(forTextStyle: .body)
        summary.textContainerInset = NSSize(width: 6, height: 6)
        summary.isVerticallyResizable = true
        summary.isHorizontallyResizable = false
        summary.autoresizingMask = [.width]
        summary.textContainer?.widthTracksTextView = true
        let box = NSScrollView()
        box.borderType = .bezelBorder
        box.hasVerticalScroller = true
        box.documentView = summary
        form.add(box)
        box.heightAnchor.constraint(equalToConstant: 140).isActive = true
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    package func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let match = history.matches[row]
        if column?.identifier.rawValue == "choice" {
            let title =
                match.hasHistory
                ? Strings.text("reminders.previous.again", "Send Again")
                : Strings.text("reminders.previous.send", "Send")
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(clicked(_:)))
            button.state = included.contains(row) ? .on : .off
            button.tag = row
            button.setAccessibilityLabel(
                String(
                    format: Strings.text("reminders.previous.row", "%@, reminder %@"), title, Strings.number(row + 1)))
            button.setAccessibilityHelp(results(row))
            return button
        }
        let value: String
        if column?.identifier.rawValue == "item" {
            let sample = String(rows[row].unicodeScalars.prefix(180))
            value = "\(Strings.number(row + 1)).  \u{2068}\(sample)\u{2069}"
        } else {
            value = results(row).replacingOccurrences(of: "\n", with: " • ")
        }
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = value
        return label
    }

    @objc private func clicked(_ button: NSButton) {
        table.selectRowIndexes([button.tag], byExtendingSelection: false)
        toggle(button.tag)
        form.window.makeFirstResponder(table)
    }

    private func toggle(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        if included.contains(row) { included.remove(row) } else { included.insert(row) }
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        updateCount()
    }

    private var canSend: Bool {
        !included.isEmpty && (!history.incomplete || acknowledge.state == .on)
    }

    @objc private func updateCount() {
        count.stringValue = String(
            format: Strings.text(
                "reminders.previous.count", "%@ of %@ selected. Press Space to change a choice. Uncheck to skip."),
            Strings.number(included.count), Strings.number(rows.count))
        form.setActionEnabled("reminders.previous.send", canSend)
    }

    private func results(_ row: Int) -> String {
        let match = history.matches[row]
        guard match.hasHistory else { return Strings.text("reminders.previous.none", "No match found") }
        func totals(_ outcomes: ReminderExportHistory.Outcomes) -> String {
            let values = [
                (outcomes.uncertain, Strings.text("reminders.previous.uncertain", "%@ uncertain")),
                (outcomes.confirmed, Strings.text("reminders.previous.confirmed", "%@ confirmed")),
                (outcomes.failed, Strings.text("reminders.previous.failed", "%@ failed")),
                (outcomes.pending, Strings.text("reminders.previous.pending", "%@ pending"))
            ]
            return values.filter { $0.0 > 0 }.map { String(format: $0.1, Strings.number($0.0)) }.joined(separator: ", ")
        }
        let exact = totals(match.exact), similar = totals(match.similar)
        var lines: [String] = []
        if !exact.isEmpty {
            lines.append(String(format: Strings.text("reminders.previous.exact", "Exact match — %@"), exact))
        }
        if !similar.isEmpty {
            lines.append(String(format: Strings.text("reminders.previous.similar", "Title only — %@"), similar))
        }
        return lines.joined(separator: "\n")
    }

    package func tableViewSelectionDidChange(_ notification: Notification) {
        if rows.indices.contains(table.selectedRow) { showDetails(table.selectedRow) }
    }

    private func showDetails(_ row: Int) {
        var lines = [results(row), "\u{2068}\(rows[row])\u{2069}"]
        if let fields = details[row] {
            if let due = fields.due, let day = due.date {
                let zone = due.timeZone ?? due.calendar?.timeZone ?? .current
                let style = Date.FormatStyle(
                    date: .abbreviated, time: due.hour == nil ? .omitted : .shortened,
                    calendar: Calendar(identifier: .gregorian), timeZone: zone)
                let value = day.formatted(style) + (due.hour == nil ? "" : " (\(zone.identifier))")
                lines.append(String(format: Strings.text("reminders.previous.due", "Due %@"), value))
            }
            if let priority = [1: "High priority", 5: "Medium priority", 9: "Low priority"][fields.priority] {
                lines.append(priority)
            }
            if let link = fields.link { lines.append(link.absoluteString) }
            if let notes = fields.notes {
                lines.append(
                    String(format: Strings.text("reminders.previous.notes", "Notes — %@"), "\u{2068}\(notes)\u{2069}"))
            }
        }
        summary.string = lines.joined(separator: "\n")
        summary.setSelectedRange(NSRange(location: 0, length: 0))
        summary.scrollToBeginningOfDocument(nil)
    }
}
