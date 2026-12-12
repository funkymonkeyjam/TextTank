// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

struct SourceLocation: Equatable {
    let line: Int
    let column: Int

    init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }

    @MainActor init?(editor: TTEditor, byte: Int) {
        let physical = editor.physicalLineRange(at: byte)
        guard byte >= physical.location, byte <= NSMaxRange(physical), byte - physical.location <= 65_536 else {
            return nil
        }
        line = editor.historyLine(at: byte)
        column = editor.historyColumn(at: byte)
        guard editor.exactByte(line: line, column: column, tabWidth: editor.locationTabWidth) == byte else {
            return nil
        }
    }
}

struct SourceRangeLink {
    let file: URL
    let anchor: SourceLocation
    let caret: SourceLocation
    let width: Int
    let encoding: FileEncoding
    let version: String

    private static let invalid = WorkspaceError.invalid("This range link is incomplete or invalid.")
    private static let prefix = "texttank://range?"

    /// Only a version mismatch may invite a different file. Navigation cancellation,
    /// invalid endpoints and failed permission checks remain terminal errors.
    struct VersionMismatch: LocalizedError {
        var errorDescription: String? {
            Strings.text("moved.version", "This file doesn’t match the linked version. Copy a new range link.")
        }
    }

    init(_ raw: String) throws {
        guard raw.utf8.count <= 16_384, raw.prefix(Self.prefix.count).lowercased() == Self.prefix,
            let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
            parts.percentEncodedHost?.lowercased() == "range", parts.path.isEmpty, parts.fragment == nil,
            let items = parts.queryItems, items.count == 8
        else { throw Self.invalid }
        var fields = [String: String]()
        for item in items {
            guard let value = item.value, !value.isEmpty, fields.updateValue(value, forKey: item.name) == nil else {
                throw Self.invalid
            }
        }
        func number(_ key: String) throws -> Int {
            guard let value = fields[key], value.utf8.allSatisfy({ (48...57).contains($0) }),
                let integer = Int(value), integer > 0
            else { throw Self.invalid }
            return integer
        }
        guard let path = fields["path"], TextOpenRequest.validPath(path),
            let encoding = fields["encoding"].flatMap(FileEncoding.init(rawValue:)), let version = fields["version"],
            version.utf8.count == 64, version.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Self.invalid }
        self.file = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
        self.encoding = encoding
        self.version = version
        anchor = try SourceLocation(line: number("anchorLine"), column: number("anchorColumn"))
        caret = try SourceLocation(line: number("caretLine"), column: number("caretColumn"))
        width = try number("tabWidth")
        guard (1...32).contains(width), anchor != caret else { throw Self.invalid }
    }

    /// Metadata-only local-file checks share the worker and deadline used by other navigation.
    static func currentFile(_ url: URL) -> FileSignature? {
        FileProbePool.shared.value(for: url, within: 0.08) { file in
            try FileResidency.withoutDownloads {
                let local = try TextOpenRequest.localFile(file)
                try FileResidency.requireLocal(local)
                return try WorkspaceStore.signature(ofRegularFileAt: local, maximumBytes: Int.max)
            }
        }
    }

    static func matchesSavedFile(_ current: FileSignature, _ saved: FileSignature) -> Bool {
        // Presenting a document can change ctime by setting macOS metadata.
        current.device == saved.device && current.inode == saved.inode && current.size == saved.size
            && current.modifiedSeconds == saved.modifiedSeconds
            && current.modifiedNanoseconds == saved.modifiedNanoseconds
    }

    @MainActor static func link(for document: TextDocument, editor: TTEditor) -> String? {
        guard editor.hasLinkableSelection, let url = document.diskURL, let path = TextOpenRequest.encodedLocalPath(url),
            let anchor = SourceLocation(editor: editor, byte: editor.selectionAnchor),
            let caret = SourceLocation(editor: editor, byte: editor.selectionCaret),
            let version = version(of: document)
        else { return nil }
        let raw =
            "\(prefix)path=\(path)&anchorLine=\(anchor.line)&anchorColumn=\(anchor.column)"
            + "&caretLine=\(caret.line)&caretColumn=\(caret.column)&tabWidth=\(editor.locationTabWidth)"
            + "&encoding=\(document.savedFormat.encoding.rawValue)&version=\(version)"
        return raw.utf8.count <= 16_384 ? raw : nil
    }

    /// The link contains an opaque version, with no passage bytes. Unsaved revisions also bind
    /// the link to the owning live document and load epoch. Saving a new disk version expires it.
    @MainActor static func version(of document: TextDocument) -> String? {
        guard let identity = document.diskReadIdentity, let digest = document.originalDiskFingerprint else {
            return nil
        }
        let live =
            document.hasUnsavedState
            ? ":\(document.runtimeID.rawValue.uuidString):\(document.loadEpoch):\(document.editor.revision)" : ""
        return version(identity: identity, encoding: document.savedFormat.encoding, digest: digest, live: live)
    }

    static func version(identity: FileSignature, encoding: FileEncoding, digest: String, live: String = "") -> String {
        let input =
            "\(identity.device):\(identity.inode):\(identity.size):\(identity.modifiedSeconds)"
            + ":\(identity.modifiedNanoseconds)"
            + ":\(encoding.rawValue):\(digest)" + live
        return WorkspaceStore.fingerprint(Data(input.utf8))
    }

    @MainActor func open(recovered: MovedLinks.Target? = nil) async throws -> TextDocument {
        try await ExactLocation.resolve(
            file: recovered?.url ?? file, anchor: anchor, caret: caret, range: self, recovered: recovered)
    }
}

