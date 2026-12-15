// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-70–74, DS-90, DS-97, DS-107. Read one resident source at a time. A Markdown
/// destination is only a name comparison. No destination supplies a path to read.
struct ReferenceSearch: Sendable {
    struct Version: Equatable, Sendable {
        let id: DocumentID
        let revision: UInt
        let epoch: UInt
        let format: FileFormat

        @MainActor init(_ document: TextDocument) {
            id = document.runtimeID
            revision = document.editor.revision
            epoch = document.loadEpoch
            format = document.format
        }
    }

    struct Hit: Sendable {
        let root: NavigationFavorite
        let source: MovedLinks.Target
        let relative: String
        let line: Int
        let link: MarkdownLinkIndex.Use
        let live: Version?
        let format: FileFormat
        let digest: String
        var file: URL { source.url }

        var location: Location {
            Location(root: root, source: source, range: link.use, live: live, format: format, digest: digest)
        }

        @MainActor func existing() throws -> TextDocument? { try location.existing() }
    }

    /// Shared by backlink and task navigation. A byte range is meaningful only
    /// in this captured version, under this exact parent directory.
    struct Location: Sendable {
        let root: NavigationFavorite
        let source: MovedLinks.Target
        let range: Range<Int>
        let live: Version?
        let format: FileFormat
        let digest: String
        var file: URL { source.url }

        @MainActor func existing() throws -> TextDocument? {
            let document = try FileResidency.withoutDownloads { try source.existing() }
            guard document.map(Version.init) == live else { throw FormFailure.documentChanged }
            return document
        }
    }

    let hits: [Hit]
    let skipped: Int
    let limited: Bool
    let scanned: Int
    static let maximumHits = 500
    private static let maximumBytes = 32 * 1024 * 1024
    private static let perFile = SizePolicy.standard.functionNavigation

    private static func path(_ file: URL) -> String { FileResidency.noFollowPath(file.path) }

    private static func components(_ file: URL, in root: URL) -> [String]? {
        guard file.isFileURL, root.isFileURL else { return nil }
        let base = path(root)
        return FolderSearch.relativeComponents(of: path(file), under: base == "/" ? "/" : base + "/")
    }

    /// Split before percent-decoding. A leading combining mark can join a slash
    /// in a Swift Character, so delimiters and component boundaries are bytes.
    static func resolve(_ address: String, from source: URL, root: URL) -> (
        file: URL, fragment: String?, ambiguous: Bool
    )? {
        guard address.utf8.count <= 8192, var names = components(source, in: root) else { return nil }
        let parts = address.utf8.split(separator: 35, maxSplits: 1, omittingEmptySubsequences: false)
        let raw = parts[0]
        guard !raw.isEmpty, !raw.contains(63), raw.first != 47, raw.last != 47,
            !raw.prefix(while: { $0 != 47 }).contains(58)
        else { return nil }
        names.removeLast()
        var enteredFolder = false, ambiguous = false
        let segments = raw.split(separator: 47, omittingEmptySubsequences: false)
        for (index, piece) in segments.enumerated() {
            guard !piece.isEmpty, let name = String(decoding: piece, as: UTF8.self).removingPercentEncoding,
                !name.utf8.contains(47), !name.utf8.contains(92),
                name.rangeOfCharacter(from: .controlCharacters) == nil
            else { return nil }
            if name == "." || name == ".." {
                guard index + 1 < segments.count, piece.elementsEqual(name.utf8) else { return nil }
                if name == ".." {
                    guard !names.isEmpty else { return nil }
                    // An intermediate name may be absent or point to a different directory.
                    // Track that ambiguity so repair can decline the entire affected file.
                    if enteredFolder { ambiguous = true }
                    names.removeLast()
                }
            } else {
                enteredFolder = true
                names.append(name)
            }
        }
        var fragment: String?
        if parts.count == 2 {
            guard !parts[1].contains(35),
                let value = String(decoding: parts[1], as: UTF8.self).removingPercentEncoding,
                value.rangeOfCharacter(from: .controlCharacters) == nil
            else { return nil }
            fragment = value
        }
        let base = path(root)
        let resolved = (base == "/" ? "/" : base + "/") + names.joined(separator: "/")
        return (URL(fileURLWithPath: resolved, isDirectory: false), fragment, ambiguous)
    }

