import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var captureReady = false
    lazy var capture = CaptureController(
        settings: settings,
        available: { [weak self] in
            guard let self else { return false }
            return self.captureReady && self.canManageWorkspaces && !self.launchReviewSuspended
                && self.knownWorkspace?.tabCommands.isBusy != true
                && self.knownWorkspace?.tabCommands.isReopening != true
                && self.knownWorkspace?.tabCommands.isTerminating != true && NSApp.modalWindow == nil
        })
    @objc func toggleCapture(_ sender: Any?) { capture.toggle(sender) }
    var firstLaunchProfile = false
    var helpResourceDirectory = Bundle.main.resourceURL
    private var defaultDocumentLaunch = false
    private var automaticSession: AutomaticSession?
    private var restoreFocusOnQuitCancel: (() -> Void)?
    var smokeFile: URL?
    private weak var knownWorkspace: WorkspaceWindowController?
    lazy var workspaceWindow: WorkspaceWindowController = {
        let host = WorkspaceWindowController()
        knownWorkspace = host
        return host
    }()
    @MainActor override init() { super.init() }
    @MainActor lazy var workspace: WorkspaceController = {
        let controller = WorkspaceController()
        controller.activeDocument = { [weak self] in self?.currentDocument }
        return controller
    }()
    let symbolLinks = SymbolLinkNavigator()
    @MainActor let symbolChooser = WorkspaceSymbolChooser()
    private var collectionsPanel: SmartCollectionsPanel?
    @objc func showSmartCollections(_ sender: Any?) {
        guard canManageWorkspaces else { return }
        if collectionsPanel == nil {
            collectionsPanel = SmartCollectionsPanel(
                roots: { [weak self] in
                    self?.workspaceBrowser.store.state.folders ?? []
                },
                open: { [weak self] entry, member in
                    guard let self, self.canManageWorkspaces else { throw FormFailure.busy }
                    try await self.workspaceBrowser.openCollectionMember(member, in: entry)
                })
        }
        collectionsPanel?.show()
    }
    @MainActor lazy var workspaceBrowser: WorkspaceBrowserController = {
        let controller = WorkspaceBrowserController()
        controller.rootsChanged = { [weak self] in
            self?.collectionsPanel?.rootsChanged()
            self?.initializedFolderSearch?.workspaceRootsChanged()
        }
        controller.reviewFavoriteSession = { [weak self] url, session in
            self?.workspace.openSession(at: url, captured: session)
        }
        controller.languageTools.searchPath = { [weak self] in self?.settings.value.toolSearchPath }
        controller.currentDocument = { [weak self] in self?.currentDocument }
        return controller
    }()
    @MainActor let settings = SettingsController(
        onApply: EditorSettingsApplication.apply,
        onStatus: { message in
            EditorServices.current?.activePresentation?.showTransientStatus(message)
        })
    let recentDocumentsMenu = RecentDocumentsMenu()
    private weak var initializedFolderSearch: FolderSearchController?
    @MainActor lazy var folderSearch: FolderSearchController = {
        let controller = FolderSearchController()
        initializedFolderSearch = controller
        controller.displayTabWidth = { [weak self] in self?.settings.value.tabWidth ?? 4 }
        controller.filterCatalog = { [weak self] in self?.languages.catalog }
        controller.workspaceRoots = { [weak self] in self?.workspaceBrowser.store.state.folders ?? [] }
        return controller
    }()
    /// The document window focused last. Written where focus changes (a view's onFocus, a
    /// document window becoming main, the status menu); never by a getter.
    private(set) weak var lastDocumentController: EditorWindowController?
    /// The one definition of "current" for every controller: the main window when it is a
    /// document window, otherwise the document window focused last, because Find and Replace,
    /// a Run result or another auxiliary window may be main. Nil once that document has closed.
    var currentDocumentController: EditorWindowController? {
        let controller = knownWorkspace.map { $0.active } ?? lastDocumentController
        guard !CompareCommandScope.blocksWorkspace, let controller, !controller.isRetired,
            !controller.host.isMutatingGroups,
            (controller.document as? TextDocument)?.isOpen == true
        else { return nil }
        return controller
    }
    var currentDocument: TextDocument? { currentDocumentController?.document as? TextDocument }
    var currentEditor: TTEditor? { currentDocumentController?.activeEditor }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard knownWorkspace?.isMutatingGroups != true else { return false }
        switch item.action {
        case #selector(openAsCopy(_:)): return canOpenAsCopy
        case #selector(toggleCapture(_:)):
            item.state = capture.enabled ? .on : .off
            return true
        case #selector(showSmartCollections(_:)), #selector(manageNamedWorkspaces(_:)),
            #selector(manageReviewAnnotations(_:)), #selector(manageNamedBookmarkSets(_:)):
            return canManageWorkspaces
        case #selector(CompareController.performCompareCommand(_:)):
            return CompareController.key?.validateMenuItem(item) ?? false
        case #selector(actualSize(_:)):
            return CompareController.key != nil || currentDocumentController?.canZoom(by: 0) == true
        case #selector(newDocument(_:)), #selector(clearLocalHistory(_:)): return !CompareCommandScope.blocksWorkspace
        case #selector(reviewConflicts(_:)):
            let pending = ConflictQueue.rows().count
            item.toolTip =
                pending == 0
                ? "No open file has changed on disk."
                : "Review \(pending) changed file\(pending == 1 ? "" : "s") in one list."
            return pending > 0 && !CompareCommandScope.blocksWorkspace
        case #selector(performTabCommand(_:)):
            guard let raw = item.representedObject as? String, let command = TabCommand(rawValue: raw) else {
                return false
            }
            if let host = knownWorkspace {
                return host.tabCommands.configure(item, command: command, target: host.model.activeTab?.id)
            }
            let state =
                knownWorkspace?.tabCommands.state(command, target: knownWorkspace?.model.activeTab?.id)
                ?? (
                    enabled: false,
                    reason: command == .reopen
                        ? "There are no closed file tabs to reopen." : "There is no open tab to act on."
                )
            item.toolTip = state.reason
            return state.enabled
        case #selector(findNextShared(_:)), #selector(findPreviousShared(_:)),
            #selector(nextDocumentTab(_:)), #selector(previousDocumentTab(_:)):
            return currentDocumentController != nil
        case #selector(findInRenderedPreview(_:)):
            return currentDocumentController?.canFindInRenderedPreview == true
        case #selector(showTabOverview(_:)):
            return knownWorkspace != nil && canShowTabOverview
        case #selector(showDocumentTabs(_:)): return knownWorkspace?.presentations.isEmpty == false
        default:
            return true
        }
    }
    lazy var snippets = SnippetController(editor: { [weak self] in self?.currentEditor })
    @MainActor lazy var languages: LanguageController = {
        let controller = LanguageController(
            editorProvider: { [weak self] in self?.currentEditor },
            languageProvider: { [weak self] in
                self?.currentDocument?.languageIdentifier ?? LanguageProfile.plainTextID
            },
            setLanguage: { [weak self] id in self?.currentDocument?.noteAppliedLanguage(id) })
        controller.functionGrammar = { [weak self] in self?.currentDocument?.structureGrammar }
        controller.functionStructure = { [weak self] in self?.currentDocument?.structureMap }
        controller.functionSettings = settings
        controller.siblingViews = { editor in
            for case let document as TextDocument in NSDocumentController.shared.documents {
                let views = document.presentations.flatMap(\.views)
                if views.contains(where: { $0 === editor }) { return views.filter { $0 !== editor } }
            }
            return []
        }
        controller.openDocuments = {
            NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.map {
                ($0.languageIdentifier, $0.editor)
            }
        }
        // The chooser lists first what the document's name and first line suggest, and is a
        // sheet on the workspace window.
        controller.detectedLanguage = { [weak self, weak controller] in
            guard let document = self?.currentDocument else { return nil }
            // Only a "#!" first line is read from the text. A document too large to copy for
            // that on the main thread is detected by its name alone.
            let editor = document.editor
            let sample =
                editor.byteLength <= 1_048_576 ? String(decoding: editor.utf8Data.prefix(512), as: UTF8.self) : ""
            return controller?.detect(filename: document.fileURL?.lastPathComponent ?? "", text: sample)
        }
        controller.chooserParent = { [weak self] in self?.currentDocumentController?.hostWindow }
        return controller
    }()
    // The providers below only answer "which editor". A macro recording is invalidated where
    // an action is committed, through each controller's hook, never by asking for the editor.
    @MainActor lazy var runner: RunController = {
        let controller = RunController()
        controller.buildLibraryChanged = { [weak self] in self?.knownWorkspace?.refreshBuildToolbar() }
        controller.buildAvailabilityChanged = { [weak self] in self?.knownWorkspace?.validateToolbar() }
        controller.openBuildLocation = { [weak self] url, line, column in
            guard let self,
                workspaceBrowser.store.state.folders.contains(where: { WorkspaceBuildPreparation.contains(url, in: $0) }
                )
            else { throw FormFailure.changed }
            let origin = workspaceWindow.active.flatMap { VisitedPlace($0) }
            guard let doc = try workspaceBrowser.openOfferingEncoding(url) else { return false }
            doc.editor.show(line: line, column: column)
            if let origin, origin.tab == workspaceWindow.active?.tabID { workspaceWindow.visitHistory.depart(origin) }
            macros.invalidateRecording(reason: "Opening a build problem is not recorded in macros.")
            return true
        }
        controller.workspaceFolders = { [weak self] in self?.workspaceBrowser.store.state.folders ?? [] }
        controller.comparisonService = { [weak self] in self?.compare }
        controller.toolSearchPath = { [weak self] in self?.settings.value.toolSearchPath }
        controller.editor = { [weak self] in self?.currentEditor }
        controller.onUnrecordableAction = { [weak self] in
            self?.macros.invalidateRecording(reason: "External execution is never recorded in macros.")
        }
        controller.file = { [weak self] in self?.currentDocument?.fileURL }
        return controller
    }()
    @MainActor lazy var utilities: UtilityController = {
        let controller = UtilityController(activeEditor: { [weak self] in self?.currentEditor })
        controller.onUnrecordableEdit = { [weak self] in
            self?.macros.invalidateRecording(reason: "Text utilities are not recorded in macros yet.")
        }
        return controller
    }()
    @MainActor lazy var searchController: SearchController = {
        let controller = SearchController()
        controller.readFindText = { EditorWindowController.findPasteboardText }
        controller.sharedFlagsChanged = {
            for case let document as TextDocument in NSDocumentController.shared.documents {
                document.presentations.forEach { $0.acceptSharedFindFlags() }
            }
        }
        controller.writeFindText = { text in EditorWindowController.findPasteboardText = text }
        // DS-35, one Find: text typed in the window or in any find bar is shown by all the others.
        controller.sharedTextChanged = { source in
            for case let document as TextDocument in NSDocumentController.shared.documents {
                document.presentations.forEach { if $0 !== source { $0.acceptSharedFindText() } }
            }
        }
        controller.historyChanged = {
            for case let document as TextDocument in NSDocumentController.shared.documents {
                document.presentations.forEach { $0.refreshFindHistory() }
            }
        }
        controller.adoptFindPasteboard()
        controller.currentEditor = { [weak self] in self?.currentEditor }
        // One view per document, and the one the person last worked in: Find Next compares
        // these with the current editor, and a replace reads that view's selection.
        controller.openEditors = {
            NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.activeEditor }
        }
        return controller
    }()
    var namedWorkspaceTask: Task<Void, Never>?
    var canManageWorkspaces: Bool {
        !reviewingTermination && !CompareCommandScope.blocksWorkspace && namedWorkspaceTask == nil
            && knownWorkspace?.hasAttachedSheet != true && knownWorkspace?.isMutatingGroups != true
    }
    private var reviewingTermination = false
    private weak var initializedCompare: CompareService?
    @MainActor lazy var compare: CompareService = {
        let value = CompareService()
        initializedCompare = value
        value.prepareSelectedChange = { [weak self] destination in
            self?.macros.prepareUnrecordedChange(
                in: destination,
                reason: "Applying selected comparison changes cannot be recorded. No partial macro will be saved.")
        }
        value.currentEditor = { [weak self] in self?.currentEditor }
        value.visibleEditors = { [weak self] in self?.knownWorkspace?.visibleComparisonEditors }
        return value
    }()
    @MainActor lazy var macros = MacroController(editorProvider: { [weak self] in self?.currentEditor })
    let commandDiscovery = CommandDiscovery()
    private weak var initializedAutomations: AutomationController?
    @MainActor lazy var automations: AutomationController = {
        let controller = AutomationController(
            editorProvider: { [weak self] in self?.currentEditor }, newDocument: AppDelegate.openAutomationOutput)
        controller.commandDiscovery = { [weak self] in
            self?.commandDiscovery.show(editor: { [weak self] in self?.currentEditor })
        }
        initializedAutomations = controller
        controller.canStartTransfer = { [weak self] in
            guard let self else { return false }
            return !self.reviewingTermination && !self.launchReviewSuspended
        }
        controller.snippetManagerOpen = { [weak self] in self?.snippets.isManaging == true }
        controller.transferStatus = { [weak self] message in
            self?.currentDocumentController?.showTransientStatus(message, seconds: 8)
        }
        controller.taskSourceFocused = { [weak self] in
            guard let source = self?.currentDocumentController else { return false }
            return source.sourceOwnsCommandFocus && source.viewMode != .preview && !source.previewHasFocus
        }
        controller.onQuietExportResult = { [weak self] message in
            let window = self?.currentDocumentController
            window?.showTransientStatus(
                message,
                compactMessage: Strings.text(
                    "status.remindersAdded", "Items were added in Reminders. Editor Undo does not remove them."),
                seconds: 8, announce: false)
        }
        controller.comparisonService = { [weak self] in self?.compare }
        controller.prepareTransformedPaste = { [weak self] editor in
            self?.macros.prepareUnrecordedChange(in: editor, reason: "Paste Through changed the recorded document.")
        }
        controller.onInvocation = { [weak self] in
            self?.macros.invalidateRecording(
                reason: "An automation was invoked during macro recording. Automation side effects are not recorded.")
        }
        return controller
    }()
    @MainActor private static func openAutomationOutput(_ text: String) {
        DocumentFactory.makeUntitled(populate: { doc in
            doc.editor.text = text
            doc.editor.setLineEndingMode(LineEnding.detect(in: text).nativeMode)
        })
    }
    /// The reason often arrives inside an editor callback, and for a click while the button is
    /// still down. A modal alert then would swallow the mouse-up and leave the editor dragging,
    /// so the alert waits for a later turn with no button pressed.
    private func explainDiscardedRecording(_ reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard NSEvent.pressedMouseButtons == 0 else {
                self?.explainDiscardedRecording(reason)
                return
            }
            TTAlert.explain(
                "Macro recording was discarded",
                detail: reason + " Choose Stop Recording, then Start Recording to record again."
                    + " The previous recording is kept.")
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        startForegroundInterfaceIfNeeded()
        if settings.value.systemTextReplacements == true { settings.refreshReplacementSnippets() }
        let front = currentDocument
        front?.externalFile.setApplicationActive(true)
        front?.externalFile.check(prioritized: true)
        for case let document as TextDocument in NSDocumentController.shared.documents where document !== front {
            document.externalFile.setApplicationActive(true)
            document.externalFile.check()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        for case let document as TextDocument in NSDocumentController.shared.documents {
            document.externalFile.setApplicationActive(false)
        }
    }

    private var replacementRetentionTimer: DispatchSourceTimer?
    private func startReplacementRetention() {
        let cleanup = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "TextTank.folder-replacement-retention", qos: .utility))
        cleanup.schedule(deadline: .now() + 2, repeating: .seconds(86_400), leeway: .seconds(120))
        cleanup.setEventHandler {
            do {
                if try FolderReplacementHistory.prune().needsReview != 0 {
                    NSLog("Some private folder replacement backups could not be cleaned up.")
                }
            } catch { NSLog("Folder replacement backup cleanup needs review in Find in Folder.") }
        }
        replacementRetentionTimer = cleanup
        cleanup.resume()
    }
    private lazy var commandLine = CommandLineController { [weak self] in self?.compare }
    @objc func handleCommandLine(_ notice: Notification) {
        guard let raw = notice.userInfo?["request"] as? String,
            let id = UUID(uuidString: raw)
        else { return }
        Task { await commandLine.accept(id) }
    }
    @objc func installCommandLine(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "Install the tt Command-Line Tool"
        panel.message = "Choose a folder you own for a link to TextTank’s tt tool."
        panel.prompt = "Install"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            do {
                let path = try CommandLineController.install(
                    helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tt"), in: url)
                self?.knownWorkspace?.showTabMessage("Installed tt at " + path.path)
            } catch { TTAlert.present(error) }
        }
    }
    private lazy var textServices = TextServices(
        newDocument: Self.openAutomationOutput,
        permitsQuotation: { [weak self] in
            guard let self else { return false }
            return self.captureReady && !self.launchReviewSuspended && !self.reviewingTermination
                && self.namedWorkspaceTask == nil
        })

    func installTextServices() {
        NSApp.servicesProvider = textServices
        NSApp.registerServicesMenuSendTypes([.string], returnTypes: [.string])
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        installTextServices()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleCommandLine(_:)),
            name: TTInvocation.wakeName, object: String(ProcessInfo.processInfo.processIdentifier),
            suspensionBehavior: .deliverImmediately)
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleOpenTextURL(_:reply:)), forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }
    @objc func handleOpenTextURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        do {
            guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else {
                throw TextOpenRequest.invalidURL
            }
            let navigate: @MainActor () async throws -> Void
            if ComparisonLink.recognizes(raw) {
                try ComparisonLink(raw).review(in: self)
                return
            } else if SymbolLink.recognizes(raw) {
                let link = try SymbolLink(raw)
                navigate = {
                    if !MovedLinks.knows(link.file) {
                        let current = ExactLocation.navigationStillCurrent()
                        do { return try await self.symbolLinks.open(link, in: self) } catch
                            where error.isFileNotFound && current()
                        {}
                    }
                    try await MovedLinks.recover(.symbol(link), in: self)
                }
            } else if String(decoding: raw.utf8.prefix(17), as: UTF8.self).lowercased() == "texttank://range?" {
                let link = try SourceRangeLink(raw)
                navigate = { try await MovedLinks.recover(.range(link), in: self) }
            } else {
                let link = try TextOpenRequest(raw)
                if !MovedLinks.knows(link.file) {
                    do {
                        _ = try FileResidency.withoutDownloads { try link.open() }
                        return
                    } catch  where error.isFileNotFound {}
                }
                navigate = { try await MovedLinks.recover(.point(link), in: self) }
            }
            let manager = NSAppleEventManager.shared()
            let suspension = manager.suspendCurrentAppleEvent()
            Task { @MainActor in
                defer { if let suspension { manager.resume(withSuspensionID: suspension) } }
                do {
                    try await navigate()
                } catch {
                    let descriptor = suspension.map { manager.replyAppleEvent(forSuspensionID: $0) } ?? reply
                    reportLinkError(error, reply: descriptor)
                }
            }
        } catch {
            reportLinkError(error, reply: reply)
        }
    }
    private func reportLinkError(_ error: Error, reply: NSAppleEventDescriptor) {
        if (error as? CocoaError)?.code == .userCancelled {
            reply.setParam(NSAppleEventDescriptor(int32: Int32(userCanceledErr)), forKeyword: keyErrorNumber)
            return
        }
        reply.setParam(NSAppleEventDescriptor(int32: Int32(paramErr)), forKeyword: keyErrorNumber)
        reply.setParam(NSAppleEventDescriptor(string: error.localizedDescription), forKeyword: keyErrorString)
        knownWorkspace?.showTabMessage(error.localizedDescription)
    }
    private enum LaunchInterface { case waitingForLaunch, waitingForForeground, started }
    private var launchInterface = LaunchInterface.waitingForLaunch

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard launchInterface == .waitingForLaunch else { return }
        defaultDocumentLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true
        launchInterface = .waitingForForeground
        if smokeFile != nil || NSApp.isActive { startForegroundInterfaceIfNeeded() }
    }

    /// A background App Intent can finish entirely inside the app's normal process without
    /// displaying startup alerts, restoring tabs, seeding manager presets or starting a session timer.
    private func startForegroundInterfaceIfNeeded() {
        guard launchInterface == .waitingForForeground else { return }
        launchInterface = .started
        buildMenus()
        settings.onCaptureChange = { [weak self] in self?.capture.refresh() }
        settings.apply()
        searchController.onCommand = { [weak self] options, action, editor in
            self?.macros.recordSearch(.init(options: options, action: action), editor: editor)
        }
        searchController.onUnrecordableCommand = { [weak self] reason in
            self?.macros.invalidateRecording(reason: reason)
        }
        folderSearch.onUnrecordableCommand = { [weak self] reason in
            self?.macros.invalidateRecording(reason: reason)
        }
        languages.onUnrecordableCommand = { [weak self] reason in
            self?.macros.invalidateRecording(reason: reason)
        }
        // F67: the person hears and reads at once that the recording can no longer be saved.
        macros.onInvalidated = { [weak self] reason in
            NSSound.beep()
            self?.explainDiscardedRecording(reason)
        }
        macros.searchPlayback = { [weak self] search, editor in
            guard let self else { throw MacroError.invalid("Search controller unavailable.") }
            var options = SearchOptions()
            options.query = search.query
            options.replacement = search.replacement
            options.mode = SearchOptions.Mode(rawValue: search.mode) ?? .normal
            options.matchCase = search.matchCase
            options.wholeWord = search.wholeWord
            options.dotMatchesNewline = search.dotMatchesNewline
            options.wrap = search.wrap
            try self.searchController.playRecorded(options: options, action: search.action, on: editor)
        }
        if let message = settings.loadFailureMessage {
            let alert = TTAlert()
            alert.alertStyle = .warning
            alert.messageText = "Settings could not be read"
            alert.informativeText = message
            _ = alert.runModal()
        }
        if let message = settings.value.unavailableFontNotice {
            Announce.say(message)
            lastDocumentController?.showTransientStatus(message, seconds: 8, announce: false)
        }
        if settings.shortcutLoadNotice != nil {
            let message =
                "Some saved shortcuts were ignored. Other settings remain in use. Open Settings to review them; the original settings file is preserved."
            Announce.say(message)
            lastDocumentController?.showTransientStatus(message, seconds: 8, announce: false)
        }
        if let message = languages.loadFailureMessage {
            let alert = TTAlert()
            alert.alertStyle = .warning
            alert.messageText = "Language profiles could not be read"
            alert.informativeText = message
            _ = alert.runModal()
        }
        if let smokeFile {
            openSmokeDocument(smokeFile)
            return
        }
        startReplacementRetention()
        // Local history's thirty-day limit also holds for a file that is not saved again.
        LocalHistory.pruneAtLaunch()
        TextDocument.recovery.scanForLaunch { [weak self] result in
            self?.launchInventory = result
            self?.deliverLaunchInventory()
        }
    }
    private var launchInventory: Result<RecoveryInventory, Error>?
    private var launchReviewSuspended = false
    private func deliverLaunchInventory() {
        guard !launchReviewSuspended, !reviewingTermination,
            (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true,
            let result = launchInventory
        else { return }
        launchInventory = nil
        var sessionNotices: [String] = []
        restoreLaunchDocuments(
            createUntitledIfEmpty: !CommandLine.arguments.contains("--texttank-external-request"),
            welcomeIfEmpty: firstLaunchProfile && defaultDocumentLaunch,
            recovery: try? result.get(),
            review: { originals in self.restoreRecovery(result, originals: originals) }
        ) {
            sessionNotices.append(contentsOf: $0)
        }
        showSessionNotices(sessionNotices)
        captureReady = true
        capture.refresh()
    }
    /// Restore and recovery review finish before reporting skipped paths in their workspace.
    func showSessionNotices(_ notices: [String]) {
        guard !notices.isEmpty, let window = workspaceWindow.window else { return }
        let alert = TTAlert()
        alert.messageText = "Some session items need review"
        alert.informativeText =
            notices.prefix(12).joined(separator: "\n")
            + (notices.count > 12 ? "\n…and \(notices.count - 12) more." : "")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { _ in }
    }
    /// Restore verified named drafts and untitled copies in their session positions. Unmatched
    /// named copies stay available for recovery review.
    func restoreLaunchDocuments(
        createUntitledIfEmpty: Bool = true, welcomeIfEmpty: Bool = false, recovery: RecoveryInventory? = nil,
        review: ([URL: TextDocument]) -> Void, report: ([String]) -> Void
    ) {
        let session = AutomaticSession()
        session.keepsUntitled = { [weak self] document, quitting in
            quitting
                ? document.isHeldForQuit
                : self?.settings.value.keepsUntitledOnQuit == true && document.isEditedUntitled
        }
        automaticSession = session
        var originals = [URL: TextDocument]()
        let keeps = settings.value.keepsUntitledOnQuit
        var copies = [UUID: RecoveryHeader]()
        if keeps, let recovery {
            let live = Set(NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.recoveryID })
            for header in recovery.headers where !live.contains(header.id) { copies[header.id] = header }
        }
        var restoredUntitled = 0, restoredFiles = 0
        func reopenUntitled(_ id: UUID, language: String? = nil, lineEnding: String? = nil) -> TextDocument? {
            guard let header = copies.removeValue(forKey: id),
                let snapshot = try? TextDocument.recovery.load(listed: header),
                let document = try? TextDocument.openKeptUntitled(
                    snapshot, language: language, lineEnding: lineEnding.flatMap(LineEnding.init(rawValue:)))
            else { return nil }
            restoredUntitled += 1
            return document
        }
        do {
            if var state = try session.read() {
                // The sidebar is part of the window, like its frame: it comes back whether or
                // not last session's documents do. An older file has no sidebar keys and
                // leaves it hidden.
                workspaceWindow.applySidebar(from: state.layout)
                if !settings.value.reopensLastSession { state = try state.untitledOnly() }
                if settings.value.reopensLastSession || (keeps && (state.untitled != nil || !state.files.isEmpty)) {
                    let result = session.reopen(
                        state, in: workspaceWindow,
                        restoreFile: { item, doc in
                            guard keeps, let record = item.kept, let header = copies[item.id.rawValue],
                                header.revision == record.revision, let original = header.originalURL,
                                URL(string: original)?.standardizedFileURL == item.url.standardizedFileURL,
                                let snapshot = try? TextDocument.recovery.load(listed: header),
                                (try? doc.applyKeptFile(snapshot, record: record)) != nil
                            else { return }
                            copies.removeValue(forKey: item.id.rawValue)
                            restoredFiles += 1
                        }
                    ) {
                        reopenUntitled($0.id.rawValue, language: $0.language, lineEnding: $0.lineEnding)
                    }
                    originals = result.files
                    if !result.notices.isEmpty { report(result.notices) }
                }
            }
        } catch {
            if settings.value.reopensLastSession { report([error.localizedDescription]) }
        }
        // Untitled copies no session placed. A copy that names a file is a draft of that file
        // and keeps the Recover question.
        let unplaced = copies.values.filter { $0.originalURL == nil }.sorted { $0.savedAt < $1.savedAt }
        let appended = unplaced.compactMap { reopenUntitled($0.id) }
        if knownWorkspace?.active == nil { appended.last?.showWindows() }
        if let active = knownWorkspace?.active {
            active.showWindow(nil)
        } else {
            for doc in NSDocumentController.shared.documents {
                if doc.windowControllers.isEmpty { doc.makeWindowControllers() }
                doc.showWindows()
            }
        }
        review(originals)
        let controller = NSDocumentController.shared
        if createUntitledIfEmpty, controller.documents.isEmpty,
            (controller as? TextDocumentController)?.largeOpens.isEmpty != false
        {
            if welcomeIfEmpty {
                do { try openHelpDocument(welcome: true) } catch {
                    newDocument(nil)
                    report([error.localizedDescription])
                }
            } else {
                newDocument(nil)
            }
        }
        if restoredFiles > 0 {
            let count = restoredFiles + restoredUntitled
            knownWorkspace?.showTabMessage(
                count == 1
                    ? "Restored 1 document with unsaved edits." : "Restored \(count) documents with unsaved edits.")
        } else if restoredUntitled > 0 {
            // DS-40: a quiet status message, announced, never an alert.
            knownWorkspace?.showTabMessage(Self.restoredUntitledNotice(restoredUntitled))
        }
        session.start { [weak self] in self?.checkpointSession() }
    }
    nonisolated static func restoredUntitledNotice(_ count: Int) -> String {
        count == 1
            ? "Restored 1 untitled document with unsaved text. It is still unsaved."
            : "Restored \(count) untitled documents with unsaved text. They are still unsaved."
    }
    func checkpointSession() {
        automaticSession?.checkpoint(knownWorkspace) { [weak self] error in
            self?.knownWorkspace?.showTabMessage("The last session could not be saved. " + error.localizedDescription)
        }
    }
    private func commitSession() -> Bool {
        let named = quitHeld.filter { $0.fileURL != nil && $0.isHeldForQuit }
        do {
            let committed = try automaticSession?.commit(knownWorkspace)
            if named.isEmpty {
                if committed == false {
                    knownWorkspace?.showTabMessage("The existing last-session file was preserved.")
                }
                return true
            }
            guard committed == true, let url = automaticSession?.url, let recorded = try LastSessionLayout.read(url)
            else { return false }
            return named.allSatisfy { doc in
                guard let kept = doc.keptFileRecord else { return false }
                return recorded.files.contains {
                    $0.id.rawValue == doc.recoveryID && $0.kept == kept
                        && $0.url == doc.fileURL?.standardizedFileURL
                }
            }
        } catch {
            if !named.isEmpty { return false }
            let alert = TTAlert()
            alert.messageText = "The last session could not be confirmed"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            _ = alert.runModal()
            return true
        }
    }
    /// Exercise the production document controller and create the document's real window offscreen.
    private func openSmokeDocument(_ file: URL) {
        let controller = NSDocumentController.shared
        controller.openDocument(withContentsOf: file, display: false) { document, _, error in
            guard let document = document as? TextDocument, let opened = document.fileURL,
                opened.standardizedFileURL.resolvingSymlinksInPath() == file.resolvingSymlinksInPath(),
                controller.documents.contains(document),
                let presentation = document.presentation, presentation.hostWindow != nil
            else {
                TextTankApplication.smokeFailure(
                    error?.localizedDescription ?? "No file-backed editor window.",
                    cleanup: AppStorage.supportDirectory)
            }
            struct Status: Encodable {
                let file: String
                let editorBytes: Int
                let windowCreated: Bool
            }
            do {
                let status = Status(
                    file: opened.path, editorBytes: Int(document.editor.byteLength), windowCreated: true)
                var data = try JSONEncoder().encode(status)
                data.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: data)
            } catch {
                TextTankApplication.smokeFailure(error.localizedDescription, cleanup: AppStorage.supportDirectory)
            }
            document.close()
            NSApp.stop(nil)
            // Wake AppKit if this completion arrived from a dispatched callback.
            if let event = NSEvent.otherEvent(
                with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                data1: 0, data2: 0)
            {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }
    /// Installation is explicit and follows TextDocumentController construction in main.
    /// Weak providers preserve the lazy feature graph without retaining a discarded composition root.
    @MainActor func installEditorServices() {
        if let controller = NSDocumentController.shared as? TextDocumentController {
            // AppKit reviews and closes the documents itself before it asks this delegate about
            // quitting, so the untitled documents are held here, before that review looks (DS-D9).
            controller.willReviewOpenDocuments = { [weak self] in
                PromisedFiles.cancelPending()
                self?.captureQuitFocus()
                self?.initializedCompare?.cancelPendingSavedComparisons()
                self?.holdDocumentsForQuit()
                self?.automaticSession?.beginReview(self?.knownWorkspace)
            }
            controller.didReviewOpenDocuments = { [weak self] accepted in
                if !accepted { self?.releaseQuitHolds() }
                self?.automaticSession?.nativeReviewEnded(accepted: accepted)
                DispatchQueue.main.async { [weak self] in self?.deliverLaunchInventory() }
            }
            controller.didRegisterDocument = { [weak self] in self?.automaticSession?.documentOpened() }
        }
        var services = EditorServices()
        services.activePresentationProvider = { [weak self] in self?.currentDocumentController }
        services.workspaceHostProvider = { [weak self] in self?.workspaceWindow }
        services.workspaceBrowserProvider = { [weak self] in self?.workspaceBrowser }
        services.isAvailable = { [weak self] in self != nil }
        services.settingsProvider = { [weak self] in self?.settings }
        services.languagesProvider = { [weak self] in self?.languages }
        services.macrosProvider = { [weak self] in self?.macros }
        services.runnerProvider = { [weak self] in self?.runner }
        services.automationsProvider = { [weak self] in self?.automations }
        services.reviewingTermination = { [weak self] in
            self?.reviewingTermination == true
                || (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments == true
        }
        services.compareProvider = { [weak self] in self?.compare }
        services.searchProvider = { [weak self] in self?.searchController }
        services.newDocument = { [weak self] in self?.newDocument($0) }
        services.noteActiveController = { [weak self] in self?.noteActive($0) }
        services.openSessionFile = { [weak self] in self?.workspace.openSession(at: $0) }
        EditorServices.current = services
    }
    func noteActive(_ controller: EditorWindowController?) {
        if let controller { knownWorkspace = controller.host }
        lastDocumentController = controller
    }
    /// Compare › Clear Local History… (DS-D10): for the current file, or for everything, after a
    /// confirmation sheet. It deletes private copies only.
    private var conflictQueue: ConflictQueue?
    /// 031: one list for every open document whose saved file changed outside TextTank.
    @objc func reviewConflicts(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        if let open = conflictQueue, open.isVisible {
            open.show()
            return
        }
        // A closed FormPanel cannot be reopened; each review starts from a fresh list.
        let queue = ConflictQueue()
        conflictQueue = queue
        queue.onClose = { [weak self] in self?.conflictQueue = nil }
        queue.show()
    }
    @objc func clearLocalHistory(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        LocalHistory.clear(for: currentDocument, in: workspaceWindow)
    }
    @objc func performCompareCommand(_ sender: Any?) {
        CompareController.key?.performCompareCommand(sender)
    }
    @objc func newDocument(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard knownWorkspace?.isMutatingGroups != true else { return }
        DocumentFactory.makeUntitled()
    }
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    /// Saved window state is decoded with secure coding only.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    /// Closes every document once quitting is certain, never while the review can still be
    /// cancelled. The tab windows are taken off screen first: closing a visible tab shows the
    /// tab that takes its place, and at quit that would show and lay out each remaining document.
    func closeAllForTermination() {
        restoreFocusOnQuitCancel = nil
        // Documents that AppKit's review already "closed" are still open here.
        var documents = NSDocumentController.shared.documents
        for noted in TextDocument.takeDeferredQuitCloses() + quitHeld where !documents.contains(noted) {
            documents.append(noted)
        }
        quitHeld = []
        TextDocument.quitIsCertain = true
        defer { TextDocument.quitIsCertain = false }
        var hidden = Set<ObjectIdentifier>()
        for case let document as TextDocument in documents {
            if let host = document.presentation?.host, hidden.insert(ObjectIdentifier(host)).inserted {
                host.window?.orderOut(nil)
            }
        }
        let hosts = documents.compactMap { ($0 as? TextDocument)?.presentation?.host }
        hosts.forEach { $0.tabCommands.isTerminating = true }
        defer { hosts.forEach { $0.tabCommands.isTerminating = false } }
        for document in documents { document.close() }
    }
    /// DS-D9: the shared Files preference covers edits to both named and untitled documents.
    /// Each eligible recovery copy is written and read back before the document can be held;
    /// a document whose copy cannot be verified, or that is beyond the documented bounds, is
    /// left edited so the ordinary review asks about it. Tab order decides who fits the bounds.
    private func holdDocumentsForQuit() {
        guard settings.value.keepsUntitledOnQuit else { return }
        let limits = keptUntitledLimits
        var count = 0, bytes = 0
        var documents = knownWorkspace?.presentations.compactMap { $0.document as? TextDocument } ?? []
        for case let document as TextDocument in NSDocumentController.shared.documents
        where !documents.contains(where: { $0 === document }) { documents.append(document) }
        var seen = Set<ObjectIdentifier>()
        // A document the review already asked about (its close is only noted) is not offered again.
        for document in documents
        where seen.insert(ObjectIdentifier(document)).inserted && document.hasEditsForQuit
            && (document.isHeldForQuit || !document.quitCloseDeferred)
        {
            let size = document.editor.byteLength
            guard count < limits.count, size <= limits.bytes - bytes else {
                document.releaseQuitHold()
                continue
            }
            if document.holdForQuit() {
                count += 1
                bytes += size
                if !quitHeld.contains(document) { quitHeld.append(document) }
            }
        }
    }
    /// How many untitled documents one quit keeps, and how many bytes of text in all. Each
    /// document is also bounded by the automatic-recovery ceiling. A property so that a check
    /// can reach the bounds with small documents.
    var keptUntitledLimits = (
        count: SizePolicy.standard.keptUntitledCount, bytes: SizePolicy.standard.keptUntitledTotal
    )
    /// The untitled documents this quit is holding. AppKit's review takes them for clean and
    /// "closes" them before the person can still cancel; they stay here, open and untouched,
    /// until the quit is certain or cancelled.
    private var quitHeld: [TextDocument] = []
    /// Native review can finish before the delegate confirms that recovery is still safe.
    private func captureQuitFocus() {
        if restoreFocusOnQuitCancel == nil { restoreFocusOnQuitCancel = knownWorkspace?.captureReviewFocus() }
    }
    /// Return focus only after the cancelled quit has re-registered all held documents.
    private func releaseQuitHolds() {
        let restore = restoreFocusOnQuitCancel
        restoreFocusOnQuitCancel = nil
        let held = quitHeld
        quitHeld = []
        TextDocument.cancelDeferredQuitCloses()
        held.forEach { $0.releaseQuitHold() }
        for case let document as TextDocument in NSDocumentController.shared.documents { document.releaseQuitHold() }
        restore?()
    }
    /// Just before the documents close: every held copy is still the document's text, or is
    /// written and verified again now. False means one could not be, and nothing may close.
    private func confirmQuitHolds() -> Bool {
        for document in quitHeld where document.isHeldForQuit {
            guard document.holdForQuit(confirmExisting: true) else { return false }
        }
        return true
    }
    /// Takes the holds again for the text as it is now. False when a document this quit was
    /// holding is no longer held (it grew past a bound) or its newer copy cannot be verified.
    private func renewQuitHolds() -> Bool {
        let before = quitHeld
        holdDocumentsForQuit()
        if before.contains(where: { !$0.isHeldForQuit && !$0.isClosed && $0.hasEditsForQuit }) { return false }
        return confirmQuitHolds()
    }
    /// An edited untitled document that is open and registered, with the setting on, and not held.
    private var hasUnkeptDocument: Bool {
        guard settings.value.keepsUntitledOnQuit else { return false }
        return NSDocumentController.shared.documents.contains {
            guard let document = $0 as? TextDocument else { return false }
            return document.hasEditsForQuit && !document.isHeldForQuit && !document.quitCloseDeferred
        }
    }
    static let unkeptTextNotice =
        "TextTank did not quit: a document’s unsaved text could not be kept. Save it, then quit again."
    private func refuseQuitForUnkeptText() {
        automaticSession?.cancelReview()
        releaseQuitHolds()
        launchReviewSuspended = false
        knownWorkspace?.showTabMessage(Self.unkeptTextNotice)
        DispatchQueue.main.async { [weak self] in self?.deliverLaunchInventory() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        PromisedFiles.cancelPending()
        if ReviewAnnotationsPanel.blocksQuit() {
            releaseQuitHolds()
            automaticSession?.cancelReview()
            return .terminateCancel
        }
        initializedAutomations?.reminderImport?.form.close()
        if initializedAutomations?.fileReview?.cancelForQuit() == false || FolderReplacementHistoryPanel.restoringFile {
            releaseQuitHolds()
            automaticSession?.cancelReview()
            knownWorkspace?.showTabMessage("Wait for the file operation to finish, then quit again.")
            return .terminateCancel
        }
        if initializedAutomations?.publishingTools == true {
            releaseQuitHolds()
            automaticSession?.cancelReview()
            knownWorkspace?.showTabMessage(
                Strings.text("portable.quit", "Wait for snippets and automations to finish saving, then quit again."))
            return .terminateCancel
        }
        if let operation = SiblingCreation.active, !operation.cancelBeforeCommit() {
            releaseQuitHolds()
            automaticSession?.cancelReview()
            knownWorkspace?.showTabMessage(
                Strings.text("create.quit", "Wait for the file or folder to finish being created, then quit again."))
            return .terminateCancel
        }
        if NSDocumentController.shared.documents.contains(where: { ($0 as? TextDocument)?.hasPendingRelocation == true }
        ) {
            releaseQuitHolds()
            automaticSession?.cancelReview()
            knownWorkspace?.showTabMessage("Wait for the file to finish moving or cancel the move, then quit again.")
            return .terminateCancel
        }
        captureQuitFocus()
        launchReviewSuspended = true
        // AppKit's own review may already have been accepted, with every close noted. A held
        // document whose text changed since and cannot be written and verified again, or no
        // longer fits a bound, must not be closed on the strength of its earlier copy: the quit
        // is refused, everything is open again, and that earlier copy is still on disk.
        if !reviewingTermination, !renewQuitHolds() {
            refuseQuitForUnkeptText()
            return .terminateCancel
        }
        if NSDocumentController.shared.documents.allSatisfy({ !$0.isDocumentEdited }) {
            guard commitSession() else {
                refuseQuitForUnkeptText()
                return .terminateCancel
            }
            closeAllForTermination()
            return .terminateNow
        }
        guard !reviewingTermination else { return .terminateLater }
        namedWorkspaceTask?.cancel()
        reviewingTermination = true
        initializedCompare?.cancelPendingSavedComparisons()
        automaticSession?.beginReview(knownWorkspace)
        DispatchQueue.main.async { self.requestUnsavedReview(self) }
        return .terminateLater
    }
    /// Runs once the quit is committed, never while the unsaved-documents review can still be
    /// cancelled. A running Run command is a scoped job: its process group is stopped here, with
    /// a bounded wait, instead of being left to run on after TextTank has gone.
    func applicationWillTerminate(_ notification: Notification) {
        captureReady = false
        capture.stop()
        workspaceBrowser.languageTools.stopAll()
        _ = runner.cancelAndWait(timeout: 1.0)
    }
    /// The two AppKit calls of the dirty-quit path. They are properties only so that a check
    /// can observe the request and the reply without presenting the review or ending the process.
    var requestUnsavedReview: @MainActor (AppDelegate) -> Void = { delegate in
        NSDocumentController.shared.reviewUnsavedDocuments(
            withAlertTitle: "Quit TextTank?", cancellable: true, delegate: delegate,
            didReviewAllSelector: #selector(AppDelegate.reviewed(_:didReviewAll:contextInfo:)), contextInfo: nil)
    }
    var replyToTerminate: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    @objc func reviewed(_ controller: NSDocumentController, didReviewAll: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let nativeAccepted = didReviewAll
        var didReviewAll = didReviewAll
        // Defence in depth for a review that says every document was reviewed: the holds are
        // taken again, and an edited untitled document that is still registered (so nobody was
        // asked about it) and is not held is never closed. The quit is refused instead.
        if didReviewAll, !(renewQuitHolds() && !hasUnkeptDocument) {
            didReviewAll = false
        }
        if didReviewAll && ReviewAnnotationsPanel.blocksQuit() { didReviewAll = false }
        if didReviewAll && !commitSession() { didReviewAll = false }
        if didReviewAll {
            closeAllForTermination()
        } else {
            automaticSession?.cancelReview()
            releaseQuitHolds()
            if nativeAccepted { knownWorkspace?.showTabMessage(Self.unkeptTextNotice) }
        }
        reviewingTermination = false
        replyToTerminate(didReviewAll)
        if !didReviewAll {
            launchReviewSuspended = false
            DispatchQueue.main.async { [weak self] in self?.deliverLaunchInventory() }
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        Self.updateHistoryTitles(in: menu, responder: (NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder)
    }
    static func updateHistoryTitles(in menu: NSMenu, responder: NSResponder?) {
        var view = responder as? NSView
        while let current = view, !(current is TTEditor) { view = current.superview }
        let editor = view as? TTEditor
        for item in menu.items {
            guard let id = item.representedObject as? String, id == "undo" || id == "redo" else { continue }
            let redo = id == "redo", base = redo ? EditorCommand.redo.title : EditorCommand.undo.title
            if let name = editor?.historyName(redo: redo) {
                item.title = base + " " + name
            } else if editor == nil, let manager = responder?.undoManager {
                item.title = redo ? manager.redoMenuItemTitle : manager.undoMenuItemTitle
            } else {
                item.title = base
            }
        }
    }
    @discardableResult func openHelpDocument(welcome: Bool) throws -> TextDocument {
        let name = welcome ? "TextTank-Welcome" : "TextTank-User-Guide"
        guard let url = helpResourceDirectory?.appendingPathComponent(name + ".txt") else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let data = try Data(contentsOf: url)
        return try DocumentFactory.makeUntitled(
            prepare: { document in
                try document.read(from: data, ofType: TextDocument.plainTextType)
                document.displayName = welcome ? "Welcome to TextTank" : "TextTank User Guide"
            },
            // Help is prose in long paragraphs; it is read wrapped whatever the wrap setting is.
            populate: { $0.editor.wrap = true })
    }
    @objc func openUserGuide(_ sender: Any?) {
        do { try openHelpDocument(welcome: false) } catch { TTAlert.present(error) }
    }
    @objc func openWelcome(_ sender: Any?) {
        do { try openHelpDocument(welcome: true) } catch { TTAlert.present(error) }
    }
    /// The optional online project page.
    @objc func openOnlineHelp(_ sender: Any?) {
        if let url = URL(string: "https://github.com/funkymonkeyjam/TextTank#readme") { NSWorkspace.shared.open(url) }
    }
    /// A frontmost workspace with an explicit Preview search owns navigation. Source Find keeps
    /// its existing Find and Replace window priority.
    @MainActor @objc func findNextShared(_ sender: Any?) { findShared(backwards: false) }
    @MainActor @objc func findPreviousShared(_ sender: Any?) { findShared(backwards: true) }
    @MainActor @objc func findInRenderedPreview(_ sender: Any?) { currentDocumentController?.showRenderedFind() }
    @MainActor private func findShared(backwards: Bool) {
        let controller = currentDocumentController
        if controller?.renderedFindSession != nil, controller?.hostWindow?.isKeyWindow == true {
            controller?.findFromMenu(backwards: backwards)
        } else if searchController.isWindowLoaded, searchController.window?.isVisible == true {
            if backwards { searchController.previous(nil) } else { searchController.next(nil) }
        } else {
            controller?.findFromMenu(backwards: backwards)
        }
    }
    @objc func performTabCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = TabCommand(rawValue: raw) else { return }
        knownWorkspace?.tabCommands.performSelection(command, sender: sender)
    }
    @objc func actualSize(_ sender: Any?) {
        if let comparison = CompareController.key {
            comparison.resetComparisonZoom()
        } else {
            currentDocumentController?.changeZoom(by: 0)
        }
    }
    @objc func nextDocumentTab(_ sender: Any?) { cycleDocumentTab(1) }
    @objc func previousDocumentTab(_ sender: Any?) { cycleDocumentTab(-1) }
    private func cycleDocumentTab(_ direction: Int) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        WorkspaceWindowController.current.cycle(direction)
    }
    private var documentsPanel: ChoicePanel?
    @MainActor @objc func showDocumentTabs(_ sender: Any?) {
        guard knownWorkspace?.isMutatingGroups != true else { return }
        if let documentsPanel {
            documentsPanel.refresh()
            documentsPanel.form.window.makeKeyAndOrderFront(nil)
            return
        }
        let host = WorkspaceWindowController.current
        guard !host.presentations.isEmpty else { return }
        let panel = ChoicePanel(
            title: "Open Documents", identifier: "TextTank.OpenDocuments", action: "Switch",
            filterLabel: "Filter open documents by name or path")
        documentsPanel = panel
        panel.retainController(self)
        panel.onClose = { [weak self] in self?.documentsPanel = nil }
        panel.rows = { [weak self, weak host] in self?.documentTabChoices(host?.presentations ?? []) ?? [] }
        panel.choose = { [weak host] id in
            guard let host,
                let presentation = host.presentations.first(where: {
                    $0.tabID?.rawValue.uuidString == id
                })
            else { throw FormFailure.documentChanged }
            host.show(presentation, sender: nil)
            return true
        }
        panel.show()
    }
    @MainActor func documentTabChoices(_ presentations: [EditorWindowController]) -> [ChoicePanel.Row] {
        presentations.compactMap { presentation in
            guard let document = presentation.document as? TextDocument, document.isOpen else { return nil }
            let path = document.fileURL?.deletingLastPathComponent().path
            let title = document.displayName + (document.isDocumentEdited ? " •" : "") + (path.map { " — \($0)" } ?? "")
            guard let id = presentation.tabID,
                let group = presentation.host.model.groups.first(where: { $0.tabs.contains { $0.id == id } })
            else { return nil }
            return ChoicePanel.Row(
                id: id.rawValue.uuidString, title: title + " — " + presentation.host.groupLabel(group.slot))
        }
    }
    /// Full paths, because the Recovery folder is inside the hidden Library folder.
    nonisolated static func recoveryIssueText(_ issues: [RecoveryIssue]) -> String {
        "These files were left untouched and are not recovered automatically.\n\n"
            + issues.map { $0.url.path + "\n" + $0.message }.joined(separator: "\n\n")
    }
    /// The launch prompt's text: what each snapshot is a draft of and when it was written, so the
    /// person can tell the drafts apart before recovering or discarding them. Display only.
    nonisolated static func recoveryPromptText(_ snapshots: [RecoverySnapshot], limit: Int = 12) -> String {
        let listed = snapshots.prefix(limit).map { "• " + SnapshotLabel.line(for: $0) }
        return recoveryPromptText(count: snapshots.count, listed: listed)
    }
    nonisolated static func recoveryPromptText(headers: [RecoveryHeader], limit: Int = 12) -> String {
        let listed = headers.prefix(limit).map { header in
            "• " + SnapshotLabel.line(originalURL: header.originalURL, saved: header.savedAt)
        }
        return recoveryPromptText(count: headers.count, listed: listed)
    }
    nonisolated private static func recoveryPromptText(count: Int, listed: [String]) -> String {
        let more = count > listed.count ? ["…and \(count - listed.count) more"] : []
        return
            "Found \(count) recovery snapshot\(count == 1 ? "" : "s"). Recovered content opens as new unsaved documents; original files are not changed. Later keeps the snapshots and asks again at the next launch.\n\n"
            + (listed + more).joined(separator: "\n")
    }
    /// The Recover branch of the launch prompt. Documents are opened one at a time, so the
    /// snapshots before one that fails stay open when the error is shown.
    @discardableResult func openRecovered(_ snapshots: [RecoverySnapshot], originals: [URL: TextDocument] = [:]) throws
        -> [TextDocument]
    {
        var opened = [TextDocument]()
        for snapshot in snapshots {
            var group: String?
            if let url = SnapshotLabel.origin(of: snapshot)?.standardizedFileURL,
                let original = originals[url], original.isOpen,
                original.fileURL?.standardizedFileURL.path.utf8.elementsEqual(url.path.utf8) == true,
                let host = original.presentation?.host,
                let pane = host.presentation(for: original.runtimeID)
            {
                host.activate(pane, focus: false, explicit: false)
                group = host.groupLabel(host.model.focusedGroup)
            }
            opened.append(try TextDocument.openRecovered(snapshot, originalGroup: group))
        }
        return opened
    }
    private func restoreRecovery(_ result: Result<RecoveryInventory, Error>, originals: [URL: TextDocument]) {
        do {
            let scan = try result.get()
            let live = Set(NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.recoveryID })
            let headers = scan.headers.filter { !live.contains($0.id) }
            if !scan.issues.isEmpty {
                let warning = TTAlert()
                warning.messageText = "Some recovery files need review"
                warning.informativeText = Self.recoveryIssueText(scan.issues)
                warning.addButton(withTitle: "OK")
                warning.addButton(withTitle: "Reveal in Finder")
                if warning.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting(scan.issues.map(\.url))
                }
            }
            guard !headers.isEmpty else { return }
            let alert = TTAlert()
            alert.messageText = "Recover unsaved documents?"
            alert.informativeText = Self.recoveryPromptText(headers: headers)
            alert.addButton(withTitle: "Recover")
            // 033: review the drafts against their saved files before deciding. The panel never
            // recovers, discards or writes anything.
            alert.addButton(withTitle: "Review…")
            alert.addButton(withTitle: "Later")
            alert.addButton(withTitle: "Discard…")
            switch alert.run() {
            case .button(0):
                for header in headers {
                    try openRecovered([TextDocument.recovery.load(listed: header)], originals: originals)
                }
            case .button(1):
                showRecoveryReview(headers, originals: originals)
                return
            case .button(3):
                let confirm = TTAlert()
                confirm.alertStyle = .warning
                confirm.messageText = "Discard \(headers.count) recovery snapshots?"
                confirm.informativeText =
                    "The unsaved text in these snapshots will be permanently deleted. Original files are not changed. This cannot be undone."
                confirm.addButton(withTitle: "Cancel", role: .cancel)
                confirm.addButton(withTitle: "Discard")
                confirm.buttons.last?.hasDestructiveAction = true
                guard confirm.runModal() == .alertSecondButtonReturn else { return }
                // Only the snapshots listed above, at the revision that was scanned.
                let kept = TextDocument.recovery.discard(listed: headers)
                if !kept.isEmpty {
                    let summary = TTAlert()
                    summary.messageText = "\(kept.count) recovery snapshots were not discarded"
                    summary.informativeText = Self.recoveryIssueText(kept)
                    summary.addButton(withTitle: "OK")
                    summary.addButton(withTitle: "Reveal in Finder")
                    if summary.runModal() == .alertSecondButtonReturn {
                        NSWorkspace.shared.activateFileViewerSelecting(kept.map(\.url))
                    }
                }
            default: return
            }
        } catch { TTAlert.present(error) }
    }
    /// 033: the launch prompt's Review button. The panel keeps its own list and offers a
    /// read-only comparison; recovering from it uses the same path as the prompt.
    private var recoveryReview: RecoveryReview?
    private func showRecoveryReview(_ headers: [RecoveryHeader], originals: [URL: TextDocument]) {
        let reopened: [URL: () -> TextDocument?] = originals.mapValues { original in
            { [weak original] in original }
        }
        let review = RecoveryReview(headers: headers) { [weak self] header in
            guard let self else { throw CancellationError() }
            try self.openRecovered(
                [TextDocument.recovery.load(listed: header)], originals: reopened.compactMapValues { $0() })
        }
        recoveryReview = review
        review.onClose = { [weak self] in self?.recoveryReview = nil }
        review.show()
    }
    /// The About panel's options. The name, version, build and copyright come from the bundle,
    /// so they cannot disagree with Finder's Get Info; only the preview notice is added to the
    /// version. The credits are the bundled Credits.rtf, in the label colour so that they stay
    /// readable in dark mode. Without that file the panel shows its standard contents.
    nonisolated static func aboutOptions(info: [String: Any]?, credits: URL?) -> [NSApplication.AboutPanelOptionKey:
        Any]
    {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            options[.applicationVersion] = version + " — INCOMPLETE PREVIEW"
        }
        if let credits, let data = try? Data(contentsOf: credits),
            let text = NSMutableAttributedString(rtf: data, documentAttributes: nil)
        {
            text.addAttribute(
                .foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: text.length))
            options[.credits] = text
        }
        return options
    }
    @objc func about() {
        NSApp.orderFrontStandardAboutPanel(
            options: Self.aboutOptions(
                info: Bundle.main.infoDictionary,
                credits: Bundle.main.url(forResource: "Credits", withExtension: "rtf")))
    }
}
