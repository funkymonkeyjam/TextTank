// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canDuplicateDocument: Bool {
        guard let source = document as? TextDocument,
            (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true
        else { return false }
        return host.active === self && !isRetired && source.isOpen && !source.isHeldForQuit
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
