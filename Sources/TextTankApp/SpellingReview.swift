// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var spellingSourceAvailable: Bool {
        !isRetired && !statusClosed && isActiveTab && sourceOwnsCommandFocus && !previewHasFocus
            && viewMode != .preview && !CompareCommandScope.blocksWorkspace && EditorLifetime.isOpen(activeEditor)
            && (hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
            && activeEditor.selectionCount == 1 && !activeEditor.selectionIsRectangular
    }

    func canCheckSpelling(selection: Bool) -> Bool {
        guard grammarTask == nil, !spellingInProgress, spellingSourceAvailable,
            (hostWindow?.firstResponder as? NSView)?.isDescendant(of: activeEditor) == true
        else { return false }
        let editor = activeEditor
        let length = selection ? editor.selectionEnd - editor.selectionStart : editor.byteLength
        return (1...NativeSpellingService.scopeLimit).contains(length)
    }

    @objc func stopSpelling(_ sender: Any?) {
        guard spellingInProgress, isActiveTab, workspaceOwnsCommandFocus else { return }
        spellingTask?.cancel()
        spellingTask = nil
        showTransientStatus("Spelling check stopped.")
    }

    static func selectSpellingIssue(_ range: Range<Int>, in editor: TTEditor, macros: MacroController?) -> Bool {
        let jump = { editor.setSelectionAnchor(range.lowerBound, caret: range.upperBound) }
        return macros?.unrecordedJump(in: editor, reason: "Spelling navigation is not recorded in macros.", jump)
            ?? jump()
    }

    @objc func checkSelectionSpelling(_ sender: Any?) { startSpelling(sender, selection: true) }
    @objc func checkDocumentSpelling(_ sender: Any?) { startSpelling(sender, selection: false) }
    @objc func nextSpellingIssue(_ sender: Any?) { startSpelling(sender, selection: false, next: true) }

    private func startSpelling(_ sender: Any?, selection: Bool, next: Bool = false) {
        guard matchesSourceContext(sender), canCheckSpelling(selection: selection),
            let doc = document as? TextDocument
        else { return }
        let editor = activeEditor
        let start = selection ? editor.selectionStart : 0
        let length = selection ? editor.selectionEnd - start : editor.byteLength
        let text = selection ? editor.selectedText : editor.text
        guard text.utf8.count == length else {
            showTransientStatus("Couldn’t read this text. Select the passage again.")
            return
        }
        let policy = doc.proofreading
        let epoch = doc.loadEpoch, revision = editor.revision
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        showTransientStatus("Checking spelling…")
        spellingTask = Task { [weak self, weak editor, weak doc] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.spellingTask = nil } }
            guard let editor, let doc else { return }
            var expectedRevision = revision, expectedAnchor = anchor, expectedCaret = caret
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.spellingSourceAvailable && self.document === doc
                    && self.activeEditor === editor
                    && doc.proofreading.generation == policy.generation && doc.loadEpoch == epoch
                    && editor.revision == expectedRevision
                    && editor.selectionAnchor == expectedAnchor && editor.selectionCaret == expectedCaret
            }
            // Each accepted edit lies before the remaining scope. Keep the original snapshot and
            // translate subsequent byte offsets instead of rereading the entire editor per word.
            var offset = start, cursor = next ? max(anchor, caret) : 0
            do {
                while current() {
                    let result = try await policy.check(
                        text, start: start, cursor: cursor, service: doc.spellingService, current: current)
                    guard current(), let window = self.hostWindow,
                        (window.firstResponder as? NSView)?.isDescendant(of: editor) == true
                    else { break }
                    guard let issue = result else {
                        self.showTransientStatus("No more spelling issues found.")
                        return
                    }
                    let range = issue.range
                    guard range.lowerBound >= cursor, range.upperBound <= length, !range.isEmpty,
                        range.count <= 256,
                        text.utf8.dropFirst(range.lowerBound).prefix(range.count).elementsEqual(issue.word.utf8),
                        Self.selectSpellingIssue(
                            (offset + range.lowerBound)..<(offset + range.upperBound), in: editor,
                            macros: EditorServices.current?.macros)
                    else { throw DocumentActionError.changeRejected }
                    expectedAnchor = offset + range.lowerBound
                    expectedCaret = offset + range.upperBound
                    guard current(), editor.selectedText.utf8.elementsEqual(issue.word.utf8) else { break }
                    let choice = await withCheckedContinuation { continuation in
                        SpellingPanel().show(
                            in: window, word: issue.word, suggestions: issue.suggestions, readOnly: editor.readOnly
                        ) { continuation.resume(returning: $0) }
                    }
                    guard current() else { break }
                    window.makeFirstResponder(editor)
                    guard current() else { break }
                    switch choice {
                    case .cancel:
                        self.showTransientStatus("Spelling check stopped.")
                        return
                    case .next: break
                    case .learn:
                        doc.spellingService.learn(issue.word)
                        for case let open as TextDocument in NSDocumentController.shared.documents {
                            open.liveSpelling?.schedule(open)
                        }
                        self.showTransientStatus("Asked macOS to learn this spelling for all documents.")
                    case .ignore:
                        doc.spellingService.ignore(issue.word)
                        doc.liveSpelling?.schedule(doc)
                    case .replace(let replacement):
                        guard !editor.readOnly,
                            issue.suggestions.contains(where: { $0.utf8.elementsEqual(replacement.utf8) }),
                            (try? FileCodec.encode(replacement, format: doc.format)) != nil
                        else {
                            self.showTransientStatus(
                                "Couldn’t insert this spelling. Check the document’s encoding and write access.")
                            return
                        }
                        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                            in: editor, reason: "Spelling corrections are not recorded in macros.")
                        editor.beginUndoGroup(named: "Correct Spelling")
                        let changed = editor.replaceSelection(replacement)
                        editor.endUndoGroup()
                        finish?(changed)
                        guard changed else { throw DocumentActionError.changeRejected }
                        if !policy.passages.isEmpty {
                            self.showTransientStatus(
                                Strings.text(
                                    "proof.expired",
                                    "Spelling corrected. Passage languages cleared after editing. Check again to continue."
                                ))
                            return
                        }
                        offset += replacement.utf8.count - range.count
                        expectedRevision = editor.revision
                        expectedAnchor = offset + range.upperBound
                        expectedCaret = expectedAnchor
                    }
                    cursor = range.upperBound
                }
                if !Task.isCancelled && self.isActiveTab && !self.statusClosed {
                    self.showTransientStatus("Spelling stopped because the source changed. Check again.")
                }
            } catch ProofreadingWorker.Failure.unavailable {
                if current() {
                    self.showTransientStatus(
                        Strings.text(
                            "proof.select",
                            "Couldn’t determine an available proofreading language. Choose a language and try again."))
                }
            } catch {
                if !Task.isCancelled && self.isActiveTab && !self.statusClosed {
                    self.showTransientStatus("Couldn’t check this text. Try a shorter selection.")
                }
            }
        }
    }
}
