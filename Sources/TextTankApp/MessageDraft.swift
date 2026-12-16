// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canDraftMessage: Bool {
        canReviewSelection && screenshotSourceAvailable && hostWindow?.attachedSheet == nil && !preparingShare
    }

    @objc func draftMessage(_ sender: Any?) {
        guard matchesSourceContext(sender), canDraftMessage else { return }
        guard let review = MessageDraftReview(self) else {
            showTransientStatus(
                Strings.text("messageDraft.invalid", "Select a section of plain text to draft an email."))
            return
        }
        review.show()
    }
}

@MainActor protocol MessageDraftComposer: AnyObject {
    var subject: String? { get set }
    var recipients: [String]? { get set }
    func canPerform(withItems items: [Any]?) -> Bool
    func perform(withItems items: [Any])
}

extension NSSharingService: MessageDraftComposer {}

/// The service delegate is weak. Keep a single delegate without retaining a tab, passage or account.
@MainActor private final class MessageDraftDelegate: NSObject, NSSharingServiceDelegate {
    static let shared = MessageDraftDelegate()
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        let failure = error as NSError
        guard failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError else { return }
        let message = Strings.text(
            "messageDraft.failed", "The mail service reported a problem. Check your drafts before trying again.")
        WorkspaceWindowController.current.showTabMessage(message)
    }
}

/// DS-42, DS-45, DS-52, DS-70–74, DS-90, DS-97, DS-106–107. The body never becomes a
/// second editor. Recheck the source before giving the system composer any text.
@MainActor final class MessageDraftReview: NSObject, NSTextViewDelegate {
    private weak var owner: EditorWindowController?
    private let selection: DetectionSelection
    private let edits = UndoManager()
    private var submitting = false
    let form = FormPanel(
        title: Strings.text("messageDraft.title", "Draft Email from Selection"), identifier: "messageDraft",
        size: .init(width: 560, height: 450))
    let subject = NSTextView()
    let body = NSTextView()
    var composer: @MainActor () -> MessageDraftComposer? = {
        let service = NSSharingService(named: .composeEmail)
        service?.delegate = MessageDraftDelegate.shared
        return service
    }

    init?(_ owner: EditorWindowController) {
        guard owner.canDraftMessage, let selection = DetectionSelection(owner),
            !selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        self.owner = owner
        self.selection = selection
        super.init()
        let first = owner.activeEditor.physicalLineRange(at: selection.range.lowerBound)
        if first.location == selection.range.lowerBound, NSMaxRange(first) <= selection.range.upperBound {
            subject.string = Self.suggestion(selection.text)
        }
        body.string = selection.text
    }

    // Parse just the supplied heading and possible Setext underline. Never reach outside
    // the selected section for the rest of a title or a nearby document heading.
    static func suggestion(_ text: String) -> String {
        let source = text.utf8.prefix(1025)
        let line = source.prefix { $0 != 10 && $0 != 13 }
        guard !line.isEmpty, line.count <= 512 else { return "" }
        var bytes = Data(line)
        var tail = source.dropFirst(line.count)
        if tail.first == 13 { tail = tail.dropFirst() }
        if tail.first == 10 { tail = tail.dropFirst() }
        let next = tail.prefix { $0 != 10 && $0 != 13 }
        if !next.isEmpty, next.count <= 512, next.allSatisfy({ [61, 45, 32, 9].contains($0) }) {
            bytes.append(10)
            bytes.append(contentsOf: next)
        }
        bytes.append(10)
        let token = Progress(totalUnitCount: 1)
        let tree = TTStructureSnapshot.parse(
            grammar: "markdown", bytes: bytes, previous: nil,
            prefix: 0, suffix: 0, progress: token)
        guard let first = tree?.definitionNameRanges(in: bytes, progress: token)?.first?.rangeValue,
            NSMaxRange(first) <= line.count,
            let raw = String(data: bytes[first.location..<NSMaxRange(first)], encoding: .utf8)
        else { return "" }
        let title = MarkdownRenderer.headingTitle(raw).trimmingCharacters(in: .whitespaces)
        return validSubject(title) ? title : ""
    }

    static func validSubject(_ text: String) -> Bool {
        text.utf8.count <= 256
            && !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.isBidiControl
                    || CharacterSet.newlines.contains($0)
            }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { edits }
    func textDidChange(_ notification: Notification) { form.clearValidation() }