@MainActor enum ExactLocation {
    private static var opening = false
    private nonisolated static let stale = WorkspaceError.invalid(
        "The file or its text has changed. Copy a new range link.")
    private static let unavailable = WorkspaceError.invalid(
        Strings.text(
            "link.location.unavailable",
            "TextTank couldn’t show this location. Try again when you’re ready to navigate."))
    private static let outside = WorkspaceError.invalid(
        "This location is outside the text, inside a tab, or beyond 64 KiB on its line.")
    /// Compare the source of an asynchronous navigation before publishing the destination.
    /// A pending file read must yield to typing, a different tab or a newly opened sheet.
    static func navigationStillCurrent() -> () -> Bool {
        let host = WorkspaceWindowController.current
        let model = host.model, tabs = host.tabSelection, pane = host.active, mode = pane?.viewMode
        let editor = pane?.activeEditor, revision = editor?.revision, generation = editor?.selectionGeneration
        // Large multiple selections stay bounded. For ordinary selections, compare the actual
        // state because a paint-only Scintilla notification can advance the generation.
        let selection = (editor?.selectionCount ?? 0) <= 1024 ? editor?.selectionSnapshot : nil
        let window = host.window, responder = window?.firstResponder, key = NSApp.keyWindow
        let preview = pane?.previewCoordinator?.pane
        let loading = preview.flatMap { responder === $0 && $0.focusView === $0 ? $0 : nil }
        let focusGeneration = loading?.automaticFocusGeneration
        return {
            guard host.acceptsDocumentCreation, !host.tabCommands.isBusy, !host.tabCommands.isReopening,
                !host.tabCommands.isTerminating, !host.hasAttachedSheet, NSApp.modalWindow == nil,
                !TextDocument.quitIsCertain, EditorServices.current?.reviewingTermination() != true,
                !CompareCommandScope.blocksWorkspace, host.model == model, host.tabSelection == tabs,
                host.active === pane, pane?.activeEditor === editor, pane?.viewMode == mode,
                editor?.revision == revision,
                host.window === window, NSApp.keyWindow === key
            else { return false }
            if window?.firstResponder !== responder {
                guard let loading, pane?.previewCoordinator?.pane === loading,
                    loading.automaticFocusGeneration != focusGeneration,
                    let handedOff = loading.automaticFocusResponder, window?.firstResponder === handedOff
                else { return false }
            }
            if let selection {
                return (editor?.selectionCount ?? 0) <= 1024 && editor?.selectionSnapshot == selection
            }
            return editor?.selectionGeneration == generation
        }
    }

