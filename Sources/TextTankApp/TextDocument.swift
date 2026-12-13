import TextTankCore
import EditorBridge
import NativeSearch
import AppKit
import UniformTypeIdentifiers

/// The Objective-C name is fixed, so `NSDocumentClass` in Info.plist does not depend on the
/// name of the Swift module.
@objc(TextDocument) final class TextDocument: NSDocument {
    let runtimeID = DocumentID()
    let historyPositions = NSHashTable<HistoryPosition>.weakObjects()
    func historyName(at byte: Int) -> String? {
        guard structureMap != nil else { return nil }
        if structureGrammar == "csv" && EditorServices.current?.settings?.value.csvFirstRowAsHeadings == false {
            return nil
        }
        return structure.historyName(at: byte)
    }
    var bulkReceipt: BulkChangeReceipt?
    weak var languageDocument: LanguageServerDocument?
    weak var activeSpeech: SelectionSpeech?
    var liveSpelling: LiveSpelling?
    var proofreading = Proofreading() {
        didSet {
            if oldValue.generation != proofreading.generation {
                activeSpeech?.stop()
                liveSpelling?.schedule(self)
            }
        }
    }
    lazy var spellingService: SpellingService = NativeSpellingService()
    private(set) var loadEpoch: UInt = 0 {
        didSet {
            activeSpeech?.stop()
            proofreading.clearPassages()
            liveSpelling?.schedule(self)
            EditorServices.current?.compare?.cancelEarlierVersions(for: runtimeID)
        }
    }
    private(set) var isClosed = false
    private var projectStyleRead: Task<Void, Never>?
    private var styleRequest = UUID()
    private var projectStyle = EditorConfig()
    private var previousIndentation: (width: Int, useTabs: Bool)?
    private var previousEnding: TTLineEndingMode?
    private(set) var choseIndentation = false
    var choseLineEnding = false

