// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Names are in source order. Both the jump and the containing declaration use Scintilla bytes.
/// Function List has more names than the path bar, e.g. a class has a name but no callable scope.
struct OutlineEntry: Sendable {
    struct Key: Hashable, Sendable {
        let title: String
        let occurrence: Int
    }
    let key: Key
    let name: NSRange
    let start: Int
    let line: Int
    let scope: NSRange?
    let level: Int
    let parent: Int?

    static func read(
        tree: TTStructureSnapshot, bytes: Data, headings: [MarkdownHeading]?, declarations: [DeclarationLocation],
        progress: Progress
    ) -> [Self]? {
        guard let names = tree.definitionNameRanges(in: bytes, progress: progress) else { return nil }
        var scopes = [NSRange: NSRange]()
        for item in declarations { scopes[item.name] = item.scope }
        var entries: [Self] = []
        var ancestors: [Int] = []
        var counts: [String: Int] = [:]
        var headingIndex = 0, line = 1, cursor = 0
        for value in names {
            let name = value.rangeValue
            guard !progress.isCancelled, name.length > 0, NSMaxRange(name) <= bytes.count else { return nil }
            while cursor < name.location {
                if bytes[cursor] == 13 || (bytes[cursor] == 10 && (cursor == 0 || bytes[cursor - 1] != 13)) {
                    line += 1
                }
                cursor += 1
            }
            let title: String, level: Int
            var start = name.location
            if let headings {
                while start > 0 && bytes[start - 1] != 10 && bytes[start - 1] != 13 { start -= 1 }
                level = headingLevel(bytes, name: name, start: start)
                if headingIndex < headings.count, headings[headingIndex].byte == start {
                    title = headings[headingIndex].title
                    headingIndex += 1
                } else {
                    title = label(bytes, name)
                }
                while let last = ancestors.last, entries[last].level >= level { ancestors.removeLast() }
            } else {
                title = label(bytes, name)
                level = 0
                start = scopes[name]?.location ?? start
                while let last = ancestors.last, let scope = entries[last].scope,
                    !NSLocationInRange(name.location, scope)
                {
                    ancestors.removeLast()
                }
            }
            let display = title.isEmpty ? label(bytes, name) : title
            let key = Key(title: display, occurrence: counts[display, default: 0])
            counts[display, default: 0] += 1
            entries.append(
                Self(
                    key: key, name: name, start: max(start, entries.last?.start ?? 0), line: line, scope: scopes[name],
                    level: level, parent: ancestors.last))
            if (level > 0 || scopes[name] != nil) && ancestors.count < 6 { ancestors.append(entries.count - 1) }
        }
        return entries
    }

