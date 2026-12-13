// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-42, DS-70–73, DS-90, DS-97, DS-100, DS-107. A path alone is never proof of
/// identity. Keep only successful TextTank moves, in memory, without retaining documents.
@MainActor enum MovedLinks {
    private struct Move {
        let id: DocumentID
        let source: URL
        var destination: URL
        let identity: FileSignature
        let digest: String
    }

    private static var history = [Move]()
    private static var recovering = false

    private static func same(_ lhs: URL, _ rhs: URL) -> Bool {
        FileResidency.noFollowPath(lhs.path).utf8.elementsEqual(FileResidency.noFollowPath(rhs.path).utf8)
    }

    static func record(_ document: TextDocument, from old: URL, to destination: URL) {
        guard let identity = document.diskReadIdentity, let digest = document.originalDiskFingerprint,
            let file = document.diskURL, same(file, destination), !same(old, file)
        else { return }
        // Carry earlier names forward through a chain of moves only for the same saved version.
        for i in history.indices
        where same(history[i].destination, old)
            && SourceRangeLink.matchesSavedFile(history[i].identity, identity) && history[i].digest == digest
        {
            history[i].destination = file
        }
        history.append(Move(id: document.runtimeID, source: old, destination: file, identity: identity, digest: digest))
        if history.count > 128 { history.removeFirst() }
    }

    /// A hint for repair review. The caller must still verify both paths on disk before editing.
    static func previousURL(for document: TextDocument) -> URL? {
        guard document.isOpen, !document.hasPendingRelocation, let file = document.diskURL,
            let move = history.last(where: { $0.id == document.runtimeID }), same(file, move.destination),
            document.diskReadIdentity == move.identity, document.originalDiskFingerprint == move.digest,
            history.lazy.filter({ same($0.source, move.source) }).prefix(2).count == 1
        else { return nil }
        return move.source
    }

    static func knows(_ url: URL) -> Bool { history.contains { same($0.source, url) } }

    enum Request {
        case point(TextOpenRequest), symbol(SymbolLink), range(SourceRangeLink)
        var file: URL {
            switch self {
            case .point(let link): return link.file
            case .symbol(let link): return link.file
            case .range(let link): return link.file
            }
        }
    }

    private static let changed = WorkspaceError.invalid(
        Strings.text("moved.changed", "The file or starting view changed. Check the file and open the link again."))

    /// Retain only the metadata and digest during review. The final read belongs to the
    /// exact navigation operation. Pin its identity before using a live tab or publishing a new one.
    struct Target: Sendable {
        let url: URL
        let identity: FileSignature
        let digest: String

        nonisolated static func signature(_ url: URL) throws -> FileSignature {
            // Do not follow a newly substituted parent or a leaf alias, including after a panel returns.
            let fd = open(FileResidency.noFollowPath(url.path), O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                try url.resourceValues(forKeys: [.isAliasFileKey, .volumeIsLocalKey]).isAliasFile == false,
                try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
            else {
                throw WorkspaceError.invalid(
                    Strings.text("moved.local", "Choose a single local file without aliases or other links."))
            }
            try FileResidency.requireLocal(url)
            return FileSignature(info)
        }

        nonisolated func isCurrent(alongside target: Target? = nil) -> Bool {
            FileProbePool.shared.value(for: url, within: 0.08) { file in
                try FileResidency.withoutDownloads {
                    if let target, try Self.signature(target.url) != target.identity {
                        throw WorkspaceError.unsafeLocation
                    }
                    return try Self.signature(file)
                }
            } == identity
        }

        @MainActor func existing() throws -> TextDocument? {
            let documents = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.filter {
                $0.diskURL == url
                    || ($0.diskReadIdentity?.device == identity.device && $0.diskReadIdentity?.inode == identity.inode)
            }
            guard let doc = documents.first else {
                guard NSDocumentController.shared.document(for: url) == nil else { throw changed }
                return nil
            }
            guard documents.count == 1, doc.isOpen, !doc.isHeldForQuit, !doc.quitCloseDeferred,
                !doc.hasPendingRelocation, let disk = doc.diskURL, same(disk, url),
                let saved = doc.diskReadIdentity, SourceRangeLink.matchesSavedFile(saved, identity),
                doc.originalDiskFingerprint == digest
            else { throw changed }
            return doc
        }
    }

