// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// Include both the published URL and the disk identity retained by a moved or edited tab.
@MainActor func protectedDocumentURLs() -> Set<URL> {
    Set(
        NSDocumentController.shared.documents.flatMap { document in
            [document.fileURL, (document as? TextDocument)?.diskURL].compactMap { $0 }
        })
}

/// Workers call this at each commit boundary. Only the document list is read
/// on the main thread. Path resolution, file checks and all writes stay off it.
@MainActor func liveFileExclusions(_ provider: @escaping @MainActor () -> Set<URL>) -> @Sendable () -> Set<URL> {
    @MainActor final class Snapshot {
        let read: @MainActor () -> Set<URL>
        init(_ read: @escaping @MainActor () -> Set<URL>) { self.read = read }
    }
    let snapshot = Snapshot(provider)
    return { DispatchQueue.main.sync { snapshot.read() } }
}

@MainActor final class FolderReplacementHistoryPanel: NSObject {
    private(set) static var restoringFile = false
    private var recovery: FolderSearchCancellation?
    private var restoring: Bool { recovery != nil }
    private weak var closeButton: NSButton?
    let form = FormPanel(
        title: "Folder Replacement Backups", identifier: "TextTank.FolderReplacementBackups",
        size: NSSize(width: 650, height: 440))
    private let batches = NSPopUpButton(), age = NSPopUpButton()
    private let details = NSTextView(), notice = AnnouncingLabel(labelWithString: "")
    private var urls: [URL] = []
    private var reviewed: FolderReplacementBatch.Snapshot?
    private var policy: FolderReplacementHistory.Retention?
    private var generation = UUID()
    private var cleanupNotice = ""
    override init() {
        super.init()
        form.window.contentMinSize = NSSize(width: 580, height: 390)
        batches.target = self
        batches.action = #selector(selectBatch)
        age.target = self
        age.action = #selector(selectRetention)
        for (label, popup) in [("Replacement batch", batches), ("Keep backups", age)] {
            let caption = NSTextField(labelWithString: label)
            ControlPresentation.label(label, control: popup, caption: caption)
            form.add(NSStackView(views: [caption, popup]))
        }
        for value in FolderReplacementHistory.Retention.allCases {
            age.addItem(withTitle: value == .keep ? "Until I delete them" : "\(value.rawValue) days")
            age.lastItem?.tag = value.rawValue
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = details
        details.isEditable = false
        details.isSelectable = true
        details.isVerticallyResizable = true
        details.autoresizingMask = [.width]
        details.setAccessibilityLabel("Files and recovery states")
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        form.add(scroll)
        notice.maximumNumberOfLines = 3
        notice.lineBreakMode = .byWordWrapping
        form.add(notice)
        let restore = form.button(
            Strings.text("reviewedBackup.button", "Restore File…"), identifier: "folder.backups.restore"
        ) { [weak self] in
            self?.confirmRestore()
        }
        restore.isEnabled = false
        let refreshButton = form.button("Refresh", identifier: "folder.backups.refresh") { [weak self] in
            self?.refresh()
        }
        let delete = form.button("Delete Batch…", identifier: "folder.backups.delete") { [weak self] in
            self?.confirmDelete()
        }
        let close = form.button(
            Strings.text("reviewedBackup.close", "Close"), identifier: "folder.backups.close", cancel: true
        ) { [weak self] in
            guard let self else { return }
            if let recovery {
                recovery.cancel()
                self.notice.stringValue = Strings.text("reviewedBackup.stopping", "Stopping recovery…")
            } else {
                self.form.close()
            }
        }
        closeButton = close
        form.cycleTab(through: [batches, age, details, restore, refreshButton, delete, close])
        form.shouldCloseWindow = { [weak self] in self?.restoring != true }
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in self?.generation = UUID() }
    }
    func show() {
        guard !restoring else {
            form.window.makeKeyAndOrderFront(nil)
            return
        }
        form.show()
        refresh()
    }
    private func refresh() {
        let stamp = UUID()
        generation = stamp
        reviewed = nil
        form.setActionEnabled("folder.backups.restore", false)
        let selected = urls.indices.contains(batches.indexOfSelectedItem) ? urls[batches.indexOfSelectedItem] : nil
        form.setActionEnabled("folder.backups.delete", false)
        age.isEnabled = false
        batches.isEnabled = false
        details.string = ""
        notice.toolTip = nil
        notice.stringValue = "Reading private batches…"
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                (Result { try FolderReplacementBatch.listing() }, Result { try FolderReplacementHistory.retention() })
            }.value
            guard let self, self.form.acceptsActions, self.generation == stamp else { return }
            self.form.clearValidation()
            do {
                let value = try result.1.get()
                self.policy = value
                self.age.selectItem(withTag: value.rawValue)
                self.age.isEnabled = true
            } catch {
                self.policy = nil
                self.form.showValidation(error, field: self.age)
            }
            self.batches.removeAllItems()
            self.urls = []
            do {
                let rows = try result.0.get()
                self.urls = rows.map { $0.1 }
                for (date, url) in rows {
                    let shortID = url.deletingLastPathComponent().lastPathComponent.prefix(8)
                    let label =
                        date == .distantFuture
                        ? "Unreadable batch" : date.formatted(date: .abbreviated, time: .standard)
                    self.batches.addItem(withTitle: "\(label) · \(shortID)")
                }
                self.batches.isEnabled = !self.urls.isEmpty
                if let selected, let i = self.urls.firstIndex(of: selected) { self.batches.selectItem(at: i) }
                self.selectBatch()
            } catch { self.notice.stringValue = error.localizedDescription }
        }
    }
    @objc private func selectBatch() {
        reviewed = nil
        form.setActionEnabled("folder.backups.restore", false)
        form.setActionEnabled("folder.backups.delete", false)
        details.string = ""
        guard urls.indices.contains(batches.indexOfSelectedItem) else {
            notice.stringValue = (["No private replacement backups.", cleanupNotice].filter { !$0.isEmpty }).joined(
                separator: " ")
            return
        }
        let url = urls[batches.indexOfSelectedItem], stamp = UUID()
        generation = stamp
        notice.toolTip = nil
        notice.stringValue = "Reading batch…"
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result { try FolderReplacementBatch.read(url) }
            }.value
            guard let self, self.generation == stamp, self.form.acceptsActions else { return }
            do {
                let snapshot = try result.get()
                self.reviewed = snapshot
                self.details.string = snapshot.entries.map { entry, state in
                    let label: String
                    switch state {
                    case .prepared: label = Strings.text("reviewedBackup.pending", "Completion unconfirmed")
                    case .replaced: label = Strings.text("reviewedBackup.changed", "File replaced")
                    case .restored: label = Strings.text("reviewedBackup.original", "Original restored")
                    case .abandoned: label = Strings.text("reviewedBackup.kept", "File kept")
                    }
                    return label + "  " + WorkspaceReferencePresentation.singleLine(entry.path)
                }.joined(separator: "\n")
                self.notice.stringValue =
                    "\(snapshot.created.formatted()) · \(Strings.count(snapshot.entries.count, .file))"
                self.form.setActionEnabled("folder.backups.delete", true)
                if snapshot.entries.count == 1, let (entry, state) = snapshot.entries.first, entry.isAutomation {
                    self.notice.stringValue = String(
                        format: Strings.text("reviewedBackup.automation", "Automation · %@"), self.notice.stringValue)
                    self.form.setActionEnabled("folder.backups.restore", state == .prepared || state == .replaced)
                }
            } catch { self.notice.stringValue = error.localizedDescription }
        }
    }
    // Each reviewed automation file has its own journal. Selecting a batch
    // never grants permission to restore the newest or a different batch.
    private func confirmRestore() {
        guard !Self.restoringFile, form.window.attachedSheet == nil, let review = reviewed,
            review.entries.count == 1, let (entry, state) = review.entries.first, entry.isAutomation,
            state == .prepared || state == .replaced, urls.indices.contains(batches.indexOfSelectedItem)
        else { return }
        let manifest = urls[batches.indexOfSelectedItem], stamp = generation
        let alert = TTAlert()
        alert.messageText = Strings.text("reviewedBackup.title", "Restore This File?")
        alert.informativeText =
            Strings.text(
                "reviewedBackup.help",
                "Restore the original bytes and keep current file metadata. Open or changed files will be kept. Editor Undo does not apply."
            )
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 90))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let path = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        path.isEditable = false
        path.isVerticallyResizable = true
        path.isRichText = false
        path.writingToolsBehavior = .none
        path.autoresizingMask = [.width]
        path.textContainer?.widthTracksTextView = true
        path.setAccessibilityLabel(Strings.text("reviewedBackup.path", "File to restore"))
        path.string = WorkspaceReferencePresentation.singleLine(entry.path)
        scroll.documentView = path
        alert.accessoryView = scroll
        let approve = alert.addButton(withTitle: Strings.text("reviewedBackup.approve", "Restore File"))
        approve.identifier = .init("folder.backups.confirmRestore")
        approve.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: Strings.text("form.cancel", "Cancel"), role: .cancel)
        alert.window.initialFirstResponder = path
        alert.keyboardOrder = [path, cancel, approve]
        alert.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, self.form.acceptsActions, self.generation == stamp, !Self.restoringFile,
                response == .alertFirstButtonReturn
            else { return }
            self.restore(manifest, review)
        }
    }

    private func restore(_ manifest: URL, _ review: FolderReplacementBatch.Snapshot) {
        Self.restoringFile = true
        let flag = FolderSearchCancellation()
        recovery = flag
        closeButton?.title = Strings.text("reviewedBackup.stop", "Stop")
        closeButton?.setAccessibilityLabel(Strings.text("reviewedBackup.stopLabel", "Stop restoring this file"))
        closeButton?.cell?.setAccessibilityLabel(Strings.text("reviewedBackup.stopLabel", "Stop restoring this file"))
        generation = UUID()
        age.isEnabled = false
        batches.isEnabled = false
        for action in ["delete", "refresh", "restore"] {
            form.setActionEnabled("folder.backups." + action, false)
        }
        notice.stringValue = Strings.text("reviewedBackup.busy", "Restoring the selected file…")
        let open = protectedDocumentURLs()
        let live = liveFileExclusions { protectedDocumentURLs() }
        Task {
            let message = await Task.detached(priority: .userInitiated) {
                do {
                    let result = try FolderReplacement.undo(
                        manifest: manifest, reviewed: review, excluding: open, cancellation: flag, freshOpenFiles: live)
                    return result.first?.message ?? Strings.text("reviewedBackup.noResult", "No file was restored.")
                } catch { return error.localizedDescription }
            }.value
            Self.restoringFile = false
            recovery = nil
            closeButton?.title = Strings.text("reviewedBackup.close", "Close")
            closeButton?.setAccessibilityLabel(
                Strings.text("reviewedBackup.closeLabel", "Close Folder Replacement Backups"))
            closeButton?.cell?.setAccessibilityLabel(
                Strings.text("reviewedBackup.closeLabel", "Close Folder Replacement Backups"))
            guard form.acceptsActions else { return }
            notice.stringValue = message
            notice.toolTip = message
            details.string = WorkspaceReferencePresentation.singleLine(review.entries[0].0.path) + "\n\n" + message
            batches.isEnabled = true
            age.isEnabled = policy != nil
            form.setActionEnabled("folder.backups.close", true)
            form.setActionEnabled("folder.backups.refresh", true)
            form.window.makeFirstResponder(details)
        }
    }

    private func confirmDelete() {
        guard form.window.attachedSheet == nil, let review = reviewed,
            urls.indices.contains(batches.indexOfSelectedItem)
        else { return }
        let url = urls[batches.indexOfSelectedItem], stamp = generation
        let alert = TTAlert()
        alert.messageText = "Delete This Recovery Batch?"
        alert.informativeText =
            "Delete the private originals for \(Strings.count(review.entries.count, .file)) from \(review.created.formatted()). This removes this batch’s Undo history. Files in the source folders stay as they are."
        alert.addButton(withTitle: "Delete Batch").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel", role: .cancel)
        alert.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, self.form.acceptsActions, self.generation == stamp, response == .alertFirstButtonReturn
            else { return }
            self.form.setActionEnabled("folder.backups.delete", false)
            Task {
                let result = await Task.detached(priority: .utility) {
                    Result { try FolderReplacementHistory.delete(url, reviewed: review) }
                }.value
                guard self.form.acceptsActions else { return }
                do {
                    try result.get()
                    self.refresh()
                } catch {
                    self.form.showValidation(error)
                    self.selectBatch()
                }
            }
        }
    }
    @objc private func selectRetention() {
        guard let previous = policy, let desired = FolderReplacementHistory.Retention(rawValue: age.selectedTag()),
            previous != desired
        else { return }
        age.selectItem(withTag: previous.rawValue)
        guard desired != .keep else {
            saveRetention(desired, previous: previous)
            return
        }
        guard form.window.attachedSheet == nil else { return }
        let alert = TTAlert()
        alert.messageText = "Automatically Delete Older Backups?"
        alert.informativeText =
            "Delete completed replacement backups older than \(desired.rawValue) days now and during future cleanup. Active and interrupted batches stay available for review."
        alert.addButton(withTitle: "Apply Retention").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel", role: .cancel)
        alert.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, self.form.acceptsActions, response == .alertFirstButtonReturn else { return }
            self.saveRetention(desired, previous: previous)
        }
    }
    private func saveRetention(
        _ value: FolderReplacementHistory.Retention, previous: FolderReplacementHistory.Retention
    ) {
        age.isEnabled = false
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result {
                    try FolderReplacementHistory.setRetention(value, replacing: previous)
                    return try FolderReplacementHistory.prune()
                }
            }.value
            guard let self, self.form.acceptsActions else { return }
            do {
                let summary = try result.get()
                self.cleanupNotice =
                    "Cleanup removed \(summary.removed). Batches needing review: \(summary.needsReview)."
                self.refresh()
            } catch {
                self.form.showValidation(error, field: self.age)
                self.age.isEnabled = true
            }
        }
    }
}
