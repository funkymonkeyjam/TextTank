import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin

/// Runs a block on the main thread through the main run loop in the common modes, which include
/// modal panels and event tracking. Unlike the main dispatch queue, this still delivers while a
/// main-queue block or main-actor job is itself inside a nested modal run loop.
enum MainRunLoop {
    static func perform(_ block: @escaping @MainActor @Sendable () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { block() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

extension Notification.Name {
    static let textTankAutomationsDidChange = Notification.Name("TextTankAutomationsDidChange")
}

/// Remember how an unchecked optional was represented while a native checkbox is turned on.
/// Advanced JSON owns explicit values and can replace or remove individual workflows.
private struct AutomationCheckboxEdits {
    private var previouslyOmitted = Set<UUID>()

    mutating func value(_ enabled: Bool, replacing stored: Bool?, id: UUID) -> Bool? {
        guard enabled != (stored == true) else { return stored }
        if enabled {
            if stored == nil { previouslyOmitted.insert(id) } else { previouslyOmitted.remove(id) }
            return true
        }
        return previouslyOmitted.remove(id) == nil ? false : nil
    }

    mutating func remove(_ id: UUID) { previouslyOmitted.remove(id) }

    mutating func reconcile(_ library: AutomationLibrary, flag: KeyPath<AutomationDefinition, Bool?>) {
        previouslyOmitted.formIntersection(library.workflows.lazy.filter { $0[keyPath: flag] == true }.map(\.id))
    }
}

@MainActor final class AutomationController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    /// Independent isolated compositions must not share AppKit toolbar synchronization state.
    let toolbarFamilyIdentifier = UUID().uuidString
    private let editorProvider: () -> TTEditor?
    /// Called once each time a saved automation starts to run, before any prompt or change.
    var onInvocation: () -> Void = {}
    private let newDocument: @MainActor (String) -> Void
    private let storage: URL
    private var library = AutomationLibrary(workflows: [])
    private var storedFingerprint: String?
    var snippetManagerOpen: () -> Bool = { false }
    var transferStatus: (String) -> Void = { Announce.say($0) }
    var transferPanel = PortableToolPanels()
    var canStartTransfer: () -> Bool = { true }
    private(set) var publishingTools = false
    private(set) var fileReview: FileAutomationReview?
    weak var saveAllShortcutItem: NSMenuItem? { didSet { updateSaveAllShortcut() } }
    private func updateSaveAllShortcut() {
        let key = MenuShortcut.saveAll.key
        saveAllShortcutItem?.keyEquivalent = library.workflows.contains { $0.shortcut == key } ? "" : key
    }
    /// An existing library that could not be read. It is never overwritten; see `persistLibrary`.
    let loadState: StoreLoadState
    private var loadError: Error? {
        get { loadState.error }
        set { loadState.error = newValue }
    }
    /// A launch-time write failed, so the library in memory is not the file: either no library
    /// existed and the presets could not be written, or the retired factory automation could not
    /// be removed from the file. This does not block saving; the next save writes the library.
    private var installError: Error?
    private var installErrorReported = false
    private var busy = false {
        didSet {
            manager?.refresh()
            palette?.refresh()
        }
    }
    private var runControl: AutomationRunControl?
    var comparisonService: () -> CompareService? = { nil }
    var prepareTransformedPaste: (TTEditor) -> ((Bool) -> Void)? = { _ in nil }
    /// The pasteboard used for clipboard input and output. Checks substitute a private one.
    var pasteboard: NSPasteboard?
    private var activePasteboard: NSPasteboard? { pasteboard ?? RuntimeEnvironment.current.generalPasteboard() }
    /// Internal, not private, so that a check can hold an export open without EventKit.
    var exportInProgress = false {
        didSet {
            manager?.refresh()
            palette?.refresh()
        }
    }
    /// Says why an automation command cannot start while a Reminders export is running.
    private func requireNoExport() throws {
        if exportInProgress {
            throw AutomationError.invalid(
                "A Reminders export is in progress. Try again when it has finished. Nothing was changed.")
        }
    }
    /// The same for commands that do not throw. `busy` alone stays a silent guard: it is only
    /// set while one of this controller's own dialogs is open, which is itself the visible reason,
    /// and a second dialog must never be stacked on the first.
    private func idleOrExplain() -> Bool {
        guard !busy else { return false }
        do { try requireNoExport() } catch {
            showError(error)
            return false
        }
        return true
    }
    // The isolated fixture supplies a connector backed by its own journal and in-memory store.
    var makeReminderConnector: (URL) -> RemindersConnector = { RemindersConnector(storageURL: $0) }
    private var preparingSuggestions = false
    private var exportTask: Task<Void, Never>?
    private lazy var automationMenu: NSMenu = {
        let m = NSMenu(title: "Automations")
        m.delegate = self
        return m
    }()

    private let linkedOutputLimit: Int

    init(
        editorProvider: @escaping () -> TTEditor?, newDocument: @escaping @MainActor (String) -> Void,
        linkedOutputLimit: Int = AutomationDefinition.maximumTransformBytes
    ) {
        self.linkedOutputLimit = min(AutomationDefinition.maximumTransformBytes, max(0, linkedOutputLimit))
        self.editorProvider = editorProvider
        self.newDocument = newDocument
        storage = AppStorage.url(.automations)
        loadState = StoreLoadState(url: storage, displayName: "Saved automations")
        super.init()
        do {
            if let bytes = try AutomationLibrary.storedData(at: storage) {
                let existing = try AutomationLibrary.decodeLocal(bytes)
                storedFingerprint = WorkspaceStore.fingerprint(bytes)
                library = existing
                if let retired = existing.removingRetiredFactoryItems() {
                    // The retired factory automation is gone for this session whether or not the
                    // file can be rewritten now. A failed write leaves the file as it was and is
                    // not reported: Manage Automations, the next save and the next launch repeat it.
                    do { try persistLibrary(retired) } catch {
                        library = retired.preservingShortcutNames(from: existing)
                        installError = error
                        installErrorReported = true
                    }
                }
            } else {
                // Only the interactive manager installs the editable first-run presets.
                library = AutomationLibrary(workflows: AutomationDefinition.firstRunPresets)
                do { try persistLibrary(library) } catch { installError = error }
            }
        } catch { loadError = error }
    }
    /// Tries a failed launch-time write again. A failed first installation is reported once; a
    /// failed removal of the retired factory automation is not reported. Either way the session
    /// carries on with the automations held in memory.
    private func retryInstall() {
        guard installError != nil else { return }
        do { try persistLibrary(library) } catch {
            installError = error
            guard !installErrorReported else { return }
            installErrorReported = true
            showError(
                AutomationError.invalid(
                    "The starting automation could not be saved yet: \(error.localizedDescription)\nIt stays available until you quit, and the next change you save is written again."
                ))
        }
    }
    func menu() -> NSMenu {
        rebuild()
        return automationMenu
    }
    func menuNeedsUpdate(_ menu: NSMenu) { if menu === automationMenu { rebuild() } else { populateInvocations(menu) } }
    /// Fresh menus all dispatch by stable ID and resolve the currently saved definition at invocation.
    func contextMenu() -> NSMenu { invocationMenu(title: "Run Automation") }
    func makeToolbarItem() -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: .init("TextTank.Automations"))
        item.label = Strings.text("toolbar.automations", "Automations")
        item.paletteLabel = item.label
        let description = Strings.text("toolbar.automations.help", "Run a saved automation or manage automations.")
        item.image = NSImage(systemSymbolName: "bolt.circle", accessibilityDescription: description)
        item.toolTip = description
        refreshToolbarItem(item)
        return item
    }
    func refreshToolbarItem(_ item: NSMenuToolbarItem) {
        item.menu = invocationMenu(title: "Automations", launcher: true)
    }
    private func canInvoke(_ id: UUID) -> Bool { canInvoke(id, editor: editorProvider()) }
    private func canInvoke(_ id: UUID, editor: TTEditor?) -> Bool {
        guard !busy, !exportInProgress, let workflow = library.workflows.first(where: { $0.id == id }) else {
            return false
        }
        if (workflow.input == .document || workflow.input == .selection) && editor == nil { return false }
        if (workflow.output == .editor || workflow.output == .previewChanges)
            && (editor == nil || editor?.readOnly == true)
        {
            return false
        }
        return true
    }
    /// Every menu, shortcut, toolbar and palette resolves the current saved definition by UUID.
    func runSavedAutomation(id: UUID, pasteThrough: Bool = false) throws {
        guard !busy else { return }
        try requireNoExport()
        guard var workflow = library.workflows.first(where: { $0.id == id }) else {
            throw AutomationError.invalid("This automation no longer exists.")
        }
        let linked = workflow.hasLinks
        workflow = try workflow.expanded(in: library.workflows)
        busy = true
        defer { busy = false }
        let editor = editorProvider()
        let target = AutomationDocumentTarget(editor)
        var capturedPaste: String?
        if pasteThrough {
            guard let editor, !editor.readOnly, !editor.selectionIsRectangular, editor.selectionRanges.count == 1,
                let target, target.value != nil
            else { throw AutomationError.invalid("Paste Through requires one writable editor selection or caret.") }
            guard let board = activePasteboard, let text = Self.plainText(from: board), !text.isEmpty else {
                throw AutomationError.invalid("The clipboard contains no text to paste.")
            }
            capturedPaste = text
            workflow.input = .clipboard
            workflow.output = .editor
        }
        try run(workflow, target: target, capturedPaste: capturedPaste, linked: linked)
    }
    private func invocationMenu(title: String, launcher: Bool = false) -> NSMenu {
        let result = NSMenu(title: title)
        if launcher { result.identifier = .init("TextTank.AutomationLauncher") }
        result.delegate = self
        populateInvocations(result)
        return result
    }
    private final class PasteThroughMenu: NSMenu {
        var configureEditorAction: ((NSMenuItem) -> Void)?
    }
    func pasteThroughMenu(configureEditorAction: ((NSMenuItem) -> Void)? = nil) -> NSMenu {
        let menu = PasteThroughMenu(title: Strings.text("automation.paste_through", "Paste Through"))
        menu.configureEditorAction = configureEditorAction
        menu.identifier = .init("TextTank.PasteThrough")
        menu.delegate = self
        populateInvocations(menu)
        return menu
    }
    private func savedPasteChoice() throws -> UUID? {
        do {
            let bytes = try PrivateFileStore.read(AppStorage.url(.pasteThroughChoice), maximumBytes: 256)
            return try JSONDecoder().decode(UUID.self, from: bytes)
        } catch  where error.posixCode == .ENOENT { return nil }
    }
    private func rememberPasteChoice(_ id: UUID) {
        do {
            let previous = try savedPasteChoice()
            if previous == id { return }
            try PrivateFileStore.write(
                try JSONEncoder().encode(id), to: AppStorage.url(.pasteThroughChoice),
                maximumBytes: 256,
                beforeCommit: {
                    guard try self.savedPasteChoice() == previous else { throw CocoaError(.fileWriteUnknown) }
                }, requireMissing: previous == nil)
        } catch {
            EditorServices.current?.activePresentation?.showTransientStatus(
                "Pasted transformed text. The last Paste Through choice could not be saved.", seconds: 8)
        }
    }
    private func populateInvocations(_ menu: NSMenu) {
        menu.removeAllItems()
        let paste = menu.identifier?.rawValue == "TextTank.PasteThrough"
        if paste {
            menu.addItem(
                withTitle: MarkdownTablePasteStyle.withHeaders.rawValue,
                action: #selector(EditorWindowController.pasteAsMarkdownTable(_:)),
                keyEquivalent: "")
            menu.addItem(
                withTitle: MarkdownTablePasteStyle.withoutHeaders.rawValue,
                action: #selector(EditorWindowController.pasteAsMarkdownTableWithoutHeaders(_:)),
                keyEquivalent: "")
            for (title, action) in [
                (Strings.text("paste.web.title", "Paste Web Link"), #selector(EditorWindowController.pasteWebLink(_:))),
                (
                    Strings.text("paste.review.command", "Paste with a Preview…"),
                    #selector(EditorWindowController.pasteWithPreview(_:))
                )
            ] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                (menu as? PasteThroughMenu)?.configureEditorAction?(item)
                menu.addItem(item)
            }
        }
        let lastPaste = paste ? try? savedPasteChoice() : nil
        if menu.identifier?.rawValue == "TextTank.AutomationLauncher" {
            menu.addItem(withTitle: "Automations", action: nil, keyEquivalent: "")
        }
        for workflow in library.workflows.sorted(by: {
            ($0.pinToToolbar == true ? 0 : 1) < ($1.pinToToolbar == true ? 0 : 1)
        }) {
            let item = NSMenuItem(
                title: (workflow.pinToToolbar == true ? "★ " : "") + workflow.name,
                action: paste ? #selector(pasteAction(_:)) : #selector(runAction(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = workflow.id.uuidString
            if paste { item.state = lastPaste == workflow.id ? .on : .off }
            menu.addItem(item)
        }
        let manage = NSMenuItem(title: "Manage Automations…", action: #selector(manageAction), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)
    }
    var commandDiscovery: (() -> Void)?
    func paletteWorkflow(_ item: NSMenuItem) -> AutomationDefinition? {
        guard item.action == #selector(runAction(_:)), let id = item.representedObject as? String else { return nil }
        return library.workflows.first { $0.id.uuidString == id }
    }
    private var palette: ChoicePanel?
    @MainActor @objc func showPalette() {
        if let palette {
            palette.form.window.makeKeyAndOrderFront(nil)
            return
        }
        guard idleOrExplain() else { return }
        guard !library.workflows.isEmpty else {
            manage()
            return
        }
        let panel = ChoicePanel(
            title: "Run Automation", identifier: "automation.palette", action: "Run",
            filterLabel: "Filter automations by name")
        palette = panel
        panel.retainController(self)
        var watches: [NSObjectProtocol] = []
        panel.onClose = { [weak self] in
            for token in watches { NotificationCenter.default.removeObserver(token) }
            watches.removeAll()
            self?.palette = nil
        }
        for name in [Notification.Name.TTEditorStateDidChange, .TTEditorWillRetire] {
            watches.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                    [weak panel] _ in
                    precondition(Thread.isMainThread)
                    MainActor.assumeIsolated {
                        MainRunLoop.perform { [weak panel] in panel?.refresh() }
                    }
                })
        }
        panel.rows = { [weak self] in self?.library.workflows.map { .init(id: $0.id.uuidString, title: $0.name) } ?? []
        }
        panel.canChoose = { [weak self, weak panel] in
            guard let self, let text = panel?.selectedID, let id = UUID(uuidString: text) else { return false }
            return self.canInvoke(id, editor: self.editorProvider())
        }
        panel.choose = { [weak self] id in
            guard let self, !self.busy, !self.exportInProgress else { throw FormFailure.busy }
            guard let savedID = UUID(uuidString: id) else { throw FormFailure.changed }
            try self.runSavedAutomation(id: savedID)
            return true
        }
        panel.show()
    }
    private func rebuild() {
        updateSaveAllShortcut()
        automationMenu.removeAllItems()
        let workflows = NSMenuItem(title: "Run Automation…", action: #selector(showPalette), keyEquivalent: "")
        workflows.target = self
        automationMenu.addItem(workflows)
        let manage = NSMenuItem(title: "Manage Automations…", action: #selector(manageAction), keyEquivalent: "")
        manage.target = self
        automationMenu.addItem(manage)
        for (title, action) in [
            (Strings.text("portable.import", "Import Snippets and Automations…"), #selector(importTools)),
            (Strings.text("portable.export", "Export Snippets and Automations…"), #selector(exportTools)),
            (Strings.text("automation.files", "Review Many Files…"), #selector(reviewManyFiles(_:)))
        ] {
            let command = NSMenuItem(title: title, action: action, keyEquivalent: "")
            command.target = self
            automationMenu.addItem(command)
        }
        let tasks = NSMenuItem(
            title: "Send Unchecked Markdown Tasks to Reminders…", action: #selector(sendMarkdownTasks),
            keyEquivalent: "")
        tasks.target = self
        automationMenu.addItem(tasks)
        let read = NSMenuItem(
            title: Strings.text("reminders.import.command", "Import a Reminders List…"),
            action: #selector(importReminders), keyEquivalent: "")
        read.target = self
        automationMenu.addItem(read)
        let suggestions = NSMenuItem(
            title: preparingSuggestions
                ? Strings.text("reminders.suggestions.stop", "Stop Suggesting Tasks")
                : Strings.text("reminders.suggestions.menu", "Suggest Tasks from Selection…"),
            action: preparingSuggestions ? #selector(stopSuggestingTasks) : #selector(suggestTasks), keyEquivalent: "")
        suggestions.target = self
        automationMenu.addItem(suggestions)
        let history = NSMenuItem(
            title: "Review Reminder Export History…", action: #selector(reminderHistory), keyEquivalent: "")
        history.target = self
        automationMenu.addItem(history)
        let restore = NSMenuItem(
            title: "Restore Default Automations…", action: #selector(restoreDefaultsAction), keyEquivalent: "")
        restore.target = self
        automationMenu.addItem(restore)
        if !library.workflows.isEmpty { automationMenu.addItem(.separator()) }
        for workflow in library.workflows {
            let item = NSMenuItem(
                title: workflow.name, action: #selector(runAction(_:)), keyEquivalent: workflow.shortcut ?? "")
            item.keyEquivalentModifierMask = [.command, .option]
            item.target = self
            item.representedObject = workflow.id.uuidString
            automationMenu.addItem(item)
        }
    }
    /// The one menu entry for the palette, with its shortcut (Shift-Command-P). The menu bar
    /// lists it in Help, beside the system's own command search.
    func paletteMenuItem() -> NSMenuItem {
        let palette = NSMenuItem(
            title: commandDiscovery == nil
                ? Strings.text("palette.automationMenu", "Automation Palette…")
                : Strings.text("palette.menu", "Command Palette…"),
            action: #selector(paletteAction), keyEquivalent: "P")
        palette.target = self
        return palette
    }
    @MainActor @objc private func manageAction() { manage() }
    @MainActor @objc private func paletteAction() {
        if let commandDiscovery { commandDiscovery() } else { showPalette() }
    }
    @objc private func restoreDefaultsAction() { restoreDefaultAutomations() }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(importReminders) { return importParent != nil }
        if menuItem.action == #selector(reviewManyFiles(_:)) {
            return transferParent != nil && fileReview == nil
        }
        if menuItem.action == #selector(importTools) || menuItem.action == #selector(exportTools) {
            return transferParent != nil
        }
        if menuItem.action == #selector(stopSuggestingTasks) { return preparingSuggestions }
        if menuItem.action == #selector(suggestTasks) { return suggestionEditor != nil }
        if menuItem.action == #selector(sendMarkdownTasks) { return taskEditor != nil }
        if menuItem.action == #selector(restoreDefaultsAction) { return !busy && !exportInProgress }
        if menuItem.action == #selector(pasteAction(_:)) {
            guard !busy, !exportInProgress, let editor = editorProvider(), !editor.readOnly,
                !editor.selectionIsRectangular, editor.selectionRanges.count == 1,
                EditorLifetime.document(for: editor) != nil,
                let raw = menuItem.representedObject as? String, let id = UUID(uuidString: raw)
            else { return false }
            return library.workflows.contains { $0.id == id }
        }
        if menuItem.action == #selector(runAction(_:)) {
            guard let value = menuItem.representedObject as? String, let id = UUID(uuidString: value) else {
                return false
            }
            return canInvoke(id)
        }
        return true
    }
    // DS-20–26, 41–45, 70–74, 90–97, 100–101, 107. Transfer saved tools only.
    private var transferParent: NSWindow? {
        guard canStartTransfer(), !busy, !exportInProgress, manager == nil, !snippetManagerOpen(),
            let parent = editorProvider()?.window, parent.isVisible, parent.attachedSheet == nil
        else { return nil }
        return parent
    }

    // DS-107. Pin the in-memory library for this review. No normal automation
    // invocation, editor mutation, clipboard read or configured output dispatch.
    @objc private func reviewManyFiles(_ sender: Any?) {
        guard let parent = transferParent, fileReview == nil else { return }
        if let error = loadError ?? installError {
            showError(error)
            return
        }
        busy = true
        let review = FileAutomationReview(
            rules: library.workflows, openFiles: { protectedDocumentURLs() },
            stillCurrent: { [weak self, weak parent] rule in
                guard let self, let parent, parent.isVisible, self.canStartTransfer(),
                    self.fileReview != nil, !self.exportInProgress,
                    let current = self.library.workflows.first(where: { $0.id == rule.id })
                else { return false }
                // Swift String equality folds normalization differences. A literal
                // replacement must preserve the exact spelling that was reviewed.
                guard let pinned = try? SavedConfiguration.bytes(rule) else { return false }
                return (try? SavedConfiguration.bytes(current)) == pinned
            },
            onClose: { [weak self] in
                self?.fileReview = nil
                self?.busy = false
            })
        fileReview = review
        review.show(from: parent)
    }

    private(set) var reminderImport: ReminderImport?
    var openChecklist: (String) -> Void = { ReminderImport.openDraft($0) }
    private var importParent: NSWindow? {
        guard let editor = editorProvider(), EditorLifetime.isOpen(editor), !CompareCommandScope.blocksWorkspace,
            NSApp.modalWindow == nil
        else { return nil }
        return transferParent
    }

    @objc private func importReminders() {
        guard let parent = importParent, let editor = editorProvider() else { return }
        let revision = editor.revision
        let make = makeReminderConnector
        let folder = AppStorage.url(.reminders, under: storage.deletingLastPathComponent())
        busy = true
        let review = ReminderImport(
            begin: { ReminderListReader(connector: make(folder)) },
            current: { [weak self, weak parent, weak editor] in
                guard let self, let parent, let editor else { return false }
                return parent.isVisible && self.canStartTransfer() && self.editorProvider() === editor
                    && editor.window === parent && EditorLifetime.isOpen(editor) && editor.revision == revision
                    && !CompareCommandScope.blocksWorkspace && NSApp.modalWindow == nil
            },
            draft: openChecklist)
        reminderImport = review
        review.show(from: parent) { [weak self] in
            self?.reminderImport = nil
            self?.busy = false
        }
    }

    @objc private func importTools() { transfer(importing: true) }
    @objc private func exportTools() { transfer(importing: false) }

    private func transfer(importing: Bool) {
        guard let parent = transferParent else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try loadState.requireWritable()
                if let installError { throw installError }
                guard let fingerprint = storedFingerprint else { throw PortableToolStore.changed }
                let source = importing ? await transferPanel.choose(parent, true) : nil
                if importing && source == nil { return }
                let path = storage
                let job = Task.detached {
                    try PortableToolStore(storage: path, fingerprint: fingerprint, source: source)
                }
                let store = try await PortableToolPanels.prepare(job, parent: parent)
                guard canStartTransfer(), parent.isVisible, parent.attachedSheet == nil, !snippetManagerOpen() else {
                    return
                }
                let review = PortableToolsReview(rows: store.rows, importing: importing)
                guard let included = await review.present(parent: parent), !included.isEmpty, parent.isVisible else {
                    return
                }
                guard canStartTransfer(), !snippetManagerOpen() else { throw FormFailure.busy }
                let destination = importing ? nil : await transferPanel.choose(parent, false)
                if !importing && destination == nil { return }
                guard canStartTransfer(), parent.isVisible else { return }
                publishingTools = true
                defer { publishingTools = false }
                if importing {
                    let settings = EditorServices.current?.settings
                    settings?.replacementSnippets.publishing = true
                    defer {
                        settings?.replacementSnippets.publishing = false
                        settings?.refreshReplacementSnippets()
                    }
                    if let (updated, digest) = try await Task.detached(operation: { try store.add(included) }).value {
                        adoptLibrary(updated, fingerprint: digest)
                    }
                    transferStatus(
                        Strings.text(
                            "portable.added",
                            "Added the selected copies. Review them in Manage Snippets or Manage Automations."))
                } else if let url = destination {
                    try await Task.detached { try store.export(included, to: url) }.value
                    transferStatus(Strings.text("portable.exported", "Exported the selected snippets or automations."))
                }
            } catch is CancellationError { return } catch { showError(error) }
        }
    }

    private var manager: LibraryManager?

    /// Editing a name via keyboard or accessibility focus need not select the table row first.
    @objc private func beginAutomationRename(_ notification: Notification) {
        guard let manager, let field = notification.object as? NSTextField, field.delegate === manager,
            let raw = field.identifier?.rawValue, let id = UUID(uuidString: raw), manager.selectedID != id
        else { return }
        manager.reveal(id)
    }
    private var advancedAction: (() -> Void)?
    @MainActor func manage() {
        if let manager {
            manager.form.window.makeKeyAndOrderFront(nil)
            return
        }
        guard idleOrExplain() else { return }
        do {
            guard try StoreRecovery.ensureWritable(loadState) else { return }
            retryInstall()
            var working = library
            let baseline = try library.managerSnapshot()
            let panel = LibraryManager(title: "Manage Automations", identifier: "automation.manager") {
                (try? working.managerSnapshot()) != baseline
            }
            manager = panel
            panel.retainController(self)
            NotificationCenter.default.addObserver(
                self, selector: #selector(beginAutomationRename(_:)),
                name: NSControl.textDidBeginEditingNotification, object: nil)
            panel.onClose = { [weak self] in
                guard let self else { return }
                NotificationCenter.default.removeObserver(
                    self, name: NSControl.textDidBeginEditingNotification, object: nil)
                self.advancedAction = nil
                self.manager = nil
            }
            panel.rows = { working.workflows.map { .init(id: $0.id, name: $0.name) } }
            panel.canEdit = { [weak self] in self.map { !$0.busy && !$0.exportInProgress } ?? false }
            // DS-44, DS-70–73. Keep affected workflows visible while selecting a name,
            // including before inline rename. No extra modal step or new command.
            let review = makeTextView(height: 76)
            review.editor.identifier = .init("automation.dependencies")
            review.editor.isEditable = false
            review.editor.isSelectable = true
            review.editor.writingToolsBehavior = .none
            review.editor.setAccessibilityLabel(
                Strings.text("rules.affected", "Automations affected by changes to these rules"))
            review.editor.font = .preferredFont(forTextStyle: .body)
            panel.form.add(review.scroll)
            // Preserve normal table navigation and the manager's existing key loop.
            panel.form.window.localKeyDown = { [weak panel, weak text = review.editor] event in
                guard event.keyCode == 48, let panel, let text, !text.isHiddenOrHasHiddenAncestor else { return false }
                let window = panel.form.window
                let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if window.firstResponder === panel.table, flags.isEmpty { return window.makeFirstResponder(text) }
                if window.firstResponder === text, flags == .shift { return window.makeFirstResponder(panel.table) }
                return false
            }
            review.scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
            let showAffected: (UUID?) -> Void = { [weak panel] id in
                let affected = id.map { working.affected(by: $0) } ?? []
                review.scroll.isHidden = affected.isEmpty
                panel?.form.window.contentMinSize.height = affected.isEmpty ? 360 : 480
                let text = affected.isEmpty ? "" : working.dependencyText(affected)
                guard !review.editor.string.utf8.elementsEqual(text.utf8) else { return }
                review.editor.string = text
                review.editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
                if !affected.isEmpty {
                    Announce.say(
                        Strings.text("rules.review", "Review affected automations before editing."), from: review.editor
                    )
                }
            }
            panel.rename = { id, name in
                if let i = working.workflows.firstIndex(where: { $0.id == id }) { working.workflows[i].name = name }
            }
            let originalIDs = Set(library.workflows.map(\.id))
            var favoriteEdits = AutomationCheckboxEdits()
            var previewEdits = AutomationCheckboxEdits()
            var confirmedEmpty: Data?
            panel.save = { [weak self, weak panel] in
                guard let self, let panel, !self.busy, !self.exportInProgress else { throw FormFailure.busy }
                for definition in working.workflows {
                    do { try definition.validate() } catch {
                        panel.reveal(definition.id)
                        throw error
                    }
                }
                try working.validate()
                try self.checkShortcutCollisions(working)
                guard try self.library.managerSnapshot() == baseline else { throw FormFailure.changed }
                let empty = working.workflows.filter { !originalIDs.contains($0.id) && $0.steps.isEmpty }
                let emptyBytes = try SavedConfiguration.bytes(empty)
                if !empty.isEmpty && confirmedEmpty != emptyBytes {
                    let confirm = TTAlert()
                    confirm.messageText =
                        empty.count == 1 ? "Save an automation with no rules?" : "Save automations with no rules?"
                    confirm.informativeText =
                        "These automations will pass text through unchanged until rules are added. Saving never runs them."
                    confirm.addButton(withTitle: "Save Without Rules").identifier = NSUserInterfaceItemIdentifier(
                        "automation.settings.saveEmpty")
                    confirm.addButton(withTitle: "Cancel", role: .cancel)
                    confirm.beginSheetModal(for: panel.form.window) { response in
                        guard response == .alertFirstButtonReturn else { return }
                        confirmedEmpty = emptyBytes
                        panel.refresh()
                        panel.saveChanges()
                    }
                    return false
                }
                guard try StoreRecovery.ensureWritable(self.loadState) else { return false }
                guard try self.library.managerSnapshot() == baseline else { throw FormFailure.changed }
                let changed = try working.managerSnapshot() != baseline
                if changed || self.installError != nil || !FileManager.default.fileExists(atPath: self.storage.path) {
                    try self.persistLibrary(working)
                }
                return true
            }
            func settings(_ initial: AutomationDefinition, creating: Bool) {
                let pendingBaseline = try? working.managerSnapshot()
                self.editSettings(of: initial, creating: creating, parent: panel.form.window) { candidate in
                    guard let pendingBaseline else { throw FormFailure.changed }
                    guard try working.managerSnapshot() == pendingBaseline else { throw FormFailure.changed }
                    var updated = working
                    let index: Int
                    if let existing = updated.workflows.firstIndex(where: { $0.id == candidate.id }) {
                        index = existing
                        updated.workflows[index] = candidate
                    } else if creating {
                        index = updated.workflows.count
                        updated.workflows.append(candidate)
                    } else {
                        throw FormFailure.changed
                    }
                    try updated.validate()
                    try self.checkShortcutCollisions(updated)
                    updated.workflows[index].pinToToolbar = favoriteEdits.value(
                        candidate.pinToToolbar == true, replacing: initial.pinToToolbar, id: initial.id)
                    updated.workflows[index].previewBeforeApply = previewEdits.value(
                        candidate.previewBeforeApply == true, replacing: initial.previewBeforeApply, id: initial.id)
                    working = updated
                    panel.reload(select: candidate.id)
                }
            }
            panel.action("Add…", identifier: "automation.create") {
                settings(
                    AutomationDefinition(
                        id: UUID(), name: "My Automation", input: .document, steps: [], output: .editor,
                        pinToToolbar: false), creating: true)
            }
            panel.action("Edit…", identifier: "automation.edit", needsSelection: true) { [weak panel] in
                guard let id = panel?.selectedID, let definition = working.workflows.first(where: { $0.id == id })
                else { return }
                settings(definition, creating: false)
            }
            panel.action("Edit Rules…", identifier: "automation.rules", needsSelection: true) {
                [weak self, weak panel] in
                guard let self, let panel, let id = panel.selectedID,
                    let definition = working.workflows.first(where: { $0.id == id })
                else { return }
                let pendingBaseline = try? working.managerSnapshot()
                AutomationStepEditor.present(
                    definition, savedWorkflows: working.workflows, parent: panel.form.window,
                    cases: working.ruleTests[id.uuidString] ?? [], comparisonService: self.comparisonService(),
                    availableBytes: working.availableTestBytes(for: id)
                ) { revised, cases in
                    guard let revised, panel.form.window.isVisible else { return }
                    do {
                        guard let pendingBaseline else { throw FormFailure.changed }
                        guard try working.managerSnapshot() == pendingBaseline else { throw FormFailure.changed }
                        guard let index = working.workflows.firstIndex(where: { $0.id == id }) else {
                            throw FormFailure.changed
                        }
                        working.workflows[index].steps = revised.steps
                        working.workflows[index].name = revised.name
                        working.ruleTests[id.uuidString] = cases.isEmpty ? nil : cases
                        panel.reload(select: id)
                    } catch { panel.form.showValidation(error) }
                }
            }
            panel.action("Duplicate", identifier: "automation.duplicate", needsSelection: true) { [weak panel] in
                guard let panel, let id = panel.selectedID, var copy = working.workflows.first(where: { $0.id == id })
                else { return }
                copy.id = UUID()
                copy.shortcut = nil
                working.workflows.append(copy)
                panel.reload(select: copy.id)
            }
            panel.action("Delete…", identifier: "automation.delete", needsSelection: true) { [weak panel] in
                guard let panel, let selected = panel.selectedID else { return }
                guard working.affected(by: selected).isEmpty else {
                    showAffected(selected)
                    panel.form.showValidation(
                        AutomationError.invalid(
                            "Other automations reuse these rules. Remove the links before deleting this automation."),
                        field: review.editor)
                    return
                }
                panel.confirmDelete { id in
                    working.workflows.removeAll { $0.id == id }
                    working.ruleTests.removeValue(forKey: id.uuidString)
                    favoriteEdits.remove(id)
                    previewEdits.remove(id)
                }
            }
            let favoriteButton = panel.action(
                Strings.text("automation.favorite", "Favorite"), identifier: "automation.favorite", needsSelection: true
            ) { [weak panel] in
                guard let panel, let id = panel.selectedID, let i = working.workflows.firstIndex(where: { $0.id == id })
                else { return }
                let enabled = working.workflows[i].pinToToolbar != true
                working.workflows[i].pinToToolbar = favoriteEdits.value(
                    enabled, replacing: working.workflows[i].pinToToolbar, id: id)
                panel.reload(select: id)
            }
            favoriteButton.setButtonType(.switch)
            favoriteButton.setAccessibilityLabel("Favorite selected automation")
            favoriteButton.cell?.setAccessibilityLabel("Favorite selected automation")
            favoriteButton.setAccessibilityHelp(AutomationDefinition.favoriteHelp)
            favoriteButton.toolTip = AutomationDefinition.favoriteHelp
            panel.onSelection = { [weak panel] id in
                if review.editor.toolTip != nil { panel?.form.clearValidation() }
                showAffected(id)
                favoriteButton.state =
                    working.workflows.first(where: { $0.id == id })?.pinToToolbar == true ? .on : .off
            }
            advancedAction = { [weak self, weak panel] in
                guard let self, let panel, panel.canEdit(), panel.form.window.attachedSheet == nil else { return }
                do {
                    try JSONLibraryEditor.edit(
                        working,
                        configuration: .init(
                            title: "Advanced Automation Configuration", information: AutomationDefinition.advancedHelp,
                            accessibilityLabel: "Automation library JSON", exportName: "TextTank-Automations.json",
                            identifier: "automation.json", size: NSSize(width: 650, height: 330),
                            reference: .init(
                                text: working.dependencyReference + AutomationDefinition.ruleKindReference,
                                accessibilityLabel: "Rule kinds reference", height: 96),
                            extraTitle: "Insert Example", extraIdentifier: "automation.json.example",
                            saveTitle: "Use Changes"),
                        panels: self.jsonFilePanels, parent: panel.form.window, current: { working },
                        read: { try AutomationFileInput.readData($0, limit: AutomationLibrary.maximumBytes) },
                        extraAction: { proposed in
                            var copy = proposed
                            copy.workflows.append(AutomationDefinition.insertableExample())
                            return copy
                        },
                        save: { proposed in
                            guard try self.library.managerSnapshot() == baseline else { throw FormFailure.changed }
                            try self.checkShortcutCollisions(proposed)
                            let retained = Set(proposed.workflows.map { $0.id.uuidString })
                            guard working.ruleTests.keys.allSatisfy(retained.contains) else {
                                throw AutomationError.invalid(
                                    "This would remove an automation with local tests. Delete it in Manage Automations first, or keep the original automation in the configuration."
                                )
                            }
                            favoriteEdits.reconcile(proposed, flag: \.pinToToolbar)
                            previewEdits.reconcile(proposed, flag: \.previewBeforeApply)
                            var revised = proposed
                            revised.ruleTests = working.ruleTests
                            working = revised
                            panel.reload()
                        })
                    panel.refresh()
                } catch { panel.form.showValidation(error) }
            }
            panel.secondaryAction("Advanced JSON…", identifier: "automation.json") { [weak self] in
                self?.manageAdvanced()
            }
            panel.show()
        } catch { showError(error) }
    }
    private func editSettings(
        of initial: AutomationDefinition, creating: Bool, parent: NSWindow,
        accept: @escaping (AutomationDefinition) throws -> Void
    ) {
        let form = FormPanel(
            title: creating ? "New Automation" : "Edit Automation", identifier: "automation.settings",
            size: NSSize(width: 680, height: 510))
        form.window.contentMinSize = NSSize(width: 600, height: 440)
        form.note(
            "Use Changes returns to the manager. Choose Save in the manager to save the library. Editor changes can be undone; external outputs still require explicit invocation."
        )
        let name = NSTextField(string: initial.name)
        name.identifier = NSUserInterfaceItemIdentifier("automation.settings.name")
        let shortcut = NSTextField(string: initial.shortcut ?? "")
        shortcut.identifier = NSUserInterfaceItemIdentifier("automation.settings.shortcut")
        shortcut.placeholderString = "Lowercase letter for Command-Option; blank for none"
        let input = NSPopUpButton(), output = NSPopUpButton()
        ControlPresentation.populate(
            input,
            choices: [AutomationDefinition.Input.document, .selection, .clipboard, .file].map {
                ($0.rawValue, $0.displayName)
            }, selected: initial.input.rawValue)
        ControlPresentation.populate(
            output, choices: AutomationDefinition.Output.allCases.map { ($0.rawValue, $0.displayName) },
            selected: initial.output.rawValue)
        let preview = NSButton(checkboxWithTitle: "Preview before applying", target: nil, action: nil)
        preview.state = initial.previewBeforeApply == true ? .on : .off
        preview.setAccessibilityLabel("Preview this automation before applying")
        preview.cell?.setAccessibilityLabel("Preview this automation before applying")
        let favorite = NSButton(
            checkboxWithTitle: Strings.text("automation.favorite", "Favorite"), target: nil, action: nil)
        favorite.state = initial.pinToToolbar == true ? .on : .off
        favorite.setAccessibilityLabel("Favorite automation")
        favorite.cell?.setAccessibilityLabel("Favorite automation")
        favorite.setAccessibilityHelp(AutomationDefinition.favoriteHelp)
        favorite.toolTip = AutomationDefinition.favoriteHelp
        form.add(
            settingsView(
                rows: [("Name", name), ("Input", input), ("Output", output), ("Shortcut", shortcut)],
                options: [preview, favorite]))
        form.button("Use Changes", identifier: "automation.settings.save") {
            guard form.commitEditing() else { return }
            var field: NSView? = name
            do {
                var candidate = initial
                candidate.name = name.stringValue
                candidate.shortcut = nil
                try candidate.validate()
                field = shortcut
                candidate.shortcut =
                    shortcut.stringValue.isEmpty ? (initial.shortcut == "" ? "" : nil) : shortcut.stringValue
                if let value = ControlPresentation.selectedID(input).flatMap(AutomationDefinition.Input.init(rawValue:))
                {
                    candidate.input = value
                }
                if let value = ControlPresentation.selectedID(output).flatMap(
                    AutomationDefinition.Output.init(rawValue:))
                {
                    candidate.output = value
                }
                candidate.previewBeforeApply = preview.state == .on
                candidate.pinToToolbar = favorite.state == .on
                try candidate.validate()
                try accept(candidate)
                form.close()
            } catch { form.showValidation(error, field: error is FormFailure ? nil : field) }
        }
        form.button("Cancel", identifier: "automation.settings.cancel", cancel: true) { form.close() }
        form.window.initialFirstResponder = name
        form.show(parent: parent)
    }
    /// Adds fresh copies of the automations a new installation starts with, under new identifiers.
    /// Nothing already saved is replaced, including edited copies of the same presets.
    func restoreDefaultAutomations() {
        guard idleOrExplain() else { return }
        do { guard try StoreRecovery.ensureWritable(loadState) else { return } } catch {
            showError(error)
            return
        }
        busy = true
        defer { busy = false }
        let presets = AutomationDefinition.firstRunPresets
        let confirm = TTAlert()
        let names = presets.map { "‘\($0.name)’" }
        // Whole sentences for one and for several (DS-83, DS-84).
        if names.count == 1 {
            confirm.messageText = "Add the default automation?"
            confirm.informativeText =
                "This adds a new copy of \(names[0]) as it ships with this version. Your saved automations are kept as they are, including any you edited or renamed."
        } else {
            confirm.messageText = "Add the default automations?"
            confirm.informativeText =
                "This adds new copies of \(names.joined(separator: " and ")) as they ship with this version. Your saved automations are kept as they are, including any you edited or renamed."
        }
        confirm.addButton(withTitle: names.count == 1 ? "Add Default" : "Add Defaults").identifier =
            NSUserInterfaceItemIdentifier("automation.restore.confirm")
        confirm.addButton(withTitle: "Cancel", role: .cancel)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        do {
            var proposed = library
            proposed.workflows += presets.map { preset in
                var copy = preset
                copy.id = UUID()
                copy.shortcut = nil
                copy.destinationID = nil
                return copy
            }
            try checkShortcutCollisions(proposed)
            try persistLibrary(proposed)
        } catch { showError(error) }
    }
    private func settingsView(rows: [(String, NSView)], options: [NSView]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for (title, control) in rows {
            let label = NSTextField(labelWithString: title)
            ControlPresentation.label("Automation " + title.lowercased(), control: control, caption: label)
            label.translatesAutoresizingMaskIntoConstraints = false
            control.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 110).isActive = true
            control.widthAnchor.constraint(equalToConstant: 420).isActive = true
            let row = NSStackView(views: [label, control])
            row.spacing = 10
            stack.addArrangedSubview(row)
        }
        for option in options { stack.addArrangedSubview(option) }
        stack.frame = NSRect(x: 0, y: 0, width: 550, height: CGFloat(rows.count * 34 + options.count * 28))
        return stack
    }
    var jsonFilePanels = JSONLibraryEditor.FilePanels.standard
    @MainActor func manageAdvanced() {
        if manager == nil { manage() }
        guard let manager, manager.canEdit(), manager.form.window.attachedSheet == nil else { return }
        advancedAction?()
    }
    /// Shared private persistence for edited workflows and explicitly selected destinations.
    func persistLibrary(_ proposed: AutomationLibrary) throws {
        try loadState.requireWritable() // Never overwrite an unreadable existing library.
        let assigned = Set(library.workflows.compactMap(\.shortcut))
        if proposed.workflows.contains(where: { $0.shortcut.map { !assigned.contains($0) } ?? false }) {
            try checkShortcutCollisions(proposed)
        }
        let local = proposed.preservingShortcutNames(from: library)
        let data = try local.localBytes()
        let directory = storage.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw AutomationError.invalid("Automation storage must be a regular directory.")
            }
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if FileManager.default.fileExists(atPath: storage.path) {
            // attributesOfItem performs a fresh lstat; URL resource values may be cached
            // across an externally replaced path and must not authorize the write.
            let attributes = try FileManager.default.attributesOfItem(atPath: storage.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw AutomationError.invalid("Automation storage must be a regular file.")
            }
        }
        // Share the importer's directory lock. A competing manager must never undo an import.
        try PortableToolStore.withLock(at: storage) {
            try PrivateFileStore.write(
                data, to: storage, maximumBytes: AutomationLibrary.maximumBytes, temporaryPrefix: ".automations-",
                beforeCommit: {
                    guard
                        try AutomationLibrary.storedData(at: self.storage).map(WorkspaceStore.fingerprint)
                            == self.storedFingerprint
                    else { throw PortableToolStore.changed }
                }, requireMissing: storedFingerprint == nil)
        }
        adoptLibrary(local, fingerprint: WorkspaceStore.fingerprint(data))
    }

    private func adoptLibrary(_ local: AutomationLibrary, fingerprint: String) {
        storedFingerprint = fingerprint
        installError = nil
        library = local
        rebuild()
        NotificationCenter.default.post(name: .textTankAutomationsDidChange, object: self)
        palette?.refresh()
    }
    private func checkShortcutCollisions(_ proposed: AutomationLibrary) throws {
        func existing(_ menu: NSMenu) -> Set<String> {
            if menu === automationMenu { return [] }
            var keys = Set<String>()
            for item in menu.items {
                if item === saveAllShortcutItem { continue }
                if item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift]) == [
                    .command, .option
                ] {
                    keys.insert(item.keyEquivalent)
                }
                if let submenu = item.submenu { keys.formUnion(existing(submenu)) }
            }
            return keys
        }
        let keys = NSApp.mainMenu.map(existing) ?? []
        for workflow in proposed.workflows {
            // No shortcut, however it is stored, collides with nothing.
            if let key = workflow.shortcut, !key.isEmpty, keys.contains(key) {
                throw AutomationError.invalid(
                    "Command-Option-\(key.uppercased()) is already assigned to an application command.")
            }
        }
    }
    @objc private func runAction(_ sender: NSMenuItem) {
        guard let identifier = sender.representedObject as? String, let id = UUID(uuidString: identifier) else {
            return
        }
        do { try runSavedAutomation(id: id) } catch { showError(error) }
    }
    @objc private func pasteAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        do { try runSavedAutomation(id: id, pasteThrough: true) } catch { showError(error) }
    }
    private func run(
        _ workflow: AutomationDefinition, target: AutomationDocumentTarget?, capturedPaste: String?,
        linked: Bool
    )
        throws
    {
        if capturedPaste == nil { onInvocation() }
        if workflow.input == .document && target == nil {
            throw AutomationError.invalid("This automation requires an open editor document.")
        }
        if workflow.input == .selection || workflow.output == .editor || workflow.output == .previewChanges {
            guard let target else { throw AutomationError.invalid("This automation requires an open editor document.") }
            if workflow.output == .editor || workflow.output == .previewChanges { try target.requireWritable() }
            guard target.selections.count == 1 || (workflow.input == .selection && workflow.output == .editor) else {
                throw AutomationError.invalid(
                    "Multiple selections require selection input and editor output. Other outputs are not changed.")
            }
        }
        // Freeze all source bytes before parameter prompts, progress and preview.
        let selectionInputs = workflow.input == .selection ? try target?.selectionTexts() : nil
        guard
            let resolved = try workflow.resolvingParameters(
                linked: linked,
                { index, label, initial in
                    let alert = TTAlert()
                    alert.messageText = "\(workflow.name) — Step \(index + 1)"
                    alert.informativeText = label
                    alert.addButton(withTitle: "Continue")
                    alert.addButton(withTitle: "Cancel", role: .cancel)
                    let field = NSTextField(string: initial)
                    field.frame = NSRect(x: 0, y: 0, width: 500, height: 28)
                    alert.accessoryView = field
                    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
                    alert.window.makeFirstResponder(nil)
                    return field.stringValue
                })
        else { return }
        // One work budget across selections. Do not charge time spent reading a preview.
        var remaining: TimeInterval? = linked ? 10 : nil
        func transform(_ text: String) throws -> String {
            let started = ProcessInfo.processInfo.systemUptime
            let result = try transformWithProgress(resolved, input: text, deadline: remaining.map { started + $0 })
            if let budget = remaining { remaining = budget - (ProcessInfo.processInfo.systemUptime - started) }
            return result
        }
        var capacity = linkedOutputLimit
        if workflow.input == .selection, workflow.output == .editor, let target,
            let selectionInputs, selectionInputs.count > 1
        {
            var outputs: [String] = []
            for (index, text) in selectionInputs.enumerated() {
                var output = try transform(text)
                if workflow.previewBeforeApply == true {
                    let alert = TTAlert()
                    alert.messageText = "\(workflow.name) — Selection \(index + 1) of \(selectionInputs.count)"
                    alert.informativeText =
                        "All selections apply together after every preview is accepted. Cancel preserves the entire editor."
                    alert.addButton(withTitle: "Accept")
                    alert.addButton(withTitle: "Cancel", role: .cancel)
                    let preview = makeTextView(height: 250)
                    preview.editor.setAccessibilityLabel("Automation output preview")
                    preview.editor.string = output
                    alert.accessoryView = preview.scroll
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    output = preview.editor.string
                }
                if linked { try AutomationDefinition.chargeLinkedOutput(output, remaining: &capacity) }
                outputs.append(output)
            }
            try target.apply(outputs, wholeDocument: false, operationName: workflow.name)
            return
        }
        let input: String
        switch workflow.input {
        case .selection:
            guard let selection = selectionInputs?.first else {
                throw AutomationError.invalid("Select text before running this automation.")
            }
            input = selection
        case .document:
            guard let target else { throw AutomationError.invalid("This automation requires an open editor document.") }
            input = target.text
        case .file:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            // File input explicitly accepts valid UTF-8 only; never guess or replace invalid bytes.
            input = try AutomationFileInput.read(url)
        case .clipboard:
            guard let value = capturedPaste ?? activePasteboard.flatMap(Self.plainText(from:)) else {
                throw AutomationError.invalid("The clipboard does not contain supported text.")
            }
            input = value
        }
        var output = try transform(input)
        let reviewChanges = workflow.output == .previewChanges
        if reviewChanges {
            guard let target else { throw AutomationError.invalid("Preview as Changes requires an open document.") }
            if try openChangePreview(workflow, output: output, target: target) { return }
        }
        if workflow.previewBeforeApply == true || reviewChanges {
            let alert = TTAlert()
            alert.messageText = workflow.name
            if workflow.output == .editor || reviewChanges {
                let format =
                    workflow.input == .document
                    ? Strings.text(
                        "automation.preview.document",
                        "Input: %@. Replace the entire captured document. Edit the preview; delete rows you do not want. Apply commits it. Cancel makes no changes. You can turn this preview off in Manage Automations."
                    )
                    : Strings.text(
                        "automation.preview.selection",
                        "Input: %@. Replace the captured selection. Edit the preview; delete rows you do not want. Apply commits it. Cancel makes no changes. You can turn this preview off in Manage Automations."
                    )
                alert.informativeText = String(format: format, workflow.input.displayName)
                if reviewChanges {
                    let scope = workflow.input == .document ? "the entire captured document" : "the captured selection"
                    alert.informativeText =
                        "Preview as Changes supports up to \(SizePolicy.describe(SizePolicy.standard.reviewText)) per side. Edit this output before applying it to "
                        + scope + ", or cancel to keep the document unchanged."
                }
            } else {
                alert.informativeText = String(
                    format: Strings.text(
                        "automation.preview.output",
                        "Input: %@. Output: %@. Edit the preview; delete rows you do not want. Apply commits it. Cancel makes no changes. You can turn this preview off in Manage Automations."
                    ), workflow.input.displayName, workflow.output.displayName)
            }
            alert.addButton(withTitle: "Apply")
            alert.addButton(withTitle: "Cancel", role: .cancel)
            let preview = makeTextView(height: 350)
            preview.editor.setAccessibilityLabel("Automation output preview")
            preview.editor.string = output
            alert.accessoryView = preview.scroll
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            output = preview.editor.string
        }
        if linked { try AutomationDefinition.chargeLinkedOutput(output, remaining: &capacity) }
        func revalidateSource() throws {
            guard workflow.input == .document || workflow.input == .selection else { return }
            guard let target else {
                throw AutomationError.invalid("The original source closed. The result was discarded.")
            }
            try target.validateSource(checkSelection: workflow.input == .selection)
        }
        try revalidateSource()
        switch workflow.output {
        case .previewChanges, .editor:
            guard let target else {
                throw AutomationError.invalid("The original document closed. Nothing was replaced.")
            }
            if capturedPaste != nil {
                guard !output.isEmpty else { return }
                let finish = try prepareTransformedPaste(target.resolve())
                do { try target.apply([output], wholeDocument: false, operationName: workflow.name) } catch {
                    finish?(false)
                    throw error
                }
                finish?(true)
                rememberPasteChoice(workflow.id)
            } else {
                try target.apply([output], wholeDocument: workflow.input == .document, operationName: workflow.name)
            }
        case .clipboard:
            guard let board = activePasteboard else {
                throw AutomationError.invalid("Clipboard access is unavailable for this isolated support directory.")
            }
            board.clearContents()
            guard board.setString(output, forType: .string) else {
                throw AutomationError.invalid("The clipboard could not be updated.")
            }
        case .newDocument: newDocument(output)
        case .reminders:
            beginReminderExport(output, workflow: workflow, validate: revalidateSource)
        case .file:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Automation-output.txt"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try revalidateSource()
            try Data(output.utf8).write(to: url, options: .atomic)
        }
    }
    /// Returns false when the size limit requires the ordinary editable output preview.
    private func openChangePreview(
        _ workflow: AutomationDefinition, output: String, target: AutomationDocumentTarget
    ) throws -> Bool {
        let editor = try target.resolve(checkSelection: workflow.input != .document)
        guard !editor.readOnly, target.value != nil, let service = comparisonService() else {
            throw AutomationError.invalid("The captured document is unavailable for comparison.")
        }
        let length = Int(editor.byteLength)
        let range: Range<Int>
        if workflow.input == .document {
            range = 0..<length
        } else {
            guard target.selections.count == 1, let selected = target.selections.first else {
                throw AutomationError.invalid("Choose one selection or caret for Preview as Changes.")
            }
            range = min(selected.anchorByte, selected.caretByte)..<max(selected.anchorByte, selected.caretByte)
            guard range.lowerBound >= 0, range.upperBound <= length else { throw ReviewRejection.invalidRange }
        }
        let limit = ReviewDiffPolicy.default.maximumInputBytes
        guard length <= limit, length - range.count + output.utf8.count <= limit else { return false }
        let original = try CompareDocumentInput(editor, inputScope: .review)
        var bytes = original.capture.snapshot.bytes
        bytes.replaceSubrange(range, with: output.utf8)
        let result = try TextSnapshot(
            bytes: bytes, source: .freeText(UUID()), label: workflow.name + " — Output",
            format: original.capture.snapshot.format)
        Task { [weak self] in
            do {
                _ = try await service.open(
                    original: .document(original), modified: .automationResult(result),
                    destination: .original)
            } catch { self?.showError(error) }
        }
        return true
    }
    private var runPanel: NSPanel?
    /// Cancel ends the modal itself. The worker is only asked to stop, because sorting, splitting
    /// and joining cannot be interrupted; it holds a copy of the text and nothing of the editor.
    @objc private func cancelTransform() {
        guard let runControl else { return }
        runControl.cancel()
        if let runPanel, NSApp.modalWindow === runPanel { NSApp.stopModal() }
    }
    /// One-shot worker result for the synchronous 0.2-second fast path. Every read/write is
    /// protected by this lock; UI/modal result ownership stays in TransformProgress.
    private final class TransformOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<String, Error>?
        func set(_ value: Result<String, Error>) {
            lock.lock()
            result = value
            lock.unlock()
        }
        func get() -> Result<String, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }
    /// Progress controls, created only when a run outlasts the short wait. Main thread only.
    /// The worker's blocks hold this box and can outlive the run, so the references are weak:
    /// the panel and its views are owned by the run and released on the main thread.
    @MainActor private final class TransformProgress {
        var result: Result<String, Error>?
        weak var panel: NSPanel?
        weak var bar: NSProgressIndicator?
        weak var status: NSTextField?
    }
    /// Every run goes to a worker with a run control, whatever the size of its input. The main
    /// thread waits briefly, so an ordinary cleanup still completes in the same event with no
    /// panel and no run-loop turn. A run that takes longer gets the modal panel and its Cancel.
    private func transformWithProgress(_ workflow: AutomationDefinition, input: String, deadline: TimeInterval?) throws
        -> String
    {
        let control = AutomationRunControl(deadline: deadline)
        runControl = control
        defer {
            runControl = nil
            runPanel = nil
        }
        let outcome = TransformOutcome(), finished = DispatchSemaphore(value: 0), ui = TransformProgress()
        // Progress and completion are delivered through the run loop, not the main queue, so they
        // arrive even when this run was itself started from a main-queue block.
        let deliverProgress: @MainActor @Sendable (Int, Int) -> Void = { completed, total in
            ui.bar?.doubleValue = Double(completed)
            ui.status?.stringValue = "Processing step \(min(completed+1,total)) of \(total)…"
        }
        let deliverResult: @MainActor @Sendable (Result<String, Error>) -> Void = { result in
            // The modal path publishes its actor-owned result before stopping the same run-loop turn.
            ui.result = result
            if let panel = ui.panel, NSApp.modalWindow === panel { NSApp.stopModal() }
        }
        control.onProgress = { completed, total in
            MainRunLoop.perform { deliverProgress(completed, total) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try workflow.transform(input, control: control) }
            // The locked handoff is only for the existing synchronous wait/setup fast path.
            outcome.set(result)
            finished.signal()
            MainRunLoop.perform { deliverResult(result) }
        }
        if finished.wait(timeout: .now() + 0.2) == .success, let result = outcome.get() { return try result.get() }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 130), styleMask: [.titled], backing: .buffered,
            defer: false)
        panel.title = workflow.name
        let status = NSTextField(labelWithString: "Processing captured text…")
        status.frame = NSRect(x: 20, y: 85, width: 380, height: 24)
        let progress = NSProgressIndicator(frame: NSRect(x: 20, y: 60, width: 380, height: 18))
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = Double(max(1, workflow.steps.count))
        progress.setAccessibilityLabel("Automation progress")
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelTransform))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: 290, y: 15, width: 110, height: 30)
        cancel.identifier = NSUserInterfaceItemIdentifier("automation.transform.cancel")
        cancel.keyEquivalent = "\u{1b}"
        panel.contentView?.addSubview(status)
        panel.contentView?.addSubview(progress)
        panel.contentView?.addSubview(cancel)
        ui.panel = panel
        ui.bar = progress
        ui.status = status
        runPanel = panel
        panel.center()
        // A worker that finished during the wait or the setup has its stop block queued for the
        // modal run loop; skipping the modal when the result is already here saves a flash.
        if let result = outcome.get() {
            ui.result = result
        } else {
            NSApp.runModal(for: panel)
        }
        panel.orderOut(nil)
        // Cancel wins over a result that arrived at the same moment.
        try control.checkCancellation()
        guard let result = ui.result else {
            control.cancel()
            throw AutomationError.invalid("Automation cancelled. Nothing was changed.")
        }
        return try result.get()
    }
    var taskSourceFocused: () -> Bool = { true }
    private var taskEditor: TTEditor? {
        guard !busy, !exportInProgress, taskSourceFocused(), let editor = editorProvider(),
            EditorLifetime.isOpen(editor), editor.selectionCount == 1, !editor.selectionIsRectangular,
            editor.byteLength > 0, editor.window?.attachedSheet == nil
        else { return nil }
        return editor
    }

    private var suggestionEditor: TTEditor? {
        guard let editor = taskEditor, editor.window?.firstResponder === editor.rotorTextView,
            editor.selectionStart < editor.selectionEnd,
            (editor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
        else { return nil }
        return editor
    }

    @objc private func stopSuggestingTasks() {
        guard preparingSuggestions else { return }
        exportTask?.cancel()
    }

    @objc private func suggestTasks() {
        guard let editor = suggestionEditor, let window = editor.window else { return }
        let selection = editor.selectionStart..<editor.selectionEnd
        guard editor.byteLength <= ReminderTasks.maximumBytes,
            selection.count <= ProseTasks.maximumSelectionBytes
        else {
            showError(
                AutomationError.invalid(
                    "Select up to 64 KiB of meeting notes in a document up to \(SizePolicy.describe(ReminderTasks.maximumBytes))."
                ))
            return
        }
        guard let target = AutomationDocumentTarget(editor) else { return }
        let file = EditorLifetime.document(for: editor)?.diskURL
        let source = target.text
        let name = target.name.isEmpty ? "Document" : target.name
        reviewReminders(
            workflow: nil, parent: window, file: file, scope: "\(name) — Selection • Suggested Tasks",
            suggestions: true,
            validate: { [weak editor, weak self] in
                guard let editor, let self, self.editorProvider() === editor, EditorLifetime.isOpen(editor),
                    editor.window === window, window.firstResponder === editor.rotorTextView, self.taskSourceFocused(),
                    !self.busy,
                    editor.selectionCount == 1, !editor.selectionIsRectangular,
                    (editor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true,
                    EditorLifetime.document(for: editor)?.diskURL == file
                else { throw FormFailure.documentChanged }
                try target.validateSource(checkSelection: true)
            }
        ) {
            let worker = Task.detached(priority: .userInitiated) {
                try ProseTasks.extract(source, selection: selection)
            }
            let items = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            return items.map { ReminderReview.Draft(title: $0.title, line: $0.line, sourceSentence: $0.sentence) }
        }
    }

    @objc private func sendMarkdownTasks() {
        guard let editor = taskEditor, let window = editor.window else { return }
        guard editor.byteLength <= ReminderTasks.maximumBytes else {
            showError(
                AutomationError.invalid(
                    "To review tasks, use a document up to \(SizePolicy.describe(ReminderTasks.maximumBytes))."))
            return
        }
        guard let target = AutomationDocumentTarget(editor), let range = target.selections.first else { return }
        let file = EditorLifetime.document(for: editor)?.diskURL
        let selection = editor.selectionStart..<editor.selectionEnd
        let choice = TTAlert()
        choice.messageText = "Which unchecked Markdown tasks do you want to review?"
        choice.informativeText =
            "Review the first line of each task before choosing a Reminders list. Your document stays unchanged."
        enum Scope: String {
            case selection = "Selection", section = "Current Section", document = "Entire Document", cancel = "Cancel"
        }
        let scopes: [Scope] =
            selection.isEmpty ? [.section, .document, .cancel] : [.selection, .section, .document, .cancel]
        for scope in scopes { choice.addButton(withTitle: scope.rawValue, role: scope == .cancel ? .cancel : .action) }
        guard let scope = choice.choice(scopes), scope != .cancel, !exportInProgress, !busy else { return }
        let selected = scope == .selection ? selection : nil
        let section = scope == .section ? range.caretByte : nil
        let source = target.text
        reviewReminders(
            workflow: nil, parent: window, file: file, scope: "\(target.name) — \(scope.rawValue)",
            validate: { [weak editor, weak self] in
                guard let editor, self?.editorProvider() === editor, EditorLifetime.isOpen(editor),
                    editor.window === window,
                    EditorLifetime.document(for: editor)?.diskURL == file
                else { throw FormFailure.documentChanged }
                try target.validateSource(checkSelection: true)
            }
        ) {
            try await Task.detached(priority: .userInitiated) {
                try ReminderTasks.extract(source, selection: selected, sectionAt: section).map {
                    ReminderReview.Draft(title: $0.title, line: $0.line)
                }
            }.value
        }
    }

    private func beginReminderExport(
        _ text: String, workflow: AutomationDefinition, validate: @escaping () throws -> Void
    ) {
        reviewReminders(
            workflow: workflow, parent: editorProvider()?.window, file: nil, scope: workflow.name, validate: validate
        ) {
            try await Task.detached(priority: .userInitiated) {
                var drafts = [ReminderReview.Draft]()
                var start = text.startIndex
                while start < text.endIndex {
                    let end = text[start...].firstIndex(where: { $0.isNewline }) ?? text.endIndex
                    let line = text[start..<end]
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                        guard drafts.count < 10000 else { throw ReminderConnectorError.tooManyRows(limit: 10000) }
                        drafts.append(.init(title: String(line)))
                    }
                    if end == text.endIndex { break }
                    start = text.index(after: end)
                }
                return drafts
            }.value
        }
    }

    static func reminderDestinationAlert(
        writable: [ReminderDestination], count: Int, saved: String?, suggestions: Bool
    ) -> (alert: TTAlert, choice: NSPopUpButton, send: NSApplication.ModalResponse) {
        let alert = TTAlert()
        alert.messageText = String(
            format: count == 1
                ? Strings.text("reminders.list.one", "Choose a List for %@ Reminder")
                : Strings.text("reminders.list.other", "Choose a List for %@ Reminders"),
            Strings.number(count))
        alert.informativeText = Strings.text(
            "reminders.list.note",
            "Review previous exports to this list before sending. Send saves the selected titles and details in Export History on this Mac."
        )
        if suggestions {
            // Preserve the deliberate action and keyboard order for suggested tasks.
            alert.addButton(withTitle: "Cancel", role: .cancel)
        }
        alert.addButton(withTitle: Strings.text("reminders.list.review", "Review Export…"))
        if !suggestions { alert.addButton(withTitle: "Cancel", role: .cancel) }
        let choice = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 650, height: 28), pullsDown: false)
        choice.setAccessibilityLabel("Reminders destination list")
        // NSPopUpButton drops duplicate titles. Group the rendered label, since even
        // different account and list pairs can produce the same visible text.
        let labels = writable.map { "\($0.title) — \($0.source)" }
        let totals = Dictionary(labels.map { ($0, 1) }, uniquingKeysWith: +)
        var ordinals: [String: Int] = [:]
        var reserved = Set(labels)
        for (label, destination) in zip(labels, writable) {
            var title = label
            if let total = totals[label], total > 1 {
                ordinals[label, default: 0] += 1
                title += " (\(ordinals[label, default: 0]) of \(total) with this name)"
                // An actual list name can already contain the distinguishing suffix.
                while !reserved.insert(title).inserted { title += " •" }
            }
            choice.addItem(withTitle: title)
            choice.lastItem?.representedObject = destination.id
        }
        alert.keyboardOrder = [choice] + (suggestions ? Array(alert.buttons.reversed()) : alert.buttons)
        if suggestions || saved == nil {
            // A newly imported workflow must never inherit the first writable list.
            choice.select(nil)
        } else if let saved, let index = writable.firstIndex(where: { $0.id.utf8.elementsEqual(saved.utf8) }) {
            choice.selectItem(at: index)
        } else if saved != nil {
            alert.informativeText +=
                " The previously saved list is unavailable. Explicitly choose a new destination."
            choice.select(nil)
        }
        alert.accessoryView = choice
        return (alert, choice, suggestions ? .alertSecondButtonReturn : .alertFirstButtonReturn)
    }

    private func reviewReminders(
        workflow: AutomationDefinition?, parent: NSWindow?, file: URL?, scope: String,
        suggestions: Bool = false, validate: @escaping () throws -> Void,
        prepare: @escaping () async throws -> [ReminderReview.Draft]
    ) {
        guard !exportInProgress else { return }
        exportInProgress = true // Acquire before scheduling, so double-clicks cannot queue two exports.
        preparingSuggestions = suggestions
        exportTask = Task { @MainActor in
            defer {
                self.preparingSuggestions = false
                self.exportInProgress = false
                self.exportTask = nil
            }
            do {
                try Task.checkCancellation()
                try validate()
                let drafts = try await prepare()
                try Task.checkCancellation()
                self.preparingSuggestions = false
                try validate()
                guard !drafts.isEmpty else {
                    if suggestions {
                        throw AutomationError.invalid(
                            Strings.text(
                                "reminders.suggestions.empty",
                                "No suggested tasks found. Select complete English requests or commitments, like “Please send the notes.”"
                            )
                        )
                    }
                    throw AutomationError.invalid(
                        workflow == nil
                            ? "No unchecked tasks were found. Include the checkbox and its first line, or choose a different scope."
                            : "There are no nonblank reminder rows to send.")
                }
                try Task.checkCancellation()
                guard workflow != nil || self.taskSourceFocused() else { throw FormFailure.documentChanged }
                guard let reviewed = await ReminderReview(drafts, file: file).present(parent: parent, scope: scope)
                else { return }
                try validate()
                try Task.checkCancellation()
                let rows = reviewed.map(\.title)
                let details = reviewed.map(\.details)
                let connector = self.makeReminderConnector(
                    AppStorage.url(.reminders, under: self.storage.deletingLastPathComponent()))
                try await connector.requestAccess()
                try Task.checkCancellation()
                try validate()
                let destinations = try connector.destinations()
                let writable = destinations.filter { $0.writable }
                guard !writable.isEmpty else {
                    throw AutomationError.invalid("No writable Reminders lists are available.")
                }
                let (alert, choice, review) = Self.reminderDestinationAlert(
                    writable: writable, count: rows.count, saved: workflow?.destinationID, suggestions: suggestions)
                repeat {
                    guard alert.runModal() == review else { return }
                    if choice.selectedItem == nil {
                        alert.showValidation(
                            AutomationError.invalid("Choose a writable list before sending."), field: choice)
                    }
                } while choice.selectedItem == nil
                guard let item = choice.selectedItem, let destinationID = item.representedObject as? String,
                    let destination = writable.first(where: { $0.id.utf8.elementsEqual(destinationID.utf8) })
                else { return }
                try validate()
                let history = try await self.checkHistory(
                    connector, parent: parent, rows: rows, details: details, destinationID: destinationID)
                try Task.checkCancellation()
                try validate()
                // Pass the picker's disambiguated account/list label. Each checkmark refers to
                // an occurrence in this immutable array, even when two payloads are identical.
                let sheet = PreviousExportReview(
                    rows: rows, details: details, history: history, destination: item.title)
                guard let included = await sheet.present(parent: parent), !included.isEmpty else { return }
                try Task.checkCancellation()
                try validate()
                let progress = self.exportProgressPanel(total: included.count, checking: true, source: parent)
                defer { progress.finish() }
                let batch = try await connector.export(
                    rows: included.map { rows[$0] }, destinationID: destinationID, batchID: UUID(),
                    details: included.map { details[$0] }, reviewedDestination: destination,
                    reviewedHistory: history,
                    validateReview: {
                        try validate()
                        // Persist the list only after explicit Send and the locked history check.
                        if let workflow {
                            guard let index = self.library.workflows.firstIndex(where: { $0.id == workflow.id }),
                                self.library.workflows[index] == workflow
                            else { throw FormFailure.changed }
                            var proposed = self.library
                            proposed.workflows[index].destinationID = destinationID
                            try self.persistLibrary(proposed)
                        }
                        // From this point cancellation may leave a resumable journal.
                        progress.update(0, included.count)
                    }, progress: progress.update)
                self.showReminderResults(batch, quietOnSuccess: true)
            } catch is CancellationError {
                return
            } catch  where self.preparingSuggestions && Task.isCancelled {
                return
            } catch ReminderConnectorError.journalFailed(let batch, let underlying) {
                self.showReminderResults(batch, header: Self.journalFailureHeader(underlying))
            } catch { self.showError(error) }
        }
    }
    @objc private func cancelExport() { exportTask?.cancel() }
    // DS-100, DS-107. Avoid flashing a progress panel for small histories. A slow
    // scan can be stopped without moving keyboard focus away from the reviewed source.
    private func checkHistory(
        _ connector: RemindersConnector, parent: NSWindow?, rows: [String], details: [ReminderDetails?],
        destinationID: String
    ) async throws -> ReminderExportHistory {
        var finish: (() -> Void)?
        let display = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(200))
            try Task.checkCancellation()
            finish = self.exportProgressPanel(total: rows.count, checking: true, source: parent).finish
        }
        defer {
            display.cancel()
            finish?()
        }
        return try await connector.reviewHistory(rows: rows, details: details, destinationID: destinationID)
    }

    // The source must retain focus during validation. A non-key panel cannot
    // receive its own Escape equivalent while events go to the source window.
    static func monitorHistoryEscape(panel: NSPanel, source: NSWindow?, stop: @escaping () -> Void) -> () -> Void {
        var token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak panel, weak source] event in
            guard event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                let source, event.window === source, source.attachedSheet == nil, NSApp.modalWindow == nil,
                panel?.isVisible == true
            else { return event }
            stop()
            return nil
        }
        return {
            if let monitor = token {
                NSEvent.removeMonitor(monitor)
                token = nil
            }
        }
    }

    private func exportProgressPanel(total: Int, checking: Bool = false, source: NSWindow? = nil) -> (
        finish: () -> Void, update: (Int, Int) -> Void
    ) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 130), styleMask: [.titled], backing: .buffered,
            defer: false)
        panel.title =
            checking ? Strings.text("reminders.check.title", "Checking Export History") : "Sending to Reminders"
        let label = NSTextField(labelWithString: "Preparing \(total) items…")
        if checking {
            label.stringValue = Strings.text("reminders.check.note", "Checking previous attempts for this list…")
        }
        label.frame = NSRect(x: 20, y: 85, width: 400, height: 24)
        let indicator = NSProgressIndicator(frame: NSRect(x: 20, y: 60, width: 400, height: 16))
        indicator.isIndeterminate = checking
        if checking { indicator.startAnimation(nil) }
        indicator.maxValue = Double(total)
        let cancel = NSButton(title: "Stop Sending", target: self, action: #selector(cancelExport))
        // The panel has only this button; Escape presses it.
        cancel.keyEquivalent = "\u{1b}"
        cancel.identifier = NSUserInterfaceItemIdentifier("automation.export.stop")
        if checking { cancel.title = Strings.text("reminders.check.stop", "Stop Checking") }
        cancel.frame = NSRect(x: 280, y: 15, width: 140, height: 30)
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(indicator)
        panel.contentView?.addSubview(cancel)
        panel.center()
        let removeMonitor: () -> Void
        if checking {
            removeMonitor = Self.monitorHistoryEscape(panel: panel, source: source ?? NSApp.keyWindow) {
                [weak self] in self?.cancelExport()
            }
            panel.orderFront(nil)
        } else {
            removeMonitor = {}
            panel.makeKeyAndOrderFront(nil)
        }
        return (
            {
                removeMonitor()
                panel.orderOut(nil)
            },
            { completed, total in
                if indicator.isIndeterminate {
                    removeMonitor()
                    indicator.stopAnimation(nil)
                    indicator.isIndeterminate = false
                    panel.title = "Sending to Reminders"
                    cancel.title = "Stop Sending"
                    panel.makeKeyAndOrderFront(nil)
                }
                label.stringValue = "Processed \(completed) of \(total). Sent items remain in Reminders."
                indicator.doubleValue = Double(completed)
            }
        )
    }
    nonisolated static func overlapsExport(rows: [String], destinationID: String, batches: [ReminderBatch]) -> Bool {
        let titles = Set(rows)
        return batches.contains { batch in
            batch.destinationID == destinationID
                && batch.rows.contains {
                    ($0.status == .confirmed || $0.status == .uncertain) && titles.contains($0.title)
                }
        }
    }

    /// The batches Clear Confirmed History removes: those with nothing left to resume or reconcile.
    nonisolated static func clearableBatches(_ batches: [ReminderBatch]) -> [ReminderBatch] {
        batches.filter { !$0.rows.isEmpty && $0.rows.allSatisfy { $0.status == .confirmed } }
    }
    /// Export History rows, newest first.
    nonisolated static func historyOrder(_ batches: [ReminderBatch]) -> [ReminderBatch] {
        batches.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }
    /// File names of unreadable journals with the reason for each, at most ten, then a count.
    nonisolated static func issueSummary(_ issues: [ReminderJournalIssue]) -> String {
        let lines = issues.prefix(10).map { "\($0.url.lastPathComponent): \($0.message)" }
        return (lines + (issues.count > 10 ? ["and \(issues.count - 10) more"] : [])).joined(separator: "\n")
    }
    nonisolated static func journalFailureHeader(_ underlying: Error) -> String {
        if underlying is PublishedFileSyncFailure {
            return
                "Sending stopped. \(underlying.localizedDescription) The list below shows the outcome held in memory. Export History may already show the updated result. Check Reminders before sending again."
        }
        return
            "The export journal could not be updated (\(underlying.localizedDescription)), so sending stopped. The list below is the outcome held in memory. Export History may show the last attempted item as uncertain, even if it was saved, and may be unavailable until the journal folder can be written again. Check Reminders before sending any of these items again."
    }
    /// Told about an export in which every item was confirmed. The app shows it in the document
    /// window's status line; it is always announced.
    var onQuietExportResult: (String) -> Void = { _ in }
    @MainActor private func showReminderResults(
        _ batch: ReminderBatch, header: String? = nil, quietOnSuccess: Bool = false
    ) {
        // Routine success is not an alert: the items are in Reminders and there is nothing to decide.
        if quietOnSuccess, header == nil, !batch.rows.isEmpty, batch.rows.allSatisfy({ $0.status == .confirmed }) {
            let count = batch.rows.count
            let message =
                "Added \(count) \(count == 1 ? "item" : "items") to “\(batch.destinationTitle)” in Reminders. Editor Undo does not remove them."
            Announce.say(message)
            onQuietExportResult(message)
            return
        }
        let alert = TTAlert()
        alert.messageText = header == nil ? "Reminder Export Results" : "Reminder Export Results (journal not updated)"
        alert.informativeText =
            (header.map { $0 + "\n\n" } ?? "")
            + "Confirmed items are not resent. Uncertain items require inspection in Reminders and are never automatically retried. Failed and unsent pending items remain available in Export History. Resume retries those items only. Editor Undo does not affect reminders."
        let text = makeTextView(height: 300)
        text.editor.isEditable = false
        text.editor.string =
            "List: \(batch.destinationTitle) — \(batch.destinationSource)\n\n"
            + batch.rows.map(Self.reminderDescription).joined(separator: "\n")
        alert.accessoryView = text.scroll
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }
    static func reminderDescription(_ row: ReminderRow) -> String {
        var parts = ["[\(row.status.rawValue)] \(row.title)"]
        if let fields = row.details {
            if let due = fields.due, let day = due.date {
                let zone = due.timeZone ?? due.calendar?.timeZone ?? .current
                let style = Date.FormatStyle(
                    date: .abbreviated, time: due.hour == nil ? .omitted : .shortened,
                    calendar: Calendar(identifier: .gregorian), timeZone: zone)
                parts.append(day.formatted(style) + (due.hour == nil ? "" : " (\(zone.identifier))"))
            }
            if let priority = [1: "High", 5: "Medium", 9: "Low"][fields.priority] {
                parts.append("\(priority) priority")
            }
            if let notes = fields.notes { parts.append("Notes: \(notes)") }
            if let link = fields.link { parts.append(link.absoluteString) }
        }
        if let message = row.message { parts.append(message) }
        return parts.joined(separator: " — ")
    }

    static func resumeWarning(_ batch: ReminderBatch, batches: [ReminderBatch], issues: [ReminderJournalIssue])
        -> String?
    {
        let titles = batch.rows.filter { $0.status == .pending || $0.status == .failed }.map(\.title)
        if overlapsExport(
            rows: titles, destinationID: batch.destinationID, batches: batches.filter { $0.id != batch.id })
        {
            return
                "Another export may already have added some of these titles. Check Reminders before resuming to avoid duplicates."
        }
        return issues.isEmpty ? nil : "Some records can’t be read. Check Reminders before resuming to avoid duplicates."
    }

    private func confirmResume(_ batch: ReminderBatch, batches: [ReminderBatch], issues: [ReminderJournalIssue]) -> Bool
    {
        let unsent = batch.rows.filter { $0.status == .pending || $0.status == .failed }
        guard !unsent.isEmpty else {
            showReminderResults(batch)
            return false
        }
        let alert = TTAlert()
        alert.messageText = unsent.count == 1 ? "Resume 1 unsent reminder?" : "Resume \(unsent.count) unsent reminders?"
        alert.informativeText =
            "Send to \(batch.destinationTitle) — \(batch.destinationSource). Links disclose local paths. Editor Undo can’t remove these reminders."
        if let warning = Self.resumeWarning(batch, batches: batches, issues: issues) {
            alert.informativeText += "\n\n" + warning
        }
        let text = makeTextView(height: 260)
        text.editor.isEditable = false
        text.editor.setAccessibilityLabel("Unsent reminders and details")
        text.editor.string = unsent.map(Self.reminderDescription).joined(separator: "\n")
        alert.accessoryView = text.scroll
        alert.addButton(withTitle: "Cancel", role: .cancel)
        alert.addButton(withTitle: "Resume Sending")
        return alert.run() == .button(1)
    }

    @objc private func reminderHistory() {
        guard idleOrExplain() else { return }
        exportInProgress = true
        exportTask = Task { @MainActor in
            defer {
                self.exportInProgress = false
                self.exportTask = nil
            }
            do {
                let connector = self.makeReminderConnector(
                    AppStorage.url(.reminders, under: self.storage.deletingLastPathComponent()))
                let history = try connector.scanBatches()
                let batches = Self.historyOrder(history.batches)
                guard !batches.isEmpty || !history.issues.isEmpty else {
                    throw AutomationError.invalid("There are no recorded reminder exports.")
                }
                let unreadable =
                    history.issues.isEmpty
                    ? ""
                    : "\n\nThese files in the ReminderExports folder could not be read and are left unchanged:\n"
                        + Self.issueSummary(history.issues)
                let alert = TTAlert()
                alert.messageText = "Reminder Export History"
                guard !batches.isEmpty else {
                    alert.informativeText = "No recorded export could be read." + unreadable
                    alert.addButton(withTitle: "OK")
                    _ = alert.runModal()
                    return
                }
                alert.informativeText =
                    "Choose a recorded batch to inspect its durable per-item results. Reading this history does not request system access."
                    + unreadable
                alert.addButton(withTitle: "Review")
                alert.addButton(withTitle: "Cancel", role: .cancel)
                alert.addButton(withTitle: "Request Access and Resume Unsent")
                let clearable = Self.clearableBatches(batches)
                if !clearable.isEmpty { alert.addButton(withTitle: "Clear Confirmed History…") }
                let choice = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 650, height: 28), pullsDown: false)
                choice.setAccessibilityLabel("Recorded export")
                let stamp = DateFormatter()
                stamp.dateStyle = .medium
                stamp.timeStyle = .short
                for batch in batches {
                    choice.addItem(
                        withTitle:
                            "\(stamp.string(from: batch.createdAt)) · \(batch.destinationTitle) — \(batch.destinationSource) · \(batch.rows.count) rows · \(batch.id)"
                    )
                    choice.lastItem?.representedObject = batch.id.uuidString
                }
                alert.accessoryView = choice
                enum HistoryChoice { case review, cancel, resume, clear }
                guard
                    let response = alert.choice(
                        clearable.isEmpty
                            ? [HistoryChoice.review, .cancel, .resume]
                            : [HistoryChoice.review, .cancel, .resume, .clear]), response != .cancel
                else { return }
                if response == .clear {
                    let confirm = TTAlert()
                    confirm.messageText =
                        clearable.count == 1
                        ? "Remove 1 fully confirmed export record?"
                        : "Remove \(clearable.count) fully confirmed export records?"
                    confirm.informativeText =
                        "Only TextTank's own record of these exports is removed, which cannot be undone. Reminders already in Reminders are not changed. Sending one of these lists again will no longer warn that it was already sent. "
                        + (batches.count > clearable.count
                            ? "\(batches.count - clearable.count) exports with unsent, failed or uncertain items are kept."
                            : "No export has unsent, failed or uncertain items.")
                    confirm.addButton(withTitle: "Cancel", role: .cancel)
                    confirm.addButton(withTitle: "Remove Records").hasDestructiveAction = true
                    guard confirm.runModal() == .alertSecondButtonReturn else { return }
                    let removed = try connector.deleteConfirmedBatches(ids: clearable.map(\.id))
                    let report = TTAlert()
                    report.messageText =
                        removed.count == 1 ? "Removed 1 export record" : "Removed \(removed.count) export records"
                    report.informativeText =
                        removed.count == clearable.count
                        ? "Reminders was not changed."
                        : "Reminders was not changed. \(clearable.count - removed.count) records changed meanwhile and were kept."
                    report.addButton(withTitle: "OK")
                    _ = report.runModal()
                    return
                }
                guard response != .cancel, let id = choice.selectedItem?.representedObject as? String,
                    let batch = batches.first(where: { $0.id.uuidString == id })
                else { return }
                if response == .resume {
                    guard self.confirmResume(batch, batches: batches, issues: history.issues) else { return }
                    // The explicit retry choice authorizes a new access request, never a new batch ID.
                    try await connector.requestAccess()
                    guard
                        let list = try connector.destinations().first(where: {
                            $0.id == batch.destinationID && $0.writable
                        })
                    else {
                        throw ReminderConnectorError.destinationUnavailable
                    }
                    if list.title != batch.destinationTitle || list.source != batch.destinationSource {
                        let change = TTAlert()
                        change.messageText = "The Reminders list changed"
                        change.informativeText =
                            "The list was “\(batch.destinationTitle)” in \(batch.destinationSource). Resume will send the reviewed items to “\(list.title)” in \(list.source)."
                        change.addButton(withTitle: "Cancel", role: .cancel)
                        change.addButton(withTitle: "Resume Sending")
                        guard change.run() == .button(1) else { return }
                    }
                    let progress = self.exportProgressPanel(total: batch.rows.count)
                    defer { progress.finish() }
                    let retried = try await connector.export(
                        rows: batch.rows.map(\.title), destinationID: batch.destinationID, batchID: batch.id,
                        details: batch.rows.map(\.details), retryFailed: true, reviewedBatch: batch,
                        reviewedDestination: list,
                        progress: progress.update)
                    self.showReminderResults(retried)
                } else {
                    self.showReminderResults(batch)
                }
            } catch ReminderConnectorError.journalFailed(let batch, let underlying) {
                self.showReminderResults(batch, header: Self.journalFailureHeader(underlying))
            } catch { self.showError(error) }
        }
    }
    /// Clipboard input as plain text: a plain-text flavour first, then RTF through the local Cocoa
    /// reader, then HTML through `AutomationHTMLText`. HTML is never handed to
    /// `NSAttributedString`, whose HTML importer is WebKit-backed and may load remote resources.
    static func plainText(from pasteboard: NSPasteboard) -> String? {
        if let string = pasteboard.string(forType: .string) { return string }
        if let data = pasteboard.data(forType: .rtf),
            let rich = try? NSAttributedString(
                data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        {
            return rich.string
        }
        if let data = pasteboard.data(forType: .html) { return AutomationHTMLText.plainText(from: data) }
        return nil
    }
    private func makeTextView(height: CGFloat) -> (scroll: NSScrollView, editor: NSTextView) {
        JSONLibraryEditor.makeTextView(size: NSSize(width: 650, height: height))
    }
    private func showError(_ error: Error) {
        // A declined or restricted permission is an ordinary state with a way forward, not a dead end.
        if case ReminderConnectorError.permissionRequired = error {
            let alert = TTAlert()
            alert.messageText = "TextTank cannot use Reminders"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Open Privacy Settings")
            alert.addButton(withTitle: "Cancel", role: .cancel)
            if alert.runModal() == .alertFirstButtonReturn,
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")
            {
                NSWorkspace.shared.open(url)
            }
            return
        }
        Announce.say(error.localizedDescription)
        TTAlert.present(error)
    }
}

