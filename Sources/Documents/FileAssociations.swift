// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore
import UniformTypeIdentifiers

/// One explicit system request per reviewed type. Nothing is stored in EditorSettings.
struct FileAssociation: Equatable, Sendable {
    let type: UTType
    let extensions: [String]

    init?(_ input: String) {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.first == "." { name.removeFirst() }
        guard (1...64).contains(name.utf8.count),
            name.allSatisfy({ $0.isLetter || $0.isNumber || "_+-".contains($0) }),
            let preferred = UTType(filenameExtension: name)
        else { return nil }
        // For ambiguous extensions such as .ts, never request the movie type.
        let resolved =
            preferred.conforms(to: .text) || preferred.isDynamic
            ? preferred
            : UTType.types(tag: name, tagClass: .filenameExtension, conformingTo: .text)
                .first(where: { !$0.isDynamic })
        guard let resolved, resolved != .text, resolved != .sourceCode, resolved != .script,
            resolved.conforms(to: .data), !resolved.conforms(to: .package),
            !resolved.conforms(to: .application)
        else { return nil }
        type = resolved
        let aliases = Set((resolved.tags[.filenameExtension] ?? []).map { $0.lowercased() })
        extensions = [name] + aliases.subtracting([name]).sorted()
    }
}

struct AssociationApps: Equatable, Sendable {
    let current: URL?
    let choices: [URL]
}

struct AssociationService {
    let lookup: @Sendable (UTType) -> AssociationApps
    let change: @MainActor (URL, UTType) async throws -> Void

    @MainActor static let system = Self(
        lookup: { type in
            let workspace = NSWorkspace.shared
            let current = workspace.urlForApplication(toOpen: type)
            let others = workspace.urlsForApplications(toOpen: type).filter {
                $0.lastPathComponent != Bundle.main.bundleURL.lastPathComponent
            }
            return AssociationApps(current: current, choices: [Bundle.main.bundleURL] + others)
        },
        change: { app, type in
            guard AppStorage.permitsLegacyDefaults else { throw CocoaError(.featureUnsupported) }
            try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
        })
}

// DS-41–45, DS-51–53, DS-67, DS-70–74, DS-95, DS-107
@MainActor final class FileAssociationsSheet: NSObject {
    private final class List: NSStackView {
        override var isFlipped: Bool { true }
    }
    private final class Check: NSButton {
        override var acceptsFirstResponder: Bool { isEnabled }
    }

    @MainActor private final class Row {
        let file: FileAssociation
        var apps: AssociationApps
        let check = Check(checkboxWithTitle: "", target: nil, action: nil)
        let current = NSTextField(wrappingLabelWithString: "")
        let result = NSTextField(wrappingLabelWithString: "")
        var aliases: NSTextField?

        init(_ file: FileAssociation, _ apps: AssociationApps) {
            self.file = file
            self.apps = apps
        }
    }

    private let form = FormPanel(
        title: Strings.text("associations.title", "File Associations"), identifier: "associations.sheet",
        size: .init(width: 620, height: 546))
    private let list = List()
    private let field = NSTextField()
    private let add = NSButton()
    private let picker = NSPopUpButton()
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var apply: NSButton!
    private var done: NSButton!
    private let service: AssociationService
    private var rows: [Row] = []
    private var choices: [URL] = []
    private var pending: Task<Void, Never>?
    private var changing = false
    private var stopping = false

    init(service: AssociationService) { self.service = service }

