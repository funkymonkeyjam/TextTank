// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// 033 Recovery review. Lists the recovery drafts found at launch beside the saved file each one
/// is a draft of, with the dates and the current state of that file, and opens a read-only
/// comparison from the prompt. Nothing here recovers, discards or writes either version: the
/// draft stays until the person chooses Recover or Discard in the launch prompt.
@MainActor final class RecoveryReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum FileState: Equatable {
        case checking, same, differs, missing, unknown, unreadable(String)
    }
    struct Row {
        let header: RecoveryHeader
        let name: String
        let path: String?
        var state: FileState = .checking
    }
    private let form = FormPanel(
        title: "Recovery Review", identifier: "recoveryReview", size: NSSize(width: 760, height: 420))
    private let table = NSTableView()
    private let status = RecoveryStatusLabel(wrappingLabelWithString: "")
    private let compareButton = NSButton(title: "Compare with Saved File…", target: nil, action: nil)
    private let recoverButton = NSButton(title: "Recover Selected", target: nil, action: nil)
    private var rows: [Row]
    private var inspection: Task<Void, Never>?
    private let recover: (RecoveryHeader) -> Void
    private var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }
    var onClose: (() -> Void)?

    init(headers: [RecoveryHeader], recover: @escaping (RecoveryHeader) -> Void) {
        rows = headers.map { header in
            Row(
                header: header,
                name: SnapshotLabel.name(originalURL: header.originalURL, diskCopyName: header.diskCopyName),
                path: header.originalURL.flatMap { URL(string: $0)?.path })
        }
        self.recover = recover
        super.init()
    }

    var isVisible: Bool { form.window.isVisible }

    func show() {
        build()
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.inspection?.cancel()
            self?.inspection = nil
            self?.onClose?()
        }
        refresh()
        form.show()
        form.window.makeFirstResponder(table)
        inspectSavedFiles()
    }

    private func build() {
        guard form.body.arrangedSubviews.isEmpty else { return }
        form.note(
            "Each draft is shown with the saved file it came from. Comparing never changes either copy, and recovering still opens a new unsaved document."
        )
        for (column, title, width) in [
            ("document", "Recovered Draft", CGFloat(250)), ("recovered", "Recovered", CGFloat(150)),
            ("file", "Saved File", CGFloat(300))
        ] {
            let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("recoveryReview." + column))
            value.title = title
            value.width = width
            value.minWidth = 110
            table.addTableColumn(value)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 24
        table.identifier = NSUserInterfaceItemIdentifier("recoveryReview.list")
        table.setAccessibilityLabel("Recovery drafts and their saved files")
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        status.identifier = NSUserInterfaceItemIdentifier("recoveryReview.status")
        form.add(status)
        compareButton.target = self
        compareButton.action = #selector(compareSelected)
        compareButton.identifier = NSUserInterfaceItemIdentifier("recoveryReview.compare")
        compareButton.setAccessibilityLabel("Compare the recovered draft with its saved file without changing either")
        recoverButton.target = self
        recoverButton.action = #selector(recoverSelected)
        recoverButton.identifier = NSUserInterfaceItemIdentifier("recoveryReview.recover")
        recoverButton.setAccessibilityLabel("Open the selected recovered draft as a new unsaved document")
        let actions = NSStackView(views: [compareButton, recoverButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        form.add(actions)
        form.button("Done", identifier: "recoveryReview.done", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [table, compareButton, recoverButton])
        form.window.initialFirstResponder = table
    }

    private func refresh() {
        let selectedHeader = selected?.header.id
        table.reloadData()
        if let selectedHeader, let index = rows.firstIndex(where: { $0.header.id == selectedHeader }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if !rows.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        updateButtons()
    }

    private func updateButtons() {
        let row = selected
        compareButton.isEnabled = row?.path != nil && row?.state != .checking
        recoverButton.isEnabled = row != nil
        switch row?.state {
        case .missing:
            status.stringValue = "The saved file is missing. Recovering still opens the draft as a new document."
        case .differs:
            status.stringValue = "The draft and the saved file differ. Compare reviews both without changing either."
        case .same:
            status.stringValue = "The draft matches the saved file."
        case .unreadable(let reason):
            status.stringValue = "The saved file could not be read: " + reason
        case .unknown, .checking, .none:
            if status.stringValue.hasPrefix("The ") { status.stringValue = "" }
        }
    }

    /// The saved file is read once, off the main thread, to say whether it is missing or differs.
    /// Only a bounded local read is attempted; a cloud-only item is never downloaded.
    private func inspectSavedFiles() {
        inspection = Task { [weak self] in
            guard let self else { return }
            for index in self.rows.indices {
                if Task.isCancelled { return }
                let header = self.rows[index].header
                let state = await Self.inspectSavedFile(header)
                guard !Task.isCancelled, self.rows.indices.contains(index),
                    self.rows[index].header.id == header.id
                else { return }
                self.rows[index].state = state
                self.table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(0..<3))
                if self.table.selectedRow == index { self.updateButtons() }
            }
        }
    }

    nonisolated static func inspectSavedFile(_ header: RecoveryHeader) async -> FileState {
        guard let text = header.originalURL, let url = URL(string: text), url.isFileURL else { return .missing }
        // A version 1 header recorded the digest of its JSON record, not of the draft text, so it
        // cannot say whether the file matches; the comparison still can.
        guard header.schemaVersion >= 2, let digest = header.sha256 else { return .unknown }
        let path = url.path
        return await Task.detached {
            do {
                let read = try FileResidency.withoutDownloads {
                    try FileResidency.requireLocal(url)
                    return try WorkspaceStore.captureRegularFile(
                        url, maximumBytes: SizePolicy.standard.comparisonText)
                }
                // The draft is kept as UTF-8 text, so compare the saved file's decoded text with
                // it. A UTF-16 file with the same text matches the draft rather than differing.
                let decoded = try FileCodec.decode(read.data)
                return WorkspaceStore.fingerprint(Data(decoded.text.utf8)) == digest ? .same : .differs
            } catch {
                return FileManager.default.fileExists(atPath: path)
                    ? .unreadable(error.localizedDescription) : .missing
            }
        }.value
    }

    @objc private func compareSelected() {
        guard let row = selected, let path = row.path else { return }
        let url = URL(fileURLWithPath: path)
        guard row.state != .missing else {
            status.stringValue = "The saved file is missing, so there is nothing to compare it with."
            return
        }
        do {
            let snapshot = try TextDocument.recovery.load(listed: row.header)
            let bytes = Data(snapshot.text.utf8)
            let label = String((row.name + " — recovered draft, " + Self.when(row.header.savedAt)).prefix(240))
            let recovered = try TextSnapshot(
                bytes: bytes, source: .checkpoint(row.header.id), label: label, format: snapshot.format,
                inputScope: .comparison)
            Task { @MainActor [weak self] in
                guard let self, self.form.window.isVisible else { return }
                do {
                    let controller = try await EditorServices.current?.compare?.open(
                        original: .snapshot(recovered), modified: .file(url, encoding: row.header.format.encoding),
                        provenance: (.recoveryDraft, .savedDisk))
                    // Dismissing the review while the saved file was being read cancels its result.
                    if !self.form.window.isVisible { controller?.window?.close() }
                } catch {
                    if self.form.window.isVisible { TTAlert.present(error) }
                }
            }
        } catch {
            TTAlert.present(error)
        }
    }

    @objc private func recoverSelected() {
        guard let row = selected else { return }
        recover(row.header)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let value = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "recoveryReview.document": text = value.name
        case "recoveryReview.recovered": text = Self.when(value.header.savedAt)
        default:
            switch value.state {
            case .missing: text = "Missing — " + (value.path ?? "")
            case .same: text = "Matches the draft — " + (value.path ?? "")
            case .differs: text = "Differs from the draft — " + (value.path ?? "")
            case .unreadable: text = "Unreadable — " + (value.path ?? "")
            case .checking, .unknown: text = value.path ?? "No saved file"
            }
        }
        let label = NSTextField(labelWithString: text)
        label.identifier = NSUserInterfaceItemIdentifier(column.identifier.rawValue + "." + value.header.id.uuidString)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        label.setAccessibilityLabel(text)
        if column.identifier.rawValue != "recoveryReview.document" { label.textColor = .secondaryLabelColor }
        return label
    }

    private static func when(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Announces a changed status line once, like AnnouncingLabel, without a window guard.
final class RecoveryStatusLabel: NSTextField {
    override var stringValue: String {
        didSet {
            guard stringValue != oldValue, !stringValue.isEmpty else { return }
            Announce.say(stringValue, from: window)
        }
    }
}
