// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// Deterministic grammar results. Never learn words or consult a system dictionary.
@MainActor private final class GrammarFixture: SpellingService {
    let lead = "Café is is fine and this "
    var first: String { lead + "is is a sentence." }
    var corrections = ["é", "e\u{301}", "was"]
    let second = "They is ready."
    let explanation = "The word is repeated. Keep one occurrence."
    var proofreadingLanguages = ["en", "en_GB"]
    var requests: [(text: String, language: String?)] = []
    var pauseNext = false
    var pending: CheckedContinuation<Void, Never>?
    var replies = 0
    var unavailable = false
    var unexpected = false

    func grammar(_ text: String, language: String?) async throws -> [GrammarIssue] {
        requests.append((text, language))
        if pauseNext {
            pauseNext = false
            await withCheckedContinuation { pending = $0 }
            replies += 1
        }
        if unavailable { throw ProofreadingWorker.Failure.unavailable }
        let sentence = 0..<text.utf8.count
        if text == first {
            return [
                GrammarIssue(
                    sentence: sentence, range: lead.utf8.count..<(lead.utf8.count + 5), explanation: explanation,
                    corrections: corrections)
            ]
        }
        if text == second {
            return [
                GrammarIssue(
                    sentence: sentence, range: 5..<7, explanation: "Check subject and verb agreement.", corrections: [])
            ]
        }
        return []
    }
    func resume() {
        let continuation = pending
        pending = nil
        continuation?.resume()
    }
    func check(_ text: String, from byte: Int) async throws -> SpellingIssue? {
        unexpected = true
        return nil
    }
    func learn(_ word: String) { unexpected = true }
    func ignore(_ word: String) { unexpected = true }
}

@MainActor private struct GrammarSheet {
    let window: NSWindow
    let position: NSTextField
    let context: NSTextView
    let choice: NSPopUpButton
    let previous: NSButton
    let next: NSButton
    let replace: NSButton
    let cancel: NSButton

    init(_ parent: NSWindow) throws {
        try require(
            spinUntil("grammar sheet") { parent.attachedSheet?.identifier?.rawValue == "grammar.review" },
            "grammar review opens")
        window = try requireValue(parent.attachedSheet, "grammar review window")
        let views = DocumentChecks.descendants(try requireValue(window.contentView, "grammar controls"))
        func control<T: NSView>(_ suffix: String) throws -> T {
            try requireValue(views.first { $0.identifier?.rawValue == "grammar." + suffix } as? T, "grammar " + suffix)
        }
        position = try control("position")
        context = try control("context")
        choice = try control("choice")
        previous = try control("previous")
        next = try control("next")
        replace = try control("replace")
        cancel = try control("cancel")
    }

    func inspect() throws {
        let controls: [NSView] = [context, choice, previous, next, replace, cancel]
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "grammar review names each control")
        window.setContentSize(window.contentMinSize)
        let content = try requireValue(window.contentView, "grammar review content")
        content.layoutSubtreeIfNeeded()
        check(
            controls.allSatisfy {
                !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
                    && content.bounds.contains($0.convert($0.visibleRect, to: content))
            },
            "review controls fit at minimum size")
        try recordReviewAppearances(window, as: "grammar")
        func tab(shift: Bool = false) throws {
            let key = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\t",
                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48), "grammar Tab event")
            window.sendEvent(key)
        }
        try require(window.makeFirstResponder(context), "focus original grammar context")
        for destination in [choice as NSView, cancel, next, replace, context] {
            try tab()
            check(window.firstResponder === destination, "grammar Tab reaches each enabled control")
        }
        try tab(shift: true)
        check(window.firstResponder === replace, "Shift-Tab returns to the active correction")
        try require(window.makeFirstResponder(next), "focus Next")
        next.performClick(nil)
        check(window.firstResponder === context, "navigation restores focus when Next becomes disabled")
        try tab(shift: true)
        check(window.firstResponder === previous, "Shift-Tab reaches Previous on explanation-only issue")
        previous.performClick(nil)
        _ = window.makeFirstResponder(context)
    }

    func escape() throws {
        let key = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
            ),
            "grammar Escape event")
        try require(
            cancel.keyEquivalent == "\u{1b}" && window.performKeyEquivalent(with: key), "Escape cancels grammar")
    }
}

