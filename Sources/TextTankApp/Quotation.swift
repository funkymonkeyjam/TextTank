// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// A single, bounded Service invocation. No metadata lookup, cross-item fallback or clipboard read.
struct Quotation {
    let text: String
    let title: String
    let source: String
    let date: String

    @MainActor init(_ board: NSPasteboard) throws {
        let generation = board.changeCount
        guard board.name != .general, let items = board.pasteboardItems, items.count == 1,
            let item = items.first, item.types.contains(.string),
            let data = item.data(forType: .string), data.count <= 32 * 1024, !data.contains(0),
            let value = String(validating: data, as: UTF8.self),
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AutomationError.invalid(
                Strings.text(
                    "quotation.selection", "Select one passage of plain text up to 32 KB and try again."))
        }
        text = value
        func field(_ type: NSPasteboard.PasteboardType, limit: Int) throws -> String {
            guard item.types.contains(type) else { return "" }
            guard let bytes = item.data(forType: type), bytes.count <= limit,
                let string = String(validating: bytes, as: UTF8.self), Self.singleLine(string, limit: limit)
            else {
                throw AutomationError.invalid(
                    Strings.text(
                        "quotation.invalid", "The source details couldn’t be read. Try a plain text selection."))
            }
            return string
        }
        title = try field(.init("public.url-name"), limit: 512)
        source = try field(.URL, limit: 2047)
        date = try field(.init("app.texttank.source-date"), limit: 128)
        guard board.changeCount == generation else {
            throw AutomationError.invalid(
                Strings.text(
                    "quotation.changed", "The selection changed. Select the passage again."))
        }
    }

    static func singleLine(_ value: String, limit: Int) -> Bool {
        value.utf8.prefix(limit + 1).count <= limit
            && !value.unicodeScalars.contains {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                    || CharacterSet.newlines.contains($0)
            }
    }

    /// Keep the exact spelling, order and repetitions of every other field, including empty fields.
    /// Split at ASCII bytes so combining marks cannot hide a delimiter.
    static func removingTracking(from raw: String) -> String {
        guard raw.utf8.prefix(2048).count < 2048 else { return raw }
        let bytes = Array(raw.utf8)
        let end = bytes.firstIndex(of: 35) ?? bytes.endIndex
        guard let start = bytes[..<end].firstIndex(of: 63) else { return raw }
        let keys: Set<String> = [
            "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "gclid", "fbclid"
        ]
        let fields = bytes[(start + 1)..<end].split(separator: 38, omittingEmptySubsequences: false)
        let keep = fields.filter { part in
            let key = String(decoding: part.prefix { $0 != 61 }, as: UTF8.self)
            return !keys.contains(key.lowercased())
        }
        guard keep.count != fields.count else { return raw }
        var result = Array(bytes[..<start])
        if !keep.isEmpty {
            result.append(63)
            result.append(contentsOf: keep.joined(separator: [38]))
        }
        result.append(contentsOf: bytes[end...])
        return String(decoding: result, as: UTF8.self)
    }
}

/// DS-42–45, 67, 70–74, 90–92, 97, 106–107. Only Create Document may publish the reviewed copy.
@MainActor final class QuotationReview: NSObject, NSTextFieldDelegate {
    static var busy: AutomationError {
        .invalid(Strings.text("quotation.busy", "TextTank is busy. Finish the current review and try again."))
    }

