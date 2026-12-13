import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import os

@MainActor final class WorkspaceBrowserNode {
    let entry: WorkspaceBrowserEntry
    var children: [WorkspaceBrowserNode]?
    init(_ entry: WorkspaceBrowserEntry) { self.entry = entry }
}

/// DS-97, DS-100, DS-107. Use the Quick Open inventory and its limits. An unavailable tag
/// is not evidence of an untagged file. Keep partial results even if a later read fails.
struct WorkspaceTagMatches: Sendable {
    var files: [URL] = []
    var skipped = 0
    var limited = false

    // The whole inventory can span volumes. Isolate its deadline from Quick Look and
    // individual file probes, and retain answers that arrived before a stalled read.
    private static let probes = FileProbePool(width: 1, ceiling: 2, reserve: 0, cooldown: 1)
    static func scan(
        _ roots: [URL], name: String, deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 5,
        cancellation: Progress = Progress(totalUnitCount: 1), pool: FileProbePool = probes,
        read: @escaping @Sendable (URL) throws -> [String] = { try FinderTags.read($0) }
    ) -> Self {
        guard let first = roots.first, !cancellation.isCancelled else { return Self() }
        let answers = OSAllocatedUnfairLock(initialState: Self())
        let completed = pool.value(for: first, within: deadline - ProcessInfo.processInfo.systemUptime) { _ in
            let index = WorkspaceFileIndex.scan(roots, deadline: deadline) { folder in
                guard !cancellation.isCancelled else { throw CancellationError() }
                try FileResidency.withoutDownloads {
                    guard try NavigationFavorite(at: folder).directory,
                        try folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
                    else { throw WorkspaceError.unsafeLocation }
                }
            }
            answers.withLock {
                $0.skipped = index.skipped + index.onlineOnly + index.unreadable
                $0.limited = index.limited
            }
            for file in index.files {
                guard !cancellation.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return false }
                do {
                    let names = try read(file.url)
                    guard !cancellation.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else {
                        return false
                    }
                    if FinderTags.matches(name, in: names) { answers.withLock { $0.files.append(file.url) } }
                } catch { answers.withLock { $0.skipped += 1 } }
            }
            return true
        }
        return answers.withLock {
            if completed != true { $0.limited = true }
            return $0
        }
    }
}

/// The docked sidebar's root: a group named "Workspace Browser" (DS-70).
final class WorkspaceSidebarView: NSView {
    var onEscape: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// Return opens the selected row and Escape gives the keyboard back to the text (DS-73).
/// Arrow keys and type-select are the outline view's own.
final class WorkspaceBrowserOutline: NSOutlineView {
    var onReturn: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onEscape: (() -> Void)?
    var onTab: ((_ backwards: Bool) -> Bool)?
    var menuForRow: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        if clicked >= 0 { selectRowIndexes([clicked], byExtendingSelection: false) }
        return menuForRow?(clicked)
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = menuForRow?(selectedRow) else { return false }
        let rect = selectedRow >= 0 ? rect(ofRow: selectedRow) : visibleRect
        return menu.popUp(positioning: nil, at: NSPoint(x: visibleRect.minX + 8, y: rect.minY), in: self)
    }
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let plain = flags.isEmpty
        if flags == .control && event.keyCode == 36 {
            _ = accessibilityPerformShowMenu()
        } else if event.keyCode == 48 && (plain || flags == .shift), onTab?(flags == .shift) == true {
            return
        } else if plain, event.keyCode == 49, let onQuickLook {
            if !event.isARepeat { onQuickLook() }
        } else if plain, [36, 76].contains(event.keyCode), let onReturn {
            onReturn()
        } else if plain, event.keyCode == 53, let onEscape {
            onEscape()
        } else {
            super.keyDown(with: event)
        }
    }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
