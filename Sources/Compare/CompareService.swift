// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore
import EditorBridge

@MainActor protocol CompareWindowScope: AnyObject {}
@MainActor enum CompareCommandScope {
    static var blocksWorkspace: Bool {
        var window = NSApp?.keyWindow
        while let candidate = window {
            if candidate.windowController is any CompareWindowScope { return true }
            window = candidate.sheetParent
        }
        return false
    }
}
@MainActor final class CompareDocumentInput {
    let capture: ReviewDocumentCapture
    weak var origin: TTEditor?
    let selection: Range<Int>?
    let wasEdited: Bool
    let insertionMode: TTLineEndingMode
    let wasReadOnly: Bool
    init(_ editor: TTEditor, selection: Bool = false, inputScope: ReviewInputScope = .comparison) throws {
        capture = try ReviewSnapshotCapture.document(editor, inputScope: inputScope)
        origin = editor
        insertionMode = editor.currentLineEndingMode
        wasReadOnly = editor.readOnly
        let (doc, _) = try capture.resolve()
        wasEdited = doc.isDocumentEdited || editor.modified || doc.format != doc.savedFormat
        if selection {
            guard !editor.selectionIsRectangular, let values = capture.snapshot.document?.selections,
                values.count == 1, let first = values.first, first.anchorByte != first.caretByte
            else { throw CompareOpenFailure.selection }
            self.selection = min(first.anchorByte, first.caretByte)..<max(first.anchorByte, first.caretByte)
        } else {
            self.selection = nil
        }
    }
    /// Known post-application extent; unlike the public picker this may be empty.
    init(capture: ReviewDocumentCapture, origin: TTEditor?, range: Range<Int>?) throws {
        self.capture = capture
        self.origin = origin
        selection = range
        let (doc, editor) = try capture.resolve()
        if let range {
            guard range.lowerBound >= 0, range.upperBound <= capture.snapshot.bytes.count,
                let origin, EditorLifetime.document(for: origin) === doc
            else { throw CompareOpenFailure.originClosed }
        }
        insertionMode = editor.currentLineEndingMode
        wasReadOnly = editor.readOnly
        wasEdited = doc.isDocumentEdited || editor.modified || doc.format != doc.savedFormat
    }
    func validateMetadata() throws {
        try capture.validateCurrent()
        let (doc, editor) = try capture.resolve()
        guard doc.format == capture.snapshot.format, editor.currentLineEndingMode == insertionMode,
            editor.readOnly == wasReadOnly
        else { throw ReviewRejection.bytesChanged }
    }
    var canRefresh: Bool {
        guard let (doc, _) = try? capture.resolve() else { return false }
        if selection != nil { return origin.map { EditorLifetime.document(for: $0) === doc } == true }
        return true
    }
    func refreshInput() throws -> CompareInput {
        let (doc, editor) = try capture.resolve()
        if selection != nil {
            guard let origin, EditorLifetime.document(for: origin) === doc else {
                throw CompareOpenFailure.originClosed
            }
            return .document(try CompareDocumentInput(origin, selection: true, inputScope: capture.inputScope))
        }
        return .document(try CompareDocumentInput(editor, inputScope: capture.inputScope))
    }
}
/// The disk side of Tab and Saved File remains bound to that exact document's pinned
/// saved location. A Save As or save-state change invalidates it without reading disk.
@MainActor final class CompareSavedFileInput {
    let parent: CompareDocumentInput
    let url: URL, encoding: FileEncoding
    let overrideEncoding: FileEncoding?
    let expectedIdentity: FileSignature?
    let expectedDigest: String?
    private let edited: Bool
    private let savedFormat: FileFormat
    private let savedFingerprint: String?
    init(
        _ parent: CompareDocumentInput, encoding: FileEncoding? = nil, expecting identity: FileSignature? = nil,
        digest: String? = nil
    ) throws {
        let (doc, editor) = try parent.capture.resolve()
        guard let url = doc.diskURL ?? doc.fileURL else { throw ReviewRejection.closed }
        self.parent = parent
        expectedIdentity = identity
        expectedDigest = digest
        self.url = url
        self.overrideEncoding = encoding
        self.encoding = encoding ?? doc.savedFormat.encoding
        self.savedFormat = doc.savedFormat
        self.savedFingerprint = doc.originalDiskFingerprint
        edited = doc.isDocumentEdited || editor.modified || doc.format != doc.savedFormat
    }
    func validate() throws {
        try parent.validateMetadata()
        let (doc, editor) = try parent.capture.resolve()
        guard (doc.diskURL ?? doc.fileURL) == url, doc.savedFormat == savedFormat,
            doc.originalDiskFingerprint == savedFingerprint,
            (doc.isDocumentEdited || editor.modified || doc.format != doc.savedFormat) == edited
        else {
            throw ReviewRejection.bytesChanged
        }
    }
    func reboundAfterKnownApply(_ fresh: CompareDocumentInput) throws -> CompareSavedFileInput {
        let (doc, editor) = try fresh.capture.resolve()
        guard parent.capture.snapshot.document?.documentID == fresh.capture.snapshot.document?.documentID,
            parent.capture.snapshot.document?.loadEpoch == fresh.capture.snapshot.document?.loadEpoch,
            (doc.diskURL ?? doc.fileURL) == url, doc.savedFormat == savedFormat,
            doc.originalDiskFingerprint == savedFingerprint
        else { throw ReviewRejection.bytesChanged }
        let whole = try CompareDocumentInput(capture: fresh.capture, origin: editor, range: nil)
        return try CompareSavedFileInput(whole, encoding: overrideEncoding)
    }
    func refreshInput() throws -> CompareInput {
        let (_, editor) = try parent.capture.resolve()
        return .savedFile(try CompareSavedFileInput(CompareDocumentInput(editor), encoding: overrideEncoding))
    }
}
/// 036: what a comparison side is, in words a person can act on. Provider provenance is absent
/// on purpose: no current source establishes it, and a guess would be worse than no label.
enum CompareProvenance: String, Equatable, Sendable {
    case openDocument, savedDisk, localHistory, gitRevision, capturedText, clipboard, recoveryDraft
    var title: String {
        switch self {
        case .openDocument: return "Open document"
        case .savedDisk: return "Saved file on disk"
        case .localHistory: return "Local history copy"
        case .gitRevision: return "Git revision"
        case .capturedText: return "Captured text"
        case .clipboard: return "Clipboard text"
        case .recoveryDraft: return "Recovered draft"
        }
    }
}
@MainActor enum CompareInput {
    case snapshot(TextSnapshot)
    case automationResult(TextSnapshot)
    case formatterResult(TextSnapshot)
    case document(CompareDocumentInput)
    case file(URL, encoding: FileEncoding? = nil)
    case finderFile(URL)
    case savedFile(CompareSavedFileInput)
    case clipboard
    var boundDocument: DocumentID? {
        if case .document(let input) = self { return input.capture.snapshot.document?.documentID }
        return nil
    }
}
enum CompareOpenFailure: Error { case sameDocument, limit, selection, originClosed, clipboard }
@MainActor final class CompareSource {
    let snapshot: TextSnapshot
    let input: CompareInput
    let clipboardChange: Int?
    /// 036: carried across an explicit Refresh, so a fixed local-history or Git side keeps its
    /// name after the other side is recaptured.
    var provenance: CompareProvenance
    init(
        snapshot: TextSnapshot, input: CompareInput, clipboardChange: Int? = nil,
        provenance: CompareProvenance? = nil
    ) {
        self.snapshot = snapshot
        self.input = input
        self.clipboardChange = clipboardChange
        self.provenance = provenance ?? Self.derived(from: input)
    }
    private static func derived(from input: CompareInput) -> CompareProvenance {
        switch input {
        case .document: return .openDocument
        case .savedFile, .file, .finderFile: return .savedDisk
        case .clipboard: return .clipboard
        case .snapshot, .automationResult, .formatterResult: return .capturedText
        }
    }
    func validate() throws {
        if case .document(let source) = input { try source.validateMetadata() }
        if case .savedFile(let source) = input { try source.validate() }
    }
    var isStale: Bool {
        if case .savedFile(let source) = input { return (try? source.validate()) == nil }
        guard case .document(let source) = input else { return false }
        guard (try? source.validateMetadata()) != nil, let (doc, _) = try? source.capture.resolve() else {
            return true
        }
        return doc.format != source.capture.snapshot.format
    }
    var canRefresh: Bool {
        switch input {
        case .snapshot, .automationResult, .formatterResult: return false
        case .document(let d): return d.canRefresh
        case .file, .finderFile, .clipboard: return true
        case .savedFile(let source): return (try? source.parent.capture.resolve()) != nil
        }
    }
    var canRetainForRefresh: Bool {
        if case .snapshot = input { return true }
        return canRefresh
    }
    var refreshReason: String? {
        switch input {
        case .document(let source) where !source.canRefresh:
            return source.selection == nil
                ? "The source document closed. Choose its source again."
                : "The selection's original view closed. Choose its source again."
        case .formatterResult: return "Run Format Document again to compare with a new document revision."
        case .automationResult: return "Run the automation again to compare with a new document revision."
        case .snapshot: return "This is captured text without a live source."
        default: return nil
        }
    }
    func refreshInput() throws -> CompareInput {
        if case .formatterResult = input { throw ReviewRejection.revisionChanged }
        if case .automationResult = input { throw ReviewRejection.revisionChanged }
        if case .document(let source) = input { return try source.refreshInput() }
        if case .savedFile(let source) = input { return try source.refreshInput() }
        // Fixed value inputs remain fixed when the other live source is explicitly refreshed.
        return input
    }
    var displayName: String {
        // Keep the parent visible to distinguish identically named Finder inputs.
        // Patch headers still come from the short snapshot label.
        if case .finderFile(let url) = input {
            return "\(url.lastPathComponent) — \(url.deletingLastPathComponent().path)"
        }
        if case .document(let source) = input, let (doc, _) = try? source.capture.resolve() {
            return doc.displayName + (source.selection == nil ? "" : " selection")
        }
        return snapshot.label
    }
    var label: String {
        var title = displayName
        if case .document(let source) = input {
            if let (doc, editor) = try? source.capture.resolve() {
                title = doc.displayName + (source.selection == nil ? "" : " selection")
                if doc.isDocumentEdited || editor.modified || doc.format != doc.savedFormat { title += " · Edited" }
            } else if source.wasEdited {
                title += " · Edited when captured"
            }
            if let stamp = source.capture.snapshot.document { title += " · revision \(stamp.revision)" }
        } else {
            title += " · captured text"
        }
        if let f = snapshot.format {
            title += " · " + f.encoding.displayName + (f.bom ? " · byte-order mark" : " · no byte-order mark")
        }
        if snapshot.bytes.isEmpty {
            title += " · Empty text"
        } else if snapshot.bytes.last == 10 {
            title +=
                snapshot.bytes.count > 1 && snapshot.bytes[snapshot.bytes.count - 2] == 13
                ? " · Ends with CRLF" : " · Ends with LF"
        } else if snapshot.bytes.last == 13 {
            title += " · Ends with CR"
        } else {
            title += " · Missing final newline"
        }
        if isStale { title += " · Out of date" }
        return title
    }
}
@MainActor private final class CompareTabInvocation: NSObject {
    let mark: Bool
    let editor: () -> TTEditor?
    init(mark: Bool, editor: @escaping () -> TTEditor?) {
        self.mark = mark
        self.editor = editor
    }
}
@MainActor enum CompareSourceCommand: CaseIterable {
    case choose, mark, compare
    var title: String {
        switch self {
        case .choose: return "Compare Text…"
        case .mark: return "Select for Compare"
        case .compare: return "Compare with Selected"
        }
    }
    var action: Selector {
        switch self {
        case .choose: return #selector(CompareService.showPicker(_:))
        case .mark: return #selector(CompareService.markCurrent(_:))
        case .compare: return #selector(CompareService.compareCurrent(_:))
        }
    }
}
@MainActor final class CompareService: NSObject, NSMenuItemValidation {
    let engine: any ReviewDiffing
    private(set) var windows: [CompareController] = []
    private var admissions = 0
    private var active: UUID?
    var hasActivePipeline: Bool { active != nil }
    private var waiting: [CompareController] = []
    private struct AuxiliaryJob {
        let id: UUID
        let start: @MainActor (@escaping @MainActor () -> Void) -> Void
    }
    private var auxiliary: [AuxiliaryJob] = []
    private(set) var marked: CompareDocumentInput?
    private var picker: CompareSourcePicker?
    private var finderReview: FinderComparisonReview?
    private var savedPickers: [DocumentID: CompareSourcePicker] = [:]
    var currentEditor: () -> TTEditor? = { nil }
    var visibleEditors: () -> (TTEditor, TTEditor)? = { nil }
    var prepareSelectedChange: ReviewChangePreparation?
    var allEditors: () -> [TTEditor] = {
        NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.activeEditor }
    }
    var readClipboard: () throws -> (Data, Int) = {
        guard let board = RuntimeEnvironment.current.generalPasteboard(), let text = board.string(forType: .string)
        else {
            throw CompareOpenFailure.clipboard
        }
        let bytes = Data(text.utf8)
        guard bytes.count <= SizePolicy.standard.comparisonText else { throw ReviewRejection.budgetExceeded }
        return (bytes, board.changeCount)
    }
    var fileSnapshot: @Sendable (URL, FileEncoding?) async throws -> TextSnapshot = { url, encoding in
        try await ReviewSnapshotCapture.file(url, as: encoding, inputScope: .comparison)
    }
    var lastCommitSnapshot: @Sendable (URL, FileEncoding?) async throws -> TextSnapshot = { url, encoding in
        try await GitComparison.read(url, encoding: encoding)
    }
    var showWindows = true
    init(engine: any ReviewDiffing = FirstPartyReviewDiff()) {
        self.engine = engine
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(documentsChanged(_:)), name: .textTankDocumentsDidChange, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func documentsChanged(_ note: Notification) {
        if let marked, (try? marked.capture.resolve()) == nil { self.marked = nil }
    }
    static func budgetMessage(_ reason: ReviewBudgetReason) -> String {
        switch reason {
        case .input: return SizePolicy.standard.comparisonTextNotice
        case .lines: return "One source has too many lines."
        case .work: return "The comparison work limit was reached."
        case .time: return "The comparison time limit was reached."
        case .workspace: return "The comparison exceeded its memory allowance."
        case .output: return "The comparison has too many changes or display rows."
        case .span, .tokens: return "A changed span is too large to display safely."
        case .invalidInput: return "The source could not be compared safely."
        case .mainThread: return "The comparison could not start in the background. Try again."
        case .notAttempted: return "Some comparison detail was not computed."
        }
    }
    private func report(_ error: Error) {
        let text = Self.message(error)
        if let host = EditorServices.current?.workspaceHost { host.showTabMessage(text) } else { Announce.say(text) }
    }
    static func message(_ error: Error) -> String {
        switch error {
        case is CancellationError: return "Comparison cancelled. No document was changed."
        case CompareOpenFailure.sameDocument:
            return "Choose two different documents. Two views of one document share the same text."
        case CompareOpenFailure.limit: return "Two comparisons are already open. Close one before starting another."
        case CompareOpenFailure.selection:
            return "Choose one nonempty text selection. Rectangular and multiple selections cannot be compared."
        case CompareOpenFailure.originClosed:
            return "The selection's original view has closed. Choose its source again to refresh."
        case CompareOpenFailure.clipboard:
            return "The clipboard has no available text. Copy text, then choose Compare again."
        case CompareFailure.cancelled, ReviewRejection.cancelled:
            return "Comparison cancelled. No document was changed."
        case CompareFailure.invalid:
            return "The selected range does not follow text boundaries. Choose a complete text selection and try again."
        case CompareFailure.budget(let reason): return budgetMessage(reason) + " No document was changed."
        case PrivateFileError.tooLarge(let limit, _) where limit == SizePolicy.standard.comparisonText:
            return
                "The source file exceeds the \(SizePolicy.describe(limit)) file-read limit. Choose a smaller file or compare an excerpt in a new document."
        case ReviewRejection.budgetExceeded: return SizePolicy.standard.comparisonTextNotice
        case ReviewRejection.closed, ReviewRejection.revisionChanged, ReviewRejection.reloaded,
            ReviewRejection.bytesChanged:
            return "The source changed or closed. Choose it again or refresh explicitly."
        default:
            return "The comparison could not read this source. \(error.localizedDescription) No document was changed."
        }
    }
    func capture(_ input: CompareInput, token: ReviewCancellation) async throws -> CompareSource {
        try Task.checkCancellation()
        let snapshot: TextSnapshot, change: Int?
        switch input {
        case .snapshot(let value), .automationResult(let value), .formatterResult(let value):
            guard value.label.utf8.count <= 1024 else { throw CompareFailure.invalid }
            snapshot = try TextSnapshot(
                bytes: value.bytes, source: value.source, label: value.label, document: value.document,
                format: value.format, capturedFileIdentity: value.capturedFileIdentity, inputScope: .comparison)
            change = nil
        case .document(let doc):
            try doc.capture.validateCurrent()
            let original = doc.capture.snapshot
            if let range = doc.selection {
                snapshot = try await CompareSelection.slice(original, range: range, token: token)
            } else {
                snapshot = try TextSnapshot(
                    bytes: original.bytes, source: original.source, label: original.label, document: original.document,
                    format: original.format, inputScope: doc.capture.inputScope)
            }
            try doc.capture.validateCurrent()
            change = nil
        case .finderFile(let url):
            snapshot = try await Self.finderSnapshot(url)
            change = nil
        case .file(let url, let encoding):
            snapshot = try await fileSnapshot(url, encoding)
            change = nil
        case .savedFile(let file):
            try file.validate()
            if let identity = file.expectedIdentity {
                snapshot = try await ReviewSnapshotCapture.file(
                    file.url, as: file.encoding, inputScope: .comparison, expecting: identity,
                    digest: file.expectedDigest)
            } else {
                snapshot = try await fileSnapshot(file.url, file.encoding)
            }
            try file.validate()
            change = nil
        case .clipboard:
            let (bytes, count) = try readClipboard()
            snapshot = try ReviewSnapshotCapture.clipboard(inputScope: .comparison) { bytes }
            change = count
        }
        try Task.checkCancellation()
        guard !token.isCancelled else { throw CompareFailure.cancelled }
        return CompareSource(snapshot: snapshot, input: input, clipboardChange: change)
    }
    func capturePair(_ original: CompareInput, _ modified: CompareInput, token: ReviewCancellation) async throws -> (
        CompareSource, CompareSource
    ) {
        if let a = original.boundDocument, a == modified.boundDocument { throw CompareOpenFailure.sameDocument }
        let a = try await capture(original, token: token), b = try await capture(modified, token: token)
        if case .finderFile = original, case .finderFile = modified {
            guard let left = a.snapshot.capturedFileIdentity, let right = b.snapshot.capturedFileIdentity,
                left.device != right.device || left.inode != right.inode
            else { throw AutomationError.invalid("Choose two different text files in Finder.") }
        }
        try a.validate()
        try b.validate()
        return (a, b)
    }
    /// Keep both the original URL and Finder's stricter text policy on explicit Refresh.
    /// A URL may already be accessible without a sandbox extension. The read is authoritative.
    nonisolated private static func finderSnapshot(_ url: URL) async throws -> TextSnapshot {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        try FileResidency.withoutDownloads {
            try FileResidency.requireLocal(url)
            _ = try TextOpenRequest.localFile(url)
        }
        try Task.checkCancellation()
        let snapshot = try await ReviewSnapshotCapture.file(url, inputScope: .comparison)
        try Task.checkCancellation()
        // Check decoded UTF-8, so UTF-16's zero padding is never mistaken for binary data.
        let binary = snapshot.bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            raw.contains { $0 < 32 && !(9...13).contains($0) }
        }
        guard !binary else { throw AutomationError.invalid("Choose text files without binary control characters.") }
        return snapshot
    }

    func openFinderFiles(_ urls: [URL]) async throws -> CompareController {
        try Task.checkCancellation()
        guard urls.count == 2 else { throw AutomationError.invalid("Select exactly two text files in Finder.") }
        for url in urls {
            try PrivateFileStore.validateLocalURL(url)
            guard !url.path.utf8.contains(0), !url.path.utf8.starts(with: "//".utf8) else {
                throw PrivateFileError.unsafeLocation
            }
        }
        guard !urls[0].path.utf8.elementsEqual(urls[1].path.utf8) else {
            throw AutomationError.invalid("Choose two different text files in Finder.")
        }
        guard windows.count + admissions < 2 else { throw CompareOpenFailure.limit }
        guard finderReview == nil else {
            throw AutomationError.invalid("Finish choosing the order of the other Finder comparison first.")
        }
        let review = FinderComparisonReview(left: urls[0], right: urls[1])
        finderReview = review
        defer { finderReview = nil }
        let (left, right) = try await review.choose()
        return try await open(original: .finderFile(left), modified: .finderFile(right))
    }

    /// The sole comparison-opening entry. Caller document inputs are already captured before awaits.
    func open(
        original: CompareInput, modified: CompareInput, destination: CompareSide? = nil,
        provenance: (CompareProvenance?, CompareProvenance?) = (nil, nil), allowsPatchFileExport: Bool = true,
        validateBeforePresentation: (@MainActor () async throws -> Void)? = nil
    ) async throws -> CompareController {
        guard windows.count + admissions < 2 else { throw CompareOpenFailure.limit }
        admissions += 1
        defer { admissions -= 1 }
        let cancellation = ReviewCancellation()
        let pair = try await withTaskCancellationHandler {
            try await capturePair(original, modified, token: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
        if let validateBeforePresentation {
            try await validateBeforePresentation()
            try pair.0.validate()
            try pair.1.validate()
        }
        try Task.checkCancellation()
        if let first = provenance.0 { pair.0.provenance = first }
        if let second = provenance.1 { pair.1.provenance = second }
        let controller = CompareController(
            service: self, original: pair.0, modified: pair.1, destination: destination,
            allowsPatchFileExport: allowsPatchFileExport)
        windows.append(controller)
        if showWindows {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        }
        enqueue(controller)
        return controller
    }
    func enqueue(_ controller: CompareController) {
        waiting.removeAll { $0 === controller }
        waiting.append(controller)
        controller.showQueued()
        pump()
    }
    private func pump() {
        guard active == nil else { return }
        waiting.removeAll { $0.isClosed }
        guard !waiting.isEmpty else {
            guard !auxiliary.isEmpty else { return }
            let job = auxiliary.removeFirst()
            active = job.id
            job.start { [weak self] in
                guard let self, self.active == job.id else { return }
                self.active = nil
                self.pump()
            }
            return
        }
        let controller = waiting.removeFirst(), job = UUID()
        active = job
        controller.run(job: job, engine: engine) { [weak self] in
            guard let self, self.active == job else { return }
            self.active = nil
            self.pump()
        }
    }
    func enqueueAuxiliary(_ id: UUID, start: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
        auxiliary.append(.init(id: id, start: start))
        pump()
    }
    func cancelAuxiliary(_ id: UUID) { auxiliary.removeAll { $0.id == id } }
    func cancelQueued(_ controller: CompareController) { waiting.removeAll { $0 === controller } }
    func closed(_ controller: CompareController) {
        waiting.removeAll { $0 === controller }
        windows.removeAll { $0 === controller }
    }
    func mark(_ editor: TTEditor) throws {
        marked = try CompareDocumentInput(editor)
        EditorServices.current?.workspaceHost?.tabStrips.forEach { $0.refresh() }
        Announce.say("\(marked!.capture.snapshot.label) selected for comparison.")
    }
    func isMarked(_ document: DocumentID) -> Bool {
        guard let marked else { return false }
        if (try? marked.capture.resolve()) == nil {
            self.marked = nil
            return false
        }
        return marked.capture.snapshot.document?.documentID == document
    }
    func canCompare(_ editor: TTEditor?) -> (Bool, String?) {
        guard let marked else { return (false, "Select another tab for comparison first.") }
        guard (try? marked.capture.validateCurrent()) != nil else {
            return (false, "The selected source changed or closed. Select it again for comparison.")
        }
        guard let editor, let doc = EditorLifetime.document(for: editor), doc.isOpen else {
            return (false, "There is no open document to compare.")
        }
        guard editor.byteLength <= SizePolicy.standard.comparisonText else {
            return (false, SizePolicy.standard.comparisonTextNotice)
        }
        guard marked.capture.snapshot.document?.documentID != doc.runtimeID else {
            return (false, "Choose a different document; clone views share the same text.")
        }
        return (
            windows.count + admissions < 2,
            windows.count + admissions >= 2 ? "Close a comparison before starting another." : nil
        )
    }
    @objc func showPicker(_ sender: Any?) {
        if let picker {
            picker.showWindow(nil)
            picker.window?.makeKeyAndOrderFront(nil)
            return
        }
        let value = CompareSourcePicker(service: self, preferred: currentEditor())
        picker = value
        value.onClose = { [weak self] in self?.picker = nil }
        value.showWindow(nil)
        value.window?.makeKeyAndOrderFront(nil)
        value.window?.makeFirstResponder(value.kind)
    }
    func cancelPendingSavedComparisons() {
        Array(savedPickers.values).forEach { $0.window?.close() }
    }
    func hasSavedSource(_ document: TextDocument) -> Bool {
        EditorServices.current?.reviewingTermination() != true && document.isOpen && document.diskURL != nil
            && document.editor.byteLength <= SizePolicy.standard.comparisonText
    }
    func canCompareSaved(_ document: TextDocument) -> Bool {
        hasSavedSource(document) && (savedPickers[document.runtimeID] != nil || windows.count + admissions < 2)
    }
    func compareSaved(_ document: TextDocument, expecting identity: FileSignature? = nil, digest: String? = nil) {
        guard hasSavedSource(document) else { return }
        guard canCompareSaved(document) else {
            report(CompareOpenFailure.limit)
            return
        }
        let id = document.runtimeID
        if let pending = savedPickers[id] {
            if identity == nil {
                pending.showWindow(nil)
                pending.window?.makeKeyAndOrderFront(nil)
                return
            }
            // A new notice click is bound to its own observed inode.
            pending.window?.close()
        }
        let value = CompareSourcePicker(service: self, preferred: document.activeEditor)
        savedPickers[id] = value
        value.onClose = { [weak self] in self?.savedPickers.removeValue(forKey: id) }
        value.showWindow(nil)
        value.window?.makeKeyAndOrderFront(nil)
        value.beginWithSavedVersion(expecting: identity, digest: digest)
    }

    // MARK: Local history (DS-D10)
    private var earlierPickers: [DocumentID: EarlierVersionsPanel] = [:]

    /// Closing invalidates pending work before a Save Copy or checkpoint name can publish.
    func cancelEarlierVersions(for document: DocumentID? = nil) {
        if let document {
            earlierPickers[document]?.close()
        } else {
            Array(earlierPickers.values).forEach { $0.close() }
        }
    }
    /// Lists the earlier versions kept for the document's file, newest first, with what each
    /// save changed and when it can expire (034), and a name and Save Copy for each (035).
    func chooseEarlierVersion(of document: TextDocument) {
        guard LocalHistory.unavailableReason(for: document) == nil, let path = document.diskURL?.path else { return }
        let id = document.runtimeID
        if let open = earlierPickers[id], open.isVisible, open.hasCurrentDocument {
            open.showAgain()
            return
        }
        earlierPickers[id]?.close()
        let panel = EarlierVersionsPanel(service: self, document: document, path: path, store: LocalHistory.store)
        earlierPickers[id] = panel
        panel.onClose = { [weak self] in self?.earlierPickers[id] = nil }
        panel.show()
    }

    /// Keep the existing comparison with the retained version fixed and the open document as
    /// the merge destination. Restoring writes the file only on a subsequent explicit Save.
    func compareEarlier(
        _ document: TextDocument, version: LocalHistoryVersion,
        validateBeforePresentation: (@MainActor () async throws -> Void)? = nil
    ) async throws -> CompareController {
        guard let path = document.diskURL?.path else { throw LocalHistoryError.missing }
        guard windows.count + admissions < 2 else { throw CompareOpenFailure.limit }
        let store = LocalHistory.store, name = document.displayName ?? ""
        let current = try CompareDocumentInput(document.activeEditor)
        let earlier = try await EarlierVersionsPanel.onWorker { cancellation in
            let bytes = try store.readReviewedVersions(
                [version], forPath: path, maximumBytes: SizePolicy.standard.comparisonText,
                isCancelled: { cancellation.isCancelled })
            try Task.checkCancellation()
            return try LocalHistory.snapshot(bytes[0], of: version, name: name)
        }
        return try await open(
            original: .snapshot(earlier), modified: .document(current), destination: .modified,
            provenance: (.localHistory, nil)
        ) {
            try await EarlierVersionsPanel.onWorker { cancellation in
                try store.validateReviewedVersions([version], forPath: path, isCancelled: { cancellation.isCancelled })
            }
            try await validateBeforePresentation?()
            guard document.isOpen, document.diskURL?.path.utf8.elementsEqual(path.utf8) == true,
                LocalHistory.store === store, LocalHistory.isEnabled
            else { throw LocalHistoryError.changed }
            try current.validateMetadata()
        }
    }

    /// Capture the committed bytes once. Refresh keeps this historical version fixed.
    func compareLastCommit(_ source: CompareSavedFileInput, encoding: FileEncoding?) async throws {
        guard windows.count + admissions < 2 else { throw CompareOpenFailure.limit }
        try Task.checkCancellation()
        try source.validate()
        let snapshot = try await lastCommitSnapshot(source.url, encoding)
        try Task.checkCancellation()
        try source.validate()
        _ = try await open(
            original: .snapshot(snapshot), modified: .document(source.parent), provenance: (.gitRevision, nil))
    }

    @objc func markCurrent(_ sender: Any?) {
        guard let editor = currentEditor() else { return }
        do { try mark(editor) } catch { report(error) }
    }
    private func visiblePair() -> (TTEditor, TTEditor)? {
        guard !CompareCommandScope.blocksWorkspace, windows.count + admissions < 2,
            let (first, second) = visibleEditors(),
            let left = EditorLifetime.document(for: first), let right = EditorLifetime.document(for: second),
            left.isOpen, right.isOpen, left !== right,
            first.byteLength <= SizePolicy.standard.comparisonText,
            second.byteLength <= SizePolicy.standard.comparisonText
        else { return nil }
        return (first, second)
    }
    @objc func compareVisibleTabs(_ sender: Any?) {
        guard let (first, second) = visiblePair() else { return }
        do {
            let original = try CompareDocumentInput(first), modified = try CompareDocumentInput(second)
            Task { [weak self] in
                guard let self else { return }
                do { _ = try await open(original: .document(original), modified: .document(modified)) } catch {
                    report(error)
                }
            }
        } catch { report(error) }
    }
    @objc func compareCurrent(_ sender: Any?) {
        guard let editor = currentEditor() else { return }
        compare(editor)
    }
    func compare(_ editor: TTEditor) {
        guard canCompare(editor).0, let marked else { return }
        do {
            let target = try CompareDocumentInput(editor)
            Task { [weak self] in
                guard let self else { return }
                do { _ = try await self.open(original: .document(marked), modified: .document(target)) } catch {
                    report(error)
                }
            }
        } catch { report(error) }
    }
    func addMainItems(to menu: NSMenu) {
        for command in CompareSourceCommand.allCases {
            menu.addItem(title: command.title, action: command.action, target: self)
        }
    }
    func addTabItems(to menu: NSMenu, editor: @escaping () -> TTEditor?) {
        menu.addItem(.separator())
        for marking in [true, false] {
            let item = menu.addItem(
                title: marking ? CompareSourceCommand.mark.title : CompareSourceCommand.compare.title,
                action: #selector(invokeTab(_:)), target: self,
                representedObject: CompareTabInvocation(mark: marking, editor: editor))
            item.isEnabled = validateMenuItem(item)
        }
    }
    @objc private func invokeTab(_ item: NSMenuItem) {
        guard validateMenuItem(item), let call = item.representedObject as? CompareTabInvocation,
            let editor = call.editor()
        else { return }
        if call.mark { do { try mark(editor) } catch { report(error) } } else { compare(editor) }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let call = item.representedObject as? CompareTabInvocation {
            if call.mark {
                return call.editor().map {
                    EditorLifetime.document(for: $0)?.isOpen == true
                        && $0.byteLength <= SizePolicy.standard.comparisonText
                } ?? false
            }
            let state = canCompare(call.editor())
            item.toolTip = state.1
            return state.0
        }

        switch item.action {
        case #selector(compareVisibleTabs(_:)): return visiblePair() != nil
        case #selector(showPicker(_:)): return windows.count + admissions < 2
        case #selector(markCurrent(_:)):
            let editor = currentEditor()
            item.toolTip =
                editor?.byteLength ?? 0 > SizePolicy.standard.comparisonText
                ? SizePolicy.standard.comparisonTextNotice : nil
            return editor != nil && editor!.byteLength <= SizePolicy.standard.comparisonText
        case #selector(compareCurrent(_:)):
            let state = canCompare(currentEditor())
            item.toolTip = state.1
            return state.0
        default: return CompareController.key?.validateMenuItem(item) ?? false
        }
    }
}

/// Finder selection order is not a statement of which file came first. Keep
/// the decision inside Compare command scope. DS-42–44, DS-70–74, DS-106–107.
@MainActor private final class FinderComparisonReview: NSWindowController, CompareWindowScope {
    private let form: FormPanel
    private let original = NSTextField(labelWithString: "")
    private let modified = NSTextField(labelWithString: "")
    private var left: URL
    private var right: URL
    private var accepted = false

    init(left: URL, right: URL) {
        self.left = left
        self.right = right
        let panel = FormPanel(
            title: "Compare Finder Files", identifier: "compare.finder", size: NSSize(width: 610, height: 246))
        form = panel
        super.init(window: panel.window)
        panel.window.delegate = panel
        panel.window.contentMinSize = NSSize(width: 460, height: 230)
        panel.window.listedInWindowMenu = true
        panel.note("Compare the saved text on disk. Neither file nor any unsaved edits will change.")
        for (label, side) in [(original, "Left (Original)"), (modified, "Right (Modified)")] {
            panel.add(NSTextField(labelWithString: side))
            label.usesSingleLineMode = true
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            panel.add(label)
        }
        updateLabels()
        let swap = panel.button("Swap", identifier: "compare.finder.swap") { [weak self] in
            guard let self else { return }
            (self.left, self.right) = (self.right, self.left)
            self.updateLabels()
            Announce.say("Swapped files. Left is \(self.left.path). Right is \(self.right.path).", from: self.window)
        }
        let cancel = panel.button("Cancel", identifier: "compare.finder.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        let compare = panel.button("Compare", identifier: "compare.finder.compare") { [weak self] in
            self?.accepted = true
            self?.form.close()
        }
        compare.keyEquivalent = "\r"
        panel.window.initialFirstResponder = swap
        panel.cycleTab(through: [swap, cancel, compare])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateLabels() {
        for (label, side, url) in [(original, "Left", left), (modified, "Right", right)] {
            label.stringValue = url.path
            label.toolTip = url.path
            label.setAccessibilityLabel("\(side) file, \(url.path)")
        }
    }

    func choose() async throws -> (URL, URL) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                form.onClose = { continuation.resume() }
                form.show()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.form.close() }
        }
        guard accepted, !Task.isCancelled else { throw CancellationError() }
        return (left, right)
    }
}
