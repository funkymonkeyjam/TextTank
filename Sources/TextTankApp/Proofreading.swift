// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Open-document preferences only. Never store source text or change the syntax profile.
struct Proofreading: Sendable {
    struct Run: Sendable, Equatable {
        let range: Range<Int>
        let language: String?
    }
    private(set) var language: String?
    private(set) var generation: UInt = 0
    private(set) var passages: [Run] = []

    @discardableResult
    mutating func set(_ choice: String?, in range: Range<Int>?) -> Bool {
        if let range {
            guard range.lowerBound >= 0, !range.isEmpty else { return false }
            var next = passages.filter { !$0.range.overlaps(range) }
            if let choice {
                guard next.count < 64 else { return false }
                next.append(Run(range: range, language: choice))
                next.sort { $0.range.lowerBound < $1.range.lowerBound }
            }
            guard next != passages else { return true }
            passages = next
        } else {
            guard language != choice else { return true }
            language = choice
        }
        generation &+= 1
        return true
    }

    mutating func clearPassages() {
        guard !passages.isEmpty else { return }
        passages.removeAll()
        generation &+= 1
    }

    func runs(in scope: Range<Int>) -> [Run] {
        var result: [Run] = []
        var start = scope.lowerBound
        for item in passages where item.range.overlaps(scope) {
            let clipped = item.range.clamped(to: scope)
            if start < clipped.lowerBound { result.append(Run(range: start..<clipped.lowerBound, language: language)) }
            result.append(Run(range: clipped, language: item.language))
            start = clipped.upperBound
        }
        if start < scope.upperBound { result.append(Run(range: start..<scope.upperBound, language: language)) }
        return result
    }

    /// Translate an absolute language run into the original check snapshot. Never round a boundary.
    @MainActor func check(
        _ text: String, start: Int, cursor: Int, service: SpellingService, current: @MainActor () -> Bool
    ) async throws
        -> SpellingIssue?
    {
        let bytes = text.utf8
        for run in runs(in: start..<(start + bytes.count)) where run.range.upperBound > start + cursor {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            let offset = run.range.lowerBound - start
            guard let a = String.Index(bytes.index(bytes.startIndex, offsetBy: offset), within: text),
                let b = String.Index(
                    bytes.index(bytes.startIndex, offsetBy: run.range.upperBound - start), within: text)
            else { throw DocumentActionError.changeRejected }
            let part = a == text.startIndex && b == text.endIndex ? text : String(text[a..<b])
            let from = max(0, cursor - offset)
            if let issue = try await service.check(part, from: from, language: run.language) {
                guard issue.range.lowerBound >= from, issue.range.upperBound <= run.range.count else {
                    throw DocumentActionError.changeRejected
                }
                return SpellingIssue(
                    range: (offset + issue.range.lowerBound)..<(offset + issue.range.upperBound),
                    word: issue.word, suggestions: issue.suggestions)
            }
        }
        return nil
    }
}

extension EditorWindowController {
    var canChooseProofreadingLanguage: Bool {
        spellingSourceAvailable && !spellingInProgress && hostWindow?.attachedSheet == nil
            && (hostWindow?.firstResponder as? NSView)?.isDescendant(of: activeEditor) == true
    }

