// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// Reviews an exact recovery draft and its inspected file without changing either one.
@MainActor final class RecoveryReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum FileState: Equatable, Sendable {
        case checking, same, differs, missing, unknown, unreadable(String)
    }
    struct OriginalStamp: Equatable, Sendable {
        let identity: FileSignature
        let digest: String
    }
    struct OriginalCapture: Sendable {
        let url: URL
        let stamp: OriginalStamp
        let textDigest: String
        let snapshot: TextSnapshot

        func validatePath() throws {
            do {
                let current = try FileResidency.withoutDownloads {
                    try FileResidency.requireLocal(url)
                    return try WorkspaceStore.readChunks(
                        of: url, maximumBytes: SizePolicy.standard.comparisonText, matching: stamp.identity,
                        isCancelled: { Task.isCancelled }, consume: { _ in })
                }
                guard current.digest == stamp.digest else { throw Failure.originalChanged }
            } catch {
                try Task.checkCancellation()
                throw Failure.originalChanged
            }
        }
    }
    struct Inspection: Sendable {
        let state: FileState
        var stamp: OriginalStamp? = nil
    }
    private struct Row {
        let header: RecoveryHeader
        let name: String
        let path: String?
        var inspection = Inspection(state: .checking)
        var draftChanged = false
    }
    private struct DraftCapture: Sendable {
        let file: URL
        let identity: FileSignature
        let snapshot: TextSnapshot

        func validateGeneration() throws {
            guard (try? WorkspaceStore.signature(ofRegularFileAt: file, maximumBytes: Int.max)) == identity else {
                throw RecoveryError.staleRevision
            }
        }
    }
    private enum Failure: LocalizedError {
        case originalChanged
        var errorDescription: String? {
            "The saved file changed or became unavailable. Review its current details before comparing again."
        }
    }
    typealias ReadOriginal = @Sendable (RecoveryHeader) async throws -> OriginalCapture

    private let form = FormPanel(
        title: "Recovery Review", identifier: "recoveryReview", size: NSSize(width: 760, height: 420))
    private let table = NSTableView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let compareButton = NSButton(title: "Compare with Saved File…", target: nil, action: nil)
    private let recoverButton = NSButton(title: "Recover Selected", target: nil, action: nil)
    private var rows: [Row]
    private var inspection: Task<Void, Never>?
    private var comparison: Task<Void, Never>?
    private var feedback: (id: UUID, text: String)?
    private let store: RecoveryStore
    private let compare: CompareService?
    private let readOriginal: ReadOriginal
    private let recover: (RecoveryHeader) throws -> Void
    private var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }
    var onClose: (() -> Void)?

    init(
        headers: [RecoveryHeader], store: RecoveryStore? = nil, compare: CompareService? = nil,
        readOriginal: @escaping ReadOriginal = { try await RecoveryReview.captureOriginal($0) },
        recover: @escaping (RecoveryHeader) throws -> Void
    ) {
        rows = headers.map { header in
            Row(
                header: header,
                name: SnapshotLabel.name(originalURL: header.originalURL, diskCopyName: header.diskCopyName),
                path: (try? Self.originalURL(header))?.path)
        }
        self.store = store ?? TextDocument.recovery
        self.compare = compare ?? EditorServices.current?.compare
        self.readOriginal = readOriginal
        self.recover = recover
        super.init()
    }

    var isVisible: Bool { form.window.isVisible }
    var isComparing: Bool { comparison != nil }

    func show() {
        build()
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.inspection?.cancel()
            self?.inspection = nil
            self?.comparison?.cancel()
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
            "Compare a draft with the current file at its saved location. Recover Selected opens the draft as a new unsaved document."
        )
        for (column, title, width) in [
            ("document", "Recovered Draft", CGFloat(172)), ("recovered", "Recovery Copy Saved", CGFloat(174)),
            ("file", "Saved File", CGFloat(270))
        ] {
            let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("recoveryReview." + column))
            value.title = title
            value.width = width
            value.minWidth = 110
            table.addTableColumn(value)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        form.window.contentMinSize.width = 680
        table.usesAlternatingRowBackgroundColors = true
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 24
        table.identifier = NSUserInterfaceItemIdentifier("recoveryReview.list")
        table.setAccessibilityLabel("Recovery drafts and their saved files")
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        status.identifier = NSUserInterfaceItemIdentifier("recoveryReview.status")
        form.add(status)
        status.widthAnchor.constraint(equalTo: form.body.widthAnchor).isActive = true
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
        let done = form.button("Done", identifier: "recoveryReview.done", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [table, compareButton, recoverButton, done])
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
        compareButton.isEnabled =
            !isComparing && compare != nil && row?.draftChanged == false && row?.inspection.stamp != nil
        recoverButton.isEnabled = !isComparing && row?.draftChanged == false
        if isComparing {
            status.stringValue = "Preparing comparison…"
            return
        }
        guard let row else {
            status.stringValue = rows.isEmpty ? "All listed drafts have been opened." : ""
            return
        }
        if let feedback, feedback.id == row.header.id {
            status.stringValue = feedback.text
            return
        }
        let message: String
        switch row.inspection.state {
        case .missing:
            message =
                row.header.originalURL == nil
                ? "This draft has no saved file. You can still recover it."
                : "The saved file is missing. You can still recover the draft."
        case .differs:
            message = "The draft and the saved file differ."
        case .same:
            message = "The draft text matches the saved file."
        case .unreadable(let reason):
            message = "The saved file could not be read. " + reason
        case .unknown:
            message = "This older draft can be compared with the saved file."
        case .checking:
            message = "Checking the saved file…"
        }
        if let saved = row.inspection.stamp {
            status.stringValue =
                message + " Saved file modified " + SnapshotLabel.savedAt(saved.identity.modificationDate) + "."
        } else {
            status.stringValue = message
        }
    }

    private func inspectSavedFiles() {
        let previous = inspection
        previous?.cancel()
        let headers = rows.filter { !$0.draftChanged && $0.inspection.state == .checking }.map(\.header)
        inspection = Task { [weak self, readOriginal] in
            if let previous { await previous.value }
            for header in headers {
                guard !Task.isCancelled else { return }
                let result = await Self.inspectSavedFile(header, read: readOriginal)
                guard !Task.isCancelled, let self, self.isVisible else { return }
                guard let index = self.rows.firstIndex(where: { $0.header == header && !$0.draftChanged }) else {
                    continue
                }
                self.rows[index].inspection = result
                self.table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(0..<3))
                if self.table.selectedRow == index { self.updateButtons() }
            }
        }
    }

    nonisolated private static func originalURL(_ header: RecoveryHeader) throws -> URL {
        guard let location = header.originalURL, let url = URL(string: location) else {
            throw PrivateFileError.unsafeLocation
        }
        try PrivateFileStore.validateLocalURL(url)
        return url
    }

    nonisolated static func inspectSavedFile(
        _ header: RecoveryHeader, read: ReadOriginal = { try await RecoveryReview.captureOriginal($0) }
    ) async -> Inspection {
        guard header.originalURL != nil else { return .init(state: .missing) }
        do {
            let capture = try await read(header)
            // V1 records hash the entire JSON rather than the draft text.
            let state: FileState
            if header.schemaVersion >= 2, let digest = header.sha256 {
                state = capture.textDigest == digest ? .same : .differs
            } else {
                state = .unknown
            }
            return .init(state: state, stamp: capture.stamp)
        } catch  where error.posixCode == .ENOENT {
            return .init(state: .missing)
        } catch {
            return .init(state: .unreadable(error.localizedDescription))
        }
    }

    /// Both the status and Compare use this bounded read and strict decoding rule.
    nonisolated static func captureOriginal(_ header: RecoveryHeader) async throws -> OriginalCapture {
        try await onReadWorker {
            let url = try originalURL(header)
            let limit = SizePolicy.standard.comparisonText
            var data = Data()
            let sample = try FileResidency.withoutDownloads {
                try FileResidency.requireLocal(url)
                return try WorkspaceStore.readChunks(
                    of: url, maximumBytes: limit, matching: nil, isCancelled: { Task.isCancelled }
                ) { data.append(contentsOf: $0) }
            }
            guard let identity = sample.readIdentity else { throw Failure.originalChanged }
            try Task.checkCancellation()
            // Explicit encodings can contain these byte prefixes as text. In a UTF-8 draft,
            // use the normal BOM detector so a Unicode original with a BOM can still be read.
            let decoded =
                try header.format.encoding == .utf8
                ? FileCodec.decode(data) : FileCodec.decode(data, encoding: header.format.encoding)
            let bytes = Data(decoded.text.utf8)
            let snapshot = try TextSnapshot(
                bytes: bytes, source: .file(UUID()), label: url.lastPathComponent, format: decoded.format,
                capturedFileIdentity: identity, inputScope: .comparison)
            return OriginalCapture(
                url: url, stamp: .init(identity: identity, digest: sample.digest),
                textDigest: WorkspaceStore.fingerprint(bytes), snapshot: snapshot)
        }
    }

    nonisolated private static func captureDraft(
        _ header: RecoveryHeader, name: String, in store: RecoveryStore
    ) async throws -> DraftCapture {
        try await onReadWorker {
            let limit = SizePolicy.standard.comparisonText
            let file = store.fileURL(for: header.id)
            let identity = try WorkspaceStore.signature(ofRegularFileAt: file, maximumBytes: Int.max)
            let draft: RecoverySnapshot
            do {
                draft = try store.load(listed: header, maximumTextBytes: limit)
            } catch PrivateFileError.tooLarge {
                throw ReviewRejection.budgetExceeded
            }
            guard try WorkspaceStore.signature(ofRegularFileAt: file, maximumBytes: Int.max) == identity else {
                throw RecoveryError.staleRevision
            }
            try Task.checkCancellation()
            let label = String((name + " — recovery copy, " + SnapshotLabel.savedAt(header.savedAt)).prefix(240))
            let snapshot = try TextSnapshot(
                bytes: Data(draft.text.utf8), source: .checkpoint(header.id), label: label, format: draft.format,
                inputScope: .comparison)
            return DraftCapture(file: file, identity: identity, snapshot: snapshot)
        }
    }

    nonisolated private static func onReadWorker<Value: Sendable>(
        _ read: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let value = try read()
            try Task.checkCancellation()
            return value
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @objc private func compareSelected() {
        guard !isComparing, let row = selected, !row.draftChanged, let reviewed = row.inspection.stamp, let compare
        else { return }
        feedback = nil
        comparison = Task { [weak self] in
            guard let self else { return }
            defer {
                self.comparison = nil
                if self.isVisible { self.updateButtons() }
            }
            do {
                let draft = try await Self.captureDraft(row.header, name: row.name, in: self.store)
                let original: OriginalCapture
                do {
                    original = try await self.readOriginal(row.header)
                } catch {
                    try Task.checkCancellation()
                    throw Failure.originalChanged
                }
                guard original.stamp == reviewed else { throw Failure.originalChanged }
                _ = try await compare.open(
                    original: .snapshot(draft.snapshot), modified: .snapshot(original.snapshot),
                    provenance: (.recoveryDraft, .savedDisk), allowsPatchFileExport: false
                ) {
                    try await Self.onReadWorker {
                        try draft.validateGeneration()
                        try original.validatePath()
                    }
                    guard self.isVisible else { throw CancellationError() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.isVisible, !Task.isCancelled else { return }
                self.showFailure(error, for: row)
            }
        }
        updateButtons()
    }

    private func showFailure(_ error: Error, for row: Row) {
        feedback = (row.header.id, CompareService.message(error))
        guard let index = rows.firstIndex(where: { $0.header == row.header }) else { return }
        switch error {
        case is Failure:
            feedback = (row.header.id, error.localizedDescription)
            rows[index].inspection = .init(state: .checking)
            inspectSavedFiles()
        case RecoveryError.staleRevision:
            feedback = (row.header.id, error.localizedDescription)
            rows[index].draftChanged = true
        default:
            break
        }
        table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(0..<3))
    }

    @objc private func recoverSelected() {
        guard !isComparing, let row = selected, !row.draftChanged else { return }
        do {
            try recover(row.header)
            rows.removeAll { $0.header == row.header }
            feedback = nil
            if rows.isEmpty {
                form.close()
            } else {
                refresh()
            }
        } catch {
            showFailure(error, for: row)
            updateButtons()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let value = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "recoveryReview.document": text = value.name
        case "recoveryReview.recovered": text = SnapshotLabel.savedAt(value.header.savedAt)
        default:
            let location = value.path ?? "No saved file"
            if value.draftChanged {
                text = "Recovery copy changed"
            } else {
                switch value.inspection.state {
                case .missing: text = value.path.map { "Missing — " + $0 } ?? location
                case .same, .differs, .unknown:
                    let relation: String
                    switch value.inspection.state {
                    case .same: relation = "Matches • "
                    case .differs: relation = "Differs • "
                    default: relation = ""
                    }
                    let date = value.inspection.stamp.map { SnapshotLabel.savedAt($0.identity.modificationDate) }
                    text = relation + (date.map { "Modified " + $0 + " — " } ?? "") + location
                case .unreadable:
                    text = value.path.map { "Unreadable — " + $0 } ?? "Unsafe saved file location"
                case .checking: text = location
                }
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
}
