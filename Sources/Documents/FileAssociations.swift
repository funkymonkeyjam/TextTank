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

// DS-44–45, DS-52, DS-67, DS-70–73, DS-95, DS-107
@MainActor final class FileAssociationsSheet: NSObject, NSComboBoxDelegate {
    private let form = FormPanel(
        title: Strings.text("associations.title", "File Associations"), identifier: "associations.sheet",
        size: .init(width: 570, height: 390))
    private let field = NSComboBox()
    private let picker = NSPopUpButton()
    private let scope = NSTextView()
    private let current = NSTextField(labelWithString: "")
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var apply: NSButton!
    private var done: NSButton!
    private let service: AssociationService
    private var review: (FileAssociation, AssociationApps)?
    private var pending: Task<Void, Never>?
    private var changing = false

    init(service: AssociationService) { self.service = service }

    func show(in parent: NSWindow, restoreFocus: @escaping () -> Void) {
        form.retainPresentationOwner(self)
        form.onClose = { [weak self] in
            self?.pending?.cancel()
            restoreFocus()
        }
        form.shouldCloseWindow = { [weak self] in self?.changing != true }
        form.window.contentMinSize = .init(width: 520, height: 370)
        form.note(
            Strings.text(
                "associations.intro",
                "Choose or type a file extension. macOS uses the same default app for all extensions listed together."))
        field.addItems(withObjectValues: [
            "txt", "md", "log", "csv", "tsv", "json", "xml", "yaml", "toml", "ini", "html", "css", "js", "py", "swift",
            "sql"
        ])
        field.stringValue = "txt"
        field.delegate = self
        field.target = self
        field.action = #selector(refresh)
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        form.field(
            Strings.text("associations.extension", "Extension"), control: field, identifier: "associations.extension")
        scope.identifier = .init("associations.scope")
        scope.isEditable = false
        scope.isRichText = false
        scope.drawsBackground = false
        scope.font = .systemFont(ofSize: NSFont.systemFontSize)
        scope.textColor = .labelColor
        scope.textContainer?.widthTracksTextView = true
        scope.textContainer?.lineFragmentPadding = 0
        scope.autoresizingMask = [.width]
        scope.setAccessibilityLabel(Strings.text("associations.aliases", "File type and affected extensions"))
        let list = NSScrollView()
        list.drawsBackground = false
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.documentView = scope
        list.heightAnchor.constraint(equalToConstant: 68).isActive = true
        form.add(list)
        current.identifier = .init("associations.current")
        current.lineBreakMode = .byTruncatingMiddle
        form.add(current)
        picker.identifier = .init("associations.apps")
        picker.target = self
        picker.action = #selector(selectApp)
        let caption = NSTextField(labelWithString: Strings.text("associations.open", "Open with"))
        caption.widthAnchor.constraint(equalToConstant: 110).isActive = true
        ControlPresentation.label(
            Strings.text("associations.appLabel", "Default app for this file type"), control: picker, caption: caption)
        let row = NSStackView(views: [caption, picker])
        row.spacing = 12
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(row)
        status.identifier = .init("associations.status")
        status.preferredMaxLayoutWidth = 480
        form.add(status)
        form.add(NSView())
        done = form.button(Strings.text("associations.done", "Done"), identifier: "associations.done", cancel: true) {
            [weak self] in
            guard let self, !self.changing else { return }
            self.form.close()
        }
        apply = form.button(Strings.text("associations.apply", "Set Default App"), identifier: "associations.apply") {
            [weak self] in self?.submit()
        }
        apply.hasDestructiveAction = true
        form.window.initialFirstResponder = field
        form.cycleTab(through: [field, scope, picker, apply, done])
        form.show(parent: parent)
        refresh()
    }

