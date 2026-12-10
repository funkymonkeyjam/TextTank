// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// One bounded preparation at a time. Keep editor objects and browser state on the main actor.
private actor NamedWorkspaceReader {
    static let shared = NamedWorkspaceReader()

    struct File: Sendable {
        let reference: LastSessionLayout.File
        let identity: FileSignature
        let bytes: Data
        let sample: FileSample
        let date: Date?
        let writable: Bool
    }
    struct Result: Sendable {
        var folders: [(URL, FileSignature)] = []
        var files: [File] = []
        var notices: [String] = []
    }

    // No symbolically linked component, including an ancestor replaced since capture.
    // Verify the actual mount and object before admitting anything to the browser or editor.
    nonisolated static func inspect(_ url: URL, directory: Bool) throws -> FileSignature {
        var entry = stat()
        guard lstat(url.path, &entry) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard entry.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else { throw WorkspaceError.unsafeLocation }
        guard entry.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = Darwin.open(FileResidency.noFollowPath(url.path), flags)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat(), volume = statfs()
        guard fstat(fd, &info) == 0, info.st_dev == entry.st_dev, info.st_ino == entry.st_ino,
            fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
        else { throw WorkspaceError.unsafeLocation }
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
        return FileSignature(info)
    }

    func prepare(_ definition: NamedWorkspace, openPaths: Set<String>, openFiles: [FileSignature]) throws -> Result {
        try Task.checkCancellation()
        try definition.validate()
        var result = Result()
        for folder in definition.folders {
            try Task.checkCancellation()
            do {
                let identity = try FileResidency.withoutDownloads { try Self.inspect(folder, directory: true) }
                result.folders.append((folder, identity))
            } catch {
                result.notices.append(
                    "Couldn’t add “\(folder.lastPathComponent)”. Check the folder in Finder or use Locate.")
            }
        }
        var remaining = 32 * 1_048_576
        var seen = openFiles
        for file in definition.session.files where !openPaths.contains(file.path) {
            try Task.checkCancellation()
            do {
                try FileResidency.withoutDownloads {
                    let url = URL(fileURLWithPath: file.path, isDirectory: false)
                    let identity = try Self.inspect(url, directory: false)
                    guard !seen.contains(where: { $0.device == identity.device && $0.inode == identity.inode }) else {
                        result.notices.append("Skipped a second reference to “\(url.lastPathComponent)”.")
                        return
                    }
                    try FileResidency.requireLocal(url)
                    let limit = min(SizePolicy.standard.editorTransform, remaining)
                    guard identity.size <= limit else {
                        throw WorkspaceError.invalid(
                            "Open it separately. Workspaces open up to 16 MiB per file and 32 MiB total.")
                    }
                    var bytes = Data()
                    let sample = try WorkspaceStore.readChunks(
                        of: url, maximumBytes: limit, matching: identity, isCancelled: { Task.isCancelled }
                    ) { bytes.append(contentsOf: $0) }
                    let date = Date(
                        timeIntervalSinceReferenceDate: Double(identity.modifiedSeconds)
                            - Date.timeIntervalBetween1970AndReferenceDate + Double(identity.modifiedNanoseconds) / 1e9)
                    seen.append(identity)
                    remaining -= bytes.count
                    result.files.append(
                        File(
                            reference: file, identity: identity, bytes: bytes, sample: sample,
                            date: date, writable: access(file.path, W_OK) == 0))
                }
            } catch {
                try Task.checkCancellation()
                let name = URL(fileURLWithPath: file.path, isDirectory: false).lastPathComponent
                result.notices.append("Skipped “\(name)”. \(error.localizedDescription)")
            }
        }
        return result
    }
}

@MainActor enum NamedWorkspaceOpen {
    private static func ready(_ host: WorkspaceWindowController) -> Bool {
        host.acceptsDocumentCreation && !host.hasAttachedSheet && !host.tabCommands.isBusy
            && !host.tabCommands.isReopening && !host.tabCommands.isTerminating && !TextDocument.quitIsCertain
            && EditorServices.current?.reviewingTermination() != true && !CompareCommandScope.blocksWorkspace
    }