    /// Explicit choices in the status menu belong to this open document and take precedence.
    func choseDocumentIndentation() {
        choseIndentation = true
        editor.setIndentationColumns(0)
    }
    var usesProjectIndentation: Bool {
        choseIndentation || projectStyle.useTabs != nil || projectStyle.tabWidth != nil
            || projectStyle.indentSize != nil
    }
    private func readProjectStyle() {
        guard isOpen else { return }
        projectStyleRead?.cancel()
        let request = UUID(), epoch = loadEpoch
        styleRequest = request
        guard let url = fileURL else {
            applyProjectStyle(EditorConfig())
            return
        }
        projectStyleRead = Task.detached(priority: .utility) { [weak self] in
            let style = EditorConfig.read(for: url)
            guard !Task.isCancelled else { return }
            await self?.receiveProjectStyle(style, request: request, for: url, epoch: epoch)
        }
    }
    @MainActor private func receiveProjectStyle(_ style: EditorConfig, request: UUID, for url: URL, epoch: UInt) {
        guard isOpen, styleRequest == request, url == fileURL, epoch == loadEpoch else { return }
        applyProjectStyle(style)
        projectStyleRead = nil
    }
    private func applyProjectStyle(_ style: EditorConfig) {
        projectStyle = style
        if !choseIndentation {
            if style.useTabs != nil || style.tabWidth != nil || style.indentSize != nil {
                let info = editor.statusInfo
                let fallback = previousIndentation ?? (width: info.tabWidth, useTabs: info.useTabs)
                previousIndentation = fallback
                applyProjectIndentationDefaults(EditorServices.current?.settings?.value)
            } else if let previousIndentation {
                let defaults = EditorServices.current?.settings?.value
                editor.configureTabWidth(
                    defaults?.tabWidth ?? previousIndentation.width,
                    useTabs: defaults?.useTabs ?? previousIndentation.useTabs)
                editor.setIndentationColumns(0)
                self.previousIndentation = nil
            }
        }
        if !choseLineEnding {
            if let ending = style.lineEnding {
                previousEnding = previousEnding ?? editor.statusInfo.eol
                editor.setLineEndingMode(ending.nativeMode)
            } else if let previousEnding {
                editor.setLineEndingMode(previousEnding)
                self.previousEnding = nil
            }
        }
    }
    func applyProjectIndentationDefaults(_ defaults: EditorSettings?) {
        guard !choseIndentation, let previousIndentation else { return }
        editor.configureTabWidth(
            projectStyle.tabWidth ?? projectStyle.indentSize ?? defaults?.tabWidth ?? previousIndentation.width,
            useTabs: projectStyle.useTabs ?? defaults?.useTabs ?? previousIndentation.useTabs)
        editor.setIndentationColumns(projectStyle.indentSize ?? 0)
    }
    private var opened = false
    var isOpen: Bool { opened && !isClosed }
    var presentations: [EditorWindowController] {
        windowControllers.compactMap { $0 as? EditorWindowController }.filter { !$0.isRetired }
    }
    var presentation: EditorWindowController? {
        guard let first = presentations.first else { return nil }
        return first.host.presentation(for: runtimeID) ?? first
    }
    private var lastSaveConflict: SavedVersionDecision?
    private var tabClosePending = false
    override var windowForSheet: NSWindow? { isClosed ? nil : presentation?.hostWindow }
    private func revealForNativeAction() {
        guard !isClosed else { return }
        if presentation == nil { makeWindowControllers() }
        if let presentation { presentation.host.activate(presentation, explicit: false) }
    }
    override func canClose(
        withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?
    ) {
        revealForNativeAction()
        super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }
    override func willPresentError(_ error: Error) -> Error {
        let presented = super.willPresentError(error) as NSError
        // NSDocument wraps a write failure in a generic “could not be saved” description.
        // Keep its file context while presenting the verified restriction to the person saving.
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey]
        if let restriction = underlying as? FileWriteRestriction ?? error as? FileWriteRestriction {
            var info = presented.userInfo
            info[NSLocalizedDescriptionKey] = restriction.errorDescription
            info[NSLocalizedRecoverySuggestionErrorKey] = restriction.recoverySuggestion
            return NSError(domain: presented.domain, code: presented.code, userInfo: info)
        }
        guard let conflict = lastSaveConflict,
            (error as NSError).userInfo[DocumentActionError.saveConflictAttemptKey] as? String == conflict.id.uuidString
        else { return presented }
        let options = conflict.recoveryOptions()
        guard options.count > 1 else { return presented }
        var info = presented.userInfo
        info[NSLocalizedDescriptionKey] = "The file changed outside TextTank."
        info[NSLocalizedRecoveryOptionsErrorKey] = options
        info[NSLocalizedRecoverySuggestionErrorKey] =
            conflict.offeredKeepBoth
            ? "Keep Both opens the version on disk as a separate unsaved document. Your edits stay here. The file on disk stays unchanged."
            : "Compare the file with your edits, or use Save As to keep a separate copy."
        info[NSRecoveryAttempterErrorKey] = conflict
        return NSError(domain: presented.domain, code: presented.code, userInfo: info)
    }
    override func save(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        revealForNativeAction()
        // AppKit asks whether to overwrite before it calls writeSafely. A proved
        // byte conflict already prevents TextTank from writing this saved document.
        if let window = windowForSheet, window.attachedSheet == nil, let conflict = conflictForSaveCommand() {
            presentError(conflict, modalFor: window, delegate: nil, didPresent: nil, contextInfo: nil)
            return
        }
        super.save(sender)
    }
    private func conflictForSaveCommand() -> DocumentActionError? {
        guard isDocumentEdited, let url = diskURL, let diskDigest,
            presentation?.host.tabCommands.isBusy != true,
            EditorServices.current?.compare?.hasSavedSource(self) == true
        else { return nil }
        let limit = SizePolicy.standard.comparisonText
        guard let identity = try? WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: limit),
            identity != diskSignature,
            let sample = try? WorkspaceStore.sample(ofRegularFileAt: url, maximumBytes: limit, matching: identity)
        else { return nil }
        guard sample.digest != diskDigest else {
            diskSignature = sample.signature
            return nil
        }
        return saveConflict(at: url, sample: sample)
    }
    private func saveConflict(at url: URL, sample: FileSample?) -> DocumentActionError {
        let decision = SavedVersionDecision(self, at: url, observed: sample?.readIdentity, digest: sample?.digest)
        lastSaveConflict = decision
        return .diskChanged(decision.id)
    }
    override func saveAs(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        revealForNativeAction()
        super.saveAs(sender)
    }
    override func revertToSaved(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        revealForNativeAction()
        super.revertToSaved(sender)
    }
    override func runPageLayout(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        revealForNativeAction()
        super.runPageLayout(sender)
    }
    func requestTabClose(_ sender: Any?) {
        guard isOpen, !tabClosePending else { return }
        tabClosePending = true
        // An injected single-close decision stands in for the review sheet.
        if isDocumentEdited, let commands = presentation?.host.tabCommands,
            let decide = commands.singleCloseDecisionHandler
        {
            decide(TabClosePrompt(documentID: runtimeID, name: displayName, tabCount: 1)) { [weak self] decision in
                guard let self else { return }
                self.tabClosePending = false
                guard self.isOpen else { return }
                switch decision {
                case .cancel: break
                case .discard: self.close()
                case .save:
                    let saved: @MainActor (Error?) -> Void = { [weak self] error in
                        if let self, error == nil, self.isOpen, !self.isDocumentEdited { self.close() }
                    }
                    if let save = commands.saveHandler {
                        save(self, saved)
                    } else {
                        TabSaveReply.save(self, completion: saved)
                    }
                }
            }
            return
        }
        if isDocumentEdited, let url = diskURL, let window = windowForSheet, window.attachedSheet == nil,
            EditorServices.current?.compare?.canCompareSaved(self) == true
        {
            let decision = SavedVersionDecision(self, at: url)
            if decision.allowsComparison {
                reviewSingleTabClose(decision, in: window)
                return
            }
        }
        canClose(
            withDelegate: self, shouldClose: #selector(tabCloseReviewed(_:shouldClose:contextInfo:)), contextInfo: nil)
    }
    /// Only the last view of one explicitly closed tab uses this review. AppKit owns
    /// application quit; the existing bulk tab command collects its own separate decisions.
    private func reviewSingleTabClose(_ decision: SavedVersionDecision, in window: NSWindow) {
        let alert = TTAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: "Save changes to “%@” before closing?", displayName)
        alert.informativeText = "Review Changes keeps this document open and compares your edits with the saved file."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel", role: .cancel)
        alert.addButton(withTitle: "Review Changes…")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.tabClosePending = false
            guard decision.isCurrent, EditorServices.current?.reviewingTermination() != true else { return }
            switch TTAlert.Result(response) {
            case .button(0):
                self.tabClosePending = true
                TabSaveReply.save(self) { [weak self] error in
                    guard let self else { return }
                    self.tabClosePending = false
                    if error == nil, decision.sameEditorState, !self.isDocumentEdited, !self.hasUnsavedState,
                        EditorServices.current?.reviewingTermination() != true
                    {
                        self.close()
                    }
                }
            case .button(1):
                if decision.diskStillMatches {
                    self.close()
                } else {
                    self.presentation?.showTransientStatus(
                        "The saved file changed during review. The document remains open.")
                }
            case .button(3):
                decision.compareAfterDismissal()
            default: break
            }
        }
    }
    @objc private func tabCloseReviewed(
        _ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?
    ) {
        tabClosePending = false
        if shouldClose, document === self, isOpen { close() }
    }
    override var displayName: String! { didSet { presentation?.host.metadataChanged() } }
    /// The type name used where a document has none of its own. Reading ignores the type.
    nonisolated static let plainTextType = "public.plain-text"
    /// No File Format pop-up in the Save panel. Every content type in Info.plist is a writable
    /// type and nearly all are named "Plain Text"; choosing one would only switch the type name
    /// and, for some, add that type's extension. The text is written the same way for all.
    override var shouldRunSavePanelWithAccessoryView: Bool { false }
    static let recovery = RecoveryStore(directory: AppStorage.url(.recovery))
    private(set) var recoveryID = UUID()
    /// Offset for recovery metadata changes; adding the editor revision gives the store revision.
    private(set) var recoveryBase: UInt64 = 0
    /// One notice per app session about repeated recovery-write failures.
    static var recoveryFailureNoticeShown = false
    private var recoveryFailures = RecoveryFailureTracker()
    /// The failure of the most recent recovery write or cleanup; nil after a success.
    private(set) var lastRecoveryError: Error?
    private var recoveryTimer: Timer?
    private var recoveryDeadlineTimer: Timer?
    private let recoveryWriter = RecoveryWriter()
    /// One immutable capture can be preparing. A timer that fires meanwhile requests one fresh
    /// capture after preparation, without copying bytes or waiting for validation or disk I/O.
    private var preparingRecoveryGeneration: Int?
    private var deferredRecoveryCapture = false
    /// Invalidates completion callbacks whenever recovery is rescheduled, flushed or closed.
    private var recoveryGeneration = 0
    /// Terminal once close starts: no timer or late completion may enqueue another copy.
    private var recoveryClosed = false
    var dependencies: DocumentDependencies
    private var recoveryBurstStart: TimeInterval?
    private var scheduledDeadline: TimeInterval?
    static func automaticRecoveryScale(byteCount: Int) -> Double? {
        let limits = SizePolicy.standard
        switch byteCount {
        case ...limits.recoverySmall: return 1
        case ...limits.recoveryMedium: return 2
        case ...limits.recoveryLarge: return 4
        case ...limits.automaticRecovery: return 8
        default: return nil
        }
    }
    var automaticRecoveryPaused: Bool { Self.automaticRecoveryScale(byteCount: editor.byteLength) == nil }
    var compactPausedRecoveryStatus: String? {
        guard automaticRecoveryPaused else { return nil }
        return shouldKeepRecoveryCopy
            ? "Recovery paused · Save" : (fileURL == nil ? "Recovery paused" : "Saved · Recovery paused")
    }
    private(set) var editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    /// Encoding/BOM checkpoint paired with the save point from the latest completed read or save.
    private(set) var savedFormat = FileFormat(encoding: .utf8, bom: false)
    var format = FileFormat(encoding: .utf8, bom: false) {
        didSet {
            if !loading && format != oldValue {
                cancelRelocation()
                recoveryBase += 1
                updateChangeCount(hasUnsavedState ? .changeDone : .changeCleared)
            }
        }
    }
    /// SHA-256 of the bytes last read or saved. No copy of the file is kept.
    private var diskDigest: String?
    private(set) var diskReadIdentity: FileSignature?
    var checkingFileLocation = false
    private var relocation: DocumentRelocation?
    private var adoptingLocation: URL?
    var hasPendingRelocation: Bool { relocation != nil }
    var canChangeLocation: Bool {
        isOpen && fileURL?.isFileURL == true && diskURL != nil && diskReadIdentity != nil && diskDigest != nil
            && !isHeldForQuit && !quitCloseDeferred && !Self.quitIsCertain && !tabClosePending
            && EditorServices.current?.reviewingTermination() != true
            && preparingSave == nil && savePayload == nil && relocation == nil
            && (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true
    }
    func cancelRelocation() { relocation?.cancel() }

    func changeLocation(from old: URL, to destination: URL, completion: @escaping (String?) -> Void) {
        guard canChangeLocation, let original = fileURL, diskURL == old, let diskReadIdentity, let diskDigest else {
            completion("The document is busy. Try again when it finishes.")
            return
        }
        let job = DocumentRelocation(
            document: self, source: old, destination: destination, identity: diskReadIdentity, digest: diskDigest)
        relocation = job
        EditorServices.current?.compare?.cancelEarlierVersions(for: runtimeID)
        Task { @MainActor in
            defer { relocation = nil }
            do {
                let identity = try await job.run()
                // Once the exclusive move commits, cancellation can no longer undo it.
                guard isOpen, diskURL == old || diskURL == destination else {
                    completion("The file moved to “\(destination.path)”. Check its location in Finder.")
                    return
                }
                adoptVerifiedLocation(destination, identity: identity, original: original, previousDiskURL: old)
                MovedLinks.record(self, from: old, to: destination)
                completion(nil)
            } catch is CancellationError {
                completion("Move cancelled. The file stayed in its original folder.")
            } catch {
                completion(error.localizedDescription)
            }
        }
    }
    /// The filesystem move or explicit Locate has already succeeded. Neither path reloads the editor.
    func adoptVerifiedLocation(_ destination: URL, identity: FileSignature, original: URL, previousDiskURL: URL) {
        diskReadIdentity = identity
        diskSignature = nil
        adoptingLocation = destination
        fileURL = destination
        adoptingLocation = nil
        rescheduleRecovery()
        refreshGitChanges()
        let host = presentation?.host
        host?.visitHistory.relocated(from: original, to: destination)
        host?.metadataChanged()
        presentations.forEach { $0.refreshStatusDetails(for: self) }
        let browser = EditorServices.current?.workspaceBrowser
        if AppStorage.permitsLegacyDefaults && browser?.allowsRecent(destination) == true {
            NSDocumentController.shared.noteNewRecentDocumentURL(destination)
        }
        do {
            try browser?.recordRecent(destination, replacing: original)
            presentation?.showTransientStatus("File location updated to “\(destination.path)”.")
        } catch {
            presentation?.showTransientStatus("File location updated. Recent Files couldn’t be updated.")
        }
        browser?.relocated(self, from: previousDiskURL, to: destination)
    }

    /// Settled metadata of a file known to hold those bytes, when there is one. While the file
    /// still has exactly this metadata it need not be read again; nil means read and hash.
    private var diskSignature: FileSignature?
    /// A sample taken by a caller that read the bytes through its own descriptor.
    private var capturedSample: FileSample?
    lazy var externalFile = ExternalFileObservation(document: self)
    var savedDiskSample: FileSample? { diskDigest.map { FileSample(digest: $0, signature: diskSignature) } }
    /// Used only after a renewed comparison with the visible notice's file, bytes and editor state.
    func acceptExternalRead(_ read: CapturedFileRead, from url: URL) throws {
        try self.read(
            captured: read.data, sample: read.sample, from: url, ofType: fileType ?? Self.plainTextType,
            as: revertEncoding)
        fileModificationDate = read.modificationDate
        updateChangeCount(.changeCleared)
        flushRecovery()
    }

    func externalNoticeChanged() {
        NotificationCenter.default.post(name: .textTankExternalNoticesDidChange, object: self)
        showSaveState(recoveryCopyKept: recoveryCopyKept)
        for p in presentations { p.configureExternalReload() }
        presentation?.host.metadataChanged()
        if let notice = externalFile.notice, lastRecoveryError == nil, let visible = presentation,
            visible.isActiveTab, visible.isPresented, visible.hostWindow?.isKeyWindow == true
        {
            Announce.say(notice, from: visible.hostWindow)
        }
    }

    /// Immutable bytes captured before a coordinated write; only data(ofType:) reads them during that write.
    private var savePayload: Data?
    private var preparingSave: Task<SaveContents, Error>?
    private var saveProgress: (id: UUID, filename: String)?
    private var savePanel: DocumentProgressPanel?

    func refreshSaveProgressPanel() {
        guard let saveProgress, !isClosed, presentation?.host.isInFocusMode == true,
            StatusOperationCenter.shared.isRevealed(saveProgress.id)
        else {
            savePanel?.orderOut(nil)
            savePanel = nil
            return
        }
        guard savePanel == nil else { return }
        let panel = DocumentProgressPanel(
            title: String(format: Strings.text("save.progress.title", "Saving “%@”"), saveProgress.filename),
            progressLabel: "Preparing the document to save", cancelLabel: "Cancel saving the document",
            target: self, cancelAction: #selector(cancelSavePreparation))
        savePanel = panel
        panel.indicator.isIndeterminate = true
        panel.indicator.startAnimation(nil)
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func cancelSavePreparation() { preparingSave?.cancel() }

    private var preparedSave: (SaveSource, SaveContents)?
    private struct SaveSource: Equatable, Sendable {
        let url: URL
        let original: URL?
        let epoch: UInt
        let revision: UInt
        let format: FileFormat
        let ending: LineEnding
        let manualEnding: Bool
        let useProject: Bool
    }
    private struct SaveContents: Sendable {
        let diskBytes: Data
        let edits: ProjectWhitespaceEdits?
        var stagedNewCopy: PreparedPrivateFile?
    }
    /// False if edits arrived during a save, so Scintilla's save point no longer identifies the disk bytes.
    private var savepointMatchesDisk = true
    /// Ordinary dirty state shared by editor-change and format-change callbacks.
    var hasUnsavedState: Bool { editor.modified || format != savedFormat || !savepointMatchesDisk }
    /// Recovery also keeps an untouched restored document: its framework dirty flag is independent
    /// of the freshly loaded editor's save point and format checkpoint. Keep this broader rule distinct.
    private var shouldKeepRecoveryCopy: Bool {
        super.isDocumentEdited || editor.modified || format != savedFormat
    }
    /// DS-D9: the recovery revision whose copy a quit has written, confirmed on storage and read
    /// back. While it is set the document answers "not edited" to AppKit, so the quit review
    /// neither counts nor asks about it; the tab and the recovery copy are unaffected.
    private var quitHold: UInt64?
    nonisolated private let quitHoldFlag = QuitHoldFlag()
    var isHeldForQuit: Bool { quitHold != nil }
    /// AppKit's quit review closes each document as soon as it is clean, saved or discarded,
    /// while the person can still press Cancel on a later document's review. Until the quit is
    /// certain such a close is only noted: the document leaves the list of open documents and
    /// nothing else changes, so its tab, text, selection and Undo history are as they were. It
    /// is really closed once the quit is certain, or registered again when the quit is cancelled.
    private(set) var quitCloseDeferred = false
    private(set) static var deferredQuitCloses: [TextDocument] = []
    /// Set by the application delegate only while it closes everything for a quit that is certain.
    static var quitIsCertain = false
    /// The quit was cancelled: every document whose close was only noted is open again.
    static func cancelDeferredQuitCloses() {
        let deferred = deferredQuitCloses
        deferredQuitCloses = []
        for document in deferred where document.quitCloseDeferred {
            document.quitCloseDeferred = false
            if !document.isClosed, !NSDocumentController.shared.documents.contains(document) {
                NSDocumentController.shared.addDocument(document)
            }
        }
    }
    /// The quit is certain: the noted closes are handed back to be carried out.
    static func takeDeferredQuitCloses() -> [TextDocument] {
        defer { deferredQuitCloses = [] }
        return deferredQuitCloses
    }
    /// A document with unsaved text, including while AppKit sees it as held for Quit.
    var hasEditsForQuit: Bool { isOpen && super.isDocumentEdited }
    var keptFileRecord: LastSessionLayout.KeptFile? {
        guard let revision = quitHold, let diskURL, let diskReadIdentity, let diskDigest else { return nil }
        return .init(
            revision: revision, originalDigest: diskDigest, canonicalPath: diskURL.path,
            signature: diskReadIdentity, language: languageIdentifier,
            lineEnding: editor.statusInfo.eol.lineEnding.rawValue, structureChoice: savedStructureChoice)
    }
    var isEditedUntitled: Bool { isOpen && fileURL == nil && super.isDocumentEdited }
    override var isDocumentEdited: Bool { !quitHoldFlag.get() && super.isDocumentEdited }
    /// Writes this edited document's recovery copy now, waits for it to reach storage
    /// and reads it back (length, SHA-256 and bytes). True only when all of that succeeded for
    /// the text as it is at this moment; the quit may then go on without asking about it.
    /// False leaves the document edited and unheld, so the ordinary review asks.
    @discardableResult func holdForQuit(confirmExisting: Bool = false) -> Bool {
        let currentHold = quitHold == recoveryRevision
        if currentHold && !confirmExisting { return true }
        // An earlier hold stays in force until a newer copy is verified: its copy is the only
        // one known to be good, and nothing may remove it while this attempt can still fail.
        let earlier = quitHold
        guard (hasEditsForQuit || currentHold), !recoveryClosed, !automaticRecoveryPaused,
            fileURL == nil || (diskURL != nil && diskReadIdentity != nil && diskDigest != nil)
        else {
            return false
        }
        cancelRecoveryTimers()
        recoveryGeneration += 1
        preparingRecoveryGeneration = nil
        deferredRecoveryCapture = false
        let store = Self.recovery, revision = recoveryRevision, fault = dependencies.beforeQuitHold
        do {
            let snapshot = try RecoverySnapshot(
                id: recoveryID, text: Self.capturedText(from: editor.checkedUTF8Data), format: format,
                originalURL: fileURL?.absoluteString ?? recoveredOriginalURL, revision: revision,
                diskCopyName: fileURL == nil ? diskCopyName : nil)
            try recoveryWriter.finish {
                if !currentHold {
                    try fault?()
                    try store.save(snapshot)
                }
                try store.confirm(snapshot)
            }
            lastRecoveryError = nil
            recoveryFailures.recordSuccess()
            recoveryCopyKept = true
            quitHold = revision
            quitHoldFlag.set(true)
            return true
        } catch {
            // No sheet here: the review that follows asks about this document by name. With an
            // earlier hold the document stays held at that revision; the caller sees false and
            // must not let the quit go on.
            if let earlier {
                quitHold = earlier
                quitHoldFlag.set(true)
            }
            lastRecoveryError = error
            recoveryCopyKept = false
            showRecoveryFailure(error)
            NSLog(
                "TextTank: document %@ could not be kept for quit: %@", recoveryID.uuidString,
                error.localizedDescription)
            return false
        }
    }
    /// The quit was cancelled, or the copy could not be confirmed: the document is edited again.
    func releaseQuitHold() {
        guard quitHold != nil else { return }
        quitHold = nil
        quitHoldFlag.set(false)
        // The tab, the title bar and the status row asked while the hold answered "not edited".
        presentation?.host.metadataChanged()
        presentations.forEach { $0.refreshStatusDetails() }
        showSaveState(recoveryCopyKept: recoveryCopyKept)
    }
    /// The document was saved under a name while a quit held it: it is a file now, and the
    /// recovery copy is no longer the document.
    private func dropQuitHoldForSavedFile() {
        guard quitHold != nil else { return }
        quitHold = nil
        quitHoldFlag.set(false)
    }
    private var recoveryRevision: UInt64 { recoveryBase + UInt64(editor.revision) }
    var hasSettledDiskSignature: Bool { diskSignature != nil }
    var originalDiskFingerprint: String? { diskDigest }
    let gitChanges = DocumentGitChanges()
    func refreshGitChanges() { gitChanges.refresh(self) }
    private let structure = DocumentStructure()
    private var detectsStructureByFilename = true
    private var restoredStructureFilename: String?
    var savedStructureChoice: SessionDocument.StructureChoice {
        .init(usesFilename: detectsStructureByFilename, filename: fileURL == nil ? restoredStructureFilename : nil)
    }
    func restoreStructureChoice(_ choice: SessionDocument.StructureChoice?, originalURL: URL?) {
        // Restored sessions make independent untitled copies. Use only the stored basename.
        restoredStructureFilename =
            choice?.filename.map { ($0 as NSString).lastPathComponent } ?? originalURL?.lastPathComponent
        // Old sessions recorded a language, but did not distinguish fallback from a manual choice.
        detectsStructureByFilename = choice?.usesFilename ?? false
        refreshStructure(reset: true)
    }
    var markdownHeadings: [MarkdownHeading] { structureMap == nil ? [] : structure.headings }
    var structureGrammar: String? { structure.grammar }
    var declarationLocations: [DeclarationLocation] { structureMap == nil ? [] : structure.locations }
    var structureMap: TTStructureSnapshot? { structure.map(for: editor) }
    func observeProseIndex(_ update: (() -> Void)?) { structure.onProseIndex = update }
    func observeOutlineIndex(_ update: ((TTStructureSnapshot, Data) -> Void)?) {
        structure.onPublish = update
    }
    private func refreshStructure(reset: Bool = false) {
        guard !isClosed, deferredLargeFileLanguage == nil else {
            editor.applyStructureFolds(nil)
            structure.stop()
            liveSpelling?.schedule(self)
            return
        }
        let filename = fileURL?.lastPathComponent ?? restoredStructureFilename
        let languages = EditorServices.current?.languages
        let profile: String
        if detectsStructureByFilename, languageIdentifier == LanguageProfile.plainTextID, let filename {
            profile = languages?.detect(filename: filename, text: "") ?? languageIdentifier
        } else {
            profile = languageIdentifier
        }
        let grammar =
            languages?.profile(identifier: profile)?.udl == nil
            ? DocumentStructure.grammar(profile: profile, filename: filename, detectByName: detectsStructureByFilename)
            : nil
        if grammar != nil, detectsStructureByFilename, languageIdentifier == LanguageProfile.plainTextID,
            reset || structure.grammar != grammar
        {
            // A filename-only grammar has no native profile to install the document lexer
            // or its view colors. Use the plain profile as its base without changing the saved choice.
            _ = languages?.applyToDocument(identifier: LanguageProfile.plainTextID, through: editor)
        }
        structure.configure(grammar, editor: editor, reset: reset)
        liveSpelling?.schedule(self)
    }
    private(set) var languageIdentifier = LanguageProfile.plainTextID { didSet { languageResolved = true } }
    /// State notification after LanguageController already installed the lexer and view styles.
    /// Never applies a profile again: menu/style callbacks use this path.
    private(set) var deferredLargeFileLanguage: String?
    func noteAppliedLanguage(_ identifier: String) {
        if languageIdentifier != identifier { languageDocument?.close() }
        languageIdentifier = identifier
        deferredLargeFileLanguage = nil
        detectsStructureByFilename = false
        refreshStructure()
        // The language decides whether the document has a preview, and which.
        presentations.forEach { $0.previewKindMayHaveChanged() }
    }
    func enableLargeFileEditing() {
        guard let identifier = deferredLargeFileLanguage else { return }
        let automatic = detectsStructureByFilename
        if identifier == LanguageProfile.plainTextID {
            usePlainTextLanguage()
        } else if !applyLanguage(identifier, using: EditorServices.current?.languages) {
            presentations.forEach { $0.showUnavailableLanguage() }
            return
        }
        detectsStructureByFilename = automatic
        refreshStructure()
        for view in presentations.flatMap(\.views) {
            view.wrap = EditorServices.current?.settings?.value.wrap ?? false
            // Out of large-file mode the document follows View > Show > Change Bars like any other.
            view.changeBarsVisible = EditorServices.current?.settings?.value.changeBarsEnabled ?? false
        }
        presentations.forEach { $0.refreshStatusDetails() }
    }
    /// Explicit document-level language intent for loads/restores; metadata changes only after success.
    @discardableResult func applyLanguage(_ identifier: String, using controller: LanguageController?) -> Bool {
        guard let controller, controller.applyToDocument(identifier: identifier, through: editor) else { return false }
        noteAppliedLanguage(identifier)
        return true
    }
    func usePlainTextLanguage() {
        noteAppliedLanguage(LanguageProfile.plainTextID)
        editor.setLanguage("null")
    }
    /// False until the first load has chosen a language, or the person or a restored session has.
    /// Reload and Revert then keep that choice instead of detecting again.
    private var languageResolved = false
    /// Status-line text for a recovered draft: what it is a draft of and when it was written.
    /// Cleared when the draft is saved under a name of its own.
    private(set) var recoveredOrigin: String?
    private var recoveredOriginalURL: String?
    private var diskCopyName: String?
    private func labelDiskCopy(_ name: String) {
        let label = RecoverySnapshot.validDiskCopyName(name) ? name : "Document"
        diskCopyName = label
        displayName = "Disk Copy — " + label
    }
    /// Suppresses ordinary edit/recovery callbacks while a read or restore establishes its checkpoints.
    private var loading = false
    /// A transient decoder override for one read; nil keeps automatic detection.
    private var openEncoding: FileEncoding?
    /// Explicit interpretation of the last successful disk baseline, independent of unsaved conversion.
    private(set) var revertEncoding: FileEncoding?
    private var readingURL: URL?
    /// A snapshot records the file it belongs to. A moved or renamed file is new snapshot
    /// metadata at the same text revision, so it needs a later recovery revision.
    ///
    /// While an in-place save is inside NSDocument, the getter answers with the resolved
    /// location being written. NSDocument's safe save replaces the item at `fileURL`, not at the
    /// URL it is handed: with a link as `fileURL` it fails, and with the two differing it can
    /// remove the original and then fail. Answering with the destination keeps them equal.
    /// Only the main thread, which does the write, is answered that way: NSDocument also reads
    /// `fileURL` from its file-presenter queue, and every other thread keeps the opened path.
    /// `inPlaceWriteURL` is therefore read and written on the main thread alone.
    override var fileURL: URL? {
        get {
            // File-presenter reads must never wait for main, which can be waiting for them.
            if Thread.isMainThread {
                if let destination = MainActor.assumeIsolated({ inPlaceWriteURL }) { return destination }
            }
            return super.fileURL
        }
        set {
            let oldValue = super.fileURL
            super.fileURL = newValue
            guard newValue != oldValue else { return }
            let movedFrom = diskLocation.get()
            // A coordinated destination is already canonical. Do not follow a replacement
            // symlink installed between the worker's commit and this main-actor adoption.
            if Thread.isMainThread, let newValue, MainActor.assumeIsolated({ adoptingLocation == newValue }) {
                diskLocation.set(newValue)
            } else {
                diskLocation.set(newValue.map(Self.canonicalDiskURL))
            }
            let movedTo = diskLocation.get()
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.languageDocument?.close()
                    EditorServices.current?.compare?.cancelEarlierVersions(for: runtimeID)
                    LocalHistory.fileURLChanged(from: movedFrom, to: movedTo)
                    readProjectStyle()
                    if newValue != nil { dropQuitHoldForSavedFile() }
                    recoveryBase += 1
                    externalFile.invalidate()
                    // Only the existing main-thread setter route clears the recovered label.
                    recoveredOrigin = nil
                    recoveredOriginalURL = nil
                    diskCopyName = nil
                    refreshStructure()
                    // So does the file's extension, and its folder decides what a page may load.
                    presentations.forEach { $0.previewKindMayHaveChanged() }
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.languageDocument?.close()
                    if let self { EditorServices.current?.compare?.cancelEarlierVersions(for: self.runtimeID) }
                    LocalHistory.fileURLChanged(from: movedFrom, to: movedTo)
                    self?.readProjectStyle()
                    self?.recoveryBase += 1
                    self?.externalFile.invalidate()
                    self?.refreshStructure()
                    self?.presentations.forEach { $0.previewKindMayHaveChanged() }
                }
            }
        }
    }
    /// Where the file really is: `fileURL` with symbolic links resolved once, when `fileURL` is
    /// set. The no-follow reads and the in-place write use it, so a document reached through a
    /// link can be checked and saved, and a link swapped in later is still refused because this
    /// is not resolved again. `fileURL` itself keeps the path the person opened.
    nonisolated private let diskLocation = DocumentDiskLocation()
    nonisolated var diskURL: URL? { diskLocation.get() }
    private var inPlaceWriteURL: URL?
    /// realpath(3) of the file; for a name that does not exist yet, of its folder. Falls back
    /// to the URL as given.
    nonisolated static func canonicalDiskURL(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        func resolved(_ path: String) -> String? {
            guard let pointer = realpath(path, nil) else { return nil }
            defer { free(pointer) }
            return String(cString: pointer)
        }
        if let path = resolved(url.path) { return URL(fileURLWithPath: path, isDirectory: false) }
        if let folder = resolved(url.deletingLastPathComponent().path) {
            return URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(
                url.lastPathComponent, isDirectory: false)
        }
        return url
    }
    /// Runs a no-follow read of the document's own file at its resolved location. ELOOP and
    /// ENOTDIR mean the resolved path has since become a link, or its folder is no longer a
    /// real folder.
    private func onDiskFile<T>(_ read: (URL) throws -> T) throws -> T {
        guard let url = diskURL else {
            throw DocumentActionError.notSaved
        }
        do { return try read(url) } catch let error as POSIXError
            where error.code == .ELOOP || error.code == .ENOTDIR
        {
            throw DocumentActionError.unsafeDiskPath(url, underlying: error)
        }
    }
    enum DiskState: Equatable {
        case unchanged, changed, missing
        var alertText: (title: String, detail: String) {
            let title: String
            switch self {
            case .unchanged: title = "File is unchanged"
            case .missing: title = "File is missing"
            case .changed: title = "File changed outside TextTank"
            }
            if self == .missing {
                return (title, "Your edits are here. Save recreates the file at its original location.")
            }
            let detail =
                self == .unchanged
                ? "The on-disk bytes match the last read or save."
                : "Your editor contents are preserved. Use Save As to keep your edits, or Revert to Saved to reload the disk version."
            return (title: title, detail: detail)
        }
    }
    func diskState() throws -> DiskState {
        try diskState(trustingSettledMetadata: false)
    }
    /// The state of the document's own file at its resolved location. An explicit check always
    /// hashes the file, in steps, without holding it in memory. A save may instead trust settled
    /// metadata that is unchanged since the bytes were last read: that is the file last read.
    /// Right after a save the metadata is too new to rely on, so the hash still runs.
    private func diskState(trustingSettledMetadata: Bool, changed: (FileSample) -> Void = { _ in }) throws -> DiskState
    {
        guard fileURL != nil, let diskDigest else { return .unchanged }
        do {
            return try onDiskFile { url -> DiskState in
                if trustingSettledMetadata, let diskSignature,
                    try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: Int.max) == diskSignature
                {
                    return .unchanged
                }
                let sample = try WorkspaceStore.sample(ofRegularFileAt: url, maximumBytes: Int.max)
                guard sample.digest == diskDigest else {
                    changed(sample)
                    return .changed
                }
                diskSignature = sample.signature
                return .unchanged
            }
        } catch  where error.isFileNotFound { return .missing }
    }
    @objc func toggleReadOnly(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        // Read-only belongs to the Scintilla document, so this covers a split view's other pane.
        // The checkmark is set when a menu is validated, for the document that menu acts on.
        editor.readOnly.toggle()
    }
    /// Everything NSDocument validates itself (Save, Revert to Saved and the rest) is left to it.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard !CompareCommandScope.blocksWorkspace else { return false }
        if item.action == #selector(compareWithSavedVersion(_:)) {
            return EditorServices.current?.compare?.canCompareSaved(self) == true
        }
        if item.action == #selector(compareWithEarlierVersion(_:)) {
            let reason = LocalHistory.unavailableReason(for: self)
            (item as? NSMenuItem)?.toolTip = reason
            return reason == nil
        }
        if item.action == #selector(checkExternalChanges(_:)) {
            return !checkingFileLocation && presentation?.canRelocateDocument == true
        }
        if item.action == #selector(publishPDF(_:)) {
            return !isClosed && printSession == nil && presentation?.previewKind != nil
        }
        if item.action == #selector(toggleReadOnly(_:)) {
            (item as? NSMenuItem)?.state = editor.readOnly ? .on : .off
            return true
        }
        return super.validateUserInterfaceItem(item)
    }
    @objc func compareWithSavedVersion(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        EditorServices.current?.compare?.compareSaved(self)
    }
    /// DS-D10: lists the earlier versions kept for this file and opens the existing comparison
    /// on the one chosen. Nothing is restored here; that is Compare's own Apply Selected Changes.
    @objc func compareWithEarlierVersion(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        EditorServices.current?.compare?.chooseEarlierVersion(of: self)
    }
    @objc func checkExternalChanges(_ sender: Any?) {
        guard let pane = presentation, let target = DocumentLocationTarget(pane) else { return }
        target.checkFile()
    }
    /// Explicit reinterpretation is a reload, not encoding conversion. Unsaved edits
    /// require a native confirmation before this method is called with discard=true.
    func reload(using encoding: FileEncoding, discard: Bool = false, rememberEncoding: Bool = true) throws {
        guard fileURL != nil else {
            throw DocumentActionError.notSaved
        }
        if isDocumentEdited && !discard {
            throw DocumentActionError.unsavedChanges
        }
        let (bytes, sample) = try onDiskFile { try WorkspaceStore.readRegularFileSample($0, maximumBytes: Int.max) }
        try loadFile(
            bytes, as: encoding, sample: sample, explicitEncoding: rememberEncoding ? encoding : revertEncoding)
        updateChangeCount(.changeCleared)
        flushRecovery()
    }
    @objc func reloadEncoding(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let raw = sender.representedObject as? String, let encoding = FileEncoding(rawValue: raw) else { return }
        if isDocumentEdited {
            let alert = TTAlert()
            alert.messageText = "Discard unsaved changes and reload?"
            alert.informativeText =
                "The disk bytes will be interpreted as \(encoding.displayName). Use Convert to change the save encoding while keeping your text."
            alert.addButton(withTitle: "Cancel", role: .cancel)
            alert.addButton(withTitle: "Discard and Reload").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        do { try reload(using: encoding, discard: true) } catch { presentError(error) }
    }
    override convenience init() {
        self.init(dependencies: RuntimeEnvironment.current.document())
    }
    init(dependencies: DocumentDependencies) {
        self.dependencies = dependencies
        super.init()
        EditorLifetime.bind(editor, to: self)
        hasUndoManager = false
        // Typing or a key command that Scintilla refuses in a read-only document; the status bar
        // shows Read Only. Menu commands state the reason in words before they reach the engine.
        editor.onReadOnlyAttempt = { [weak self] in self?.noteReadOnlyAttempt() }
        installChangeObserver()
    }
    private func installChangeObserver() {
        editor.onTextEdit = { [weak self] start, removed, inserted in
            guard let self, !self.loading else { return }
            self.activeSpeech?.stop()
            for anchor in self.historyPositions.allObjects {
                anchor.edited(at: start, removed: removed, inserted: inserted)
            }
            self.proofreading.clearPassages()
            self.liveSpelling?.schedule(self)
            self.structure.edited(in: self.editor, at: start, removed: removed, inserted: inserted)
        }
        editor.onChange = { [weak self] in
            guard let self, !self.loading else { return }
            self.cancelRelocation()
            self.languageDocument?.changed()
            self.updateChangeCount(self.hasUnsavedState ? .changeDone : .changeCleared)
            self.showSaveState(recoveryCopyKept: false)
            self.rescheduleRecovery()
        }
    }
    private func rescheduleRecovery() {
        recoveryGeneration += 1
        let scale = Self.automaticRecoveryScale(byteCount: editor.byteLength)
        guard scale != nil || !shouldKeepRecoveryCopy else {
            cancelRecoveryTimers()
            deferredRecoveryCapture = false
            return
        }
        // Undo back to a saved state still removes its obsolete draft, regardless of size.
        let multiplier = scale ?? 1
        let now = ProcessInfo.processInfo.systemUptime
        let start = recoveryBurstStart ?? now
        recoveryBurstStart = start
        recoveryTimer?.invalidate()
        recoveryTimer = scheduleRecoveryTimer(after: dependencies.automaticRecoveryDelay * multiplier)
        let deadline = dependencies.maximumRecoveryDelay * multiplier
        if scheduledDeadline != deadline || recoveryDeadlineTimer == nil {
            recoveryDeadlineTimer?.invalidate()
            scheduledDeadline = deadline
            recoveryDeadlineTimer = scheduleRecoveryTimer(after: max(0, deadline - (now - start)))
        }
    }
    func promoteEditor(from retired: EditorWindowController, to survivor: EditorWindowController) {
        guard editor === retired.primaryEditor else { return }
        precondition(editor.sharesDocument(with: survivor.primaryEditor))
        editor.onChange = nil
        editor.onTextEdit = nil
        editor = survivor.primaryEditor
        installChangeObserver()
        refreshStructure(reset: true)
    }
    /// Common modes include modal panels and event tracking, so the idle and deadline
    /// snapshots still happen while an alert, a menu or interactive macro playback is up.
    /// The timer only captures an immutable snapshot; it never edits the document.
    private func scheduleRecoveryTimer(after delay: TimeInterval) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { self?.enqueueRecovery() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
    private func cancelRecoveryTimers() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoveryDeadlineTimer?.invalidate()
        recoveryDeadlineTimer = nil
        recoveryBurstStart = nil
        scheduledDeadline = nil
    }
    /// Editor bytes are content. A leading U+FEFF is text even when the eventual file has a BOM.
    private nonisolated static func capturedText(from bytes: Data?) throws -> String {
        guard let bytes else { throw EditorCaptureError.incomplete }
        guard let text = bytes.withUnsafeBytes(FileCodec.decodeUTF8Content) else {
            throw EditorCaptureError.invalidUTF8
        }
        return text
    }
    private func recoveryPreparation() -> RecoveryWriter.Prepare {
        let store = Self.recovery, id = recoveryID, revision = recoveryRevision
        if shouldKeepRecoveryCopy {
            let bytes = editor.checkedUTF8Data, capturedFormat = format,
                originalURL = fileURL?.absoluteString ?? recoveredOriginalURL
            let capturedAt = Date(), label = fileURL == nil ? diskCopyName : nil
            return {
                let snapshot = try RecoverySnapshot(
                    id: id, text: Self.capturedText(from: bytes), format: capturedFormat,
                    originalURL: originalURL, revision: revision, savedAt: capturedAt, diskCopyName: label)
                return { try store.save(snapshot) }
            }
        }
        return { { try store.remove(id: id, throughRevision: revision) } }
    }
    /// The words for this document's save state. An edited document never reads "Saved": it reads
    /// "Edited" from the moment of the change, and says so about the recovery copy only once that
    /// copy has been written.
    func saveStateStatus(recoveryCopyKept: Bool) -> String {
        var status: String
        if let recoveredOrigin {
            status = recoveredOrigin
        } else if super.isDocumentEdited {
            status = recoveryCopyKept ? "Edited — recovery copy kept" : "Edited"
        } else if fileURL == nil {
            status = "Ready"
        } else {
            status = "Saved"
        }
        if automaticRecoveryPaused {
            status +=
                " · Automatic recovery paused above \(SizePolicy.describe(SizePolicy.standard.automaticRecovery))."
                + (shouldKeepRecoveryCopy ? " Save to keep changes." : "")
        }
        return externalFile.notice.map { status + " — " + $0 } ?? status
    }
    /// Whether the last recovery write since the latest edit succeeded.
    private var recoveryCopyKept = false
    /// The save-state words as they stand now, for a view that showed something else for a moment.
    var currentSaveStateStatus: String { saveStateStatus(recoveryCopyKept: recoveryCopyKept) }
    /// Typing or a key command that the engine refused because the document is read-only: the
    /// alert sound alone says nothing to someone who cannot hear it or does not know why.
    func noteReadOnlyAttempt() {
        NSSound.beep()
        windowControllers.compactMap { $0 as? EditorWindowController }.forEach {
            $0.showTransientStatus(
                fileURL == nil
                    ? "Read Only is on. Choose File > Read Only to edit this document."
                    : "Read Only is on. Choose File > Read Only to edit, or File > Document > File Information to check disk access."
            )
        }
    }
    /// Shows the save state now. A recovery failure stays on screen until a later write succeeds.
    private func showSaveState(recoveryCopyKept: Bool) {
        self.recoveryCopyKept = recoveryCopyKept
        if let error = lastRecoveryError {
            showRecoveryFailure(error)
            return
        }
        let message = saveStateStatus(recoveryCopyKept: recoveryCopyKept)
        windowControllers.compactMap { $0 as? EditorWindowController }.forEach {
            $0.showRecoveryStatus(message, failed: false, preservingTransient: recoveryCopyKept)
        }
    }
    private func showRecoveryFailure(_ error: Error) {
        for view in presentations { showRecoveryFailure(error, in: view) }
    }

    func showRecoveryFailure(_ error: Error, in view: EditorWindowController) {
        let summary = error is PublishedFileSyncFailure ? "⚠︎ Recovery copy unconfirmed" : "⚠︎ Recovery copy not written"
        let paused = automaticRecoveryPaused
        let message =
            (paused
                ? "Automatic recovery paused above \(SizePolicy.describe(SizePolicy.standard.automaticRecovery)). Save to keep changes. "
                : "")
            + summary + ": " + error.localizedDescription
        view.showRecoveryStatus(message, failed: true, failureSummary: paused ? "Recovery paused · Save" : summary)
    }
    private func reportRecovery(_ error: Error?) {
        lastRecoveryError = error
        guard let error else {
            recoveryFailures.recordSuccess()
            showSaveState(recoveryCopyKept: true)
            return
        }
        // The status line stays in its failure state until a later recovery write succeeds.
        recoveryCopyKept = false
        showRecoveryFailure(error)
        let escalate = recoveryFailures.recordFailure(sessionAlreadyNotified: Self.recoveryFailureNoticeShown)
        if recoveryFailures.consecutiveFailures == 1 {
            NSLog(
                "TextTank: recovery snapshot %@ could not be confirmed: %@", recoveryID.uuidString,
                error.localizedDescription)
        }
        if escalate { Self.recoveryFailureNoticeShown = presentRecoveryFailureNotice(error) }
    }
    /// A sheet, never an app-modal alert: this runs from the recovery timer and must not
    /// interrupt typing. Returns false when there was nowhere to show it, so a later failure retries.
    private func presentRecoveryFailureNotice(_ error: Error) -> Bool {
        if let notice = dependencies.recoveryFailureNotice { return notice(self, error) }
        guard let presentation, presentation.isPresented, let window = presentation.hostWindow else {
            return false
        }
        let alert = TTAlert()
        alert.alertStyle = .warning
        alert.messageText = "TextTank could not confirm the recovery copy"
        alert.informativeText =
            "TextTank could not confirm the crash-recovery copy of “\(displayName ?? "this document")” more than once in a row. If the app quit unexpectedly now, recent edits could be lost. The document itself is unchanged; save it to keep your work.\n\nReason: \(error.localizedDescription)\n\nThis notice appears once per session. The status line keeps showing the failure until a recovery copy is written again."
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
        return true
    }
    private func enqueueRecovery() {
        guard !recoveryClosed else { return }
        cancelRecoveryTimers()
        guard !automaticRecoveryPaused || !shouldKeepRecoveryCopy else {
            deferredRecoveryCapture = false
            return
        }
        guard preparingRecoveryGeneration == nil else {
            deferredRecoveryCapture = true
            return
        }
        let generation = recoveryGeneration
        preparingRecoveryGeneration = generation
        deferredRecoveryCapture = false
        let resume: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.preparingRecoveryGeneration == generation else { return }
            self.preparingRecoveryGeneration = nil
            if self.deferredRecoveryCapture { self.enqueueRecovery() }
        }
        let deliver: @MainActor @Sendable (Error?) -> Void = { [weak self] error in
            guard let self, !self.recoveryClosed, self.recoveryGeneration == generation else { return }
            self.reportRecovery(error)
        }
        recoveryWriter.submitPrepared(
            recoveryPreparation(), didPrepare: { DispatchQueue.main.async { resume() } },
            completion: { error in DispatchQueue.main.async { deliver(error) } })
    }
    func flushRecovery() {
        guard !recoveryClosed else { return }
        cancelRecoveryTimers()
        recoveryGeneration += 1
        preparingRecoveryGeneration = nil
        deferredRecoveryCapture = false
        if automaticRecoveryPaused && shouldKeepRecoveryCopy {
            recoveryWriter.waitForPendingWrites()
            showSaveState(recoveryCopyKept: false)
            return
        }
        do {
            try recoveryWriter.finishPrepared {
                let prepare = recoveryPreparation()
                return try prepare()
            }
            reportRecovery(nil)
        } catch { reportRecovery(error) }
    }
    override func close() {
        guard !isClosed else { return }
        if !Self.quitIsCertain {
            if quitCloseDeferred { return }
            let reviewing = (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments == true
            if reviewing || quitHold != nil {
                quitCloseDeferred = true
                Self.deferredQuitCloses.append(self)
                NSDocumentController.shared.removeDocument(self)
                return
            }
        }
        // Text typed after the copy was verified: write it again, or keep the earlier copy.
        if let quitHold, quitHold != recoveryRevision { holdForQuit() }
        presentation?.host.tabCommands.willClose(self)
        languageDocument?.close()
        gitChanges.invalidate()
        liveSpelling?.stop(self)
        liveSpelling = nil
        isClosed = true
        EditorServices.current?.compare?.cancelEarlierVersions(for: runtimeID)
        editor.onTextEdit = nil
        editor.applyStructureFolds(nil)
        structure.stop()
        projectStyleRead?.cancel()
        cancelRelocation()
        preparingSave?.cancel()
        refreshSaveProgressPanel()
        bulkReceipt = nil
        externalFile.invalidate()
        EditorServices.current?.macros?.editorWillReset(editor, reason: "The recording document was closed.")
        cancelRecoveryTimers()
        recoveryGeneration += 1
        recoveryClosed = true
        preparingRecoveryGeneration = nil
        deferredRecoveryCapture = false
        editor.onReadOnlyAttempt = nil
        editor.readOnly = true
        windowControllers.compactMap { $0 as? EditorWindowController }.forEach { $0.prepareForClose() }
        // NSDocument only reaches close after the user has chosen Save or Discard, or after a
        // quit has verified this untitled document's copy (DS-D9). That copy is the document
        // now: it is never removed here, and the next launch reopens it.
        let store = Self.recovery, id = recoveryID, revision = recoveryRevision,
            kept = quitHold != nil
        // Never block or prompt here: close runs once per document on the quit path. A snapshot
        // that could not be removed is found by the next launch's scan and offered or listed there.
        do {
            try recoveryWriter.finish { if !kept { try store.remove(id: id, throughRevision: revision) } }
        } catch {
            lastRecoveryError = error
            NSLog(
                "TextTank: recovery snapshot %@ could not be removed at close: %@", id.uuidString,
                error.localizedDescription)
        }
        for p in presentations { p.host.unregister(p, document: self) }
        super.close()
        for controller in windowControllers { removeWindowController(controller) }
        NSDocumentController.shared.removeDocument(self)
        NotificationCenter.default.post(name: .textTankDocumentsDidChange, object: self)
    }
    override class var autosavesInPlace: Bool { false }
    override func makeWindowControllers() {
        guard !isClosed, presentation == nil else { return }
        opened = true
        let adapter = EditorWindowController(document: self)
        addWindowController(adapter)
        adapter.host.register(adapter, document: self)
        readProjectStyle()
        // A document read from a file opens in the mode Settings gives its format. A reopened
        // session restores each tab's own mode instead, and an untitled document stays in Source.
        if fileURL != nil, !PreviewOpenDefault.isSuspended { adapter.applyOpenDefault() }
        externalFile.setApplicationActive(NSApp.isActive)
        NotificationCenter.default.post(name: .textTankDocumentsDidChange, object: self)
    }
    override func read(from url: URL, ofType typeName: String) throws {
        precondition(Thread.isMainThread)
        try MainActor.assumeIsolated { try readURLOnMain(from: url, ofType: typeName) }
    }
    private func readURLOnMain(from url: URL, ofType typeName: String) throws {
        guard relocation == nil else { throw FormFailure.busy }
        if let staged = Self.preparedForNativeOpen,
            staged.requestURL == url.standardizedFileURL || staged.diskURL == url.standardizedFileURL
        {
            guard staged.diskURL == Self.canonicalDiskURL(url), diskURL == nil || diskURL == staged.diskURL
            else { throw CocoaError(.fileReadUnknown) }
            Self.preparedForNativeOpen = nil
            try adoptPreparedOpen(staged.content)
            return
        }
        readingURL = url
        defer { readingURL = nil }
        // AppKit reads the file itself. Settled metadata that is the same on both sides of
        // that read belongs to the bytes it read; anything else leaves the next check to hash.
        let now = WorkspaceStore.currentSecond()
        let before = try? WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: Int.max)
        if let before, try readInitialUTF8IfEligible(from: url, signature: before, ofType: typeName) { return }
        // AppKit may autorelease the source data. Release that read's temporaries before
        // document registration and window construction need their own working storage.
        try autoreleasepool { try super.read(from: url, ofType: typeName) }
        if let before,
            (try? WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: Int.max)) == before
        {
            diskReadIdentity = before
            diskSignature = before.isSettled(at: now) ? before : nil
        }
    }
    /// Only a first open of a regular, large UTF-8 file uses a staged native document. Other
    /// formats and all existing editing sessions retain their exact ordinary read/reload paths.
    func readInitialUTF8IfEligible(
        from url: URL, signature: FileSignature, ofType type: String,
        isCancelled: () -> Bool = { false }
    ) throws -> Bool {
        guard signature.size >= SizePolicy.standard.streamedImportThreshold, signature.size <= Int32.max,
            let contentType = UTType(type),
            contentType.conforms(to: .plainText) || contentType == .json || contentType == .xml,
            openEncoding == nil || openEncoding == .utf8,
            !opened, !languageResolved, presentations.isEmpty, editor.byteLength == 0, editor.revision == 0,
            !editor.readOnly
        else { return false }
        let stream = InitialFileStream(capacity: UInt(signature.size), detectsEncoding: openEncoding == nil)
        do {
            let sample = try WorkspaceStore.readChunks(
                of: url, maximumBytes: Int.max, matching: signature,
                isCancelled: isCancelled
            ) { bytes in
                try autoreleasepool { try stream.consume(Data(bytes)) }
            }
            try stream.finish()
            if isCancelled() { throw CancellationError() }
            guard !opened, !languageResolved, presentations.isEmpty, editor.revision == 0, editor.byteLength == 0,
                !editor.readOnly
            else { throw CocoaError(.userCancelled) }
            guard let loader = stream.loader else { throw CocoaError(.fileReadUnknown) }
            try applyFile(
                .stream(loader, stream.lineEnding ?? .lf, stream.languageSample),
                format: .init(encoding: .utf8, bom: stream.bom), baseline: sample, explicitEncoding: openEncoding)
            return true
        } catch InitialFileStream.OrdinaryRead.required {
            return false
        }
    }

    /// The worker owns the unattached Scintilla loader until this completed transfer to the main actor.
    struct PreparedOpen: @unchecked Sendable {
        let loader: TTInitialUTF8Load
        let ending: LineEnding
        let languageSample: String
        let format: FileFormat
        let sample: FileSample
        var explicitEncoding: FileEncoding?
    }

    /// Only visible during the synchronous native makeDocument call on main. AppKit retains
    /// responsibility for fileURL, the native file type, modification date and file access.
    private static var preparedForNativeOpen: (requestURL: URL, diskURL: URL, content: PreparedOpen)?
    static func withPreparedOpen(
        _ prepared: PreparedOpen, at url: URL, diskURL: URL,
        makeDocument: () throws -> NSDocument
    ) throws -> NSDocument {
        let prior = preparedForNativeOpen
        preparedForNativeOpen = (url.standardizedFileURL, diskURL, prepared)
        defer { preparedForNativeOpen = prior }
        let document = try makeDocument()
        guard preparedForNativeOpen == nil, let text = document as? TextDocument,
            text.diskURL == diskURL, canonicalDiskURL(url) == diskURL
        else { throw CocoaError(.fileReadUnknown) }
        return document
    }

    @MainActor func adoptPreparedOpen(_ prepared: PreparedOpen) throws {
        guard !opened, !languageResolved, presentations.isEmpty, editor.byteLength == 0, editor.revision == 0,
            !editor.readOnly
        else { throw CocoaError(.userCancelled) }
        try applyFile(
            .stream(prepared.loader, prepared.ending, prepared.languageSample),
            format: prepared.format, baseline: prepared.sample, explicitEncoding: prepared.explicitEncoding)
    }

    /// Called inside a coordinated read. Only construction of the loader's private NSView needs AppKit.
    nonisolated static func prepareLargeOpen(
        _ url: URL, type: String, signature: FileSignature,
        progress: Progress, explicitEncoding: FileEncoding? = nil, usesEncodingChooser: Bool = false
    ) throws -> PreparedOpen {
        func makeLoader(_ count: UInt) -> TTInitialUTF8Load? {
            DispatchQueue.main.sync { TTInitialUTF8Load(byteCount: count) }
        }
        func read(_ consume: (Data) throws -> Void) throws -> FileSample {
            var total = 0
            return try WorkspaceStore.readChunks(
                of: url, maximumBytes: Int.max, matching: signature,
                isCancelled: { progress.isCancelled }
            ) { bytes in
                try autoreleasepool { try consume(Data(bytes)) }
                total += bytes.count
                progress.completedUnitCount = Int64(total)
            }
        }
        let stream = InitialFileStream(capacity: UInt(signature.size), detectsEncoding: true, makeLoader: makeLoader)
        do {
            // The stream sniffs up to four bytes. Short files and explicit encodings use the
            // strict ordinary decoder on this worker before constructing the same loader.
            if signature.size < 4 || explicitEncoding != nil { throw InitialFileStream.OrdinaryRead.required }
            let sample = try read(stream.consume)
            try stream.finish()
            guard let loader = stream.loader else { throw CocoaError(.fileReadUnknown) }
            return PreparedOpen(
                loader: loader, ending: stream.lineEnding ?? .lf, languageSample: stream.languageSample,
                format: .init(encoding: .utf8, bom: stream.bom), sample: sample)
        } catch InitialFileStream.OrdinaryRead.required {
            // Other encodings use the same strict codec as an ordinary open. Stage its result off main too.
            var data = Data()
            let sample = try read { data.append($0) }
            if progress.isCancelled { throw CancellationError() }
            let decoded: DecodedFile
            do {
                if let explicitEncoding {
                    decoded = try FileCodec.decode(data, encoding: explicitEncoding)
                } else {
                    decoded = try FileCodec.decode(data)
                }
            } catch FileCodecError.unsupportedUTF32 where !usesEncodingChooser && data.starts(with: [0xFF, 0xFE, 0, 0])
            {
                throw ExplicitEncodingOpener(url: url, typeName: type, encoding: .utf16LE).error()
            }
            data = Data()
            var text = decoded.text
            let ending = LineEnding.detect(in: text)
            let language = text.hasPrefix("#!") ? String(text.prefix(513)) : ""
            let loader = try text.withUTF8 { bytes -> TTInitialUTF8Load in
                guard let loader = makeLoader(UInt(bytes.count)) else { throw CocoaError(.fileReadUnknown) }
                var start = 0
                while start < bytes.count {
                    if progress.isCancelled { throw CancellationError() }
                    var end = start + min(bytes.count - start, 1024 * 1024)
                    while end < bytes.count, bytes[end] & 0xC0 == 0x80 { end -= 1 }
                    guard let content = TTDocumentUTF8(data: Data(bytes[start..<end])), loader.appendContent(content)
                    else { throw CocoaError(.fileReadUnknown) }
                    start = end
                }
                return loader
            }
            return PreparedOpen(
                loader: loader, ending: ending, languageSample: language,
                format: decoded.format, sample: sample, explicitEncoding: explicitEncoding)
        }
    }

    private final class InitialFileStream {
        enum OrdinaryRead: Error { case required }
        private(set) var loader: TTInitialUTF8Load?
        let capacity: UInt
        let detectsEncoding: Bool
        private var pending = Data()
        private var started = false
        private var pendingCR = false
        private var sampleComplete = false
        private(set) var bom = false
        private(set) var lineEnding: LineEnding?
        private(set) var languageSample = ""
        let makeLoader: (UInt) -> TTInitialUTF8Load?
        init(
            capacity: UInt, detectsEncoding: Bool,
            makeLoader: @escaping (UInt) -> TTInitialUTF8Load? = { TTInitialUTF8Load(byteCount: $0) }
        ) {
            self.makeLoader = makeLoader
            self.capacity = capacity
            self.detectsEncoding = detectsEncoding
        }
        func consume(_ chunk: Data) throws {
            pending.append(chunk)
            if !started {
                guard pending.count >= 4 else { return }
                if detectsEncoding, (try? FileCodec.detectedEncoding(pending)) != .utf8 { throw OrdinaryRead.required }
                bom = pending.starts(with: [0xEF, 0xBB, 0xBF])
                if bom { pending.removeFirst(3) }
                loader = makeLoader(capacity - (bom ? 3 : 0))
                guard loader != nil else { throw CocoaError(.fileReadUnknown) }
                started = true
            }
            // Retain at most three trailing bytes so independent native validations never split a scalar.
            var end = pending.endIndex - min(3, pending.count)
            while end < pending.endIndex && pending[end] & 0xC0 == 0x80 { end += 1 }
            try append(pending[..<end])
            pending = Data(pending[end...])
        }
        func finish() throws {
            try append(pending)
            if pendingCR { lineEnding = .cr }
        }
        private func append(_ data: Data) throws {
            guard !data.isEmpty else { return }
            guard let checked = TTDocumentUTF8(data: data) else { throw FileCodecError.invalidBytes(.utf8) }
            guard loader?.appendContent(checked) == true else { throw CocoaError(.fileReadUnknown) }
            if lineEnding == nil {
                if pendingCR {
                    lineEnding = data.first == 10 ? .crlf : .cr
                    pendingCR = false
                } else if let i = data.withUnsafeBytes({ bytes -> Int? in
                    guard let base = bytes.baseAddress else { return nil }
                    let lf = memchr(base, 10, bytes.count).map { base.distance(to: $0) }
                    let cr = memchr(base, 13, lf ?? bytes.count).map { base.distance(to: $0) }
                    return (cr ?? lf).map { data.startIndex + $0 }
                }) {
                    let next = data.index(after: i)
                    if data[i] == 10 {
                        lineEnding = .lf
                    } else if next == data.endIndex {
                        pendingCR = true
                    } else {
                        lineEnding = data[next] == 10 ? .crlf : .cr
                    }
                }
            }
            guard !sampleComplete else { return }
            if languageSample.isEmpty && data.first != 35 {
                sampleComplete = true
                return
            }
            languageSample.append(String(decoding: data, as: UTF8.self))
            if languageSample != "#" && !languageSample.hasPrefix("#!") {
                languageSample = ""
                sampleComplete = true
                return
            }
            if languageSample.contains(where: \.isNewline) || languageSample.count > 513 {
                languageSample = String(languageSample.prefix(513))
                sampleComplete = true
            } else if languageSample.utf8.count > 131072 {
                // Extremely long grapheme clusters retain ordinary shebang recognition semantics.
                throw OrdinaryRead.required
            }
        }
    }

    /// Reads bytes the caller captured from `url` through the regular-file descriptor guard.
    /// Naming the file lets a UTF-32-looking signature offer the explicit UTF-16 LE open.
    /// `encoding` is the person's explicit choice, as in `read(from:ofType:as:)`.
    func read(
        captured data: Data, sample: FileSample, from url: URL, ofType typeName: String,
        as encoding: FileEncoding? = nil
    ) throws {
        let outerEncoding = openEncoding
        readingURL = url
        capturedSample = sample
        if let encoding { openEncoding = encoding }
        defer {
            readingURL = nil
            capturedSample = nil
            openEncoding = outerEncoding
        }
        try read(from: data, ofType: typeName)
    }
    override func read(from data: Data, ofType typeName: String) throws {
        precondition(Thread.isMainThread)
        try MainActor.assumeIsolated { try readDataOnMain(from: data, ofType: typeName) }
    }
    private func readDataOnMain(from data: Data, ofType typeName: String) throws {
        do {
            try loadFile(
                data, as: openEncoding,
                sample: capturedSample ?? FileSample(digest: WorkspaceStore.fingerprint(data), signature: nil),
                explicitEncoding: openEncoding)
        } catch FileCodecError.unsupportedUTF32 {
            // A UTF-16 LE file with a leading NUL shares this marker. Keep the explicit recovery offer.
            guard openEncoding == nil, let readingURL, data.starts(with: [0xFF, 0xFE, 0, 0]) else {
                throw FileCodecError.unsupportedUTF32
            }
            throw ExplicitEncodingOpener(url: readingURL, typeName: typeName, encoding: .utf16LE).error()
        }
    }
    /// The same strict decode with an encoding the person chose, for callers that already hold
    /// the bytes. A failure throws the codec's error and loads nothing.
    func read(from data: Data, ofType typeName: String, as encoding: FileEncoding) throws {
        let previous = openEncoding
        openEncoding = encoding
        defer { openEncoding = previous }
        try read(from: data, ofType: typeName)
    }
    /// Explicit open-with-encoding. An already open document is reloaded from disk instead;
    /// that only happens from Revert to Saved, where discarding edits was already confirmed.
    @discardableResult static func open(
        _ url: URL, as encoding: FileEncoding, ofType typeName: String = TextDocument.plainTextType,
        display: Bool = true
    ) throws -> TextDocument {
        if let existing = NSDocumentController.shared.document(for: url) as? TextDocument {
            try existing.reload(using: encoding, discard: true)
            return existing
        }
        // Resolve an initial alias once, as fileURL does, then refuse replacement links.
        // Explicit encoding retains the existing addressable-data capacity; browser opens keep their own cap.
        let read = try WorkspaceStore.captureRegularFile(canonicalDiskURL(url), maximumBytes: Int.max)
        return try DocumentFactory.openCaptured(read, from: url, as: encoding, ofType: typeName, display: display)
    }
    /// NSDocument's revert discards the edits but schedules no recovery work, because loading
    /// suppresses change handling. Remove the discarded draft's snapshot now. If the revert
    /// throws, the buffer is still dirty and its snapshot must survive.
    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        let previous = openEncoding
        openEncoding = revertEncoding
        defer { openEncoding = previous }
        try super.revert(toContentsOf: url, ofType: typeName)
        flushRecovery()
    }
    var isDuplicating = false

    /// The detached loader already holds the exact editor bytes. Publish only after the new
    /// document has its own Undo boundary, insertion mode and language. No file URL is adopted.
    @discardableResult func openDuplicate(
        from loader: TTInitialUTF8Load, diskVersion: (format: FileFormat, ending: LineEnding)? = nil
    ) throws -> TextDocument {
        let copy = try DocumentFactory.makeUntitled(prepare: { copy in
            guard
                copy.loadUnsavedSnapshot(
                    format: diskVersion?.format ?? format,
                    ending: diskVersion?.ending.nativeMode ?? editor.statusInfo.eol,
                    load: {
                        copy.editor.adoptInitialUTF8Load(loader)
                    })
            else { throw CocoaError(.fileReadUnknown) }
            if diskVersion != nil {
                copy.labelDiskCopy(displayName)
            } else {
                copy.choseLineEnding = choseLineEnding
            }
            if deferredLargeFileLanguage != nil
                || copy.editor.hasLineLongerThan(UInt(SizePolicy.standard.largeLineThreshold))
            {
                copy.deferredLargeFileLanguage = deferredLargeFileLanguage ?? languageIdentifier
            } else if languageIdentifier != LanguageProfile.plainTextID {
                guard copy.applyLanguage(languageIdentifier, using: EditorServices.current?.languages) else {
                    throw CocoaError(.fileReadUnknown)
                }
            }
            copy.restoreStructureChoice(savedStructureChoice, originalURL: fileURL)
        })
        copy.enqueueRecovery()
        return copy
    }

    /// DS-D9, DS-106, DS-107. Validate and prepare before registration. A display
    /// suggestion never becomes a file URL, recovery identity or language choice.
    @discardableResult static func openShortcutDraft(text: String, suggestedName: String?) throws -> TextDocument {
        try Task.checkCancellation()
        let maximum = SizePolicy.standard.shortcutDraft
        guard text.utf8.count <= maximum else {
            throw AutomationError.invalid(
                "Create Draft accepts up to \(SizePolicy.describe(maximum)) of UTF-8 text. Choose a shorter passage.")
        }
        let name = suggestedName ?? ""
        if !name.isEmpty {
            let forbidden = CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters)
            guard name.utf8.count <= 200, name.unicodeScalars.first != ".",
                name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                name.rangeOfCharacter(from: forbidden) == nil,
                name.unicodeScalars.contains(where: { scalar in
                    guard !scalar.properties.isDefaultIgnorableCodePoint, scalar.value != 0x2800 else { return false }
                    switch scalar.properties.generalCategory {
                    case .spaceSeparator, .nonspacingMark, .spacingMark, .enclosingMark, .unassigned: return false
                    default: return true
                    }
                })
            else {
                throw AutomationError.invalid(
                    "Use a short, visible name without a path, or leave Suggested Name blank.")
            }
        }
        let draft = try DocumentFactory.makeUntitled(prepare: { document in
            guard document.loadUnsavedSnapshot(text: text, format: FileFormat()),
                document.editor.checkedUTF8Data == Data(text.utf8)
            else { throw AutomationError.invalid("TextTank couldn’t load the entire draft. Try a shorter passage.") }
            if !name.isEmpty { document.displayName = name }
            try Task.checkCancellation()
        })
        draft.enqueueRecovery()
        return draft
    }

    /// Loads recovered or session text as a new unsaved document. Undo cannot cross this
    /// boundary (as for open and revert), and the document stays edited until a real save:
    /// the engine's save point is this text, which is not a disk state.
    @discardableResult func loadUnsavedSnapshot(text: String, format snapshotFormat: FileFormat) -> Bool {
        loadUnsavedSnapshot(format: snapshotFormat, ending: LineEnding.detect(in: text).nativeMode) {
            editor.loadDocumentText(text)
        }
    }
    private func loadUnsavedSnapshot(format snapshotFormat: FileFormat, ending: TTLineEndingMode, load: () -> Bool)
        -> Bool
    {
        bulkReceipt = nil
        languageDocument?.close()
        loadEpoch &+= 1
        loading = true
        guard load() else {
            loading = false
            return false
        }
        format = snapshotFormat
        editor.setLineEndingMode(ending)
        editor.resetUndoHistory()
        savepointMatchesDisk = false
        loading = false
        updateChangeCount(.changeDone)
        return true
    }
    /// The caller has just opened the unchanged original. Restore before publishing the
    /// document so its first presentation and recovery write use the saved identity.
    func applyKeptFile(_ snapshot: RecoverySnapshot, record: LastSessionLayout.KeptFile) throws {
        guard !isDocumentEdited, !editor.readOnly, record.revision == snapshot.revision,
            let ending = LineEnding(rawValue: record.lineEnding),
            originalDiskFingerprint == record.originalDigest,
            diskURL?.path == record.canonicalPath,
            diskReadIdentity?.device == record.device, diskReadIdentity?.inode == record.inode,
            snapshot.revision < UInt64(Int64.max) - UInt64(editor.revision) - 2
        else { throw RecoveryError.invalidSnapshot }
        guard loadUnsavedSnapshot(text: snapshot.text, format: snapshot.format) else {
            throw RecoveryError.invalidSnapshot
        }
        recoveryID = snapshot.id
        recoveryBase = snapshot.revision + 1
        editor.setLineEndingMode(ending.nativeMode)
        _ = applyLanguage(record.language, using: EditorServices.current?.languages)
        restoreStructureChoice(record.structureChoice, originalURL: fileURL)
    }
    /// DS-D9: reopens an untitled document that a quit kept, or that a crash left as a recovery
    /// copy, without asking. It keeps the copy's identity, text, encoding and byte-order mark,
    /// is still untitled and still edited, and is not shown or focused here: the session layout
    /// places it. Undo history is not part of a recovery copy and starts empty.
    static func openKeptUntitled(
        _ snapshot: RecoverySnapshot, language: String? = nil, lineEnding: LineEnding? = nil
    ) throws -> TextDocument {
        let (base, overflow) = snapshot.revision.addingReportingOverflow(1)
        guard !overflow else { throw RecoveryError.invalidSnapshot }
        let doc = DocumentFactory.makeUntitled(
            display: false, focus: false,
            prepare: { document in
                document.recoveryID = snapshot.id
                document.recoveryBase = base
            },
            populate: { document in
                document.loadUnsavedSnapshot(text: snapshot.text, format: snapshot.format)
                if let lineEnding { document.editor.setLineEndingMode(lineEnding.nativeMode) }
                if let name = snapshot.diskCopyName { document.labelDiskCopy(name) }
                // A draft of a file that was recovered earlier keeps saying which file it was.
                if SnapshotLabel.origin(of: snapshot) != nil {
                    document.recoveredOrigin = SnapshotLabel.status(for: snapshot)
                    document.recoveredOriginalURL = SnapshotLabel.origin(of: snapshot)?.absoluteString
                    if let name = SnapshotLabel.originName(of: snapshot) { document.displayName = "Recovered " + name }
                }
                if let language, language != LanguageProfile.plainTextID,
                    document.editor.byteLength < SizePolicy.standard.largeDocumentThreshold
                {
                    _ = document.applyLanguage(language, using: EditorServices.current?.languages)
                }
            })
        doc.flushRecovery()
        return doc
    }
    /// Opens one recovery snapshot as a new unsaved document that keeps the snapshot's identity.
    @discardableResult static func openRecovered(_ snapshot: RecoverySnapshot, originalGroup: String? = nil) throws
        -> TextDocument
    {
        let (base, overflow) = snapshot.revision.addingReportingOverflow(1)
        guard !overflow else { throw RecoveryError.invalidSnapshot }
        let doc = DocumentFactory.makeUntitled(
            display: false, focus: false,
            prepare: { document in
                document.recoveryID = snapshot.id
                document.recoveryBase = base
            },
            populate: { document in
                document.loadUnsavedSnapshot(text: snapshot.text, format: snapshot.format)
                if let name = snapshot.diskCopyName { document.labelDiskCopy(name) }
                // Display only: recovery never opens or writes the original path.
                document.recoveredOrigin =
                    SnapshotLabel.status(for: snapshot)
                    + (originalGroup.map { " · Original open in " + $0 } ?? "")
                document.recoveredOriginalURL = SnapshotLabel.origin(of: snapshot)?.absoluteString
                if let name = SnapshotLabel.originName(of: snapshot) { document.displayName = "Recovered " + name }
            })
        doc.showWindows()
        doc.flushRecovery()
        return doc
    }
    private enum FileContent {
        case utf8(TTDocumentUTF8)
        case text(String)
        case stream(TTInitialUTF8Load, LineEnding, String)

        var lineEnding: LineEnding {
            switch self {
            case .stream(_, let eol, _): return eol
            case .text(let text): return .detect(in: text)
            case .utf8(let content): return content.data.withUnsafeBytes { LineEnding.detect(inUTF8: $0) }
            }
        }

        // Language detection consults at most the first 512 Characters and only for a shebang.
        var languageSample: String {
            switch self {
            case .stream(_, _, let sample): return sample
            case .text(let text): return text
            case .utf8(let content):
                let data = content.data
                guard data.starts(with: [35, 33]) else { return "" }
                var length = min(2048, data.count)
                while true {
                    let prefix = String(decoding: data.prefix(length), as: UTF8.self)
                    if length == data.count || prefix.contains(where: \.isNewline) || prefix.count > 513 {
                        return prefix
                    }
                    length += min(length, data.count - length)
                }
            }
        }
    }

    private func loadFile(
        _ source: Data, as selected: FileEncoding?, sample: @autoclosure () -> FileSample,
        explicitEncoding: FileEncoding?
    ) throws {
        guard relocation == nil else { throw FormFailure.busy }
        let encoding = try selected ?? FileCodec.detectedEncoding(source)
        let content: FileContent, diskFormat: FileFormat
        if encoding == .utf8 {
            let bom = source.starts(with: [0xEF, 0xBB, 0xBF])
            guard let checked = TTDocumentUTF8(data: source.dropFirst(bom ? 3 : 0)) else {
                throw FileCodecError.invalidBytes(.utf8)
            }
            content = .utf8(checked)
            diskFormat = .init(encoding: .utf8, bom: bom)
        } else {
            let decoded = try FileCodec.decode(source, encoding: encoding)
            content = .text(decoded.text)
            diskFormat = decoded.format
        }
        try applyFile(content, format: diskFormat, baseline: sample(), explicitEncoding: explicitEncoding)
    }
    private func applyFile(
        _ content: FileContent, format diskFormat: FileFormat, baseline: FileSample,
        explicitEncoding: FileEncoding?
    ) throws {
        loading = true
        let locked = editor.readOnly
        if case let .stream(staged, _, _) = content {
            guard editor.adoptInitialUTF8Load(staged) else {
                loading = false
                throw CocoaError(.userCancelled)
            }
        }
        bulkReceipt = nil
        languageDocument?.close()
        loadEpoch &+= 1
        EditorServices.current?.macros?.editorWillReset(editor, reason: "The recording document was reloaded.")
        editor.readOnly = false
        // Reload the existing document with a minimal-span edit so unaffected bookmarks, folds
        // and the caret survive. A streamed first open has already adopted its finished buffer.
        switch content {
        case .stream: break
        case .utf8(let bytes): _ = editor.loadDocumentUTF8(bytes)
        case .text(let text): _ = editor.loadDocumentText(text)
        }
        editor.setLineEndingMode(content.lineEnding.nativeMode)
        previousEnding = nil
        choseLineEnding = false
        readProjectStyle()
        editor.resetUndoHistory()
        format = diskFormat
        savedFormat = format
        revertEncoding = explicitEncoding
        diskDigest = baseline.digest
        diskReadIdentity = baseline.readIdentity
        diskSignature = baseline.signature
        externalFile.invalidate()
        savepointMatchesDisk = true
        editor.setSavePoint()
        editor.readOnly = locked
        loading = false
        defer { refreshStructure(reset: true) }
        guard !languageResolved else { return }
        languageResolved = true
        let languages = EditorServices.current?.languages
        let detected = languages?.detect(filename: fileURL?.lastPathComponent ?? "", text: content.languageSample)
        if editor.byteLength >= SizePolicy.standard.largeDocumentThreshold
            || editor.hasLineLongerThan(UInt(SizePolicy.standard.largeLineThreshold))
        {
            // A newly opened editor has no installed lexer. Keep the detected choice for the opt-in action.
            deferredLargeFileLanguage = detected ?? LanguageProfile.plainTextID
            editor.wrap = false
            // No change bars in large-file mode: nothing is recorded while the person types.
            for view in presentations.flatMap(\.views) + [editor] { view.stopChangeTracking() }
        } else if let detected {
            _ = applyLanguage(detected, using: languages)
        }
        detectsStructureByFilename = true
    }
    /// The source's own extension; ".txt" only for an untitled document, nothing for a name without one.
    var suggestedCopyName: String {
        guard let fileURL else { return "Untitled-copy.txt" }
        let type = fileURL.pathExtension
        return fileURL.deletingPathExtension().lastPathComponent + "-copy" + (type.isEmpty ? "" : "." + type)
    }
    /// Save Copy to a chosen location. Choosing the document's own file (the panel has already
    /// asked to replace it) is an ordinary Save, with its conflict check and bookkeeping, so
    /// the external-change baseline cannot fall behind what TextTank itself wrote.
    func writeCopy(to url: URL, completion: @escaping (Error?) -> Void) {
        if let fileURL, let diskURL, Self.canonicalDiskURL(url) == diskURL {
            save(to: fileURL, ofType: fileType ?? Self.plainTextType, for: .saveOperation) { error in
                // NSDocument wraps the failure in a bare "could not be saved"; report the reason itself.
                completion(error.map { ($0 as NSError).userInfo[NSUnderlyingErrorKey] as? Error ?? $0 })
            }
            return
        }
        do {
            try writeSafely(to: url, ofType: fileType ?? Self.plainTextType, for: .saveToOperation)
            completion(nil)
        } catch { completion(error) }
    }
    @objc func saveCopy(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedCopyName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        writeCopy(to: url) { [weak self] error in if let error { self?.presentError(error) } }
    }
    @objc func convertEncoding(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let code = sender.representedObject as? String else { return }
        do { try convertEncoding(to: code) } catch { presentError(error) }
    }
    /// A read-only document keeps its format, as the status-bar menu already promises.
    func convertEncoding(to code: String) throws {
        try editor.requireWritable()
        guard let target = FileFormat.convertTargets.first(where: { $0.code == code })?.format else {
            throw FileCodecError.invalidConversionTarget
        }
        _ = try FileCodec.encode(Self.capturedText(from: editor.checkedUTF8Data), format: target)
        format = target
        flushRecovery()
        windowControllers.compactMap { $0 as? EditorWindowController }.forEach { $0.refreshStatusDetails() }
    }
    /// Printing lays the whole document out on the main thread before the print panel appears.
    /// At and above this many UTF-8 bytes the person is told so first and can cancel.
    static var largePrintBytes = SizePolicy.standard.printConfirmation
    /// Asks whether to go on with a slow print; returns false to cancel. Replaced in checks.
    var confirmLargePrint: (_ message: String, _ detail: String) -> Bool = { message, detail in
        let alert = TTAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "Print")
        alert.addButton(withTitle: "Cancel", role: .cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }
    /// The warning shown before printing a large document, or nil when none is needed. Reads only
    /// the document's size.
    func largePrintWarning(bytes: Int? = nil) -> (message: String, detail: String)? {
        let bytes = bytes ?? editor.byteLength
        guard bytes >= Self.largePrintBytes else { return nil }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return (
            "This document is large (\(size)). Preparing it for printing can take a while.",
            "TextTank will not respond until the pages are laid out, and the print panel appears only after that. The document itself is not changed. Use Selection in Print Options to print only the selected text."
        )
    }
    /// False when the person cancelled a large print. Nothing has been laid out by then.
    func shouldBeginPrinting() -> Bool {
        guard let warning = largePrintWarning() else { return true }
        return confirmLargePrint(warning.message, warning.detail)
    }
    var printSession: DocumentPrintSession?
    override func printDocument(_ sender: Any?) {
        startPrintSession(publishing: false)
    }
    @objc func publishPDF(_ sender: Any?) { startPrintSession(publishing: true) }

    private func startPrintSession(publishing: Bool) {
        guard printSession == nil, !CompareCommandScope.blocksWorkspace else { return }
        if presentation?.isActiveTab != true { revealForNativeAction() }
        guard let tab = presentation, let window = tab.hostWindow else { return }
        guard !publishing || tab.previewKind != nil else { return }
        let session = DocumentPrintSession(document: self, tab: tab, window: window)
        printSession = session
        if publishing { session.beginPublishing() } else { session.begin() }
    }
    func capturedPrintSource() throws -> String { try Self.capturedText(from: editor.checkedUTF8Data) }

    override func printOperation(withSettings printSettings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation
    {
        sourcePrintOperation(text: try capturedPrintSource(), settings: printSettings)
    }
    func sourcePrintOperation(
        text: String, wraps: Bool = true, settings printSettings: [NSPrintInfo.AttributeKey: Any] = [:]
    ) -> NSPrintOperation {
        let settings = printInfo.copy() as! NSPrintInfo
        settings.dictionary().addEntries(from: printSettings)
        settings.horizontalPagination = wraps ? .fit : .automatic
        settings.verticalPagination = .automatic
        settings.isHorizontallyCentered = false
        settings.isVerticallyCentered = false
        let printable = SourcePrintView(text: text, wraps: wraps, settings: settings)
        let operation = NSPrintOperation(view: printable, printInfo: settings)
        operation.jobTitle = displayName
        return operation
    }
    override func data(ofType typeName: String) throws -> Data {
        precondition(Thread.isMainThread)
        return try MainActor.assumeIsolated { try dataOnMain(ofType: typeName) }
    }
    private func dataOnMain(ofType typeName: String) throws -> Data {
        dependencies.duringWrite?()
        if let savePayload { return savePayload }
        return try FileCodec.encode(Self.capturedText(from: editor.checkedUTF8Data), format: format)
    }
    private func saveSource(_ url: URL, for operation: NSDocument.SaveOperationType) -> SaveSource {
        SaveSource(
            url: url, original: fileURL, epoch: loadEpoch, revision: editor.revision, format: format,
            ending: editor.statusInfo.eol.lineEnding, manualEnding: choseLineEnding,
            useProject: operation == .saveOperation || operation == .saveAsOperation)
    }
    private nonisolated static func prepareSave(_ source: SaveSource, bytes: Data?, preserveWhitespace: Bool = false)
        throws -> SaveContents
    {
        guard let bytes else { throw EditorCaptureError.incomplete }
        let style = source.useProject && !preserveWhitespace ? EditorConfig.read(for: source.url) : EditorConfig()
        try Task.checkCancellation()
        let ending = source.manualEnding ? source.ending : style.lineEnding ?? source.ending
        let edits = try ProjectWhitespaceEdits.plan(for: bytes, style: style, ending: ending)
        let text = try capturedText(from: edits?.applying(to: bytes) ?? bytes)
        let diskBytes = try FileCodec.encode(text, format: source.format)
        try Task.checkCancellation()
        return SaveContents(diskBytes: diskBytes, edits: edits)
    }
    override func save(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard saveOperation == .saveOperation || saveOperation == .saveAsOperation else {
            super.save(to: url, ofType: typeName, for: saveOperation, completionHandler: completionHandler)
            return
        }
        prepareAndSave(
            to: url, ofType: typeName, for: saveOperation, preserveWhitespace: false,
            completionHandler: completionHandler)
    }
    /// Append at EOF without disturbing the destination selection. Only a previously clean document
    /// can be saved here. A capture never saves someone’s unrelated edits or reformats earlier lines.
    func appendPassage(_ text: String, favorite: AppendFavorite?) async throws -> (String, AppendFavorite?) {
        guard let url = fileURL, isOpen, !isHeldForQuit, preparingSave == nil else { throw FormFailure.busy }
        try editor.requireWritable()
        guard !text.isEmpty, !editor.containsNULByte, !text.utf8.contains(0) else {
            throw WorkspaceError.invalid("Choose a text file and a selection without null characters.")
        }
        let previouslyEdited = isDocumentEdited || hasUnsavedState
        let end = editor.byteLength
        let needsBreak = editor.physicalLineRange(at: end).length > 0 && text.utf8.first != 10 && text.utf8.first != 13
        let ending = editor.statusInfo.eol
        let prefix = needsBreak ? (ending == .crlf ? "\r\n" : ending == .cr ? "\r" : "\n") : ""
        let passage = prefix + text
        if format.encoding == .latin1 || format.encoding == .windows1252 {
            _ = try FileCodec.encode(passage, format: format)
        }
        let edit = TTTextEdit(range: TTByteRange(location: end, length: 0), text: passage)
        editor.beginUndoGroup(named: "Append Selection")
        let applied = editor.applyEdits([edit], expectedRevision: editor.revision, expectedLength: end)
        editor.endUndoGroup()
        guard applied else { throw DocumentActionError.changeRejected }
        let name = url.lastPathComponent
        if previouslyEdited { return ("Appended to “\(name)”. Save its tab to keep the changes.", favorite) }
        let savedFavorite: AppendFavorite?
        do {
            savedFavorite = try await withCheckedThrowingContinuation { continuation in
                appendSaveFavorite = favorite
                prepareAndSave(
                    to: url, ofType: fileType ?? Self.plainTextType, for: .saveOperation, preserveWhitespace: true
                ) { error in
                    // Release this operation's identity before a later save can begin, even
                    // when its owner has not yet returned to the suspended append task.
                    let result = self.savedAppendFavorite
                    self.savedAppendFavorite = nil
                    self.appendSaveFavorite = nil
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: result)
                    }
                }
            }
        } catch {
            throw WorkspaceError.invalid("Appended in the “\(name)” tab. Saving failed. \(error.localizedDescription)")
        }
        return ("Appended and saved to “\(name)”.", savedFavorite)
    }
    func prepareAndSave(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType,
        preserveWhitespace: Bool, stageNewCopy: Bool = false, validateCopy: (() throws -> Void)? = nil,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard preparingSave == nil, relocation == nil else {
            completionHandler(FormFailure.busy)
            return
        }
        let source = saveSource(url, for: saveOperation), bytes = editor.checkedUTF8Data
        let work = Task.detached(priority: .userInitiated) {
            var contents = try Self.prepareSave(source, bytes: bytes, preserveWhitespace: preserveWhitespace)
            if stageNewCopy {
                contents.stagedNewCopy = try PrivateFileStore.prepareNewDocumentCopy(contents.diskBytes, to: url) {
                    Task.isCancelled
                }
            }
            return contents
        }
        preparingSave = work
        let status = StatusOperationCenter.shared.begin(
            "Preparing the document to save", in: editor, cancelLabel: "Cancel saving the document"
        ) { work.cancel() }
        saveProgress = (status, url.lastPathComponent)
        refreshSaveProgressPanel()
        Task { @MainActor in
            let result = await work.result
            saveProgress = nil
            refreshSaveProgressPanel()
            StatusOperationCenter.shared.end(status)
            do {
                guard !work.isCancelled, !isClosed else { throw CocoaError(.userCancelled) }
                guard saveSource(url, for: saveOperation) == source else {
                    throw DocumentActionError.changedDuringSavePreparation
                }
                preparedSave = (source, try result.get())
                if let validateCopy {
                    // A missing-file Save Copy must never become an in-place NSDocument save.
                    // Revalidate the reviewed document and both paths immediately before this write.
                    defer { preparedSave = nil }
                    preparingSave = nil
                    try validateCopy()
                    if let staged = try result.get().stagedNewCopy {
                        try staged.commit(requireMissing: true)
                    } else {
                        try writeSafely(to: url, ofType: typeName, for: .saveToOperation)
                    }
                    completionHandler(nil)
                    return
                }
                super.save(to: url, ofType: typeName, for: saveOperation) { error in
                    self.preparedSave = nil
                    self.preparingSave = nil
                    // AppKit updates its change count after writeSafely returns. A newer editor
                    // revision still needs another Save even when the coordinated write succeeded.
                    if error == nil, !self.isClosed, self.hasUnsavedState, !self.isDocumentEdited {
                        self.updateChangeCount(.changeDone)
                        self.flushRecovery()
                    }
                    completionHandler(error)
                }
            } catch {
                preparingSave = nil
                completionHandler(error)
            }
        }
    }

    private func applySavedWhitespace(_ edits: ProjectWhitespaceEdits?, revision: UInt) -> Bool {
        guard let edits else { return true }
        var replacements = edits.removals.map {
            TTTextEdit(range: TTByteRange(location: $0.lowerBound, length: $0.count), text: "")
        }
        if !edits.finalNewline.isEmpty {
            replacements.append(
                TTTextEdit(range: TTByteRange(location: edits.originalLength, length: 0), text: edits.finalNewline))
        }
        return editor.applyEdits(replacements, expectedRevision: revision, expectedLength: edits.originalLength)
    }
    private var appendSaveFavorite: AppendFavorite?
    private var savedAppendFavorite: AppendFavorite?
    private var trackFavoriteWrite = false
    private var stagedFavoriteIdentity: FileSignature?

    override func write(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType, originalContentsURL: URL?
    ) throws {
        try super.write(to: url, ofType: typeName, for: saveOperation, originalContentsURL: originalContentsURL)
        if Thread.isMainThread {
            try MainActor.assumeIsolated {
                try appendSaveFavorite?.validate()
                if trackFavoriteWrite {
                    stagedFavoriteIdentity = try? WorkspaceStore.signature(
                        ofRegularFileAt: Self.canonicalDiskURL(url), maximumBytes: Int.max)
                }
            }
        }
    }
    override func writeSafely(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType)
        throws
    {
        precondition(Thread.isMainThread)
        try MainActor.assumeIsolated { try writeSafelyOnMain(to: url, ofType: typeName, for: saveOperation) }
    }
    private func writeSafelyOnMain(
        to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType
    ) throws {
        guard relocation == nil else { throw FormFailure.busy }
        // A write to the document's own file goes to its resolved location, so the bytes checked
        // and the bytes replaced are the same file and a link in the path stays a link.
        let inPlace = fileURL != nil && url == fileURL
        let destination = inPlace ? diskURL ?? url : url
        // A missing file is simply written again. A changed one is refused, except for Save As:
        // there the save panel has already asked the person to replace that file. Any other
        // failure (the path became a link, a folder or unreadable) still stops the save.
        var observed: FileSample?
        let changedOnDisk =
            try inPlace && diskDigest != nil
            && diskState(trustingSettledMetadata: true, changed: { observed = $0 }) == .changed
        if changedOnDisk, saveOperation != .saveAsOperation { throw saveConflict(at: destination, sample: observed) }
        let source = saveSource(url, for: saveOperation)
        let contents: SaveContents
        if let preparedSave {
            guard preparedSave.0 == source else { throw DocumentActionError.changedDuringSavePreparation }
            contents = preparedSave.1
        } else {
            // NSDocument also exposes a synchronous write entry point. It must produce the same bytes.
            contents = try Self.prepareSave(source, bytes: editor.checkedUTF8Data)
        }
        guard contents.edits == nil || !editor.readOnly else { throw DocumentActionError.changeRejected }
        let submitted = contents.diskBytes, submittedFormat = source.format, submittedRevision = source.revision
        savePayload = submitted
        defer { savePayload = nil }
        // DS-D10: what this save is about to replace, read before it is gone, when local history
        // does not already end with it. Save Copy keeps no history: it is not this document's file.
        let history =
            saveOperation == .saveToOperation
            ? nil : LocalHistory.pendingSave(to: destination, knownDigest: inPlace && !changedOnDisk ? diskDigest : nil)
        // The format last read or saved describes the replaced bytes only when they are those
        // bytes; a file another program rewrote is decoded by detection when it is compared.
        let replacedFormat = inPlace && history?.replacedDigest == diskDigest ? savedFormat : nil
        do {
            inPlaceWriteURL = inPlace && Thread.isMainThread ? destination : nil
            defer { inPlaceWriteURL = nil }
            // A directory ACL can grant specific replacement rights. Leave that decision to AppKit,
            // which also reports the folder when atomic replacement is denied.
            if inPlace, let restriction = try FileWriteRestriction.inspect(destination),
                restriction != .folderPermissions
            {
                throw restriction
            }
            let pinned =
                inPlace && saveOperation == .saveOperation
                ? AppendFavorites.shared.favoriteBeforeSaving(destination) : nil
            let favoriteBrowser =
                inPlace && saveOperation == .saveOperation ? EditorServices.current?.workspaceBrowser : nil
            let navigationFavorite = favoriteBrowser?.favoriteBeforeSaving(destination)
            if let appendSaveFavorite {
                guard inPlace, destination.path.utf8.elementsEqual(appendSaveFavorite.path.utf8) else {
                    throw FormFailure.changed
                }
                try appendSaveFavorite.validate()
            }
            trackFavoriteWrite = appendSaveFavorite != nil || pinned != nil || navigationFavorite != nil
            defer {
                trackFavoriteWrite = false
                stagedFavoriteIdentity = nil
            }
            try super.writeSafely(to: destination, ofType: typeName, for: saveOperation)
            if let pinned { AppendFavorites.shared.didSave(pinned, staged: stagedFavoriteIdentity) }
            if let navigationFavorite {
                favoriteBrowser?.didSaveFavorite(navigationFavorite, staged: stagedFavoriteIdentity)
            }
            if appendSaveFavorite != nil, let updated = try? AppendFavorite(at: destination),
                updated.refersTo(stagedFavoriteIdentity)
            {
                savedAppendFavorite = updated
            }

        }
        try dependencies.afterWrite?()
        if let history {
            LocalHistory.recordSave(
                history, bytes: submitted, format: submittedFormat, replacedFormat: replacedFormat, in: self)
        }
        if saveOperation != .saveToOperation, fileURL == source.original, loadEpoch == source.epoch, !isClosed {
            // The baseline is what was submitted. The file's metadata is not recorded here:
            // another writer may already have replaced it, and only a hash can tell.
            diskDigest = WorkspaceStore.fingerprint(submitted)
            diskReadIdentity = try? WorkspaceStore.signature(ofRegularFileAt: destination, maximumBytes: Int.max)
            diskSignature = nil
            externalFile.invalidate()
            // A successful conversion changes the baseline Revert will read from disk.
            if revertEncoding != nil || submittedFormat.encoding != savedFormat.encoding {
                revertEncoding = submittedFormat.encoding
            }
            savedFormat = submittedFormat
            if editor.revision == submittedRevision && format == submittedFormat,
                applySavedWhitespace(contents.edits, revision: submittedRevision)
            {
                savepointMatchesDisk = true
                editor.setSavePoint()
                updateChangeCount(.changeCleared)
            } else {
                savepointMatchesDisk = false
                updateChangeCount(.changeDone)
            }
            flushRecovery()
        }
    }

}

