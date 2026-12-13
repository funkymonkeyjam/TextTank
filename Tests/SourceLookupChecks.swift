// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func sourceLookupChecks() throws {
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "085 source")
        let editor = tab.activeEditor, prefix = "👩🏽‍💻 ", phrase = "un cafe\u{301}"
        let source = prefix + phrase + " outside\r\nprivate"
        let start = prefix.utf8.count, end = start + phrase.utf8.count
        editor.text = source
        editor.resetUndoHistory()
        editor.setSavePoint()
        let window = try requireValue(tab.hostWindow, "085 workspace")
        try require(
            window.makeFirstResponder(editor) && editor.setSelectionAnchor(end, caret: start), "085 reversed selection")
        let revision = editor.revision, selection = editor.selectionSnapshot
        let focus = window.firstResponder
        var terms: [String] = []
        tab.presentDefinition = { view, term, _ in
            check(editor === view, "085 originating editor")
            terms.append(term)
            return true
        }
        let item = try requireValue(editor.lookupAction?(end + 2), "085 pointer context")
        let keyboard = try requireValue(editor.lookupAction?(-1), "085 accessible menu")
        editor.readOnly = true
        tab.lookUpSource(nil)
        try require(NSApp.sendAction(keyboard.action!, to: keyboard.target, from: keyboard), "085 accessible action")
        try require(NSApp.sendAction(item.action!, to: item.target, from: item), "085 pointer action")
        check(
            terms.map { Data($0.utf8) } == [phrase, phrase, "outside"].map { Data($0.utf8) },
            "085 lookup passes only exact term and clicking outside ignores unrelated selection")
        check(
            editor.selectionSnapshot == selection && window.firstResponder === focus && !editor.modified
                && editor.revision == revision && editor.text.utf8.elementsEqual(source.utf8) && sci(editor, 2174) == 0,
            "085 preserves focus, caret, text, saved state and Undo")
        editor.readOnly = false
        _ = editor.setSelectionAnchor(start, caret: start)
        tab.lookUpSource(item)
        check(!tab.validateMenuItem(keyboard) && terms.count == 3, "085 refuse moved selection")
        let caret = try requireValue(editor.lookupAction?(-1), "085 word at caret")
        tab.lookUpSource(caret)
        check(terms.last == "un" && editor.selectionCaret == start, "085 keyboard uses actual caret")
        _ = editor.replaceSelection("A")
        _ = editor.setSelectionAnchor(start, caret: start)
        tab.lookUpSource(caret)
        check(!tab.validateMenuItem(caret) && terms.count == 4, "085 stale revision at same point")
        tab.clone(nil)
        let clone = tab.activeEditor
        try require(clone !== editor, "085 clone")
        try require(
            clone.setSelectionAnchor(start, caret: end + 1), "085 include complete combining mark after insertion")
        let cloneMenu = try requireValue(clone.lookupAction?(-1), "085 clone action")
        try require(window.makeFirstResponder(editor), "085 switch views")
        tab.lookUpSource(cloneMenu)
        check(!tab.validateMenuItem(cloneMenu) && terms.count == 4, "085 stale clone target")
        tab.closeSplit(nil)
        _ = editor.setSelectionRanges([
            TTSelectionRange(anchor: 0, caret: start), TTSelectionRange(anchor: end + 2, caret: end + 3)
        ])
        tab.lookUpSource(nil)
        check(terms.count == 4 && editor.lookupAction?(start) == nil, "085 no dispatch for multiple selections")
        editor.text = String(repeating: "word ", count: 3270) + "anchor"
        let hit = editor.byteLength - 3
        try require(
            editor.setSelectionAnchor(hit, caret: hit) && editor.selectionCount == 1,
            "085 a single caret after multiselection")
        let t = ProcessInfo.processInfo.systemUptime
        check(editor.lookupText(at: hit) == "anchor", "085 eligible long line resolves the last word")
        print("085 final word in 16 KiB ms", (ProcessInfo.processInfo.systemUptime - t) * 1000)
        let began = ProcessInfo.processInfo.systemUptime
        editor.text = String(repeating: "a", count: 2000000)
        _ = editor.setSelectionAnchor(900000, caret: 900000)
        let before = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { if editor.lookupText(at: -1) != nil { check(false, "085 must bound long lines") } }
        print(
            "085 long line 100 refusals ms", (ProcessInfo.processInfo.systemUptime - before) * 1000, "with setup ms",
            (ProcessInfo.processInfo.systemUptime - began) * 1000)
    }
}

