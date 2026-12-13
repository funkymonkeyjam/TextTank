// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum BacklinkPanelChecks {
    @MainActor private struct Sheet {
        let window: NSWindow
        let folder: NSPopUpButton
        let search: NSButton
        let list: NSTableView
        let detail: NSTextView
        let status: AnnouncingLabel
        let open: NSButton
        let cancel: NSButton

        init(parent: NSWindow) throws {
            try require(
                spinUntil("backlinks review appears") {
                    parent.attachedSheet?.identifier?.rawValue == "links.review"
                }, "backlinks is a document sheet")
            window = try requireValue(parent.attachedSheet, "backlinks sheet")
            let views = DocumentChecks.descendants(try requireValue(window.contentView, "backlinks content"))
            func control<T: NSView>(_ name: String) throws -> T {
                try requireValue(views.first { $0.identifier?.rawValue == "links." + name } as? T, "backlinks " + name)
            }
            folder = try control("folder")
            search = try control("search")
            list = try control("list")
            detail = try control("detail")
            status = try control("status")
            open = try control("open")
            cancel = try control("cancel")
        }

        func key(_ code: UInt16, _ characters: String, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code), "owned keyboard event")
        }

        func find() throws {
            try require(
                search.isEnabled && list.numberOfRows == 0 && !open.isEnabled,
                "no results or navigation until Search")
            search.performClick(nil)
            try require(
                spinUntil("one saved and one edited backlink") {
                    list.numberOfRows == 2 && search.isEnabled
                }, "scoped results use current unsaved text and only the chosen section")
        }

        func select(containing text: String) throws {
            for row in 0..<list.numberOfRows {
                list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if detail.string.contains(text) {
                    try require(
                        open.isEnabled && !detail.isEditable,
                        "selected reference has read-only context and explicit Open")
                    return
                }
            }
            try require(false, "expected backlink context containing " + text)
        }

        func escape() throws {
            let event = try key(53, "\u{1b}")
            try require(
                cancel.keyEquivalent == "\u{1b}" && window.performKeyEquivalent(with: event),
                "Escape invokes the sheet’s Cancel action")
            try require(spinUntil("backlinks dismissed") { window.sheetParent == nil }, "Escape dismisses the review")
        }

        func inspect() throws {
            let controls: [NSView] = [folder, search, list, detail, open, cancel]
            check(
                controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false },
                "backlinks controls have accessible names")
            check(!status.stringValue.isEmpty, "completed scan has an announcing result")
            let content = try requireValue(window.contentView, "sheet content")
            let original = window.appearance
            defer { window.appearance = original }
            window.setContentSize(window.contentMinSize)
            for (appearance, name) in [
                (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"),
                (.accessibilityHighContrastAqua, "contrast")
            ] {
                window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                for control in controls + [status] {
                    let visible: NSView = control.enclosingScrollView ?? control
                    check(
                        !visible.isHiddenOrHasHiddenAncestor && !visible.visibleRect.isEmpty
                            && content.bounds.contains(visible.convert(visible.bounds, to: content)),
                        "backlinks \(control.identifier?.rawValue ?? "control") fits at minimum size in \(name)")
                }
                if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    content.displayIfNeeded()
                    let bitmap = try requireValue(
                        content.bitmapImageRepForCachingDisplay(in: content.bounds), "backlinks bitmap")
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "backlinks PNG")
                    try png.write(to: directory.appendingPathComponent("backlinks-" + name + ".png"), options: .atomic)
                }
            }
        }
    }

    static func run(_ root: URL) throws {
        let fs = FileManager.default
        let folder = root.appendingPathComponent("Walking notes", isDirectory: true)
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        let browser = WorkspaceBrowserController(
            storeURL: root.appendingPathComponent("Folders.json"), recordsSystemRecent: false)
        let original = try requireValue(EditorServices.current, "backlinks editor services")
        var services = original
        services.workspaceBrowserProvider = { browser }
        EditorServices.current = services
        defer { EditorServices.current = original }

        let destination = folder.appendingPathComponent("Field Guide.md")
        let editedURL = folder.appendingPathComponent("Draft.md")
        let closedURL = folder.appendingPathComponent("Packing.md")
        let targetBytes = Data("# Trail\r\nEarlier stop.\r\n\r\n## Trail\r\nFinal stop.\r\n".utf8)
        let editedBytes = Data("A [different stop](Field%20Guide.md#trail).\r\n".utf8)
        let liveLink = "[the route](Field%20Guide.md#trail-1)"
        let addition = "Café 雪 — follow \(liveLink) before sunset.\r\n"
        let savedLink = "[the map](Field%20Guide.md#trail-1)"
        let prefix = "List 🌿\r\n\r\nRemember "
        let closedBytes = Data((prefix + savedLink + " on Saturday.\r\n\r\n`" + savedLink + "`\r\n").utf8)
        try targetBytes.write(to: destination, options: .withoutOverwriting)
        try editedBytes.write(to: editedURL, options: .withoutOverwriting)
        try closedBytes.write(to: closedURL, options: .withoutOverwriting)
        let live = try TextOpenRequest(path: editedURL.path, line: nil).open()
        defer { live.close() }
        let liveEditor = live.editor
        _ = liveEditor.setSelectionAnchor(liveEditor.byteLength, caret: liveEditor.byteLength)
        try require(liveEditor.replaceSelection(addition), "add an unsaved reference")
        let editedRevision = liveEditor.revision
        let target = try TextOpenRequest(path: destination.path, line: nil).open()
        defer { target.close() }
        let pane = try requireValue(target.presentation, "backlink target tab")
        let parent = try requireValue(pane.hostWindow, "backlink workspace")
        let editor = pane.activeEditor
        let languages = try requireValue(services.languages, "Markdown language catalog")
        try require(target.applyLanguage("markdown", using: languages), "apply Markdown to target")
        _ = pane.setViewMode(.source)
        parent.makeFirstResponder(editor)
        _ = editor.setSelectionAnchor(targetBytes.count, caret: targetBytes.count - 3)
        let selection = editor.selectionSnapshot
        let action = #selector(EditorWindowController.findBacklinks(_:))
        let item = NSMenuItem(title: "Find Backlinks…", action: action, keyEquivalent: "")
        try require(
            spinUntil("duplicate heading index") {
                pane.currentMarkdownHeading?.fragment == "trail-1"
            }, "last heading has a distinct fragment")
        check(
            !pane.canFindBacklinks && !pane.validateMenuItem(item), "backlinks disabled without a containing workspace")
        try browser.store.addFolder(folder)
        let documents = NSDocumentController.shared
        let before = documents.documents.count
        defer {
            if let sheet = parent.attachedSheet, sheet.identifier?.rawValue == "links.review" {
                sheet.cancelOperation(nil)
            }
            documents.document(for: closedURL)?.close()
        }

        func begin() throws -> Sheet {
            target.showWindows()
            parent.makeFirstResponder(editor)
            try require(
                spinUntil("backlinks available") {
                    pane.canFindBacklinks && pane.validateMenuItem(item)
                }, "enabled in a saved Markdown section")
            try require(NSApp.sendAction(action, to: pane, from: item), "dispatch Find Backlinks")
            let sheet = try Sheet(parent: parent)
            try require(
                sheet.folder.numberOfItems == 1 && sheet.folder.indexOfSelectedItem == 0,
                "one containing folder offered")
            return sheet
        }

        let first = try begin()
        try first.find()
        try first.select(containing: "before sunset")
        check(
            first.detail.string.contains("Café") && !first.detail.string.contains("different stop"),
            "context includes the surrounding sentence from the open edited document")
        try first.select(containing: "Saturday")
        check(
            documents.documents.count == before && documents.document(for: closedURL) == nil
                && pane.host.active === pane && editor.selectionSnapshot == selection,
            "browsing references opens no tabs and preserves the original selection")
        try first.inspect()
        _ = first.window.makeFirstResponder(first.list)
        first.window.sendEvent(try first.key(48, "\t"))
        check(first.window.firstResponder === first.detail, "Tab reaches the context from the results")
        first.window.sendEvent(try first.key(48, "\t", shift: true))
        check(first.window.firstResponder === first.list, "Shift-Tab returns to results")
        try first.escape()
        check(
            editor.selectionSnapshot == selection && documents.documents.count == before,
            "cancel preserves the document and selection")
        let fromEditor = try begin()
        try fromEditor.find()
        try fromEditor.select(containing: "before sunset")
        _ = fromEditor.window.makeFirstResponder(fromEditor.list)
        fromEditor.list.keyDown(with: try fromEditor.key(36, "\r"))
        try require(
            spinUntil("Return opens an unsaved reference") {
                parent.attachedSheet == nil && pane.host.active?.document === live
                    && liveEditor.selectedText == liveLink
            }, "Return selects the full reference in the unsaved editor")
        check(
            liveEditor.revision == editedRevision && live.hasUnsavedState && documents.documents.count == before,
            "opening an unsaved reference neither reloads nor duplicates the document")
        let stale = try begin()
        try stale.find()
        try stale.select(containing: "Saturday")
        let previous = stale.status.stringValue
        _ = editor.setSelectionAnchor(0, caret: 0)
        stale.open.performClick(nil)
        check(
            spinUntil("changed target reported in review") {
                stale.status.stringValue != previous
                    || (stale.window.delegate as? FormPanel)?.validation.isHidden == false
            } && parent.attachedSheet === stale.window && editor.selectionCaret == 0
                && documents.documents.count == before,
            "a different target heading prevents stale navigation")
        try stale.escape()
        _ = editor.setSelectionAnchor(targetBytes.count, caret: targetBytes.count - 3)
        let changed = try begin()
        try changed.find()
        try changed.select(containing: "Saturday")
        let prior = pane.statusText
        try closedBytes.write(to: closedURL, options: .atomic)
        changed.open.performClick(nil)
        check(
            spinUntil("reference replacement reported") { parent.attachedSheet == nil && pane.statusText != prior }
                && documents.document(for: closedURL) == nil && documents.documents.count == before,
            "an equal-byte replacement cannot be opened from stale results")

        let current = try begin()
        try current.find()
        try current.select(containing: "Saturday")
        current.open.performClick(nil)
        try require(
            spinUntil("selected source opens") {
                parent.attachedSheet == nil && documents.document(for: closedURL) != nil && pane.host.active !== pane
            }, "Open Reference activates the saved source")
        let opened = try requireValue(documents.document(for: closedURL) as? TextDocument, "opened backlink")
        let source = try requireValue(opened.presentation?.activeEditor, "opened editor")
        check(
            source.selectedText == savedLink && source.selectionStart == prefix.utf8.count
                && source.selectionEnd == prefix.utf8.count + savedLink.utf8.count
                && source.checkedUTF8Data == closedBytes && !opened.hasUnsavedState,
            "the full Markdown reference is selected at the exact UTF-8 offset after emoji and CRLF")
        check(
            try liveEditor.revision == editedRevision && live.hasUnsavedState
                && editor.checkedUTF8Data == targetBytes && !target.hasUnsavedState
                && Data(contentsOf: destination) == targetBytes && Data(contentsOf: editedURL) == editedBytes
                && Data(contentsOf: closedURL) == closedBytes,
            "backlinks preserve unsaved edits and the bytes of all three saved files")
        let reused = try begin()
        try reused.find()
        try reused.select(containing: "Saturday")
        try targetBytes.write(to: destination, options: .atomic)
        reused.open.performClick(nil)
        check(
            parent.attachedSheet === reused.window && reused.list.numberOfRows == 0,
            "an equal-byte target replacement invalidates the reviewed heading")
        try reused.escape()
        _ = liveEditor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(liveEditor.checkedUTF8Data == editedBytes, "one Undo still removes only the unsaved reference")
    }
}
