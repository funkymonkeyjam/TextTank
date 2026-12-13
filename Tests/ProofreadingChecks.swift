// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// No dictionary reads or writes, including when a sheet asks for available languages.
@MainActor private final class ProofreadingFixture: SpellingService {
    var proofreadingLanguages = ["en", "fr"]
    var requests: [(text: String, language: String?)] = []
    var suspendNext = false
    var returnEmpty = false
    var pending: CheckedContinuation<Void, Never>?

    func check(_ text: String, from byte: Int) async throws -> SpellingIssue? {
        try await check(text, from: byte, language: nil)
    }

    func check(_ text: String, from byte: Int, language: String?) async throws -> SpellingIssue? {
        requests.append((text, language))
        guard suspendNext else { return nil }
        suspendNext = false
        await withCheckedContinuation { pending = $0 }
        if returnEmpty { return nil }
        return SpellingIssue(range: 0..<4, word: "wrng", suggestions: ["wrong"])
    }

    var unexpectedDictionaryAccess = false
    func learn(_ word: String) { unexpectedDictionaryAccess = true }
    func ignore(_ word: String) { unexpectedDictionaryAccess = true }
}

@MainActor private struct ProofreadingSheet {
    let window: NSWindow
    let document: NSPopUpButton
    let passage: NSPopUpButton
    let apply: NSButton
    let cancel: NSButton

    init(_ parent: NSWindow) throws {
        try require(
            spinUntil("proofreading language sheet") {
                parent.attachedSheet?.identifier?.rawValue == "proof.language"
            }, "proofreading has its own sheet")
        window = try requireValue(parent.attachedSheet, "proofreading window")
        let views = DocumentChecks.descendants(try requireValue(window.contentView, "proofreading controls"))
        func item<T: NSView>(_ name: String) throws -> T {
            try requireValue(views.first { $0.identifier?.rawValue == "proof." + name } as? T, name)
        }
        document = try item("document")
        passage = try item("passage")
        apply = try item("apply")
        cancel = try item("cancel")
    }

    var validationMessage: String? {
        guard let form = FormPanel.visible.first(where: { $0.window === window }),
            !form.validation.isHidden, !form.validation.stringValue.isEmpty
        else { return nil }
        return form.validation.stringValue
    }

    func choose(_ id: String, in popup: NSPopUpButton) throws {
        let choice = try requireValue(
            popup.itemArray.first { $0.representedObject as? String == id }, "language choice " + id)
        try require(popup.isEnabled && choice.isEnabled, "language available")
        popup.select(choice)
        if let action = popup.action { _ = popup.sendAction(action, to: popup.target) }
    }

    func inspect() throws {
        let content = try requireValue(window.contentView, "proofreading sheet content")
        let controls: [NSView] = [document, passage, apply, cancel]
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "named language controls")
        let original = window.appearance
        defer { window.appearance = original }
        window.setContentSize(window.contentMinSize)
        for (appearance, name) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            window.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            check(
                controls.allSatisfy {
                    !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
                        && content.bounds.contains($0.convert($0.bounds, to: content))
                }, "proofreading controls fit at minimum size in \(name)")
            if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                content.displayIfNeeded()
                let bitmap = try requireValue(
                    content.bitmapImageRepForCachingDisplay(in: content.bounds), "language sheet bitmap")
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "language sheet PNG")
                try png.write(to: directory.appendingPathComponent("proofreading-" + name + ".png"), options: .atomic)
            }
        }
    }

    func escape() throws {
        let key = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
            ),
            "language sheet Escape")
        try require(
            cancel.keyEquivalent == "\u{1b}" && window.performKeyEquivalent(with: key),
            "Escape invokes Cancel")
    }
}

extension DocumentChecks {
    @MainActor static func proofreadingChecks() throws {
        let canUndo: UInt32 = 2174
        let doc = TextDocument(), service = ProofreadingFixture()
        doc.spellingService = service
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "proofreading tab")
        let parent = try requireValue(tab.hostWindow, "proofreading workspace")
        defer {
            service.pending?.resume()
            parent.attachedSheet?.cancelOperation(nil)
        }
        let editor = tab.activeEditor
        let prefix = "wrng 🌿\r\n", french = "De\u{301}but de la phrase", suffix = "\rשלום\n"
        let source = prefix + french + suffix
        let start = prefix.utf8.count, end = start + french.utf8.count
        editor.text = source
        editor.resetUndoHistory()
        editor.setSavePoint()
        let syntax = doc.languageIdentifier, revision = editor.revision
        try require(
            parent.makeFirstResponder(editor) && editor.setSelectionAnchor(end, caret: start), "reverse passage")
        let selection = editor.selectionSnapshot, initial = doc.proofreading.generation

