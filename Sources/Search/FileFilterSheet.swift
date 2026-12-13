// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-41–45, DS-67, DS-70–74, DS-84, DS-107. Each filter is a separately removable
/// value. A comma in a tag or folder belongs to that value, never to a token parser.
@MainActor enum FileFilterSheet {
    static func show(
        in parent: NSWindow, filters: FileFilters, catalog: LanguageCatalog?, saving: String?,
        onApply: @escaping (FileFilters) throws -> Void
    ) {
        guard parent.attachedSheet == nil else { return }
        FileFilterEditor(onApply: onApply).present(in: parent, filters: filters, catalog: catalog, saving: saving)
    }
}

@MainActor private final class FileFilterEditor: NSObject, NSTextFieldDelegate {
    private let form = FormPanel(
        title: Strings.text("tokens.editor.title", "File Filters"), identifier: "tokens.sheet",
        size: NSSize(width: 570, height: 410))
    private let folder = NSTextField(), tag = NSTextField()
    private let language = NSPopUpButton(), open = NSPopUpButton()
    private let dateEnabled = NSButton(
        checkboxWithTitle: Strings.text("tokens.editor.since", "On or after"), target: nil, action: nil)
    private let date = NSDatePicker()
    private var savedBoundary: Date?
    private var missing: NSMenuItem?
    private var removals: [NSButton] = []
    private let onApply: (FileFilters) throws -> Void

    init(onApply: @escaping (FileFilters) throws -> Void) {
        self.onApply = onApply
    }

