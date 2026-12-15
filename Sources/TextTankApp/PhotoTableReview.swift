// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

extension EditorWindowController {
    @objc func recognizePhotoTable(_ sender: Any?) {
        guard matchesSourceContext(sender), canExtractScreenshotText, let parent = hostWindow,
            let target = PasteInsertion(self, markdown: false)
        else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.png, .jpeg]
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.canDownloadUbiquitousContents = false
        picker.canResolveUbiquitousConflicts = false
        picker.resolvesAliases = false
        picker.prompt = Strings.text("photoTable.choose", "Recognize Table")
        picker.message = Strings.text(
            "photoTable.message", "Choose a local PNG or JPEG of one table to review on this Mac.")
        picker.beginSheetModal(for: parent) { [weak self, weak parent] reply in
            guard reply == .OK, let file = picker.url, let self, let parent, self.hostWindow === parent else { return }
            guard target.isCurrent, self.screenshotSourceAvailable, parent.attachedSheet == nil,
                NSApp.modalWindow == nil
            else {
                self.showTransientStatus(FormFailure.documentChanged.localizedDescription)
                return
            }
            PhotoTableReview(self, target).show(in: parent) { try await PhotoTable.read(file) }
        }
    }
}

// Configure the field editor at focus, before AppKit processes the first keystroke.
private final class PhotoValueField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PhotoValueCell.self }
        set { super.cellClass = newValue }
    }
}

private final class PhotoValueCell: NSTextFieldCell {
    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let result = super.setUpFieldEditorAttributes(textObj)
        guard let editor = result as? NSTextView else { return result }
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.inlinePredictionType = .no
        editor.writingToolsBehavior = .none
        return result
    }
}

