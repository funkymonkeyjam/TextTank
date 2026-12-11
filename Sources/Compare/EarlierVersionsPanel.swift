// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// 034 and 035: browse exact retained copies, see changes from the previous retained copy,
/// or name and export an individual version. The document and its history bytes stay intact.
@MainActor final class EarlierVersionsPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum Summary: Equatable {
        case pending, unchanged, counts(added: Int, removed: Int), limited, large, unavailable, stale
    }
    private struct Row {
        let version: LocalHistoryVersion
        var summary: Summary = .pending
    }
    private struct TimelinePair: Equatable, Sendable {
        let previous: LocalHistoryVersion
        let selected: LocalHistoryVersion
        var versions: [LocalHistoryVersion] { [previous, selected] }
    }
    private struct CapturedPair: Sendable {
        let previous: TextSnapshot
        let selected: TextSnapshot
    }
    private weak var service: CompareService?
    private weak var document: TextDocument?
    private let path: String
    private let documentName: String
    private let epoch: UInt
    private let store: LocalHistoryStore
    private let form: FormPanel
    private let table = NSTableView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let compareButton = NSButton(title: "Compare…", target: nil, action: nil)
    private let reviewButton = NSButton(title: "Review Changes…", target: nil, action: nil)
    private let nameButton = NSButton(title: "Name…", target: nil, action: nil)
    private let copyButton = NSButton(title: "Save Copy…", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private var rows: [Row] = []
    private var listing: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var preview: (TimelinePair, CapturedPair)?
    private var updatingRows = false
    private var selectedIndex: Int? { rows.indices.contains(table.selectedRow) ? table.selectedRow : nil }
    private var selected: Row? { selectedIndex.map { rows[$0] } }
    private var timelinePair: TimelinePair? {
        guard let index = selectedIndex, rows.indices.contains(index + 1) else { return nil }
        let row = rows[index]
        guard row.version.earlierVersionsPruned != true else { return nil }
        return TimelinePair(previous: rows[index + 1].version, selected: row.version)
    }
    private var isCurrent: Bool {
        guard let document, document.isOpen, document.loadEpoch == epoch, !document.hasPendingRelocation,
            LocalHistory.isEnabled, LocalHistory.store === store
        else { return false }
        return document.diskURL?.path.utf8.elementsEqual(path.utf8) == true
    }
    /// Two exact retained inputs of at most 2 MiB each for the short summary.
    nonisolated private static let summaryByteLimit = 2 * 1024 * 1024
    /// Native test hosts provide an owned destination and can hold a prepared copy before publication.
    var chooseCopyDestination: ((NSWindow) async -> URL?)?
    var stageCopy: @Sendable (Data, URL, PreparedOutputDirectory) async throws -> PreparedPrivateFile = {
        bytes, url, directory in
        try await EarlierVersionsPanel.onWorker { cancellation in
            try PrivateFileStore.prepareOutput(
                bytes, to: url, expectedTarget: .missing, expectedDirectory: directory,
                isCancelled: { cancellation.isCancelled })
        }
    }

    init(service: CompareService, document: TextDocument, path: String, store: LocalHistoryStore) {
        self.service = service
        self.document = document
        self.path = path
        self.store = store
        epoch = document.loadEpoch
        documentName = document.displayName ?? ""
        form = FormPanel(
            title: "Earlier Versions of “\(documentName)”", identifier: "TextTank.EarlierVersions",
            size: NSSize(width: 820, height: 440))
        super.init()
    }

    func show() {
        build()
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.listing?.cancel()
            self?.summaryTask?.cancel()
            self?.actionTask?.cancel()
            self?.preview = nil
            self?.onClose?()
        }
        updateButtons()
        form.show()
        loadVersions()
    }

    var isVisible: Bool { form.window.isVisible }
    var hasCurrentDocument: Bool { isCurrent }
    var onClose: (() -> Void)?
    func close() { form.close() }
    func showAgain() {
        form.window.makeKeyAndOrderFront(nil)
        if actionTask == nil { loadVersions() }
    }

    private func build() {
        guard form.body.arrangedSubviews.isEmpty else { return }
        let limits = store.limits
        let days = Int(limits.maximumAge / 86_400)
        let megabytes = limits.totalBytes / 1_000_000
        let note = NSTextField(
            wrappingLabelWithString:
                "Private copies have a \(days)-day age limit. Cleanup runs on save and launch. "
                + "The oldest copies can expire sooner to keep up to \(limits.versionsPerFile) versions per file "
                + "and \(megabytes) MB in total. "
                + "A name does not extend retention."
        )
        note.identifier = NSUserInterfaceItemIdentifier("earlierVersions.retention")
        form.add(note)
        form.note(
            "Change summaries compare the selected version with the previous retained copy. Some saves may be missing.")
        for (column, title, width) in [
            ("version", "Version", CGFloat(300)), ("changes", "Changes", CGFloat(240)),
            ("expires", "Age Limit", CGFloat(180))
        ] {
            let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("earlierVersions." + column))
            value.title = title
            value.width = width
            value.minWidth = column == "expires" ? 105 : 130
            table.addTableColumn(value)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        table.usesAlternatingRowBackgroundColors = true
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 42
        table.identifier = NSUserInterfaceItemIdentifier("earlierVersions.list")
        table.setAccessibilityLabel("Earlier versions of this file")
        table.doubleAction = #selector(compareSelected)
        table.target = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        status.identifier = NSUserInterfaceItemIdentifier("earlierVersions.status")
        form.add(status)
        for (button, name, action, label) in [
            (compareButton, "compare", #selector(compareSelected), "Compare this version with the open document"),
            (reviewButton, "review", #selector(reviewSelected), "Review changes from the previous retained version"),
            (nameButton, "name", #selector(nameSelected), "Give this version a name"),
            (copyButton, "copy", #selector(copySelected), "Save this version’s bytes to a new file"),
            (refreshButton, "refresh", #selector(refreshSelected), "Refresh earlier versions")
        ] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.identifier = NSUserInterfaceItemIdentifier("earlierVersions." + name)
            button.setAccessibilityLabel(label)
        }
        let actions = NSStackView(views: [compareButton, reviewButton, nameButton, copyButton, refreshButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        form.add(actions)
        form.window.contentMinSize = NSSize(width: 700, height: 380)
        let done = form.button("Done", identifier: "earlierVersions.done", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [table, compareButton, reviewButton, nameButton, copyButton, refreshButton, done])
        form.window.initialFirstResponder = table
    }

    @objc private func refreshSelected() { loadVersions() }
    private func loadVersions(preserveStatus: Bool = false) {
        guard actionTask == nil else { return }
        let previousListing = listing, previousSummary = summaryTask
        previousListing?.cancel()
        previousSummary?.cancel()
        preview = nil
        guard isCurrent else {
            report(LocalHistoryError.changed)
            updateButtons()
            return
        }
        let selectedID = selected?.version.id
        let path = self.path, store = self.store
        if !preserveStatus { status.stringValue = "Loading earlier versions…" }
        listing = Task { [weak self] in
            if let previousListing { await previousListing.value }
            if let previousSummary { await previousSummary.value }
            guard !Task.isCancelled, let self else { return }
            defer {
                if !Task.isCancelled {
                    self.listing = nil
                    self.updateButtons()
                }
            }
            do {
                let versions = try await Self.onWorker { cancellation in
                    try store.reviewList(forPath: path, isCancelled: { cancellation.isCancelled })
                }
                try self.validate()
                self.updatingRows = true
                self.rows = versions.map { Row(version: $0) }
                self.table.reloadData()
                if !versions.isEmpty {
                    let selected = versions.firstIndex { $0.id == selectedID } ?? 0
                    self.table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                }
                self.updatingRows = false
                if versions.isEmpty {
                    self.status.stringValue = "No earlier versions of this file are kept."
                } else if !preserveStatus {
                    self.status.stringValue = ""
                }
                self.summarizeSelection()
            } catch {
                if !Task.isCancelled && self.form.acceptsActions { self.report(error) }
            }
        }
        updateButtons()
    }

    private func updateButtons() {
        let current = isCurrent && listing == nil && actionTask == nil
        let versionFitsCompare = selected.map { $0.version.byteCount <= SizePolicy.standard.comparisonText } ?? false
        compareButton.isEnabled =
            current && versionFitsCompare
            && (document?.editor.byteLength ?? Int.max) <= SizePolicy.standard.comparisonText
        let canReview: Bool
        switch selected?.summary {
        case .unchanged, .counts, .limited, .large: canReview = true
        default: canReview = false
        }
        let pairFitsCompare =
            timelinePair?.versions.allSatisfy { $0.byteCount <= SizePolicy.standard.comparisonText } ?? false
        reviewButton.isEnabled = current && pairFitsCompare && canReview
        nameButton.isEnabled = current && selected != nil
        copyButton.isEnabled = current && selected != nil
        refreshButton.isEnabled = current
    }

    private func validate() throws {
        try Task.checkCancellation()
        guard isCurrent, form.acceptsActions, form.window.isVisible else { throw LocalHistoryError.changed }
    }

    private func summarizeSelection() {
        let preceding = summaryTask
        preceding?.cancel()
        preview = nil
        guard let pair = timelinePair, isCurrent else {
            updateButtons()
            return
        }
        let path = self.path, store = self.store, name = documentName
        guard let index = selectedIndex else { return }
        if pair.versions.contains(where: { $0.byteCount > Self.summaryByteLimit }) {
            setSummary(.large, for: pair, at: index)
            return
        }
        setSummary(.pending, for: pair, at: index)
        summaryTask = Task { [weak self] in
            do {
                // Keep one preview in flight for this panel, including time needed for a
                // cancelled worker to release its history buffers and finish the store read.
                await preceding?.value
                try Task.checkCancellation()
                let capture = try await Self.capture(
                    pair, path: path, name: name, store: store, limit: Self.summaryByteLimit)
                let value = await Self.summary(older: capture.previous, newer: capture.selected)
                try Task.checkCancellation()
                guard let self else { return }
                try self.validate()
                self.preview = (pair, capture)
                self.setSummary(value, for: pair, at: index)
            } catch {
                guard !Task.isCancelled, let self, self.form.acceptsActions else { return }
                self.setSummary(Self.summaryFailure(error), for: pair, at: index)
                if self.timelinePair == pair { self.report(error) }
            }
        }
    }
    private func setSummary(_ value: Summary, for pair: TimelinePair, at index: Int) {
        guard timelinePair == pair, selectedIndex == index else { return }
        rows[index].summary = value
        table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 1))
        updateButtons()
    }
    private static func summaryFailure(_ error: Error) -> Summary {
        if (error as? LocalHistoryError) == .changed { return .stale }
        if (error as? ReviewRejection) == .budgetExceeded { return .large }
        if let error = error as? PrivateFileError, case .tooLarge = error { return .large }
        return .unavailable
    }
    nonisolated static func onWorker<T: Sendable>(
        _ work: @escaping @Sendable (ReviewCancellation) throws -> T
    ) async throws -> T {
        let cancellation = ReviewCancellation()
        let task = Task.detached(priority: .utility) { try work(cancellation) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
            task.cancel()
        }
    }
    private nonisolated static func capture(
        _ pair: TimelinePair, path: String, name: String, store: LocalHistoryStore, limit: Int
    ) async throws -> CapturedPair {
        try await onWorker { cancellation in
            let bytes = try store.readReviewedVersions(
                pair.versions, forPath: path, maximumBytes: limit, isCancelled: { cancellation.isCancelled })
            try Task.checkCancellation()
            let previous = try LocalHistory.snapshot(bytes[0], of: pair.previous, name: name)
            let selected = try LocalHistory.snapshot(bytes[1], of: pair.selected, name: name)
            guard previous.bytes.count <= limit, selected.bytes.count <= limit else {
                throw ReviewRejection.budgetExceeded
            }
            return CapturedPair(previous: previous, selected: selected)
        }
    }

    nonisolated static func summary(older: TextSnapshot, newer: TextSnapshot) async -> Summary {
        var policy = ReviewDiffPolicy.default
        policy.maximumWork = 8_000_000
        policy.seconds = 0.5
        let changes = await FirstPartyReviewDiff().compare(
            older, newer, policy: policy, token: ReviewCancellation(), hooks: .init())
        guard changes.completeness == .complete else { return .limited }
        if changes.blocks.isEmpty { return .unchanged }
        var added = 0, removed = 0
        for block in changes.blocks {
            guard !Task.isCancelled else { return .limited }
            added += lineCount(newer.bytes, block.modified)
            removed += lineCount(older.bytes, block.original)
        }
        return .counts(added: added, removed: removed)
    }

    /// Whole lines touched by a byte range: each line break counts, and a final unterminated
    /// line counts once. CRLF counts once.
    nonisolated static func lineCount(_ bytes: Data, _ range: ReviewByteRange) -> Int {
        guard range.lower >= 0, range.upper <= bytes.count, range.lower < range.upper else { return 0 }
        var count = 0, previousCR = false
        for index in range.lower..<range.upper {
            if index.isMultiple(of: 4096), Task.isCancelled { return 0 }
            let byte = bytes[index]
            if byte == 10 {
                count += 1
                previousCR = false
            } else if byte == 13 {
                if previousCR { count += 1 }
                previousCR = true
            } else {
                if previousCR { count += 1 }
                previousCR = false
            }
        }
        if previousCR { count += 1 } else if bytes[range.upper - 1] != 10 { count += 1 }
        return count
    }

    private func summaryText(for row: Row) -> String {
        if row.version.earlierVersionsPruned == true { return "Earlier copies expired" }
        if rows.last?.version.id == row.version.id { return "No earlier copy retained" }
        switch row.summary {
        case .pending: return selected?.version.id == row.version.id ? "Checking…" : "Select to review"
        case .unchanged: return "No text changes"
        case .counts(let added, let removed): return "+\(added) −\(removed) lines"
        case .limited: return "Summary limit reached"
        case .large:
            if let index = rows.firstIndex(where: { $0.version.id == row.version.id }),
                rows.indices.contains(index + 1),
                [row.version, rows[index + 1].version].contains(where: {
                    $0.byteCount > SizePolicy.standard.comparisonText
                })
            {
                return "Too large for Compare"
            }
            return "Too large for a short summary"
        case .unavailable: return "Text preview unavailable"
        case .stale: return "Versions changed. Refresh."
        }
    }

    private func expiryText(_ version: LocalHistoryVersion) -> String {
        let expiry = version.savedAt.addingTimeInterval(store.limits.maximumAge)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        if expiry <= Date() { return "Age limit passed" }
        return formatter.string(from: expiry)
    }

    private func nameText(_ version: LocalHistoryVersion) -> String {
        let when = LocalHistory.title(version)
        return version.name.map { $0 + " · " + when } ?? when
    }

    private func runAction(
        _ progress: String, refreshAfter: Bool = false, operation: @escaping () async throws -> String?
    ) {
        guard actionTask == nil else { return }
        status.stringValue = progress
        actionTask = Task { [weak self] in
            guard let self else { return }
            var succeeded = false
            defer {
                self.actionTask = nil
                self.updateButtons()
                if succeeded, refreshAfter { self.loadVersions(preserveStatus: true) }
            }
            do {
                try self.validate()
                let message = try await operation()
                if !Task.isCancelled && self.form.acceptsActions {
                    self.status.stringValue = message ?? ""
                    succeeded = true
                }
            } catch {
                guard !Task.isCancelled, self.form.acceptsActions else { return }
                if (error as? LocalHistoryError) == .changed, let pair = self.timelinePair,
                    let index = self.selectedIndex
                {
                    self.preview = nil
                    self.setSummary(.stale, for: pair, at: index)
                }
                self.report(error)
            }
        }
        updateButtons()
    }

    private func report(_ error: Error) {
        switch error {
        case PreparedOutputFailure.changed:
            status.stringValue = "The destination already exists or has changed. Choose a new file."
        case PrivateFileError.unsafeLocation:
            status.stringValue = "That location could not be used safely. Choose another file."
        case CompareOpenFailure.limit, ReviewRejection.budgetExceeded, ReviewRejection.closed,
            ReviewRejection.bytesChanged, ReviewRejection.revisionChanged, ReviewRejection.reloaded:
            status.stringValue = CompareService.message(error)
        default:
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func compareSelected() {
        guard compareButton.isEnabled, let version = selected?.version, let document, let service else { return }
        runAction("Opening comparison…") {
            _ = try await service.compareEarlier(document, version: version, validateBeforePresentation: self.validate)
            return nil
        }
    }

    @objc private func reviewSelected() {
        guard reviewButton.isEnabled, let pair = timelinePair, let service else { return }
        let cached = preview.flatMap { $0.0 == pair ? $0.1 : nil }
        let path = self.path, store = self.store, name = documentName
        runAction("Opening earlier changes…") {
            // Verify the selected entries again. When a short preview exists, reuse its exact
            // captured text. Larger pairs use the same decoder and the ordinary Compare limit.
            let capture = try await Self.capture(
                pair, path: path, name: name, store: store, limit: SizePolicy.standard.comparisonText)
            try self.validate()
            guard self.timelinePair == pair else { throw LocalHistoryError.changed }
            let comparison = try await service.open(
                original: .snapshot(cached?.previous ?? capture.previous),
                modified: .snapshot(cached?.selected ?? capture.selected),
                provenance: (.localHistory, .localHistory), allowsPatchFileExport: false
            ) {
                try await Self.onWorker { cancellation in
                    try store.validateReviewedVersions(
                        pair.versions, forPath: path, isCancelled: { cancellation.isCancelled })
                }
                try self.validate()
                guard self.timelinePair == pair else { throw LocalHistoryError.changed }
            }
            comparison.selectFirstChange()
            return nil
        }
    }

    @objc private func nameSelected() {
        guard nameButton.isEnabled, let version = selected?.version, let document else { return }
        let path = self.path, store = self.store
        let prompt = VersionNamePrompt(name: version.name, when: LocalHistory.title(version)) { [weak self] name in
            guard let self else { return }
            self.runAction("Saving name…", refreshAfter: true) {
                try await Self.onWorker { cancellation in
                    try store.setReviewedName(name, forPath: path, version: version) { [weak document] in
                        cancellation.isCancelled || document?.diskURL?.path.utf8.elementsEqual(path.utf8) != true
                    }
                }
                return name.map { "Named this version “\($0)”. Its expiry limits still apply." }
                    ?? "Removed the name from this version."
            }
        }
        prompt.show(parent: form.window)
    }

    @objc private func copySelected() {
        guard copyButton.isEnabled, let version = selected?.version, let document else { return }
        let path = self.path, store = self.store, stage = stageCopy
        runAction("Choose a new filename…") {
            guard let url = await self.copyDestination() else { return nil }
            try self.validate()
            guard !Self.isDocument(url, of: document) else {
                throw WorkspaceError.invalid("That is the document’s own location. Choose a new file.")
            }
            self.status.stringValue = "Preparing a copy…"
            let (bytes, directory) = try await Self.onWorker { cancellation in
                let directory = try PrivateFileStore.captureMissingOutputDirectory(for: url)
                let values = try store.readReviewedVersions(
                    [version], forPath: path, maximumBytes: SizePolicy.standard.privateOutput,
                    isCancelled: { cancellation.isCancelled })
                return (values[0], directory)
            }
            let staged = try await stage(bytes, url, directory)
            defer { staged.cancel() }
            try await Self.onWorker { cancellation in
                try store.validateReviewedVersions([version], forPath: path, isCancelled: { cancellation.isCancelled })
            }
            try self.validate()
            guard !Self.isDocument(url, of: document) else {
                throw WorkspaceError.invalid("That is the document’s own location. Choose a new file.")
            }
            try staged.commit(requireMissing: true)
            return "Saved a copy of this version."
        }
    }

    private func copyDestination() async -> URL? {
        let window = form.window
        if let chooseCopyDestination { return await chooseCopyDestination(window) }
        let panel = NSSavePanel()
        panel.title = "Save a Copy of This Version"
        panel.message = "Write the exact retained bytes to a new file. Existing files are preserved."
        let original = documentName as NSString
        let base = original.deletingPathExtension
        let suffix = original.pathExtension
        panel.nameFieldStringValue =
            suffix.isEmpty ? base + " — earlier version" : base + " — earlier version." + suffix
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    static func isDocument(_ url: URL, of document: TextDocument?) -> Bool {
        guard let saved = document?.diskURL else { return false }
        let destination = TextDocument.canonicalDiskURL(url)
        if destination.path == saved.path { return true }
        let parent = destination.deletingLastPathComponent()
        var chosenParent = stat(), originalParent = stat()
        guard stat(parent.path, &chosenParent) == 0,
            stat(saved.deletingLastPathComponent().path, &originalParent) == 0,
            chosenParent.st_dev == originalParent.st_dev, chosenParent.st_ino == originalParent.st_ino
        else { return false }
        if destination.lastPathComponent == saved.lastPathComponent { return true }
        guard let volume = try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
            volume.volumeSupportsCaseSensitiveNames == false
        else { return false }
        return destination.lastPathComponent.compare(saved.lastPathComponent, options: [.caseInsensitive])
            == .orderedSame
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !updatingRows { summarizeSelection() }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let value = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "earlierVersions.version": text = nameText(value.version)
        case "earlierVersions.changes": text = summaryText(for: value)
        default: text = expiryText(value.version)
        }
        let label = NSTextField(wrappingLabelWithString: text)
        label.maximumNumberOfLines = 2
        label.identifier = NSUserInterfaceItemIdentifier(column.identifier.rawValue + "." + value.version.id.uuidString)
        label.toolTip = text
        label.setAccessibilityLabel(text)
        if column.identifier.rawValue != "earlierVersions.version" { label.textColor = .secondaryLabelColor }
        return label
    }
}

/// A small, owned prompt for one version's name (035). Blank removes the name.
@MainActor private final class VersionNamePrompt: NSObject {
    private let form = FormPanel(
        title: "Name This Version", identifier: "earlierVersion.name", size: NSSize(width: 520, height: 190))
    private let done: (String?) -> Void
    init(name: String?, when: String, done: @escaping (String?) -> Void) {
        self.done = done
        super.init()
        form.retainPresentationOwner(self)
        form.note(when + ". A name labels these exact bytes; it does not extend how long they are kept.")
        let field = form.field("Name", value: name ?? "", identifier: "earlierVersion.name.field")
        form.window.initialFirstResponder = field
        let save = form.button("Save Name", identifier: "earlierVersion.name.save") { [weak self] in
            guard let self, self.form.commitEditing() else { return }
            self.done(LocalHistoryStore.normalizedVersionName(field.stringValue))
            self.form.close()
        }
        save.keyEquivalent = "\r"
        let cancel = form.button("Cancel", identifier: "earlierVersion.name.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [field, save, cancel])
    }
    func show(parent: NSWindow?) {
        form.show(parent: parent)
    }
}