    func show(in parent: NSWindow, restoreFocus: @escaping () -> Void) {
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.pending?.cancel()
            restoreFocus()
        }
        form.shouldCloseWindow = { [weak self] in self?.changing != true }
        form.window.contentMinSize = .init(width: 550, height: 460)
        form.note(
            Strings.text(
                "associations.intro",
                "Check the file types you want to change. Extensions on the same row share a default app. macOS may ask you to confirm each change."
            ))
        let header = NSStackView(views: [
            NSTextField(labelWithString: Strings.text("associations.extensions", "File extensions")),
            NSView(), NSTextField(labelWithString: Strings.text("associations.currentApp", "Current app"))
        ])
        form.add(header)
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.identifier = .init("associations.list")
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 3
        list.edgeInsets = .init(top: 5, left: 10, bottom: 5, right: 10)
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        form.add(scroll)
        field.identifier = .init("associations.extension")
        field.placeholderString = Strings.text("associations.placeholder", "Other extension, such as .cfg")
        field.setAccessibilityLabel(Strings.text("associations.other", "Other file extension"))
        field.target = self
        field.action = #selector(addExtension)
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        add.title = Strings.text("associations.add", "Add")
        add.bezelStyle = .rounded
        add.identifier = .init("associations.add")
        add.target = self
        add.action = #selector(addExtension)
        add.setAccessibilityLabel(Strings.text("associations.addLabel", "Add and check this extension"))
        add.cell?.setAccessibilityLabel(add.accessibilityLabel())
        form.add(NSStackView(views: [field, add]))
        picker.identifier = .init("associations.apps")
        picker.target = self
        picker.action = #selector(selectApp)
        let caption = NSTextField(labelWithString: Strings.text("associations.open", "Open with"))
        ControlPresentation.label(
            Strings.text("associations.appLabel", "Default app for checked file types"), control: picker,
            caption: caption)
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(NSStackView(views: [caption, picker, NSView()]))
        status.identifier = .init("associations.status")
        status.preferredMaxLayoutWidth = 500
        form.add(status)
        done = form.button(Strings.text("associations.done", "Done"), identifier: "associations.done", cancel: true) {
            [weak self] in
            guard let self else { return }
            if self.changing {
                self.stopping = true
                self.done.isEnabled = false
                self.status.stringValue = Strings.text("associations.stopping", "Stopping after the current request…")
            } else {
                self.form.close()
            }
        }
        apply = form.button(Strings.text("associations.apply", "Set Default App"), identifier: "associations.apply") {
            [weak self] in self?.submit()
        }
        apply.hasDestructiveAction = true
        form.show(parent: parent)
        load(
            [
                "txt", "md", "csv", "tsv", "json", "xml", "log", "yaml", "ini", "toml", "html", "css", "js", "ts", "py",
                "sh", "sql", "swift", "c", "cpp", "h", "java", "php", "rb", "go", "rs", "lua", "pl", "r", "tex", "diff",
                "rtf"
            ], custom: false)
    }

    @objc private func addExtension() {
        guard add.isEnabled else { return }
        load([field.stringValue], custom: true)
    }

    private func load(_ names: [String], custom: Bool) {
        field.isEnabled = false
        add.isEnabled = false
        picker.isEnabled = false
        apply.isEnabled = false
        status.stringValue = Strings.text("associations.loading", "Checking default apps…")
        let lookup = service.lookup
        pending = Task { [weak self] in
            let files = await Task.detached {
                var seen = Set<UTType>()
                return names.compactMap { name -> (FileAssociation, AssociationApps)? in
                    guard let file = FileAssociation(name), seen.insert(file.type).inserted else { return nil }
                    return (file, lookup(file.type))
                }
            }.value
            guard let self, self.form.acceptsActions, !Task.isCancelled else { return }
            self.add.isEnabled = true
            self.field.isEnabled = true
            for (file, apps) in files {
                let row = self.rows.first { $0.file.type == file.type } ?? self.insert(file, apps)
                row.apps = apps
                self.update(row)
                if custom {
                    row.check.state = .on
                    self.field.stringValue = ""
                    self.field.setAccessibilityHelp(nil)
                    self.focus(row)
                }
            }
            self.selectionChanged()
            if !custom, let first = self.rows.first { self.focus(first) }
            if files.isEmpty {
                self.status.stringValue = Strings.text(
                    "associations.invalid",
                    "Enter one text file extension, such as txt or .md. Paths and nontext file types aren’t supported.")
                self.field.setAccessibilityHelp(self.status.stringValue)
                self.field.selectText(nil)
            }
        }
    }

    private func focus(_ row: Row) {
        form.window.contentView?.layoutSubtreeIfNeeded()
        form.window.makeFirstResponder(row.check)
        var rect = row.check.convert(row.check.bounds, to: list)
        for label in [row.aliases, row.result].compactMap({ $0 }) where !label.isHidden {
            rect = rect.union(label.convert(label.bounds, to: list))
        }
        rect.size.height = min(rect.height, max(28, list.visibleRect.height - 8))
        list.scrollToVisible(rect.insetBy(dx: 0, dy: -4))
    }

    private func insert(_ file: FileAssociation, _ apps: AssociationApps) -> Row {
        let row = Row(file, apps)
        let ext = file.extensions.map { "." + $0 }.joined(separator: ", ")
        let short = ext.count <= 25
        if short {
            row.check.title = ext
        } else if file.extensions.count == 1 || file.extensions[0].count > 15 {
            row.check.title = Strings.text("associations.custom", "Custom extension")
        } else {
            row.check.title = String(
                format: Strings.text("associations.group", ".%@ and related extensions"), file.extensions[0])
        }
        row.check.identifier = .init("associations.check." + file.extensions[0])
        row.check.target = self
        row.check.action = #selector(selectionChanged)
        row.check.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        row.check.toolTip = file.type.localizedDescription
        row.current.identifier = .init("associations.current." + file.extensions[0])
        row.current.alignment = .right
        row.current.lineBreakMode = .byCharWrapping
        row.current.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = NSStackView(views: [row.check, NSView(), row.current])
        append(line)
        if !short {
            let aliases = NSTextField(
                wrappingLabelWithString: ext)
            row.aliases = aliases
            aliases.lineBreakMode = file.extensions.count == 1 ? .byCharWrapping : .byWordWrapping
            aliases.identifier = .init("associations.aliases." + file.extensions[0])
            append(aliases)
        }
        row.result.identifier = .init("associations.result." + file.extensions[0])
        row.result.isHidden = true
        append(row.result)
        rows.append(row)
        return row
    }

    private func append(_ view: NSView) {
        list.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -20).isActive = true
    }

    private func name(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    private func update(_ row: Row, message: String = "") {
        row.current.stringValue = row.apps.current.map(name) ?? Strings.text("associations.none", "No default app")
        row.current.toolTip = row.apps.current?.path
        row.result.stringValue = message
        row.result.isHidden = message.isEmpty
        let label = String(
            format: Strings.text("associations.checkLabel", "Include %@. Current app: %@."),
            row.file.extensions.map { "." + $0 }.joined(separator: ", "), row.current.stringValue)
        row.check.setAccessibilityLabel(label)
        row.check.cell?.setAccessibilityLabel(label)
        row.check.setAccessibilityHelp(message.isEmpty ? nil : message)
    }

    private var selected: [Row] { rows.filter { $0.check.state == .on } }

    @objc private func selectionChanged() {
        guard add.isEnabled else { return }
        let checked = selected
        let previous = checked.isEmpty ? nil : target
        choices =
            (checked.first ?? rows.first)?.apps.choices.filter { url in
                checked.allSatisfy { $0.apps.choices.contains(url) }
            } ?? []
        picker.removeAllItems()
        for url in choices {
            let item = NSMenuItem(title: name(url), action: nil, keyEquivalent: "")
            item.toolTip = url.path
            picker.menu?.addItem(item)
        }
        let preserved = previous.flatMap { choices.firstIndex(of: $0) }
        if !choices.isEmpty { picker.selectItem(at: preserved ?? 0) }
        picker.isEnabled = !checked.isEmpty && choices.count > 1
        selectApp()
        if previous != nil && preserved == nil {
            status.stringValue = Strings.text(
                "associations.unavailable",
                "The previous app can’t open every checked file type. Review the new choice before applying.")
        }
        configureKeyboard()
    }

    // Treat the list as one Tab stop, even on Macs that skip buttons by default.
    private func configureKeyboard() {
        guard let first = rows.first else { return }
        let panel = form.window
        FormPanel.cycleTab(in: panel, through: [first.check, field, add, picker, apply, done], includeDescendants: true)
        let tab = panel.localKeyDown
        panel.localKeyDown = { [weak self] event in
            guard let self, !self.changing, self.add.isEnabled else { return false }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard let index = self.rows.firstIndex(where: { $0.check === self.form.window.firstResponder }) else {
                return tab?(event) ?? false
            }
            if event.keyCode == 48 && (flags.isEmpty || flags == .shift) {
                return self.form.window.makeFirstResponder(flags.isEmpty ? self.field : self.done)
            }
            guard flags.isEmpty else { return false }
            switch event.keyCode {
            case 49:
                if !event.isARepeat { self.rows[index].check.performClick(nil) }
            case 125, 126:
                let next = index + (event.keyCode == 125 ? 1 : -1)
                if self.rows.indices.contains(next) { self.focus(self.rows[next]) }
            default: return false
            }
            return true
        }
    }

    @objc private func selectApp() {
        let checked = selected
        guard let target, !checked.isEmpty else {
            apply.isEnabled = false
            status.stringValue = Strings.text("associations.choose", "Check one or more file types to get started.")
            return
        }
        let count = checked.filter { $0.apps.current?.path != target.path }.count
        apply.isEnabled = count > 0
        if count == 0 {
            status.stringValue = Strings.text(
                "associations.already", "The selected app is already the default for all checked file types.")
        } else {
            let format =
                count == 1
                ? Strings.text("associations.single", "1 file type will open in %@.")
                : Strings.text("associations.multiple", "%ld file types will open in %@.")
            status.stringValue =
                count == 1 ? String(format: format, name(target)) : String(format: format, count, name(target))
        }
    }

    private var target: URL? {
        choices.indices.contains(picker.indexOfSelectedItem) ? choices[picker.indexOfSelectedItem] : nil
    }

    @objc private func submit() {
        guard !changing, apply.isEnabled, let target else { return }
        let work = selected.filter { $0.apps.current?.path != target.path }
        guard !work.isEmpty else { return }
        changing = true
        stopping = false
        for row in rows {
            row.check.isEnabled = false
            update(row)
            if row.apps.current?.path == target.path { row.check.state = .off }
        }
        field.isEnabled = false
        add.isEnabled = false
        picker.isEnabled = false
        apply.isEnabled = false
        done.title = Strings.text("associations.stop", "Stop")
        done.setAccessibilityLabel(done.title)
        done.cell?.setAccessibilityLabel(done.title)
        form.window.makeFirstResponder(done)
        status.stringValue = Strings.text("associations.wait", "Waiting for macOS…")
        pending = Task { [weak self] in
            guard let self else { return }
            var changed = 0
            for row in work {
                guard self.form.acceptsActions, !Task.isCancelled else { return }
                if self.stopping {
                    self.update(row, message: Strings.text("associations.skipped", "Skipped"))
                    continue
                }
                if await self.request(row, target) { changed += 1 }
            }
            guard self.form.acceptsActions, !Task.isCancelled else { return }
            self.changing = false
            self.field.isEnabled = true
            self.add.isEnabled = true
            for row in self.rows { row.check.isEnabled = true }
            self.done.title = Strings.text("associations.done", "Done")
            let label = Strings.formAction(self.done.title, scope: self.form.window.title)
            self.done.setAccessibilityLabel(label)
            self.done.cell?.setAccessibilityLabel(label)
            self.done.isEnabled = true
            self.selectionChanged()
            let format =
                changed == work.count
                ? Strings.text("associations.complete", "Updated %ld of %ld. You can change the default again here.")
                : Strings.text("associations.partial", "Updated %ld of %ld. Review the remaining checked items.")
            self.status.stringValue = String(format: format, changed, work.count)
            if let first = self.selected.first {
                self.focus(first)
            } else {
                self.form.window.makeFirstResponder(self.done)
            }
        }
    }

    private func request(_ row: Row, _ target: URL) async -> Bool {
        let type = row.file.type
        let lookup = service.lookup
        let latest = await Task.detached { lookup(type) }.value
        guard !Task.isCancelled, form.acceptsActions, !stopping else {
            update(row, message: Strings.text("associations.skipped", "Skipped"))
            return false
        }
        guard latest.current == row.apps.current, latest.choices.contains(target) else {
            row.apps = latest
            update(
                row,
                message: Strings.text("associations.stale", "The available apps changed. Review this file type again."))
            return false
        }
        var cancelled = false
        do { try await service.change(target, type) } catch {
            let failure = error as NSError
            cancelled =
                error is CancellationError
                || (failure.domain == NSCocoaErrorDomain && failure.code == NSUserCancelledError)
                || (failure.domain == NSOSStatusErrorDomain && failure.code == -128)
            stopping = true
        }
        row.apps = await Task.detached { lookup(type) }.value
        if row.apps.current?.path == target.path {
            row.check.state = .off
            update(row, message: Strings.text("associations.updated", "Updated"))
            return true
        }
        stopping = true
        update(
            row,
            message: cancelled
                ? Strings.text("associations.cancelled", "Change cancelled.")
                : Strings.text(
                    "associations.failure",
                    "macOS didn’t confirm this change. Check Open With in Finder’s Get Info window."))
        return false
    }
}
