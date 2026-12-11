// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// 034 and 035: the earlier versions kept for one file. Each row says when the save happened,
/// what that save changed and when it can expire; a row can be labelled with a name and copied
/// out. Nothing here writes the document, and naming never extends retention.
@MainActor final class EarlierVersionsPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum Summary: Equatable {
        case pending, unchanged, counts(added: Int, removed: Int), limited, large
    }
    struct Row {
        let version: LocalHistoryVersion
        var summary: Summary = .pending
    }
    private weak var service: CompareService?
    private weak var document: TextDocument?
    private let path: String
    private let limits: LocalHistoryLimits
    private let form: FormPanel
    private let table = NSTableView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private let compareButton = NSButton(title: "Compare…", target: nil, action: nil)
    private let reviewButton = NSButton(title: "Review Changes…", target: nil, action: nil)
    private let nameButton = NSButton(title: "Name…", target: nil, action: nil)
    private let copyButton = NSButton(title: "Save Copy…", target: nil, action: nil)
    private var rows: [Row]
    private var summaries: Task<Void, Never>?
    private var namePrompt: VersionNamePrompt?
    private var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }
    /// The largest pair of versions a short summary is computed for. Larger saves still compare
    /// in the ordinary window; only the row summary is skipped.
    nonisolated private static let summaryByteLimit = 2 * 1024 * 1024

    init(
        service: CompareService, document: TextDocument, versions: [LocalHistoryVersion], path: String,
        limits: LocalHistoryLimits
    ) {
        self.service = service
        self.document = document
        self.path = path
        self.limits = limits
        rows = versions.map { Row(version: $0) }
        form = FormPanel(
            title: "Earlier Versions of “\(document.displayName ?? "")”", identifier: "TextTank.EarlierVersions",
            size: NSSize(width: 820, height: 440))
        super.init()
    }

    func show() {
        build()
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.summaries?.cancel()
            self?.summaries = nil
            self?.namePrompt = nil
            self?.onClose?()
        }
        table.reloadData()
        if !rows.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        updateButtons()
        form.show()
        form.window.makeFirstResponder(table)
        computeSummaries()
    }

    var isVisible: Bool { form.window.isVisible }
    var onClose: (() -> Void)?
    func close() { form.close() }
    func showAgain() {
        form.window.makeKeyAndOrderFront(nil)
        refreshVersions()
    }

    private func build() {
        guard form.body.arrangedSubviews.isEmpty else { return }
        form.note(
            "TextTank keeps up to \(limits.versionsPerFile) versions for \(Int(limits.maximumAge / 86_400)) days as private copies. Each row says how that version differs from the file's saved bytes. A name labels the exact bytes of one save; it does not keep them longer. Save Copy writes those bytes to a file you choose."
        )
        for (column, title, width) in [
            ("version", "Version", CGFloat(300)), ("changes", "Changes", CGFloat(240)),
            ("expires", "Expires", CGFloat(180))
        ] {
            let value = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("earlierVersions." + column))
            value.title = title
            value.width = width
            value.minWidth = 120
            table.addTableColumn(value)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 24
        table.identifier = NSUserInterfaceItemIdentifier("earlierVersions.list")
        table.setAccessibilityLabel("Earlier versions of this file")
        table.doubleAction = #selector(compareSelected)
        table.target = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        status.identifier = NSUserInterfaceItemIdentifier("earlierVersions.status")
        form.add(status)
        for (button, action, label) in [
            (compareButton, #selector(compareSelected), "Compare this version with the open document"),
            (reviewButton, #selector(reviewSelected), "Compare this version and go to its first changed lines"),
            (nameButton, #selector(nameSelected), "Give this version a name"),
            (copyButton, #selector(copySelected), "Save this version's bytes to a file you choose")
        ] {
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
        }
        compareButton.identifier = NSUserInterfaceItemIdentifier("earlierVersions.compare")
        reviewButton.identifier = NSUserInterfaceItemIdentifier("earlierVersions.review")
        nameButton.identifier = NSUserInterfaceItemIdentifier("earlierVersions.name")
        copyButton.identifier = NSUserInterfaceItemIdentifier("earlierVersions.copy")
        let actions = NSStackView(views: [compareButton, reviewButton, nameButton, copyButton])
        actions.orientation = .horizontal
        actions.spacing = 8
        form.add(actions)
        form.button("Done", identifier: "earlierVersions.done", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [table, compareButton, reviewButton, nameButton, copyButton])
        form.window.initialFirstResponder = table
    }

    private func refreshVersions() {
        do { rows = try LocalHistory.store.versions(forPath: path).map { Row(version: $0) } } catch {
            status.stringValue = "The earlier versions could not be read. " + error.localizedDescription
            return
        }
        table.reloadData()
        if !rows.isEmpty {
            let row = max(0, min(table.selectedRow, rows.count - 1))
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        updateButtons()
        computeSummaries()
    }

    private func updateButtons() {
        let row = selected
        compareButton.isEnabled = row != nil
        reviewButton.isEnabled = row != nil
        nameButton.isEnabled = row != nil
        copyButton.isEnabled = row != nil
    }

    /// Each summary says what that save changed, comparing it with the version kept before it.
    /// Work is sequential, bounded and cancellable; a pair too large for a short summary says so.
    private func computeSummaries() {
        summaries?.cancel()
        guard !rows.isEmpty else { return }
        let listed = rows
        let name = document?.displayName ?? ""
        let store = LocalHistory.store
        let path = self.path
        summaries = Task { [weak self] in
            guard let self else { return }
            let current = await Self.savedSnapshot(path: path, name: name)
            await Self.computeSummaries(
                versions: listed.map(\.version), current: current, path: path, store: store,
                isCancelled: { Task.isCancelled }
            ) { index, summary in
                guard self.rows.indices.contains(index),
                    self.rows[index].version.id == listed[index].version.id
                else { return }
                self.rows[index].summary = summary
                self.table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(0..<3))
            }
        }
    }

    /// One row at a time, in order, for exactly the versions listed. Shared with the checks so a
    /// list that grows or shrinks cannot run past its rows.
    @MainActor static func computeSummaries(
        versions: [LocalHistoryVersion], current: TextSnapshot?, path: String, store: LocalHistoryStore,
        isCancelled: () -> Bool, apply: (Int, Summary) -> Void
    ) async {
        for index in versions.indices {
            if isCancelled() { return }
            let value: Summary
            if let current {
                value = await summary(version: versions[index], current: current, path: path, store: store)
            } else {
                value = .limited
            }
            if isCancelled() { return }
            apply(index, value)
        }
    }

    /// The saved file's current text, read once for every row. Nil when it is missing, too
    /// large or not local; the rows then say the summary is limited.
    private nonisolated static func savedSnapshot(path: String, name: String) async -> TextSnapshot? {
        await Task.detached {
            do {
                let url = URL(fileURLWithPath: path)
                let read = try FileResidency.withoutDownloads {
                    try FileResidency.requireLocal(url)
                    return try WorkspaceStore.captureRegularFile(url, maximumBytes: summaryByteLimit)
                }
                let decoded = try FileCodec.decode(read.data)
                return try TextSnapshot(
                    bytes: Data(decoded.text.utf8), source: .file(UUID()), label: name,
                    format: decoded.format, inputScope: .comparison)
            } catch { return nil }
        }.value
    }

    nonisolated static func summary(
        version: LocalHistoryVersion, current: TextSnapshot, path: String,
        store: LocalHistoryStore
    ) async -> Summary {
        guard version.byteCount <= summaryByteLimit else { return .large }
        guard
            let saved = try? LocalHistory.snapshot(
                store.data(forPath: path, version: version.id), of: version, name: current.label)
        else { return .limited }
        return await summary(older: saved, newer: current)
    }
    /// The bounded line counts between two snapshots, as the row and Review Changes read them.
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

    private func summaryText(_ summary: Summary) -> String {
        switch summary {
        case .pending: return "Checking…"
        case .unchanged: return "No changes"
        case .counts(let added, let removed): return "+\(added) −\(removed) lines"
        case .limited: return "Summary limited; compare to review"
        case .large: return "Too large for a short summary"
        }
    }

    private func expiryText(_ version: LocalHistoryVersion) -> String {
        let expiry = version.savedAt.addingTimeInterval(limits.maximumAge)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        if expiry <= Date() { return "Expires at the next cleanup" }
        return "Expires " + formatter.string(from: expiry)
    }

    private func nameText(_ version: LocalHistoryVersion) -> String {
        let when = LocalHistory.title(version)
        return version.name.map { $0 + " · " + when } ?? when
    }

    @objc private func compareSelected() {
        guard let row = selected, let document, let service else { return }
        do { try service.compareEarlier(document, version: row.version) } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func reviewSelected() {
        guard let row = selected, let document, let service else { return }
        do { try service.reviewEarlierChanges(document, version: row.version) } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func nameSelected() {
        guard let row = selected else { return }
        let prompt = VersionNamePrompt(name: row.version.name, when: LocalHistory.title(row.version)) {
            [weak self] name in
            guard let self else { return }
            do {
                try LocalHistory.store.setName(name, forPath: self.path, version: row.version.id)
                self.status.stringValue =
                    name.map { "Named this version “\($0)”. It expires with the same limits." }
                    ?? "Removed the name from this version."
                self.refreshVersions()
            } catch {
                self.status.stringValue = "The name could not be saved. " + error.localizedDescription
            }
        }
        namePrompt = prompt
        prompt.show(parent: form.window)
    }

    @objc private func copySelected() {
        guard let row = selected, let document else { return }
        let panel = NSSavePanel()
        panel.title = "Save a Copy of This Version"
        panel.message =
            "Write the exact bytes kept for this version to a new file. An existing file is never replaced, and your document and its history are not changed."
        let original = document.displayName ?? "Earlier Version"
        let base = (original as NSString).deletingPathExtension
        let suffix = (original as NSString).pathExtension
        panel.nameFieldStringValue =
            suffix.isEmpty ? base + " — earlier version" : base + " — earlier version." + suffix
        panel.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            guard !Self.isDocument(url, of: document) else {
                self.status.stringValue =
                    "That is this document's own file. Choose a different file so the document is not changed."
                return
            }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                self.status.stringValue =
                    "That file already exists. Choose a name that does not exist yet; Save Copy never replaces a file."
                return
            }
            self.writeCopy(of: row.version, to: url)
        }
    }

    /// Save Copy writes a new file; the document's own saved file is never an acceptable target.
    @MainActor static func isDocument(_ url: URL, of document: TextDocument?) -> Bool {
        guard let document, let saved = document.diskURL else { return false }
        return url.standardizedFileURL.path == saved.standardizedFileURL.path
    }

    private func writeCopy(of version: LocalHistoryVersion, to url: URL) {
        status.stringValue = "Saving a copy…"
        Task { [weak self] in
            guard let self else { return }
            do {
                let bytes = try LocalHistory.store.data(forPath: self.path, version: version.id)
                let identity = try PreparedFileIdentity.capture(url)
                guard identity == .missing else { throw PrivateFileError.unsafeLocation }
                let staged = try await Task.detached {
                    try PrivateFileStore.prepareOutput(bytes, to: url, expectedTarget: .missing)
                }.value
                defer { staged.cancel() }
                try staged.commit(requireMissing: true)
                self.status.stringValue = "Saved a copy of this version."
            } catch {
                self.status.stringValue = "The copy could not be saved. " + error.localizedDescription
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let column = tableColumn else { return nil }
        let value = rows[row]
        let text: String
        switch column.identifier.rawValue {
        case "earlierVersions.version": text = nameText(value.version)
        case "earlierVersions.changes": text = summaryText(value.summary)
        default: text = expiryText(value.version)
        }
        let label = NSTextField(labelWithString: text)
        label.identifier = NSUserInterfaceItemIdentifier(column.identifier.rawValue + "." + value.version.id.uuidString)
        label.lineBreakMode = .byTruncatingTail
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
    private let field: NSTextField
    private let done: (String?) -> Void
    init(name: String?, when: String, done: @escaping (String?) -> Void) {
        field = NSTextField(string: name ?? "")
        self.done = done
        super.init()
        form.retainPresentationOwner(self)
        form.note(when + ". A name labels these exact bytes; it does not extend how long they are kept.")
        let caption = NSTextField(labelWithString: "Name")
        ControlPresentation.label("Name for this version", control: field, caption: caption)
        let row = NSStackView(views: [caption, field])
        row.spacing = 10
        form.add(row)
        form.window.initialFirstResponder = field
        let save = form.button("Save Name", identifier: "earlierVersion.name.save") { [weak self] in
            guard let self else { return }
            self.done(LocalHistoryStore.normalizedVersionName(self.field.stringValue))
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
        form.window.makeFirstResponder(field)
    }
}
