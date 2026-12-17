// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

extension EditorWindowController {
    var screenshotSourceAvailable: Bool {
        !isRetired && !statusClosed && EditorLifetime.isOpen(activeEditor)
            && !activeEditor.isHiddenOrHasHiddenAncestor && activeEditor.window === hostWindow
            && host.acceptsDocumentCreation && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !host.tabCommands.isTerminating && !TextDocument.quitIsCertain
            && EditorServices.current?.reviewingTermination() != true
            && EditorServices.current?.macros?.recordingStatus != .recording
            && (activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
    }

    var canExtractScreenshotText: Bool {
        canStartReviewedPaste(markdown: false) && screenshotSourceAvailable
            && hostWindow?.attachedSheet == nil && hostWindow?.firstResponder === activeEditor.rotorTextView
    }

    @objc func extractScreenshotText(_ sender: Any?) {
        guard matchesSourceContext(sender), canExtractScreenshotText, let parent = hostWindow,
            let target = PasteInsertion(self, markdown: false)
        else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        panel.resolvesAliases = false
        panel.prompt = Strings.text("screenshot.choose", "Recognize Text")
        panel.message = Strings.text("screenshot.pick", "Choose a local PNG or JPEG to review its text on this Mac.")
        panel.beginSheetModal(for: parent) { [weak self, weak parent] response in
            guard response == .OK, let url = panel.url, let self, let parent, self.hostWindow === parent else { return }
            guard target.isCurrent, self.screenshotSourceAvailable, parent.attachedSheet == nil,
                NSApp.modalWindow == nil
            else {
                self.showTransientStatus(FormFailure.documentChanged.localizedDescription)
                return
            }
            ScreenshotReview(self, target: target).show(in: parent) {
                try await ScreenshotRecognition.read(url)
            }
        }
    }
}

/// Give the image its own place in the key loop. A scroll view can redirect focus.
@MainActor private final class ScreenshotPicture: NSImageView {
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        noteFocusRingMaskChanged()
        return true
    }
    override var focusRingMaskBounds: NSRect { visibleRect }
    override func drawFocusRingMask() { visibleRect.fill() }

    override func keyDown(with event: NSEvent) {
        guard let viewport = enclosingScrollView as? ScreenshotViewport, viewport.pan(event.keyCode) else {
            super.keyDown(with: event)
            return
        }
    }
}

/// Fit the whole image. For a wide single line, keep enough height to inspect the
/// glyphs and let the reader pan with a trackpad, scroll bar or arrow keys.
@MainActor private final class ScreenshotViewport: NSScrollView {
    let picture = ScreenshotPicture()
    var isOverview = false

    override func layout() {
        super.layout()
        let area = contentSize
        guard area.width > 0, area.height > 0 else { return }
        var width = area.width
        if !isOverview, let image = picture.image, image.size.height > 0 {
            width = max(width, ceil(min(area.height, 36) * image.size.width / image.size.height))
        }
        let size = NSSize(width: width, height: area.height)
        if picture.frame.size != size { picture.setFrameSize(size) }
    }

    func show(_ pixels: CGImage, overview: Bool) {
        isOverview = overview
        picture.image = NSImage(cgImage: pixels, size: .zero)
        needsLayout = true
        layoutSubtreeIfNeeded()
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }

    func pan(_ key: UInt16) -> Bool {
        let x = contentView.bounds.minX
        let end = max(0, picture.frame.width - contentSize.width)
        let step = max(1, contentSize.width * 0.75)
        let destination: CGFloat
        switch key {
        case 123: destination = max(0, x - step)
        case 124: destination = min(end, x + step)
        case 115: destination = 0
        case 119: destination = end
        default: return false
        }
        contentView.scroll(to: NSPoint(x: destination, y: 0))
        reflectScrolledClipView(contentView)
        picture.noteFocusRingMaskChanged()
        return true
    }
}

/// One sheet owns one task. Corrections have their own Undo stack and never change the original crops.
@MainActor final class ScreenshotReview: NSObject, NSTextViewDelegate {
    private weak var owner: EditorWindowController?
    @MainActor private enum Destination {
        case insertion(PasteInsertion)
        case draft(ScanSource)

