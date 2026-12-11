// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AppKit
import TextTankCore
import EditorBridge

/// A capture owns values and only a weak exact document, never the originating presentation.
@MainActor final class ReviewDocumentCapture {
    let snapshot: TextSnapshot
    private weak var document: TextDocument?
    let inputScope: ReviewInputScope
    fileprivate init(_ editor: TTEditor, inputScope: ReviewInputScope) throws {
        self.inputScope = inputScope
        guard let document = EditorLifetime.document(for: editor), document.isOpen,
            !document.presentations.isEmpty, document.windowForSheet != nil
        else { throw ReviewRejection.closed }
        guard editor.byteLength <= inputScope.maximumBytes else {
            throw ReviewRejection.budgetExceeded
        }
        let bytes = editor.utf8Data
        let target = DocumentTarget(
            documentID: document.runtimeID, revision: editor.revision,
            loadEpoch: document.loadEpoch, byteLength: bytes.count,
            selections: editor.selectionRanges.map { .init(anchorByte: $0.anchor, caretByte: $0.caret) })
        snapshot = try TextSnapshot(
            bytes: bytes, source: .document(document.runtimeID), label: document.displayName,
            document: target, format: document.format, inputScope: inputScope)
        self.document = document
    }
    func resolve() throws -> (TextDocument, TTEditor) {
        guard let document, document.isOpen, !document.presentations.isEmpty, document.windowForSheet != nil,
            document.runtimeID == snapshot.document?.documentID,
            EditorLifetime.document(for: document.editor) === document
        else { throw ReviewRejection.closed }
        return (document, document.editor)
    }
    func validateCurrent() throws {
        let (doc, editor) = try resolve()
        guard doc.loadEpoch == snapshot.document?.loadEpoch else { throw ReviewRejection.reloaded }
        guard editor.revision == snapshot.document?.revision else { throw ReviewRejection.revisionChanged }
    }
}
@MainActor enum ReviewSnapshotCapture {
    static func document(_ editor: TTEditor, inputScope: ReviewInputScope = .review) throws -> ReviewDocumentCapture {
        try ReviewDocumentCapture(editor, inputScope: inputScope)
    }
    /// This API reads only when explicitly called. The caller supplies its chosen clipboard adapter.
    static func clipboard(inputScope: ReviewInputScope = .review, read: () throws -> Data) throws -> TextSnapshot {
        try TextSnapshot(bytes: read(), source: .clipboard(UUID()), label: "Clipboard", inputScope: inputScope)
    }
    nonisolated static func file(
        _ url: URL, as encoding: FileEncoding? = nil, inputScope: ReviewInputScope = .review,
        expecting identity: FileSignature? = nil, digest: String? = nil
    ) async throws -> TextSnapshot {
        try await Task.detached {
            // The same bounded descriptor-anchored no-follow reader, retaining its actual
            // opened-file identity even when unsettled metadata cannot stand in for bytes.
            let captured = try FileResidency.withoutDownloads {
                try FileResidency.requireLocal(url)
                return try PrivateFileStore.readSample(
                    url, maximumBytes: inputScope.maximumBytes, parent: .selectedInput)
            }
            if let identity {
                guard FileSignature(captured.before) == identity,
                    captured.after.map(FileSignature.init) == identity,
                    digest.map({ WorkspaceStore.fingerprint(captured.data) == $0 }) ?? true,
                    try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: inputScope.maximumBytes)
                        == identity
                else { throw ReviewRejection.bytesChanged }
            }
            let decoded =
                try encoding.map { try FileCodec.decode(captured.data, encoding: $0) }
                ?? FileCodec.decode(captured.data)
            guard decoded.text.utf8.count <= inputScope.maximumBytes else {
                throw ReviewRejection.budgetExceeded
            }
            return try TextSnapshot(
                bytes: Data(decoded.text.utf8), source: .file(UUID()), label: url.lastPathComponent,
                format: decoded.format, capturedFileIdentity: FileSignature(captured.before), inputScope: inputScope)
        }.value
    }
}
