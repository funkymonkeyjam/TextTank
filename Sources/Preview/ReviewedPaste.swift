// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Bind an explicit insertion to one visible Scintilla view and its captured selection.
@MainActor final class PasteInsertion {
    private weak var owner: EditorWindowController?
    private weak var document: TextDocument?
    private weak var editor: TTEditor?
    private let epoch: UInt
    private let revision: UInt
    private let anchor: Int
    private let caret: Int
    private let format: FileFormat
    private let lineEnding: LineEnding
    let isMarkdown: Bool

    init?(_ owner: EditorWindowController, markdown: Bool) {
        guard owner.canStartReviewedPaste(markdown: markdown), let document = owner.document as? TextDocument
        else { return nil }
        let editor = owner.activeEditor
        self.owner = owner
        self.document = document
        self.editor = editor
        isMarkdown = owner.previewKind == .markdown
        epoch = document.loadEpoch
        revision = editor.revision
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
        format = document.format
        lineEnding = editor.currentLineEndingMode.lineEnding
    }

    var isCurrent: Bool {
        guard let owner, let document, let editor else { return false }
        return owner.isActiveTab && owner.isPresented && owner.activeEditor === editor
            && owner.viewMode != .preview && (owner.previewKind == .markdown) == isMarkdown
            && !owner.host.isMutatingGroups && !CompareCommandScope.blocksWorkspace
            && owner.document === document && document.isOpen && !document.isHeldForQuit
            && !document.hasPendingRelocation && document.loadEpoch == epoch && document.format == format
            && editor.revision == revision && !editor.readOnly && editor.selectionCount == 1
            && !editor.selectionIsRectangular && editor.selectionAnchor == anchor && editor.selectionCaret == caret
            && editor.currentLineEndingMode.lineEnding == lineEnding
    }

    var newline: String {
        switch lineEnding {
        case .lf: return "\n"
        case .crlf: return "\r\n"
        case .cr: return "\r"
        }
    }

    func label(maximumBytes: Int) -> String? {
        let length = abs(anchor - caret)
        guard let editor, isCurrent, length <= maximumBytes else { return nil }
        let label = editor.selectedText
        return label.utf8.count == length ? label : nil
    }

    func tableInsertion(_ table: String) -> String? {
        guard let editor, isCurrent else { return nil }
        return markdownTableInsertion(
            table, in: editor, from: min(anchor, caret), to: max(anchor, caret), newline: newline)
    }

    func reviewedInsertion(_ text: String, format: PasteRepresentation) -> String? {
        switch format {
        case .table: return tableInsertion(text)
        case .url where isMarkdown: return MarkdownWebLinkPaste.markup(url: text, title: nil, label: "")
        default: return text
        }
    }

    func apply(_ text: String, undo: String) throws {
        guard let editor, isCurrent else { throw FormFailure.documentChanged }
        _ = try FileCodec.encode(text, format: format)
        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor, reason: Strings.text("paste.review.macro", "This paste command is not recorded in macros."))
        let previous = editor.exchangeNextUndoName(undo)
        defer { _ = editor.exchangeNextUndoName(previous) }
        let range = TTByteRange(location: min(anchor, caret), length: abs(anchor - caret))
        let applied = editor.replaceRanges([range], withTexts: [text], expectedRevision: revision)
        finish?(applied)
        guard applied else { throw FormFailure.documentChanged }
    }
}

