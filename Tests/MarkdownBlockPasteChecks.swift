// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime
import WebKit

private func checkBlockPlans() throws {
    let quote = "> | A | B | C |\r\n> |---|:---:|---|\r\n> | keep\\|me | **old** |"
    let data = Data(quote.utf8)
    let map = try requireValue(MarkdownRenderer.renderWithScrollMap(data).map, "quoted table map")
    let table = try requireValue(map.editableTables.first, "quoted table")
    func plan(_ text: String, header: Bool = false, cells: Int? = nil) throws -> MarkdownTableSource.BlockPaste {
        try table.planPaste(
            text, in: data, header: header, row: 0, column: 1, documentCells: cells ?? map.tableCellCount)
    }
    func applied(_ block: MarkdownTableSource.BlockPaste) -> String {
        var bytes = data
        for change in block.edits.reversed() { bytes.replaceSubrange(change.range, with: change.text.utf8) }
        return String(decoding: bytes, as: UTF8.self)
    }
    let block = try plan("雪|山\t007\r\n**a**\t\"x\ty\"\r\n")
    check(
        block.addedRows == 1 && block.replacements == 1 && block.rows == 2 && block.width == 2
            && block.differences.contains("**old**") && block.differences.contains("007"),
        "112 reviews every source change including overwritten values and new rows")
    check(
        applied(block)
            == "> | A | B | C |\r\n> |---|:---:|---|\r\n> | keep\\|me | 雪\\|山 | 007 |\r\n> |  | \\*\\*a\\*\\* | x&#9;y |",
        "112 escapes text, materializes padding, preserves quote and CRLF without adding a terminal newline")
    check(
        applied(try plan("ID\n123", header: true))
            == quote.replacingOccurrences(of: " B ", with: " ID ")
            .replacingOccurrences(of: "**old**", with: "123"),
        "112 header paste skips alignment and continues in the first body row")
    let hidden = try plan("\u{FEFF}x\u{202E}y")
    check(
        applied(hidden).contains("\u{FEFF}x\u{202E}y") && !hidden.differences.contains("\u{202E}")
            && hidden.differences.contains("202E"),
        "112 paste preserves clipboard characters and exposes direction controls")
    let failures: [(String, MarkdownTableSource.PasteIssue)] = [
        ("a\u{2028}b", .multiLine), ("a\u{85}b", .multiLine),
        ("a\tb\tc", .tooWide(copied: 3, available: 2)), ("a\tb\nc", .ragged),
        ("\"First\nSecond\"", .multiLine), ("\"open", .invalid), ("bad\0value", .invalid),
        (String(repeating: "1\n", count: 4097), .tooLarge)
    ]
    for (text, issue) in failures {
        do {
            _ = try plan(text)
            check(false, "112 expected rejection for \(issue)")
        } catch { check(error as? MarkdownTableSource.PasteIssue == issue, "112 rejects \(issue)") }
    }
    do {
        _ = try plan("a\nb", cells: PreviewLimits.standard.markdownMaxTableCells)
        check(false, "112 cannot exceed document cell limit")
    } catch { check(error as? MarkdownTableSource.PasteIssue == .tooLarge, "112 respects the document cell limit") }
    let wide = Array(repeating: "x", count: 513).joined(separator: " | ")
    let rule = Array(repeating: "---", count: 513).joined(separator: " | ")
    let wideSource = Data("| \(wide) |\n| \(rule) |\n| \(wide) |".utf8)
    let wideMap = try requireValue(MarkdownRenderer.renderWithScrollMap(wideSource).map, "wide map")
    let wideTable = try requireValue(wideMap.editableTables.first, "wide Markdown table")
    let widePaste = try wideTable.planPaste(
        Array(repeating: "y", count: 513).joined(separator: "\t"), in: wideSource,
        header: false, row: 0, column: 0, documentCells: wideMap.tableCellCount)
    check(widePaste.width == 513, "112 accepts Markdown widths beyond the normal CSV preview cap")
    let list = Data("- A | B\n  --- | ---\n  c | d".utf8)
    let listMap = try requireValue(MarkdownRenderer.renderWithScrollMap(list).map, "list table map")
    let listTable = try requireValue(listMap.editableTables.first, "list table")
    let listPlan = try listTable.planPaste(
        "# Title\t007\nz\tend", in: list, header: false, row: 0, column: 0, documentCells: listMap.tableCellCount)
    var result = list
    for edit in listPlan.edits.reversed() { result.replaceSubrange(edit.range, with: edit.text.utf8) }
    check(
        result == Data("- A | B\n  --- | ---\n  | # Title | 007 |\n  | z | end |".utf8),
        "112 protects a block-like value in an open row and preserves list indentation")
}

