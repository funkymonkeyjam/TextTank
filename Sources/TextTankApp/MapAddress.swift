// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Review a search string, never geocode it or infer a destination.
enum MapAddress {
    static let maximumBytes = 512

    static func request(_ value: String) -> URL? {
        guard value.utf8.count <= maximumBytes else { return nil }
        let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\r\n"))
        guard address.count >= 4, address.rangeOfCharacter(from: .letters) != nil,
            value.rangeOfCharacter(from: forbidden) == nil,
            !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
            !address.contains("://"), !address.contains("@"),
            value.filter({ $0.isNewline }).count < 6,
            address.rangeOfCharacter(from: .decimalDigits) != nil
                || address.split(whereSeparator: { $0.isNewline || $0 == "," || $0 == "、" || $0 == "，" }).filter({
                    $0.contains(where: \.isLetter)
                }).count >= 2,
            let query = address.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return URL(string: "https://maps.apple.com/search?query=" + query)
    }

    @MainActor static func open(_ url: URL, completion: @escaping @Sendable @MainActor (Bool) -> Void) {
        let maps = URL(fileURLWithPath: "/System/Applications/Maps.app", isDirectory: true)
        guard Bundle(url: maps)?.bundleIdentifier == "com.apple.Maps" else {
            completion(false)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.open([url], withApplicationAt: maps, configuration: configuration) { app, error in
            let ok = app != nil && error == nil
            DispatchQueue.main.async { completion(ok) }
        }
    }
}

extension EditorWindowController {
    var canMapAddress: Bool {
        canReviewSelection && activeEditor.selectionEnd - activeEditor.selectionStart <= MapAddress.maximumBytes
    }

    @objc func mapAddress(_ sender: Any?) {
        guard matchesSourceContext(sender), canMapAddress, let target = DetectionSelection(self) else { return }
        reviewAddress(target.text, target: target)
    }

    func reviewAddress(_ address: String, target: DetectionSelection) {
        guard let parent = hostWindow, parent.attachedSheet == nil, target.isCurrent() else { return }
        AddressReview(target, address: address).show(in: parent, owner: self)
    }
}

@MainActor final class AddressReview: NSObject, NSTextViewDelegate {
    private let edits = UndoManager()
    private var approved: String?
    private lazy var confirm = NSButton(
        checkboxWithTitle: Strings.text("mapAddress.confirm", "This field contains only the address I want to send"),
        target: self, action: #selector(approve))

    func undoManager(for view: NSTextView) -> UndoManager? { edits }

    @objc func approve() {
        approved = confirm.state == .on ? field.string : nil
        form.clearValidation()
    }

    func textDidChange(_ notification: Notification) {
        approved = nil
        confirm.state = .off
        form.clearValidation()
    }

    let form = FormPanel(
        title: Strings.text("mapAddress.title", "Map an Address"), identifier: "mapAddress",
        size: .init(width: 500, height: 388))
    let field = NSTextView()
    private let target: DetectionSelection
    private var sending = false
    var send: @MainActor (URL, @escaping @Sendable @MainActor (Bool) -> Void) -> Void = MapAddress.open

    init(_ target: DetectionSelection, address: String) {
        self.target = target
        super.init()
        edits.levelsOfUndo = 20
        field.delegate = self
        field.inlinePredictionType = .no
        field.isAutomaticTextCompletionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        field.isGrammarCheckingEnabled = false
        field.isRichText = false
        field.importsGraphics = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isAutomaticDataDetectionEnabled = false
        field.isAutomaticLinkDetectionEnabled = false
        field.writingToolsBehavior = .none
        field.allowsUndo = true
        field.font = .preferredFont(forTextStyle: .body)
        field.string = address
    }

    func show(in parent: NSWindow, owner: EditorWindowController) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = .init(width: 430, height: 360)
        form.note(
            Strings.text(
                "mapAddress.notice",
                "Check the address and remove any extra text. Open in Maps sends this field to Apple Maps, which may use the network."
            ))
        let address = Strings.text("mapAddress.label", "Address, including apartment and city")
        form.add(NSTextField(labelWithString: address))
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        field.identifier = .init("mapAddress.value")
        field.setAccessibilityLabel(address)
        field.isVerticallyResizable = true
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.textContainerInset = .init(width: 6, height: 6)
        scroll.documentView = field
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        confirm.identifier = .init("mapAddress.confirm")
        confirm.setAccessibilityLabel(confirm.title)
        form.add(confirm)
        form.shouldCloseWindow = { [weak self] in self?.sending != true }
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "mapAddress.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let open = form.button(Strings.text("mapAddress.open", "Open in Maps"), identifier: "mapAddress.open") {
            [weak self] in self?.submit()
        }
        form.cycleTab(through: [field, confirm, cancel, open])
        form.window.initialFirstResponder = field
        form.onClose = { [weak owner, weak parent, weak editor = owner.activeEditor] in
            guard let owner, let parent, let editor, owner.activeEditor === editor, owner.isPresented,
                owner.isActiveTab, editor.window === parent, EditorLifetime.isOpen(editor), parent.attachedSheet == nil
            else { return }
            parent.makeFirstResponder(editor.rotorTextView)
        }
        form.show(parent: parent)
    }

    func submit() {
        guard form.acceptsActions, !sending, !field.hasMarkedText(),
            let parent = form.window.sheetParent, parent.attachedSheet === form.window,
            form.window.attachedSheet == nil, NSApp.modalWindow == nil
        else { return }
        guard let request = MapAddress.request(field.string) else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "mapAddress.invalid",
                        "Enter a street and number or city. Remove links, hidden characters and extra lines. Use up to 512 UTF-8 bytes."
                    )), field: field)
            return
        }
        guard confirm.state == .on, approved?.utf8.elementsEqual(field.string.utf8) == true else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text("mapAddress.check", "Check the address and confirm that it contains no other text.")),
                field: confirm)
            return
        }
        guard target.isCurrent() else {
            form.showValidation(FormFailure.documentChanged)
            return
        }
        sending = true
        field.isEditable = false
        confirm.isEnabled = false
        form.setActionEnabled("mapAddress.cancel", false)
        form.setActionEnabled("mapAddress.open", false)
        send(request) { [weak self] opened in
            guard let self, form.acceptsActions else { return }
            if opened {
                form.close()
                return
            }
            sending = false
            field.isEditable = true
            confirm.isEnabled = true
            form.setActionEnabled("mapAddress.cancel", true)
            form.setActionEnabled("mapAddress.open", true)
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "mapAddress.unavailable",
                        "Apple Maps couldn’t open this address. Check that Maps is available and try again.")),
                field: field)
        }
    }
}