extension EditorWindowController {
    func canStartReviewedPaste(markdown: Bool) -> Bool {
        let editor = activeEditor
        guard let doc = document as? TextDocument else { return false }
        return isActiveTab && isPresented && sourceOwnsCommandFocus && !previewHasFocus && viewMode != .preview
            && (!markdown || previewKind == .markdown) && !host.isMutatingGroups && !CompareCommandScope.blocksWorkspace
            && doc.isOpen && !doc.isHeldForQuit && !doc.hasPendingRelocation && !editor.readOnly
            && editor.selectionCount == 1 && !editor.selectionIsRectangular
            && (hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    @objc func pasteWebLink(_ sender: Any?) {
        guard matchesSourceContext(sender), let target = PasteInsertion(self, markdown: true),
            let board = RuntimeEnvironment.current.generalPasteboard()
        else { return }
        let generation = board.changeCount
        guard let label = target.label(maximumBytes: MarkdownWebLinkPaste.maximumLabelBytes),
            let markup = MarkdownWebLinkPaste.markup(from: board, label: label)
        else {
            showTransientStatus(
                Strings.text("paste.web.invalid", "Copy one web URL and use a caret or a short single-line label."))
            return
        }
        guard board.changeCount == generation, canStartReviewedPaste(markdown: true) else {
            showTransientStatus(
                Strings.text("paste.review.changed", "The clipboard or insertion point changed. Try again."))
            return
        }
        do {
            try target.apply(markup, undo: Strings.text("paste.web.title", "Paste Web Link"))
        } catch {
            showTransientStatus(error.localizedDescription)
        }
    }

    @objc func pasteWithPreview(_ sender: Any?) {
        guard matchesSourceContext(sender), let target = PasteInsertion(self, markdown: false), let parent = hostWindow,
            let board = RuntimeEnvironment.current.generalPasteboard()
        else { return }
        let generation = board.changeCount
        guard let items = board.pasteboardItems, items.count == 1, let item = items.first,
            board.changeCount == generation
        else {
            showTransientStatus(Strings.text("paste.review.oneItem", "Copy one item to review it before pasting."))
            return
        }
        let options = PasteRepresentation.allCases.compactMap { representation in
            representation.pasteboardTypes.first(where: item.types.contains).map { (representation, $0) }
        }
        guard !options.isEmpty else {
            showTransientStatus(Strings.text("paste.review.noFormats", "The copied item has no supported text format."))
            return
        }
        PasteReviewPanel(target: target, board: board, generation: generation, item: item, options: options)
            .show(parent: parent)
    }
}

@MainActor private final class PasteReviewPanel: NSObject {
    typealias Option = (representation: PasteRepresentation, type: NSPasteboard.PasteboardType)
    private let title = Strings.text("paste.review.title", "Paste with a Preview")
    private lazy var form = FormPanel(title: title, identifier: "paste.review")
    private let formats = NSPopUpButton()
    private let scroll = NSTextView.scrollableTextView()
    private var preview: NSTextView { scroll.documentView as! NSTextView }
    private let target: PasteInsertion
    private let board: NSPasteboard
    private let generation: Int
    private let item: NSPasteboardItem
    private let options: [Option]
    private var conversion: Task<Void, Never>?
    private var worker: Task<String?, Never>?
    private var choice: UUID?
    private var output: String?

    init(target: PasteInsertion, board: NSPasteboard, generation: Int, item: NSPasteboardItem, options: [Option]) {
        self.target = target
        self.board = board
        self.generation = generation
        self.item = item
        self.options = options
        super.init()
    }

    func show(parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        formats.identifier = .init("paste.review.format")
        formats.addItem(withTitle: Strings.text("paste.review.choose", "Choose a Format"))
        formats.addItems(withTitles: options.map { label(for: $0.representation) })
        formats.target = self
        formats.action = #selector(selectFormat)
        formats.setAccessibilityLabel(Strings.text("paste.review.format", "Clipboard Format"))
        form.add(formats)

        preview.identifier = .init("paste.review.output")
        preview.isEditable = false
        preview.isRichText = false
        preview.isAutomaticLinkDetectionEnabled = false
        preview.isAutomaticDataDetectionEnabled = false
        preview.writingToolsBehavior = .none
        preview.isVerticallyResizable = true
        preview.autoresizingMask = [.width]
        preview.textContainer?.widthTracksTextView = true
        preview.textContainerInset = NSSize(width: 6, height: 6)
        preview.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        preview.setAccessibilityLabel(Strings.text("paste.review.output", "Text to Insert"))
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true

        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "paste.review.cancel", cancel: true)
        {
            [weak self] in self?.form.close()
        }
        let apply = form.button(Strings.text("paste.review.apply", "Paste"), identifier: "paste.review.apply") {
            [weak self] in self?.apply()
        }
        apply.isEnabled = false
        form.onClose = { [weak self] in self?.cancelWork() }
        form.cycleTab(through: [formats, preview, cancel, apply])
        form.window.initialFirstResponder = formats
        form.show(parent: parent)
    }

    private func label(for format: PasteRepresentation) -> String {
        switch format {
        case .plainText: return Strings.text("paste.review.plain", "Plain Text")
        case .richText: return Strings.text("paste.review.rich", "Rich Text as Plain Text")
        case .html: return Strings.text("paste.review.html", "HTML as Plain Text")
        case .url:
            return target.isMarkdown
                ? Strings.text("paste.review.webLink", "Web Link as Markdown")
                : Strings.text("paste.review.url", "Web Address")
        case .table: return Strings.text("paste.review.table", "Table as Markdown")
        }
    }

    private func cancelWork() {
        choice = nil
        conversion?.cancel()
        worker?.cancel()
        conversion = nil
        worker = nil
    }

    @objc private func selectFormat() {
        cancelWork()
        form.clearValidation()
        output = nil
        preview.string = ""
        form.setActionEnabled("paste.review.apply", false)
        let index = formats.indexOfSelectedItem - 1
        guard options.indices.contains(index) else { return }
        guard validateCapture() else { return }
        let request = UUID()
        choice = request
        let option = options[index]
        let data = item.data(forType: option.type)
        guard choice == request, validateCapture() else { return }
        guard let data, !data.isEmpty, data.count <= PasteRepresentation.maximumBytes else {
            unavailable()
            return
        }
        let format = option.representation, newline = target.newline
        Announce.say(Strings.text("paste.review.converting", "Preparing Paste Preview"), from: form.window)
        let worker = Task.detached(priority: .userInitiated) { format.convert(data, newline: newline) }
        self.worker = worker
        conversion = Task { [weak self] in
            let result = await worker.value
            guard !Task.isCancelled, let self, choice == request, form.acceptsActions, validateCapture() else {
                return
            }
            guard let result, let insertion = target.reviewedInsertion(result, format: format),
                insertion.utf8.count <= PasteRepresentation.maximumBytes
            else {
                unavailable()
                return
            }
            output = insertion
            preview.string = insertion
            form.setActionEnabled("paste.review.apply", true)
            Announce.say(Strings.text("paste.review.ready", "Paste Preview Ready"), from: form.window)
        }
    }

    private func apply() {
        guard let output, validateCapture() else { return }
        do {
            try target.apply(output, undo: title)
            self.output = nil
            form.close()
        } catch { form.showValidation(error) }
    }

    private func validateCapture() -> Bool {
        guard form.acceptsActions else { return false }
        guard board.changeCount == generation, target.isCurrent else {
            output = nil
            preview.string = ""
            form.setActionEnabled("paste.review.apply", false)
            form.showValidation(
                Message(
                    text: Strings.text(
                        "paste.review.changed", "The clipboard or insertion point changed. Try again.")))
            return false
        }
        return true
    }

    private func unavailable() {
        form.showValidation(
            Message(
                text: Strings.text(
                    "paste.review.unavailable",
                    "This format is unavailable, unsupported or exceeds the 256 KiB paste limit.")))
    }

    private struct Message: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }
}
