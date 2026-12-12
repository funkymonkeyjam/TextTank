// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

extension EditorWindowController {
    var reviewableTable: DelimitedTable? {
        guard isActiveTab, isPresented, !statusClosed, !isRetired, !host.isMutatingGroups,
            !CompareCommandScope.blocksWorkspace, viewMode != .source, previewKind?.format == .delimited,
            let doc = document as? TextDocument, doc.isOpen, !doc.isHeldForQuit, !doc.hasPendingRelocation,
            let preview = previewCoordinator, preview.isCurrent, let surface = preview.pane.tablePresenter,
            !surface.scrollView.isHidden, let table = surface.table, table.rowCount > 0,
            !table.isTruncated, table.diagnosticCount == 0
        else { return nil }
        return table
    }

    var canReviewTable: Bool { hostWindow?.attachedSheet == nil && reviewableTable != nil }

    func matchesReviewTable(_ sender: Any?) -> Bool {
        guard let source = (sender as? NSMenuItem)?.representedObject as? UUID else { return true }
        return previewCoordinator?.pane.tableContextID == source
    }

    @objc func reviewTable(_ sender: Any?) {
        guard matchesReviewTable(sender), canReviewTable, let table = reviewableTable,
            let doc = document as? TextDocument,
            let window = hostWindow
        else { return }
        TableReviewSheet(self, document: doc, table: table).begin(in: window)
    }
}

