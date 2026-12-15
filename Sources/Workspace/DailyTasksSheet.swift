// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

extension EditorWindowController {
    fileprivate var dailyTasksAvailable: Bool {
        guard let document = document as? TextDocument else { return false }
        return isActiveTab && !isRetired && !statusClosed && host.acceptsDocumentCreation
            && !host.tabCommands.isBusy && !host.tabCommands.isReopening && !host.tabCommands.isTerminating
            && document.isOpen && !document.isHeldForQuit && !document.hasPendingRelocation
            && !TextDocument.quitIsCertain && EditorServices.current?.reviewingTermination() != true
            && !CompareCommandScope.blocksWorkspace && EditorServices.current?.macros?.recordingStatus != .recording
            && (activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
    }

    var canShowDailyTasks: Bool { dailyTasksAvailable && !host.hasAttachedSheet && NSApp.modalWindow == nil }

    @objc func showDailyTasks(_ sender: Any?) {
        guard canShowDailyTasks, matchesSourceContext(sender), let parent = hostWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["md", "markdown", "mdown", "mkd", "mkdn"].compactMap {
            UTType(filenameExtension: $0)
        }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        panel.resolvesAliases = false
        panel.prompt = Strings.text("dailyTasks.choose", "Show Tasks")
        panel.message = Strings.text(
            "dailyTasks.pick", "Choose up to 32 local Markdown files. Open tabs include unsaved edits.")
        panel.beginSheetModal(for: parent) { [weak self, weak parent] response in
            guard response == .OK, let self, let parent, self.hostWindow === parent, self.canShowDailyTasks else {
                return
            }
            guard !panel.urls.isEmpty, panel.urls.count <= DailyTasks.fileLimit else {
                self.showTransientStatus(
                    Strings.text("dailyTasks.count", "Choose up to 32 Markdown files and try again."))
                return
            }
            DailyTasksSheet(self, files: panel.urls).show(in: parent)
        }
    }
}

/// DS-20–24, 42–45, 51, 60–67, 70–74, 80–85, 90–92, 97, 100, 107.
/// Keep partial coverage and the captured day visible even when the list scrolls.
@MainActor final class DailyTasksSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let pane: EditorWindowController
    private let files: [URL]
    private let form = FormPanel(
        title: Strings.text("dailyTasks.title", "Daily Tasks"), identifier: "dailyTasks.review",
        size: NSSize(width: 740, height: 520))
    private let list = ActivatingTableView()
    private let detail = NSTextView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var report: DailyTasks?
    private var coverage = ""
    private var work: Task<Void, Never>?
    private var selected: DailyTasks.Row? {
        guard let report, report.rows.indices.contains(list.selectedRow) else { return nil }
        return report.rows[list.selectedRow]
    }