    static func inspect(_ file: URL) async throws -> Target {
        guard TextOpenRequest.encodedLocalPath(file) != nil else { throw TextOpenRequest.invalidURL }
        let work = Task.detached(priority: .userInitiated) {
            try FileResidency.withoutDownloads {
                try Task.checkCancellation()
                let url = URL(fileURLWithPath: FileResidency.noFollowPath(file.path), isDirectory: false)
                let identity = try Target.signature(url)
                let canonical = TextDocument.canonicalDiskURL(url)
                let sample = try WorkspaceStore.readChunks(
                    of: canonical, maximumBytes: SizePolicy.standard.reviewText, matching: identity,
                    isCancelled: { Task.isCancelled }, consume: { _ in })
                return Target(url: canonical, identity: identity, digest: sample.digest)
            }
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func suggestion(_ original: URL) async -> Target? {
        let moves = history.filter { same($0.source, original) }
        guard let move = moves.last,
            moves.allSatisfy({
                same($0.destination, move.destination) && $0.digest == move.digest
                    && SourceRangeLink.matchesSavedFile($0.identity, move.identity)
            }), let target = try? await inspect(move.destination), move.digest == target.digest,
            SourceRangeLink.matchesSavedFile(target.identity, move.identity)
        else { return nil }
        return target
    }

    enum Decision { case open, locate, cancel }
    typealias Review = @MainActor (URL, URL?) async -> Decision
    typealias Locate = @MainActor () async -> URL?

    static func recover(_ request: Request, in app: AppDelegate, review: Review? = nil, locate: Locate? = nil)
        async throws
    {
        let current = ExactLocation.navigationStillCurrent()
        guard !recovering, app.canManageWorkspaces, current(), let window = WorkspaceWindowController.current.window
        else { throw changed }
        recovering = true
        defer { recovering = false }
        let original = request.file
        var proposed = await suggestion(original)
        func validate() throws {
            try Task.checkCancellation()
            guard app.canManageWorkspaces, current() else { throw changed }
        }
        try validate()
        if case .range(let link) = request {
            // A verified move takes precedence over an unrelated replacement at the
            // original path. Otherwise that path may still hold the requested version.
            if let known = proposed {
                let version: String?
                if let live = try? known.existing() {
                    version = SourceRangeLink.version(of: live)
                } else {
                    version = SourceRangeLink.version(
                        identity: known.identity, encoding: link.encoding, digest: known.digest)
                }
                if version == link.version {
                    guard known.isCurrent() else { throw changed }
                    _ = try known.existing()
                    _ = try await link.open(recovered: known)
                    return
                }
            }
            do {
                _ = try await link.open()
                return
            } catch  where error.isFileNotFound || error is SourceRangeLink.VersionMismatch {
                try validate()
                proposed = nil
            }
        }
        let target: Target
        while true {
            let decision: Decision
            if let review {
                decision = await review(original, proposed?.url)
            } else {
                decision = await present(original, proposed: proposed?.url, in: window)
            }
            switch decision {
            case .cancel: throw CocoaError(.userCancelled)
            case .open:
                try validate()
                guard let proposed else { throw changed }
                target = proposed
            case .locate:
                try validate()
                let url: URL?
                if let locate { url = await locate() } else { url = await choose(in: window) }
                guard let url else { throw CocoaError(.userCancelled) }
                try validate()
                proposed = try await inspect(url)
                try validate()
                continue
            }
            break
        }
        guard target.isCurrent() else { throw changed }
        let existing = try target.existing()
        switch request {
        case .range(let link):
            _ = try await link.open(recovered: target)
        case .symbol(let link):
            let selected = try SymbolLink(
                file: target.url, grammar: link.grammar, name: link.name, encoding: link.encoding)
            try await app.symbolLinks.open(selected, in: app, recovered: target)
        case .point(let link):
            let document: TextDocument
            if let existing {
                document = existing
                document.showWindows()
            } else {
                let read = try await Task.detached(priority: .userInitiated) {
                    try FileResidency.withoutDownloads {
                        try TextOpenRequest.textFile(target.url, maximumBytes: SizePolicy.standard.reviewText)
                    }
                }.value
                try validate()
                guard read.sample.readIdentity == target.identity, read.sample.digest == target.digest,
                    try target.existing() == nil, target.isCurrent()
                else { throw changed }
                document = try DocumentFactory.openCaptured(read, from: target.url, expectedDiskURL: target.url)
            }
            link.reveal(in: document)
        }
    }

    static func alert(_ original: URL, proposed: URL?) -> TTAlert {
        let alert = TTAlert()
        alert.messageText =
            proposed == nil
            ? Strings.text("moved.missing", "Locate the linked file?")
            : Strings.text("moved.review", "Open the link in this file?")
        alert.informativeText =
            proposed == nil
            ? Strings.text("moved.find", "TextTank couldn’t verify the location. Choose a local file to review.")
            : Strings.text("moved.check", "Check both paths. The original link will stay unchanged.")
        let old = WorkspaceReferencePresentation.singleLine(original.path)
        var details = String(format: Strings.text("moved.from", "Original path\n%@"), old)
        if let proposed {
            details +=
                "\n\n"
                + String(
                    format: Strings.text("moved.to", "File to open\n%@"),
                    WorkspaceReferencePresentation.singleLine(proposed.path))
        }
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        text.writingToolsBehavior = .none
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.setAccessibilityLabel(Strings.text("moved.paths", "File paths for this link"))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 132))
        scroll.hasVerticalScroller = true
        scroll.documentView = text
        text.frame = scroll.contentView.bounds
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.string = details
        alert.accessoryView = scroll
        let cancel = alert.addButton(withTitle: Strings.text("moved.cancel", "Cancel"), role: .cancel)
        alert.addButton(withTitle: Strings.text("moved.locate", "Locate…"))
        if proposed != nil { alert.addButton(withTitle: Strings.text("moved.open", "Open")) }
        alert.keyboardOrder = [text] + alert.buttons
        alert.window.initialFirstResponder = cancel
        return alert
    }

    private static func present(_ original: URL, proposed: URL?, in window: NSWindow) async -> Decision {
        let alert = alert(original, proposed: proposed)
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                switch response {
                case .alertThirdButtonReturn: continuation.resume(returning: .open)
                case .alertSecondButtonReturn: continuation.resume(returning: .locate)
                default: continuation.resume(returning: .cancel)
                }
            }
        }
    }

    private static func choose(in window: NSWindow) async -> URL? {
        let panel = NSOpenPanel()
        panel.canDownloadUbiquitousContents = false
        panel.resolvesAliases = false
        panel.prompt = Strings.text("moved.locate.button", "Locate")
        panel.message = Strings.text(
            "moved.locate.prompt", "Choose the local file for this link. You can check its path before opening it.")
        guard await panel.beginSheetModal(for: window) == .OK else { return nil }
        return panel.url
    }
}