/// Only the canonical URL snapshot crosses NSDocument's file-presenter boundary. The complete
/// mutable state is lock-protected; super/AppKit/editor access and callbacks never run under it.
private final class DocumentDiskLocation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: URL?
    func get() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ next: URL?) {
        lock.lock()
        let displaced = value
        value = next
        lock.unlock()
        withExtendedLifetime(displaced) {}
    }
}

/// NSDocument may ask whether a document is edited from a queue other than main.
private final class QuitHoldFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return held
    }
    func set(_ value: Bool) {
        lock.lock()
        held = value
        lock.unlock()
    }
}

/// Snapshot failure is distinct from successfully capturing an empty editor.
enum EditorCaptureError: LocalizedError, Equatable {
    case incomplete, invalidUTF8
    var errorDescription: String? {
        switch self {
        case .incomplete: return "TextTank could not read the entire editor buffer."
        case .invalidUTF8: return "The editor buffer contains invalid UTF-8 text."
        }
    }
}

/// A native sheet can outlive the document state it described. Only a fresh, explicit
/// decision may compare or copy those inputs. It never resumes a failed save or closes a document.
@MainActor final class SavedVersionDecision: NSObject {
    let id = UUID()
    private weak var document: TextDocument?
    private let url: URL
    private let epoch: UInt
    private let revision: UInt
    private let format: FileFormat
    private let baseline: String?
    private let identity: FileSignature?
    private let digest: String?
    private let requireActivePane: Bool
    private weak var pane: EditorWindowController?
    private var handled = false
    private enum Choice: String { case cancel = "Cancel", compare = "Compare…", keepBoth = "Keep Both" }
    private var choices: [Choice] = []
    var offeredKeepBoth: Bool { choices.contains(.keepBoth) }
    init(
        _ document: TextDocument, at url: URL, observed: FileSignature? = nil, digest: String? = nil,
        requireActivePane: Bool = true
    ) {
        self.document = document
        self.requireActivePane = requireActivePane
        pane = document.presentation
        self.digest = observed == nil ? nil : digest
        self.url = url
        epoch = document.loadEpoch
        revision = document.editor.revision
        format = document.format
        baseline = document.originalDiskFingerprint
        identity =
            observed
            ?? (try? WorkspaceStore.signature(
                ofRegularFileAt: url, maximumBytes: SizePolicy.standard.comparisonText))
    }
    var sameEditorState: Bool {
        guard let document else { return false }
        return document.isOpen && document.diskURL == url && document.loadEpoch == epoch
            && document.editor.revision == revision && document.format == format
    }
    var isCurrent: Bool { sameEditorState && document?.originalDiskFingerprint == baseline }
    var diskStillMatches: Bool {
        guard let identity else { return false }
        return (try? WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: Int(clamping: identity.size)))
            == identity
    }
    var allowsComparison: Bool {
        guard identity != nil, isCurrent, let document, document.presentation?.host.tabCommands.isBusy != true
        else { return false }
        return EditorServices.current?.compare?.canCompareSaved(document) == true
    }
    var allowsKeepingBoth: Bool {
        guard let document, let identity, identity.size <= SizePolicy.standard.comparisonText,
            digest != nil, isCurrent, !document.hasPendingRelocation,
            EditorServices.current?.reviewingTermination() != true, pane?.document === document
        else { return false }
        return pane?.canCopyDocument(requireActivePane: requireActivePane) == true
    }

    func recoveryOptions() -> [String] {
        // AppKit can decorate the same error more than once. Never reinterpret
        // an earlier sheet's index when the comparison window limit changes.
        if choices.isEmpty {
            choices.append(.cancel)
            if allowsComparison { choices.append(.compare) }
            if allowsKeepingBoth { choices.append(.keepBoth) }
        }
        return choices.map(\.rawValue)
    }

    func keepBothAfterDismissal() {
        guard !handled else { return }
        handled = true
        DispatchQueue.main.async { [self] in
            guard allowsKeepingBoth, let pane, let identity, let digest else {
                document?.presentation?.showTransientStatus("The document changed. Check the file again.")
                return
            }
            pane.keepDiskCopy(at: url, identity: identity, digest: digest) { [self] in allowsKeepingBoth }
        }
    }

    func compareAfterDismissal() {
        guard !handled else { return }
        handled = true
        DispatchQueue.main.async { [self] in
            guard allowsComparison, let document, let identity else { return }
            EditorServices.current?.compare?.compareSaved(document, expecting: identity, digest: digest)
        }
    }
    override func attemptRecovery(fromError error: Error, optionIndex index: Int) -> Bool {
        precondition(Thread.isMainThread)
        MainActor.assumeIsolated {
            switch choices.indices.contains(index) ? choices[index] : .cancel {
            case .keepBoth: keepBothAfterDismissal()
            case .compare: compareAfterDismissal()
            case .cancel: handled = true
            }
        }
        return false
    }
    override func attemptRecovery(
        fromError error: Error, optionIndex index: Int, delegate: Any?, didRecoverSelector: Selector?,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        let recovered = attemptRecovery(fromError: error, optionIndex: index)
        ErrorRecoveryReply.send(recovered, to: delegate, selector: didRecoverSelector, contextInfo: contextInfo)
    }
}

