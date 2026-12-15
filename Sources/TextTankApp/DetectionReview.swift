// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    @objc func detectInformation(_ sender: Any?) {
        guard matchesSourceContext(sender) else { return }
        beginDetection(
            copy: { value in
                guard let board = RuntimeEnvironment.current.generalPasteboard() else { return false }
                board.prepareForNewContents(with: .currentHostOnly)
                return board.setString(value, forType: .string)
            }, open: { NSWorkspace.shared.open($0) })
    }

    func beginDetection(copy: @escaping (String) -> Bool, open: @escaping (URL) -> Bool) {
        guard canDetectInformation, let parent = hostWindow, let selection = DetectionSelection(self),
            let source = activeEditor.checkedUTF8Data, source.count == activeEditor.byteLength,
            source[selection.range].elementsEqual(selection.text.utf8)
        else { return }
        DetectionReview(self, selection: selection, copy: copy, open: open).show(parent, source: source)
    }
}

/// Keep the exact text nonselectable so standard Copy cannot bypass revalidation.
@MainActor private final class DetectionValueView: NSTextView {
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125, 121: scrollPageDown(nil)
        case 126, 116: scrollPageUp(nil)
        case 115: scrollToBeginningOfDocument(nil)
        case 119: scrollToEndOfDocument(nil)
        default: super.keyDown(with: event)
        }
    }
}

private extension DetectedInformation.Kind {
    var label: String {
        switch self {
        case .date: Strings.text("detection.date", "Date or time")
        case .address: Strings.text("detection.address", "Street address")
        case .phone: Strings.text("detection.phone", "Phone number")
        case .web: Strings.text("detection.url", "Web address")
        }
    }

    var hint: String {
        switch self {
        case .date(let date):
            String(
                format: Strings.text(
                    "detection.interpretation",
                    "One possible reading on this Mac is %@. The date or time may be inferred. Check both before use."),
                date.formatted(date: .long, time: .shortened))
        case .address:
            Strings.text(
                "mapAddress.addressHint",
                "Check the street, apartment and postal code. Map an Address lets you correct this result.")
        case .phone:
            Strings.text("detection.phoneHint", "Check the country code and number. Copying won’t make a call.")
        case .web(nil):
            Strings.text(
                "detection.copyOnly",
                "This link can only be copied. Check the full address and protocol before using it.")
        case .web:
            Strings.text(
                "detection.handoff",
                "Open Link sends the exact address above to your browser. Only open links you trust.")
        }
    }
}

/// One result at a time. Tab moves between the result chooser and explicit actions.
/// DS-42–44, DS-51–53, DS-67, DS-70–74, DS-97, DS-100, DS-107.
@MainActor private final class DetectionReview: NSObject {
    private weak var tab: EditorWindowController?
    private let selection: DetectionSelection
    private let copy: (String) -> Bool
    private let open: (URL) -> Bool
    private let form = FormPanel(
        title: Strings.text("detection.title", "Useful Information"),
        identifier: "detection.sheet", size: NSSize(width: 620, height: 400))
    private let choices = NSPopUpButton()
    private let value = DetectionValueView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private var items: [DetectedInformation] = []
    private var job: Task<Void, Never>?
    private var displayed: Int?
    private var summary = ""
    private weak var mapButton: NSButton?
    private weak var openButton: NSButton?
    private weak var copyButton: NSButton?

    init(
        _ tab: EditorWindowController, selection: DetectionSelection,
        copy: @escaping (String) -> Bool, open: @escaping (URL) -> Bool
    ) {
        self.tab = tab
        self.selection = selection
        self.copy = copy
        self.open = open
    }

