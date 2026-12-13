// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankRuntime

/// Query the real AppKit delegate on the editor's accessible text view. No VoiceOver process required.
private typealias AXRotor = NSAccessibilityCustomRotor
private typealias AXResult = NSAccessibilityCustomRotor.ItemResult

@MainActor private func searchRotor(
    _ rotor: AXRotor, after item: AXResult? = nil, previous: Bool = false, filter: String = ""
) -> AXResult? {
    let parameters = AXRotor.SearchParameters()
    parameters.currentItem = item
    parameters.searchDirection = previous ? .previous : .next
    parameters.filterString = filter
    return rotor.itemSearchDelegate?.rotor(rotor, resultFor: parameters)
}

@MainActor private func nativeRotors(_ view: NSView) throws -> [AXRotor] {
    let rotors: [AXRotor]? = view.accessibilityCustomRotors()
    let list = try requireValue(rotors, "097 native custom rotors")
    try require(
        list.count == 5 && list.filter { $0.type == .heading }.count == 1
            && Set(list.filter { $0.type == .custom }.map(\.label))
                == Set(["Bookmarks", "Changes", "Diagnostics", "Symbols"]),
        "097 one system Headings rotor and four named rotors")
    return list
}

extension DocumentChecks {
    @MainActor static func sourceRotorChecks() throws {
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { if !doc.isClosed { doc.close() } }
        let tab = try requireValue(doc.presentation, "097 source pane")
        let window = try requireValue(tab.hostWindow, "097 workspace")
        let editor = tab.activeEditor, textView = editor.rotorTextView
        try require(window.makeFirstResponder(editor) && window.firstResponder === textView, "097 actual text focus")
        let list = try nativeRotors(textView)
        let marks = try requireValue(list.first { $0.type == .custom && $0.label == "Bookmarks" }, "097 bookmarks")
        let changes = try requireValue(list.first { $0.type == .custom && $0.label == "Changes" }, "097 changes")
        let headings = try requireValue(list.first { $0.type == .heading }, "097 headings")
        let symbols = try requireValue(list.first { $0.type == .custom && $0.label == "Symbols" }, "097 symbols")
        let diagnostics = try requireValue(
            list.first { $0.type == .custom && $0.label == "Diagnostics" }, "097 diagnostics")
        check(searchRotor(diagnostics) == nil && doc.languageDocument == nil, "097 no implicit language server")
        let first = "Cafe\u{301} 🌲", second = "שלום Orchid", last = "Final"
        let source = "👩🏽‍💻\r\n" + first + "\r\nplain\n" + second + "\r" + last
        try require(editor.loadDocumentText(source) && editor.setBookmarks([1, 3, 4]), "097 Unicode bookmark fixture")
        try require(editor.setSelectionAnchor(source.utf8.count, caret: 0), "097 reversed selection")
        let revision = editor.revision, selection = editor.selectionSnapshot, viewport = editor.firstVisibleLine
        editor.readOnly = true
        let one = try requireValue(searchRotor(marks), "097 first bookmark")
        let two = try requireValue(searchRotor(marks, after: one), "097 next bookmark")
        let three = try requireValue(searchRotor(marks, previous: true), "097 last bookmark")
        for (item, line) in [(one, first), (two, second), (three, last)] {
            let expected = (source as NSString).range(of: line)
            check(
                item.targetElement as? NSView === textView && item.targetRange == expected
                    && item.customLabel?.isEmpty == false
                    && textView.accessibilityString(for: expected)?.utf8.elementsEqual(line.utf8) == true,
                "097 UTF-16 text element target excludes line ending at \(expected.location)")
        }
        check(
            searchRotor(marks, after: one, previous: true) == nil && searchRotor(marks, after: three) == nil,
            "097 navigation stops at both ends")
        check(
            searchRotor(marks, after: three, previous: true)?.targetRange == two.targetRange
                && searchRotor(marks, after: one)?.targetRange == two.targetRange,
            "097 retained results navigate in either direction")
        check(
            searchRotor(marks, filter: "lINe 4")?.targetRange == two.targetRange
                && searchRotor(marks, filter: "absent") == nil, "097 type-ahead filters current bookmark labels")
        check(
            editor.revision == revision && editor.selectionSnapshot == selection && editor.firstVisibleLine == viewport
                && editor.readOnly && !editor.modified && sci(editor, 2174) == 0 && window.firstResponder === textView
                && editor.text.utf8.elementsEqual(source.utf8),
            "097 queries leave focus, selection, viewport, bytes and Undo alone")
        editor.readOnly = false
        try require(
            editor.setBookmarks([1, 2, 4]) && editor.revision == revision, "097 replace a marker without editing")
        check(
            searchRotor(marks, after: two) == nil && searchRotor(marks, filter: "Line 4") == nil
                && searchRotor(marks, filter: "Line 3")?.targetRange == (source as NSString).range(of: "plain"),
            "097 same-revision stale bookmark is refused and the new one is searchable")
        let changedItem = try requireValue(searchRotor(marks), "097 prior bookmark identity")
        changedItem.targetRange = NSRange(location: 0, length: 1)
        check(searchRotor(marks, after: changedItem) == nil, "097 refuse a changed native result range")
        let live = try requireValue(searchRotor(marks), "097 current bookmark")
        try require(window.makeFirstResponder(nil), "097 move focus away")
        check(searchRotor(marks) == nil, "097 a last-used editor cannot answer without focus")
        try require(window.makeFirstResponder(editor), "097 restore source focus")
        tab.clone(nil)
        let clone = tab.activeEditor
        try require(clone !== editor && window.makeFirstResponder(clone), "097 split focus")
        let other = try requireValue(
            try nativeRotors(clone.rotorTextView).first { $0.type == .custom && $0.label == "Bookmarks" },
            "097 clone bookmarks")
        check(
            other !== marks && searchRotor(marks) == nil && searchRotor(other, after: live) == nil,
            "097 reject an inactive view and a foreign result at the same document range")
        let cloneItem = try requireValue(searchRotor(other), "097 clone result")
        check(
            cloneItem.targetElement as? NSView === clone.rotorTextView && cloneItem.targetRange == live.targetRange,
            "097 shared bookmarks target the correct text view")
        tab.closeSplit(nil)
        try require(window.makeFirstResponder(editor), "097 restored primary focus")
        check(searchRotor(other) == nil && searchRotor(marks, after: cloneItem) == nil, "097 retired view stays inert")

        try require(editor.loadDocumentText("🌲\r\n") && editor.setBookmarks([1]), "097 empty final line")
        check(
            searchRotor(marks)?.targetRange == NSRange(location: 4, length: 0),
            "097 empty final bookmark is a caret range")
        let longRow = String(repeating: "cafe\u{301} ", count: 180)
        let wrapped = "start\r\n" + longRow + "\nend"
        let oldWrap = editor.wrap
        editor.wrap = true
        try require(editor.loadDocumentText(wrapped) && editor.setBookmarks([1]), "097 wrapped line")
        let full = (wrapped as NSString).range(of: longRow)
        check(searchRotor(marks)?.targetRange == full, "097 wrap keeps the physical target")
        let hiddenSelection = editor.selectionSnapshot
        _ = sci(editor, 2227, 1, 1) // SCI_HIDELINES
        check(
            sci(editor, 2228, 1) == 0 && searchRotor(marks)?.targetRange == full
                && sci(editor, 2228, 1) == 0 && editor.selectionSnapshot == hiddenSelection,
            "097 hidden line stays hidden while searching")
        _ = sci(editor, 2226, 1, 1) // SCI_SHOWLINES
        editor.wrap = oldWrap
        check(
            RotorIndex.displayName(String(repeating: "a", count: 511) + "🌲").utf8.count == 514,
            "097 bounded label preserves complete characters")
        let base = "🌲\r\nblue\nlast"
        editor.stopChangeTracking()
        try require(editor.loadDocumentText(base), "097 change bars fixture")
        check(searchRotor(changes) == nil && !editor.changeTrackingActive, "097 queries never enable tracking")
        editor.changeBarsVisible = true
        let start = "🌲\r\n".utf8.count
        try require(
            editor.changeTrackingActive && editor.setSelectionAnchor(start, caret: start)
                && editor.replaceSelection("é")
                && editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength)
                && editor.replaceSelection("!"), "097 two tracked edits")
        let changed = try requireValue(searchRotor(changes), "097 first change")
        let current = editor.text as NSString
        let undo = sci(editor, 2174)
        check(
            changed.targetRange == current.range(of: "éblue")
                && searchRotor(changes, after: changed)?.targetRange == current.range(of: "last!")
                && searchRotor(changes, previous: true)?.targetRange == current.range(of: "last!"),
            "097 local change bars are ordered UTF-16 line targets")
        let beforeSave = editor.revision
        editor.setSavePoint()
        check(
            editor.revision == beforeSave && searchRotor(changes)?.targetRange == changed.targetRange
                && sci(editor, 2174) == undo && undo != 0, "097 saved marks stay navigable without losing Undo")
        editor.changeBarsVisible = false
        check(searchRotor(changes) == nil, "097 hidden change bars have no targets")
        editor.stopChangeTracking()

