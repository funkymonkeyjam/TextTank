// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
import TextTankCore

/// DS-90, 97, 100, 107. Each location is a strict, versioned range, never a fuzzy text search.
/// The link stays in the private store. It never goes through a pasteboard or URL handler.
struct ReviewAnnotation: Codable, Sendable {
    var id = UUID()
    var location: String
    var comment: String
    var resolved = false

    static let needsSelection = WorkspaceError.invalid(
        Strings.text(
            "annotations.needsSelection",
            "Select one passage in Source in a saved local file up to 8 MiB. Keep both endpoints within the first 64 KiB of their lines."
        ))
    struct Detached: LocalizedError {
        var errorDescription: String? {
            Strings.text(
                "annotations.detached",
                "Detached. The file or selection changed or is unavailable. Select the intended passage in Source and choose Relocate Here."
            )
        }
    }

    var link: SourceRangeLink {
        get throws {
            let link = try SourceRangeLink(location)
            // realpath can produce /private/var, while standardizedFileURL returns /var
            // for the same existing file. Accept only the two exact system spellings.
            func matches(_ file: URL) -> Bool {
                guard let path = TextOpenRequest.encodedLocalPath(file) else { return false }
                return location.utf8.starts(with: "texttank://range?path=\(path)&".utf8)
            }
            let physical = FileResidency.noFollowPath(link.file.path)
            guard matches(link.file) || matches(URL(fileURLWithPath: physical, isDirectory: false)),
                link.anchor.line <= Int(Int32.max), link.caret.line <= Int(Int32.max),
                max(link.anchor.column, link.caret.column) <= 65536 * link.width + 1
            else { throw Detached() }
            return link
        }
    }

    /// This is an in-memory hint only. Opening always verifies the file again, even for a live editor.
    @MainActor var appearsDetached: Bool {
        guard let link = try? link else { return true }
        for case let doc as TextDocument in NSDocumentController.shared.documents
        where doc.diskURL.map({
            FileResidency.noFollowPath($0.path).utf8.elementsEqual(FileResidency.noFollowPath(link.file.path).utf8)
        }) == true {
            return !doc.isOpen || doc.hasPendingRelocation || SourceRangeLink.version(of: doc) != link.version
        }
        return MovedLinks.knows(link.file)
    }

    @MainActor func visit() async throws -> TextDocument {
        let current = ExactLocation.navigationStillCurrent()
        let link = try link
        let target: MovedLinks.Target
        do {
            target = try await MovedLinks.inspect(link.file)
            let version: String?
            if let live = try target.existing() {
                version = SourceRangeLink.version(of: live)
            } else {
                version = SourceRangeLink.version(
                    identity: target.identity, encoding: link.encoding, digest: target.digest)
            }
            guard version == link.version else { throw Detached() }
        } catch {
            try Task.checkCancellation()
            throw Detached()
        }
        try Task.checkCancellation()
        guard current() else { throw FormFailure.documentChanged }
        // Deliberately bypass moved-link suggestions. Relocation always requires a reviewed new selection.
        return try await link.open(recovered: target)
    }
}

/// Identity on the draft also includes the originating view. A surviving clone cannot stand in for it.
/// After publication the note belongs to the version, independently of any view.
@MainActor final class ReviewAnnotationTarget {
    private weak var pane: EditorWindowController?
    private weak var editor: TTEditor?
    private weak var document: TextDocument?
    private let revision, epoch: UInt
    let location: String

    init(in app: AppDelegate) throws {
        guard let pane = app.currentDocumentController, let doc = app.currentDocument,
            let raw = Self.capture(pane, doc)
        else { throw ReviewAnnotation.needsSelection }
        self.pane = pane
        document = doc
        editor = pane.activeEditor
        epoch = doc.loadEpoch
        revision = pane.activeEditor.revision
        location = raw
    }

    private static func capture(_ pane: EditorWindowController, _ doc: TextDocument) -> String? {
        let editor = pane.activeEditor
        guard pane.viewMode != .preview, !pane.previewHasFocus, pane.isPresented, pane.isActiveTab,
            EditorLifetime.isOpen(editor), pane.hostWindow?.firstResponder === editor.rotorTextView, doc.isOpen,
            !doc.isHeldForQuit,
            !doc.quitCloseDeferred, !doc.hasPendingRelocation, let size = doc.diskReadIdentity?.size,
            size <= SizePolicy.standard.reviewText,
            (editor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
        else { return nil }
        return SourceRangeLink.link(for: doc, editor: editor)
    }

    func validate(in app: AppDelegate) async throws {
        let link = try SourceRangeLink(location)
        guard let target = try? await MovedLinks.inspect(link.file),
            let pane, let document, let editor, app.canManageWorkspaces,
            app.currentDocumentController === pane, app.currentDocument === document,
            pane.activeEditor === editor, document.loadEpoch == epoch, editor.revision == revision,
            (try? target.existing()) === document,
            Self.capture(pane, document)?.utf8.elementsEqual(location.utf8) == true,
            target.isCurrent()
        else { throw ReviewAnnotation.Detached() }
        try Task.checkCancellation()
    }
}

struct ReviewAnnotationLibrary: VersionedLibrary, Sendable {
    var version = 1
    var notes: [ReviewAnnotation] = []
    static let maximumBytes = 1_048_576
    static let libraryContext = "Review annotations"
    static var librarySizeError: Error {
        WorkspaceError.invalid(
            Strings.text(
                "annotations.limit",
                "Keep up to 500 annotations within the 1 MiB limit. Delete older comments to make room."))
    }

