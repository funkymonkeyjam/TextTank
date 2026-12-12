// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-52, DS-97, DS-106. The picker and service both have weak delegates.
/// Keep one explicit handoff alive even if its tab closes during service execution.
@MainActor final class ShareSession: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private static var active: [ObjectIdentifier: ShareSession] = [:]
    private let picker: NSSharingServicePicker
    private weak var ownerWindow: NSWindow?
    private let isCurrent: () -> Bool
    private let reportFailure: () -> Void
    private let temporaryFile: ShareFile?

    convenience init(item: Any, temporaryFile: ShareFile? = nil, tab: EditorWindowController) {
        self.init(
            item: item, temporaryFile: temporaryFile, window: tab.hostWindow,
            isCurrent: { [weak tab] in tab?.isActiveTab == true },
            reportFailure: { [weak tab] in
                tab?.showTransientStatus("The sharing service couldn’t complete the request.")
            })
    }

    init(
        item: Any, temporaryFile: ShareFile? = nil, window: NSWindow?, isCurrent: @escaping () -> Bool,
        reportFailure: @escaping () -> Void
    ) {
        ownerWindow = window
        self.isCurrent = isCurrent
        self.reportFailure = reportFailure
        self.temporaryFile = temporaryFile
        picker = NSSharingServicePicker(items: [item])
        super.init()
        picker.delegate = self
    }

    func present(in view: NSView) {
        guard let ownerWindow, view.window === ownerWindow, isCurrent() else {
            finish()
            return
        }
        // Use the selected pane for text, the whole tab for files. Anchor near the top
        // of the visible area so the system popover has room even in a split editor.
        let bounds = view.visibleRect
        guard !bounds.isEmpty else {
            finish()
            return
        }
        let y = view.isFlipped ? bounds.minY : bounds.maxY
        Self.active[ObjectIdentifier(self)] = self
        picker.show(
            relativeTo: NSRect(x: bounds.midX, y: y, width: 1, height: 1), of: view, preferredEdge: .minY)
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
        if (error as NSError).code != NSUserCancelledError { reportFailure() }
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
        sourceOwnsCommandFocus && canAppendSelection && !isRetired && !activeEditor.selectionIsRectangular
            && activeEditor.selectionEnd - activeEditor.selectionStart <= SizePolicy.standard.editorTransform
    }

    func selectionForSharing() -> String? {
        guard canShareSelection else { return nil }
        let editor = activeEditor, text = editor.selectedText
        guard text.utf8.count == editor.selectionEnd - editor.selectionStart else { return nil }
        return text
    }

    @objc func shareSelection(_ sender: Any?) {
        guard matchesSourceContext(sender) else { return }
        beginSharingSelection { text, editor in
            ShareSession(item: text, tab: self).present(in: editor)
        }
    }

    func beginSharingSelection(present: (String, TTEditor) -> Void) {
        guard let text = selectionForSharing() else { return }
        let editor = activeEditor
        // AppKit previews the item in the picker. Only the size belongs in the status
        // row, its tooltip and announcements, where an excerpt could outlive dismissal.
        let size = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)
        showTransientStatus("Selected text · \(size)")
        present(text, editor)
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
        case pdf(Data)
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
        case .pdf(let pdf):
            guard pdf.count <= SizePolicy.standard.privateOutput, pdf.starts(with: "%PDF-".utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            bytes = pdf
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
            && workspaceOwnsCommandFocus && !CompareCommandScope.blocksWorkspace
            && source.editor.byteLength <= SizePolicy.standard.editorTransform
    }

    @objc func shareDocumentCopy(_ sender: Any?) {
        beginSharingDocument { tab, file in
            ShareSession(item: file.url, temporaryFile: file, tab: tab).present(in: tab.presentationRoot)
        }
    }

    func beginSharingDocument(present: @escaping @MainActor (EditorWindowController, ShareFile) -> Void) {
        guard canShareDocument, let source = document as? TextDocument, let window = hostWindow else { return }
        let revision = source.editor.revision, epoch = source.loadEpoch, format = source.format
        let disk = source.diskURL, digest = source.originalDiskFingerprint, edited = source.isDocumentEdited
        let original = source.fileURL
        let name = original?.lastPathComponent ?? "Untitled.txt"

        func prepare(saved: Bool) {
            let matches = { [self] in
                source.isOpen && self.isActiveTab && !self.isRetired && self.document === source
                    && source.editor.revision == revision && source.loadEpoch == epoch && source.format == format
                    && source.fileURL == original && source.diskURL == disk && source.originalDiskFingerprint == digest
                    && source.isDocumentEdited == edited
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
                case .success(let file): present(self, file)
                }
            }
        }

        // DS-40, DS-42. Only a saved document with edits presents a decision. An
        // unchanged tab also uses the editor, so a later disk change cannot slip in.
        guard edited, disk != nil, digest != nil else {
            prepare(saved: false)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Which version of “\(name)” do you want to share?"
        alert.informativeText = "Current Copy includes your unsaved changes. Sharing won’t save the document."
        alert.addButton(withTitle: "Current Copy")
        alert.addButton(withTitle: "Last Saved File")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn: prepare(saved: false)
            case .alertSecondButtonReturn: prepare(saved: true)
            default: break
            }
        }
    }
}
