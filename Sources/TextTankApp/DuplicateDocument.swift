// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canDuplicateDocument: Bool { canCopyDocument(requireActivePane: true) }

    func canCopyDocument(requireActivePane: Bool) -> Bool {
        guard let source = document as? TextDocument,
            (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true
        else { return false }
        return (!requireActivePane || host.active === self) && !isRetired && source.isOpen && !source.isHeldForQuit
            && !source.quitCloseDeferred && !TextDocument.quitIsCertain && !host.isMutatingGroups
            && !host.hasAttachedSheet && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !CompareCommandScope.blocksWorkspace && !source.isDuplicating
            && source.editor.byteLength <= SizePolicy.standard.editorTransform
    }

    /// DS-D1, DS-D9, DS-20, DS-90, DS-100. AppKit's default duplicate writes through the file
    /// codec. Keep even text the chosen encoding cannot represent, without touching the original.
    @objc func duplicateAsUntitled(_ sender: Any?) {
        guard canDuplicateDocument, let source = document as? TextDocument else { return }
        let revision = source.editor.revision, epoch = source.loadEpoch
        let format = source.format, language = source.languageIdentifier, ending = source.editor.statusInfo.eol
        let structure = source.savedStructureChoice, path = source.fileURL
        guard let bytes = source.editor.checkedUTF8Data, let pending = DuplicateBuffer(count: bytes.count) else {
            showTransientStatus("Couldn’t copy the document. Close other documents and try again.")
            return
        }
        source.isDuplicating = true
        let work = Task.detached(priority: .userInitiated) { pending.fill(with: bytes) }
        let status = StatusOperationCenter.shared.begin(
            "Duplicating the document", in: source.editor, cancelLabel: "Cancel duplicating the document"
        ) { work.cancel() }
        Task { @MainActor in
            let ready = await work.value
            StatusOperationCenter.shared.end(status)
            source.isDuplicating = false
            guard !work.isCancelled, canDuplicateDocument, document === source else { return }
            guard source.editor.revision == revision, source.loadEpoch == epoch, source.format == format,
                source.languageIdentifier == language, source.editor.statusInfo.eol == ending,
                source.savedStructureChoice == structure, source.fileURL == path
            else {
                showTransientStatus("The document changed. Choose Duplicate Document again.")
                return
            }
            do {
                guard ready else { throw CocoaError(.fileReadUnknown) }
                try source.openDuplicate(from: pending.loader)
            } catch {
                showTransientStatus("Couldn’t duplicate the document. The original is unchanged. Try again.")
            }
        }
    }
    /// DS-D9, DS-42, DS-52, DS-90, DS-100. Copy the competing file, never the
    /// editor or its save point. The same decoder and limits serve Compare.
    func keepDiskCopy(at url: URL, identity: FileSignature, digest: String, isCurrent: @escaping () -> Bool) {
        guard let source = document as? TextDocument, let compare = EditorServices.current?.compare,
            isCurrent()
        else { return }
        let encoding = source.revertEncoding, capture = compare.fileSnapshot
        source.isDuplicating = true
        let work = Task.detached(priority: .userInitiated) {
            () async throws -> (DuplicateBuffer, FileFormat, LineEnding) in
            guard WorkspaceQuickLook.probe(url) != nil,
                try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: SizePolicy.standard.comparisonText)
                    == identity
            else { throw ReviewRejection.bytesChanged }
            try Task.checkCancellation()
            let snapshot = try await capture(url, encoding)
            try Task.checkCancellation()
            guard snapshot.capturedFileIdentity == identity, let format = snapshot.format else {
                throw ReviewRejection.bytesChanged
            }
            // Unsettled filesystem timestamps cannot prove that these are the
            // bytes the person was offered. Compare the exact original encoding.
            let text = String(decoding: snapshot.bytes, as: UTF8.self)
            guard try WorkspaceStore.fingerprint(FileCodec.encode(text, format: format)) == digest else {
                throw ReviewRejection.bytesChanged
            }
            let ending = LineEnding.detect(inUTF8: snapshot.bytes)
            try Task.checkCancellation()
            guard let buffer = await DuplicateBuffer(count: snapshot.bytes.count), buffer.fill(with: snapshot.bytes)
            else {
                throw CocoaError(.fileReadUnknown)
            }
            guard
                try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: SizePolicy.standard.comparisonText)
                    == identity
            else { throw ReviewRejection.bytesChanged }
            return (buffer, format, ending)
        }
        let status = StatusOperationCenter.shared.begin(
            "Copying the version on disk", in: source.editor, cancelLabel: "Cancel copying the version on disk"
        ) { work.cancel() }
        Task { @MainActor in
            let result = await work.result
            StatusOperationCenter.shared.end(status)
            source.isDuplicating = false
            guard !work.isCancelled, source.isOpen else { return }
            do {
                let (buffer, format, ending) = try result.get()
                var current = stat()
                guard isCurrent(), document === source, lstat(url.path, &current) == 0,
                    FileSignature(current) == identity
                else { throw ReviewRejection.bytesChanged }
                let copy = try source.openDuplicate(from: buffer.loader, diskVersion: (format, ending))
                copy.presentation?.showTransientStatus(
                    "This is an unsaved copy of the file on disk. Your edits remain in “\(source.displayName ?? "the original document")”."
                )
            } catch {
                source.presentation?.showTransientStatus(
                    "Couldn’t keep a separate copy. Your edits are unchanged. Check the file on disk and try again.")
                source.externalFile.check(prioritized: true)
            }
        }
    }

}

/// Construct the private loader on main, then let one worker fill it. Only after that
/// task has returned may the main actor adopt its Scintilla document.
private struct DuplicateBuffer: @unchecked Sendable {
    let loader: TTInitialUTF8Load

    @MainActor init?(count: Int) {
        guard let loader = TTInitialUTF8Load(byteCount: UInt(count)) else { return nil }
        self.loader = loader
    }

    func fill(with bytes: Data) -> Bool {
        guard !Task.isCancelled, let content = TTDocumentUTF8(data: bytes), !Task.isCancelled else { return false }
        return loader.appendContent(content)
    }
}
