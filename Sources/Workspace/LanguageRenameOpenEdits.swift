// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

@MainActor struct LanguageRenameOpenEdits {
    let document: TextDocument
    let handle: ReviewApplyHandle
    let before: Data
    let after: Data

    init(target: LanguageRenameReview.Target, capture: ReviewDocumentCapture) throws {
        try capture.validateCurrent()
        let (document, editor) = try capture.resolve()
        guard !editor.readOnly, let identity = capture.snapshot.document,
            capture.snapshot.bytes == target.snapshot.bytes,
            document.diskURL == TextDocument.canonicalDiskURL(target.file)
        else { throw FormFailure.changed }
        let edits = target.edits.map { change in
            ReviewEdit(
                range: .init(snapshot: capture.snapshot.id, lower: change.range.lower, upper: change.range.upper),
                expected: change.expected, replacement: change.replacement)
        }
        let proposal = EditProposal(target: identity, snapshot: capture.snapshot.id, edits: edits)
        let valid = try ReviewPreflight.validate(proposal, current: capture.snapshot.bytes, target: identity).get()
        guard let handle = ReviewRequest(capture: capture).issue(edits: valid), !valid.isEmpty else {
            throw FormFailure.changed
        }
        var result = Data(), offset = 0
        for edit in valid {
            result.append(capture.snapshot.bytes[offset..<edit.range.lower])
            result.append(edit.replacement)
            offset = edit.range.upper
        }
        result.append(capture.snapshot.bytes[offset...])
        self.document = document
        self.handle = handle
        before = capture.snapshot.bytes
        after = result
    }

    /// No suspension between validation and execution. Undo only a change made by this operation.
    static func apply(_ changes: [Self]) throws {
        var applied: [(Self, UInt)] = []
        do {
            for change in changes {
                switch change.handle.apply() {
                case .applied:
                    applied.append((change, change.document.editor.revision))
                case .noChange: throw FormFailure.changed
                case .rejected(let reason): throw reason
                }
            }
        } catch {
            var stillChanged: [String] = []
            for (change, revision) in applied.reversed() {
                let editor = change.document.editor
                guard change.document.isOpen, editor.revision == revision, editor.checkedUTF8Data == change.after,
                    editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo")),
                    editor.checkedUTF8Data == change.before
                else {
                    stillChanged.append(change.document.displayName)
                    continue
                }
            }
            if !stillChanged.isEmpty {
                throw LanguageServerFailure(
                    "The rename stopped. Review the remaining edits in " + stillChanged.joined(separator: ", ") + ".")
            }
            throw error
        }
    }
}