@MainActor private func blockSheet(
    _ menu: NSMenu, editor: TTEditor, web: WKWebView, apply: Bool
) throws {
    let board = NSPasteboard.withUniqueName()
    let previous = RuntimeEnvironment.dependencies
    var effects = RuntimeEnvironment.current
    effects.generalPasteboard = { board }
    RuntimeEnvironment.dependencies = effects
    defer {
        RuntimeEnvironment.dependencies = previous
        board.releaseGlobally()
    }
    let range = try requireValue(menu.item(withTitle: "Paste Table Range…"), "112 menu from focused cell")
    let original = editor.text, revision = editor.revision
    let window = try requireValue(web.window, "112 document window")
    func child(_ view: NSView, _ id: String) -> NSView? {
        if view.identifier?.rawValue == id { return view }
        for item in view.subviews {
            if let match = child(item, id) { return match }
        }
        return nil
    }
    board.clearContents()
    board.setString(apply ? "A|B\t007\n雪\t008\nend\t009" : "007\n008\n009", forType: .tabularText)
    try require(range.isEnabled && NSApp.sendAction(range.action!, to: range.target, from: range), "112 opens review")
    let form = try requireValue(
        FormPanel.visible.first {
            $0.window === window.attachedSheet && $0.window.identifier?.rawValue == "preview.block"
        },
        "112 attached review")
    defer { if form.acceptsActions { form.close() } }
    let root = try requireValue(form.window.contentView, "112 sheet content")
    let paste = try requireValue(child(root, "preview.block.apply") as? NSButton, "112 explicit Paste Cells")
    let cancel = try requireValue(child(root, "preview.block.cancel") as? NSButton, "112 cancel")
    let preview = try requireValue(child(root, "preview.block.review") as? NSTextView, "112 review values")
    try require(
        spinUntil("112 review prepared") { paste.isEnabled || !form.validation.isHidden }, "112 worker finished")
    try require(paste.isEnabled, "112 valid range offered")
    check(
        preview.string.contains("001") && preview.string.contains("009") && !preview.isEditable
            && preview.accessibilityLabel()?.isEmpty == false && paste.keyEquivalent.isEmpty
            && cancel.keyEquivalent == "\u{1b}" && editor.revision == revision && editor.text == original,
        "112 review is accessible with explicit Apply and cancellable before edits")
    if !apply {
        try recordReviewAppearances(form.window, as: "markdown-block-paste")
        board.clearContents()
        board.setString("other", forType: .string)
        paste.performClick(nil)
        check(
            !paste.isEnabled && !form.validation.isHidden && editor.revision == revision && editor.text == original,
            "112 replacement clipboard cannot apply a stale review")
        cancel.performClick(nil)
        check(editor.revision == revision, "112 cancel makes no edit")
    } else {
        paste.performClick(nil)
        check(
            editor.text == "|  |  |\r\n| --- | :---: |\r\n| A\\|B | 007 |\r\n| 雪 | 008 |\r\n| end | 009 |",
            "112 approved paste changes only the reviewed block and appends a row")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "112 one Undo restores all overwritten values and removes growth")
    }
    try require(spinUntil("112 sheet dismissed") { window.attachedSheet == nil }, "112 closes the review")
}

@MainActor func checkMarkdownBlockPaste(_ menu: NSMenu, editor: TTEditor, web: WKWebView) throws {
    try checkBlockPlans()
    try blockSheet(menu, editor: editor, web: web, apply: false)
}

@MainActor func checkMarkdownBlockApply(_ menu: NSMenu, editor: TTEditor, web: WKWebView) throws {
    try blockSheet(menu, editor: editor, web: web, apply: true)
}
