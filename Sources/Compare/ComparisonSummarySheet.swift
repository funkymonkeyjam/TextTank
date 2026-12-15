// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-44, 70–73, 90, 100. The table indexes the immutable comparison directly until
/// Summarize captures a bounded list. Neither selection belongs to the merge controller.
@MainActor final class ComparisonSummarySheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    let panel = ToolPanel(
        contentRect: NSRect(x: 0, y: 0, width: 720, height: 480), styleMask: [.titled, .resizable])
    let table = NSTableView()
    let detail = NSTextField(wrappingLabelWithString: "")
    let summarize = NSButton(title: Strings.text("comparison.summary.summarize", "Summarize"), target: nil, action: nil)
    let original = NSButton(
        title: Strings.text("comparison.summary.original", "Show Original"), target: nil, action: nil)
    let modified = NSButton(
        title: Strings.text("comparison.summary.modified", "Show Modified"), target: nil, action: nil)
    let back = NSButton(title: Strings.text("comparison.summary.back", "Back"), target: nil, action: nil)
    let cancelButton = NSButton(title: Strings.text("comparison.summary.cancel", "Cancel"), target: nil, action: nil)

    private let heading = NSTextField(labelWithString: "")
    private let projection: CompareProjection
    private let initialRow: Int
    private var results: [Int]?
    private var updating = false
    private var onFinish: ((Int?, CompareSide?) -> Void)?

    init(projection: CompareProjection, current: Int?, onFinish: @escaping (Int?, CompareSide?) -> Void) {
        self.projection = projection
        initialRow = current ?? 0
        self.onFinish = onFinish
        super.init()
        panel.title = Strings.text("comparison.summary.title", "Summarize Changes")
        panel.identifier = .init("comparison.summary")
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.contentMinSize = NSSize(width: 620, height: 390)
        panel.initialFirstResponder = table
        heading.font = .preferredFont(forTextStyle: .headline)
        detail.identifier = .init("comparison.summary.detail")
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.required, for: .vertical)
        table.identifier = .init("comparison.summary.changes")
        table.headerView = nil
        table.rowHeight = 44
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("comparison.summary.change"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        cancelButton.keyEquivalent = "\u{1b}"
        for (button, action) in [
            (back, #selector(chooseAgain)), (cancelButton, #selector(cancel)), (original, #selector(showSide(_:))),
            (modified, #selector(showSide(_:))), (summarize, #selector(review))
        ] {
            button.target = self
            button.action = action
            button.setAccessibilityLabel(Strings.formAction(button.title, scope: panel.title))
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        }
        let buttons = NSStackView(views: [back, NSView(), cancelButton, original, modified, summarize])
        let stack = NSStackView(views: [heading, scroll, detail, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = panel.contentView!
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        FormPanel.cycleTab(in: panel, through: [table, back, cancelButton, original, modified, summarize])
    }

    func present(on parent: NSWindow) {
        guard onFinish != nil, panel.sheetParent == nil else { return }
        guard parent.attachedSheet == nil, projection.changes.blocks.indices.contains(initialRow) else {
            cancel()
            return
        }
        populate(selecting: IndexSet(integer: initialRow))
        parent.beginSheet(panel) { [weak self] _ in self?.cancel() }
        panel.makeFirstResponder(table)
        table.scrollRowToVisible(initialRow)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results?.count ?? projection.changes.blocks.count }

    private func change(at row: Int) -> Int? {
        if let results { return results.indices.contains(row) ? results[row] : nil }
        return projection.changes.blocks.indices.contains(row) ? row : nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let index = change(at: row) else { return nil }
        let block = projection.changes.blocks[index]
        let title: String
        switch block.kind {
        case .insert: title = Strings.text("comparison.summary.rowAdded", "Change %@ • Added text")
        case .delete: title = Strings.text("comparison.summary.rowRemoved", "Change %@ • Removed text")
        case .modify: title = Strings.text("comparison.summary.rowModified", "Change %@ • Modified text")
        }
        let left =
            block.original.lower == block.original.upper
            ? Strings.text("comparison.summary.noOriginal", "No original lines.")
            : projection.lineDescription(block.original, side: .original, compact: true)
        let right =
            block.modified.lower == block.modified.upper
            ? Strings.text("comparison.summary.noModified", "No modified lines.")
            : projection.lineDescription(block.modified, side: .modified, compact: true)
        let id = NSUserInterfaceItemIdentifier("comparison.summary.row")
        let label =
            tableView.makeView(withIdentifier: id, owner: self) as? NSTextField
            ?? NSTextField(wrappingLabelWithString: "")
        label.identifier = id
        label.stringValue = String(format: "%@\n%@  %@", String(format: title, Strings.number(index + 1)), left, right)
        label.setAccessibilityLabel(label.stringValue)
        return label
    }

    private func populate(selecting rows: IndexSet) {
        updating = true
        let reviewing = results != nil
        back.isHidden = !reviewing
        original.isHidden = !reviewing
        modified.isHidden = !reviewing
        summarize.isHidden = reviewing
        summarize.keyEquivalent = reviewing ? "" : "\r"
        table.setAccessibilityLabel(
            reviewing
                ? Strings.text("comparison.summary.selected", "Selected changes")
                : Strings.text("comparison.summary.all", "Changes"))
        table.allowsEmptySelection = true
        table.deselectAll(nil)
        table.allowsMultipleSelection = !reviewing
        table.reloadData()
        table.selectRowIndexes(rows, byExtendingSelection: false)
        table.allowsEmptySelection = !reviewing
        updating = false
        updateSelection()
        if panel.sheetParent != nil {
            panel.makeFirstResponder(table)
            if let first = rows.first { table.scrollRowToVisible(first) }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !updating && onFinish != nil { updateSelection() }
    }

    private func updateSelection() {
        let count = table.numberOfSelectedRows
        summarize.isEnabled = results == nil && (1...100).contains(count)
        if let results {
            guard let index = change(at: table.selectedRow) else {
                original.isEnabled = false
                modified.isEnabled = false
                detail.stringValue = ""
                return
            }
            let block = projection.changes.blocks[index]
            original.isEnabled = block.original.lower < block.original.upper
            modified.isEnabled = block.modified.lower < block.modified.upper
            heading.stringValue = String(
                format: Strings.text("comparison.summary.position", "Summary %@ of %@"),
                Strings.number(table.selectedRow + 1), Strings.number(results.count))
            detail.stringValue = projection.summaryText(at: index)
        } else {
            original.isEnabled = false
            modified.isEnabled = false
            heading.stringValue = String(
                format: Strings.text("comparison.summary.count", "Select up to 100 changes • %@ selected"),
                Strings.number(count))
            detail.stringValue =
                count > 100
                ? Strings.text(
                    "comparison.summary.limit", "Select fewer changes to continue. You can review up to 100 at a time.")
                : Strings.text(
                    "comparison.summary.hint",
                    "Use Shift to select a range or Command-click individual changes. Summaries stay on this Mac and leave your merge selection unchanged."
                )
        }
        if panel.sheetParent != nil {
            Announce.say(results == nil && count <= 100 ? heading.stringValue : detail.stringValue, from: panel)
        }
    }

    @objc private func review() {
        guard onFinish != nil, results == nil, (1...100).contains(table.numberOfSelectedRows) else { return }
        results = Array(table.selectedRowIndexes)
        populate(selecting: IndexSet(integer: 0))
    }

    @objc private func chooseAgain() {
        guard onFinish != nil, let chosen = results else { return }
        results = nil
        populate(selecting: IndexSet(chosen))
    }

    @objc private func showSide(_ sender: NSButton) {
        guard results != nil, sender === original || sender === modified, sender.isEnabled,
            panel.sheetParent != nil, let index = change(at: table.selectedRow)
        else { return }
        let block = projection.changes.blocks[index]
        let range = sender === original ? block.original : block.modified
        guard range.lower < range.upper else { return }
        finish(index, sender === original ? .original : .modified)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    @objc func cancel() { finish(nil, nil) }

    private func finish(_ index: Int?, _ side: CompareSide?) {
        guard let callback = onFinish else { return }
        onFinish = nil
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
        panel.delegate = nil
        panel.close()
        callback(index, side)
    }
}
