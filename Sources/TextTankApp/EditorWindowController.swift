import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

private final class PresentationRoot: NSView {
    var compactHeightChanged: (() -> Void)?
    static let compactHeight: CGFloat = 200
    override func setFrameSize(_ newSize: NSSize) {
        let wasCompact = bounds.height <= Self.compactHeight
        super.setFrameSize(newSize)
        if wasCompact != (bounds.height <= Self.compactHeight) { compactHeightChanged?() }
    }
}

final class EditorWindowController: NSWindowController, NSToolbarDelegate, NSToolbarItemValidation,
    NSMenuItemValidation, NSSearchFieldDelegate, NSSplitViewDelegate
{
    var presentDefinition: @MainActor (TTEditor, String, Int) -> Bool = { $0.showLookup($1, at: $2) }
    var speech: SelectionSpeech?
    var highlightSpeech = false
    var makeSelectionVoice: @MainActor () -> SelectionVoice = { MacSelectionVoice() }
    let split = NSSplitView()
    /// Holds `split` and, for Preview and Both, the preview pane beside it. The mode logic is in
    /// EditorWindowController+Preview.swift, which is the only writer of the three properties below.
    private(set) lazy var viewContainer = DocumentViewContainer(source: split)
    /// What this tab shows of its document. Every tab starts with Source.
    var viewMode = DocumentViewMode.source { didSet { speech?.revalidate() } }
    /// Present only while the tab shows Preview or Both; it owns the preview pane's work.
    var grammarTask: Task<Void, Never>?
    var spellingTask: Task<Void, Never>?
    var spellingInProgress: Bool { spellingTask != nil }
    var preparingShare = false
    var standaloneExport: StandaloneExport?
    var headingLinkRequest: UUID?
    var previewCoordinator: PreviewCoordinator?
    // A tab can tear down and recreate its Preview without changing its reading scale.
    var previewZoomPercent = 100
    let findField = NSSearchField()
    private(set) var renderedFindSession: RenderedFindSession?
    /// Announced: a count or “No matches” that only changes this label is otherwise silent (DS-36).
    let findCount = AnnouncingLabel(labelWithString: "")
    private var findPreview: InlineFindPreview?
    let replaceField = NSTextField()
    /// Match case, Whole word and Regex: the shared options the Find and Replace window shows.
    let findOptions = FindOptionsControl()
    /// Shows or hides the Replace row of the find bar.
    let replaceDisclosure = NSButton(title: "", target: nil, action: nil)
    let findNavigation = NSSegmentedControl(
        labels: ["Previous", "Next"], trackingMode: .momentary, target: nil, action: nil)
    let replaceMatchButton = NSButton(title: "Replace", target: nil, action: nil)
    let replaceAllButton = NSButton(title: "Replace All", target: nil, action: nil)
    private(set) var findBar: EditorFindBar?
    /// Go to Line, in the find bar's place: one of the two is shown, or neither.
    let goToLineBar = EditorGoToLineBar()
    private var lineJump: LineJumpPreview?
    /// The field still holds the line it opened with: Return then has nothing to do.
    private var lineEntryTyped = false
    var goToLineBarVisible: Bool { !goToLineBar.isHidden }
    /// DS-35, one Find: what this bar last sent to or took from the shared Find text. A field
    /// that no longer matches was changed here and is shared; otherwise the shared text is shown.
    private var sharedQuerySeen = "", sharedReplacementSeen = ""
    /// The live count searched the whole document and found nothing (DS-21: no Replace All).
    private var previewFoundNothing = false
    /// Shows a history menu under a field. Checks replace it, so no menu is tracked on the desktop.
    var presentFindHistory: @MainActor (NSMenu, NSView) -> Void = { menu, view in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }
    private var splitBelowFindBar: NSLayoutConstraint?
    private var splitBelowGoToLineBar: NSLayoutConstraint?
    private var splitBelowTabs: NSLayoutConstraint?
    var findBarVisible: Bool { findBar?.isHidden == false }
    private let statusLabel = NSTextField(labelWithString: "Ready")
    private var fullStatusText = "Ready"
    private var compactStatusText = "Ready"
    private var recoveryStatusFailed = false
    var statusText: String { fullStatusText }
    var status: NSTextField { statusLabel }
    func setStatusMessage(_ message: String) {
        guard !recoveryStatusFailed else { return }
        applyStatusMessage(message)
    }
    private func applyStatusMessage(_ message: String, compactMessage: String? = nil) {
        fullStatusText = message
        compactStatusText =
            compactMessage
            ?? StatusMessageSummary.leadingWords(
                message, font: statusLabel.font ?? NSFont.systemFont(ofSize: NSFont.smallSystemFontSize))
        updateLeadingStatus()
    }
    func appendStatusMessage(_ suffix: String) { setStatusMessage(fullStatusText + suffix) }
    private func updateLeadingStatus() {
        let compact = compactStatusText
        statusDetails.setLeadingStatus(statusLabel, fullText: fullStatusText, compactText: compact)
        if recoveryStatusFailed {
            statusLabel.toolTip =
                "\(fullStatusText)\n\nSave the document to keep your work. This message clears when a recovery copy is written again."
        } else {
            statusLabel.toolTip = fullStatusText == compact ? nil : fullStatusText
        }
    }
    lazy var pathBar = EditorPathBar(self)
    private weak var stickyMap: TTStructureSnapshot?
    private var stickyPositions: [ObjectIdentifier: Int] = [:]

    private func updateStickyHeadings(_ doc: TextDocument) {
        let map = host.isInFocusMode || viewMode == .preview ? nil : doc.structureMap
        if stickyMap !== map {
            stickyPositions.removeAll()
            stickyMap = map
        }
        // Each split has its own viewport even though both share the document and its tree.
        let views = self.views
        stickyPositions = stickyPositions.filter { key, _ in views.contains { ObjectIdentifier($0) == key } }
        for editor in views {
            let id = ObjectIdentifier(editor)
            let top = map == nil ? -1 : editor.firstVisibleDocumentByte
            guard stickyPositions[id] != top else { continue }
            stickyPositions[id] = top
            let location = top > 0 ? DeclarationLocation.enclosing(top, in: doc.declarationLocations) : nil
            editor.pinDeclaration(atByte: location?.name.location ?? NSNotFound)
        }
    }

    private lazy var pathHeight = pathBar.heightAnchor.constraint(equalToConstant: 25)
    func updatePathBarVisibility() {
        let needsRoom =
            (findBarVisible || goToLineBarVisible) && presentationRoot.bounds.height <= PresentationRoot.compactHeight
        let hidden = needsRoom || host.isInFocusMode || EditorServices.current?.settings?.value.pathBar == false
        pathBar.isHidden = hidden
        pathHeight.constant = hidden ? 0 : 25
        if let doc = document as? TextDocument { pathBar.refresh(doc) }
    }

    private let focusRecoveryWarning = NSTextField(wrappingLabelWithString: "")
    private lazy var collapsedWarning = focusRecoveryWarning.heightAnchor.constraint(equalToConstant: 0)

    private func updateFocusRecoveryWarning() {
        let visible = host.isInFocusMode && recoveryStatusFailed
        focusRecoveryWarning.isHidden = !visible
        collapsedWarning.isActive = !visible
        guard visible else { return }
        focusRecoveryWarning.stringValue = compactStatusText + ". Save the document to keep your work."
        focusRecoveryWarning.toolTip = fullStatusText
        focusRecoveryWarning.setAccessibilityHelp(fullStatusText)
    }

    func editorThemeChanged() {
        host.tabStrips.forEach { $0.needsDisplay = true }
        statusDetails.needsDisplay = true
        previewCoordinator?.editorThemeChanged()
    }
    private let statusDetails = StatusBadgeRow()
    private lazy var bottomAboveStatus = viewContainer.bottomAnchor.constraint(
        equalTo: statusDetails.topAnchor, constant: -2)
    private lazy var bottomWithoutStatus = viewContainer.bottomAnchor.constraint(equalTo: presentationRoot.bottomAnchor)

    func applyFocusMode() {
        let focus = host.isInFocusMode
        updatePathBarVisibility()
        if let doc = document as? TextDocument { updateStickyHeadings(doc) }
        statusDetails.isHidden = focus
        (document as? TextDocument)?.refreshSaveProgressPanel()
        updateFocusRecoveryWarning()
        if focus {
            bottomAboveStatus.isActive = false
            bottomWithoutStatus.isActive = true
        } else {
            bottomWithoutStatus.isActive = false
            bottomAboveStatus.isActive = true
        }
        let settings = EditorServices.current?.settings?.value ?? EditorSettings()
        for view in views {
            view.focusLineInGutter = focus
            view.centeredColumnCharacters =
                focus || settings.centeredColumnEnabled ? settings.centeredColumnCharacters : 0
        }
    }

    func configureExternalReload() {
        guard let doc = document as? TextDocument else { return }
        statusDetails.setExternalAction(for: doc.externalFile)
    }

    let host: WorkspaceWindowController
    let presentationRoot: NSView
    var hostWindow: NSWindow? { host.window }
    // A sidebar or floating list can leave the last tab in the responder chain.
    var workspaceOwnsCommandFocus: Bool {
        guard let hostWindow, !host.hasAttachedSheet else { return false }
        return (NSApp.modalWindow ?? NSApp.keyWindow ?? hostWindow) === hostWindow
    }
    var sourceOwnsCommandFocus: Bool {
        workspaceOwnsCommandFocus && !host.sidebarHasKeyboard && !(hostWindow?.firstResponder is NSTextView)
    }
    // AppKit tracks a contextual menu in a nested event loop. A reload, tab change
    // or moved caret must never redirect its commands to a different passage.
    private struct SourceContext: Equatable {
        let pane: ObjectIdentifier
        let revision: UInt
        let anchor: Int
        let caret: Int
        let file: URL?
    }
    private var sourceContext: SourceContext {
        let editor = activeEditor
        return SourceContext(
            pane: ObjectIdentifier(editor), revision: editor.revision, anchor: editor.selectionAnchor,
            caret: editor.selectionCaret, file: (document as? TextDocument)?.diskURL)
    }
    func matchesSourceContext(_ sender: Any?) -> Bool {
        guard let captured = (sender as? NSMenuItem)?.representedObject as? SourceContext else { return true }
        return isActiveTab && !isRetired && captured == sourceContext
    }
    var isActiveTab: Bool { host.active === self }
    var isPresented: Bool {
        !isRetired && host.isPresented(self) && presentationRoot.window === hostWindow && hostWindow?.isVisible == true
            && hostWindow?.isMiniaturized != true
    }
    private var statusTimer: Timer?
    /// Nil when the caller supplies timer ticks itself. The normal hostWindow polls every 0.2 s;
    /// checks can drive the exact same tick path without depending on run-loop scheduling speed.
    var statusTimerInterval: TimeInterval? = 0.2
    /// True while the recurring refresh is scheduled, which is only while the hostWindow is on screen.
    var statusTimerActive: Bool { statusTimer != nil }
    /// Stop the recurring refresh without changing visibility.
    func stopStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = nil
    }
    private(set) var statusClosed = false
    private var inlineSearchGeneration = UUID()
    private var inlineCancellation: TTSearchCancellation?
    private(set) var inlineSearchPending = false
    private var stateObserver: NSObjectProtocol?
    private var visibilityObservers: [NSObjectProtocol] = []
    private(set) var statusRefreshCount = 0
    /// Whole-document captures started for the character count and line-ending badges.
    private(set) var statusMetricsCaptureCount = 0
    private var statusRevision: UInt?
    /// The revision the previous timer tick saw; a recurring refresh captures the document only
    /// once the revision has stayed the same for a whole tick.
    private var statusTickRevision: UInt?
    private var statusMetricsPending = false
    private var cachedCharacterCount = 0
    private struct SelectionKey: Equatable {
        let editor: ObjectIdentifier
        let revision: UInt, generation: UInt
        let count: Int, anchor: Int, caret: Int
    }
    private var cachedSelectionKey: SelectionKey?
    private var cachedSelectedCount = 0
    private var cachedEndings = "LF"
    var inspectedLineEndings: String {
        guard let doc = document as? TextDocument, statusRevision == doc.editor.revision else { return "Calculating…" }
        return cachedEndings.isEmpty ? "None" : cachedEndings
    }
    private var statusSummaryItems: [StatusItem] = []
    private(set) var secondary: TTEditor?
    private var pendingSplitLayout: WorkspaceLayoutState.Tab?
    /// The pane focused last. Written when the hostWindow's first responder moves into a pane, by
    /// each view's onFocus (see `wire`) and by closeSplit.
    private(set) weak var lastEditor: TTEditor?
    /// Scintilla reports focus only while the hostWindow is key and the application active, so the
    /// first responder is observed as well: a pane chosen in a background hostWindow still counts.
    private(set) var focusObservation: NSKeyValueObservation?
    private(set) var isRetired = false
    private(set) var tabID: TabID?
    func bindTab(_ id: TabID) {
        tabID = id
        if let doc = document as? TextDocument {
            views.forEach { EditorLifetime.bind($0, to: doc, presentation: self) }
        }
    }
    let primaryEditor: TTEditor
    /// The primary view and, while the hostWindow is split, the clone.
    var views: [TTEditor] { [primaryEditor] + (secondary.map { [$0] } ?? []) }
    /// The pane that holds the first responder, otherwise the pane focused last (focus may be
    /// in the find field or another hostWindow). A pure read.
    var activeEditor: TTEditor {
        if let responder = hostWindow?.firstResponder as? NSView,
            let focused = views.last(where: { responder.isDescendant(of: $0) })
        {
            return focused
        }
        return lastEditor ?? primaryEditor
    }
    /// Per-view wiring shared by the primary view and a clone.
    private func wire(_ editor: TTEditor) {
        configureSystemReplacements(
            editor, enabled: EditorServices.current?.settings?.value.systemTextReplacements == true)
        editor.selectionServiceRequest = { [weak self, weak editor] receivesText in
            guard let self, let editor, self.activeEditor === editor else { return nil }
            return SourceServiceRequest(self, receivesText: receivesText)
        }
        editor.headingLinkForPaste = { [weak self] in self?.relativeHeadingLinkForPaste() }
        editor.onWordTyped = { [weak editor] in
            guard let editor, EditorServices.current?.settings?.value.wordSuggestions == true else { return }
            EditorServices.current?.languages?.suggestWords(in: editor)
        }
        editor.onFocus = { [weak self, weak editor] in
            // App activation can deliver late focus notifications from hidden or sibling
            // views. Only the mounted editor owning the actual native responder may route.
            guard let self, !self.isRetired, !self.host.isMutatingGroups, self.isPresented,
                let editor, editor.window === self.hostWindow,
                let responder = self.hostWindow?.firstResponder as? NSView,
                responder.isDescendant(of: editor)
            else { return }
            if self.host.active !== self { self.host.tabCommands.cancelReopen() }
            self.host.activate(self, focus: false, explicit: false, preserveSelection: true)
            self.lastEditor = editor
            self.speech?.revalidate()
            self.resumeVisibleFindPreview()
            self.updateInlineFindValidation()
            let app = EditorServices.current
            app?.noteActiveController(self)
            app?.macros?.editorDidFocus(editor)
        }
        editor.sourceRotorDelegate = SourceRotors(self, editor)
        editor.lookupAction = { [weak self, weak editor] byte in
            guard let self, let editor else { return nil }
            return self.lookupItem(in: editor, byte: byte)
        }
        editor.sourceActions = { [weak self, weak editor] in
            guard let self, let editor, self.activeEditor === editor else { return [] }
            let captured = self.sourceContext
            return SourceAction.allCases.compactMap { command in
                let item = command.item()
                item.target = self
                item.representedObject = captured
                guard self.validateMenuItem(item) else { return nil }
                if command == .lineLink {
                    item.title = "Copy Link to Line \(editor.historyLine(at: captured.caret))"
                }
                return item
            }
        }
        editor.pasteThroughMenu = { [weak self, weak editor] in
            guard let self, let editor, activeEditor === editor else { return nil }
            let captured = sourceContext
            return EditorServices.current?.automations?.pasteThroughMenu { [weak self] item in
                item.target = self
                item.representedObject = captured
            }
        }
        editor.allowsFileReferenceDrop = { [weak self, weak editor] in
            guard let self, let editor else { return false }
            return canDropFileReference(in: editor)
        }
        editor.reviewFileReferenceDrop = { [weak self, weak editor] file, byte in
            guard let self, let editor else { return }
            reviewDroppedFileReference(file, at: byte, in: editor)
        }
        editor.menu = EditorServices.current?.automations?.contextMenu()
    }
    /// Reading currentEditor never creates the window's shared field editor.
    private func ownsFindFieldEditor(_ responder: NSResponder) -> Bool {
        let fields: [NSTextField] = [findField, replaceField, goToLineBar.field]
        return fields.contains { field in
            guard let current = field.currentEditor() else { return false }
            return current === responder
        }
    }
    @discardableResult private func focusPresentationChrome(explicit: Bool = true) -> Bool {
        guard !isRetired, !statusClosed, !host.isMutatingGroups, !host.tabCommands.isBusy,
            hostWindow?.attachedSheet == nil
        else { return false }
        if host.active !== self { host.tabCommands.cancelReopen() }
        let responder = hostWindow?.firstResponder
        let ownsResponder =
            responder.map {
                ($0 as? NSView)?.isDescendant(of: presentationRoot) == true || ownsFindFieldEditor($0)
            } ?? false
        // The preview, not the hidden source, while the tab shows Preview alone: putting the
        // keyboard in the source would make the tab show Both.
        let typingTarget = keyboardFocusView
        host.activate(self, focus: false, explicit: explicit, preserveSelection: true)
        guard host.active === self else { return false }
        // Keep an existing local field editor or keyboard control. A click in sibling chrome
        // otherwise must move both command routing and the native typing target together.
        return ownsResponder || hostWindow?.makeFirstResponder(typingTarget) == true
    }
    /// Copies the active pane's syntax styles to the other pane after a language or style
    /// change. The lexer itself belongs to the shared document and is never applied twice.
    func syncPaneStyles(from source: TTEditor) {
        for view in views where view !== source { view.adoptSyntaxStyles(from: source) }
    }
    init(document: TextDocument, editor: TTEditor? = nil) {
        primaryEditor = editor ?? document.editor
        host = WorkspaceWindowController.current
        presentationRoot = PresentationRoot()
        super.init(window: nil)
        let hostWindow = host.window!
        lastEditor = primaryEditor
        wire(primaryEditor)
        primaryEditor.onReadOnlyAttempt = { [weak document] in document?.noteReadOnlyAttempt() }
        focusObservation = hostWindow.observe(\.firstResponder) { [weak self] hostWindow, _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated {

                guard let self, !self.isRetired, !self.host.isMutatingGroups, self.isPresented,
                    let responder = hostWindow.firstResponder
                else { return }
                self.speech?.revalidate()
                let view = responder as? NSView
                let pane = view.flatMap { value in self.views.last(where: { value.isDescendant(of: $0) }) }
                let belongs =
                    view?.isDescendant(of: self.presentationRoot) == true || self.ownsFindFieldEditor(responder)
                guard pane != nil || belongs else { return }
                if let pane {
                    if self.host.active !== self { self.host.tabCommands.cancelReopen() }
                    self.host.activate(self, focus: false, explicit: false, preserveSelection: true)
                    self.lastEditor = pane
                    // Something put the keyboard in the source while only the preview shows
                    // (a search result, a jump): show the source so typing is never invisible.
                    self.revealSource()
                    self.resumeVisibleFindPreview()
                } else {
                    _ = self.focusPresentationChrome(explicit: false)
                }
                self.updateInlineFindValidation()

            }
        }
        if editor == nil {
            EditorServices.current?.settings?.apply(to: primaryEditor)
            if document.deferredLargeFileLanguage != nil {
                primaryEditor.wrap = false
                primaryEditor.stopChangeTracking()
            }
        }
        let root = presentationRoot
        split.delegate = self
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(primaryEditor)
        findField.placeholderString = "Find"
        findCount.identifier = .init("editor.find.count")
        findCount.setAccessibilityLabel("Find matches in document")
        findCount.lineBreakMode = .byTruncatingTail
        replaceField.placeholderString = "Replace with"
        findNavigation.target = self
        findNavigation.action = #selector(navigateFromBar(_:))
        findNavigation.setAccessibilityLabel("Navigate matches in document")
        replaceMatchButton.target = self
        replaceMatchButton.action = #selector(replaceSelection(_:))
        replaceMatchButton.setAccessibilityLabel("Replace selected match and find next")
        replaceAllButton.target = self
        replaceAllButton.action = #selector(replaceAllFromBar(_:))
        replaceAllButton.setAccessibilityLabel("Replace all matches in current document")
        let doneButton = NSButton(title: "Done", target: self, action: #selector(hideFind(_:)))
        doneButton.setAccessibilityLabel("Close Find in document")
        let more = NSButton(title: "More…", target: self, action: #selector(showMoreFindOptions(_:)))
        more.setAccessibilityLabel("Open Find and Replace with these options")
        let search = EditorFindBar(
            disclosure: replaceDisclosure, find: findField, replace: replaceField, navigation: findNavigation,
            count: findCount, options: findOptions,
            replaceActions: [replaceMatchButton, replaceAllButton], more: more, done: doneButton)
        search.onDisclose = { [weak self] shown in
            // The person's own choice is what the next Find opens with, in every tab.
            EditorFindBar.rememberedShowsReplace = shown
            self?.setReplaceRow(shown: shown)
        }
        // Return in the field finds the next match, Shift-Return the previous one, Escape closes.
        findField.delegate = self
        replaceField.delegate = self
        findOptions.target = self
        findOptions.action = #selector(inlineFindOptionsChanged(_:))
        findField.target = self
        findField.action = #selector(findFieldAction(_:))
        findField.sendsWholeSearchString = true
        findField.setAccessibilityLabel("Find in document")
        replaceField.setAccessibilityLabel("Replace selection with")
        // The magnifying glass opens the recent searches; so does the Down Arrow key (DS-73).
        (findField.cell as? NSSearchFieldCell)?.searchButtonCell?.setAccessibilityLabel(
            "Recent searches and replacements")
        refreshFindHistory()
        // The bar is out of the way until Find is chosen, so the text is the hostWindow's main surface.
        search.isHidden = true
        findBar = search
        let lineBar = goToLineBar
        lineBar.isHidden = true
        lineBar.field.delegate = self
        lineBar.goButton.target = self
        lineBar.goButton.action = #selector(commitGoToLine(_:))
        lineBar.cancelButton.target = self
        lineBar.cancelButton.action = #selector(cancelGoToLine(_:))
        lineBar.onCancel = { [weak self] in self?.cancelGoToLine(nil) }
        // The source split sits inside the container that can place a preview beside it.
        let content = viewContainer
        focusRecoveryWarning.identifier = .init("focus.recoveryWarning")
        focusRecoveryWarning.textColor = .labelColor
        focusRecoveryWarning.isHidden = true
        [focusRecoveryWarning, pathBar, search, lineBar, content, statusDetails].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }
        NSLayoutConstraint.activate([
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            focusRecoveryWarning.topAnchor.constraint(equalTo: root.topAnchor),
            focusRecoveryWarning.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            focusRecoveryWarning.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            collapsedWarning,
            pathBar.topAnchor.constraint(equalTo: focusRecoveryWarning.bottomAnchor),
            pathBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            pathBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            pathHeight,
            search.topAnchor.constraint(equalTo: pathBar.bottomAnchor, constant: 4),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            lineBar.topAnchor.constraint(equalTo: pathBar.bottomAnchor, constant: 4),
            lineBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            lineBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomAboveStatus,
            statusDetails.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusDetails.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusDetails.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -2)
        ])
        splitBelowFindBar = content.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 4)
        splitBelowGoToLineBar = content.topAnchor.constraint(equalTo: lineBar.bottomAnchor, constant: 4)
        splitBelowTabs = content.topAnchor.constraint(equalTo: pathBar.bottomAnchor)
        splitBelowTabs?.isActive = true
        (root as? PresentationRoot)?.compactHeightChanged = { [weak self] in self?.updatePathBarVisibility() }
        updatePathBarVisibility()
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        // DS-61: small text in the secondary colour measured about 3.8:1; the primary label
        // colour is well above 4.5:1 in both appearances.
        statusLabel.textColor = .labelColor
        statusLabel.lineBreakMode = .byClipping
        applyStatusMessage(
            document.currentSaveStateStatus,
            compactMessage: document.compactPausedRecoveryStatus
                ?? (document.recoveredOrigin == nil
                    ? document.currentSaveStateStatus : "Recovered copy — Save As to keep"))
        configureExternalReload()
        statusDetails.largeFileButton.target = self
        statusDetails.largeFileButton.action = #selector(enableLargeFileEditing(_:))
        statusDetails.bindRecorder(EditorServices.current?.macros)
        statusDetails.menuProvider = { [weak self] field in
            guard let self, self.focusPresentationChrome(explicit: false) else { return nil }
            EditorServices.current?.noteActiveController(self)
            self.lastEditor = self.activeEditor
            return self.statusOptionsMenu(field)
        }
        statusDetails.onCommand = { [weak self] field in self?.runStatusCommand(field) }
        statusDetails.onCancelOperation = { StatusOperationCenter.shared.cancel($0) }
        statusDetails.returnKeyboardToText = { [weak self] in
            guard let self else { return }
            self.hostWindow?.makeFirstResponder(self.keyboardFocusView)
        }
        // Editor events make the bar follow an edit or a selection change in the same turn of
        // the run loop; the timer started by visibilityChanged() covers state no event reports.
        stateObserver = NotificationCenter.default.addObserver(
            forName: .TTEditorStateDidChange, object: nil, queue: nil
        ) { [weak self] note in
            precondition(Thread.isMainThread)
            let changed = note.object as? TTEditor
            MainActor.assumeIsolated {
                guard let self, !self.statusClosed, let editor = changed else { return }
                if editor === self.primaryEditor || editor === self.secondary {
                    self.speech?.revalidate()
                    self.updateInlineFindValidation()
                    if let jump = self.lineJump, jump.editor === editor, jump.revision != editor.revision {
                        self.lineJumpDocumentChanged()
                    }
                    if let preview = self.findPreview, preview.editor === editor, preview.revision != editor.revision {
                        self.scheduleFindPreview()
                    }
                    if self.isPresented { self.refreshStatusDetails(source: .editorEvent) }
                }
                // Another tab's view of the same document changes this tab's preview too.
                if let preview = self.previewCoordinator,
                    editor === self.primaryEditor || editor.sharesDocument(with: self.primaryEditor)
                {
                    preview.documentStateChanged()
                }

            }
        }
        // Minimising and restoring a hostWindow changes isVisible without any order call.
        visibilityObservers = [
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification
        ].map {
            NotificationCenter.default.addObserver(forName: $0, object: hostWindow, queue: nil) { [weak self] _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated {

                    self?.visibilityChanged()

                }
            }
        }
        // A long operation on this document, or on none, shows its progress and Cancel here.
        visibilityObservers.append(
            NotificationCenter.default.addObserver(
                forName: StatusOperationCenter.didChange, object: StatusOperationCenter.shared, queue: nil
            ) { [weak self] _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated { self?.refreshStatusOperation() }
            })
        refreshStatusOperation()
        visibilityChanged()
        refreshStatusDetails(for: document)
        if let error = document.lastRecoveryError { document.showRecoveryFailure(error, in: self) }
        if host.isInFocusMode { applyFocusMode() }
        updateInlineFindValidation()
        // The first document hostWindow opens where the last one was left. A later tab takes the
        // frame of the visible tab when it is shown, which replaces whatever is applied here.
        // This comes last: the title bar and toolbar set up above change the hostWindow's height.
    }
    private func removeVisibilityObservers() {
        visibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }
        visibilityObservers = []
    }
    /// Starts the recurring status refresh when the hostWindow comes on screen and stops it when the
    /// hostWindow leaves, so a hidden tab has no timer at all.
    func visibilityChanged() {
        speech?.revalidate()
        previewVisibilityChanged()
        EditorSettingsApplication.tabWasShown(self)
        if !isActiveTab && renderedFindSession != nil { closeFindBar(returningKeyboard: false) }
        if !isActiveTab && findPreview != nil { endFindPreview() }
        // An entry that was only being typed is not a jump: leaving the tab puts the caret back.
        if !isActiveTab && goToLineBarVisible { closeGoToLineBar(restoring: true, returningKeyboard: false) }
        let visible = isPresented && !statusClosed && statusTimerInterval != nil
        if !visible {
            statusTimer?.invalidate()
            statusTimer = nil
            return
        }
        guard statusTimer == nil else { return }
        let timer = Timer(timeInterval: statusTimerInterval ?? 0.2, repeats: true) { [weak self] _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated {

                self?.statusTimerTick()

            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .default)
        statusTimer = timer
    }
    /// One polling tick. Kept separate from Timer so checks can insert an edit before every tick
    /// and an idle tick after the last edit, even on a busy runner.
    func statusTimerTick() {
        guard isPresented else {
            visibilityChanged()
            return
        }
        host.refreshTitleContext()
        (document as? TextDocument)?.refreshGitChanges()
        refreshStatusDetails(source: .pollingTick)
        statusTickRevision = (document as? TextDocument)?.editor.revision
    }
    /// A failed recovery write is shown in red with a tooltip as well as in words, and stays
    /// until the document reports a successful write.
    private var transientStatus: (message: String, id: UUID)?
    /// Says why something the person just did had no effect, in the status line for a few seconds
    /// and to assistive technology, then shows the save state again. A standing recovery failure
    /// is never replaced.
    ///
    /// A `followUp` is offered as a button in the row, not as an instruction in the message. It
    /// stays after the message has gone, for as long as it still applies. `announcement` is
    /// what assistive technology hears instead of the message, for a follow-up that has to be
    /// pointed out in words there.
    func showTransientStatus(
        _ message: String, compactMessage: String? = nil, seconds: TimeInterval = 4, announce: Bool = true,
        announcement: String? = nil, followUp: StatusFollowUp? = nil
    ) {
        if let followUp { offerStatusFollowUp(followUp) }
        guard transientStatus?.message != message else { return }
        if announce { Announce.say(announcement ?? message, from: hostWindow) }
        guard let doc = document as? TextDocument, doc.lastRecoveryError == nil, !recoveryStatusFailed else { return }
        let id = UUID()
        transientStatus = (message, id)
        applyStatusMessage(message, compactMessage: compactMessage)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak doc] in
            guard let self, self.transientStatus?.id == id else { return }
            self.transientStatus = nil
            if let doc, doc.lastRecoveryError == nil {
                self.showRecoveryStatus(doc.currentSaveStateStatus, failed: false)
            }
        }
    }
    func showRecoveryStatus(
        _ message: String, failed: Bool, failureSummary: String = "⚠︎ Recovery copy not written",
        preservingTransient: Bool = false
    ) {
        // The expiry handler reads the latest save state. A completed recovery copy
        // need not cut short feedback from the command the person just performed.
        if preservingTransient && !failed && transientStatus != nil { return }
        transientStatus = nil
        recoveryStatusFailed = failed
        if failed, fullStatusText != message { Announce.say(message, from: hostWindow) }
        let doc = document as? TextDocument
        let compact =
            doc?.compactPausedRecoveryStatus
            ?? (doc?.recoveredOrigin == nil ? message : "Recovered copy — Save As to keep")
        applyStatusMessage(message, compactMessage: failed ? failureSummary : compact)
        updateFocusRecoveryWarning()
        // The failure is carried by the words, the symbol and the heavier weight; the label
        // colour is the primary one in every state (DS-61, DS-62).
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: failed ? .semibold : .regular)
        updateLeadingStatus()
    }
    /// The follow-up button of the row, and whether it still applies.
    private var statusFollowUp: StatusFollowUp?
    var hasStatusFollowUp: Bool { statusFollowUp != nil }
    func offerStatusFollowUp(_ followUp: StatusFollowUp?) {
        guard followUp != nil || statusFollowUp != nil else { return }
        statusFollowUp = followUp
        statusDetails.setFollowUp(followUp)
    }
    /// Shows the newest long operation on this tab's document in the row, or none.
    private func refreshStatusOperation() {
        guard !statusClosed else {
            statusDetails.setProgress(nil)
            return
        }
        (document as? TextDocument)?.refreshSaveProgressPanel()
        let operation = StatusOperationCenter.shared.operation(for: views)
        statusDetails.setProgress(
            operation.map {
                StatusProgress(id: $0.id, title: $0.title, fraction: $0.fraction, cancelLabel: $0.cancelLabel)
            })
    }
    /// After a change to many lines: the counts in words and Show Changes as a button, until
    /// the text changes again (DS-40: a quiet status message, never an alert).
    func showBulkChange(_ receipt: BulkChangeReceipt) {
        guard let doc = document as? TextDocument, receipt.before != nil else {
            showTransientStatus(receipt.summary, compactMessage: receipt.counts)
            return
        }
        let revision = doc.editor.revision
        let followUp = StatusFollowUp(
            title: "Show Changes", accessibilityLabel: "Show the changes made by \(receipt.name)",
            toolTip: "Compares the text before and after \(receipt.name).",
            run: { [weak self] in self?.showBulkChanges(nil) },
            isCurrent: { [weak doc] in doc?.bulkReceipt != nil && doc?.editor.revision == revision })
        showTransientStatus(
            receipt.summary, compactMessage: receipt.counts,
            announcement: receipt.summary + " Show Changes is a button in the status bar.", followUp: followUp)
    }
    /// A saved language that is no longer available: the chooser is one press away.
    func showUnavailableLanguage() {
        showTransientStatus(
            "The saved language profile is unavailable.",
            announcement: "The saved language profile is unavailable. Choose Language is a button in the status bar.",
            followUp: StatusFollowUp(
                title: "Choose Language…", accessibilityLabel: "Choose a language for this document",
                toolTip: "Opens the language chooser.",
                run: { [weak self] in self?.runStatusCommand(.language) },
                isCurrent: { [weak self] in (self?.document as? TextDocument)?.deferredLargeFileLanguage != nil }))
    }
    enum StatusRefreshSource {
        case explicit, editorEvent, pollingTick
    }
    /// Updates the cheap badges immediately. Only a polling tick can recognize an idle interval;
    /// a queued editor event after the tick observed an edit is not an idle observation (V32-01).
    /// Explicit action refreshes keep their immediate metrics capture.
    func refreshStatusDetails(for suppliedDocument: TextDocument? = nil, source: StatusRefreshSource = .explicit) {
        guard let doc = suppliedDocument ?? document as? TextDocument else { return }
        if isActiveTab {
            host.fileInformation?.update()
            host.refreshDocumentOutline()
        }
        pathBar.refresh(doc)
        updateStickyHeadings(doc)
        statusDetails.showsLargeFileAction = doc.deferredLargeFileLanguage != nil
        if let offered = statusFollowUp, !offered.isCurrent() { offerStatusFollowUp(nil) }
        statusRefreshCount += 1
        // Any refresh in a hostWindow on screen restarts a missing timer, the editor-event path included.
        if statusTimer == nil { visibilityChanged() }
        let editor = activeEditor, info = editor.statusInfo
        let revision = doc.editor.revision
        let allowsMetricsCapture =
            isPresented && (source == .explicit || (source == .pollingTick && statusTickRevision == revision))
        if statusRevision != revision && !statusMetricsPending && allowsMetricsCapture {
            // Capture the authoritative bytes in one copy on main; the scan happens off-main.
            // One in-flight task bounds work for rapid edits.
            let bytes = doc.editor.utf8Data
            statusMetricsPending = true
            statusMetricsCaptureCount += 1
            let deliver: @MainActor @Sendable (Int, String) -> Void = { [weak self, weak doc] count, eol in
                guard let self else { return }
                self.statusMetricsPending = false
                guard let doc, self.document === doc, doc.editor.revision == revision else { return }
                self.cachedCharacterCount = count
                self.cachedEndings = eol
                self.statusRevision = revision
                if self.isPresented { self.refreshStatusDetails() }
            }
            DispatchQueue.global(qos: .utility).async {
                let (count, eol) = StatusMetrics.scan(bytes)
                DispatchQueue.main.async { deliver(count, eol) }
            }
        }
        // The same name the chooser and the Syntax Highlighting menu use (DS-20, DS-24).
        let language =
            EditorServices.current?.languages?.displayName(identifier: doc.languageIdentifier)
            ?? (doc.languageIdentifier == LanguageProfile.plainTextID ? "Plain Text" : doc.languageIdentifier)
        let eol =
            cachedEndings.isEmpty ? ([0: "CRLF", 1: "CR", 2: "LF"][info.eol.rawValue] ?? "LF") : cachedEndings
        let indentation =
            (info.useTabs == true ? "Tabs" : "Spaces") + ": \(info.tabWidth)"
        // VoiceOver names each text area after its document, and after its pane in a split view.
        for (index, pane) in views.enumerated() {
            let name =
                (doc.displayName ?? "Untitled")
                + (views.count > 1 ? (index == 0 ? ", first pane" : ", second pane") : "")
            if pane.accessibilityDocumentName != name { pane.accessibilityDocumentName = name }
        }
        var items: [StatusItem] = [
            .init(field: .document, text: doc.displayName + (doc.isDocumentEdited ? " *" : "")),
            .init(field: .bookmarks, text: Strings.count(doc.editor.bookmarkCount, .bookmark)),
            .init(field: .language, text: language),
            .init(
                field: .position,
                text:
                    "Ln \(Strings.number(info.line)), Col \(Strings.number(info.column))"
            ),
            .init(field: .characters, text: Strings.count(cachedCharacterCount, .character)),
            .init(field: .lines, text: Strings.count(info.lines, .line))
        ]
        // The generation changes with every edit, every bridge call that can move a selection
        // and every selection update Scintilla reports; the main range is compared as well.
        let selectionKey = SelectionKey(
            editor: ObjectIdentifier(editor), revision: revision, generation: editor.selectionGeneration,
            count: editor.selectionCount, anchor: editor.selectionAnchor, caret: editor.selectionCaret)
        if cachedSelectionKey != selectionKey {
            cachedSelectedCount = editor.selectedCharacterCount
            cachedSelectionKey = selectionKey
        }
        if cachedSelectedCount > 0 {
            items.append(.init(field: .selectedCharacters, text: Strings.count(cachedSelectedCount, .character)))
        }
        if editor.selectionCount > 1 {
            items.append(.init(field: .selections, text: Strings.count(editor.selectionCount, .selection)))
        }
        items += [
            .init(
                field: .font,
                text: String(
                    format: Strings.text("status.textSize", "Text size %@ pt"),
                    Strings.points(info.fontSize))),
            .init(field: .indent, text: indentation),
            .init(field: .encoding, text: doc.format.encoding.displayName + (doc.format.bom ? " BOM" : "")),
            .init(field: .eol, text: eol), .init(field: .wrap, text: editor.wrap ? "Wrap" : "No Wrap")
        ]
        if editor.readOnly { items.append(.init(field: .readOnly, text: "Read Only")) }
        statusSummaryItems = items
        // The position field runs Go to Line; what its menu used to list about the document is
        // its tooltip and accessibility help instead.
        let statistics = statusStatistics.joined(separator: "\n")
        let rowOrder: [StatusField] = [.position, .selectedCharacters, .selections, .language, .indent, .encoding, .eol]
        statusDetails.update(
            rowOrder.compactMap { field in
                guard let item = items.first(where: { $0.field == field }) else { return nil }
                return field == .position ? StatusItem(field: field, text: item.text, detail: statistics) : item
            })
    }
    /// The document statistics the position field carries in its tooltip and accessibility
    /// help, one per line: lines, characters, bookmarks, text size, wrapping, access, and the
    /// selection when there is one.
    var statusStatistics: [String] {
        let totals: [StatusField] = [.lines, .characters, .bookmarks, .font, .wrap, .readOnly]
        return totals.compactMap { field in statusSummaryItems.first { $0.field == field }?.text }
            + statusSummaryItems.filter { [.selectedCharacters, .selections].contains($0.field) }.map {
                String(format: Strings.text("status.fieldValue", "%@: %@"), $0.field.displayName, $0.text)
            }
    }
    /// The one command of a status field that runs directly (DS-20: the same actions the menu
    /// bar's Find > Go to Line… and View > Syntax Highlighting > Choose Language… send).
    /// View > Syntax Highlighting > Choose Language…, sent down the responder chain like Go to
    /// Line, so it acts on the tab that has the keyboard and is disabled when there is none
    /// (DS-21). The status row's language field runs the same command.
    @objc func chooseLanguage(_ sender: Any?) { runStatusCommand(.language) }
    func runStatusCommand(_ field: StatusField) {
        guard !statusClosed, focusPresentationChrome(explicit: false) else { return }
        EditorServices.current?.noteActiveController(self)
        lastEditor = activeEditor
        switch field {
        case .position: goToLine(nil)
        case .language: EditorServices.current?.languages?.chooseLanguage(nil)
        default: break
        }
    }
    /// The menu a status bar field opens, for the active pane. Building it changes nothing, so
    /// its wording can be checked without showing it.
    @objc func showBulkChanges(_ sender: Any?) {
        guard let receipt = (document as? TextDocument)?.bulkReceipt, let before = receipt.before,
            let after = receipt.after, let compare = EditorServices.current?.compare
        else { return }
        Task { [weak self] in
            do {
                let pair = try await Task.detached {
                    try (
                        TextSnapshot(bytes: before, source: .freeText(UUID()), label: receipt.name + " — Before"),
                        TextSnapshot(bytes: after, source: .freeText(UUID()), label: receipt.name + " — After")
                    )
                }.value
                _ = try await compare.open(original: .snapshot(pair.0), modified: .snapshot(pair.1))
            } catch { self?.showTransientStatus(error.localizedDescription) }
        }
    }
    func statusOptionsMenu(_ key: String) -> NSMenu? {
        let field =
            key == "count"
            ? StatusField.characters : (key == "selection" ? .selectedCharacters : StatusField(rawValue: key))
        guard let field else { return nil }
        return statusOptionsMenu(field)
    }
    func statusOptionsMenu(_ key: StatusField) -> NSMenu? {
        guard let doc = document as? TextDocument else { return nil }
        let editor = activeEditor, info = editor.statusInfo
        let menu = NSMenu()
        menu.autoenablesItems = false
        // No status menu lists a catalogue command any more: each lists only what belongs to
        // its own field, and the commands the menu bar has are reached there.
        func add(
            _ title: String, _ action: Selector, _ target: AnyObject, _ value: String? = nil, _ checked: Bool = false,
            _ enabled: Bool = true
        ) {
            menu.addItem(
                title: title, action: action, target: target, representedObject: value,
                isEnabled: enabled, state: checked ? .on : .off)
        }
        func heading(_ title: String) {
            menu.addItem(title: title, action: nil, isEnabled: false)
        }
        switch key {
        case .encoding:
            heading("Reload using encoding…")
            for encoding in FileEncoding.allCases {
                add(
                    encoding.displayName, #selector(TextDocument.reloadEncoding(_:)), doc, encoding.rawValue,
                    doc.format.encoding == encoding, doc.fileURL != nil)
            }
            menu.addItem(.separator())
            heading("Convert document encoding (save separately)")
            for target in FileFormat.convertTargets {
                add(
                    target.title, #selector(TextDocument.convertEncoding(_:)), doc, target.code,
                    doc.format == target.format, !editor.readOnly)
            }
        case .indent:
            heading("Indentation for this document")
            add("Tabs", #selector(statusOption(_:)), self, "tabs", info.useTabs == true)
            add("Spaces", #selector(statusOption(_:)), self, "spaces", info.useTabs == false)
            menu.addItem(.separator())
            for n in [2, 3, 4, 8] {
                add("Width: \(n)", #selector(statusOption(_:)), self, "width.\(n)", info.tabWidth == n)
            }
        case .eol:
            heading("Convert document line endings")
            for (name, code) in [("LF — Unix / macOS", "LF"), ("CRLF — Windows", "CRLF"), ("CR — Classic Mac", "CR")] {
                let current =
                    cachedEndings.isEmpty ? [0: "CRLF", 1: "CR", 2: "LF"][info.eol.rawValue] : cachedEndings
                add(name, #selector(convertEOL(_:)), self, code, current == code, !editor.readOnly)
            }
        case .position, .language:
            // These fields run one command when clicked and have no menu: Go to Line and the
            // language chooser.
            return nil
        case .selectedCharacters, .selections:
            add("Clear Selection", #selector(statusOption(_:)), self, "clearSelection")
        case .characters, .lines, .wrap, .font, .bookmarks, .document, .readOnly:
            // Not fields of the row. Totals, text size, wrapping and access are read in the
            // position field's tooltip; their commands are in the menu bar (Find > Bookmarks,
            // View > Zoom In, View > Wrap Lines, File > Save and Read Only).
            return nil
        }
        return menu
    }
    /// F277: neither jump has a recordable step, so a recording is discarded when the caret or the
    /// selection actually moves, and not for a cancelled dialog, a line that does not exist or a
    /// selection that was already empty.
    static func goToLine(_ line: Int, in editor: TTEditor, macros: MacroController?) -> Bool {
        guard let macros else { return editor.goToLine(line) }
        return macros.unrecordedJump(in: editor, reason: "Go to Line is not recorded in macros yet.") {
            editor.goToLine(line)
        }
    }
    @discardableResult static func clearSelection(in editor: TTEditor, macros: MacroController?) -> Bool {
        let clear = { editor.setSelectionAnchor(editor.selectionCaret, caret: editor.selectionCaret) }
        guard let macros else { return clear() }
        return macros.unrecordedJump(
            in: editor, reason: "Clear Selection is not recorded in macros yet.", clear)
    }
    @objc private func statusOption(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let editor = activeEditor, info = editor.statusInfo
        switch id {
        case "tabs", "spaces":
            (document as? TextDocument)?.choseDocumentIndentation()
            editor.configureTabWidth(info.tabWidth, useTabs: id == "tabs")
        case "clearSelection": Self.clearSelection(in: editor, macros: EditorServices.current?.macros)
        default:
            if id.hasPrefix("width."), let width = Int(id.dropFirst(6)) {
                (document as? TextDocument)?.choseDocumentIndentation()
                editor.configureTabWidth(width, useTabs: info.useTabs)
            }
        }
        refreshStatusDetails()
    }
    /// A line and a column, both counted from 1, the column with tab stops as the status row
    /// counts them. A column past the end of the line is the end of the line. The same macro
    /// rule as `goToLine(_:in:macros:)`.
    static func goTo(line: Int, column: Int?, in editor: TTEditor, macros: MacroController?) -> Bool {
        guard let column else { return goToLine(line, in: editor, macros: macros) }
        let jump = { () -> Bool in
            guard line >= 1, line <= editor.statusInfo.lines, column >= 1 else { return false }
            editor.show(line: line, column: column)
            return true
        }
        guard let macros else { return jump() }
        return macros.unrecordedJump(in: editor, reason: "Go to Line is not recorded in macros yet.", jump)
    }
    /// Find > Go to Line… (Command-L) and the position field of the status row: one field in the
    /// find bar's place (DS-10, DS-44). Typing a line the document has shows it; Return goes
    /// there; Escape puts the caret, the selection and the scroll position back.
    @objc func goToLine(_ sender: Any?) {
        guard !statusClosed, (document as? TextDocument)?.isOpen == true else { return }
        if renderedFindSession != nil { closeFindBar(returningKeyboard: false) }
        revealSource()
        host.activate(self, focus: false)
        let field = goToLineBar.field
        if !goToLineBarVisible {
            // An unaccepted Find selection goes back first, so it is not what Escape restores.
            if findBarVisible {
                endFindPreview()
                cancelInlineSearch()
            }
            let editor = activeEditor
            lastEditor = editor
            lineJump = LineJumpPreview(editor)
            lineEntryTyped = false
            field.stringValue = String(editor.statusInfo.line)
            showLineRange(for: editor)
            showBar(.goToLine)
        }
        hostWindow?.makeFirstResponder(field)
        field.selectText(nil)
    }
    private func showLineRange(for editor: TTEditor) {
        let lines = editor.statusInfo.lines
        goToLineBar.field.placeholderString = lines == 1 ? "1" : "1–\(Strings.number(lines))"
        goToLineBar.show(GoToLineEntry.hint(lines), rejected: false)
    }
    /// Reads the field against the document as it is now and shows the range or the reason.
    /// `accepting` is Return: an empty field is then an entry that needs correcting.
    @discardableResult private func readLineEntry(accepting: Bool) -> (line: Int, column: Int?)? {
        guard let jump = lineJump, let editor = jump.editor, EditorLifetime.isOpen(editor) else { return nil }
        let lines = editor.statusInfo.lines
        var entry = GoToLineEntry.parse(goToLineBar.field.stringValue, lines: lines)
        if accepting, entry == .empty { entry = GoToLineEntry.parse(":", lines: lines) }
        switch entry {
        case .target(let line, let column):
            showLineRange(for: editor)
            return (line, column)
        case .empty:
            showLineRange(for: editor)
        case .rejected(let reason):
            goToLineBar.show(reason, rejected: true)
        }
        return nil
    }
    private func lineEntryChanged() {
        guard let jump = lineJump, let editor = jump.editor else { return }
        lineEntryTyped = true
        if let target = readLineEntry(accepting: false) {
            let shown = jump.show(
                line: target.line, column: target.column,
                recording: EditorServices.current?.macros?.isRecording(in: editor) == true)
            // The preview never unfolds: say why the line itself is not on screen.
            if let shown, shown != target.line { goToLineBar.show(GoToLineEntry.folded(target.line), rejected: false) }
        } else {
            // Nothing to show: the text is where it was when Go to Line opened.
            jump.restoreSelection()
            jump.restoreScroll()
        }
    }
    /// The text changed under an open Go to Line (another view, an automation). The place to go
    /// back to is still where the caret was when the field opened: the editor has moved it with
    /// the edit, and the previewed line never takes its place. The range and the entry are read
    /// against the new text, the line typed is shown again, and when the edit deleted the text
    /// the caret was in, the field says that Escape goes to the nearest place left.
    private func lineJumpDocumentChanged() {
        guard let jump = lineJump, let editor = jump.editor, EditorLifetime.isOpen(editor) else { return }
        let displaced = jump.noteDocumentChanged()
        if lineEntryTyped { lineEntryChanged() } else { readLineEntry(accepting: false) }
        if displaced, !goToLineBar.entryIsMarked {
            goToLineBar.show(GoToLineEntry.displaced(editor.statusInfo.lines), rejected: false)
        }
    }
    /// Return, or Go: the only thing that makes the jump. A rejected entry stays in the field
    /// with the reason beside it (DS-45): no alert, no sound, and the caret does not move.
    /// Return on the line the field opened with, untouched, changes nothing at all.
    @objc func commitGoToLine(_ sender: Any?) {
        guard goToLineBarVisible, !statusClosed, let jump = lineJump, let editor = jump.editor,
            EditorLifetime.isOpen(editor)
        else {
            closeGoToLineBar(restoring: false, returningKeyboard: true)
            return
        }
        guard lineEntryTyped else {
            closeGoToLineBar(restoring: true, returningKeyboard: true)
            return
        }
        guard let target = readLineEntry(accepting: true) else {
            jump.restoreSelection()
            jump.restoreScroll()
            return
        }
        // The preview goes back first, so the jump is made from where the person was: one move,
        // and the one that unfolds the line if it was hidden.
        jump.restoreSelection()
        let departure = VisitedPlace(self, editor: editor)
        // This is the jump: the one a macro recording has to know about (F277).
        guard
            Self.goTo(line: target.line, column: target.column, in: editor, macros: EditorServices.current?.macros)
        else {
            goToLineBar.show(
                "There is no line \(target.line). \(GoToLineEntry.range(editor.statusInfo.lines))", rejected: true)
            return
        }
        host.visitHistory.depart(departure)
        closeGoToLineBar(restoring: false, returningKeyboard: true)
        refreshStatusDetails()
    }
    /// Escape, or Cancel.
    @objc func cancelGoToLine(_ sender: Any?) { closeGoToLineBar(restoring: true, returningKeyboard: true) }
    /// `restoring` puts back what a typed entry was only showing. `returningKeyboard` is false
    /// when the tab does not hold the keyboard, or is closing.
    func closeGoToLineBar(restoring: Bool, returningKeyboard: Bool) {
        guard goToLineBarVisible else { return }
        let jump = lineJump
        lineJump = nil
        let editor = jump?.editor ?? activeEditor
        if restoring { jump?.restoreSelection() }
        showBar(.none)
        if restoring, !statusClosed {
            // The editor has its height back before the top line is put back.
            presentationRoot.layoutSubtreeIfNeeded()
            jump?.restoreScroll()
        }
        jump?.end()
        goToLineBar.show("", rejected: false)
        if returningKeyboard { hostWindow?.makeFirstResponder(editor) }
    }
    /// Puts the caret at the start of a line, counted from 1, on the engine's own line model.
    /// False, with nothing changed, for a line the document does not have or a view that has
    /// left its hostWindow. Does not touch a macro recording; the Go to Line bar passes the recorder.
    static func goToLine(_ line: Int, in editor: TTEditor) -> Bool {
        guard EditorLifetime.isOpen(editor) else { return false }
        return goToLine(line, in: editor, macros: nil)
    }
    // The workspace window owns the toolbar; a tab answers with the same definitions (DS-20).
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        host.toolbarAllowedItemIdentifiers(toolbar)
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        host.toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        host.toolbar(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: willBeInsertedIntoToolbar)
    }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        let menu = NSMenuItem(title: item.label, action: item.action, keyEquivalent: "")
        let enabled = validateMenuItem(menu)
        if item.itemIdentifier == EditorToolbarCommand.wrap.identifier {
            EditorToolbarCommand.updateWrapItem(item, wrapped: menu.state == .on)
        }
        if item.action == #selector(clone(_:)) {
            item.menuFormRepresentation?.state = menu.state
            let help =
                secondary == nil
                ? EditorToolbarCommand.split.scope
                : Strings.text("toolbar.split.close.help", "Return this tab to one view of the document.")
            if item.toolTip != help {
                item.toolTip = help
                item.image = NSImage(
                    systemSymbolName: secondary == nil ? EditorToolbarCommand.split.symbol : "checkmark.rectangle",
                    accessibilityDescription: help)
                if let hostWindow { EditorToolbarAccessibility.apply(to: hostWindow) }
            }
        }
        return enabled
    }
    private func refreshCloneToolbar() { host.validateToolbar() }
    func toolbarWillAddItem(_ notification: Notification) { host.toolbarWillAddItem(notification) }
    func toolbarDidRemoveItem(_ notification: Notification) { host.toolbarDidRemoveItem(notification) }
    func saveToolbarArrangement() { host.saveToolbarArrangement() }
    func refreshAutomationToolbar() { host.refreshAutomationToolbar() }
    nonisolated override func responds(to selector: Selector!) -> Bool {
        let inherited = super.responds(to: selector)
        guard !inherited, Thread.isMainThread else { return inherited }
        return MainActor.assumeIsolated {
            guard let doc = document as? TextDocument, doc.isOpen else { return false }
            return doc.responds(to: selector)
        }
    }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if Thread.isMainThread {
            let target: TextDocument? = MainActor.assumeIsolated {
                guard let doc = document as? TextDocument, doc.isOpen, doc.responds(to: selector) else { return nil }
                return doc
            }
            if let target { return target }
        }
        return super.forwardingTarget(for: selector)
    }
    override func showWindow(_ sender: Any?) { host.show(self, sender: sender) }
    override func close() { presentationRoot.removeFromSuperview() }
    override func synchronizeWindowTitleWithDocumentName() { host.metadataChanged() }
    override func setDocumentEdited(_ dirtyFlag: Bool) { host.metadataChanged() }
    func retireTab(inFavorOf successor: TTEditor) {
        guard !isRetired else { return }
        isRetired = true
        let retiring = views
        // Invalidate every pane before forms, macro hooks or retirement notifications
        // can synchronously query another pane in this retiring tab.
        retiring.forEach { EditorLifetime.retire($0) }
        prepareForClose()
        // Detach the whole native root before removing its children: AppKit may retain the
        // first removed container, but it must not retain retired editors or this adapter.
        presentationRoot.removeFromSuperview()
        for view in retiring {
            EditorServices.current?.macros?.editorWillRetire(view)
            view.retire(inFavorOf: successor)
            view.onMacroStep = nil
            view.onChange = nil
            view.menu = nil
            view.removeFromSuperview()
        }
        secondary = nil
        lastEditor = nil
        presentationRoot.subviews.forEach { $0.removeFromSuperview() }
    }
    func prepareForClose() {
        speech?.stop()
        if renderedFindSession != nil { closeFindBar(returningKeyboard: false) }
        tearDownPreview()
        closeGoToLineBar(restoring: false, returningKeyboard: false)
        saveToolbarArrangement()
        endFindPreview(restore: false)
        cancelInlineSearch()
        grammarTask?.cancel()
        grammarTask = nil
        spellingTask?.cancel()
        spellingTask = nil
        statusClosed = true
        updateInlineFindValidation()
        statusTimer?.invalidate()
        statusTimer = nil
        if let stateObserver {
            NotificationCenter.default.removeObserver(stateObserver)
            self.stateObserver = nil
        }
        removeVisibilityObservers()
        focusObservation?.invalidate()
        focusObservation = nil
        // TextDocument.close has already made the shared document read-only for both panes.
        primaryEditor.onFocus = nil
        secondary?.onFocus = nil
        primaryEditor.onReadOnlyAttempt = nil
        secondary?.onReadOnlyAttempt = nil
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }
    @objc func changeStructureSelection(_ sender: NSMenuItem) {
        guard validateMenuItem(sender), let id = sender.representedObject as? String,
            let action = StructureSelectionCommand(rawValue: id),
            action.perform(in: activeEditor, map: (document as? TextDocument)?.structureMap)
        else { return }
        EditorServices.current?.macros?.invalidateRecording(reason: "A code selection changed while recording.")
    }
    @objc func command(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let id = sender.representedObject as? String else { return }
        if (NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder is NSTextView {
            // Native editing selectors reach the field directly; this is only the custom-command path.
            reportCommandFailure(
                "This command is unavailable while a text field is being edited. Return to the document, then try again."
            )
            return
        }
        do { try perform(command: id) } catch is EditorCommandFailure {
            reportCommandFailure(EditorCommandFailure.unsupported.localizedDescription)
        } catch { TTAlert.present(error) }
    }
    private func reportCommandFailure(_ message: String) {
        NSSound.beep()
        showTransientStatus(
            message,
            compactMessage: Strings.text("status.commandUnavailable", "This editor command is unavailable."))
    }
    /// The full error can begin with an arbitrarily long file name. The failure stays visible.
    func showSearchFailure(_ error: Error, seconds: TimeInterval = 4, announce: Bool = true) {
        showTransientStatus(
            error.localizedDescription,
            compactMessage: Strings.text("status.searchFailed", "Search could not complete."), seconds: seconds,
            announce: announce)
    }
    /// Runs one editor command on the active editor. A command that edits text is refused with the
    /// read-only reason before anything else happens, so a macro recording is left as it was.
    func perform(command id: String) throws {
        guard !CompareCommandScope.blocksWorkspace else { throw EditorCommandFailure.unsupported }
        let editor = activeEditor
        if id.hasPrefix("transform."), let transform = EditorTransform(rawValue: String(id.dropFirst(10))) {
            try editor.requireWritable()
            EditorServices.current?.macros?.invalidateRecording(
                reason: "This text transform is not yet recorded.")
            let capture = BulkChangeCapture(editor, name: transform.title)
            try transform.apply(to: editor)
            capture?.finish()
            return
        }
        guard let command = EditorCommand(rawValue: id) else { throw EditorCommandFailure.unsupported }
        if command == .zoomIn || command == .zoomOut {
            changeZoom(by: command == .zoomIn ? 1 : -1)
            return
        }
        if TTEditor.commandModifiesText(command.nativeIdentifier) { try editor.requireWritable() }
        let recorder = EditorServices.current?.macros
        if let preference = command.viewPreference, let settings = EditorServices.current?.settings {
            // One stored choice for every editor view; the settings write applies it to all of them.
            recorder?.willExecuteCommand(id, on: editor)
            settings.toggle(preference)
            return
        }
        let finishing: ((Bool) -> Void)?
        if command == .bookmarkCutLines || command == .bookmarkDeleteLines {
            finishing = recorder?.prepareUnrecordedChange(
                in: editor, reason: "The command ‘\(command.title)’ cannot be recorded. No partial macro will be saved."
            )
        } else {
            recorder?.willExecuteCommand(id, on: editor)
            finishing = nil
        }
        let before = editor.revision
        let usesClipboard = command == .bookmarkCutLines || command == .bookmarkCopyLines
        let board = usesClipboard ? RuntimeEnvironment.current.generalPasteboard() : nil
        let priorName = editor.exchangeNextUndoName(command.title)
        let accepted = editor.executeCommand(command.nativeIdentifier, using: board)
        _ = editor.exchangeNextUndoName(priorName)
        finishing?(accepted && editor.revision != before)
        guard accepted else { throw EditorCommandFailure.unsupported }
    }
    /// A toggle's checkmark. The three stored View choices show the Editor Settings value, which
    /// every view has; the other toggles show the given view's own state.
    private func isChecked(_ command: EditorCommand, in editor: TTEditor) -> Bool {
        if let preference = command.viewPreference, let settings = EditorServices.current?.settings {
            return settings.isEnabled(preference)
        }
        return editor.commandIsChecked(command.nativeIdentifier)
    }
    deinit {
        precondition(Thread.isMainThread)
        MainActor.assumeIsolated {

            statusTimer?.invalidate()
            focusObservation?.invalidate()
            if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
            visibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }

        }
    }
    private enum TopBar { case none, find, goToLine }
    /// The find bar and Go to Line share one place above the text; showing one hides the other.
    private func showBar(_ bar: TopBar) {
        guard let findBar else { return }
        let rules = [(TopBar.none, splitBelowTabs), (.find, splitBelowFindBar), (.goToLine, splitBelowGoToLineBar)]
        rules.filter { $0.0 != bar }.forEach { $0.1?.isActive = false }
        findBar.isHidden = bar != .find
        goToLineBar.isHidden = bar != .goToLine
        updatePathBarVisibility()
        rules.first { $0.0 == bar }?.1?.isActive = true
    }
    private func setFindBar(visible: Bool) {
        guard let findBar, findBar.isHidden == visible else { return }
        if visible, goToLineBarVisible { closeGoToLineBar(restoring: true, returningKeyboard: false) }
        showBar(visible ? .find : .none)
    }
    /// The Replace row of the find bar. The bar's height follows; the editor view keeps the line
    /// at its top when its height changes, so the text does not scroll.
    func setReplaceRow(shown: Bool) {
        guard let findBar, findBar.showsReplace != shown else { return }
        findBar.setShowsReplace(shown)
    }
    var replaceRowShown: Bool { findBar?.showsReplace == true }
    /// The text other apps and the Find and Replace hostWindow last searched for.
    static var findPasteboardText: String {
        get { RuntimeEnvironment.current.readFindText() }
        set { RuntimeEnvironment.current.writeFindText(newValue) }
    }
    /// Text typed in the Find and Replace window or in another find bar is shown here as it is
    /// typed. The field that is being typed in is never the one set, and no search is scheduled.
    func acceptSharedFindText() {
        guard let search = EditorServices.current?.searchController else { return }
        let query = search.sharedQuery, replacement = search.sharedReplacement
        var changed = false
        let queryChanged = !findField.stringValue.utf8.elementsEqual(query.utf8)
        if queryChanged {
            endFindPreview()
            findField.stringValue = query
            clearFindFieldMark()
            changed = true
        }
        if !replaceField.stringValue.utf8.elementsEqual(replacement.utf8) {
            replaceField.stringValue = replacement
            changed = true
        }
        sharedQuerySeen = query
        sharedReplacementSeen = replacement
        if changed {
            cancelInlineSearch()
            if queryChanged && renderedFindSession != nil { renderedFindContentChanged() }
        }
    }
    /// Before the bar is shown or acts: a field changed here by anything other than typing (which
    /// is shared as it happens) is shared now; an untouched field takes the shared text.
    private func reconcileSharedFindText() {
        guard let search = EditorServices.current?.searchController else { return }
        if !findField.stringValue.utf8.elementsEqual(sharedQuerySeen.utf8) {
            sharedQuerySeen = findField.stringValue
            search.setSharedQuery(sharedQuerySeen, from: self)
        } else if !search.sharedQuery.utf8.elementsEqual(sharedQuerySeen.utf8) {
            sharedQuerySeen = search.sharedQuery
            findField.stringValue = sharedQuerySeen
        }
        if !replaceField.stringValue.utf8.elementsEqual(sharedReplacementSeen.utf8) {
            sharedReplacementSeen = replaceField.stringValue
            search.setSharedReplacement(sharedReplacementSeen, from: self)
        } else if !search.sharedReplacement.utf8.elementsEqual(sharedReplacementSeen.utf8) {
            sharedReplacementSeen = search.sharedReplacement
            replaceField.stringValue = sharedReplacementSeen
        }
    }
    /// Another application's search is taken in when the Find field is empty, as before; text
    /// left on the find pasteboard from before this launch is not (a new launch starts empty).
    private func importFindPasteboardIfEmpty() {
        guard findField.stringValue.isEmpty else { return }
        if let search = EditorServices.current?.searchController {
            search.importFindPasteboard(onlyIfEmpty: true)
            reconcileSharedFindText()
        } else {
            findField.stringValue = Self.findPasteboardText
        }
    }
    private static func historyTitle(_ entry: String) -> String {
        let line = entry.replacingOccurrences(of: "\n", with: " ↵ ").replacingOccurrences(of: "\t", with: " ⇥ ")
        return line.count > 60 ? String(line.prefix(60)) + "…" : line
    }
    /// The last ten searches, then the last ten replacements in a submenu (DS-23), each with a
    /// command that forgets them. `replacements` is the menu shown under the Replace field.
    func findHistoryMenu(replacements: Bool) -> NSMenu {
        let history = EditorServices.current?.searchController?.findHistory ?? FindHistory()
        func section(_ entries: [String], replacement: Bool) -> NSMenu {
            let menu = NSMenu(title: replacement ? "Recent Replacements" : "Recent Searches")
            menu.autoenablesItems = false
            for entry in entries {
                let item = NSMenuItem(
                    title: Self.historyTitle(entry), action: #selector(chooseFindHistory(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                item.identifier = .init(replacement ? "find.history.replacement" : "find.history.query")
                item.toolTip = entry.count > 60 ? String(entry.prefix(400)) : nil
                menu.addItem(item)
            }
            if entries.isEmpty {
                let none = NSMenuItem(
                    title: replacement ? "No Recent Replacements" : "No Recent Searches", action: nil,
                    keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            } else {
                menu.addItem(.separator())
                let clear = NSMenuItem(
                    title: replacement ? "Clear Recent Replacements" : "Clear Recent Searches",
                    action: #selector(clearFindHistory(_:)), keyEquivalent: "")
                clear.target = self
                clear.identifier = .init(replacement ? "find.history.clear.replacement" : "find.history.clear.query")
                menu.addItem(clear)
            }
            return menu
        }
        if replacements { return section(history.replacements, replacement: true) }
        if renderedFindSession != nil { return section(history.queries, replacement: false) }
        let menu = section(history.queries, replacement: false)
        menu.addItem(.separator())
        let nested = NSMenuItem(title: "Recent Replacements", action: nil, keyEquivalent: "")
        nested.submenu = section(history.replacements, replacement: true)
        menu.addItem(nested)
        return menu
    }
    /// The Find field's magnifying glass shows the history; rebuilt whenever the history changes.
    func refreshFindHistory() { findField.searchMenuTemplate = findHistoryMenu(replacements: false) }
    @objc func chooseFindHistory(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? String else { return }
        let replacement = sender.identifier?.rawValue == "find.history.replacement"
        if replacement {
            replaceField.stringValue = entry
            sharedReplacementSeen = entry
            EditorServices.current?.searchController?.setSharedReplacement(entry, from: self)
            cancelInlineSearch()
            // A replacement chosen from the Find field's history is shown, not put in a hidden field.
            setReplaceRow(shown: true)
        } else {
            findField.stringValue = entry
            sharedQuerySeen = entry
            EditorServices.current?.searchController?.setSharedQuery(entry, from: self)
            clearFindFieldMark()
            cancelInlineSearch()
            // Choosing an entry is the same as typing it: the live count follows.
            scheduleFindPreview()
        }
    }
    @objc func clearFindHistory(_ sender: NSMenuItem) {
        EditorServices.current?.searchController?.clearHistory(
            replacements: sender.identifier?.rawValue == "find.history.clear.replacement")
    }
    /// DS-45: an expression that does not compile marks the field. The count label beside it says
    /// so, the field carries the whole message as its help and tooltip, and the status line shows it.
    private func markFindField(_ message: String) {
        findField.toolTip = message
        findField.setAccessibilityHelp(message)
    }
    private func clearFindFieldMark() {
        guard findField.toolTip != nil else { return }
        findField.toolTip = nil
        findField.setAccessibilityHelp(nil)
    }
    var findFieldIsMarked: Bool { findField.toolTip != nil }
    private func showPreviewFailure(_ error: Error) {
        let message = error.localizedDescription
        if TTSearchEngine.invalidPattern(error as NSError) {
            findCount.stringValue = "Expression not valid"
            markFindField(message)
            showSearchFailure(error, announce: false)
        } else if let failure = error as? SearchFailure, failure == .largeDocumentRegex {
            findCount.stringValue = "Not available"
            showSearchFailure(error, announce: false)
        } else {
            findCount.stringValue = message
        }
        findCount.toolTip = message
        findCount.setAccessibilityHelp(message)
    }
    func endFindPreview(restore: Bool = true) {
        let ending = findPreview
        findPreview = nil
        previewFoundNothing = false
        ending?.cancel(restore: restore)
        findCount.stringValue = ""
        findCount.toolTip = nil
        findCount.setAccessibilityHelp(nil)
    }
    func resumeVisibleFindPreview() {
        if renderedFindSession == nil && findBarVisible && findPreview?.editor !== activeEditor {
            syncFindFlags()
            scheduleFindPreview()
        }
    }
    private func syncFindFlags() {
        guard let search = EditorServices.current?.searchController else { return }
        let flags = search.sharedOptions(query: "", replacement: "")
        findOptions.show(matchCase: flags.matchCase, wholeWord: flags.wholeWord, mode: flags.mode)
    }
    func acceptSharedFindFlags() {
        guard findBarVisible || inlineSearchPending else { return }
        syncFindFlags()
        guard renderedFindSession == nil else { return }
        cancelInlineSearch()
        if findBarVisible && isActiveTab { scheduleFindPreview() }
    }
    private func inlineOptions(replacement: String = "") -> SearchOptions {
        EditorServices.current?.searchController?.sharedOptions(query: findField.stringValue, replacement: replacement)
            ?? SearchOptions(query: findField.stringValue, replacement: replacement)
    }
    private func scheduleFindPreview() {
        if renderedFindSession != nil {
            renderedFindContentChanged()
            return
        }
        guard findBarVisible, isActiveTab, !statusClosed, let document = document as? TextDocument, document.isOpen
        else {
            endFindPreview()
            return
        }
        let editor = activeEditor
        if findPreview?.editor !== editor || findPreview?.revision != editor.revision {
            endFindPreview()
            findPreview = InlineFindPreview(editor)
        }
        let options = inlineOptions()
        findCount.stringValue = ""
        findCount.toolTip = nil
        findCount.setAccessibilityHelp(nil)
        previewFoundNothing = false
        updateInlineFindValidation()
        findPreview?.search(
            options: options,
            isCurrent: { [weak self, weak editor] in
                guard let self, let editor else { return false }
                return self.findBarVisible && self.isActiveTab && self.activeEditor === editor
                    && !self.statusClosed && self.findField.stringValue.utf8.elementsEqual(options.query.utf8)
                    && self.inlineOptions() == options
            },
            publish: { [weak self] shown in
                guard let self else { return }
                self.previewFoundNothing = shown.foundNothing
                if let failure = shown.failure {
                    self.showPreviewFailure(failure)
                } else {
                    self.clearFindFieldMark()
                    self.findCount.stringValue = shown.count
                    self.findCount.toolTip = shown.detail ?? shown.count
                    self.findCount.setAccessibilityHelp(shown.detail)
                }
                self.updateInlineFindValidation()
            })
    }
    /// Find… (Command-F): one row, unless the Replace row was left open or a replacement is in use.
    @objc func showFind(_ sender: Any?) { showFindBar(replacing: false) }
    /// The find bar with its Replace row open.
    @objc func showFindWithReplace(_ sender: Any?) { showFindBar(replacing: true) }
    private func showFindBar(replacing: Bool) {
        guard (document as? TextDocument)?.isOpen == true else { return }
        if renderedFindSession != nil { closeFindBar(returningKeyboard: false) }
        revealSource()
        host.activate(self, focus: false)
        cancelInlineSearch()
        // Remember the pane the find bar acts on before focus leaves it.
        lastEditor = activeEditor
        setFindBar(visible: true)
        syncFindFlags()
        endFindPreview()
        findPreview = InlineFindPreview(activeEditor)
        reconcileSharedFindText()
        importFindPasteboardIfEmpty()
        // The person's own choice with the disclosure control lasts for the session. Until there
        // is one, the row is shown only for a replacement that is in use.
        setReplaceRow(
            shown: replacing || (EditorFindBar.rememberedShowsReplace ?? !replaceField.stringValue.isEmpty))
        hostWindow?.makeFirstResponder(findField)
        findField.selectText(nil)
        updateInlineFindValidation()
        scheduleFindPreview()
    }

    var canFindInRenderedPreview: Bool {
        !statusClosed && isActiveTab && viewMode != .source && !CompareCommandScope.blocksWorkspace
            && PreviewCoordinator.supportsRenderedFind(previewKind)
    }

    func showRenderedFind() {
        guard canFindInRenderedPreview, let coordinator = previewCoordinator else { return }
        if renderedFindSession == nil {
            let responder = hostWindow?.firstResponder as? NSView
            let fromSource = viewMode == .both && responder?.isDescendant(of: activeEditor) == true
            let origin = fromSource ? activeEditor : coordinator.pane.focusView
            endFindPreview()
            cancelInlineSearch()
            renderedFindSession = RenderedFindSession(returnView: origin)
            setRenderedFindAppearance(true)
            setFindBar(visible: true)
            reconcileSharedFindText()
            importFindPasteboardIfEmpty()
            renderedFindContentChanged()
        }
        hostWindow?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    private func setRenderedFindAppearance(_ enabled: Bool) {
        findBar?.setRenderedScope(enabled)
        findField.setAccessibilityLabel(
            enabled ? Strings.text("preview.find.field", "Find in Preview") : "Find in document")
        findNavigation.setAccessibilityLabel(
            enabled
                ? Strings.text("preview.find.navigation", "Navigate matches in Preview")
                : "Navigate matches in document")
        findCount.setAccessibilityLabel(
            enabled ? Strings.text("preview.find.results", "Find matches in Preview") : "Find matches in document")
        (findField.cell as? NSSearchFieldCell)?.searchButtonCell?.setAccessibilityLabel(
            enabled ? Strings.text("preview.find.history", "Recent searches") : "Recent searches and replacements")
        let help = enabled ? Strings.text("preview.find.literalHelp", "Find exact text with matching case.") : nil
        clearFindFieldMark()
        findField.setAccessibilityHelp(help)
        refreshFindHistory()
        updateRenderedFindStatus("")
    }

    func renderedFindContentChanged() {
        guard let session = renderedFindSession, let coordinator = previewCoordinator else { return }
        session.clear()
        coordinator.clearRenderedFind()
        updateInlineFindValidation()
        let query = findField.stringValue
        guard canFindInRenderedPreview, !query.isEmpty else {
            updateRenderedFindStatus("")
            return
        }
        guard query.utf16.prefix(RenderedFindSession.queryLimit + 1).count <= RenderedFindSession.queryLimit else {
            updateRenderedFindStatus(Strings.text("preview.find.queryLimit", "Search text is too long."))
            return
        }
        switch coordinator.renderedFindAvailability {
        case .waiting:
            updateRenderedFindStatus(Strings.text("preview.find.waiting", "Waiting for Preview…"))
            return
        case .unavailable:
            updateRenderedFindStatus(Strings.text("preview.find.unavailable", "Preview text is unavailable."))
            return
        case .available:
            updateRenderedFindStatus(Strings.text("preview.find.searching", "Searching Preview…"))
        }
        let request = session.request
        session.pending = Task { [weak self, weak session, weak coordinator] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, let session, let coordinator,
                self.renderedFindSession === session, self.canFindInRenderedPreview, session.request == request
            else { return }
            session.pending = nil
            coordinator.searchRenderedText(query) { [weak self, weak session] result in
                guard let self, let session, self.renderedFindSession === session,
                    session.request == request, self.canFindInRenderedPreview,
                    self.findField.stringValue.utf8.elementsEqual(query.utf8)
                else { return }
                session.result = result
                if let result, result.matches > 0 {
                    self.showRenderedMatch(0)
                } else if let result {
                    self.updateRenderedFindStatus(
                        result.partial
                            ? Strings.text("preview.find.partialZero", "No matches in the searched portion.")
                            : Strings.text("preview.find.zero", "No matches"))
                } else {
                    self.updateRenderedFindStatus(
                        Strings.text("preview.find.unavailable", "Preview text is unavailable."))
                }
                self.updateInlineFindValidation()
            }
        }
    }

    private func navigateRenderedFind(backwards: Bool) {
        guard let session = renderedFindSession, let result = session.result else { return }
        let query = findField.stringValue
        if let search = EditorServices.current?.searchController {
            search.remember(query: query, replacement: nil)
            search.shareFindPasteboard(query)
        }
        guard result.matches > 0 else { return }
        let index = (session.match ?? 0) + (backwards ? -1 : 1)
        showRenderedMatch((index + result.matches) % result.matches)
    }

    private func showRenderedMatch(_ index: Int) {
        guard let session = renderedFindSession, let result = session.result, let coordinator = previewCoordinator,
            coordinator.renderedFindAvailability == .available
        else { return }
        session.match = index
        let location = coordinator.revealRenderedMatch(index)
        let format =
            result.partial
            ? Strings.text("preview.find.partialPosition", "%1$@ of %2$@, partial")
            : Strings.text("preview.find.position", "%1$@ of %2$@")
        let position = String(format: format, Strings.number(index + 1), Strings.number(result.matches))
        updateRenderedFindStatus([position, location].compactMap { $0 }.joined(separator: " · "))
    }

    private func updateRenderedFindStatus(_ message: String) {
        findCount.stringValue = message
        findCount.toolTip = message.isEmpty ? nil : message
        findCount.setAccessibilityHelp(message.isEmpty ? nil : message)
    }

    @objc func hideFind(_ sender: Any?) { closeFindBar(returningKeyboard: true) }
    /// Closes the find bar. `returningKeyboard` is false when the bar is closed for a tab that
    /// does not hold the keyboard (its mode was changed from its tab while another tab is in
    /// use): the first responder must then stay where it is.
    func closeFindBar(returningKeyboard: Bool) {
        // Go to Line is in the same place and also acts on the source.
        if goToLineBarVisible {
            closeGoToLineBar(restoring: true, returningKeyboard: returningKeyboard)
            return
        }
        if let session = renderedFindSession {
            session.clear()
            previewCoordinator?.clearRenderedFind()
            renderedFindSession = nil
            setRenderedFindAppearance(false)
            setFindBar(visible: false)
            updateInlineFindValidation()
            if returningKeyboard {
                let returnView =
                    session.returnView.flatMap { $0.window === hostWindow ? $0 : nil }
                    ?? (viewMode == .source ? activeEditor : previewCoordinator?.pane.focusView)
                hostWindow?.makeFirstResponder(returnView)
            }
            return
        }
        endFindPreview()
        cancelInlineSearch()
        let editor = activeEditor
        editor.clearCurrentFindResult()
        setFindBar(visible: false)
        if returningKeyboard { hostWindow?.makeFirstResponder(editor) }
    }
    /// Command-E: the selected text becomes the text to find, here and in other apps.
    @objc func useSelectionForFind(_ sender: Any?) {
        endFindPreview(restore: false)
        cancelInlineSearch()
        let selected = activeEditor.selectedText
        guard !selected.isEmpty, !selected.contains(where: \.isNewline) else {
            NSSound.beep()
            showTransientStatus("Select text on one line to use it for Find.")
            return
        }
        findField.stringValue = selected
        if let search = EditorServices.current?.searchController {
            sharedQuerySeen = selected
            search.setSharedQuery(selected, from: self)
            search.shareFindPasteboard(selected)
        } else {
            Self.findPasteboardText = selected
        }
        clearFindFieldMark()
        updateInlineFindValidation()
        if renderedFindSession != nil { renderedFindContentChanged() }
    }
    /// Find Next and Find Previous from the menu. With nothing to find yet, the bar opens instead.
    func findFromMenu(backwards: Bool) {
        let previous = findField.stringValue
        reconcileSharedFindText()
        importFindPasteboardIfEmpty()
        if renderedFindSession != nil {
            if findField.stringValue.utf8.elementsEqual(previous.utf8) {
                navigateRenderedFind(backwards: backwards)
            } else {
                renderedFindContentChanged()
            }
            return
        }
        guard !findField.stringValue.isEmpty else {
            showFind(nil)
            return
        }
        performFind(backwards: backwards)
    }
    @objc func findFieldAction(_ sender: Any?) {
        // The search field also sends its action when its text is cleared.
        guard !findField.stringValue.isEmpty else { return }
        performFind(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true, focusEditor: false)
    }
    func controlTextDidBeginEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField,
            field === findField || field === replaceField || field === goToLineBar.field
        {
            _ = focusPresentationChrome()
        }
    }
    /// The keyboard left Go to Line without Return or Escape: Tab, Move Focus to Next Area, a
    /// click elsewhere. Only Return or Go makes the jump, so the bar closes and the caret, the
    /// selection and the scroll position go back. The one thing that stands is a caret the
    /// person has put in the text themselves since (a click there): that is their own move, made
    /// where they pointed, and it is not the previewed line.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextField === goToLineBar.field, let jump = lineJump else { return }
        // A click ends the editing before the click itself is delivered. Only a click that
        // places a caret in the text of the pane being previewed lets that caret stand. Any
        // other click (the other pane of a split, a line-number or fold margin, another group,
        // the sidebar) first puts this pane back exactly, and then does what it does.
        let mouseDowns: [NSEvent.EventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let event = goToLineClickEvent(), mouseDowns.contains(event.type), event.window === hostWindow,
            !goToLineBar.bounds.contains(goToLineBar.convert(event.locationInWindow, from: nil))
        {
            let placesCaret =
                event.type == .leftMouseDown
                && jump.editor?.textAreaContains(windowPoint: event.locationInWindow) == true
            if !placesCaret {
                jump.restoreSelection()
                jump.restoreScroll()
            }
            // Nothing more to put back: the bar closes once the click has been delivered, so the
            // views do not move under the pointer before it.
            jump.end()
            lineJump = nil
        }
        DispatchQueue.main.async { [weak self] in self?.goToLineLostKeyboard() }
    }
    /// The event being handled when the field stopped being edited. Checks supply their own.
    var goToLineClickEvent: @MainActor () -> NSEvent? = { NSApp.currentEvent }
    /// The keyboard has left the field by a key (Tab, Move Focus to Next Area) or by a click
    /// already dealt with above. Only Return or Go commits, so whatever is left is put back.
    func goToLineLostKeyboard() {
        guard goToLineBarVisible else { return }
        let responder = hostWindow?.firstResponder
        let inBar =
            (responder as? NSView)?.isDescendant(of: goToLineBar) == true
            || responder.map { goToLineBar.field.currentEditor() === $0 } == true
        if !inBar { closeGoToLineBar(restoring: true, returningKeyboard: false) }
    }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === goToLineBar.field {
            _ = focusPresentationChrome()
            lineEntryChanged()
            return
        }
        if let field = notification.object as? NSTextField, field === findField || field === replaceField {
            _ = focusPresentationChrome()
            cancelInlineSearch()
            // Shared as it is typed. This bar is the source, so its own field is left alone.
            let search = EditorServices.current?.searchController
            if field === findField {
                sharedQuerySeen = field.stringValue
                search?.setSharedQuery(field.stringValue, from: self)
                scheduleFindPreview()
            } else {
                sharedReplacementSeen = field.stringValue
                search?.setSharedReplacement(field.stringValue, from: self)
            }
        }
    }
    /// A segment was clicked. Each option that now differs from the shared one is set there, and
    /// the control then shows the shared options again (with the mode, for the Regex segment).
    @objc private func inlineFindOptionsChanged(_ sender: Any?) {
        guard focusPresentationChrome(), let search = EditorServices.current?.searchController else {
            syncFindFlags()
            return
        }
        let shared = search.sharedOptions(query: "", replacement: "")
        let changes: [(FindOptionsControl.Option, SearchController.InlineFlag, Bool)] = [
            (.matchCase, .matchCase, shared.matchCase), (.wholeWord, .wholeWord, shared.wholeWord),
            (.regex, .regex, shared.mode == .regularExpression)
        ]
        for (option, flag, current) in changes where findOptions.isOn(option) != current {
            search.setInlineFlag(flag, enabled: !current)
        }
        syncFindFlags()
    }
    @objc private func navigateFromBar(_ sender: NSSegmentedControl) {
        guard sender.selectedSegment >= 0 else { return }
        performFind(backwards: sender.selectedSegment == 0)
    }
    @objc private func showMoreFindOptions(_ sender: Any?) {
        guard focusPresentationChrome(), let search = EditorServices.current?.searchController else { return }
        reconcileSharedFindText()
        hideFind(nil)
        search.showFromInline(query: findField.stringValue, replacement: replaceField.stringValue, sender: sender)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === goToLineBar.field {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                cancelGoToLine(nil)
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                commitGoToLine(nil)
                return true
            }
            return false
        }
        // Down Arrow in either field opens that field's history (DS-73).
        if commandSelector == #selector(NSResponder.moveDown(_:)), control === findField || control === replaceField {
            presentFindHistory(findHistoryMenu(replacements: control === replaceField), control)
            return true
        }
        guard control === findField else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hideFind(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            findFieldAction(nil)
            return true
        }
        return false
    }
    @objc func findNext(_ sender: Any?) { performFind(backwards: false) }
    func performFind(backwards: Bool, focusEditor: Bool = true) {
        if renderedFindSession != nil {
            navigateRenderedFind(backwards: backwards)
            return
        }
        beginInlineSearch(action: backwards ? "previous" : "next", focusEditor: focusEditor)
    }
    @objc func replaceSelection(_ sender: Any?) {
        do { try replaceSelectionFromBar() } catch { TTAlert.explain(error) }
    }
    @objc func replaceAllFromBar(_ sender: Any?) {
        guard focusPresentationChrome() else { return }
        let editor = activeEditor
        guard !editor.readOnly else {
            (document as? TextDocument)?.noteReadOnlyAttempt()
            return
        }
        guard editor.selectionCount == 1 else {
            showTransientStatus("Use a single selection before replacing all matches.")
            return
        }
        beginInlineSearch(action: "replaceAll", focusEditor: true)
    }
    /// Replacing is strict: a caret, several selections or text that is not a match is never inserted into.
    func replaceSelectionFromBar() throws {
        guard focusPresentationChrome() else { return }
        let editor = activeEditor
        try editor.requireWritable()
        guard editor.selectionCount == 1, editor.selectionStart < editor.selectionEnd else {
            cancelInlineSearch()
            showTransientStatus("Select one match of the Find text before replacing it.")
            return
        }
        beginInlineSearch(action: "replaceOne", focusEditor: true)
    }
    /// Only metadata and bounded field prefixes are read here; validation never captures document text
    /// or runs a search. A selected range can still fail the worker's exact-match/revision checks.
    private func updateInlineFindValidation() {
        if let renderedFindSession {
            findNavigation.isEnabled = (renderedFindSession.result?.matches ?? 0) > 0
            replaceMatchButton.isEnabled = false
            replaceAllButton.isEnabled = false
            return
        }
        let editor = activeEditor
        let query = findField.stringValue
        let ready =
            !statusClosed && !inlineSearchPending && !query.isEmpty && query.utf16.prefix(65_537).count <= 65_536
        findNavigation.isEnabled = ready
        let canReplace =
            ready && !editor.readOnly && editor.selectionCount == 1
            && replaceField.stringValue.utf16.prefix(1_048_577).count <= 1_048_576
        replaceMatchButton.isEnabled = canReplace && editor.selectionStart < editor.selectionEnd
        // DS-21: the live count already searched the whole document for this text and found nothing.
        replaceAllButton.isEnabled = canReplace && !previewFoundNothing
        replaceAllButton.toolTip =
            previewFoundNothing ? "The Find text has no matches in this document, so there is nothing to replace." : nil
    }
    private func cancelInlineSearch() {
        inlineCancellation?.cancel()
        inlineCancellation = nil
        inlineSearchGeneration = UUID()
        inlineSearchPending = false
        endInlineOperation()
        updateInlineFindValidation()
    }
    /// The status-row operation of the find-bar search now running.
    private var inlineOperation: UUID?
    private func endInlineOperation(announce: String? = nil) {
        guard let id = inlineOperation else { return }
        inlineOperation = nil
        StatusOperationCenter.shared.end(id, announce: announce)
    }
    /// Cancel in the status row: the search stops, nothing is selected or replaced, and that is
    /// said, since the find bar reports a cancelled search nowhere else (DS-36, DS-72).
    private func cancelInlineSearchFromStatus() {
        guard let id = inlineOperation else { return }
        inlineOperation = nil
        cancelInlineSearch()
        if findCount.stringValue.hasSuffix("…") { findCount.stringValue = "" }
        StatusOperationCenter.shared.end(id, announce: "Search cancelled. Nothing was changed.")
    }
    /// Only scheduling and feedback belong to the bar. SearchController owns engine, navigation and replacement.
    private func beginInlineSearch(action: String, focusEditor: Bool, afterReplacement: Bool = false) {
        guard focusPresentationChrome() else { return }
        let editor = activeEditor
        // Menu/button actions commit the field editor and restore typing to the document. Return
        // keeps the field editor, so repeated Return and Shift-Return continue to work (DS-35).
        if focusEditor { hostWindow?.makeFirstResponder(editor) }
        let replacing = action == "replaceOne" || action == "replaceAll"
        reconcileSharedFindText()
        let options = inlineOptions(replacement: replacing ? replaceField.stringValue : "")
        cancelInlineSearch()
        guard !options.query.isEmpty, let delegate = EditorServices.current,
            let search = delegate.searchController, let capturedWindow = hostWindow
        else {
            return
        }
        findPreview?.cancel(restore: false)
        findCount.stringValue = ""
        if !afterReplacement {
            search.shareFindPasteboard(options.query)
        }
        // A search in a document above the engine's limit cannot be replayed, so it is not recorded.
        let large = search.isLargeDocument(editor)
        let token = inlineSearchGeneration, flag = TTSearchCancellation()
        inlineCancellation = flag
        inlineSearchPending = true
        // Shown in the status row with a Cancel button only if the search is still running
        // after a moment; a search that returns at once shows and says nothing.
        inlineOperation = StatusOperationCenter.shared.begin(
            replacing ? "Replacing in the document" : "Searching the document", in: editor,
            cancelLabel: replacing ? "Cancel replacing" : "Cancel search"
        ) { [weak self] in self?.cancelInlineSearchFromStatus() }
        updateInlineFindValidation()
        search.performInline(
            options: options, action: action, on: editor, cancellation: flag,
            isCurrent: { [weak self, weak editor, weak capturedWindow] in
                guard let self, let editor, let capturedWindow else { return false }
                return !self.statusClosed && self.isActiveTab && self.inlineSearchGeneration == token
                    && self.hostWindow === capturedWindow
                    && self.activeEditor === editor && self.findField.stringValue.utf8.elementsEqual(options.query.utf8)
                    && self.inlineOptions(replacement: options.replacement) == options
                    && (!replacing
                        || self.replaceField.stringValue.utf8.elementsEqual(options.replacement.utf8))
            },
            // Only a document searched in windows reports progress. The label ends with an
            // ellipsis, so it is shown without being announced step by step (DS-51, DS-72).
            progress: { [weak self] done, total in
                guard let self, self.inlineSearchGeneration == token, self.inlineSearchPending, total > 0 else {
                    return
                }
                self.findCount.stringValue = "Searching, \(Strings.number(min(100, done * 100 / total)))%…"
                // The same real progress in the status row, beside its Cancel button.
                if let id = self.inlineOperation {
                    StatusOperationCenter.shared.update(id, done: done, total: total)
                }
            },
            completion: { [weak self, weak editor] result in
                guard let self, self.inlineSearchGeneration == token else { return }
                self.inlineSearchPending = false
                self.inlineCancellation = nil
                // A match that is only selected is announced nowhere else; every other outcome
                // below says its own words.
                if case .applied = result, !replacing, !afterReplacement {
                    self.endInlineOperation(announce: "Search finished. A match is selected.")
                } else {
                    self.endInlineOperation()
                }
                if self.findCount.stringValue.hasSuffix("…") { self.findCount.stringValue = "" }
                self.updateInlineFindValidation()
                // The history takes a search once it has run, whatever it found; not one that was
                // refused, failed, went stale or was cancelled.
                switch result {
                case .applied, .replacedAll, .noMatch:
                    if !afterReplacement {
                        search.remember(query: options.query, replacement: replacing ? options.replacement : nil)
                    }
                case .stale, .cancelled, .failed: break
                }
                switch result {
                case .applied, .replacedAll:
                    self.endFindPreview(restore: false)
                    if self.findBarVisible { self.findPreview = InlineFindPreview(self.activeEditor) }
                    guard let editor else { return }
                    if large {
                        delegate.macros?.invalidateRecording(reason: SearchController.largeUnrecordable)
                    } else {
                        delegate.macros?.recordSearch(.init(options: options, action: action), editor: editor)
                    }
                    if case .replacedAll(let count) = result {
                        self.showTransientStatus(
                            count == 1
                                ? "Replaced 1 match. Undo restores it."
                                : "Replaced \(count) matches. Undo restores them.")
                    } else if action == "replaceOne" {
                        // Record the accepted edit now. Cancellation or a stale next result may
                        // leave just this legacy step in the macro, as in the advanced window.
                        self.showTransientStatus("Replaced the selected match. Undo restores it.")
                        self.beginInlineSearch(action: "next", focusEditor: false, afterReplacement: true)
                    } else if afterReplacement {
                        self.showTransientStatus("Replaced the selected match and selected the next match.")
                    }
                case .noMatch:
                    if afterReplacement {
                        self.showTransientStatus("Replaced the selected match. No further match.")
                    } else if action == "replaceAll" {
                        self.showTransientStatus("Replaced 0 matches.")
                    } else if action == "replaceOne" {
                        self.showTransientStatus("Select one match of the Find text before replacing it.")
                    } else {
                        NSSound.beep()
                        let query = options.query
                        self.showTransientStatus(
                            "No matches for “\(query.count > 60 ? String(query.prefix(60)) + "…" : query)”.")
                    }
                case .stale:
                    self.showTransientStatus(
                        afterReplacement
                            ? "Replaced the selected match. The document, selection or Find text changed before the next match."
                            : "The document, selection or Find text changed. Search again.")
                case .cancelled: break
                case .failed(let error):
                    if afterReplacement {
                        self.showTransientStatus(
                            "Replaced the selected match. Find Next failed. " + error.localizedDescription)
                    } else {
                        if TTSearchEngine.invalidPattern(error as NSError) {
                            self.markFindField(error.localizedDescription)
                        }
                        self.showSearchFailure(error)
                    }
                }
            })
    }
    @objc func clone(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard !statusClosed, (document as? TextDocument)?.isOpen == true else { return }
        host.activate(self, focus: false)
        if secondary != nil {
            closeSplit(sender)
            return
        }
        let clone = addClone()
        hostWindow?.makeFirstResponder(clone)
        refreshCloneToolbar()
    }
    private func addClone() -> TTEditor {
        let source = primaryEditor
        let clone = TTEditor(frame: split.bounds)
        // Everything document-level (text, read-only, tab settings, lexer and keyword lists,
        // undo) arrives with the shared document and is not written again here. The new pane
        // copies only what a view owns, from the pane it was cloned from.
        clone.shareDocument(with: source)
        clone.adoptViewState(from: source)
        if let doc = document as? TextDocument { EditorLifetime.bind(clone, to: doc, presentation: self) }
        wire(clone)
        clone.onReadOnlyAttempt = { [weak self] in (self?.document as? TextDocument)?.noteReadOnlyAttempt() }
        secondary = clone
        split.addArrangedSubview(clone)
        split.adjustSubviews()
        split.setPosition(split.bounds.width / 2, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        clone.layoutSubtreeIfNeeded()
        return clone
    }
    func sessionTab(documentID: DocumentID, pinned: Bool) -> WorkspaceLayoutState.Tab {
        let active = activeEditor
        var state = WorkspaceLayoutState.Tab(
            documentID: documentID, isPinned: pinned, anchorByte: active.selectionAnchor,
            caretByte: active.selectionCaret, firstVisibleLine: active.firstVisibleLine)
        if let secondary {
            let other = active === secondary ? primaryEditor : secondary
            let available = split.bounds.width - split.dividerThickness
            if var pending = pendingSplitLayout, var geometry = pending.split {
                // An unmounted tab has no final pane width. A checkpoint of it
                // must retain the last real viewport until it can be restored.
                pending.isPinned = pinned
                pending.documentID = documentID
                let savedActive = geometry.secondaryActive ? secondary : primaryEditor
                let savedOther = geometry.secondaryActive ? primaryEditor : secondary
                pending.anchorByte = savedActive.selectionAnchor
                pending.caretByte = savedActive.selectionCaret
                geometry.otherAnchorByte = savedOther.selectionAnchor
                geometry.otherCaretByte = savedOther.selectionCaret
                pending.zoom = sessionZoom(of: savedActive)
                geometry.otherZoom = sessionZoom(of: savedOther)
                pending.split = geometry
                return recordingViewMode(in: pending)
            }
            let fraction = available > 0 ? primaryEditor.frame.width / available : 0.5
            state.split = .init(
                otherAnchorByte: other.selectionAnchor, otherCaretByte: other.selectionCaret,
                otherFirstVisibleLine: other.firstVisibleLine, otherHorizontalOffset: other.horizontalScrollOffset,
                activeHorizontalOffset: active.horizontalScrollOffset, secondaryActive: active === secondary,
                primaryFraction: min(1, max(0, fraction)))
            state.split?.activeWrapping = wrapping(of: active)
            state.split?.otherWrapping = wrapping(of: other)
            state.split?.otherZoom = sessionZoom(of: other)
        }
        state.zoom = sessionZoom(of: active)
        return recordingViewMode(in: state)
    }
    /// A pane still at the Editor Settings default zoom records nothing and follows that default
    /// when the session is restored; only a zoom the person chose for the pane is kept.
    private func sessionZoom(of editor: TTEditor) -> Int? { editor.followsDefaultZoom ? nil : editor.zoomLevel }
    private func restoreSessionZoom(_ zoom: Int?, in editor: TTEditor) {
        editor.resetZoomLevel()
        if let zoom { editor.zoomLevel = zoom }
    }
    private func wrapping(of editor: TTEditor) -> WorkspaceLayoutState.PaneWrapping {
        editor.wrap
            ? .wrapped(documentLine: editor.sessionTopDocumentLine, subline: editor.sessionTopSubline)
            : .unwrapped
    }
    func restoreSessionTab(_ tab: WorkspaceLayoutState.Tab) {
        var active = primaryEditor
        pendingSplitLayout = nil
        if let state = tab.split {
            let clone = secondary ?? addClone()
            active = state.secondaryActive ? clone : primaryEditor
            let other = state.secondaryActive ? primaryEditor : clone
            // Zoom first: the rows and offsets restored below are measured at the restored size.
            restoreSessionZoom(state.otherZoom, in: other)
            restoreSessionZoom(tab.zoom, in: active)
            // Establish live, byte-clamped selections immediately, even when the
            // tab is hidden. Only geometry waits for the split's mounted width.
            other.restoreClosedTabView(anchor: state.otherAnchorByte, caret: state.otherCaretByte, firstVisibleLine: 0)
            active.restoreClosedTabView(anchor: tab.anchorByte, caret: tab.caretByte, firstVisibleLine: 0)
            pendingSplitLayout = tab
            applyRestoredSplitIfMounted()
        } else {
            if let clone = secondary { removeClone(clone) }
            restoreSessionZoom(tab.zoom, in: active)
            active.restoreClosedTabView(
                anchor: tab.anchorByte, caret: tab.caretByte, firstVisibleLine: tab.firstVisibleLine)
        }
        lastEditor = active
        restoreViewMode(from: tab)
    }
    func applyRestoredSplitIfMounted() {
        guard let tab = pendingSplitLayout, let state = tab.split, let secondary, split.window != nil else { return }
        let available = split.bounds.width - split.dividerThickness
        guard available >= 200 else { return }
        pendingSplitLayout = nil
        split.setPosition(max(100, min(available - 100, available * state.primaryFraction)), ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        let active = state.secondaryActive ? secondary : primaryEditor
        let other = state.secondaryActive ? primaryEditor : secondary
        let deferred = (document as? TextDocument)?.deferredLargeFileLanguage != nil
        func restore(_ pane: TTEditor, _ wrap: WorkspaceLayoutState.PaneWrapping?, _ row: Int, _ x: Int) {
            if let wrap {
                let enabled = !deferred && wrap != .unwrapped
                if pane.wrap != enabled { pane.wrap = enabled }
            }
            if case let .wrapped(line, subline) = wrap {
                pane.scrollTo(documentLine: line, subline: pane.wrap ? subline : 0)
            } else {
                pane.restoreClosedTabView(
                    anchor: pane.selectionAnchor, caret: pane.selectionCaret, firstVisibleLine: row)
            }
            pane.horizontalScrollOffset = x
        }
        restore(other, state.otherWrapping, state.otherFirstVisibleLine, state.otherHorizontalOffset)
        restore(active, state.activeWrapping, tab.firstVisibleLine, state.activeHorizontalOffset)
    }
    func splitView(
        _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat { max(100, proposedMinimumPosition) }
    func splitView(
        _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat { min(proposedMaximumPosition, splitView.bounds.width - 101) }
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard splitView.subviews.count == 2 else {
            splitView.subviews.first?.frame = splitView.bounds
            return
        }
        let available = max(0, splitView.bounds.width - splitView.dividerThickness)
        let left =
            available >= 200
            ? max(
                100,
                min(available - 100, splitView.subviews[0].frame.width + (splitView.bounds.width - oldSize.width) / 2))
            : available / 2
        splitView.subviews[0].frame = NSRect(x: 0, y: 0, width: left, height: splitView.bounds.height)
        splitView.subviews[1].frame = NSRect(
            x: left + splitView.dividerThickness, y: 0, width: available - left, height: splitView.bounds.height)
    }
    /// The off direction of View > Split Tab View. The menu lists the one toggle (`clone`,
    /// DS-D13); this selector stays for macros, the toolbar's checks and callers that only close.
    @objc func closeSplit(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let clone = secondary else { return }
        lastEditor = primaryEditor
        speech?.stop()
        hostWindow?.makeFirstResponder(primaryEditor)
        // Recording across views is not supported; say so even if no focus event was sent.
        EditorServices.current?.macros?.editorDidFocus(primaryEditor)
        removeClone(clone)
        refreshCloneToolbar()
    }
    private func removeClone(_ clone: TTEditor) {
        clone.onFocus = nil
        pendingSplitLayout = nil
        // Deferred results that do not depend on the clone's selection move to the primary view.
        EditorLifetime.retire(clone)
        clone.retire(inFavorOf: primaryEditor)
        clone.removeFromSuperview()
        secondary = nil
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !statusClosed, !CompareCommandScope.blocksWorkspace else { return false }
        switch item.action {
        case #selector(clone(_:)):
            item.state = secondary == nil ? .off : .on
            return true
        case #selector(normalizeUnicode(_:)): return canNormalizeUnicode
        case #selector(showReadingStatistics(_:)): return canShowReadingStatistics
        case #selector(toggleInvisibleCharacters(_:)):
            item.state = activeEditor.showsInvisibleCharacters ? .on : .off
            return canInspectInvisibleCharacters
        case #selector(inspectInvisibleCharacters(_:)): return canInspectInvisibleCharacters
        case #selector(lookUpSource(_:)): return lookupTarget(item) != nil
        case #selector(speakSelection(_:)): return canSpeakSelection && matchesSourceContext(item)
        case #selector(pauseSelectionSpeech(_:)): return speech?.state == .speaking
        case #selector(resumeSelectionSpeech(_:)): return speech?.state == .paused
        case #selector(stopSelectionSpeech(_:)): return speech != nil
        case #selector(toggleSpeechHighlight(_:)):
            item.state = highlightSpeech ? .on : .off
            return isActiveTab && (speech != nil || spellingSourceAvailable)
        case #selector(checkGrammar(_:)): return canCheckGrammar
        case #selector(stopGrammar(_:)): return grammarTask != nil && isActiveTab && workspaceOwnsCommandFocus
        case #selector(toggleLiveSpelling(_:)):
            item.state = (document as? TextDocument)?.liveSpelling == nil ? .off : .on
            return canToggleLiveSpelling
        case #selector(nextLiveSpellingIssue(_:)):
            return canChooseProofreadingLanguage && (document as? TextDocument)?.liveSpelling != nil
        case #selector(chooseProofreadingLanguage(_:)): return canChooseProofreadingLanguage
        case #selector(stopSpelling(_:)): return spellingInProgress && isActiveTab && workspaceOwnsCommandFocus
        case #selector(checkSelectionSpelling(_:)):
            return matchesSourceContext(item) && canCheckSpelling(selection: true)
        case #selector(checkDocumentSpelling(_:)), #selector(nextSpellingIssue(_:)):
            return matchesSourceContext(item) && canCheckSpelling(selection: false)
        case #selector(dragSelectionFile(_:)): return matchesSourceContext(item) && canDragSelectionFile
        case #selector(detectInformation(_:)): return matchesSourceContext(item) && canDetectInformation
        case #selector(mapAddress(_:)): return matchesSourceContext(item) && canMapAddress
        case #selector(translateSelection(_:)): return matchesSourceContext(item) && canTranslateSelection
        case #selector(collectExcerpt(_:)): return matchesSourceContext(item) && canCollectExcerpt
        case #selector(reviewExcerpts(_:)): return matchesSourceContext(item) && canReviewExcerpts
        case #selector(dragExcerpt(_:)): return matchesSourceContext(item) && canDragExcerpt
        case #selector(suggestTitle(_:)): return canSuggestTitle
        case #selector(draftMessage(_:)): return matchesSourceContext(item) && canDraftMessage
        case #selector(reviewSelectionForSharing(_:)): return matchesSourceContext(item) && canReviewSelectionForSharing
        case #selector(shareSelection(_:)): return matchesSourceContext(item) && canShareSelection
        case #selector(exportStandaloneHTML(_:)): return canExportStandaloneHTML
        case #selector(sharePreviewPDF(_:)): return canSharePreviewPDF
        case #selector(shareFormattedSelection(_:)): return canShareFormatted
        case #selector(shareDocumentCopy(_:)): return canShareDocument
        case #selector(copyForThisMacOnly(_:)): return matchesSourceContext(item) && canCopyForThisMacOnly
        case #selector(copyAsFormattedProse(_:)): return canCopyAsFormattedProse(item)
        case #selector(copyLinkToRange(_:)): return matchesSourceContext(item) && canCopyLinkToRange
        case #selector(copyLinkToSymbol(_:)): return matchesSourceContext(item) && canCopyLinkToSymbol
        case #selector(showDailyTasks(_:)): return canShowDailyTasks
        case #selector(findBacklinks(_:)): return canFindBacklinks
        case #selector(repairMarkdownLinks(_:)): return canRepairMarkdownLinks
        case #selector(insertDocumentLink(_:)): return canInsertDocumentLink
        case #selector(pasteWebLink(_:)):
            return matchesSourceContext(item) && canStartReviewedPaste(markdown: true)
        case #selector(pasteWithPreview(_:)):
            return matchesSourceContext(item) && canStartReviewedPaste(markdown: false)
        case #selector(recognizePhotoTable(_:)): return matchesSourceContext(item) && canExtractScreenshotText
        case #selector(scanPage(_:)): return matchesSourceContext(item) && canScanPage
        case #selector(extractScreenshotText(_:)): return matchesSourceContext(item) && canExtractScreenshotText
        case #selector(chooseFileReference(_:)): return canChooseFileReference
        case #selector(copyLinkToThisLine(_:)): return matchesSourceContext(item) && canCopyLinkToThisLine
        case #selector(renameOpenDocument(_:)), #selector(moveOpenDocument(_:)): return canRelocateDocument
        case #selector(editFinderTags(_:)):
            return canRelocateDocument && (document as? TextDocument)?.checkingFileLocation == false
        case #selector(openWith(_:)): return canOpenWith
        case #selector(showFileInformation(_:)): return canShowFileInformation
        case #selector(duplicateAsUntitled(_:)): return canDuplicateDocument
        case #selector(appendSelectionToFile(_:)): return canAppendSelection
        case #selector(pasteAsMarkdownTable(_:)), #selector(pasteAsMarkdownTableWithoutHeaders(_:)):
            return canPasteMarkdownTable
        case #selector(copyLinkToHeading(_:)): return currentMarkdownHeading != nil
        case #selector(closeSplit(_:)): return secondary != nil
        case #selector(setDocumentViewMode(_:)): return validateDocumentViewMode(item)
        case #selector(toggleDocumentPreview(_:)): return validateToggleDocumentPreview(item)
        case #selector(reviewTable(_:)): return matchesReviewTable(item) && canReviewTable
        case #selector(toggleSyncPreviewScrolling(_:)): return validateSyncPreviewScrolling(item)
        case #selector(changeStructureSelection(_:)):
            guard !((NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder is NSTextView),
                let id = item.representedObject as? String, let action = StructureSelectionCommand(rawValue: id)
            else { return false }
            return action.isAvailable(in: activeEditor, map: (document as? TextDocument)?.structureMap)
        case #selector(command(_:)):
            if (NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder is NSTextView { return false }
            guard let id = item.representedObject as? String else { return false }
            if id.hasPrefix("transform."), EditorTransform(rawValue: String(id.dropFirst(10))) != nil {
                return !activeEditor.readOnly
            }
            guard let command = EditorCommand(rawValue: id) else { return false }
            switch command {
            case .zoomIn: return canZoom(by: 1)
            case .zoomOut: return canZoom(by: -1)
            case .bookmarkClearAll, .bookmarkCopyLines, .bookmarkCutLines, .bookmarkDeleteLines:
                guard activeEditor.hasBookmarks else { return false }
            default: break
            }
            item.state = command.isToggle && isChecked(command, in: activeEditor) ? .on : .off
            return !TTEditor.commandModifiesText(command.nativeIdentifier) || !activeEditor.readOnly
        case #selector(toggleWrap(_:)):
            // Wrapping belongs to the view, as the status bar's Wrap field shows it.
            item.state = activeEditor.wrap ? .on : .off
            return true
        default:
            if let doc = document as? TextDocument, let action = item.action, doc.responds(to: action) {
                return doc.validateMenuItem(item)
            }
            return true
        }
    }
    @objc private func enableLargeFileEditing(_ sender: Any?) {
        guard focusPresentationChrome() else { return }
        (document as? TextDocument)?.enableLargeFileEditing()
    }
    @objc func toggleWrap(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        activeEditor.wrap.toggle()
        host.validateToolbar()
    }
    @objc func comment(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let raw = sender.representedObject as? String, let command = CommentCommand(rawValue: raw),
            let app = EditorServices.current, let document = document as? TextDocument
        else { return }
        guard let profile = app.languages?.profile(identifier: document.languageIdentifier) else {
            TTAlert.explain(
                "Comments are not available for this language",
                detail: "Choose a language with comment syntax in the Language menu, then try again.")
            return
        }
        do {
            try activeEditor.requireWritable()
            app.macros?.invalidateRecording(reason: "Language-specific comments are not yet recorded.")
            try command.apply(to: activeEditor, profile: profile)
        } catch { TTAlert.present(error) }
    }
    @objc func columnInsert(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        let editor = activeEditor
        do { try editor.requireWritable() } catch {
            TTAlert.explain(error)
            return
        }
        let revision = editor.revision, selections = editor.selectionRanges
        let alert = TTAlert()
        alert.messageText = "Insert into Each Selection"
        alert.informativeText =
            "Use Option-drag for a rectangle or add multiple carets. Text replaces each selected range; numbering follows selection order."
        let text = NSTextField(string: "")
        text.placeholderString = "Text to insert"
        let number = NSButton(checkboxWithTitle: "Insert sequential numbers", target: nil, action: nil)
        let start = NSTextField(string: "1"), step = NSTextField(string: "1")
        text.setAccessibilityLabel("Text to insert into each selection")
        number.setAccessibilityLabel("Insert sequential numbers into each selection")
        start.setAccessibilityLabel("Starting column number")
        step.setAccessibilityLabel("Column number increment")
        let stack = NSStackView(views: [
            text, number, NSTextField(labelWithString: "Start"), start, NSTextField(labelWithString: "Increment"), step
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 400, height: 180)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Insert").identifier = NSUserInterfaceItemIdentifier("column.insert")
        alert.addButton(withTitle: "Cancel", role: .cancel).identifier = NSUserInterfaceItemIdentifier("column.cancel")
        for (control, name) in [(text as NSView, "text"), (number, "number"), (start, "start"), (step, "step")] {
            control.identifier = NSUserInterfaceItemIdentifier("column." + name)
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var values = Array(repeating: text.stringValue, count: editor.selectionCount)
        if number.state == .on {
            guard let first = Int(start.stringValue), let increment = Int(step.stringValue) else {
                TTAlert.explain(
                    "Start and Increment must be whole numbers", detail: "No column insertion was applied.")
                return
            }
            values = []
            var value = first
            for i in 0..<editor.selectionCount {
                values.append(String(value))
                if i + 1 < editor.selectionCount {
                    let (next, overflow) = value.addingReportingOverflow(increment)
                    guard !overflow else {
                        TTAlert.explain(
                            "The number sequence is too large", detail: "No column insertion was applied.")
                        return
                    }
                    value = next
                }
            }
        }
        EditorServices.current?.macros?.invalidateRecording(reason: "Column insertion is not yet recorded.")
        if !Self.applyColumn(values, to: editor, revision: revision, selections: selections) {
            let error = TTAlert()
            error.messageText = "Selections changed or are not writable"
            error.informativeText = "No column insertion was applied."
            error.runModal()
        }
    }
    static func applyColumn(_ values: [String], to editor: TTEditor, revision: UInt, selections: [TTSelectionRange])
        -> Bool
    {
        guard EditorLifetime.isOpen(editor), editor.selectionRanges == selections else { return false }
        return editor.replaceSelections(values, expectedRevision: revision)
    }
    @objc func convertEOL(_ sender: NSMenuItem) {
        guard let identifier = sender.representedObject as? String, let mode = LineEnding(rawValue: identifier) else {
            return
        }
        do { try convertLineEndings(to: mode.nativeMode) } catch { TTAlert.explain(error) }
    }
    /// Refused with the read-only reason before a macro recording is touched.
    func convertLineEndings(to mode: TTLineEndingMode) throws {
        let editor = activeEditor
        try editor.requireWritable()
        EditorServices.current?.macros?.invalidateRecording(
            reason: "Line-ending conversion is not yet recorded.")
        guard editor.convertLineEndings(mode) else {
            throw DocumentActionError.lineEndingsRejected
        }
        (document as? TextDocument)?.choseLineEnding = true
    }
}