    private static func label(_ bytes: Data, _ range: NSRange) -> String {
        let raw = bytes[range.location..<NSMaxRange(range)]
        return String(decoding: raw.prefix(512), as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(
            separator: " ")
            + (raw.count > 512 ? "…" : "")
    }

    /// The native query has already recognized a heading and excluded fenced examples.
    private static func headingLevel(_ bytes: Data, name: NSRange, start: Int) -> Int {
        var index = name.location
        while index > start && [9, 32].contains(bytes[index - 1]) { index -= 1 }
        let end = index
        while index > start && bytes[index - 1] == 35 { index -= 1 }
        if end > index { return min(6, end - index) }
        index = NSMaxRange(name)
        while index < bytes.count && [9, 10, 13, 32, 62].contains(bytes[index]) { index += 1 }
        return index < bytes.count && bytes[index] == 45 ? 2 : 1
    }
}

/// A second native list in the existing sidebar. It borrows a revision-checked structure map,
/// never owns a document, and has no timer. Caret moves only consult the current rows.
@MainActor final class DocumentOutline: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Row: NSObject {
        var entry: OutlineEntry
        var children: [Row] = []
        weak var parent: Row?
        init(_ entry: OutlineEntry) { self.entry = entry }
    }
    private final class Disclosure: NSObject {
        var collapsed = Set<OutlineEntry.Key>()
    }
    private let disclosure = NSMapTable<TextDocument, Disclosure>.weakToStrongObjects()
    private var restoring = false
    private var roots: [Row] = []
    private var rows: [Row] = []
    private weak var pane: EditorWindowController?
    private weak var document: TextDocument?
    private var snapshot: TTStructureSnapshot?
    private var progress: Progress?
    private var lastCaret: Int?
    private var current: Row?
    let list = WorkspaceBrowserOutline()
    let container = NSStackView()
    let status = NSTextField(labelWithString: "")
    let heading = NSTextField(labelWithString: "")
    private var lastTitle: String?
    static let title = Strings.text("outline.title", "Document Outline")

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("document.outline.name"))
        column.title = Self.title
        column.isEditable = false
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.outlineTableColumn = column
        list.headerView = nil
        list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        list.backgroundColor = .clear
        list.allowsTypeSelect = true
        list.setAccessibilityLabel(Self.title)
        list.setAccessibilityHelp(
            Strings.text(
                "outline.help",
                "Press Return to go to the selected heading or symbol. Press Escape to return to the editor."))
        list.dataSource = self
        list.delegate = self
        list.target = self
        list.doubleAction = #selector(openClicked)
        list.onReturn = { [weak self] in self?.openSelected() }
        list.menuForRow = { [weak self] in self?.sectionMenu($0) }
        list.registerForDraggedTypes([Self.moveType])
        list.setDraggingSourceOperationMask(.move, forLocal: true)
        list.setDraggingSourceOperationMask([], forLocal: false)
        let scroll = NSScrollView()
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        heading.stringValue = Self.title
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        heading.font = .preferredFont(forTextStyle: .headline)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 4
        for view in [heading, scroll, status] {
            container.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        }
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    private func message(_ value: String) {
        guard value != status.stringValue else { return }
        status.stringValue = value
        status.toolTip = value
        if list.window?.firstResponder === list, !value.hasSuffix("…") { Announce.say(value, from: list) }
    }

    private func supported(_ doc: TextDocument) -> Bool {
        guard let grammar = doc.structureGrammar,
            EditorServices.current?.languages?.customizedFunctionLists.contains(doc.languageIdentifier) != true
        else { return false }
        return TTStructureSnapshot.supportsDefinitionNames(grammar: grammar)
    }
    var hasCurrentRows: Bool {
        guard let document, let snapshot, progress == nil, !rows.isEmpty else { return false }
        return document.structureMap === snapshot && supported(document)
    }
    func refresh(_ active: EditorWindowController?) { refresh(active, indexedBytes: nil) }

    private func refresh(_ active: EditorWindowController?, indexedBytes: Data?) {
        guard let active, let doc = active.document as? TextDocument, doc.isOpen, !active.isRetired else {
            reset()
            message(Strings.text("outline.none", "Open a document to see its outline."))
            return
        }
        if active !== pane || doc !== document {
            reset()
            pane = active
            document = doc
            doc.observeOutlineIndex { [weak self, weak active, weak doc] tree, bytes in
                guard let self, let active, let doc, self.pane === active, active.isActiveTab,
                    self.document === doc, active.document === doc, doc.structureMap === tree
                else { return }
                self.refresh(active, indexedBytes: bytes)
            }
        }
        if let title = doc.displayName, lastTitle != title {
            lastTitle = title
            heading.stringValue = Self.title + " · " + WorkspaceReferencePresentation.singleLine(title)
            heading.toolTip = heading.stringValue
        }
        guard doc.editor.byteLength <= SizePolicy.standard.functionNavigation else {
            clear()
            message(Strings.text("outline.large", "Outline unavailable above 2 MiB."))
            return
        }
        guard supported(doc) else {
            clear()
            message(Strings.text("outline.unsupported", "No native outline for this language."))
            return
        }
        guard let tree = doc.structureMap else {
            invalidate()
            message(Strings.text("outline.waiting", "No current outline."))
            return
        }
        if tree === snapshot {
            if progress == nil { followCaret() }
            return
        }
        invalidate()
        snapshot = tree
        guard let bytes = indexedBytes ?? doc.editor.checkedUTF8Data else {
            unavailable()
            return
        }
        let token = Progress(totalUnitCount: 1)
        progress = token
        if rows.isEmpty { message(Strings.text("outline.reading", "Reading outline…")) }
        let headings = doc.structureGrammar == "markdown" ? doc.markdownHeadings : nil
        let declarations = doc.declarationLocations
        let worker = Task.detached(priority: .utility) {
            OutlineEntry.read(tree: tree, bytes: bytes, headings: headings, declarations: declarations, progress: token)
        }
        Task { @MainActor [weak self, weak active, weak doc] in
            let entries = await worker.value
            guard let self, self.progress === token, let active, let doc, active.isActiveTab, doc.isOpen,
                active.document === doc, tree === doc.structureMap, self.supported(doc)
            else { return }
            self.progress = nil
            guard let entries else {
                self.unavailable()
                return
            }
            self.present(entries, in: doc)
        }
    }

    private func unavailable() {
        clearRows()
        message(Strings.text("outline.unavailable", "Couldn’t read the entire outline."))
    }

    func reset() {
        document?.observeOutlineIndex(nil)
        clear()
        pane = nil
        document = nil
        if lastTitle != nil {
            lastTitle = nil
            heading.stringValue = Self.title
            heading.toolTip = nil
        }
    }
    /// Keep the last visible rows during incremental indexing. A stale snapshot can never navigate.
    private func invalidate() {
        drag = nil
        progress?.cancel()
        progress = nil
        snapshot = nil
        lastCaret = nil
    }
    private func clear() {
        invalidate()
        clearRows()
    }
    private func clearRows() {
        guard !rows.isEmpty else { return }
        current = nil
        rows.removeAll()
        roots.removeAll()
        list.deselectAll(nil)
        list.reloadData()
    }

    private func present(_ entries: [OutlineEntry], in doc: TextDocument) {
        list.setAccessibilityHelp(
            doc.structureGrammar == "markdown"
                ? Strings.text(
                    "section.move.help",
                    "Press Return to go to a heading or Escape to return to the editor. With editable Source visible, press Control-Return to review a section move."
                )
                : Strings.text(
                    "outline.help",
                    "Press Return to go to the selected heading or symbol. Press Escape to return to the editor."))
        let state = disclosure.object(forKey: doc) ?? Disclosure()
        disclosure.setObject(state, forKey: doc)
        restoring = true
        defer { restoring = false }
        // Body edits usually leave the outline unchanged. Update only the jump targets and visible line numbers.
        if !rows.isEmpty, rows.count == entries.count,
            zip(rows, entries).allSatisfy({ $0.entry.key == $1.key && $0.entry.parent == $1.parent })
        {
            for (row, entry) in zip(rows, entries) { row.entry = entry }
            let visible = list.rows(in: list.visibleRect)
            if visible.length > 0 {
                list.reloadData(
                    forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)), columnIndexes: [0])
            }
            followCaret()
            return
        }
        let selected = (list.item(atRow: list.selectedRow) as? Row)?.entry.key
        clearRows()
        for entry in entries {
            let row = Row(entry)
            if let parent = entry.parent {
                rows[parent].children.append(row)
                row.parent = rows[parent]
            } else {
                roots.append(row)
            }
            rows.append(row)
        }
        if !state.collapsed.isEmpty { state.collapsed.formIntersection(entries.map(\.key)) }
        list.reloadData()
        guard !rows.isEmpty else {
            message(Strings.text("outline.empty", "No headings or symbols found."))
            return
        }
        list.expandItem(nil, expandChildren: true)
        for row in rows.reversed() where state.collapsed.contains(row.entry.key) { list.collapseItem(row) }
        if list.window?.firstResponder === list, let selected,
            let match = rows.first(where: { $0.entry.key == selected })
        {
            let index = list.row(forItem: match)
            if index >= 0 { list.selectRowIndexes([index], byExtendingSelection: false) }
        }
        followCaret()
    }

    /// A closed ancestor represents the current section without reopening it. The arrow-key
    /// selection stays independent while browsing the list.
    private func followCaret() {
        guard let pane, !rows.isEmpty, snapshot != nil, progress == nil else { return }
        let caret = pane.activeEditor.selectionCaret
        guard caret != lastCaret else { return }
        let first = lastCaret == nil
        lastCaret = caret
        var low = 0, high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].entry.start <= caret { low = middle + 1 } else { high = middle }
        }
        var match: Row? = low == 0 ? nil : rows[low - 1]
        while let row = match, let scope = row.entry.scope, !NSLocationInRange(caret, scope) {
            match = row.parent
        }
        while let row = match, list.row(forItem: row) < 0 { match = row.parent }
        if current === match && !first { return }
        if current !== match {
            let old = current
            current = match
            for case let row? in [old, current] where list.row(forItem: row) >= 0 { list.reloadItem(row) }
        }
        if let match {
            let index = list.row(forItem: match)
            if index >= 0 && (list.window?.firstResponder !== list || list.selectedRow < 0) {
                list.selectRowIndexes([index], byExtendingSelection: false)
                list.scrollRowToVisible(index)
            }
            message(String(format: Strings.text("outline.current", "Current: %@"), match.entry.key.title))
        } else {
            if list.window?.firstResponder !== list { list.deselectAll(nil) }
            message(Strings.text("outline.choose", "Press Return to go to a selection."))
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) { disclosureChanged(notification, opened: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { disclosureChanged(notification, opened: false) }
    private func disclosureChanged(_ note: Notification, opened: Bool) {
        guard !restoring, let row = note.userInfo?["NSObject"] as? Row, let document,
            let state = disclosure.object(forKey: document)
        else { return }
        if opened { state.collapsed.remove(row.entry.key) } else { state.collapsed.insert(row.entry.key) }
        lastCaret = nil
        followCaret()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Row)?.children.count ?? roots.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Row)?.children ?? roots)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Row)?.children.isEmpty == false
    }
    func outlineView(_ outlineView: NSOutlineView, objectValueFor tableColumn: NSTableColumn?, byItem item: Any?)
        -> Any?
    {
        guard let row = item as? Row else { return nil }
        let line = row.entry.line
        let suffix = row === current ? " ✓" : ""
        return "\(row.entry.key.title) · \(Strings.number(line))\(suffix)"
    }

    @objc private func openClicked() { open(row: list.clickedRow) }
    private func openSelected() { open(row: list.selectedRow) }
    private func open(row index: Int) {
        guard index >= 0, index < list.numberOfRows, let row = list.item(atRow: index) as? Row, let pane, let document,
            !CompareCommandScope.blocksWorkspace, pane.isActiveTab, !pane.host.hasAttachedSheet, !pane.isRetired,
            pane.document === document, document.isOpen, hasCurrentRows
        else {
            let error = Strings.text("outline.changed", "Select a heading or symbol in the current outline.")
            Announce.say(error, from: list)
            return
        }
        if pane.viewMode == .preview {
            guard pane.setViewMode(.both, movingFocus: false), hasCurrentRows, pane.isActiveTab else { return }
        }
        let editor = pane.activeEditor
        guard EditorLifetime.document(for: editor) === document else { return }
        let origin = VisitedPlace(pane)
        let range = row.entry.name
        let jump = { editor.setSelectionAnchor(range.location, caret: NSMaxRange(range)) }
        let moved =
            EditorServices.current?.macros?.unrecordedJump(
                in: editor, reason: "Document outline navigation is not recorded in macros yet.", jump) ?? jump()
        if moved {
            if origin != VisitedPlace(pane) { pane.host.visitHistory.depart(origin) }
            EditorLifetime.activate(editor)
        }
    }

    // Control-Return and the contextual menu use the same capture as a local drag.
    // Retained row objects can acquire new positions when an index is republished.
    private struct Origin {
        let row: Row
        let tree: TTStructureSnapshot
        let editor: ObjectIdentifier
        let revision: UInt
        let epoch: UInt
    }

    private static let moveType = NSPasteboard.PasteboardType("app.texttank.outline-section")
    private var drag: (origin: Origin, token: String)?

    private func origin(for row: Row) -> Origin? {
        guard let pane, let document, let snapshot, hasCurrentRows, document.structureGrammar == "markdown",
            pane.isActiveTab, pane.isPresented, pane.viewMode != .preview, !pane.isRetired,
            !pane.host.isMutatingGroups, !pane.host.hasAttachedSheet, !CompareCommandScope.blocksWorkspace,
            pane.document === document, document.isOpen, !document.isHeldForQuit, !document.hasPendingRelocation,
            !pane.activeEditor.readOnly, pane.activeEditor.selectionCount == 1,
            list.window === pane.hostWindow, rows.contains(where: { $0 === row })
        else { return nil }
        return Origin(
            row: row, tree: snapshot, editor: ObjectIdentifier(pane.activeEditor),
            revision: pane.activeEditor.revision, epoch: document.loadEpoch)
    }

    private func sectionMenu(_ index: Int) -> NSMenu? {
        guard index >= 0, let row = list.item(atRow: index) as? Row, let start = origin(for: row) else { return nil }
        let siblings = row.parent?.children ?? roots
        guard let i = siblings.firstIndex(where: { $0 === row }) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for up in [true, false] {
            let j = i + (up ? -1 : 1)
            let title =
                up
                ? Strings.text("section.move.up", "Move Section Up…")
                : Strings.text("section.move.down", "Move Section Down…")
            let item = NSMenuItem(title: title, action: #selector(moveSection(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = siblings.indices.contains(j) && siblings[j].entry.level == row.entry.level
            if item.isEnabled { item.representedObject = (start, siblings[j], !up) }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func moveSection(_ item: NSMenuItem) {
        guard let (start, target, after) = item.representedObject as? (Origin, Row, Bool) else { return }
        review(start, relativeTo: target, after: after)
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let row = item as? Row, let start = origin(for: row) else { return nil }
        let token = UUID().uuidString
        let writer = NSPasteboardItem()
        writer.setString(token, forType: Self.moveType)
        drag = (start, token)
        return writer
    }

    func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) { drag = nil }

    private func destination(_ info: NSDraggingInfo, _ parent: Any?, _ index: Int) -> (Origin, Row, Bool)? {
        guard info.draggingSource as? NSOutlineView === list, let drag,
            info.draggingSourceOperationMask.contains(.move),
            info.draggingPasteboard.string(forType: Self.moveType) == drag.token,
            drag.origin.tree === snapshot, hasCurrentRows, index >= 0,
            parent == nil || parent is Row, (parent as? Row) === drag.origin.row.parent
        else { return nil }
        let siblings = drag.origin.row.parent?.children ?? roots
        guard index <= siblings.count, let old = siblings.firstIndex(where: { $0 === drag.origin.row }),
            index != old, index != old + 1
        else { return nil }
        let after = index > old
        let target = siblings[after ? index - 1 : index]
        guard target.entry.level == drag.origin.row.entry.level else { return nil }
        return (drag.origin, target, after)
    }

    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        destination(info, item, index) == nil ? [] : .move
    }

    func outlineView(
        _ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?,
        childIndex index: Int
    ) -> Bool {
        guard let (start, target, after) = destination(info, item, index) else { return false }
        drag = nil
        // End AppKit's drag tracking before presenting a sheet.
        DispatchQueue.main.async { [weak self] in self?.review(start, relativeTo: target, after: after) }
        return true
    }

    private func review(_ start: Origin, relativeTo target: Row, after: Bool) {
        guard let live = origin(for: start.row), live.tree === start.tree, live.editor == start.editor,
            live.epoch == start.epoch, live.revision == start.revision, let pane, let document,
            let moving = rows.firstIndex(where: { $0 === start.row }),
            let other = rows.firstIndex(where: { $0 === target })
        else {
            message(SectionMoveReview.stale)
            return
        }
        let outline = rows.map { MarkdownSectionMove.Heading(start: $0.entry.start, level: $0.entry.level) }
        SectionMoveReview.present(
            pane, document: document, list: list, outline: outline, moving: moving,
            target: other, after: after
        ) { [weak self] in
            self?.snapshot === start.tree && self?.hasCurrentRows == true && self?.pane === pane
        }
    }
}
