// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    // Use the normal single-selection and Source readiness checks for marked text,
    // macro activity and workspace transitions. Only replacement needs a PasteInsertion.
    var canTranslateSelection: Bool {
        canShareSelection && screenshotSourceAvailable && hostWindow?.attachedSheet == nil
            && hostWindow?.firstResponder === activeEditor.rotorTextView
    }

    @objc func translateSelection(_ sender: Any?) {
        guard matchesSourceContext(sender), canTranslateSelection, let parent = hostWindow else { return }
        do {
            try TranslationReview(self).show(in: parent)
        } catch { showTransientStatus(error.localizedDescription) }
    }
}

/// Review alone never exports text. Even programmatic selection must go through
/// the explicit Copy action and its source, language and clipboard checks.
@MainActor private final class TranslationTextView: NSTextView {
    override var acceptsFirstResponder: Bool { true }
    override func copy(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool { false }
    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }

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

/// DS-20, 41–45, 70–74, 90–92, 97, 107. The sheet owns its provider task and the reviewed output.
/// A read-only document can be translated and copied without ever authorizing a write.
@MainActor final class TranslationReview: NSObject {
    private weak var owner: EditorWindowController?
    private weak var document: TextDocument?
    private weak var editor: TTEditor?
    private let epoch, revision: UInt
    private let anchor, caret: Int
    private let insertion: PasteInsertion?
    private let passage: TranslationPassage
    private let provider: TranslationProvider
    private let clipboard: () -> NSPasteboard?
    private var languages = [Locale.Language]()
    private weak var cancelButton: NSButton?
    private var task: Task<Void, Never>?
    private var result: (text: String, from: Int, to: Int)?
    let form = FormPanel(
        title: Strings.text("translation.title", "Translate Selection"), identifier: "translation.review",
        size: NSSize(width: 680, height: 540))
    let source = NSPopUpButton()
    let destination = NSPopUpButton()
    let original = NSScrollView()
    let translated = NSScrollView()
    let status = AnnouncingLabel(wrappingLabelWithString: "")

    init(
        _ owner: EditorWindowController, provider: TranslationProvider = .apple,
        clipboard: @escaping () -> NSPasteboard? = { RuntimeEnvironment.current.generalPasteboard() }
    ) throws {
        guard owner.canTranslateSelection, let document = owner.document as? TextDocument else {
            throw FormFailure.documentChanged
        }
        let editor = owner.activeEditor
        guard editor.selectionEnd - editor.selectionStart <= TranslationPassage.maximumBytes,
            let selected = owner.selectionForSharing()
        else { throw TranslationProblem.input }
        passage = try TranslationPassage(selected)
        self.owner = owner
        self.document = document
        self.editor = editor
        self.provider = provider
        self.clipboard = clipboard
        epoch = document.loadEpoch
        revision = editor.revision
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
        insertion = PasteInsertion(owner, markdown: false)
        super.init()
    }

    private var current: Bool {
        guard form.acceptsActions, let owner, let document, let editor, let parent = owner.hostWindow,
            form.window.sheetParent === parent, parent.attachedSheet === form.window,
            owner.document === document, owner.isActiveTab, owner.isPresented, owner.viewMode != .preview,
            !owner.host.isMutatingGroups, !CompareCommandScope.blocksWorkspace, owner.screenshotSourceAvailable,
            document.isOpen, !document.hasPendingRelocation, !document.isHeldForQuit, document.loadEpoch == epoch,
            owner.activeEditor === editor, editor.revision == revision, editor.selectionCount == 1,
            !editor.selectionIsRectangular, editor.selectionAnchor == anchor, editor.selectionCaret == caret
        else { return false }
        return editor.selectedText.utf8.elementsEqual(passage.text.utf8)
    }

    private func pane(_ scroll: NSScrollView, identifier: String, label: String) -> NSTextView {
        let text = TranslationTextView()
        text.isRichText = false
        text.isEditable = false
        text.isSelectable = false
        text.focusRingType = .exterior
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.writingToolsBehavior = .none
        text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.font = .preferredFont(forTextStyle: .body)
        text.identifier = .init(identifier)
        text.setAccessibilityLabel(label)
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        return text
    }

