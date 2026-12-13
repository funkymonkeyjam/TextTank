// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// One document capture, one explicitly reviewed correction. A subsequent check reads fresh sentences.
/// DS-20–22, DS-42–44, DS-70–74, DS-90, DS-97, DS-100, DS-107.
extension EditorWindowController {
    var canCheckGrammar: Bool {
        guard let doc = document as? TextDocument else { return false }
        return canCheckSpelling(selection: false) && ProseSnapshot.supports(doc)
    }

    @objc func stopGrammar(_ sender: Any?) {
        guard let task = grammarTask, isActiveTab, workspaceOwnsCommandFocus else { return }
        task.cancel()
        grammarTask = nil
        showTransientStatus(Strings.text("grammar.stopped", "Grammar check stopped."))
    }

    @objc func checkGrammar(_ sender: Any?) {
        guard canCheckGrammar, let doc = document as? TextDocument, let snapshot = ProseSnapshot(doc),
            let window = hostWindow
        else { return }
        let editor = activeEditor, selection = editor.selectionSnapshot
        showTransientStatus(Strings.text("grammar.progress", "Checking grammar…"))
        grammarTask = Task { [weak self, weak doc, weak editor, weak window] in
            guard let self, let doc, let editor, let window else { return }
            defer { if !Task.isCancelled { self.grammarTask = nil } }
            @MainActor func current() -> Bool {
                snapshot.current(doc) && self.document === doc && self.activeEditor === editor
                    && self.spellingSourceAvailable && self.hostWindow === window && window.attachedSheet == nil
                    && editor.selectionSnapshot == selection
                    && (window.firstResponder as? NSView)?.isDescendant(of: editor) == true
            }
            do {
                let spans = try await snapshot.passages()
                var findings: [GrammarIssue] = []
                var partial = spans.partial
                for passage in spans.items {
                    guard current() else { throw FormFailure.documentChanged }
                    guard snapshot.intactLine(passage.range) else {
                        partial = true
                        continue
                    }
                    let issues = try await doc.spellingService.grammar(passage.text, language: passage.language)
                    guard current() else { throw FormFailure.documentChanged }
                    for issue in issues {
                        let start = passage.range.lowerBound
                        guard issue.sentence.lowerBound >= 0, issue.sentence.upperBound <= passage.range.count,
                            issue.range.lowerBound >= issue.sentence.lowerBound,
                            issue.range.upperBound <= issue.sentence.upperBound,
                            !issue.range.isEmpty, !issue.explanation.isEmpty,
                            (findings.last?.range.upperBound ?? 0) <= start + issue.range.lowerBound
                        else { throw DocumentActionError.changeRejected }
                        findings.append(
                            GrammarIssue(
                                sentence: (start + issue.sentence.lowerBound)..<(start + issue.sentence.upperBound),
                                range: (start + issue.range.lowerBound)..<(start + issue.range.upperBound),
                                explanation: issue.explanation, corrections: issue.corrections))
                        if findings.count == GrammarIssue.maximumIssues {
                            partial = true
                            break
                        }
                    }
                    if findings.count == GrammarIssue.maximumIssues { break }
                }
                guard current() else { throw FormFailure.documentChanged }
                guard !findings.isEmpty else {
                    self.showTransientStatus(
                        partial
                            ? Strings.text(
                                "grammar.partialEmpty",
                                "No suggestions returned for the checked portion. Some text was skipped.")
                            : Strings.text(
                                "grammar.empty",
                                "No suggestions returned for eligible prose. Grammar support varies by language."))
                    return
                }
                GrammarReview(issues: findings, source: snapshot.source, editor: editor, partial: partial)
                    .show(window) {
                        [weak self, weak doc, weak editor, weak window] issue, replacement in
                        guard let self, let doc, let editor, let window, self.hostWindow === window,
                            self.isActiveTab, !self.isRetired, !self.statusClosed, self.document === doc,
                            self.activeEditor === editor, EditorLifetime.isOpen(editor)
                        else { return }
                        window.makeFirstResponder(editor)
                        guard let issue, let replacement else { return }
                        guard self.spellingSourceAvailable, snapshot.current(doc),
                            editor.selectionSnapshot == selection,
                            (window.firstResponder as? NSView)?.isDescendant(of: editor) == true, !editor.readOnly,
                            editor.checkedUTF8Data == snapshot.source,
                            issue.corrections.contains(where: { $0.utf8.elementsEqual(replacement.utf8) }),
                            (try? FileCodec.encode(replacement, format: doc.format)) != nil
                        else {
                            self.showTransientStatus(
                                Strings.text(
                                    "grammar.stale",
                                    "Nothing changed. Check the source, write access and encoding, then review grammar again."
                                ))
                            return
                        }
                        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                            in: editor,
                            reason: Strings.text("grammar.macro", "Grammar corrections are not recorded in macros."))
                        let edit = TTTextEdit(
                            range: TTByteRange(location: issue.range.lowerBound, length: issue.range.count),
                            text: replacement)
                        editor.beginUndoGroup(named: Strings.text("grammar.undo", "Correct Grammar"))
                        let changed = editor.applyEdits(
                            [edit], expectedRevision: snapshot.revision, expectedLength: snapshot.source.count)
                        editor.endUndoGroup()
                        finish?(changed)
                        self.showTransientStatus(
                            changed
                                ? Strings.text(
                                    "grammar.done", "Grammar corrected. Review again to check the updated text.")
                                : Strings.text("grammar.failed", "Nothing changed. Review grammar again."))
                    }
            } catch {
                if !Task.isCancelled && self.isActiveTab && !self.statusClosed {
                    self.showTransientStatus(
                        Strings.text(
                            "grammar.unavailable",
                            "Couldn’t finish checking grammar. Check the source and proofreading language, then try again."
                        ))
                }
            }
        }
    }
}

