// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

extension Notification.Name {
    static let finderTagsDidChange = Notification.Name("TextTank.FinderTagsDidChange")
}

@MainActor extension TextDocument {
    func showFinderTags() {
        guard !checkingFileLocation, let pane = presentation, let target = DocumentLocationTarget(pane),
            target.document === self, let expected = diskReadIdentity, let parent = pane.hostWindow
        else { return }
        FinderTagSheet(target: target, expected: expected).show(in: parent)
    }
}

/// DS-41–45, DS-50–53, DS-67, DS-70–73, DS-97, DS-100, DS-107.
/// Only the saved file's tags are in scope. The sheet has its own text and Undo manager.
@MainActor private final class FinderTagSheet: NSObject, NSTextViewDelegate {
    private let form = FormPanel(
        title: Strings.text("finderTags.sheet.title", "Finder Tags"), identifier: "finderTags.sheet",
        size: NSSize(width: 550, height: 410))
    private let target: DocumentLocationTarget
    private let expected: FileSignature
    private let names = NSTextView()
    private let edits = UndoManager()
    private let status = AnnouncingLabel(labelWithString: "")
    private var snapshot: FinderTags.Snapshot?
    private var pending: FinderTags.Write?
    private lazy var cancel = form.button(
        Strings.text("finderTags.sheet.cancel", "Cancel"), identifier: "finderTags.cancel", cancel: true
    ) { [weak self] in
        guard let self, self.pending?.cancel() != false else { return }
        self.form.close()
    }
    private lazy var apply = form.button(
        Strings.text("finderTags.sheet.apply", "Apply"), identifier: "finderTags.apply"
    ) { [weak self] in self?.submit() }

    init(target: DocumentLocationTarget, expected: FileSignature) {
        self.target = target
        self.expected = expected
    }

    private var current: Bool {
        form.acceptsActions && target.isCurrent && !target.document.checkingFileLocation
            && target.document.diskReadIdentity == expected && target.pane.hostWindow?.attachedSheet === form.window
            && target.document.diskURL?.path.utf8.elementsEqual(target.source.path.utf8) == true
    }

