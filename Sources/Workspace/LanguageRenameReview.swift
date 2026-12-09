// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

@MainActor struct LanguageRenameReview {
    @MainActor struct OpenState {
        weak var doc: TextDocument?
        let epoch: UInt
        let revision: UInt
        let version: Int?
        init(_ doc: TextDocument) {
            self.doc = doc
            epoch = doc.loadEpoch
            revision = doc.editor.revision
            version = doc.languageDocument?.version
        }
        func check(_ target: TextDocument) throws {
            guard doc === target, target.isOpen, target.loadEpoch == epoch,
                target.editor.revision == revision, !target.editor.readOnly
            else { throw FormFailure.changed }
        }
    }
    struct Target {
        let file: URL
        let capture: ReviewDocumentCapture?
        let disk: CapturedFileRead?
        let snapshot: TextSnapshot
        let edits: [ReviewEdit]
        let summary: String
    }
    // DS-52, DS-97. A language server can name unopened files without the user
    // choosing them. Refuse the entire rename if any target is unavailable,
    // both before presenting a proposal and before applying it.
    nonisolated static func readClosedFile(
        _ file: URL, requireResident: (URL) throws -> Void = FileResidency.requireLocal
    ) throws -> CapturedFileRead {
        do {
            return try FileResidency.withoutDownloads {
                try requireResident(file)
                return try WorkspaceStore.captureRegularFile(file, maximumBytes: SizePolicy.standard.functionNavigation)
            }
        } catch FileResidency.Failure.onlineOnly {
            throw WorkspaceError.invalid("Download “\(file.lastPathComponent)” in Finder, then try the rename again.")
        }
    }

    let targets: [Target]
    let actions: LanguageDocumentActions
    static func openStates(for actions: LanguageDocumentActions) -> [URL: OpenState] {
        var values: [URL: OpenState] = [:]
        for case let document as TextDocument in NSDocumentController.shared.documents {
            if let url = document.fileURL, let file = actions.fileInWorkspace(url.absoluteString), document.isOpen {
                values[file] = OpenState(document)
            }
        }
        return values
    }
    init(_ plan: LanguageRenamePlan, actions: LanguageDocumentActions, states: [URL: OpenState]) async throws {
        self.actions = actions
        var files: [Target] = []
        var total = 0
        for change in plan.changes {
            try Task.checkCancellation()
            let file = change.file
            guard actions.fileInWorkspace(file.absoluteString) == file else { throw FormFailure.changed }
            let capture: ReviewDocumentCapture?
            let disk: CapturedFileRead?
            let snapshot: TextSnapshot
            if let state = states[file] {
                guard let doc = state.doc, let currentURL = doc.fileURL,
                    WorkspaceBuildPreparation.canonical(currentURL) == file,
                    change.version == nil || change.version == state.version,
                    doc.editor.byteLength <= SizePolicy.standard.functionNavigation
                else { throw FormFailure.changed }
                try state.check(doc)
                capture = try ReviewSnapshotCapture.document(doc.editor)
                guard let content = capture?.snapshot else { throw FormFailure.changed }
                snapshot = content
                disk = nil
            } else {
                guard change.version == nil, NSDocumentController.shared.document(for: file) == nil else {
                    throw FormFailure.changed
                }
                capture = nil
                let prepared = try await Task.detached(priority: .userInitiated) {
                    let read = try Self.readClosedFile(file)
                    let decoded = try FileCodec.decode(read.data)
                    let content = try TextSnapshot(
                        bytes: Data(decoded.text.utf8), source: .file(UUID()), label: file.lastPathComponent,
                        format: decoded.format)
                    return (read, content)
                }.value
                (disk, snapshot) = prepared
            }
            total += snapshot.bytes.count
            guard total <= SizePolicy.standard.inlineWorkspace else { throw ReviewRejection.budgetExceeded }
            let prepared = try await Task.detached(priority: .userInitiated) { try Self.prepare(change, in: snapshot) }
                .value
            guard !prepared.edits.isEmpty else { continue }
            files.append(
                Target(
                    file: file, capture: capture, disk: disk, snapshot: snapshot, edits: prepared.edits,
                    summary: prepared.summary))
        }
        guard !files.isEmpty else { throw LanguageServerFailure("The name is already up to date.") }
        targets = files
    }