        func show() throws -> ProofreadingSheet {
            tab.chooseProofreadingLanguage(nil)
            return try ProofreadingSheet(parent)
        }
        func dismissed() throws {
            try require(
                spinUntil("close language sheet") {
                    parent.attachedSheet == nil && (parent.firstResponder as? NSView)?.isDescendant(of: editor) == true
                }, "keyboard focus returns to Source")
        }
        let cancelled = try show()
        try cancelled.choose("auto", in: cancelled.document)
        try cancelled.choose("fr", in: cancelled.passage)
        try cancelled.inspect()
        try cancelled.escape()
        try dismissed()
        check(
            doc.proofreading.generation == initial && doc.proofreading.language == nil
                && editor.selectionSnapshot == selection, "cancel leaves document and selection unchanged")

        let unavailable = try show()
        try unavailable.choose("fr", in: unavailable.document)
        service.proofreadingLanguages = ["en"]
        unavailable.apply.performClick(nil)
        check(
            parent.attachedSheet === unavailable.window && doc.proofreading.generation == initial
                && unavailable.validationMessage != nil
                && unavailable.validationMessage != FormFailure.documentChanged.localizedDescription,
            "a newly unavailable language leaves the choice open without changing the document")
        try unavailable.escape()
        try dismissed()
        service.proofreadingLanguages = ["en", "fr"]

        _ = editor.setSelectionAnchor(start, caret: start + 2)
        let partial = try show()
        try partial.choose("fr", in: partial.passage)
        partial.apply.performClick(nil)
        check(
            partial.validationMessage != nil && doc.proofreading.generation == initial,
            "a selection inside a combining sequence cannot become a passage")
        try partial.escape()
        try dismissed()
        _ = editor.setSelectionAnchor(end, caret: start)
        let stale = try show()
        try stale.choose("fr", in: stale.passage)
        _ = editor.setSelectionAnchor(start, caret: end)
        stale.apply.performClick(nil)
        check(
            parent.attachedSheet === stale.window
                && stale.validationMessage == FormFailure.documentChanged.localizedDescription,
            "stale passage explains the change and keeps the sheet available for cancellation")
        try stale.escape()
        try dismissed()
        check(doc.proofreading.generation == initial, "reversing a captured selection invalidates a pending choice")
        _ = editor.setSelectionAnchor(end, caret: start)
        editor.readOnly = true
        let chosen = try show()
        try chosen.choose("en", in: chosen.document)
        try chosen.choose("fr", in: chosen.passage)
        chosen.apply.performClick(nil)
        try dismissed()
        let scope = 0..<editor.byteLength
        let runs = doc.proofreading.runs(in: scope)
        check(
            runs.map(\.range) == [0..<start, start..<end, end..<scope.upperBound]
                && runs.map(\.language) == ["en", "fr", "en"], "language exceptions preserve exact byte boundaries")
        check(
            editor.selectionSnapshot == selection && editor.readOnly && doc.languageIdentifier == syntax
                && editor.revision == revision && !editor.modified && same(editor.text, source)
                && sci(editor, canUndo) == 0,
            "language changes on read-only source preserve syntax, bytes, Undo and direction")
        editor.readOnly = false

        service.proofreadingLanguages = ["fr"]
        _ = editor.setSelectionAnchor(0, caret: end)
        let mixed = try show()
        try mixed.choose("fr", in: mixed.document)
        mixed.apply.performClick(nil)
        try dismissed()
        check(
            doc.proofreading.passages.map(\.range) == [start..<end],
            "restoring an unavailable document choice preserves overlapping passage exceptions")
        service.proofreadingLanguages = ["en", "fr"]
        doc.proofreading.set("en", in: nil)
        _ = editor.setSelectionAnchor(end, caret: start)
        var independent = doc.proofreading
        _ = independent.set("auto", in: 0..<4)
        check(
            independent.runs(in: 1..<end).map(\.language) == ["auto", "en", "fr"],
            "a clipped scope keeps separate overrides")
        _ = independent.set("fr", in: 2..<end)
        check(
            independent.runs(in: scope).map(\.range) == [0..<2, 2..<end, end..<scope.upperBound],
            "a new overlapping override removes all touched exceptions")
        _ = independent.set(nil, in: start..<end)
        check(independent.runs(in: scope).map(\.language) == ["en"], "clear passage restores the document language")

