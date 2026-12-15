// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

extension AppDelegate {
    @objc func manageReviewAnnotations(_ sender: Any?) {
        guard canManageWorkspaces else { return }
        if let open = FormPanel.visible.first(where: { $0.window.identifier?.rawValue == "annotations.manager" }) {
            open.window.makeKeyAndOrderFront(nil)
            return
        }
        ReviewAnnotationsPanel(app: self).show()
    }
}

/// DS-15, 20–24, 41–45, 52, 67, 70–74, 90, 97, 100, 107. A modeless list permits repeated
/// visits and new Source selections. A short sheet isolates one draft or a deletion decision.
@MainActor final class ReviewAnnotationsPanel: NSObject, NSTableViewDelegate, NSTableViewDataSource, NSTextFieldDelegate
{
    private static weak var active: ReviewAnnotationsPanel?
    private weak var activeDraft: FormPanel?

    /// The application can terminate without asking modeless panels to close. Protect
    /// the private draft and the interval between validation and a completed write.
    static func blocksQuit() -> Bool {
        guard let panel = active, panel.writing || panel.drafting else { return false }
        let message =
            panel.writing
            ? Strings.text("annotations.wait", "Wait for TextTank to finish saving this comment, then quit again.")
            : Strings.text("annotations.quit", "Finish reviewing this comment or choose Cancel, then quit again.")
        let destination = panel.activeDraft ?? panel.form
        if panel.form.window.isMiniaturized { panel.form.window.deminiaturize(nil) }
        panel.form.window.makeKeyAndOrderFront(nil)
        destination.window.makeKey()
        destination.showValidation(WorkspaceError.invalid(message))
        return true
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let editor = field.currentEditor() as? NSTextView else {
            return
        }
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
    }

