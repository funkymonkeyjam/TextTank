// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

extension AppDelegate {
    var canShowTabOverview: Bool {
        let host = workspaceWindow
        return !CompareCommandScope.blocksWorkspace && host.window?.attachedSheet == nil && !host.isMutatingGroups
            && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && host.model.groups.contains { !$0.tabs.isEmpty }
    }

    @objc func showTabOverview(_ sender: Any?) {
        guard let window = workspaceWindow.window, canShowTabOverview else { return }
        let overview = TabOverview(host: workspaceWindow, browser: workspaceBrowser.store.state)
        overview.form.onClose = workspaceWindow.captureReviewFocus()
        overview.form.show(parent: window)
    }
}

/// Project membership is lexical and computed once from open-view metadata. Filtering doesn't
/// resolve filesystem aliases, scan a directory, fetch a provider file or copy editor contents.
@MainActor final class TabOverview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Entry {
        let id: TabID
        let group: GroupSlot
        let project: String
        let title: String
        let path: String?
        let edited: Bool
        let pinned: Bool
    }
    enum Row { case heading(String), view(Entry) }
    let form = FormPanel(title: Strings.text("overview.name", "Tab Overview"), identifier: "TextTank.TabOverview")
    private let table = NSTableView()
    private let host: WorkspaceWindowController
    private let tokens: [GroupSlot: UUID]
    private let entries: [Entry]
    private let edited = NSButton(
        checkboxWithTitle: Strings.text("overview.edited", "Edited"), target: nil, action: nil)
    private let pinned = NSButton(
        checkboxWithTitle: Strings.text("overview.pinned", "Pinned"), target: nil, action: nil)
    private let destination = NSPopUpButton()
    private var rows = [Row]()
    private var moveButton: NSButton?
    private let hint = NSTextField(wrappingLabelWithString: "")

    init(host: WorkspaceWindowController, browser: WorkspaceBrowserState) {
        self.host = host
        tokens = host.groupSurfaces.mapValues(\.generation)
        let roots = browser.folders.map { WorkspaceBrowserState.identity($0) }.sorted { $0.utf8.count > $1.utf8.count }
        var all = [Entry]()
        for group in host.model.groups {
            for tab in group.tabs {
                guard let doc = host.presentation(for: tab.id)?.document as? TextDocument else { continue }
                let path = doc.fileURL.map(WorkspaceBrowserState.identity)
                let project: String
                if let path {
                    project =
                        roots.first { path.utf8.starts(with: ($0 == "/" ? "/" : $0 + "/").utf8) }
                        ?? Strings.text("overview.outside", "Outside Workspace Folders")
                } else {
                    project = Strings.text("overview.unsaved", "Untitled Documents")
                }
                all.append(
                    Entry(
                        id: tab.id, group: group.slot, project: project, title: doc.displayName,
                        path: path, edited: doc.isDocumentEdited, pinned: tab.isPinned))
            }
        }
        entries = all.sorted {
            let order = $0.project.localizedStandardCompare($1.project)
            return order == .orderedSame
                ? $0.project.utf8.lexicographicallyPrecedes($1.project.utf8)
                : order == .orderedAscending
        }
        super.init()
        form.retainPresentationOwner(self)
        for control in [edited, pinned] {
            control.target = self
            control.action = #selector(filterRows)
        }
        form.add(NSStackView(views: [edited, pinned, NSView()]))
        let column = NSTableColumn(identifier: .init("view"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(Strings.text("overview.list", "Open views by project"))
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        let caption = NSTextField(labelWithString: Strings.text("overview.to", "Move to"))
        ControlPresentation.label(caption.stringValue, control: destination, caption: caption)
        for group in host.model.groups {
            destination.addItem(withTitle: host.groupLabel(group.slot))
            destination.lastItem?.tag = group.slot.rawValue
        }
        if let other = host.model.groups.first(where: { $0.slot != host.model.focusedGroup }) {
            destination.selectItem(withTag: other.slot.rawValue)
        }
        destination.target = self
        destination.action = #selector(updateActions)
        form.add(NSStackView(views: [caption, destination, NSView()]))
        form.add(hint)
        let close = form.button(Strings.text("overview.close", "Close"), cancel: true) { [weak self] in
            self?.form.close()
        }
        let move = form.button(Strings.text("overview.move", "Move Selected Views")) { [weak self] in self?.apply() }
        moveButton = move
        form.cycleTab(through: [edited, pinned, table, destination, close, move])
        form.window.initialFirstResponder = table
        filterRows()
    }
    static func filtered(_ entries: [Entry], edited: Bool, pinned: Bool) -> [Row] {
        var result = [Row]()
        var last: String?
        for entry in entries where (!edited || entry.edited) && (!pinned || entry.pinned) {
            if last?.utf8.elementsEqual(entry.project.utf8) != true {
                result.append(.heading(entry.project))
                last = entry.project
            }
            result.append(.view(entry))
        }
        return result
    }
    private var selected: [Entry] {
        table.selectedRowIndexes.compactMap {
            guard rows.indices.contains($0), case .view(let value) = rows[$0] else { return nil }
            return value
        }
    }
    @objc private func filterRows() {
        let selection = Set(selected.map(\.id))
        rows = Self.filtered(entries, edited: edited.state == .on, pinned: pinned.state == .on)
        table.reloadData()
        table.selectRowIndexes(
            IndexSet(
                rows.indices.filter {
                    if case .view(let e) = rows[$0] { return selection.contains(e.id) }
                    return false
                }), byExtendingSelection: false)
        updateActions()
    }
    @objc private func updateActions() {
        let slot = destination.selectedItem.flatMap { GroupSlot(rawValue: $0.tag) }
        moveButton?.isEnabled = selected.contains { $0.group != slot }
        let message: String
        if rows.isEmpty {
            message = Strings.text("overview.empty", "No views match these filters.")
        } else if tokens.count == 1 {
            message = Strings.text("overview.one", "Choose a layout with more than one editor group to move views.")
        } else {
            message = ""
        }
        hint.stringValue = message
        hint.isHidden = message.isEmpty
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .heading = rows[row] { return true }
        return false
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .view = rows[row] { return true }
        return false
    }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let label: String
        var detail: String?
        switch rows[row] {
        case .heading(let name): label = WorkspaceReferencePresentation.singleLine(name)
        case .view(let entry):
            var parts = [WorkspaceReferencePresentation.singleLine(entry.title), host.groupLabel(entry.group)]
            if entry.edited { parts.append(edited.title) }
            if entry.pinned { parts.append(pinned.title) }
            if let path = entry.path {
                parts.append(WorkspaceReferencePresentation.singleLine(path))
                detail = WorkspaceReferencePresentation.singleLine(path)
            }
            label = parts.joined(separator: " · ")
        }
        let cell = NSTextField(labelWithString: label)
        cell.lineBreakMode = .byTruncatingMiddle
        cell.setAccessibilityLabel(label)
        cell.toolTip = detail ?? label
        return cell
    }
    private var staleSelection: WorkspaceError {
        .invalid(
            Strings.text(
                "overview.stale",
                "The selected views or editor groups changed. Close and reopen Tab Overview to review them again."))
    }

    private func apply() {
        let chosen = selected
        guard let slot = destination.selectedItem.flatMap({ GroupSlot(rawValue: $0.tag) }),
            let expected = tokens[slot], host.groupSurfaces[slot]?.generation == expected,
            !host.isMutatingGroups, !host.tabCommands.isBusy, !host.tabCommands.isReopening,
            !CompareCommandScope.blocksWorkspace, host.window?.attachedSheet === form.window
        else {
            form.showValidation(staleSelection)
            return
        }
        let current = Dictionary(
            uniqueKeysWithValues: host.model.groups.flatMap { group in
                group.tabs.map { ($0.id, (group.slot, $0)) }
            })
        guard
            chosen.allSatisfy({ entry in
                guard let (source, tab) = current[entry.id],
                    let doc = host.presentation(for: entry.id)?.document as? TextDocument
                else { return false }
                return source == entry.group && host.groupSurfaces[source]?.generation == tokens[source]
                    && doc.isOpen && !doc.hasPendingRelocation && doc.isDocumentEdited == entry.edited
                    && tab.isPinned == entry.pinned && doc.fileURL.map(WorkspaceBrowserState.identity) == entry.path
            })
        else {
            form.showValidation(staleSelection)
            return
        }
        let ids = Set(chosen.map(\.id))
        guard
            let plan = try? host.model.planOverviewMove(
                ids, to: slot, openDocuments: Set(current.values.map { $0.1.documentID }))
        else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "overview.collision",
                        "Choose another group or remove duplicate views of the same document from the move.")))
            return
        }
        form.onClose = nil
        form.close()
        if host.applyGroupChange(plan) {
            host.showTabMessage(
                String(format: Strings.text("overview.moved", "Moved selected views to %@."), host.groupLabel(slot)))
        } else {
            host.showTabMessage(staleSelection.localizedDescription)
        }
    }
}