        var isCurrent: Bool {
            switch self {
            case .insertion(let target): target.isCurrent
            case .draft(let source): source.current
            }
        }
        var newline: String {
            switch self {
            case .insertion(let target): target.newline
            case .draft: "\n"
            }
        }
    }
    private let target: Destination
    private let replacing: Bool
    private var job: Task<Void, Never>?
    private var result: ScreenshotReading?
    private var index = 0
    private let reviewUndo = UndoManager()
    private let form: FormPanel
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private let original = NSTextField(labelWithString: "")
    private let viewport = ScreenshotViewport()
    private var crop: NSImageView { viewport.picture }
    private let scroll = NSTextView.scrollableTextView()
    private var text: NSTextView { scroll.documentView as! NSTextView }
    private let spinner = NSProgressIndicator()
    private weak var cancel: NSButton?
    private weak var insert: NSButton?
    private lazy var previous = NSButton(
        title: Strings.text("screenshot.previous", "Previous"), target: self, action: #selector(previousLine))
    private lazy var next = NSButton(
        title: Strings.text("screenshot.next", "Next"), target: self, action: #selector(nextLine))
    private lazy var whole = NSButton(
        checkboxWithTitle: Strings.text("screenshot.whole", "Full Image"), target: self, action: #selector(updateCrop))

    init(_ owner: EditorWindowController, target: PasteInsertion) {
        self.owner = owner
        self.target = .insertion(target)
        form = FormPanel(
            title: Strings.text("screenshot.title", "Extract Screenshot Text"), identifier: "screenshot.review",
            size: NSSize(width: 670, height: 530))
        replacing = owner.activeEditor.selectionStart != owner.activeEditor.selectionEnd
        super.init()
    }

    init(_ owner: EditorWindowController, scan: ScanSource) {
        self.owner = owner
        target = .draft(scan)
        replacing = false
        form = FormPanel(
            title: Strings.text("scan.review", "Review Scanned Text"), identifier: "scan.review",
            size: NSSize(width: 670, height: 530))
        super.init()
    }

    func show(in parent: NSWindow, recognize: @escaping @Sendable () async throws -> ScreenshotReading) {
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = NSSize(width: 520, height: 430)
        let working = Strings.text(
            "screenshot.working", "Recognizing text on this Mac. The first image may take a moment…")
        caption.stringValue = working
        caption.identifier = .init("screenshot.caption")
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel(working)
        spinner.startAnimation(nil)
        form.add(NSStackView(views: [spinner, caption, NSView()]))
        previous.identifier = .init("screenshot.previous")
        next.identifier = .init("screenshot.next")
        whole.identifier = .init("screenshot.whole")
        previous.setAccessibilityLabel(Strings.text("screenshot.prevLine", "Previous image line"))
        next.setAccessibilityLabel(Strings.text("screenshot.nextLine", "Next image line"))
        previous.isEnabled = false
        next.isEnabled = false
        whole.isEnabled = false
        location.identifier = .init("screenshot.location")
        location.font = .preferredFont(forTextStyle: .headline)
        form.add(NSStackView(views: [location, NSView(), whole, previous, next]))
        crop.identifier = .init("screenshot.crop")
        crop.setAccessibilityLabel(Strings.text("screenshot.crop", "Source crop"))
        crop.imageScaling = .scaleProportionallyUpOrDown
        crop.isEditable = false
        viewport.identifier = .init("screenshot.viewport")
        viewport.documentView = crop
        viewport.hasHorizontalScroller = true
        viewport.autohidesScrollers = true
        viewport.borderType = .bezelBorder
        crop.focusRingType = .exterior
        viewport.setAccessibilityLabel(Strings.text("screenshot.viewport", "Image review"))
        let hint = Strings.text("screenshot.pan", "Use the Left and Right Arrow keys to scroll a wide line.")
        crop.setAccessibilityHelp(hint)
        viewport.toolTip = hint
        form.add(viewport)
        viewport.heightAnchor.constraint(greaterThanOrEqualToConstant: 78).isActive = true
        original.isSelectable = true
        original.identifier = .init("screenshot.original")
        original.lineBreakMode = .byTruncatingTail
        original.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(original)
        let label = NSTextField(labelWithString: Strings.text("screenshot.text", "Recognized text"))
        label.font = .preferredFont(forTextStyle: .headline)
        form.add(label)
        text.identifier = .init("screenshot.text")
        text.setAccessibilityLabel(label.stringValue)
        text.isRichText = false
        text.isEditable = false
        text.importsGraphics = false
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.smartInsertDeleteEnabled = false
        text.inlinePredictionType = .no
        text.writingToolsBehavior = .none
        text.usesFindPanel = false
        text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]
        reviewUndo.levelsOfUndo = 10
        text.delegate = self
        scroll.borderType = .bezelBorder
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
        let balance = viewport.heightAnchor.constraint(equalTo: scroll.heightAnchor, multiplier: 0.8)
        balance.priority = .defaultHigh
        balance.isActive = true
        let cancel = form.button(Strings.text("screenshot.stop", "Stop"), identifier: "screenshot.cancel", cancel: true)
        {
            [weak self] in self?.form.close()
        }
        let title: String
        switch target {
        case .draft: title = Strings.text("translation.draft", "New Draft")
        case .insertion:
            title =
                replacing
                ? Strings.text("excerpts.replace", "Replace Selection") : Strings.text("excerpts.insert", "Insert")
        }
        let insert = form.button(title, identifier: "screenshot.insert") { [weak self] in self?.commit() }
        insert.isEnabled = false
        self.cancel = cancel
        self.insert = insert
        form.window.initialFirstResponder = cancel
        form.cycleTab(through: [cancel])
        form.onClose = { [weak self, weak parent, weak editor = owner?.activeEditor] in
            self?.job?.cancel()
            if let self, case .draft = self.target {
                NotificationCenter.default.removeObserver(self, name: nil, object: self.reviewUndo)
            }
            guard let owner = self?.owner, let parent, let editor, owner.isPresented, owner.isActiveTab,
                owner.activeEditor === editor, editor.window === parent, owner.viewMode != .preview,
                EditorLifetime.isOpen(editor), parent.attachedSheet == nil
            else { return }
            parent.makeFirstResponder(editor.rotorTextView)
        }
        form.show(parent: parent)
        job = Task { [weak self] in
            do {
                let reading = try await recognize()
                guard !Task.isCancelled else { return }
                self?.finish(.success(reading))
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(.failure(error))
            }
        }
    }

    private func finish(_ outcome: Result<ScreenshotReading, Error>) {
        guard form.acceptsActions, form.window.sheetParent != nil else { return }
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        let title = Strings.text("form.cancel", "Cancel")
        cancel?.title = title
        let name = Strings.formAction(title, scope: form.window.title)
        cancel?.setAccessibilityLabel(name)
        cancel?.cell?.setAccessibilityLabel(name)
        do {
            let reading = try outcome.get()
            guard target.isCurrent, owner?.screenshotSourceAvailable == true else { throw FormFailure.documentChanged }
            guard !reading.lines.isEmpty else { throw ScreenshotRecognition.Failure.noText }
            result = reading
            caption.stringValue =
                reading.usedFastRecognition
                ? Strings.text(
                    "screenshot.fast",
                    "Quick recognition has limited language support. Check for missing spaces and misread text.")
                : Strings.text(
                    "screenshot.review",
                    "Check the text before inserting it. Names, numbers and commands can be misread.")
            if case .draft = target, !reading.usedFastRecognition {
                caption.stringValue = Strings.text(
                    "scan.check", "Check the text before creating a draft. Handwriting and numbers can be misread.")
            }
            text.string = reading.lines.map(\.text).joined(separator: "\n")
            text.isEditable = true
            text.allowsUndo = true
            if case .draft = target {
                for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(scanHistoryChanged(_:)), name: name, object: self.reviewUndo)
                }
            }
            whole.isEnabled = true
            if let cancel, let insert {
                form.cycleTab(through: [whole, previous, next, crop, original, text, cancel, insert])
            }
            index = reading.usedFastRecognition ? 0 : (reading.lines.firstIndex { $0.confidence < 0.8 } ?? 0)
            updateCrop()
            updateInsert()
            form.window.makeFirstResponder(text)
        } catch {
            caption.stringValue = error.localizedDescription
            Announce.say(caption.stringValue, from: form.window)
        }
    }

