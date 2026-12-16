// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import WebKit
import Synchronization
import UniformTypeIdentifiers
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// The workspace window's own chrome: the Editor Layout toolbar item that replaced the row above
/// the tab strips (owner decision DS-D12). Driven through the application's own menu bar, toolbar
/// and workspace window. Nothing here needs the window to be key, and no menu, panel, sheet or
/// alert is shown.
@MainActor enum WindowLayoutChecks {
    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    static func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
    static func item(_ path: [String]) throws -> NSMenuItem {
        var menu = try requireValue(NSApp.mainMenu, "fixture: main menu"), found: NSMenuItem?
        for (index, title) in path.enumerated() {
            menu.delegate?.menuNeedsUpdate?(menu)
            let next = try requireValue(menu.items.first { $0.title == title }, "fixture: menu item \(title)")
            found = next
            if index < path.count - 1 { menu = try requireValue(next.submenu, "fixture: submenu \(title)") }
        }
        return try requireValue(found, "fixture: menu path")
    }
    /// Validates the item the way the menu does before it is drawn, then chooses it.
    static func choose(_ item: NSMenuItem) -> Bool {
        guard let target = item.target as? NSMenuItemValidation, target.validateMenuItem(item), let action = item.action
        else { return false }
        return NSApp.sendAction(action, to: item.target, from: item)
    }
    private static let layoutTitles = ["Single Group", "Two Columns", "Two Rows", "Grid (2 × 2)"]

    // MARK: The Editor Layout toolbar item (DS-D12)

    static func layoutControl(app: AppDelegate, host: WorkspaceWindowController) throws {
        let window = try requireValue(host.window, "fixture: workspace window")
        let toolbar = try requireValue(window.toolbar, "fixture: toolbar")
        let content = try requireValue(window.contentView, "fixture: window content")
        defer { _ = host.setEditorLayout(.single) }
        check(host.setEditorLayout(.single), "fixture: one editor group")
        content.layoutSubtreeIfNeeded()

        // No row between the toolbar and the tab strips.
        let strip = host.tabStrip
        check(
            abs(frame(strip).maxY - frame(content).maxY) < 0.5 && abs(frame(strip).height - 32) < 0.5,
            "DS-D12 the tab strip is the first row of the window's content, directly under the toolbar: strip top \(frame(strip).maxY), content top \(frame(content).maxY)"
        )
        check(
            !descendants(content).contains { $0 is NSPopUpButton && $0.accessibilityLabel() == "Editor group layout" },
            "DS-D12 the window's content no longer holds a layout pop-up")

        // A standard menu toolbar item, in the default set, customisable like the others (DS-30).
        let identifier = EditorLayoutToolbarItem.identifier
        check(
            host.toolbarDefaultItemIdentifiers(toolbar).contains(identifier)
                && host.toolbarAllowedItemIdentifiers(toolbar).contains(identifier),
            "DS-D12 Editor Layout is in the default toolbar and in the customisation palette")
        let layout = try requireValue(
            toolbar.items.first { $0.itemIdentifier == identifier } as? NSMenuToolbarItem,
            "DS-D12 the toolbar shows Editor Layout as a native menu toolbar item")
        check(
            layout.label == "Editor Layout" && layout.paletteLabel == "Editor Layout" && layout.image != nil
                && layout.view == nil && layout.toolTip?.hasPrefix("Choose how many editor groups") == true
                && layout.image?.accessibilityDescription == layout.toolTip,
            "DS-30/70 it has a symbol, a label, a tooltip and an accessibility description, and no custom view")
        check(
            toolbar.items.filter { $0 is NSMenuToolbarItem }.map(\.itemIdentifier.rawValue).sorted()
                == ["TextTank.Automations", identifier.rawValue].sorted(),
            "DS-D6 Automations stays one drop-down; Editor Layout is the only other menu item in the toolbar")
        host.validateToolbar()
        let exposed = nativeTree(window).contains {
            nativeAttribute($0, "accessibilityLabel") == layout.toolTip
                && ["AXButton", "AXMenuButton"].contains(nativeAttribute($0, "accessibilityRole"))
        }
        check(exposed, "DS-70 the native toolbar element for Editor Layout carries its scoped name")

        // Its menu is the View menu's list: same titles, same checkmark, same validation (DS-20).
        func choices(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.filter { $0.identifier?.rawValue.hasPrefix("groups.layout.") == true }
        }
        func viewChoices() throws -> [NSMenuItem] {
            choices(
                try requireValue(
                    try item(["View", "Editor Groups", "Editor Group Layout"]).submenu, "fixture: View layout submenu"))
        }
        func states(_ items: [NSMenuItem]) -> [Bool] {
            items.map { item in
                _ = host.groupCommands.validateMenuItem(item)
                return item.state == .on
            }
        }
        let offered = choices(layout.menu)
        check(
            offered.map(\.title) == layoutTitles && layout.menu.items.count == 4
                && offered.allSatisfy { $0.image?.accessibilityDescription == $0.title },
            "the toolbar menu lists the four layouts, each with a described diagram and no heading row")
        check(
            try viewChoices().map(\.title) == layoutTitles,
            "View > Editor Groups > Editor Group Layout keeps the same four commands")
        check(
            try states(offered) == [true, false, false, false] && states(viewChoices()) == [true, false, false, false],
            "one group: Single Group is checked in the toolbar menu and in the View menu")
        check(host.validateToolbarItem(layout) && layout.isEnabled, "the item is enabled while a layout can be chosen")

        // The toolbar item changes the layout.
        check(
            choose(offered[1]) && host.model.layout == .twoColumns,
            "choosing Two Columns in the toolbar menu makes two groups")
        check(
            try states(choices(layout.menu)) == [false, true, false, false]
                && states(viewChoices()) == [false, true, false, false],
            "the checkmark follows in both places")
        content.layoutSubtreeIfNeeded()
        check(
            host.model.groups.compactMap { host.groupSurfaces[$0.slot] }.allSatisfy {
                abs(frame($0).maxY - frame(content).maxY) < 0.5
            }, "with two columns both groups still start directly under the toolbar")
        // The View menu still changes it too.
        check(
            choose(try viewChoices()[2]) && host.model.layout == .twoRows
                && states(choices(layout.menu)) == [false, false, true, false],
            "View > Editor Groups changes the layout too, and the toolbar menu's checkmark follows")

        // A layout the screen cannot fit is refused the same way from the toolbar.
        check(
            !host.setEditorLayout(.grid2x2, availableContent: TabGroupExtent(width: 100, height: 100))
                && host.model.layout == .twoRows && host.lastTabMessage.contains("cannot fit that editor layout"),
            "a layout that does not fit is refused with a message and nothing changes")

        // Validation: the one rule the group commands use (DS-20, DS-21).
        check(
            host.validateToolbarItem(layout) == host.groupCommands.commandsAvailable
                && offered.allSatisfy {
                    host.groupCommands.validateMenuItem($0) == host.groupCommands.commandsAvailable
                },
            "the toolbar item and each layout in its menu are enabled by the group commands' own test")
        // A sheet: the item goes off when one begins and comes back when it ends. The sheet's
        // presence is supplied to the host here, so none is shown.
        var sheet = true
        host.attachedSheetProbe = { sheet }
        defer { host.attachedSheetProbe = nil }
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: window)
        check(
            !layout.isEnabled && !host.groupCommands.commandsAvailable
                && !host.groupCommands.validateMenuItem(offered[0]) && !host.areaFocus.isAvailable,
            "while a sheet is attached Editor Layout, its layouts and Move Focus are disabled together (DS-21)")
        sheet = false
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
        check(
            layout.isEnabled && host.groupCommands.validateMenuItem(offered[0]),
            "when the sheet ends the toolbar item is enabled again without any other event")
        host.attachedSheetProbe = nil

        // Removing the item from the toolbar leaves the menu route.
        let index = try requireValue(
            toolbar.items.firstIndex { $0.itemIdentifier == identifier }, "fixture: Editor Layout position")
        toolbar.removeItem(at: index)
        check(
            !toolbar.items.contains { $0.itemIdentifier == identifier },
            "Editor Layout can be removed from the toolbar like any other item")
        check(
            choose(try viewChoices()[0]) && host.model.layout == .single,
            "with the item removed, View > Editor Groups still changes the layout")
        // Doubled, accented UI text exercises the live menu-to-palette route without a shipped translation.
        let simulatedBar = NSMenu()
        let menuTitle = "⟦Édition · Édition⟧"
        let longTitle = "⟦Réorganiser la fenêtre · Réorganiser la fenêtre⟧"
        let simulatedMenu = NSMenu(title: menuTitle)
        let top = simulatedBar.addItem(withTitle: menuTitle, action: nil, keyEquivalent: "")
        top.submenu = simulatedMenu
        let testCommand = simulatedMenu.addItem(
            withTitle: longTitle, action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "z")
        testCommand.keyEquivalentModifierMask = [.command, .shift]
        testCommand.target = window
        let simulatedEntries = app.commandDiscovery.commands(in: simulatedBar)
        let found = CommandDiscovery.matches(simulatedEntries, query: "edition reorganiser")
        check(
            found.count == 1 && found[0].name == longTitle && found[0].item === testCommand
                && found[0].row.accessory == "⇧⌘Z",
            "110 accented and doubled menu names find their actual command and shortcut")

        let palette = app.commandDiscovery.commands(in: try requireValue(NSApp.mainMenu, "fixture: menu bar"))
        check(
            layoutTitles.allSatisfy { title in
                palette.contains {
                    $0.path == "View › Editor Groups › Editor Group Layout › " + title && $0.row.enabled
                }
            }, "and the Command Palette lists every layout")

