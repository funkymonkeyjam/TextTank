import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Coalesces worker progress before scheduling main-thread work.
private final class FolderProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func admit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= 0.1 else { return false }
        last = now
        return true
    }
}

/// What the last Find-in-Folder action did, set wherever the status line is set.
enum FolderSearchOutcome: Equatable {
    case needsInput
    case searched(matches: Int, filesSearched: Int, skipped: Int, cancelled: Bool, limitReached: Bool)
    case replaced(replaced: Int, notReplaced: Int)
    case restored(restored: Int, other: Int)
    case noReplacementReport
    case staleResult
    case failed(String)
}

final class FolderSearchController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private enum Scope: Int, CaseIterable { case chosenFolder, workspaceFolders }
    private var selectedScope: Scope {
        ControlPresentation.selectedID(scope).flatMap(Int.init).flatMap(Scope.init(rawValue:)) ?? .chosenFolder
    }
    let queryField = NSTextField(), extensionField = NSTextField(), replacementField = NSTextField(),
        filterField = NSTextField()
    var workspaceRoots: () -> [URL] = { [] }
    var filterCatalog: () -> LanguageCatalog? = { nil } {
        didSet { updateFilterButton() }
    }
    var openFilePaths: () -> Set<Data> = {
        Set(
            NSDocumentController.shared.documents.compactMap {
                ($0 as? TextDocument)?.diskURL.map { Data($0.path.utf8) }
            })
    }
    private let filterButton = NSButton()
    private var fileFilters = FileFilters() {
        didSet { updateFilterButton() }
    }
    private func updateFilterButton() {
        let language = fileFilters.language.map { id in
            filterCatalog()?.profiles.first { $0.id == id }?.title
                ?? Strings.text("tokens.editor.missing", "Unavailable language")
        }
        let values = [
            fileFilters.folder, language, fileFilters.tag,
            fileFilters.open.map {
                $0 ? Strings.text("tokens.open", "Open") : Strings.text("tokens.closed", "Closed")
            },
            fileFilters.modifiedSince.map {
                $0.formatted(
                    date: .abbreviated, time: Calendar.current.startOfDay(for: $0) == $0 ? .omitted : .standard)
            }
        ].compactMap { $0 }
        filterButton.title =
            values.isEmpty
            ? Strings.text("tokens.edit", "Filters…")
            : String(format: Strings.text("tokens.count", "Filters (%ld)…"), values.count)
        filterButton.toolTip =
            values.isEmpty
            ? Strings.text("tokens.hint", "Filter by folder, syntax language, Finder tag, open state or date.")
            : values.joined(separator: " · ")
        filterButton.setAccessibilityLabel(
            Strings.text("tokens.access", "Find in Folder") + " · " + filterButton.title)
        filterButton.setAccessibilityHelp(filterButton.toolTip)
    }
    var displayTabWidth: () -> Int = { 4 }
    private let choose = NSButton(title: "Choose Folder…", target: nil, action: nil)
    private var protectedURLs: [URL] {
        NSDocumentController.shared.documents.flatMap { document in
            [document.fileURL, (document as? TextDocument)?.diskURL].compactMap { $0 }
        }
    }
    let scope = NSPopUpButton()
    var workspaceSearches: [NamedFolderSearch] = []
    let savedSearches = NSPopUpButton(frame: .zero, pullsDown: true)
    private let namedStore: NamedFolderSearchStore
    let hiddenButton = NSButton(checkboxWithTitle: "Include hidden files/folders", target: nil, action: nil)
    let preferenceNotice = AnnouncingLabel(labelWithString: "")
    let resetPreferencesButton = NSButton(title: "Reset Saved Settings…", target: nil, action: nil)
    private let preferences: JSONFileStore<FolderSearchSettings>
    let mode = NSPopUpButton()
    let wordButton = NSButton(checkboxWithTitle: "Whole word", target: nil, action: nil)
    let dotButton = NSButton(checkboxWithTitle: "Dot matches newline", target: nil, action: nil)
    let caseButton = NSButton(checkboxWithTitle: "Match case", target: nil, action: nil)
    let recursiveButton = NSButton(checkboxWithTitle: "Include subfolders", target: nil, action: nil)
    let folderLabel = NSTextField(labelWithString: "Choose a folder to search")
    let status = AnnouncingLabel(
        labelWithString: "Normal / Extended / Regular expression · UTF-8/UTF-16 · symlinks skipped")
    let table = ActivatingTableView(), details = NSTextView()
    private var folder: URL?
    private var searchedFolder: URL?
    private var searchedWorkspace: [Data]?
    private weak var recoveryHistory: FolderReplacementHistoryPanel?
    private var previewButton: NSButton!, exportButton: NSButton!
    private var activePatch: FolderReplacement.PatchPreview? {
        didSet { exportButton?.isEnabled = activePatch != nil && !isSearching }
    }
    private weak var patchSavePanel: NSSavePanel?
    var choosePatchFile: ((NSWindow) async -> URL?)?
    private var replaceButton: NSButton!
    private(set) var lastReplacementOutcomes: [FolderReplacementOutcome] = []
    private var matches: [FolderSearchMatch] = []
    private var searchedOptions = SearchOptions()
    /// True from the confirmation of Replace Matched Files until its report is shown or the
    /// window closes. A new search is refused meanwhile: starting one cancels the shared flag.
    private var replacing = false
    /// Asks before any file is changed. Replaceable so that checks need no modal alert.
    var confirmReplacement: (_ explanation: String) -> Bool = { explanation in
        let alert = TTAlert()
        alert.messageText = "Replace Matched Files?"
        alert.informativeText = explanation
        let replace = alert.addButton(withTitle: "Replace Files")
        replace.identifier = NSUserInterfaceItemIdentifier("folder.replace.confirm")
        // Files on disk change and editor Undo does not reach them, so Return is Cancel here.
        replace.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel", role: .cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }
    /// Passed to FolderReplacement as `beforeCommit`; nil in the app. Runs on the worker.
    var replacementBeforeCommit: (@Sendable (URL) -> Void)?
    /// Opens a result's file as a document. Replaceable so that checks show no window.
    var openResultDocument: (URL, @escaping (NSDocument?, Error?) -> Void) -> Void = { url, completion in
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
            completion(document, error)
        }
    }
    /// At most this many not-searched entries are written to the details view.
    static let maximumListedProblems = 200
    private var generation = UUID()
    private var cancellation: FolderSearchCancellation?
    /// The status-row operation of the folder search now running.
    private var statusOperation: UUID?
    private var work: Task<Void, Never>?
    private var searchButton: NSButton!, cancelButton: NSButton!
    // DS-36, DS-52, DS-70–73, DS-97. Reveal one item only on request. Finder
    // owns provider-specific download controls. A retry is always a new search.
    var requireResident: @Sendable (URL) throws -> Void = { try FileResidency.requireOnDisk($0) }
    var revealSkipped: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    let showSkipped = NSButton(title: "Show in Finder", target: nil, action: nil)
    private var firstOnlineItem: URL?
    private var partialSearch = false
    /// Closing an untouched Shortcut result must not silently persist the panel's replacement draft.
    private var shortcutSettings: FolderSearchSettings?

    private func offerRetry(for item: URL?) {
        firstOnlineItem = item
        showSkipped.isHidden = item == nil
        showSkipped.toolTip = item.map { "Show “\($0.lastPathComponent)” in Finder to download it." }
        searchButton.title = item == nil ? "Search" : "Retry Search"
    }

    @objc private func revealOnlineItem(_ sender: Any?) {
        guard !isSearching, let firstOnlineItem else { return }
        revealSkipped(firstOnlineItem)
    }
    /// True while a search or a replacement is running.
    private(set) var isSearching = false {
        didSet {
            showSkipped.isEnabled = !isSearching
            savedSearches.isEnabled = !isSearching
            filterButton.isEnabled = !isSearching
            resetPreferencesButton.isEnabled = !isSearching
            choose.isEnabled = !isSearching
            scope.isEnabled = !isSearching
            previewButton?.isEnabled = !isSearching && replaceButton.isEnabled
            exportButton?.isEnabled = !isSearching && activePatch != nil
        }
    }
    /// Nil while work is running and before the first action.
    private(set) var lastOutcome: FolderSearchOutcome?
    /// Called with the reason when opening a result moved the caret, which macros cannot record (F277).
    var onUnrecordableCommand: ((String) -> Void)?

    init(defaults: UserDefaults? = nil, preferencesURL: URL? = nil) {
        namedStore = NamedFolderSearchStore(
            url: AppStorage.url(.namedFolderSearches, under: preferencesURL?.deletingLastPathComponent()))
        let legacy = defaults ?? RuntimeEnvironment.legacyDefaults
        preferences = JSONFileStore(
            url: preferencesURL ?? AppStorage.url(.folderSearch), displayName: "Find in Folder settings",
            maximumBytes: FolderSearchSettings.maximumBytes, initial: FolderSearchSettings(),
            decode: FolderSearchSettings.decode,
            encode: { try $0.encoded() },
            legacyValue: {
                guard let legacy else { return nil }
                return try FolderSearchSettings.load(legacy)
            })
        // A panel, so the document window stays main while Find in Folder is key. It stays on
        // screen when the application is deactivated: a long search keeps its results visible.
        let window = ToolPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable])
        super.init(window: window)
        // Closing stops running work, so Escape closes this window only while it is idle.
        window.allowsEscapeToClose = { [weak self] in self?.isSearching != true }
        window.title = "Find in Folder"
        window.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(documentOpened(_:)),
            name: .textTankDocumentsDidChange, object: nil)
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 840, height: 600)
        choose.target = self
        choose.action = #selector(chooseFolder(_:))
        searchButton = NSButton(title: "Search", target: self, action: #selector(startSearch(_:)))
        replaceButton = NSButton(
            title: "Replace Matched Files…", target: self, action: #selector(replaceMatchedFiles(_:)))
        replaceButton.isEnabled = false
        replacementField.placeholderString = "Replacement (same mode as completed search)"
        cancelButton = NSButton(title: "Stop", target: self, action: #selector(cancelSearch(_:)))
        cancelButton.isEnabled = false
        ControlPresentation.populate(
            mode, choices: SearchOptions.Mode.allCases.map { (String($0.rawValue), $0.displayName) }, selected: "0")
        ControlPresentation.populate(
            scope, choices: [("0", "Chosen Folder"), ("1", "Workspace Folders")], selected: "0")
        scope.target = self
        scope.action = #selector(scopeChanged(_:))
        filterField.placeholderString = "Filename filters: *.swift *.txt !*Tests* !+\\build"
        filterField.toolTip =
            "Space-separated include globs; !pattern excludes files; !\\folder excludes root-child folders; !+\\folder excludes folders at every depth. Quote names with spaces."
        queryField.placeholderString = "Search expression"
        extensionField.placeholderString = "Extensions: txt, swift (blank = all)"
        queryField.target = self
        queryField.action = #selector(startSearch(_:))
        recursiveButton.state = .on
        caseButton.state = .on
        folderLabel.lineBreakMode = .byTruncatingMiddle
        savedSearches.addItem(withTitle: "Saved Searches")
        savedSearches.setAccessibilityLabel("Saved Searches")
        savedSearches.toolTip = "Save the current search or run a named search."
        savedSearches.menu?.autoenablesItems = false
        savedSearches.menu?.delegate = self
        let location = NSStackView(views: [scope, choose, folderLabel, savedSearches])
        let options = NSStackView(views: [caseButton, recursiveButton, extensionField, searchButton, cancelButton])
        options.spacing = 8
        filterButton.identifier = .init("tokens.edit")
        filterButton.target = self
        filterButton.action = #selector(editFilters(_:))
        filterButton.bezelStyle = .rounded
        let semantics = NSStackView(views: [mode, wordButton, dotButton, hiddenButton, filterButton])
        let history = NSButton(title: "Replacement Report", target: self, action: #selector(showReplacementReport(_:)))
        let undo = NSButton(
            title: "Undo Last Folder Replace…", target: self, action: #selector(undoLastFolderReplace(_:)))
        let review = NSButton(title: "Review Backups…", target: self, action: #selector(showRecoveryBatches(_:)))
        previewButton = NSButton(title: "Preview Patch", target: self, action: #selector(previewFolderPatch(_:)))
        exportButton = NSButton(title: "Export Preview…", target: self, action: #selector(exportFolderPatch(_:)))
        previewButton.isEnabled = false
        exportButton.isEnabled = false
        let replacements = NSStackView(views: [replacementField, replaceButton, previewButton, exportButton])
        showSkipped.isHidden = true
        showSkipped.target = self
        showSkipped.action = #selector(revealOnlineItem(_:))
        showSkipped.setAccessibilityLabel("Show the first online-only item in Finder")
        let recoveryActions = NSStackView(views: [history, undo, review, showSkipped])
        for (id, title, width) in [
            ("file", "File", 300.0), ("line", "Line:Column", 100.0), ("preview", "Preview", 500.0)
        ] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            if id == "file" { (column.dataCell as? NSTextFieldCell)?.lineBreakMode = .byTruncatingMiddle }
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(openResult(_:))
        // Return on the selected row does what a double-click on it does.
        table.onActivate = { [weak self] row in self?.openResult(at: row) }
        table.setAccessibilityLabel("Folder search results")
        table.toolTip = "Columns use the default tab width captured when the search started."
        for (control, label) in [
            (queryField as NSView, "Find in folder"), (replacementField, "Replace matches in files with"),
            (mode, "Folder search mode"), (scope, "Folder search scope"), (extensionField, "Filename extensions"),
            (filterField, "Filename filters")
        ] { control.setAccessibilityLabel(label) }
        table.usesAlternatingRowBackgroundColors = true
        let results = NSScrollView()
        results.documentView = table
        results.hasVerticalScroller = true
        results.hasHorizontalScroller = true
        details.isEditable = false
        details.isSelectable = true
        details.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let detailScroll = NSScrollView()
        detailScroll.documentView = details
        detailScroll.hasVerticalScroller = true
        details.autoresizingMask = [.width]
        details.isVerticallyResizable = true
        resetPreferencesButton.target = self
        resetPreferencesButton.action = #selector(resetSavedPreferences(_:))
        resetPreferencesButton.setAccessibilityLabel("Reset saved Find in Folder settings")
        preferenceNotice.setAccessibilityLabel("Saved Find in Folder settings status")
        preferenceNotice.lineBreakMode = .byWordWrapping
        preferenceNotice.maximumNumberOfLines = 2
        let preferenceSpacer = NSView()
        preferenceSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        resetPreferencesButton.setContentHuggingPriority(.required, for: .horizontal)
        let preferenceRow = NSStackView(views: [preferenceNotice, preferenceSpacer, resetPreferencesButton])
        preferenceRow.spacing = 8
        preferenceNotice.isHidden = preferences.state.error == nil
        let root = NSStackView(views: [
            location, queryField, replacements, recoveryActions, filterField, semantics, options, preferenceRow, status,
            results,
            detailScroll
        ])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        window.contentView = root
        for view in [
            location, queryField, replacements, recoveryActions, filterField, semantics, options, preferenceRow, status,
            results,
            detailScroll
        ] { view.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24).isActive = true }
        detailScroll.heightAnchor.constraint(equalToConstant: 100).isActive = true
        results.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        extensionField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        applySavedPreferences(preferences.value)
        if let error = preferences.state.error { showPreferenceFailure(error) }
        window.initialFirstResponder = queryField
        WindowFrames.track(window, as: "TextTank.FindInFolder")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    @objc func showSearch(_ sender: Any?) {
        updateFolderLabel()
        showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        // Also on reopening, when the window would otherwise keep whatever had focus last.
        window?.makeFirstResponder(queryField)
    }
    @objc private func chooseFolder(_ sender: Any?) {
        guard !isSearching, window?.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canDownloadUbiquitousContents = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, !isSearching else { return }
        folder = url
        scope.selectItem(at: 0)
        scopeChanged(sender)
    }
    @objc private func scopeChanged(_ sender: Any?) {
        guard !isSearching, window?.attachedSheet == nil else { return }
        retireResults()
        status.stringValue = Strings.text("tokens.scope", "Folders changed. Choose Search to update results.")
        updateFolderLabel()
        savePreferencesOrReport()
    }
    // A second modeless window can change workspace folders while results or a patch are visible.
    @discardableResult func workspaceRootsChanged() -> Bool {
        guard selectedScope == .workspaceFolders else { return true }
        updateFolderLabel()
        guard let searchedWorkspace, searchedWorkspace != workspaceRoots().map({ Data($0.path.utf8) }) else {
            return true
        }
        cancelSearch(nil)
        if let panel = patchSavePanel { window?.endSheet(panel, returnCode: .cancel) }
        if !replacing && isSearching { finish() }
        retireResults()
        status.stringValue = Strings.text("tokens.scope", "Folders changed. Choose Search to update results.")
        return false
    }

    private func updateFolderLabel() {
        folderLabel.stringValue =
            selectedScope == .workspaceFolders
            ? Strings.count(workspaceRoots().count, .folder) : folder?.path ?? "Choose a folder to search"
    }
    /// Native setting capture is inert and commits the shared field editor first.
    func saveSettings() throws {
        window?.makeFirstResponder(nil)
        try preferences.save(currentSettings())
    }
    private func currentSettings() -> FolderSearchSettings {
        var value = FolderSearchSettings()
        value.folder = folder
        value.workspaceScope = selectedScope == .workspaceFolders
        value.recursive = recursiveButton.state == .on
        value.includeHidden = hiddenButton.state == .on
        value.extensions = extensionField.stringValue
        value.filters = filterField.stringValue
        value.fileFilters = fileFilters
        value.options.query = queryField.stringValue
        value.options.replacement = replacementField.stringValue
        value.options.mode =
            ControlPresentation.selectedID(mode).flatMap(Int.init).flatMap(SearchOptions.Mode.init(rawValue:))
            ?? .normal
        value.options.matchCase = caseButton.state == .on
        value.options.wholeWord = wordButton.state == .on
        value.options.dotMatchesNewline = dotButton.state == .on
        return value
    }
    private func applySavedPreferences(_ settings: FolderSearchSettings) {
        folder = settings.folder
        scope.selectItem(at: scope.indexOfItem(withRepresentedObject: settings.workspaceScope ? "1" : "0"))
        recursiveButton.state = settings.recursive ? .on : .off
        hiddenButton.state = settings.includeHidden ? .on : .off
        extensionField.stringValue = settings.extensions
        filterField.stringValue = settings.filters
        fileFilters = settings.fileFilters
        queryField.stringValue = settings.options.query
        replacementField.stringValue = settings.options.replacement
        mode.selectItem(at: mode.indexOfItem(withRepresentedObject: String(settings.options.mode.rawValue)))
        caseButton.state = settings.options.matchCase ? .on : .off
        wordButton.state = settings.options.wholeWord ? .on : .off
        dotButton.state = settings.options.dotMatchesNewline ? .on : .off
        updateFolderLabel()
    }
    private func showPreferenceFailure(_ error: Error) {
        preferenceNotice.stringValue =
            "Saved search settings are unavailable. Searches still work; reset the settings to keep new choices."
        preferenceNotice.toolTip = error.localizedDescription
        preferenceNotice.isHidden = false
        resetPreferencesButton.isHidden = false
    }
    private func savePreferencesOrReport() {
        shortcutSettings = nil
        do {
            try saveSettings()
            preferenceNotice.isHidden = true
        } catch { showPreferenceFailure(error) }
    }
    @objc func resetSavedPreferences(_ sender: Any?) {
        guard !isSearching, window?.attachedSheet == nil, StoreRecovery.confirmPreferenceReset(preferences.state),
            !isSearching, window?.attachedSheet == nil
        else { return }
        do {
            try preferences.reset()
            applySavedPreferences(preferences.value)
            retireResults()
            preferenceNotice.isHidden = true
            status.stringValue = "Saved folder search settings were reset. Documents were not changed."
        } catch { showPreferenceFailure(error) }
    }
    @objc private func startSearch(_ sender: Any?) { beginSearch(savePreferences: true) }

    private func beginSearch(savePreferences: Bool) {
        // Before anything else, so that a refused Return has no side effect at all.
        guard window?.attachedSheet == nil else { return }
        guard !replacing else {
            status.stringValue = "Replacement in progress. Cancel it or wait for the report before searching."
            return
        }
        window?.makeFirstResponder(nil)
        workspaceRootsChanged()
        let roots = selectedScope == .workspaceFolders ? workspaceRoots() : (folder.map { [$0] } ?? [])
        guard let folder = roots.first else {
            status.stringValue =
                selectedScope == .workspaceFolders
                ? "Add a folder in Workspace before searching Workspace Folders." : "Choose a folder first."
            lastOutcome = .needsInput
            return
        }
        let query = queryField.stringValue
        guard !query.isEmpty else {
            status.stringValue = "Enter a search expression."
            lastOutcome = .needsInput
            return
        }
        var configured = currentSettings().request(in: folder, displayTabWidth: displayTabWidth())
        configured.requireResident = requireResident
        if fileFilters.open != nil {
            configured.openPaths = openFilePaths()
            configured.openIdentities = Set(
                NSDocumentController.shared.documents.compactMap {
                    ($0 as? TextDocument)?.diskReadIdentity.map(OpenFileIdentity.init)
                })
        }
        if fileFilters.language != nil { configured.languages = filterCatalog() }
        let request = configured
        do {
            _ = try FolderSearchFilters(request.filenameFilters)
        } catch {
            status.stringValue = error.localizedDescription
            lastOutcome = .failed(error.localizedDescription)
            return
        }
        if savePreferences { savePreferencesOrReport() }
        cancelSearch(nil)
        let token = UUID()
        generation = token
        searchedOptions = SearchOptions()
        searchedOptions.query = query
        searchedOptions.matchCase = request.matchCase
        searchedOptions.mode = request.mode
        searchedOptions.wholeWord = request.wholeWord
        searchedOptions.dotMatchesNewline = request.dotMatchesNewline
        let flag = FolderSearchCancellation(), gate = FolderProgressGate()
        cancellation = flag
        matches = []
        activePatch = nil
        replaceButton.isEnabled = false
        searchedFolder = folder
        searchedWorkspace = selectedScope == .workspaceFolders ? roots.map { Data($0.path.utf8) } : nil
        updateFilterButton()
        offerRetry(for: nil)
        partialSearch = false
        table.reloadData()
        details.string =
            String(
                format: Strings.text(
                    "folder.limits",
                    "Limits: %@ files; %@ entries; %@ per file; %@ total; %@ results. Symbolic links are excluded. Filename filters: %@."
                ), Strings.number(request.maximumFiles), Strings.number(request.maximumEntries),
                Strings.bytes(request.maximumFileBytes), Strings.bytes(request.maximumTotalBytes),
                Strings.number(request.maximumResults), request.filenameFilters)
        if !fileFilters.isEmpty, let description = filterButton.toolTip {
            details.string += "\n" + filterButton.title + " " + description
        }
        searchButton.isEnabled = false
        cancelButton.isEnabled = true
        status.stringValue = "Searching…"
        isSearching = true
        lastOutcome = nil
        // The amount of work is not known before the folders are read, so the status row's
        // indicator is indeterminate (DS-51). Its Cancel is this window's Stop.
        if let id = statusOperation { StatusOperationCenter.shared.end(id) }
        statusOperation = StatusOperationCenter.shared.begin(
            "Searching the folder", cancelLabel: "Stop the folder search"
        ) { [weak self] in self?.cancelSearch(nil) }
        work = Task { @MainActor [weak self] in
            do {
                let report = try await FolderSearch.searchAcross(
                    request, directories: roots, cancellation: flag,
                    progress: { [weak self] progress in
                        guard gate.admit() else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == token, self.cancellation != nil else { return }
                            self.status.stringValue =
                                Strings.folderProgress(
                                    files: progress.filesSearched, matches: progress.matches,
                                    bytesRead: progress.bytesRead)
                        }
                    })
                guard let self, self.generation == token else { return }
                guard self.workspaceRootsChanged() else { return }
                self.matches = report.matches
                self.table.reloadData()
                self.replaceButton.isEnabled =
                    !report.wasCancelled && report.reachedLimit == nil && !report.matches.isEmpty
                let problems = report.notSearched, excluded = report.excludedTotal
                self.partialSearch = !report.isComplete
                let online = problems.first { $0.reason == .onlineOnly }
                self.offerRetry(for: online?.url)
                let state: String
                if report.wasCancelled {
                    state = Strings.text("folder.cancelled", "Cancelled; partial results")
                } else if let limit = report.reachedLimit, limit == .elapsed || limit == .consecutiveTimeouts {
                    state = "Stopped early: " + limit.displayName + "; partial results"
                } else if let limit = report.reachedLimit {
                    state = String(
                        format: Strings.text("folder.limited", "Limit reached: %@; partial results"), limit.displayName)
                } else {
                    state = problems.isEmpty ? Strings.text("folder.complete", "Complete") : "Partial results"
                }
                self.status.stringValue = Strings.folderSummary(
                    matches: report.matches.count, files: report.filesSearched,
                    problems: problems.count, excluded: excluded, state: state)
                self.lastOutcome = .searched(
                    matches: report.matches.count, filesSearched: report.filesSearched,
                    skipped: problems.count + excluded, cancelled: report.wasCancelled,
                    limitReached: report.reachedLimit != nil)
                if report.reachedLimit == .inspectionBytes || report.reachedLimit == .totalBytes {
                    let limit =
                        report.reachedLimit == .inspectionBytes
                        ? request.maximumInspectionBytes : request.maximumTotalBytes
                    self.status.stringValue +=
                        " The \(SizePolicy.describe(limit)) budget was reached. Select fewer folders or narrow the filename filters."
                }
                let summary = Self.skipDetails(report)
                if online != nil {
                    self.details.string = summary + "\n" + self.details.string
                    self.details.scrollRangeToVisible(NSRange(location: 0, length: 0))
                } else {
                    self.details.string += "\n" + summary
                }
                self.finish()
            } catch {
                guard let self, self.generation == token else { return }
                self.status.stringValue = error.localizedDescription
                self.lastOutcome = .failed(error.localizedDescription)
                self.finish()
            }
        }
    }
    /// What Replace Matched Files is about to do, in the person's own terms: the text, the
    /// replacement, how much changes, and what protects them.
    static func replacementExplanation(query: String, replacement: String, matches: Int, files: Int, folders: Int)
        -> String
    {
        func plural(_ count: Int, _ noun: String) -> String {
            "\(count) \(noun)\(count == 1 ? "" : noun.hasSuffix("ch") ? "es" : "s")"
        }
        func quoted(_ text: String) -> String {
            let line = text.replacingOccurrences(of: "\n", with: "⏎")
            return "“\(line.count > 80 ? String(line.prefix(80)) + "…" : line)”"
        }
        let change =
            replacement.isEmpty
            ? "Delete every match of \(quoted(query))" : "Replace \(quoted(query)) with \(quoted(replacement))"
        return
            "\(change): \(plural(matches, "match")) in \(plural(files, "file"))\(folders > 1 ? " across \(plural(folders, "folder"))" : "").\n\nThe files on disk are changed. Undo in the editor does not reverse this; the original bytes and file metadata are kept together in a private recovery batch in TextTank Application Support.\n\nFiles that are open in TextTank, changed since the search, read-only or reached through a symbolic link are skipped. Files are changed one at a time, so if replacing stops part-way, the files already done stay changed. A report lists every file afterwards."
    }
    // A new saved tab can invalidate the replacement worker's exclusion snapshot.
    @objc private func documentOpened(_ note: Notification) {
        guard replacing, let document = note.object as? TextDocument, document.isOpen, document.diskURL != nil else {
            return
        }
        cancellation?.cancel()
        status.stringValue = Strings.text("tokens.stopping", "A file opened. Stopping replacement…")
    }

    @objc private func replaceMatchedFiles(_ sender: Any?) {
        guard workspaceRootsChanged(), cancellation == nil, let fallbackDirectory = searchedFolder, !matches.isEmpty
        else { return }
        let reviewed = generation, replacement = replacementField.stringValue
        let grouped = Dictionary(grouping: matches, by: { $0.sourceRoot ?? fallbackDirectory })
        guard
            confirmReplacement(
                Self.replacementExplanation(
                    query: searchedOptions.query, replacement: replacementField.stringValue, matches: matches.count,
                    files: Set(matches.map(\.url)).count, folders: grouped.count)
                    + (partialSearch ? "\n\nSearch results are partial. Only the listed matches will change." : ""))
        else { return }
        // The confirmation is modal; nothing may have started meanwhile.
        guard workspaceRootsChanged(), cancellation == nil, !matches.isEmpty, generation == reviewed,
            window?.attachedSheet == nil,
            replacement.utf8.elementsEqual(replacementField.stringValue.utf8)
        else { return }
        window?.makeFirstResponder(nil)
        var capturedOptions = searchedOptions
        capturedOptions.replacement = replacementField.stringValue
        let options = capturedOptions
        let excluded = Set(self.protectedURLs), snapshot = matches,
            flag = FolderSearchCancellation(), token = UUID(), beforeCommit = replacementBeforeCommit
        generation = token
        cancellation = flag
        activePatch = nil
        replacing = true
        searchButton.isEnabled = false
        replaceButton.isEnabled = false
        cancelButton.isEnabled = true
        status.stringValue = "Replacing matched files…"
        isSearching = true
        lastOutcome = nil
        work = Task { @MainActor [weak self] in
            let outcomes = await Task.detached(priority: .userInitiated) {
                FolderReplacement.replaceSelected(
                    fallbackDirectory: fallbackDirectory, matches: snapshot, options: options, excluding: excluded,
                    cancellation: flag, beforeCommit: beforeCommit)
            }.value
            guard let self else { return }
            self.retainReplacementOutcomes(outcomes)
            // The results are spent either way. A window closed meanwhile changed the generation
            // and left this replacement in charge of ending the busy state.
            self.matches = []
            self.table.reloadData()
            if self.generation == token { self.showReplacementReport(nil) }
            self.finish()
        }
    }
    @objc func previewFolderPatch(_ sender: Any?) {
        guard workspaceRootsChanged(), cancellation == nil, replaceButton.isEnabled, let directory = searchedFolder
        else { return }
        window?.makeFirstResponder(nil)
        let rows = matches, excluded = Set(self.protectedURLs)
        var options = searchedOptions
        options.replacement = replacementField.stringValue
        let token = UUID(), flag = FolderSearchCancellation()
        generation = token
        cancellation = flag
        activePatch = nil
        isSearching = true
        replaceButton.isEnabled = false
        searchButton.isEnabled = false
        cancelButton.isEnabled = true
        status.stringValue = "Preparing a replacement patch…"
        work = Task { @MainActor [weak self] in
            do {
                let patch = try await FolderReplacement.preview(
                    fallbackDirectory: directory, matches: rows, options: options, excluding: excluded,
                    cancellation: flag)
                guard let self, self.generation == token, !flag.isCancelled else { throw CancellationError() }
                self.activePatch = patch
                let count = patch.bytes.count
                let excerpt = String(
                    decoding: patch.bytes.prefix(SizePolicy.standard.folderPatchExcerpt), as: UTF8.self)
                let mapping =
                    patch.roots.count > 1
                    ? patch.roots.enumerated().map { "folder-\($0.offset + 1) = \($0.element.path)" }.joined(
                        separator: "\n") + "\n\n"
                    : ""
                self.details.string =
                    (self.partialSearch ? "Partial search results. This patch covers only the listed matches.\n\n" : "")
                    + mapping + excerpt
                    + (count > SizePolicy.standard.folderPatchExcerpt
                        ? "\n… Preview limited to \(SizePolicy.describe(SizePolicy.standard.folderPatchExcerpt)). Export writes the complete patch."
                        : "")
                self.status.stringValue =
                    (self.partialSearch ? "Partial results. " : "")
                    + "Preview: \(patch.changedFiles) changed files; \(patch.skippedOpenFiles) open files skipped. Source files untouched."
                    + (patch.textConversions > 0
                        ? " \(patch.textConversions) source files are represented as UTF-8 text." : "")
            } catch {
                guard let self, self.generation == token else { return }
                self.details.string = ""
                self.status.stringValue =
                    flag.isCancelled
                    ? "Patch preview cancelled." : "Could not prepare the complete patch. " + error.localizedDescription
            }
            guard let self, self.generation == token else { return }
            self.replaceButton.isEnabled = true
            self.finish()
        }
    }

    @objc func exportFolderPatch(_ sender: Any?) {
        guard workspaceRootsChanged(), cancellation == nil, let patch = activePatch, let window else { return }
        let token = UUID(), flag = FolderSearchCancellation()
        generation = token
        cancellation = flag
        isSearching = true
        let previouslyEnabled = replaceButton.isEnabled
        replaceButton.isEnabled = false
        searchButton.isEnabled = false
        work = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == token {
                    self.replaceButton.isEnabled = previouslyEnabled
                    self.finish()
                }
            }
            let destination: URL?
            if let choose = self.choosePatchFile {
                destination = await choose(window)
            } else {
                let panel = NSSavePanel()
                panel.title = "Export Folder Replacement Patch"
                panel.nameFieldStringValue = "folder-replacement.patch"
                self.patchSavePanel = panel
                destination = await withCheckedContinuation { next in
                    panel.beginSheetModal(for: window) { result in
                        MainActor.assumeIsolated { next.resume(returning: result == .OK ? panel.url : nil) }
                    }
                }
                self.patchSavePanel = nil
            }
            guard self.generation == token, !flag.isCancelled else { return }
            guard let destination else {
                self.status.stringValue = "Patch export cancelled."
                return
            }
            do {
                @MainActor func validate() async throws {
                    guard self.generation == token, !flag.isCancelled, self.workspaceRootsChanged() else {
                        throw CancellationError()
                    }
                    let urls = self.protectedURLs
                    try await Task.detached(priority: .userInitiated) {
                        try patch.checkDestination(destination, openFiles: urls, cancellation: flag)
                    }.value
                    guard self.generation == token, !flag.isCancelled, self.workspaceRootsChanged() else {
                        throw CancellationError()
                    }
                    let current = self.protectedURLs
                    guard urls.map({ Data($0.path.utf8) }) == current.map({ Data($0.path.utf8) }) else {
                        throw FolderSearchError.invalidRequest(
                            Strings.text("tokens.openChanged", "Open files changed. Review the patch again."))
                    }
                }
                try await validate()
                let target = try PreparedFileIdentity.capture(destination)
                let staged = try await Task.detached(priority: .userInitiated) {
                    try PrivateFileStore.prepareOutput(
                        patch.bytes, to: destination, expectedTarget: target,
                        isCancelled: { flag.isCancelled })
                }.value
                defer { staged.cancel() }
                try await validate()
                try staged.commit()
                self.status.stringValue =
                    (self.partialSearch ? "Partial results. " : "")
                    + "Exported the previewed replacement patch to " + destination.lastPathComponent + "."
            } catch {
                guard self.generation == token else { return }
                self.status.stringValue = "Could not export the replacement patch. " + error.localizedDescription
            }
        }
    }

    @objc func showRecoveryBatches(_ sender: Any?) {
        let panel = recoveryHistory ?? FolderReplacementHistoryPanel()
        recoveryHistory = panel
        panel.show()
    }
    @objc func undoLastFolderReplace(_ sender: Any?) {
        guard cancellation == nil, let window, window.attachedSheet == nil else { return }
        let flag = FolderSearchCancellation(), token = UUID()
        generation = token
        cancellation = flag
        activePatch = nil
        replacing = true
        isSearching = true
        searchButton.isEnabled = false
        let couldReplace = replaceButton.isEnabled
        replaceButton.isEnabled = false
        cancelButton.isEnabled = true
        lastOutcome = nil
        status.stringValue = "Reading the last folder replacement…"
        work = Task { @MainActor [weak self] in
            guard let self else { return }
            var began = false
            defer {
                if began {
                    self.matches = []
                    self.table.reloadData()
                } else {
                    self.replaceButton.isEnabled = couldReplace && self.generation == token && !self.matches.isEmpty
                }
                self.finish()
            }
            do {
                let preview = try await Task.detached(priority: .userInitiated) {
                    () throws -> (URL, FolderReplacementBatch.Snapshot)? in
                    guard let manifest = try FolderReplacementBatch.latestManifest() else { return nil }
                    return (manifest, try FolderReplacementBatch.read(manifest))
                }.value
                guard self.generation == token, !flag.isCancelled else { return }
                let pending = preview?.1.entries.filter { $0.1 != .restored } ?? []
                guard let (manifest, reviewed) = preview, !pending.isEmpty else {
                    self.status.stringValue = "There are no files to restore in the last folder replacement."
                    self.lastOutcome = .noReplacementReport
                    return
                }
                let alert = TTAlert()
                alert.messageText = "Undo Last Folder Replace?"
                let total = Strings.count(pending.count, .file)
                let roots = Set(pending.map { $0.0.root }).sorted()
                let locations = roots.prefix(3).joined(separator: "\n") + (roots.count > 3 ? "\n…" : "")
                alert.informativeText =
                    "Check \(total) from \(reviewed.created.formatted()).\n\n\(locations)\n\nTextTank restores original bytes and file metadata only where the saved replacement still matches. Open or externally changed files are kept and listed in the report."
                let restore = alert.addButton(withTitle: "Restore Original Files")
                restore.identifier = .init("folder.undo.confirm")
                restore.hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel", role: .cancel)
                let decision = await withCheckedContinuation { continuation in
                    alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
                }
                guard self.generation == token else { return }
                guard decision == .alertFirstButtonReturn, !flag.isCancelled else {
                    self.status.stringValue = "Folder replacement Undo cancelled."
                    return
                }
                began = true
                self.status.stringValue = "Restoring original files…"
                let openFiles = Set(self.protectedURLs)
                let restored = try await Task.detached(priority: .userInitiated) {
                    try FolderReplacement.undo(
                        manifest: manifest, reviewed: reviewed, excluding: openFiles, cancellation: flag)
                }.value
                guard self.generation == token else { return }
                let count = restored.filter { $0.status == .restored }.count
                self.status.stringValue = "\(count) restored · \(restored.count - count) kept or skipped."
                self.details.string = restored.map { "\($0.url.path): \($0.message)" }.joined(separator: "\n")
                self.lastOutcome = .restored(restored: count, other: restored.count - count)
            } catch {
                guard self.generation == token else { return }
                self.status.stringValue = error.localizedDescription
                self.lastOutcome = .failed(error.localizedDescription)
            }
        }
    }

    func retainReplacementOutcomes(_ outcomes: [FolderReplacementOutcome]) { lastReplacementOutcomes = outcomes }
    @objc func showReplacementReport(_ sender: Any?) {
        guard !lastReplacementOutcomes.isEmpty else {
            status.stringValue = "No completed replacement report in this session."
            lastOutcome = .noReplacementReport
            return
        }
        status.stringValue =
            String(
                format: lastReplacementOutcomes.filter { $0.status == .replaced }.count == 1
                    ? Strings.text(
                        "folder.replaced.one",
                        "%@ file replaced · %@ unchanged/skipped/failed. Recovery copies retained.")
                    : Strings.text(
                        "folder.replaced.other",
                        "%@ files replaced · %@ unchanged/skipped/failed. Recovery copies retained."),
                Strings.number(lastReplacementOutcomes.filter { $0.status == .replaced }.count),
                Strings.number(lastReplacementOutcomes.filter { $0.status != .replaced }.count))
        if let stopped = lastReplacementOutcomes.first(where: { $0.status == .stopped }) {
            status.stringValue += " Stopped early. " + stopped.message
        }
        lastOutcome = .replaced(
            replaced: lastReplacementOutcomes.filter { $0.status == .replaced }.count,
            notReplaced: lastReplacementOutcomes.filter { $0.status != .replaced }.count)
        details.string = lastReplacementOutcomes.map {
            "\($0.url.path): \($0.status.displayName) — \($0.message)"
                + ($0.backup.map { "\nRecovery copy: \($0.path)" } ?? "")
                + ($0.recoveryReport.map { "\nPrivate batch manifest: \($0.path)" } ?? "")
        }.joined(separator: "\n")
    }
    private func finish() {
        // The outcome is announced by this window's status label.
        if let id = statusOperation {
            statusOperation = nil
            StatusOperationCenter.shared.end(id)
        }
        searchButton.isEnabled = true
        cancelButton.isEnabled = false
        work = nil
        cancellation = nil
        replacing = false
        isSearching = false
    }
    /// The text added to the details view after a search: the entries that could not be
    /// searched, capped, then one line of counts for what the filters left out on purpose.
    static func skipDetails(_ report: FolderSearchReport) -> String {
        var lines: [String] = []
        let problems = report.notSearched
        let onlineCount = problems.lazy.filter { $0.reason == .onlineOnly }.count
        if onlineCount > 0 {
            lines.append(onlineCount == 1 ? "Skipped 1 online-only item." : "Skipped \(onlineCount) online-only items.")
            lines.append(
                "Show in Finder reveals the first item. Download the items you want in Finder, then choose Retry Search."
            )
        }
        if !problems.isEmpty {
            lines.append("Not searched (\(problems.count)):")
            lines += problems.prefix(maximumListedProblems).map { "\($0.url.path): \($0.reason.explanation)" }
            if problems.count > maximumListedProblems {
                lines.append("… and \(problems.count - maximumListedProblems) more not listed.")
            }
        }
        let counts = FolderSearchSkipReason.policyExclusions.compactMap { reason in
            report.excludedCounts[reason].map { "\($0) \(reason.explanation)" }
        }
        if !counts.isEmpty {
            lines.append(
                "Excluded by filters or settings (\(report.excludedTotal)): " + counts.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }
    @objc private func cancelSearch(_ sender: Any?) {
        cancellation?.cancel()
        work?.cancel()
    }
    func windowWillClose(_ notification: Notification) {
        activePatch = nil
        if let panel = patchSavePanel { window?.endSheet(panel, returnCode: .cancel) }
        if let shortcutSettings {
            let live = currentSettings()
            if live != shortcutSettings || (try? live.encoded()) != (try? shortcutSettings.encoded()) {
                savePreferencesOrReport()
            }
        } else {
            savePreferencesOrReport()
        }
        cancelSearch(nil)
        generation = UUID()
        // A cancelled replacement may still be committing its current file off the main thread.
        // It stays busy, refusing a search or an opened result, until that task returns.
        if !replacing { finish() }
    }
    func tableView(
        _ tableView: NSTableView, toolTipFor cell: NSCell, rect: NSRectPointer,
        tableColumn: NSTableColumn?, row: Int, mouseLocation: NSPoint
    ) -> String {
        guard tableColumn?.identifier.rawValue == "file", matches.indices.contains(row) else { return "" }
        return matches[row].url.path
    }
    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard matches.indices.contains(row) else { return nil }
        let match = matches[row]
        switch tableColumn?.identifier.rawValue {
        case "file": return match.url.path
        case "line": return "\(match.line):\(match.displayColumn)"
        default:
            return match.preview.replacingOccurrences(of: "\n", with: " ↵ ").replacingOccurrences(of: "\r", with: " ↵ ")
        }
    }
    /// The one validation behind opening a result: selects the match in `editor` only if the
    /// editor still holds `snapshot` at `revision`, the search of that snapshot (`hits`) still
    /// reports the match at the recorded UTF-16 range, and that range is the recorded UTF-8 range.
    /// Dirty documents are judged by their live text. False leaves the selection alone.
    @discardableResult static func selectResult(
        _ match: FolderSearchMatch, in editor: TTEditor, snapshot: String, revision: UInt, hits: [SearchHit]?
    ) -> Bool {
        let recorded = NSRange(location: match.utf16Range.location, length: match.utf16Range.length)
        guard editor.revision == revision, editor.text == snapshot,
            hits?.contains(where: { $0.range == recorded }) == true,
            let bytes = SearchCore.byteRange(recorded, in: snapshot),
            bytes == NSRange(location: match.utf8Range.location, length: match.utf8Range.length)
        else { return false }
        return editor.setSelectionAnchor(bytes.location, caret: NSMaxRange(bytes))
    }
    /// A double-click. `clickedRow` is -1 for a column header and the empty area below the
    /// rows, which therefore open nothing even while a row is selected.
    @objc func openResult(_ sender: Any?) { activateResult(row: table.clickedRow) }
    /// What a double-click or Return on a listed result does.
    func openResult(at row: Int) { activateResult(row: row) }
    /// Opens the result in `row` and selects its match. Refused while a search or a replacement
    /// is running: a file opened mid-run would be rewritten on disk underneath its new document.
    func activateResult(row: Int) {
        guard cancellation == nil else {
            status.stringValue =
                replacing
                ? "Replacement in progress; open results after it finishes."
                : "Search in progress; open results after it finishes."
            return
        }
        guard workspaceRootsChanged(), matches.indices.contains(row) else { return }
        let match = matches[row], options = searchedOptions, token = generation
        openResultDocument(match.url) { [weak self] document, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                if let error {
                    self.status.stringValue = error.localizedDescription
                    self.lastOutcome = .failed(error.localizedDescription)
                    return
                }
                guard let document = document as? TextDocument else {
                    self.status.stringValue = "This result could not be opened as a text document."
                    self.lastOutcome = .failed("This result could not be opened as a text document.")
                    return
                }
                let editor = document.activeEditor
                let snapshot = editor.text, revision = editor.revision
                let report = try? await Task.detached(priority: .userInitiated) {
                    try SearchCore.search(snapshot, options: options)
                }.value
                guard self.generation == token else { return }
                guard EditorLifetime.isOpen(editor),
                    Self.selectResult(match, in: editor, snapshot: snapshot, revision: revision, hits: report?.hits)
                else {
                    self.status.stringValue =
                        "Result is stale or could not be revalidated. Search again; selection was not changed."
                    self.lastOutcome = .staleResult
                    return
                }
                self.onUnrecordableCommand?("Opening a folder search result is not recorded in macros yet.")
                document.showWindows()
                EditorLifetime.activate(editor)
            }
        }
    }
}

extension FolderSearchController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === savedSearches.menu else { return }
        // The first item is the fixed title of a native pull-down button.
        while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
        if !workspaceSearches.isEmpty {
            let submenu = NSMenu(title: "Load Workspace Search")
            for entry in workspaceSearches {
                submenu.addItem(
                    title: entry.name, action: #selector(loadWorkspaceSearch(_:)), target: self,
                    representedObject: entry)
            }
            menu.addItem(title: submenu.title, action: nil).submenu = submenu
            menu.addItem(.separator())
        }
        do {
            let entries = try namedStore.read().searches.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            menu.addItem(
                title: "Save Current Search…", action: #selector(promptForSearchName(_:)), target: self,
                isEnabled: !isSearching && !queryField.stringValue.isEmpty
                    && (selectedScope == .workspaceFolders || folder != nil))
            guard !entries.isEmpty else { return }
            menu.addItem(.separator())
            let edit = NSMenu(title: Strings.text("tokens.editSaved", "Edit Filters"))
            let remove = NSMenu(title: "Delete Saved Search")
            for entry in entries {
                let item = menu.addItem(
                    title: entry.name, action: #selector(runNamedSearch(_:)), target: self, representedObject: entry.id)
                item.toolTip = entry.settings.options.query
                edit.addItem(
                    title: entry.name + "…", action: #selector(editNamedFilters(_:)), target: self,
                    representedObject: entry.id)
                remove.addItem(
                    title: entry.name, action: #selector(confirmRemoveNamedSearch(_:)), target: self,
                    representedObject: entry.id)
            }
            menu.addItem(.separator())
            menu.addItem(title: edit.title, action: nil).submenu = edit
            menu.addItem(title: remove.title, action: nil).submenu = remove
        } catch {
            let item = menu.addItem(title: "Saved searches could not be read", action: nil, isEnabled: false)
            item.toolTip = error.localizedDescription
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func promptForSearchName(_ sender: Any?) {
        guard !isSearching, let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(nil)
        let settings = currentSettings()
        let name = NSTextField(string: "")
        name.placeholderString = "Search name"
        name.setAccessibilityLabel("Search name")
        name.frame.size = NSSize(width: 300, height: 24)
        let sheet = TTAlert()
        sheet.messageText = "Save Current Search"
        sheet.accessoryView = name
        sheet.window.initialFirstResponder = name
        sheet.addButton(withTitle: "Save")
        sheet.addButton(withTitle: "Cancel", role: .cancel)
        func present() {
            sheet.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                do {
                    try namedStore.add(name: name.stringValue, settings: settings)
                    status.stringValue =
                        "Saved search “\(name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))”."
                } catch {
                    sheet.showValidation(error, field: name)
                    // Start the corrected sheet after the native end-sheet callback completes.
                    DispatchQueue.main.async { present() }
                }
            }
        }
        present()
    }

    private func namedSearch(_ sender: NSMenuItem) throws -> NamedFolderSearch {
        guard let id = sender.representedObject as? UUID,
            let entry = try namedStore.read().searches.first(where: { $0.id == id })
        else { throw FolderSearchError.invalidRequest("This saved search no longer exists.") }
        return entry
    }

    @objc private func loadWorkspaceSearch(_ sender: NSMenuItem) {
        guard !isSearching, window?.attachedSheet == nil, let entry = sender.representedObject as? NamedFolderSearch,
            workspaceSearches.contains(entry), loadDefinition(entry)
        else { return }
        status.stringValue =
            entry.settings.workspaceScope
            ? "Search includes all current workspace folders. Review them before choosing Search."
            : "Review the chosen folder before choosing Search."
        window?.makeFirstResponder(queryField)
    }

    private func loadDefinition(_ entry: NamedFolderSearch) -> Bool {
        guard window?.makeFirstResponder(nil) != false else { return false }
        var settings = entry.settings
        settings.options.replacement = replacementField.stringValue
        if settings.workspaceScope { settings.folder = folder }
        applySavedPreferences(settings)
        retireResults()
        return true
    }

    private func retireResults() {
        generation = UUID()
        lastOutcome = nil
        partialSearch = false
        // Even a scope that is now empty must retire the previous results and replacement actions.
        matches = []
        searchedFolder = nil
        searchedWorkspace = nil
        offerRetry(for: nil)
        activePatch = nil
        replaceButton.isEnabled = false
        previewButton.isEnabled = false
        table.reloadData()
        details.string = ""
    }

    @objc private func editFilters(_ sender: Any?) { showFilters(for: nil) }

    @objc private func editNamedFilters(_ sender: NSMenuItem) {
        do { try showFilters(for: namedSearch(sender)) } catch { status.stringValue = error.localizedDescription }
    }

    private func showFilters(for entry: NamedFolderSearch?) {
        guard !isSearching, let window, window.attachedSheet == nil, window.makeFirstResponder(filterButton) else {
            return
        }
        let original = generation
        FileFilterSheet.show(
            in: window, filters: entry?.settings.fileFilters ?? fileFilters,
            catalog: filterCatalog(), saving: entry?.name
        ) { [weak self] filters in
            guard let self, !self.isSearching, self.generation == original else {
                throw FolderSearchError.invalidRequest(
                    Strings.text("tokens.changed", "The search changed. Reopen Filters."))
            }
            if let entry {
                var settings = entry.settings
                settings.fileFilters = filters
                try self.namedStore.update(entry, settings: settings)
                settings.options.replacement = self.replacementField.stringValue
                if settings.workspaceScope { settings.folder = self.folder }
                self.applySavedPreferences(settings)
            } else {
                self.fileFilters = filters
            }
            self.retireResults()
            self.status.stringValue =
                entry == nil
                ? Strings.text("tokens.applied", "Filters applied. Choose Search to update results.")
                : Strings.text("tokens.saved", "Saved filters. Review the folders and choose Search.")
        }
    }

    /// DS-106–107. Only a current definition in the Saved Searches library can run.
    /// Workspace snapshots remain load-only. Never propagate filesystem errors to Shortcuts.
    private nonisolated static func shortcutDefinition(at url: URL, id: UUID) async throws -> NamedFolderSearch {
        try Task.checkCancellation()
        if let entry = try? NamedFolderSearchStore(url: url).read().searches.first(where: { $0.id == id }) {
            return entry
        }
        throw AutomationError.invalid("Check Saved Searches in TextTank and choose the search again.")
    }

    private func shortcutCriteria() -> Data? {
        var criteria = currentSettings()
        criteria.options.replacement = ""
        return try? criteria.encoded()
    }

    func runShortcutSearch(id: UUID, returnCount: Bool, ready: () -> Bool = { true }) async throws -> Int? {
        let busy = AutomationError.invalid("Finish the current operation in TextTank and run the search again.")
        let stale = AutomationError.invalid("The search changed. Check Find in Folder and run the search again.")
        guard !isSearching, window?.attachedSheet == nil, ready() else { throw busy }
        let previous = generation
        guard let previousCriteria = shortcutCriteria() else {
            throw AutomationError.invalid("Check the current Find in Folder settings, then run the search again.")
        }
        let entry = try await Self.shortcutDefinition(at: namedStore.url, id: id)
        try Task.checkCancellation()
        guard previous == generation, previousCriteria == shortcutCriteria(), !isSearching,
            window?.attachedSheet == nil, ready(),
            loadDefinition(entry)
        else { throw busy }
        showSearch(nil)
        // The existing replacement field belongs to the user, never to this Shortcut.
        shortcutSettings = currentSettings()
        beginSearch(savePreferences: false)
        window?.makeFirstResponder(queryField)
        guard isSearching, let operation = work, let flag = cancellation else {
            throw AutomationError.invalid("Check the search and folders in TextTank, then try again.")
        }
        let token = generation
        let submitted = shortcutCriteria()
        // Return, Stop and window close may all retire this invocation. Never cancel a successor.
        await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            flag.cancel()
            operation.cancel()
        }
        try Task.checkCancellation()
        guard token == generation, !flag.isCancelled else { throw stale }
        let current = try await Self.shortcutDefinition(at: namedStore.url, id: id)
        try Task.checkCancellation()
        guard generation == token, !isSearching, window?.attachedSheet == nil, ready(), workspaceRootsChanged(),
            let submitted,
            submitted == shortcutCriteria(),
            current.name.utf8.elementsEqual(entry.name.utf8),
            try current.settings.encoded() == entry.settings.encoded()
        else { throw stale }
        guard case .searched(let count, _, _, false, false) = lastOutcome, !partialSearch else {
            throw AutomationError.invalid("The search was incomplete. Review Find in Folder in TextTank and try again.")
        }
        try Task.checkCancellation()
        return returnCount ? count : nil
    }

    @objc private func runNamedSearch(_ sender: NSMenuItem) {
        guard !isSearching else { return }
        do {
            let entry = try namedSearch(sender)
            guard loadDefinition(entry) else { return }
            startSearch(sender)
        } catch { status.stringValue = error.localizedDescription }
    }

    @objc private func confirmRemoveNamedSearch(_ sender: NSMenuItem) {
        guard !isSearching, let window, window.attachedSheet == nil else { return }
        do {
            let entry = try namedSearch(sender)
            let sheet = TTAlert()
            sheet.messageText = "Delete “\(entry.name)” from Saved Searches?"
            sheet.addButton(withTitle: "Cancel", role: .cancel)
            sheet.addButton(withTitle: "Delete Search").hasDestructiveAction = true
            sheet.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertSecondButtonReturn else { return }
                do {
                    try namedStore.remove(entry.id)
                    status.stringValue = "Deleted saved search “\(entry.name)”."
                } catch { status.stringValue = error.localizedDescription }
            }
        } catch { status.stringValue = error.localizedDescription }
    }
}