private extension AutomationLibrary {
    func dependencyText(_ affected: [AutomationDefinition]) -> String {
        let details = affected.map { workflow in
            workflow.ruleSourceName(in: workflows) + " · " + workflow.input.displayName + " → "
                + workflow.output.displayName
        }
        return
            ([Strings.text("rules.effects", "Rule changes affect these automations. Renaming keeps their links.")]
            + details).joined(separator: "\n")
    }

    /// The JSON editor can edit all rows at once. Index by position to avoid repeating long names.
    var dependencyReference: String {
        guard workflows.contains(where: { $0.hasLinks }) else { return "" }
        let references = ruleCallers
        let lines = workflows.compactMap { workflow -> String? in
            let callers = affected(by: workflow.id, using: references)
            guard !callers.isEmpty else { return nil }
            let rows = callers.map { caller in
                String((workflows.firstIndex { $0.id == caller.id } ?? workflows.count) + 1)
            }
            return workflow.ruleSourceName(in: workflows) + " → " + rows.joined(separator: ", ")
        }
        return ([Strings.text("rules.reference", "Rule sources → affected rows before editing")] + lines).joined(
            separator: "\n") + "\n\n"
    }

    /// Portable JSON intentionally omits local tests. Compare both parts byte-for-byte,
    /// even while a draft is over budget and must remain editable.
    struct ManagerSnapshot: Equatable {
        let configuration: Data
        let tests: [String: [RuleTestCase]]
    }
    func managerSnapshot() throws -> ManagerSnapshot {
        try ManagerSnapshot(configuration: SavedConfiguration.bytes(self), tests: ruleTests)
    }
}
