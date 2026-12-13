// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// Two clicks can straddle a live update. A row number alone cannot authorize Open.
@MainActor private final class CollectionList: NSTableView {
    var member: ((Int) -> CollectionMember?)?
    var activate: (() -> Void)?
    private var firstClick: CollectionMember?

    override func mouseDown(with event: NSEvent) {
        let index = row(at: convert(event.locationInWindow, from: nil))
        let clicked = member?(index)
        if event.clickCount == 1 { firstClick = clicked }
        super.mouseDown(with: event)
        if event.clickCount == 2, index == selectedRow, let clicked, clicked == firstClick,
            clicked == member?(selectedRow)
        {
            activate?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76),
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        {
            activate?()
            return
        }
        super.keyDown(with: event)
    }
}

/// DS-15, DS-41–45, DS-67, DS-70–74, DS-107. Only the visible, selected scope has a watcher.
/// A scan is a description of files, never permission to open one later.
@MainActor final class SmartCollectionsPanel: NSObject, NSWindowDelegate, NSTableViewDelegate, NSTableViewDataSource {
    private let panel = ToolPanel(
        contentRect: NSRect(x: 0, y: 0, width: 720, height: 490),
        styleMask: [.titled, .closable, .resizable, .miniaturizable])
    var window: NSWindow { panel }
    private let store: SmartCollectionStore
    private let roots: () -> [URL]
    private let open: (SmartCollection, CollectionMember) async throws -> Void
    private let monitor = CollectionMonitor()
    private let picker = NSPopUpButton(), list = CollectionList()
    private let scope = NSTextField(labelWithString: ""), filters = NSTextField(wrappingLabelWithString: "")
    private let status = AnnouncingLabel(labelWithString: "")
    private let create = NSButton(), edit = NSButton(), delete = NSButton(), refresh = NSButton(),
        openButton = NSButton()
    private var entries: [SmartCollection] = []
    private var rows: [CollectionMember] = []
    private var loaded = false, busy = false, current = false, active = false
    // A rescan suspends Open, but never discards the saved folder identity for Edit.
    // A failed watch or an absent workspace root requires an explicit choice instead.
    private var chooseFolderAgain = false
    var hasCurrentResults: Bool { ready && current }
    private var revision = UUID()
    private var opening: Task<Void, Never>?
    private var visibility: NSKeyValueObservation?
    private weak var editor: CollectionEditor?

    init(
        store: SmartCollectionStore = .init(), roots: @escaping () -> [URL],
        open: @escaping (SmartCollection, CollectionMember) async throws -> Void
    ) {
        self.store = store
        self.roots = roots
        self.open = open
        super.init()
        configure()
        visibility = panel.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(suspend), name: NSApplication.willHideNotification, object: NSApp)
        center.addObserver(
            self, selector: #selector(visibilityChanged), name: NSApplication.didUnhideNotification, object: NSApp)
    }