    @objc func chooseProofreadingLanguage(_ sender: Any?) {
        guard canChooseProofreadingLanguage, let doc = document as? TextDocument, let window = hostWindow else {
            return
        }
        let editor = activeEditor, revision = editor.revision, epoch = doc.loadEpoch
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        let range = min(anchor, caret)..<max(anchor, caret)
        let policy = doc.proofreading
        let available = doc.spellingService.proofreadingLanguages
        let form = FormPanel(
            title: Strings.text("proof.language.title", "Proofreading Language"),
            identifier: "proof.language", size: NSSize(width: 540, height: 320))
        func menu(_ caption: String, _ id: String, _ fallback: String, _ choice: String?) -> NSPopUpButton {
            let menu = NSPopUpButton()
            menu.identifier = .init(id)
            let label = NSTextField(labelWithString: caption)
            ControlPresentation.label(caption, control: menu, caption: label)
            let row = NSStackView(views: [label, menu])
            label.widthAnchor.constraint(equalToConstant: 110).isActive = true
            menu.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            menu.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            form.add(row)
            func add(_ title: String, _ value: String?) {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = value
                menu.menu?.addItem(item)
                if value == choice { menu.select(item) }
            }
            add(fallback, nil)
            add(Strings.text("proof.auto", "Automatic"), "auto")
            let names = available.compactMap { key in
                Locale.current.localizedString(forIdentifier: key).map { (key, $0) }
            }.sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
            for (key, name) in names { add(name, key) }
            if let choice, choice != "auto", !names.contains(where: { $0.0 == choice }) {
                add(Strings.text("proof.missing", "Language Unavailable"), choice)
            }
            return menu
        }
        let whole = menu(
            Strings.text("proof.document", "Document"), "proof.document",
            Strings.text("proof.system", "Mac Setting"), policy.language)
        let current = policy.passages.first { $0.range == range }?.language
        let passage = menu(
            Strings.text("proof.selection", "Selection"), "proof.passage",
            Strings.text("proof.inherit", "Use Document Language"), current)
        let eligible = editor.byteLength <= NativeSpellingService.scopeLimit
        passage.isEnabled = eligible && !range.isEmpty
        if !eligible {
            form.note(Strings.text("proof.large", "Passage exceptions are available in documents up to 1 MB."))
        }
        let mixed = policy.passages.contains(where: { $0.range.overlaps(range) && $0.range != range })
        if mixed {
            passage.menu?.insertItem(
                withTitle: Strings.text("proof.keep", "Keep Existing Exceptions"), action: nil, keyEquivalent: "", at: 0
            )
            passage.selectItem(at: 0)
        }
        form.note(
            Strings.text(
                "proof.scope",
                "The document choice lasts until you close it. Automatic detects the language of the text you check. Syntax highlighting stays the same."
            ))
        form.note(
            Strings.text(
                "proof.expires",
                "Selecting a language replaces any overlapping exceptions. Editing or reloading the document clears all passage exceptions."
            ))
        form.add(NSView())
        let cancel = form.button(Strings.text("proof.cancel", "Cancel"), identifier: "proof.cancel", cancel: true) {
            [weak form] in form?.close()
        }
        let apply = form.button(Strings.text("proof.apply", "Apply"), identifier: "proof.apply") {
            [weak self, weak doc, weak editor, weak form] in
            guard let form, let self, let doc, let editor, self.document === doc, self.activeEditor === editor,
                self.hostWindow?.attachedSheet === form.window, self.isActiveTab, !self.isRetired,
                !self.statusClosed, self.viewMode != .preview, !CompareCommandScope.blocksWorkspace, doc.isOpen,
                EditorLifetime.isOpen(editor),
                editor.selectionCount == 1, !editor.selectionIsRectangular,
                doc.loadEpoch == epoch, editor.revision == revision,
                doc.proofreading.generation == policy.generation, editor.selectionAnchor == anchor,
                editor.selectionCaret == caret
            else {
                form?.showValidation(FormFailure.documentChanged)
                return
            }
            let choice = whole.selectedItem?.representedObject as? String
            let selected = passage.selectedItem?.representedObject as? String
            let languages = doc.spellingService.proofreadingLanguages
            guard [choice, selected].compactMap({ $0 }).allSatisfy({ $0 == "auto" || languages.contains($0) }) else {
                form.showValidation(ProofreadingError.unavailable)
                return
            }
            var updated = policy
            updated.set(choice, in: nil)
            if eligible, !range.isEmpty, selected != nil {
                let text = editor.text, bytes = text.utf8
                guard bytes.count == editor.byteLength, range.lowerBound >= 0, range.upperBound <= bytes.count,
                    String.Index(bytes.index(bytes.startIndex, offsetBy: range.lowerBound), within: text) != nil,
                    String.Index(bytes.index(bytes.startIndex, offsetBy: range.upperBound), within: text) != nil
                else {
                    form.showValidation(ProofreadingError.boundary)
                    return
                }
            }
            if eligible, !range.isEmpty, !(mixed && passage.indexOfSelectedItem == 0),
                !updated.set(selected, in: range)
            {
                form.showValidation(ProofreadingError.limit)
                return
            }
            doc.proofreading = updated
            form.close()
            self.showTransientStatus(
                Strings.text("proof.saved", "Proofreading language updated for this open document."))
        }
        form.cycleTab(through: [whole, passage, cancel, apply])
        form.window.initialFirstResponder = whole
        form.onClose = { [weak self, weak editor, weak window] in
            if let self, let editor, self.isActiveTab, self.activeEditor === editor {
                window?.makeFirstResponder(editor)
            }
        }
        form.show(parent: window)
    }
}

private enum ProofreadingError: LocalizedError {
    case unavailable, limit, boundary
    var errorDescription: String? {
        switch self {
        case .boundary:
            return Strings.text(
                "proof.boundary",
                "The selection splits a character. Cancel and select whole characters to set a passage language.")
        case .unavailable:
            return Strings.text("proof.unavailable", "This language is unavailable. Choose another language.")
        case .limit:
            return Strings.text(
                "proof.limit",
                "This document has 64 passage exceptions. Choose Use Document Language for a passage to remove its exception."
            )
        }
    }
}
