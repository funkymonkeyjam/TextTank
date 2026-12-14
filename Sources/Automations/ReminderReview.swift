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