    func controlTextDidChange(_ notification: Notification) { refresh() }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard let value = field.objectValueOfSelectedItem as? String else { return }
        reviewExtension(value)
    }

    @objc private func refresh() { reviewExtension(field.stringValue) }

    private func reviewExtension(_ input: String) {
        guard !changing else { return }
        pending?.cancel()
        review = nil
        picker.removeAllItems()
        picker.isEnabled = false
        apply.isEnabled = false
        scope.string = ""
        current.stringValue = ""
        status.stringValue = Strings.text("associations.checking", "Checking the file type…")
        let lookup = service.lookup
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let result = await Task.detached {
                FileAssociation(input).map { ($0, lookup($0.type)) }
            }.value
            guard let self, !Task.isCancelled, self.form.acceptsActions else { return }
            guard let (file, apps) = result else {
                self.status.stringValue = Strings.text(
                    "associations.invalid",
                    "Enter one text file extension, such as txt or .md. Paths and nontext file types aren’t supported.")
                self.field.setAccessibilityHelp(self.status.stringValue)
                return
            }
            self.display(file, apps)
        }
    }

    private func name(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    private func display(_ file: FileAssociation, _ apps: AssociationApps) {
        field.setAccessibilityHelp(nil)
        review = (file, apps)
        let aliases = file.extensions.map { "." + $0 }.joined(separator: ", ")
        scope.string = String(
            format: Strings.text("associations.scope", "%@  ·  %@"),
            file.type.localizedDescription ?? Strings.text("associations.custom", "Custom extension"), aliases)
        scope.scrollRangeToVisible(NSRange(location: 0, length: 0))
        current.stringValue =
            apps.current.map { String(format: Strings.text("associations.current", "Current app: %@"), name($0)) }
            ?? Strings.text("associations.none", "No default app found.")
        current.toolTip = apps.current?.path
        picker.removeAllItems()
        for url in apps.choices {
            let item = NSMenuItem(title: name(url), action: nil, keyEquivalent: "")
            item.toolTip = url.path
            picker.menu?.addItem(item)
        }
        picker.selectItem(at: 0)
        picker.isEnabled = apps.choices.count > 1
        if !changing { selectApp() }
    }

    @objc private func selectApp() {
        guard let (_, apps) = review, apps.choices.indices.contains(picker.indexOfSelectedItem) else { return }
        let selected = apps.choices[picker.indexOfSelectedItem]
        apply.isEnabled = !changing && apps.current?.path != selected.path
        status.stringValue =
            apps.current?.path == selected.path
            ? Strings.text(
                "associations.already",
                "This app is already the default. To choose another app, you can also use Get Info in Finder.")
            : Strings.text(
                "associations.effect",
                "This changes how files of this type open on this Mac. You can change the default again here or in Finder."
            )
    }

    private func submit() {
        guard let (file, apps) = review, !changing, apply.isEnabled,
            apps.choices.indices.contains(picker.indexOfSelectedItem)
        else { return }
        guard FileAssociation(field.stringValue) == file else {
            refresh()
            return
        }
        let target = apps.choices[picker.indexOfSelectedItem]
        changing = true
        field.isEnabled = false
        picker.isEnabled = false
        apply.isEnabled = false
        done.isEnabled = false
        status.stringValue = Strings.text("associations.wait", "Waiting for macOS…")
        let lookup = service.lookup
        pending = Task { [weak self] in
            let latest = await Task.detached { lookup(file.type) }.value
            guard let self, self.form.acceptsActions, !Task.isCancelled else { return }
            let message: String
            let result: AssociationApps
            if latest.current != apps.current || !latest.choices.contains(target) {
                result = latest
                message = Strings.text(
                    "associations.stale", "The available apps changed. Review the current app and try again.")
            } else {
                var cancelled = false
                do { try await self.service.change(target, file.type) } catch {
                    cancelled = (error as NSError).code == NSUserCancelledError
                }
                result = await Task.detached { lookup(file.type) }.value
                if result.current?.path == target.path {
                    message = String(
                        format: Strings.text("associations.success", "%@ is now the default app for this file type."),
                        self.name(target))
                } else if cancelled {
                    message = Strings.text("associations.cancelled", "Change cancelled. Check the current app above.")
                } else {
                    message = Strings.text(
                        "associations.failure",
                        "macOS didn’t confirm this change. Check Open With in Finder’s Get Info window.")
                }
            }
            guard self.form.acceptsActions else { return }
            self.field.isEnabled = true
            self.done.isEnabled = true
            self.display(file, result)
            self.changing = false
            let index = result.choices.firstIndex(of: target) ?? 0
            self.picker.selectItem(at: index)
            self.apply.isEnabled = result.current?.path != result.choices[index].path
            self.status.stringValue = message
            self.form.window.makeFirstResponder(self.field)
        }
    }
}
