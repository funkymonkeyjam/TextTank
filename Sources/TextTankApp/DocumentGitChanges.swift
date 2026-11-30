// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

struct GitMarkBaseline {
    let snapshot: TextSnapshot
    let watchFiles: [URL]
    let trackedCommit: String?

    static func load(file: URL, folder: URL, encoding: FileEncoding) async throws -> Self {
        let directory = file.deletingLastPathComponent()
        guard WorkspaceBuildPreparation.contains(file, in: folder) else { throw FormFailure.changed }
        func path(_ arguments: [String]) async throws -> String {
            let data = try await LocalGit.read(arguments, in: directory)
            guard var value = String(data: data, encoding: .utf8), value.hasSuffix("\n") else {
                throw FormFailure.changed
            }
            value.removeLast()
            return value
        }
        let headPath = try await path(["rev-parse", "--path-format=absolute", "--git-path", "HEAD"])
        let logPath = try await path(["rev-parse", "--path-format=absolute", "--git-path", "logs/HEAD"])
        var watches = [URL(fileURLWithPath: headPath), URL(fileURLWithPath: logPath)]
        if let ref = try? await path(["symbolic-ref", "-q", "HEAD"]), ref.hasPrefix("refs/heads/") {
            let refFile = try await path(["rev-parse", "--path-format=absolute", "--git-path", ref])
            watches.append(URL(fileURLWithPath: refFile))
        }
        let revision = try await LocalGit.execute(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: directory)
        guard revision.reason == .finished else { throw FormFailure.changed }
        var bytes = Data()
        var trackedCommit: String?
        let commit = String(decoding: revision.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        if revision.status == 0 {
            guard [40, 64].contains(commit.count), commit.allSatisfy(\.isHexDigit) else { throw FormFailure.changed }
            let entry = try await LocalGit.read(["ls-tree", "-z", commit, "--", file.lastPathComponent], in: directory)
            if !entry.isEmpty {
                guard entry.starts(with: Data("100".utf8)) else { throw FormFailure.changed }
                let blob = try await LocalGit.read(
                    ["cat-file", "blob", commit + ":./" + file.lastPathComponent], in: directory)
                bytes = Data(try FileCodec.decode(blob, encoding: encoding).text.utf8)
                trackedCommit = commit
            }
        } else if revision.status != 1 {
            throw FormFailure.changed
        }
        return Self(
            snapshot: try TextSnapshot(bytes: bytes, source: .checkpoint(UUID()), label: "Last commit"),
            watchFiles: watches, trackedCommit: trackedCommit)
    }
}

@MainActor final class DocumentGitChanges {
    private struct Key: Equatable {
        let file: URL, folder: URL
        let encoding: FileEncoding
    }
    private var key: Key?
    private var revision: UInt?
    private var baseline: GitMarkBaseline?
    private var work: Task<Void, Never>?
    private var generation: UInt = 0
    private var watchPaths: [URL] = []
    private var watches: [ExternalFileWatch] = []
    private var nextWatchCheck = ContinuousClock.now
    private var shown = false
    private weak var document: TextDocument?
    func invalidate() {
        work?.cancel()
        work = nil
        generation &+= 1
        key = nil
        revision = nil
        baseline = nil
        watchPaths = []
        watches = []
    }
    private func follow(_ urls: [URL]) {
        guard watchPaths != urls else { return }
        watchPaths = urls
        watches = urls.map { url in
            let watch = ExternalFileWatch { [weak self] _ in
                guard let self, self.watchPaths.contains(url), let document = self.document, !document.isClosed else {
                    return
                }
                self.baseline = nil
                self.revision = nil
                self.refresh(document)
            }
            watch.follow(url, generation: 0)
            return watch
        }
    }
    func refresh(_ doc: TextDocument) {
        document = doc
        guard !doc.isClosed, let file = doc.fileURL,
            let folder = EditorServices.current?.workspaceBrowser?.store.state.gitFolder(for: file),
            doc.deferredLargeFileLanguage == nil, doc.editor.byteLength <= SizePolicy.standard.runIO
        else {
            if shown || key != nil {
                invalidate()
                setVisible(false, in: doc)
                _ = doc.editor.showGitChanges(added: [], modified: [], deleted: [])
            }
            return
        }
        let next = Key(file: file, folder: folder, encoding: doc.format.encoding)
        if key != next {
            invalidate()
            key = next
            setVisible(false, in: doc)
            _ = doc.editor.showGitChanges(added: [], modified: [], deleted: [])
        }
        // The first commit creates the branch ref and the HEAD log without rewriting HEAD.
        // Reattach any missing watches from the existing visibility tick; attaching a newly
        // created file delivers the same refresh as a write to an existing reference.
        if !watches.isEmpty && ContinuousClock.now >= nextWatchCheck {
            nextWatchCheck = .now.advanced(by: .seconds(2))
            for (url, watch) in zip(watchPaths, watches) { watch.follow(url, generation: 0) }
        }
        guard revision != doc.editor.revision else {
            if shown {
                setVisible(true, in: doc)
                doc.editor.finishGitMarginLayout()
                for case let tab as EditorWindowController in doc.windowControllers {
                    for view in tab.views where view !== doc.editor { view.finishGitMarginLayout() }
                }
            }
            return
        }
        let version = doc.editor.revision
        revision = version
        generation &+= 1
        let serial = generation
        work?.cancel()
        work = Task { [weak self, weak doc] in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                guard let self, let doc, !doc.isClosed, doc.editor.revision == version else { return }
                let base: GitMarkBaseline
                if let cached = self.baseline {
                    base = cached
                } else {
                    base = try await GitMarkBaseline.load(file: file, folder: folder, encoding: next.encoding)
                }
                try Task.checkCancellation()
                guard self.generation == serial, doc.fileURL == file, doc.editor.revision == version else { return }
                self.baseline = base
                self.follow(base.watchFiles)
                guard let bytes = doc.editor.checkedUTF8Data else { throw FormFailure.changed }
                let diff = try await Task.detached {
                    let current = try TextSnapshot(bytes: bytes, source: .checkpoint(UUID()), label: "Editor")
                    return current
                }.value
                let result = await ReviewDiffEngine.compare(base.snapshot, diff)
                try Task.checkCancellation()
                guard self.generation == serial, !doc.isClosed, doc.fileURL == file, doc.editor.revision == version,
                    EditorServices.current?.workspaceBrowser?.store.state.gitFolder(for: file) == folder
                else { return }
                guard result.completeness == .complete else { throw FormFailure.changed }
                func ranges(_ kind: ReviewChangeKind) -> [NSValue] {
                    result.blocks.filter { $0.kind == kind }.map {
                        NSValue(
                            range: NSRange(location: $0.modified.lower, length: $0.modified.upper - $0.modified.lower))
                    }
                }
                let drawn = doc.editor.showGitChanges(
                    added: ranges(.insert), modified: ranges(.modify), deleted: ranges(.delete))
                self.setVisible(drawn, in: doc)
            } catch {
                guard !Task.isCancelled, let self, self.generation == serial, let doc, !doc.isClosed else { return }
                self.setVisible(false, in: doc)
                _ = doc.editor.showGitChanges(added: [], modified: [], deleted: [])
            }
        }
    }
    private func setVisible(_ visible: Bool, in doc: TextDocument) {
        shown = visible
        if doc.editor.gitMarginVisible != visible { doc.editor.gitMarginVisible = visible }
        for case let tab as EditorWindowController in doc.windowControllers {
            for view in tab.views where view.gitMarginVisible != visible { view.gitMarginVisible = visible }
        }
    }
}