    static func available(allowing sheet: NSWindow? = nil) -> Bool {
        guard NSApp.modalWindow == nil, !TextDocument.quitIsCertain,
            EditorServices.current?.reviewingTermination() != true,
            (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true,
            !CompareCommandScope.blocksWorkspace, EditorServices.current?.macros?.recordingStatus != .recording
        else { return false }
        let host = WorkspaceWindowController.current
        return host.acceptsDocumentCreation && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !host.tabCommands.isTerminating
            && (!host.hasAttachedSheet || (sheet != nil && host.window?.attachedSheet === sheet))
            && (host.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    let form = FormPanel(
        title: Strings.text("quotation.name", "Capture Quotation"), identifier: "quotation",
        size: .init(width: 610, height: 570))
    let titleField: NSTextField
    let sourceField: NSTextField
    let dateField: NSTextField
    let tracking = NSButton(
        checkboxWithTitle: Strings.text("quotation.tracking", "Remove common tracking parameters"),
        target: nil, action: nil)
    let attribution = NSTextView()
    private let quotedText: String
    private let permits: @MainActor () -> Bool
    private let create: @MainActor (String) -> Void
    private var submitting = false

    init(
        _ selection: Quotation, permits: @escaping @MainActor () -> Bool, create: @escaping @MainActor (String) -> Void
    ) {
        self.permits = permits
        self.create = create
        quotedText = "“" + selection.text + "”"
        titleField = NSTextField(string: selection.title)
        sourceField = NSTextField(string: selection.source)
        dateField = NSTextField(string: selection.date)
        super.init()
    }

    func show() {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = .init(width: 490, height: 520)
        form.body.spacing = 8
        let passage = NSTextView()
        passage.string = quotedText
        addPreview(passage, label: Strings.text("quotation.passage", "Quotation"), id: "quotation.passage")
        form.note(
            Strings.text(
                "quotation.notice",
                "Source details are optional. Check for private information before creating a document. Changing a link can break it."
            ))
        addField(titleField, label: Strings.text("quotation.title", "Page title"), id: "quotation.title")
        addField(dateField, label: Strings.text("quotation.date", "Source date"), id: "quotation.date")
        addField(sourceField, label: Strings.text("quotation.url", "Web address"), id: "quotation.url")
        sourceField.placeholderString = "https://"
        tracking.target = self
        tracking.action = #selector(toggleTracking)
        tracking.identifier = .init("quotation.tracking")
        tracking.setAccessibilityLabel(tracking.title)
        tracking.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        form.add(tracking)
        addPreview(
            attribution, label: Strings.text("quotation.attribution", "Source to include"), id: "quotation.attribution")
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "quotation.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let save = form.button(Strings.text("quotation.create", "Create Document"), identifier: "quotation.create") {
            [weak self] in self?.submit()
        }
        form.cycleTab(through: [passage, titleField, dateField, sourceField, tracking, attribution, cancel, save])
        form.window.initialFirstResponder = passage
        refresh()
        let host = WorkspaceWindowController.current
        let parent = host.window.flatMap { $0.isVisible && !$0.isMiniaturized ? $0 : nil }
        if parent == nil { form.window.listedInWindowMenu = true }
        form.onClose = { [weak self, weak parent, weak prior = parent?.firstResponder] in
            guard self?.submitting == false, let parent, parent.attachedSheet == nil,
                let view = prior as? NSView, view.window === parent, !view.isHiddenOrHasHiddenAncestor
            else { return }
            parent.makeFirstResponder(view)
        }
        form.show(parent: parent)
    }

    private func addField(_ field: NSTextField, label: String, id: String) {
        field.delegate = self
        field.allowsWritingTools = false
        field.isAutomaticTextCompletionEnabled = false
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.field(label, control: field, identifier: id)
    }

    private func addPreview(_ text: NSTextView, label: String, id: String) {
        form.add(NSTextField(labelWithString: label))
        text.identifier = .init(id)
        text.setAccessibilityLabel(label)
        text.isRichText = false
        text.isSelectable = true
        text.isEditable = false
        text.writingToolsBehavior = .none
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = .init(width: 6, height: 6)
        text.font = .preferredFont(forTextStyle: .body)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true
        if text === attribution {
            let preferred = scroll.heightAnchor.constraint(equalToConstant: 84)
            preferred.priority = .defaultHigh
            preferred.isActive = true
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === sourceField { tracking.state = .off }
        form.clearValidation()
        refresh()
    }

    @objc private func toggleTracking() {
        refresh()
        Announce.say(Strings.text("quotation.updated", "Check the updated source below."), from: form.window)
    }

    private var included: String {
        let url = sourceField.stringValue
        let kept = tracking.state == .on ? Quotation.removingTracking(from: url) : url
        return [titleField.stringValue, dateField.stringValue, kept].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func refresh() {
        let raw = sourceField.stringValue
        tracking.isEnabled = Quotation.removingTracking(from: raw) != raw
        if !tracking.isEnabled { tracking.state = .off }
        attribution.string = validFields ? included : ""
    }

    private var validFields: Bool {
        Quotation.singleLine(titleField.stringValue, limit: 512)
            && Quotation.singleLine(dateField.stringValue, limit: 128)
            && Quotation.singleLine(sourceField.stringValue, limit: 2047)
    }

    func submit() {
        guard form.acceptsActions, !submitting, form.window.attachedSheet == nil,
            (form.window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true, form.commitEditing()
        else { return }
        for (field, limit) in [(titleField, 512), (dateField, 128), (sourceField, 2047)] {
            guard Quotation.singleLine(field.stringValue, limit: limit) else {
                form.showValidation(
                    AutomationError.invalid(
                        Strings.text(
                            "quotation.line",
                            "Shorten this field and keep it on one line, or clear it.")), field: field)
                return
            }
        }
        let raw = sourceField.stringValue
        let url = tracking.state == .on ? Quotation.removingTracking(from: raw) : raw
        guard
            raw.isEmpty
                || (MarkdownWebLinkPaste.webURL(raw) != nil && MarkdownWebLinkPaste.webURL(url) != nil
                    && raw == raw.trimmingCharacters(in: .whitespaces))
        else {
            form.showValidation(
                AutomationError.invalid(
                    Strings.text(
                        "quotation.address",
                        "Enter a full http or https address without credentials or spaces, or clear the field.")),
                field: sourceField)
            return
        }
        let details = included
        guard details.utf8.elementsEqual(attribution.string.utf8) else {
            refresh()
            form.showValidation(
                AutomationError.invalid(
                    Strings.text(
                        "quotation.review",
                        "The source changed. Check the updated source before creating the document.")),
                field: attribution)
            return
        }
        guard permits(), Self.available(allowing: form.window) else {
            form.showValidation(Self.busy)
            return
        }
        submitting = true
        form.close()
        guard permits(), Self.available(allowing: form.window) else {
            WorkspaceWindowController.current.showTabMessage(Self.busy.localizedDescription)
            return
        }
        create(details.isEmpty ? quotedText : quotedText + "\n\n" + details)
    }
}