    func present(in parent: NSWindow, filters: FileFilters, catalog: LanguageCatalog?, saving: String?) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 510, height: 390)
        form.validation.identifier = .init("tokens.status")
        let previous =
            (parent.firstResponder as? NSTextView)?.delegate as? NSTextField
            ?? parent.firstResponder as? NSView
        form.onClose = { [weak parent, weak previous] in
            guard let parent, let previous, previous.window === parent, !previous.isHiddenOrHasHiddenAncestor else {
                return
            }
            parent.makeFirstResponder(previous)
        }
        if let saving {
            let label = NSTextField(
                labelWithString: String(
                    format: Strings.text("tokens.editor.saved", "Update filters for “%@”"),
                    WorkspaceReferencePresentation.singleLine(saving)))
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = label.stringValue
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            form.add(label)
        } else {
            form.note(
                Strings.text(
                    "tokens.editor.current", "Apply changes the current search. Saved searches stay unchanged."))
        }
        form.note(
            Strings.text(
                "tokens.editor.scope",
                "Files must match all filters. Language uses the filename. Open or closed refers to TextTank when the search starts. Searches read saved files."
            ))
        configure(filters, catalog: catalog)
        let dateGroup = NSStackView(views: [dateEnabled, date, NSView()])
        let rows = [
            row("folder", Strings.text("tokens.editor.folder", "Subfolder"), folder),
            row("language", Strings.text("tokens.editor.language", "Syntax language"), language),
            row("tag", Strings.text("tokens.editor.tag", "Finder tag"), tag),
            row("open", Strings.text("tokens.editor.open", "Open state"), open),
            row("modifiedSince", Strings.text("tokens.editor.modified", "Modified"), dateGroup)
        ]
        let grid = NSGridView(views: rows)
        grid.xPlacement = .fill
        grid.yPlacement = .center
        grid.column(at: 0).xPlacement = .trailing
        grid.columnSpacing = 10
        grid.rowSpacing = 8
        form.add(grid)
        form.add(NSView())
        let clear = form.button(Strings.text("tokens.editor.clear", "Clear All"), identifier: "tokens.clear") {
            [weak self] in self?.clearAll()
        }
        let cancel = form.button(
            Strings.text("tokens.editor.cancel", "Cancel"), identifier: "tokens.cancel", cancel: true
        ) {
            [weak self] in self?.form.close()
        }
        let apply = form.button(Strings.text("tokens.editor.apply", "Apply"), identifier: "tokens.apply") {
            [weak self] in self?.submit()
        }
        if saving == nil { apply.keyEquivalent = "\r" }
        form.cycleTab(through: [
            folder, removals[0], language, removals[1], tag, removals[2], open, removals[3], dateEnabled, date,
            removals[4], clear, cancel, apply
        ])
        let traverse = form.window.localKeyDown
        form.window.localKeyDown = { [weak self] event in
            guard !((self?.form.window.firstResponder as? NSTextView)?.hasMarkedText() ?? false) else { return false }
            return traverse?(event) == true
        }
        form.window.initialFirstResponder = folder
        changed()
        form.show(parent: parent)
        if unavailable { Announce.say(form.validation.stringValue, from: form.window) }
    }

    private func configure(_ filters: FileFilters, catalog: LanguageCatalog?) {
        for field in [folder, tag] {
            field.delegate = self
            field.usesSingleLineMode = true
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        folder.stringValue = filters.folder ?? ""
        folder.placeholderString = Strings.text("tokens.editor.path", "Relative path, such as Notes/Work")
        tag.stringValue = filters.tag ?? ""
        tag.placeholderString = Strings.text("tokens.editor.name", "Full tag name")
        let any = Strings.text("tokens.editor.any", "Any")
        open.addItems(withTitles: [
            any, Strings.text("tokens.editor.openOnly", "Open"), Strings.text("tokens.editor.closedOnly", "Closed")
        ])
        open.selectItem(at: filters.open.map { $0 ? 1 : 2 } ?? 0)
        language.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        language.addItem(withTitle: any)
        let profiles = (catalog?.profiles ?? []).sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        let titles = Dictionary(grouping: profiles, by: \.title)
        for profile in profiles {
            let title = WorkspaceReferencePresentation.singleLine(profile.title)
            let label =
                titles[profile.title]?.count == 1 && title != any
                ? title
                : String(
                    format: Strings.text("tokens.editor.distinguish", "%@ (%@)"), title, profile.id)
            let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
            item.representedObject = profile.id
            language.menu?.addItem(item)
            if filters.language == profile.id { language.select(item) }
        }
        if let id = filters.language, language.indexOfSelectedItem == 0 {
            let item = NSMenuItem(
                title: Strings.text("tokens.editor.missing", "Unavailable language"), action: nil, keyEquivalent: "")
            item.representedObject = id
            language.menu?.addItem(item)
            language.select(item)
            missing = item
        }
        language.isEnabled = language.numberOfItems > 1
        dateEnabled.identifier = .init("tokens.dateEnabled")
        ControlPresentation.label(
            Strings.text("tokens.editor.enable", "Filter by modification date"), control: dateEnabled)
        dateEnabled.state = filters.modifiedSince == nil ? .off : .on
        date.datePickerStyle = .textFieldAndStepper
        date.datePickerElements = [.yearMonthDay]
        date.calendar = Calendar.current
        date.dateValue = filters.modifiedSince ?? Date()
        savedBoundary = filters.modifiedSince
        if let savedBoundary, Calendar.current.startOfDay(for: savedBoundary) != savedBoundary {
            let hint = String(
                format: Strings.text(
                    "tokens.editor.time",
                    "Saved start %@. Choose another day to use local midnight."),
                savedBoundary.formatted(date: .abbreviated, time: .standard))
            date.toolTip = hint
            date.setAccessibilityHelp(hint)
        }
        date.identifier = .init("tokens.modifiedSince")
        ControlPresentation.label(
            Strings.text("tokens.editor.date", "Modified on or after this local date"), control: date)
        for control in [language, open, dateEnabled, date] as [NSControl] {
            control.target = self
            control.action = #selector(changed)
        }
    }

    private func row(_ key: String, _ title: String, _ view: NSView) -> [NSView] {
        let label = NSTextField(labelWithString: title)
        if let control = view as? NSControl {
            control.identifier = .init("tokens." + key)
            ControlPresentation.label(
                Strings.formAction(title, scope: form.window.title), control: control, caption: label)
        }
        let remove = NSButton(
            title: Strings.text("tokens.editor.remove", "Remove"), target: self, action: #selector(removeFilter(_:)))
        remove.identifier = .init("tokens.remove." + key)
        remove.tag = removals.count
        ControlPresentation.label(
            String(format: Strings.text("tokens.editor.removeNamed", "Remove filter for %@"), title), control: remove)
        removals.append(remove)
        for item in [view, remove] {
            item.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        }
        return [label, view, remove]
    }

    private var unavailable: Bool { missing != nil && language.selectedItem === missing }

    func controlTextDidChange(_ notification: Notification) { changed() }

    @objc private func changed() {
        form.clearValidation()
        date.isEnabled = dateEnabled.state == .on
        let active = [
            !folder.stringValue.isEmpty, language.indexOfSelectedItem > 0, !tag.stringValue.isEmpty,
            open.indexOfSelectedItem > 0, date.isEnabled
        ]
        for (button, enabled) in zip(removals, active) { button.isEnabled = enabled }
        if unavailable {
            form.validation.stringValue = Strings.text(
                "tokens.editor.unavailable",
                "The saved language is unavailable. Choose another language or remove that filter.")
            form.validation.isHidden = false
        }
    }

    private func clearBoundary() {
        savedBoundary = nil
        date.toolTip = nil
        date.setAccessibilityHelp(nil)
    }

    @objc private func removeFilter(_ sender: NSButton) {
        guard form.commitEditing() else { return }
        let focus: NSView
        switch sender.tag {
        case 0:
            folder.stringValue = ""
            focus = folder
        case 1:
            language.selectItem(at: 0)
            focus = language
        case 2:
            tag.stringValue = ""
            focus = tag
        case 3:
            open.selectItem(at: 0)
            focus = open
        default:
            clearBoundary()
            dateEnabled.state = .off
            focus = dateEnabled
        }
        changed()
        form.window.makeFirstResponder(focus)
    }

    private func clearAll() {
        guard form.commitEditing() else { return }
        folder.stringValue = ""
        language.selectItem(at: 0)
        tag.stringValue = ""
        open.selectItem(at: 0)
        clearBoundary()
        dateEnabled.state = .off
        changed()
        form.window.makeFirstResponder(folder)
    }

    private func submit() {
        guard (form.window.firstResponder as? NSTextView)?.hasMarkedText() != true, form.commitEditing() else { return }
        guard !unavailable else {
            changed()
            form.window.makeFirstResponder(language)
            Announce.say(form.validation.stringValue, from: form.window)
            return
        }
        var filters = FileFilters()
        var field: NSView? = folder
        do {
            filters.folder = folder.stringValue.isEmpty ? nil : folder.stringValue
            try filters.validate()
            field = tag
            filters.tag = tag.stringValue.isEmpty ? nil : tag.stringValue
            try filters.validate()
            field = language
            filters.language = language.selectedItem?.representedObject as? String
            try filters.validate()
            field = date
            filters.open = open.indexOfSelectedItem == 0 ? nil : open.indexOfSelectedItem == 1
            if dateEnabled.state == .on {
                // A change of time zone must not broaden an unrelated saved filter edit.
                if let savedBoundary, Calendar.current.isDate(savedBoundary, inSameDayAs: date.dateValue) {
                    filters.modifiedSince = savedBoundary
                } else {
                    filters.modifiedSince = Calendar.current.startOfDay(for: date.dateValue)
                }
            }
            try filters.validate()
            field = nil
            try onApply(filters)
            form.close()
        } catch {
            form.showValidation(error, field: field)
            if field == nil { form.window.makeFirstResponder(folder) }
        }
    }
}