final class WorkspaceBrowserController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate,
    NSMenuItemValidation, NSSearchFieldDelegate
{
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !CompareCommandScope.blocksWorkspace else { return false }
        switch item.action {
        case #selector(toggleDocumentOutline(_:)):
            let waiting = outlineEnabled && host().sidebarAwaitsRoom
            item.state = outlineEnabled && isShown ? .on : (waiting ? .mixed : .off)
            item.toolTip = waiting ? Self.awaitingRoomHelp : nil
            return !host().hasAttachedSheet
        case #selector(addNavigationFavorite(_:)):
            return favoriteCandidate(actionRow(item)) != nil || (actionRow(item) as? Section) === favorites
        case #selector(removeNavigationFavorite(_:)):
            return favoriteIndex(item) != nil
        case #selector(moveFavoriteUp(_:)):
            return favoriteIndex(item).map { $0 > 0 } == true
        case #selector(moveFavoriteDown(_:)):
            return favoriteIndex(item).map { $0 + 1 < favoriteRows.count } == true
        default: break
        }
        if item.action == #selector(createBeside(_:)) { return canCreateBeside(item) }
        if item.action == #selector(quickLookSelected(_:)) { return previewSource(item) != nil }
        if item.action == #selector(openSelected(_:)) { return actionRow(item) != nil }
        if item.action == #selector(toggleGitMarks(_:)) {
            guard let root = removableRoot(for: item) else { return false }
            item.state = gitEnabled(for: root.entry.url) ? .on : .off
            return true
        }
        if item.action == #selector(removeFolder(_:)) { return removableRoot(for: item) != nil }
        if item.action == #selector(toggleMonitor(_:)) { item.state = monitor.document == nil ? .off : .on }
        // DS-22: the View menu item is a toggle and carries the sidebar's state.
        if item.action == #selector(show(_:)) {
            // Checked while shown; a mixed mark, explained in the tooltip, while it waits for room.
            let waiting = !isShown && host().sidebarAwaitsRoom
            item.state = isShown ? .on : (waiting ? .mixed : .off)
            item.toolTip = waiting ? Self.awaitingRoomHelp : nil
        }
        return true
    }
    static let awaitingRoomHelp =
        "The Workspace Browser will appear when this window has room for it. Choose this command to cancel."
    let languageTools = WorkspaceLanguageTools()
    let store: WorkspaceBrowserStore
    private let recentMenus = NSHashTable<NSMenu>.weakObjects()

    // DS-92, DS-97, DS-105, DS-107. Suppress suggestions only. Explicit navigation,
    // open documents and restoration use their own identities, never this eligibility test.
    func allowsRecent(_ url: URL) -> Bool { store.allowsRecent(url) }

    func setPrivate(_ enabled: Bool, folder: NavigationFavorite, expected: WorkspaceBrowserState) throws {
        defer {
            if store.state.privateFolders != expected.privateFolders || store.recentPolicyUnavailable {
                invalidateRecentSuggestions()
            }
        }
        try store.setPrivate(enabled, folder: folder, expected: expected)
    }

    func recordRecent(_ url: URL, replacing original: URL? = nil) throws {
        defer {
            if store.recentPolicyUnavailable { invalidateRecentSuggestions() }
        }
        try store.noteRecent(url, replacing: original)
    }

    private func invalidateRecentSuggestions() {
        // Retire both visible recent rows and pending Quick Open probes before an older
        // completion can restore a now-private suggestion. No workspace rescan is needed.
        fileChooser.panel?.form.close()
        for menu in recentMenus.allObjects {
            menu.cancelTracking()
            menu.removeAllItems()
        }
        NotificationCenter.default.post(name: .textTankPrivateFoldersDidChange, object: self)
        if isShown {
            status.stringValue =
                store.recentPolicyUnavailable
                ? Strings.text(
                    "privacy.unavailable", "Recent files are hidden. Check the saved workspace and reopen TextTank.")
                : Strings.text("privacy.updated", "Updated recent files.")
        }
    }

    var rootsChanged: () -> Void = {}
    private var lastRoots: [Data]?
    let monitor = DocumentMonitor()
    var chooseEncoding: @MainActor (URL, Error) -> FileEncoding? = EncodingChoice.present
    var currentDocument: () -> TextDocument? = { EditorServices.current?.activePresentation?.document as? TextDocument }
    /// The workspace window that docks the browser. There is no other presentation (DS-D11).
    var host: () -> WorkspaceWindowController = { WorkspaceWindowController.current }
    private var builtSidebar: WorkspaceSidebarView?
    /// The browser's one view, built the first time it is shown.
    var sidebarView: WorkspaceSidebarView {
        if let builtSidebar { return builtSidebar }
        let view = buildSidebar()
        builtSidebar = view
        return view
    }
    /// True while this browser is docked in the workspace window.
    var isShown: Bool {
        guard let builtSidebar else { return false }
        let host = host()
        return host.isSidebarShown && host.sidebarSplit.sidebar === builtSidebar
    }
    let outline = WorkspaceBrowserOutline()
    private let tagFilter = NSSearchField()
    private static let tagQueue = DispatchQueue(label: "app.texttank.tag-filter", qos: .utility)
    private var tagSearch: Progress?
    private var tagAnnouncement: String?
    private var tagRows: [WorkspaceBrowserNode]?
    private var tagHeading: String?
    private var sidebarStack: NSStackView?
    private var outlineEnabled = false
    private(set) var documentOutline: DocumentOutline?
    private var outlineConstraints: [NSLayoutConstraint] = []
    let fileChooser = WorkspaceQuickOpen()
    let quickLook = WorkspaceQuickLook()
    /// Shift-Command-O: free in the menu bar, in Scintilla's key map and in the reserved set.
    /// It is a default that gives way to a shortcut the person assigned to the same key in
    /// Settings, as Toggle Preview's does (DS-25 is not involved: no system shortcut has this key).
    static let quickOpenShortcut = MenuShortcut("O")
    @objc func quickOpen(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        fileChooser.show(
            roots: store.state.folders, documents: quickOpenDocuments(), recent: recentURLs(),
            visibleRecents: { [weak self] in self?.store.visibleRecents($0) ?? [] },
            recentPolicyCurrent: { [weak self] in self?.store.recentPolicyUnavailable == false },
            allowsPreview: { [weak self] entry in
                guard let self, !CompareCommandScope.blocksWorkspace else { return false }
                if let root = entry.root { return store.contains(root) }
                if entry.kind == .recent { return entry.url.map(allowsRecent) == true }
                return NSDocumentController.shared.documents.contains { item in
                    guard let document = item as? TextDocument, document.isOpen else { return false }
                    return "open:" + document.runtimeID.rawValue.uuidString == entry.id && document.fileURL == entry.url
                }
            },
            select: { [weak self] id in
                guard let self, !CompareCommandScope.blocksWorkspace else { return false }
                return try selectOpenDocument(id)
            },
            open: { [weak self] root, file in
                guard let self, !CompareCommandScope.blocksWorkspace else { return false }
                if let root, !store.contains(root) {
                    throw WorkspaceError.invalid(
                        "This workspace folder was removed. Open Quick Open again to refresh the list.")
                }
                if root == nil && !allowsRecent(file) { return false }
                return try openOfferingEncoding(file) != nil
            },
            addFolder: { [weak self] in self?.addFolder(nil) })
    }
    /// The open documents Quick Open lists, one row a document, in the order they were opened.
    /// The group is named only when there is more than one to tell apart.
    func quickOpenDocuments() -> [QuickOpenList.OpenDocument] {
        NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.filter(\.isOpen).map { document in
            var group: String?
            if let tab = document.presentation, let id = tab.tabID, tab.host.model.groups.count > 1,
                let slot = tab.host.model.groups.first(where: { $0.tabs.contains { $0.id == id } })?.slot
            {
                group = tab.host.groupLabel(slot)
            }
            return .init(
                id: document.runtimeID.rawValue.uuidString, name: document.displayName, url: document.fileURL,
                group: group)
        }
    }
    /// Shows the tab the open document already has, in whichever group holds it. A document
    /// that closed while Quick Open was showing is reported, never reopened.
    func selectOpenDocument(_ id: String) throws -> Bool {
        guard
            let document = NSDocumentController.shared.documents.compactMap({ $0 as? TextDocument })
                .first(where: { $0.isOpen && $0.runtimeID.rawValue.uuidString == id }),
            let tab = document.presentation
        else { throw FormFailure.documentChanged }
        tab.host.show(tab, sender: nil)
        return true
    }
    private final class Section: NSObject {
        let title: String
        var expanded = true
        init(_ title: String) { self.title = title }
    }
    private let openFiles = Section("Open Files")
    private let folders = Section("Folders")
    private let favorites = Section(Strings.text("favorites.section", "Favorites"))
    private final class FavoriteRow: NSObject {
        let value: NavigationFavorite
        init(_ value: NavigationFavorite) { self.value = value }
    }
    private var favoriteRows: [FavoriteRow] = []
    private var favoriteRead: Progress?
    var reviewFavoriteSession: (URL, WorkspaceSession) -> Void = { _, _ in }
    var chooseFavoriteURL: (NSOpenPanel, NSWindow, @escaping (URL?) -> Void) -> Void = { panel, window, done in
        panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.url : nil) }
    }
    /// A tracked menu acts on its original row even if another document opens or closes.
    private final class MenuRow: NSObject {
        weak var item: AnyObject?
        init(_ item: AnyObject?) { self.item = item }
    }
    private let status = AnnouncingLabel(labelWithString: "")
    /// The monitor reports here, so it never replaces a listing, error or refresh message.
    private let monitorStatus = NSTextField(labelWithString: "")
    var statusText: String { status.stringValue }
    var monitorStatusText: String { monitorStatus.stringValue }
    private var nodes: [WorkspaceBrowserNode] = []
    /// A snapshot the outline view indexes, replaced whenever a document opens or closes
    /// while the sidebar is shown and emptied when it is hidden.
    private var documents: [TextDocument] = []
    /// Paths of expanded folders, so a refresh, which rebuilds every node to re-read the
    /// disk, can expand them again.
    private var expanded = Set<String>()
    private var reloading = false
    private var refreshOmissions: (online: Int, incomplete: Bool)?
    private let recordsSystemRecent: Bool
    init(storeURL: URL? = nil, recordsSystemRecent: Bool = true) {
        self.recordsSystemRecent = recordsSystemRecent && AppStorage.permitsLegacyDefaults
        store = WorkspaceBrowserStore(url: storeURL ?? AppStorage.url(.workspace))
        super.init()
        monitor.onStatus = { [weak self] value in self?.monitorStatus.stringValue = value.message }
        NotificationCenter.default.addObserver(
            self, selector: #selector(filterByTag(_:)), name: .finderTagsDidChange, object: nil)
        // Explicit document registration/retirement is independent of the shared host window.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeMain(_:)), name: .textTankDocumentsDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeMain(_:)), name: NSWindow.didBecomeMainNotification, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func windowWillClose(_ notification: Notification) {
        // The window closes before its document leaves the document list.
        DispatchQueue.main.async { [weak self] in self?.reloadDocuments() }
    }
    @objc private func windowDidBecomeMain(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.reloadDocuments() }
    }
    /// Refresh the open files independently of the folder tree and both status labels.
    private func reloadDocuments() {
        guard isShown else { return }
        let current = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        guard current.count != documents.count || !zip(current, documents).allSatisfy({ $0 === $1 }) else { return }
        let selected = outline.item(atRow: outline.selectedRow)
        documents = current
        outline.reloadItem(openFiles, reloadChildren: true)
        if let selected {
            let row = outline.row(forItem: selected)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
            } else {
                outline.deselectAll(nil)
            }
        }
    }
    /// An error that carries its own recovery, such as the explicit UTF-16 LE open, needs
    /// AppKit's presentation: that is what calls the recovery attempter.
    private func present(_ error: Error) {
        if (error as NSError).recoveryAttempter != nil {
            NSApp.presentError(error)
        } else {
            TTAlert.present(error)
        }
    }
    /// The browser's menu commands. The menu bar places each where a person looks for it:
    /// opening files in File, the browser itself in View (DS-23).
    enum MenuCommand {
        case show, documentOutline, quickOpen, quickLook, addFolder, monitor, reloadMonitored
    }
    func menuItem(_ command: MenuCommand) -> NSMenuItem {
        let title: String, action: Selector
        switch command {
        case .documentOutline: (title, action) = (DocumentOutline.title, #selector(toggleDocumentOutline(_:)))
        case .show: (title, action) = ("Workspace Browser", #selector(show(_:)))
        case .quickOpen: (title, action) = ("Quick Open…", #selector(quickOpen(_:)))
        case .quickLook: (title, action) = ("Quick Look Saved File", #selector(quickLookSelected(_:)))
        case .addFolder: (title, action) = ("Add Folder to Workspace…", #selector(addFolder(_:)))
        case .monitor: (title, action) = ("Monitor Current File", #selector(toggleMonitor(_:)))
        case .reloadMonitored: (title, action) = ("Reload Monitored File…", #selector(reloadMonitored(_:)))
        }
        let item =
            command == .quickOpen
            ? DefaultShortcutItem(title, action: action, shortcut: Self.quickOpenShortcut)
            : NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if command == .quickLook {
            item.toolTip = "Preview the file on disk without unsaved edits. Press Space in the list."
        }
        return item
    }
    /// Recently opened files, listed when the submenu opens.
    func recentFilesMenuItem() -> NSMenuItem {
        let recent = NSMenuItem(title: Self.recentFilesTitle, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Recent Files")
        menu.delegate = self
        recent.submenu = menu
        return recent
    }
    static let recentFilesTitle = "Reopen Recent File"
    /// No item in this menu has a key equivalent, so a key press never needs it brought up to date.
    func menuHasKeyEquivalent(
        _ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
        action: UnsafeMutablePointer<Selector?>
    ) -> Bool { false }
    /// This controller is the delegate of its recent-files submenus only.
    func menuNeedsUpdate(_ menu: NSMenu) {
        recentMenus.add(menu)
        menu.removeAllItems()
        for url in recentURLs() {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            menu.addItem(item)
        }
    }
    private func recentURLs() -> [URL] {
        var seen = Set<String>()
        let system = recordsSystemRecent ? NSDocumentController.shared.recentDocumentURLs : []
        let candidates = (store.state.recent + system).filter { seen.insert($0.standardizedFileURL.path).inserted }
        return Array(store.visibleRecents(candidates).prefix(100))
    }
    @objc private func toggleMonitor(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        if monitor.document != nil {
            monitor.stop()
            sender.state = .off
            return
        }
        guard let document = currentDocument() else {
            TTAlert.present(WorkspaceError.invalid("Choose a saved document window before enabling monitoring."))
            return
        }
        do {
            try monitor.start(document)
            sender.state = .on
            reveal()
        } catch { TTAlert.present(error) }
    }
    @objc private func reloadMonitored(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let document = monitor.document else {
            monitorStatus.stringValue = "No document is being monitored."
            return
        }
        guard !document.isDocumentEdited else {
            TTAlert.present(
                WorkspaceError.invalid(
                    "The document has unsaved edits. Use Save As to keep them, or explicitly Revert to Saved; monitoring will not discard them."
                ))
            return
        }
        let revision = document.editor.revision
        let alert = TTAlert()
        alert.messageText = "Reload Monitored File?"
        alert.informativeText =
            "Replace the clean editor contents with the current disk bytes. This clears its Undo history."
        alert.addButton(withTitle: "Reload")
        alert.addButton(withTitle: "Cancel", role: .cancel)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try monitor.reload(expectedRevision: revision) } catch { TTAlert.present(error) }
    }
    /// View › Workspace Browser, a toggle (DS-22). Choosing it shows the sidebar and moves the
    /// keyboard to its list; choosing it again hides the sidebar and gives the keyboard back.
    /// The selector keeps its name so the command's identity in the menu map is unchanged.
    @objc func show(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        if isShown {
            host().setSidebarShown(false, browser: self)
        } else if host().sidebarAwaitsRoom {
            // Asked for earlier and still waiting for room: choosing it again withdraws the request.
            host().withdrawSidebarRequest()
        } else {
            reveal(focus: true)
        }
    }
    /// Shows the sidebar if it is hidden and brings its lists up to date. The keyboard moves
    /// to it only when the person asked for the browser itself.
    @discardableResult func reveal(focus: Bool = false) -> Bool {
        let wasShown = isShown
        guard host().setSidebarShown(true, browser: self, focus: focus) else { return false }
        if wasShown { refresh(nil) }
        if let error = store.loadError {
            status.stringValue =
                "Saved workspace unavailable. Choose Add Folder to review recovery options. "
                + error.localizedDescription
        }
        return true
    }
    func hide() { if isShown { host().setSidebarShown(false, browser: self) } }
    func sidebarDidShow() {
        refresh(nil)
        refreshDocumentOutline()
    }
    /// View → Show → Document Outline (DS-D11, DS-22, DS-73). No extra sidebar or window.
    @objc func toggleDocumentOutline(_ sender: Any?) {
        let workspace = host()
        guard !CompareCommandScope.blocksWorkspace, !workspace.hasAttachedSheet else { return }
        if outlineEnabled && (isShown || workspace.sidebarAwaitsRoom) {
            outlineEnabled = false
            if workspace.sidebarAwaitsRoom { workspace.withdrawSidebarRequest() }
            if let view = documentOutline {
                if workspace.window?.firstResponder === view.list { workspace.returnKeyboardFromSidebar() }
                view.reset()
                NSLayoutConstraint.deactivate(outlineConstraints)
                outlineConstraints.removeAll()
                sidebarStack?.removeArrangedSubview(view.container)
                view.container.removeFromSuperview()
            }
            return
        }
        outlineEnabled = true
        guard workspace.setSidebarShown(true, browser: self, focus: true) else { return }
        refreshDocumentOutline()
        if let list = documentOutline?.list { workspace.window?.makeFirstResponder(list) }
    }
    func refreshDocumentOutline() {
        guard outlineEnabled, isShown, let stack = sidebarStack else { return }
        if outlineConstraints.isEmpty {
            let view = documentOutline ?? DocumentOutline()
            documentOutline = view
            view.list.onEscape = outline.onEscape
            view.list.onTab = { [weak self] backwards in
                guard let self, let window = outline.window else { return false }
                if backwards { return window.makeFirstResponder(outline) }
                return window.makeFirstResponder(host().active?.keyboardFocusView ?? outline)
            }
            stack.addArrangedSubview(view.container)
            outlineConstraints = [
                view.container.widthAnchor.constraint(equalTo: stack.widthAnchor),
                view.container.heightAnchor.constraint(equalTo: stack.heightAnchor, multiplier: 0.48)
            ]
            NSLayoutConstraint.activate(outlineConstraints)
        }
        documentOutline?.refresh(host().active)
    }
    /// Do not keep documents alive behind a hidden sidebar.
    func sidebarDidHide() {
        documentOutline?.reset()
        tagSearch?.cancel()
        tagSearch = nil
        favoriteRead?.cancel()
        quickLook.dismiss()
        documents = []
        outline.reloadItem(openFiles, reloadChildren: true)
    }
    private func buildSidebar() -> WorkspaceSidebarView {
        let sidebar = WorkspaceSidebarView()
        sidebar.identifier = .init("workspace.sidebar")
        sidebar.setAccessibilityElement(true)
        sidebar.setAccessibilityRole(.group)
        sidebar.setAccessibilityLabel("Workspace Browser")
        let escape: () -> Void = { [weak self] in
            self?.favoriteRead?.cancel()
            self?.host().returnKeyboardFromSidebar()
        }
        sidebar.onEscape = escape
        let column = NSTableColumn(identifier: .init("Name"))
        column.title = "Documents and Files"
        column.isEditable = false
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.delegate = self
        outline.dataSource = self
        outline.target = self
        outline.doubleAction = #selector(openSelected(_:))
        outline.onReturn = { [weak self] in self?.openSelected(nil) }
        outline.onQuickLook = { [weak self] in self?.quickLookSelected(nil) }
        outline.onEscape = escape
        outline.allowsTypeSelect = true
        outline.setAccessibilityLabel("Workspace files")
        // The window's own background: no material, no translucency (DS-11).
        outline.backgroundColor = .clear
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        outline.menuForRow = { [weak self] row in self?.contextMenu(forRow: row) }
        outline.setAccessibilityHelp(
            "Press Space for Quick Look at the saved file or Control-Return for workspace actions.")
        status.setAccessibilityIdentifier("workspace.status")
        monitorStatus.setAccessibilityIdentifier("workspace.monitorStatus")
        for label in [status, monitorStatus] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        tagFilter.identifier = .init("workspace.tagFilter")
        tagFilter.placeholderString = Strings.text("tags.filter.placeholder", "Filter files by Finder tag")
        tagFilter.setAccessibilityLabel(Strings.text("tags.filter.label", "Filter workspace files by Finder tag"))
        tagFilter.toolTip = Strings.text(
            "tags.filter.help",
            "Enter a full tag name to filter files in workspace folders. Names starting with a dot, symbolic links, special files and unavailable items are skipped. Download in Finder, then refresh. Clear the field to show folders again."
        )
        tagFilter.setAccessibilityHelp(tagFilter.toolTip)
        tagFilter.delegate = self
        tagFilter.target = self
        tagFilter.action = #selector(filterByTag(_:))
        tagFilter.sendsSearchStringImmediately = true
        let stack = NSStackView(views: [tagFilter, scroll, status, monitorStatus])
        sidebarStack = stack
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(stack)
        // Below required, so a frame that is briefly too small while the window is arranged
        // never breaks the layout; at the sidebar's minimum width everything fits (DS-67).
        let trailing = stack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8)
        trailing.priority = .init(999)
        let bottom = stack.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8)
        bottom.priority = .init(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            trailing,
            stack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 8),
            bottom,
            tagFilter.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            monitorStatus.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor)
        ])
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .vertical)
        outline.onTab = { [weak self] backwards in
            guard let self, let window = outline.window else { return false }
            if backwards { return window.makeFirstResponder(tagFilter) }
            if outlineEnabled, let list = documentOutline?.list { return window.makeFirstResponder(list) }
            if let text = host().active?.keyboardFocusView, text.window === window {
                return window.makeFirstResponder(text)
            }
            return window.makeFirstResponder(outline)
        }
        return sidebar
    }
    /// Patch only cached rows. Keep expanded directory identities and avoid rescanning on main.
    func relocated(_ document: TextDocument, from old: URL, to new: URL) {
        if outline.row(forItem: document) >= 0 { outline.reloadItem(document) }
        let oldParent = old.deletingLastPathComponent().path, newParent = new.deletingLastPathComponent().path
        func update(_ node: WorkspaceBrowserNode) {
            guard var children = node.children else { return }
            let path = node.entry.url.path
            if path == oldParent || path == newParent {
                children.removeAll {
                    !$0.entry.directory && ($0.entry.url.path == old.path || $0.entry.url.path == new.path)
                }
                if path == newParent && !new.lastPathComponent.hasPrefix(".") {
                    let index =
                        children.firstIndex {
                            !$0.entry.directory
                                && $0.entry.url.lastPathComponent.localizedStandardCompare(new.lastPathComponent)
                                    == .orderedDescending
                        } ?? children.count
                    children.insert(WorkspaceBrowserNode(WorkspaceBrowserEntry(url: new, directory: false)), at: index)
                    if children.count > WorkspaceBrowserStore.defaultListingLimit { children.removeLast() }
                }
                node.children = children
                if outline.isItemExpanded(node) { outline.reloadItem(node, reloadChildren: true) }
            }
            for child in children where child.entry.directory && child.children != nil { update(child) }
        }
        nodes.forEach(update)
        refreshTagFilter()
    }

    @objc func refresh(_ sender: Any?) {
        let roots = store.state.folders.map { Data($0.path.utf8) }
        if roots != lastRoots {
            lastRoots = roots
            rootsChanged()
        }
        quickLook.dismiss()
        refreshGitMarks()
        reloading = true
        documents = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        // Fresh nodes every time: a node caches its listing, so this is what re-reads the disk.
        nodes = store.state.folders.map { WorkspaceBrowserNode(WorkspaceBrowserEntry(url: $0, directory: true)) }
        favoriteRows = (store.state.navigationFavorites ?? []).map(FavoriteRow.init)
        refreshOmissions = (0, false)
        outline.reloadData()
        for section in [openFiles, folders, favorites] {
            if section.expanded { outline.expandItem(section) } else { outline.collapseItem(section) }
        }
        if folders.expanded && tagRows == nil { restoreExpansion() }
        let counts =
            String(
                format: Strings.text("workspace.counts", "Open documents: %@. Saved folders: %@. Recent files: %@."),
                Strings.number(documents.count), Strings.number(nodes.count), Strings.number(recentURLs().count))
        let omissions = refreshOmissions
        refreshOmissions = nil
        if let online = omissions?.online, online > 0 {
            status.stringValue = Self.downloadNotice(online) + " " + counts
        } else {
            status.stringValue = (omissions?.incomplete == true ? "Partial listing. " : "") + counts
        }
        reloading = false
        refreshTagFilter()
    }
    /// Expands again the folders that were expanded before the nodes were rebuilt, parents
    /// before children. A folder that is gone, or sits under one that is, is forgotten.
    private func restoreExpansion() {
        var live = Set<String>()
        func visit(_ node: WorkspaceBrowserNode) {
            let path = WorkspaceBrowserState.identity(node.entry.url)
            guard node.entry.directory, expanded.contains(path) else { return }
            live.insert(path)
            outline.expandItem(node)
            children(node).forEach(visit)
        }
        nodes.forEach(visit)
        expanded = live
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !reloading, let item = notification.userInfo?["NSObject"] else { return }
        if let section = item as? Section {
            if section === folders && tagRows != nil { return }
            section.expanded = true
            if section === folders {
                reloading = true
                restoreExpansion()
                reloading = false
            }
            return
        }
        guard let node = item as? WorkspaceBrowserNode else { return }
        expanded.insert(WorkspaceBrowserState.identity(node.entry.url))
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !reloading, let item = notification.userInfo?["NSObject"] else { return }
        if let section = item as? Section {
            if section === folders && tagRows != nil { return }
            section.expanded = false
            return
        }
        guard let node = item as? WorkspaceBrowserNode else { return }
        expanded.remove(WorkspaceBrowserState.identity(node.entry.url))
    }
    @objc func addFolder(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        do {
            let reset = store.loadError != nil
            guard try StoreRecovery.ensureWritable(store.loadState, resetsPrivateFolders: true) else { return }
            if reset { invalidateRecentSuggestions() }
        } catch {
            TTAlert.present(error)
            return
        }
        let panel = NSOpenPanel()
        panel.canDownloadUbiquitousContents = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try addChosenFolder(url) } catch { TTAlert.present(error) }
    }
    /// What every Add Folder route ends with, Quick Open's included: the folder is saved and
    /// the docked sidebar shows it under Folders. The keyboard stays where it was.
    func addChosenFolder(_ url: URL) throws {
        try store.addFolder(url)
        folders.expanded = true
        if isShown { refresh(nil) } else { reveal() }
    }
    @objc func removeFolder(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let node = removableRoot(for: sender) else {
            status.stringValue = "Select a saved root folder to remove it from this workspace. Files on disk are kept."
            return
        }
        do {
            try store.removeFolder(node.entry.url)
            languageTools.remove(node.entry.url)
            refresh(nil)
        } catch { TTAlert.present(error) }
    }
    /// Detached menu items are stale even if the private setting has since been removed.
    @objc func openRecent(_ sender: NSMenuItem) {
        guard let menu = sender.menu, recentMenus.contains(menu), let url = sender.representedObject as? URL else {
            return
        }
        openRecentFile(url)
    }

    func openRecentFile(_ url: URL) {
        guard !CompareCommandScope.blocksWorkspace, allowsRecent(url) else { return }
        do { _ = try openOfferingEncoding(url) } catch { present(error) }
    }
    @objc func openSelected(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace else { return }
        guard let item = actionRow(sender) else { return }
        if let row = item as? FavoriteRow {
            do { try visitFavorite(row.value) } catch { status.stringValue = error.localizedDescription }
        } else if item is Section {
            if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        } else if let document = item as? TextDocument {
            if document.isOpen { document.showWindows() }
        } else if let node = item as? WorkspaceBrowserNode {
            if node.entry.directory {
                outline.expandItem(node)
            } else {
                do { _ = try openOfferingEncoding(node.entry.url) } catch { present(error) }
            }
        }
    }
    private func savedFile(_ item: Any?) -> URL? {
        if let document = item as? TextDocument, document.isOpen { return document.fileURL }
        guard let node = item as? WorkspaceBrowserNode, !node.entry.directory else { return nil }
        return node.entry.url
    }
    /// DS-20, DS-21. Menu validation never probes the disk. Prefer a captured context row,
    /// otherwise accept only a selection in the active navigation surface. In particular,
    /// a stale sidebar selection must not win while the person is typing in the editor.
    private enum PreviewSource { case sidebar(Int), quickOpen }
    private func previewSource(_ sender: Any?) -> PreviewSource? {
        guard !CompareCommandScope.blocksWorkspace else { return nil }
        let captured = (sender as? NSMenuItem)?.representedObject is MenuRow
        if !captured, let panel = fileChooser.panel, panel.form.window.isKeyWindow {
            return fileChooser.canPreviewSelection ? .quickOpen : nil
        }
        guard isShown, let owner = outline.window, owner.attachedSheet == nil,
            captured || (owner.firstResponder === outline && (NSApp.keyWindow == nil || owner.isKeyWindow)),
            let item = actionRow(sender), savedFile(item) != nil
        else { return nil }
        let row = outline.row(forItem: item)
        return row >= 0 ? .sidebar(row) : nil
    }
    @objc func quickLookSelected(_ sender: Any?) {
        guard let source = previewSource(sender) else {
            if sender == nil { status.stringValue = "Select a saved file for Quick Look." }
            return
        }
        guard case .sidebar(let row) = source else {
            fileChooser.previewSelection()
            return
        }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.window?.makeFirstResponder(outline)
        quickLook.show(in: outline) { [weak self] row in
            guard let self, !CompareCommandScope.blocksWorkspace else { return nil }
            return savedFile(outline.item(atRow: row))
        }
    }
    private func actionRow(_ sender: Any?) -> Any? {
        if let menuRow = (sender as? NSMenuItem)?.representedObject as? MenuRow {
            guard let item = menuRow.item, outline.row(forItem: item) >= 0 else { return nil }
            return item
        }
        return outline.item(atRow: outline.selectedRow)
    }
    private func removableRoot(for sender: Any?) -> WorkspaceBrowserNode? {
        guard let node = actionRow(sender) as? WorkspaceBrowserNode,
            nodes.contains(where: { $0 === node }), store.contains(node.entry.url)
        else { return nil }
        return node
    }
    // A named definition never authorizes launching Git. Keep the global opt-ins on disk.
    private var pausedGitRoots = Set<String>()
    var automaticGitState: WorkspaceBrowserState {
        var value = store.state
        value.gitFolders = value.gitFolders?.filter { !pausedGitRoots.contains(WorkspaceBrowserState.identity($0)) }
        if value.gitFolders?.isEmpty == true { value.gitFolders = nil }
        return value
    }
    func pauseAutomaticGitForWorkspace() {
        pausedGitRoots = Set((store.state.gitFolders ?? []).map(WorkspaceBrowserState.identity))
        guard !pausedGitRoots.isEmpty else { return }
        host().refreshTitleContext()
        refreshGitMarks()
    }
    private func gitEnabled(for folder: URL) -> Bool {
        automaticGitState.gitFolders?.contains {
            WorkspaceBrowserState.identity($0) == WorkspaceBrowserState.identity(folder)
        } == true
    }
    @objc func showLanguageServer(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace, let root = removableRoot(for: sender)?.entry.url else { return }
        languageTools.show(folder: root, store: store)
    }
    @objc func toggleGitMarks(_ sender: NSMenuItem) {
        guard !CompareCommandScope.blocksWorkspace, let root = removableRoot(for: sender)?.entry.url else { return }
        do {
            try store.setGitMarks(!gitEnabled(for: root), for: root)
            pausedGitRoots.remove(WorkspaceBrowserState.identity(root))
            host().refreshTitleContext()
            refreshGitMarks()
        } catch { TTAlert.present(error) }
    }
    private func refreshGitMarks() {
        for case let document as TextDocument in NSDocumentController.shared.documents {
            document.gitChanges.invalidate()
            document.refreshGitChanges()
        }
    }
    func contextMenu(forRow row: Int) -> NSMenu {
        let menu = NSMenu(title: "Workspace actions")
        let targetRow = MenuRow(outline.item(atRow: row) as AnyObject?)
        for (title, action) in [
            ("Open", #selector(openSelected(_:))), ("Refresh", #selector(refresh(_:))),
            ("Add Folder…", #selector(addFolder(_:))), ("Remove Folder", #selector(removeFolder(_:)))
        ] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = targetRow
        }
        if let node = targetRow.item as? WorkspaceBrowserNode, let folder = siblingFolder(node, trackingMenu: true),
            !CompareCommandScope.blocksWorkspace
        {
            menu.insertItem(createItem(for: folder), at: 1)
        }
        if savedFile(targetRow.item) != nil, !CompareCommandScope.blocksWorkspace {
            let item = menuItem(.quickLook)
            item.representedObject = targetRow
            menu.insertItem(item, at: 1)
        }
        if let node = outline.item(atRow: row) as? WorkspaceBrowserNode, nodes.contains(where: { $0 === node }) {
            let item = menu.addItem(
                withTitle: "Git Change Marks", action: #selector(toggleGitMarks(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = targetRow
            item.toolTip = "Compare open files in this folder with the last local Git commit."
            item.state = gitEnabled(for: node.entry.url) ? .on : .off
            let tool = menu.addItem(
                withTitle: "Language Server…", action: #selector(showLanguageServer(_:)), keyEquivalent: "")
            tool.target = self
            tool.representedObject = targetRow
            tool.toolTip =
                languageTools.session(for: node.entry.url)?.status
                ?? "Choose and start a local language tool for this folder."
        }
        let captured = targetRow.item
        var actions: [(String, Selector)] = []
        if captured is FavoriteRow {
            actions = [
                (Strings.text("favorites.moveUp", "Move Favorite Up"), #selector(moveFavoriteUp(_:))),
                (Strings.text("favorites.moveDown", "Move Favorite Down"), #selector(moveFavoriteDown(_:))),
                (Strings.text("favorites.remove", "Remove from Favorites"), #selector(removeNavigationFavorite(_:)))
            ]
        } else if (captured as? Section) === favorites {
            actions = [(Strings.text("favorites.choose", "Add Favorite…"), #selector(addNavigationFavorite(_:)))]
        } else if favoriteCandidate(captured) != nil {
            actions = [(Strings.text("favorites.add", "Add to Favorites"), #selector(addNavigationFavorite(_:)))]
        }
        for (title, selector) in actions {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = targetRow
        }
        return menu
    }
    /// Row activation and Reopen Recent: a file that cannot be decoded automatically is answered
    /// with the encoding chooser. Returns nil when the person cancels or the file was a session
    /// snapshot handed to its restore prompt. `open(_:)` itself never asks.
    @discardableResult func openOfferingEncoding(_ url: URL) throws -> TextDocument? {
        // A session snapshot goes to its restore prompt here too, never to an editable JSON tab.
        if url.pathExtension.lowercased() == WorkspaceStore.sessionFileExtension,
            let controller = NSDocumentController.shared as? TextDocumentController
        {
            controller.openSessionFile(url)
            return nil
        }
        do { return try open(url) } catch {
            return try EncodingChoice.retry(url, after: error, choose: chooseEncoding) { try open(url, as: $0) }
        }
    }
    /// Read once through a nonblocking regular-file descriptor, then hand the
    /// captured bytes to NSDocument. This avoids a FIFO race between preflight
    /// and a second pathname open. Existing dirty documents are never reloaded.
    @discardableResult func open(_ url: URL, as encoding: FileEncoding? = nil) throws -> TextDocument {
        if let existing = NSDocumentController.shared.document(for: url) as? TextDocument {
            existing.showWindows()
            return existing
        }
        let read = try WorkspaceStore.captureRegularFile(url)
        let document = try DocumentFactory.openCaptured(read, from: url, as: encoding)
        didOpenFile(url)
        return document
    }

    private func didOpenFile(_ url: URL) {
        reloadDocuments()
        if recordsSystemRecent && allowsRecent(url) { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        do { try recordRecent(url) } catch {
            status.stringValue = "Opened file; recent history could not be saved: \(error.localizedDescription)"
        }
    }
    private static func downloadNotice(_ count: Int) -> String {
        (count == 1 ? "One online-only item skipped." : "\(count) online-only items skipped.")
            + " Download in Finder, then choose Refresh."
    }
    private func children(_ node: WorkspaceBrowserNode) -> [WorkspaceBrowserNode] {
        if let children = node.children { return children }
        do {
            let listing = try WorkspaceBrowserStore.list(node.entry.url)
            node.children = listing.entries.map(WorkspaceBrowserNode.init)
            var messages: [String] = []
            if listing.truncated || listing.skipped > 0 {
                messages.append(
                    Strings.workspaceSkipped(
                        listing.skipped, truncated: listing.truncated,
                        limit: WorkspaceBrowserStore.defaultListingLimit))
            }
            if refreshOmissions != nil {
                refreshOmissions?.online += listing.onlineOnly
                if listing.truncated { refreshOmissions?.incomplete = true }
            } else {
                if listing.onlineOnly > 0 { messages.append(Self.downloadNotice(listing.onlineOnly)) }
                if !messages.isEmpty { status.stringValue = messages.joined(separator: " ") }
            }
        } catch {
            node.children = []
            if refreshOmissions != nil {
                refreshOmissions?.incomplete = true
                if FileResidency.blocked(error) { refreshOmissions?.online += 1 }
            } else {
                status.stringValue = error.localizedDescription
            }
        }
        return node.children ?? []
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item else { return 3 }
        if let section = item as? Section {
            if section === favorites { return favoriteRows.count }
            return section === openFiles ? documents.count : (tagRows ?? nodes).count
        }
        guard let node = item as? WorkspaceBrowserNode, node.entry.directory else { return 0 }
        return children(node).count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item else { return [openFiles, folders, favorites][index] }
        if let section = item as? Section {
            if section === openFiles { return documents[index] }
            if section === favorites { return favoriteRows[index] }
            return (tagRows ?? nodes)[index]
        }
        guard let node = item as? WorkspaceBrowserNode else { preconditionFailure("A document has no children") }
        return children(node)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is Section || (item as? WorkspaceBrowserNode)?.entry.directory == true
    }
    func outlineView(_ outlineView: NSOutlineView, objectValueFor tableColumn: NSTableColumn?, byItem item: Any?)
        -> Any?
    {
        if let section = item as? Section { return section === folders ? tagHeading ?? section.title : section.title }
        if let document = item as? TextDocument {
            return (document.isDocumentEdited ? "● " : "") + document.displayName
        }
        if let favorite = (item as? FavoriteRow)?.value {
            let name = favorite.url.lastPathComponent
            let disambiguate = favoriteRows.contains {
                $0.value != favorite && $0.value.url.lastPathComponent == name
            }
            return WorkspaceReferencePresentation.singleLine(
                disambiguate ? name + " — " + favorite.url.deletingLastPathComponent().path : name)
        }
        if let node = item as? WorkspaceBrowserNode {
            let file = node.entry.url
            guard tagRows != nil else { return file.lastPathComponent }
            return WorkspaceReferencePresentation.singleLine(
                file.lastPathComponent + " — " + file.deletingLastPathComponent().lastPathComponent + " (" + file.path
                    + ")")
        }
        return nil
    }
}

// DS-D11, DS-67, DS-70–74. Only the Folders section changes. Keep Open Files, Favorites,
// the document outline and the expanded folder paths independent of the transient filter.
extension WorkspaceBrowserController {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === tagFilter, !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.moveDown(_:)):
            return outline.window?.makeFirstResponder(outline) == true
        case #selector(NSResponder.insertBacktab(_:)), #selector(NSResponder.cancelOperation(_:)):
            host().returnKeyboardFromSidebar()
            return true
        default: return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if tagRows == nil && !tagFilter.stringValue.isEmpty { refreshTagFilter() }
    }

    @objc private func filterByTag(_ sender: Any?) {
        if sender is NSSearchField { tagAnnouncement = nil }
        refreshTagFilter()
    }

    private func refreshTagFilter() {
        tagSearch?.cancel()
        tagSearch = nil
        guard isShown else { return }
        if (tagFilter.currentEditor() as? NSTextView)?.hasMarkedText() == true {
            if tagRows != nil { showTaggedFiles(nil, heading: nil) }
            return
        }
        let name = tagFilter.stringValue, roots = store.state.folders
        guard !name.isEmpty else {
            if tagRows != nil { showTaggedFiles(nil, heading: nil) }
            return
        }
        guard !roots.isEmpty else {
            showTaggedFiles([], heading: Strings.text("tags.filter.empty", "Add a workspace folder"))
            return
        }
        guard name.utf8.count <= 1024 else {
            showTaggedFiles([], heading: Strings.text("tags.filter.long", "Shorten the tag name"))
            return
        }
        showTaggedFiles([], heading: Strings.text("tags.filter.busy", "Checking tags…"))
        let search = Progress(totalUnitCount: 1)
        tagSearch = search
        let deadline = ProcessInfo.processInfo.systemUptime + 5.25
        Self.tagQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard !search.isCancelled else { return }
            let result = WorkspaceTagMatches.scan(roots, name: name, deadline: deadline, cancellation: search)
            DispatchQueue.main.async { [weak self] in
                guard !search.isCancelled, let self, isShown, tagSearch === search else { return }
                tagSearch = nil
                guard name == tagFilter.stringValue, roots == store.state.folders else {
                    refreshTagFilter()
                    return
                }
                let found = Strings.number(result.files.count)
                let title: String
                if result.limited {
                    title = String(format: Strings.text("tags.filter.limit", "Partial · Limit reached (%@)"), found)
                } else if result.skipped > 0 {
                    title = String(
                        format: Strings.text("tags.filter.partial", "Partial · %@ found · %@ skipped"),
                        found, Strings.number(result.skipped))
                } else {
                    title = String(format: Strings.text("tags.filter.results", "Tagged files (%@)"), found)
                }
                showTaggedFiles(result.files, heading: title)
            }
        }
    }

    private func showTaggedFiles(_ files: [URL]?, heading: String?) {
        let selected = outline.item(atRow: outline.selectedRow)
        if selected is WorkspaceBrowserNode { quickLook.dismiss() }
        tagRows = files?.map { WorkspaceBrowserNode(WorkspaceBrowserEntry(url: $0, directory: false)) }
        tagHeading = heading
        reloading = true
        outline.reloadItem(folders, reloadChildren: true)
        if files != nil || folders.expanded {
            outline.expandItem(folders)
            if files == nil { restoreExpansion() }
        } else {
            outline.collapseItem(folders)
        }
        reloading = false
        if let selected {
            let row = outline.row(forItem: selected)
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
            } else {
                outline.deselectAll(nil)
            }
        }
        if let heading, !heading.hasSuffix("…"), heading != tagAnnouncement {
            tagAnnouncement = heading
            Announce.say(heading, from: outline)
        }
    }
}

extension WorkspaceBrowserController {
    private func favoriteCandidate(_ item: Any?) -> URL? {
        if let document = item as? TextDocument, document.isOpen { return document.diskURL }
        return (item as? WorkspaceBrowserNode)?.entry.url
    }

    private func favoriteIndex(_ sender: Any?) -> Int? {
        guard let row = actionRow(sender) as? FavoriteRow else { return nil }
        return (store.state.navigationFavorites ?? []).firstIndex(of: row.value)
    }

    private func selectFavorite(_ target: NavigationFavorite?) {
        favorites.expanded = true
        favoriteRows = (store.state.navigationFavorites ?? []).map(FavoriteRow.init)
        outline.reloadItem(favorites, reloadChildren: true)
        outline.expandItem(favorites)
        let selected: AnyObject = favoriteRows.first(where: { $0.value == target }) as AnyObject? ?? favorites
        let row = outline.row(forItem: selected)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    func addFavorite(at url: URL, document: TextDocument? = nil) throws {
        let favorite = try Self.captureFavorite(url)
        if let document, !favorite.refersTo(document.diskReadIdentity) { throw NavigationFavorite.stale }
        var state = store.state
        var saved = state.navigationFavorites ?? []
        if let existing = saved.first(where: { $0.path.utf8.elementsEqual(favorite.path.utf8) }) {
            guard existing == favorite else { throw NavigationFavorite.stale }
        } else {
            guard saved.count < NavigationFavorite.limit else {
                throw WorkspaceError.invalid(
                    Strings.text("favorites.limit", "Remove a sidebar favorite before adding another."))
            }
            saved.append(favorite)
            state.navigationFavorites = saved
            try store.save(state)
        }
        selectFavorite(favorite)
        status.stringValue = String(
            format: Strings.text("favorites.kept", "In Favorites: %@"),
            WorkspaceReferencePresentation.singleLine(url.lastPathComponent))
    }

    @objc private func addNavigationFavorite(_ sender: Any?) {
        guard !CompareCommandScope.blocksWorkspace, let source = actionRow(sender) else { return }
        do {
            if let url = favoriteCandidate(source) {
                try addFavorite(at: url, document: source as? TextDocument)
            } else if (source as? Section) === favorites, let window = outline.window {
                let panel = NSOpenPanel()
                panel.title = Strings.text("favorites.chooseTitle", "Add a Sidebar Favorite")
                panel.prompt = Strings.text("favorites.choosePrompt", "Add")
                panel.canCreateDirectories = false
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.canDownloadUbiquitousContents = false
                panel.resolvesAliases = false
                chooseFavoriteURL(panel, window) { [weak self] url in
                    guard let self, let url, isShown, !CompareCommandScope.blocksWorkspace else { return }
                    do { try addFavorite(at: url) } catch { status.stringValue = error.localizedDescription }
                }
            }
        } catch { status.stringValue = error.localizedDescription }
    }

    func visitFavorite(_ favorite: NavigationFavorite) throws {
        guard store.state.navigationFavorites?.contains(favorite) == true else { throw NavigationFavorite.stale }
        try Self.checkFavorite(favorite)
        if favorite.directory {
            guard let window = outline.window else { return }
            let panel = NSOpenPanel()
            panel.title = Strings.text("favorites.openFolder", "Open File in Favorite Folder")
            panel.directoryURL = favorite.url
            panel.canCreateDirectories = false
            panel.canDownloadUbiquitousContents = false
            panel.resolvesAliases = false
            chooseFavoriteURL(panel, window) { [weak self] url in
                guard let self, let url, isShown, !CompareCommandScope.blocksWorkspace else { return }
                do {
                    guard store.state.navigationFavorites?.contains(favorite) == true else {
                        throw NavigationFavorite.stale
                    }
                    try Self.checkFavorite(favorite)
                    let selected = try Self.captureFavorite(url)
                    try startFavoriteRead(selected, row: favorite)
                } catch { status.stringValue = error.localizedDescription }
            }
        } else {
            try startFavoriteRead(favorite, row: favorite)
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { favoriteRead?.cancel() }

    /// Cap the foreground metadata wait, including for a disconnected volume.
    private static func captureFavorite(_ url: URL) throws -> NavigationFavorite {
        let result = FileProbePool.shared.value(for: url, within: 0.08) { file in
            Result { try NavigationFavorite(at: file) }
        }
        guard let result else {
            throw WorkspaceError.invalid(
                Strings.text("favorites.timeout", "The favorite could not be checked in time. Try again."))
        }
        return try result.get()
    }

    private static func checkFavorite(_ favorite: NavigationFavorite) throws {
        do {
            guard try captureFavorite(favorite.url) == favorite else { throw NavigationFavorite.stale }
        } catch let failure as FileOperationFailure
            where failure.errorNumber == ENOENT || failure.errorNumber == ENOTDIR
        {
            throw NavigationFavorite.stale
        }
    }

    private enum WorkspaceFileContent: Sendable {
        case document(TextDocument.PreparedOpen)
        case session(WorkspaceSession, FileSignature)
    }

    private nonisolated static func prepareWorkspaceFile(
        _ url: URL, identity: FileSignature, isSession: Bool,
        progress: Progress, chosenEncoding: FileEncoding?
    ) throws -> WorkspaceFileContent {
        let limit = WorkspaceStore.maximumSessionBytes
        if progress.isCancelled { throw CancellationError() }
        if isSession {
            var bytes = Data()
            _ = try WorkspaceStore.readChunks(
                of: url, maximumBytes: limit, matching: identity,
                isCancelled: { progress.isCancelled }
            ) { bytes.append(contentsOf: $0) }
            if progress.isCancelled { throw CancellationError() }
            return .session(try WorkspaceSession.decode(bytes), identity)
        }
        let prepared = try TextDocument.prepareLargeOpen(
            url, type: TextDocument.plainTextType,
            signature: identity, progress: progress, explicitEncoding: chosenEncoding,
            usesEncodingChooser: true)
        return .document(prepared)
    }

    /// Keep the reviewed signature across both the background read and any explicit encoding retry.
    func openCollectionMember(_ member: CollectionMember, in entry: SmartCollection) async throws {
        let url = member.url
        let isSession = url.pathExtension.lowercased() == WorkspaceStore.sessionFileExtension
        let current = ExactLocation.navigationStillCurrent()
        let stale = WorkspaceError.invalid(
            Strings.text("collection.openStale", "The file changed. Refresh the collection and select it again."))
        func focusExisting() throws -> Bool {
            guard !isSession, let document = NSDocumentController.shared.document(for: url) as? TextDocument else {
                return false
            }
            guard document.isOpen, let identity = document.diskReadIdentity,
                identity.device == member.identity.device, identity.inode == member.identity.inode
            else { throw stale }
            document.showWindows()
            return true
        }
        let progress = Progress(totalUnitCount: 0)
        var encoding: FileEncoding?
        while true {
            try Task.checkCancellation()
            guard current(), store.state.folders.contains(where: { $0.path.utf8.elementsEqual(entry.root.path.utf8) })
            else { throw stale }
            if try focusExisting() { return }
            let chosen = encoding
            let content: WorkspaceFileContent
            do {
                content = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        try FileResidency.withoutDownloads {
                            try entry.verify(member)
                            let actual = try WorkspaceStore.signature(
                                ofRegularFileAt: url,
                                maximumBytes: WorkspaceStore.maximumSessionBytes)
                            guard actual == member.identity else { throw stale }
                            let read = try Self.prepareWorkspaceFile(
                                url, identity: actual, isSession: isSession,
                                progress: progress, chosenEncoding: chosen)
                            try entry.verify(member)
                            return read
                        }
                    }.value
                } onCancel: {
                    progress.cancel()
                }
            } catch {
                guard !Task.isCancelled, !isSession, current(), EncodingChoice.codecError(in: error) != nil else {
                    throw error
                }
                guard let choice = chooseEncoding(url, error) else { throw CancellationError() }
                encoding = choice
                continue
            }
            try Task.checkCancellation()
            guard current(), store.state.folders.contains(where: { $0.path.utf8.elementsEqual(entry.root.path.utf8) })
            else { throw stale }
            switch content {
            case .session(let session, _):
                reviewFavoriteSession(url, session)
            case .document(let prepared):
                if try focusExisting() { return }
                guard prepared.sample.readIdentity == member.identity else { throw stale }
                let disk = URL(fileURLWithPath: FileResidency.noFollowPath(url.path), isDirectory: false)
                try DocumentFactory.openPrepared(prepared, from: url, expectedDiskURL: disk)
                didOpenFile(url)
            }
            return
        }
    }

    private func startFavoriteRead(_ target: NavigationFavorite, row: NavigationFavorite) throws {
        let url = target.url
        let isSession = url.pathExtension.lowercased() == WorkspaceStore.sessionFileExtension
        if !isSession, let document = NSDocumentController.shared.document(for: url) as? TextDocument {
            guard document.isOpen, target.refersTo(document.diskReadIdentity) else { throw NavigationFavorite.stale }
            document.showWindows()
            return
        }
        guard favoriteRead == nil else { throw FormFailure.busy }
        let progress = Progress(totalUnitCount: 0)
        let stillCurrent = ExactLocation.navigationStillCurrent()
        favoriteRead = progress
        status.stringValue = Strings.text("favorites.opening", "Opening favorite…")
        Task {
            defer { favoriteRead = nil }
            var encoding: FileEncoding?
            do {
                while true {
                    let chosenEncoding = encoding
                    let content: WorkspaceFileContent
                    do {
                        content = try await Task.detached(priority: .userInitiated) {
                            try FileResidency.withoutDownloads {
                                try target.validateTarget()
                                let limit = WorkspaceStore.maximumSessionBytes
                                let identity = try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: limit)
                                guard target.refersTo(identity) else { throw NavigationFavorite.stale }
                                return try Self.prepareWorkspaceFile(
                                    url, identity: identity, isSession: isSession,
                                    progress: progress, chosenEncoding: chosenEncoding)
                            }
                        }.value
                    } catch {
                        guard !progress.isCancelled, stillCurrent(), !isSession,
                            EncodingChoice.codecError(in: error) != nil
                        else { throw error }
                        guard let chosen = chooseEncoding(url, error) else { throw CancellationError() }
                        encoding = chosen
                        continue
                    }
                    guard !progress.isCancelled, isShown, stillCurrent(),
                        store.state.navigationFavorites?.contains(row) == true
                    else { throw CancellationError() }
                    try Self.checkFavorite(target)
                    switch content {
                    case .session(let session, let expected):
                        guard SourceRangeLink.currentFile(url) == expected else { throw NavigationFavorite.stale }
                        reviewFavoriteSession(url, session)
                    case .document(let prepared):
                        let controller = NSDocumentController.shared
                        if let existing = controller.document(for: url) as? TextDocument {
                            guard existing.isOpen, target.refersTo(existing.diskReadIdentity) else {
                                throw NavigationFavorite.stale
                            }
                            existing.showWindows()
                        } else {
                            guard let actual = SourceRangeLink.currentFile(url), actual == prepared.sample.readIdentity
                            else { throw NavigationFavorite.stale }
                            let disk = URL(fileURLWithPath: FileResidency.noFollowPath(target.path), isDirectory: false)
                            try DocumentFactory.openPrepared(prepared, from: url, expectedDiskURL: disk)
                            didOpenFile(url)
                        }
                    }
                    break
                }
                if status.stringValue == Strings.text("favorites.opening", "Opening favorite…") {
                    status.stringValue = ""
                }
            } catch {
                if progress.isCancelled || error is CancellationError {
                    status.stringValue = ""
                } else {
                    status.stringValue = error.localizedDescription
                }
            }
        }
    }

    @objc private func moveFavoriteUp(_ sender: Any?) { changeFavorite(sender, offset: -1) }
    @objc private func moveFavoriteDown(_ sender: Any?) { changeFavorite(sender, offset: 1) }
    @objc private func removeNavigationFavorite(_ sender: Any?) { changeFavorite(sender, offset: nil) }

    private func changeFavorite(_ sender: Any?, offset: Int?) {
        guard !CompareCommandScope.blocksWorkspace, let index = favoriteIndex(sender),
            var saved = store.state.navigationFavorites
        else { return }
        let favorite = saved[index]
        let target: NavigationFavorite?
        let message: String
        if let offset {
            let destination = index + offset
            guard saved.indices.contains(destination) else { return }
            saved.swapAt(index, destination)
            target = favorite
            message = String(
                format: Strings.text("favorites.moved", "%@ moved to position %@."),
                WorkspaceReferencePresentation.singleLine(favorite.url.lastPathComponent),
                Strings.number(destination + 1))
        } else {
            saved.remove(at: index)
            target = saved.indices.contains(index) ? saved[index] : saved.last
            message = String(
                format: Strings.text("favorites.removed", "Removed %@ from Favorites."),
                WorkspaceReferencePresentation.singleLine(favorite.url.lastPathComponent))
        }
        do {
            var state = store.state
            state.navigationFavorites = saved.isEmpty ? nil : saved
            try store.save(state)
            selectFavorite(target)
            status.stringValue = message
        } catch { status.stringValue = error.localizedDescription }
    }

    func favoriteBeforeSaving(_ url: URL) -> NavigationFavorite? {
        guard let favorites = store.state.navigationFavorites else { return nil }
        let path = WorkspaceBrowserState.identity(url)
        guard
            let favorite = favorites.first(where: { $0.path.utf8.elementsEqual(path.utf8) }),
            (try? Self.checkFavorite(favorite)) != nil
        else { return nil }
        return favorite
    }

    func didSaveFavorite(_ favorite: NavigationFavorite, staged: FileSignature?) {
        guard var saved = store.state.navigationFavorites, let index = saved.firstIndex(of: favorite),
            let updated = try? Self.captureFavorite(favorite.url), updated.refersTo(staged)
        else { return }
        saved[index] = updated
        var state = store.state
        state.navigationFavorites = saved
        do {
            try store.save(state)
            // Replace only the affected row. An ordinary Save cannot select or reveal a favorite.
            if isShown, favoriteRows.indices.contains(index), favoriteRows[index].value == favorite {
                let selected = outline.item(atRow: outline.selectedRow) as AnyObject?
                let previous = favoriteRows[index]
                favoriteRows[index] = FavoriteRow(updated)
                outline.reloadItem(favorites, reloadChildren: true)
                if let selected {
                    let row = outline.row(forItem: selected === previous ? favoriteRows[index] : selected)
                    if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
                }
            }
        } catch { status.stringValue = error.localizedDescription }
    }
}
