// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canAppendSelection: Bool {
        let editor = activeEditor
        return host.active === self && viewMode != .preview && !previewHasFocus && editor.selectionCount == 1
            && editor.selectionStart < editor.selectionEnd && !CompareCommandScope.blocksWorkspace
            && !((NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder is NSTextView)
    }

    @objc func appendSelectionToFile(_ sender: Any?) {
        Task { @MainActor in
            do {
                let message = try await appendSelection {
                    guard let window = self.hostWindow, window.attachedSheet == nil else { return nil }
                    let panel = NSOpenPanel()
                    panel.title = "Append Selection to File"
                    panel.prompt = "Append"
                    panel.message = "Choose an existing text file to add the selection to."
                    panel.directoryURL = (self.document as? TextDocument)?.fileURL?.deletingLastPathComponent()
                    return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
                }
                if let message { showTransientStatus(message) }
            } catch  where (error as NSError).code == NSUserCancelledError {
                return
            } catch { showTransientStatus(error.localizedDescription) }
        }
    }

    func appendSelection(choosing choose: () async -> URL?) async throws -> String? {
        guard canAppendSelection, let source = document as? TextDocument else { return nil }
        let editor = activeEditor, revision = editor.revision, epoch = source.loadEpoch
        let selection = editor.selectionSnapshot
        guard editor.selectionEnd - editor.selectionStart <= SizePolicy.standard.editorTransform else {
            throw DocumentActionError.selectionTooLarge
        }
        let text = editor.selectedText
        func validateSource() throws {
            guard source.isOpen, source.loadEpoch == epoch, host.active === self, activeEditor === editor,
                editor.revision == revision, editor.selectionSnapshot == selection, viewMode != .preview
            else { throw WorkspaceError.invalid("The source selection changed. Select the text again.") }
        }
        guard !text.isEmpty, let url = await choose() else { return nil }
        try validateSource()
        let disk = TextDocument.canonicalDiskURL(url)
        guard disk != source.diskURL else { throw WorkspaceError.invalid("Choose a file other than the source.") }
        guard disk.isFileURL, disk.pathExtension.lowercased() != WorkspaceStore.sessionFileExtension else {
            throw WorkspaceError.invalid("Choose a text file for the selection.")
        }

        let documents = NSDocumentController.shared
        let target: TextDocument
        if let existing = documents.document(for: url) as? TextDocument
            ?? documents.documents.compactMap({ $0 as? TextDocument }).first(where: { $0.diskURL == disk })
        {
            target = existing
        } else {
            do {
                let (opened, _) = try await documents.openDocument(withContentsOf: disk, display: false)
                guard let opened = opened as? TextDocument else { throw CocoaError(.fileReadUnsupportedScheme) }
                target = opened
            } catch {
                try validateSource()
                guard EncodingChoice.codecError(in: error) != nil, let controller = documents as? TextDocumentController
                else { throw error }
                guard let opened = try controller.openChoosingEncoding(disk, after: error, display: false)
                else { return nil }
                target = opened
            }
        }
        try validateSource()
        guard target !== source, target.isOpen, target.diskURL == disk else {
            throw WorkspaceError.invalid("The destination changed. Choose the file again.")
        }
        return try await target.appendPassage(text)
    }
}