        // An arrangement made before DS-D12 is offered the item once, never again.
        let suite = "TextTank.WindowLayoutChecks." + UUID().uuidString
        let defaults = try requireValue(UserDefaults(suiteName: suite), "fixture: owned defaults")
        defer { defaults.removePersistentDomain(forName: suite) }
        EditorToolbarPreferences.offerLayoutItemOnce(in: toolbar, defaults: nil)
        check(
            !toolbar.items.contains { $0.itemIdentifier == identifier },
            "an isolated host, which has no defaults, is never given the item behind its back")
        EditorToolbarPreferences.offerLayoutItemOnce(in: toolbar, defaults: defaults)
        let offeredAt = toolbar.items.firstIndex { $0.itemIdentifier == identifier }
        check(
            offeredAt != nil
                && offeredAt
                    == (toolbar.items.lastIndex { EditorToolbarCommand(rawValue: $0.itemIdentifier.rawValue) != nil })
                    .map {
                        $0 + 1
                    },
            "a toolbar arranged before DS-D12 gains Editor Layout once, after the standard commands")
        EditorToolbarPreferences.offerLayoutItemOnce(in: toolbar, defaults: defaults)
        check(
            toolbar.items.filter { $0.itemIdentifier == identifier }.count == 1,
            "offering again adds no second item")
        if let offeredAt { toolbar.removeItem(at: offeredAt) }
        EditorToolbarPreferences.offerLayoutItemOnce(in: toolbar, defaults: defaults)
        check(
            !toolbar.items.contains { $0.itemIdentifier == identifier },
            "once offered, an item the person removed stays removed")
        toolbar.insertItem(withItemIdentifier: identifier, at: index)
        host.validateToolbar()
        check(
            toolbar.items.map(\.itemIdentifier) == host.toolbarDefaultItemIdentifiers(toolbar),
            "fixture: the toolbar is back to its default arrangement")
    }

    // MARK: Window > Move Focus (DS-73)

    static func key(
        _ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code), "fixture: key event")
    }
    static func open(_ name: String, _ text: String, in folder: URL) throws -> (TextDocument, EditorWindowController) {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let document = TextDocument()
        document.fileURL = url
        document.fileType = TextDocument.plainTextType
        NSDocumentController.shared.addDocument(document)
        try document.read(from: Data(text.utf8), ofType: TextDocument.plainTextType)
        document.makeWindowControllers()
        document.showWindows()
        return (document, try requireValue(document.presentation, "fixture: tab adapter for \(name)"))
    }
    static func stickyHeading(root: URL) throws {
        let lines = String(repeating: "        price += 1\n", count: 160)
        let source =
            "def invoice():\n    def total(price):\n" + lines + "        return price\n"
            + String(repeating: "    return total(3)\n", count: 160) + String(repeating: "report = 3\n", count: 160)
        let (doc, pane) = try open("invoice.py", source, in: root.appendingPathComponent("sticky"))
        defer { doc.close() }
        let editor = pane.primaryEditor
        let deadline = Date(timeIntervalSinceNow: 5)
        while doc.declarationLocations.isEmpty && Date() < deadline { settle(0.03) }
        try require(doc.declarationLocations.count == 2, "fixture: the nested Python functions are mapped")
        let original = editor.selectionSnapshot
        func heading(_ line: Int) -> String? {
            editor.scrollTo(documentLine: line, subline: 0)
            pane.refreshStatusDetails()
            pane.presentationRoot.layoutSubtreeIfNeeded()
            return descendants(editor).compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "editor.stickyHeading" && !$0.isHiddenOrHasHiddenAncestor
            }?.stringValue
        }
        check(heading(40) == "def total(price):", "sticky scroll pins the innermost function’s declaration")
        check(
            heading(230) == "def invoice():", "sticky scroll reveals the outer function after the inner function ends")
        check(heading(350) == nil && heading(0) == nil, "the heading clears at file scope and at the declaration")
        check(
            editor.selectionSnapshot == original && !doc.isDocumentEdited,
            "scrolling through functions preserves the selection and document")
    }

    private static let left = String(UnicodeScalar(UInt32(NSLeftArrowFunctionKey))!)
    private static let right = String(UnicodeScalar(UInt32(NSRightArrowFunctionKey))!)

    private static func dragExcerpt(in folder: URL) throws {
        let (doc, tab) = try open("Drag sample.txt", "outside", in: folder)
        defer { doc.close() }
        let editor = tab.activeEditor
        let window = try requireValue(tab.hostWindow, "excerpt window")
        let command = try item(["File", "Share", "Drag Excerpt…"])
        check(!tab.validateMenuItem(command), "an empty selection cannot start an excerpt")
        let prefix = "\u{FEFF}🧭"
        let sample = prefix + " cafe\u{301}\r\nשלום\n"
        editor.replaceSelection(sample)
        try require(editor.setSelectionAnchor(sample.utf8.count, caret: 0), "select the entire excerpt backward")
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        board.setString("sentinel", forType: .string)
        var excerptSheet: NSWindow?
        func openSheet() throws -> (NSWindow, ExcerptDragHandle) {
            try require(
                tab.validateMenuItem(command) && NSApp.sendAction(command.action!, to: tab, from: command),
                "the File menu opens a selected excerpt")
            let sheet = try requireValue(window.attachedSheet, "excerpt sheet")
            excerptSheet = sheet
            let handle = try requireValue(
                descendants(sheet.contentView!).compactMap { $0 as? ExcerptDragHandle }.first,
                "excerpt drag source")
            return (sheet, handle)
        }
        func dismiss(_ sheet: NSWindow, _ code: NSApplication.ModalResponse) {
            window.endSheet(sheet, returnCode: code)
            _ = spinUntil(timeout: 3, "excerpt sheet ends") { window.attachedSheet == nil }
        }
        defer { if let excerptSheet, window.attachedSheet === excerptSheet { dismiss(excerptSheet, .cancel) } }
        let revision = editor.revision, selection = editor.selectionSnapshot
        let (first, handle) = try openSheet()
        let payload = try requireValue(handle.currentItem?(), "excerpt representations")
        let literalAlias = NSPasteboard.PasteboardType("public.utf16-external-plain-text")
        check(
            payload.types.first == .rtf && Set(payload.types).isSubset(of: [.rtf, .string, literalAlias])
                && payload.data(forType: .string) == Data(sample.utf8)
                && payload.data(forType: literalAlias).flatMap { String(data: $0, encoding: .utf16) }?.utf8
                    .elementsEqual(sample.utf8) == true,
            "one item offers RTF and the literal backward Unicode selection with mixed line endings")
        let data = try requireValue(payload.data(forType: .rtf), "excerpt RTF bytes")
        let styled = try requireValue(
            NSAttributedString(rtf: data, documentAttributes: nil), "decoded excerpt formatting")
        check(
            styled.string.contains("שלום") && !styled.string.contains("outside")
                && styled.attribute(.font, at: 0, effectiveRange: nil) != nil,
            "RTF includes the selected formatted characters only")
        check(
            descendants(first.contentView!).compactMap { $0 as? NSButton }.contains { $0.keyEquivalent == "\u{1b}" },
            "Escape cancels the drag sheet")
        dismiss(first, .alertSecondButtonReturn)
        check(handle.currentItem?() == nil, "a retained handle cannot start a drag after dismissal")
        check(
            board.string(forType: .string) == "sentinel" && editor.revision == revision
                && editor.selectionSnapshot == selection, "cancel preserves clipboard, source selection and edits")
        let (_, stale) = try openSheet()
        try require(editor.setSelectionAnchor(0, caret: prefix.utf8.count), "select only the excerpt prefix")
        check(stale.currentItem?() == nil, "a changed selection cannot supply a drag")
        _ = spinUntil(timeout: 3, "stale excerpt closes") { window.attachedSheet == nil }
        try require(editor.setSelectionAnchor(sample.utf8.count, caret: 0), "restore the backward excerpt selection")
        let (copy, _) = try openSheet()
        dismiss(copy, .alertFirstButtonReturn)
        _ = spinUntil(timeout: 3, "copy writes only to the injected private pasteboard") {
            board.data(forType: .rtf) != nil
        }
        check(
            board.data(forType: .string) == Data(sample.utf8) && board.data(forType: .rtf) != nil,
            "keyboard Copy offers both formats on the chosen board")
        let ranges = [
            TTSelectionRange(anchor: 0, caret: prefix.utf8.count),
            TTSelectionRange(anchor: (prefix + " ").utf8.count, caret: (prefix + " cafe\u{301}").utf8.count)
        ]
        try require(editor.setSelectionRanges(ranges) && editor.selectionCount == 2, "select two separate passages")
        check(!tab.validateMenuItem(command), "several selections cannot start an excerpt")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == "outside", "one Undo still undoes the original insertion")
    }

    private static func inspectSelectionFile(_ sheet: NSWindow) throws {
        let content = try requireValue(sheet.contentView, "file promise content")
        let original = sheet.appearance
        defer { sheet.appearance = original }
        for (appearance, suffix) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            sheet.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            let controls = descendants(content).filter {
                ["promise.format", "promise.save", "promise.handle"].contains($0.identifier?.rawValue)
            }
            check(
                controls.count == 3
                    && controls.allSatisfy {
                        !$0.isHiddenOrHasHiddenAncestor && content.bounds.contains($0.convert($0.bounds, to: content))
                            && $0.accessibilityLabel()?.isEmpty == false
                    }, "named, visible file controls within the \(suffix) sheet")
            if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                content.displayIfNeeded()
                let bitmap = try requireValue(
                    content.bitmapImageRepForCachingDisplay(in: content.bounds), "promise bitmap")
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "promise PNG")
                try png.write(to: directory.appendingPathComponent("promise-" + suffix + ".png"), options: .atomic)
            }
        }
    }

    private static func receiveFile(_ provider: NSFilePromiseProvider, in folder: URL, expected: Data) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try require(board.writeObjects([provider]), "publish the production file provider on a private board")
        let items = try requireValue(
            board.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
            "AppKit decodes file promises")
        try require(items.count == 1, "one file promise receiver")
        check(items[0].fileTypes == [provider.fileType], "the receiver sees the selected file type")
        // AppKit only permits receivePromisedFiles inside an actual drag destination.
        // Simulate the receiver's write request on the provider's own queue. The
        // provider travels as an opaque argument and is never mutated off main.
        final class Request: @unchecked Sendable {
            let provider: NSFilePromiseProvider
            init(_ provider: NSFilePromiseProvider) { self.provider = provider }
        }
        let request = Request(provider)
        let file = try requireValue(provider.delegate as? SelectionFile, "provider owns the delegate")
        let queue = file.operationQueue(for: provider)
        let url = folder.appendingPathComponent(file.filePromiseProvider(provider, fileNameForType: provider.fileType))
        let replies = Mutex<[Bool]>([])
        queue.addOperation {
            file.filePromiseProvider(request.provider, writePromiseTo: url) { error in
                let valid =
                    error == nil && !Thread.isMainThread && url.lastPathComponent == "Field Notes.md"
                    && (try? Data(contentsOf: url)) == expected
                replies.withLock { $0.append(valid) }
            }
        }
        _ = spinUntil(timeout: 8, "promised file writer") { replies.withLock { !$0.isEmpty } }
        check(replies.withLock { $0 == [true] }, "background delegate writes exact selected bytes once")
    }

    private static func selectionFile(in folder: URL) throws {
        let (doc, tab) = try open("File promise.txt", "outside", in: folder)
        defer { doc.close() }
        let editor = tab.activeEditor
        let window = try requireValue(tab.hostWindow, "file promise window")
        let command = try item(["File", "Share", "Drag Selection as File…"])
        check(!tab.validateMenuItem(command), "empty ranges cannot promise a file")
        let sample = "~~~\n# Ignore\n~~~\n\n# Field Notes\r\nשלום\r🧭 cafe\u{301}\nlast"
        let bytes = Data(sample.utf8)
        editor.replaceSelection(sample)
        try require(editor.setSelectionAnchor(bytes.count, caret: 0), "backward file selection")
        let revision = editor.revision, selection = editor.selectionSnapshot
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        }
        board.setString("untouched", forType: .string)
        func present(_ choose: SelectionFileSheet.Choose? = nil) throws -> (NSWindow, ExcerptDragHandle) {
            try require(tab.validateMenuItem(command), "single current Source range enables file drag")
            if let choose {
                tab.beginSelectionFile(choose: choose)
            } else {
                try require(
                    NSApp.sendAction(command.action!, to: tab, from: command), "open file drag from File > Share")
            }
            _ = spinUntil(timeout: 4, "selection filename ready") { window.attachedSheet != nil }
            let sheet = try requireValue(window.attachedSheet, "file drag sheet")
            let handle = try requireValue(
                descendants(sheet.contentView!).compactMap { $0 as? ExcerptDragHandle }.first, "file drag icon")
            return (sheet, handle)
        }
        let (sheet, handle) = try present()
        try inspectSelectionFile(sheet)
        let plain = try requireValue(handle.currentFile?(), "plain text promise")
        check(
            plain.fileType == UTType.plainText.identifier && handle.currentItem == nil
                && handle.accessibilityLabel() == "Field Notes.txt",
            "file handle offers only a file with the first real heading")
        let controls = descendants(sheet.contentView!)
        let format = try requireValue(controls.compactMap { $0 as? NSPopUpButton }.first, "format selector")
        check(sheet.makeFirstResponder(format) && sheet.firstResponder === format, "file format accepts keyboard focus")
        format.selectItem(at: 1)
        try require(format.sendAction(format.action, to: format.target), "change file type")
        let provider = try requireValue(handle.currentFile?(), "Markdown file promise")
        check(
            handle.accessibilityLabel() == "Field Notes.md" && provider.fileType != plain.fileType,
            "Markdown has its own file type and announced filename")
        let cancel = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }, "Escape")
        cancel.performClick(nil)
        _ = spinUntil(timeout: 3, "file drag dismissed") { window.attachedSheet == nil }
        check(handle.currentFile?() == nil, "dismissed file sheet cannot initiate another promise")
        let file = try requireValue(provider.delegate as? SelectionFile, "file promise survives sheet dismissal")
        check(
            file.filePromiseProvider(provider, fileNameForType: provider.fileType) == "Field Notes.md"
                && file.operationQueue(for: provider) !== OperationQueue.main && file.data == bytes,
            "late request uses the bounded frozen bytes and a background writer")
        try receiveFile(provider, in: folder.appendingPathComponent("receiver"), expected: bytes)
        let (_, stale) = try present()
        try require(editor.setSelectionAnchor(0, caret: 1), "selection changed before a drag")
        check(stale.currentFile?() == nil, "stale selection refuses the promise")
        _ = spinUntil(timeout: 3, "stale file sheet closes") { window.attachedSheet == nil }
        func fulfill(_ url: URL, success: Bool) {
            let replies = Mutex<[Bool]>([])
            file.filePromiseProvider(provider, writePromiseTo: url) { error in
                replies.withLock { $0.append(error == nil) }
            }
            check(
                replies.withLock { $0 == [success] }, "promise reports exactly one outcome for \(url.lastPathComponent)"
            )
        }
        let first = folder.appendingPathComponent("Field Notes 2.md")
        fulfill(first, success: true)
        check(
            try Data(contentsOf: first) == bytes, "receiver-selected suffix and mixed endings survive changed selection"
        )
        let second = folder.appendingPathComponent("Again.md")
        fulfill(second, success: true)
        check(try Data(contentsOf: second) == bytes, "another request reads the same snapshot")
        let kept = folder.appendingPathComponent("Kept.md")
        let sentinel = Data("keep me".utf8)
        try sentinel.write(to: kept)
        let link = folder.appendingPathComponent("Link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: kept)
        fulfill(kept, success: false)
        fulfill(link, success: false)
        fulfill(folder.appendingPathComponent("missing/failure.md"), success: false)
        check(
            try Data(contentsOf: kept) == sentinel && Data(contentsOf: link) == sentinel, "a collision never overwrites"
        )
        // Exercise both publication primitives with an unrelated writer winning after staging.
        let late = folder.appendingPathComponent("Late.md")
        do {
            try PrivateFileStore.write(
                file.data, to: late, maximumBytes: DragExcerpt.maximumBytes,
                beforePublication: { try sentinel.write(to: late, options: .withoutOverwriting) }, requireMissing: true)
            check(false, "a promised file must never replace a late arrival")
        } catch {
            check(try Data(contentsOf: late) == sentinel, "exclusive promise publication keeps a late arrival")
        }
        let keyboard = folder.appendingPathComponent("Late.txt")
        let prepared = try PrivateFileStore.prepareOutput(file.data, to: keyboard, expectedTarget: .missing)
        try sentinel.write(to: keyboard, options: .withoutOverwriting)
        do {
            try prepared.commit(requireMissing: true)
            check(false, "keyboard export must never replace a late arrival")
        } catch {
            check(try Data(contentsOf: keyboard) == sentinel, "keyboard publication keeps a late arrival")
        }
        let listing = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        check(!listing.contains { $0.hasPrefix(".texttank-") }, "no promise staging files after failure")
        try require(editor.setSelectionAnchor(bytes.count, caret: 0), "restore the file selection")
        let saved = folder.appendingPathComponent("Saved.txt")
        let (save, _) = try present { file, complete in
            check(file.name == "Field Notes.txt" && file.data == bytes, "keyboard route reviews the same UTF-8 data")
            complete(saved)
        }
        let saveButton = try requireValue(
            descendants(save.contentView!).first { $0.identifier?.rawValue == "promise.save" } as? NSButton, "Save")
        let defaultCell = try requireValue(save.defaultButtonCell, "keyboard Save default")
        try require(defaultCell === saveButton.cell, "Save is the Return action in the native alert")
        defaultCell.performClick(saveButton)
        _ = spinUntil(timeout: 4, "keyboard output published") { (try? Data(contentsOf: saved)) == bytes }
        check(
            editor.revision == revision && editor.selectionSnapshot == selection && doc.isDocumentEdited
                && board.string(forType: .string) == "untouched",
            "file drag, errors and keyboard export preserve editor state and clipboard")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == "outside", "file export adds no edit to Undo")
        let unsafe = SelectionFile.suggestedStem(Data("# ../A:B/\u{202e}word".utf8))
        check(
            !unsafe.hasPrefix(".") && !unsafe.contains("/") && !unsafe.contains(":") && !unsafe.contains("\u{202e}")
                && SelectionFile.suggestedStem(Data("plain".utf8)) == "Selection",
            "heading names remove path and direction controls and fall back without borrowing other text")
        check(SelectionFile.suggestedStem(Data("Title\n=====\n".utf8)) == "Title", "Setext heading suggests a name")
        let long = SelectionFile.suggestedStem(Data(("# " + String(repeating: "é", count: 400) + "\n# Next").utf8))
        check(long.utf8.count <= 120 && long.hasPrefix("é"), "names are bounded at character boundaries")
        let limit = String(repeating: "x", count: DragExcerpt.maximumBytes + 1)
        _ = editor.setSelectionAnchor(0, caret: 0)
        editor.replaceSelection(limit)
        _ = editor.setSelectionAnchor(0, caret: DragExcerpt.maximumBytes)
        check(tab.validateMenuItem(command), "32 KiB of Source can be exported")
        _ = editor.setSelectionAnchor(0, caret: limit.utf8.count)
        check(!tab.validateMenuItem(command), "oversized selections cannot be exported")
        try require(
            editor.setSelectionRanges([
                TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 3, caret: 4)
            ]), "two ranges for a file")
        check(!tab.validateMenuItem(command), "multiple selections cannot be exported as one file")
    }

    @MainActor private final class TestComposer: MessageDraftComposer {
        var subject: String?
        var replaceSettings = false
        var recipients: [String]? = ["old@example.invalid"] {
            didSet { if replaceSettings { recipients = ["unexpected@example.invalid"] } }
        }
        var eligible = true
        var onCheck: (() -> Void)?
        var checks = 0
        var openings = [[String]]()
        func canPerform(withItems items: [Any]?) -> Bool {
            checks += 1
            onCheck?()
            return eligible && (items as? [String])?.count == 1
        }
        func perform(withItems items: [Any]) { openings.append(items as? [String] ?? []) }
    }

    @MainActor private final class TitleReplyGate {
        var reply: CheckedContinuation<DraftTitle.Result, Never>?
        func delayed() async -> DraftTitle.Result { await withCheckedContinuation { reply = $0 } }
        func finish() {
            reply?.resume(returning: .title("Late"))
            reply = nil
        }
    }

    private static func titleSuggestion() throws {
        check(
            DraftTitle.generatedName(" Garden notes.\n") == "Garden notes" && !DraftTitle.valid("Garden notes."),
            "148 remove sentence period from model output only")
        check(!DraftTitle.valid(DraftTitle.generatedName("../Notes.")), "148 unsafe model path stays invalid")
        let title = "Cafe\u{301} 👩🏽‍💻"
        let section = "A passage.\r\n## " + title + "\nMore text.\r"
        let start = Date()
        for _ in 0..<100 { _ = DraftTitle.heading(section, startsLine: true, endsLine: true) }
        print("TIMING 148 100 selected headings ms", Date().timeIntervalSince(start) * 1000)
        for bad in [
            "", " ", " name", ".hidden", "\u{200d}.hidden", "name\u{200d}", ".\u{301}budget", ".\u{FE0F}private",
            "\u{2800}", "bad.", "x/y", "x:y", "x\\y",
            "a\u{202e}b", "a\u{85}b", "\u{200d}", "a\u{0}b",
            "a\n", String(repeating: "a", count: 201), String(repeating: "é", count: 100)
        ] {
            check(!DraftTitle.valid(bad), "148 unsafe or oversized name refused")
        }
        check(
            DraftTitle.valid(title) && DraftTitle.valid("שלום") && DraftTitle.valid(String(repeating: "a", count: 200)),
            "148 Unicode and inclusive length")
        check(DraftTitle.collides("Café.txt", with: ["CAFE\u{301}.TXT"]), "148 equivalent name collision")
        check(
            DraftTitle.heading("partial\n# Last", startsLine: true, endsLine: false) == nil, "148 no partial last line")
        check(
            DraftTitle.heading("## False\nBody", startsLine: false, endsLine: true) == nil, "148 no partial first line")
        check(DraftTitle.heading("Body\n\nTitle\n=====\n", startsLine: true, endsLine: true) == "Title", "148 Setext")
        check(
            DraftTitle.heading("~~~\n# Example\n~~~\n", startsLine: true, endsLine: true) == nil,
            "148 no fenced heading")
        let other = DocumentFactory.makeUntitled()
        defer { other.close() }
        other.pendingDraftName = "Taken.txt"
        let doc = DocumentFactory.makeUntitled()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "148 tab")
        let editor = tab.activeEditor
        let parent = try requireValue(tab.hostWindow, "148 parent")
        let command = try item(["File", "Document", "Suggest a Title…"])
        let prefix = "# Private\n", source = prefix + section + "Outside"
        let low = prefix.utf8.count, high = low + section.utf8.count
        editor.replaceSelection(source)
        doc.flushRecovery()
        let id = doc.recoveryID, revision = editor.revision
        try require(
            spinUntil(timeout: 3, "148 recovered") { (try? TextDocument.recovery.load(id: id).text) == source },
            "148 baseline recovery")
        let snapshot = try Data(contentsOf: TextDocument.recovery.fileURL(for: id))
        tab.host.activate(tab, focus: false)
        try require(parent.makeFirstResponder(editor.rotorTextView), "148 focus")
        check(!tab.validateMenuItem(command), "148 no implicit document")
        try require(
            editor.setSelectionRanges([
                TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: low, caret: high)
            ]), "148 multiple")
        check(!tab.validateMenuItem(command), "148 refuses multiple selections")
        func present() throws -> TitleReview {
            try require(editor.setSelectionAnchor(high, caret: low), "148 reverse selection")
            try require(tab.validateMenuItem(command), "148 eligible")
            let review = try requireValue(TitleReview(tab), "148 review")
            review.show()
            try require(parent.attachedSheet === review.form.window, "148 attached")
            return review
        }
        func dismissed() throws {
            try require(
                spinUntil(timeout: 3, "148 dismissed") {
                    parent.attachedSheet == nil && parent.firstResponder === editor.rotorTextView
                }, "148 focus restored")
        }
        do {
            let review = try present()
            defer { review.form.close() }
            let w = review.form.window
            let controls = descendants(try requireValue(w.contentView, "148 content"))
            let buttons = try ["generate", "heading", "cancel", "use"].map { id in
                try requireValue(controls.first { $0.identifier?.rawValue == "title." + id } as? NSButton, "148 button")
            }
            check(
                buttons.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }
                    && review.name.accessibilityLabel()?.isEmpty == false, "148 labels")
            check(buttons[3].keyEquivalent.isEmpty && buttons[2].keyEquivalent == "\u{1b}", "148 no default acceptance")
            for reverse in [false, true] {
                for b in (reverse ? Array(buttons.reversed()) : buttons) {
                    w.sendEvent(try key(48, "\t", reverse ? .shift : [], in: w))
                    try require(w.firstResponder === b, "148 key order")
                }
                w.sendEvent(try key(48, "\t", reverse ? .shift : [], in: w))
                check(review.name.currentEditor() === w.firstResponder, "148 keyboard cycle")
            }
            let input = try requireValue(review.name.currentEditor() as? NSTextView, "148 literal field")
            check(
                input.writingToolsBehavior == .none && input.inlinePredictionType == .no
                    && !input.isAutomaticTextReplacementEnabled, "148 literal review after refocus")
            review.useHeading()
            check(review.name.stringValue.utf8.elementsEqual(title.utf8), "148 first selected heading only")
            try recordReviewAppearances(w, as: "148-heading")
            review.name.stringValue = "Bad/Name"
            review.submit()
            check(!review.form.validation.isHidden && doc.pendingDraftName == nil, "148 invalid remains editable")
            try recordReviewAppearances(w, as: "148-invalid")
            for (result, feedback) in [
                (DraftTitle.Result.unavailable, "unavailable"), (.unsupported, "language"), (.failed, "Couldn’t"),
                (.title("bad/path"), "Couldn’t"), (.title("Garden"), "Generated")
            ] {
                review.generator = { text in text.utf8.elementsEqual(section.utf8) ? result : .failed }
                review.generate()
                try require(spinUntil(timeout: 3, "148 reply") { buttons[0].isEnabled }, "148 finished")
                check(
                    review.status.stringValue.contains(feedback)
                        && (feedback == "Generated" || review.name.stringValue == "Bad/Name")
                        && doc.pendingDraftName == nil, "148 result needs review")
            }
            check(review.name.stringValue == "Garden", "148 model receives only selected bytes")
            let gate = TitleReplyGate()
            review.generator = { _ in await gate.delayed() }
            review.generate()
            try require(spinUntil(timeout: 3, "148 delayed generator") { gate.reply != nil }, "148 generator started")
            review.submit()
            check(!buttons[3].isEnabled && doc.pendingDraftName == nil, "148 no approval during generation")
            review.name.stringValue = "Manual"
            review.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            gate.finish()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            check(review.name.stringValue == "Manual", "148 edit cancels generation")
            review.generate()
            try require(
                spinUntil(timeout: 3, "148 second delayed generator") { gate.reply != nil }, "148 generator restarted")
            try require(w.performKeyEquivalent(with: try key(53, "\u{1b}", in: w)), "148 Escape")
            gate.finish()
            try dismissed()
            review.submit()
            check(
                doc.pendingDraftName == nil && review.name.stringValue == "Manual", "148 cancellation and late approval"
            )
        }
        do {
            let review = try present()
            review.generator = { _ in .title("Stale") }
            review.generate()
            _ = editor.setSelectionAnchor(0, caret: 0)
            try require(spinUntil(timeout: 3, "148 stale") { !review.form.validation.isHidden }, "148 stale feedback")
            review.submit()
            check(review.name.stringValue.isEmpty && doc.pendingDraftName == nil, "148 stale result refused")
            review.form.close()
            try dismissed()
        }
        try require(editor.setSelectionAnchor(low, caret: low + 3), "148 no heading")
        let blank = try requireValue(TitleReview(tab), "148 no heading review")
        blank.show()
        let root = try requireValue(blank.form.window.contentView, "148 content")
        check(
            (descendants(root).first { $0.identifier?.rawValue == "title.heading" } as? NSButton)?.isEnabled == false,
            "148 no heading still permits typing")
        blank.form.close()
        try dismissed()
        let review = try present()
        review.name.stringValue = "taken"
        review.submit()
        check(!review.form.validation.isHidden && doc.pendingDraftName == nil, "148 other draft collision")
        review.name.stringValue = title
        review.submit()
        try dismissed()
        check(
            doc.pendingDraftName == title + ".txt" && doc.fileURL == nil && doc.isDocumentEdited,
            "148 explicit name only")
        let panel = NSSavePanel()
        check(
            doc.prepareSavePanel(panel) && panel.nameFieldStringValue == title + ".txt" && doc.pendingDraftName == nil,
            "148 one panel hint")
        let retained = try Data(contentsOf: TextDocument.recovery.fileURL(for: id))
        check(
            snapshot == retained && id == doc.recoveryID && editor.utf8Data == Data(source.utf8)
                && editor.revision == revision && editor.selectionCaret == low && editor.selectionAnchor == high,
            "148 intact recovery, bytes, revision and selection")
        doc.pendingDraftName = "Taken.txt"
        let collision = NSSavePanel()
        check(doc.prepareSavePanel(collision) && collision.nameFieldStringValue != "Taken.txt", "148 late collision")
        doc.pendingDraftName = "Garden.txt"
        doc.noteAppliedLanguage("markdown")
        check(doc.pendingDraftName == nil, "148 discard hint after language change")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text.isEmpty, "148 original insertion remains the next Undo")
    }

    private static func messageDraft(in folder: URL) throws {
        let start = Date()
        let title = "Café 🧭"
        let section = "## " + title + "\r\nשלום\nMixed e\u{301} endings\r"
        let prefix = "# Private notes\n"
        let offset = prefix.utf8.count
        let end = offset + section.utf8.count
        let text = prefix + section + "## Private tail"
        for value in [
            "A\r\nBcc: example", "A\nB", "A\u{2028}B", "A\u{85}B", "A\u{202e}B", "A\0", "A\t",
            String(repeating: "é", count: 129)
        ] {
            check(!MessageDraftReview.validSubject(value), "068 unsafe or oversized subject refused")
        }
        check(
            MessageDraftReview.validSubject("") && MessageDraftReview.validSubject(String(repeating: "é", count: 128)),
            "068 optional subject and inclusive UTF-8 limit")
        check(MessageDraftReview.suggestion("plain\n# A later heading").isEmpty, "068 no later heading borrowed")
        check(MessageDraftReview.suggestion("Title\r\n=====\r\nBody") == "Title", "068 selected Setext heading")
        check(
            MessageDraftReview.suggestion("# Hidden\u{202e}suffix\ntext").isEmpty,
            "068 unsafe heading leaves subject blank")
        for _ in 0..<100 { _ = MessageDraftReview.suggestion(section) }
        print("TIMING 068 subject and bounds checks including 100 headings ms", Date().timeIntervalSince(start) * 1000)

        let (doc, tab) = try open("Message.txt", "saved", in: folder)
        defer { doc.close() }
        let editor = tab.activeEditor
        let parent = try requireValue(tab.hostWindow, "068 parent")
        let command = try item(["File", "Share", "Draft Email from Selection…"])
        try require(editor.setSelectionAnchor(0, caret: editor.byteLength), "068 setup")
        editor.replaceSelection(text)
        let recovery = doc.recoveryID
        let revision = editor.revision
        let mail = TestComposer()
        func focus() throws {
            tab.host.activate(tab, focus: false)
            try require(parent.makeFirstResponder(editor.rotorTextView), "068 focus Source")
        }
        try focus()
        check(!tab.validateMenuItem(command), "068 empty selection is unavailable")
        try require(
            editor.setSelectionRanges([
                TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: offset, caret: end)
            ]), "068 multiple selections")
        check(!tab.canDraftMessage, "068 multiple selections are unavailable")
        try require(editor.setSelectionAnchor(offset, caret: offset + 6), "068 partial heading")
        check(MessageDraftReview(tab)?.subject.string.isEmpty == true, "068 partial heading never borrows its ending")
        func present() throws -> MessageDraftReview {
            try focus()
            try require(editor.setSelectionAnchor(end, caret: offset), "068 reverse selection")
            try require(tab.validateMenuItem(command), "068 menu command eligible")
            let review = try requireValue(MessageDraftReview(tab), "068 create review")
            review.composer = { mail }
            review.show()
            try require(parent.attachedSheet === review.form.window, "068 attached sheet")
            return review
        }
        func dismissed() throws {
            try require(
                spinUntil(timeout: 3, "068 focus returned") {
                    parent.attachedSheet == nil && parent.firstResponder === editor.rotorTextView
                }, "068 dismissed to Source")
        }
        do {
            let review = try present()
            defer { review.form.close() }
            let window = review.form.window
            let controls = descendants(try requireValue(window.contentView, "068 content"))
            let cancel = try requireValue(
                controls.first { $0.identifier?.rawValue == "messageDraft.cancel" } as? NSButton, "068 cancel")
            let open = try requireValue(
                controls.first { $0.identifier?.rawValue == "messageDraft.open" } as? NSButton, "068 open")
            check(
                review.body.string.utf8.elementsEqual(section.utf8) && !review.body.isEditable,
                "068 exact mixed-ending message including heading and no adjacent notes")
            check(
                review.subject.string == title && review.subject.isEditable,
                "068 editable subject from selected heading")
            check(open.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}", "068 explicit handoff and Escape")
            let chain: [NSView] = [review.subject, review.body, cancel, open]
            check(chain.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "068 named controls")
            for reverse in [false, true] {
                let order = reverse ? Array(chain.dropFirst().reversed()) : Array(chain.dropFirst())
                for view in order + [review.subject] {
                    window.sendEvent(try key(48, "\t", reverse ? .shift : [], in: window))
                    try require(window.firstResponder === view, "068 Tab order")
                }
            }
            check(window.firstResponder === review.subject, "068 Tab and reverse Tab reach every control")
            try recordReviewAppearances(window, as: "068-email")
            review.subject.string = "Draft\r\nCc: fake@example.invalid"
            review.submit()
            check(
                !review.form.validation.isHidden && mail.checks == 0 && review.subject.string.contains("Cc:"),
                "068 invalid subject remains for correction without service contact")
            try recordReviewAppearances(window, as: "068-invalid")
            try require(window.performKeyEquivalent(with: try key(53, "\u{1b}", in: window)), "068 Escape")
            try dismissed()
            review.submit()
            check(mail.checks == 0 && mail.openings.isEmpty, "068 no contact on cancellation or late approval")
        }
        do {
            let review = try present()
            defer { review.form.close() }
            review.composer = { nil }
            review.submit()
            check(
                !review.form.validation.isHidden && review.form.acceptsActions && mail.checks == 0,
                "068 unavailable mail keeps review open")
            let changed = TestComposer()
            changed.replaceSettings = true
            review.composer = { changed }
            review.submit()
            check(
                changed.checks == 1 && changed.openings.isEmpty && review.form.acceptsActions,
                "068 altered recipients refuse handoff")
            review.composer = { mail }
            mail.eligible = false
            review.submit()
            check(
                mail.checks == 1 && mail.openings.isEmpty && review.form.acceptsActions,
                "068 unsupported body refuses handoff")
            mail.eligible = true
            mail.onCheck = { _ = editor.setSelectionAnchor(0, caret: 0) }
            review.submit()
            mail.onCheck = nil
            check(mail.checks == 2 && mail.openings.isEmpty, "068 rechecks source after service validation")
            review.submit()
            check(mail.checks == 2 && mail.openings.isEmpty, "068 stale selection never reaches composer again")
            review.form.close()
            try dismissed()
        }
        editor.readOnly = true
        do {
            let review = try present()
            defer { review.form.close() }
            let subject = "Réunion 👩🏽‍💻 · שלום"
            review.subject.string = subject
            mail.onCheck = { [weak review] in review?.submit() }
            review.submit()
            mail.onCheck = nil
            review.submit()
            try dismissed()
            check(
                mail.checks == 3 && mail.openings.count == 1 && mail.openings.first?.count == 1
                    && mail.openings.first?.first?.utf8.elementsEqual(section.utf8) == true,
                "068 exactly one plain body on explicit approval")
            check(
                mail.subject?.utf8.elementsEqual(subject.utf8) == true && mail.recipients == [],
                "068 exact edited subject with empty recipients")
            check(
                editor.checkedUTF8Data == Data(text.utf8) && editor.selectionAnchor == end
                    && editor.selectionCaret == offset && editor.revision == revision && doc.recoveryID == recovery
                    && doc.isDocumentEdited, "068 read-only selection and edited document intact")
        }
        editor.readOnly = false
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == "saved", "068 editor Undo still targets the original edit")
        editor.text = String(repeating: "x", count: DetectionSelection.maximumBytes + 1)
        try focus()
        _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
        check(!tab.canDraftMessage, "068 over-limit selection refused")
        _ = editor.setSelectionAnchor(0, caret: DetectionSelection.maximumBytes)
        check(tab.canDraftMessage, "068 exact selection limit accepted")
    }

    static func sharing(in folder: URL) throws {
        try titleSuggestion()
        try messageDraft(in: folder.appendingPathComponent("email"))
        try dragExcerpt(in: folder.appendingPathComponent("excerpt"))
        try selectionFile(in: folder.appendingPathComponent("selection-file"))

        let sample = "🧭 cafe\u{301}\r\nשלום\n"
        let (source, tab) = try open("A #1.txt", "saved\r\n", in: folder)
        defer { source.close() }
        let editor = source.editor
        let selection = try item(["File", "Share", "Share Selection…"])
        let whole = try item(["File", "Share", "Share Document…"])
        check(!tab.validateMenuItem(selection) && tab.validateMenuItem(whole), "share scope with no selection")
        let window = try requireValue(tab.hostWindow, "sharing window")
        // Capture the handoff just before AppKit would contact any sharing service.
        func shareCopy(_ pane: EditorWindowController, choice: NSApplication.ModalResponse? = nil) throws -> Data? {
            var result: Data?
            pane.beginSharingDocument { origin, file in
                defer { file.remove() }
                check(origin === pane && result == nil, "one sharing handoff from the original tab")
                result = try? Data(contentsOf: file.url)
            }
            if let choice {
                let sheet = try requireValue(window.attachedSheet, "edited file offers a version choice")
                window.endSheet(sheet, returnCode: choice)
            } else {
                check(window.attachedSheet == nil && pane.preparingShare, "one version goes straight to preparation")
            }
            _ = spinUntil(timeout: 4, "sharing preparation completed") {
                window.attachedSheet == nil && result != nil && !pane.preparingShare
            }
            return result
        }
        check(
            try shareCopy(tab) == Data("saved\r\n".utf8) && !source.isDocumentEdited,
            "an unchanged saved document goes directly to the picker")
        do {
            let draft = DocumentFactory.makeUntitled()
            defer { draft.close() }
            draft.editor.replaceSelection(sample)
            let pane = try requireValue(draft.presentation, "untitled share tab")
            check(
                try shareCopy(pane) == Data(sample.utf8) && draft.fileURL == nil && draft.isDocumentEdited,
                "an untitled document goes directly to the picker without saving")
            pane.beginSharingDocument { _, file in
                file.remove()
                check(false, "an intervening edit prevents the stale handoff")
            }
            draft.editor.replaceSelection("later edit")
            _ = spinUntil(timeout: 4, "stale sharing preparation ends") { !pane.preparingShare }
        }
        tab.host.activate(tab)
        _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
        editor.replaceSelection(sample + "private tail")
        _ = editor.setSelectionAnchor(sample.utf8.count, caret: 0)
        let revision = editor.revision, ranges = editor.selectionSnapshot
        editor.readOnly = true
        check(
            tab.validateMenuItem(selection) && tab.selectionForSharing()?.utf8.elementsEqual(sample.utf8) == true,
            "only the backward multiline selection is shared from read-only source")
        var sharedSelection: String?
        tab.beginSharingSelection { text, pane in
            check(pane === editor && sharedSelection == nil, "the active source pane anchors the picker once")
            sharedSelection = text
        }
        check(
            sharedSelection?.utf8.elementsEqual(sample.utf8) == true && window.attachedSheet == nil
                && !tab.statusText.contains("🧭") && !tab.statusText.contains("private tail"),
            "selection reaches the picker directly without leaving any passage in status")
        check(
            try shareCopy(tab, choice: .alertFirstButtonReturn) == Data((sample + "private tail").utf8),
            "Current Copy shares all current text without writing the document")
        check(
            try shareCopy(tab, choice: .alertSecondButtonReturn) == Data("saved\r\n".utf8),
            "Last Saved File shares verified disk bytes even when the editor has edits")
        tab.beginSharingDocument { _, file in
            file.remove()
            check(false, "cancelling the version choice never starts a handoff")
        }
        let sheet = try requireValue(window.attachedSheet, "document version choice")
        let cancel = descendants(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }
        check(cancel?.keyEquivalent == "\u{1b}", "Escape cancels the version choice")
        window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
        _ = spinUntil(timeout: 4, "cancel document sharing") { window.attachedSheet == nil }
        check(
            !tab.preparingShare && editor.revision == revision && editor.selectionSnapshot == ranges
                && source.isDocumentEdited,
            "sharing and cancellation preserve edits and selection")
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 4), TTSelectionRange(anchor: 5, caret: 6)])
        check(
            !tab.validateMenuItem(selection) && tab.selectionForSharing() == nil,
            "multiple ranges never broaden share scope")
        do {
            for (input, expected) in [
                (#"api_key="first\"SYNTHETIC_PRIVATE_SUFFIX""#, "[…]"),
                (#"password='secret\'suffix' keeps this"#, "[…] keeps this"),
                ("password=\"unterminated prefix and suffix\r\nnext line", "[…]\r\nnext line"),
                (#"path="/Users/Example User/Synthetic Folder/name" after"#, "path=[…] after")
            ] {
                check(
                    SharingRedactions.suggestedCopy(of: input)?.utf8.elementsEqual(expected.utf8) == true,
                    "redaction masks the complete quoted span including spaces and escapes")
            }
            let sensitive = "🔐 e\u{301}\r\nAPI_KEY=synthetic-only\r\n/Users/sample/file.txt"
            let draft = DocumentFactory.makeUntitled()
            defer { draft.close() }
            let pane = try requireValue(draft.presentation, "private review source")
            let sourcePane = pane.activeEditor
            sourcePane.replaceSelection(sensitive + " other")
            _ = sourcePane.setSelectionAnchor(sensitive.utf8.count, caret: 0)
            let initialRevision = sourcePane.revision, initialRanges = sourcePane.selectionSnapshot
            var received: [String] = []
            func review() throws -> ([NSButton], NSTextView) {
                pane.beginSelectionShareReview { text, original in
                    check(original === sourcePane, "private review returns to the selected pane")
                    received.append(text)
                }
                _ = spinUntil(timeout: 4, "private review presentation") { window.attachedSheet != nil }
                let sheet = try requireValue(window.attachedSheet, "local review attached")
                let controls = descendants(try requireValue(sheet.contentView, "private review controls"))
                check(
                    controls.compactMap { ($0 as? NSTextField)?.stringValue }.contains { $0.contains("can miss") },
                    "review discloses detection limits")
                let copy = try requireValue(controls.compactMap { $0 as? NSTextView }.first, "editable excerpt")
                check(
                    copy.isEditable && copy.string.utf8.elementsEqual(sensitive.utf8)
                        && !pane.statusText.contains("synthetic-only"), "review starts with the exact local excerpt")
                return (controls.compactMap { $0 as? NSButton }, copy)
            }
            func button(_ items: [NSButton], _ title: String) throws -> NSButton {
                try requireValue(items.first { $0.title == title }, "private review action " + title)
            }
            let (buttons, copy) = try review()
            try button(buttons, "Apply Suggested Redactions").performClick(nil)
            check(
                copy.string.utf8.elementsEqual("🔐 e\u{301}\r\n[…]\r\n[…]".utf8),
                "redaction preserves surrounding Unicode and CRLF")
            copy.insertText(
                "Reviewed", replacementRange: NSRange(location: 0, length: (copy.string as NSString).length))
            try button(buttons, "Choose Destination…").performClick(nil)
            _ = spinUntil(timeout: 4, "reviewed excerpt delivered to private receiver") { !received.isEmpty }
            check(
                received == ["Reviewed"] && sourcePane.revision == initialRevision
                    && sourcePane.selectionSnapshot == initialRanges,
                "only the edited review copy leaves the sheet")
            let (cancelButtons, _) = try review()
            try button(cancelButtons, "Cancel").performClick(nil)
            _ = spinUntil(timeout: 4, "cancel excerpt review") { window.attachedSheet == nil }
            let (staleButtons, _) = try review()
            _ = sourcePane.setSelectionAnchor(0, caret: 0)
            try button(staleButtons, "Choose Destination…").performClick(nil)
            _ = spinUntil(timeout: 4, "stale excerpt review dismissed") { window.attachedSheet == nil }
            check(
                received == ["Reviewed"] && sourcePane.text == sensitive + " other"
                    && !pane.canReviewSelectionForSharing,
                "cancellation and stale or empty selection cannot hand off text")
            sourcePane.text = String(repeating: "a", count: ShareReview.maximumBytes + 1)
            _ = sourcePane.setSelectionAnchor(0, caret: sourcePane.byteLength)
            check(
                !pane.canReviewSelectionForSharing && pane.canShareSelection,
                "private review cap is enforced before capture independently of direct sharing")
        }
        let disk = try requireValue(source.diskURL, "saved path")
        let digest = try requireValue(source.originalDiskFingerprint, "saved fingerprint")
        let format = FileFormat(encoding: .utf16LE, bom: true)
        let encoded = try FileCodec.encode(editor.text, format: format)
        let current = try ShareFile.prepare(.current(Data(editor.text.utf8), format), name: "Untitled.txt")
        let saved = try ShareFile.prepare(.saved(disk, digest), name: disk.lastPathComponent)
        defer {
            current.remove()
            saved.remove()
        }
        let mode = try FileManager.default.attributesOfItem(atPath: current.url.path)[.posixPermissions] as? NSNumber
        let directory = current.url.deletingLastPathComponent()
        let parentMode =
            try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        check(mode?.intValue == 0o600 && parentMode?.intValue == 0o700, "private share file and folder")
        check(
            (try? Data(contentsOf: current.url)) == encoded
                && (try? Data(contentsOf: saved.url)) == Data("saved\r\n".utf8)
                && saved.url != disk && saved.url.lastPathComponent == disk.lastPathComponent,
            "current strict UTF-16 BOM and saved CRLF copies have independent exact bytes")
        let session = ShareSession(item: current.url, temporaryFile: current, tab: tab)
        session.sharingServicePicker(NSSharingServicePicker(items: [current.url]), didChoose: nil)
        _ = spinUntil(timeout: 4, "picker cancellation retires only its own folder") {
            !FileManager.default.fileExists(atPath: directory.path)
        }
        check(
            (try? Data(contentsOf: disk)) == Data("saved\r\n".utf8)
                && FileManager.default.fileExists(atPath: saved.url.path),
            "the original and another active copy survive picker dismissal")
        try Data("changed".utf8).write(to: disk)
        do {
            let wrong = try ShareFile.prepare(.saved(disk, digest), name: "Wrong.txt")
            wrong.remove()
            check(false, "refuse changed saved contents")
        } catch WorkspaceError.invalid { check(true, "refuse changed saved contents") }
        editor.readOnly = false
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == "saved\r\n", "one Undo still undoes the original edit")
    }

    private static func appendSelection(in folder: URL, host: WorkspaceWindowController) throws {
        let sample = "🧭 café"
        let (source, tab) = try open("Source.txt", sample + " after", in: folder)
        defer { source.close() }
        let command = try item(["File", "Append Selection to File…"])
        check(
            command.action == #selector(EditorWindowController.appendSelectionToFile(_:))
                && !tab.validateMenuItem(command), "Append Selection is disabled for an empty selection")
        _ = source.editor.setSelectionAnchor(sample.utf8.count, caret: 0)
        try require(tab.validateMenuItem(command), "Append Selection accepts a backwards Unicode selection")
        func invoke(_ choose: @escaping () -> URL?) throws -> String? {
            var result: Result<String?, Error>?
            Task { @MainActor in
                do { result = .success(try await tab.appendSelection(choosing: choose)) } catch {
                    result = .failure(error)
                }
            }
            _ = spinUntil(timeout: 10, "append command finished") { result != nil }
            return try requireValue(result, "append result").get()
        }
        let url = folder.appendingPathComponent("Research Notes.txt")
        let format = FileFormat(encoding: .utf16LE, bom: true)
        let original = "Keep these spaces  \r\nLast line"
        try FileCodec.encode(original, format: format).write(to: url)
        try Data("root = true\n[*]\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n".utf8)
            .write(to: folder.appendingPathComponent(".editorconfig"))
        let cancelled = try invoke { nil }
        check(
            cancelled == nil && NSDocumentController.shared.document(for: url) == nil, "Cancel leaves the target closed"
        )
        do {
            _ = try invoke {
                _ = source.editor.setSelectionAnchor(0, caret: 0)
                return url
            }
            check(false, "a stale source selection must stop the append")
        } catch {
            check(NSDocumentController.shared.document(for: url) == nil, "stale selection leaves the target untouched")
        }
        _ = source.editor.setSelectionAnchor(sample.utf8.count, caret: 0)
        let message = try invoke { url }
        let target = try requireValue(
            NSDocumentController.shared.document(for: url) as? TextDocument, "destination tab")
        defer { target.close() }
        let expected = original + "\r\n" + sample
        let saved = try Data(contentsOf: url)
        let expectedBytes = try FileCodec.encode(expected, format: format)
        check(
            message?.contains("saved") == true && saved == expectedBytes && target.editor.text == expected,
            "closed UTF-16 file retains its BOM, CRLF and earlier whitespace, and the append reaches disk")
        check(
            host.active === tab && source.editor.selectedText == sample && source.editor.text == sample + " after",
            "source tab, text and selection survive the capture")
        _ = target.editor.setSelectionAnchor(target.editor.byteLength, caret: target.editor.byteLength)
        _ = target.editor.replaceSelection("\r\nDraft\r\n")
        let before = target.editor.text
        let unsaved = try invoke { url }
        let diskAfter = try Data(contentsOf: url)
        check(
            target.editor.text == before + sample && unsaved?.contains("Save its tab") == true && diskAfter == saved,
            "dirty target gets the selection after its trailing newline and keeps its other edits unsaved")
        target.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(target.editor.text == before, "one Undo removes only the passage")
        target.editor.readOnly = true
        do {
            _ = try invoke { url }
            check(false, "read-only destination must refuse the append")
        } catch { check(target.editor.text == before, "read-only destination keeps its content") }
        target.editor.readOnly = false
        do {
            _ = try invoke { source.fileURL }
            check(false, "the source cannot be its own destination")
        } catch { check(source.editor.text == sample + " after", "choosing the source preserves it") }

        func append(_ destination: AppendDestination) throws -> String? {
            var result: Result<String?, Error>?
            Task { @MainActor in
                do { result = .success(try await tab.appendSelection(destination: { destination })) } catch {
                    result = .failure(error)
                }
            }
            _ = spinUntil(timeout: 10, "favorite append finished") { result != nil }
            return try requireValue(result, "favorite append result").get()
        }
        let collection = folder.appendingPathComponent("Favorite.txt")
        try FileCodec.encode(original, format: format).write(to: collection)
        let first = try append(.picked(collection, keep: true))
        let store = AppendFavorites.shared
        let pinned = try requireValue(try store.entries().first, "saved favorite")
        let collector = try requireValue(
            NSDocumentController.shared.document(for: collection) as? TextDocument, "open favorite")
        defer { collector.close() }
        try pinned.validate()
        let firstBytes = try Data(contentsOf: collection)
        check(
            first?.contains("saved") == true && firstBytes == expectedBytes,
            "first append remembers the safe-saved UTF-16 destination")
        let second = try append(.favorite(pinned))
        let renewed = try requireValue(try store.entries().first, "renewed favorite")
        try renewed.validate()
        let twoPassages = expected + "\r\n" + sample
        let twoSaved = try Data(contentsOf: collection)
        let twoExpectedBytes = try FileCodec.encode(twoPassages, format: format)
        check(
            second?.contains("saved") == true && twoSaved == twoExpectedBytes,
            "second append saves to the same logical favorite after an atomic replacement")
        _ = collector.editor.setSelectionAnchor(0, caret: 0)
        _ = collector.editor.replaceSelection("Draft ")
        let pending = try append(.favorite(renewed))
        let stillSaved = try Data(contentsOf: collection)
        check(
            pending?.contains("Save its tab") == true && stillSaved == twoSaved,
            "favorite preserves pending edits on a dirty destination")
        collector.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(collector.editor.text == "Draft " + twoPassages, "one Undo removes just the appended passage")
        try collector.writeSafely(
            to: try requireValue(collector.fileURL, "favorite file URL"), ofType: TextDocument.plainTextType,
            for: .saveOperation)
        let afterSave = try requireValue(try store.entries().first, "favorite after separate Save")
        try afterSave.validate()
        let libraryURL = AppStorage.url(.appendFavorites)
        let privateBytes = try Data(contentsOf: libraryURL)
        let mode = try FileManager.default.attributesOfItem(atPath: libraryURL.path)[.posixPermissions] as? NSNumber
        check(
            mode?.intValue == 0o600 && privateBytes.range(of: Data(sample.utf8)) == nil,
            "the private favorite stores a destination identity without the selected passage")
        let diskBytes = try Data(contentsOf: collection)
        try diskBytes.write(to: collection, options: .atomic)
        do {
            _ = try append(.favorite(afterSave))
            check(false, "favorite refuses a replaced inode even with identical bytes")
        } catch {
            let replacement = try Data(contentsOf: collection)
            check(replacement == diskBytes, "stale favorite leaves replacement bytes untouched")
        }
        try store.remove(afterSave)
        let alias = folder.appendingPathComponent("Hard link to source.txt")
        try FileManager.default.linkItem(at: source.fileURL!, to: alias)
        do {
            _ = try append(.picked(alias, keep: true))
            check(false, "a hard link cannot be pinned and appended to from its source")
        } catch {
            let remaining = try store.entries()
            check(
                remaining.isEmpty && source.editor.text == sample + " after",
                "refused source alias leaves the source and favorites intact")
        }
    }

    private static func normalization(in folder: URL) throws {
        let passage = "cafe\u{301} e\u{301} ① ² ﬁ"
        let original = "start " + passage + " end"
        let (document, pane) = try open("normalization.txt", original, in: folder)
        defer { document.close() }
        let editor = pane.activeEditor
        let command = try item(["Edit", "Encode and Decode", "Normalize Unicode…"])
        let start = "start ".utf8.count
        _ = editor.setSelectionAnchor(start + passage.utf8.count, caret: start)
        func present() throws -> (FormPanel, NSPopUpButton, NSTableView, NSButton) {
            try require(
                pane.validateMenuItem(command) && NSApp.sendAction(command.action!, to: pane, from: command),
                "open Normalize Unicode from Edit")
            let form = try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "unicode.normalize" },
                "normalization sheet")
            let views = descendants(form.window.contentView!)
            let picker = try requireValue(views.compactMap { $0 as? NSPopUpButton }.first, "normalization form picker")
            let table = try requireValue(views.compactMap { $0 as? NSTableView }.first, "affected symbols")
            let apply = try requireValue(views.compactMap { $0 as? NSButton }.first { $0.title == "Apply" }, "Apply")
            return (form, picker, table, apply)
        }
        let (form, picker, table, apply) = try present()
        defer { form.close() }
        _ = spinUntil(timeout: 4, "NFC preview") { apply.isEnabled && table.numberOfRows == 1 }
        func value(_ column: Int, row: Int = 0) -> String? {
            (table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField)?.stringValue
        }
        check(
            picker.itemTitles == ["NFC", "NFD", "NFKC", "NFKD"] && picker.titleOfSelectedItem == "NFC"
                && value(0)?.contains("U+0065 U+0301") == true && value(1)?.contains("é") == true && value(2) == "2",
            "NFC shows exact source and destination code points and repeated occurrences")
        picker.selectItem(withTitle: "NFKC")
        picker.sendAction(picker.action, to: picker.target)
        _ = spinUntil(timeout: 4, "compatibility preview") { apply.isEnabled && table.numberOfRows == 4 }
        check(
            value(0, row: 1)?.contains("①") == true && value(1, row: 1)?.hasPrefix("1") == true
                && editor.text.utf8.elementsEqual(original.utf8), "compatibility symbols are previewed before applying")
        apply.performClick(nil)
        _ = spinUntil(timeout: 4, "close after normalization") { pane.hostWindow?.attachedSheet == nil }
        check(
            editor.selectedText.utf8.elementsEqual("café é 1 2 fi".utf8) && editor.selectionCaret == start,
            "apply keeps the converted range selected")
        editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text.utf8.elementsEqual(original.utf8), "one Undo restores the exact decomposed bytes")
        _ = editor.setSelectionAnchor(0, caret: 0)
        let (whole, _, _, normalize) = try present()
        defer { whole.close() }
        _ = spinUntil(timeout: 4, "document NFC preview") { normalize.isEnabled }
        normalize.performClick(nil)
        _ = spinUntil(timeout: 4, "document normalized") { pane.hostWindow?.attachedSheet == nil }
        check(
            editor.text.utf8.elementsEqual("start café é ① ² ﬁ end".utf8), "NFC applies even to canonically equal text")
        editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        _ = editor.setSelectionAnchor(0, caret: 0)
        let (stale, _, _, oldApply) = try present()
        defer { stale.close() }
        _ = spinUntil(timeout: 4, "stale preview ready") { oldApply.isEnabled }
        editor.text = "newer source"
        oldApply.performClick(nil)
        check(editor.text == "newer source" && !stale.validation.isHidden, "a stale sheet cannot replace newer text")
        stale.close()
        _ = spinUntil(timeout: 4, "close stale preview") { pane.hostWindow?.attachedSheet == nil }
    }

    private static func textConversions(in folder: URL) throws {
        let (doc, pane) = try open("conversions.txt", "", in: folder)
        defer { doc.close() }
        let editor = pane.activeEditor
        editor.configureTabWidth(4, useTabs: false)
        let whitespace = "Indentation and Whitespace"
        let cases: [(String, EditorTransform, String, String)] = [
            (whitespace, .cleanPDFText, "two\u{a0}   words", "two words"),
            (whitespace, .tabsToSpaces, "a\tb", "a   b"),
            (whitespace, .spacesToTabs, "a   b", "a\tb"),
            (whitespace, .indentationToTabs, "    a   b", "\ta   b"),
            ("Lines", .unwrapParagraphs, "one\r\ntwo\r\n\r\nthree", "one two\r\n\r\nthree"),
            ("Lines", .numericAscending, "10\n2\n-1.2", "-1.2\n2\n10"),
            ("Lines", .numericDescending, "2\n10", "10\n2"),
            ("Convert Case", .capitalizeLines, "one. two\nécole", "One. two\nÉcole"),
            ("Encode and Decode", .htmlEncode, "<x>&", "&lt;x&gt;&amp;"),
            ("Encode and Decode", .htmlDecode, "&amp;&#233;", "&é")
        ]
        for (group, transform, input, expected) in cases {
            let command = try item(["Edit", group, transform.title])
            for selected in [false, true] {
                let prefix = selected ? "before\n" : "", suffix = selected ? "\nafter" : ""
                editor.text = prefix + input + suffix
                let start = prefix.utf8.count
                _ = editor.setSelectionAnchor(selected ? start + input.utf8.count : 1, caret: selected ? start : 1)
                try require(
                    pane.validateMenuItem(command) && NSApp.sendAction(command.action!, to: pane, from: command),
                    "run \(transform.title)")
                check(
                    editor.text == prefix + expected + suffix && (!selected || editor.selectedText == expected),
                    "\(transform.title) converts the intended text and preserves the selection")
                editor.executeCommand(EditorCommand.undo.nativeIdentifier)
                check(editor.text == prefix + input + suffix, "one Undo restores \(transform.title)")
            }
        }
        editor.text = "é\tx"
        _ = editor.setSelectionAnchor(2, caret: 3)
        try pane.perform(command: "transform.tabsToSpaces")
        check(editor.text == "é   x", "selected tab uses the column of its multibyte prefix")
    }

    private static func documentCase(in folder: URL) throws {
        let (caseDoc, casePane) = try open("case.txt", "Two LINES\r\nécole", in: folder)
        let caseEditor = casePane.activeEditor
        _ = caseEditor.setSelectionAnchor(2, caret: 2)
        func convert(_ title: String) throws {
            let command = try item(["Edit", "Convert Case", title])
            try require(
                casePane.validateMenuItem(command) && NSApp.sendAction(command.action!, to: casePane, from: command),
                "run Convert Case from the Edit menu")
        }
        for (title, expected) in [
            ("Uppercase", "TWO LINES\r\nÉCOLE"), ("Lowercase", "two lines\r\nécole"),
            ("Title Case", "Two Lines\r\nÉcole")
        ] {
            try convert(title)
            check(
                caseEditor.text == expected && caseEditor.selectionStart == 2 && caseEditor.selectionEnd == 2,
                "menu command converts the entire document with an empty selection")
        }
        caseEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(caseEditor.text == "two lines\r\nécole", "one Undo restores the whole document after Title Case")

        let prefix = "keep: ", passage = "ﬁrst ÉCOLE", suffix = " END"
        caseEditor.text = prefix + passage + suffix
        let start = prefix.utf8.count
        _ = caseEditor.setSelectionAnchor(start + passage.utf8.count, caret: start)
        try convert("Title Case")
        check(
            caseEditor.text == prefix + "First École" + suffix && caseEditor.selectedText == "First École"
                && caseEditor.selectionCaret == start,
            "only the selected words change and a backward selection follows their new UTF-8 length")
        let afterTitle = caseEditor.revision
        try convert("Title Case")
        check(caseEditor.revision == afterTitle, "repeating Title Case keeps the selection and adds no edit")
        caseEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(caseEditor.text == prefix + passage + suffix, "one Undo restores the selected passage")
        let sample = "prefix: ﬁrst NASA? ‘élan.’ next word! suffix"
        let excerpt = "ﬁrst NASA? ‘élan.’ next word!"
        let converted = "First NASA? ‘Élan.’ Next word!"
        caseEditor.text = sample
        let offset = "prefix: ".utf8.count
        _ = caseEditor.setSelectionAnchor(offset + excerpt.utf8.count, caret: offset)
        try convert("Sentence Case")
        check(
            caseEditor.text == "prefix: " + converted + " suffix" && caseEditor.selectedText == converted
                && caseEditor.selectionCaret == offset,
            "Sentence Case confines the change to the backward selection and retains it after Unicode expansion")
        caseEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(caseEditor.text == sample, "one Undo restores the selected sentences")
        _ = caseEditor.setSelectionAnchor(4, caret: 4)
        try convert("Sentence Case")
        check(
            caseEditor.text == "Prefix: ﬁrst NASA? ‘Élan.’ Next word! Suffix"
                && caseEditor.selectionStart == caseEditor.selectionEnd,
            "with only a caret, Sentence Case starts at the beginning of the document")
        let revision = caseEditor.revision
        try convert("Sentence Case")
        check(caseEditor.revision == revision, "repeating Sentence Case adds no edit")
        caseEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(caseEditor.text == sample, "one Undo restores the whole document after Sentence Case")
        let command = try item(["Edit", "Convert Case", "Sentence Case"])
        caseEditor.readOnly = true
        check(!casePane.validateMenuItem(command), "Sentence Case is disabled for a read-only document")
        caseEditor.readOnly = false
        caseDoc.close()
    }

    private static func headingLinks(in folder: URL, host: WorkspaceWindowController) throws {
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        let (pasteDoc, pastePane) = try open("Spreadsheet.md", "Before\r\nAfter", in: folder)
        let paste = try item(["Edit", "Paste Through", "Paste as Markdown Table with Headers"])
        let pasteEditor = pastePane.activeEditor
        _ = pasteEditor.setSelectionAnchor(8, caret: 8)
        board.clearContents()
        board.setString("Wrong flavor", forType: .string)
        board.setString("Item\tPrice\r\nA|B\t001\r\n", forType: .tabularText)
        try require(
            pastePane.validateMenuItem(paste) && NSApp.sendAction(paste.action!, to: pastePane, from: paste),
            "paste a spreadsheet through the native menu")
        _ = spinUntil(timeout: 4, "table pasted") { pasteEditor.text.contains("| Item | Price |") }
        check(
            pasteEditor.text == "Before\r\n\r\n| Item | Price |\r\n| --- | --- |\r\n| A\\|B | 001 |\r\n\r\nAfter",
            "table paste separates surrounding prose, preserves CRLF, leading zeroes and literal pipes")
        _ = pasteEditor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(pasteEditor.text == "Before\r\nAfter", "one Undo restores the source")
        let withoutHeaders = try item(["Edit", "Paste Through", "Paste as Markdown Table without Headers"])
        _ = pasteEditor.setSelectionAnchor(8, caret: 8)
        try require(
            pastePane.validateMenuItem(withoutHeaders)
                && NSApp.sendAction(withoutHeaders.action!, to: pastePane, from: withoutHeaders),
            "paste the same clipboard selection without headers")
        _ = spinUntil(timeout: 4, "headerless table pasted") { pasteEditor.text.contains("| Item | Price |") }
        check(
            pasteEditor.text
                == "Before\r\n\r\n|  |  |\r\n| --- | --- |\r\n| Item | Price |\r\n| A\\|B | 001 |\r\n\r\nAfter",
            "both copied rows remain data in a headerless Markdown table")
        _ = pasteEditor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(pasteEditor.text == "Before\r\nAfter", "one Undo restores the source after a headerless paste")
        pasteDoc.close()
        let content = "# _Checklist_\r\n\r\n```\r\n# Checklist\r\n```\r\n\r\n## Checklist\r\nReview\r\n"
        let (target, targetPane) = try open("Release #1.md", content, in: folder.appendingPathComponent("docs"))
        _ = spinUntil(timeout: 4, "headings available") { target.structureMap != nil }
        targetPane.activeEditor.show(line: 8, column: 1)
        let copy = try item(["Edit", "Copy Options", "Copy Link to Heading"])
        let targetWindow = try requireValue(targetPane.hostWindow, "heading window")
        let field = NSTextField()
        targetWindow.contentView?.addSubview(field)
        targetWindow.makeFirstResponder(field)
        let writes = board.changeCount
        targetPane.copyLinkToHeading(nil)
        check(
            !targetPane.validateMenuItem(copy) && board.changeCount == writes,
            "a text field cannot copy the previous heading")
        targetWindow.makeFirstResponder(targetPane.keyboardFocusView)
        field.removeFromSuperview()
        try require(
            targetPane.validateMenuItem(copy) && NSApp.sendAction(copy.action!, to: targetPane, from: copy),
            "dispatch the Copy Link to Heading menu command")
        check(
            board.string(forType: .string) == "[Checklist](Release%20%231.md#checklist-1)",
            "Copy Link to Heading escapes the filename and disambiguates real headings outside fences")
        let (source, sourcePane) = try open("README.md", "# Index\n\nMore here: ", in: folder)
        defer { source.close() }
        let offset = source.editor.byteLength
        _ = source.editor.setSelectionAnchor(offset, caret: offset)
        let contentView = try requireValue(
            descendants(sourcePane.activeEditor).first {
                String(describing: type(of: $0)).hasSuffix("TTContentView")
            }, "native paste responder")
        try require(NSApp.sendAction(#selector(NSText.paste(_:)), to: contentView, from: nil), "paste the heading link")
        let original = source.editor.text
        check(original.hasSuffix("[Checklist](docs/Release%20%231.md#checklist-1)"), "relative path after native Paste")
        target.close()
        _ = source.editor.setSelectionAnchor(0, caret: 0)
        try require(sourcePane.chooseViewMode(.both), "show rendered Markdown link")
        _ = spinUntil(timeout: 10, "rendered Markdown is current") {
            sourcePane.previewCoordinator?.pane.webPresenter?.settledScrollMap != nil
        }
        let web = try requireValue(sourcePane.previewCoordinator?.pane.webPresenter?.webView, "Markdown web view")
        let js = "var r=document.querySelector('a').getBoundingClientRect(); [r.left+r.width/2,r.top+r.height/2]"
        let coords = try requireValue(PreviewNativeChecks.script(web, js) as? [Double], "rendered link coordinates")
        let point = web.convert(
            NSPoint(x: coords[0], y: web.isFlipped ? coords[1] : web.bounds.height - coords[1]), to: nil)
        let window = try requireValue(web.window, "owned link window")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try requireValue(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1), "owned pointer event")
            if type == .leftMouseDown { web.mouseDown(with: event) } else { web.mouseUp(with: event) }
        }
        _ = spinUntil(timeout: 5, "closed target reopened at second heading") {
            host.active !== sourcePane && host.active?.activeEditor.statusInfo.line == 7
        }
        let destination = try requireValue(host.active, "linked document")
        check(
            (destination.document as? TextDocument)?.fileURL?.lastPathComponent == "Release #1.md"
                && destination.activeEditor.statusInfo.line == 7, "cross-file link opens the requested heading")
        let back = try requireValue(host.visitHistory.back.last, "Back from heading")
        host.visitHistory.visit(back, backwards: true, from: destination)
        check(
            host.active === sourcePane && source.editor.selectionCaret == 9 && source.editor.text == original,
            "Back returns to the clicked source paragraph and preserves its unsaved Markdown")
        (destination.document as? TextDocument)?.close()
    }

    private static func namedHistory(in folder: URL, host: WorkspaceWindowController, app: AppDelegate) throws {
        let source = "# October\nold\n\n## November\n\n```\n# A sample heading\n```\nInvoice due\n"
        let (notes, tab) = try open("Months.md", source, in: folder)
        let byte = Array(source.utf8).count - 5
        let editor = tab.primaryEditor
        _ = editor.setSelectionAnchor(byte, caret: byte)
        _ = spinUntil(timeout: 4, "the Markdown history fixture is parsed") { notes.structureMap != nil }
        let csv = "Customer,\"Tax rate\",Total\r\n\"Adams, Inc.\r\nHQ\",12%,100\r\n"
        let (table, sheet) = try open("Invoices.csv", csv, in: folder)
        _ = spinUntil(timeout: 4, "the CSV history fixture is parsed") { table.structureMap != nil }
        sheet.activeEditor.show(line: 3, column: 6)
        let cell = try requireValue(VisitedPlace(sheet), "CSV visit")
        check(cell.label.contains("Invoices.csv › Tax rate"), "a quoted multiline record uses its real CSV column name")
        let savedSettings = app.settings.value
        var disabled = savedSettings
        disabled.csvFirstRowAsHeadings = false
        try app.settings.save(disabled)
        check(
            !cell.label.contains("Tax rate") && cell.label.contains("Invoices.csv"),
            "turning CSV headings off also hides previously captured column names")
        try app.settings.save(savedSettings)
        let note = try requireValue(host.visitHistory.back.last(where: { $0.tab == tab.tabID }), "Markdown departure")
        check(
            note.label.contains("Months.md › November"), "a history entry uses the section heading outside a code fence"
        )
        let inserted = "Résumé\r\nSecond line\n"
        _ = editor.setSelectionAnchor(0, caret: 0)
        try require(
            editor.replaceSelections([inserted], expectedRevision: editor.revision), "insert lines above a visit")
        host.visitHistory.visit(note, backwards: true, from: sheet)
        check(
            host.active === tab && editor.selectionCaret == byte + inserted.utf8.count,
            "Back follows the original text when multibyte lines are inserted above it")
        let next = try requireValue(host.visitHistory.forward.last, "CSV return")
        let pos = sheet.activeEditor.selectionCaret
        _ = sheet.activeEditor.setSelectionAnchor(0, caret: 0)
        try require(
            sheet.activeEditor.replaceSelections(["\r\n"], expectedRevision: sheet.activeEditor.revision),
            "insert above the Forward destination")
        host.visitHistory.visit(next, backwards: false, from: tab)
        check(
            host.active === sheet && sheet.activeEditor.selectionCaret == pos + 2,
            "Forward follows the same destination through a CRLF insertion")
        _ = sheet.activeEditor.executeCommand(.init(rawValue: "undo"))
        _ = editor.executeCommand(.init(rawValue: "undo"))
        check(editor.text == source && sheet.activeEditor.text == csv, "Back and Forward preserve document Undo")
        notes.close()
        let (reopened, reopenedTab) = try open("Months.md", inserted + source, in: folder)
        check(
            note.position.resolve(in: reopened) == byte + inserted.utf8.count,
            "a reopened history entry locates its unique source line after an external insertion")
        let duplicate = (inserted + source) + "Invoice due\n"
        reopenedTab.primaryEditor.text = duplicate
        check(
            note.position.resolve(in: reopened) == nil, "reopened history never guesses between identical source lines")
        _ = reopenedTab.primaryEditor.executeCommand(.init(rawValue: "undo"))
        reopened.close()
        table.close()
    }

    static func focusAreas(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        typealias Kind = WindowAreaFocusController.Kind
        let window = try requireValue(host.window, "fixture: workspace window")
        let browser = app.workspaceBrowser, focus = host.areaFocus
        let folder = root.appendingPathComponent("areas")
        let originalSize = window.contentView?.bounds.size ?? NSSize(width: 1080, height: 720)
        window.setContentSize(NSSize(width: 1400, height: 700))
        defer {
            browser.hide()
            NSDocumentController.shared.documents.filter { $0.fileURL?.path.hasPrefix(folder.path) == true }
                .forEach { $0.close() }
            _ = host.setEditorLayout(.single)
            window.setContentSize(originalSize)
        }
        check(host.setEditorLayout(.single), "fixture: one editor group")
        try appendSelection(in: folder.appendingPathComponent("append"), host: host)
        try documentCase(in: folder)
        try textConversions(in: folder)
        try normalization(in: folder)
        try headingLinks(in: folder.appendingPathComponent("links"), host: host)
        let links = folder.appendingPathComponent("document-links")
        let linkRoots = try MarkdownDocumentLinkChecks.prepare(links)
        for root in linkRoots { try browser.store.addFolder(root) }
        do {
            defer { for root in linkRoots { try? browser.store.removeFolder(root) } }
            let (doc, pane) = try open("Origin.md", MarkdownDocumentLinkChecks.original, in: links)
            defer { doc.close() }
            try MarkdownDocumentLinkChecks.run(owner: pane, editor: pane.activeEditor, root: links) { result, message in
                try require(result, message)
            }
        }
        try namedHistory(in: folder, host: host, app: app)
        let lines = (1...400).map { "line \($0)" }.joined(separator: "\n")
        let (_, plainTab) = try open("plain.txt", lines, in: folder)
        let (_, notesTab) = try open("notes.md", "# Notes\n\nSome text.\n", in: folder)
        let plainID = try requireValue(plainTab.tabID, "fixture: plain tab")
        let notesID = try requireValue(notesTab.tabID, "fixture: notes tab")
        host.activate(plainTab)
        let toggle = try item(["View", "Editor Groups", "Path Bar"])
        let previousVisibility = app.settings.value.pathBar ?? true
        if !previousVisibility { app.settings.toggle(.pathBar) }
        plainTab.updatePathBarVisibility()
        let pathArea = try requireValue(
            host.areaFocus.areas().first { $0.kind == .pathBar }, "the visible file path is a keyboard area")
        check(
            pathArea.target.isDescendant(of: plainTab.pathBar) && !plainTab.pathBar.isHidden,
            "the path bar exposes the active file")
        let beforeJump = VisitedPlace(plainTab)
        host.activate(notesTab)
        host.activate(plainTab)
        check(host.visitHistory.back.contains(where: { $0.tab == notesID }), "switching tabs records their locations")
        if let place = host.visitHistory.back.last {
            host.visitHistory.visit(place, backwards: true, from: plainTab)
            check(
                host.active === notesTab && host.visitHistory.forward.last?.tab == beforeJump?.tab,
                "Back activates the prior tab and preserves the return location")
            if let returning = host.visitHistory.forward.last {
                host.visitHistory.visit(returning, backwards: false, from: notesTab)
            }
            check(host.active === plainTab, "Forward restores the departed tab")
        }
        check(choose(toggle), "View toggles the path bar")
        plainTab.updatePathBarVisibility()
        check(
            plainTab.pathBar.isHidden && !host.areaFocus.areas().contains(where: { $0.kind == .pathBar }),
            "hiding Path Bar removes its row from the keyboard route")
        defer { if previousVisibility { app.settings.toggle(.pathBar) } }
        let editor = plainTab.primaryEditor
        _ = editor.setSelectionAnchor(40, caret: 55)
        editor.restoreClosedTabView(anchor: 40, caret: 55, firstVisibleLine: 120)
        window.contentView?.layoutSubtreeIfNeeded()
        struct Snapshot: Equatable {
            let anchor: Int, caret: Int, line: Int, revision: UInt64
            let active: [TabID?], selected: Set<TabID>
        }
        func snapshot() -> Snapshot {
            Snapshot(
                anchor: editor.selectionAnchor, caret: editor.selectionCaret, line: editor.firstVisibleLine,
                revision: UInt64(editor.revision), active: host.model.groups.map(\.activeTab),
                selected: host.tabSelection.selected(in: host.model, group: .first))
        }
        func responder() -> NSView? {
            if let text = window.firstResponder as? NSText, text.isFieldEditor { return text.delegate as? NSView }
            return window.firstResponder as? NSView
        }
        func keyboard(in view: NSView?) -> Bool { view.map { responder()?.isDescendant(of: $0) == true } ?? false }
        func kinds() -> [Kind] { focus.areas().map(\.kind) }
        func current() -> Kind? {
            let ring = focus.areas()
            return focus.currentArea(in: ring).map { ring[$0].kind }
        }
        let surface = try requireValue(host.groupSurfaces[.first], "fixture: first group")
        window.makeFirstResponder(plainTab.keyboardFocusView)
        let before = snapshot()
        check(
            before.line == 120 && before.anchor == 40 && before.caret == 55,
            "fixture: a selection and a scroll position")

        // The commands and their keys.
        let next = try item(["Window", "Move Focus", "Move Focus to Next Area"])
        let previous = try item(["Window", "Move Focus", "Move Focus to Previous Area"])
        let f6 = String(UnicodeScalar(UInt32(NSF6FunctionKey))!)
        check(
            next is DefaultShortcutItem && previous is DefaultShortcutItem && next.target === focus
                && previous.target === focus && next.keyEquivalent == f6 && next.keyEquivalentModifierMask == []
                && previous.keyEquivalent == f6 && previous.keyEquivalentModifierMask == [.shift],
            "DS-73 Window > Move Focus lists both commands, with F6 and Shift-F6 as yielding defaults")
        let moveMenu = try requireValue(try item(["Window", "Move Focus"]).submenu, "fixture: Move Focus submenu")
        let aliases = moveMenu.items.filter(\.isHidden)
        check(
            aliases.map(\.keyEquivalent) == ["`", "~"]
                && aliases.allSatisfy {
                    $0.allowsKeyEquivalentWhenHidden && $0.keyEquivalentModifierMask == [.command, .option]
                        && $0 is DefaultShortcutItem
                } && aliases.map(\.action) == [next.action, previous.action],
            "each has a second key that needs no function key: Option-Command-` and Shift-Option-Command-`")
        func allItems(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(allItems) ?? []) } }
        let bar = try requireValue(NSApp.mainMenu, "fixture: menu bar")
        let sameKeys = allItems(bar).filter { [f6, "`", "~"].contains($0.keyEquivalent) }
        check(
            sameKeys.count == 4 && sameKeys.allSatisfy { $0.action == next.action || $0.action == previous.action },
            "no other menu command uses F6 or the backtick key")
        let windowMenu = try requireValue(bar.items.first { $0.title == "Window" }?.submenu, "fixture: Window menu")
        let listed = windowMenu.items.filter {
            !$0.isSeparatorItem && !$0.isHidden && $0.action != #selector(NSWindow.makeKeyAndOrderFront(_:))
        }
        let drawn = windowMenu.items.filter { !$0.isSeparatorItem && !$0.isHidden }
        check(
            listed.count == 16 && drawn.count <= 20,
            "DS-23 the Window menu has sixteen items of its own, which leaves room for the windows AppKit lists after them: \(listed.count) own, \(drawn.count) drawn"
        )
        let several = try requireValue(
            try item(["Window", "Close Multiple Tabs"]).submenu, "the commands that close several tabs share a submenu")
        check(
            several.items.compactMap { $0.representedObject as? String } == [
                "closeOthers", "closeLeft", "closeRight", "closeGroup", "closeSaved"
            ]
                && several.items.allSatisfy {
                    $0.target === app && $0.action == #selector(AppDelegate.performTabCommand(_:))
                }
                && windowMenu.items.contains { $0.representedObject as? String == "close" },
            "Close Multiple Tabs holds the five bulk closes with their command identities; Close Tab stays at the top level"
        )
        // The fixture's Window rows are the menu as built: position, title, action, key, target.
        func rows(_ menu: NSMenu, path: [Int]) -> [[String: String]] {
            // AppKit fills Services with actions installed on this Mac when contextual menus open.
            guard menu !== NSApp.servicesMenu else { return [] }
            return menu.items.enumerated().flatMap { index, item -> [[String: String]] in
                let position = path + [index]
                let row: [String: String] = [
                    "position": position.map(String.init).joined(separator: "."), "title": item.title,
                    "action": item.action.map(NSStringFromSelector) ?? "", "key": item.keyEquivalent,
                    "modifiers": String(item.keyEquivalentModifierMask.rawValue),
                    "target": item.target == nil ? "responder" : "explicit",
                    "object": item.representedObject.map { String(describing: $0) } ?? ""
                ]
                return [row] + (item.submenu.map { rows($0, path: position) } ?? [])
            }
        }
        let fixture =
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: TestPaths.fixtures.appendingPathComponent("menu-tree.json")))
            as! [[String: String]]
        let windowIndex = try requireValue(bar.items.firstIndex { $0.title == "Window" }, "fixture: Window position")
        let expected = fixture.filter { $0["position"]?.hasPrefix("\(windowIndex).") == true }
        // AppKit appends the open windows to this menu while the application runs.
        let actual = rows(windowMenu, path: [windowIndex]).filter { $0["action"] != "makeKeyAndOrderFront:" }
        if !check(
            Array(actual.prefix(expected.count)) == expected
                && actual.dropFirst(expected.count).allSatisfy { $0["action"] == "" },
            "the menu fixture's Window rows are the Window menu as built, the two commands and their second keys included"
        ) {
            print("NOTE Window rows not in the fixture: \(actual.filter { !expected.contains($0) })")
        }
        let palette = app.commandDiscovery.commands(in: bar)
        check(
            [WindowAreaFocusController.nextTitle, WindowAreaFocusController.previousTitle].allSatisfy { title in
                palette.filter { $0.path == "Window › Move Focus › " + title && $0.row.enabled }.count == 1
            }, "the Command Palette lists both commands once each")
        // The whole golden menu tree is the menu bar as built, every menu and every row.
        let listedRows = expected.filter { ($0["position"] ?? "").split(separator: ".").count == 2 }.count
        // AppKit also puts a separator before the windows it lists at the end of the Window menu.
        let liveBar = rows(bar, path: []).filter { $0["action"] != "makeKeyAndOrderFront:" }.filter {
            !($0["action"] == "" && $0["title"] == "" && $0["position"] == "\(windowIndex).\(listedRows)")
        }
        let known = Set(fixture), built = Set(liveBar)
        let stray = liveBar.filter { !known.contains($0) }, absent = fixture.filter { !built.contains($0) }
        if !check(stray.isEmpty && absent.isEmpty, "the whole menu fixture equals the menu bar as built in this host") {
            print(
                "NOTE menu rows not in the fixture: \(stray.prefix(8)); fixture rows not in the menu: \(absent.prefix(8))"
            )
        }

        // Settings > Shortcuts: both commands can be given a key, and their defaults give way.
        let catalog = ShortcutCatalog.catalog(in: bar)
        let nextID = try requireValue(ShortcutCatalog.identifier(for: next), "fixture: Next Area identifier")
        let entries = catalog.entries.filter { $0.item === next || $0.item === previous }
        check(
            entries.map(\.title) == [
                "Window › Move Focus › Move Focus to Next Area", "Window › Move Focus › Move Focus to Previous Area"
            ]
                && entries.allSatisfy { $0.kind == .assignable(yields: true) }
                && entries.map { $0.standard?.displayText ?? "" } == ["F6", "⇧F6"]
                && entries.map { $0.standard?.spokenText ?? "" } == ["F6", "Shift-F6"],
            "the Shortcuts list shows both commands with F6 and Shift-F6, assignable, as defaults that give way: \(entries.map { "\($0.title) \($0.kind) \($0.standard?.displayText ?? "-")" })"
        )
        check(
            aliases.map { alias in catalog.aliases.first { $0.item === alias }?.standard }
                == [WindowAreaFocusController.nextAlternate, WindowAreaFocusController.previousAlternate],
            "their second keys are known to the shortcut model as aliases, which give way to an assigned key")
        check(
            [WindowAreaFocusController.nextAlternate, WindowAreaFocusController.previousAlternate].map(\.spokenText)
                == [
                    "Option-Command-Backtick", "Option-Shift-Command-Backtick"
                ] && MenuShortcut("~", [.command]).spokenText == "Shift-Command-Backtick"
                && MenuShortcut("?", [.command]).spokenText == "Command-?",
            "the second keys are said as the key presses they are; other shifted symbols are said as before: \([WindowAreaFocusController.nextAlternate, WindowAreaFocusController.previousAlternate].map(\.spokenText))"
        )
        let pressF6 = try key(97, f6, [.function], in: window)
        let pressShiftF6 = try key(97, f6, [.function, .shift], in: window)
        check(
            MenuShortcut(pressF6) == WindowAreaFocusController.nextShortcut
                && MenuShortcut(pressShiftF6) == WindowAreaFocusController.previousShortcut
                && ShortcutPolicy.refusal(for: WindowAreaFocusController.nextShortcut) == nil
                && ShortcutPolicy.refusal(for: WindowAreaFocusController.nextAlternate) == nil,
            "a pressed function key is recorded as that key, and none of the four keys is refused")
        var assigned = app.settings.value
        assigned.assignShortcut(MenuShortcut("j", [.command, .control]), to: nextID, in: catalog.context)
        ShortcutCatalog.apply(assigned, to: bar)
        check(
            next.keyEquivalent == "j" && next.keyEquivalentModifierMask == [.command, .control]
                && previous.keyEquivalent == f6 && aliases.map(\.keyEquivalent) == ["`", "~"],
            "a shortcut assigned to Move Focus to Next Area replaces F6 on its item only")
        var taken = app.settings.value
        let upperID = EditorCommand.upper.rawValue
        taken.assignShortcut(
            WindowAreaFocusController.nextShortcut, to: upperID, replacing: [nextID], in: catalog.context)
        ShortcutCatalog.apply(taken, to: bar)
        check(
            next.keyEquivalent.isEmpty && previous.keyEquivalent == f6
                && allItems(bar).contains { $0.representedObject as? String == upperID && $0.keyEquivalent == f6 },
            "F6 given to another command leaves Move Focus to Next Area without it")
        ShortcutCatalog.apply(app.settings.value, to: bar)
        check(
            next.keyEquivalent == f6 && next.keyEquivalentModifierMask == []
                && previous.keyEquivalentModifierMask == [.shift]
                && aliases.map(\.keyEquivalent) == ["`", "~"],
            "fixture: the default keys are back")

        // One group, one tab showing Source: tabs, text, status.
        check(
            kinds() == [.tabs, .text, .status] && current() == .text,
            "the areas of one group are its tabs, text and status row")
        let said = NativeFixtureEnvironment.announcements.count
        check(choose(next) && current() == .status, "Move Focus to Next Area moves from the text to the status row")
        let statusControls = surface.statusControls
        check(
            !statusControls.isEmpty && window.firstResponder === statusControls.first
                && statusControls.allSatisfy { $0.focusRingType != .none },
            "the first status item has the keyboard, with the standard focus ring")
        check(
            focus.lastAnnouncement == "Document status."
                && NativeFixtureEnvironment.announcements.dropFirst(said).contains("Document status."),
            "DS-72 the area reached is announced")
        check(snapshot() == before, "the selection, the scroll position, the text and the active tab are unchanged")
        check(choose(next) && current() == .tabs, "then round to the tab strip")
        let plainTitle = try requireValue(surface.tabTitle(plainID), "fixture: plain.txt tab title")
        let notesTitle = try requireValue(surface.tabTitle(notesID), "fixture: notes.md tab title")
        check(
            window.firstResponder === plainTitle && plainTitle.focusRingType != .none
                && focus.lastAnnouncement == "Tabs.",
            "the active tab's title has the keyboard and the standard focus ring")
        check(choose(next) && current() == .text && keyboard(in: editor), "and back to the text")
        check(focus.lastAnnouncement == "Text of plain.txt.", "the text is announced by its document's name (DS-71)")
        check(snapshot() == before, "a whole round changes nothing")
        check(
            choose(previous) && current() == .tabs && choose(previous) && current() == .status && choose(previous)
                && current() == .text && snapshot() == before,
            "Move Focus to Previous Area visits the same areas in the opposite order")

        // With the sidebar and the find bar shown: sidebar, tabs, find bar, text, status.
        let restoreRoom = WorkspaceRoom.grant(host)
        defer { restoreRoom() }
        check(host.setSidebarShown(true, browser: browser), "fixture: the Workspace Browser is shown")
        plainTab.showFind(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(
            kinds() == [.sidebar, .tabs, .findBar, .text, .status],
            "the sidebar and the find bar join the ring while they are shown: \(kinds())")
        let shown = snapshot()
        var visited: [Kind] = []
        for _ in 0..<5 {
            focus.move(1)
            if let kind = current() { visited.append(kind) }
        }
        check(
            visited == [.status, .sidebar, .tabs, .findBar, .text] && snapshot() == shown,
            "Next visits each area that is present, in order, and returns to the text: \(visited)")
        visited = []
        for _ in 0..<5 {
            focus.move(-1)
            if let kind = current() { visited.append(kind) }
            if current() == .sidebar {
                check(window.firstResponder === browser.outline, "in the sidebar the list has the keyboard")
            }
            if current() == .findBar {
                check(keyboard(in: plainTab.findField), "in the find bar the Find field has it")
            }
        }
        check(
            visited == [.findBar, .tabs, .sidebar, .status, .text] && snapshot() == shown,
            "Previous visits them in the opposite order: \(visited)")
        // Escape in the sidebar returns to the text.
        focus.move(1)
        focus.move(1)
        check(current() == .sidebar, "fixture: the keyboard is in the sidebar")
        browser.outline.keyDown(with: try key(53, "\u{1B}", in: window))
        check(keyboard(in: editor) && host.isSidebarShown, "Escape in the sidebar returns the keyboard to the text")
        browser.hide()
        // Escape on a button of the find bar closes the bar, as it does in the Find field (DS-35).
        let findBar = try requireValue(plainTab.findBar, "fixture: find bar")
        let findButton = try requireValue(
            EditorGroupSurface.controls(in: findBar).first, "fixture: a button in the find bar")
        window.makeFirstResponder(findButton)
        check(current() == .findBar, "a button of the find bar is in the find bar's area")
        findButton.keyDown(with: try key(53, "\u{1B}", in: window))
        check(
            !plainTab.findBarVisible && keyboard(in: editor) && snapshot() == shown,
            "Escape there closes the find bar and returns the keyboard to the text")
        plainTab.hideFind(nil)
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(kinds() == [.tabs, .text, .status], "hidden again, they leave the ring")

        // In the tab strip: arrows move between tabs, Tab reaches the close button, Return selects.
        focus.move(-1)
        check(window.firstResponder === plainTitle, "fixture: the keyboard is on the active tab's title")
        plainTitle.keyDown(with: try key(124, right, in: window))
        check(
            window.firstResponder === notesTitle && snapshot() == before,
            "Right Arrow moves the keyboard to the next tab without selecting it")
        notesTitle.keyDown(with: try key(124, right, in: window))
        check(window.firstResponder === notesTitle, "at the last tab Right Arrow stays")
        notesTitle.keyDown(with: try key(123, left, in: window))
        check(window.firstResponder === plainTitle, "Left Arrow moves back")
        plainTitle.keyDown(with: try key(48, "\t", in: window))
        let closePlain = window.firstResponder as? NSButton
        check(
            closePlain != nil && closePlain !== plainTitle && closePlain?.accessibilityLabel() == "Close plain.txt"
                && closePlain?.focusRingType != NSFocusRingType.none,
            "Tab reaches the tab's close button, which is named for its document (DS-70)")
        closePlain?.keyDown(with: try key(124, right, in: window))
        check(window.firstResponder === notesTitle, "from a close button Right Arrow moves to the next tab")
        notesTitle.keyDown(with: try key(48, "\u{19}", [.shift], in: window))
        check(window.firstResponder === closePlain, "Shift-Tab steps back through the controls")
        closePlain?.keyDown(with: try key(48, "\u{19}", [.shift], in: window))
        check(
            window.firstResponder === plainTitle && snapshot() == before,
            "back to the first title; nothing was closed or selected")
        // The mark of a tab that shows its preview is reached the same way.
        check(notesTab.setViewMode(.both, movingFocus: false), "fixture: notes.md shows Both")
        window.contentView?.layoutSubtreeIfNeeded()
        let withMark = surface.tabControls
        check(
            withMark.count == 6 && withMark[3].accessibilityLabel() == "Show source for notes.md",
            "the mark of a tab in Both is one of the strip's keyboard stops: \(withMark.map { $0.accessibilityLabel() ?? "" })"
        )
        check(notesTab.setViewMode(.source, movingFocus: false), "fixture: notes.md shows Source again")
        window.makeFirstResponder(plainTitle)
        plainTitle.keyDown(with: try key(124, right, in: window))
        notesTitle.keyDown(with: try key(36, "\r", in: window))
        check(
            host.model.activeTab?.id == notesID && keyboard(in: notesTab.activeEditor),
            "Return on a tab's title selects that tab and puts the keyboard in its text")
        focus.move(-1)
        check(window.firstResponder === notesTitle, "fixture: back on the notes.md title")
        notesTitle.keyDown(with: try key(123, left, in: window))
        plainTitle.keyDown(with: try key(49, " ", in: window))
        check(
            host.model.activeTab?.id == plainID && keyboard(in: editor) && snapshot() == before,
            "Space on a tab's title selects it too; its selection and scroll position are as they were")
        // Escape from the tab strip and from the status row.
        focus.move(-1)
        plainTitle.keyDown(with: try key(53, "\u{1B}", in: window))
        check(keyboard(in: editor) && snapshot() == before, "Escape in the tab strip returns the keyboard to the text")

        // In the status row: arrows and Tab move between items.
        focus.move(1)
        let items = surface.statusControls
        check(
            items.count >= 3 && window.firstResponder === items[0], "fixture: the keyboard is on the first status item")
        check(
            items.allSatisfy { ($0.accessibilityLabel() ?? "").isEmpty == false },
            "DS-70 every status item that takes the keyboard has a name")
        surface.keyDown(with: try key(124, right, in: window))
        check(window.firstResponder === items[1], "Right Arrow moves to the next status item")
        surface.keyDown(with: try key(48, "\t", in: window))
        check(window.firstResponder === items[2], "Tab moves on")
        surface.keyDown(with: try key(123, left, in: window))
        surface.keyDown(with: try key(48, "\u{19}", [.shift], in: window))
        check(window.firstResponder === items[0] && snapshot() == before, "Left Arrow and Shift-Tab move back")
        window.makeFirstResponder(items[items.count - 1])
        surface.keyDown(with: try key(124, right, in: window))
        check(window.firstResponder === items[items.count - 1], "at the last item Right Arrow stays")
        surface.keyDown(with: try key(48, "\t", in: window))
        check(current() == .tabs, "Tab at the last item leaves the row for the next area")
        focus.move(-1)
        check(current() == .status, "fixture: back in the status row")
        surface.keyDown(with: try key(53, "\u{1B}", in: window))
        check(keyboard(in: editor) && snapshot() == before, "Escape in the status row returns the keyboard to the text")
        // The status row's buttons run one command; Return presses them. Position opens Go to Line.
        focus.move(1)
        let position = try requireValue(
            surface.statusControls.first {
                !($0 is NSPopUpButton) && ($0.identifier?.rawValue ?? "").hasPrefix("status.position")
            },
            "the position item is a button among the status row's keyboard stops: \(surface.statusControls.map { $0.accessibilityLabel() ?? "" })"
        )
        check(
            surface.statusControls.contains { $0 is NSPopUpButton },
            "the pull-down fields are keyboard stops too")
        window.makeFirstResponder(position)
        surface.keyDown(with: try key(36, "\r", in: window))
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            plainTab.goToLineBarVisible && kinds() == [.tabs, .goToLine, .text, .status] && current() == .goToLine
                && keyboard(in: plainTab.goToLineBar.field),
            "Return on the position button opens Go to Line, which joins the ring while it is shown: \(kinds())")
        // Round the ring and back into the bar by the command.
        window.makeFirstResponder(plainTab.goToLineBar.cancelButton)
        check(current() == .goToLine, "the bar's buttons belong to its area")
        plainTab.goToLineBar.field.stringValue = "300"
        plainTab.goToLineBar.cancelButton.keyDown(with: try key(53, "\u{1B}", in: window))
        check(
            !plainTab.goToLineBarVisible && keyboard(in: editor) && snapshot() == before,
            "Escape on a button of Go to Line closes it and puts the caret, selection and scroll position back")
        // Leaving Go to Line by Move Focus is not Return: nothing of the previewed line is kept.
        for direction in [1, -1] {
            plainTab.goToLine(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            let field = plainTab.goToLineBar.field
            check(
                plainTab.goToLineBarVisible && keyboard(in: field),
                "fixture: Go to Line is open with the keyboard in its field")
            field.stringValue = "300"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
            let previewed = snapshot() != before
            focus.move(direction)
            settle(0.1)
            check(
                !plainTab.goToLineBarVisible && current() == (direction == 1 ? .text : .tabs) && snapshot() == before,
                "Move Focus \(direction == 1 ? "forward" : "back") out of Go to Line closes it and leaves the caret, selection and scroll as they were before it opened (line 300 was previewed: \(previewed))"
            )
            window.makeFirstResponder(plainTab.keyboardFocusView)
        }
        plainTab.goToLine(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            kinds() == [.tabs, .goToLine, .text, .status],
            "Go to Line is in the ring while it is shown")
        plainTab.cancelGoToLine(nil)
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(
            !plainTab.goToLineBarVisible && snapshot() == before,
            "fixture: Go to Line is closed and the editor is as it was")
        // An operation's Cancel button and a follow-up are stops while they are shown.
        let center = StatusOperationCenter.shared
        let delay = center.revealDelay
        center.revealDelay = 0
        let operation = center.begin("Checking the fixture", in: editor, cancelLabel: "Cancel the fixture check") {}
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            surface.statusControls.contains { $0.identifier?.rawValue == StatusBadgeRow.cancelIdentifier },
            "while an operation runs its Cancel button is one of the status row's keyboard stops: \(surface.statusControls.map { $0.identifier?.rawValue ?? "" })"
        )
        center.end(operation)
        center.revealDelay = delay
        window.contentView?.layoutSubtreeIfNeeded()
        var followed = 0
        plainTab.offerStatusFollowUp(
            StatusFollowUp(
                title: "Show Fixture", accessibilityLabel: "Show the fixture's result",
                toolTip: "Shows the fixture's result.",
                run: { followed += 1 }, isCurrent: { true }))
        window.contentView?.layoutSubtreeIfNeeded()
        let withFollowUp = surface.statusControls
        let followUp = try requireValue(
            withFollowUp.first { $0.identifier?.rawValue == StatusBadgeRow.followUpIdentifier },
            "a follow-up button is one of the status row's keyboard stops: \(withFollowUp.map { $0.identifier?.rawValue ?? "" })"
        )
        let followUpAt = try requireValue(withFollowUp.firstIndex { $0 === followUp }, "fixture: follow-up position")
        window.makeFirstResponder(withFollowUp[0])
        for _ in 0..<followUpAt { surface.keyDown(with: try key(124, right, in: window)) }
        check(
            window.firstResponder === followUp && current() == .status && followUp.focusRingType != .none
                && followUp.accessibilityLabel() == "Show the fixture's result",
            "the arrow keys reach the follow-up button, which is named for what it does (DS-70)")
        surface.keyDown(with: try key(36, "\r", in: window))
        check(followed == 1 && snapshot() == before, "Return presses it once and changes nothing else")
        surface.keyDown(with: try key(53, "\u{1B}", in: window))
        check(keyboard(in: editor), "Escape from it returns the keyboard to the text")
        plainTab.offerStatusFollowUp(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        // Narrow: the fields that do not fit move into More, which is the last stop.
        window.setContentSize(NSSize(width: 800, height: 700))
        check(host.setEditorLayout(.twoColumns), "fixture: two columns, so the status row is narrow")
        window.contentView?.layoutSubtreeIfNeeded()
        let narrow = surface.statusControls
        if let more = narrow.first(where: { $0.identifier?.rawValue == StatusBadgeRow.overflowIdentifier }) {
            window.makeFirstResponder(narrow[0])
            for _ in 1..<narrow.count { surface.keyDown(with: try key(124, right, in: window)) }
            check(
                narrow.last === more && window.firstResponder === more && more.focusRingType != .none,
                "in a narrow group the More pull-down is the row's last stop and the arrow keys reach it")
            surface.keyDown(with: try key(36, "\r", in: window))
            check(window.firstResponder === more, "Return does not open a pull-down; Space does")
        } else {
            print("NOTE the status row showed no More pull-down at \(surface.bounds.width) points")
        }
        check(host.setEditorLayout(.single), "fixture: one group again")
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(snapshot() == before, "fixture: the editor is as it was")

        // With nothing holding the keyboard the first move reaches the text.
        window.makeFirstResponder(nil)
        check(
            focus.move(1) && current() == .text && keyboard(in: editor),
            "with the keyboard nowhere, the first move reaches the text")

        // Source, Preview and Both.
        host.activate(notesTab)
        check(notesTab.setViewMode(.both), "fixture: notes.md shows Both")
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(notesTab.activeEditor)
        check(kinds() == [.tabs, .text, .preview, .status], "in Both the source is followed by the preview")
        check(
            focus.move(1) && current() == .preview && keyboard(in: notesTab.previewCoordinator?.pane)
                && focus.lastAnnouncement == "Preview of notes.md.",
            "Next moves from the source to the preview, and says so")
        check(
            focus.move(-1) && current() == .text && keyboard(in: notesTab.activeEditor),
            "and Previous back to the source")
        check(notesTab.setViewMode(.preview), "fixture: notes.md shows Preview alone")
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            kinds() == [.tabs, .preview, .status],
            "a tab that shows Preview alone offers the preview, not its hidden source")
        for _ in 0..<3 { focus.move(1) }
        check(
            notesTab.viewMode == .preview && current() == .preview,
            "a whole round leaves the tab in Preview: the hidden source never took the keyboard")
        check(notesTab.setViewMode(.source), "fixture: notes.md shows Source")
        host.activate(plainTab)

        // More tabs than fit: the list of open tabs is the strip's last keyboard stop.
        let extras = try (1...9).map { try open("extra-\($0).txt", "extra\n", in: folder).1 }
        host.activate(plainTab)
        window.setContentSize(NSSize(width: 800, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        let list = surface.strip.openTabListButton
        check(surface.strip.showsOpenTabList, "fixture: eleven tabs overflow an 800-point strip")
        let crowded = surface.tabControls
        check(
            crowded.last === list && list.accessibilityLabel() == "Open tabs in this group",
            "the list of open tabs is the last keyboard stop of the tab area (DS-70): \(crowded.suffix(2).map { $0.accessibilityLabel() ?? "" })"
        )
        window.makeFirstResponder(crowded[crowded.count - 2])
        surface.keyDown(with: try key(48, "\t", in: window))
        check(
            window.firstResponder === list && current() == .tabs,
            "Tab from New Document reaches it, still in the tab area")
        surface.keyDown(with: try key(36, "\r", in: window))
        surface.keyDown(with: try key(123, left, in: window))
        let lastTitle = crowded.last {
            ($0.identifier?.rawValue ?? "").hasPrefix("tab.")
                && !($0.identifier?.rawValue ?? "").hasPrefix("tab.viewMode.")
        }
        check(
            window.firstResponder === lastTitle && host.model.activeTab?.id == plainID,
            "Return leaves the pull-down closed; Left Arrow from it moves to the last tab's title, selecting nothing")
        window.makeFirstResponder(list)
        surface.keyDown(with: try key(48, "\t", in: window))
        check(current() == .text, "Tab past it leaves the tab area")
        extras.forEach { ($0.document as? TextDocument)?.close() }
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        host.activate(plainTab)
        window.makeFirstResponder(plainTab.keyboardFocusView)

        // Two groups: the second group's areas follow the first group's.
        check(host.setEditorLayout(.twoColumns), "fixture: two editor groups")
        host.focusGroup(.first)
        window.contentView?.layoutSubtreeIfNeeded()
        let second = try requireValue(host.groupSurfaces[.second], "fixture: second group")
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(
            kinds() == [.tabs, .text, .status, .emptyGroup],
            "a group with no tabs is one area, after the first group's: \(kinds())")
        let twoGroups = snapshot()
        focus.move(1)
        focus.move(1)
        check(
            current() == .emptyGroup && (window.firstResponder as? NSButton)?.title == "New"
                && host.model.focusedGroup == .second && focus.lastAnnouncement == "Group 2, Right, empty.",
            "the empty group's New button takes the keyboard, the group is focused and named")
        check(snapshot() == twoGroups, "nothing else changed")
        second.keyDown(with: try key(53, "\u{1B}", in: window))
        check(
            keyboard(in: editor) && host.model.focusedGroup == .first,
            "Escape in a group with no tabs returns the keyboard to the text of the group that has some")
        host.moveTabs([notesID], target: notesID, to: .second)
        let moved = try requireValue(
            host.model.groups.first { $0.slot == .second }?.activeTab.flatMap { host.presentation(for: $0) },
            "fixture: notes.md in the second group")
        host.activate(plainTab)
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(plainTab.keyboardFocusView)
        check(
            kinds() == [.tabs, .text, .status, .tabs, .text, .status]
                && focus.areas().map(\.slot) == [
                    .first, .first, .first, .second, .second, .second
                ], "with tabs in both groups each group contributes its tabs, text and status row")
        let both = snapshot()
        focus.move(1)
        focus.move(1)
        check(
            keyboard(in: second.strip) && host.model.focusedGroup == .second
                && focus.lastAnnouncement == "Tabs in Group 2, Right.",
            "after the first group's status row comes the second group's tab strip, announced with its group")
        check(snapshot() == both, "each group's active tab, and the first group's selection and scroll, are unchanged")
        focus.move(1)
        check(
            keyboard(in: moved.activeEditor) && focus.lastAnnouncement == "Text of notes.md in Group 2, Right.",
            "then the second group's text")
        focus.move(1)
        focus.move(1)
        check(
            keyboard(in: surface.strip) && host.model.focusedGroup == .first && snapshot() == both,
            "and round to the first group again")
        focus.move(1)
        check(keyboard(in: editor), "fixture: the keyboard is back in the first group's text")
        host.moveTabs([try requireValue(moved.tabID, "fixture: moved tab")], target: moved.tabID!, to: .first)
        check(host.setEditorLayout(.single), "fixture: back to one group")
    }

    // MARK: Empty-group hint

    private static func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private static func privateRecentFiles(surface: EditorGroupSurface, folder: URL, other: URL) throws {
        let browser = WorkspaceBrowserController(
            storeURL: folder.appendingPathComponent("PrivateBrowser.json"), recordsSystemRecent: false)
        let previous = try requireValue(EditorServices.current, "133 isolated app services")
        let provider = EditorGroupSurface.recentFilesProvider, open = EditorGroupSurface.openRecentFile
        defer {
            EditorServices.current = previous
            EditorGroupSurface.recentFilesProvider = provider
            EditorGroupSurface.openRecentFile = open
            surface.refreshRecentFiles(force: true)
        }
        var services = previous
        services.workspaceBrowserProvider = { browser }
        EditorServices.current = services
        let project = folder.appendingPathComponent("Private", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try browser.store.addFolder(project)
        let root = try NavigationFavorite(at: project)
        let hidden = project.appendingPathComponent(other.lastPathComponent)
        try Data("private".utf8).write(to: hidden)
        let urls = [hidden, other]
        EditorGroupSurface.recentFilesProvider = { urls }
        var opened: [URL] = []
        EditorGroupSurface.openRecentFile = { opened.append($0) }
        let menu = NSMenu(title: "Open Recent")
        let delegate = RecentDocumentsMenu(recentFiles: { urls })
        delegate.menuNeedsUpdate(menu)
        surface.refreshRecentFiles(force: true)
        spinUntil("133 empty group sees both injected recent items") { surface.recentFiles == urls }
        let oldButton = try requireValue(surface.recentButtons.first, "133 previous empty-group button")
        let oldItem = try requireValue(menu.items.first, "133 previous Open Recent item")
        check(
            delegate.validateMenuItem(oldItem) && oldItem.toolTip == hidden.path && oldButton.toolTip == hidden.path,
            "133 both routes offer the original file before exclusion")
        // Queue a second existence check. The policy change must retire it before its reply reaches the main queue.
        surface.refreshRecentFiles(force: true)
        try browser.setPrivate(true, folder: root, expected: browser.store.state)
        check(
            surface.recentButtons.isEmpty && surface.recentFiles.isEmpty && oldItem.menu == nil,
            "133 policy change immediately retires cached suggestions")
        delegate.menuNeedsUpdate(menu)
        spinUntil("133 only the public recent remains") { surface.recentFiles == [other] }
        let button = try requireValue(surface.recentButtons.first, "133 public button")
        check(
            button.title == other.lastPathComponent && button.toolTip == other.path
                && menu.items.compactMap { $0.representedObject as? URL } == [other]
                && menu.items.first?.title == other.lastPathComponent && menu.items.last?.title == "Clear Menu"
                && menu.items.last?.action == nil && menu.items.last?.isEnabled == false,
            "133 hidden duplicate names do not leak into button labels, paths or Open Recent")
        let count = NSDocumentController.shared.documents.count
        delegate.open(oldItem)
        oldButton.performClick(nil)
        check(
            !delegate.validateMenuItem(oldItem) && NSDocumentController.shared.documents.count == count
                && opened.isEmpty,
            "133 retired actions cannot open a private file or a different file reusing its row")
        try browser.setPrivate(false, folder: root, expected: browser.store.state)
        delegate.menuNeedsUpdate(menu)
        spinUntil("133 lifting protection refreshes empty groups") { surface.recentFiles == urls }
        check(
            menu.items.compactMap { $0.representedObject as? URL } == urls && !delegate.validateMenuItem(oldItem),
            "133 removing protection restores current results without reviving an old action")
    }

    static func emptyGroupHint(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let window = try requireValue(host.window, "fixture: workspace window")
        let bar = try requireValue(NSApp.mainMenu, "fixture: menu bar")
        let folder = root.appendingPathComponent("hint")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let originalSize = window.contentView?.bounds.size ?? NSSize(width: 1080, height: 720)
        let provider = EditorGroupSurface.recentFilesProvider
        let documents = NSDocumentController.shared as? TextDocumentController
        let recorded = documents?.recordsRecentDocuments
        // The owned application must not add a fixture to any list of recent documents.
        documents?.recordsRecentDocuments = false
        window.setContentSize(NSSize(width: 1400, height: 700))
        defer {
            EditorGroupSurface.recentFilesProvider = provider
            if let recorded { documents?.recordsRecentDocuments = recorded }
            NSDocumentController.shared.documents.filter { $0.fileURL?.path.hasPrefix(folder.path) == true }
                .forEach { $0.close() }
            EditorSettingsApplication.applyShortcuts(app.settings.value, to: bar)
            _ = host.setEditorLayout(.single)
            window.setContentSize(originalSize)
        }
        // A separate empty workspace exercises the native key loop without closing the other
        // suites' documents or borrowing any recent files from the person using this Mac.
        let startHost = WorkspaceWindowController()
        let startWindow = try requireValue(startHost.window, "empty workspace window")
        let start = try requireValue(startHost.groupSurfaces[.first], "empty workspace editor group")
        startWindow.setContentSize(NSSize(width: 1080, height: 720))
        startWindow.contentView?.layoutSubtreeIfNeeded()
        start.refreshHint()
        start.layoutSubtreeIfNeeded()
        let page = try requireValue(start.emptyGroupArea, "single empty workspace start area")
        let title = try requireValue(
            descendants(page).first { $0.identifier?.rawValue == "groups.start.title" } as? NSTextField,
            "start title")
        let dropPrompt = try requireValue(
            descendants(page).first { $0.identifier?.rawValue == "groups.start.drop" } as? NSTextField,
            "Finder drop hint")
        let disclosure = try requireValue(
            descendants(page).first { $0.identifier?.rawValue == "groups.start.shortcuts" } as? NSButton,
            "shortcut disclosure")
        check(
            !title.isHidden && title.stringValue == "Open a document"
                && (title.font?.pointSize ?? 0) > (dropPrompt.font?.pointSize ?? 0)
                && dropPrompt.stringValue == "Drop files here to open them."
                && abs(page.frame.midX - start.content.bounds.midX) <= 1 && page.bounds.width < start.bounds.width / 2,
            "the large empty workspace centers a readable column with a heading and a Finder drop invitation")
        let icon = try requireValue(page.subviews.compactMap { $0 as? NSImageView }.first, "document symbol")
        let symbolCenter = icon.convert(NSPoint(x: icon.bounds.midX, y: icon.bounds.midY), to: page)
        check(
            icon.registeredDraggedTypes.isEmpty
                && page.hitTest(page.convert(symbolCenter, to: page.superview)) !== icon,
            "the decorative symbol leaves the center of the empty workspace available for Finder drops")
        check(!disclosure.isHidden && start.hintRows.allSatisfy(\.isHidden), "shortcut hints start collapsed")
        let primaryActions = try requireValue(
            descendants(page).compactMap { $0 as? NSStackView }.first,
            "New and Open action row")
        check(
            title.alignment == .center && dropPrompt.alignment == .center
                && abs(primaryActions.frame.midX - page.bounds.midX) <= 1
                && abs(disclosure.frame.midX - page.bounds.midX) <= 1
                && primaryActions.views.compactMap { ($0 as? NSButton)?.title } == ["New Document", "Open File…"]
                && primaryActions.views.compactMap { $0 as? NSButton }.allSatisfy { $0.controlSize == .large },
            "the visible start actions share the window centerline with the invitation")
        let firstControl = try requireValue(start.emptyGroupFocusView, "first empty workspace control")
        check(startWindow.makeFirstResponder(firstControl), "New takes the keyboard in a fresh empty workspace")
        for _ in 0..<2 { start.keyDown(with: try key(48, "\t", in: startWindow)) }
        check(startWindow.firstResponder === disclosure, "Tab moves through New and Open to Keyboard shortcuts")
        start.keyDown(with: try key(36, "\r", in: startWindow))
        check(start.hintRows.allSatisfy { !$0.isHidden }, "Return reveals all four live shortcuts")
        start.keyDown(with: try key(49, " ", in: startWindow))
        check(
            start.hintRows.allSatisfy(\.isHidden) && startWindow.firstResponder === disclosure,
            "Space collapses the hints and keeps keyboard focus on the disclosure")

        let (_, keptTab) = try open("kept.txt", "kept\n", in: folder)
        host.activate(keptTab)
        check(host.setEditorLayout(.twoColumns), "fixture: two editor groups, the second with no tabs")
        window.contentView?.layoutSubtreeIfNeeded()
        let surface = try requireValue(host.groupSurfaces[.second], "fixture: second group")
        let area = try requireValue(surface.emptyGroupArea, "the group with no tabs shows its placeholder")
        func inside(_ view: NSView) -> Bool {
            !view.isHiddenOrHasHiddenAncestor
                && area.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.convert(view.bounds, to: area))
        }
        func shownRows() -> [String] { surface.hintRows.filter(inside).map(\.stringValue) }
        func buttons() -> [NSButton] { EditorGroupSurface.controls(in: area).compactMap { $0 as? NSButton } }

        // New and Open stay; the four commands are named with the keys the menu has now.
        check(
            buttons().prefix(2).map(\.title) == ["New", "Open…"]
                && buttons().prefix(2).map { $0.accessibilityLabel() ?? "" } == [
                    "New document in this group", "Open a document in this group"
                ],
            "the empty group keeps its New and Open buttons, named for what they do (DS-70)")
        let commands: [(Selector, String)] = [
            (#selector(AppDelegate.newDocument(_:)), "Press %@ for a new document."),
            (#selector(NSDocumentController.openDocument(_:)), "Press %@ to open a document."),
            (#selector(WorkspaceBrowserController.quickOpen(_:)), "Press %@ for Quick Open, to find a file by name."),
            (NSSelectorFromString("paletteAction"), "Press %@ for the Command Palette.")
        ]
        func menuItem(_ action: Selector, in menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if item.action == action, !item.isHidden { return item }
                if let found = item.submenu.flatMap({ menuItem(action, in: $0) }) { return found }
            }
            return nil
        }
        let items = try commands.map { try requireValue(menuItem($0.0, in: bar), "fixture: menu item for \($0.0)") }
        let live = zip(commands, items).map { String(format: $0.0.1, ControlPresentation.shortcut(of: $0.1) ?? "?") }
        check(
            live == [
                "Press ⌘N for a new document.", "Press ⌘O to open a document.",
                "Press ⇧⌘O for Quick Open, to find a file by name.",
                "Press ⇧⌘P for the Command Palette."
            ], "fixture: the four commands have their default keys in the menu bar: \(live)")
        check(
            shownRows() == live,
            "the empty group names New, Open, Quick Open and the Command Palette with their keys: \(shownRows())")
        check(
            surface.hintRows.allSatisfy {
                $0.textColor == .secondaryLabelColor && !$0.isEditable && !$0.isSelectable
                    && $0.font?.pointSize == NSFont.smallSystemFontSize
            }, "the rows are labels in secondary label style")
        check(
            surface.hintRows.map { $0.accessibilityLabel() ?? "" } == [
                "Press Command-N for a new document.", "Press Command-O to open a document.",
                "Press Shift-Command-O for Quick Open, to find a file by name.",
                "Press Shift-Command-P for the Command Palette."
            ], "DS-70 VoiceOver reads each row with its key in words")

        // Live keys: a default that gave way to an assigned shortcut, and a key changed in the menu.
        var custom = app.settings.value
        custom.shortcuts[EditorCommand.upper.rawValue] = "O"
        EditorSettingsApplication.applyShortcuts(custom, to: bar)
        surface.refresh()
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            items[2].keyEquivalent.isEmpty && shownRows()[2] == "Choose File > Quick Open… to find a file by name.",
            "when an assigned shortcut takes Quick Open's default key, the row names its menu instead: \(shownRows())")
        EditorSettingsApplication.applyShortcuts(app.settings.value, to: bar)
        let paletteKey = (items[3].keyEquivalent, items[3].keyEquivalentModifierMask)
        items[3].keyEquivalent = "k"
        items[3].keyEquivalentModifierMask = [.command, .control]
        surface.refresh()
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            shownRows() == Array(live.prefix(3)) + ["Press ⌃⌘K for the Command Palette."]
                && surface.hintRows[3].accessibilityLabel()
                    == "Press Control-Command-K for the Command Palette.",
            "a key changed in the menu is the key the row shows next: \(shownRows())")
        (items[3].keyEquivalent, items[3].keyEquivalentModifierMask) = paletteKey
        surface.refresh()
        window.contentView?.layoutSubtreeIfNeeded()
        check(shownRows() == live, "fixture: the default keys are back")
        // A shortcut recorded in Settings > Shortcuts for Quick Open is the key its row shows.
        let context = ShortcutCatalog.catalog(in: bar).context
        let quickOpenID = try requireValue(ShortcutCatalog.identifier(for: items[2]), "fixture: Quick Open identifier")
        var withKey = app.settings.value
        let eighth = MenuShortcut(String(UnicodeScalar(UInt32(NSF8FunctionKey))!), [.shift])
        withKey.assignShortcut(eighth, to: quickOpenID, in: context)
        ShortcutCatalog.apply(withKey, to: bar)
        surface.refresh()
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            eighth.displayText.hasPrefix("⇧") && eighth.spokenText.hasPrefix("Shift-")
                && eighth.displayText.hasSuffix("8")
                && shownRows()[2] == "Press \(eighth.displayText) for Quick Open, to find a file by name."
                && surface.hintRows[2].accessibilityLabel()
                    == "Press \(eighth.spokenText) for Quick Open, to find a file by name.",
            "a function key assigned to Quick Open in the shortcut model is what its row shows: \(shownRows())")
        ShortcutCatalog.apply(app.settings.value, to: bar)
        surface.refresh()
        window.contentView?.layoutSubtreeIfNeeded()
        check(shownRows() == live, "fixture: the default keys are back again")

        // Recent files: none in an isolated host unless the check supplies them.
        check(
            !AppStorage.permitsLegacyDefaults && surface.recentButtons.isEmpty && surface.recentFiles.isEmpty
                && provider().isEmpty,
            "with the support directory isolated, no recent file of the person's is read or listed")
        var names = ["one.txt", "two.md", "three.txt", "four.txt", "five.txt", "six.txt"]
        let existing = try names.map { name -> URL in
            let url = folder.appendingPathComponent(name)
            try Data("\(name)\n".utf8).write(to: url)
            return url
        }
        let gone = folder.appendingPathComponent("gone.txt"), directory = folder.appendingPathComponent("a-folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try privateRecentFiles(surface: surface, folder: folder, other: existing[0])
        // More candidates than are ever checked: the files that exist are all past the limit.
        let unchecked = (0..<EditorGroupSurface.recentCandidateLimit).map {
            folder.appendingPathComponent("missing-\($0).txt")
        }
        EditorGroupSurface.recentFilesProvider = { unchecked + existing }
        surface.refreshRecentFiles(force: true)
        settle(0.4)
        check(
            surface.recentButtons.isEmpty,
            "only the first \(EditorGroupSurface.recentCandidateLimit) recent files are checked for existence")
        EditorGroupSurface.recentFilesProvider = { [existing[0], gone, existing[1], directory] + existing[2...] }
        surface.refreshRecentFiles(force: true)
        check(
            surface.recentButtons.isEmpty,
            "the existence check does not run on the main thread: nothing is listed until it answers")
        spinUntil("the recent files are listed") { surface.recentButtons.count == EditorGroupSurface.recentLimit }
        window.contentView?.layoutSubtreeIfNeeded()
        names.removeLast()
        check(
            surface.recentButtons.map(\.title) == names && surface.recentFiles == Array(existing.prefix(5)),
            "up to five recent files are listed, newest first; a file that no longer exists and a folder are left out: \(surface.recentButtons.map(\.title))"
        )
        check(
            surface.recentButtons.allSatisfy(inside)
                && surface.recentButtons.map { $0.accessibilityLabel() ?? "" } == names.map { "Open recent file " + $0 }
                && surface.recentButtons.map { $0.toolTip ?? "" } == existing.prefix(5).map(\.path),
            "each is a button named for the file it opens, with the path as its tooltip (DS-70)")
        let all = buttons()
        check(
            all.count == 7 && Array(all.suffix(5)) == surface.recentButtons
                && !all.indices.contains { a in
                    all.indices.contains { b in
                        a < b
                            && all[a].convert(all[a].bounds, to: area).intersects(
                                all[b].convert(all[b].bounds, to: area))
                    }
                },
            "New, Open and the five files are the placeholder's keyboard stops, in reading order, none overlapping")

        // Keyboard: the area command reaches the placeholder; arrows and Tab move; Return opens.
        window.makeFirstResponder(keptTab.keyboardFocusView)
        let focus = host.areaFocus
        focus.move(1)
        focus.move(1)
        check(window.firstResponder === all[0], "fixture: the keyboard is on New in the empty group")
        surface.keyDown(with: try key(125, String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), in: window))
        surface.keyDown(with: try key(125, String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), in: window))
        check(
            window.firstResponder === surface.recentButtons[0], "Down Arrow moves through Open to the first recent file"
        )
        surface.keyDown(with: try key(48, "\t", in: window))
        check(
            window.firstResponder === surface.recentButtons[1] && surface.recentButtons[1].focusRingType != .none,
            "Tab moves on, and the button with the keyboard draws the standard focus ring")
        let before = NSDocumentController.shared.documents.count
        surface.recentButtons[1].keyDown(with: try key(36, "\r", in: window))
        spinUntil("the recent file opens") {
            NSDocumentController.shared.documents.contains { $0.fileURL?.lastPathComponent == "two.md" }
        }
        let opened = try requireValue(
            NSDocumentController.shared.documents.first { $0.fileURL?.lastPathComponent == "two.md" } as? TextDocument,
            "activating a recent file's row opens that file")
        spinUntil("the opened file is the active tab") { (host.active?.document as? TextDocument) === opened }
        check(
            NSDocumentController.shared.documents.count == before + 1
                && host.model.groups.first { $0.slot == .second }?.tabs.count == 1
                && (host.active?.document as? TextDocument) === opened && opened.editor.text == "two.md\n"
                && surface.emptyGroupArea == nil,
            "it opens once, in the group whose row was activated, and that group is no longer empty")
        opened.close()
        window.contentView?.layoutSubtreeIfNeeded()
        check(surface.emptyGroupArea != nil, "fixture: the second group is empty again")

        // Finder supplies file URLs. A named private pasteboard and a drag object with its
        // location over the empty group exercise the real root destination and document opener.
        final class FileDrag: NSObject {
            @objc let draggingPasteboard = NSPasteboard.withUniqueName()
            @objc var draggingLocation = NSPoint.zero
            @objc var draggingSourceOperationMask = NSDragOperation.copy
        }
        let destination = try requireValue(window.contentView as? WorkspaceFileDropView, "workspace drop root")
        check(destination.registeredDraggedTypes.contains(.fileURL), "workspace registers for Finder files")
        let drag = FileDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        let dragInfo = unsafeBitCast(drag, to: NSDraggingInfo.self)
        drag.draggingLocation = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: nil)
        drag.draggingPasteboard.setString("/a/path/as/plain-text", forType: .string)
        let textOperation = destination.draggingEntered(dragInfo)
        let acceptedText = destination.performDragOperation(dragInfo)
        check(
            textOperation.isEmpty && !acceptedText,
            "workspace leaves plain text to its normal drag destination")
        drag.draggingPasteboard.clearContents()
        _ = drag.draggingPasteboard.writeObjects([existing[0] as NSURL, existing[2] as NSURL])
        drag.draggingSourceOperationMask = .move
        let moveOperation = destination.draggingUpdated(dragInfo)
        check(moveOperation.isEmpty, "opening files never promises a Finder move")
        drag.draggingSourceOperationMask = .copy
        host.activate(keptTab)
        let fileOperation = destination.draggingEntered(dragInfo)
        let acceptedFiles = destination.performDragOperation(dragInfo)
        check(
            NSDocumentController.shared.document(for: existing[0]) == nil,
            "the target stays in place until the drag concludes")
        destination.concludeDragOperation(dragInfo)
        destination.draggingEnded(dragInfo)
        check(
            fileOperation == .copy && acceptedFiles,
            "dropping two file URLs into an inactive empty group is accepted")
        spinUntil("both dropped files opened through the document controller") {
            host.model.groups.first { $0.slot == .second }?.tabs.count == 2
        }
        for index in [0, 2] {
            let doc = try requireValue(
                NSDocumentController.shared.document(for: existing[index]) as? TextDocument, "dropped file opened")
            check(doc.editor.text == names[index] + "\n", "native file open preserved its text")
            doc.close()
        }

        // Resolve the destination from the window's actual view tree at the drag location,
        // including nested WebKit and Scintilla views, before invoking its AppKit drag callbacks.
        func drop(_ url: URL, onto view: NSView, fileReceiver: NSView? = nil) throws {
            window.contentView?.layoutSubtreeIfNeeded()
            let point = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
            drag.draggingLocation = view.convert(point, to: nil)
            drag.draggingPasteboard.clearContents()
            _ = drag.draggingPasteboard.writeObjects([url as NSURL])
            let hit = try requireValue(
                destination.hitTest(view.convert(point, to: destination.superview)),
                "drop point hits the window content")
            check(hit.isDescendant(of: view), "drop point hits the intended view or its native child")
            // The named test pasteboard is intentionally separate from the global Finder drag
            // board. An ordinary hit must reach WebKit; AppKit file callbacks go to its sibling.
            var receiver: NSView? = fileReceiver ?? hit
            while let candidate = receiver,
                drag.draggingPasteboard.availableType(from: candidate.registeredDraggedTypes) == nil
            {
                receiver = candidate.superview
            }
            let target = try requireValue(receiver, "hit-tested drop target has a registered file type")
            let operation = target.draggingEntered(dragInfo)
            let prepared = target.prepareForDragOperation(dragInfo)
            let accepted = target.performDragOperation(dragInfo)
            target.concludeDragOperation(dragInfo)
            if target.responds(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
                target.draggingEnded(dragInfo)
            }
            check(
                operation == .copy && prepared && accepted,
                "the native drop destination opens a file from " + NSStringFromClass(type(of: hit)))
            spinUntil("hit-tested target opens the dropped document") {
                NSDocumentController.shared.document(for: url) != nil
            }
            let opened = try requireValue(
                NSDocumentController.shared.document(for: url) as? TextDocument,
                "opened dropped document")
            check(
                opened.editor.checkedUTF8Data == (try Data(contentsOf: url)),
                "the drop opens a separate document with the original file bytes")
            opened.close()
        }
        let (sourceDoc, sourceTab) = try open("drop-source.md", "# Source\n", in: folder)
        host.activate(sourceTab)
        _ = sourceTab.setViewMode(.source)
        try drop(existing[3], onto: sourceTab.activeEditor)
        host.activate(sourceTab)
        check(sourceTab.setViewMode(.preview), "fixture: Markdown is in Preview")
        spinUntil("the read-only web page rendered") {
            sourceTab.previewCoordinator?.pane.webPresenter?.isSettled == true
        }
        let previewView = try requireValue(
            sourceTab.previewCoordinator?.pane.webPresenter?.webView,
            "rendered preview underneath drop point")
        let dropSibling = try requireValue(
            previewView.superview?.subviews.last as? PreviewFileDropView,
            "a separate native file destination is above the rendered content")
        check(
            Set(dropSibling.registeredDraggedTypes) == Set(PromisedFiles.types + [.fileURL])
                && dropSibling.frame == previewView.frame,
            "the file-only destination covers the preview without changing its content")
        try drop(existing[4], onto: previewView, fileReceiver: dropSibling)
        check(
            sourceDoc.editor.text == "# Source\n" && !sourceDoc.isDocumentEdited,
            "drops on the source and preview leave the original document intact")
        sourceDoc.close()

        // A grid set up in a wide window and then shrunk keeps its columns in line and no group
        // below its minimum (the two rows used to be left at different divider positions).
        window.setContentSize(NSSize(width: 1400, height: 700))
        check(host.setEditorLayout(.grid2x2), "fixture: four groups in a wide window")
        window.contentView?.layoutSubtreeIfNeeded()
        func groupFrames() -> [NSRect] {
            GroupSlot.allCases.compactMap { host.groupSurfaces[$0] }.map { $0.convert($0.bounds, to: nil) }
        }
        func aligned(_ frames: [NSRect]) -> Bool {
            frames.count == 4 && abs(frames[0].width - frames[2].width) < 0.5
                && abs(frames[1].minX - frames[3].minX) < 0.5
                && frames.allSatisfy {
                    $0.width >= CGFloat(TabGroupGeometry.minimumPane.width) - 0.5
                        && $0.height >= CGFloat(TabGroupGeometry.minimumPane.height) - 0.5
                }
        }
        window.setContentSize(NSSize(width: 800, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()) && abs(groupFrames()[0].width - 400) < 1.5,
            "a grid shrunk from 1400 to 800 points keeps both rows' columns in line, at equal shares, none under 320: \(groupFrames().map { NSStringFromRect($0) })"
        )
        // A divider the person moved keeps its share of the width when the window is resized.
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        let columns = host.groupContainer.dividers.filter(\.isVertical)
        columns[0].setPosition(1000, ofDividerAt: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()) && abs(groupFrames()[0].width - 1000) < 1,
            "moving one row's column divider moves the other row's with it: \(groupFrames().map { NSStringFromRect($0) })"
        )
        window.setContentSize(NSSize(width: 800, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()) && abs(groupFrames()[1].width - 320) < 1.5,
            "shrunk again, the wide column keeps as much of its share as the other's 320-point minimum allows: \(groupFrames().map { NSStringFromRect($0) })"
        )
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()),
            "and wide again the rows are still in line: \(groupFrames().map { NSStringFromRect($0) })")
        // The window's frame changed in steps, as a drag of its edge does, each step laid out
        // and drawn: the rows are in line after every one, down to the minimum and back.
        var misaligned: [String] = []
        let origin = window.frame.origin
        for width in Array(stride(from: 1400, through: 800, by: -37)) + Array(stride(from: 800, through: 1400, by: 53))
        {
            window.setFrame(
                NSRect(
                    origin: origin,
                    size: window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: 520)).size),
                display: true)
            window.contentView?.layoutSubtreeIfNeeded()
            if !aligned(groupFrames()) { misaligned.append("\(width): \(groupFrames().map { NSStringFromRect($0) })") }
        }
        check(
            misaligned.isEmpty, "resized in steps, the grid's rows stay in line at every width: \(misaligned.prefix(3))"
        )
        // The rule for a share given up to the minimum: it is not taken back on widening.
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        columns[1].setPosition(1000, ofDividerAt: 0)
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()) && abs(groupFrames()[2].width - 1000) < 1,
            "the second row's divider leads the first when it is the one moved: \(groupFrames().map { NSStringFromRect($0) })"
        )
        window.setContentSize(NSSize(width: 800, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        let clamped = groupFrames()[0].width / 800
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.contentView?.layoutSubtreeIfNeeded()
        check(
            aligned(groupFrames()) && abs(groupFrames()[0].width / 1400 - clamped) < 0.01
                && groupFrames()[0].width < 900,
            "a divider held at the other column's minimum keeps the share it then had when the window widens: \(groupFrames()[0].width) of 1400"
        )

        // The minimum group size: rows that do not fit are hidden, never clipped (DS-67).
        check(host.setEditorLayout(.single), "fixture: one group before the window shrinks")
        window.setContentSize(NSSize(width: 800, height: 500))
        check(host.setEditorLayout(.grid2x2), "fixture: four groups in a window at its minimum size")
        window.contentView?.layoutSubtreeIfNeeded()
        // The dividers as far as they go: the fourth group is 320 by 200 points, the least a group can be.
        for divider in host.groupContainer.dividers {
            let extent = divider.isVertical ? divider.bounds.width : divider.bounds.height
            let least = CGFloat(
                divider.isVertical ? TabGroupGeometry.minimumPane.width : TabGroupGeometry.minimumPane.height)
            divider.setPosition(extent - divider.dividerThickness - least, ofDividerAt: 0)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let small = try requireValue(host.groupSurfaces[.fourth], "fixture: fourth group")
        small.refreshRecentFiles(force: true)
        spinUntil("the small group has its recent files") { small.recentFiles.count == EditorGroupSurface.recentLimit }
        window.contentView?.layoutSubtreeIfNeeded()
        let smallArea = try requireValue(small.emptyGroupArea, "fixture: the fourth group's placeholder")
        let everything =
            EditorGroupSurface.controls(in: smallArea) as [NSView] + small.hintRows.filter { !$0.isHidden }
        check(
            abs(small.bounds.width - 320) < 1 && abs(small.bounds.height - 200) < 1,
            "fixture: the group is at its minimum size, 320 by 200: \(NSStringFromSize(small.bounds.size))")
        let frames = everything.map { $0.convert($0.bounds, to: smallArea) }
        check(
            frames.allSatisfy { smallArea.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0) }
                && !frames.indices.contains { a in
                    frames.indices.contains { b in a < b && frames[a].intersects(frames[b]) }
                },
            "at that size everything shown is whole and nothing overlaps: "
                + frames.map { NSStringFromRect($0) }.joined(separator: "; "))
        let shownSmall = small.hintRows.filter { !$0.isHidden }
        check(
            EditorGroupSurface.controls(in: smallArea).prefix(2).map { ($0 as? NSButton)?.title ?? "" } == [
                "New", "Open…"
            ]
                && shownSmall.allSatisfy { $0.frame.width >= ceil($0.intrinsicContentSize.width) - 0.5 }
                && shownSmall.map(\.stringValue) == Array(live.prefix(shownSmall.count)),
            "New and Open stay, and the rows that are shown are the first ones, each with its whole sentence: \(shownSmall.map(\.stringValue))"
        )
        check(
            shownSmall.count == 4,
            "the smallest group still names all four commands: \(shownSmall.count) rows of widths \(small.hintRows.map { ceil($0.intrinsicContentSize.width) }) in \(smallArea.bounds.width) points"
        )
        check(
            small.recentButtons.filter { !$0.isHidden }.count < EditorGroupSurface.recentLimit
                && small.recentButtons.filter { $0.isHidden }.allSatisfy { button in
                    !EditorGroupSurface.controls(in: smallArea).contains { $0 === button }
                },
            "recent files that do not fit are hidden and take no keyboard stop: \(small.recentButtons.filter { !$0.isHidden }.count) shown"
        )
    }

    static func nativeAttribute(_ element: Any, _ name: String) -> String {
        guard let object = element as? NSObject, object.responds(to: NSSelectorFromString(name)) else { return "" }
        return object.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? String ?? ""
    }
    static func nativeTree(_ root: Any, depth: Int = 0) -> [Any] {
        guard depth < 12, let object = root as? NSObject else { return [] }
        let selector = NSSelectorFromString("accessibilityChildren")
        let children =
            object.responds(to: selector)
            ? (object.perform(selector)?.takeUnretainedValue() as? [Any] ?? []) : []
        return [root] + children.flatMap { nativeTree($0, depth: depth + 1) }
    }
}
