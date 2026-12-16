// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-41–44, DS-52, DS-67, DS-70–74, DS-97, DS-100, DS-107.
/// Browsing does not include an item. Return only indexes into the reviewed snapshot.
@MainActor package final class PortableToolsReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let form: FormPanel
    private let rows: [PortableTools.Row]
    private let importing: Bool
    private let table = NSTableView()
    private let count = AnnouncingLabel(labelWithString: "")
    private let details = NSTextView()
    private let previous = NSButton(
        title: Strings.text("portable.review.previous", "Previous Page"), target: nil, action: nil)
    private let next = NSButton(title: Strings.text("portable.review.next", "Next Page"), target: nil, action: nil)
    private let position = AnnouncingLabel(labelWithString: "")
    private let pager = NSStackView()
    private var pages = [NSRange]()
    private var page = 0
    private var preview: NSString = ""
    private var included = Set<Int>()
    private var accepted: Set<Int>?

    package init(rows: [PortableTools.Row], importing: Bool) {
        self.rows = rows
        self.importing = importing
        let title =
            importing
            ? Strings.text("portable.review.import", "Import Snippets and Automations")
            : Strings.text("portable.review.export", "Export Snippets and Automations")
        form = FormPanel(title: title, identifier: "portable.review", size: NSSize(width: 760, height: 580))
        super.init()
    }

    package func present(parent: NSWindow) async -> Set<Int>? {
        guard !rows.isEmpty, form.acceptsActions, !form.window.isVisible, parent.attachedSheet == nil, !Task.isCancelled
        else { return nil }
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 660, height: 510)
        let heading = NSTextField(labelWithString: form.window.title)
        heading.font = .preferredFont(forTextStyle: .headline)
        form.add(heading)
        form.note(
            importing
                ? Strings.text(
                    "portable.review.addHelp",
                    "Copies never run on import. Choose lists locally. Shortcuts and tests stay private. Remove copies in Manage Snippets or Manage Automations."
                )
                : Strings.text(
                    "portable.review.saveHelp",
                    "Check snippet text and rule parameters for private information. Save to a new file. Reminders lists, shortcuts and test cases stay on this Mac."
                ))
        count.identifier = .init("portable.review.count")
        form.add(count)
        addPreviews()
        let cancel = form.button("Cancel", identifier: "portable.review.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        let action =
            importing
            ? Strings.text("portable.review.add", "Add Copies") : Strings.text("portable.review.save", "Export…")
        let accept = form.button(action, identifier: "portable.review.accept") { [weak self] in
            guard let self, !self.included.isEmpty, self.missingRow == nil else { return }
            self.accepted = self.included
            self.form.close()
        }
        configureKeyboard(cancel, accept)
        table.dataSource = self
        table.delegate = self
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        if pages.isEmpty { showDetails(0) }
        updateCount()
        form.window.initialFirstResponder = table
        let result: Set<Int>? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                form.onClose = { [weak self] in continuation.resume(returning: self?.accepted) }
                form.show(parent: parent)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.form.close() }
        }
        return Task.isCancelled ? nil : result
    }

    private func configureKeyboard(_ cancel: NSButton, _ accept: NSButton) {
        let window = form.window
        FormPanel.cycleTab(
            in: window, through: [table, details, previous, next, cancel, accept], includeDescendants: true)
        let cycle = window.localKeyDown
        window.localKeyEquivalent = { event in event.keyCode == 36 || event.keyCode == 76 }
        window.localKeyDown = { [weak self] event in
            if cycle?(event) == true || event.keyCode == 36 || event.keyCode == 76 { return true }
            guard let self, event.charactersIgnoringModifiers == " ",
                event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return false }
            let focus = self.form.window.firstResponder
            if focus === self.table {
                if !event.isARepeat { self.toggle(self.table.selectedRow) }
                return true
            }
            if let button = focus as? NSButton, button.isEnabled {
                if !event.isARepeat { button.performClick(nil) }
                return true
            }
            return false
        }
    }

    private func addPreviews() {
        table.identifier = .init("portable.review.table")
        table.setAccessibilityLabel(form.window.title)
        table.setAccessibilityHelp(
            Strings.text("portable.review.browse", "Select a row to review it. Press Space to change its checkbox."))
        table.rowHeight = 28
        table.allowsEmptySelection = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        func column(_ key: String, _ title: String, fixed: CGFloat? = nil) {
            let item = NSTableColumn(identifier: .init(key))
            item.title = title
            item.width = fixed ?? 170
            item.resizingMask = fixed == nil ? .autoresizingMask : []
            table.addTableColumn(item)
        }
        column("choice", Strings.text("portable.review.choice", "Include"), fixed: 106)
        column("kind", Strings.text("portable.review.kind", "Kind"), fixed: 114)
        column("name", Strings.text("portable.review.name", "Name"))
        if importing { column("copy", Strings.text("portable.review.copy", "Name on This Mac")) }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        details.identifier = .init("portable.review.details")
        details.setAccessibilityLabel(Strings.text("portable.review.details", "Snippet text or automation rules"))
        details.isRichText = false
        details.isEditable = false
        details.isSelectable = true
        details.writingToolsBehavior = .none
        details.isAutomaticLinkDetectionEnabled = false
        details.isAutomaticDataDetectionEnabled = false
        details.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        details.textContainerInset = NSSize(width: 6, height: 6)
        details.isVerticallyResizable = true
        details.isHorizontallyResizable = false
        details.autoresizingMask = [.width]
        details.textContainer?.widthTracksTextView = true
        for view in [table, details] as [NSView] {
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.documentView = view
            form.add(scroll)
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 105).isActive = true
        }
        if let list = table.enclosingScrollView, let box = details.enclosingScrollView {
            box.heightAnchor.constraint(equalTo: list.heightAnchor).isActive = true
        }
        previous.identifier = .init("portable.review.previous")
        next.identifier = .init("portable.review.next")
        for button in [previous, next] {
            button.target = self
            button.action = #selector(turnPage(_:))
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            pager.addArrangedSubview(button)
        }
        pager.addArrangedSubview(position)
        form.add(pager)
    }

    package func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    package func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        if column?.identifier.rawValue == "choice" {
            let title =
                importing
                ? Strings.text("portable.review.addCopy", "Add Copy")
                : Strings.text("portable.review.include", "Include")
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(clicked(_:)))
            button.tag = row
            button.state = included.contains(row) ? .on : .off
            button.isEnabled = item.issue == nil
            button.setAccessibilityLabel(
                String(
                    format: Strings.text("portable.review.row", "%@, %@, row %@"), title, item.name,
                    Strings.number(row + 1)))
            button.setAccessibilityHelp(item.issue ?? (importing ? item.proposedName : item.kind))
            return button
        }
        let value: String
        switch column?.identifier.rawValue {
        case "kind": value = item.kind
        case "copy" where item.issue != nil: value = "—"
        case "copy": value = item.proposedName
        default: value = item.name
        }
        let field = NSTextField(labelWithString: value)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = value
        if column?.identifier.rawValue == "copy", item.conflict, item.issue == nil {
            field.font = .preferredFont(forTextStyle: .headline)
            field.setAccessibilityLabel(String(format: Strings.text("portable.review.renamed", "Renamed — %@"), value))
        }
        let cell = NSTableCellView()
        cell.addSubview(field)
        cell.textField = field
        field.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    @objc private func clicked(_ sender: NSButton) {
        table.selectRowIndexes([sender.tag], byExtendingSelection: false)
        toggle(sender.tag)
        form.window.makeFirstResponder(table)
    }

    private func toggle(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        if let issue = rows[row].issue {
            Announce.say(issue, from: form.window)
            return
        }
        if !included.insert(row).inserted { included.remove(row) }
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        updateCount()
    }

    private var missingRow: Int? {
        for index in rows.indices where included.contains(index) {
            if let missing = rows[index].requiredRows.first(where: { !included.contains($0) }) {
                return missing
            }
        }
        return nil
    }

    private func updateCount() {
        if let missing = missingRow {
            count.stringValue = String(
                format: Strings.text(
                    "rules.missingRow", "Include linked row %@ or uncheck the automation that uses it."),
                Strings.number(missing + 1))
            form.setActionEnabled("portable.review.accept", false)
            return
        }
        count.stringValue = String(
            format: Strings.text(
                "portable.review.count", "%@ of %@ included. Press Space to change a choice. Uncheck to skip."),
            Strings.number(included.count), Strings.number(rows.count))
        form.setActionEnabled("portable.review.accept", !included.isEmpty)
    }

    package func tableViewSelectionDidChange(_ notification: Notification) {
        guard rows.indices.contains(table.selectedRow) else { return }
        showDetails(table.selectedRow)
    }

    private func showDetails(_ row: Int) {
        // Bound text layout even when an entire large rule is on one line.
        preview = rows[row].detail as NSString
        pages.removeAll(keepingCapacity: true)
        var start = 0
        while start < preview.length {
            var end = min(preview.length, start + 8192)
            if end < preview.length, (0xd800...0xdbff).contains(preview.character(at: end - 1)) { end -= 1 }
            pages.append(NSRange(location: start, length: end - start))
            start = end
        }
        pager.isHidden = pages.count <= 1
        page = 0
        showPage()
    }

    @objc private func turnPage(_ sender: NSButton) {
        let target = page + (sender === next ? 1 : -1)
        guard pages.indices.contains(target) else { return }
        page = target
        showPage()
        form.window.makeFirstResponder(details)
    }

    private func showPage() {
        details.string = pages.isEmpty ? "" : preview.substring(with: pages[page])
        details.setSelectedRange(NSRange(location: 0, length: 0))
        details.scrollToBeginningOfDocument(nil)
        previous.isEnabled = page > 0
        next.isEnabled = page + 1 < pages.count
        if pages.count > 1 {
            position.stringValue = String(
                format: Strings.text("portable.review.page", "Page %@ of %@"), Strings.number(page + 1),
                Strings.number(pages.count))
        }
    }
}