extension DocumentChecks {
    @MainActor private static func grammarDetailChecks() throws {
        let prefix = "Résumé 🌱.\r\n", lead = "Cafe\u{301} 🌿 ", duplicate = "is is"
        let original = lead + duplicate + " ready.", text = prefix + original + " Another sentence."
        let sentence = NSRange(location: prefix.utf16.count, length: original.utf16.count)
        let detail = NSRange(location: lead.utf16.count, length: duplicate.utf16.count)
        let start = prefix.utf8.count, offset = start + lead.utf8.count
        func entry(_ range: NSRange) -> [String: Any] {
            [
                NSGrammarRange: NSValue(range: range), NSGrammarUserDescription: "Repeated word.",
                NSGrammarCorrections: ["is"]
            ]
        }
        let valid = try GrammarIssue.details([entry(detail)], sentence: sentence, in: text)
        check(
            valid == [
                GrammarIssue(
                    sentence: start..<(start + original.utf8.count), range: offset..<(offset + duplicate.utf8.count),
                    explanation: "Repeated word.", corrections: ["is"])
            ],
            "grammar details use sentence-relative UTF-16 and map both ranges into original UTF-8")
        let unspecified = try GrammarIssue.details(
            [[NSGrammarUserDescription: "Review the sentence.", NSGrammarCorrections: ["Replacement."]]],
            sentence: sentence, in: text)
        check(
            unspecified.count == 1 && unspecified.first?.corrections.isEmpty == true,
            "no detail range can authorize an implicit whole-sentence edit")
        let noReason = try GrammarIssue.details(
            [[NSGrammarRange: NSValue(range: detail), NSGrammarCorrections: ["is"]]], sentence: sentence, in: text)
        check(noReason.isEmpty, "a suggestion without an explanation cannot be applied")
        var unsafe = entry(detail)
        unsafe[NSGrammarCorrections] = ["is", "line\nbreak", "\u{0}", "is is"]
        let safe = try GrammarIssue.details([unsafe], sentence: sentence, in: text)
        check(safe.first?.corrections == ["is"], "no control characters, line changes or unchanged replacements")
        let overlap = NSRange(location: detail.location + 2, length: 2)
        let malformed: [[[String: Any]]] = [
            [entry(NSRange(location: NSNotFound, length: 1))],
            [entry(NSRange(location: sentence.length, length: 1))],
            [entry(NSRange(location: detail.location, length: Int.max))],
            [entry(NSRange(location: 3, length: 1))],
            [entry(NSRange(location: 6, length: 1))],
            [entry(detail), entry(overlap)]
        ]
        for invalid in malformed {
            check(
                (try? GrammarIssue.details(invalid, sentence: sentence, in: text)) == nil,
                "reject malformed, overlapping and split-character grammar detail ranges")
        }
        check(
            (try? GrammarIssue.details([entry(detail)], sentence: NSRange(location: 1, length: Int.max), in: text))
                == nil,
            "a malformed sentence cannot move detail offsets outside the submitted passage")
    }