    static func open(file: URL, line: Int, column: Int) async throws -> TextDocument {
        let location = SourceLocation(line: line, column: column)
        return try await resolve(file: file, anchor: location, caret: location, range: nil)
    }

    static func open(bookmark: NamedLineBookmark) async throws -> TextDocument {
        let point = SourceLocation(line: bookmark.line, column: 1)
        return try await resolve(
            file: URL(fileURLWithPath: bookmark.path, isDirectory: false), anchor: point,
            caret: point, range: nil, bookmark: bookmark)
    }

    fileprivate static func resolve(
        file: URL, anchor: SourceLocation, caret: SourceLocation, range: SourceRangeLink?,
        bookmark: NamedLineBookmark? = nil, recovered: MovedLinks.Target? = nil
    )
        async throws -> TextDocument
    {
        let stale = bookmark == nil ? Self.stale : NamedLineBookmark.stale
        guard file.isFileURL, ["", "localhost"].contains((file.host ?? "").lowercased()),
            TextOpenRequest.validPath(file.path),
            anchor.line > 0, anchor.column > 0, caret.line > 0, caret.column > 0
        else { throw outside }
        let stillCurrent = navigationStillCurrent()
        guard stillCurrent(), !opening else { throw unavailable }
        opening = true
        defer { opening = false }
        let (url, canonical, initialIdentity) = try await Task.detached {
            try FileResidency.withoutDownloads {
                let local = try TextOpenRequest.localFile(URL(fileURLWithPath: file.path, isDirectory: false))
                try FileResidency.requireLocal(local)
                return (
                    local, TextDocument.canonicalDiskURL(local),
                    try WorkspaceStore.signature(ofRegularFileAt: local, maximumBytes: Int.max)
                )
            }
        }.value
        let controller = NSDocumentController.shared
        func bounds(in document: TextDocument, coldWidth: Int? = nil, observed: FileSignature? = nil) throws -> (
            Int, Int
        ) {
            guard !document.isClosed, !document.isHeldForQuit, !document.quitCloseDeferred,
                !document.hasPendingRelocation
            else { throw unavailable }
            if let recovered {
                guard initialIdentity == recovered.identity, document.originalDiskFingerprint == recovered.digest,
                    recovered.isCurrent()
                else { throw stale }
            }
            let editor = document.presentation?.activeEditor ?? document.editor
            if let version = range?.version ?? bookmark?.version {
                guard SourceRangeLink.version(of: document) == version else {
                    if range != nil { throw SourceRangeLink.VersionMismatch() }
                    throw stale
                }
                guard let identity = document.diskReadIdentity,
                    let current = recovered?.identity ?? observed ?? SourceRangeLink.currentFile(url),
                    SourceRangeLink.matchesSavedFile(current, identity)
                else { throw stale }
                // AppKit updates metadata on document presentation, advancing ctime alone.
                // The open editor owns the bytes; cold opens verify the actual read digest.
            }
            let width = range?.width ?? coldWidth ?? editor.locationTabWidth
            let a = editor.exactByte(line: anchor.line, column: anchor.column, tabWidth: width)
            let b = anchor == caret ? a : editor.exactByte(line: caret.line, column: caret.column, tabWidth: width)
            guard a != NSNotFound, b != NSNotFound else { throw outside }
            return (a, b)
        }

        try Task.checkCancellation()
        guard stillCurrent() else { throw unavailable }
        func existing() throws -> TextDocument? {
            let registered = controller.documents.compactMap { $0 as? TextDocument }.filter(\.isOpen)
            let exact = registered.filter { $0.diskURL == canonical }
            if let document = exact.first {
                guard exact.count == 1, let identity = document.diskReadIdentity,
                    identity.device == initialIdentity.device, identity.inode == initialIdentity.inode
                else { throw stale }
                return document
            }
            if registered.contains(where: {
                $0.diskReadIdentity?.device == initialIdentity.device
                    && $0.diskReadIdentity?.inode == initialIdentity.inode
            }) {
                throw WorkspaceError.invalid(
                    "This file is open under a different path. Use the path of the open document.")
            }
            // An unregistered document can still be owned by AppKit during quit review.
            guard controller.document(for: url) == nil else { throw unavailable }
            return nil
        }
        var document = try existing()
        var resolved: (Int, Int)?
        if document == nil {
            let needsStyle = range == nil && bookmark == nil, encoding = range?.encoding ?? bookmark?.encoding
            let (read, projectWidth) = try await Task.detached {
                try FileResidency.withoutDownloads {
                    let limit = SizePolicy.standard.reviewText
                    let identity = initialIdentity
                    guard identity.size <= limit else {
                        throw WorkspaceError.invalid("Open this file in TextTank first, then try the location again.")
                    }
                    let read = try TextOpenRequest.textFile(url, maximumBytes: limit, as: encoding)
                    guard read.sample.readIdentity == identity else { throw stale }
                    let style = needsStyle ? EditorConfig.read(for: url) : nil
                    return (read, style?.tabWidth ?? style?.indentSize)
                }
            }.value
            try Task.checkCancellation()
            guard stillCurrent() else { throw unavailable }
            document = try existing()
            if document == nil {
                let width = projectWidth ?? EditorServices.current?.settings?.value.tabWidth
                document = try DocumentFactory.openCaptured(
                    read, from: url, expectedDiskURL: canonical, as: encoding,
                    display: false
                ) { candidate in
                    // bounds verifies the recovered identity against the path once, including alias checks.
                    guard let observed = recovered?.identity ?? SourceRangeLink.currentFile(url),
                        read.sample.readIdentity == observed
                    else {
                        throw stale
                    }
                    resolved = try bounds(in: candidate, coldWidth: width, observed: observed)
                }
            }
        }
        guard let document else { throw outside }
        let (a, b) = try resolved ?? bounds(in: document)
        document.showWindows()
        if let pane = document.presentation {
            if pane.viewMode == .preview { pane.revealSource() }
            let editor = pane.activeEditor
            let move = {
                editor.revealLocation(anchor: a, caret: b)
                return true
            }
            _ =
                EditorServices.current?.macros?.unrecordedJump(
                    in: editor, reason: "Exact location links are not recorded in macros.", move) ?? move()
            pane.hostWindow?.makeFirstResponder(editor)
        }
        return document
    }
}