    private func configure() {
        panel.title = Strings.text("collection.title", "Smart Collections")
        panel.identifier = .init("collection.panel")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 590, height: 350)
        WindowFrames.track(panel, as: "collection.panel")
        func action(_ button: NSButton, _ id: String, _ title: String, _ selector: Selector) {
            button.identifier = .init("collection." + id)
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = selector
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            ControlPresentation.label(Strings.formAction(title, scope: panel.title), control: button)
        }
        action(create, "new", Strings.text("collection.new", "New…"), #selector(newCollection))
        action(edit, "edit", Strings.text("collection.edit", "Edit…"), #selector(editCollection))
        action(delete, "delete", Strings.text("collection.delete", "Delete…"), #selector(confirmRemoval))
        action(refresh, "refresh", Strings.text("collection.refresh", "Refresh"), #selector(retry))
        action(openButton, "open", Strings.text("collection.open", "Open"), #selector(openSelection))
        picker.identifier = .init("collection.picker")
        picker.target = self
        picker.action = #selector(selectCollection)
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        picker.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        let title = NSTextField(labelWithString: Strings.text("collection.selector", "Collection"))
        ControlPresentation.label(
            Strings.formAction(title.stringValue, scope: panel.title), control: picker, caption: title)
        let top = NSStackView(views: [title, picker, create, edit, delete])
        scope.identifier = .init("collection.scope")
        filters.identifier = .init("collection.criteria")
        status.identifier = .init("collection.status")
        for label in [scope, filters, status] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        filters.lineBreakMode = .byWordWrapping
        filters.maximumNumberOfLines = 3
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 3
        let column = NSTableColumn(identifier: .init("collection.path"))
        column.title = Strings.text("collection.paths", "Files in this folder and its subfolders")
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.identifier = .init("collection.list")
        list.setAccessibilityLabel(column.title)
        list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        list.rowHeight = 28
        list.dataSource = self
        list.delegate = self
        list.member = { [weak self] row in
            guard let self, self.current else { return nil }
            return self.member(at: row)
        }
        list.activate = { [weak self] in self?.openSelection() }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        let bottom = NSStackView(views: [refresh, NSView(), openButton])
        let body = NSStackView(views: [top, scope, filters, scroll, status, bottom])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(body)
        for view in body.arrangedSubviews { view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 88)
        ])
        FormPanel.cycleTab(in: panel, through: [picker, create, edit, delete, list, refresh, openButton])
        updateActions()
    }

    func show() {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.makeKeyAndOrderFront(nil)
        visibilityChanged()
    }
    func rootsChanged() {
        guard active else { return }
        editor?.rootsChanged()
        if !busy { selectCollection() }
    }
    func windowWillClose(_ notification: Notification) { suspend() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { panel.attachedSheet == nil && !(busy && loaded) }
    func windowWillMiniaturize(_ notification: Notification) { suspend() }
    func windowDidDeminiaturize(_ notification: Notification) { visibilityChanged() }
    func windowDidChangeOcclusionState(_ notification: Notification) { visibilityChanged() }
    private var visible: Bool { panel.isVisible && !panel.isMiniaturized && !NSApp.isHidden }
    @objc private func visibilityChanged() {
        guard visible else {
            suspend()
            return
        }
        guard !active else { return }
        active = true
        if busy && loaded { return }
        if editor != nil {
            rootsChanged()
        } else {
            load()
        }
    }
    @objc private func suspend() {
        active = false
        invalidate()
        monitor.stop()
        updateActions()
    }
    private func invalidate() {
        current = false
        revision = UUID()
        opening?.cancel()
        opening = nil
    }

    private var selected: SmartCollection? {
        guard let id = picker.selectedItem?.representedObject as? UUID else { return nil }
        return entries.first { $0.id == id }
    }
    private var ready: Bool { active && visible && loaded && !busy }
    private func available(_ root: URL) -> Bool { roots().contains { $0.path.utf8.elementsEqual(root.path.utf8) } }
    private func member(at index: Int) -> CollectionMember? { rows.indices.contains(index) ? rows[index] : nil }
    private func updateActions() {
        picker.isEnabled = ready && !entries.isEmpty
        create.isEnabled = ready && !roots().isEmpty
        edit.isEnabled = ready && selected != nil && !roots().isEmpty
        delete.isEnabled = ready && selected != nil
        refresh.isEnabled = active && !busy && (!loaded || selected != nil)
        // Disabling a focused NSTableView sends focus elsewhere. Gate every activation
        // while refreshing and leave keyboard navigation with the user.
        list.isEnabled = ready && selected != nil
        openButton.isEnabled =
            hasCurrentResults && list.isEnabled && opening == nil && member(at: list.selectedRow) != nil
    }
    private func report(_ value: String) {
        status.stringValue = value
        status.toolTip = value
        updateActions()
    }
    private func load() {
        invalidate()
        let token = revision, previous = selected?.id
        loaded = false
        replaceRows([])
        busy = true
        report(Strings.text("collection.loading", "Loading collections…"))
        Task { [weak self, store] in
            let result = await Task.detached(priority: .utility) { Result { try store.read() } }.value
            guard let self, self.active, self.revision == token else { return }
            self.busy = false
            switch result {
            case .success(let entries):
                self.display(entries, selecting: previous)
                self.panel.makeFirstResponder(entries.isEmpty ? self.create : self.picker)
            case .failure(let error):
                self.report(error.localizedDescription)
                self.panel.makeFirstResponder(self.refresh)
            }
        }
    }
    private func display(_ values: [SmartCollection], selecting id: UUID?) {
        entries = values
        loaded = true
        picker.removeAllItems()
        for entry in entries {
            let item = NSMenuItem(
                title: WorkspaceReferencePresentation.singleLine(entry.name), action: nil, keyEquivalent: "")
            item.representedObject = entry.id
            picker.menu?.addItem(item)
        }
        if let index = entries.firstIndex(where: { $0.id == id }) {
            picker.selectItem(at: index)
        } else if !entries.isEmpty {
            picker.selectItem(at: 0)
        }
        selectCollection()
    }
    @objc private func selectCollection() {
        guard ready else { return }
        invalidate()
        monitor.stop()
        chooseFolderAgain = false
        replaceRows([])
        scope.stringValue = ""
        filters.stringValue = ""
        scope.toolTip = nil
        filters.toolTip = nil
        guard let entry = selected else {
            report(
                roots().isEmpty
                    ? Strings.text("collection.needRoot", "Add a folder to the workspace to create a collection.")
                    : Strings.text("collection.empty", "Choose New to collect files from a workspace folder."))
            return
        }
        scope.stringValue = WorkspaceReferencePresentation.singleLine(entry.root.path)
        scope.toolTip = scope.stringValue
        var criteria: [String] = []
        if let ext = entry.fileExtension {
            criteria.append(String(format: Strings.text("collection.extensionSummary", "Extension “%@”"), ext))
        }
        if let tag = entry.filters.tag {
            criteria.append(String(format: Strings.text("collection.tagSummary", "Finder tag “%@”"), tag))
        }
        if let date = entry.filters.modifiedSince {
            criteria.append(
                String(
                    format: Strings.text("collection.dateSummary", "Modified on or after %@"),
                    date.formatted(
                        date: .abbreviated, time: Calendar.current.startOfDay(for: date) == date ? .omitted : .standard)
                ))
        }
        filters.stringValue =
            criteria.isEmpty
            ? Strings.text("collection.all", "All eligible local files") : criteria.joined(separator: " · ")
        filters.toolTip = filters.stringValue
        guard available(entry.root) else {
            chooseFolderAgain = true
            report(
                roots().isEmpty
                    ? Strings.text(
                        "collection.noFolders",
                        "The saved folder isn’t in this workspace. Add a workspace folder first.")
                    : Strings.text(
                        "collection.inactive",
                        "The saved folder isn’t in this workspace. Add it or edit the collection to choose a folder."))
            return
        }
        monitor.start(entry) { [weak self] update in
            guard let self, self.ready, self.selected?.id == entry.id else { return }
            self.receive(update)
        }
    }
    private func receive(_ update: CollectionUpdate) {
        invalidate()
        switch update {
        case .loading:
            report(Strings.text("collection.scanning", "Checking files…"))
        case .failed(let error):
            chooseFolderAgain = true
            replaceRows([])
            report(error)
        case .result(let snapshot):
            chooseFolderAgain = false
            let previous = member(at: list.selectedRow)
            replaceRows(snapshot.members)
            if let previous, let index = rows.firstIndex(of: previous) {
                list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
            current = true
            var message =
                rows.isEmpty ? Strings.text("collection.none", "No matching files.") : Strings.count(rows.count, .file)
            if snapshot.limited || snapshot.omitted > 0 {
                message = Strings.text("collection.partial", "Partial results.") + " " + message
                if snapshot.omitted > 0 {
                    message +=
                        " "
                        + String(
                            format: Strings.text("collection.skipped", "Skipped %@."),
                            Strings.count(snapshot.omitted, .item))
                }
                if snapshot.limited { message += " " + Strings.text("collection.limit", "Scan limit reached.") }
            }
            report(message)
        }
    }
    private func replaceRows(_ values: [CollectionMember]) {
        list.deselectAll(nil)
        rows = values
        list.reloadData()
    }
    @objc private func retry() {
        guard active, visible, !busy, panel.attachedSheet == nil else { return }
        if !loaded {
            load()
            return
        }
        guard let entry = selected, available(entry.root) else {
            selectCollection()
            return
        }
        monitor.refresh()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = member(at: row), let entry = selected else { return nil }
        let path = item.url.path.utf8.dropFirst(entry.root.path == "/" ? 1 : entry.root.path.utf8.count + 1)
        let label = NSTextField(
            labelWithString: WorkspaceReferencePresentation.singleLine(String(decoding: path, as: UTF8.self)))
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = WorkspaceReferencePresentation.singleLine(item.url.path)
        return label
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        opening?.cancel()
        opening = nil
        updateActions()
    }

    @objc private func openSelection() {
        guard ready, current, opening == nil, panel.attachedSheet == nil, let entry = selected,
            let item = member(at: list.selectedRow), available(entry.root)
        else { return }
        let token = UUID()
        revision = token
        opening = Task { [weak self, store] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { () throws -> Result<Void, Error> in
                    guard let latest = try store.read().first(where: { $0.id == entry.id }) else {
                        throw FormFailure.changed
                    }
                    try SavedConfiguration.requireUnchanged(latest, since: SavedConfiguration.bytes(entry))
                    return Result { try entry.verify(item) }
                }
            }.value
            guard let self, !Task.isCancelled, self.revision == token else { return }
            defer {
                if self.revision == token && !Task.isCancelled {
                    self.opening = nil
                    self.updateActions()
                }
            }
            guard self.ready, self.current, self.selected?.id == entry.id, self.available(entry.root),
                self.panel.attachedSheet == nil, item == self.member(at: self.list.selectedRow)
            else { return }
            switch result {
            case .failure(let error):
                self.invalidate()
                self.monitor.stop()
                self.loaded = false
                self.replaceRows([])
                self.report(error.localizedDescription)
                return
            case .success(.failure(let error)):
                self.list.deselectAll(nil)
                self.monitor.refresh()
                self.report(error.localizedDescription)
                return
            case .success(.success): break
            }
            do {
                try await self.open(entry, item)
            } catch {
                guard !Task.isCancelled, self.revision == token else { return }
                if error is CancellationError {
                    self.report(Strings.text("collection.openCancelled", "Open cancelled."))
                } else {
                    self.list.deselectAll(nil)
                    self.monitor.refresh()
                    self.report(error.localizedDescription)
                }
            }
        }
        updateActions()
    }

    @objc private func newCollection() { present(nil) }
    @objc private func editCollection() { if let selected { present(selected) } }
    private func present(_ original: SmartCollection?) {
        guard ready, panel.attachedSheet == nil, !roots().isEmpty else { return }
        opening?.cancel()
        opening = nil
        let sheet = CollectionEditor(original: original, roots: roots)
        editor = sheet
        sheet.show(in: panel, chooseFolderAgain: chooseFolderAgain) { [weak self] updated in
            guard let self, self.active, self.visible, !self.busy, self.available(updated.root) else {
                throw FormFailure.changed
            }
            var next = self.entries
            if next.contains(where: {
                $0.id != updated.id && $0.name.caseInsensitiveCompare(updated.name) == .orderedSame
            }) {
                throw WorkspaceError.invalid(
                    Strings.text("collection.duplicateName", "A collection already has this name. Choose another name.")
                )
            }
            if let original {
                guard let index = next.firstIndex(where: { $0.id == original.id }) else { throw FormFailure.changed }
                next[index] = updated
            } else {
                next.append(updated)
            }
            try await self.persist(next, selecting: updated.id)
        }
    }
    private func persist(_ next: [SmartCollection], selecting id: UUID?) async throws {
        let expected = entries
        busy = true
        invalidate()
        monitor.stop()
        updateActions()
        do {
            try await Task.detached(priority: .userInitiated) { [store] in
                try store.save(next, replacing: expected)
            }.value
        } catch {
            busy = false
            loaded = false
            replaceRows([])
            report(error.localizedDescription)
            throw error
        }
        busy = false
        if active { display(next, selecting: id) }
    }
    @objc private func confirmRemoval() {
        guard ready, panel.attachedSheet == nil, let entry = selected else { return }
        opening?.cancel()
        opening = nil
        let alert = TTAlert()
        alert.window.identifier = .init("collection.confirmDelete")
        alert.messageText = String(
            format: Strings.text("collection.confirm", "Delete “%@”?"),
            WorkspaceReferencePresentation.singleLine(entry.name))
        alert.informativeText = Strings.text(
            "collection.consequence",
            "Only this collection will be deleted. Files and folders stay in place. You can’t undo this.")
        alert.addButton(withTitle: Strings.text("collection.keep", "Cancel"), role: .cancel)
        let remove = alert.addButton(withTitle: Strings.text("collection.remove", "Delete"))
        remove.identifier = .init("collection.confirmDelete")
        remove.hasDestructiveAction = true
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard let self, self.ready, self.selected?.id == entry.id, response == .alertSecondButtonReturn else {
                return
            }
            Task {
                guard self.ready, let latest = self.selected, latest.id == entry.id else { return }
                do {
                    // A reload between confirmation and commit may reuse an ID for a changed definition.
                    try SavedConfiguration.requireUnchanged(latest, since: SavedConfiguration.bytes(entry))
                    try await self.persist(self.entries.filter { $0.id != entry.id }, selecting: nil)
                    if self.active { self.panel.makeFirstResponder(self.entries.isEmpty ? self.create : self.picker) }
                } catch { self.report(error.localizedDescription) }
            }
        }
    }
}