    @objc private func previousLine() {
        guard index > 0 else { return }
        index -= 1
        updateCrop()
    }
    @objc private func nextLine() {
        guard let result, index + 1 < result.lines.count else { return }
        index += 1
        updateCrop()
    }

    @objc private func updateCrop() {
        guard let result else { return }
        let line = result.lines[index]
        let image = result.image
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        // Vision uses a bottom-left origin. CGImage crops use top-left pixel coordinates.
        let box = CGRect(
            x: line.bounds.minX * full.width, y: (1 - line.bounds.maxY) * full.height,
            width: line.bounds.width * full.width, height: line.bounds.height * full.height)
        let rect = box.insetBy(dx: -8, dy: -6).integral.intersection(full)
        let showAll = whole.state == .on
        let pixels = showAll ? image : (image.cropping(to: rect) ?? image)
        viewport.show(pixels, overview: showAll)
        let format =
            result.usedFastRecognition || line.confidence < 0.8
            ? Strings.text("screenshot.uncertain", "Check line %ld of %ld")
            : Strings.text("screenshot.line", "Image line %ld of %ld")
        location.stringValue = showAll ? whole.title : String(format: format, index + 1, result.lines.count)
        // Line numbers always refer to the unedited reading. Once a correction changes
        // the text, keep showing the original alongside its crop without moving the caret.
        original.isHidden = showAll
        original.stringValue =
            showAll
            ? ""
            : String(
                format: Strings.text("screenshot.original", "Original reading  %@"), "\u{2068}" + line.text + "\u{2069}"
            )
        if !showAll, !text.hasMarkedText(),
            text.string.utf8.elementsEqual(result.lines.map(\.text).joined(separator: "\n").utf8)
        {
            let offset = result.lines.prefix(index).reduce(0) { $0 + $1.text.utf16.count + 1 }
            text.scrollRangeToVisible(NSRange(location: offset, length: 0))
        }
        previous.isEnabled = !showAll && index > 0
        next.isEnabled = !showAll && index + 1 < result.lines.count
        crop.setAccessibilityLabel(showAll ? whole.title : Strings.text("screenshot.crop", "Source crop"))
        Announce.say(
            result.usedFastRecognition ? caption.stringValue + " " + location.stringValue : location.stringValue,
            from: form.window)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { reviewUndo }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        let old = textView.string as NSString
        guard range.location <= old.length, range.length <= old.length - range.location,
            replacementString.utf8.count <= ScreenshotRecognition.maximumTextBytes,
            textView.string.utf8.count - old.substring(with: range).utf8.count + replacementString.utf8.count
                <= ScreenshotRecognition.maximumTextBytes
        else {
            if target.isCurrent, owner?.screenshotSourceAvailable == true {
                form.showValidation(CorrectionError.tooLong)
            } else {
                updateInsert()
            }
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) { updateInsert() }

    // A local Undo or Redo can restore the field without refreshing New Draft through textDidChange.
    @objc private func scanHistoryChanged(_ notification: Notification) {
        guard form.acceptsActions, form.window.sheetParent != nil else { return }
        updateInsert()
    }

    private enum CorrectionError: LocalizedError {
        case tooLong, invalid, stale, invalidDraft, staleScan
        var errorDescription: String? {
            switch self {
            case .invalidDraft:
                Strings.text(
                    "scan.invalidDraft", "Finish entering the text and remove null characters before creating a draft.")
            case .staleScan:
                ScanPage.Failure.stale.localizedDescription
            case .tooLong:
                Strings.text(
                    "screenshot.limit",
                    "Keep corrections within 256 lines and 64 KiB including the document’s line endings.")
            case .invalid:
                Strings.text(
                    "screenshot.invalid", "Finish entering the text and remove any null characters before inserting.")
            case .stale:
                Strings.text(
                    "screenshot.stale",
                    "Source is no longer available for this edit. Cancel and choose the image again.")
            }
        }
    }

    private var output: String {
        text.string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: target.newline)
    }

