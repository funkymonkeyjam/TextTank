// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge

/// DS-42, DS-70, DS-90. Keep review text in this sheet only. Present the destination
/// picker from its parent after dismissal and after checking the captured source again.
@MainActor final class ShareReview: NSObject, NSWindowDelegate, NSTextViewDelegate {
    nonisolated static let maximumBytes = 256 * 1024
    let panel = ToolPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 400), styleMask: [.titled, .resizable])
    let textView = NSTextView()
    private let reviewUndo = UndoManager()
    private let proceed = NSButton(title: "Choose Destination…", target: nil, action: nil)
    private let redact = NSButton(title: "Apply Suggested Redactions", target: nil, action: nil)
    private let caption: NSTextField
    private var result: String?
    private let suggestion: String?

    init(title: String, explanation: String, text: String, suggested: String? = nil, editable: Bool = false) {
        caption = NSTextField(wrappingLabelWithString: explanation)
        suggestion = suggested
        super.init()
        panel.title = title
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 420, height: 280)
        panel.isRestorable = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = editable
        textView.isSelectable = true
        reviewUndo.levelsOfUndo = 10
        textView.allowsUndo = editable
        textView.smartInsertDeleteEnabled = false
        textView.inlinePredictionType = .no
        textView.usesFindPanel = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        if #available(macOS 15.0, *) { textView.writingToolsBehavior = .none }
        textView.isAutomaticTextCompletionEnabled = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.string = text
        textView.setAccessibilityLabel(editable ? "Edit the text to share" : "Text to share")
        textView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelReview))
        cancel.keyEquivalent = "\u{1b}"
        proceed.target = self
        proceed.action = #selector(continueReview)
        if !editable { proceed.keyEquivalent = "\r" }
        proceed.isEnabled = !text.isEmpty
        let buttons = NSStackView(views: [NSView(), cancel, proceed])
        var rows: [NSView] = [caption]
        if editable && suggested != nil {
            redact.target = self
            redact.action = #selector(applySuggested)
            rows.append(redact)
        }
        rows += [scroll, buttons]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        guard let root = panel.contentView else { return }
        root.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            caption.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        var controls: [NSView] = [textView]
        if editable && suggested != nil { controls.append(redact) }
        FormPanel.cycleTab(in: panel, through: controls + [cancel, proceed])
        panel.initialFirstResponder = textView
    }

    func present(in parent: NSWindow, completion: @escaping (String?) -> Void) {
        guard parent.attachedSheet == nil else {
            completion(nil)
            return
        }
        parent.beginSheet(panel) { [self] response in
            panel.orderOut(nil)
            let accepted = response == .OK ? result : nil
            result = nil
            completion(accepted)
        }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?)
        -> Bool
    {
        guard let replacementString else { return true }
        guard replacementString.utf8.count <= Self.maximumBytes else { return false }
        let old = textView.string as NSString
        guard NSMaxRange(affectedCharRange) <= old.length else { return false }
        return textView.string.utf8.count - old.substring(with: affectedCharRange).utf8.count
            + replacementString.utf8.count <= Self.maximumBytes
    }

    func undoManager(for view: NSTextView) -> UndoManager? { reviewUndo }

    func textDidChange(_ notification: Notification) {
        proceed.isEnabled = !textView.string.isEmpty && textView.string.utf8.count <= Self.maximumBytes
        // Suggestions were produced for the original excerpt. Never overwrite later edits.
        redact.isEnabled = false
    }

    @objc private func applySuggested() {
        guard redact.isEnabled, let suggestion else { return }
        textView.breakUndoCoalescing()
        textView.insertText(
            suggestion, replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
        textView.breakUndoCoalescing()
        redact.isEnabled = false
        panel.makeFirstResponder(textView)
    }

    @objc private func continueReview() {
        guard let parent = panel.sheetParent, proceed.isEnabled, !textView.string.isEmpty,
            textView.string.utf8.count <= Self.maximumBytes
        else { return }
        result = textView.string
        parent.endSheet(panel, returnCode: .OK)
    }

    @objc func cancelReview() {
        panel.sheetParent?.endSheet(panel, returnCode: .cancel)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelReview()
        return false
    }
}

/// The selected text is the only input. Replacements are suggestions and do not touch the document.
enum SharingRedactions {
    private static let prefix = try! NSRegularExpression(
        pattern:
            #"(?i)\b(?:password|passwd|api[_-]?key|access[_-]?token|secret[_-]?key|token)["']?[ \t]*[:=][ \t]*|\bbearer[ \t]+|["']?(?:/Users/|/home/|~/)"#
    )