/// DS-41–45, 60–67, 70–74, 90, 107. The correction field edits the selected
/// coordinate, never the source. The original image remains available for inspection.
@MainActor final class PhotoTableReview: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    weak var owner: EditorWindowController?
    let target: PasteInsertion
    let form = FormPanel(
        title: Strings.text("photoTable.title", "Recognize Table"), identifier: "photoTable.review",
        size: NSSize(width: 760, height: 610))
    let table = NSTableView()
    let format = NSPopUpButton()
    let column = NSPopUpButton()
    let header = NSButton(
        checkboxWithTitle: Strings.text("photoTable.header", "Use First Row as Header"), target: nil, action: nil)
    let status = AnnouncingLabel(wrappingLabelWithString: "")
    let picture = NSImageView()
    let correction: NSTextField = PhotoValueField(string: "")
    private var job: Task<Void, Never>?
    private(set) var result: PhotoTable?
    private var position: (Int, Int)?
    init(_ owner: EditorWindowController, _ target: PasteInsertion) {
        self.owner = owner
        self.target = target
        super.init()
    }

    func show(in parent: NSWindow, recognize: @escaping @Sendable () async throws -> PhotoTable) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 600, height: 510)
        form.window.isRestorable = false
        status.stringValue = Strings.text("photoTable.busy", "Reading the table on this Mac…")
        status.setAccessibilityLabel(Strings.text("photoTable.status", "Table recognition"))
        form.add(status)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.setAccessibilityLabel(Strings.text("photoTable.image", "Original table photo"))
        picture.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        form.add(picture)
        picture.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder
        table.identifier = .init("photoTable.grid")
        table.setAccessibilityLabel(
            Strings.text("photoTable.grid", "Recognized rows. Choose a row and column to edit a cell."))
        table.rowHeight = 28
        table.allowsColumnReordering = false
        table.allowsEmptySelection = false
        table.target = self
        table.action = #selector(click)
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let balance = scroll.heightAnchor.constraint(equalTo: picture.heightAnchor)
        balance.priority = .defaultHigh
        balance.isActive = true
        column.target = self
        column.action = #selector(selectCell)
        column.identifier = .init("photoTable.column")
        column.setAccessibilityLabel(Strings.text("photoTable.chooseColumn", "Column to edit"))
        format.addItems(withTitles: ["Markdown", "TSV"])
        format.selectItem(at: target.isMarkdown ? 0 : 1)
        format.target = self
        format.action = #selector(updateFormat)
        format.identifier = .init("photoTable.output")
        format.setAccessibilityLabel(Strings.text("photoTable.output", "Output format"))
        header.identifier = .init("photoTable.header")
        header.state = .on
        form.add(NSStackView(views: [column, format, header, NSView()]))
        form.field(
            Strings.text("photoTable.edit", "Cell value"), control: correction, identifier: "photoTable.value")
        correction.delegate = self
        correction.isAutomaticTextCompletionEnabled = false
        form.note(
            Strings.text(
                "photoTable.note",
                "“Check” flags blank, numeric or uncertain cells. Verify all cells. TSV keeps every row and spreadsheet apps may run formulas."
            ))
        let cancel = form.button(Strings.text("screenshot.stop", "Stop"), identifier: "photoTable.cancel", cancel: true)
        { [weak self] in self?.form.close() }
        let replacing = owner?.activeEditor.selectionStart != owner?.activeEditor.selectionEnd
        let insert = form.button(
            replacing
                ? Strings.text("excerpts.replace", "Replace Selection") : Strings.text("excerpts.insert", "Insert"),
            identifier: "photoTable.insert"
        ) { [weak self] in self?.commit() }
        for control in [column, format, header, correction, insert] as [NSControl] { control.isEnabled = false }
        form.cycleTab(through: [table, column, correction, format, header, insert, cancel])
        form.window.initialFirstResponder = cancel
        form.onClose = { [weak self, weak parent, weak editor = owner?.activeEditor] in
            self?.job?.cancel()
            if let owner = self?.owner, owner.isActiveTab, owner.isPresented, let parent, let editor,
                owner.activeEditor === editor,
                editor.window === parent, parent.attachedSheet == nil, owner.viewMode != .preview,
                EditorLifetime.isOpen(editor)
            {
                parent.makeFirstResponder(editor.rotorTextView)
            }
        }
        form.show(parent: parent)
        job = Task { [weak self, weak cancel, weak insert] in
            do {
                let grid = try await recognize()
                guard let self, !Task.isCancelled, self.form.acceptsActions, self.form.window.sheetParent != nil else {
                    return
                }
                guard self.target.isCurrent, self.owner?.screenshotSourceAvailable == true else {
                    throw FormFailure.documentChanged
                }
                self.result = grid
                self.picture.image = NSImage(cgImage: grid.image, size: .zero)
                for i in grid.rows[0].indices {
                    let title = String(format: Strings.text("photoTable.column", "Column %ld"), i + 1)
                    let col = NSTableColumn(identifier: .init(String(i)))
                    col.title = title
                    col.width = 155
                    self.table.addTableColumn(col)
                    self.column.addItem(withTitle: title)
                }
                self.column.isEnabled = true
                self.format.isEnabled = true
                self.correction.isEnabled = true
                self.updateFormat()
                self.table.reloadData()
                self.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                self.selectCell()
                insert?.isEnabled = true
                self.form.window.makeFirstResponder(self.table)
            } catch {
                guard !Task.isCancelled else { return }
                self?.status.stringValue = error.localizedDescription
            }
            let title = Strings.text("form.cancel", "Cancel")
            cancel?.title = title
            cancel?.setAccessibilityLabel(title)
            cancel?.cell?.setAccessibilityLabel(title)
        }
    }

    @objc private func updateFormat() { header.isEnabled = format.indexOfSelectedItem == 0 }
    @objc private func click() {
        if table.clickedColumn >= 0 {
            column.selectItem(at: table.clickedColumn)
            selectCell()
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) { selectCell() }
    @objc private func selectCell() {
        let r = table.selectedRow, c = column.indexOfSelectedItem
        guard let result, result.rows.indices.contains(r), result.rows[r].indices.contains(c) else { return }
        let cell = result.rows[r][c]
        position = (r, c)
        correction.stringValue = cell.value
        let label = String(format: Strings.text("photoTable.coordinate", "Row %ld, column %ld"), r + 1, c + 1)
        correction.setAccessibilityLabel(label)
        correction.cell?.setAccessibilityLabel(label)
        status.stringValue = String(
            format: Strings.text("photoTable.original", "%@ · Original reading: %@"), label,
            cell.original.isEmpty
                ? Strings.text("photoTable.empty", "Empty")
                : String(cell.original.prefix(60)) + (cell.original.count > 60 ? "…" : ""))
        table.scrollColumnToVisible(c)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { result?.rows.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let result, let tableColumn, let c = Int(tableColumn.identifier.rawValue) else { return nil }
        let cell = result.rows[row][c]
        let text =
            cell.uncertain && cell.correction == nil
            ? String(format: Strings.text("photoTable.check", "Check · %@"), cell.value) : cell.value
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        label.setAccessibilityLabel(
            String(format: Strings.text("photoTable.label", "Row %ld, column %ld, %@"), row + 1, c + 1, text))
        return label
    }
    func controlTextDidChange(_ notification: Notification) {
        guard let (r, c) = position else { return }
        guard (correction.currentEditor() as? NSTextInputClient)?.hasMarkedText() != true else { return }
        do {
            try result?.correct(row: r, column: c, value: correction.stringValue)
            form.clearValidation()
        } catch {
            let prior = result?.rows[r][c].value ?? ""
            correction.stringValue = prior
            correction.currentEditor()?.string = prior
            form.showValidation(error, field: correction)
            return
        }
        table.reloadData(forRowIndexes: IndexSet(integer: r), columnIndexes: IndexSet(integer: c))
    }
    private func commit() {
        guard form.acceptsActions, let owner, let parent = owner.hostWindow, form.window.sheetParent === parent,
            form.window.attachedSheet == nil, let result
        else { return }
        guard target.isCurrent, owner.screenshotSourceAvailable else {
            form.showValidation(FormFailure.documentChanged)
            return
        }
        guard !((correction.currentEditor() as? NSTextInputClient)?.hasMarkedText() ?? false) else { return }
        do {
            let markdown = format.indexOfSelectedItem == 0
            let text = try result.output(markdown: markdown, header: header.state == .on, newline: target.newline)
            let output = markdown ? target.tableInsertion(text) : text
            guard let output else { throw FormFailure.documentChanged }
            guard output.utf8.count <= ScreenshotRecognition.maximumTextBytes else { throw PhotoTable.Failure.text }
            try target.apply(output, undo: Strings.text("photoTable.undo", "Insert Recognized Table"))
            form.close()
        } catch { form.showValidation(error) }
    }
}
