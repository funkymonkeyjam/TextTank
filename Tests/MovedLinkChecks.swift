// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum MovedLinkChecks {
    static func run(_ root: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = TextDocument.canonicalDiskURL(root)
        let original = directory.appendingPathComponent("Début + 甲.md")
        let middle = directory.appendingPathComponent("Middle #.md")
        let end = directory.appendingPathComponent("Final %.md")
        let bytes = Data("# Arrival\r\n甲\t🍋e\u{301}\r\nlast".utf8)
        try bytes.write(to: original, options: .withoutOverwriting)
        let document = try TextOpenRequest(path: original.path, line: nil).open()
        defer { if !document.isClosed { document.close() } }
        let pane = try requireValue(document.presentation, "moved link source")
        let editor = pane.activeEditor
        let app = AppDelegate()
        app.workspaceWindow = pane.host
        app.noteActive(pane)
        try require(document.applyLanguage("markdown", using: app.languages), "moved link Markdown profile")
        let point = try TextOpenRequest(
            try requireValue(TextOpenRequest.link(to: original, line: 2, column: 1), "line link"))
        let symbol = try SymbolLink(file: original, grammar: "markdown", name: "Arrival", encoding: .utf8)
        let first = "# Arrival\r\n甲\t🍋".utf8.count
        try require(editor.setSelectionAnchor(bytes.count, caret: first), "select reverse range")
        let raw = try requireValue(SourceRangeLink.link(for: document, editor: editor), "range before rename")
        let range = try SourceRangeLink(raw)

        func recover(
            _ request: MovedLinks.Request,
            review: @escaping MovedLinks.Review = { _, _ in
                check(false, "a proven range needs no chooser")
                return .cancel
            }, locate: @escaping MovedLinks.Locate = { nil }
        ) throws {
            var result: Result<Void, Error>?
            Task { @MainActor in
                do {
                    try await MovedLinks.recover(request, in: app, review: review, locate: locate)
                    result = .success(())
                } catch { result = .failure(error) }
            }
            try require(spinUntil("moved link result") { result != nil }, "moved link completed")
            try requireValue(result, "moved link outcome").get()
        }
        func rename(_ from: URL, _ to: URL) throws {
            var done = false, failure: String?
            document.changeLocation(from: from, to: to) {
                failure = $0
                done = true
            }
            try require(spinUntil("rename for moved link") { done }, "rename completed")
            try require(failure == nil, "rename succeeded \(failure ?? "")")
            check(MovedLinks.previousURL(for: document) == from, "only the last direct rename is available for repair")
        }
        try rename(original, middle)
        _ = editor.setSelectionAnchor(0, caret: 0)
        editor.replaceSelection("Live ")
        _ = editor.setSelectionAnchor(5, caret: 0)
        let live = try SourceRangeLink(
            try requireValue(SourceRangeLink.link(for: document, editor: editor), "unsaved link"))
        try rename(middle, end)
        _ = editor.setSelectionAnchor(0, caret: 0)
        try recover(.range(live))
        check(
            editor.selectedText == "Live " && editor.selectionAnchor == 5 && document.hasUnsavedState,
            "a dirty version survives a verified move while its live revision is unchanged")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.checkedUTF8Data == bytes && !document.hasUnsavedState, "Undo still restores the saved version")
        rejects("an expired live range cannot reopen") {
            try recover(.range(live), review: { _, _ in .cancel })
        }
        _ = editor.setSelectionAnchor(0, caret: 0)
        try recover(.range(range))
        check(
            editor.selectionCaret == first && editor.selectionAnchor == bytes.count && !document.hasUnsavedState,
            "exact range follows successive renames and preserves direction")
        let count = NSDocumentController.shared.documents.count
        try Data([0, 1, 0, 2]).write(to: original, options: .withoutOverwriting)
        _ = editor.setSelectionAnchor(0, caret: 0)
        try recover(.range(range))
        check(
            editor.selectionCaret == first && editor.selectionAnchor == bytes.count,
            "a binary replacement at the old path does not block an exact move")
        let selection = editor.selectionSnapshot
        var prompted = false
        rejects("unversioned link permits cancellation") {
            try recover(
                .point(point),
                review: { old, proposed in
                    prompted = true
                    check(old == point.file, "review keeps the parsed link path")
                    check(
                        TextDocument.canonicalDiskURL(old) == TextDocument.canonicalDiskURL(original),
                        "the link path resolves to the original directory entry")
                    check(proposed == TextDocument.canonicalDiskURL(end), "review proposes the verified destination")
                    return .cancel
                })
        }
        check(prompted, "old path reuse requires review before opening either file")
        check(editor.selectionSnapshot == selection, "cancel preserves the exact selection")
        check(NSDocumentController.shared.documents.count == count, "cancel leaves both files unopened by the link")
        var reviewed: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await MovedLinks.recover(.point(point), in: app)
                reviewed = .success(())
            } catch { reviewed = .failure(error) }
        }
        try require(
            spinUntil("moved file review appears") {
                pane.hostWindow?.attachedSheet?.delegate is TTAlert || reviewed != nil
            }, "review displayed")
        let sheet = try requireValue(pane.hostWindow?.attachedSheet?.delegate as? TTAlert, "review sheet")
        try require(sheet.buttons.count == 3, "review offers Open")
        sheet.buttons[2].performClick(nil)
        try require(spinUntil("open reviewed link") { reviewed != nil }, "Open completed")
        try requireValue(reviewed, "reviewed navigation result").get()
        check(editor.statusInfo.line == 2 && editor.statusInfo.column == 1, "point review reuses the document")
        try recover(.symbol(symbol), review: { _, _ in .open })
        check(editor.selectedText == "Arrival", "symbol review checks the current name after relocation")
        try fs.removeItem(at: original)
        let missing = directory.appendingPathComponent("not-tracked.md")
        let newPoint = try TextOpenRequest(path: missing.path, line: 3)
        var reviews = 0
        try recover(
            .point(newPoint),
            review: { _, proposed in
                reviews += 1
                return proposed == nil ? .locate : .open
            }, locate: { end })
        check(reviews == 2 && editor.statusInfo.line == 3, "untracked move requires Locate and final review")
        rejects("cancelled Locate") {
            try recover(.point(newPoint), review: { _, _ in .locate })
        }
        rejects("new selection cancels navigation") {
            try recover(
                .point(point),
                review: { _, _ in
                    _ = editor.setSelectionAnchor(0, caret: 0)
                    return .open
                })
        }
        check(editor.selectionCaret == 0 && !document.hasUnsavedState, "a changed origin wins")
        let alternate = directory.appendingPathComponent("alternate.md")
        try fs.linkItem(at: end, to: alternate)
        rejects("multiple hard links cannot be chosen as moved-file evidence") {
            try recover(.point(newPoint), review: { _, _ in .locate }, locate: { alternate })
        }
        try fs.removeItem(at: alternate)
        try fs.createSymbolicLink(at: alternate, withDestinationURL: end)
        rejects("a symbolic link cannot be chosen as a moved file") {
            try recover(.point(newPoint), review: { _, _ in .locate }, locate: { alternate })
        }
        try fs.removeItem(at: alternate)
        editor.replaceSelection("Edited ")
        rejects("an old range cannot land on a changed live document") {
            try recover(.range(range), review: { _, _ in .cancel })
        }
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(
            editor.checkedUTF8Data == bytes && NSDocumentController.shared.documents.count == count,
            "review adds no Undo or duplicate document")
        try inspectSheet(in: try requireValue(pane.hostWindow, "review parent"))
        document.close()
        let before = NSDocumentController.shared.documents.count
        try recover(.range(range))
        let reopened = try requireValue(
            NSDocumentController.shared.document(for: end) as? TextDocument, "reopened renamed file")
        check(
            reopened.editor.selectionAnchor == bytes.count && reopened.editor.selectionCaret == first,
            "a closed file reopens only at the verified range")
        reopened.close()
        // A second file used the original name and moved in Finder. Neither the
        // existing replacement nor the older move in TextTank matches this new link.
        try bytes.write(to: original, options: .withoutOverwriting)
        let second = try TextOpenRequest(path: original.path, line: nil).open()
        _ = second.editor.setSelectionAnchor(0, caret: 3)
        let later = try SourceRangeLink(
            try requireValue(SourceRangeLink.link(for: second, editor: second.editor), "new link"))
        second.close()
        try fs.moveItem(at: original, to: alternate)
        try bytes.write(to: original, options: .withoutOverwriting)
        reviews = 0
        try recover(
            .range(later),
            review: { _, proposed in
                reviews += 1
                return proposed == nil ? .locate : .open
            }, locate: { alternate })
        let selected = try requireValue(
            NSDocumentController.shared.document(for: alternate) as? TextDocument, "manual range")
        check(reviews == 2 && selected.editor.selectedText == "# A", "only the manually located version opens")
        selected.close()
        try bytes.write(to: end, options: .atomic)
        rejects("an equal-byte replacement cannot satisfy even a manually located range") {
            try recover(.range(range), review: { _, proposed in proposed == nil ? .locate : .open }, locate: { end })
        }
        rejects("a replacement during review fails revalidation") {
            try recover(
                .point(point),
                review: { _, proposed in
                    guard proposed != nil else { return .locate }
                    do { try bytes.write(to: end, options: .atomic) } catch {
                        check(false, "fixture replaced during review")
                    }
                    return .open
                }, locate: { end })
        }
        check(NSDocumentController.shared.documents.count == before, "failed cold opens do not publish tabs")
    }

    private static func inspectSheet(in window: NSWindow) throws {
        let old = URL(fileURLWithPath: "/Example/Notes/Plan.md")
        let new = URL(fileURLWithPath: "/Example/Notes/Plans and ideas 雪.md")
        let alert = MovedLinks.alert(old, proposed: new)
        var response: NSApplication.ModalResponse?
        alert.beginSheetModal(for: window) { response = $0 }
        defer { if alert.window.sheetParent != nil { window.endSheet(alert.window) } }
        let content = try requireValue(alert.window.contentView, "review content")
        let text = try requireValue((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView, "review paths")
        check(
            alert.keyRoles().escapeIndex == 0 && alert.keyRoles().returnIndex == nil && !text.isEditable
                && text.accessibilityLabel()?.isEmpty == false && text.string.contains(old.path)
                && text.string.contains(new.path),
            "review paths are selectable and Escape cancels without an Open default")
        for (appearance, suffix) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            alert.window.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            check(
                alert.buttons.count == 3
                    && alert.buttons.allSatisfy {
                        content.bounds.contains($0.convert($0.bounds, to: content))
                    }, "all review buttons fit in \(suffix)")
            if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                content.displayIfNeeded()
                let bitmap = try requireValue(
                    content.bitmapImageRepForCachingDisplay(in: content.bounds), "review bitmap")
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "review PNG")
                try png.write(to: directory.appendingPathComponent("moved-" + suffix + ".png"), options: .atomic)
            }
        }
        func key(_ code: UInt16, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: shift ? [.shift] : [], timestamp: 0,
                    windowNumber: alert.window.windowNumber, context: nil, characters: code == 49 ? " " : "\t",
                    charactersIgnoringModifiers: code == 49 ? " " : "\t", isARepeat: false, keyCode: code), "review key"
            )
        }
        _ = alert.window.makeFirstResponder(alert.buttons[0])
        for control in [alert.buttons[1], alert.buttons[2], text] as [NSView] {
            check(
                try alert.routeReviewKey(key(48)) && alert.window.firstResponder === control,
                "Tab reaches Locate, Open and selectable paths without an implicit Open")
        }
        check(
            try alert.routeReviewKey(key(48, shift: true)) && alert.window.firstResponder === alert.buttons[2],
            "Shift-Tab returns to Open")
        _ = alert.window.makeFirstResponder(alert.buttons[0])
        check(try alert.routeReviewKey(key(49)), "Space invokes the focused Cancel button")
        check(
            spinUntil("cancel link review") { response != nil } && response == .alertFirstButtonReturn,
            "the visible Cancel button dismisses the review")
    }
}