    private func updateInsert() {
        guard result != nil else { return }
        guard target.isCurrent, owner?.screenshotSourceAvailable == true else {
            insert?.isEnabled = false
            let issue: CorrectionError
            if case .draft = target { issue = .staleScan } else { issue = .stale }
            if form.validation.stringValue != issue.localizedDescription {
                form.showValidation(issue)
            }
            return
        }
        form.clearValidation()
        switch target {
        case .insertion: insert?.isEnabled = !text.string.isEmpty
        case .draft: insert?.isEnabled = !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func commit() {
        guard form.acceptsActions, result != nil, let owner, let parent = owner.hostWindow,
            form.window.sheetParent === parent, form.window.attachedSheet == nil
        else { return }
        guard target.isCurrent, owner.screenshotSourceAvailable else {
            updateInsert()
            return
        }
        guard !text.hasMarkedText(), !text.string.isEmpty, !text.string.utf8.contains(0) else {
            if case .draft = target {
                form.showValidation(CorrectionError.invalidDraft)
            } else {
                form.showValidation(CorrectionError.invalid)
            }
            return
        }
        let value = output
        guard value.utf8.count <= ScreenshotRecognition.maximumTextBytes,
            value.lazy.filter({ $0.isNewline }).prefix(ScreenshotRecognition.maximumLines).count
                < ScreenshotRecognition.maximumLines
        else {
            form.showValidation(CorrectionError.tooLong)
            return
        }
        switch target {
        case .insertion(let insertion):
            do {
                try insertion.apply(value, undo: Strings.text("screenshot.undo", "Insert Screenshot Text"))
                form.close()
            } catch { form.showValidation(error) }
        case .draft(let source):
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                updateInsert()
                return
            }
            form.close()
            guard source.current, parent.attachedSheet == nil, NSApp.modalWindow == nil else {
                owner.showTransientStatus(FormFailure.documentChanged.localizedDescription)
                return
            }
            DocumentFactory.makeUntitled(populate: { doc in
                doc.editor.text = value
                doc.editor.setLineEndingMode(LineEnding.lf.nativeMode)
            })
        }
    }
}