/// DS-D10, owner decision B of 23 November 2026: local history on save. Each successful Save or
/// Save As of a file keeps the bytes just written, and before them the bytes that save replaced
/// when history does not already end with those. So the version listed before the newest is
/// exactly what the file held before that save. The copies live in `LocalHistoryStore`, never
/// beside the document; nothing is kept for an untitled document or for Save Copy.
@MainActor enum LocalHistory {
    /// Checks point this at a store in a folder of their own.
    static var store = LocalHistoryStore(directory: AppStorage.url(.localHistory))
    /// An isolated support directory (a check, the bundle smoke run) keeps no history unless
    /// the check sets this.
    static var allowsIsolatedSupport = false
    /// On when the stored setting is on, or absent, in a settings file that could be read. When
    /// Settings.json cannot be read the person's choice is unknown: nothing new is kept and
    /// nothing is deleted or expired until it can be read again.
    static var isEnabled: Bool {
        guard settingsAreReadable, EditorServices.current?.settings?.value.keepsLocalHistory == true else {
            return false
        }
        return storeIsOurs
    }
    static var settingsAreReadable: Bool {
        guard let settings = EditorServices.current?.settings else { return false }
        return settings.loadFailureMessage == nil
    }
    private static var storeIsOurs: Bool { AppStorage.permitsLegacyDefaults || allowsIsolatedSupport }
    /// Versions expire by age and size whether or not new ones are being kept. Only an
    /// unreadable settings file stops that.
    static func pruneAtLaunch() {
        guard settingsAreReadable, storeIsOurs else { return }
        let generation = cacheGeneration
        store.prune { result in
            guard case .success(let change) = result else { return }
            DispatchQueue.main.async { apply(change, generation: generation) }
        }
    }
    /// What this process knows of each file's newest kept version, learned only from the
    /// store's own replies. A path that is absent is unknown: a save of it reads what it is
    /// about to replace and the store decides whether it already has those bytes. Nothing here
    /// ever waits for the store's queue.
    private enum Newest {
        case none
        case digest(String)
    }
    private static var newest: [String: Newest] = [:]
    /// Saves of a path whose record has not been answered yet; its newest version is unknown.
    private static var unanswered: [String: Int] = [:]
    // Clearing history invalidates replies still waiting on the main queue.
    private static var cacheGeneration: UInt = 0
    private static func apply(_ change: LocalHistoryChange, generation: UInt) {
        for (path, digest) in change.newest where unanswered[path] == nil {
            if generation == cacheGeneration {
                newest[path] = digest.map(Newest.digest) ?? Newest.none
            } else {
                newest[path] = nil
            }
        }
    }
    struct PendingSave {
        let path: String
        let replaced: Data?
        let replacedDigest: String?
    }
    /// Called before the write. Nil when this save keeps no history. The bytes about to be
    /// replaced are read here, from the document's own file, unless the store has already said
    /// that its newest version of this file is exactly those bytes.
    static func pendingSave(to destination: URL, knownDigest: String?) -> PendingSave? {
        guard isEnabled, destination.isFileURL else { return nil }
        let path = TextDocument.canonicalDiskURL(destination).path
        if let knownDigest, case .digest(let last)? = newest[path], last == knownDigest {
            return PendingSave(path: path, replaced: nil, replacedDigest: nil)
        }
        guard
            let read = try? WorkspaceStore.readRegularFileSample(destination, maximumBytes: store.limits.versionBytes)
        else { return PendingSave(path: path, replaced: nil, replacedDigest: nil) }
        return PendingSave(path: path, replaced: read.data, replacedDigest: read.sample.digest)
    }
    /// Called after the write succeeded. The store copies and prunes on its own queue; a failure
    /// there never fails the save and is said in the status line.
    static func recordSave(
        _ save: PendingSave, bytes: Data, format: FileFormat, replacedFormat: FileFormat?, in document: TextDocument
    ) {
        let id = document.runtimeID, path = save.path
        newest[path] = nil
        unanswered[path, default: 0] += 1
        let generation = cacheGeneration
        store.record(
            path: path, bytes: bytes, format: format, replaced: save.replaced, replacedFormat: replacedFormat
        ) { result in
            DispatchQueue.main.async {
                let left = (unanswered[path] ?? 1) - 1
                unanswered[path] = left > 0 ? left : nil
                switch result {
                case .success(let change): apply(change, generation: generation)
                case .failure(let error):
                    let reason = error.localizedDescription
                    NSLog("TextTank: an earlier version could not be kept: %@", reason)
                    let open = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
                    open.first { $0.runtimeID == id }?.presentation?.showTransientStatus(
                        "Saved. An earlier version could not be kept: " + reason, seconds: 8)
                }
            }
        }
    }
    /// A file that was renamed or moved takes its history with it. After Save As the earlier
    /// file is still there and keeps its own history; the new file starts one.
    static func fileURLChanged(from old: URL?, to new: URL?) {
        guard isEnabled, let old, let new, old.path != new.path, wasRenamed(old, to: new) else { return }
        newest[old.path] = nil
        newest[new.path] = nil
        let generation = cacheGeneration
        store.relocate(from: old.path, to: new.path) { result in
            guard case .success(let change) = result else { return }
            DispatchQueue.main.async { apply(change, generation: generation) }
        }
    }
    /// The earlier path is gone, or names the same file as the new one: a rename that changes
    /// only the case of a name on a volume that ignores case leaves both spellings "existing".
    nonisolated static func wasRenamed(_ old: URL, to new: URL) -> Bool {
        var before = stat(), after = stat()
        guard lstat(old.path, &before) == 0 else { return true }
        return lstat(new.path, &after) == 0 && before.st_dev == after.st_dev && before.st_ino == after.st_ino
    }
    static func forgetNewest(path: String? = nil) {
        cacheGeneration &+= 1
        if let path { newest[path] = nil } else { newest = [:] }
    }
    /// Nil when Compare with Earlier Version can run for this document; otherwise why not.
    static func unavailableReason(for document: TextDocument) -> String? {
        if !isEnabled { return "Local history is turned off." }
        if document.diskURL == nil {
            return "Save the document first. Earlier versions are kept each time a file is saved."
        }
        if !document.isOpen || EditorServices.current?.reviewingTermination() == true {
            return "The document is no longer available."
        }
        return nil
    }
    nonisolated static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
    /// One row of the list: when, what and how large.
    nonisolated static func title(_ version: LocalHistoryVersion) -> String {
        let dates = DateFormatter()
        dates.dateStyle = .medium
        dates.timeStyle = .medium
        let when = dates.string(from: version.savedAt)
        return (version.kind == .saved ? "Saved " + when : "On disk before the save of " + when)
            + " · " + size(version.byteCount)
    }
    /// The earlier version as fixed text for the comparison's read-only side.
    nonisolated static func snapshot(_ bytes: Data, of version: LocalHistoryVersion, name: String) throws
        -> TextSnapshot
    {
        let decoded =
            try version.format.map { try FileCodec.decode(bytes, encoding: $0.encoding) } ?? FileCodec.decode(bytes)
        let label = String((name + " — earlier version, " + title(version)).prefix(240))
        return try TextSnapshot(
            bytes: Data(decoded.text.utf8), source: .checkpoint(version.id), label: label, format: decoded.format,
            inputScope: .comparison)
    }
    enum ClearChoice: Equatable { case cancel, thisFile, everything }
    /// The words of the Clear Local History confirmation (DS-41, DS-43): what is deleted, how
    /// much, that the files themselves stay, and that it cannot be undone.
    struct ClearPrompt: Equatable {
        let name: String?
        let own: LocalHistoryUsage?
        let all: LocalHistoryUsage
        var offersThisFile: Bool { (own?.versions ?? 0) > 0 && name != nil }
        var message: String { "Clear local history?" }
        static func versions(_ count: Int) -> String { count == 1 ? "1 earlier version" : "\(count) earlier versions" }
        static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }
        var detail: String {
            var text =
                "TextTank keeps \(Self.versions(all.versions)) of \(Self.files(all.files)), \(LocalHistory.size(all.bytes)) in all, as private copies on this Mac."
            if offersThisFile, let own, let name {
                text +=
                    " “\(name)” accounts for \(Self.versions(own.versions)), \(LocalHistory.size(own.bytes)) of that."
            }
            return text
                + " Clearing deletes those copies. Your files and open documents are not changed. This cannot be undone."
        }
        var buttons: [(title: String, choice: ClearChoice)] {
            [("Cancel", .cancel)] + (offersThisFile ? [("Clear This File’s History", .thisFile)] : [])
                + [("Clear All History", .everything)]
        }
    }
    /// A sheet on the workspace window, never an app-modal alert (DS-44). Replaced in checks.
    static var confirmClear: (ClearPrompt, NSWindow, @escaping (ClearChoice) -> Void) -> Void = {
        prompt, window, reply in
        let alert = TTAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.message
        alert.informativeText = prompt.detail
        for (index, button) in prompt.buttons.enumerated() {
            let added = alert.addButton(withTitle: button.title, role: index == 0 ? .cancel : .action)
            added.hasDestructiveAction = index != 0
        }
        alert.beginSheetModal(for: window) { response in
            guard case .button(let index) = TTAlert.Result(response), prompt.buttons.indices.contains(index) else {
                reply(.cancel)
                return
            }
            reply(prompt.buttons[index].choice)
        }
    }
    /// Compare › Clear Local History…. Says so when there is nothing to clear. The counts and the
    /// deletion are the store's asynchronous work; the main thread never waits for it.
    static func clear(for document: TextDocument?, in host: WorkspaceWindowController) {
        let path = document?.diskURL?.path, name = path == nil ? nil : document?.displayName
        let window = HostReference(host)
        store.summary(forPath: path) { own, all in
            DispatchQueue.main.async {
                guard let host = window.host else { return }
                confirm(ClearPrompt(name: name, own: own, all: all), path: path, in: host)
            }
        }
    }
    /// Carries the workspace window through the store's reply; read on the main thread only.
    private final class HostReference: @unchecked Sendable {
        weak var host: WorkspaceWindowController?
        init(_ host: WorkspaceWindowController) { self.host = host }
    }
    private static func confirm(_ prompt: ClearPrompt, path: String?, in host: WorkspaceWindowController) {
        guard prompt.all.versions > 0 else {
            host.showTabMessage("No earlier versions are kept, so there is nothing to clear.")
            return
        }
        guard let window = host.window, window.attachedSheet == nil else { return }
        let reference = HostReference(host)
        confirmClear(prompt, window) { choice in
            guard choice != .cancel, choice == .everything || path != nil else { return }
            let target = choice == .thisFile ? path : nil
            store.clear(path: target) { result in
                DispatchQueue.main.async {
                    forgetNewest(path: target)
                    switch result {
                    case .failure(let error):
                        reference.host?.showTabMessage(
                            "Local history could not be cleared. " + error.localizedDescription)
                    case .success(let removed):
                        reference.host?.showTabMessage(
                            target == nil
                                ? "Cleared \(ClearPrompt.versions(removed.versions)) of \(ClearPrompt.files(removed.files))."
                                : "Cleared \(ClearPrompt.versions(removed.versions)) of this file.")
                    }
                }
            }
        }
    }
}