    func show(_ parent: NSWindow, source: Data) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 510, height: 364)
        form.window.isRestorable = false
        choices.identifier = .init("detection.choices")
        choices.autoenablesItems = false
        choices.isEnabled = false
        choices.target = self
        choices.action = #selector(choose)
        choices.setAccessibilityLabel(Strings.text("detection.results", "Detected items in the selection"))
        choices.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        choices.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        form.add(choices)
        let scroll = NSScrollView()
        scroll.setAccessibilityLabel(Strings.text("detection.scroll", "Review detected value with Up and Down Arrow"))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        value.identifier = .init("detection.value")
        value.isRichText = false
        value.isEditable = false
        value.isSelectable = false
        value.focusRingType = .exterior
        value.isAutomaticLinkDetectionEnabled = false
        value.isAutomaticDataDetectionEnabled = false
        value.isHorizontallyResizable = false
        value.isVerticallyResizable = true
        value.autoresizingMask = [.width]
        value.textContainer?.widthTracksTextView = true
        value.font = .preferredFont(forTextStyle: .body)
        value.textContainerInset = NSSize(width: 6, height: 6)
        value.setAccessibilityLabel(Strings.text("detection.value", "Exact detected value"))
        scroll.documentView = value
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
        form.add(scroll)
        form.add(hint)
        form.note(
            Strings.text(
                "detection.copyHint", "Copy keeps this value on this Mac. Other apps here can read the clipboard."))
        status.identifier = .init("detection.status")
        form.add(status)
        let close = form.button(Strings.text("form.cancel", "Cancel"), identifier: "detection.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let copyButton = form.button(Strings.text("detection.copy", "Copy Value"), identifier: "detection.copy") {
            [weak self] in self?.act(.copy)
        }
        let openButton = form.button(Strings.text("detection.open", "Open Link"), identifier: "detection.open") {
            [weak self] in self?.act(.web)
        }
        let mapButton = form.button(Strings.text("mapAddress.command", "Map an Address…"), identifier: "detection.map")
        {
            [weak self] in self?.act(.address)
        }
        self.mapButton = mapButton
        mapButton.isHidden = true
        mapButton.isEnabled = false
        self.copyButton = copyButton
        self.openButton = openButton
        copyButton.isEnabled = false
        openButton.isHidden = true
        openButton.isEnabled = false
        form.window.initialFirstResponder = close
        form.cycleTab(through: [choices, value, close, copyButton, openButton, mapButton])
        form.onClose = { [weak self, weak parent, weak focus = parent.firstResponder] in
            self?.job?.cancel()
            guard let parent, let tab = self?.tab, tab.isPresented, tab.isActiveTab, parent.attachedSheet == nil,
                let focus = focus as? NSView, focus.window === parent, focus === tab.activeEditor.rotorTextView
            else { return }
            parent.makeFirstResponder(focus)
        }
        form.show(parent: parent)
        say(Strings.text("detection.progress", "Checking selected prose on this Mac…"))
        let range = selection.range
        job = Task { [weak self] in
            do {
                let found = try await InformationDetector.shared.scan(source, selection: range)
                guard let self, !Task.isCancelled, self.form.acceptsActions else { return }
                guard self.selection.isCurrent() else { return self.stale() }
                self.present(found)
            } catch {
                guard !Task.isCancelled else { return }
                self?.say(
                    Strings.text(
                        "detection.failed", "Couldn’t check this passage. Try a shorter selection with less formatting."
                    ))
            }
        }
    }

    private func say(_ text: String) {
        status.stringValue = text
        if !text.isEmpty { Announce.say(text, from: form.window) }
    }

    private func stale() {
        choices.isEnabled = false
        copyButton?.isEnabled = false
        openButton?.isEnabled = false
        value.string = ""
        hint.stringValue = ""
        mapButton?.isEnabled = false
        choices.removeAllItems()
        say(Strings.text("detection.changed", "The selection changed. Cancel and check the passage again."))
    }

    private func present(_ result: InformationDetector.Findings) {
        items = result.items
        guard !items.isEmpty else {
            say(
                Strings.text(
                    "detection.none",
                    "No matching details found. Select plain prose with a date, street address, phone number or web address."
                ))
            return
        }
        for (index, item) in items.enumerated() {
            let title = String(
                format: Strings.text("detection.item", "%ld of %ld · %@ · %@"),
                index + 1, items.count, item.kind.label, String(item.value.prefix(32)))
            choices.addItem(withTitle: title)
        }
        choices.isEnabled = true
        choices.selectItem(at: 0)
        if result.partial {
            summary = Strings.text(
                "detection.partial", "Showing the first 64 results. Select a shorter passage to see more.")
        }
        choose()
        form.window.makeFirstResponder(choices)
    }

    @objc private func choose() {
        let index = choices.indexOfSelectedItem
        guard items.indices.contains(index), selection.isCurrent() else { return stale() }
        displayed = index
        let item = items[index]
        value.string = item.value
        value.scrollRangeToVisible(NSRange(location: 0, length: 0))
        hint.stringValue = item.kind.hint
        let copyTitle: String
        switch item.kind {
        case .date: copyTitle = Strings.text("detection.copyDate", "Copy Date or Time")
        case .phone: copyTitle = Strings.text("detection.copyPhone", "Copy Phone Number")
        case .address: copyTitle = Strings.text("detection.copyAddress", "Copy Address")
        case .web: copyTitle = Strings.text("detection.copyLink", "Copy Link")
        }
        copyButton?.title = copyTitle
        let label = Strings.formAction(copyTitle, scope: form.window.title)
        copyButton?.setAccessibilityLabel(label)
        copyButton?.cell?.setAccessibilityLabel(label)
        copyButton?.isEnabled = true
        let canOpen: Bool
        if case .web(.some) = item.kind { canOpen = true } else { canOpen = false }
        openButton?.isEnabled = canOpen
        openButton?.isHidden = !canOpen
        let canMap: Bool
        if case .address = item.kind { canMap = true } else { canMap = false }
        mapButton?.isHidden = !canMap
        mapButton?.isEnabled = canMap
        say(summary)
        Announce.say(item.kind.hint, from: form.window)
    }

    private enum Action { case copy, web, address }
    private func act(_ action: Action) {
        guard let parent = tab?.hostWindow, form.acceptsActions, parent.attachedSheet === form.window,
            form.window.sheetParent === parent, form.window.attachedSheet == nil, NSApp.modalWindow == nil,
            let index = displayed, index == choices.indexOfSelectedItem, items.indices.contains(index),
            items[index].value.utf8.elementsEqual(value.string.utf8), selection.isCurrent()
        else { return stale() }
        let item = items[index]
        if action == .address {
            guard case .address = item.kind, let tab else { return }
            let target = selection
            form.close()
            tab.reviewAddress(item.value, target: target)
            return
        }
        if action == .web {
            guard case .web(let url?) = item.kind else { return }
            guard open(url) else {
                say(
                    Strings.text(
                        "detection.unavailable", "Couldn’t open this link. Check your browser or copy the address."))
                return
            }
        } else if !copy(item.value) {
            say(Strings.text("detection.copyFailed", "Couldn’t copy this value. Check the clipboard and try again."))
            return
        }
        form.close()
    }
}