/// The sheet owns an immutable parse and an index into it. The underlying Preview keeps
/// its own selection, Find results and scroll map in source order.
@MainActor
final class TableReviewSheet: NSObject, NSTableViewDataSource, NSOpenSavePanelDelegate, NSSearchFieldDelegate,
    NSWindowDelegate
{
    static var title: String { Strings.text("table.review.command", "Review Table…") }
    private weak var tab: EditorWindowController?
    private weak var editor: TTEditor?
    private weak var document: TextDocument?
    private let epoch: UInt
    private let revision: UInt
    private let format: FileFormat
    private let url: URL?
    private let table: DelimitedTable
    private(set) var result: TableReview?
    private var task: Task<Void, Never>?
    private var generation = 0
    let sheet = ToolPanel(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 510),
        styleMask: [.titled, .resizable])
    let grid = NSTableView()
    let filter = NSSearchField()
    let header = NSButton(
        checkboxWithTitle: Strings.text("table.review.header", "Keep First Row as Header"), target: nil, action: nil)
    let literal = NSButton(
        checkboxWithTitle: Strings.text("table.review.literal", "Prefix Flagged Values with an Apostrophe"),
        target: nil, action: nil)
    let primary = NSPopUpButton()
    let secondary = NSPopUpButton()
    let firstOrder = NSPopUpButton()
    let secondOrder = NSPopUpButton()
    let sample = NSTextField(labelWithString: "")
    let report = AnnouncingLabel(wrappingLabelWithString: "")
    let message = AnnouncingLabel(wrappingLabelWithString: "")
    let apply = NSButton()
    let export = NSButton()
    let copyButton = NSButton()
    private let close = NSButton()
    private var inputs: [NSControl] { [filter, header, primary, secondary, firstOrder, secondOrder, literal] }

    init(_ tab: EditorWindowController, document: TextDocument, table: DelimitedTable) {
        self.tab = tab
        self.table = table
        self.document = document
        editor = tab.activeEditor
        epoch = document.loadEpoch
        format = document.format
        url = document.fileURL
        revision = tab.activeEditor.revision
        super.init()
        layout()
    }

    private var current: Bool {
        guard let tab, let document, let editor, let parent = sheet.sheetParent else { return false }
        return tab.hostWindow === parent && tab.document === document && tab.activeEditor === editor
            && document.loadEpoch == epoch && document.format == format && document.fileURL == url
            && editor.revision == revision && tab.reviewableTable != nil
    }

    func begin(in window: NSWindow) {
        let previous = window.firstResponder as? NSView
        window.beginSheet(sheet) { [self, weak previous, weak window] _ in
            cancelWork()
            if let window, tab?.isActiveTab == true, let previous, previous.window === window {
                window.makeFirstResponder(previous)
            }
        }
        sheet.makeFirstResponder(filter)
        refresh()
    }

    private func layout() {
        sheet.title = String(
            format: Strings.text("table.review.title", "Review Table in %@"), document?.displayName ?? "")
        sheet.isReleasedWhenClosed = false
        sheet.contentMinSize = NSSize(width: 640, height: 480)
        filter.placeholderString = Strings.text("table.review.search", "Filter rows by cell text")
        filter.setAccessibilityLabel(filter.placeholderString)
        filter.delegate = self
        let columns = (0..<table.columnCount).map(PreviewTablePresenter.columnTitle)
        let orders = [
            Strings.text("table.review.az", "Text A to Z"), Strings.text("table.review.za", "Text Z to A"),
            Strings.text("table.review.small", "Number, lowest first"),
            Strings.text("table.review.large", "Number, highest first")
        ]
        primary.addItems(withTitles: [Strings.text("table.review.original", "Source order")] + columns)
        secondary.addItems(withTitles: [Strings.text("table.review.none", "None")] + columns)
        for order in [firstOrder, secondOrder] { order.addItems(withTitles: orders) }
        let sort = Strings.text("table.review.by", "Sort by")
        let then = Strings.text("table.review.then", "Then by")
        primary.setAccessibilityLabel(sort)
        secondary.setAccessibilityLabel(then)
        firstOrder.setAccessibilityLabel(Strings.text("table.review.first", "First sort order"))
        secondOrder.setAccessibilityLabel(Strings.text("table.review.second", "Second sort order"))
        for control in [primary, secondary, firstOrder, secondOrder] {
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        for control in [header, primary, secondary, firstOrder, secondOrder] {
            control.target = self
            control.action = #selector(refresh)
        }
        literal.target = self
        literal.action = #selector(changePrefix)
        literal.toolTip = Strings.text(
            "table.review.help", "Applies only to Copy and Export. Other apps may show the apostrophe.")
        let scroller = NSScrollView()
        scroller.hasVerticalScroller = true
        scroller.hasHorizontalScroller = true
        scroller.borderType = .bezelBorder
        scroller.autohidesScrollers = true
        grid.dataSource = self
        grid.usesAlternatingRowBackgroundColors = true
        grid.allowsColumnReordering = false
        grid.columnAutoresizingStyle = .noColumnAutoresizing
        grid.setAccessibilityLabel(Strings.text("table.review.grid", "Visible rows in preview order"))
        for (i, title) in ([Strings.text("preview.table.lineColumn", "Line")] + columns).enumerated() {
            let column = NSTableColumn(identifier: .init(String(i)))
            column.title = title
            column.width = i == 0 ? 60 : 140
            column.isEditable = false
            grid.addTableColumn(column)
        }
        scroller.documentView = grid
        func button(_ b: NSButton, _ label: String, _ action: Selector) {
            b.title = label
            b.bezelStyle = .rounded
            b.target = self
            b.action = action
        }
        button(close, Strings.text("table.review.close", "Close"), #selector(endReview))
        close.keyEquivalent = "\u{1b}"
        button(copyButton, Strings.text("table.review.copy", "Copy Visible Rows"), #selector(copyRows))
        button(export, Strings.text("table.review.export", "Export Visible Rows…"), #selector(saveRows))
        button(apply, Strings.text("table.review.apply", "Apply Sort to Source"), #selector(applySort))
        apply.toolTip = Strings.text(
            "table.review.applyHelp",
            "Clear the filter to reorder the whole document. Undo restores the original order.")
        func row(_ views: [NSView]) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 8
            return stack
        }
        let hint = NSTextField(
            wrappingLabelWithString: Strings.text(
                "table.review.hint",
                "Numbers may convert dates, remove leading zeros or evaluate formulas. For Copy or Export, an added apostrophe may appear in the destination."
            ))
        hint.textColor = .secondaryLabelColor
        sample.lineBreakMode = .byTruncatingTail
        sample.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let actions = row([apply, NSView(), copyButton, export, close])
        let sorting = row([
            NSTextField(labelWithString: sort), primary, firstOrder, NSTextField(labelWithString: then), secondary,
            secondOrder
        ])
        let stack = NSStackView(views: [
            row([filter, header]), sorting, report, scroller, sample, hint, literal, message, actions
        ])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = sheet.contentView!
        content.addSubview(stack)
        for view in stack.arrangedSubviews where view !== literal {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        for label in [report, message, hint] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            scroller.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)
        ])
        sheet.initialFirstResponder = filter
        sheet.delegate = self
        FormPanel.cycleTab(
            in: sheet,
            through: [
                filter, header, primary, firstOrder, secondary, secondOrder, grid, literal, apply, copyButton, export,
                close
            ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { result?.rows.count ?? 0 }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard let result, result.rows.indices.contains(row),
            let column = tableColumn.flatMap({ Int($0.identifier.rawValue) })
        else { return nil }
        let index = result.rows[row]
        if column == 0 { return Strings.number(table.rowLines[index]) }
        return PreviewTableFind.displayedCellText(
            TableReview.exportValue(table.cell(row: index, column: column - 1), literal: literal.state == .on))
    }

    @objc private func changePrefix() {
        grid.reloadData()
        showExamples()
        if let result { showCounts(result) }
    }

    private func showExamples() {
        let examples: [String] =
            result?.samples.map { item in
                let address = String(
                    format: Strings.text("table.review.address", "Line %1$@, column %2$@"),
                    Strings.number(table.rowLines[item.row]), PreviewTablePresenter.columnTitle(item.column))
                let literalText = TableReview.exportValue(
                    table.cell(row: item.row, column: item.column), literal: literal.state == .on)
                let snippet = String(literalText.unicodeScalars.prefix(24)).map {
                    $0.isNewline || $0 == "\t" ? "⏎" : $0
                }
                return String(format: Strings.text("table.review.example", "%1$@  %2$@"), address, String(snippet))
            } ?? []
        sample.stringValue =
            examples.isEmpty
            ? ""
            : String(
                format: Strings.text("table.review.examples", "Check   %@"),
                examples.joined(separator: "    ·    "))
        sample.toolTip = sample.stringValue
        sample.isHidden = examples.isEmpty
    }

    func controlTextDidChange(_ obj: Notification) { refresh() }

    private func cancelWork() {
        generation += 1
        task?.cancel()
        task = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        endReview()
        return false
    }

    @objc func endReview() {
        guard sheet.attachedSheet == nil else { return }
        cancelWork()
        sheet.sheetParent?.endSheet(sheet)
    }

    private func enableActions(_ enabled: Bool) {
        copyButton.isEnabled = enabled && result?.rows.isEmpty == false
        export.isEnabled = copyButton.isEnabled
        apply.isEnabled = enabled && result?.canApplySort == true && editor?.readOnly == false
    }

    private func busy(_ value: Bool) {
        inputs.forEach { $0.isEnabled = !value }
        let sorted = primary.indexOfSelectedItem > 0
        firstOrder.isEnabled = !value && sorted
        secondary.isEnabled = !value && sorted
        secondOrder.isEnabled = !value && sorted && secondary.indexOfSelectedItem > 0
        enableActions(!value)
    }

    @objc func refresh() {
        cancelWork()
        let ticket = generation
        result = nil
        showExamples()
        grid.deselectAll(nil)
        grid.reloadData()
        busy(false)
        let query = filter.stringValue
        let keep = header.state == .on
        var keys = [TableReview.Sort]()
        for (column, order) in [(primary, firstOrder), (secondary, secondOrder)] {
            let index = column.indexOfSelectedItem - 1
            guard index >= 0 else { break }
            keys.append(
                .init(
                    column: index, numeric: order.indexOfSelectedItem >= 2,
                    descending: order.indexOfSelectedItem % 2 == 1))
        }
        report.stringValue = Strings.text("table.review.working", "Reviewing rows…")
        message.stringValue = ""
        let sorts = keys
        task = Task { [weak self, table] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                let worker = Task.detached(priority: .userInitiated) {
                    try TableReview.build(table, filter: query, header: keep, sorts: sorts)
                }
                let review = try await withTaskCancellationHandler(
                    operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let self, generation == ticket else { return }
                guard current else { return stale() }
                show(review)
            } catch {
                guard let self, generation == ticket else { return }
                report.stringValue =
                    (error as? TableReview.Failure) == .invalidSort
                    ? Strings.text("table.review.repeat", "Choose different columns for the two sorts.")
                    : Strings.text(
                        "table.review.limit",
                        "Use up to 256 characters in the filter and 64 KiB per cell. Check the table for null characters."
                    )
            }
        }
    }

    private func show(_ review: TableReview) {
        result = review
        showExamples()
        for (index, column) in grid.tableColumns.dropFirst().enumerated() {
            let title = PreviewTablePresenter.columnTitle(index)
            let name =
                review.header && table.rowCount > 0
                ? String(table.cell(row: 0, column: index).prefix(48).map { $0.isNewline || $0 == "\t" ? " " : $0 })
                : ""
            column.title =
                name.isEmpty ? title : String(format: Strings.text("table.review.column", "%1$@ · %2$@"), title, name)
            column.headerToolTip = column.title
        }
        grid.reloadData()
        if !review.rows.isEmpty { grid.scrollRowToVisible(0) }
        report.stringValue = String(
            format: Strings.text(
                "table.review.counts", "Rows shown %1$@ of %2$@  ·  Hidden %3$@  ·  Cells to check %4$@"),
            Strings.number(review.rows.count), Strings.number(table.rowCount), Strings.number(review.hiddenCount),
            Strings.number(review.riskCount))
        showCounts(review)
        enableActions(true)
    }

    private func showCounts(_ review: TableReview) {
        let counts = review.riskCounts
        message.stringValue = String(
            format: Strings.text(
                "table.review.risks",
                "Leading zeros %1$@  ·  Possible dates %2$@  ·  Formula-like %3$@  ·  Multiline %4$@"),
            Strings.number(counts[.leadingZero, default: 0]), Strings.number(counts[.date, default: 0]),
            Strings.number(counts[.formula, default: 0]), Strings.number(counts[.multiline, default: 0]))
    }

    private func stale() {
        cancelWork()
        busy(true)
        message.stringValue = Strings.text(
            "table.review.stale", "The document changed. Close this review and open it again.")
    }

    @objc private func copyRows() {
        guard let board = RuntimeEnvironment.current.generalPasteboard() else { return }
        let change = board.changeCount
        performWork({ review, table, literal in try review.export(table, literal: literal) }) { owner, text in
            guard board.changeCount == change else {
                owner.message.stringValue = Strings.text(
                    "table.review.clipChanged", "The clipboard changed. Copy again to replace it.")
                return
            }
            board.clearContents()
            owner.message.stringValue =
                board.setString(text, forType: .string)
                ? Strings.text("table.review.copied", "Copied the visible rows as tab-separated text.")
                : Strings.text("table.review.copyError", "Couldn’t copy the rows. Try Export Visible Rows.")
        }
    }

    @objc private func saveRows() {
        guard current, result?.rows.isEmpty == false else { return stale() }
        let panel = NSSavePanel()
        panel.title = Strings.text("table.review.saveTitle", "Export Visible Rows")
        panel.nameFieldStringValue = Strings.text("table.review.filename", "Visible Rows.tsv")
        panel.allowedContentTypes = [.tabSeparatedText]
        panel.message = Strings.text("table.review.new", "Choose a new filename. Existing files are kept.")
        panel.delegate = self
        panel.beginSheetModal(for: sheet) { [weak self, weak panel] response in
            guard response == .OK, let url = panel?.url else { return }
            self?.writeRows(to: url)
        }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let panel = sender as? NSSavePanel, let directory = panel.directoryURL else { return filename }
        let name = filename.lowercased().hasSuffix(".tsv") ? filename : filename + ".tsv"
        var statInfo = stat()
        if lstat(directory.appendingPathComponent(name).path, &statInfo) == 0 {
            panel.message = Strings.text("table.review.exists", "That file already exists. Choose a different name.")
            return nil
        }
        return filename
    }

    func writeRows(to url: URL) {
        guard current else { return stale() }
        do {
            let directory = try PrivateFileStore.captureMissingOutputDirectory(for: url)
            performWork({ review, table, literal in
                let data = try Data(review.export(table, literal: literal).utf8)
                return try PrivateFileStore.prepareOutput(
                    data, to: url, expectedTarget: .missing, expectedDirectory: directory,
                    isCancelled: { Task.isCancelled })
            }) { owner, staged in
                try staged.commit(requireMissing: true)
                owner.message.stringValue = String(
                    format: Strings.text("table.review.saved", "Saved the visible rows in %@."), url.lastPathComponent)
            }
        } catch {
            message.stringValue = Strings.text(
                "table.review.destination", "Couldn’t create that file. Choose a new filename in a writable folder.")
        }
    }

    @objc func applySort() {
        guard current, let editor, result?.canApplySort == true, !editor.readOnly else { return stale() }
        let source = editor.utf8Data
        let format = self.format
        performWork({ review, table, _ in
            let text = try review.sortedSource(source, table: table)
            _ = try FileCodec.encode(text, format: format)
            return text
        }) { owner, text in
            guard let editor = owner.editor, !editor.readOnly,
                (owner.tab?.hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
                (try? editor.requireWritable()) != nil
            else { return owner.stale() }
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor,
                reason: Strings.text("table.review.macro", "Sorting a table is not recorded in macros."))
            let name = editor.exchangeNextUndoName(Strings.text("table.review.undo", "Sort Table"))
            let edit = TTTextEdit(range: TTByteRange(location: 0, length: source.count), text: text)
            let changed = editor.applyEdits([edit], expectedRevision: owner.revision, expectedLength: source.count)
            _ = editor.exchangeNextUndoName(name)
            finish?(changed)
            if changed { owner.endReview() } else { owner.stale() }
        }
    }

    private func performWork<T: Sendable>(
        _ operation: @escaping @Sendable (TableReview, DelimitedTable, Bool) throws -> T,
        finish: @escaping @MainActor (TableReviewSheet, T) throws -> Void
    ) {
        guard current, let result, !result.rows.isEmpty, filter.isEnabled else { return }
        cancelWork()
        let ticket = generation
        let prefix = literal.state == .on
        busy(true)
        message.stringValue = Strings.text("table.review.preparing", "Preparing rows…")
        let worker = Task.detached(priority: .userInitiated) { [table] in try operation(result, table, prefix) }
        task = Task { [weak self] in
            do {
                let output = try await withTaskCancellationHandler(
                    operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let self, generation == ticket else { return }
                guard current else { return stale() }
                busy(false)
                try finish(self, output)
            } catch {
                guard let self, generation == ticket else { return }
                busy(false)
                message.stringValue = Strings.text(
                    "table.review.error", "Couldn’t finish safely. Check the table size, row endings and destination.")
            }
        }
    }
}