    func show(in parent: NSWindow) {
        let previous = parent.firstResponder
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 490, height: 370)
        let path = NSTextField(labelWithString: target.source.path)
        path.isSelectable = true
        path.lineBreakMode = .byTruncatingMiddle
        path.toolTip = target.source.path
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        path.setAccessibilityLabel(Strings.text("finderTags.sheet.path", "Saved file path"))
        form.add(path)
        form.note(
            Strings.text(
                "finderTags.sheet.instructions",
                "Enter one tag per line. Delete a line to remove a tag. Blank lines are ignored."))
        configureNames()
        form.add(status)
        form.note(
            Strings.text(
                "finderTags.sheet.scope",
                "Apply changes the saved file’s tags without saving your text. Editor Undo can’t reverse tag changes."))
        form.cycleTab(through: [path, names, cancel, apply])
        apply.isEnabled = false
        form.window.initialFirstResponder = cancel
        form.shouldCloseWindow = { [weak self] in self?.pending?.cancel() != false }
        form.onClose = { [weak self, weak parent, weak previous] in
            self?.pending?.cancel()
            guard let self, let previous, self.target.pane.isActiveTab, !self.target.pane.isRetired,
                (previous as? NSView)?.window === parent
            else { return }
            parent?.makeFirstResponder(previous)
        }
        status.stringValue = Strings.text("finderTags.sheet.loading", "Reading Finder tags…")
        form.show(parent: parent)
        let url = target.source, identity = expected
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileProbePool.shared.value(for: url, within: 3) { file in
                Result { try FinderTags.capture(file, expected: identity) }
            }
            DispatchQueue.main.async { [weak self] in self?.loaded(result) }
        }
    }

    private func configureNames() {
        names.identifier = .init("finderTags.names")
        names.setAccessibilityLabel(Strings.text("finderTags.sheet.names", "Finder tags, one name per line"))
        names.isEditable = false
        names.isRichText = false
        names.importsGraphics = false
        names.font = .preferredFont(forTextStyle: .body)
        names.textContainerInset = NSSize(width: 6, height: 6)
        names.autoresizingMask = [.width]
        names.isVerticallyResizable = true
        names.textContainer?.widthTracksTextView = true
        names.smartInsertDeleteEnabled = false
        names.inlinePredictionType = .no
        names.isAutomaticTextReplacementEnabled = false
        names.isAutomaticQuoteSubstitutionEnabled = false
        names.isAutomaticDashSubstitutionEnabled = false
        names.isAutomaticSpellingCorrectionEnabled = false
        names.isContinuousSpellCheckingEnabled = false
        names.isGrammarCheckingEnabled = false
        names.isAutomaticLinkDetectionEnabled = false
        names.isAutomaticDataDetectionEnabled = false
        names.isAutomaticTextCompletionEnabled = false
        names.writingToolsBehavior = .none
        names.delegate = self
        edits.levelsOfUndo = 20
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = names
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true
        form.add(scroll)
    }

    private func loaded(_ result: Result<FinderTags.Snapshot, Error>?) {
        guard form.acceptsActions else { return }
        status.stringValue = ""
        guard current else { return form.showValidation(FormFailure.documentChanged) }
        guard let result else {
            return explain(
                Strings.text(
                    "finderTags.sheet.timeout",
                    "The file location didn’t respond. Cancel and try again when the file is available."))
        }
        switch result {
        case .failure(let error): explain(error.localizedDescription)
        case .success(let value):
            snapshot = value
            names.string = value.names.joined(separator: "\n")
            names.setSelectedRange(NSRange(location: names.string.utf16.count, length: 0))
            names.isEditable = true
            names.allowsUndo = true
            updateSummary()
            form.window.makeFirstResponder(names)
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { edits }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        guard range.length <= textView.string.utf16.count,
            textView.string.utf16.count - range.length + replacementString.utf16.count <= 32 * 1024
        else {
            explain(Strings.text("finderTags.sheet.large", "Enter a shorter list of tags."))
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard snapshot != nil, pending == nil else { return }
        form.clearValidation()
        updateSummary()
    }

    private var proposed: [String] {
        names.string.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).map(String.init)
    }

    private func updateSummary() {
        guard let snapshot else { return }
        let old = Set(snapshot.names.map { Data($0.utf8) }), next = Set(proposed.map { Data($0.utf8) })
        let added = next.subtracting(old).count, removed = old.subtracting(next).count
        apply.isEnabled = added + removed > 0 || proposed.count != next.count
        apply.hasDestructiveAction = removed > 0
        status.stringValue = String(
            format: Strings.text("finderTags.sheet.summary", "Tags to add: %@    Tags to remove: %@"),
            Strings.number(added), Strings.number(removed))
    }

    private func explain(_ message: String, field: NSView? = nil) {
        let error = NSError(domain: "TextTank.Tags", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        form.showValidation(error, field: field)
    }

    private func submit() {
        guard pending == nil, let snapshot, !names.hasMarkedText(), form.commitEditing() else { return }
        guard current else { return form.showValidation(FormFailure.documentChanged) }
        let change = proposed
        guard FinderTags.valid(change) else {
            return explain(
                Strings.text(
                    "finderTags.sheet.invalid",
                    "Use up to 64 distinct tags, each within 255 UTF-8 bytes. Remove control characters and spaces at the start or end."
                ), field: names)
        }
        guard apply.isEnabled else { return }
        form.clearValidation()
        let write = FinderTags.Write()
        pending = write
        names.isEditable = false
        apply.isEnabled = false
        form.window.makeFirstResponder(cancel)
        status.stringValue = Strings.text("finderTags.sheet.writing", "Applying Finder tags…")
        let url = target.source
        // A write can have taken effect even if verification fails. Never time it out and retry.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FinderTags.apply(change, to: snapshot, write: write) }
            DispatchQueue.main.async { [self] in
                NotificationCenter.default.post(name: .finderTagsDidChange, object: url)
                target.pane.host.fileInformation?.update(force: true)
                pending = nil
                guard form.acceptsActions else { return }
                switch result {
                case .success:
                    form.close()
                    if target.pane.isActiveTab, !target.pane.isRetired {
                        target.pane.showTransientStatus(
                            Strings.text("finderTags.sheet.applied", "Finder tags updated."))
                    }
                case .failure(let error):
                    self.snapshot = nil
                    cancel.isEnabled = true
                    status.stringValue = Strings.text(
                        "finderTags.sheet.review", "Reopen Finder Tags to check the file.")
                    explain(error.localizedDescription)
                    form.window.makeFirstResponder(cancel)
                }
            }
        }
    }
}