    private static func check(_ progress: Progress) throws {
        if progress.isCancelled || Task.isCancelled { throw CancellationError() }
    }

    /// Also bind the descriptor to the selected root. A replacement directory
    /// at the same path cannot supply a result or satisfy an earlier review.
    private static func validateFolder(_ folder: NavigationFavorite) throws {
        do { try folder.validateTarget() } catch {
            throw WorkspaceError.invalid(
                Strings.text("links.changed", "The workspace folder changed. Check its location and search again."))
        }
    }

    private static func requireVisible(_ file: URL) throws {
        let values = try file.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
        guard file.lastPathComponent.utf8.first != 46, values.isHidden == false, values.isPackage != true
        else { throw WorkspaceError.unsafeLocation }
    }

    static func directory(_ url: URL) throws -> NavigationFavorite {
        let folder = try NavigationFavorite(at: url)
        guard folder.directory, try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw WorkspaceError.unsafeLocation }
        return folder
    }

    static func read(
        _ file: URL, under root: NavigationFavorite, expected: FileSignature? = nil,
        remaining: Int, deadline: TimeInterval, cancellation: FolderSearchCancellation, charge: (Int) -> Void
    ) throws -> (MovedLinks.Target, Data) {
        try FileResidency.withoutDownloads {
            let folder = URL(fileURLWithPath: path(root.url), isDirectory: true)
            try validateFolder(root)
            let opened = try FolderSearch.openCanonicalDirectory(folder)
            defer { close(opened.fd) }
            var info = stat()
            guard fstat(opened.fd, &info) == 0, root.refersTo(FileSignature(info)),
                opened.path.utf8.elementsEqual(folder.path.utf8)
            else { throw WorkspaceError.unsafeLocation }
            try requireVisible(file)
            let identity = try MovedLinks.Target.signature(file)
            guard identity.size <= perFile, expected == nil || identity == expected else {
                throw WorkspaceError.unsafeLocation
            }
            let data = try FolderSearch.readFile(
                file, root: folder, rootFD: opened.fd, maximumBytes: perFile, inspectionRemaining: remaining,
                deadline: deadline, cancellation: cancellation, expectedIdentity: identity, onBytes: charge)
            guard try MovedLinks.Target.signature(file) == identity else { throw WorkspaceError.unsafeLocation }
            return (.init(url: file, identity: identity, digest: WorkspaceStore.fingerprint(data)), data)
        }
    }

    @MainActor static func overlay(_ source: MovedLinks.Target) throws -> (Version, Data, Bool)? {
        guard let document = try source.existing() else { return nil }
        guard document.editor.byteLength <= perFile, let bytes = document.editor.checkedUTF8Data else {
            throw FormFailure.documentChanged
        }
        return (Version(document), bytes, document.hasUnsavedState)
    }

    @MainActor static func scan(
        root: URL, target: URL, fragment: String?, progress: Progress, excluding: URL? = nil
    ) async throws -> Self {
        try check(progress)
        guard components(target, in: root) != nil else { throw WorkspaceError.unsafeLocation }
        let cancellation = FolderSearchCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await search(
                root: root, target: target, fragment: fragment, progress: progress, excluding: excluding,
                cancellation: cancellation)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try check(progress)
            return result
        } onCancel: {
            cancellation.cancel()
            progress.cancel()
            worker.cancel()
        }
    }

    private static func search(
        root: URL, target: URL, fragment: String?, progress: Progress, excluding: URL?,
        cancellation: FolderSearchCancellation
    ) async throws -> Self {
        let deadline = ProcessInfo.processInfo.systemUptime + 9.5
        let folder = URL(fileURLWithPath: path(root), isDirectory: true)
        let anchor = try directory(folder)
        let inventory = WorkspaceFileIndex.scan([folder], limit: 500, directoryLimit: 128, deadline: deadline) { url in
            try check(progress)
            _ = try directory(url)
            if url != folder { try FileResidency.withoutDownloads { try requireVisible(url) } }
        }
        try check(progress)
        var hits: [Hit] = []
        var limited = inventory.limited
        var skipped = inventory.skipped + inventory.unreadable + inventory.onlineOnly
        var scanned = 0, remaining = maximumBytes
        let targetPath = path(target), excluded = excluding.map(path)
        for file in inventory.files {
            try check(progress)
            let url = file.url
            let currentPath = path(url)
            guard !currentPath.utf8.elementsEqual(targetPath.utf8),
                excluded.map({ !currentPath.utf8.elementsEqual($0.utf8) }) ?? true,
                PreviewKind.kind(languageID: "", fileExtension: url.pathExtension) == .markdown
            else { continue }
            guard hits.count < maximumHits, remaining > 0, ProcessInfo.processInfo.systemUptime < deadline else {
                limited = true
                break
            }
            do {
                let (source, raw) = try read(
                    url, under: anchor, remaining: remaining, deadline: deadline, cancellation: cancellation
                ) { remaining -= $0 }
                try check(progress)
                let live = try await overlay(source)
                let bytes: Data, format: FileFormat
                if let live {
                    bytes = live.1
                    format = live.0.format
                } else {
                    let decoded = try FileCodec.decode(raw)
                    bytes = Data(decoded.text.utf8)
                    format = decoded.format
                }
                guard bytes.count <= perFile, !bytes.contains(where: { $0 < 32 && !(9...13).contains($0) }) else {
                    skipped += 1
                    continue
                }
                let extra = max(0, bytes.count - raw.count)
                guard remaining >= extra else {
                    limited = true
                    break
                }
                remaining -= extra
                let index = try MarkdownLinkIndex.scan(bytes, progress: progress)
                try check(progress)
                guard !index.incomplete else {
                    limited = true
                    skipped += 1
                    continue
                }
                scanned += 1
                var offset = 0, line = 1
                let first = hits.count
                var incomplete = false
                let digest = WorkspaceStore.fingerprint(bytes)
                for link in index.uses.sorted(by: { $0.use.lowerBound < $1.use.lowerBound }) {
                    try check(progress)
                    guard ProcessInfo.processInfo.systemUptime < deadline else {
                        incomplete = true
                        break
                    }
                    guard let match = resolve(link.address, from: url, root: folder),
                        path(match.file).utf8.elementsEqual(targetPath.utf8),
                        fragment == nil || fragment == match.fragment
                    else { continue }
                    if fragment != nil && match.ambiguous {
                        skipped += 1
                        continue
                    }
                    guard hits.count < maximumHits else {
                        incomplete = true
                        break
                    }
                    while offset < link.use.lowerBound {
                        if bytes[offset] == 13 || (bytes[offset] == 10 && (offset == 0 || bytes[offset - 1] != 13)) {
                            line += 1
                        }
                        offset += 1
                    }
                    hits.append(
                        Hit(
                            root: anchor, source: source, relative: file.relative, line: line, link: link,
                            live: live?.0, format: format, digest: digest))
                }
                if incomplete {
                    limited = true
                    // A file-wide search feeds repair. Never offer a partial source.
                    if fragment == nil {
                        hits.removeSubrange(first...)
                        skipped += 1
                        scanned -= 1
                    }
                    break
                }
            } catch {
                try check(progress)
                skipped += 1
                if remaining < perFile || ProcessInfo.processInfo.systemUptime >= deadline { limited = true }
            }
        }
        // Reserve the last half second for sources that changed during the scan.
        // Rows from one source are contiguous. Recheck ownership once per file.
        var verified = [Hit]()
        var previous: URL?
        var include = false
        for hit in hits {
            try check(progress)
            if previous?.path.utf8.elementsEqual(hit.file.path.utf8) != true {
                guard ProcessInfo.processInfo.systemUptime < deadline + 0.5 else {
                    limited = true
                    break
                }
                previous = hit.file
                do {
                    let current = try FileResidency.withoutDownloads { try MovedLinks.Target.signature(hit.file) }
                    _ = try await hit.existing()
                    include = current == hit.source.identity
                } catch { include = false }
                if !include {
                    skipped += 1
                    scanned -= 1
                }
            }
            if include { verified.append(hit) }
        }
        try check(progress)
        try validateFolder(anchor)
        return Self(hits: verified, skipped: skipped, limited: limited, scanned: scanned)
    }

    /// Recheck the exact source bytes before opening. All fallible validation
    /// of a cold document runs before registration and window construction.
    @MainActor static func materialize(_ hit: Hit, target: MovedLinks.Target? = nil, validate: @MainActor () -> Bool)
        async throws -> TextDocument
    {
        try await materialize(hit.location, target: target, validate: validate)
    }

    @MainActor private static func materialize(
        _ hit: Location, target: MovedLinks.Target?, validate: @MainActor () -> Bool
    ) async throws -> TextDocument {
        guard validate() else { throw FormFailure.documentChanged }
        let cancellation = FolderSearchCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try read(
                hit.file, under: hit.root, expected: hit.source.identity, remaining: perFile,
                deadline: ProcessInfo.processInfo.systemUptime + 5, cancellation: cancellation
            ) { _ in }
        }
        let (source, raw) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            cancellation.cancel()
            worker.cancel()
        }
        try Task.checkCancellation()
        guard source.digest == hit.source.digest, validate(), source.isCurrent(alongside: target) else {
            throw FormFailure.documentChanged
        }
        func verify(_ document: TextDocument) throws {
            guard document.format == hit.format, document.editor.byteLength <= perFile,
                let bytes = document.editor.checkedUTF8Data, WorkspaceStore.fingerprint(bytes) == hit.digest,
                !hit.range.isEmpty, hit.range.lowerBound >= 0, hit.range.upperBound <= bytes.count
            else { throw FormFailure.documentChanged }
        }
        if let document = try hit.existing() {
            try verify(document)
            return document
        }
        let sample = FileSample(digest: source.digest, signature: nil, readIdentity: source.identity)
        let read = CapturedFileRead(data: raw, sample: sample, modificationDate: source.identity.modificationDate)
        return try FileResidency.withoutDownloads {
            try DocumentFactory.openCaptured(
                read, from: hit.file, expectedDiskURL: hit.file, display: false, restore: verify)
        }
    }

    @MainActor static func open(
        _ hit: Hit, target: MovedLinks.Target? = nil, validate: @MainActor () -> Bool = { true }
    ) async throws -> TextDocument {
        try await openLocation(hit.location, target: target, validate: validate)
    }

    @MainActor static func openLocation(
        _ hit: Location, target: MovedLinks.Target? = nil, validate: @MainActor () -> Bool = { true }
    ) async throws -> TextDocument {
        let current = ExactLocation.navigationStillCurrent()
        let document = try await materialize(hit, target: target) { current() && validate() }
        document.showWindows()
        if let pane = document.presentation {
            if pane.viewMode == .preview { pane.revealSource() }
            let editor = pane.activeEditor
            let jump = {
                editor.revealLocation(anchor: hit.range.lowerBound, caret: hit.range.upperBound)
                return true
            }
            _ =
                EditorServices.current?.macros?.unrecordedJump(
                    in: editor, reason: "Opening a reference is not recorded in macros.", jump) ?? jump()
            pane.hostWindow?.makeFirstResponder(editor)
        }
        return document
    }
}