    static func suggestedCopy(of text: String) -> String? {
        guard text.utf8.count <= ShareReview.maximumBytes else { return nil }
        let units = Array(text.utf16)
        var output: [UInt16] = [], covered = 0
        let mask = Array("[…]".utf16)
        let range = NSRange(location: 0, length: units.count)
        prefix.enumerateMatches(in: text, range: range) { match, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            guard let span = match?.range, span.location >= covered else { return }
            var end = NSMaxRange(span)
            // A quoted path starts with its quote. An assignment or Bearer prefix ends before its value.
            let isQuote: (UInt16) -> Bool = { $0 == 34 || $0 == 39 }
            var quote: UInt16?
            if isQuote(units[span.location]) {
                quote = units[span.location]
            } else if end < units.count, isQuote(units[end]) {
                quote = units[end]
                end += 1
            }
            while end < units.count {
                let unit = units[end]
                if unit == 13 || unit == 10 { break }
                if let quote, unit == quote {
                    end += 1
                    break
                }
                if unit == 92, end + 1 < units.count, ![10, 13].contains(units[end + 1]) {
                    end += 2
                    continue
                }
                if quote == nil, let scalar = UnicodeScalar(unit),
                    CharacterSet.whitespacesAndNewlines.contains(scalar) || ",;\"'<>".unicodeScalars.contains(scalar)
                {
                    break
                }
                end += 1
            }
            guard end > NSMaxRange(span) else { return }
            output.append(contentsOf: units[covered..<span.location])
            output.append(contentsOf: mask)
            covered = end
        }
        guard covered > 0, !Task.isCancelled else { return nil }
        output.append(contentsOf: units[covered...])
        return String(decoding: output, as: UTF16.self)
    }
}

extension EditorWindowController {
    var canReviewSelectionForSharing: Bool {
        canShareSelection && !preparingShare && hostWindow?.attachedSheet == nil
            && activeEditor.selectionEnd - activeEditor.selectionStart <= ShareReview.maximumBytes
    }

    @objc func reviewSelectionForSharing(_ sender: Any?) {
        guard matchesSourceContext(sender) else { return }
        beginSelectionShareReview { [weak self] text, editor in
            guard let self else { return }
            ShareSession(item: text, tab: self).present(in: editor)
        }
    }

    func beginSelectionShareReview(present: @escaping (String, TTEditor) -> Void) {
        guard canReviewSelectionForSharing, let text = selectionForSharing(),
            let doc = document as? TextDocument, let window = hostWindow
        else { return }
        let editor = activeEditor, revision = editor.revision, epoch = doc.loadEpoch
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        func current() -> Bool {
            doc.isOpen && !doc.isHeldForQuit && document === doc && isActiveTab && isPresented
                && hostWindow === window && !host.isMutatingGroups && activeEditor === editor
                && editor.revision == revision && doc.loadEpoch == epoch
                && editor.selectionAnchor == anchor && editor.selectionCaret == caret && editor.selectionCount == 1
                && !editor.selectionIsRectangular && viewMode != .preview
                && editor.selectedText.utf8.elementsEqual(text.utf8)
        }
        preparingShare = true
        let work = Task.detached(priority: .userInitiated) { SharingRedactions.suggestedCopy(of: text) }
        let status = StatusOperationCenter.shared.begin(
            "Checking the selection", in: editor, cancelLabel: "Cancel review"
        ) {
            work.cancel()
        }
        Task { @MainActor in
            let suggestion = await work.value
            StatusOperationCenter.shared.end(status)
            preparingShare = false
            guard !work.isCancelled else { return }
            guard current(), canReviewSelectionForSharing else {
                showTransientStatus("The selection changed. Open the sharing review again.")
                return
            }
            let explanation =
                (suggestion == nil ? "No redactions suggested. " : "Possible private text found. ")
                + "Detection can miss sensitive text. Edit the copy before choosing a destination."
            let review = ShareReview(
                title: "Review Selection Before Sharing", explanation: explanation,
                text: text, suggested: suggestion, editable: true)
            review.present(in: window) { result in
                guard let result else { return }
                guard current(), self.sourceOwnsCommandFocus else {
                    self.showTransientStatus("The selection changed. Open the sharing review again.")
                    return
                }
                present(result, editor)
            }
        }
    }
}
