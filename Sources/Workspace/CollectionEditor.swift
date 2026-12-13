// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-41–45, DS-67, DS-70–74, DS-107. Keep the draft independent from live results.
@MainActor final class CollectionEditor: NSObject {
    private let form: FormPanel
    private let original: SmartCollection?
    private let roots: () -> [URL]
    private let name = NSTextField(), suffix = NSTextField(), tag = NSTextField()
    private let folder = NSPopUpButton(), date = NSDatePicker()
    private let enabled = NSButton(
        checkboxWithTitle: Strings.text("collection.since", "On or after"), target: nil, action: nil)
    private var saving = false, committing = false
    private var rootProbe: Task<WorkspaceLocationIdentity, Error>?
    private let progress = NSTextField(labelWithString: "")
    private var existing: WorkspaceLocationIdentity?
    private var apply: ((SmartCollection) async throws -> Void)?
    private static let probes = FileProbePool(width: 1, ceiling: 2, reserve: 0, cooldown: 1)

    init(original: SmartCollection?, roots: @escaping () -> [URL]) {
        self.original = original
        self.roots = roots
        form = FormPanel(
            title: original == nil
                ? Strings.text("collection.newTitle", "New Smart Collection")
                : Strings.text("collection.editTitle", "Edit Smart Collection"),
            identifier: "collection.sheet", size: NSSize(width: 585, height: 425))
        super.init()
    }