extension ProseSnapshot {
    /// A technical token, inline markup or a language boundary may cut a sentence.
    /// Limit grammar to intact physical prose lines or a single complete comment.
    func intactLine(_ span: Range<Int>) -> Bool {
        var lower = span.lowerBound, upper = span.upperBound
        while lower > 0 && (source[lower - 1] == 32 || source[lower - 1] == 9) { lower -= 1 }
        while upper < source.count && (source[upper] == 32 || source[upper] == 9) { upper += 1 }
        if let grammar, Self.commentGrammars.contains(grammar) {
            if lower >= 2 && source[(lower - 2)..<lower].elementsEqual("/*".utf8) {
                return source[upper...].starts(with: "*/".utf8)
            }
            guard
                (grammar == "python" && lower > 0 && source[lower - 1] == 35)
                    || (lower >= 2 && source[(lower - 2)..<lower].elementsEqual("//".utf8))
            else { return false }
        } else if lower > 0 && source[lower - 1] != 10 && source[lower - 1] != 13 {
            return false
        }
        return upper == source.count || source[upper] == 10 || source[upper] == 13
    }
}

@MainActor private final class GrammarReview {
    private let form = FormPanel(
        title: Strings.text("grammar.title", "Review Grammar"), identifier: "grammar.review",
        size: NSSize(width: 650, height: 440))
    private let context = NSTextView()
    private let choice = NSPopUpButton()
    private let status = AnnouncingLabel(labelWithString: "")
    private let issues: [GrammarIssue]
    private let source: Data
    private let readOnly: Bool
    private let positions: [(Int, Int)]
    private let partial: Bool
    private var index = 0
    private var replacement: String?

    init(issues: [GrammarIssue], source: Data, editor: TTEditor, partial: Bool) {
        self.issues = issues
        self.source = source
        self.readOnly = editor.readOnly
        positions = issues.map {
            (editor.historyLine(at: $0.range.lowerBound), editor.historyColumn(at: $0.range.lowerBound))
        }
        self.partial = partial
    }