extension DocumentChecks {
    @MainActor static func invisibleCharacterChecks() throws {
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "137 source")
        let parent = try requireValue(tab.hostWindow, "137 workspace")
        defer { parent.attachedSheet?.cancelOperation(nil) }
        let toggle = item(#selector(EditorWindowController.toggleInvisibleCharacters(_:)))
        let inspect = item(#selector(EditorWindowController.inspectInvisibleCharacters(_:)))
        let editor = tab.activeEditor
        let source = "é\u{00A0}x\r\n👩‍💻\u{2067}א\u{2069}"
        try require(editor.loadDocumentText(source) && parent.makeFirstResponder(editor), "137 loaded source focused")
        try require(editor.setSelectionAnchor(source.utf8.count, caret: 0), "137 reversed selection")
        editor.readOnly = true
        let revision = editor.revision, selection = editor.selectionSnapshot
        let firstLine = editor.firstVisibleLine, x = editor.horizontalScrollOffset
        let focus = parent.firstResponder
        try require(
            !editor.showsInvisibleCharacters && tab.validateMenuItem(toggle) && toggle.state == .off
                && tab.validateMenuItem(inspect), "137 independent opt-in and inspection for read-only text")
        let report = editor.visibleInvisibleCharacters()
        check(
            !report.partial && report.items.map(\.byteOffset) == [2, 11, 18, 23]
                && report.items.map(\.lineNumber) == [1, 2, 2, 2] && report.items.map(\.kind) == [2, 3, 1, 1]
                && report.items.map(\.scalarValue) == [0xA0, 0x200D, 0x2067, 0x2069],
            "137 exact UTF-8 offsets across CRLF, a joining emoji and a bidirectional isolate")
        // This process has no key window. Supply its responder explicitly, leaving the palette's
        // validation, identity check and AppKit action dispatch intact.
        let menu = NSMenu()
        toggle.title = "Invisible Characters"
        inspect.title = "Inspect Invisible Characters…"
        for command in [toggle, inspect] {
            command.target = tab
            menu.addItem(command)
        }
        let palette = CommandDiscovery()
        let rows = palette.commands(in: menu)
        let toggleRow = try requireValue(rows.first { $0.item === toggle && $0.row.enabled }, "137 toggle row")
        let inspectRow = try requireValue(rows.first { $0.item === inspect && $0.row.enabled }, "137 inspect row")
        try require(palette.perform(toggleRow, in: menu), "137 palette toggles marks")
        check(
            editor.showsInvisibleCharacters && tab.validateMenuItem(toggle) && toggle.state == .on
                && parent.firstResponder === focus, "137 checkmark and focus")
        try require(palette.perform(inspectRow, in: menu), "137 palette inspects this view")
        try require(
            spinUntil("137 report") { parent.attachedSheet?.identifier?.rawValue == "invisible.report" },
            "137 report sheet")
        let sheet = try requireValue(parent.attachedSheet, "137 sheet")
        let content = try requireValue(sheet.contentView, "137 content")
        let views = descendants(content)
        let results = try requireValue(
            views.first { $0.identifier?.rawValue == "invisible.results" } as? NSTextView, "137 list")
        let done = try requireValue(
            views.first { $0.identifier?.rawValue == "invisible.done" } as? NSButton, "137 Done")
        check(
            sheet.firstResponder === results && results.isSelectable && !results.isEditable
                && results.accessibilityLabel()?.isEmpty == false && done.accessibilityLabel()?.isEmpty == false
                && !tab.validateMenuItem(toggle) && !tab.validateMenuItem(inspect),
            "137 accessible read-only list has focus and prevents nested inspection")
        check(
            results.string.components(separatedBy: "\n") == [
                "Line 1 · UTF-8 byte 2 · U+00A0 NO-BREAK SPACE · Rectangle",
                "Line 2 · UTF-8 byte 11 · U+200D ZERO WIDTH JOINER · Diamond",
                "Line 2 · UTF-8 byte 18 · U+2067 RIGHT-TO-LEFT ISOLATE · Triangle",
                "Line 2 · UTF-8 byte 23 · U+2069 POP DIRECTIONAL ISOLATE · Triangle"
            ], "137 list shows exact location, Unicode name and marker without echoed passage")
        sheet.setContentSize(sheet.contentMinSize)
        content.layoutSubtreeIfNeeded()
        check(
            !results.visibleRect.isEmpty && !done.visibleRect.isEmpty
                && content.bounds.contains(done.convert(done.bounds, to: content)),
            "137 results and Done available at minimum size")
        try recordReviewAppearances(sheet, as: "invisible-characters")
        func key(_ code: UInt16, _ chars: String) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: sheet.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code), "137 key")
        }
        sheet.sendEvent(try key(48, "\t"))
        check(sheet.firstResponder === done, "137 keyboard reaches Done")
        sheet.sendEvent(try key(48, "\t"))
        check(sheet.firstResponder === results, "137 keyboard returns to selectable text")
        let escape = try key(53, "\u{1b}")
        try require(done.keyEquivalent == "\u{1b}" && sheet.performKeyEquivalent(with: escape), "137 Escape")
        try require(
            spinUntil("137 focus restored") { parent.attachedSheet == nil && parent.firstResponder === focus },
            "137 focus restored")
        check(
            editor.revision == revision && editor.selectionSnapshot == selection && editor.firstVisibleLine == firstLine
                && editor.horizontalScrollOffset == x && editor.readOnly && !editor.modified && sci(editor, 2174) == 0
                && editor.checkedUTF8Data == Data(source.utf8),
            "137 focus round trip preserves view, exact bytes, Undo and save state")
        editor.readOnly = false
        tab.clone(nil)
        let other = tab.activeEditor
        try require(
            other !== editor && tab.validateMenuItem(toggle) && toggle.state == .off && !other.showsInvisibleCharacters,
            "137 split view starts with its own default")
        try require(other.setSelectionAnchor(source.utf8.count, caret: 0), "137 clone has the same selection")
        check(
            !palette.perform(toggleRow, in: menu) && !palette.perform(inspectRow, in: menu)
                && !other.showsInvisibleCharacters && parent.attachedSheet == nil,
            "137 palette cannot redirect either original command to the other pane at the same selection")
        try require(NSApp.sendAction(toggle.action!, to: tab, from: toggle), "137 menu toggles the clone")
        try require(parent.makeFirstResponder(editor), "137 back to original")
        tab.toggleInvisibleCharacters(nil)
        check(!editor.showsInvisibleCharacters && other.showsInvisibleCharacters, "137 independent split views")
        tab.closeSplit(nil)
        let client = try requireValue(parent.firstResponder as? NSTextInputClient, "137 input")
        let current = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("雪", selectedRange: NSRange(location: 1, length: 0), replacementRange: current)
        try require(client.hasMarkedText(), "137 composition active")
        tab.toggleInvisibleCharacters(nil)
        tab.inspectInvisibleCharacters(nil)
        check(
            !tab.validateMenuItem(toggle) && !tab.validateMenuItem(inspect)
                && !editor.showsInvisibleCharacters && parent.attachedSheet == nil && client.hasMarkedText(),
            "137 marked text blocks validation and direct dispatch")
        client.insertText("雪", replacementRange: current)
        check(tab.validateMenuItem(inspect), "137 commit enables inspection")
        // Four short lines reach the count limit independently of the layout limit.
        editor.text = String(repeating: String(repeating: "\u{200B}", count: 75) + "\n", count: 4)
        let dense = editor.visibleInvisibleCharacters()
        check(dense.partial && dense.items.count == 256, "137 report marks dense results partial")
        editor.text = String(repeating: "\u{200B}", count: 300)
        let limited = editor.visibleInvisibleCharacters()
        check(
            limited.partial && !limited.items.isEmpty && limited.items.count < 256,
            "137 cumulative layout work can stop a single dense line before the count limit")
    }
}