    static func validateComment(_ text: String) throws {
        guard text.utf8.count <= 2048, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !text.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
            })
        else {
            throw WorkspaceError.invalid(
                Strings.text("annotations.commentLimit", "Enter one line of text up to 2,048 UTF-8 bytes."))
        }
    }

    func validate() throws {
        guard version == 1, notes.count <= 500 else { throw Self.librarySizeError }
        var ids = Set<UUID>()
        for note in notes {
            guard ids.insert(note.id).inserted, (try? note.link) != nil else {
                throw WorkspaceError.invalid(
                    Strings.text(
                        "annotations.invalid",
                        "TextTank couldn’t verify the annotation list. Check the local copy before trying again."))
            }
            try Self.validateComment(note.comment)
        }
    }
}

/// Compare the complete prior record under the support-directory lock, including fields unknown
/// to this reader. A stale review must never resurrect a deleted note or reverse a resolution.
struct ReviewAnnotationStore: Sendable {
    let url: URL
    init(url: URL = AppStorage.url(.reviewAnnotations)) { self.url = url }

    /// An absolute support override can still be remote or contain a link in an ancestor.
    /// Verify the directory before opening an existing record or preparing the store.
    private func checkDirectory(_ directory: URL) throws -> Bool {
        try PrivateFileStore.validateLocalURL(url)
        // Check the mount before asking Foundation for file metadata. Remove only
        // redundant separators and single dots. validateLocalURL rejected "..".
        let components = directory.pathComponents.filter { $0 != "/" && $0 != "." }
        let path = FileResidency.noFollowPath("/" + components.joined(separator: "/"))
        guard FileResidency.onLocalMount(path) else { throw PrivateFileError.unsafeLocation }
        let fd = open(path, O_DIRECTORY | O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        if fd < 0 && errno == ENOENT { return false }
        guard fd >= 0 else { throw PrivateFileError.unsafeLocation }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw PrivateFileError.unsafeLocation
        }
        return true
    }

    private func bytes() throws -> Data? {
        try FileResidency.withoutDownloads {
            guard try checkDirectory(url.deletingLastPathComponent()) else { return nil }
            try FileResidency.requireLocal(url)
            do {
                let sample = try PrivateFileStore.readSample(url, maximumBytes: ReviewAnnotationLibrary.maximumBytes)
                guard sample.before.st_nlink == 1, sample.before.st_uid == geteuid(),
                    let after = sample.after, FileSignature(sample.before) == FileSignature(after)
                else {
                    throw PrivateFileError.unsafeLocation
                }
                return sample.data
            } catch  where error.isFileNotFound {
                return nil
            }
        }
    }

    func read() throws -> ReviewAnnotationLibrary {
        try bytes().map { try ReviewAnnotationLibrary.decode($0) } ?? ReviewAnnotationLibrary()
    }

    func requireCurrent(_ prior: ReviewAnnotationLibrary) throws -> Data? {
        let old = try bytes()
        guard try old.map({ try ReviewAnnotationLibrary.hasSameFields($0, as: prior.encoded()) }) ?? prior.notes.isEmpty
        else {
            throw WorkspaceError.invalid(
                Strings.text(
                    "annotations.changed",
                    "The saved annotations changed. Close Review Annotations and reopen it to see the latest list."))
        }
        return old
    }

    func save(_ value: ReviewAnnotationLibrary, replacing prior: ReviewAnnotationLibrary) throws {
        let next = try value.encoded()
        try FileResidency.withoutDownloads { try publish(next, replacing: prior) }
    }

    private func publish(_ next: Data, replacing prior: ReviewAnnotationLibrary) throws {
        let directory = url.deletingLastPathComponent()
        if try !checkDirectory(directory) {
            guard try checkDirectory(directory.deletingLastPathComponent()) else {
                throw PrivateFileError.unsafeLocation
            }
        }
        try PrivateFileStore.prepareDirectory(directory)
        guard try checkDirectory(directory) else { throw PrivateFileError.unsafeLocation }
        let fd = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FormFailure.busy }
        let old = try requireCurrent(prior)
        try PrivateFileStore.write(
            next, to: url, maximumBytes: ReviewAnnotationLibrary.maximumBytes,
            beforeCommit: { guard try bytes() == old else { throw FormFailure.changed } }, requireMissing: old == nil)
    }
}