    func show(in parent: NSWindow, chooseFolderAgain: Bool, apply: @escaping (SmartCollection) async throws -> Void) {
        self.apply = apply
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 530, height: 405)
        form.validation.identifier = .init("collection.validation")
        let previous = parent.firstResponder as? NSView
        form.onClose = { [weak self, weak parent, weak previous] in
            self?.rootProbe?.cancel()
            guard let parent, let previous, previous.window === parent, (previous as? NSControl)?.isEnabled != false
            else { return }
            parent.makeFirstResponder(previous)
        }
        form.shouldCloseWindow = { [weak self] in self?.committing != true }
        form.note(
            Strings.text(
                "collection.help",
                "Choose a workspace folder. Files in it and its subfolders must match all filled filters. Leave the filters empty to include every eligible file."
            ))
        name.stringValue = original?.name ?? ""
        suffix.stringValue = original?.fileExtension ?? ""
        suffix.placeholderString = Strings.text("collection.example", "For example, md")
        tag.stringValue = original?.filters.tag ?? ""
        tag.placeholderString = Strings.text("collection.fullTag", "Full Finder tag name")
        for field in [name, suffix, tag] {
            field.usesSingleLineMode = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folder.cell?.lineBreakMode = .byTruncatingMiddle
        folder.target = self
        folder.action = #selector(chooseRoot)
        if !chooseFolderAgain { existing = original?.identity }
        populate(selected: chooseFolderAgain ? nil : original?.root)
        enabled.identifier = .init("collection.dateEnabled")
        enabled.target = self
        enabled.action = #selector(toggleDate)
        ControlPresentation.label(
            Strings.text("collection.dateFilter", "Filter by modification date"), control: enabled)
        date.identifier = .init("collection.date")
        date.datePickerStyle = .textFieldAndStepper
        date.datePickerElements = [.yearMonthDay]
        date.calendar = Calendar.current
        date.dateValue = original?.filters.modifiedSince ?? Date()
        enabled.state = original?.filters.modifiedSince == nil ? .off : .on
        toggleDate()
        ControlPresentation.label(
            Strings.text("collection.dateLabel", "Modified on or after this local date"), control: date)
        let grid = NSGridView(views: [
            row("name", Strings.text("collection.name", "Name"), name),
            row("root", Strings.text("collection.folder", "Folder"), folder),
            row("extension", Strings.text("collection.extension", "File extension"), suffix),
            row("tag", Strings.text("collection.tag", "Finder tag"), tag),
            [
                NSTextField(labelWithString: Strings.text("collection.modified", "Modified")),
                NSStackView(views: [enabled, date, NSView()])
            ]
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.xPlacement = .fill
        grid.yPlacement = .center
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        form.add(grid)
        if let boundary = original?.filters.modifiedSince, Calendar.current.startOfDay(for: boundary) != boundary {
            form.note(
                String(
                    format: Strings.text(
                        "collection.boundary", "Saved start %@. Choose another day to use local midnight."),
                    boundary.formatted(date: .abbreviated, time: .standard)))
        }
        progress.identifier = .init("collection.progress")
        form.add(progress)
        form.add(NSView())
        let cancel = form.button(
            Strings.text("collection.cancel", "Cancel"), identifier: "collection.cancel", cancel: true
        ) { [weak self] in
            guard let self, !self.committing else { return }
            self.form.close()
        }
        let save = form.button(Strings.text("collection.save", "Save"), identifier: "collection.save") { [weak self] in
            self?.submit()
        }
        form.cycleTab(through: [name, folder, suffix, tag, enabled, date, cancel, save])
        let traverse = form.window.localKeyDown
        form.window.localKeyDown = { [weak self] event in
            guard (self?.form.window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            return traverse?(event) == true
        }
        form.window.initialFirstResponder = name
        form.show(parent: parent)
        if original != nil && selected == nil {
            form.validation.stringValue = Strings.text(
                "collection.reselect", "The saved folder is unavailable. Choose a current workspace folder.")
            form.validation.isHidden = false
            Announce.say(form.validation.stringValue, from: form.window)
        }
    }

    private func row(_ key: String, _ title: String, _ control: NSControl) -> [NSView] {
        let label = NSTextField(labelWithString: title)
        control.identifier = .init("collection." + key)
        ControlPresentation.label(Strings.formAction(title, scope: form.window.title), control: control, caption: label)
        control.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        return [label, control]
    }

    private var selected: URL? { folder.selectedItem?.representedObject as? URL }
    func rootsChanged() { populate(selected: selected) }
    private func populate(selected: URL?) {
        folder.removeAllItems()
        folder.addItem(withTitle: Strings.text("collection.choose", "Choose a workspace folder"))
        let available = roots()
        let names = Dictionary(grouping: available, by: \.lastPathComponent)
        for root in available {
            let path = WorkspaceReferencePresentation.singleLine(root.path)
            var title = WorkspaceReferencePresentation.singleLine(root.lastPathComponent)
            if let group = names[root.lastPathComponent], group.count > 1,
                let index = group.firstIndex(where: { $0.path.utf8.elementsEqual(root.path.utf8) })
            {
                title += " (" + Strings.number(index + 1) + ")"
            }
            let item = NSMenuItem(title: title + " — " + path, action: nil, keyEquivalent: "")
            item.toolTip = path
            item.representedObject = root
            folder.menu?.addItem(item)
            if let selected, root.path.utf8.elementsEqual(selected.path.utf8) { folder.select(item) }
        }
        describeRoot()
        if self.selected == nil {
            existing = nil
            rootProbe?.cancel()
            rootProbe = nil
        }
    }
    private func describeRoot() {
        let path = selected.map { WorkspaceReferencePresentation.singleLine($0.path) }
        folder.toolTip = path
        folder.setAccessibilityHelp(path)
    }
    @objc private func chooseRoot() {
        existing = nil
        rootProbe?.cancel()
        rootProbe = selected.map(probe)
        form.clearValidation()
        describeRoot()
    }
    /// Anchor the choice at selection time, even if the folder is replaced while completing the draft.
    private func probe(_ root: URL) -> Task<WorkspaceLocationIdentity, Error> {
        let probes = Self.probes
        return Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard
                let result = probes.value(
                    for: root, within: 2,
                    read: { url in
                        Result { try WorkspaceLocationIdentity.inspect(url, directory: true) }
                    })
            else {
                throw WorkspaceError.invalid(
                    Strings.text("collection.rootTimeout", "The folder did not respond. Choose a folder again."))
            }
            return try result.get()
        }
    }
    @objc private func toggleDate() { date.isEnabled = enabled.state == .on && !saving }
    private func setSaving(_ value: Bool) {
        saving = value
        for field in [folder, name, suffix, tag, enabled] as [NSControl] { field.isEnabled = !value }
        toggleDate()
        form.setActionEnabled("collection.save", !value)
        committing = false
        progress.stringValue = value ? Strings.text("collection.checking", "Checking the folder…") : ""
        form.setActionEnabled("collection.cancel", true)
    }
    private func submit() {
        guard !saving, let apply, (form.window.firstResponder as? NSTextView)?.hasMarkedText() != true,
            form.commitEditing()
        else { return }
        form.clearValidation()
        guard let root = selected, roots().contains(where: { $0.path.utf8.elementsEqual(root.path.utf8) }) else {
            form.showValidation(
                WorkspaceError.invalid(Strings.text("collection.requiredFolder", "Choose a current workspace folder.")),
                field: folder)
            return
        }
        var filters = FileFilters()
        filters.tag = tag.stringValue.isEmpty ? nil : tag.stringValue
        if enabled.state == .on {
            if let boundary = original?.filters.modifiedSince,
                Calendar.current.isDate(boundary, inSameDayAs: date.dateValue)
            {
                filters.modifiedSince = boundary
            } else {
                filters.modifiedSince = Calendar.current.startOfDay(for: date.dateValue)
            }
        }
        let old = existing, choiceProbe = rootProbe
        setSaving(true)
        Task {
            var field: NSView? = folder
            do {
                let identity: WorkspaceLocationIdentity
                if let old {
                    identity = old
                } else {
                    guard let choiceProbe else { throw FormFailure.changed }
                    identity = try await choiceProbe.value
                }
                guard form.acceptsActions, let choice = selected, root.path.utf8.elementsEqual(choice.path.utf8)
                else { throw FormFailure.changed }
                let id = original?.id ?? UUID()
                field = name
                try SmartCollection(
                    id: id, name: name.stringValue, root: root, identity: identity,
                    fileExtension: nil, filters: FileFilters()
                ).validate()
                field = tag
                try filters.validate()
                let value = SmartCollection(
                    id: id, name: name.stringValue, root: root, identity: identity,
                    fileExtension: suffix.stringValue.isEmpty ? nil : suffix.stringValue, filters: filters)
                field = suffix
                try value.validate()
                field = folder
                try await Task.detached(priority: .userInitiated) { try value.verifyRoot() }.value
                guard form.acceptsActions, let latest = selected, root.path.utf8.elementsEqual(latest.path.utf8)
                else { throw FormFailure.changed }
                committing = true
                progress.stringValue = Strings.text("collection.saving", "Saving the collection…")
                form.setActionEnabled("collection.cancel", false)
                field = name
                try await apply(value)
                form.close()
            } catch {
                setSaving(false)
                guard form.acceptsActions else { return }
                if field === folder {
                    existing = nil
                    rootProbe = nil
                    folder.selectItem(at: 0)
                    describeRoot()
                    form.showValidation(
                        WorkspaceError.invalid(
                            String(
                                format: Strings.text(
                                    "collection.checkFolder", "%@ Choose an available workspace folder."),
                                error.localizedDescription)
                        ), field: folder)
                } else {
                    form.showValidation(error, field: field)
                }
            }
        }
    }
}
