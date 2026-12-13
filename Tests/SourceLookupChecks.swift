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
