// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// The docked Workspace Browser (owner decision DS-D11): the View menu toggle and its checkmark,
/// the keyboard, the saved width and visibility, and the layout at the smallest window. Driven
/// through the application's own menu, workspace window and browser. Nothing here needs the
/// window to be key. Quick Look uses an owned panel with synthetic local files.
@MainActor enum WorkspaceSidebarChecks {
    private static func key(
        _ code: UInt16, _ characters: String, in window: NSWindow, flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: code), "fixture: key event")
    }
    private static func open(_ name: String, _ text: String, in folder: URL) throws -> (
        TextDocument, EditorWindowController
    ) {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let document = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
        return (document, try requireValue(document.presentation, "fixture: tab adapter for \(name)"))
    }
    private static func item(_ path: [String]) throws -> NSMenuItem {
        var menu = try requireValue(NSApp.mainMenu, "fixture: main menu"), found: NSMenuItem?
        for (index, title) in path.enumerated() {
            let next = try requireValue(menu.items.first { $0.title == title }, "fixture: menu item \(title)")
            found = next
            if index < path.count - 1 { menu = try requireValue(next.submenu, "fixture: submenu \(title)") }
        }
        return try requireValue(found, "fixture: menu path")
    }
    /// Validates the item the way the menu does before it is drawn, then chooses it.
    private static func choose(_ item: NSMenuItem) -> Bool {
        guard let target = item.target as? NSMenuItemValidation, target.validateMenuItem(item), let action = item.action
        else { return false }
        return NSApp.sendAction(action, to: item.target, from: item)
    }
    private static func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
    private static func keyboard(in view: NSView, of host: WorkspaceWindowController) -> Bool {
        (host.window?.firstResponder as? NSView)?.isDescendant(of: view) == true
    }

    // MARK: Saved layout and geometry (Core)

    static func core() throws {
        let tab = WorkspaceLayoutState.Tab(
            documentID: DocumentID(UUID()), isPinned: false, anchorByte: 0, caretByte: 0, firstVisibleLine: 0)
        var state = WorkspaceLayoutState(
            layout: .single, focusedGroup: .first, groups: [.init(slot: .first, activeTabIndex: 0, tabs: [tab])])
        let plain = try state.encoded()
        check(
            !(String(data: plain, encoding: .utf8) ?? "sidebar").contains("sidebar"),
            "a layout whose sidebar was never used is written without sidebar keys, exactly as before")
        let old = try WorkspaceLayoutState.decoded(plain)
        check(old.sidebarShown == nil && old.sidebarWidth == nil, "a layout without the keys reads as no sidebar state")
        let golden = try JSONDecoder().decode(
            WorkspaceSession.self,
            from: Data(
                contentsOf: TestPaths.fixtures.appendingPathComponent("persistence/SessionLayout.texttanksession")))
        check(
            golden.layoutState != nil && golden.layoutState?.sidebarShown == nil
                && golden.layoutState?.sidebarWidth == nil,
            "the golden session layout written before the sidebar existed still loads, with no sidebar state")
        state.sidebarShown = true
        state.sidebarWidth = 333
        check(
            try WorkspaceLayoutState.decoded(state.encoded()) == state,
            "shown and width round-trip through the session format")
        let automatic = try LastSessionLayout(
            files: [.init(id: tab.documentID, url: URL(fileURLWithPath: "/tmp/sidebar-fixture.txt"))], layout: state)
        let reread = try LastSessionLayout.decode(automatic.encoded())
        check(
            reread.layout.sidebarShown == true && reread.layout.sidebarWidth == 333,
            "the automatic launch file keeps the sidebar's state")
        let emptied = try LastSessionLayout.decode(LastSessionLayout(files: [], layout: state).encoded())
        check(
            emptied.layout.sidebarShown == true && emptied.layout.sidebarWidth == 333,
            "and keeps it when no file is open")
        for width in [0.0, -5, 10_001] {
            var bad = state
            bad.sidebarWidth = width
            rejects("a sidebar width of \(width) is rejected") { _ = try bad.encoded() }
        }

        typealias G = WorkspaceSidebarGeometry
        check(
            G.width(preferred: 100, total: 1400, editorMinimum: 800) == G.minimumWidth
                && G.width(preferred: 900, total: 1400, editorMinimum: 800) == G.maximumWidth
                && G.width(preferred: 340, total: 1400, editorMinimum: 800) == 340,
            "the sidebar's width is held between its minimum and maximum")
        check(
            G.width(preferred: 400, total: 1150, editorMinimum: 800) == 349
                && G.width(preferred: 400, total: 1061, editorMinimum: 800) == G.minimumWidth
                && G.width(preferred: 400, total: 900, editorMinimum: 800) == G.minimumWidth,
            "a narrowing window takes width from the sidebar first, down to its minimum, never below it")
        for layout in [LayoutKind.single, .twoColumns, .twoRows, .grid2x2] {
            let editors = TabGroupGeometry.minimumContent(layout)
            check(
                G.minimumContent(layout, sidebarShown: false) == editors
                    && G.minimumContent(layout, sidebarShown: true)
                        == TabGroupExtent(width: editors.width + G.divider + G.minimumWidth, height: editors.height),
                "\(layout): the window minimum grows by the sidebar's minimum only while it is shown")
        }
    }

    // MARK: The sidebar in the workspace window

    private static func gitMarks(in folder: URL, browser: WorkspaceBrowserController) throws {
        let original = "first\nmiddle\nlast\n"
        let (doc, tab) = try open("marks.txt", original, in: folder)
        defer { doc.close() }
        func git(_ arguments: [String]) throws {
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            tool.arguments =
                [
                    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
                    "core.hooksPath=/dev/null"
                ] + arguments
            tool.currentDirectoryURL = folder
            tool.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            try tool.run()
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else { throw FormFailure.changed }
        }
        func expect(_ message: String, _ condition: () -> Bool) {
            let end = Date(timeIntervalSinceNow: 10)
            repeat {
                doc.refreshGitChanges()
                if condition() { break }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            } while Date() < end
            check(condition(), message)
        }
        try git(["init", "-q", "-b", "release-review"])
        let fileMenu = try requireValue(tab.pathBar.file.menu, "File path menu")
        tab.pathBar.menuNeedsUpdate(fileMenu)
        let actions = fileMenu.items.first { $0.submenu?.title == "marks.txt" }?.submenu
        check(
            actions?.item(withTitle: "Git Blame for Current Line…") != nil
                && actions?.item(withTitle: "Git Blame for File…") != nil,
            "The current file offers explicit line and file blame actions")
        try browser.store.addFolder(folder)
        defer { try? browser.store.removeFolder(folder) }
        doc.refreshGitChanges()
        check(!doc.editor.gitMarginVisible, "Adding a workspace folder leaves Git off")
        tab.host.metadataChanged()
        let window = try requireValue(tab.host.window, "Git fixture window")
        check(window.subtitle == folder.lastPathComponent, "The native title shows the containing workspace folder")
        try browser.store.setGitMarks(true, for: folder)
        tab.host.metadataChanged()
        expect("The current file keeps its document title and the subtitle names its branch") {
            window.title == doc.displayName && window.subtitle == folder.lastPathComponent + " · release-review"
        }
        let saved = WorkspaceBrowserStore(url: browser.store.url)
        check(saved.state.gitFolder(for: doc.fileURL!) != nil, "The explicit Git choice survives reopening the store")
        expect("Before the first commit the untracked lines appear as additions") {
            doc.editor.gitMarginVisible && doc.editor.gitMark(atLine: 0) == 1
        }
        // Let the initial HEAD subscription deliver its first notification before committing.
        // A repository may also have local reflogs disabled.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        try git(["-c", "core.logAllRefUpdates=false", "add", "--", "marks.txt"])
        try git(["-c", "core.logAllRefUpdates=false", "commit", "-qm", "Fixture"])
        expect("An unchanged tracked file has an empty Git margin") {
            doc.editor.gitMarginVisible && doc.editor.gitMark(atLine: 0) == 0
        }
        try git(["switch", "-qc", "second-branch"])
        expect("An external branch switch updates the native subtitle") {
            window.subtitle == folder.lastPathComponent + " · second-branch"
        }
        try git(["switch", "--detach", "-q", "HEAD"])
        expect("A detached checkout names the commit in the subtitle") {
            let prefix = folder.lastPathComponent + " · Detached at "
            guard window.subtitle.hasPrefix(prefix) else { return false }
            let hash = window.subtitle.dropFirst(prefix.count)
            return hash.count >= 4 && hash.allSatisfy(\.isHexDigit)
        }
        try git(["switch", "-q", "second-branch"])
        doc.editor.text = "first\nchanged\nlast\nextra\n"
        expect("Unsaved replacements and additions have distinct Git marks") {
            doc.editor.gitMark(atLine: 1) == 2 && doc.editor.gitMark(atLine: 3) == 1
        }
        let file = try requireValue(doc.fileURL, "Git fixture file")
        let savedBytes = try Data(contentsOf: file)
        check(savedBytes == Data(original.utf8), "Reading Git marks preserves the saved file")
        try Data(doc.editor.text.utf8).write(to: file)
        try git(["add", "--", "marks.txt"])
        browser.refresh(nil)
        expect("Staged changes remain marked") { doc.editor.gitMarginVisible && doc.editor.gitMark(atLine: 1) == 2 }
        try git(["commit", "-qm", "Apply fixture"])
        expect("A new local commit clears the marks without a document edit") {
            doc.editor.gitMarginVisible && doc.editor.gitMark(atLine: 1) == 0 && doc.editor.gitMark(atLine: 3) == 0
        }
        doc.editor.text = "first\nlast\nextra\n"
        expect("Removing a line marks the surviving neighbour") { doc.editor.gitMark(atLine: 1) == 4 }
        try browser.store.removeFolder(folder)
        doc.refreshGitChanges()
        tab.host.metadataChanged()
        check(window.subtitle.isEmpty, "Removing the folder clears the subtitle")
        check(
            !doc.editor.gitMarginVisible && doc.editor.gitMark(atLine: 1) == 0,
            "Removing the workspace root clears Git marks and permission")
    }
    static func run(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        try core()
        let window = try requireValue(host.window, "fixture: workspace window")
        let browser = app.workspaceBrowser
        try gitMarks(in: root.appendingPathComponent("git-marks"), browser: browser)
        let folder = root.appendingPathComponent("sidebar")
        let originalSize = window.contentView?.bounds.size ?? NSSize(width: 1080, height: 720)
        // Room that does not depend on the display; the too-small cases below inject their own.
        let restoreRoom = WorkspaceRoom.grant(host)
        try WorkspaceRoom.resize(window, to: NSSize(width: 1400, height: 700))
        defer {
            restoreRoom()
            browser.hide()
            _ = host.setEditorLayout(.single)
            window.setContentSize(originalSize)
        }
        let lines = (1...400).map { "line \($0)" }.joined(separator: "\n")
        let (plain, plainTab) = try open("plain.txt", lines, in: folder)
        let (notes, notesTab) = try open("notes.md", "# Notes\n\nSome text.\n", in: folder)
        try Data("other\n".utf8).write(to: folder.appendingPathComponent("other.txt"))
        defer {
            NSDocumentController.shared.documents.filter { $0.fileURL?.path.hasPrefix(folder.path) == true }
                .forEach { $0.close() }
        }
        host.activate(plainTab)
        let editor = plainTab.primaryEditor
        _ = editor.replaceSelection("typed ")
        _ = editor.setSelectionAnchor(40, caret: 55)
        window.makeFirstResponder(plainTab.keyboardFocusView)
        let sourceCommands = SourceAction.allCases.filter { $0 != .symbolLink && $0 != .excerpts }.map { $0.item() }
        check(
            sourceCommands.allSatisfy(plainTab.validateMenuItem)
                && !plainTab.validateMenuItem(SourceAction.symbolLink.item())
                && !plainTab.validateMenuItem(SourceAction.excerpts.item()),
            "a saved plain-text selection offers range linking and has no indexed symbol command")
        _ = editor.setSelectionAnchor(55, caret: 55)
        let lineTitle = "Copy Link to Line \(editor.statusInfo.line)"
        let caretMenu = editor.sourceActions?() ?? []
        check(
            caretMenu.map(\.title) == [lineTitle, "Check Spelling in Document…"],
            "a saved caret offers the exact target line")
        _ = editor.setSelectionAnchor(40, caret: 55)
        let selectedMenu = editor.sourceActions?() ?? []
        check(
            selectedMenu.map(\.title) == [
                "Share Selection…", "Drag Excerpt…", "Copy for This Mac Only", "Add to Excerpts", lineTitle,
                "Copy Link to Selection",
                "Check Spelling in Selection…",
                "Check Spelling in Document…",
                "Detect Useful Information…",
                "Map an Address…",
                "Translate Selection…"
            ]
                && !caretMenu.contains(where: plainTab.validateMenuItem),
            "changing the selection invalidates an open context menu and a fresh one targets the new passage")
        _ = editor.setSelectionAnchor(41, caret: 54)
        check(!selectedMenu.contains(where: plainTab.validateMenuItem), "a stale menu cannot act on a new passage")
        _ = editor.setSelectionAnchor(40, caret: 55)

        editor.restoreClosedTabView(anchor: 40, caret: 55, firstVisibleLine: 120)
        window.contentView?.layoutSubtreeIfNeeded()
        struct Snapshot: Equatable {
            let anchor: Int, caret: Int, line: Int, revision: UInt64, text: String
        }
        func snapshot() -> Snapshot {
            Snapshot(
                anchor: editor.selectionAnchor, caret: editor.selectionCaret, line: editor.firstVisibleLine,
                revision: UInt64(editor.revision), text: editor.text)
        }
        window.makeFirstResponder(plainTab.keyboardFocusView)
        let before = snapshot(), activeBefore = host.model.activeTab?.id
        check(
            before.line == 120 && before.text == "typed " + lines,
            "fixture: the editor is scrolled, has a selection and one edit to undo")
        let windowsBefore = NSApp.windows.count
        // Never shown: nothing is written about it.
        check(
            !host.isSidebarShown && host.sidebarSplit.sidebar == nil && !browser.isShown,
            "the sidebar is hidden until it is asked for")
        check(
            host.captureSessionLayout().sidebarShown == nil && host.captureSessionLayout().sidebarWidth == nil,
            "a workspace that never showed the sidebar captures no sidebar state")
        let untouched = WorkspaceLayoutState(
            layout: .single, focusedGroup: .first,
            groups: [
                .init(slot: .first, activeTabIndex: nil, tabs: [])
            ])
        host.applySidebar(from: untouched)
        check(!host.isSidebarShown, "a saved layout without the keys loads with the sidebar hidden")
        check(
            window.contentMinSize == NSSize(width: 800, height: 500),
            "fixture: the window minimum is the editor groups' own while the sidebar is hidden")

        // The View menu item is a toggle with a checkmark (DS-22).
        let toggle = try item(["View", "Workspace Browser"])
        check(
            toggle.target === browser && toggle.action == #selector(WorkspaceBrowserController.show(_:))
                && toggle.keyEquivalent.isEmpty,
            "View > Workspace Browser is the existing item, with its command identity and no shortcut")
        check(browser.validateMenuItem(toggle) && toggle.state == .off, "the item has no checkmark while hidden")
        check(choose(toggle), "fixture: choose View > Workspace Browser")
        window.contentView?.layoutSubtreeIfNeeded()
        let sidebar = try requireValue(host.sidebarSplit.sidebar, "the sidebar is docked in the workspace window")
        check(
            window.minFullScreenContentSize == NSSize(width: 800, height: 500)
                && window.contentMinSize.width > window.minFullScreenContentSize.width,
            "109 a full-screen tile can admit the editor groups and defer the sidebar")
        check(
            host.isSidebarShown && browser.isShown && sidebar === browser.sidebarView && sidebar.window === window
                && sidebar.isDescendant(of: window.contentView!),
            "choosing it shows the browser inside the workspace window's content")
        check(browser.validateMenuItem(toggle) && toggle.state == .on, "the checkmark follows: shown")
        check(
            NSApp.windows.count == windowsBefore
                && !NSApp.windows.contains { $0 is NSPanel && $0.isVisible && $0.title == "Workspace" },
            "no floating browser panel is opened")
        check(
            window.firstResponder === browser.outline,
            "asking for the browser by command moves the keyboard to its list")
        check(
            snapshot() == before && host.model.activeTab?.id == activeBefore,
            "showing changes neither the selection, the scroll position, Undo nor the active tab")

        check(
            !sourceCommands.contains(where: plainTab.validateMenuItem) && plainTab.selectionForSharing() == nil,
            "the focused sidebar cannot copy or share a stale editor selection or path")
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(sourceCommands.allSatisfy(plainTab.validateMenuItem), "returning to source restores its commands")
        window.makeFirstResponder(browser.outline)

        // Accessibility (DS-70) and layout (DS-67).
        check(
            sidebar.isAccessibilityElement() && sidebar.accessibilityRole() == .group
                && sidebar.accessibilityLabel() == "Workspace Browser",
            "the sidebar is a group named Workspace Browser")
        check(
            browser.outline.accessibilityLabel() == "Workspace files" && browser.outline.allowsTypeSelect,
            "its list is a labelled outline that supports type-select")
        let groups = host.groupContainer
        check(
            abs(frame(sidebar).minX) < 0.5 && frame(sidebar).maxX <= frame(groups).minX
                && abs(frame(sidebar).width - CGFloat(WorkspaceSidebarGeometry.defaultWidth)) < 0.5
                && abs(frame(groups).maxX - window.contentView!.bounds.maxX) < 0.5,
            "it sits at the left edge at its default width and the editor groups take the rest")
        /// Presses Tab or Shift-Tab from the sidebar's list until the keyboard leaves the sidebar.
        func tabOut(forward: Bool) throws -> Bool {
            window.makeFirstResponder(browser.outline)
            for _ in 0..<8 where host.sidebarHasKeyboard {
                let responder = try requireValue(window.firstResponder as? NSView, "fixture: key view in the sidebar")
                responder.keyDown(
                    with: try key(48, forward ? "\t" : "\u{19}", in: window, flags: forward ? [] : .shift))
            }
            return !host.sidebarHasKeyboard
        }
        check(
            browser.outline.canBecomeKeyView && window.firstResponder === browser.outline,
            "the outline is ready for keyboard navigation")
        check(
            try tabOut(forward: true) && keyboard(in: plainTab.keyboardFocusView, of: host),
            "Tab past the sidebar's last control reaches the text")
        check(
            try tabOut(forward: false) && keyboard(in: plainTab.keyboardFocusView, of: host),
            "Shift-Tab before its first control reaches the text")
        // The target is found at the key press, so it follows the tab, its mode and its closing.
        host.activate(notesTab)
        for forward in [true, false] {
            check(
                try tabOut(forward: forward) && keyboard(in: notesTab.keyboardFocusView, of: host)
                    && !keyboard(in: plainTab.presentationRoot, of: host),
                "after a tab switch \(forward ? "Tab" : "Shift-Tab") reaches the tab now showing, not the one before")
        }
        check(notesTab.setViewMode(.preview, movingFocus: false), "fixture: the active tab shows Preview")
        let previewFocus = notesTab.keyboardFocusView
        for forward in [true, false] {
            check(
                try tabOut(forward: forward) && keyboard(in: previewFocus, of: host) && previewFocus.window === window
                    && !notesTab.primaryEditor.isDescendant(of: previewFocus),
                "after a change to Preview \(forward ? "Tab" : "Shift-Tab") reaches the preview, not the hidden source")
        }
        check(notesTab.setViewMode(.source, movingFocus: false), "fixture: back to Source")
        for forward in [true, false] {
            check(
                try tabOut(forward: forward) && keyboard(in: notesTab.primaryEditor, of: host),
                "and back in Source \(forward ? "Tab" : "Shift-Tab") reaches the editor, not the removed preview")
        }
        let (closing, closingTab) = try open(
            "closing.txt", "closing\n", in: root.appendingPathComponent("sidebar-closing"))
        host.activate(closingTab)
        check(
            try tabOut(forward: true) && keyboard(in: closingTab.keyboardFocusView, of: host),
            "fixture: Tab reaches a third tab")
        window.makeFirstResponder(browser.outline)
        closing.close()
        let survivor = try requireValue(host.active, "fixture: a tab is active after the close")
        for forward in [true, false] {
            check(
                try tabOut(forward: forward) && survivor !== closingTab
                    && keyboard(in: survivor.keyboardFocusView, of: host)
                    && (window.firstResponder as? NSView)?.window === window,
                "after the active tab closes \(forward ? "Tab" : "Shift-Tab") reaches the tab that replaced it")
        }
        host.activate(plainTab)
        window.makeFirstResponder(browser.outline)
        check(
            window.contentMinSize.width == 800 + 1 + CGFloat(WorkspaceSidebarGeometry.minimumWidth)
                && window.contentMinSize.height == 500,
            "while it is shown the window minimum grows by the sidebar's minimum and its divider")

        // Escape returns the keyboard to the text and leaves the sidebar.
        browser.outline.keyDown(with: try key(53, "\u{1B}", in: window))
        check(
            keyboard(in: plainTab.activeEditor, of: host) && host.isSidebarShown,
            "Escape returns the keyboard to the text; the sidebar stays")
        check(snapshot() == before, "and the editor is as it was")

        // The same command hides it and returns the keyboard.
        check(
            choose(toggle) && !host.isSidebarShown && sidebar.window == nil, "choosing the item again hides the sidebar"
        )
        check(browser.validateMenuItem(toggle) && toggle.state == .off, "the checkmark follows: hidden")
        check(window.contentMinSize == NSSize(width: 800, height: 500), "hiding restores the usual window minimum")
        check(choose(toggle) && window.firstResponder === browser.outline, "fixture: shown again, keyboard in the list")
        check(
            choose(toggle) && !host.isSidebarShown && keyboard(in: plainTab.activeEditor, of: host),
            "hiding while the list has the keyboard returns it to the editor that had it")
        check(
            snapshot() == before && host.model.activeTab?.id == activeBefore,
            "hiding changes neither the selection, the scroll position, Undo nor the active tab")

        // Shown for another reason (Add Folder, Monitor Current File): the keyboard stays put.
        check(
            browser.reveal() && host.isSidebarShown, "a command that only needs the browser visible shows the sidebar")
        check(
            keyboard(in: plainTab.activeEditor, of: host) && NSApp.windows.count == windowsBefore,
            "without moving the keyboard and without a panel")
        browser.hide()
        let monitor = try item(["File", "External Changes", "Monitor Current File"])
        check(choose(monitor) && browser.monitor.document === plain, "fixture: Monitor Current File starts")
        check(
            host.isSidebarShown && keyboard(in: plainTab.activeEditor, of: host)
                && NSApp.windows.count == windowsBefore,
            "Monitor Current File shows the sidebar, not a panel, and leaves the keyboard in the text")
        check(choose(monitor) && browser.monitor.document == nil, "fixture: monitoring stopped")

        // Keyboard: arrows move, Return opens or selects the tab.
        // Add Folder, from the menu or from Quick Open's empty state, ends here once a folder is chosen.
        browser.hide()
        window.makeFirstResponder(plainTab.keyboardFocusView)
        try browser.addChosenFolder(folder)
        let outline = browser.outline
        func row(_ name: String) throws -> Int {
            try requireValue(
                (0..<outline.numberOfRows).first {
                    (outline.item(atRow: $0) as? WorkspaceBrowserNode)?.entry.url.lastPathComponent == name
                }, "fixture: row for \(name)")
        }
        let folderRow = try row("sidebar")
        let initialRows = outline.numberOfRows
        let section = try requireValue(
            outline.parent(forItem: outline.item(atRow: folderRow)), "the root has a section")
        check(
            browser.store.contains(folder) && host.isSidebarShown && browser.isShown
                && browser.outlineView(outline, objectValueFor: nil, byItem: section) as? String == "Folders"
                && outline.row(forItem: plain) >= 0,
            "a saved folder appears under Folders while open files remain visible")
        let rootMenu = browser.contextMenu(forRow: folderRow)
        check(
            rootMenu.item(withTitle: "Language Server…") != nil,
            "The saved folder offers its local language server controls")
        check(
            rootMenu.items.map(\.title) == [
                "Open", "New File or Folder Here…", "Refresh", "Add Folder…", "Remove Folder", "Git Change Marks",
                "Language Server…", "Add to Favorites"
            ]
                && rootMenu.items.allSatisfy(browser.validateMenuItem),
            "the saved root offers folder actions and the opt-in Git Change Marks command")
        let blankMenu = browser.contextMenu(forRow: -1)
        check(
            blankMenu.items.filter(browser.validateMenuItem).map(\.title) == ["Refresh", "Add Folder…"],
            "a context click in empty space offers only applicable actions")
        check(
            keyboard(in: plainTab.activeEditor, of: host) && NSApp.windows.count == windowsBefore
                && !NSApp.windows.contains { $0 is NSPanel && $0.isVisible && $0.title == "Workspace" },
            "without a floating panel and without taking the keyboard")
        outline.selectRowIndexes([folderRow], byExtendingSelection: false)
        window.makeFirstResponder(outline)
        let lookItem = try item(["File", "Workspace", "Quick Look Saved File"])
        check(
            lookItem.target === browser
                && lookItem.action == #selector(WorkspaceBrowserController.quickLookSelected(_:))
                && !browser.validateMenuItem(lookItem) && lookItem.keyEquivalent.isEmpty,
            "Quick Look is discoverable in the menu bar without claiming Space outside file lists or previewing folders"
        )
        outline.keyDown(with: try key(36, "\r", in: window))
        check(outline.numberOfRows == initialRows + 3, "Return on a folder opens it in place")
        outline.keyDown(with: try key(125, String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), in: window))
        check(outline.selectedRow == folderRow + 1, "the Down Arrow key moves the selection")
        outline.selectRowIndexes([try row("other.txt")], byExtendingSelection: false)
        let childMenu = browser.contextMenu(forRow: try row("other.txt"))
        let childRemove = try requireValue(
            childMenu.item(withTitle: "Remove Folder"), "fixture: nested row remove action")
        let rootRemove = try requireValue(
            rootMenu.item(withTitle: "Remove Folder"), "fixture: saved root remove action")
        check(
            !browser.validateMenuItem(childRemove) && browser.validateMenuItem(rootRemove),
            "Remove applies to the original root even when a child is selected")
        let documentsBefore = NSDocumentController.shared.documents.count
        let previewCommand = try requireValue(
            childMenu.item(withTitle: "Quick Look Saved File"), "Quick Look on a file")
        check(
            browser.validateMenuItem(previewCommand) && rootMenu.item(withTitle: previewCommand.title) == nil,
            "Quick Look applies only to saved file rows")
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(
            !browser.validateMenuItem(lookItem) && browser.validateMenuItem(previewCommand),
            "The menu bar ignores an unfocused list while the context item retains its captured row")
        window.makeFirstResponder(outline)
        check(
            lookItem.action == previewCommand.action && lookItem.toolTip?.contains("unsaved edits") == true
                && outline.accessibilityHelp()?.contains("Space") == true && choose(lookItem),
            "The menu bar and context menu share one validated Quick Look command")
        let menuPreview = try requireValue(browser.quickLook.window, "File menu opens Quick Look")
        spinUntil("Quick Look from the File menu") { browser.quickLook.presentedURL?.lastPathComponent == "other.txt" }
        check(
            menuPreview.accessibilityHelp()?.contains("Escape") == true
                && menuPreview.accessibilityHelp()?.contains("Arrow") == true,
            "Quick Look tells assistive technology how to navigate and dismiss the preview")
        menuPreview.sendEvent(try key(49, " ", in: menuPreview))
        check(
            browser.quickLook.window == nil && window.firstResponder === outline && snapshot() == before,
            "Menu preview returns to the sidebar and preserves the edited tab")
        outline.keyDown(with: try key(49, " ", in: window))
        let savedPreview = try requireValue(browser.quickLook.window, "Space opens Quick Look in the sidebar")
        spinUntil("Quick Look to receive the saved URL") {
            browser.quickLook.presentedURL?.lastPathComponent == "other.txt"
        }
        savedPreview.sendEvent(try key(53, "\u{1B}", in: savedPreview))
        let savedRow = try row("other.txt")
        check(
            browser.quickLook.window == nil && outline.selectedRow == savedRow && window.firstResponder === outline
                && NSDocumentController.shared.documents.count == documentsBefore,
            "Escape from Quick Look leaves focus and selection on the same file without opening a tab")
        outline.keyDown(with: try key(36, "\r", in: window))
        let other = try requireValue(
            NSDocumentController.shared.documents.first { $0.fileURL?.lastPathComponent == "other.txt" }
                as? TextDocument,
            "Return on a file opens it")
        check(
            NSDocumentController.shared.documents.count == documentsBefore + 1
                && (host.active?.document as? TextDocument) === other && host.isSidebarShown,
            "the file opened from the sidebar by keyboard is the active tab")
        host.activate(plainTab)
        window.makeFirstResponder(outline)
        outline.selectRowIndexes([try row("other.txt")], byExtendingSelection: false)
        outline.keyDown(with: try key(76, "\u{03}", in: window))
        check(
            NSDocumentController.shared.documents.count == documentsBefore + 1
                && (host.active?.document as? TextDocument) === other,
            "Return on a file that is already open selects its tab")
        check(
            (outline.item(atRow: outline.selectedRow) as? WorkspaceBrowserNode)?.entry.url.lastPathComponent
                == "other.txt",
            "opening a document preserves selection in the folder tree")
        other.close()
        host.activate(plainTab)
        browser.removeFolder(childRemove)
        check(browser.store.contains(folder), "a nested row cannot remove the saved root")
        browser.removeFolder(rootRemove)
        check(
            !browser.store.contains(folder)
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent("other.txt").path)
                && !browser.validateMenuItem(rootRemove),
            "the context action removes only the saved root and expires with it")

        // A right-to-left interface mirrors the sidebar and its draggable divider, including both stops.
        let rtl = WorkspaceSidebarSplit(editorArea: NSView())
        rtl.userInterfaceLayoutDirection = .rightToLeft
        rtl.frame = NSRect(x: 0, y: 0, width: 1400, height: 500)
        let rtlSidebar = NSView()
        rtl.setSidebar(rtlSidebar)
        for (x, expectedWidth) in [(1000.0, 399.0), (110.0, 480.0), (1340.0, 260.0)] {
            rtl.setPosition(x, ofDividerAt: 0)
            check(
                abs(rtlSidebar.frame.maxX - rtl.bounds.maxX) < 0.5 && abs(rtlSidebar.frame.width - expectedWidth) < 0.5
                    && abs(rtl.editorArea.frame.maxX + rtl.dividerThickness - rtlSidebar.frame.minX) < 0.5,
                "110 RTL sidebar stays at leading edge; dragging respects its actual width and both limits")
        }

        // The divider: minimum, maximum, and a width that is remembered.
        let split = host.sidebarSplit
        split.setPosition(340, ofDividerAt: 0)
        check(
            abs(sidebar.frame.width - 340) < 0.5 && abs(split.preferredWidth - 340) < 0.5, "the divider sets the width")
        split.setPosition(60, ofDividerAt: 0)
        check(
            abs(sidebar.frame.width - CGFloat(WorkspaceSidebarGeometry.minimumWidth)) < 0.5,
            "the divider stops at the sidebar's minimum width")
        window.contentView?.layoutSubtreeIfNeeded()
        let controls = descendants(sidebar).filter {
            $0 is NSScrollView || ["workspace.status", "workspace.monitorStatus"].contains($0.accessibilityIdentifier())
        }
        let controlFrames = controls.map { view in
            "\(type(of: view)) \(NSStringFromRect(view.convert(view.bounds, to: sidebar)))"
        }.joined(separator: ", ")
        check(
            controls.count == 3
                && controls.allSatisfy {
                    guard let parent = $0.superview else { return false }
                    let aligned = parent.convert($0.alignmentRect(forFrame: $0.frame), to: sidebar)
                    return sidebar.bounds.contains($0.convert($0.bounds, to: sidebar))
                        && sidebar.bounds.insetBy(dx: 7.5, dy: 7.5).contains(aligned)
                }
                && !controls.indices.contains { a in
                    controls.indices.contains { b in a < b && frame(controls[a]).intersects(frame(controls[b])) }
                },
            "the list and both status labels fit at minimum width without overlap: \(controlFrames), bounds \(sidebar.bounds)"
        )
        check(
            !descendants(sidebar).contains { $0 is NSPopUpButton || ($0 as? NSButton)?.title == "Refresh" },
            "navigation and workspace actions no longer require permanent button rows")
        split.setPosition(900, ofDividerAt: 0)
        check(
            abs(sidebar.frame.width - CGFloat(WorkspaceSidebarGeometry.maximumWidth)) < 0.5
                && frame(groups).width >= 800,
            "and at its maximum width, with the editor groups keeping theirs")
        split.setPosition(340, ofDividerAt: 0)
        try WorkspaceRoom.resize(window, to: NSSize(width: 1500, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        check(abs(sidebar.frame.width - 340) < 0.5, "resizing the window keeps the sidebar's width")
        try WorkspaceRoom.resize(window, to: NSSize(width: 1400, height: 700))

        // Width and visibility survive a save and restore of the layout.
        let saved = try WorkspaceLayoutState.decoded(host.captureSessionLayout().encoded())
        check(saved.sidebarShown == true && saved.sidebarWidth == 340, "the layout captures shown and the width")
        browser.hide()
        let savedHidden = try WorkspaceLayoutState.decoded(host.captureSessionLayout().encoded())
        check(
            savedHidden.sidebarShown == false && savedHidden.sidebarWidth == 340,
            "a hidden sidebar is captured as hidden, with its width kept")
        split.preferredWidth = CGFloat(WorkspaceSidebarGeometry.defaultWidth)
        window.makeFirstResponder(plainTab.keyboardFocusView)
        host.applySidebar(from: saved)
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            host.isSidebarShown && abs((host.sidebarSplit.sidebar?.frame.width ?? 0) - 340) < 0.5,
            "restoring the saved layout shows the sidebar at its saved width")
        check(
            keyboard(in: plainTab.activeEditor, of: host) && snapshot() == before,
            "a restored sidebar does not take the keyboard or disturb the editor")
        host.applySidebar(from: untouched)
        check(host.isSidebarShown, "a layout without the keys leaves a shown sidebar as it is")
        host.applySidebar(from: savedHidden)
        check(!host.isSidebarShown, "restoring a layout saved with the sidebar hidden hides it")

        // A screen too small for the sidebar: refused, nothing changes.
        check(
            !host.setSidebarShown(true, availableContent: TabGroupExtent(width: 1000, height: 700))
                && !host.isSidebarShown && host.lastTabMessage.contains("cannot fit the Workspace Browser")
                && host.lastTabMessage.contains("It will appear when there is room")
                && !host.lastTabMessage.contains("Nothing changed"),
            "a screen that cannot fit the sidebar defers it, and the message says it will appear when there is room")
        check(snapshot() == before, "and the editor is as it was")
        host.setSidebarShown(false)

        // A restored sidebar that does not fit is kept, and shown when it next fits.
        host.sidebarAvailableContent = { TabGroupExtent(width: 1000, height: 700) }
        host.showTabMessage("fixture: status before the restore")
        let announcedBeforeRestore = NativeFixtureEnvironment.announcements.count
        host.applySidebar(from: saved)
        check(
            !host.isSidebarShown && host.sidebarAwaitsRoom && !browser.isShown,
            "a saved sidebar is not shown on a display too small for it")
        check(
            host.lastTabMessage == "fixture: status before the restore"
                && NativeFixtureEnvironment.announcements.count == announcedBeforeRestore,
            "and a restore that defers it shows and announces nothing")
        let waitingBytes = try host.captureSessionLayout().encoded()
        let waiting = try WorkspaceLayoutState.decoded(waitingBytes)
        let waitingKeys = try requireValue(
            JSONSerialization.jsonObject(with: waitingBytes) as? [String: Any], "fixture: layout as JSON")
        check(
            waiting.sidebarShown == false && waiting.sidebarAwaitsRoom == true && waiting.sidebarWidth == 340
                && waitingKeys["sidebarShown"] as? Bool == false && waitingKeys["sidebarAwaitsRoom"] as? Bool == true,
            "the layout records it as waiting for room, not as shown: a build without the key reads hidden")
        check(
            try LastSessionLayout.decode(LastSessionLayout(files: [], layout: waiting).encoded()).layout
                .sidebarAwaitsRoom == true,
            "the automatic launch file keeps the waiting request")
        // Restored again on the same small display: still waiting, still silent.
        host.setSidebarShown(false)
        host.applySidebar(from: waiting)
        check(
            !host.isSidebarShown && host.sidebarAwaitsRoom
                && host.lastTabMessage == "fixture: status before the restore"
                && NativeFixtureEnvironment.announcements.count == announcedBeforeRestore,
            "a later launch restores the waiting request without repeating any message")
        // The menu shows the waiting state and choosing the item withdraws the request.
        check(
            browser.validateMenuItem(toggle) && toggle.state == .mixed && toggle.title == "Workspace Browser"
                && toggle.toolTip == WorkspaceBrowserController.awaitingRoomHelp,
            "while it waits the menu item carries a mixed mark and a tooltip that says why")
        check(
            choose(toggle) && !host.isSidebarShown && !host.sidebarAwaitsRoom
                && host.lastTabMessage == "The Workspace Browser will stay hidden.",
            "choosing the item again withdraws the request and says so")
        check(
            browser.validateMenuItem(toggle) && toggle.state == .off && toggle.toolTip == nil,
            "the mark and the tooltip are gone")
        let withdrawn = try WorkspaceLayoutState.decoded(host.captureSessionLayout().encoded())
        check(
            withdrawn.sidebarShown == false && withdrawn.sidebarAwaitsRoom == nil,
            "a withdrawn request is saved as hidden, with no waiting key")
        host.sidebarAvailableContent = { TabGroupExtent(width: 1400, height: 700) }
        host.reconcileSidebarWithRoom()
        check(!host.isSidebarShown, "and a larger display does not open a sidebar whose request was withdrawn")
        // Asked for again on the small display, by the command this time.
        host.sidebarAvailableContent = { TabGroupExtent(width: 1000, height: 700) }
        check(
            choose(toggle) && !host.isSidebarShown && host.sidebarAwaitsRoom
                && host.lastTabMessage.contains("It will appear when there is room")
                && browser.validateMenuItem(toggle) && toggle.state == .mixed,
            "asking by command where there is no room defers the request and says it will appear when there is room")
        host.reconcileSidebarWithRoom()
        check(!host.isSidebarShown, "nothing changes while the room is the same")
        window.makeFirstResponder(plainTab.keyboardFocusView)
        host.sidebarAvailableContent = { TabGroupExtent(width: 1400, height: 700) }
        host.reconcileSidebarWithRoom()
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            host.isSidebarShown && !host.sidebarAwaitsRoom
                && abs((host.sidebarSplit.sidebar?.frame.width ?? 0) - 340) < 0.5
                && keyboard(in: plainTab.activeEditor, of: host),
            "when it fits again the sidebar returns at its saved width, without taking the keyboard")

        // A launch-style restore: the sidebar is applied before any document is active.
        check(try tabOut(forward: true) && keyboard(in: plainTab.keyboardFocusView, of: host), "fixture: Tab works")
        browser.hide()
        host.applySidebar(from: saved)
        host.activate(notesTab)
        for forward in [true, false] {
            check(
                try tabOut(forward: forward) && host.isSidebarShown
                    && keyboard(in: notesTab.keyboardFocusView, of: host),
                "after a restored layout showed the sidebar \(forward ? "Tab" : "Shift-Tab") reaches the tab opened since"
            )
        }
        host.activate(plainTab)

        // A window that cannot grow (a full-screen tile) and is too narrow: hidden, kept, returned.
        window.makeFirstResponder(browser.outline)
        host.sidebarAvailableContent = { TabGroupExtent(width: 1060, height: 700) }
        host.reconcileSidebarWithRoom()
        check(
            !host.isSidebarShown && host.sidebarAwaitsRoom && host.sidebarSplit.sidebar == nil
                && host.lastTabMessage.contains("hidden because this window cannot fit it"),
            "a shown sidebar is hidden, with a message, when the window can no longer hold its minimum")
        check(
            keyboard(in: plainTab.activeEditor, of: host) && snapshot() == before
                && window.contentMinSize == NSSize(width: 800, height: 500),
            "the keyboard returns to the text, the editor is as it was and the window minimum is the editors' own")
        check(
            host.captureSessionLayout().sidebarShown == false && host.captureSessionLayout().sidebarAwaitsRoom == true,
            "and it is recorded as waiting for room")
        host.sidebarAvailableContent = { TabGroupExtent(width: 1061, height: 500) }
        host.reconcileSidebarWithRoom()
        check(
            host.isSidebarShown && !host.sidebarAwaitsRoom && keyboard(in: plainTab.activeEditor, of: host),
            "at exactly the minimum it is shown again")
        host.sidebarAvailableContent = { TabGroupExtent(width: 1400, height: 700) }
        check(host.setEditorLayout(.grid2x2), "fixture: four groups fit beside the sidebar")
        check(host.isSidebarShown && host.setEditorLayout(.single), "fixture: back to one group, sidebar kept")
        check(
            choose(toggle) && !host.isSidebarShown && !host.sidebarAwaitsRoom,
            "hiding by command is not kept as waiting")
        host.sidebarAvailableContent = { TabGroupExtent(width: 1000, height: 700) }
        host.reconcileSidebarWithRoom()
        host.sidebarAvailableContent = { WorkspaceRoom.generous }
        host.reconcileSidebarWithRoom()
        check(!host.isSidebarShown, "a sidebar the person hid does not come back by itself")

        // The smallest window: sidebar, two editor groups, source and preview (DS-67).
        check(host.setEditorLayout(.twoColumns), "fixture: two editor groups")
        let notesID = try requireValue(notesTab.tabID, "fixture: notes tab")
        host.moveTabs([notesID], target: notesID, to: .second)
        let moved = try requireValue(
            host.model.groups.first { $0.slot == .second }?.activeTab.flatMap { host.presentation(for: $0) },
            "fixture: notes in the second group")
        check(moved.setViewMode(.both), "fixture: the second group shows Both")
        window.setContentSize(NSSize(width: 800, height: 500))
        check(host.setSidebarShown(true), "fixture: the sidebar is shown in a window at the editors' minimum")
        let minimum = window.contentMinSize
        check(
            minimum.width == 800 + 1 + CGFloat(WorkspaceSidebarGeometry.minimumWidth)
                && (window.contentView?.bounds.width ?? 0) >= minimum.width,
            "showing the sidebar in a window too narrow for it grows the window to the new minimum")
        window.setContentSize(minimum)
        split.preferredWidth = CGFloat(WorkspaceSidebarGeometry.maximumWidth)
        window.contentView?.layoutSubtreeIfNeeded()
        let docked = try requireValue(split.sidebar, "fixture: docked sidebar")
        let first = try requireValue(host.groupSurfaces[.first], "fixture: first group")
        let second = try requireValue(host.groupSurfaces[.second], "fixture: second group")
        let preview = try requireValue(moved.viewContainer.preview, "fixture: preview pane")
        let panes: [(String, NSView, CGFloat)] = [
            ("sidebar", docked, CGFloat(WorkspaceSidebarGeometry.minimumWidth)),
            ("group 1", first, CGFloat(TabGroupGeometry.minimumPane.width)),
            ("source", moved.viewContainer.source, DocumentViewContainer.minimumPaneWidth),
            ("preview", preview, DocumentViewContainer.minimumPaneWidth)
        ]
        let content = window.contentView!.bounds
        check(
            abs(content.width - minimum.width) < 0.5 && panes.allSatisfy { frame($0.1).width >= $0.2 - 0.5 }
                && frame(second).width >= CGFloat(TabGroupGeometry.minimumPane.width) - 0.5,
            "at the minimum window size with two groups and Both, every pane keeps its minimum width: "
                + panes.map { "\($0.0) \(Int(frame($0.1).width))" }.joined(separator: ", "))
        check(
            abs(frame(docked).width - CGFloat(WorkspaceSidebarGeometry.minimumWidth)) < 0.5,
            "the sidebar gives up its extra width first")
        check(
            panes.allSatisfy { content.contains(frame($0.1)) }
                && !panes.indices.contains { a in
                    panes.indices.contains { b in
                        a < b && frame(panes[a].1).insetBy(dx: 0.5, dy: 0.5).intersects(frame(panes[b].1))
                    }
                }
                && frame(second).contains(frame(moved.viewContainer.source)) && frame(second).contains(frame(preview)),
            "and nothing overlaps: sidebar, first group, source and preview are side by side inside the window")
        browser.hide()
        check(
            window.contentMinSize == NSSize(width: 800, height: 500),
            "hiding the sidebar returns the window minimum to the editor groups' own, never lower")
        check(moved.setViewMode(.source), "fixture: back to Source")
        host.moveTabs([try requireValue(moved.tabID, "fixture: moved tab")], target: moved.tabID!, to: .first)
        check(host.setEditorLayout(.single), "fixture: back to one group")

        // The same at the minimum with one, two and four groups, every group showing Both.
        var marked = [notesTab]
        for index in 2...4 {
            marked.append(try open("notes\(index).md", "# Notes \(index)\n\nText.\n", in: folder).1)
        }
        for layout in [LayoutKind.single, .twoColumns, .grid2x2] {
            check(host.setEditorLayout(layout), "fixture: \(layout)")
            for (slot, tab) in zip(host.model.groups.map(\.slot), marked) where slot != .first {
                let id = try requireValue(tab.tabID, "fixture: tab to move")
                host.moveTabs([id], target: id, to: slot)
            }
            host.activate(marked[0])
            let shown = try host.model.groups.map { group in
                try requireValue(
                    group.activeTab.flatMap { host.presentation(for: $0) }, "fixture: active tab of \(group.slot)")
            }
            check(shown.allSatisfy { $0.setViewMode(.both, movingFocus: false) }, "fixture: every group shows Both")
            check(host.setSidebarShown(true), "fixture: sidebar shown with \(layout)")
            let least = window.contentMinSize
            check(
                least == NSSize(width: 1061, height: 500),
                "\(layout): the window minimum with the sidebar is 1061 by 500")
            window.setContentSize(least)
            split.preferredWidth = CGFloat(WorkspaceSidebarGeometry.maximumWidth)
            window.contentView?.layoutSubtreeIfNeeded()
            let bounds = window.contentView!.bounds
            let side = try requireValue(split.sidebar, "fixture: docked sidebar")
            let surfaces = try host.model.groups.map {
                try requireValue(host.groupSurfaces[$0.slot], "fixture: surface")
            }
            var leaves: [(String, NSView)] = [("sidebar", side)]
            var inside = true
            for (index, tab) in shown.enumerated() {
                let pane = try requireValue(tab.viewContainer.preview, "fixture: preview pane \(index + 1)")
                leaves += [("source \(index + 1)", tab.viewContainer.source), ("preview \(index + 1)", pane)]
                inside =
                    inside && frame(surfaces[index]).contains(frame(tab.viewContainer.source))
                    && frame(surfaces[index]).contains(frame(pane))
                    && frame(pane).width >= DocumentViewContainer.minimumPaneWidth - 0.5
                    && frame(tab.viewContainer.source).width >= DocumentViewContainer.minimumPaneWidth - 0.5
            }
            check(
                bounds.size == least && abs(frame(side).width - 260) < 0.5
                    && surfaces.allSatisfy {
                        frame($0).width >= CGFloat(TabGroupGeometry.minimumPane.width) - 0.5
                            && frame($0).height >= CGFloat(TabGroupGeometry.minimumPane.height) - 0.5
                    } && inside,
                "\(layout) at 1061 by 500: the sidebar is 260, every group at least 320 by 200, every source and preview at least 120 and inside its group: "
                    + surfaces.map { "\(Int(frame($0).width))x\(Int(frame($0).height))" }.joined(separator: " "))
            check(
                leaves.allSatisfy { bounds.contains(frame($0.1)) }
                    && !leaves.indices.contains { a in
                        leaves.indices.contains { b in
                            a < b && frame(leaves[a].1).insetBy(dx: 0.5, dy: 0.5).intersects(frame(leaves[b].1))
                        }
                    },
                "\(layout): sidebar, sources and previews never overlap")
            browser.hide()
            check(shown.allSatisfy { $0.setViewMode(.source, movingFocus: false) }, "fixture: back to Source")
            try WorkspaceRoom.resize(window, to: NSSize(width: 1400, height: 700))
        }
        check(host.setEditorLayout(.single), "fixture: one group again")
        host.activate(plainTab)
        try browser.addChosenFolder(folder)
        try sidebarFavorites(in: root, browser: browser, window: window)
        try checkLanguageServer(in: folder, browser: browser, menu: browser.contextMenu(forRow: try row("sidebar")))
        try createBeside(in: folder, browser: browser, host: host, folderRow: try row("sidebar"))
        try browser.store.removeFolder(folder)
        check(
            snapshot().revision == before.revision
                && editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo")) && editor.text == lines,
            "after all of it the document is unedited and Undo still steps back the one edit made before")
        _ = notes
        try documentOutline(in: root.appendingPathComponent("outline"), browser: browser, host: host, window: window)
    }

    private static func documentOutline(
        in folder: URL, browser: WorkspaceBrowserController, host: WorkspaceWindowController, window: NSWindow
    ) throws {
        browser.hide()
        let toggle = try item(["View", "Show", "Document Outline"])
        let source =
            "# Overview 🦊\r\n\r\n## Details\r\nFirst\r\n\r\n```\r\n# Example\r\n```\r\n\r\n## Details\r\nSecond\r\n\r\nEnd\r\n===\r\n"
        let (doc, pane) = try open("Guide.md", source, in: folder)
        let (code, other) = try open(
            "Release.py", "def outer():\n    def nested():\n        return 1\n    return nested()\n", in: folder)
        defer {
            browser.hide()
            code.close()
            doc.close()
        }
        check(host.setEditorLayout(.twoColumns), "101 fixture: two groups")
        let otherID = try requireValue(other.tabID, "101 fixture: Python tab")
        host.moveTabs([otherID], target: otherID, to: .second)
        host.activate(pane)
        let editor = pane.activeEditor
        let revision = editor.revision
        let selection = editor.selectionSnapshot
        check(
            browser.validateMenuItem(toggle) && toggle.state == .off && choose(toggle)
                && browser.validateMenuItem(toggle) && toggle.state == .on,
            "101 the native View toggle docks the outline")
        let panel = try requireValue(browser.documentOutline, "101 the document outline is available")
        let list = panel.list
        func waitForRows(_ count: Int) throws {
            let deadline = Date(timeIntervalSinceNow: 10)
            repeat {
                if panel.hasCurrentRows && list.numberOfRows == count { return }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            } while Date() < deadline
            try require(
                false, "101 expected \(count) outline rows, got \(list.numberOfRows) with \(panel.status.stringValue)")
        }
        try waitForRows(4)
        check(
            window.firstResponder === list && list.accessibilityLabel() == "Document Outline"
                && list.accessibilityHelp()?.contains("Return") == true && editor.selectionSnapshot == selection,
            "101 the named keyboard list receives focus without editing or selecting the source")
        check(
            list.level(forRow: 1) == 1 && list.level(forRow: 2) == 1 && list.level(forRow: 3) == 0,
            "101 Markdown nesting ignores fenced examples and includes Setext headings")
        let root = try requireValue(list.item(atRow: 0) as? NSObject, "101 Overview row")
        list.keyDown(with: try key(48, "\u{19}", in: window, flags: .shift))
        check(window.firstResponder === browser.outline, "101 Shift-Tab returns to workspace files")
        browser.outline.keyDown(with: try key(48, "\t", in: window))
        check(window.firstResponder === list, "101 Tab reaches headings from workspace files")
        list.keyDown(with: try key(53, "\u{1B}", in: window))
        check(keyboard(in: editor, of: host) && browser.isShown, "101 Escape returns to the source and keeps the tree")
        let second = try requireValue(source.range(of: "Second"), "101 fixture: second section")
        let byte = source[..<second.lowerBound].utf8.count
        _ = editor.setSelectionAnchor(byte, caret: byte)
        pane.refreshStatusDetails()
        check(
            list.selectedRow == 2 && panel.status.stringValue.contains("Details")
                && list.item(atRow: 0) as? NSObject === root && keyboard(in: editor, of: host),
            "101 the current section follows the caret without rebuilding or moving focus")
        try WorkspaceRoom.resize(window, to: window.contentMinSize)
        try inspectOutline(window, browser: browser, panel: panel)
        check(pane.setViewMode(.preview), "101 fixture: Preview only")
        check(list.menuForRow?(1) == nil, "102 Preview alone offers no source move")
        window.makeFirstResponder(list)
        list.keyDown(with: try key(53, "\u{1B}", in: window))
        check(pane.viewMode == .preview && pane.previewHasFocus, "101 Escape in Preview leaves the source hidden")
        window.makeFirstResponder(list)
        list.selectRowIndexes([2], byExtendingSelection: false)
        let expected = try requireValue(
            source.range(of: "Details", options: .backwards), "101 fixture: duplicate title")
        list.keyDown(with: try key(36, "\r", in: window))
        check(
            editor.selectionStart == source[..<expected.lowerBound].utf8.count && editor.selectedText == "Details"
                && editor.revision == revision && !doc.isDocumentEdited && keyboard(in: editor, of: host)
                && pane.viewMode == .both,
            "101 Return reveals source and selects the exact second title after a Unicode prefix in Scintilla bytes")
        check(pane.setViewMode(.source), "101 fixture: back to source")
        // The outline gets the completed index directly, even with status polling suspended.
        let polling = pane.statusTimerInterval
        pane.stopStatusTimer()
        pane.statusTimerInterval = nil
        defer { pane.statusTimerInterval = polling }
        list.collapseItem(root)
        check(list.numberOfRows == 2, "101 disclosure closes the current branch")
        _ = editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength)
        check(editor.replaceSelection("More"), "101 fixture: edit at EOF")
        let afterEdit = editor.selectionSnapshot
        pane.refreshStatusDetails()
        check(
            !panel.hasCurrentRows && list.numberOfRows == 2,
            "101 the previous rows stay visible but inert while reindexing")
        list.keyDown(with: try key(36, "\r", in: window))
        check(editor.selectionSnapshot == afterEdit, "101 a stale outline cannot redirect the edited selection")
        try waitForRows(2)
        check(
            !list.isItemExpanded(list.item(atRow: 0)) && keyboard(in: editor, of: host)
                && list.item(atRow: 0) as? NSObject === root && !pane.statusTimerActive,
            "101 index publication preserves closed branches and editor focus without a status timer")
        let first = try requireValue(list.item(atRow: 0), "101 updated heading")
        list.expandItem(first)
        try waitForRows(4)
        check(
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo")) && editor.text == source,
            "101 updating and disclosing the outline leaves source Undo intact")
        host.focusGroup(.second)
        try waitForRows(2)
        check(
            list.level(forRow: 1) == 1 && host.active?.document === code
                && panel.heading.stringValue.contains(code.displayName),
            "101 the other group shows nested symbols from its own source")
        let secondEditor = try requireValue(host.active?.activeEditor, "101 active Python editor")
        check(list.menuForRow?(1) == nil, "102 Python symbols remain navigation only")
        let inner = try requireValue(code.declarationLocations.first { $0.title == "nested" }, "101 nested function")
        let end = NSMaxRange(inner.scope)
        _ = secondEditor.setSelectionAnchor(end, caret: end)
        host.active?.refreshStatusDetails()
        check(
            list.selectedRow == 0 && panel.status.stringValue.contains("outer"),
            "101 the end of a nested declaration belongs to the enclosing function")
        window.makeFirstResponder(list)
        list.selectRowIndexes([1], byExtendingSelection: false)
        list.keyDown(with: try key(36, "\r", in: window))
        check(
            secondEditor.selectedText == "nested" && keyboard(in: secondEditor, of: host)
                && editor.text == source, "101 a symbol jump targets only the active group")
        host.activate(pane)
        try waitForRows(4)
        try moveSections(in: folder, panel: panel, host: host, window: window)
        host.activate(pane)
        try waitForRows(4)
        let largeText =
            String(
                repeating: String(repeating: "x", count: 255) + "\n",
                count: SizePolicy.standard.functionNavigation / 256) + "x"
        let (large, largeTab) = try open("Large.txt", largeText, in: folder)
        host.activate(largeTab)
        check(
            list.numberOfRows == 0 && panel.status.stringValue.contains("2 MiB") && !panel.hasCurrentRows,
            "101 an oversized document clears prior rows before any outline capture")
        large.close()
        let chapters = (1...1_000).map { "# Chapter \($0)\n\n## Topic \($0)\n\nBody.\n" }.joined()
        let (long, longTab) = try open("Chapters.md", chapters, in: folder)
        defer { long.close() }
        let clock = ProcessInfo.processInfo
        let started = clock.systemUptime
        host.activate(longTab)
        try waitForRows(2_000)
        let loaded = clock.systemUptime
        let chapter = try requireValue(list.item(atRow: 0) as? NSObject, "101 first chapter")
        let last = longTab.activeEditor.byteLength
        for i in 0..<100 {
            let position = last - (i % 4)
            _ = longTab.activeEditor.setSelectionAnchor(position, caret: position)
            host.refreshDocumentOutline()
        }
        let measured = clock.systemUptime
        print(
            "OUTLINE 2000 rows, indexed and shown in \(loaded-started)s, 100 caret updates in one section in \(measured-loaded)s"
        )
        check(
            list.selectedRow == 1_999 && list.item(atRow: 0) as? NSObject === chapter
                && longTab.activeEditor.text == chapters && !long.isDocumentEdited,
            "101 large outline follows the last section without rebuilding its rows or editing")
        let rotor = RotorIndex()
        let cold = clock.systemUptime
        let targets = rotor.structure(long, headings: true)
        let warm = clock.systemUptime
        var total = 0
        for _ in 0..<100 { total += rotor.structure(long, headings: true).count }
        let done = clock.systemUptime
        print("ROTOR 2000 headings, first query in \(warm-cold)s, 100 repeated queries in \(done-warm)s")
        check(
            total == 200_000 && targets.count == 2_000 && targets.last?.label == "Topic 1000"
                && targets.last?.range == (chapters as NSString).range(of: "Topic 1000")
                && rotor.structure(long, headings: false).isEmpty,
            "097 dense headings keep exact title ranges and stay separate from symbols")
        host.activate(pane)
        try waitForRows(4)
        check(
            choose(toggle) && browser.validateMenuItem(toggle) && toggle.state == .off
                && browser.isShown && list.window == nil && list.numberOfRows == 0,
            "101 hiding the outline releases its rows and preserves the workspace browser")
        pane.refreshStatusDetails()
        check(list.numberOfRows == 0, "101 the hidden list does not rebuild on a status update")
        browser.hide()
        check(host.setEditorLayout(.single), "101 fixture: restore one group")
    }

    private static func inspectOutline(_ window: NSWindow, browser: WorkspaceBrowserController, panel: DocumentOutline)
        throws
    {
        let initial = window.appearance
        defer { window.appearance = initial }
        let view = browser.sidebarView
        let directory = ProcessInfo.processInfo.environment["TEXTTANK_OUTLINE_SNAPSHOTS"].map {
            URL(fileURLWithPath: $0)
        }
        for (appearance, suffix) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView?.layoutSubtreeIfNeeded()
            let files = try requireValue(browser.outline.enclosingScrollView, "101 workspace scroll view")
            let symbols = try requireValue(panel.list.enclosingScrollView, "101 outline scroll view")
            check(
                abs(view.bounds.width - 260) < 0.5 && frame(view).contains(frame(panel.container))
                    && frame(symbols).height >= 100 && !frame(files).intersects(frame(symbols)),
                "101 at minimum size the two sidebar lists fit separately in \(suffix)")
            if let directory {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                view.displayIfNeeded()
                let bitmap = try requireValue(
                    view.bitmapImageRepForCachingDisplay(in: view.bounds), "101 sidebar bitmap")
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "101 sidebar PNG")
                try png.write(to: directory.appendingPathComponent("outline-" + suffix + ".png"), options: .atomic)
            }
        }
    }
    private static func sidebarFavorites(in root: URL, browser: WorkspaceBrowserController, window: NSWindow) throws {
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        let fm = FileManager.default
        for folder in [left, right] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = left.appendingPathComponent("Names.txt"), second = right.appendingPathComponent("Names.txt")
        for file in [first, second] { try Data("fixture".utf8).write(to: file) }
        let outline = browser.outline
        let original = browser.store.state
        let originalChooser = browser.chooseFavoriteURL
        defer { browser.chooseFavoriteURL = originalChooser }
        func selectedTitle() -> String? {
            browser.outlineView(outline, objectValueFor: nil, byItem: outline.item(atRow: outline.selectedRow))
                as? String
        }
        func action(_ title: String) throws -> NSMenuItem {
            try requireValue(browser.contextMenu(forRow: outline.selectedRow).item(withTitle: title), title)
        }
        window.makeFirstResponder(outline)
        try browser.addFavorite(at: first)
        try browser.addFavorite(at: second)
        check(selectedTitle()?.contains(right.path) == true, "Equal favorite basenames expose their parent paths")
        let move = try action("Move Favorite Up")
        check(
            choose(move) && window.firstResponder === outline && selectedTitle()?.contains(right.path) == true,
            "Moving a favorite keeps it selected with the keyboard in the outline")
        check(
            !browser.validateMenuItem(move) && browser.statusText.contains("position 1"),
            "A stale row menu cannot redirect a second move; new position announced")
        let disk = WorkspaceBrowserStore(url: browser.store.url)
        check(
            disk.state.navigationFavorites?.map(\.url.lastPathComponent) == ["Names.txt", "Names.txt"]
                && disk.state.navigationFavorites?.first?.path == second.standardizedFileURL.path,
            "Private store reload preserves the chosen order")
        try browser.addFavorite(at: right)
        let folderFavorite = try requireValue(browser.store.state.navigationFavorites?.last, "folder favorite")
        var openedPanel = false
        browser.chooseFavoriteURL = { panel, owner, done in
            openedPanel =
                panel.directoryURL?.standardizedFileURL.path == right.standardizedFileURL.path
                && !panel.canCreateDirectories && owner === window
            done(nil)
        }
        outline.keyDown(with: try key(36, "\r", in: window))
        check(
            openedPanel && window.firstResponder === outline && browser.store.state.folders == original.folders
                && browser.store.state.gitFolders == original.gitFolders
                && browser.store.state.languageTools == original.languageTools,
            "Return browses the folder; Cancel preserves focus, permissions and roots")
        try fm.moveItem(at: right, to: root.appendingPathComponent("moved"))
        try fm.createDirectory(at: right, withIntermediateDirectories: false)
        openedPanel = false
        rejects("Replacement folder cannot be visited") { try browser.visitFavorite(folderFavorite) }
        check(!openedPanel, "Replaced folder receives no open panel")
        check(try choose(action("Remove from Favorites")), "A stale favorite can still be removed")
        let fileFavorite = try requireValue(browser.store.state.navigationFavorites?.first, "missing file favorite")
        rejects("A replaced parent cannot direct the file favorite elsewhere") {
            try browser.visitFavorite(fileFavorite)
        }
        try Data("unrelated".utf8).write(to: second)
        rejects("A replacement with an equal name cannot open") { try browser.visitFavorite(fileFavorite) }
        try browser.addFavorite(at: first)
        check(try choose(action("Remove from Favorites")), "Removing a file keeps disk bytes")
        check(try choose(action("Remove from Favorites")), "Removing last favorite selects the group")
        check(
            selectedTitle() == "Favorites" && window.firstResponder === outline
                && browser.store.state.navigationFavorites == nil
                && (try? Data(contentsOf: first)) == Data("fixture".utf8),
            "Empty list retains focus and keeps favorite file bytes")
    }
    private static func createBeside(
        in folder: URL, browser: WorkspaceBrowserController, host: WorkspaceWindowController, folderRow: Int
    ) throws {
        let manager = FileManager.default
        let work = folder.appendingPathComponent("creation-checks", isDirectory: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: work) }
        let anchor = work.appendingPathComponent("anchor")
        let sentinel = Data("existing bytes".utf8)
        try sentinel.write(to: anchor)
        let signature = try requireValue(
            WorkspaceStore.captureRegularFile(anchor).sample.readIdentity, "fixture: anchor identity")
        let pinned = try SiblingDirectory(parent: work, source: anchor, identity: signature)
        rejects("045 exclusive creation refuses an existing file") { _ = try pinned.create("anchor", folder: false) }
        rejects("045 refuses a slash followed by a combining mark") {
            _ = try pinned.create("../\u{301}escape", folder: true)
        }
        check(try Data(contentsOf: anchor) == sentinel, "045 collision preserves every source byte")
        let link = work.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: anchor)
        rejects("045 exclusive creation refuses a destination symlink") { _ = try pinned.create("link", folder: false) }
        try manager.moveItem(at: anchor, to: work.appendingPathComponent("old"))
        try Data().write(to: anchor)
        rejects("045 rejects replacement of the source file") { _ = try pinned.create("refused", folder: false) }
        let directory = try SiblingDirectory(parent: work, source: nil, identity: nil)
        let moved = folder.appendingPathComponent("moved", isDirectory: true)
        try manager.moveItem(at: work, to: moved)
        defer { try? manager.removeItem(at: moved) }
        try manager.createDirectory(at: work, withIntermediateDirectories: false)
        rejects("045 rejects replacement of the selected directory") {
            _ = try directory.create("refused", folder: true)
        }
        check(
            !manager.fileExists(atPath: work.appendingPathComponent("refused").path)
                && !manager.fileExists(atPath: moved.appendingPathComponent("refused").path),
            "045 a stale review writes to neither directory")

        let rootMenu = browser.contextMenu(forRow: folderRow)
        let item = try requireValue(
            rootMenu.item(withTitle: WorkspaceBrowserController.createTitle), "045 folder context action")
        check(choose(item), "045 captured browser folder opens creation review")
        let form = try requireValue(
            FormPanel.visible.first { $0.window.identifier?.rawValue == "workspace.createBeside" }, "045 creation sheet"
        )
        let controls = descendants(try requireValue(form.window.contentView, "045 content"))
        let name = try requireValue(
            controls.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "create.name" },
            "045 accessible name")
        let kind = try requireValue(controls.compactMap { $0 as? NSPopUpButton }.first, "045 file or folder choice")
        let submit = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "create.apply" },
            "045 explicit Create")
        check(
            !submit.isEnabled && name.accessibilityLabel() != nil && kind.accessibilityLabel() != nil,
            "045 empty name cannot create and controls have accessible names")
        kind.selectItem(at: 1)
        name.stringValue = "subfolder"
        name.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: name))
        submit.performClick(nil)
        spinUntil("045 folder creation completes") { SiblingCreation.active == nil }
        var folderFlag = ObjCBool(false)
        let made = folder.appendingPathComponent("subfolder", isDirectory: true)
        check(
            manager.fileExists(atPath: made.path, isDirectory: &folderFlag) && folderFlag.boolValue,
            "045 explicit Create makes a subfolder inside the captured sidebar folder")
        try manager.removeItem(at: made)
    }
    private static func checkLanguageServer(in folder: URL, browser: WorkspaceBrowserController, menu: NSMenu) throws {
        let item = try requireValue(menu.item(withTitle: "Language Server…"), "saved folder language action")
        check(choose(item), "keyboard-accessible folder action opens the modeless language server controls")
        let form = try requireValue(
            FormPanel.visible.first { $0.window.identifier?.rawValue == "workspace.languageServer" },
            "language server controls")
        defer {
            form.close()
            browser.languageTools.remove(folder)
        }
        let views = descendants(form.window.contentView!)
        func control<T: NSView>(_ id: String, _: T.Type) throws -> T {
            try requireValue(
                views.first { $0.identifier?.rawValue == "languageServer." + id } as? T, "language server control " + id
            )
        }
        let path = try control("path", NSTextField.self)
        let arguments = try control("arguments", NSTextView.self)
        let script = TestPaths.fixtures.appendingPathComponent("language-server-fixture.py")
        let log = folder.appendingPathComponent("language-session.log")
        func events() -> [Substring] { (try? String(contentsOf: log, encoding: .utf8).split(separator: "\n")) ?? [] }
        func expect(_ description: String, _ ready: () -> Bool) {
            let deadline = Date().addingTimeInterval(8)
            while !ready() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            if !ready() {
                print(
                    "Language session status:", browser.languageTools.session(for: folder)?.status ?? "none", "events:",
                    events())
            }
            check(ready(), description)
        }
        path.stringValue = "/usr/bin/python3"
        arguments.string = "-I\n" + script.path
        try control("save", NSButton.self).performClick(nil)
        let restored = WorkspaceBrowserController(storeURL: browser.store.url, recordsSystemRecent: false)
        let saved = restored.store.state.languageTools?[WorkspaceBrowserState.identity(folder)]
        check(
            saved?.arguments == ["-I", script.path] && restored.languageTools.session(for: folder) == nil
                && events().isEmpty,
            "saving and reopening a workspace remembers literal arguments without launching its language tool")
        try control("start", NSButton.self).performClick(nil)
        let session = try requireValue(browser.languageTools.session(for: folder), "explicitly started session")
        expect("explicit Start completes the stdio handshake in the saved folder") {
            session.phase == .running && session.capabilities["hoverProvider"] as? Bool == true
                && events() == ["initialize", "initialized"]
        }
        let (source, pane) = try open("LanguageSample.c", "/* 🦊 */ int number;\r\n", in: folder)
        defer { source.close() }
        let fileMenu = try requireValue(pane.pathBar.file.menu, "source path menu")
        pane.pathBar.menuNeedsUpdate(fileMenu)
        let actions = try requireValue(
            fileMenu.items.first { $0.title == "LanguageSample.c" }?.submenu, "source actions")
        check(
            actions.item(withTitle: "Hover Information…") != nil,
            "running language tool offers hover on the current file")
        check(
            actions.item(withTitle: "Language Diagnostics…") != nil,
            "running language tool offers diagnostics on the current file")
        func invoke(_ title: String) throws {
            let row = try requireValue(actions.item(withTitle: title), title)
            let selector = try requireValue(row.action, "action for " + title)
            check(NSApp.sendAction(selector, to: row.target, from: row), title)
        }
        check(actions.item(withTitle: "Language Completions…") != nil, "the running tool offers completions")
        check(actions.item(withTitle: "Go to Definition…") != nil, "the running tool offers definition navigation")
        check(actions.item(withTitle: "Rename Symbol…") != nil, "the running tool offers reviewed symbol rename")
        check(events() == ["initialize", "initialized"], "opening a document leaves its text private")
        let rotor = RotorIndex()
        check(
            rotor.diagnostics(source).isEmpty && source.languageDocument == nil
                && events() == ["initialize", "initialized"],
            "097 querying diagnostics never subscribes a file")
        let editor = source.editor
        check(editor.languageByte(line: 0, character: 4) == NSNotFound, "rejects the middle of a surrogate pair")
        check(editor.languagePosition(at: 4).location == NSNotFound, "rejects the middle of a UTF-8 scalar")
        check(editor.languagePosition(at: editor.byteLength - 1).location == NSNotFound, "rejects the middle of CRLF")
        editor.setSelectionAnchor(15, caret: 15)
        try invoke("Hover Information…")
        expect("the language server receives UTF-16 coordinates and returns its hover text") {
            FormPanel.visible.contains {
                $0.window.identifier?.rawValue == "language.hover"
                    && descendants($0.window.contentView!).compactMap { $0 as? NSTextField }.contains {
                        $0.stringValue == "int number"
                    }
            }
        }
        FormPanel.visible.first { $0.window.identifier?.rawValue == "language.hover" }?.close()
        try invoke("Language Diagnostics…")
        let binding = try requireValue(source.languageDocument, "subscribed document")
        expect("published diagnostics map the character after an emoji to its byte range") {
            binding.diagnostics.first?.span == NSRange(location: 15, length: 6)
                && binding.diagnosticsPanel?.displayedRows.first?.title == "Check number"
        }
        let firstTarget = RotorTarget(label: "Check number · Warning · Line 1", range: NSRange(13..<19))
        check(
            rotor.diagnostics(source) == [firstTarget] && editor.selectionAnchor == 15 && editor.selectionCaret == 15,
            "097 the confirmed diagnostic uses document UTF-16 after an emoji and leaves the selection alone")
        let picker = try requireValue(binding.diagnosticsPanel, "diagnostic chooser")
        let go = try requireValue(
            descendants(picker.form.window.contentView!).first {
                $0.identifier?.rawValue == "language.diagnostics.choose"
            } as? NSButton, "diagnostic navigation button")
        go.performClick(nil)
        check(editor.selectionAnchor == 15 && editor.selectionCaret == 21, "choosing a message selects its source")
        let definition = folder.appendingPathComponent("definition.c")
        try Data("int number;\n".utf8).write(to: definition)
        defer { try? FileManager.default.removeItem(at: definition) }
        func chooseResult(_ id: String, title: String) throws {
            let panel = try requireValue(FormPanel.visible.first { $0.window.identifier?.rawValue == id }, id)
            let views = descendants(panel.window.contentView!)
            let table = try requireValue(
                views.first { $0.identifier?.rawValue == id + ".list" } as? NSTableView, "results table")
            expect("the server presents only the usable result " + title) {
                guard table.numberOfRows == 1, let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) else {
                    return false
                }
                return descendants(cell).contains { ($0 as? NSTextField)?.stringValue.contains(title) == true }
            }
            try requireValue(views.first { $0.identifier?.rawValue == id + ".choose" } as? NSButton, "choose result")
                .performClick(nil)
        }
        try invoke("Go to Definition…")
        try chooseResult("language.definitions", title: "definition.c")
        expect("go to definition opens a file inside the folder at the selected range") {
            guard let target = NSDocumentController.shared.document(for: definition) as? TextDocument else {
                return false
            }
            return target.editor.selectionAnchor == 4 && target.editor.selectionCaret == 10
        }
        if let remaining = FormPanel.visible.first(where: { $0.window.identifier?.rawValue == "language.definitions" })
        {
            print("Definition chooser after navigation:", remaining.validation.stringValue)
            remaining.close()
        }
        if let target = NSDocumentController.shared.document(for: definition) as? TextDocument {
            print("Definition destination:", target.editor.selectionAnchor, target.editor.selectionCaret)
            target.close()
        }
        source.showWindows()
        editor.setSelectionAnchor(15, caret: 15)
        try invoke("Language Completions…")
        try chooseResult("language.completions", title: "replacement")
        check(editor.text.contains("replacement"), "choosing a completion applies the language server's exact edit")
        expect("an incremental edit updates diagnostics and discards an older version") {
            binding.diagnostics.first?.title == "Check replacement"
                && binding.diagnostics.first?.span == NSRange(location: 15, length: 11)
        }
        check(
            rotor.diagnostics(source) == [
                RotorTarget(label: "Check replacement · Warning · Line 1", range: NSRange(13..<24))
            ],
            "097 edited source exposes only its current diagnostic")
        checkRotorMessages(rotor, source: source, binding: binding)
        try control("stop", NSButton.self).performClick(nil)
        expect("Stop completes shutdown and exit on the same child") {
            session.phase == .stopped && source.languageDocument == nil && binding.diagnostics.isEmpty
                && events() == [
                    "initialize", "initialized", "textDocument/didOpen", "textDocument/hover",
                    "textDocument/definition", "textDocument/completion", "textDocument/didChange",
                    "textDocument/didClose", "shutdown", "exit"
                ]
        }
        check(rotor.diagnostics(source).isEmpty, "097 closing the session retires the last published targets")
        check(
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                && editor.text == "/* 🦊 */ int number;\r\n", "one Undo restores the exact previous source")
        let (uses, _) = try open("Uses.c", "int number;\n", in: folder)
        defer { uses.close() }
        let closedFile = folder.appendingPathComponent("Closed.c")
        let originalClosed = try FileCodec.encode("int number;\r\n", format: FileFormat(encoding: .utf16LE, bom: true))
        try originalClosed.write(to: closedFile)
        do {
            _ = try LanguageRenameReview.readClosedFile(closedFile) { _ in throw FileResidency.Failure.onlineOnly }
            check(false, "a language rename must refuse an online-only target")
        } catch {
            check(
                error.localizedDescription.contains("Closed.c") && error.localizedDescription.contains("Finder")
                    && NSDocumentController.shared.document(for: closedFile) == nil,
                "the rename review names the skipped target and leaves it closed for a deliberate retry")
        }
        defer { (NSDocumentController.shared.document(for: closedFile) as? TextDocument)?.close() }
        source.showWindows()
        editor.setSelectionAnchor(15, caret: 15)
        try control("start", NSButton.self).performClick(nil)
        expect("restart for reviewed rename") { session.phase == .running }
        func renameReview() throws -> FormPanel {
            try invoke("Rename Symbol…")
            let entry = try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "language.rename" }, "name entry")
            let views = descendants(entry.window.contentView!)
            let field = try requireValue(
                views.first { $0.identifier?.rawValue == "language.rename.name" } as? NSTextField, "new name")
            field.stringValue = "quantity"
            try requireValue(
                views.first { $0.identifier?.rawValue == "language.rename.review" } as? NSButton, "review changes"
            ).performClick(nil)
            expect("rename opens a review showing both exact replacements") {
                FormPanel.visible.contains { form in
                    guard form.window.identifier?.rawValue == "language.renameReview" else { return false }
                    return descendants(form.window.contentView!).compactMap { $0 as? NSTextView }
                        .contains {
                            $0.string.contains("Uses.c") && $0.string.contains("LanguageSample.c")
                                && $0.string.contains("quantity")
                        }
                }
            }
            return try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "language.renameReview" }, "rename proposal"
            )
        }
        func apply(_ panel: FormPanel) throws {
            try requireValue(
                descendants(panel.window.contentView!).first {
                    $0.identifier?.rawValue == "language.renameReview.apply"
                } as? NSButton, "apply reviewed edits"
            ).performClick(nil)
        }
        let first = try renameReview()
        first.close()
        check(
            editor.text.contains("int number") && uses.editor.text == "int number;\n",
            "Cancel preserves both open files")
        check(NSDocumentController.shared.document(for: closedFile) == nil, "Cancel leaves a closed file closed")
        let stale = try renameReview()
        uses.editor.setSelectionAnchor(0, caret: 0)
        check(uses.editor.replaceSelection("//"), "create a concurrent edit after review")
        try apply(stale)
        expect("a stale target blocks every rename edit") {
            !stale.validation.isHidden && editor.text.contains("int number") && uses.editor.text == "//int number;\n"
        }
        stale.close()
        check(uses.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo")), "restore the second source")
        let staleDisk = try renameReview()
        try Data("changed on disk".utf8).write(to: closedFile, options: .atomic)
        try apply(staleDisk)
        expect("a changed closed file cancels the entire batch without opening a tab") {
            !staleDisk.validation.isHidden && NSDocumentController.shared.document(for: closedFile) == nil
                && editor.text.contains("int number") && uses.editor.text == "int number;\n"
        }
        staleDisk.close()
        try originalClosed.write(to: closedFile, options: .atomic)
        let approved = try renameReview()
        try apply(approved)
        expect("reviewed rename changes both open buffers atomically") {
            !approved.window.isVisible && editor.text.contains("int quantity") && uses.editor.text == "int quantity;\n"
        }
        let opened = try requireValue(
            NSDocumentController.shared.document(for: closedFile) as? TextDocument, "Apply opened the third file")
        let diskAfterRename = try Data(contentsOf: closedFile)
        check(
            opened.isDocumentEdited && opened.editor.text == "int quantity;\r\n" && diskAfterRename == originalClosed,
            "Apply leaves a previously closed UTF-16 file edited in memory with original disk bytes")
        check(
            opened.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                && opened.editor.text == "int number;\r\n",
            "one Undo restores the newly opened document")
        try control("stop", NSButton.self).performClick(nil)
        expect("stop the rename fixture") { session.phase == .stopped }
        check(
            editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                && uses.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                && editor.text == "/* 🦊 */ int number;\r\n" && uses.editor.text == "int number;\n",
            "one Undo per file restores every reviewed occurrence")
        let isolatedURL = folder.deletingLastPathComponent().appendingPathComponent("language-store-copy.json")
        try FileManager.default.copyItem(at: browser.store.url, to: isolatedURL)
        let copy = WorkspaceBrowserStore(url: isolatedURL)
        try copy.removeFolder(folder)
        check(copy.state.languageTools?.isEmpty != false, "removing a folder forgets its tool")
        // Leave the shared sidebar fixture ready for its following navigation checks.
        try browser.store.setLanguageTool(nil, for: folder)
        try? FileManager.default.removeItem(at: log)
    }

    private static func checkRotorMessages(_ rotor: RotorIndex, source: TextDocument, binding: LanguageServerDocument) {
        func row(_ message: String, _ start: Int, _ end: Int) -> [String: Any] {
            [
                "message": message, "severity": 1,
                "range": ["start": ["line": 0, "character": start], "end": ["line": 0, "character": end]]
            ]
        }
        let rows = [row("Point", 24, 24), row("Broad", 3, 24), row("Emoji", 3, 5), row("Invalid", 4, 5)]
        binding.receive(["diagnostics": rows])
        check(rotor.diagnostics(source).isEmpty, "097 versionless messages after editing have no confirmed location")
        binding.receive(["version": binding.version, "diagnostics": rows])
        let current = rotor.diagnostics(source)
        check(
            current.map(\.range) == [NSRange(3..<24), NSRange(3..<5), NSRange(24..<24)]
                && current.first?.label == "Broad · Error · Line 1",
            "097 overlapping diagnostics preserve tied order and zero width, and reject a split surrogate")
        binding.receive(["version": binding.version, "diagnostics": [row("New", 3, 24)]])
        let replaced = rotor.diagnostics(source)
        check(
            replaced == [RotorTarget(label: "New · Error · Line 1", range: NSRange(3..<24))]
                && current.first != replaced.first,
            "097 a new publication changes the target even at the same source version and range")
    }

    private static func moveSections(
        in folder: URL, panel: DocumentOutline, host: WorkspaceWindowController, window: NSWindow
    ) throws {
        let intro = "# Trip 🦊\r\n\r\n"
        let first = "## Train\r\n\r\n### Tickets\r\nÉté\r\n\r\n"
        let second = "## Hotel\r\n東京\r\n\r\n"
        let trailer = "# Return\r\nLeave\r\n"
        let original = intro + first + second + trailer
        let (doc, pane) = try open("Trip.md", original, in: folder)
        host.activate(pane)
        func sheet() -> FormPanel? {
            FormPanel.visible.first {
                $0.window === window.attachedSheet && $0.window.identifier?.rawValue == "section.move"
            }
        }
        defer {
            sheet()?.close()
            doc.close()
        }
        let list = panel.list, editor = pane.activeEditor
        let revision = editor.revision, selection = editor.selectionSnapshot
        func ready() throws {
            pane.refreshStatusDetails()
            try require(
                spinUntil("102 current headings") {
                    panel.hasCurrentRows && list.numberOfRows == 5
                        && panel.heading.stringValue.contains(doc.displayName)
                }, "102 current Markdown tree")
        }
        try ready()
        let row = try requireValue(list.item(atRow: 1), "102 Train")
        editor.readOnly = true
        check(
            list.menuForRow?(1) == nil && panel.outlineView(list, pasteboardWriterForItem: row) == nil,
            "102 read-only documents offer neither route")
        editor.readOnly = false

        // Capture the real keyboard menu without entering AppKit's blocking popup tracking loop.
        window.makeFirstResponder(list)
        list.selectRowIndexes([1], byExtendingSelection: false)
        let provider = try requireValue(list.menuForRow, "102 context provider")
        var menu: NSMenu?
        list.menuForRow = {
            menu = provider($0)
            return nil
        }
        list.keyDown(with: try key(36, "\r", in: window, flags: .control))
        list.menuForRow = provider
        let down = try requireValue(menu?.item(withTitle: "Move Section Down…"), "102 Control-Return")
        check(
            menu?.item(withTitle: "Move Section Up…")?.isEnabled == false && down.isEnabled
                && list.accessibilityHelp()?.contains("Control-Return") == true,
            "102 first sibling can move down only and has keyboard help")
        func chooseMove(_ item: NSMenuItem) throws {
            let action = try requireValue(item.action, "102 action")
            try require(item.isEnabled && NSApp.sendAction(action, to: item.target, from: item), "102 review action")
        }
        func review(
            blockedByBookmark: Bool = false, _ action: (FormPanel, NSButton, NSButton, NSTableView) throws -> Void
        ) throws {
            try require(spinUntil("102 attached review") { sheet() != nil }, "102 attached sheet")
            let form = try requireValue(sheet(), "102 native review")
            let views = descendants(try requireValue(form.window.contentView, "102 content"))
            func control<T>(_ id: String) throws -> T {
                try requireValue(views.first { $0.identifier?.rawValue == "section.move." + id } as? T, "102 " + id)
            }
            let move: NSButton = try control("apply"), cancel: NSButton = try control("cancel")
            let preview: NSTableView = try control("preview")
            let summary: NSTextField = try control("summary")
            try require(
                spinUntil("102 validated move") {
                    move.isEnabled || summary.stringValue.hasPrefix("Nothing moved")
                }
                    && (blockedByBookmark
                        ? !move.isEnabled && summary.stringValue.contains("bookmarks") : move.isEnabled),
                "102 unexpected review state: \(summary.stringValue)")
            try action(form, move, cancel, preview)
            try require(spinUntil("102 sheet dismissed") { window.attachedSheet == nil }, "102 closed review")
        }
        try chooseMove(down)
        try review { form, move, cancel, preview in
            check(
                move.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}" && preview.numberOfRows == 5
                    && preview.selectedRow == 2 && preview.accessibilityLabel() == "Headings after the move"
                    && editor.revision == revision && editor.selectionSnapshot == selection,
                "102 explicit move, Escape and projected heading order with no source changes")
            @MainActor func projected(_ index: Int) -> String? {
                preview.dataSource?.tableView?(preview, objectValueFor: preview.tableColumns.first, row: index)
                    as? String
            }
            check(
                projected(1) == "Line 3   Level 2   “Hotel”"
                    && projected(2) == "Line 6   Level 2   Moved   “Train”"
                    && projected(3) == "Line 8   Level 3   Moved   “Tickets”",
                "102 the new order names each heading level independently of indentation and move status")
            try recordReviewAppearances(form.window, as: "102-section")
            cancel.performClick(nil)
        }
        check(
            window.firstResponder === list && editor.revision == revision && editor.selectionSnapshot == selection
                && !doc.isDocumentEdited, "102 Cancel returns to the outline without changing the selection or document"
        )
        try chooseMove(down)
        try review { form, move, cancel, _ in
            try require(editor.setBookmarks([2, 4]), "102 bookmarks on the section and its child")
            move.performClick(nil)
            check(
                window.attachedSheet === form.window && !move.isEnabled && editor.bookmarkLines == [2, 4]
                    && editor.revision == revision && editor.checkedUTF8Data == Data(original.utf8),
                "102 bookmarks added during review block the move and preserve both markers and source")
            cancel.performClick(nil)
            try require(editor.setBookmarks([]), "102 remove fixture bookmarks")
        }
        // Zero-based line 10 is the first line outside the replacement. Scintilla
        // can collapse its marker with the preceding deleted line. Line 11 is safe.
        try require(editor.setBookmarks([10]), "102 mark the following heading")
        try chooseMove(down)
        try review(blockedByBookmark: true) { _, move, cancel, preview in
            check(
                !move.isEnabled && preview.numberOfRows == 0 && editor.bookmarkLines == [10]
                    && editor.revision == revision && editor.checkedUTF8Data == Data(original.utf8),
                "102 a bookmark on the following line prevents preview before Move becomes available")
            cancel.performClick(nil)
        }
        try require(editor.setBookmarks([11]), "102 mark the line beyond the seam")
        try dropSection(panel)
        try review { _, move, _, preview in
            check(preview.selectedRow == 2 && editor.revision == revision, "102 dropping only previews a move")
            move.performClick(nil)
        }
        let moved = Data((intro + second + first + trailer).utf8)
        check(editor.bookmarkLines == [11], "102 moving sections preserves a bookmark beyond the following line")
        check(
            editor.checkedUTF8Data == moved && editor.selectionCaret == (intro + second).utf8.count
                && doc.isDocumentEdited
                && (try? Data(contentsOf: folder.appendingPathComponent("Trip.md"))) == Data(original.utf8),
            "102 moves a subtree and caret with CRLF and Unicode intact, without writing to disk")
        check(
            editor.executeCommand(EditorCommand.undo.nativeIdentifier) && editor.checkedUTF8Data == Data(original.utf8)
                && editor.executeCommand(EditorCommand.redo.nativeIdentifier) && editor.checkedUTF8Data == moved
                && editor.executeCommand(EditorCommand.undo.nativeIdentifier)
                && editor.checkedUTF8Data == Data(original.utf8),
            "102 one Undo restores every byte, Redo repeats the move and Undo reverses it")
        check(editor.bookmarkLines == [11], "102 Undo and Redo leave the unrelated bookmark intact")
        try require(editor.setBookmarks([]), "102 clear the trailing bookmark")
        try ready()
        let up = try requireValue(provider(3)?.item(withTitle: "Move Section Up…"), "102 Hotel before Train")
        try chooseMove(up)
        let clone = TTEditor(frame: editor.bounds)
        clone.shareDocument(with: editor)
        try review { _, move, cancel, preview in
            check(preview.selectedRow == 1, "102 Up projects the sibling before the subtree")
            _ = clone.setSelectionAnchor(clone.byteLength, caret: clone.byteLength)
            try require(clone.replaceSelection("!"), "102 edit in a second view")
            move.performClick(nil)
            check(
                !move.isEnabled && preview.numberOfRows == 0 && editor.checkedUTF8Data == Data((original + "!").utf8),
                "102 a clone edit invalidates an open review without losing the edit")
            cancel.performClick(nil)
        }
        try ready()
        try chooseMove(up)
        check(
            window.attachedSheet == nil && editor.checkedUTF8Data == Data((original + "!").utf8),
            "102 a retained action cannot target rows from a replacement index")
        check(
            editor.executeCommand(EditorCommand.undo.nativeIdentifier) && editor.checkedUTF8Data == Data(original.utf8),
            "102 rejected moves leave the clone's edit as the next Undo")
    }

    private static func dropSection(_ panel: DocumentOutline) throws {
        @MainActor final class SectionDrag: NSObject {
            @objc let draggingPasteboard = NSPasteboard.withUniqueName()
            @objc var draggingSourceOperationMask = NSDragOperation.move
            @objc var draggingSource: AnyObject?
            var info: NSDraggingInfo { unsafeBitCast(self, to: NSDraggingInfo.self) }
        }
        let list = panel.list, drag = SectionDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let parent = try requireValue(list.item(atRow: 0), "102 parent")
        let section = try requireValue(list.item(atRow: 1), "102 first sibling")
        let writer = try requireValue(panel.outlineView(list, pasteboardWriterForItem: section), "102 local token")
        let written = drag.draggingPasteboard.writeObjects([writer])
        try require(written, "102 named pasteboard")
        func destination(_ item: Any?, _ index: Int) -> NSDragOperation {
            panel.outlineView(list, validateDrop: drag.info, proposedItem: item, proposedChildIndex: index)
        }
        check(
            destination(parent, 2).isEmpty && drag.draggingPasteboard.string(forType: .string) == nil,
            "102 foreign drags are rejected and no heading or source text is exported")
        drag.draggingSource = list
        check(
            destination(nil, 0).isEmpty && destination(section, 0).isEmpty && destination(parent, 0).isEmpty
                && destination(parent, 1).isEmpty && destination(parent, 2) == .move,
            "102 only a different sibling position is a valid drop")
        let accepted = panel.outlineView(list, acceptDrop: drag.info, item: parent, childIndex: 2)
        try require(accepted, "102 accepts local move")
        check(destination(parent, 2).isEmpty, "102 drag tokens cannot be replayed")
    }

    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