    /// DS-52, DS-90–92, DS-97, DS-100, DS-107. No implicit closes. Only a previously empty window can accept a replacement group layout.
    static func reopen(
        _ definition: NamedWorkspace, in host: WorkspaceWindowController, browser: WorkspaceBrowserController,
        progress: (Int, Int) -> Void = { _, _ in }
    ) async throws -> [String] {
        guard ready(host) else { throw FormFailure.busy }
        let before = host.model, initialBrowser = browser.store.state
        let existing = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        let paths = existing.map { [$0.fileURL, $0.diskURL] }
        let prepared = try await NamedWorkspaceReader.shared.prepare(
            definition, openPaths: Set(paths.flatMap { $0 }.compactMap { $0?.path }),
            openFiles: existing.compactMap(\.diskReadIdentity))
        try Task.checkCancellation()
        guard ready(host), before == host.model, browser.store.state == initialBrowser,
            existing.allSatisfy({ $0.isOpen && !$0.hasPendingRelocation }),
            existing.map({ [$0.fileURL, $0.diskURL] }) == paths
        else { throw WorkspaceError.invalid("The workspace changed. Open the named workspace again.") }

        var notices = prepared.notices
        var merged = initialBrowser
        var opened: [DocumentID: TextDocument] = [:]
        let empty = before.groups.allSatisfy { $0.tabs.isEmpty }
        let responder = host.window?.firstResponder
        try FileResidency.withoutDownloads {
            for (folder, identity) in prepared.folders where !browser.store.contains(folder) {
                guard let current = try? NamedWorkspaceReader.inspect(folder, directory: true),
                    identity.device == current.device, identity.inode == current.inode
                else {
                    notices.append("“\(folder.lastPathComponent)” changed. Check the folder in Finder and try again.")
                    continue
                }
                merged.folders.append(folder)
            }
            // The first publication follows preparation, cancellation and model checks.
            try Task.checkCancellation()
            if merged != initialBrowser { try browser.store.save(merged) }
            browser.pauseAutomaticGitForWorkspace()
            if merged != initialBrowser { browser.refresh(nil) }
        }
        for (index, file) in prepared.files.enumerated() {
            // Let AppKit process Cancel between files. Never apply a saved layout over intervening edits.
            if index > 0 {
                let model = host.model, roots = browser.store.state
                let revisions = opened.values.map {
                    (
                        $0, $0.editor.revision, $0.fileURL,
                        $0.presentation?.sessionTab(documentID: $0.runtimeID, pinned: false)
                    )
                }
                progress(index, prepared.files.count)
                await Task.yield()
                guard !Task.isCancelled, ready(host), host.model == model, browser.store.state == roots,
                    browser.automaticGitState.gitFolders == nil,
                    revisions.allSatisfy({ doc, revision, url, view in
                        doc.isOpen && !doc.hasPendingRelocation && doc.editor.revision == revision
                            && doc.fileURL == url
                            && doc.presentation?.sessionTab(documentID: doc.runtimeID, pinned: false) == view
                    })
                else {
                    if !host.tabCommands.isTerminating, !TextDocument.quitIsCertain {
                        if empty, host.window?.isVisible == false, let active = host.active {
                            host.show(active, sender: nil)
                        }
                        host.showTabMessage(
                            "Stopped opening the workspace. Already opened files and folders were kept.")
                    }
                    try Task.checkCancellation()
                    throw WorkspaceError.invalid("The workspace changed. Already opened files and folders were kept.")
                }
            }
            try FileResidency.withoutDownloads {
                let url = URL(fileURLWithPath: file.reference.path, isDirectory: false)
                do {
                    guard ready(host), try NamedWorkspaceReader.inspect(url, directory: false) == file.identity,
                        NSDocumentController.shared.document(for: url) == nil
                    else { throw WorkspaceError.invalid("The file or workspace changed. Try again.") }
                    let read = CapturedFileRead(data: file.bytes, sample: file.sample, modificationDate: file.date)
                    let doc = try PreviewOpenDefault.suspended {
                        try DocumentFactory.openCaptured(
                            read, from: url,
                            expectedDiskURL: URL(
                                fileURLWithPath: FileResidency.noFollowPath(url.path), isDirectory: false),
                            as: file.reference.encoding, display: false)
                    }
                    doc.editor.readOnly = !file.writable
                    opened[file.reference.id] = doc
                } catch {
                    notices.append("Skipped “\(url.lastPathComponent)”. \(error.localizedDescription)")
                }
            }
        }
        try FileResidency.withoutDownloads {
            let layout = LastSessionLayout.filter(definition.session.layout, retaining: Set(opened.keys))
            if empty && !opened.isEmpty && host.canFitSessionLayout(layout.layout)
                && host.restoreSessionLayout(layout, documents: opened)
            {
                host.window?.makeKeyAndOrderFront(nil)
            } else {
                if !empty {
                    notices.append("Kept the current layout and existing tabs. New files open in the focused group.")
                } else if !opened.isEmpty {
                    notices.append("The saved layout didn’t fit. Opened each available file once.")
                }
                // Apply just the first saved view of each newly admitted file. Never touch an existing tab.
                for view in layout.groups.flatMap(\.tabs) {
                    guard let tab = opened.removeValue(forKey: view.documentID)?.presentation, let id = tab.tabID
                    else { continue }
                    if view.isPinned { host.placeTab(id, in: before.focusedGroup, index: Int.max, pinned: true) }
                    tab.restoreSessionTab(view)
                }
                if empty {
                    host.applySidebar(from: layout)
                    if let active = host.active { host.show(active, sender: nil) }
                } else {
                    host.restoreTabFocus(before.activeTab?.id, responder: responder)
                }
            }
        }
        return notices
    }
}
