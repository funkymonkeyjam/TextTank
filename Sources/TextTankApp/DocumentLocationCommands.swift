// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

// DS-15, DS-20–24, DS-42, DS-45, DS-90, DS-92, DS-97, DS-100.
// Capture the opened spelling too: operating on a resolved symlink target would rename a different item.
@MainActor struct DocumentLocationTarget {
    let document: TextDocument
    let pane: EditorWindowController
    let original: URL
    let source: URL
    let revision: UInt
    let epoch: UInt
    let format: FileFormat

    init?(_ pane: EditorWindowController) {
        guard pane.canRelocateDocument, let document = pane.document as? TextDocument,
            let original = document.fileURL, let source = document.diskURL
        else { return nil }
        self.document = document
        self.pane = pane
        self.original = original
        self.source = source
        revision = document.editor.revision
        epoch = document.loadEpoch
        format = document.format
    }

    func move(to folder: URL) {
        guard folder.isFileURL else { return }
        let destination = folder.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        guard destination != source else {
            pane.showTransientStatus("The file is already in that folder.")
            return
        }
        let operation = StatusOperationCenter.shared.begin(
            "Moving the saved file", in: document.editor, cancelLabel: "Cancel moving the file"
        ) { [weak document] in document?.cancelRelocation() }
        submit(destination) { message in
            StatusOperationCenter.shared.end(operation)
            if let message { pane.showTransientStatus(message) }
        }
    }

    var isCurrent: Bool {
        pane.document === document && pane.host.active === pane && !pane.isRetired
            && !pane.host.isMutatingGroups && !pane.host.tabCommands.isBusy && !pane.host.tabCommands.isReopening
            && document.canChangeLocation && !CompareCommandScope.blocksWorkspace && document.fileURL == original
            && document.diskURL == source
            && document.editor.revision == revision && document.loadEpoch == epoch && document.format == format
    }

    func submit(_ destination: URL, completion: @escaping (String?) -> Void) {
        guard isCurrent
        else {
            completion("The document changed. Cancel and try again.")
            return
        }
        guard
            !NSDocumentController.shared.documents.contains(where: {
                guard let other = $0 as? TextDocument, other !== document else { return false }
                return other.diskURL == destination || other.fileURL == destination
            })
        else {
            completion("Another open document uses that location. Choose a different name or folder.")
            return
        }
        document.changeLocation(from: source, to: destination, completion: completion)
    }
}

extension EditorWindowController {
    var canRelocateDocument: Bool {
        guard let source = document as? TextDocument else { return false }
        return host.active === self && !isRetired && source.canChangeLocation && !host.isMutatingGroups
            && workspaceOwnsCommandFocus && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !CompareCommandScope.blocksWorkspace
    }

    @objc func moveOpenDocument(_ sender: Any?) {
        guard let target = DocumentLocationTarget(self), let window = hostWindow else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = target.source.deletingLastPathComponent()
        panel.canDownloadUbiquitousContents = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Move"
        panel.message = "Choose a folder for “\(target.source.lastPathComponent)”. Unsaved edits stay in TextTank."
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            target.move(to: folder)
        }
    }

    @objc func renameOpenDocument(_ sender: Any?) {
        guard let target = DocumentLocationTarget(self), let window = hostWindow else { return }
        let original = target.original.lastPathComponent
        DocumentRenameSheet.present(in: window, original: original) { name, done in
            if let error = DocumentRenameSheet.validationError(name, original: original) {
                done(error)
                return
            }
            target.submit(
                target.source.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false),
                completion: done)
        } cancel: {
            target.document.cancelRelocation()
        }
    }
}