    func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = NSSize(width: 560, height: 460)
        form.note(
            Strings.text(
                "translation.note",
                "Apple Translation uses languages installed on this Mac. For mixed text, select one language at a time."
            ))
        func configure(_ picker: NSPopUpButton, _ label: String, _ id: String) {
            picker.setAccessibilityLabel(label)
            picker.identifier = .init(id)
            picker.action = #selector(changePair)
            picker.target = self
            picker.isEnabled = false
            picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            form.add(NSStackView(views: [NSTextField(labelWithString: label), picker, NSView()]))
        }
        configure(source, Strings.text("translation.source", "Original language"), "translation.source")
        let input = pane(
            original, identifier: "translation.original",
            label: Strings.text("translation.original", "Original selection"))
        input.string = passage.text
        configure(destination, Strings.text("translation.target", "Translate to"), "translation.target")
        let output = pane(
            translated, identifier: "translation.output", label: Strings.text("translation.output", "Translation"))
        let balance = original.heightAnchor.constraint(equalTo: translated.heightAnchor)
        balance.priority = .defaultHigh
        balance.isActive = true
        status.identifier = .init("translation.status")
        status.setAccessibilityLabel(Strings.text("translation.status", "Translation status"))
        status.stringValue = Strings.text("translation.loading", "Checking available languages…")
        form.add(status)
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "translation.cancel", cancel: true)
        { [weak self] in
            self?.form.close()
        }
        cancelButton = cancel
        let run = form.button(Strings.text("translation.run", "Translate"), identifier: "translation.run") {
            [weak self] in
            self?.start()
        }
        let copy = form.button(Strings.text("translation.copy", "Copy"), identifier: "translation.copy") {
            [weak self] in
            self?.commit(.copy)
        }
        let draft = form.button(Strings.text("translation.draft", "New Draft"), identifier: "translation.draft") {
            [weak self] in
            self?.commit(.draft)
        }
        let replace = form.button(
            Strings.text("excerpts.replace", "Replace Selection"), identifier: "translation.replace"
        ) {
            [weak self] in self?.commit(.replace)
        }
        for control in [copy, draft, replace, run] { control.isEnabled = false }
        form.cycleTab(through: [source, input, destination, run, output, copy, draft, replace, cancel])
        form.window.initialFirstResponder = cancel
        form.onClose = { [weak self, weak parent, weak editor, weak owner] in
            self?.task?.cancel()
            if let parent, let owner, let editor, owner.isActiveTab, owner.isPresented, owner.activeEditor === editor,
                owner.viewMode != .preview, EditorLifetime.isOpen(editor), editor.window === parent,
                parent.attachedSheet == nil
            {
                parent.makeFirstResponder(editor.rotorTextView)
            }
        }
        form.show(parent: parent)
        task = Task { [weak self, provider] in
            let choices = await provider.languages()
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            guard self.current else { return self.stale() }
            self.populate(choices)
        }
    }

    private func populate(_ choices: [Locale.Language]) {
        func title(_ language: Locale.Language) -> String {
            let code = language.minimalIdentifier
            return Locale.current.localizedString(forIdentifier: code) ?? code
        }
        languages = choices.sorted { title($0).localizedStandardCompare(title($1)) == .orderedAscending }
        guard languages.count >= 2 else {
            status.stringValue = TranslationProblem.unavailable.localizedDescription
            return
        }
        for picker in [source, destination] {
            for language in languages {
                let item = NSMenuItem(title: title(language), action: nil, keyEquivalent: "")
                item.representedObject = language.minimalIdentifier
                picker.menu?.addItem(item)
            }
            picker.isEnabled = true
        }
        let preferred = Locale.current.language.languageCode
        let first = languages.firstIndex { $0.languageCode == preferred } ?? 0
        source.selectItem(at: first)
        destination.selectItem(at: languages.firstIndex { $0.languageCode != languages[first].languageCode } ?? 1)
        changePair()
        form.window.makeFirstResponder(source)
    }

    private func publish(_ value: String?) {
        result = value.map { ($0, source.indexOfSelectedItem, destination.indexOfSelectedItem) }
        (translated.documentView as? NSTextView)?.string = value ?? ""
        form.setActionEnabled("translation.copy", value != nil)
        form.setActionEnabled("translation.draft", value != nil)
        form.setActionEnabled("translation.replace", value != nil && insertion?.isCurrent == true)
    }

    @objc func changePair() {
        guard task == nil else { return }
        publish(nil)
        original.documentView?.setAccessibilityLabel(
            String(format: Strings.text("translation.inputLabel", "Original selection in %@"), source.title))
        translated.documentView?.setAccessibilityLabel(
            String(format: Strings.text("translation.outputLabel", "Translation in %@"), destination.title))
        let different = source.indexOfSelectedItem != destination.indexOfSelectedItem
        form.setActionEnabled("translation.run", different)
        status.stringValue =
            different
            ? Strings.text("translation.ready", "Check both languages, then choose Translate.")
            : Strings.text("translation.same", "Choose two different languages.")
    }

    private func stale() {
        publish(nil)
        source.isEnabled = false
        destination.isEnabled = false
        form.setActionEnabled("translation.run", false)
        status.stringValue = Strings.text(
            "translation.changed", "The selection or document changed. Cancel and select the passage again.")
    }

    func start() {
        let from = source.indexOfSelectedItem, to = destination.indexOfSelectedItem
        guard task == nil, languages.indices.contains(from), languages.indices.contains(to), from != to else { return }
        guard current else { return stale() }
        publish(nil)
        source.isEnabled = false
        destination.isEnabled = false
        form.setActionEnabled("translation.run", false)
        form.window.makeFirstResponder(cancelButton)
        status.stringValue = Strings.text("translation.check", "Checking installed languages…")
        task = Task { [weak self, provider, passage, languages] in
            do {
                let value = try await provider.run(languages[from], languages[to], passage) {
                    [weak self] index, count in
                    guard !Task.isCancelled, let self else { return }
                    self.status.stringValue = String(
                        format: Strings.text("translation.progress", "Translating line %ld of %ld…"), index, count)
                }
                guard !Task.isCancelled, let self else { return }
                self.finish(.success(value), from: from, to: to)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.finish(.failure(error), from: from, to: to)
            }
        }
    }

    private func finish(_ outcome: Result<String, Error>, from: Int, to: Int) {
        task = nil
        guard current, source.indexOfSelectedItem == from, destination.indexOfSelectedItem == to else { return stale() }
        source.isEnabled = true
        destination.isEnabled = true
        form.setActionEnabled("translation.run", true)
        switch outcome {
        case .success(let text):
            publish(text)
            status.stringValue =
                insertion?.isCurrent == true
                ? Strings.text(
                    "translation.review",
                    "Review the translation. Replace Selection changes the document in one Undo step.")
                : Strings.text(
                    "translation.readOnly", "The document can’t be edited. Copy the translation or create a draft.")
            form.window.makeFirstResponder(translated.documentView)
        case .failure(let error):
            status.stringValue = ((error as? TranslationProblem) ?? .failed).localizedDescription
            form.window.makeFirstResponder(source)
        }
    }

    enum Action { case copy, draft, replace }
    func commit(_ action: Action) {
        guard let reviewed = result else { return }
        guard current, reviewed.from == source.indexOfSelectedItem, reviewed.to == destination.indexOfSelectedItem
        else { return stale() }
        let result = reviewed.text
        switch action {
        case .copy:
            guard let board = clipboard() else {
                status.stringValue = Strings.text(
                    "translation.noClipboard", "The clipboard is unavailable. Try New Draft.")
                return
            }
            board.clearContents()
            status.stringValue =
                board.setString(result, forType: .string)
                ? Strings.text("translation.copied", "Copied the translation.")
                : Strings.text("translation.copyFailed", "Couldn’t copy the translation. Try New Draft.")
        case .draft:
            form.close()
            DocumentFactory.makeUntitled(populate: { doc in
                doc.editor.text = result
                doc.editor.setLineEndingMode(LineEnding.detect(in: result).nativeMode)
            })
        case .replace:
            guard let insertion, insertion.isCurrent else { return stale() }
            do {
                try insertion.apply(result, undo: Strings.text("translation.undo", "Translate Selection"))
                form.close()
            } catch {
                status.stringValue = Strings.text(
                    "translation.encoding",
                    "The translation can’t replace this selection. Check the document’s encoding or use New Draft.")
            }
        }
    }
}