        var bounded = Proofreading()
        for index in 0..<64 {
            try require(bounded.set("fr", in: index..<(index + 1)), "add a distinct passage")
        }
        let full = bounded.generation
        check(
            !bounded.set("auto", in: 64..<65) && !bounded.set("fr", in: 0..<0)
                && bounded.generation == full && bounded.passages.count == 64,
            "invalid or excessive passages fail without evicting earlier choices")

        tab.clone(nil)
        let clone = try requireValue(tab.secondary, "clone sharing proofreading settings")
        try require(parent.makeFirstResponder(clone) && tab.activeEditor === clone, "focus the clone")
        _ = clone.setSelectionAnchor(end, caret: start)
        tab.checkSelectionSpelling(nil)
        try require(spinUntil("check one passage") { !tab.spellingInProgress }, "passage check completes")
        check(
            service.requests.count == 1 && service.requests.first?.language == "fr"
                && service.requests.first?.text.utf8.elementsEqual(french.utf8) == true,
            "the clone checks only the exact French passage")
        service.requests.removeAll()
        tab.checkDocumentSpelling(nil)
        try require(spinUntil("check all languages") { !tab.spellingInProgress }, "document check completes")
        check(
            service.requests.map(\.language) == ["en", "fr", "en"]
                && service.requests.map { Data($0.text.utf8) } == [prefix, french, suffix].map { Data($0.utf8) },
            "check language boundaries follow source order without joining passages")
        service.requests.removeAll()
        service.returnEmpty = true
        service.suspendNext = true
        tab.checkDocumentSpelling(nil)
        try require(spinUntil("stale first run") { service.pending != nil }, "first run suspended")
        let empty = try requireValue(service.pending, "first run")
        service.pending = nil
        doc.proofreading.set("fr", in: nil)
        empty.resume()
        try require(spinUntil("stale nil reply") { !tab.spellingInProgress }, "stale run stopped")
        check(service.requests.count == 1, "a new policy stops dispatching further stale passages")
        service.returnEmpty = false
        let cloneSelection = clone.selectionSnapshot
        service.suspendNext = true
        tab.checkDocumentSpelling(nil)
        try require(spinUntil("pending language check") { service.pending != nil }, "service suspended")
        let pending = try requireValue(service.pending, "pending issue")
        service.pending = nil
        _ = doc.proofreading.set("auto", in: nil)
        pending.resume()
        try require(
            spinUntil("late spelling response") { !tab.spellingInProgress || parent.attachedSheet != nil },
            "late spelling response processed")
        try require(
            parent.attachedSheet == nil && editor.selectionSnapshot == selection
                && clone.selectionSnapshot == cloneSelection
                && editor.revision == revision, "a superseded language cannot select or present a stale issue")
        _ = clone.setSelectionAnchor(0, caret: 0)
        try require(clone.replaceSelection("!"), "ordinary edit from clone")
        check(
            doc.proofreading.runs(in: 0..<editor.byteLength).map(\.language) == ["auto"],
            "a shared text edit retires all passage offsets but preserves the document choice")
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            same(editor.text, source) && !editor.modified && sci(editor, canUndo) == 0
                && doc.proofreading.runs(in: scope).map(\.language) == ["auto"],
            "one Undo restores exact source and cannot revive stale exceptions")
        check(!service.unexpectedDictionaryAccess, "language choices never change dictionaries")
        tab.closeSplit(nil)
        _ = editor.setSelectionAnchor(0, caret: 0)
        try require(editor.replaceSelection("A"), "prepare an edited document")
        doc.proofreading.set("fr", in: 0..<1)
        editor.setSavePoint()
        check(doc.proofreading.passages.map(\.range) == [0..<1], "saving unchanged bytes preserves passage choices")
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            doc.proofreading.passages.isEmpty && same(editor.text, source), "Undo is a text change and expires passages"
        )
    }
}
