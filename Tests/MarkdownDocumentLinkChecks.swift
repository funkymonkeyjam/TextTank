// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import TextTankRuntime

/// Shared by the native suite and the packaged/installed Release fixture. Drive only
/// a private workspace, through the menu selector, actual controls and editor.
@MainActor enum MarkdownDocumentLinkChecks {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ detail: String) { errorDescription = detail }
    }

    static let target = "Résumé #%() [].md"
    static let original = "A [draft]\u{0301} &amp; Z\r\n"
    static let targetText = "# Same\n\n```\n# Fake\n```\n\n## Same\n"

    static func prepare(_ root: URL) throws -> [URL] {
        let folders = ["one", "two"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(targetText.utf8).write(to: folder.appendingPathComponent(target), options: .withoutOverwriting)
        }
        try Data(repeating: 65, count: 2 * 1024 * 1024 + 1).write(to: folders[0].appendingPathComponent("Large.md"))
        return folders
    }

    static func views(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap(views)
    }

    static func wait<T>(_ detail: String, _ body: () -> T?) throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if let value = body() { return value }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure("Timed out waiting for " + detail)
    }

    static func run(owner: NSWindowController, editor: TTEditor, root: URL, verify: (Bool, String) throws -> Void)
        throws
    {
        guard let window = editor.window else { throw Failure("Source window") }
        let selector = NSSelectorFromString("insertDocumentLink:")
        func begin() throws -> NSWindow {
            _ = window.makeFirstResponder(editor)
            guard NSApp.sendAction(selector, to: owner, from: nil) else {
                throw Failure("Dispatch Insert Document Link")
            }
            return try wait("link sheet") { window.attachedSheet }
        }
        func button(_ suffix: String, _ sheet: NSWindow) throws -> NSButton {
            try wait(suffix) {
                views(sheet.contentView).compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "markdown.insertLink." + suffix
                }
            }
        }
        func table(_ sheet: NSWindow) throws -> NSTableView {
            try wait("file and heading results") { views(sheet.contentView).compactMap { $0 as? NSTableView }.first }
        }
        func labels(_ table: NSTableView, _ row: Int) -> [String] {
            views(table.view(atColumn: 0, row: row, makeIfNecessary: true)).compactMap {
                ($0 as? NSTextField)?.stringValue
            }
        }
        func choose(_ sheet: NSWindow, _ predicate: ([String]) -> Bool) throws {
            let list = try table(sheet)
            let row: Int = try wait("expected row") { (0..<list.numberOfRows).first { predicate(labels(list, $0)) } }
            list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            let action = try button("choose", sheet)
            guard action.isEnabled,
                let key = NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
            else { throw Failure("Enabled Return action") }
            list.keyDown(with: key)
        }
        func file(_ sheet: NSWindow, name: String, folder: String) throws {
            try choose(sheet) { $0.first == name && $0.last?.hasPrefix(folder + "/") == true }
        }
        func cancel(_ sheet: NSWindow) throws {
            let cancel = try button("cancel", sheet)
            try verify(cancel.keyEquivalent == "\u{1b}", "Escape dismisses the link sheet")
            cancel.performClick(nil)
            _ = try wait("sheet dismissed") { window.attachedSheet == nil ? true : nil }
        }
        defer {
            if let sheet = window.attachedSheet { try? button("cancel", sheet).performClick(nil) }
        }

        guard editor.setSelectionAnchor(original.utf8.count - 4, caret: 2) else {
            throw Failure("Set reverse selection")
        }
        let sheet = try begin()
        sheet.setContentSize(sheet.contentMinSize)
        sheet.contentView?.layoutSubtreeIfNeeded()
        let field: NSTextField = try wait("search field") {
            views(sheet.contentView).compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "markdown.insertLink.filter"
            }
        }
        try verify(
            field.accessibilityLabel()?.contains("workspace") == true, "File filter has a scoped accessible name")
        // A sheet can still be animating from its parent when the filter reports its editor.
        let list = try table(sheet)
        _ = try wait("two distinct same-name files") {
            let matches = (0..<list.numberOfRows).map { labels(list, $0) }.filter { $0.first == target }
            return matches.count == 2 && Set(matches.compactMap(\.last)).count == 2 ? true : nil
        }
        guard
            let tab = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: sheet.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: 48)
        else { throw Failure("Tab event") }
        _ = sheet.makeFirstResponder(field)
        sheet.sendEvent(tab)
        try verify(sheet.firstResponder === list, "Tab reaches the file and heading table from search")
        let control = try button("choose", sheet)
        try verify(
            sheet.contentView?.bounds.contains(control.convert(control.bounds, to: sheet.contentView)) == true,
            "Action fits at minimum sheet size")
        try file(sheet, name: target, folder: "two")
        try choose(sheet) { $0.first == "Same" && $0.last?.hasSuffix("#same-1") == true }
        _ = try wait("native insert") { window.attachedSheet == nil ? true : nil }
        let rendered = editor.text
        try verify(
            rendered.hasPrefix("A [\\[draft\\]\u{0301} \\&amp;](two/")
                && rendered.contains("%20%23%25%28%29%20%5B%5D.md#same-1)"),
            "Duplicate headings, path punctuation and selected Markdown syntax are escaped")
        if case .rendered(let html) = MarkdownRenderer.render(rendered) {
            try verify(
                html.contains("<a ") && html.contains(">[draft]\u{0301} &amp;amp;</a>"),
                "TextTank renders the escaped bracket and combining mark as one clickable label")
        } else {
            throw Failure("Render inserted Markdown")
        }
        try verify(rendered.hasSuffix(" Z\r\n"), "Insertion preserves adjacent bytes and CRLF")
        _ = editor.executeCommand(.init(rawValue: "undo"))
        try verify(editor.text.utf8.elementsEqual(original.utf8), "One Undo restores the exact original bytes")

        _ = editor.setSelectionAnchor(0, caret: 0)
        let changed = try begin()
        try file(changed, name: target, folder: "one")
        _ = editor.setSelectionAnchor(2, caret: 2)
        try choose(changed) { $0.first == "Same" && $0.last?.hasSuffix("#same") == true }
        _ = try wait("stale origin diagnostic") {
            views(changed.contentView).compactMap { $0 as? NSTextField }.contains {
                !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("changed or closed")
            } ? true : nil
        }
        try verify(
            editor.text == original && editor.selectionCaret == 2,
            "A changed selection refuses insertion without moving the caret")
        try cancel(changed)

        // A current dirty buffer supplies headings. A different inode subsequently
        // published at the same path must never reuse that stale buffer's headings.
        let chosen = root.appendingPathComponent("two").appendingPathComponent(target)
        try TextTankApplication.openSuppliedTextFile(chosen)
        guard let targetDocument = NSDocumentController.shared.document(for: chosen),
            let targetEditor = views(window.contentView).compactMap({ $0 as? TTEditor }).first(where: {
                $0.text == targetText
            }),
            let origin = owner.document as? NSDocument
        else { throw Failure("Open target alongside origin") }
        defer { targetDocument.close() }
        _ = targetEditor.setSelectionAnchor(targetEditor.byteLength, caret: targetEditor.byteLength)
        guard targetEditor.replaceSelection("\n# Unsaved Heading\n") else { throw Failure("Edit owned target") }
        origin.showWindows()
        let live = try begin()
        try file(live, name: target, folder: "two")
        try choose(live) { $0.first == "Unsaved Heading" && $0.last?.hasSuffix("#unsaved-heading") == true }
        _ = try wait("dirty target insertion") { window.attachedSheet == nil ? true : nil }
        try verify(editor.text.contains("#unsaved-heading)"), "An open target supplies its current unsaved headings")
        _ = editor.executeCommand(.init(rawValue: "undo"))
        try Data("# Replacement\n".utf8).write(to: chosen, options: .atomic)
        let replaced = try begin()
        try file(replaced, name: target, folder: "two")
        _ = try wait("replacement excluded old headings") {
            views(replaced.contentView).compactMap { $0 as? NSTextField }.contains {
                $0.identifier?.rawValue == "markdown.insertLink.status"
                    && $0.stringValue.contains("Only the file link is available")
            } ? true : nil
        }
        let replacementRows = try table(replaced)
        try verify(
            replacementRows.numberOfRows == 1 && labels(replacementRows, 0).first == target,
            "A replacement at the same path cannot supply headings from the older open tab")
        try cancel(replaced)
        let large = try begin()
        try file(large, name: "Large.md", folder: "one")
        _ = try wait("bounded heading lookup") {
            views(large.contentView).compactMap { $0 as? NSTextField }.contains {
                $0.identifier?.rawValue == "markdown.insertLink.status"
                    && $0.stringValue.contains("Only the file link is available")
            } ? true : nil
        }
        try choose(large) { $0.first == "Large.md" }
        _ = try wait("file-only insertion") { window.attachedSheet == nil ? true : nil }
        try verify(
            editor.text.contains("[Large.md](one/Large.md)"), "Large Markdown files retain a portable file-only link")
        _ = editor.executeCommand(.init(rawValue: "undo"))
        try verify(editor.text == original, "File-only insertion has one Undo")
    }
}
