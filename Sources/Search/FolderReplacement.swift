// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import NativeSearch

package struct FolderReplacementOutcome: Sendable {
    package init(url: URL, status: Status, message: String, backup: URL?, recoveryReport: URL? = nil) {
        self.url = url
        self.status = status
        self.message = message
        self.backup = backup
        self.recoveryReport = recoveryReport
    }

    package enum Status: String, Sendable {
        case replaced, unchanged, conflict, skipped, failed, cancelled, timedOut, stopped
        package var displayName: String {
            switch self {
            case .replaced: return Strings.text("replacement.replaced", "Replaced")
            case .unchanged: return Strings.text("replacement.unchanged", "Unchanged")
            case .conflict: return Strings.text("replacement.conflict", "Changed since search")
            case .skipped: return Strings.text("replacement.skipped", "Skipped")
            case .failed: return Strings.text("replacement.failed", "Failed")
            case .timedOut: return "Search timed out"
            case .stopped: return "Stopped early"
            case .cancelled: return Strings.text("replacement.cancelled", "Cancelled")
            }
        }
    }
    package let url: URL, status: Status, message: String, backup: URL?
    package var recoveryReport: URL?
}
/// Explicit disk replacement of a completed folder-search snapshot. Each file has
/// its own byte-exact recovery copy. This is NOT an atomic multi-file transaction.
/// Descriptor traversal rejects symlink parents/leaves. Compare just before rename
/// detects ordinary external changes; noncooperating writers can still race the
/// final stat/rename interval. Open documents are excluded by the UI.
package enum FolderReplacement {
    private enum Failure: LocalizedError {
        case unsafe, changed, inputTooLarge, resultTooLarge, cancelled
        var errorDescription: String? {
            switch self {
            case .unsafe: return "Not a writable single-link regular file inside the chosen directory."
            case .changed: return "File changed since search; search again before replacing."
            case .inputTooLarge:
                return
                    "The source exceeds the \(SizePolicy.describe(SizePolicy.standard.folderInput)) replacement input limit. Choose a smaller file."
            case .resultTooLarge:
                return
                    "The encoded result exceeds the \(SizePolicy.describe(SizePolicy.standard.folderReplacementOutput)) replacement output limit. Shorten the replacement or target fewer matches."
            case .cancelled: return "Cancelled before committing this file."
            }
        }
    }
    package struct OperationBudget: Sendable {
        private let deadline: TimeInterval
        private let clock: @Sendable () -> TimeInterval
        private let perFile: TimeInterval
        private var consecutiveTimeouts = 0
        private var exhausted = false
        package var requireResident: @Sendable (URL) throws -> Void = { try FileResidency.requireLocal($0) }

        package init(
            seconds: TimeInterval = 30, perFile: TimeInterval = SearchCore.defaultTimeLimit,
            clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) {
            self.clock = clock
            deadline = clock() + seconds
            self.perFile = perFile
        }

        fileprivate func remaining(_ cancellation: FolderSearchCancellation) throws -> TimeInterval {
            if cancellation.isCancelled || Task.isCancelled { throw Failure.cancelled }
            if consecutiveTimeouts >= 3 { throw Limit.repeatedTimeout }
            let seconds = deadline - clock()
            guard !exhausted, seconds > 0 else { throw Limit.elapsed }
            return seconds
        }

        fileprivate mutating func search(_ text: String, options: SearchOptions, cancellation: FolderSearchCancellation)
            throws -> SearchReport
        {
            let available = try remaining(cancellation)
            do {
                let matches = try SearchCore.search(
                    text, options: options, cancellation: cancellation.engineToken,
                    limit: 100_000, timeLimit: min(perFile, available))
                consecutiveTimeouts = 0
                return matches
            } catch {
                _ = try remaining(cancellation)
                guard TTSearchEngine.timedOut(error as NSError) else {
                    consecutiveTimeouts = 0
                    throw error
                }
                if available <= perFile {
                    exhausted = true
                    throw Limit.elapsed
                }
                consecutiveTimeouts += 1
                throw consecutiveTimeouts >= 3 ? Limit.repeatedTimeout : Limit.fileTimeout
            }
        }
    }

    private enum Limit: LocalizedError {
        case elapsed, repeatedTimeout, fileTimeout, comparisonTime, patchOutput(Int), comparison(ReviewBudgetReason)
        var errorDescription: String? {
            switch self {
            case .elapsed:
                return "The folder operation reached its time limit. Select fewer files or simplify the search."
            case .repeatedTimeout:
                return "Three consecutive file searches timed out. Simplify the pattern before trying again."
            case .fileTimeout: return "This file search timed out. Simplify the pattern or choose a smaller file."
            case .comparisonTime: return "Comparing this file exceeded the preview time limit. Select a smaller change."
            case .patchOutput(let limit):
                return
                    "The patch exceeds the \(SizePolicy.describe(limit)) output limit. Preview fewer files or smaller changes."
            case .comparison(let reason):
                return "The comparison reached its \(reason.rawValue) limit. Preview a smaller file or change."
            }
        }
    }
    /// Paths also protect missing files. Device and inode cover alternate spellings of existing tabs.
    private struct OpenFiles {
        private let paths: Set<String>
        private let identities: Set<OpenFileIdentity>

        init(_ files: Set<URL>) {
            paths = Set(files.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
            identities = Set(files.compactMap(Self.identity))
        }
        private static func identity(_ url: URL) -> OpenFileIdentity? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return OpenFileIdentity(FileSignature(info))
        }
        func contains(_ url: URL) -> Bool {
            guard !paths.isEmpty else { return false }
            if paths.contains(url.standardizedFileURL.resolvingSymlinksInPath().path) { return true }
            guard let identity = Self.identity(url) else { return false }
            return identities.contains(identity)
        }
    }

    /// The same bytes can belong to another file or lose a qualifying tag after the search.
    /// Keep the captured filename and scope, and recheck mutable predicates under withoutDownloads.
    fileprivate struct FilteredSource: Sendable {
        let url: URL
        let identity: FileSignature
        let filters: FileFilters

        init?(_ rows: [FolderSearchMatch], info: stat) throws {
            guard let first = rows.first,
                rows.allSatisfy({
                    $0.sourceIdentity == first.sourceIdentity && $0.sourceFilters == first.sourceFilters
                        && $0.sourceSHA256 == first.sourceSHA256
                })
            else { throw Failure.changed }
            if first.sourceIdentity == nil && first.sourceFilters == nil { return nil }
            // Open tabs are never disk targets. A previously open result cannot become one by closing the tab.
            guard let signature = first.sourceIdentity, signature == FileSignature(info),
                let criteria = first.sourceFilters, !criteria.isEmpty, criteria.open != true,
                let root = first.sourceRoot, criteria.contains(first.url, under: root, directory: false)
            else { throw Failure.changed }
            url = first.url
            identity = signature
            filters = criteria
            try verify()
        }

        func verify() throws {
            let fd = open(FileResidency.noFollowPath(url.path), O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.changed }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0,
                FileSignature(info) == identity, try filters.acceptsMetadata(url, identity: identity)
            else { throw Failure.changed }
        }
    }

    private struct Projection {
        let original: Data, encoded: Data, oldText: String, newText: String, format: FileFormat, count: Int
    }
    private struct SelectedFile {
        let parent: Int32, source: Int32, info: stat, parts: [String]
        init(root: Int32, prefix: String, url: URL, privateRoot: String) throws {
            guard let parts = FolderSearch.relativeComponents(of: url.path, under: prefix),
                !FolderSearch.isRecoveryArtifact(parts[parts.count - 1]),
                !FolderReplacementBatch.contains(url.path, in: privateRoot)
            else { throw Failure.unsafe }
            let parent = try openParent(root: root, parts: parts)
            let source = openat(parent, parts.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            var info = stat()
            guard source >= 0, fstat(source, &info) == 0 else {
                let code = errno
                close(parent)
                if source >= 0 { close(source) }
                if code == EDEADLK { throw FileResidency.Failure.onlineOnly }
                throw Failure.unsafe
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                info.st_mode & 0o222 != 0, info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0
            else {
                close(source)
                close(parent)
                if info.st_flags & UInt32(SF_DATALESS) != 0 { throw FileResidency.Failure.onlineOnly }
                throw Failure.unsafe
            }
            self.parts = parts
            self.parent = parent
            self.source = source
            self.info = info
        }
        func closeDescriptors() {
            close(source)
            close(parent)
        }
        func project(
            url: URL, expected: String, options: SearchOptions, cancellation: FolderSearchCancellation,
            budget: inout OperationBudget
        ) throws
            -> Projection
        {
            guard info.st_size >= 0, info.st_size <= SizePolicy.standard.folderInput else {
                throw Failure.inputTooLarge
            }
            let original = try read(
                source, size: Int(info.st_size), cancellation: cancellation, path: url.path, budget: budget)
            guard sha(original) == expected else { throw Failure.changed }
            let decoded = try FileCodec.decode(original)
            let found = try budget.search(decoded.text, options: options, cancellation: cancellation)
            _ = try budget.remaining(cancellation)
            guard !found.truncated else {
                throw FolderSearchError.invalidRequest("Replacement result limit reached; file not changed.")
            }
            let output: String
            do {
                output = try SearchCore.replacing(
                    decoded.text, with: found.hits, cancellation: cancellation.engineToken)
            } catch {
                if cancellation.isCancelled { throw Failure.cancelled }
                throw error
            }
            let encoded = try FileCodec.encode(output, format: decoded.format)
            _ = try budget.remaining(cancellation)
            guard encoded.count <= SizePolicy.standard.folderReplacementOutput else { throw Failure.resultTooLarge }
            return Projection(
                original: original, encoded: encoded, oldText: decoded.text,
                newText: output, format: decoded.format, count: found.hits.count)
        }
    }
    static package func replace(
        directory: URL, matches: [FolderSearchMatch], options: SearchOptions, excluding: Set<URL> = [],
        cancellation: FolderSearchCancellation = FolderSearchCancellation(),
        batch: FolderReplacementBatch = FolderReplacementBatch(), beforeCommit: ((URL) -> Void)? = nil
    ) throws -> [FolderReplacementOutcome] {
        var budget = OperationBudget()
        return try replace(
            directory: directory, matches: matches, options: options, excluding: excluding,
            cancellation: cancellation, batch: batch, budget: &budget, beforeCommit: beforeCommit)
    }

    /// All roots of a confirmed user operation share their timeout streak, deadline and Undo batch.
    static package func replaceSelected(
        fallbackDirectory: URL, matches: [FolderSearchMatch], options: SearchOptions, excluding: Set<URL> = [],
        cancellation: FolderSearchCancellation = .init(), budget initialBudget: OperationBudget = .init(),
        beforeCommit: ((URL) -> Void)? = nil
    ) -> [FolderReplacementOutcome] {
        let roots = Dictionary(grouping: matches, by: { $0.sourceRoot ?? fallbackDirectory })
        let batch = FolderReplacementBatch()
        var budget = initialBudget, results: [FolderReplacementOutcome] = []
        for directory in roots.keys.sorted(by: { $0.path < $1.path }) {
            let selected = roots[directory]!
            do {
                results += try replace(
                    directory: directory, matches: selected, options: options, excluding: excluding,
                    cancellation: cancellation, batch: batch, budget: &budget, beforeCommit: beforeCommit)
            } catch {
                results += Set(selected.map(\.url)).sorted(by: { $0.path < $1.path }).map {
                    problem(error, url: $0, backup: nil, report: nil)
                }
            }
        }
        return results
    }

    private static func problem(_ error: Error, url: URL, backup: URL?, report: URL?) -> FolderReplacementOutcome {
        if FileResidency.blocked(error) {
            return .init(
                url: url, status: .skipped,
                message: "Download the file in Finder, then search again before replacing.",
                backup: backup, recoveryReport: report)
        }
        let status: FolderReplacementOutcome.Status
        switch error {
        case Failure.cancelled, is CancellationError: status = .cancelled
        case Limit.fileTimeout: status = .timedOut
        case Limit.elapsed, Limit.repeatedTimeout: status = .stopped
        default: status = .failed
        }
        return .init(
            url: url, status: status, message: error.localizedDescription, backup: backup, recoveryReport: report)
    }

    private static func replace(
        directory: URL, matches: [FolderSearchMatch], options: SearchOptions, excluding: Set<URL>,
        cancellation: FolderSearchCancellation, batch: FolderReplacementBatch, budget: inout OperationBudget,
        beforeCommit: ((URL) -> Void)?
    ) throws -> [FolderReplacementOutcome] {
        try FileResidency.withoutDownloads {
            try replaceLocal(
                directory: directory, matches: matches, options: options, excluding: excluding,
                cancellation: cancellation, batch: batch, budget: &budget, beforeCommit: beforeCommit)
        }
    }
    private static func replaceLocal(
        directory: URL, matches: [FolderSearchMatch], options: SearchOptions, excluding: Set<URL>,
        cancellation: FolderSearchCancellation, batch: FolderReplacementBatch, budget: inout OperationBudget,
        beforeCommit: ((URL) -> Void)?
    ) throws -> [FolderReplacementOutcome] {
        do { _ = try budget.remaining(cancellation) } catch {
            return Set(matches.map(\.url)).sorted(by: { $0.path < $1.path }).map {
                problem(error, url: $0, backup: nil, report: nil)
            }
        }
        let opened: (fd: Int32, path: String)
        do { opened = try FolderSearch.openCanonicalDirectory(directory) } catch is FolderSearch
            .CanonicalDirectoryFailure
        { throw Failure.unsafe }
        let root = opened.fd, rootPath = opened.path, prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        defer { close(root) }
        let privateRoot = FolderReplacementBatch.canonicalPath(of: batch.directory.deletingLastPathComponent())
        let excluded = OpenFiles(excluding)
        let grouped = Dictionary(grouping: matches, by: { $0.url })
        var results: [FolderReplacementOutcome] = []
        for url in grouped.keys.sorted(by: { $0.path < $1.path }) {
            do { _ = try budget.remaining(cancellation) } catch {
                results.append(problem(error, url: url, backup: nil, report: nil))
                continue
            }
            if excluded.contains(url) {
                results.append(
                    .init(
                        url: url, status: .skipped,
                        message: "File is open in TextTank; use All Open Documents replacement and Save.", backup: nil))
                continue
            }
            guard let fingerprints = grouped[url].map({ Set($0.compactMap(\.sourceSHA256)) }), fingerprints.count == 1,
                let expected = fingerprints.first
            else {
                results.append(
                    .init(
                        url: url, status: .conflict,
                        message: "Search snapshot has no unique source fingerprint; search again.", backup: nil))
                continue
            }
            var backup: URL?, reportURL: URL?
            do {
                try budget.requireResident(url)
                let file = try SelectedFile(root: root, prefix: prefix, url: url, privateRoot: privateRoot)
                defer { file.closeDescriptors() }
                let filtered = try FilteredSource(grouped[url]!, info: file.info)
                let projection = try file.project(
                    url: url, expected: expected, options: options, cancellation: cancellation, budget: &budget)
                let original = projection.original, encoded = projection.encoded
                if encoded == original {
                    results.append(.init(url: url, status: .unchanged, message: "No byte changes.", backup: nil))
                    continue
                }
                results.append(
                    try publish(
                        url: url, rootPath: rootPath, file: file, original: original, expected: expected,
                        encoded: encoded,
                        message: "Replaced \(projection.count) match(es).", reviewed: false, batch: batch,
                        budget: budget, cancellation: cancellation, backup: &backup, reportURL: &reportURL,
                        beforeCommit: beforeCommit, verifyTarget: { try filtered?.verify() }))
            } catch let pending as FolderReplacementBatch.UnconfirmedPreparation {
                results.append(
                    .init(
                        url: url, status: .failed, message: pending.localizedDescription,
                        backup: pending.backup, recoveryReport: pending.manifest))
            } catch Failure.changed {
                results.append(
                    .init(
                        url: url, status: .conflict, message: Failure.changed.localizedDescription, backup: backup,
                        recoveryReport: reportURL))
            } catch {
                results.append(problem(error, url: url, backup: backup, report: reportURL))
            }
        }
        return results
    }
    // Never queue a second writer behind a reviewed write. It must recheck
    // live state after the first operation completes before another attempt.
    private static let commitLock = NSLock()
    private static func beginCommit() throws {
        guard commitLock.try() else {
            throw FolderSearchError.invalidRequest("Another file change is in progress. Review this file again.")
        }
    }

    /// Search replacements and explicitly reviewed automation outputs share the
    /// same staging, private backup, conflict checks, commit and durability path.
    private static func publish(
        url: URL, rootPath: String, file: SelectedFile, original: Data, expected: String, encoded: Data,
        message: String, reviewed: Bool, batch: FolderReplacementBatch,
        budget: OperationBudget, cancellation: FolderSearchCancellation,
        backup: inout URL?, reportURL: inout URL?, beforeCommit: ((URL) -> Void)?, verifyTarget: () throws -> Void
    ) throws -> FolderReplacementOutcome {
        let parent = file.parent, source = file.source, initial = file.info, name = file.parts.last!
        let stage = try StagingFile(for: url, parent: parent)
        let temp = stage.file
        try write(encoded, to: temp, path: url.path)
        // Copy permissions, ownership, ACLs, extended attributes and flags
        // from the still-open source descriptor, without copying its data.
        // COPYFILE_METADATA also copies the source's timestamps. The content is new, so
        // stamp the current time: build tools, backups and other editors detect changes
        // by modification time. The creation date and all other metadata are kept.
        guard fcopyfile(source, temp, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0, futimens(temp, nil) == 0,
            fsync(temp) == 0
        else {
            throw FileOperationFailure(
                errno, operation: "update file metadata or replacement beside", path: url.path)
        }
        var entry = FolderReplacementBatch.Entry(
            id: UUID(), root: rootPath, path: url.path, originalSHA256: expected,
            replacementSHA256: sha(encoded), originalMode: UInt16(initial.st_mode & 0o7777))
        var staged = stat()
        if reviewed {
            guard fstat(temp, &staged) == 0 else { throw Failure.unsafe }
            entry.replacementStamp = .init(staged)
        }
        _ = try budget.remaining(cancellation)
        backup = try batch.prepare(source: source, original: original, entry: entry)
        reportURL = batch.manifest
        var renameAttempted = false
        do {
            beforeCommit?(url)
            if reviewed { try verifyTarget() }
            _ = try budget.remaining(cancellation)
            try beginCommit()
            defer { commitLock.unlock() }
            try verifyCurrent(
                parent: parent, name: name, initial: initial, bytes: original,
                cancellation: cancellation, path: url.path, budget: budget)
            if !reviewed { try verifyTarget() }
            if reviewed {
                try stage.verify(bytes: encoded, cancellation: cancellation)
                guard let backup,
                    try PrivateFileStore.read(backup, maximumBytes: sideLimit) == original
                else {
                    throw FolderSearchError.invalidRequest(
                        "The private backup could not be verified. The file was kept.")
                }
                try verifyReviewPath(url, initial: initial)
            }
            _ = try budget.remaining(cancellation)
            renameAttempted = true
            guard renameat(stage.folder, StagingFile.name, parent, name) == 0 else {
                throw FileOperationFailure(
                    errno, operation: "update file metadata or replacement beside", path: url.path)
            }
        } catch {
            if !renameAttempted {
                try batch.mark(entry, .abandoned)
                backup = nil
                reportURL = nil
            }
            throw error
        }
        // Once renamed the file is changed even if directory durability fails.
        let durable = fsync(parent) == 0
        var journalConfirmed = true
        do {
            if let stamp = entry.replacementStamp {
                guard fstat(temp, &staged) == 0, stamp == FolderReplacementBatch.Stamp(staged) else {
                    throw Failure.changed
                }
                try batch.mark(entry, .replaced, published: FileSignature(staged))
            } else {
                try batch.mark(entry, .replaced)
            }
        } catch {
            journalConfirmed = false
        }
        return .init(
            url: url, status: .replaced,
            message: message
                + (durable && journalConfirmed
                    ? ""
                    : " Completion journal/directory synchronization failed; private recovery evidence retained."),
            backup: backup, recoveryReport: reportURL)
    }

    package struct PatchPreview: Sendable {
        package let bytes: Data
        package let changedFiles: Int, skippedOpenFiles: Int, textConversions: Int
        package let roots: [URL]
        private let sourcePaths: Set<String>
        private let sourceIdentities: [FileSignature]
        private let filteredSources: [FilteredSource]

        fileprivate init(
            bytes: Data, changedFiles: Int, skippedOpenFiles: Int, textConversions: Int,
            roots: [URL], sourcePaths: Set<String>, sourceIdentities: [FileSignature], filteredSources: [FilteredSource]
        ) {
            self.bytes = bytes
            self.changedFiles = changedFiles
            self.skippedOpenFiles = skippedOpenFiles
            self.textConversions = textConversions
            self.roots = roots
            self.sourcePaths = sourcePaths
            self.sourceIdentities = sourceIdentities
            self.filteredSources = filteredSources
        }
        package func checkDestination(_ url: URL, openFiles: [URL], cancellation: FolderSearchCancellation = .init())
            throws
        {
            let budget = OperationBudget()
            try FileResidency.withoutDownloads {
                _ = try budget.remaining(cancellation)
                let excluded = OpenFiles(Set(openFiles))
                try PrivateFileStore.validateLocalURL(url)
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                var info = stat()
                let exists = lstat(path, &info) == 0
                guard !sourcePaths.contains(path),
                    !excluded.contains(url),
                    !exists
                        || (info.st_nlink == 1
                            && !sourceIdentities.contains(where: {
                                $0.device == Int64(info.st_dev) && $0.inode == info.st_ino
                            }))
                else {
                    throw FolderSearchError.invalidRequest(
                        "Choose a patch destination outside the matched and open files.")
                }
                for source in filteredSources {
                    _ = try budget.remaining(cancellation)
                    guard !excluded.contains(source.url) else { throw Failure.changed }
                    try source.verify()
                }
                _ = try budget.remaining(cancellation)
            }
        }
    }

    /// Project the same completed search used by Replace, without staging source files or creating a backup batch.
    static package func preview(
        fallbackDirectory: URL, matches: [FolderSearchMatch], options: SearchOptions, excluding: Set<URL> = [],
        cancellation: FolderSearchCancellation = .init(), maximumBytes: Int = SizePolicy.standard.folderPatchOutput,
        budget initialBudget: OperationBudget = .init()
    ) async throws -> PatchPreview {
        let grouped = Dictionary(grouping: matches, by: { $0.sourceRoot ?? fallbackDirectory })
        let roots = grouped.keys.sorted { $0.path < $1.path }
        let (excluded, privateRoot, sourcePaths) = try FileResidency.withoutDownloads {
            (
                OpenFiles(excluding),
                FolderReplacementBatch.canonicalPath(of: AppStorage.url(.folderReplacements)),
                Set(matches.map { $0.url.standardizedFileURL.resolvingSymlinksInPath().path })
            )
        }
        var patch = Data(), identities: [FileSignature] = [], filteredSources: [FilteredSource] = []
        var changed = 0, skipped = 0, conversions = 0
        let limit = max(0, min(maximumBytes, SizePolicy.standard.folderPatchOutput))
        var budget = initialBudget
        for (index, directory) in roots.enumerated() {
            let opened = try FolderSearch.openCanonicalDirectory(directory)
            defer { close(opened.fd) }
            let prefix = opened.path.hasSuffix("/") ? opened.path : opened.path + "/"
            let byFile = Dictionary(grouping: grouped[directory]!, by: { $0.url })
            for url in byFile.keys.sorted(by: { $0.path < $1.path }) {
                guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
                _ = try budget.remaining(cancellation)
                let isOpen = try FileResidency.withoutDownloads {
                    excluded.contains(url)
                }
                if isOpen {
                    skipped += 1
                    continue
                }
                let rows = byFile[url]!
                guard let expected = rows.first?.sourceSHA256,
                    rows.allSatisfy({ $0.sourceSHA256 == expected })
                else { throw Failure.changed }
                // Restore the thread policy and close both descriptors before awaiting the diff.
                let (p, relative) = try FileResidency.withoutDownloads {
                    try budget.requireResident(url)
                    let file = try SelectedFile(root: opened.fd, prefix: prefix, url: url, privateRoot: privateRoot)
                    defer { file.closeDescriptors() }
                    if let source = try FilteredSource(rows, info: file.info) { filteredSources.append(source) }
                    let projection = try file.project(
                        url: url, expected: expected, options: options, cancellation: cancellation, budget: &budget)
                    identities.append(FileSignature(file.info))
                    return (projection, file.parts)
                }
                guard p.original != p.encoded else { continue }
                let utf8 = p.format.encoding == .utf8
                let oldBytes = utf8 ? p.original.count : p.oldText.utf8.count
                let newBytes = utf8 ? p.encoded.count : p.newText.utf8.count
                guard max(oldBytes, newBytes) <= SizePolicy.standard.reviewText else {
                    throw FolderSearchError.invalidRequest(
                        "Patch preview supports up to \(SizePolicy.describe(SizePolicy.standard.reviewText)) of UTF-8 text per file on each side. Select a smaller file or shorten the replacement."
                    )
                }
                let a = try TextSnapshot(
                    bytes: utf8 ? p.original : Data(p.oldText.utf8), source: .file(UUID()), label: url.lastPathComponent
                )
                let b = try TextSnapshot(
                    bytes: utf8 ? p.encoded : Data(p.newText.utf8), source: .file(UUID()), label: url.lastPathComponent)
                var policy = ReviewDiffPolicy.default
                policy.seconds = min(policy.seconds, try budget.remaining(cancellation))
                let delta = await ReviewDiffEngine.compare(a, b, policy: policy)
                guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
                let parts = roots.count == 1 ? relative : ["folder-\(index + 1)"] + relative
                _ = try budget.remaining(cancellation)
                switch delta.completeness {
                case .complete: break
                case .cancelled: throw CancellationError()
                case .budgetStopped(.time): throw Limit.comparisonTime
                case .budgetStopped(let reason): throw Limit.comparison(reason)
                }
                policy.seconds = min(
                    CompareTimeAllowance.standard.patchPolicy.seconds, try budget.remaining(cancellation))
                let bytes: Data
                do {
                    bytes = try await UnifiedPatch.write(
                        original: a, modified: b, changes: delta,
                        policy: policy, relativeComponents: parts,
                        maximumPatchBytes: limit - patch.count)
                } catch let failure as MergeFailure {
                    _ = try budget.remaining(cancellation)
                    if failure.budget == .time { throw Limit.comparisonTime }
                    if failure.budget == .output { throw Limit.patchOutput(limit) }
                    throw failure
                }
                let note =
                    utf8
                    ? Data() : Data("# TextTank UTF-8 text preview of \(p.format.encoding.displayName) source\n".utf8)
                guard note.count + bytes.count <= limit - patch.count else { throw Limit.patchOutput(limit) }
                patch.append(note)
                patch.append(bytes)
                if !utf8 { conversions += 1 }
                changed += 1
            }
        }
        guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
        _ = try budget.remaining(cancellation)
        try FileResidency.withoutDownloads {
            for source in filteredSources {
                _ = try budget.remaining(cancellation)
                try source.verify()
            }
        }
        _ = try budget.remaining(cancellation)
        return PatchPreview(
            bytes: patch, changedFiles: changed, skippedOpenFiles: skipped, textConversions: conversions,
            roots: roots, sourcePaths: sourcePaths, sourceIdentities: identities, filteredSources: filteredSources)
    }
    package enum UndoStatus: String, Sendable {
        case restored, alreadyOriginal, skipped, changed, failed, cancelled
    }
    package struct UndoOutcome: Sendable {
        package let url: URL
        package let status: UndoStatus
        package let message: String
    }
    static package func undo(
        manifest: URL, reviewed: FolderReplacementBatch.Snapshot? = nil, excluding openFiles: Set<URL> = [],
        cancellation: FolderSearchCancellation = FolderSearchCancellation(),
        freshOpenFiles: (@Sendable () -> Set<URL>)? = nil, beforeCommit: ((URL) -> Void)? = nil
    ) throws -> [UndoOutcome] {
        try FileResidency.withoutDownloads {
            try undoLocal(
                manifest: manifest, reviewed: reviewed, excluding: openFiles, cancellation: cancellation,
                freshOpenFiles: freshOpenFiles, beforeCommit: beforeCommit)
        }
    }
    private static func undoLocal(
        manifest: URL, reviewed: FolderReplacementBatch.Snapshot?, excluding openFiles: Set<URL>,
        cancellation: FolderSearchCancellation, freshOpenFiles: (@Sendable () -> Set<URL>)?,
        beforeCommit: ((URL) -> Void)?
    ) throws -> [UndoOutcome] {
        let batch = try FolderReplacementBatch(reopening: manifest)
        let snapshot = try batch.snapshotForUndo(reviewed: reviewed)
        let excluded = OpenFiles(openFiles)
        return snapshot.entries.map { entry, state in
            let url = URL(fileURLWithPath: entry.path)
            if state == .restored {
                return .init(url: url, status: .alreadyOriginal, message: "Already processed by Undo.")
            }
            if cancellation.isCancelled {
                return .init(url: url, status: .cancelled, message: "Cancelled before restoring this file.")
            }
            if excluded.contains(url) {
                return .init(url: url, status: .skipped, message: "File is open in TextTank.")
            }
            do {
                if entry.replacementStamp != nil { try requireReviewPath(url) }
                try FileResidency.requireLocal(url)
                return try restore(
                    entry: entry, batch: batch, cancellation: cancellation, freshOpenFiles: freshOpenFiles,
                    beforeCommit: beforeCommit)
            } catch  where FileResidency.blocked(error) {
                return .init(
                    url: url, status: .skipped,
                    message: entry.isAutomation
                        ? "Download the file in Finder, then review the backup again."
                        : "Download the file in Finder, then review Undo again.")
            } catch Failure.changed {
                return .init(
                    url: url, status: .changed,
                    message: "File changed since replacement. Kept current file and recovery copy.")
            } catch Failure.cancelled {
                return .init(url: url, status: .cancelled, message: "Cancelled before restoring this file.")
            } catch { return .init(url: url, status: .failed, message: error.localizedDescription) }
        }
    }

    private static func restore(
        entry: FolderReplacementBatch.Entry, batch: FolderReplacementBatch,
        cancellation: FolderSearchCancellation, freshOpenFiles: (@Sendable () -> Set<URL>)?,
        beforeCommit: ((URL) -> Void)?
    ) throws -> UndoOutcome {
        let url = URL(fileURLWithPath: entry.path)
        let root = try FolderSearch.openCanonicalDirectory(URL(fileURLWithPath: entry.root))
        defer { close(root.fd) }
        guard root.path.utf8.elementsEqual(entry.root.utf8), entry.originalMode <= 0o7777,
            let parts = FolderSearch.relativeComponents(
                of: entry.path, under: root.path == "/" ? "/" : root.path + "/"),
            let leaf = parts.last, !FolderSearch.isRecoveryArtifact(leaf),
            !FolderReplacementBatch.contains(
                entry.path, in: FolderReplacementBatch.canonicalPath(of: AppStorage.url(.folderReplacements)))
        else { throw Failure.unsafe }
        let parent = try openParent(root: root.fd, parts: parts)
        defer { close(parent) }
        let current = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard current >= 0 else { throw FileOperationFailure(errno, operation: "open file for Undo", path: url.path) }
        defer { close(current) }
        var initial = stat()
        guard fstat(current, &initial) == 0 else {
            if errno == EDEADLK { throw FileResidency.Failure.onlineOnly }
            throw Failure.unsafe
        }
        guard initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1,
            initial.st_uid == getuid(), initial.st_mode & 0o222 != 0,
            initial.st_size >= 0, initial.st_size <= SizePolicy.standard.folderReplacementOutput
        else { throw Failure.unsafe }
        guard initial.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
        let currentBytes = try read(current, size: Int(initial.st_size), cancellation: cancellation, path: url.path)
        let currentDigest = sha(currentBytes)
        guard currentDigest == entry.replacementSHA256 || currentDigest == entry.originalSHA256 else {
            throw Failure.changed
        }
        if currentDigest == entry.originalSHA256 {
            // Includes a crash before forward rename, or after restoring but before the journal mark.
            try verifyCurrent(
                parent: parent, name: leaf, initial: initial, bytes: currentBytes, cancellation: cancellation,
                path: url.path)
            guard fsync(parent) == 0 else {
                throw FileOperationFailure(errno, operation: "confirm original file directory", path: url.path)
            }
            try batch.mark(entry, .restored)
            return .init(url: url, status: .alreadyOriginal, message: "File already contains its original bytes.")
        }
        if let stamp = entry.replacementStamp {
            let signature = FileSignature(initial)
            guard stamp == FolderReplacementBatch.Stamp(initial),
                entry.publishedChange == nil
                    || entry.publishedChange == [signature.changedSeconds, signature.changedNanoseconds]
            else { throw Failure.changed }
        }
        let backup = batch.directory.appendingPathComponent(entry.backupName)
        let saved = try PrivateFileStore.openRegularFile(backup, maximumBytes: SizePolicy.standard.folderInput)
        defer { close(saved.descriptor) }
        guard saved.info.st_nlink == 1, saved.info.st_uid == getuid(), saved.info.st_mode & 0o077 == 0 else {
            throw Failure.unsafe
        }
        let bytes = try read(
            saved.descriptor, size: Int(saved.info.st_size), cancellation: cancellation, path: backup.path)
        guard sha(bytes) == entry.originalSHA256 else {
            throw FolderSearchError.invalidRequest(
                "Private original failed its content check. The current file was kept.")
        }
        let stage = try StagingFile(for: url, parent: parent)
        try write(bytes, to: stage.file, path: url.path)
        // A crash after rename may leave only the prepared record. The ctime
        // after publishing is then unknown. Never replay old attributes over
        // newer ones when restoring reviewed text. Search Undo retains its
        // existing promise to restore the saved mode and extended attributes.
        let copied: Bool
        if entry.isAutomation {
            copied = fcopyfile(current, stage.file, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
        } else {
            copied =
                fcopyfile(current, stage.file, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_ACL)) == 0
                && fcopyfile(saved.descriptor, stage.file, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0
                && fchmod(stage.file, mode_t(entry.originalMode)) == 0
        }
        guard copied, futimens(stage.file, nil) == 0, fsync(stage.file) == 0
        else {
            throw FileOperationFailure(errno, operation: "prepare original file for Undo", path: url.path)
        }
        beforeCommit?(url)
        if cancellation.isCancelled { throw Failure.cancelled }
        // Restoring archived extended attributes can undo a later Finder tag change even when
        // every content byte still matches. Compare the actual staged copy before publication.
        let staged = stage.directory.appendingPathComponent(StagingFile.name, isDirectory: false)
        let liveTags = try finderMetadata(url), originalTags = try finderMetadata(staged)
        guard liveTags.labelNumber == originalTags.labelNumber,
            liveTags.names.elementsEqual(originalTags.names, by: { $0.utf8.elementsEqual($1.utf8) })
        else { throw Failure.changed }
        if let freshOpenFiles, OpenFiles(freshOpenFiles()).contains(url) {
            return .init(url: url, status: .skipped, message: "File is open in TextTank.")
        }
        try beginCommit()
        defer { commitLock.unlock() }
        try verifyCurrent(
            parent: parent, name: leaf, initial: initial, bytes: currentBytes, cancellation: cancellation,
            path: url.path)
        if entry.isAutomation {
            try stage.verify(bytes: bytes, cancellation: cancellation)
            try verifyReviewPath(url, initial: initial)
        }
        if cancellation.isCancelled { throw Failure.cancelled }
        guard renameat(stage.folder, StagingFile.name, parent, leaf) == 0 else {
            throw FileOperationFailure(errno, operation: "restore original file", path: url.path)
        }
        let durable = fsync(parent) == 0
        do {
            // An unconfirmed rename keeps its previous recovery entry available for a safe retry.
            if durable { try batch.mark(entry, .restored) }
        } catch {
            return .init(
                url: url, status: .restored,
                message: "Original restored. The private manifest update could not be confirmed.")
        }
        if entry.isAutomation && durable {
            return .init(
                url: url, status: .restored, message: "Original bytes restored. Current file attributes retained.")
        }
        return .init(
            url: url, status: .restored,
            message: durable
                ? "Original bytes, mode and extended attributes restored."
                : "Original restored. Directory synchronization could not be confirmed.")
    }
    private static func finderMetadata(_ file: URL) throws -> (names: [String], labelNumber: Int?) {
        var fresh = URL(fileURLWithPath: file.path, isDirectory: false)
        fresh.removeAllCachedResourceValues()
        return try (FinderTags.namesOnDisk(file), fresh.resourceValues(forKeys: [.labelNumberKey]).labelNumber)
    }
    private final class StagingFile {
        static let name = "replacement"
        let directory: URL
        let folder: Int32
        let file: Int32
        init(for url: URL, parent: Int32) throws {
            guard faccessat(parent, ".", W_OK, 0) == 0 else {
                throw FileOperationFailure(errno, operation: "create replacement in", path: url.path)
            }
            directory = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask,
                appropriateFor: url, create: true)
            do {
                folder = try PrivateFileStore.directoryDescriptor(for: directory.appendingPathComponent(Self.name))
            } catch {
                _ = rmdir(directory.path)
                throw error
            }
            file = openat(folder, Self.name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file < 0 {
                let failure = FileOperationFailure(errno, operation: "create replacement for", path: url.path)
                close(folder)
                _ = rmdir(directory.path)
                throw failure
            }
        }
        func verify(bytes: Data, cancellation: FolderSearchCancellation) throws {
            var info = stat()
            guard fstat(file, &info) == 0, info.st_size == bytes.count else { throw Failure.changed }
            try verifyCurrent(
                parent: folder, name: Self.name, initial: info, bytes: bytes,
                cancellation: cancellation, path: directory.appendingPathComponent(Self.name).path)
        }
        deinit {
            close(file)
            _ = unlinkat(folder, Self.name, 0)
            close(folder)
            _ = rmdir(directory.path)
        }
    }
    private static func openParent(root: Int32, parts: [String]) throws -> Int32 {
        var parent = dup(root)
        guard parent >= 0 else { throw Failure.unsafe }
        for part in parts.dropLast() {
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else {
                let code = errno
                close(parent)
                if code == EDEADLK { throw FileResidency.Failure.onlineOnly }
                throw Failure.unsafe
            }
            close(parent)
            parent = next
        }
        return parent
    }
    private static func verifyCurrent(
        parent: Int32, name: String, initial: stat, bytes: Data,
        cancellation: FolderSearchCancellation, path: String, budget: OperationBudget? = nil
    ) throws {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        if let budget { try budget.requireResident(url) } else { try FileResidency.requireLocal(url) }
        let current = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard current >= 0 else {
            if errno == EDEADLK { throw FileResidency.Failure.onlineOnly }
            throw Failure.changed
        }
        defer { close(current) }
        var latest = stat()
        guard fstat(current, &latest) == 0 else {
            if errno == EDEADLK { throw FileResidency.Failure.onlineOnly }
            throw Failure.changed
        }
        guard latest.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
        guard latest.st_mode & S_IFMT == S_IFREG,
            latest.st_ino == initial.st_ino, latest.st_dev == initial.st_dev,
            latest.st_size == initial.st_size, latest.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
            latest.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec, latest.st_nlink == 1,
            latest.st_mode == initial.st_mode, latest.st_uid == initial.st_uid,
            latest.st_gid == initial.st_gid, latest.st_flags == initial.st_flags,
            latest.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
            latest.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec,
            try read(current, size: Int(latest.st_size), cancellation: cancellation, path: path, budget: budget)
                == bytes
        else { throw Failure.changed }
    }
    private static func sha(_ data: Data) -> String { FolderSearch.sha256Hex(data) }
    static func read(
        _ fd: Int32, size: Int, cancellation: FolderSearchCancellation, path: String, budget: OperationBudget? = nil
    ) throws
        -> Data
    {
        var output = Data(), bytes = [UInt8](repeating: 0, count: 65536)
        while output.count < size {
            _ = try budget?.remaining(cancellation)
            if cancellation.isCancelled { throw Failure.cancelled }
            let count = Darwin.read(fd, &bytes, min(bytes.count, size - output.count))
            if count < 0 && errno == EINTR { continue }
            if count < 0 { throw FileOperationFailure(errno, operation: "read", path: path) }
            guard count > 0 else { throw Failure.changed }
            output.append(contentsOf: bytes.prefix(count))
        }
        return output
    }
    static func write(_ data: Data, to fd: Int32, path: String) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else {
                    throw FileOperationFailure(count < 0 ? errno : EIO, operation: "write", path: path)
                }
                offset += count
            }
        }
    }
}

extension FolderReplacement {
    package static let reviewFileLimit = 32
    private static let sideLimit = 1_048_576
    private static let retainedLimit = 32 * 1_048_576

    /// Only this file can mint a writable plan. Apply never looks up the rule
    /// again, re-runs it, or derives bytes from a displayed string or patch.
    fileprivate struct ReviewedBytes: Sendable {
        let signature: FileSignature
        let stamp: FolderReplacementBatch.Stamp
        let original: Data
        let encoded: Data
    }

    package struct ReviewedFile: Sendable {
        package let url: URL
        package let before: String, after: String, patch: String, message: String
        fileprivate let bytes: ReviewedBytes?
        package var canApply: Bool { bytes != nil }

        fileprivate static func skipped(_ url: URL, _ reason: String) -> Self {
            .init(url: url, before: "", after: "", patch: "", message: reason, bytes: nil)
        }
    }

    package static func eligible(_ rule: AutomationDefinition) -> Bool {
        guard !rule.steps.isEmpty, !rule.steps.contains(where: { $0.kind == .sortLinesLocalized }) else { return false }
        do {
            try rule.requireSuppliedText()
            // Filtering the menu must not compile patterns. transform validates on the worker.
            return true
        } catch { return false }
    }

    private enum ReviewFailure: LocalizedError {
        case duplicate, open, size, total, encoding, stale, incomplete
        var errorDescription: String? {
            switch self {
            case .duplicate: return "Duplicate file. Choose this file only once."
            case .open: return "File is open in TextTank. Close it and review again."
            case .size: return "The file and result must each fit in 1 MiB on disk and as UTF-8."
            case .total: return "Review reached 32 MiB. Choose fewer files."
            case .encoding:
                return
                    "Check for null characters or a changed byte-order mark. Use UTF-8 or UTF-16 with a byte-order mark."
            case .stale: return "File changed. Review it again."
            case .incomplete: return "The complete change could not be shown. Try a smaller file or change."
            }
        }
    }

    private static func requireReviewPath(_ url: URL) throws {
        try WorkspaceStore.validateLocalURL(url)
        let path = FileResidency.noFollowPath(url.path)
        guard !url.hasDirectoryPath, FileResidency.onLocalMount(path),
            !path.unicodeScalars.contains(where: { $0.properties.isBidiControl }),
            path.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
        else { throw Failure.unsafe }
        let store = FolderReplacementBatch.canonicalPath(of: AppStorage.supportDirectory)
        guard !FolderReplacementBatch.contains(path, in: store) else { throw Failure.unsafe }
        let descriptor = open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == EDEADLK { throw FileResidency.Failure.onlineOnly }
            throw Failure.unsafe
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
        else { throw Failure.unsafe }
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FileResidency.Failure.onlineOnly }
    }

    /// A held parent descriptor can still point into a directory that has
    /// since moved. Recheck the absolute path as well as the relative leaf.
    private static func verifyReviewPath(_ url: URL, initial: stat) throws {
        let fd = open(FileResidency.noFollowPath(url.path), O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_uid == getuid(),
            FileSignature(info) == FileSignature(initial),
            FolderReplacementBatch.Stamp(info) == FolderReplacementBatch.Stamp(initial)
        else { throw Failure.changed }
    }

    private static func withReviewSource<T>(_ selected: URL, _ work: (URL, String, SelectedFile) throws -> T) throws
        -> T
    {
        try FileResidency.withoutDownloads {
            try requireReviewPath(selected)
            let url = URL(fileURLWithPath: FileResidency.noFollowPath(selected.path), isDirectory: false)
            try FileResidency.requireLocal(url)
            let parent = try FolderSearch.openCanonicalDirectory(url.deletingLastPathComponent())
            defer { close(parent.fd) }
            let prefix = parent.path == "/" ? "/" : parent.path + "/"
            let file = try SelectedFile(
                root: parent.fd, prefix: prefix, url: url,
                privateRoot: FolderReplacementBatch.canonicalPath(of: AppStorage.supportDirectory))
            defer { file.closeDescriptors() }
            try verifyReviewPath(url, initial: file.info)
            return try work(url, parent.path, file)
        }
    }

    private static func duplicatePaths(_ urls: [URL]) -> Set<String> {
        var seen = Set<String>(), duplicates = Set<String>()
        for url in urls {
            let key = FileResidency.noFollowPath(url.path).lowercased()
            if !seen.insert(key).inserted { duplicates.insert(key) }
        }
        return duplicates
    }

    package static func reviewFiles(
        _ urls: [URL], rule: AutomationDefinition, excluding: Set<URL>, cancellation: FolderSearchCancellation
    ) async -> [ReviewedFile] {
        guard urls.count <= reviewFileLimit else {
            return urls.map { .skipped($0, "Choose up to \(reviewFileLimit) files.") }
        }
        guard eligible(rule) else { return urls.map { .skipped($0, "Choose an eligible editor automation.") } }
        let budget = OperationBudget()
        let duplicates = duplicatePaths(urls)
        let excluded: OpenFiles
        do { excluded = try FileResidency.withoutDownloads { OpenFiles(excluding) } } catch {
            return urls.map { .skipped($0, error.localizedDescription) }
        }
        var remaining = retainedLimit
        var results: [ReviewedFile] = []
        for url in urls {
            do {
                _ = try budget.remaining(cancellation)
                guard !duplicates.contains(FileResidency.noFollowPath(url.path).lowercased()) else {
                    throw ReviewFailure.duplicate
                }
                let (original, signature, stamp) = try withReviewSource(url) { path, _, file in
                    guard !excluded.contains(path) else { throw ReviewFailure.open }
                    guard file.info.st_size >= 0, file.info.st_size <= sideLimit else { throw ReviewFailure.size }
                    let data = try read(
                        file.source, size: Int(file.info.st_size), cancellation: cancellation,
                        path: path.path, budget: budget)
                    try verifyReviewPath(path, initial: file.info)
                    return (data, FileSignature(file.info), FolderReplacementBatch.Stamp(file.info))
                }
                guard original.count <= remaining else { throw ReviewFailure.total }
                let decoded = try FileCodec.decode(original)
                guard decoded.text.utf8.count <= sideLimit else { throw ReviewFailure.size }
                guard !decoded.text.utf8.contains(0),
                    try FileCodec.encode(decoded.text, format: decoded.format) == original
                else { throw ReviewFailure.encoding }
                let available = try budget.remaining(cancellation)
                let control = AutomationRunControl(deadline: ProcessInfo.processInfo.systemUptime + min(available, 3))
                control.onProgress = { [weak control] _, _ in
                    if cancellation.isCancelled { control?.cancel() }
                }
                let after = try await withTaskCancellationHandler {
                    try rule.transform(decoded.text, control: control, maximumBytes: sideLimit)
                } onCancel: {
                    control.cancel()
                }
                _ = try budget.remaining(cancellation)
                guard after.utf8.count <= sideLimit else { throw ReviewFailure.size }
                let encoded = try FileCodec.encode(after, format: decoded.format)
                guard encoded.count <= sideLimit else { throw ReviewFailure.size }
                guard encoded != original else {
                    results.append(.skipped(url, "Unchanged. No byte changes."))
                    continue
                }
                let reopened = try FileCodec.decode(encoded)
                guard !after.utf8.contains(0), reopened.format == decoded.format,
                    reopened.text.utf8.elementsEqual(after.utf8)
                else { throw ReviewFailure.encoding }
                let payload = original.count + encoded.count + decoded.text.utf8.count + after.utf8.count
                guard payload < remaining else { throw ReviewFailure.total }
                let patch = try await reviewPatch(
                    url: url, before: decoded.text, after: after,
                    remaining: remaining - payload, cancellation: cancellation, budget: budget)
                remaining -= payload + patch.utf8.count
                let format = FileFormat.Target(code: "", format: decoded.format)
                let plan = ReviewedBytes(signature: signature, stamp: stamp, original: original, encoded: encoded)
                results.append(
                    .init(
                        url: url, before: decoded.text, after: after, patch: patch,
                        message: "\(format.title) · \(original.count) → \(encoded.count) bytes", bytes: plan))
            } catch Failure.unsafe {
                results.append(
                    .skipped(
                        url,
                        "Choose a writable local file outside private storage, without links or control characters in its path."
                    ))
            } catch Failure.changed {
                results.append(.skipped(url, ReviewFailure.stale.localizedDescription))
            } catch {
                results.append(.skipped(url, error.localizedDescription))
            }
            if cancellation.isCancelled || Task.isCancelled { return urls.map { .skipped($0, "Review cancelled.") } }
        }
        return results
    }

    private static func reviewPatch(
        url: URL, before: String, after: String, remaining: Int, cancellation: FolderSearchCancellation,
        budget: OperationBudget
    ) async throws -> String {
        let a = try TextSnapshot(bytes: Data(before.utf8), source: .file(UUID()), label: url.lastPathComponent)
        let b = try TextSnapshot(bytes: Data(after.utf8), source: .file(UUID()), label: url.lastPathComponent)
        let token = ReviewCancellation()
        let hooks = ReviewDiffHooks(checkpoint: { _, _ in if cancellation.isCancelled { token.cancel() } })
        var policy = ReviewDiffPolicy.default
        policy.seconds = min(policy.seconds, try budget.remaining(cancellation))
        let delta = await ReviewDiffEngine.compare(a, b, policy: policy, token: token, hooks: hooks)
        _ = try budget.remaining(cancellation)
        switch delta.completeness {
        case .complete: break
        case .cancelled: throw Failure.cancelled
        case .budgetStopped(let reason): throw Limit.comparison(reason)
        }
        policy.seconds = min(CompareTimeAllowance.standard.patchPolicy.seconds, try budget.remaining(cancellation))
        let data: Data
        do {
            data = try await UnifiedPatch.write(
                original: a, modified: b, changes: delta, policy: policy, token: token, hooks: hooks,
                maximumPatchBytes: min(remaining, 4 * sideLimit))
        } catch let failure as MergeFailure {
            if failure.budget == .output && remaining < 4 * sideLimit { throw ReviewFailure.total }
            throw ReviewFailure.incomplete
        }
        _ = try budget.remaining(cancellation)
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { throw ReviewFailure.incomplete }
        return text
    }

    /// Run on a worker. Fetch live tabs once before preparing a backup and
    /// again at the final commit boundary. Each file gets a separate journal.
    package static func applyReviewed(
        _ files: [ReviewedFile], cancellation: FolderSearchCancellation, openFiles: @Sendable () -> Set<URL>
    ) -> [FolderReplacementOutcome] {
        let budget = OperationBudget()
        let duplicates = duplicatePaths(files.map(\.url))
        return files.map { row in
            let url = row.url
            var backup: URL?, report: URL?
            do {
                _ = try budget.remaining(cancellation)
                guard files.count <= reviewFileLimit, let bytes = row.bytes else {
                    return .init(url: url, status: .skipped, message: "No eligible review.", backup: nil)
                }
                guard !duplicates.contains(FileResidency.noFollowPath(url.path).lowercased()) else {
                    throw ReviewFailure.duplicate
                }
                return try withReviewSource(url) { path, root, file in
                    guard !OpenFiles(openFiles()).contains(path) else { throw ReviewFailure.open }
                    guard FileSignature(file.info) == bytes.signature,
                        FolderReplacementBatch.Stamp(file.info) == bytes.stamp,
                        try read(
                            file.source, size: bytes.original.count, cancellation: cancellation, path: path.path,
                            budget: budget) == bytes.original
                    else { throw Failure.changed }
                    return try publish(
                        url: path, rootPath: root, file: file, original: bytes.original, expected: sha(bytes.original),
                        encoded: bytes.encoded, message: "Replaced the file with the reviewed changes.", reviewed: true,
                        batch: FolderReplacementBatch(), budget: budget, cancellation: cancellation,
                        backup: &backup, reportURL: &report, beforeCommit: nil,
                        verifyTarget: {
                            guard !OpenFiles(openFiles()).contains(path) else { throw ReviewFailure.open }
                        })
                }
            } catch let pending as FolderReplacementBatch.UnconfirmedPreparation {
                return .init(
                    url: url, status: .failed, message: pending.localizedDescription,
                    backup: pending.backup, recoveryReport: pending.manifest)
            } catch Failure.changed {
                return .init(
                    url: url, status: .conflict, message: ReviewFailure.stale.localizedDescription,
                    backup: backup, recoveryReport: report)
            } catch Failure.unsafe {
                return .init(
                    url: url, status: .skipped, message: "File is no longer available for writing. Review it again.",
                    backup: backup, recoveryReport: report)
            } catch  where FileResidency.blocked(error) {
                return .init(
                    url: url, status: .skipped,
                    message: "Download the file in Finder, then review the file again.", backup: backup,
                    recoveryReport: report)
            } catch let error as ReviewFailure {
                return .init(
                    url: url, status: .skipped, message: error.localizedDescription,
                    backup: backup, recoveryReport: report)
            } catch {
                return problem(error, url: url, backup: backup, report: report)
            }
        }
    }
}