extension EditorWindowController {
    var canCopyLinkToRange: Bool {
        canCopyLinkToThisLine && activeEditor.hasLinkableSelection
            && (document as? TextDocument)?.diskReadIdentity != nil
    }

    @objc func copyLinkToRange(_ sender: Any?) {
        guard canCopyLinkToRange, matchesSourceContext(sender), let document = document as? TextDocument else { return }
        guard let file = document.diskURL, let saved = document.diskReadIdentity,
            let observed = SourceRangeLink.currentFile(file), SourceRangeLink.matchesSavedFile(observed, saved)
        else {
            showTransientStatus("This file has changed or its local copy is unavailable. Check it in Finder.")
            return
        }
        let item = NSPasteboardItem()
        guard let link = SourceRangeLink.link(for: document, editor: activeEditor),
            item.setString(link, forType: .string), item.setString(link, forType: .URL),
            let board = RuntimeEnvironment.current.generalPasteboard()
        else {
            showTransientStatus("Couldn’t copy this range. Choose endpoints within the first 64 KiB of their lines.")
            return
        }
        board.clearContents()
        guard board.writeObjects([item]) else {
            showTransientStatus("Couldn’t copy the range link. Try again.")
            return
        }
        showTransientStatus(
            document.hasUnsavedState
                ? "Link copied with the full local file path. It works while this edited version is open."
                : "Link copied with the full local file path. It works for this saved version.")
    }
}
