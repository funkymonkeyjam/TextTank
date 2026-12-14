import AppKit
import UniformTypeIdentifiers
import TextTankCore
import EditorBridge
import NativeSearch

/// The sole native-window owner. Its NSWindowController.document is always nil.
final class WorkspaceWindowController: NSWindowController, NSToolbarDelegate, NSToolbarItemValidation,
    NSMenuItemValidation, NSWindowDelegate
{
    private static var fallback: WorkspaceWindowController?
    static var current: WorkspaceWindowController {
        if let host = EditorServices.current?.workspaceHost { return host }
        if let fallback { return fallback }
        let host = WorkspaceWindowController()
        fallback = host
        return host
    }
    var excerpts = CollectedExcerpts()
    private(set) var model = TabWorkspace()
    private(set) var tabSelection = TabSelectionState()
    private var entries: [TabID: EditorWindowController] = [:]
    private var documents: [DocumentID: WeakDocument] = [:]
    @MainActor private final class WeakDocument {
        weak var value: TextDocument?
        init(_ document: TextDocument) { value = document }
    }
    private var recent: [DocumentID: [TabID]] = [:]
    private(set) var isMutatingGroups = false
    var acceptsDocumentCreation: Bool {
        guard !isMutatingGroups else { return false }
        if let current = EditorServices.current?.workspaceHost { return current === self }
        return Self.fallback === self
    }
    var presentations: [EditorWindowController] { model.groups.flatMap(\.tabs).compactMap { presentation(for: $0.id) } }
    /// Visual order is stable when keyboard focus moves between groups.
    var visibleComparisonEditors: (TTEditor, TTEditor)? {
        guard model.groups.count == 2 else { return nil }
        let editors = model.groups.compactMap { group -> TTEditor? in
            guard let tab = group.activeTab, let view = presentation(for: tab),
                groupSurfaces[group.slot]?.mounted === view.presentationRoot
            else { return nil }
            return view.activeEditor
        }
        guard editors.count == 2 else { return nil }
        return (editors[0], editors[1])
    }
    var fileInformation: FileInformation?
    let visitHistory = VisitHistory()
    var active: EditorWindowController? { model.activeTab.flatMap { presentation(for: $0.id) } }
    private var openIDs: Set<DocumentID> { Set(documents.keys) }
    private(set) var groupSurfaces: [GroupSlot: EditorGroupSurface] = [:]
    let groupContainer = EditorGroupContainer()
    var tabStrip: DocumentTabStrip { groupSurfaces[.first]!.strip }
    var tabStrips: [DocumentTabStrip] { model.groups.compactMap { groupSurfaces[$0.slot]?.strip } }
    // Detach the toolbar while focusing so AppKit keeps its visibility and customization preferences.
    private var focusModeToolbar: NSToolbar?
    var isInFocusMode: Bool { focusModeToolbar != nil }

    func toggleFocusMode() {
        guard let window else { return }
        if let saved = focusModeToolbar {
            window.toolbar = saved
            focusModeToolbar = nil
            validateToolbar()
        } else {
            guard let toolbar = window.toolbar else { return }
            focusModeToolbar = toolbar
            window.toolbar = nil
        }
        for surface in groupSurfaces.values { surface.needsLayout = true }
        for tab in presentations { tab.applyFocusMode() }
        window.contentView?.layoutSubtreeIfNeeded()
        if let active { window.makeFirstResponder(active.keyboardFocusView) }
    }

    private let content = NSView()
    /// The root split: the docked Workspace Browser, when shown, beside the editor groups (DS-D11).
    private(set) lazy var sidebarSplit = WorkspaceSidebarSplit(editorArea: content)
    private(set) var isSidebarShown = false
    /// True once the sidebar has been shown or a saved layout described it; until then a saved
    /// layout carries no sidebar keys and is written exactly as before.
    private var sidebarWasUsed = false
    /// The person wants the sidebar, but the window cannot hold it beside the editor groups
    /// right now (a small display, a narrow full-screen tile). It stays in the saved layout as
    /// shown and comes back when it fits.
    private(set) var sidebarAwaitsRoom = false
    /// The most content the window can have, for checks. Nil asks the window and its screen.
    var sidebarAvailableContent: (() -> TabGroupExtent)?
    /// Stands in for the display in every workspace window: the content a window could have on
    /// it. Checks use it to run as they would on a display of another size.
    static var simulatedScreenContent: (() -> TabGroupExtent)?
    private var sidebarObservers: [NSObjectProtocol] = []
    private weak var sidebarBrowser: WorkspaceBrowserController?
    /// What had the keyboard when the sidebar took it by command.
    private weak var sidebarReturnResponder: NSResponder?
    private var observations: [NSKeyValueObservation] = []
    private var buildControlsAvailable: Bool?
    private var hiddenBuildArrangement: [String]?
    private var automationObserver: NSObjectProtocol?
    private var savingArrangement = false
    private var saveScheduled = false
    lazy var tabCommands = TabCommandController(host: self)
    lazy var groupCommands = GroupCommandController(host: self)
    /// Whether a sheet is attached, for the checks that must not present one.
    var attachedSheetProbe: (() -> Bool)?
    var hasAttachedSheet: Bool { attachedSheetProbe?() ?? (window?.attachedSheet != nil) }
    private var sheetObservers: [NSObjectProtocol] = []
    /// Window > Move Focus: the keyboard route between the window's areas (DS-73).
    lazy var areaFocus = WindowAreaFocusController(host: self)
    private var removingTabs = false
    private var returnTab: TabID?
    private var returnSelection: (TabSelectionState, TabWorkspace)?
    init() {
        let window = DocumentTabWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.animationBehavior = RuntimeEnvironment.current.windowAnimation ?? .none
        window.title = "TextTank"
        window.center()
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = NSSize(width: 800, height: 500)
        window.minFullScreenContentSize = window.contentMinSize
        window.routeCloseButtonToQuit()
        let root = WorkspaceFileDropView()
        window.contentView = root
        sidebarSplit.frame = root.bounds
        sidebarSplit.autoresizingMask = [.width, .height]
        root.addSubview(sidebarSplit)
        groupContainer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(groupContainer)
        // DS-D12: nothing sits between the toolbar and the tab strips. The layout choice is the
        // toolbar's Editor Layout item and View > Editor Groups.
        NSLayoutConstraint.activate([
            groupContainer.topAnchor.constraint(equalTo: content.topAnchor),
            groupContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            groupContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            groupContainer.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        let first = EditorGroupSurface(slot: .first, host: self)
        groupSurfaces[.first] = first
        groupContainer.configure(.single, surfaces: [first])
        let toolbar = NSToolbar(
            identifier: EditorToolbarPreferences.identifier(for: EditorServices.current?.automations))
        toolbar.delegate = self
        window.toolbarStyle = .unifiedCompact
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = EditorToolbarPreferences.nativeAutosaveAllowed
        window.toolbar = toolbar
        restoreToolbarArrangement()
        let toolbarDefaults = EditorToolbarPreferences.nativeAutosaveAllowed ? RuntimeEnvironment.legacyDefaults : nil
        EditorToolbarPreferences.offerLayoutItemOnce(in: toolbar, defaults: toolbarDefaults)
        EditorToolbarPreferences.offerWrapItemOnce(in: toolbar, defaults: toolbarDefaults)
        refreshAutomationToolbar()
        refreshBuildToolbar()
        observations = [
            toolbar.observe(\.displayMode) { [weak self] _, _ in MainActor.assumeIsolated { self?.scheduleSave() } },
            toolbar.observe(\.isVisible) { [weak self] _, _ in MainActor.assumeIsolated { self?.scheduleSave() } }
        ]
        // A toolbar item with no action of its own is enabled only here. Group commands are off
        // while a sheet is attached, so the toolbar is validated again when one begins and ends;
        // otherwise Editor Layout stayed disabled after the sheet had gone (DS-21).
        sheetObservers = [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.validateToolbar()
                    // The sheet is attached, or detached, just after its notification.
                    self.perform(#selector(self.revalidateToolbar), with: nil, afterDelay: 0)
                }
            }
        }
        automationObserver = NotificationCenter.default.addObserver(
            forName: .textTankAutomationsDidChange, object: EditorServices.current?.automations, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshAutomationToolbar() } }
        WindowFrames.track(window, as: "TextTank.Document")
        for name in [
            NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification
        ] {
            sidebarObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reconcileSidebarWithRoom() }
                })
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }
    func register(_ presentation: EditorWindowController, document: TextDocument) {
        let previous = model.activeTab?.id
        documents[document.runtimeID] = WeakDocument(document)
        do {
            let id = try model.open(document.runtimeID, openDocuments: openIDs)
            entries[id] = presentation
            presentation.bindTab(id)
        } catch { preconditionFailure("Invalid workspace registration: \(error)") }
        if let previous { try? model.activate(previous, openDocuments: openIDs) }
        metadataChanged()
        if window?.isVisible == true { syncGroups() }
    }
    func presentation(for document: DocumentID) -> EditorWindowController? {
        if let active, (active.document as? TextDocument)?.runtimeID == document { return active }
        if let p = recent[document]?.compactMap({ entries[$0] }).first(where: { !$0.isRetired }) { return p }
        return presentations.first { ($0.document as? TextDocument)?.runtimeID == document }
    }
    func isPresented(_ presentation: EditorWindowController) -> Bool {
        model.groups.contains { group in group.activeTab.flatMap { entries[$0] } === presentation }
    }
    func activate(
        _ presentation: EditorWindowController, focus: Bool = true, explicit: Bool = true,
        preserveSelection: Bool = false
    ) {
        guard !isMutatingGroups, let document = presentation.document as? TextDocument, document.isOpen,
            let id = presentation.tabID, entries[id] === presentation,
            window?.attachedSheet == nil || active === presentation
        else { return }
        if explicit {
            tabCommands.cancelReopen()
            endBackgroundCloseReturn()
        }
        let departing = active.flatMap { $0 !== presentation ? VisitedPlace($0) : nil }
        do { try model.activate(id, openDocuments: openIDs) } catch { return }
        visitHistory.depart(departing)
        if explicit && !preserveSelection { tabSelection.collapse(in: model) }
        recent[document.runtimeID] = [id] + (recent[document.runtimeID] ?? []).filter { $0 != id }
        syncGroups()
        window?.nextResponder = presentation
        presentation.nextResponder = NSApp
        EditorServices.current?.noteActiveController(presentation)
        document.externalFile.check(prioritized: true)
        metadataChanged()
        validateToolbar()
        if focus { window?.makeFirstResponder(presentation.keyboardFocusView) }
    }
    /// `focus` is false when the caller places the keyboard itself, in the group's tab strip or
    /// status row (Window > Move Focus): the group is focused and the keyboard is left alone.
    func focusGroup(_ slot: GroupSlot, focus: Bool = true) {
        guard !isMutatingGroups, !tabCommands.isBusy, window?.attachedSheet == nil else { return }
        tabCommands.cancelReopen()
        endBackgroundCloseReturn()
        do { try model.focusGroup(slot, openDocuments: openIDs) } catch { return }
        if let active {
            activate(active, focus: focus, preserveSelection: true)
        } else {
            window?.nextResponder = NSApp
            if focus { window?.makeFirstResponder(nil) }
            metadataChanged()
            validateToolbar()
        }
    }
    private func syncGroups() {
        for group in model.groups {
            groupSurfaces[group.slot]?.mount(group.activeTab.flatMap { entries[$0]?.presentationRoot })
            groupSurfaces[group.slot]?.refresh()
        }
        presentations.forEach { $0.visibilityChanged() }
        active?.resumeVisibleFindPreview()
        window?.contentView?.layoutSubtreeIfNeeded()
        for group in model.groups {
            if let id = group.activeTab { entries[id]?.applyRestoredSplitIfMounted() }
        }
    }
    func groupLabel(_ slot: GroupSlot) -> String {
        let position: String
        let rtl = groupContainer.userInterfaceLayoutDirection == .rightToLeft
        switch model.layout {
        case .single: position = ""
        case .twoColumns: position = (slot == .first) != rtl ? "Left" : "Right"
        case .twoRows: position = slot == .first ? "Top" : "Bottom"
        case .grid2x2:
            let positions =
                rtl
                ? ["Top Right", "Top Left", "Bottom Right", "Bottom Left"]
                : ["Top Left", "Top Right", "Bottom Left", "Bottom Right"]
            position = positions[slot.rawValue - 1]
        }
        return "Group \(slot.rawValue)" + (position.isEmpty ? "" : ", " + position)
    }
    func canFitSessionLayout(_ layout: LayoutKind, availableContent: TabGroupExtent? = nil) -> Bool {
        let minimum = WorkspaceSidebarGeometry.minimumContent(layout, sidebarShown: isSidebarShown)
        // The same room the sidebar is measured against: injected, full-screen content or the screen.
        guard let room = sidebarRoom(availableContent) else { return layout == .single }
        return TabGroupGeometry.fits(minimum, available: room)
    }
    func captureSessionLayout() -> WorkspaceLayoutState {
        var state = groupSessionLayout()
        if sidebarWasUsed {
            // Shown and waiting for room are different facts; the second has its own key.
            state.sidebarShown = isSidebarShown
            if sidebarAwaitsRoom { state.sidebarAwaitsRoom = true }
            state.sidebarWidth = Double(sidebarSplit.preferredWidth)
        }
        return state
    }
    private func groupSessionLayout() -> WorkspaceLayoutState {
        WorkspaceLayoutState(
            layout: model.layout, focusedGroup: model.focusedGroup,
            groups: model.groups.map { group in
                WorkspaceLayoutState.Group(
                    slot: group.slot, activeTabIndex: group.tabs.firstIndex { $0.id == group.activeTab },
                    tabs: group.tabs.compactMap { tab in
                        guard let p = entries[tab.id], let doc = p.document as? TextDocument else { return nil }
                        return p.sessionTab(documentID: DocumentID(doc.recoveryID), pinned: tab.isPinned)
                    })
            })
    }
    // MARK: Docked Workspace Browser (DS-D11)

    /// The window's content minimum for the current layout and sidebar. The window grows to it
    /// when it is smaller and is otherwise left alone; a full-screen window is never resized.
    private func applyContentMinimum(keepingOnScreen: Bool = false) {
        let minimum = WorkspaceSidebarGeometry.minimumContent(model.layout, sidebarShown: isSidebarShown)
        sidebarSplit.editorMinimumWidth = CGFloat(TabGroupGeometry.minimumContent(model.layout).width)
        guard let window else { return }
        window.contentMinSize = NSSize(width: minimum.width, height: minimum.height)
        // Split View can defer the sidebar after entry. Let AppKit admit such a tile even
        // when the current ordinary window includes the sidebar in its content minimum.
        let editors = TabGroupGeometry.minimumContent(model.layout)
        window.minFullScreenContentSize = NSSize(width: editors.width, height: editors.height)
        guard !window.styleMask.contains(.fullScreen) else { return }
        let size = window.contentView?.bounds.size ?? .zero
        if size.width < minimum.width || size.height < minimum.height {
            window.setContentSize(
                NSSize(width: max(size.width, minimum.width), height: max(size.height, minimum.height)))
        }
        if keepingOnScreen, let screen = window.screen {
            window.setFrameOrigin(
                NSPoint(
                    x: max(
                        screen.visibleFrame.minX,
                        min(window.frame.minX, screen.visibleFrame.maxX - window.frame.width)),
                    y: max(
                        screen.visibleFrame.minY,
                        min(window.frame.minY, screen.visibleFrame.maxY - window.frame.height))))
        }
    }
    var sidebarHasKeyboard: Bool {
        guard let sidebar = sidebarSplit.sidebar, let responder = window?.firstResponder as? NSView else {
            return false
        }
        return responder.isDescendant(of: sidebar)
    }
    /// Shows or hides the docked Workspace Browser. Showing takes the keyboard only when
    /// `focus` is true, which is when the person chose the command. Hiding gives the keyboard
    /// back to the view that had it, if the sidebar holds it. The editors' text, selection,
    /// scroll position, Undo history and active tabs are never touched. Returns false, with a
    /// status message, when this screen cannot fit the sidebar beside the editor groups.
    @discardableResult func setSidebarShown(
        _ shown: Bool, browser: WorkspaceBrowserController? = nil, focus: Bool = false,
        availableContent: TabGroupExtent? = nil, quiet: Bool = false
    ) -> Bool {
        if let browser { sidebarBrowser = browser }
        guard shown else {
            hideSidebar()
            return true
        }
        guard let browser = sidebarBrowser ?? EditorServices.current?.workspaceBrowser else { return false }
        sidebarBrowser = browser
        if !isSidebarShown {
            sidebarWasUsed = true
            guard sidebarFits(availableContent) else {
                // Asked for and deferred for size: remembered, readable in the View menu, and
                // shown when there is room. A restored request says nothing: it was said when made.
                sidebarAwaitsRoom = true
                if !quiet {
                    showTabMessage(
                        "This screen cannot fit the Workspace Browser beside this editor layout. It will appear when there is room. Choose View > Workspace Browser again to cancel."
                    )
                }
                return false
            }
            sidebarAwaitsRoom = false
            let view = browser.sidebarView
            sidebarSplit.setSidebar(view)
            isSidebarShown = true
            applyContentMinimum(keepingOnScreen: true)
            window?.contentView?.layoutSubtreeIfNeeded()
            browser.sidebarDidShow()
        }
        if focus, let window, !sidebarHasKeyboard {
            sidebarReturnResponder = window.firstResponder === window ? nil : window.firstResponder
            window.makeFirstResponder(browser.outline)
        }
        return true
    }
    /// The most content the window can have: its current content in full screen, where it
    /// cannot grow (a split tile included), otherwise what its screen can show.
    private func sidebarRoom(_ injected: TabGroupExtent? = nil) -> TabGroupExtent? {
        if let injected { return injected }
        if let sidebarAvailableContent { return sidebarAvailableContent() }
        guard let window else { return nil }
        if window.styleMask.contains(.fullScreen) {
            let size = window.contentView?.bounds.size ?? .zero
            return TabGroupExtent(width: size.width, height: size.height)
        }
        if let simulated = Self.simulatedScreenContent { return simulated() }
        guard let screen = window.screen ?? NSScreen.main else { return nil }
        let visible = window.contentRect(forFrameRect: screen.visibleFrame).size
        return TabGroupExtent(width: visible.width, height: visible.height)
    }
    private func sidebarFits(_ injected: TabGroupExtent? = nil) -> Bool {
        guard let room = sidebarRoom(injected) else { return true }
        return TabGroupGeometry.fits(
            WorkspaceSidebarGeometry.minimumContent(model.layout, sidebarShown: true), available: room)
    }
    /// One rule for a small display, a narrow full-screen tile and a layout with more groups:
    /// the sidebar is never shown where the editor groups would fall below their minimum. A
    /// shown sidebar that no longer fits is hidden with a status message and remembered; it is
    /// shown again, without taking the keyboard, as soon as it fits. Called when the window is
    /// resized, changes screen, enters or leaves full screen, or changes its editor layout.
    func reconcileSidebarWithRoom() {
        guard !isMutatingGroups else { return }
        if isSidebarShown, !sidebarFits() {
            hideSidebar(awaitingRoom: true)
            showTabMessage(
                "The Workspace Browser is hidden because this window cannot fit it beside the editor groups. It returns when there is room."
            )
        } else if sidebarAwaitsRoom, !isSidebarShown, sidebarFits() {
            setSidebarShown(true)
        }
    }
    /// View > Workspace Browser chosen while the sidebar waits for room: the request is withdrawn.
    func withdrawSidebarRequest() {
        guard sidebarAwaitsRoom, !isSidebarShown else { return }
        sidebarAwaitsRoom = false
        showTabMessage("The Workspace Browser will stay hidden.")
    }
    private func hideSidebar(awaitingRoom: Bool = false) {
        sidebarAwaitsRoom = awaitingRoom
        guard isSidebarShown else { return }
        let hadKeyboard = sidebarHasKeyboard
        let target = keyboardTargetAfterSidebar()
        sidebarSplit.setSidebar(nil)
        isSidebarShown = false
        applyContentMinimum()
        window?.contentView?.layoutSubtreeIfNeeded()
        sidebarBrowser?.sidebarDidHide()
        if hadKeyboard { window?.makeFirstResponder(target) }
        sidebarReturnResponder = nil
    }
    func refreshDocumentOutline() {
        if isSidebarShown { sidebarBrowser?.refreshDocumentOutline() }
    }
    /// The sidebar's list, which takes the keyboard when the sidebar is entered.
    var sidebarFocusView: NSView? { isSidebarShown ? sidebarBrowser?.outline : nil }
    /// Window > Move Focus is about to put the keyboard in the sidebar. Escape there then returns
    /// to the text, not to a control an earlier command remembered.
    func sidebarWillTakeKeyboardByArea() { sidebarReturnResponder = nil }
    /// Escape in the sidebar: the keyboard goes back to the text and the sidebar stays.
    func returnKeyboardFromSidebar() {
        guard sidebarHasKeyboard else { return }
        window?.makeFirstResponder(keyboardTargetAfterSidebar())
        sidebarReturnResponder = nil
    }
    private func keyboardTargetAfterSidebar() -> NSResponder? {
        if let view = sidebarReturnResponder as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor,
            sidebarSplit.sidebar.map({ !view.isDescendant(of: $0) }) != false
        {
            return view
        }
        return active?.keyboardFocusView
    }
    /// Applies the sidebar a saved layout describes. A layout without the keys, which is every
    /// layout written before the sidebar existed, changes nothing: at launch that is hidden.
    func applySidebar(from state: WorkspaceLayoutState) {
        if let width = state.sidebarWidth {
            sidebarWasUsed = true
            sidebarSplit.preferredWidth = CGFloat(
                min(WorkspaceSidebarGeometry.maximumWidth, max(WorkspaceSidebarGeometry.minimumWidth, width)))
        }
        guard let shown = state.sidebarShown else { return }
        sidebarWasUsed = true
        // A request that was waiting for room is tried again, without a message either way.
        setSidebarShown(shown || state.sidebarAwaitsRoom == true, quiet: true)
    }
    @discardableResult func restoreSessionLayout(
        _ state: WorkspaceLayoutState, documents mapping: [DocumentID: TextDocument]
    ) -> Bool {
        guard Set(mapping.values.map(\.runtimeID)) == openIDs,
            let plan = try? model.planSessionLayout(
                state, documentIDs: mapping.mapValues(\.runtimeID), openDocuments: openIDs),
            applyGroupChange(plan)
        else { return false }
        applySidebar(from: state)
        applyContentMinimum()
        for (saved, actual) in zip(state.groups, model.groups) {
            for (view, tab) in zip(saved.tabs, actual.tabs) {
                entries[tab.id]?.restoreSessionTab(view)
            }
        }
        syncGroups()
        if let active {
            activate(active, focus: false, explicit: false)
            window?.makeFirstResponder(active.restoredKeyboardFocusView)
        } else {
            window?.makeFirstResponder(nil)
        }
        return true
    }
    @discardableResult func setEditorLayout(_ layout: LayoutKind, availableContent: TabGroupExtent? = nil) -> Bool {
        guard !tabCommands.isBusy, !tabCommands.isReopening, window?.attachedSheet == nil else { return false }
        if layout == model.layout { return true }
        let minimum = WorkspaceSidebarGeometry.minimumContent(layout, sidebarShown: isSidebarShown)
        if let room = sidebarRoom(availableContent) {
            guard TabGroupGeometry.fits(minimum, available: room) else {
                showTabMessage(
                    "This screen cannot fit that editor layout. The current layout is unchanged. Use a larger display.")
                return false
            }
        }
        guard let plan = try? model.planLayout(layout, openDocuments: openIDs) else { return false }
        guard applyGroupChange(plan) else { return false }
        applyContentMinimum(keepingOnScreen: true)
        reconcileSidebarWithRoom()
        if let name = (active?.document as? TextDocument)?.displayName {
            showTabMessage(
                String(
                    format: "%@. %@ is in %@.", GroupCommandController.title(layout), name,
                    groupLabel(model.focusedGroup)))
        } else {
            showTabMessage(
                String(
                    format: "%@. %@ is focused.", GroupCommandController.title(layout), groupLabel(model.focusedGroup)))
        }
        return true
    }
    @discardableResult func openView(_ source: TabID, in slot: GroupSlot) -> TabID? {
        guard !tabCommands.isBusy, !tabCommands.isReopening, window?.attachedSheet == nil,
            let plan = try? model.planAdditionalView(source, to: slot, openDocuments: openIDs),
            let id = plan.resolved[source], applyGroupChange(plan)
        else { return nil }
        let name = (presentation(for: id)?.document as? TextDocument)?.displayName ?? "Document"
        showTabMessage(
            plan.created.isEmpty
                ? String(format: "Selected %@ in %@.", name, groupLabel(slot))
                : String(format: "Opened another view of %@ in %@.", name, groupLabel(slot)))
        return id
    }
    func moveTabs(_ ids: [TabID], target: TabID, to slot: GroupSlot) {
        guard !tabCommands.isBusy, !tabCommands.isReopening, window?.attachedSheet == nil,
            let plan = try? model.planMove(ids, target: target, to: slot, openDocuments: openIDs),
            applyGroupChange(plan)
        else { return }
        tabSelection.set(Set(ids.compactMap { plan.resolved[$0] }), in: model, group: slot)
        metadataChanged()
        groupSurfaces[slot]?.strip.revealOrganizationChange(plan.resolved[target] ?? target)
        let name =
            (presentation(for: plan.resolved[target] ?? target)?.document as? TextDocument)?.displayName ?? "Document"
        showTabMessage(
            ids.count == 1
                ? "Moved \(name) to \(groupLabel(slot))."
                : String(format: "Moved %ld tabs, including %@, to %@.", ids.count, name, groupLabel(slot)))
    }
    func closeEditorGroup(_ slot: GroupSlot) {
        let priorActive = model.groups.first { $0.slot == slot }?.activeTab
        let name = priorActive.flatMap { presentation(for: $0)?.document as? TextDocument }?.displayName
        guard !tabCommands.isBusy, !tabCommands.isReopening, window?.attachedSheet == nil,
            let plan = try? model.planCloseGroup(slot, openDocuments: openIDs), applyGroupChange(plan)
        else { return }
        let resolved = priorActive.flatMap { plan.resolved[$0] }
        let destination = model.groups.first { $0.tabs.contains { $0.id == resolved } }?.slot ?? model.focusedGroup
        if let name {
            showTabMessage(
                String(format: "Closed Group %ld. %@ is in %@.", slot.rawValue, name, groupLabel(destination)))
        } else {
            showTabMessage(
                String(
                    format: "Closed Group %ld. All documents remain open. %@ is focused.", slot.rawValue,
                    groupLabel(model.focusedGroup)))
        }
    }
    @discardableResult func applyGroupChange(_ plan: TabGroupChange) -> Bool {
        guard !isMutatingGroups, !tabCommands.isBusy, !tabCommands.isReopening, window?.attachedSheet == nil,
            plan.isCurrent(workspace: model)
        else { return false }
        do { try plan.result.validate(openDocuments: openIDs) } catch { return false }
        let before = model, selection = tabSelection
        let originalActive = active, originalResponder = window?.firstResponder
        isMutatingGroups = true
        for tab in plan.created {
            guard let doc = documents[tab.documentID]?.value,
                let sourceID = plan.createdSources[tab.id],
                let source = entries[sourceID], !source.isRetired, source.document === doc
            else {
                isMutatingGroups = false
                return false
            }
            // The validated plan maps the chosen source TabID to this fresh view. A
            // document-MRU lookup would copy an unrelated sibling's caret/wrap/zoom.
            let seed = source.activeEditor
            let editor = TTEditor(frame: seed.frame)
            editor.shareDocument(with: seed)
            editor.adoptViewState(from: seed)
            editor.restoreClosedTabView(
                anchor: seed.selectionAnchor, caret: seed.selectionCaret, firstVisibleLine: seed.firstVisibleLine)
            let p = EditorWindowController(document: doc, editor: editor)
            doc.addWindowController(p)
            entries[tab.id] = p
            p.bindTab(tab.id)
        }
        // Stage native views before publishing identities. Retirement never closes a document.
        for id in plan.retired {
            guard let p = entries[id], let doc = p.document as? TextDocument,
                let survivor = plan.result.groups.flatMap(\.tabs).first(where: { $0.documentID == doc.runtimeID }),
                let successor = entries[survivor.id]
            else { continue }
            doc.promoteEditor(from: p, to: successor)
            p.retireTab(inFavorOf: successor.primaryEditor)
            doc.removeWindowController(p)
            entries.removeValue(forKey: id)
            recent[doc.runtimeID]?.removeAll { $0 == id }
        }
        let changedLayout = before.layout != plan.result.layout
        if changedLayout {
            let old = groupSurfaces
            groupSurfaces = [:]
            for group in plan.result.groups {
                let surface =
                    plan.groupOrigins[group.slot].flatMap { old[$0] }
                    ?? EditorGroupSurface(slot: group.slot, host: self)
                surface.slot = group.slot
                groupSurfaces[group.slot] = surface
            }
        }
        model = plan.result
        tabSelection = selection
        tabSelection.reconcile(from: before, to: model)
        if changedLayout {
            groupContainer.configure(model.layout, surfaces: model.groups.compactMap { groupSurfaces[$0.slot] })
        }
        isMutatingGroups = false
        if changedLayout { groupCommands.refreshMenu() }
        if let active {
            activate(active, focus: false, explicit: false, preserveSelection: true)
            if active === originalActive, let responder = originalResponder {
                window?.makeFirstResponder(responder)
            } else {
                window?.makeFirstResponder(active.keyboardFocusView)
            }
        } else {
            syncGroups()
            metadataChanged()
            window?.nextResponder = NSApp
            window?.makeFirstResponder(nil)
        }
        tabStrips.forEach { $0.refresh() }
        validateToolbar()
        return true
    }
    func show(_ presentation: EditorWindowController, sender: Any?) {
        activate(presentation)
        window?.makeKeyAndOrderFront(sender)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let window { WindowFrames.didPresent(window) }
        active?.visibilityChanged()
    }
    func unregister(_ presentation: EditorWindowController, document: TextDocument) {
        guard let id = presentation.tabID, entries[id] === presentation else { return }
        let wasActive = model.activeTab?.id == id, before = model
        _ = try? model.remove(id, reviewed: true, openDocuments: openIDs)
        presentation.presentationRoot.removeFromSuperview()
        entries.removeValue(forKey: id)
        recent[document.runtimeID]?.removeAll { $0 == id }
        if !model.groups.flatMap(\.tabs).contains(where: { $0.documentID == document.runtimeID }) {
            documents.removeValue(forKey: document.runtimeID)
            recent.removeValue(forKey: document.runtimeID)
        }
        if !removingTabs { tabSelection.reconcile(from: before, to: model) }
        if wasActive && !removingTabs {
            if let back = returnTab { try? model.activate(back, openDocuments: openIDs) }
            if let (selection, original) = returnSelection {
                tabSelection = selection
                tabSelection.reconcile(from: original, to: model)
            } else {
                tabSelection.collapse(in: model)
            }
            endBackgroundCloseReturn()
        }
        if !removingTabs {
            if let next = active {
                activate(next, explicit: false, preserveSelection: true)
            } else {
                window?.nextResponder = NSApp
                window?.makeFirstResponder(nil)
                syncGroups()
                metadataChanged()
            }
            validateToolbar()
        }
    }
    private func removeNonfinalTab(_ id: TabID) {
        guard let p = entries[id], let doc = p.document as? TextDocument,
            let successor =
                ([active].compactMap { $0 } + (recent[doc.runtimeID] ?? []).compactMap { entries[$0] } + presentations)
                .first(where: { $0 !== p && $0.document === doc })
        else { return }
        doc.promoteEditor(from: p, to: successor)
        p.retireTab(inFavorOf: successor.primaryEditor)
        unregister(p, document: doc)
        doc.removeWindowController(p)
    }
    func closeTab(_ id: TabID, sender: Any?) { tabCommands.perform(.close, target: id, captured: true, sender: sender) }
    func performSingleTabClose(_ id: TabID, sender: Any?) {
        guard !isMutatingGroups, window?.attachedSheet == nil,
            let tab = model.groups.flatMap(\.tabs).first(where: { $0.id == id }),
            let presentation = entries[id],
            let document = presentation.document as? TextDocument
        else { return }
        if model.groups.flatMap(\.tabs).filter({ $0.documentID == tab.documentID }).count > 1 {
            tabCommands.recordNonfinalTab(id)
            removeNonfinalTab(id)
            return
        }
        let back = model.activeTab?.id
        let original = (tabSelection, model)
        let wasSelected = tabSelection.selected(in: model, group: model.focusedGroup).contains(id)
        activate(presentation, explicit: false)
        returnSelection = wasSelected ? nil : original
        returnTab = back == id ? nil : back
        document.requestTabClose(sender)
    }
    func closeActive(_ sender: Any?) { if let id = model.activeTab?.id { closeTab(id, sender: sender) } }
    func endBackgroundCloseReturn() {
        returnTab = nil
        returnSelection = nil
    }
    @discardableResult func selectTab(_ id: TabID, gesture: TabSelectionGesture) -> Bool {
        guard !isMutatingGroups, !tabCommands.isBusy, window?.attachedSheet == nil else { return false }
        tabCommands.cancelReopen()
        var next = model
        if let group = model.groups.first(where: { $0.tabs.contains { $0.id == id } }) {
            try? next.focusGroup(group.slot, openDocuments: openIDs)
        }
        do { try tabSelection.apply(id, gesture: gesture, workspace: &next, openDocuments: openIDs) } catch {
            return false
        }
        if next.activeTab?.id != model.activeTab?.id || gesture == .plain {
            if let chosen = next.activeTab?.id, let p = presentation(for: chosen) {
                activate(p, preserveSelection: true)
            }
        } else {
            endBackgroundCloseReturn()
            metadataChanged()
        }
        return true
    }
    func restoreTabSelection(_ selection: TabSelectionState, from original: TabWorkspace) {
        tabSelection = selection
        tabSelection.reconcile(from: original, to: model)
        metadataChanged()
    }
    func presentation(for id: TabID) -> EditorWindowController? {
        guard let presentation = entries[id], !presentation.isRetired else { return nil }
        return presentation
    }
    func placeTab(_ id: TabID, in slot: GroupSlot, index: Int, pinned: Bool) {
        guard !isMutatingGroups else { return }
        do { try model.place(id, in: slot, index: index, pinned: pinned, openDocuments: openIDs) } catch {
            showTabMessage("The tab could not be placed because the workspace changed.")
        }
        metadataChanged()
    }
    func setPinnedTabs(_ ids: Set<TabID>, target: TabID, pinned: Bool) {
        guard tabCommands.state(.pin, target: target).enabled,
            let group = model.groups.first(where: { $0.tabs.contains { $0.id == target } })
        else { return }
        do {
            let changed = try model.setPinned(ids, in: group.slot, pinned: pinned, openDocuments: openIDs)
            metadataChanged()
            groupSurfaces[group.slot]?.strip.revealOrganizationChange(target)
            if changed.count == 1, let name = (presentation(for: changed[0])?.document as? TextDocument)?.displayName {
                showTabMessage(String(format: pinned ? "%@ is pinned." : "%@ is unpinned.", name))
            } else if !changed.isEmpty {
                showTabMessage(String(format: pinned ? "Pinned %ld tabs." : "Unpinned %ld tabs.", changed.count))
            }
        } catch { showTabMessage("The tabs changed. No tabs were pinned or unpinned. Try again.") }
    }
    func moveTab(_ id: TabID, direction: Int) {
        guard model.canMoveTab(id, direction: direction),
            let group = model.groups.first(where: { $0.tabs.contains { $0.id == id } }),
            let index = group.tabs.firstIndex(where: { $0.id == id })
        else { return }
        reorderTab(id, to: index + direction)
    }
    func reorderTab(_ id: TabID, to index: Int) {
        guard tabCommands.state(.pin, target: id).enabled else { return }
        do { try model.reorderTab(id, to: index, openDocuments: openIDs) } catch {
            showTabMessage("The tabs changed. No tab was moved. Try again.")
            return
        }
        metadataChanged()
        groupSurfaces[model.groups.first(where: { $0.tabs.contains { $0.id == id } })!.slot]?.strip
            .revealOrganizationChange(id)
        if let group = model.groups.first(where: { $0.tabs.contains { $0.id == id } }),
            let position = group.tabs.firstIndex(where: { $0.id == id }),
            let name = (presentation(for: id)?.document as? TextDocument)?.displayName
        {
            showTabMessage(String(format: "%@, tab %ld of %ld.", name, position + 1, group.tabs.count))
        }
    }
    /// Single-only fixture replacement; group operations require staged runtime plans.
    func replaceTabModel(_ value: TabWorkspace) throws {
        guard !isMutatingGroups, value.layout == .single else { throw TabModelError.invalid }
        try value.validate(openDocuments: openIDs)
        let before = model
        model = value
        tabSelection.reconcile(from: before, to: model)
        metadataChanged()
    }
    private(set) var lastTabMessage = ""
    func showTabMessage(_ message: String) {
        guard !isMutatingGroups else { return }
        lastTabMessage = message
        if let active {
            active.showTransientStatus(message, seconds: 8, announce: true)
        } else {
            groupSurfaces[model.focusedGroup]?.showEmptyStatus(message)
            Announce.say(message, from: window)
        }
    }
    /// Native document review can reveal a background tab in more than one group. Cancel
    /// returns to the original views only while this host still owns the same tabs.
    func captureReviewFocus() -> () -> Void {
        let original = model, selection = tabSelection
        let responder = window?.firstResponder as? NSView
        let editor = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0 : nil }
        let field = editor?.delegate as? NSTextField
        let fieldRange = editor?.selectedRange()
        // A window shares its field editor between controls. Capture only a short, ordinary
        // field value to validate the selection without retaining secure or unbounded input.
        let fieldText =
            field != nil && !(field is NSSecureTextField) && (editor?.textStorage?.length ?? 0) <= 4096
            ? editor?.string : nil
        return { [weak self, weak field, weak responder = editor == nil ? responder : nil] in
            guard let self, let window, !isMutatingGroups, model.layout == original.layout,
                model.groups.map(\.slot) == original.groups.map(\.slot),
                model.groups.map(\.tabs) == original.groups.map(\.tabs)
            else { return }
            if model != original || tabSelection != selection {
                model = original
                tabSelection = selection
                if let active {
                    activate(active, focus: false, explicit: false)
                } else {
                    syncGroups()
                    window.nextResponder = NSApp
                    metadataChanged()
                    validateToolbar()
                }
            }
            if let field, field.window === window, field.isEnabled, !field.isHiddenOrHasHiddenAncestor,
                window.makeFirstResponder(field)
            {
                if let input = field.currentEditor() as? NSTextView, let fieldRange, let fieldText,
                    input.string.utf8.elementsEqual(fieldText.utf8),
                    NSMaxRange(fieldRange) <= input.textStorage?.length ?? 0
                {
                    input.setSelectedRange(fieldRange)
                }
            } else if let responder, responder.window === window, !responder.isHiddenOrHasHiddenAncestor {
                window.makeFirstResponder(responder)
            } else {
                window.makeFirstResponder(active?.keyboardFocusView)
            }
        }
    }
    func restoreTabFocus(_ id: TabID?, responder: NSResponder?) {
        guard !isMutatingGroups else { return }
        if let id, let p = presentation(for: id) {
            activate(p, focus: false, explicit: false)
            if let responder { _ = window?.makeFirstResponder(responder) }
        }
    }
    func commitTabClose(_ plan: TabClosePlan, originalActive: TabID?, originalResponder: NSResponder?) {
        guard !isMutatingGroups else { return }
        let before = model, selection = tabSelection
        tabCommands.prepareBulkHistory(before)
        removingTabs = true
        endBackgroundCloseReturn()
        active?.stopStatusTimer()
        for id in plan.tabs {
            guard let tab = model.groups.flatMap(\.tabs).first(where: { $0.id == id }), let p = presentation(for: id),
                let doc = p.document as? TextDocument
            else { continue }
            let final = model.groups.flatMap(\.tabs).filter { $0.documentID == tab.documentID }.count == 1
            if final {
                doc.close()
            } else {
                tabCommands.recordNonfinalTab(id)
                removeNonfinalTab(id)
            }
        }
        removingTabs = false
        tabCommands.finishBulkHistory()
        let survivors = Set(model.groups.flatMap(\.tabs).map(\.id))
        let chosen =
            originalActive.flatMap { survivors.contains($0) ? $0 : nil }
            ?? (survivors.contains(plan.target) ? plan.target : model.groups.first { $0.slot == plan.group }?.activeTab)
        if let chosen, let p = presentation(for: chosen) {
            activate(p, focus: false, explicit: false)
            if chosen == originalActive, let originalResponder {
                _ = window?.makeFirstResponder(originalResponder)
            } else {
                _ = window?.makeFirstResponder(p.keyboardFocusView)
            }
        } else {
            syncGroups()
            window?.nextResponder = NSApp
            window?.makeFirstResponder(nil)
        }
        restoreTabSelection(selection, from: before)
        validateToolbar()
    }
    func cycle(_ direction: Int) {
        guard !isMutatingGroups, window?.attachedSheet == nil else { return }
        var next = model
        try? next.cycle(direction, openDocuments: openIDs)
        if let tab = next.activeTab, let presentation = entries[tab.id] { activate(presentation) }
    }
    private let titleContext = WorkspaceTitleContext()
    func refreshTitleContext() {
        titleContext.update(
            window, file: (active?.document as? TextDocument)?.fileURL,
            state: EditorServices.current?.workspaceBrowser?.automaticGitState)
    }
    func metadataChanged() {
        guard !isMutatingGroups else { return }
        refreshDocumentOutline()
        if let doc = active?.document as? TextDocument {
            window?.title = doc.displayName
            window?.representedURL = doc.fileURL
            window?.isDocumentEdited = doc.isDocumentEdited
        } else {
            window?.title = "TextTank"
            window?.representedURL = nil
            window?.isDocumentEdited = false
        }
        fileInformation?.update()
        if let icon = window?.standardWindowButton(.documentIconButton) {
            let help = Strings.text(
                "document.proxy.help", "Drag the saved file. Save first to include your latest edits.")
            icon.toolTip = help
            icon.setAccessibilityHelp(help)
        }
        refreshTitleContext()
        groupSurfaces.values.forEach { $0.refresh() }
    }

    // DS-52, DS-73, DS-97, DS-107. AppKit suppresses an edited window's proxy drag
    // by default. The active editor can offer its saved file without saving the edits.
    func window(
        _ window: NSWindow, shouldDragDocumentWith event: NSEvent, from dragImageLocation: NSPoint,
        with pasteboard: NSPasteboard
    ) -> Bool {
        guard window === self.window, event.window === window, !hasAttachedSheet, !isMutatingGroups,
            !tabCommands.isBusy, !tabCommands.isReopening, !CompareCommandScope.blocksWorkspace,
            let doc = active?.document as? TextDocument, doc.canChangeLocation,
            let represented = window.representedURL, represented == doc.fileURL,
            let disk = doc.diskURL, let identity = doc.diskReadIdentity
        else { return false }
        let generation = pasteboard.changeCount
        guard let items = pasteboard.pasteboardItems,
            items.isEmpty || (items.count == 1 && Self.proxyItem(items[0], represents: represented))
        else { return false }
        // The delegate must answer synchronously. Bound the wait even for an unplugged
        // volume, inspect only this URL, and never request document contents.
        let expected = "file:\(identity.device):\(identity.inode)"
        let result = FileProbePool.shared.outcomes(
            for: [represented], until: ProcessInfo.processInfo.systemUptime + 0.08
        ) {
            url in
            try? FileResidency.withoutDownloads {
                try FileResidency.requireLocal(disk)
                guard QuickOpenList.inspect(url) == expected,
                    url.path == disk.path || QuickOpenList.inspect(disk) == expected
                else { return nil }
                return url.path
            }
        }
        guard result.first?.file == represented.path, pasteboard.changeCount == generation else { return false }
        // Preserve AppKit's file representations and any associated access grants.
        return !items.isEmpty || pasteboard.writeObjects([represented as NSURL])
    }

    private static func proxyItem(_ item: NSPasteboardItem, represents url: URL) -> Bool {
        guard let payload = item.string(forType: .fileURL), let offered = URL(string: payload),
            (try? WorkspaceStore.validateLocalURL(offered)) != nil, offered.path == url.path
        else { return false }
        // The native proxy can also publish its one filename as a legacy property list.
        // Inspect the item's declared types; the board-wide types include synthesized flavors.
        return item.types.allSatisfy { type in
            if type == .fileURL { return true }
            let names = UTType(type.rawValue)?.tags[.init(rawValue: "com.apple.nspboard-type")]
            return names?.contains("NSFilenamesPboardType") == true
                && item.propertyList(forType: type) as? [String] == [url.path]
        }
    }

    /// A tab changed between Source, Preview and Both, or its document gained or lost a preview.
    /// Only the strips are brought up to date; their controls are reused, so focus stays put.
    func tabViewModeChanged() {
        guard !isMutatingGroups else { return }
        // Without scrolling: the tab that was clicked must stay under the pointer.
        groupSurfaces.values.forEach { $0.strip.refresh(revealingActive: false) }
    }
    func visibilityChanged() { presentations.forEach { $0.visibilityChanged() } }
    @objc private func revalidateToolbar() { validateToolbar() }
    func validateToolbar() {
        for item in window?.toolbar?.items ?? [] { item.isEnabled = validateToolbarItem(item) }
        if let window { EditorToolbarAccessibility.apply(to: window) }
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        EditorToolbarCommand.allCases.map { NSToolbarItem.Identifier($0.rawValue) } + [
            EditorLayoutToolbarItem.identifier, .flexibleSpace, NSToolbarItem.Identifier("TextTank.Automations")
        ] + ((EditorServices.current?.runnerProvider()?.builds.isEmpty == false) ? BuildToolbar.identifiers : [])
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let commands: [EditorToolbarCommand] = [.workspace, .find, .split, .wrap, .preview]
        let builds = EditorServices.current?.runnerProvider()?.builds.isEmpty == false ? BuildToolbar.identifiers : []
        return commands.map(\.identifier) + [
            .flexibleSpace, EditorLayoutToolbarItem.identifier, NSToolbarItem.Identifier("TextTank.Automations")
        ] + builds
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        if let command = EditorToolbarCommand(rawValue: id.rawValue) { return command.makeItem() }
        if id == EditorLayoutToolbarItem.identifier { return EditorLayoutToolbarItem.make(commands: groupCommands) }
        if let runner = EditorServices.current?.runnerProvider(), let item = BuildToolbar.make(id, runner: runner) {
            return item
        }
        return id.rawValue == "TextTank.Automations" ? EditorServices.current?.automations?.makeToolbarItem() : nil
    }
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.action == EditorToolbarCommand.new.action || item.action == EditorToolbarCommand.open.action {
            return true
        }
        if item.itemIdentifier == EditorToolbarCommand.workspace.identifier {
            // Validation also runs during window construction. This window already knows its sidebar state.
            let waiting = sidebarAwaitsRoom && !isSidebarShown
            item.menuFormRepresentation?.state = isSidebarShown ? .on : (waiting ? .mixed : .off)
            item.toolTip = waiting ? WorkspaceBrowserController.awaitingRoomHelp : EditorToolbarCommand.workspace.scope
            return item.target != nil && !CompareCommandScope.blocksWorkspace && window?.attachedSheet == nil
        }
        if BuildToolbar.identifiers.contains(item.itemIdentifier) {
            guard let runner = EditorServices.current?.runnerProvider(), !runner.builds.isEmpty else { return false }
            if item.itemIdentifier == BuildToolbar.stop { return runner.canStopBuild && window?.attachedSheet == nil }
            if item.itemIdentifier == BuildToolbar.run { return runner.canRunBuild && window?.attachedSheet == nil }
            return window?.attachedSheet == nil
        }
        if item.itemIdentifier.rawValue == "TextTank.Automations" { return true }
        // The layout can be chosen with no document open; its menu items validate themselves.
        if item.itemIdentifier == EditorLayoutToolbarItem.identifier { return groupCommands.commandsAvailable }
        guard let active else {
            if item.itemIdentifier == EditorToolbarCommand.wrap.identifier {
                EditorToolbarCommand.updateWrapItem(item, wrapped: false)
            }
            if item.action == #selector(EditorWindowController.clone(_:)) {
                item.menuFormRepresentation?.state = .off
                if item.toolTip != EditorToolbarCommand.split.scope {
                    item.toolTip = EditorToolbarCommand.split.scope
                    item.image = NSImage(
                        systemSymbolName: EditorToolbarCommand.split.symbol, accessibilityDescription: item.toolTip)
                }
            }
            return false
        }
        if item.action == #selector(NSDocument.save(_:)), let doc = active.document as? TextDocument {
            return doc.validateMenuItem(NSMenuItem(title: item.label, action: item.action, keyEquivalent: ""))
        }
        return active.validateToolbarItem(item)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { active?.validateMenuItem(item) ?? false }
    func toolbarWillAddItem(_ notification: Notification) { scheduleSave() }
    func toolbarDidRemoveItem(_ notification: Notification) { scheduleSave() }
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            self.saveToolbarArrangement()
            self.validateToolbar()
        }
    }
    func saveToolbarArrangement() {
        guard !savingArrangement, let toolbar = window?.toolbar else { return }
        EditorToolbarPreferences.save(toolbar)
    }
    private func restoreToolbarArrangement() {
        guard let toolbar = window?.toolbar, let state = EditorToolbarPreferences.load() else { return }
        savingArrangement = true
        defer { savingArrangement = false }
        let allowed = Set(toolbarAllowedItemIdentifiers(toolbar))
        var seen = Set<NSToolbarItem.Identifier>()
        let ids = state.identifiers.map { NSToolbarItem.Identifier($0) }.filter {
            allowed.contains($0) && ($0 == .flexibleSpace || seen.insert($0).inserted)
        }
        while !toolbar.items.isEmpty { toolbar.removeItem(at: 0) }
        for (index, id) in ids.enumerated() { toolbar.insertItem(withItemIdentifier: id, at: index) }
        toolbar.displayMode = NSToolbar.DisplayMode(rawValue: state.displayMode) ?? .iconOnly
        toolbar.isVisible = state.visible
    }
    func refreshBuildToolbar() {
        guard let toolbar = window?.toolbar ?? focusModeToolbar, let runner = EditorServices.current?.runnerProvider()
        else { return }
        let available = !runner.builds.isEmpty
        let ids = BuildToolbar.identifiers
        let defaults =
            EditorToolbarPreferences.isolatedDefaults
            ?? (EditorToolbarPreferences.nativeAutosaveAllowed ? RuntimeEnvironment.legacyDefaults : nil)
        let hiddenKey = "TextTank.ToolbarHiddenBuildArrangement.v1"
        let offeredKey = "TextTank.ToolbarBuildControlsOffered.v1"
        if !available, buildControlsAvailable == true {
            let visible = toolbar.items.map { $0.itemIdentifier.rawValue }
            hiddenBuildArrangement = visible
            defaults?.set(visible, forKey: hiddenKey)
            for i in toolbar.items.indices.reversed() where ids.contains(toolbar.items[i].itemIdentifier) {
                toolbar.removeItem(at: i)
            }
        } else if available, buildControlsAvailable != true {
            let hidden = hiddenBuildArrangement ?? defaults?.stringArray(forKey: hiddenKey)
            if let hidden {
                // Place controls beside their former neighbours. Other items may have moved while builds were hidden.
                for i in toolbar.items.indices.reversed() where ids.contains(toolbar.items[i].itemIdentifier) {
                    toolbar.removeItem(at: i)
                }
                var next: NSToolbarItem.Identifier?
                for id in hidden.map({ NSToolbarItem.Identifier($0) }).reversed() {
                    if ids.contains(id) {
                        let index = toolbar.items.firstIndex { $0.itemIdentifier == next } ?? toolbar.items.count
                        toolbar.insertItem(withItemIdentifier: id, at: index)
                    }
                    if toolbar.items.contains(where: { $0.itemIdentifier == id }) { next = id }
                }
            } else if defaults?.bool(forKey: offeredKey) != true {
                for id in ids where !toolbar.items.contains(where: { $0.itemIdentifier == id }) {
                    toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count)
                }
            }
            defaults?.set(true, forKey: offeredKey)
            defaults?.removeObject(forKey: hiddenKey)
            hiddenBuildArrangement = nil
        }
        buildControlsAvailable = available
        if let picker = toolbar.items.first(where: { $0.itemIdentifier == BuildToolbar.picker }) as? NSMenuToolbarItem {
            BuildToolbar.update(picker, runner: runner)
        }
        validateToolbar()
    }
    func refreshAutomationToolbar() {
        guard let toolbar = window?.toolbar ?? focusModeToolbar, let automations = EditorServices.current?.automations
        else { return }
        for index in toolbar.items.indices.reversed()
        where toolbar.items[index].itemIdentifier.rawValue.hasPrefix("TextTank.Automation.") {
            toolbar.removeItem(at: index)
        }
        for case let item as NSMenuToolbarItem in toolbar.items
        where item.itemIdentifier.rawValue == "TextTank.Automations" { automations.refreshToolbarItem(item) }
        saveToolbarArrangement()
        validateToolbar()
    }
    deinit {
        precondition(Thread.isMainThread)
        MainActor.assumeIsolated {
            if let automationObserver { NotificationCenter.default.removeObserver(automationObserver) }
            sheetObservers.forEach(NotificationCenter.default.removeObserver)
            sidebarObservers.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }
}