    init(_ pane: EditorWindowController, files: [URL]) {
        self.pane = pane
        self.files = files
        super.init()
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 580, height: 440)
        form.note(
            Strings.text(
                "dailyTasks.help",
                "End the first task line with @due(2027-01-15) to set a date. Refresh to check the same paths again."))
        status.identifier = .init("dailyTasks.status")
        status.setAccessibilityLabel(Strings.text("dailyTasks.status", "Daily task results"))
        form.add(status)
        list.identifier = .init("dailyTasks.list")
        list.setAccessibilityLabel(Strings.text("dailyTasks.list", "Open tasks by due date and skipped files"))
        list.headerView = nil
        list.rowHeight = 28
        let column = NSTableColumn(identifier: .init("task"))
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        list.delegate = self
        list.dataSource = self
        list.onActivate = { [weak self] _ in self?.open() }
        list.target = self
        list.doubleAction = #selector(doubleClick)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 88).isActive = true
        detail.identifier = .init("dailyTasks.detail")
        detail.setAccessibilityLabel(Strings.text("dailyTasks.detail", "Selected task and source"))
        detail.isEditable = false
        detail.isSelectable = true
        detail.isRichText = false
        detail.writingToolsBehavior = .none
        detail.isAutomaticLinkDetectionEnabled = false
        detail.font = .systemFont(ofSize: NSFont.systemFontSize)
        detail.textContainerInset = NSSize(width: 6, height: 6)
        detail.autoresizingMask = [.width]
        detail.isVerticallyResizable = true
        detail.textContainer?.widthTracksTextView = true
        let preview = NSScrollView()
        preview.hasVerticalScroller = true
        preview.borderType = .bezelBorder
        preview.documentView = detail
        form.add(preview)
        preview.heightAnchor.constraint(equalToConstant: 110).isActive = true
        let refresh = form.button(Strings.text("dailyTasks.refresh", "Refresh"), identifier: "dailyTasks.refresh") {
            [weak self] in self?.refresh()
        }
        let stop = form.button(Strings.text("dailyTasks.stop", "Stop"), identifier: "dailyTasks.stop") {
            [weak self] in self?.stop()
        }
        let open = form.button(Strings.text("dailyTasks.open", "Go to Task"), identifier: "dailyTasks.open") {
            [weak self] in self?.open()
        }
        let cancel = form.button(
            Strings.text("dailyTasks.cancel", "Cancel"), identifier: "dailyTasks.cancel", cancel: true
        ) {
            [weak self] in self?.form.close()
        }
        form.cycleTab(through: [list, detail, refresh, stop, open, cancel])
        form.onClose = { [weak self] in self?.work?.cancel() }
        form.window.initialFirstResponder = stop
        form.show(parent: parent)
        refreshTasks()
    }

    private func controls() {
        form.setActionEnabled("dailyTasks.refresh", work == nil)
        form.setActionEnabled("dailyTasks.stop", work != nil && work?.isCancelled == false)
        form.setActionEnabled("dailyTasks.open", work == nil && selected != nil)
    }

    private func stop() {
        guard let work else { return }
        work.cancel()
        controls()
        status.stringValue = Strings.text("dailyTasks.stopping", "Stopping…")
    }

    private func refresh() {
        guard work == nil, form.acceptsActions else { return }
        refreshTasks()
    }

    private func refreshTasks() {
        report = nil
        list.reloadData()
        detail.string = ""
        status.stringValue = Strings.text("dailyTasks.busy", "Checking Markdown files…")
        let files = self.files
        work = Task { @MainActor [weak self] in
            let result = try? await DailyTasks.scan(files)
            guard let self, self.form.acceptsActions else { return }
            self.work = nil
            defer { self.controls() }
            guard !Task.isCancelled, self.pane.dailyTasksAvailable, let result else {
                self.status.stringValue = Strings.text("dailyTasks.stopped", "No results shown. Refresh to try again.")
                self.form.window.makeFirstResponder(self.list)
                return
            }
            self.report = result
            self.list.reloadData()
            let pattern =
                result.limited
                ? Strings.text("dailyTasks.partial", "Limit reached. As of %@ · Tasks shown %ld · Files skipped %ld")
                : Strings.text("dailyTasks.total", "As of %@ · Open tasks %ld · Files skipped %ld")
            self.coverage = String(format: pattern, result.today, result.rows.count, result.skipped.count)
            self.status.stringValue = self.coverage
            if self.list.numberOfRows > 0 {
                self.list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                self.list.scrollRowToVisible(0)
                self.showSelection()
            } else {
                self.detail.string = Strings.text(
                    "dailyTasks.empty", "No open tasks found. Add a line like “- [ ] Call Alex” and try again.")
            }
            self.form.window.makeFirstResponder(self.list)
        }
        controls()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        guard let report else { return 0 }
        return report.rows.count + report.skipped.count
    }

    private func due(_ date: DailyTasksDate, today: String) -> String {
        switch date {
        case .undated: return Strings.text("dailyTasks.undated", "Undated")
        case .unclear: return Strings.text("dailyTasks.unclear", "Check date")
        case .due(let day):
            if day < today { return String(format: Strings.text("dailyTasks.past", "Overdue · %@"), day) }
            if day == today { return String(format: Strings.text("dailyTasks.today", "Today · %@"), day) }
            return String(format: Strings.text("dailyTasks.future", "Upcoming · %@"), day)
        }
    }

    private func origin(_ value: DailyTasks.Origin) -> String {
        switch value {
        case .disk: return Strings.text("dailyTasks.disk", "On disk")
        case .open: return Strings.text("dailyTasks.tab", "Open tab")
        case .edits: return Strings.text("dailyTasks.edits", "Unsaved edits")
        }
    }

    private func label(_ row: Int, expanded: Bool) -> String {
        guard let report else { return "" }
        if report.rows.indices.contains(row) {
            let task = report.rows[row]
            let file = task.location.file
            let name = WorkspaceReferencePresentation.singleLine(expanded ? file.path : file.lastPathComponent)
            let pattern =
                expanded
                ? Strings.text("dailyTasks.full", "%@ · %@ · Line %ld\n%@\n%@")
                : Strings.text("dailyTasks.row", "%@ · %@ · Line %ld · %@ · %@")
            var title = task.title
            if !expanded, case .due(let date) = task.date {
                let suffix = " @due(\(date))"
                if title.hasSuffix(suffix) { title.removeLast(suffix.count) }
            }
            return String(
                format: pattern, due(task.date, today: report.today), origin(task.origin), task.line,
                title, name)
        }
        let index = row - report.rows.count
        guard report.skipped.indices.contains(index) else { return "" }
        let item = report.skipped[index]
        let name = WorkspaceReferencePresentation.singleLine(expanded ? item.file.path : item.file.lastPathComponent)
        return String(format: Strings.text("dailyTasks.omission", "Skipped · %@ · %@"), name, item.reason)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let text = NSTextField(labelWithString: label(row, expanded: false))
        text.setAccessibilityLabel(text.stringValue)
        text.lineBreakMode = .byTruncatingTail
        text.toolTip = text.stringValue
        return text
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showSelection() }

    private func showSelection() {
        if report != nil && status.stringValue != coverage { status.stringValue = coverage }
        detail.string = label(list.selectedRow, expanded: true)
        detail.scrollToBeginningOfDocument(nil)
        controls()
    }

    @objc private func doubleClick() {
        guard list.clickedRow == list.selectedRow else { return }
        open()
    }

    private func open() {
        guard work == nil, form.acceptsActions, let row = selected else { return }
        do {
            guard pane.dailyTasksAvailable, pane.hostWindow === form.window.sheetParent,
                row.location.source.isCurrent()
            else { throw FormFailure.documentChanged }
            _ = try row.location.existing()
        } catch {
            status.stringValue =
                coverage + "\n"
                + Strings.text(
                    "dailyTasks.stale", "The source changed or is unavailable. Refresh and choose the task again.")
            return
        }
        form.close()
        let pane = self.pane
        Task { @MainActor in
            do {
                _ = try await ReferenceSearch.openLocation(row.location) { pane.canShowDailyTasks }
            } catch {
                pane.showTransientStatus(
                    Strings.text("dailyTasks.retry", "The source or view changed. Open Daily Tasks again."))
            }
        }
    }
}
