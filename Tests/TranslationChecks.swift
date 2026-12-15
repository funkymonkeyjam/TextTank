// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func translationChecks(root: URL) throws {
        for (invalid, reason) in [
            ("", "empty"), ("\n \t", "whitespace"), ("a\0b", "null"),
            (String(repeating: "x", count: 16385), "over 16 KiB"),
            (String(repeating: "x\n", count: 129), "over 128 lines")
        ] {
            check((try? TranslationPassage(invalid)) == nil, "086 refuses " + reason)
        }
        let longest = String(repeating: String(repeating: "a", count: 126) + "\r\n", count: 128)
        let start = Date()
        let bounded = try TranslationPassage(longest)
        print("PERF 086 parse maximum passage ms=\(Date().timeIntervalSince(start) * 1000)")
        check(bounded.text.utf8.count == 16384, "086 accepts exact byte and line limits")
        let file = root.appendingPathComponent("Translation.txt")
        let original = "Hello\r\n\t世界\r\n \n"
        let result = "مرحبا\r\n\te\u{301} 🐈\r\n \n"
        let saved = Data(("LEFT" + original + "RIGHT").utf8)
        try saved.write(to: file)
        let doc = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(file), from: file)
        defer { doc.close() }
        let recovery = doc.recoveryID
        let pane = try requireValue(doc.presentation, "086 presentation")
        let parent = try requireValue(pane.hostWindow, "086 workspace")
        let editor = pane.activeEditor
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("untouched", forType: .string)
        let fixture = TranslationProvider(
            languages: { [.init(identifier: "en"), .init(identifier: "ar")] },
            run: { _, _, passage, progress in
                guard passage.text.utf8.elementsEqual(original.utf8) else { throw TranslationProblem.failed }
                return try await passage.translate(progress: progress) { input in
                    switch input {
                    case "Hello": return "مرحبا"
                    case "世界": return "e\u{301} 🐈"
                    default: throw TranslationProblem.failed
                    }
                }
            })
        func key(_ window: NSWindow, _ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws
            -> NSEvent
        {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code), "086 event")
        }
        func cycle(_ sheet: TranslationReview, _ names: [String], _ state: String) throws {
            let window = sheet.form.window
            func verify(_ name: String) throws {
                let focused = (window.firstResponder as? NSView)?.identifier?.rawValue
                try require(focused == "translation." + name, "086 \(state) focus \(name)")
            }
            try verify(names[0])
            let first = window.firstResponder
            for reverse in [false, true] {
                let order = reverse ? Array(names.dropFirst().reversed()) : Array(names.dropFirst())
                for name in order + [names[0]] {
                    window.sendEvent(try key(window, 48, "\t", reverse ? .shift : []))
                    try verify(name)
                }
            }
            check(window.firstResponder === first, "086 \(state) complete Tab and reverse Tab")
        }
        func escape(_ sheet: TranslationReview) throws {
            let window = sheet.form.window
            try require(window.performKeyEquivalent(with: try key(window, 53, "\u{1b}")), "086 Escape")
            try require(
                spinUntil("086 Source focus returns") {
                    parent.attachedSheet == nil && parent.firstResponder === editor.rotorTextView
                }, "086 dismissed to Source")
        }
        func present(_ provider: TranslationProvider, checkLoading: Bool = false) throws -> TranslationReview {
            pane.host.activate(pane, focus: false)
            parent.makeKeyAndOrderFront(nil)
            try require(parent.makeFirstResponder(editor.rotorTextView), "086 Source focused")
            try require(editor.setSelectionAnchor(4 + original.utf8.count, caret: 4), "086 reversed selection")
            try require(pane.canTranslateSelection, "086 selected Source is eligible")
            let sheet = try TranslationReview(pane, provider: provider, clipboard: { board })
            sheet.show(in: parent)
            if checkLoading { try cycle(sheet, ["cancel", "original", "output"], "loading") }
            try require(spinUntil("086 supported languages") { sheet.source.isEnabled }, "086 sheet ready")
            sheet.source.selectItem(withTitle: Locale.current.localizedString(forIdentifier: "en") ?? "en")
            sheet.destination.selectItem(withTitle: Locale.current.localizedString(forIdentifier: "ar") ?? "ar")
            sheet.changePair()
            return sheet
        }
        func button(_ sheet: TranslationReview, _ id: String) throws -> NSButton {
            let all = descendants(try requireValue(sheet.form.window.contentView, "086 controls"))
            return try requireValue(
                all.first { $0.identifier?.rawValue == "translation." + id } as? NSButton, "086 " + id)
        }
        func run(_ review: TranslationReview) throws {
            let copy = try button(review, "copy")
            let begin = Date()
            try button(review, "run").performClick(nil)
            try require(spinUntil("086 result") { copy.isEnabled }, "086 deterministic translation")
            print("PERF 086 fixture review ms=\(Date().timeIntervalSince(begin)*1000)")
        }
        func dismiss(_ review: TranslationReview) throws {
            review.form.close()
            try require(spinUntil("086 dismissal") { parent.attachedSheet == nil }, "086 dismissed")
        }
        defer { parent.attachedSheet?.cancelOperation(nil) }
        do {
            let sheet = try present(fixture, checkLoading: true)
            let window = sheet.form.window
            let input = try requireValue(sheet.original.documentView as? NSTextView, "086 input")
            let output = try requireValue(sheet.translated.documentView as? NSTextView, "086 output")
            check(input.string.utf8.elementsEqual(original.utf8) && output.string.isEmpty, "086 chosen passage only")
            check(!input.isEditable && !output.isEditable, "086 review is read-only")
            check(sheet.source.numberOfItems == 2 && sheet.destination.numberOfItems == 2, "086 both language menus")
            check(
                input.accessibilityLabel()?.contains(sheet.source.title) == true
                    && output.accessibilityLabel()?.contains(sheet.destination.title) == true,
                "086 accessible language names")
            check(!input.isSelectable && !output.isSelectable, "086 review prevents unguarded selection")
            try cycle(sheet, ["source", "original", "target", "run", "output", "cancel"], "ready")
            let replace = try button(sheet, "replace")
            check(!replace.isEnabled && replace.keyEquivalent.isEmpty, "086 no default replacement")
            try run(sheet)
            try cycle(
                sheet, ["output", "copy", "draft", "replace", "cancel", "source", "original", "target", "run"], "review"
            )
            check(output.string.utf8.elementsEqual(result.utf8), "086 right-to-left Unicode and mixed line endings")
            check(
                editor.utf8Data == saved && board.string(forType: .string) == "untouched",
                "086 review has no external effects")
            try recordReviewAppearances(window, as: "086-translation")
            try button(sheet, "copy").performClick(nil)
            check(
                board.string(forType: .string)?.utf8.elementsEqual(result.utf8) == true && editor.utf8Data == saved,
                "086 explicit Copy sends only the result")
            sheet.destination.selectItem(at: sheet.source.indexOfSelectedItem)
            sheet.changePair()
            let start = try button(sheet, "run")
            check(
                output.string.isEmpty && !replace.isEnabled && !start.isEnabled,
                "086 changing languages retires result and blocks identical pair")
            try escape(sheet)
            check(
                editor.selectionAnchor == 4 + original.utf8.count && editor.selectionCaret == 4,
                "086 cancelled review preserves reversed selection")
        }
        for (problem, label) in [
            (TranslationProblem.resources, "missing resources"), (.unsupported, "unsupported pair"),
            (.failed, "provider error")
        ] {
            let sheet = try present(
                TranslationProvider(languages: fixture.languages, run: { _, _, _, _ in throw problem }))
            sheet.start()
            try require(spinUntil("086 provider return") { sheet.source.isEnabled }, "086 provider completed")
            let copy = try button(sheet, "copy")
            check(
                sheet.status.stringValue == problem.localizedDescription && !copy.isEnabled && editor.utf8Data == saved,
                "086 " + label)
            try dismiss(sheet)
        }
        do {
            let sheet = try present(
                TranslationProvider(
                    languages: fixture.languages,
                    run: { _, _, passage, progress in
                        try await passage.translate(progress: progress) { _ in String(repeating: "x", count: 65537) }
                    }))
            sheet.start()
            try require(spinUntil("086 output refused") { sheet.source.isEnabled }, "086 provider finished")
            check(
                sheet.status.stringValue == TranslationProblem.failed.localizedDescription,
                "086 oversized output refused")
            try dismiss(sheet)
        }
        do {
            let sheet = try present(fixture)
            sheet.start()
            _ = editor.setSelectionAnchor(0, caret: 0)
            try require(
                spinUntil("086 stale result") { sheet.status.stringValue.contains("changed") },
                "086 rejects selection changed before result")
            try dismiss(sheet)
        }
        do {
            let sheet = try present(fixture)
            try run(sheet)
            _ = editor.setSelectionAnchor(0, caret: 0)
            let generation = board.changeCount
            let view = try requireValue(sheet.translated.documentView as? NSTextView, "086 stale output")
            view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
            check(
                view.writablePasteboardTypes.isEmpty && !view.writeSelection(to: board, type: .string)
                    && !view.writeSelection(to: board, types: [.string]) && board.changeCount == generation,
                "086 stale pane cannot export to a private clipboard even with programmatic selection")
            sheet.commit(.copy)
            sheet.commit(.replace)
            check(board.changeCount == generation && editor.utf8Data == saved, "086 checks again before committing")
            try dismiss(sheet)
        }
        do {
            let sheet = try present(fixture)
            sheet.start()
            try cycle(sheet, ["cancel", "original", "output"], "translating")
            try escape(sheet)
            check(editor.utf8Data == saved && !sheet.form.acceptsActions, "086 cancel during work retires the request")
        }
        do {
            let sheet = try present(fixture)
            try run(sheet)
            _ = editor.replaceSelection("X")
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            _ = editor.setSelectionAnchor(4 + original.utf8.count, caret: 4)
            sheet.commit(.replace)
            check(
                editor.utf8Data == saved && sheet.status.stringValue.contains("changed"),
                "086 revision invalid even after Undo")
            try dismiss(sheet)
        }
        do {
            editor.readOnly = true
            defer { editor.readOnly = false }
            let sheet = try present(fixture)
            try run(sheet)
            let replace = try button(sheet, "replace")
            check(!replace.isEnabled, "086 read-only review blocks replacement")
            try cycle(sheet, ["output", "copy", "draft", "cancel", "source", "original", "target", "run"], "read-only")
            let existing = NSDocumentController.shared.documents
            try button(sheet, "draft").performClick(nil)
            try dismiss(sheet)
            let draft = try requireValue(
                NSDocumentController.shared.documents.first { !existing.contains($0) } as? TextDocument,
                "086 new document")
            defer { draft.close() }
            check(
                draft.fileURL == nil && draft.recoveryID != recovery && draft.editor.utf8Data == Data(result.utf8)
                    && draft.isDocumentEdited, "086 new draft is independent and edited")
            check(editor.utf8Data == saved && doc.recoveryID == recovery, "086 draft preserves original document")
        }
        do {
            let sheet = try present(fixture)
            try run(sheet)
            try button(sheet, "replace").performClick(nil)
            try dismiss(sheet)
            let replaced = Data(("LEFT" + result + "RIGHT").utf8)
            check(
                editor.utf8Data == replaced && doc.recoveryID == recovery && doc.isDocumentEdited,
                "086 explicit replacement preserves surrounding bytes and recovery identity")
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(editor.utf8Data == saved, "086 one Undo restores exact bytes")
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "redo"))
            check(editor.utf8Data == replaced, "086 one Redo restores translation")
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            let disk = try Data(contentsOf: file)
            check(disk == saved && editor.utf8Data == saved, "086 saved bytes unchanged")
        }
        do {
            let oldFormat = doc.format
            defer { doc.format = oldFormat }
            doc.format = FileFormat(encoding: .latin1)
            let sheet = try present(fixture)
            try run(sheet)
            sheet.commit(.replace)
            check(
                editor.utf8Data == saved && sheet.status.stringValue.contains("encoding"),
                "086 incompatible encoding refuses the edit")
            try dismiss(sheet)
        }
    }
}