    func show(_ parent: NSWindow, completion: @escaping (GrammarIssue?, String?) -> Void) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 560, height: 385)
        status.identifier = .init("grammar.position")
        form.add(status)
        context.identifier = .init("grammar.context")
        context.isEditable = false
        context.isSelectable = true
        context.isRichText = false
        context.font = .preferredFont(forTextStyle: .body)
        context.textContainerInset = NSSize(width: 8, height: 8)
        context.autoresizingMask = [.width]
        context.isVerticallyResizable = true
        context.textContainer?.widthTracksTextView = true
        context.setAccessibilityLabel(Strings.text("grammar.context", "Original sentence and explanation"))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = context
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 116).isActive = true
        form.add(scroll)
        let label = NSTextField(labelWithString: Strings.text("grammar.correction", "Replacement"))
        choice.identifier = .init("grammar.choice")
        choice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        choice.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        ControlPresentation.label(label.stringValue, control: choice, caption: label)
        form.add(NSStackView(views: [label, choice]))
        form.note(
            readOnly
                ? Strings.text("grammar.readOnly", "This document is read-only. You can review the suggestions.")
                : Strings.text(
                    "grammar.note",
                    "Replace changes only this occurrence and closes the review. You can undo the change."))
        if partial { form.note(Strings.text("grammar.partial", "Only part of the document was checked.")) }
        let cancel = form.button(Strings.text("grammar.cancel", "Cancel"), identifier: "grammar.cancel", cancel: true) {
            [weak self] in self?.form.close()
        }
        let previous = form.button(Strings.text("grammar.previous", "Previous"), identifier: "grammar.previous") {
            [weak self] in self?.move(-1)
        }
        let next = form.button(Strings.text("grammar.next", "Next"), identifier: "grammar.next") { [weak self] in
            self?.move(1)
        }
        let replace = form.button(Strings.text("grammar.replace", "Replace"), identifier: "grammar.replace") {
            [weak self] in
            guard let self, !self.readOnly,
                let value = self.choice.selectedItem?.representedObject as? String
            else { return }
            self.replacement = value
            self.form.close()
        }
        form.cycleTab(through: [context, choice, cancel, previous, next, replace])
        form.window.initialFirstResponder = context
        form.onClose = { [weak self] in
            guard let self else { return }
            completion(self.issues[self.index], self.replacement)
        }
        move(0)
        form.show(parent: parent)
    }

    private func move(_ step: Int) {
        guard issues.indices.contains(index + step) else { return }
        index += step
        let issue = issues[index]
        let sentence = String(decoding: source[issue.sentence], as: UTF8.self)
        let original = String(decoding: source[issue.range], as: UTF8.self)
        context.string = String(
            format: Strings.text("grammar.detail", "%@\n\nCheck “%@”\n%@"), sentence, original, issue.explanation)
        let prefix = String(decoding: source[issue.sentence.lowerBound..<issue.range.lowerBound], as: UTF8.self)
        let target = NSRange(location: prefix.utf16.count, length: original.utf16.count)
        context.setSelectedRange(target)
        context.scrollRangeToVisible(target)
        choice.removeAllItems()
        var seen = Set<String>()
        for value in issue.corrections where seen.insert(value).inserted {
            let item = NSMenuItem(title: value, action: nil, keyEquivalent: "")
            item.representedObject = value
            choice.menu?.addItem(item)
        }
        if issue.corrections.isEmpty {
            choice.addItem(withTitle: Strings.text("grammar.noReplacement", "No replacement suggested"))
        }
        choice.selectItem(at: 0)
        choice.isEnabled = !issue.corrections.isEmpty
        let focused = form.window.firstResponder as? NSButton
        form.setActionEnabled("grammar.previous", index > 0)
        form.setActionEnabled("grammar.next", index + 1 < issues.count)
        form.setActionEnabled("grammar.replace", !readOnly && !issue.corrections.isEmpty)
        if focused?.isEnabled == false { form.window.makeFirstResponder(context) }
        status.stringValue = String(
            format: Strings.text("grammar.position", "Suggestion %ld of %ld · Line %ld, column %ld"), index + 1,
            issues.count, positions[index].0, positions[index].1)
    }
}
