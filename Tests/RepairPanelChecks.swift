// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum RepairPanelChecks {
    @MainActor private struct Sheet {
        let window: NSWindow
        let folder: NSPopUpButton
        let search: NSButton
        let list: NSTableView
        let detail: NSTextView
        let status: AnnouncingLabel
        let include: NSButton
        let apply: NSButton
        let cancel: NSButton

        init(parent: NSWindow) throws {
            try require(
                spinUntil("repair sheet") { parent.attachedSheet?.identifier?.rawValue == "links.review" },
                "repair opens a sheet in the original workspace")
            window = try requireValue(parent.attachedSheet, "repair window")
            let views = DocumentChecks.descendants(try requireValue(window.contentView, "repair content"))
            func control<T: NSView>(_ name: String) throws -> T {
                try requireValue(views.first { $0.identifier?.rawValue == "links." + name } as? T, "repair " + name)
            }
            folder = try control("folder")
            search = try control("search")
            list = try control("list")
            detail = try control("detail")
            status = try control("status")
            include = try control("include")
            apply = try control("open")
            cancel = try control("cancel")
        }

        func key(_ code: UInt16, _ text: String, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code),
                "repair sheet key event")
        }

        func find() throws {
            check(folder.numberOfItems == 1 && folder.indexOfSelectedItem == 0, "repair offers the containing folder")
            try require(
                search.isEnabled && list.numberOfRows == 0 && !apply.isEnabled, "repair waits for explicit Search")
            search.performClick(nil)
            try require(
                spinUntil("repair scan") { list.numberOfRows == 2 && search.isEnabled },
                "three incoming links are grouped into two referring files")
            check(!status.stringValue.isEmpty && !apply.isEnabled, "search announces results with no files included")
        }

        func select(_ file: URL) throws {
            for row in 0..<list.numberOfRows {
                list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if detail.string.contains(file.path) {
                    try require(include.isEnabled && !detail.isEditable, "review a file without editing its preview")
                    return
                }
            }
            try require(false, "show the full referring path for " + file.lastPathComponent)
        }

        func finish() throws {
            try require(
                spinUntil(timeout: 15, "repair results") {
                    cancel.title == "Done" && cancel.isEnabled
                }, "Apply finishes with an explicit Done action")
            check(window.sheetParent != nil && !apply.isEnabled, "results stay open without reapplying")
        }

        func dismiss() throws {
            cancel.performClick(nil)
            try require(spinUntil("repair Done") { window.sheetParent == nil }, "Done closes the repair sheet")
        }

        func applyThenStop() throws {
            // Send both real actions on the same main-actor turn. A button
            // animation between them could allow the first file to change.
            func send(_ button: NSButton) throws {
                let action = try requireValue(button.action, "repair action")
                try require(
                    button.isEnabled && NSApp.sendAction(action, to: button.target, from: button),
                    "dispatch repair button")
            }
            try send(apply)
            try require(cancel.title == "Stop", "an active repair offers Stop")
            try send(cancel)
            try finish()
        }

        func inspect(results: Bool = false) throws {
            let order: [NSView] = [folder, search, list, detail, include, apply, cancel]
            check(
                order.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "repair controls have accessible names")
            if !results {
                try require(window.makeFirstResponder(folder), "set initial folder focus")
                for control in order.dropFirst() {
                    window.sendEvent(try key(48, "\t"))
                    check(
                        window.firstResponder === control,
                        "repair Tab reaches \(control.identifier?.rawValue ?? "control")")
                }
                window.sendEvent(try key(48, "\t", shift: true))
                check(window.firstResponder === apply, "repair Shift-Tab returns to Apply")
                _ = window.makeFirstResponder(list)
            }
            let prefix = results ? "results-" : "repair-"
            let content = try requireValue(window.contentView, "repair content")
            let original = window.appearance
            defer { window.appearance = original }
            window.setContentSize(window.contentMinSize)
            for (appearance, name) in [
                (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"),
                (.accessibilityHighContrastAqua, "contrast")
            ] {
                window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                for control in order + [status] {
                    let visible: NSView = control.enclosingScrollView ?? control
                    check(
                        !visible.isHiddenOrHasHiddenAncestor && !visible.visibleRect.isEmpty
                            && content.bounds.contains(visible.convert(visible.bounds, to: content)),
                        "repair \(control.identifier?.rawValue ?? "control") fits at minimum size in \(name)")
                }
                if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    content.displayIfNeeded()
                    let bitmap = try requireValue(
                        content.bitmapImageRepForCachingDisplay(in: content.bounds), "repair bitmap")
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "repair PNG")
                    try png.write(to: directory.appendingPathComponent(prefix + name + ".png"), options: .atomic)
                }
            }
        }
    }

    static func run(_ root: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = TextDocument.canonicalDiskURL(root).appendingPathComponent("Walking notes", isDirectory: true)
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        let browser = WorkspaceBrowserController(
            storeURL: root.appendingPathComponent("Folders.json"), recordsSystemRecent: false)
        let original = try requireValue(EditorServices.current, "repair editor services")
        var services = original
        services.workspaceBrowserProvider = { browser }
        EditorServices.current = services
        defer { EditorServices.current = original }

        let old = folder.appendingPathComponent("Route.md")
        let new = folder.appendingPathComponent("Lake Trail.md")
        let included = folder.appendingPathComponent("Directions.md")
        let untouched = folder.appendingPathComponent("Packing.md")
        let targetBytes = Data("# Arrival\r\nCafé on the lake.\r\n".utf8)
        let skippedBytes = Data("Check [the map](Route.md#arrival) first.\r\n".utf8)
        func directions(_ path: String) -> Data {
            Data(
                ("🌿 Follow [the map](\(path)#arrival \"Keep this title\").\r\n"
                    + "See [all stops](\(path)).\r\n\r\n`[sample](Route.md)`\r\n").utf8)
        }
        let before = directions("Route.md"), after = directions("Lake%20Trail.md")
        try targetBytes.write(to: old, options: .withoutOverwriting)
        try before.write(to: included, options: .withoutOverwriting)
        try skippedBytes.write(to: untouched, options: .withoutOverwriting)
        try browser.store.addFolder(folder)
        let target = try TextOpenRequest(path: old.path, line: nil).open()
        defer { target.close() }
        let pane = try requireValue(target.presentation, "repair target")
        let parent = try requireValue(pane.hostWindow, "repair workspace")
        let editor = pane.activeEditor
        let languages = try requireValue(services.languages, "repair language catalog")
        try require(target.applyLanguage("markdown", using: languages), "apply Markdown before rename")
        _ = pane.setViewMode(.source)
        parent.makeFirstResponder(editor)
        let action = #selector(EditorWindowController.repairMarkdownLinks(_:))
        let item = NSMenuItem(title: "Repair Markdown Links…", action: action, keyEquivalent: "")
        check(!pane.canRepairMarkdownLinks && !pane.validateMenuItem(item), "repair requires an observed rename")
        var completed = false, failure: String?
        target.changeLocation(from: old, to: new) {
            failure = $0
            completed = true
        }
        try require(spinUntil("repair rename") { completed }, "rename completed")
        try require(failure == nil && target.diskURL == new, "rename succeeded \(failure ?? "")")
        let documents = NSDocumentController.shared
        let count = documents.documents.count
        defer {
            if let sheet = parent.attachedSheet, sheet.identifier?.rawValue == "links.review" {
                sheet.cancelOperation(nil)
            }
            documents.document(for: included)?.close()
            documents.document(for: untouched)?.close()
        }

        func review() throws -> Sheet {
            target.showWindows()
            parent.makeFirstResponder(editor)
            try require(
                spinUntil("repair available") { pane.canRepairMarkdownLinks && pane.validateMenuItem(item) },
                "repair enabled after TextTank rename in the workspace")
            try require(NSApp.sendAction(action, to: pane, from: item), "dispatch repair command")
            let sheet = try Sheet(parent: parent)
            try sheet.find()
            return sheet
        }

        _ = editor.setSelectionAnchor(targetBytes.count, caret: 0)
        let selection = editor.selectionSnapshot
        let first = try review()
        try first.select(untouched)
        _ = first.window.makeFirstResponder(first.list)
        first.list.keyDown(with: try first.key(36, "\r"))
        check(first.apply.isEnabled && documents.documents.count == count, "Return includes a file without applying")
        first.include.performClick(nil)
        check(!first.apply.isEnabled, "removing the last file disables Apply")
        try first.select(included)
        check(
            first.detail.string.contains("Route.md") && first.detail.string.contains("Lake%20Trail.md"),
            "the review shows both old and proposed path spellings")
        first.include.performClick(nil)
        try require(first.apply.isEnabled, "include the selected file")
        try first.inspect()
        check(documents.documents.count == count, "browsing and including files opens no tabs")
        let escape = try first.key(53, "\u{1b}")
        try require(first.window.performKeyEquivalent(with: escape), "Escape handled by repair sheet")
        try require(spinUntil("repair dismissed") { parent.attachedSheet == nil }, "Escape cancels repair")
        check(
            documents.documents.count == count && editor.selectionSnapshot == selection && !target.hasUnsavedState,
            "Escape preserves the target selection, open documents and saved state")

        let stopped = try review()
        for file in [included, untouched] {
            try stopped.select(file)
            stopped.include.performClick(nil)
        }
        try stopped.applyThenStop()
        check(
            stopped.detail.string.contains(included.lastPathComponent)
                && stopped.detail.string.contains(untouched.lastPathComponent)
                && stopped.status.stringValue.contains("Edited: 0"),
            "Stop before the first edit reports both untouched files")
        check(
            try documents.documents.count == count && Data(contentsOf: included) == before
                && Data(contentsOf: untouched) == skippedBytes,
            "stopping before the first edit opens no tabs and preserves both files")
        try stopped.dismiss()

        let current = try review()
        try current.select(included)
        current.include.performClick(nil)
        try current.select(untouched)
        try require(current.apply.isEnabled, "selection alone does not change the included set")
        current.apply.performClick(nil)
        try current.finish()
        check(current.detail.string.contains(included.lastPathComponent), "results identify the included file")
        try current.dismiss()
        let edited = try requireValue(documents.document(for: included) as? TextDocument, "included document opens")
        check(
            documents.documents.count == count + 1 && documents.document(for: untouched) == nil,
            "Apply opens only the included file even when a different row is highlighted")
        check(
            edited.editor.checkedUTF8Data == after && edited.hasUnsavedState,
            "two reviewed paths change together, preserving title, fragment, code, emoji and CRLF")
        check(
            try Data(contentsOf: included) == before && Data(contentsOf: untouched) == skippedBytes
                && Data(contentsOf: new) == targetBytes && !fs.fileExists(atPath: old.path),
            "repair leaves all files on disk exactly as they were after the rename")
        check(
            edited.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
                && edited.editor.checkedUTF8Data == before && !edited.hasUnsavedState,
            "one Undo restores the included document's saved bytes")
        check(
            target.diskURL == new && editor.checkedUTF8Data == targetBytes && !target.hasUnsavedState,
            "repair Undo leaves the renamed target in place")
        check(
            edited.editor.executeCommand(EditorCommand.redo.nativeIdentifier)
                && edited.editor.checkedUTF8Data == after && edited.hasUnsavedState,
            "one Redo restores only the reviewed edits in memory")
        _ = edited.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        try require(!edited.hasUnsavedState, "selective repair undone")

        // Keep the restored document open. A different source is replaced
        // after review, and a third exceeds the scanner's inline-region limit.
        let oversized = folder.appendingPathComponent("Long paragraph.md")
        let longText = String(repeating: "x", count: 132_000) + "[map](Route.md)"
        try Data(longText.utf8).write(to: oversized, options: .withoutOverwriting)
        let mixed = try review()
        for file in [included, untouched] {
            try mixed.select(file)
            mixed.include.performClick(nil)
        }
        let summary = mixed.status.stringValue
        try require(
            summary.contains("Partial") && summary.contains("Included: 2"), "partial scan with two chosen files")
        try skippedBytes.write(to: untouched, options: .atomic)
        mixed.apply.performClick(nil)
        try mixed.finish()
        check(
            mixed.status.stringValue.contains(summary) && mixed.status.stringValue.contains("Edited: 1")
                && mixed.status.stringValue.contains("Unchanged: 1"),
            "the mixed report retains partial coverage and separates changed and unchanged counts")
        check(
            mixed.detail.string.contains(included.lastPathComponent)
                && mixed.detail.string.contains(untouched.lastPathComponent),
            "mixed results identify both files")
        check(
            mixed.detail.string.contains("Unchanged.") && !mixed.detail.string.contains("Cancel"),
            "the completed report explains the skipped repair without referring to an unavailable Cancel action")
        check(
            edited.editor.checkedUTF8Data == after && edited.hasUnsavedState,
            "a later stale result does not roll back a successful edit")
        check(
            try documents.document(for: untouched) == nil && documents.document(for: oversized) == nil
                && Data(contentsOf: untouched) == skippedBytes && Data(contentsOf: included) == before,
            "the stale source and omitted source stay closed and saved files remain unchanged")
        try mixed.inspect(results: true)
        try mixed.dismiss()
        check(
            edited.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
                && edited.editor.checkedUTF8Data == before && !edited.hasUnsavedState,
            "one Undo also reverses all changes in the successful file of a partial repair")
    }
}