    // Permit correction and marked text, but never construct an unbounded secondary document.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        let size = (textView.string as NSString).length
        guard NSMaxRange(range) <= size, replacementString.utf8.count <= 4096,
            size - range.length + replacementString.utf16.count <= 4096
        else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "messageDraft.largePaste",
                        "The subject is too long. Paste a shorter line.")))
            return false
        }
        return true
    }

    private func row(_ field: NSTextView, label: String, id: String) -> NSScrollView {
        form.add(NSTextField(labelWithString: label))
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        field.identifier = .init(id)
        field.setAccessibilityLabel(label)
        field.isRichText = false
        field.importsGraphics = false
        field.isHorizontallyResizable = false
        field.isVerticallyResizable = true
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.textContainerInset = .init(width: 6, height: 6)
        field.inlinePredictionType = .no
        field.writingToolsBehavior = .none
        field.smartInsertDeleteEnabled = false
        field.isAutomaticDataDetectionEnabled = false
        field.isAutomaticLinkDetectionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        field.isGrammarCheckingEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticTextCompletionEnabled = false
        field.font = .preferredFont(forTextStyle: .body)
        scroll.documentView = field
        form.add(scroll)
        return scroll
    }

    func show() {
        guard let owner, let parent = owner.hostWindow, owner.canDraftMessage, selection.isCurrent() else { return }
        form.retainPresentationOwner(self)
        form.window.isRestorable = false
        form.window.contentMinSize = .init(width: 460, height: 398)
        form.note(
            Strings.text(
                "messageDraft.note",
                "Your mail app may sync drafts to your account. TextTank won’t send email. Add recipients and review the message in your mail app before sending."
            ))
        edits.levelsOfUndo = 20
        subject.delegate = self
        subject.allowsUndo = true
        let heading = row(
            subject, label: Strings.text("messageDraft.subject", "Subject (optional)"), id: "messageDraft.subject")
        heading.heightAnchor.constraint(equalToConstant: 56).isActive = true
        body.isEditable = false
        body.isSelectable = true
        let content = row(
            body, label: Strings.text("messageDraft.body", "Message from selection · Plain text"),
            id: "messageDraft.body")
        content.heightAnchor.constraint(greaterThanOrEqualToConstant: 74).isActive = true
        let cancel = form.button(Strings.text("form.cancel", "Cancel"), identifier: "messageDraft.cancel", cancel: true)
        { [weak self] in
            self?.form.close()
        }
        let open = form.button(Strings.text("messageDraft.open", "Open Email Draft"), identifier: "messageDraft.open") {
            [weak self] in
            self?.submit()
        }
        form.cycleTab(through: [subject, body, cancel, open])
        form.window.initialFirstResponder = subject
        form.onClose = { [weak owner, weak editor = owner.activeEditor, weak parent] in
            guard let owner, let editor, let parent, owner.isActiveTab, owner.isPresented,
                owner.activeEditor === editor,
                owner.viewMode != .preview, EditorLifetime.isOpen(editor), editor.window === parent,
                parent.attachedSheet == nil
            else { return }
            parent.makeFirstResponder(editor.rotorTextView)
        }
        form.show(parent: parent)
    }

    private func current(_ title: String) -> Bool {
        guard form.acceptsActions, let owner, let parent = owner.hostWindow,
            form.window.sheetParent === parent, parent.attachedSheet === form.window,
            form.window.attachedSheet == nil, NSApp.modalWindow == nil,
            owner.screenshotSourceAvailable, selection.isCurrent(),
            !subject.hasMarkedText(), subject.string.utf8.elementsEqual(title.utf8),
            body.string.utf8.elementsEqual(selection.text.utf8)
        else { return false }
        return true
    }

    func submit() {
        guard !submitting, form.acceptsActions, !subject.hasMarkedText() else { return }
        let title = subject.string
        guard Self.validSubject(title) else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "messageDraft.badSubject",
                        "Use one line of up to 256 UTF-8 bytes. Remove tabs, control characters and direction overrides."
                    )), field: subject)
            return
        }
        guard current(title) else {
            form.showValidation(FormFailure.documentChanged)
            return
        }
        submitting = true
        defer { submitting = false }
        let items: [Any] = [selection.text]
        let service = composer()
        guard current(title) else {
            if form.acceptsActions { form.showValidation(FormFailure.documentChanged) }
            return
        }
        guard let mail = service, mail.canPerform(withItems: items) else {
            if form.acceptsActions {
                form.showValidation(
                    WorkspaceError.invalid(
                        Strings.text(
                            "messageDraft.unavailable",
                            "Email composition is unavailable. Check your mail app and try again.")))
            }
            return
        }
        guard current(title) else {
            form.showValidation(FormFailure.documentChanged)
            return
        }
        mail.recipients = []
        mail.subject = title
        guard mail.recipients?.isEmpty != false,
            (mail.subject ?? "").utf8.elementsEqual(title.utf8)
        else {
            form.showValidation(
                WorkspaceError.invalid(
                    Strings.text(
                        "messageDraft.configuration",
                        "The mail service changed the draft settings. Check your mail app and try again.")))
            return
        }
        guard current(title) else {
            form.showValidation(FormFailure.documentChanged)
            return
        }
        mail.perform(withItems: items)
        form.close()
    }
}
