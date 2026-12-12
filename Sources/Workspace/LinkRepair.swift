// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-43, DS-70–74, DS-90, DS-97, DS-107. A proposal is authorized for
/// one source in one workspace. No write or save is part of this operation.
@MainActor struct LinkRepair {
    let old: URL
    let file: URL
    private let document: TextDocument
    private let version: ReferenceSearch.Version
    private let renamed: MovedLinks.Target

    private nonisolated static func path(_ url: URL) -> String { FileResidency.noFollowPath(url.path) }

    /// For menu validation use the in-memory history only.
    init?(_ document: TextDocument) {
        guard document.canChangeLocation, let old = MovedLinks.previousURL(for: document),
            let file = document.diskURL, let identity = document.diskReadIdentity,
            let digest = document.originalDiskFingerprint,
            identity.size <= SizePolicy.standard.functionNavigation,
            document.editor.byteLength <= SizePolicy.standard.functionNavigation,
            PreviewKind.kind(languageID: "", fileExtension: file.pathExtension) == .markdown,
            Self.path(old.deletingLastPathComponent()).utf8.elementsEqual(
                Self.path(file.deletingLastPathComponent()).utf8)
        else { return nil }
        self.document = document
        self.old = old
        self.file = file
        version = ReferenceSearch.Version(document)
        renamed = MovedLinks.Target(url: file, identity: identity, digest: digest)
    }

    private func current() -> Bool {
        guard !Task.isCancelled, document.canChangeLocation, ReferenceSearch.Version(document) == version,
            let previous = MovedLinks.previousURL(for: document),
            Self.path(previous).utf8.elementsEqual(Self.path(old).utf8),
            (try? renamed.existing()) === document
        else { return false }
        return !NSDocumentController.shared.documents.contains { other in
            guard let doc = other as? TextDocument, let url = doc.diskURL else { return false }
            return Self.path(url).utf8.elementsEqual(Self.path(old).utf8)
        }
    }

    private nonisolated static func matches(_ target: MovedLinks.Target) throws -> Bool {
        let now = try MovedLinks.Target.signature(target.url)
        guard SourceRangeLink.matchesSavedFile(now, target.identity) else { return false }
        // AppKit may advance ctime on presentation. Verify the actual saved bytes.
        let sample = try WorkspaceStore.readChunks(
            of: target.url, maximumBytes: SizePolicy.standard.functionNavigation,
            matching: now, isCancelled: { false }
        ) { _ in }
        return sample.digest == target.digest
    }