    private weak var app: AppDelegate?
    private let store: ReviewAnnotationStore
    private let form = FormPanel(
        title: Strings.text("annotations.title", "Review Annotations"),
        identifier: "annotations.manager", size: NSSize(width: 760, height: 500))
    private let table = ActivatingTableView()
    private let unresolved = NSButton(
        checkboxWithTitle: Strings.text("annotations.unresolved", "Unresolved Only"), target: nil, action: nil)
    private let detail = NSTextView()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var library = ReviewAnnotationLibrary()
    private var rows: [ReviewAnnotation] = []
    private var ready = false
    private var writing = false
    private var drafting = false
    private var operation: Task<Void, Never>?
    private var detached = Set<UUID>()
    private var selected: ReviewAnnotation? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }

    init(app: AppDelegate, store: ReviewAnnotationStore = ReviewAnnotationStore()) {
        self.app = app
        self.store = store
    }

    private var idle: Bool {
        ready && form.acceptsActions && operation == nil && !writing && !drafting
    }

    func show() {
        if let other = Self.active {
            other.form.window.makeKeyAndOrderFront(nil)
            return
        }
        Self.active = self
        form.retainPresentationOwner(self)
        form.note(
            Strings.text(
                "annotations.privacy",
                "TextTank keeps comments, file paths and locations on this Mac until you delete them. The files you annotate stay unchanged."
            ))
        unresolved.target = self
        unresolved.action = #selector(filter)
        unresolved.identifier = .init("annotations.filter")
        unresolved.setAccessibilityLabel(unresolved.title)
        form.add(NSStackView(views: [unresolved, NSView()]))
        let heading = Strings.text("annotations.list", "Comments")
        let column = NSTableColumn(identifier: .init("annotation"))
        column.title = heading
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.identifier = .init("annotations.list")
        table.setAccessibilityLabel(heading)
        table.rowHeight = 28
        table.target = self
        table.onActivate = { [weak self] _ in self?.go() }
        table.doubleAction = #selector(doubleClick)
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        form.add(scroll)
        summary(detail, in: form)
        status.identifier = .init("annotations.status")
        status.stringValue = Strings.text("annotations.loading", "Loading comments…")
        form.add(status)

        let add = form.button(Strings.text("annotations.add", "Add…"), identifier: "annotations.add") { [weak self] in
            self?.draft(.add)
        }
        let edit = form.button(Strings.text("annotations.edit", "Edit…"), identifier: "annotations.edit") {
            [weak self] in self?.draft(.edit)
        }
        let resolve = form.button(Strings.text("annotations.resolve", "Resolve"), identifier: "annotations.resolve") {
            [weak self] in self?.toggleResolution()
        }
        let locate = form.button(
            Strings.text("annotations.relocate", "Relocate Here…"), identifier: "annotations.relocate"
        ) { [weak self] in self?.draft(.relocate) }
        let remove = form.button(Strings.text("annotations.delete", "Delete…"), identifier: "annotations.delete") {
            [weak self] in self?.draft(.delete)
        }
        let close = form.button(
            Strings.text("annotations.close", "Close"), identifier: "annotations.close", cancel: true
        ) { [weak self] in
            guard let self, !self.writing, self.form.window.attachedSheet == nil else { return }
            self.form.close()
        }
        let show = form.button(Strings.text("annotations.visit", "Show Passage"), identifier: "annotations.visit") {
            [weak self] in self?.go()
        }
        resolveButton = resolve
        form.window.initialFirstResponder = table
        form.window.contentMinSize = NSSize(width: 690, height: 465)
        form.cycleTab(through: [unresolved, table, detail, add, edit, resolve, locate, remove, close, show])
        form.shouldCloseWindow = { [weak self] in self?.writing == false && self?.form.window.attachedSheet == nil }
        form.onClose = { [weak self] in
            guard let self else { return }
            Self.active = nil
            self.operation?.cancel()
            NotificationCenter.default.removeObserver(self)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(activated), name: NSWindow.didBecomeKeyNotification, object: form.window)
        form.show()
        operation = Task {
            do {
                let value = try await Task.detached { [store] in try store.read() }.value
                guard form.acceptsActions else { return }
                library = value
                operation = nil
                ready = true
                reload(nil)
                form.window.makeFirstResponder(rows.isEmpty ? add : table)
            } catch {
                operation = nil
                guard form.acceptsActions else { return }
                status.stringValue = Strings.text(
                    "annotations.notLoaded", "Comments unavailable. Close this panel and try again.")
                form.showValidation(error)
                form.window.makeFirstResponder(close)
            }
        }
        updateButtons()
    }

    private weak var resolveButton: NSButton?

    private func summary(_ view: NSTextView, in panel: FormPanel, height: CGFloat = 78) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: height))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        view.frame = scroll.bounds
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.writingToolsBehavior = .none
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width: 6, height: 5)
        view.font = .preferredFont(forTextStyle: .body)
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.identifier = .init("annotations.detail")
        view.setAccessibilityLabel(Strings.text("annotations.detail", "Comment and source location"))
        scroll.documentView = view
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        panel.add(scroll)
    }

    private func updateButtons() {
        table.isEnabled = idle
        unresolved.isEnabled = idle
        form.setActionEnabled("annotations.close", !writing)
        form.setActionEnabled("annotations.add", idle)
        for id in ["edit", "resolve", "relocate", "delete", "visit"] {
            form.setActionEnabled("annotations." + id, idle && selected != nil)
        }
        let title =
            selected?.resolved == true
            ? Strings.text("annotations.reopen", "Reopen") : Strings.text("annotations.resolve", "Resolve")
        resolveButton?.title = title
        let label = Strings.formAction(title, scope: form.window.title)
        resolveButton?.setAccessibilityLabel(label)
        resolveButton?.cell?.setAccessibilityLabel(label)
    }

    @objc private func activated() {
        guard idle else { return }
        updateSelection()
    }

    @objc private func filter() {
        guard idle else { return }
        reload(selected?.id)
    }

    private func reload(_ selection: UUID?) {
        let prior = max(0, table.selectedRow)
        rows = library.notes.filter { unresolved.state != .on || !$0.resolved }
        table.reloadData()
        if !rows.isEmpty {
            let index = rows.firstIndex { $0.id == selection } ?? min(prior, rows.count - 1)
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        updateSelection()
    }

    private func location(_ link: SourceRangeLink) -> String {
        String(
            format: Strings.text("annotations.range", "Line %2$@, column %3$@ to line %4$@, column %5$@\n%1$@"),
            WorkspaceReferencePresentation.singleLine(link.file.path), Strings.number(link.anchor.line),
            Strings.number(link.anchor.column), Strings.number(link.caret.line), Strings.number(link.caret.column))
    }

    private func state(_ note: ReviewAnnotation) -> String {
        note.resolved
            ? Strings.text("annotations.resolved", "Resolved") : Strings.text("annotations.open", "Unresolved")
    }

    private func updateSelection() {
        form.clearValidation()
        updateButtons()
        guard let note = selected, let link = try? note.link else {
            detail.string = ""
            status.stringValue =
                unresolved.state == .on && !library.notes.isEmpty
                ? Strings.text(
                    "annotations.filtered",
                    "No unresolved comments. Turn off Unresolved Only to review resolved comments.")
                : Strings.text("annotations.empty", "Select a passage in Source in a saved file, then choose Add.")
            return
        }
        detail.string = String(format: Strings.text("annotations.summary", "%1$@\n%2$@"), note.comment, location(link))
        detail.scrollRangeToVisible(NSRange(location: 0, length: 0))
        status.stringValue =
            detached.contains(note.id) || note.appearsDetached
            ? String(
                format: Strings.text(
                    "annotations.detachedStatus",
                    "%@ · Detached. Select the intended passage in Source, then choose Relocate Here."), state(note))
            : String(
                format: Strings.text(
                    "annotations.status", "%@ · Show Passage checks the saved location before navigating."), state(note)
            )
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if idle { updateSelection() }
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let link = try? rows[row].link else { return nil }
        let note = rows[row]
        let value = String(
            format: Strings.text("annotations.row", "%1$@ · %2$@, line %3$@ · %4$@"),
            state(note), WorkspaceReferencePresentation.singleLine(link.file.lastPathComponent),
            Strings.number(link.anchor.line), WorkspaceReferencePresentation.singleLine(note.comment))
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityLabel(value)
        return label
    }

    private enum Action { case add, edit, relocate, delete }

    private func draft(_ action: Action) {
        guard idle, let app, app.canManageWorkspaces else { return }
        let original = action == .add ? nil : selected
        guard action == .add || original != nil else { return }
        let target: ReviewAnnotationTarget?
        do {
            target = action == .add || action == .relocate ? try ReviewAnnotationTarget(in: app) : nil
        } catch {
            form.showValidation(error)
            return
        }
        form.clearValidation()
        let title: String
        let apply: String
        switch action {
        case .add:
            title = Strings.text("annotations.addTitle", "Add Comment")
            apply = Strings.text("annotations.save", "Save Comment")
        case .edit:
            title = Strings.text("annotations.editTitle", "Edit Comment")
            apply = Strings.text("annotations.save", "Save Comment")
        case .relocate:
            title = Strings.text("annotations.relocateTitle", "Relocate Comment")
            apply = Strings.text("annotations.move", "Relocate")
        case .delete:
            title = Strings.text("annotations.deleteTitle", "Delete Comment")
            apply = Strings.text("annotations.remove", "Delete")
        }
        let sheet = FormPanel(
            title: title, identifier: "annotations.draft",
            size: NSSize(width: 610, height: action == .relocate ? 385 : 325))
        sheet.window.contentMinSize = NSSize(width: 520, height: action == .relocate ? 365 : 305)
        let info = NSTextView()
        summary(info, in: sheet, height: action == .relocate ? 112 : 96)
        if let original, let prior = try? original.link {
            // In relocation the first line of each box is the range, even for a long
            // path or comment. In deletion the comment itself identifies the record.
            let previous = location(prior)
            let format = Strings.text("annotations.summary", "%1$@\n%2$@")
            info.string =
                action == .relocate
                ? String(format: format, previous, "\n" + original.comment)
                : String(format: format, original.comment, previous)
        }
        if let target, let next = try? SourceRangeLink(target.location) {
            if action == .relocate {
                sheet.note(
                    Strings.text(
                        "annotations.movePrompt",
                        "Replace the previous location with this selection? You can’t undo this."))
                let destination = NSTextView()
                summary(destination, in: sheet)
                destination.identifier = .init("annotations.destination")
                destination.setAccessibilityLabel(Strings.text("annotations.destination", "New location"))
                destination.string = location(next)
            } else {
                info.string = location(next)
            }
        }
        if action == .delete {
            sheet.note(
                Strings.text(
                    "annotations.deletePrompt",
                    "Delete this comment and its location from this Mac? You can’t undo this."))
        }
        var field: NSTextField?
        if action == .add || action == .edit {
            field = sheet.field(
                Strings.text("annotations.comment", "Comment"), value: original?.comment ?? "",
                identifier: "annotations.comment")
            field?.allowsWritingTools = false
            field?.isAutomaticTextCompletionEnabled = false
            field?.delegate = self
            sheet.note(
                Strings.text(
                    "annotations.hint",
                    "Enter a single line. Changes to the file can detach the comment. You can relocate it later."))
        }
        let cancel = sheet.button(
            Strings.text("annotations.cancel", "Cancel"), identifier: "annotations.cancel", cancel: true
        ) { [weak self, weak sheet] in
            if self?.writing == false { sheet?.close() }
        }
        let save = sheet.button(apply, identifier: "annotations.apply") { [weak self, weak sheet] in
            guard let self, let sheet, !self.writing, self.form.acceptsActions, sheet.acceptsActions,
                sheet.commitEditing()
            else { return }
            do {
                var next = self.library
                if let field { try ReviewAnnotationLibrary.validateComment(field.stringValue) }
                var id: UUID?
                if let original, let index = next.notes.firstIndex(where: { $0.id == original.id }) {
                    if action == .delete {
                        next.notes.remove(at: index)
                    } else {
                        if let target { next.notes[index].location = target.location }
                        if let field { next.notes[index].comment = field.stringValue }
                        id = original.id
                    }
                } else if action == .add, let target, let field {
                    let note = ReviewAnnotation(location: target.location, comment: field.stringValue)
                    next.notes.append(note)
                    id = note.id
                } else {
                    throw FormFailure.changed
                }
                self.publish(next, select: id, sheet: sheet, target: target, field: field)
            } catch { sheet.showValidation(error, field: field) }
        }
        if action == .delete || action == .relocate { save.hasDestructiveAction = true }
        sheet.shouldCloseWindow = { [weak self] in self?.writing == false }
        sheet.onClose = { [weak self] in
            guard let self, self.form.acceptsActions else { return }
            self.activeDraft = nil
            self.drafting = false
            self.updateButtons()
            self.form.window.makeFirstResponder(self.rows.isEmpty ? self.unresolved : self.table)
        }
        let summaries = sheet.body.arrangedSubviews.compactMap { ($0 as? NSScrollView)?.documentView }
        sheet.cycleTab(through: summaries + [field, cancel, save].compactMap { $0 })
        sheet.window.initialFirstResponder = (field as NSView?) ?? cancel
        activeDraft = sheet
        drafting = true
        sheet.show(parent: form.window)
        updateButtons()
    }

    private func toggleResolution() {
        guard idle, let note = selected, let index = library.notes.firstIndex(where: { $0.id == note.id }) else {
            return
        }
        var next = library
        next.notes[index].resolved.toggle()
        publish(next, select: note.id)
    }

    private func publish(
        _ next: ReviewAnnotationLibrary, select id: UUID?, sheet: FormPanel? = nil,
        target: ReviewAnnotationTarget? = nil, field: NSTextField? = nil
    ) {
        guard let app, app.canManageWorkspaces, !writing else {
            (sheet ?? form).showValidation(FormFailure.busy)
            return
        }
        let prior = library
        func setWriting(_ active: Bool) {
            writing = active
            sheet?.setActionEnabled("annotations.apply", !active)
            sheet?.setActionEnabled("annotations.cancel", !active)
            field?.isEnabled = !active
            updateButtons()
        }
        setWriting(true)
        Task {
            do {
                try await target?.validate(in: app)
                guard form.acceptsActions, sheet?.acceptsActions != false, app.canManageWorkspaces else {
                    throw FormFailure.busy
                }
                // Never overwrite a source document, including the private library if opened in a tab.
                try PrivateFileStore.validateLocalURL(store.url)
                let libraryPath = FileResidency.noFollowPath(store.url.standardizedFileURL.path)
                guard
                    !NSDocumentController.shared.documents.contains(where: {
                        guard let disk = ($0 as? TextDocument)?.diskURL else { return false }
                        return FileResidency.noFollowPath(disk.standardizedFileURL.path).caseInsensitiveCompare(
                            libraryPath) == .orderedSame
                    })
                else {
                    throw WorkspaceError.invalid(
                        Strings.text(
                            "annotations.closeLibrary",
                            "Close the annotation library file in the editor before updating comments."))
                }
                try await Task.detached { [store] in try store.save(next, replacing: prior) }.value
                setWriting(false)
                sheet?.close()
                guard form.acceptsActions else { return }
                library = next
                if let id, target != nil { detached.remove(id) }
                if id == nil { detached.formIntersection(next.notes.map(\.id)) }
                reload(id)
                form.window.makeFirstResponder(rows.isEmpty ? unresolved : table)
                if id == nil {
                    Announce.say(Strings.text("annotations.deleted", "Comment deleted."), from: form.window)
                } else if sheet == nil && unresolved.state == .on {
                    Announce.say(Strings.text("annotations.didResolve", "Comment resolved."), from: form.window)
                }
            } catch {
                setWriting(false)
                (sheet ?? form).showValidation(error, field: field)
            }
        }
    }

    @objc private func doubleClick() {
        guard table.clickedRow == table.selectedRow else { return }
        go()
    }

    private func go() {
        guard idle, app?.canManageWorkspaces == true, let note = selected else { return }
        let prior = library
        form.clearValidation()
        let current = ExactLocation.navigationStillCurrent()
        status.stringValue = Strings.text("annotations.checking", "Checking the source…")
        operation = Task {
            do {
                _ = try await Task.detached { [store] in try store.requireCurrent(prior) }.value
                try Task.checkCancellation()
                guard form.acceptsActions, selected?.id == note.id, current() else { throw FormFailure.documentChanged }
                _ = try await note.visit()
                detached.remove(note.id)
                operation = nil
                if form.acceptsActions { updateSelection() }
            } catch {
                operation = nil
                guard form.acceptsActions else { return }
                if error is ReviewAnnotation.Detached
                    || error is SourceRangeLink.VersionMismatch
                {
                    detached.insert(note.id)
                }
                updateSelection()
                form.showValidation(error)
            }
        }
        updateButtons()
    }
}