    nonisolated private static func prepare(_ change: LanguageRenamePlan.Change, in snapshot: TextSnapshot) throws -> (
        edits: [ReviewEdit], summary: String
    ) {
        let offsets = try LanguageEditPosition.offsets(
            for: Set(change.edits.flatMap { [$0.start, $0.end] }), in: snapshot)
        var reviewed: [ReviewEdit] = []
        var summary: [String] = []
        var last: LanguageRenamePlan.Edit?
        for item in change.edits.sorted(by: { $0.start < $1.start }) {
            guard let start = offsets[item.start], let end = offsets[item.end], start <= end,
                last.map({
                    $0.start < item.start && $0.end <= item.start && !($0.end == item.start && item.start == item.end)
                }) ?? true
            else { throw ReviewRejection.invalidRange }
            last = item
            let expected = snapshot.bytes.subdata(in: start..<end), replacement = Data(item.text.utf8)
            guard expected != replacement else { continue }
            reviewed.append(
                .init(
                    range: .init(snapshot: snapshot.id, lower: start, upper: end), expected: expected,
                    replacement: replacement))
            let before = String(decoding: expected, as: UTF8.self)
            summary.append(
                "Line \(item.start.line + 1), column \(item.start.character + 1)     \(before.debugDescription) → \(item.text.debugDescription)"
            )
        }
        return (reviewed, summary.joined(separator: "\n"))
    }
}

@MainActor extension LanguageRenameReview {
    func show(intent: LanguageCaretRequest) {
        let form = FormPanel(
            title: "Review Rename", identifier: "language.renameReview", size: NSSize(width: 680, height: 520))
        let count = targets.reduce(0) { $0 + $1.edits.count }
        let changes = count == 1 ? "1 change" : "\(count) changes"
        let files = targets.count == 1 ? "1 file" : "\(targets.count) files"
        form.note("\(changes) in \(files). Apply opens affected files and leaves the edits unsaved.")
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isRichText = false
        text.isSelectable = true
        text.identifier = .init("language.renameReview.changes")
        text.setAccessibilityLabel("Proposed replacements")
        let root = WorkspaceBuildPreparation.canonical(actions.root).path
        text.string = targets.map { file in
            String(file.file.path.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1)) + "\n" + file.summary
        }.joined(separator: "\n\n")
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 230).isActive = true
        var applying: Task<Void, Never>?
        let apply = form.button("Apply Changes", identifier: "language.renameReview.apply") { [weak form] in
            guard let form, applying == nil else { return }
            form.clearValidation()
            form.setActionEnabled("language.renameReview.apply", false)
            applying = Task { [weak form] in
                defer { applying = nil }
                guard let form else { return }
                do {
                    try await applyReviewed(intent: intent)
                    form.close()
                    if let source = intent.editor { EditorLifetime.activate(source) }
                    intent.pane?.setStatusMessage("Renamed the symbol in \(files).")
                } catch {
                    if form.acceptsActions && !Task.isCancelled { form.showValidation(error) }
                }
            }
        }
        let cancel = form.button("Cancel", identifier: "language.renameReview.cancel", cancel: true) { [weak form] in
            form?.close()
        }
        form.cycleTab(through: [text, cancel, apply])
        form.window.initialFirstResponder = cancel
        form.onClose = { applying?.cancel() }
        form.show()
    }
}

@MainActor extension LanguageRenameReview {
    func applyReviewed(intent: LanguageCaretRequest) async throws {
        _ = try intent.validate()
        let closed = targets.compactMap { target in target.disk.map { (target.file, $0) } }
        // Re-read every previously closed file before opening any tab. Opening and applying never saves.
        let fresh = try await Task.detached(priority: .userInitiated) {
            var result: [URL: CapturedFileRead] = [:]
            for (file, previous) in closed {
                let read = try Self.readClosedFile(file)
                guard read.data == previous.data, read.modificationDate == previous.modificationDate,
                    (previous.sample.signature == nil || read.sample.signature == previous.sample.signature)
                else { throw ReviewRejection.bytesChanged }
                result[file] = read
            }
            return result
        }.value
        try Task.checkCancellation()
        _ = try intent.validate()
        var newlyOpened: [TextDocument] = []
        do {
            for target in targets {
                guard actions.fileInWorkspace(target.file.absoluteString) == target.file else {
                    throw FormFailure.changed
                }
                if let capture = target.capture {
                    try capture.validateCurrent()
                } else if NSDocumentController.shared.document(for: target.file) != nil {
                    throw FormFailure.changed
                }
            }
            var changes: [LanguageRenameOpenEdits] = []
            for target in targets {
                let capture: ReviewDocumentCapture
                if let existing = target.capture {
                    capture = existing
                } else {
                    guard let read = fresh[target.file] else { throw FormFailure.changed }
                    let doc = try FileResidency.withoutDownloads {
                        try FileResidency.requireLocal(target.file)
                        return try DocumentFactory.openCaptured(
                            read, from: target.file, expectedDiskURL: TextDocument.canonicalDiskURL(target.file),
                            display: false)
                    }
                    newlyOpened.append(doc)
                    capture = try ReviewSnapshotCapture.document(doc.editor)
                }
                changes.append(try LanguageRenameOpenEdits(target: target, capture: capture))
            }
            try Task.checkCancellation()
            try LanguageRenameOpenEdits.apply(changes)
            for doc in newlyOpened { doc.showWindows() }
        } catch {
            for doc in newlyOpened.reversed() where doc.isOpen && !doc.isDocumentEdited && !doc.editor.modified {
                doc.close()
            }
            throw error
        }
    }
}