        let markdown = "🌲\n\n# Repeat\n\n```\n# Hidden\n```\n\n## Repeat\n"
        editor.text = markdown
        try require(doc.applyLanguage("markdown", using: EditorServices.current?.languages), "097 Markdown syntax")
        try require(spinUntil("097 current headings") { doc.structureMap != nil }, "097 current Markdown tree")
        let heading = try requireValue(searchRotor(headings), "097 first heading")
        let repeated = try requireValue(searchRotor(headings, after: heading), "097 duplicate heading")
        check(
            heading.targetRange == (markdown as NSString).range(of: "Repeat")
                && repeated.targetRange == (markdown as NSString).range(of: "Repeat", options: .backwards)
                && searchRotor(headings, after: repeated) == nil && searchRotor(headings, filter: "Hidden") == nil,
            "097 distinguish equal heading names and exclude fenced text")
        try require(editor.setSelectionAnchor(0, caret: 0) && editor.replaceSelection("a"), "097 invalidate headings")
        check(
            searchRotor(headings, after: heading) == nil && searchRotor(headings) == nil,
            "097 no query of an obsolete syntax tree")
        let code = "# 🌲\nclass Outer:\n    def alpha(self):\n        pass\n\ndef beta():\n    pass\n"
        editor.text = code
        try require(doc.applyLanguage("python", using: EditorServices.current?.languages), "097 Python syntax")
        try require(spinUntil("097 current symbols") { doc.structureMap != nil }, "097 current Python tree")
        let outer = try requireValue(searchRotor(symbols), "097 first symbol")
        check(
            outer.targetRange == (code as NSString).range(of: "Outer"),
            "097 include class names outside callable navigation")
        let symbol = try requireValue(searchRotor(symbols, after: outer), "097 method")
        check(
            symbol.targetRange == (code as NSString).range(of: "alpha")
                && searchRotor(symbols, after: symbol)?.targetRange == (code as NSString).range(of: "beta")
                && searchRotor(symbols, after: heading) == nil && searchRotor(headings) == nil,
            "097 only current symbol names in source order")
        doc.usePlainTextLanguage()
        check(searchRotor(symbols) == nil, "097 clearing the language releases symbol navigation")