    /// DS-20–22, DS-42, DS-70–74, DS-90, DS-97, DS-100, DS-107.
    @MainActor static func grammarChecks() throws {
        try grammarDetailChecks()
        let doc = TextDocument(), service = GrammarFixture()
        doc.spellingService = service
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer {
            service.resume()
            doc.close()
        }
        let tab = try requireValue(doc.presentation, "grammar tab")
        let parent = try requireValue(tab.hostWindow, "grammar workspace")
        defer { parent.attachedSheet?.cancelOperation(nil) }
        let editor = tab.activeEditor
        let prefix = "Cafe\u{301} 🌿.\r\n```\nThis is is a literal.\n```\r\n"
        let suffix = "\r" + service.second + "\n"
        let source = prefix + service.first + suffix
        editor.text = source
        editor.resetUndoHistory()
        editor.setSavePoint()
        doc.proofreading.set("en", in: nil)
        let firstStart = prefix.utf8.count
        doc.proofreading.set("en_GB", in: firstStart..<(firstStart + service.first.utf8.count))
        let command = NSMenuItem(
            title: "", action: #selector(EditorWindowController.checkGrammar(_:)), keyEquivalent: "")
        let stop = NSMenuItem(title: "", action: #selector(EditorWindowController.stopGrammar(_:)), keyEquivalent: "")
        try require(
            parent.makeFirstResponder(editor) && editor.setSelectionAnchor(6, caret: 0), "select backwards in source")
        let selection = editor.selectionSnapshot, revision = editor.revision
        let canUndo: UInt32 = 2174
        func unchanged() -> Bool {
            editor.revision == revision && editor.utf8Data == Data(source.utf8) && !editor.modified
                && sci(editor, canUndo) == 0 && doc.liveSpelling == nil
        }
        func review() throws -> GrammarSheet {
            try require(tab.validateMenuItem(command), "grammar available from Source")
            tab.checkGrammar(nil)
            return try GrammarSheet(parent)
        }
        func finished() throws {
            try require(
                spinUntil("grammar returns to Source") {
                    parent.attachedSheet == nil && tab.grammarTask == nil
                        && (parent.firstResponder as? NSView)?.isDescendant(of: editor) == true
                }, "review closed and keyboard focus restored")
        }
        try require(
            doc.liveSpelling == nil && !tab.validateMenuItem(stop), "grammar starts independently of live checking")
        let sheet = try review()
        check(
            !sheet.context.isEditable && sheet.context.string.contains(service.first)
                && sheet.context.string.contains(service.explanation) && sheet.choice.numberOfItems == 2
                && sheet.replace.isEnabled && sheet.next.isEnabled && !sheet.previous.isEnabled,
            "review shows original sentence, explanation and offered corrections")
        check(
            service.requests.allSatisfy { !$0.text.contains("literal") }
                && service.requests.contains { $0.text == service.first && $0.language == "en_GB" }
                && service.requests.contains { $0.text == service.second && $0.language == "en" },
            "grammar excludes fenced code and follows passage and document languages")
        check(
            sheet.position.stringValue.contains("Line 5,")
                && sheet.context.selectedRange() == NSRange(location: service.lead.utf16.count, length: 5),
            "identify the second identical target after Unicode")
        try sheet.inspect()
        sheet.next.performClick(nil)
        check(
            sheet.context.string.contains(service.second) && !sheet.replace.isEnabled && sheet.previous.isEnabled,
            "an explanation alone never offers an edit")
        sheet.previous.performClick(nil)
        check(sheet.context.string.contains(service.first) && sheet.replace.isEnabled, "return to the first issue")
        try sheet.escape()
        try finished()
        check(unchanged() && editor.selectionSnapshot == selection, "Escape preserves source, selection and Undo")
        editor.readOnly = true
        let locked = try review()
        check(!locked.replace.isEnabled && locked.next.isEnabled, "a read-only document can review without replacing")
        locked.cancel.performClick(nil)
        try finished()
        editor.readOnly = false

        service.requests.removeAll()
        service.unavailable = true
        tab.checkGrammar(nil)
        try finished()
        check(!service.requests.isEmpty && unchanged(), "unavailable grammar leaves the document unchanged")
        service.unavailable = false
        service.pauseNext = true
        tab.checkGrammar(nil)
        try require(spinUntil("grammar service paused") { service.pending != nil }, "grammar request started")
        try require(tab.validateMenuItem(stop) && !tab.validateMenuItem(command), "Stop available while checking")
        tab.stopGrammar(nil)
        service.resume()
        try require(spinUntil("cancelled grammar result") { service.replies == 1 }, "late completion delivered")
        try finished()
        check(unchanged() && editor.selectionSnapshot == selection, "Stop discards a late grammar result")
        service.requests.removeAll()
        service.pauseNext = true
        tab.checkGrammar(nil)
        try require(spinUntil("pending grammar request") { service.pending != nil }, "first grammar call suspended")
        doc.proofreading.set("en_GB", in: nil)
        service.resume()
        try finished()
        check(
            service.requests.count == 1 && service.replies == 2 && unchanged(),
            "a stale language stops further calls and cannot present old grammar results")
        doc.proofreading.set("en", in: nil)
        let lateLock = try review()
        editor.readOnly = true
        lateLock.replace.performClick(nil)
        try finished()
        check(unchanged() && editor.readOnly, "a new read-only lock prevents a reviewed correction")
        editor.readOnly = false

        let stale = try review()
        _ = editor.setSelectionAnchor(0, caret: 0)
        stale.replace.performClick(nil)
        try finished()
        check(unchanged() && editor.selectionCaret == 0, "changed selection cannot redirect a correction")

        let format = doc.format
        doc.format = FileFormat(encoding: .latin1)
        let options = service.corrections
        service.corrections = ["🌿"]
        let incompatible = try review()
        incompatible.replace.performClick(nil)
        try finished()
        check(editor.utf8Data == Data(source.utf8) && sci(editor, canUndo) == 0, "unencodable correction refused")
        doc.format = format
        service.corrections = options
        let chosen = try review()
        let alternative = try requireValue(
            chosen.choice.itemArray.first { $0.title == "was" }, "second grammar suggestion")
        chosen.choice.select(alternative)
        if let action = chosen.choice.action { _ = chosen.choice.sendAction(action, to: chosen.choice.target) }
        chosen.replace.performClick(nil)
        try finished()
        let changed = Data((prefix + service.lead + "was a sentence." + suffix).utf8)
        check(
            editor.utf8Data == changed && editor.modified && doc.isDocumentEdited && doc.liveSpelling == nil,
            "only the chosen correction is unsaved, preserving excluded code and mixed line endings")
        check(
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                && editor.utf8Data == Data(source.utf8) && sci(editor, canUndo) == 0 && !editor.modified,
            "one Undo restores exact grammar source and save point")
        check(
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "redo")) && editor.utf8Data == changed,
            "Redo replays only the reviewed grammar edit")
        _ = editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        _ = editor.setSelectionAnchor(0, caret: 0)
        let drift = try review()
        editor.text = source + "New content."
        _ = editor.setSelectionAnchor(0, caret: 0)
        drift.replace.performClick(nil)
        try finished()
        check(
            editor.utf8Data == Data((source + "New content.").utf8),
            "content drift with the same selection refuses correction")
        check(!service.unexpected, "grammar review never invokes spelling or dictionary actions")
    }
}