    /// The earlier name must be absent, including a dangling symlink or the
    /// case-only alternate spelling of a file on a case-insensitive volume.
    private nonisolated static func proof(
        _ target: MovedLinks.Target, old: URL, source: ReferenceSearch.Hit? = nil
    ) -> Bool {
        FileProbePool.shared.value(for: target.url, within: 0.08) { file in
            try FileResidency.withoutDownloads {
                if let source {
                    try source.root.validateTarget()
                    guard try matches(source.source), try FileWriteRestriction.inspect(source.file) == nil else {
                        return false
                    }
                }
                guard try matches(target) else { return false }
                let directory = open(
                    path(file.deletingLastPathComponent()), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard directory >= 0 else { return false }
                defer { close(directory) }
                var info = stat()
                guard fstatat(directory, file.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                    SourceRangeLink.matchesSavedFile(FileSignature(info), target.identity),
                    fstatat(directory, old.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0
                else { return false }
                return errno == ENOENT
            }
        } == true
    }

    func valid() -> Bool { current() && Self.proof(renamed, old: old) }

    /// Reconstruct every affected destination from the exact current bytes.
    /// A stale subset of a file cannot authorize editing even a matching path.
    private nonisolated static func edits(
        _ plan: RepairPlan, old: URL, file: URL, snapshot: TextSnapshot, progress: Progress
    ) throws -> [ReviewEdit] {
        let hit = plan.hit
        guard let identity = snapshot.document, snapshot.format == hit.format,
            WorkspaceStore.fingerprint(snapshot.bytes) == hit.digest
        else { throw ReviewRejection.bytesChanged }
        let index = try MarkdownLinkIndex.scan(snapshot.bytes, progress: progress)
        guard !index.incomplete else { throw ReviewRejection.incomplete }
        let rows = index.uses.compactMap { link -> ReferenceSearch.Hit? in
            guard let resolved = ReferenceSearch.resolve(link.address, from: hit.file, root: hit.root.url),
                path(resolved.file).utf8.elementsEqual(path(old).utf8)
            else { return nil }
            return .init(
                root: hit.root, source: hit.source, relative: hit.relative, line: hit.line,
                link: link, live: hit.live, format: hit.format, digest: hit.digest)
        }
        try Task.checkCancellation()
        guard let checked = RepairPlan.make(rows, from: old, to: file), !checked.edits.isEmpty,
            checked.edits.count == plan.edits.count,
            zip(checked.edits, plan.edits).allSatisfy({
                $0.range == $1.range && $0.before.utf8.elementsEqual($1.before.utf8)
                    && $0.after.utf8.elementsEqual($1.after.utf8)
            })
        else { throw ReviewRejection.incomplete }
        let edits = checked.edits.map {
            ReviewEdit(
                range: .init(snapshot: snapshot.id, lower: $0.range.lowerBound, upper: $0.range.upperBound),
                expected: Data($0.before.utf8), replacement: Data($0.after.utf8))
        }
        let proposal = EditProposal(target: identity, snapshot: snapshot.id, edits: edits)
        let valid = try ReviewPreflight.validate(proposal, current: snapshot.bytes, target: identity).get()
        guard valid.count == edits.count else { throw ReviewRejection.incomplete }
        var projected = Data(), start = 0
        for edit in valid {
            projected.append(snapshot.bytes[start..<edit.range.lower])
            projected.append(edit.replacement)
            start = edit.range.upper
        }
        projected.append(snapshot.bytes[start...])
        guard let text = ReviewUTF8.text(projected) else { throw ReviewRejection.invalidText }
        _ = try FileCodec.encode(text, format: hit.format)
        return valid
    }

    func apply(_ plan: RepairPlan, validate: @MainActor () -> Bool = { true }) async throws {
        let hit = plan.hit, host = WorkspaceWindowController.current
        let target = renamed, old = self.old, file = self.file
        let base = Self.path(hit.root.url) + "/"
        func ready() -> Bool {
            current() && validate() && host.acceptsDocumentCreation && !host.tabCommands.isBusy
                && !host.tabCommands.isTerminating && !host.tabCommands.isReopening
                && !CompareCommandScope.blocksWorkspace
        }
        try Task.checkCancellation()
        guard ready(), !plan.edits.isEmpty, Self.path(file).utf8.starts(with: base.utf8),
            Self.path(hit.file).utf8.starts(with: base.utf8),
            hit.source.identity.device != renamed.identity.device || hit.source.identity.inode != renamed.identity.inode
        else { throw FormFailure.documentChanged }
        let safe = await Task.detached(priority: .userInitiated) {
            Self.proof(target, old: old, source: hit)
        }.value
        try Task.checkCancellation()
        guard safe, ready() else { throw FormFailure.documentChanged }
        let source = try await ReferenceSearch.materialize(hit, validate: ready)
        // Registration adds the tab while the review sheet keeps its original tab active.
        if !host.hasAttachedSheet { source.showWindows() }
        guard source.canChangeLocation, !source.editor.readOnly else { throw ReviewRejection.readOnly }
        let capture = try ReviewSnapshotCapture.document(source.editor)
        let snapshot = capture.snapshot, progress = Progress(totalUnitCount: 1)
        let worker = Task.detached(priority: .userInitiated) {
            try Self.edits(plan, old: old, file: file, snapshot: snapshot, progress: progress)
        }
        let edits = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            progress.cancel()
            worker.cancel()
        }
        try Task.checkCancellation()
        try capture.validateCurrent()
        guard ready(), source.canChangeLocation, source.format == hit.format, !source.editor.readOnly,
            try hit.source.existing() === source, hit.live == nil || hit.live == ReferenceSearch.Version(source),
            let handle = ReviewRequest(capture: capture).issue(edits: edits),
            Self.proof(target, old: old, source: hit)
        else { throw FormFailure.documentChanged }
        try Task.checkCancellation()
        switch handle.apply(preparingChange: { editor in
            EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor, reason: "Repairing Markdown links is not recorded in macros.")
        }) {
        case .applied: return
        case .noChange: throw FormFailure.documentChanged
        case .rejected(let reason): throw reason
        }
    }
}