        try require(
            editor.loadDocumentText(String(repeating: "a\n", count: 2049))
                && editor.setBookmarks((0..<2049).map { NSNumber(value: $0) }), "097 over-budget markers")
        check(searchRotor(marks) == nil && editor.bookmarkCount == 2049, "097 refuse a partial bookmark list")
        let line = String(repeating: "a", count: 100) + "\n"
        let nearLimit = String(repeating: line, count: 19_999) + "tail"
        try require(editor.loadDocumentText(nearLimit) && editor.setBookmarks([19_999]), "097 sparse 20,000 lines")
        let expected = NSRange(location: nearLimit.utf16.count - 4, length: 4)
        let top = editor.firstVisibleLine, savedSelection = editor.selectionSnapshot
        let begin = ProcessInfo.processInfo.systemUptime
        for _ in 0..<5 {
            try require(
                searchRotor(marks, previous: true)?.targetRange == expected
                    && searchRotor(marks, filter: "missing") == nil,
                "097 sparse near-cap exact last and missing results")
        }
        print(
            "097 five last and five missing bookmark queries in 20,000 lines ms",
            (ProcessInfo.processInfo.systemUptime - begin) * 1000)
        check(
            editor.firstVisibleLine == top && editor.selectionSnapshot == savedSelection,
            "097 no scroll to offscreen result")
        for oversized in [
            String(repeating: "x\n", count: 20_000),
            String(repeating: String(repeating: "a", count: 200) + "\n", count: 11_000)
        ] {
            try require(editor.loadDocumentText(oversized) && editor.setBookmarks([0]), "097 oversized fixture")
            check(
                searchRotor(marks) == nil && editor.bookmarkLines == [0], "097 over-budget queries preserve real marks")
        }
    }
}
