// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-52, DS-97, DS-106. The picker and service both have weak delegates.
/// Keep one explicit handoff alive even if its tab closes during service execution.
@MainActor final class ShareSession: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private static var active: [ObjectIdentifier: ShareSession] = [:]
    private let picker: NSSharingServicePicker
    private weak var tab: EditorWindowController?
    private let temporaryFile: ShareFile?

    init(item: Any, temporaryFile: ShareFile? = nil, tab: EditorWindowController) {
        self.tab = tab
        self.temporaryFile = temporaryFile
        picker = NSSharingServicePicker(items: [item])
        super.init()
        picker.delegate = self
    }

    func present() {
        guard let view = tab?.presentationRoot, view.window != nil else {
            finish()
            return
        }
        Self.active[ObjectIdentifier(self)] = self
        picker.show(
            relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1),
            of: view, preferredEdge: .minY)
    }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> NSSharingServiceDelegate? { self }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        if service == nil { Task { @MainActor in self.finish() } }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        if (error as NSError).code != NSUserCancelledError { tab?.showTransientStatus(error.localizedDescription) }
        finish()
    }

    private func finish() {
        Self.active.removeValue(forKey: ObjectIdentifier(self))
        if let temporaryFile {
            temporaryFile.remove()
        }
    }
}

extension EditorWindowController {
    var canShareSelection: Bool {
        canAppendSelection && !activeEditor.selectionIsRectangular
            && activeEditor.selectionEnd - activeEditor.selectionStart <= SizePolicy.standard.editorTransform
    }

    func selectionForSharing() -> String? {
        guard canShareSelection else { return nil }
        let editor = activeEditor, text = editor.selectedText
        guard text.utf8.count == editor.selectionEnd - editor.selectionStart else { return nil }
        return text
    }

    @objc func shareSelection(_ sender: Any?) {
        guard let window = hostWindow, window.attachedSheet == nil, let text = selectionForSharing(),
            let source = document as? TextDocument
        else { return }
        let editor = activeEditor, revision = editor.revision, epoch = source.loadEpoch
        let ranges = editor.selectionSnapshot
        let preview = String(text.unicodeScalars.prefix(100).prefix { $0 != "\r" && $0 != "\n" })
        let alert = NSAlert()
        alert.messageText = "Share Selection"
        let size = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)
        alert.informativeText = "Only the selected text (\(size)) will be shared. It begins with:\n\(preview)"
        alert.addButton(withTitle: "Choose Destination…")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            guard source.isOpen, self.canShareSelection, self.activeEditor === editor, source.loadEpoch == epoch,
                editor.revision == revision, editor.selectionSnapshot == ranges
            else {
                self.showTransientStatus("The selection changed. Select the text again.")
                return
            }
            ShareSession(item: text, tab: self).present()
        }
    }
}

/// Only copies created here may be retired by the service delegate. Never give a
/// destination the original file or a URL whose contents can change during review.
struct ShareFile: Sendable {
    let url: URL
    private init(url: URL) { self.url = url }

    enum Contents: Sendable {
        case current(Data, FileFormat)
        case saved(URL, String)
    }

    static func prepare(_ contents: Contents, name: String) throws -> ShareFile {
        let limit = SizePolicy.standard.editorTransform * 4 + 4
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(47), !name.utf8.contains(0) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try Task.checkCancellation()
        let bytes: Data
        switch contents {
        case .current(let data, let format):
            guard data.count <= SizePolicy.standard.editorTransform,
                let text = data.withUnsafeBytes(FileCodec.decodeUTF8Content)
            else { throw CocoaError(.fileReadCorruptFile) }
            bytes = try FileCodec.encode(text, format: format)
        case .saved(let file, let digest):
            bytes = try PrivateFileStore.read(file, maximumBytes: limit)
            guard WorkspaceStore.fingerprint(bytes) == digest else {
                throw WorkspaceError.invalid("The saved file changed. Review the changes before sharing.")
            }
        }
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TextTank-Share-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name, isDirectory: false)
        do {
            try PrivateFileStore.write(bytes, to: url, maximumBytes: limit, requireMissing: true)
            try Task.checkCancellation()
            return ShareFile(url: url)
        } catch {
            Self.retire(url)
            throw error
        }
    }

    func remove() {
        Task.detached { Self.retire(url) }
    }

    // Never recursively remove files a service might have placed beside our copy.
    private static func retire(_ url: URL) {
        _ = unlink(url.path)
        _ = rmdir(url.deletingLastPathComponent().path)
    }
}

extension EditorWindowController {
    var canShareDocument: Bool {
        guard let source = document as? TextDocument else { return false }
        return isActiveTab && !isRetired && !preparingShare && source.isOpen && !source.isHeldForQuit
            && !host.hasAttachedSheet && !CompareCommandScope.blocksWorkspace
            && source.editor.byteLength <= SizePolicy.standard.editorTransform
    }

    @objc func shareDocumentCopy(_ sender: Any?) {
        guard canShareDocument, let source = document as? TextDocument, let window = hostWindow else { return }
        let revision = source.editor.revision, epoch = source.loadEpoch, format = source.format
        let disk = source.diskURL, digest = source.originalDiskFingerprint
        let name = source.fileURL?.lastPathComponent ?? "Untitled.txt"
        let alert = NSAlert()
        alert.messageText = "Share “\(name)”"
        alert.informativeText = "Current Copy includes unsaved changes. Sharing won’t save the document."
        alert.addButton(withTitle: "Current Copy")
        if disk != nil && digest != nil { alert.addButton(withTitle: "Last Saved File") }
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            let saved = response == .alertSecondButtonReturn && disk != nil && digest != nil
            guard saved || response == .alertFirstButtonReturn else { return }
            let matches = { [self] in
                source.isOpen && self.isActiveTab && !self.isRetired && self.document === source
                    && source.editor.revision == revision && source.loadEpoch == epoch && source.format == format
                    && source.diskURL == disk && source.originalDiskFingerprint == digest
            }
            guard matches(), !self.preparingShare else {
                self.showTransientStatus("The document changed. Choose Share Document again.")
                return
            }
            let contents: ShareFile.Contents
            if saved, let disk, let digest {
                contents = .saved(disk, digest)
            } else if let bytes = source.editor.checkedUTF8Data {
                contents = .current(bytes, format)
            } else {
                self.showTransientStatus("Couldn’t read the document. Try sharing again.")
                return
            }
            self.preparingShare = true
            let work = Task.detached(priority: .userInitiated) { try ShareFile.prepare(contents, name: name) }
            let status = StatusOperationCenter.shared.begin(
                "Preparing a copy to share", in: source.editor,
                cancelLabel: "Cancel sharing"
            ) { work.cancel() }
            Task { @MainActor in
                let result = await work.result
                StatusOperationCenter.shared.end(status)
                self.preparingShare = false
                guard !work.isCancelled, matches(), self.canShareDocument else {
                    if case .success(let file) = result { file.remove() }
                    if !work.isCancelled {
                        self.showTransientStatus("The document changed. Choose Share Document again.")
                    }
                    return
                }
                switch result {
                case .failure(let error): self.showTransientStatus(error.localizedDescription)
                case .success(let file): ShareSession(item: file.url, temporaryFile: file, tab: self).present()
                }
            }
        }
    }
}
