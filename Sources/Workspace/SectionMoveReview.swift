// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-43, DS-73, DS-90. A drop only requests review. The full post-move heading
/// order is a virtualized table, so even a long section needs no text layout.
@MainActor final class SectionMoveReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let stale = Strings.text(
        "section.move.stale", "Nothing moved. Select the section again in the current outline.")
    private let form = FormPanel(
        title: Strings.text("section.move.title", "Move Markdown Section"), identifier: "section.move")
    private let summary = AnnouncingLabel(wrappingLabelWithString: "")
    private let preview = NSTableView()
    private var entries: [OutlineEntry] = []
    private var result: MarkdownSectionMove?
    private let progress = Progress(totalUnitCount: 1)
    private var worker: Task<(MarkdownSectionMove, [OutlineEntry]), Error>?

    static func present(
        _ pane: EditorWindowController, document: TextDocument, list: NSOutlineView,
        outline: [MarkdownSectionMove.Heading], moving: Int, target: Int, after: Bool,
        current: @escaping () -> Bool
    ) {
        let editor = pane.activeEditor
        guard let parent = pane.hostWindow, parent.attachedSheet == nil,
            (parent.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
            let source = editor.checkedUTF8Data
        else {
            Announce.say(stale, from: list)
            return
        }
        let epoch = document.loadEpoch, format = document.format, url = document.fileURL
        let revision = editor.revision, selection = editor.selectionSnapshot
        let review = SectionMoveReview()
        let form = review.form
        let valid = { [weak form] in
            guard let form, form.acceptsActions, parent.attachedSheet === form.window,
                form.window.attachedSheet == nil, current(), list.window === parent,
                pane.hostWindow === parent, pane.document === document, pane.isActiveTab, pane.isPresented,
                !pane.isRetired, !pane.host.isMutatingGroups, !CompareCommandScope.blocksWorkspace,
                pane.viewMode != .preview, pane.activeEditor === editor, document.isOpen,
                !document.isHeldForQuit, !document.hasPendingRelocation, document.loadEpoch == epoch,
                document.format == format, document.fileURL == url, document.structureGrammar == "markdown",
                !editor.readOnly, editor.revision == revision, editor.selectionCount == 1,
                editor.selectionSnapshot == selection, EditorLifetime.document(for: editor) === document
            else { return false }
            return true
        }
        // Scintilla collapses deleted line markers. Include the next line at the
        // replacement seam, and recheck because bookmarks do not advance revision.
        func canReplace(_ plan: MarkdownSectionMove, in review: SectionMoveReview) -> Bool {
            guard editor.hasBookmarks else { return true }
            let first = editor.historyLine(at: plan.range.lowerBound) - 1
            let last = editor.historyLine(at: plan.range.upperBound) - 1
            if editor.bookmarkLines.contains(where: { (first...last).contains($0.intValue) }) {
                review.fail(
                    Strings.text(
                        "section.move.bookmarks",
                        "Nothing moved. Remove bookmarks in the affected sections and on the following line, then try again."
                    ))
                return false
            }
            return true
        }
        form.retainPresentationOwner(review)
        review.layout()
        let cancel = form.button(
            Strings.text("section.move.cancel", "Cancel"), identifier: "section.move.cancel", cancel: true
        ) {
            [weak form] in form?.close()
        }
        let move = form.button(Strings.text("section.move.apply", "Move Section"), identifier: "section.move.apply") {
            [weak review] in
            guard let review else { return }
            guard let result = review.result, valid(), (try? editor.requireWritable()) != nil,
                editor.checkedUTF8Data == source
            else {
                review.fail(Self.stale)
                return
            }
            guard canReplace(result, in: review) else { return }
            let edit = TTTextEdit(
                range: TTByteRange(location: result.range.lowerBound, length: result.range.count),
                text: String(decoding: result.replacement, as: UTF8.self))
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor,
                reason: Strings.text("section.move.macro", "Moving a section is not recorded in macros."))
            let name = Strings.text("section.move.apply", "Move Section")
            let capture = BulkChangeCapture(editor, name: name)
            let prior = editor.exchangeNextUndoName(name)
            let changed = editor.applyEdits([edit], expectedRevision: revision, expectedLength: source.count)
            _ = editor.exchangeNextUndoName(prior)
            finish?(changed)
            guard changed else {
                review.fail(Self.stale)
                return
            }
            capture?.finish()
            _ = editor.setSelectionAnchor(result.newStart, caret: result.newStart)
            review.form.close()
            if pane.isActiveTab, pane.activeEditor === editor { EditorLifetime.activate(editor) }
        }
        move.isEnabled = false
        form.window.initialFirstResponder = cancel
        form.cycleTab(through: [review.preview, cancel, move])
        form.onClose = { [weak review, weak list] in
            review?.progress.cancel()
            review?.worker?.cancel()
            if pane.isActiveTab, let list, list.window === parent { parent.makeFirstResponder(list) }
        }
        form.show(parent: parent)
        let token = review.progress
        let job = Task.detached(priority: .userInitiated) {
            let plan = try MarkdownSectionMove.plan(
                source: source, outline: outline, moving: moving, relativeTo: target, after: after)
            var projected = source
            projected.replaceSubrange(plan.range, with: plan.replacement)
            try Task.checkCancellation()
            guard let text = String(data: projected, encoding: .utf8),
                (try? FileCodec.encode(text, format: format)) != nil
            else {
                throw MoveFailure.encoding
            }
            guard
                let tree = TTStructureSnapshot.parse(
                    grammar: "markdown", bytes: projected, previous: nil, prefix: 0, suffix: 0, progress: token),
                let rows = OutlineEntry.read(
                    tree: tree, bytes: projected,
                    headings: MarkdownHeading.read(tree, bytes: projected, progress: token), declarations: [],
                    progress: token),
                rows.map({ MarkdownSectionMove.Heading(start: $0.start, level: $0.level) }) == plan.projectedOutline
            else { throw MoveFailure.outline }
            return (plan, rows)
        }
        review.worker = job
        Task { @MainActor [weak review] in
            let outcome = await job.result
            guard let review, !token.isCancelled else { return }
            review.worker = nil
            guard valid() else { return review.fail(Self.stale) }
            switch outcome {
            case .success(let (plan, rows)):
                if canReplace(plan, in: review) { review.display(plan, rows) }
            case .failure(let error): review.fail(error.localizedDescription)
            }
        }
    }

    private enum MoveFailure: LocalizedError {
        case encoding, outline
        var errorDescription: String? {
            switch self {
            case .encoding:
                return Strings.text(
                    "section.move.encoding", "Nothing moved. Check the document encoding and try again.")
            case .outline:
                return Strings.text(
                    "section.move.outline", "Nothing moved. Check the heading levels and section breaks.")
            }
        }
    }

    private func layout() {
        summary.stringValue = Strings.text("section.move.wait", "Checking section boundaries…")
        summary.identifier = .init("section.move.summary")
        form.add(summary)
        let column = NSTableColumn(identifier: .init("heading"))
        column.title = Strings.text("section.move.order", "Headings after the move")
        column.isEditable = false
        column.resizingMask = .autoresizingMask
        preview.addTableColumn(column)
        preview.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        preview.identifier = .init("section.move.preview")
        preview.setAccessibilityLabel(column.title)
        preview.delegate = self
        preview.dataSource = self
        preview.rowHeight = 24
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = preview
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 116).isActive = true
        form.add(scroll)
    }

    private func fail(_ reason: String) {
        form.setActionEnabled("section.move.apply", false)
        result = nil
        entries.removeAll()
        preview.reloadData()
        summary.stringValue = reason
    }

    private func display(_ plan: MarkdownSectionMove, _ rows: [OutlineEntry]) {
        guard let index = rows.firstIndex(where: { $0.start == plan.newStart }) else { return fail(Self.stale) }
        result = plan
        entries = rows
        preview.reloadData()
        preview.selectRowIndexes([index], byExtendingSelection: false)
        preview.scrollRowToVisible(index)
        let lines = plan.sourceLines
        summary.stringValue = String(
            format: Strings.text(
                "section.move.scope",
                "Move lines %ld–%ld and their subheadings to start at line %ld. You can undo this move. For repeated headings, check links and collapsed sections."
            ),
            lines.lowerBound, lines.upperBound, plan.newLine)
        form.setActionEnabled("section.move.apply", true)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row index: Int) -> Any? {
        guard entries.indices.contains(index) else { return nil }
        let entry = entries[index]
        let title = WorkspaceReferencePresentation.singleLine(entry.key.title)
        let moved = result.map { ($0.newLine...($0.newLine + $0.sourceLines.count - 1)).contains(entry.line) } ?? false
        let pattern =
            moved
            ? Strings.text("section.move.moved", "Line %ld   Level %ld   Moved   “%@”")
            : Strings.text("section.move.row", "Line %ld   Level %ld   “%@”")
        return String(format: pattern, entry.line, entry.level, title)
    }
}
