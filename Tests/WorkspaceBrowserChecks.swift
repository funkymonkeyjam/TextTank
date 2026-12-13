@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch
import Darwin
import os
@MainActor private final class SessionCancelState { var pressed = false, timedOut = false }

@main struct WorkspaceBrowserChecks {
    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    @MainActor private static func privateFolderChecks(_ root: URL) throws {
        let fm = FileManager.default
        func directory(_ name: String) throws -> URL {
            let result = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: result, withIntermediateDirectories: true)
            return result
        }
        let folder = try directory("Café"), nested = try directory("Café/Nested")
        let sibling = try directory("Café-other")
        let secret = nested.appendingPathComponent("Plans.txt"),
            publicFile = sibling.appendingPathComponent("Plans.txt")
        let missing = sibling.appendingPathComponent("offline.txt")
        let ambiguous = root.appendingPathComponent("CAFÉ/unavailable.txt")
        let bytes = Data("One\r\n二 🪐\n".utf8)
        try bytes.write(to: secret)
        try bytes.write(to: publicFile)
        let configuration = root.appendingPathComponent("state.json")
        let legacy = WorkspaceBrowserState(folders: [folder], recent: [secret, publicFile, missing, ambiguous])
        try JSONEncoder().encode(legacy).write(to: configuration)
        let browser = WorkspaceBrowserController(storeURL: configuration, recordsSystemRecent: false)
        let store = browser.store
        let previous = EditorServices.current
        var services = previous ?? EditorServices()
        services.workspaceBrowserProvider = { browser }
        EditorServices.current = services
        defer { EditorServices.current = previous }
        let publicList = try (0..<100).map { number in
            let url = sibling.appendingPathComponent("Example-\(number).txt")
            try bytes.write(to: url)
            return url
        }
        let baseline = ProcessInfo.processInfo.systemUptime
        let all = store.visibleRecents(publicList)
        let before = ProcessInfo.processInfo.systemUptime - baseline
        check(
            store.state == legacy && store.state.privateFolders == nil && store.allowsRecent(missing)
                && all == publicList,
            "133 legacy workspace records have no exclusions or extra file checks")
        let menu = try requireValue(browser.recentFilesMenuItem().submenu, "133 workspace recent menu")
        browser.menuNeedsUpdate(menu)
        let old = try requireValue(menu.items.first { $0.representedObject as? URL == secret }, "133 prior local item")
        let provider = RecentDocumentsMenu(recentFiles: { [secret, publicFile] })
        let system = NSMenu()
        provider.menuNeedsUpdate(system)
        let oldSystem = try requireValue(
            system.items.first { $0.representedObject as? URL == secret }, "133 prior system item")
        let record = try NavigationFavorite(at: folder)
        let other = try NavigationFavorite(at: sibling)
        rejects("133 cannot protect an unrelated folder") {
            try store.setPrivate(true, folder: other, expected: store.state)
        }
        let gate = DispatchSemaphore(value: 0), started = OSAllocatedUnfairLock(initialState: false)
        let chooser = browser.fileChooser
        chooser.pool = FileProbePool(width: 2, ceiling: 4)
        chooser.probe = { url in
            if url == publicFile {
                started.withLock { $0 = true }
                _ = gate.wait(timeout: .now() + 5)
            }
            return QuickOpenList.inspect(url)
        }
        defer {
            gate.signal()
            chooser.panel?.form.close()
        }
        browser.quickOpen(nil)
        let pending = try requireValue(chooser.panel, "133 pending Quick Open")
        spinUntil("133 outstanding recent probe") { started.withLock { $0 } }
        let stale = WorkspaceBrowserStore(url: configuration)
        try browser.setPrivate(true, folder: record, expected: legacy)
        gate.signal()
        spinUntil("133 closed pending chooser") { chooser.pool.busy == 0 && chooser.panel == nil }
        check(
            !pending.form.window.isVisible && menu.items.isEmpty && system.items.isEmpty
                && !provider.validateMenuItem(oldSystem),
            "133 changed policy retires Quick Open and previously displayed local and system records")
        browser.openRecent(old)
        provider.open(oldSystem)
        check(
            NSDocumentController.shared.document(for: secret) == nil,
            "133 stale menu choices cannot open a private file")
        browser.menuNeedsUpdate(menu)
        provider.menuNeedsUpdate(system)
        check(
            menu.items.compactMap { $0.representedObject as? URL } == [publicFile]
                && system.items.compactMap { $0.representedObject as? URL } == [publicFile]
                && system.items.first?.title == "Plans.txt" && system.items.last?.action == nil,
            "133 both menus filter before showing titles or paths and isolate system Clear Menu")
        check(
            store.state.recent == [publicFile, missing, ambiguous] && store.state.privateFolders == [record]
                && !store.allowsRecent(secret) && store.allowsRecent(publicFile) && !store.allowsRecent(missing)
                && WorkspaceBrowserStore(url: configuration).state == store.state,
            "133 publish prunes private records and retains an unavailable sibling without displaying it")
        check(
            store.state.recent.contains(ambiguous) && !store.allowsRecent(ambiguous),
            "133 a folded-only overlap withheld from view does not erase an uncertain prior path")
        try browser.setPrivate(false, folder: record, expected: store.state)
        browser.openRecent(old)
        provider.open(oldSystem)
        check(
            old.menu == nil && browser.allowsRecent(secret) && NSDocumentController.shared.document(for: secret) == nil,
            "133 detached items stay inactive even after removing protection")
        try browser.setPrivate(true, folder: record, expected: store.state)
        check(stale.recentPolicyUnavailable && !stale.allowsRecent(secret), "133 older writers fail closed")
        rejects("133 stale reader cannot overwrite private settings") { try stale.noteRecent(publicFile) }
        rejects("133 stale choice refused") { try browser.setPrivate(false, folder: record, expected: legacy) }
        var reset = store.state
        reset.privateFolders = nil
        rejects("133 ordinary saves cannot remove protection") { try store.save(reset) }
        let explicit = try browser.open(secret)
        check(
            explicit.editor.checkedUTF8Data == bytes && !explicit.isDocumentEdited
                && !store.state.recent.contains(secret),
            "133 deliberate private open preserves exact text without adding a recent file")
        explicit.close()
        chooser.probe = QuickOpenList.inspect
        browser.quickOpen(nil)
        let refreshed = try requireValue(chooser.panel, "133 refreshed chooser")
        spinUntil("133 refreshed inventory") { chooser.isComplete }
        check(
            refreshed.displayedRows.filter { $0.accessory == "Recent" }.count == 1
                && refreshed.displayedRows.contains { $0.accessory == "Workspace" && $0.title == "Plans.txt" },
            "133 deliberate workspace search still lists a protected file separately from public recents")
        refreshed.form.close()
        let alias = root.appendingPathComponent("alias.txt"), hardLink = root.appendingPathComponent("hard.txt")
        let finderAlias = root.appendingPathComponent("Plans alias")
        try URL.writeBookmarkData(secret.bookmarkData(options: .suitableForBookmarkFile), to: finderAlias)
        check(
            try finderAlias.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true
                && !store.allowsRecent(finderAlias),
            "133 Finder alias files outside the folder cannot become suggestions")
        check(
            FileResidency.onLocalMount(root.path) && !FileResidency.onLocalMount("relative/path")
                && !FileResidency.onLocalMount(root.path + "/../unverified"),
            "133 mount preflight accepts local absolute paths and rejects traversal")
        try fm.createSymbolicLink(at: alias, withDestinationURL: secret)
        try fm.linkItem(at: secret, to: hardLink)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        check(
            !store.allowsRecent(alias) && !store.allowsRecent(hardLink)
                && !store.allowsRecent(link.appendingPathComponent("Nested/Plans.txt"))
                && !store.allowsRecent(root.appendingPathComponent("CAFE\u{301}/Nested/Plans.txt")),
            "133 links, alternate case and composed paths cannot bypass a private folder")
        try fm.removeItem(at: hardLink)
        try store.addFolder(nested)
        let child = try NavigationFavorite(at: nested)
        try store.setPrivate(true, folder: child, expected: store.state)
        try store.setPrivate(false, folder: record, expected: store.state)
        check(!store.allowsRecent(secret), "133 removing an outer rule preserves nested exclusions")
        try store.setPrivate(true, folder: record, expected: store.state)
        try store.setPrivate(false, folder: child, expected: store.state)
        try store.removeFolder(folder)
        let renamed = root.appendingPathComponent("Moved", isDirectory: true)
        try fm.moveItem(at: folder, to: renamed)
        let movedFile = renamed.appendingPathComponent("Nested/Plans.txt")
        _ = try directory("Café/Nested")
        try bytes.write(to: secret)
        let reloaded = WorkspaceBrowserStore(url: configuration)
        check(
            !reloaded.allowsRecent(movedFile) && !reloaded.allowsRecent(secret) && reloaded.allowsRecent(publicFile),
            "133 folder removal, relocation and restart protect the original identity and replacement path")
        let start = ProcessInfo.processInfo.systemUptime
        let filtered = reloaded.visibleRecents(publicList)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(
            "133 recent filter 100 candidates, seconds without protection \(before), with protection \(elapsed), public results \(filtered.count)"
        )
        check(
            !filtered.isEmpty && filtered.elementsEqual(publicList.prefix(filtered.count)) && elapsed < 0.1,
            "133 aggregate recent file checks bound metadata work and keep public rows")
        let cycleStart = ProcessInfo.processInfo.systemUptime
        var candidates = 0, results = 0
        for group in 0..<4 {
            let paths = Array(publicList[(group * 20)..<(group * 20 + 20)])
            candidates += reloaded.visibleRecents(paths).count
        }
        let cycleMiddle = ProcessInfo.processInfo.systemUptime
        for group in 0..<4 {
            let paths = Array(publicList[(80 + group * 5)..<(85 + group * 5)])
            results += reloaded.visibleRecents(paths).count
        }
        let cycleEnd = ProcessInfo.processInfo.systemUptime
        print(
            "133 four empty groups, 4x20 in \(cycleMiddle - cycleStart) s, 4x5 in \(cycleEnd - cycleMiddle) s, rows \(candidates) + \(results)"
        )
        check(candidates == 80 && results == 20, "133 four empty groups filter distinct local candidates and results")
        try reloaded.setPrivate(false, folder: record, expected: reloaded.state)
        check(
            reloaded.allowsRecent(movedFile) && reloaded.allowsRecent(secret)
                && !reloaded.state.recent.contains(secret),
            "133 explicit removal accepts a stale reference and does not invent prior local records")
        try reloaded.addFolder(folder)
        rejects("133 old folder choice cannot protect its replacement") {
            try reloaded.setPrivate(true, folder: record, expected: reloaded.state)
        }
        let newFolder = try NavigationFavorite(at: folder)
        let linkFile = try NavigationFavorite(at: publicFile)
        // A separate writer does not post the browser's in-process change notification.
        // Hold the first reader's recent probe until the policy on disk has changed.
        let concurrent = root.appendingPathComponent("writer.json")
        let reader = WorkspaceBrowserController(storeURL: concurrent, recordsSystemRecent: false)
        try reader.store.noteRecent(secret)
        let expectedProbe = try requireValue(reader.store.state.recent.first, "133 saved recent probe target")
        check(reader.store.state.recent == [secret.standardizedFileURL], "133 reader probes the exact saved URL")
        let writer = WorkspaceBrowserStore(url: concurrent)
        let delayed = reader.fileChooser
        let active = OSAllocatedUnfairLock(initialState: false)
        let resume = DispatchSemaphore(value: 0)
        defer {
            resume.signal()
            delayed.panel?.form.close()
        }
        delayed.pool = FileProbePool(width: 2, ceiling: 4)
        delayed.probe = { url in
            if url == expectedProbe {
                active.withLock { $0 = true }
                _ = resume.wait(timeout: .now() + 5)
            }
            return QuickOpenList.inspect(url)
        }
        reader.quickOpen(nil)
        let waiting = try requireValue(delayed.panel, "133 other writer pending chooser")
        spinUntil("133 second writer recent probe is waiting") { active.withLock { $0 } }
        try writer.addFolder(folder)
        try writer.setPrivate(true, folder: newFolder, expected: writer.state)
        resume.signal()
        spinUntil("133 pending reply after external change") {
            delayed.pool.busy == 0 && (delayed.panel == nil || delayed.isComplete)
        }
        check(
            reader.store.recentPolicyUnavailable && !reader.allowsRecent(secret)
                && (!waiting.form.window.isVisible || !waiting.displayedRows.contains { $0.accessory == "Recent" }),
            "133 a second writer's new privacy setting prevents a delayed recent row from reappearing")
        delayed.panel?.form.close()
        let populated = root.appendingPathComponent("populated.json")
        let existing = WorkspaceBrowserController(storeURL: populated, recordsSystemRecent: false)
        try existing.store.noteRecent(secret)
        existing.quickOpen(nil)
        let shown = try requireValue(existing.fileChooser.panel, "133 populated chooser")
        spinUntil("133 recent row before a second publication") {
            existing.fileChooser.isComplete && shown.displayedRows.contains { $0.accessory == "Recent" }
        }
        let later = WorkspaceBrowserStore(url: populated)
        try later.addFolder(folder)
        try later.setPrivate(true, folder: newFolder, expected: later.state)
        shown.filter.stringValue = "Plans"
        shown.refresh()
        check(
            existing.fileChooser.isComplete && !shown.displayedRows.contains { $0.accessory == "Recent" }
                && !existing.fileChooser.canPreviewSelection,
            "133 refreshing a populated chooser discards cached recents after a second writer")
        shown.form.close()
        let invalidNull = Data(#"{"version":1,"folders":[],"recent":[],"privateFolders":null}"#.utf8)
        try invalidNull.write(to: configuration, options: .atomic)
        let nullPolicy = WorkspaceBrowserStore(url: configuration)
        check(
            nullPolicy.loadError != nil && !nullPolicy.allowsRecent(publicFile),
            "133 explicit null is not a legacy policy")
        for invalid in [[record, newFolder], [linkFile], Array(repeating: record, count: 101)] {
            var broken = reloaded.state
            broken.privateFolders = invalid
            let damaged = try JSONEncoder().encode(broken)
            try damaged.write(to: configuration, options: .atomic)
            let blocked = WorkspaceBrowserStore(url: configuration)
            check(
                try blocked.loadError != nil && !blocked.allowsRecent(publicFile)
                    && blocked.visibleRecents(publicList).isEmpty
                    && Data(contentsOf: configuration) == damaged,
                "133 malformed private folder list blocks disclosure and preserves unreadable bytes")
        }
    }

    @MainActor static func tagFilterChecks(
        _ browser: WorkspaceBrowserController, folder: URL, section: Any, root: WorkspaceBrowserNode
    ) throws {
        let outline = browser.outline
        let window = try requireValue(outline.window, "025 sidebar window")
        let field = try requireValue(
            descendants(browser.sidebarView).first { $0.identifier?.rawValue == "workspace.tagFilter" }
                as? NSSearchField,
            "025 workspace tag field")
        let nested = folder.appendingPathComponent("nested", isDirectory: true)
        var file = nested.appendingPathComponent("Reading.txt")
        let bytes = Data("Keep the text intact.".utf8)
        try bytes.write(to: file)
        var tags = URLResourceValues()
        let name = "Café, שלום"
        tags.tagNames = [name, "Another"]
        try file.setResourceValues(tags)
        let partial = WorkspaceTagMatches.scan([folder, nested], name: "CAFE\u{301}, שלום") { url in
            if url.lastPathComponent == "bad.txt" { throw FileResidency.Failure.onlineOnly }
            return try FinderTags.read(url)
        }
        check(
            partial.files == [file] && partial.skipped >= 4 && !partial.limited,
            "025 preserves a matching nested file once alongside unavailable, hidden, linked and special entries")
        check(
            WorkspaceTagMatches.scan([folder], name: name, deadline: 0).limited,
            "025 the shared inventory deadline makes empty results partial")
        check(
            WorkspaceTagMatches.scan([nested], name: "Cafe, שלום").files.isEmpty,
            "025 a different accent does not select a different tag")
        let stalled = FileProbePool(width: 1, ceiling: 1, cooldown: 30, patience: 0.1)
        let gate = DispatchSemaphore(value: 0)
        let started = ProcessInfo.processInfo.systemUptime
        let limited = WorkspaceTagMatches.scan([folder], name: name, deadline: started + 0.6, pool: stalled) { url in
            if url.lastPathComponent == "bad.txt" { _ = gate.wait(timeout: .now() + 5) }
            return [name]
        }
        let retry = WorkspaceTagMatches.scan([folder], name: name, deadline: started + 2, pool: stalled)
        check(
            limited.limited && !limited.files.isEmpty && retry.limited && stalled.busy == 1
                && ProcessInfo.processInfo.systemUptime - started < 3,
            "025 a stalled metadata request keeps earlier hits and repeat searches cannot multiply blocked workers")
        gate.signal()
        let stop = Progress(totalUnitCount: 1)
        let cancelled = WorkspaceTagMatches.scan([folder], name: name, cancellation: stop) { _ in
            stop.cancel()
            return [name]
        }
        check(cancelled.limited && cancelled.files.isEmpty, "025 cancellation drops even an in-flight tag match")
        window.makeFirstResponder(outline)
        check(
            outline.onTab?(true) == true && field.accessibilityLabel() == "Filter workspace files by Finder tag",
            "025 Shift-Tab reaches the named tag field")
        let editor = try requireValue(field.currentEditor() as? NSTextView, "025 search field editor")
        editor.setMarkedText(
            "雪", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        check(
            editor.hasMarkedText()
                && !browser.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                && !browser.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:))),
            "025 marked text retains Escape and Tab during composition")
        editor.unmarkText()
        check(
            browser.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                && !browser.host().sidebarHasKeyboard && browser.isShown,
            "025 Escape leaves the filter for the editor without hiding the workspace")
        window.makeFirstResponder(field)
        let nextEditor = try requireValue(field.currentEditor() as? NSTextView, "025 return to tag search")
        check(
            browser.control(field, textView: nextEditor, doCommandBy: #selector(NSResponder.insertTab(_:)))
                && window.firstResponder === outline, "025 Tab returns to workspace files")
        func heading() -> String {
            browser.outlineView(outline, objectValueFor: nil, byItem: section) as? String ?? ""
        }
        func search(_ value: String) {
            field.stringValue = value
            check(field.sendAction(field.action, to: field.target), "025 native filter action")
        }
        func waitForResults() {
            let until = Date().addingTimeInterval(8)
            while Date() < until && heading() == "Checking tags…" {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        search("Unrelated")
        search(name)
        waitForResults()
        let count = browser.outlineView(outline, numberOfChildrenOfItem: section)
        try require(count == 1 && heading().hasPrefix("Partial"), "025 named filter reports incomplete coverage")
        let result = try requireValue(
            browser.outlineView(outline, child: 0, ofItem: section) as? WorkspaceBrowserNode,
            "025 one tagged row")
        let row = outline.row(forItem: result)
        try require(row >= 0 && result.entry.url == file, "025 current selection is the tagged file")
        outline.selectRowIndexes([row], byExtendingSelection: false)
        let preview = try requireValue(
            browser.contextMenu(forRow: row).items.first {
                $0.action == #selector(WorkspaceBrowserController.quickLookSelected(_:))
            }, "025 tagged files offer Quick Look")
        check(browser.validateMenuItem(preview), "025 tagged row supports preview")
        try recordReviewAppearances(window, as: "025-tag-filter")
        tags.tagNames = ["Another"]
        try file.setResourceValues(tags)
        NotificationCenter.default.post(name: .finderTagsDidChange, object: file)
        waitForResults()
        check(
            heading().hasPrefix("Partial") && browser.outlineView(outline, numberOfChildrenOfItem: section) == 0
                && !browser.validateMenuItem(preview), "025 changing tags invalidates the old row and preview")
        search("Another")
        search("")
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        check(
            heading() == "Folders" && outline.isItemExpanded(root) && outline.row(forItem: root) >= 0,
            "025 clearing cancels pending work and restores the expanded tree")
        check(try Data(contentsOf: file) == bytes, "025 filtering leaves file bytes intact")
    }

    @MainActor static func workspaceSymbolChecks(in directory: URL) throws {
        let root = directory.appendingPathComponent("Symbols", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let first = root.appendingPathComponent("First.py")
        let second = root.appendingPathComponent("Second.py")
        let csv = root.appendingPathComponent("Ledger.csv")
        let fresh = "def live_name():\n    return 1\n"
        try Data("def old_name():\n    pass\n".utf8).write(to: first)
        try Data("def live_name():\n    pass\nlive_name()\n".utf8).write(to: second)
        try Data("Name,Amount\nNotes,12\n".utf8).write(to: csv)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Alias.py"), withDestinationURL: first)
        let catalog = try LanguageCatalog.decode(
            Data(contentsOf: TestPaths.resources.appendingPathComponent("LanguageProfiles.json")))
        let source = WorkspaceSymbolBuffer(text: fresh, profileID: "python", grammar: "python")
        func scan(csvHeadings: Bool, excluded: Set<String> = [], progress: Progress = Progress(totalUnitCount: 1))
            throws -> WorkspaceSymbolIndex
        {
            try WorkspaceSymbolIndex.scan(
                roots: [root], open: [first.path: source], excluded: excluded, catalog: catalog, customized: [],
                csvHeadings: csvHeadings, progress: progress, cancellation: FolderSearchCancellation())
        }
        let offline = try WorkspaceSymbolIndex.scan(
            roots: [root], open: [first.path: source], excluded: [], catalog: catalog, customized: [],
            csvHeadings: false, progress: Progress(totalUnitCount: 1), cancellation: FolderSearchCancellation(),
            requireResident: { url in
                if url.pathExtension == "py" { throw FileResidency.Failure.onlineOnly }
                try FileResidency.requireLocal(url)
            })
        check(
            offline.onlineOnly == 1 && offline.hits.map(\.path) == ["First.py"],
            "skip online-only disk symbols while preserving unsaved open symbols")
        let index = try scan(csvHeadings: true)
        let hits = index.hits.filter { $0.symbol.name == "live_name" }
        check(
            Set(hits.map(\.path)) == Set(["First.py", "Second.py"]) && hits.count == 2,
            "Workspace Symbols separates identically named definitions by file and excludes calls and symlink aliases")
        check(
            !index.hits.contains { $0.symbol.name == "old_name" }
                && hits.first(where: { $0.path == "First.py" })?.digest == WorkspaceSymbolIndex.digest(fresh),
            "Workspace Symbols searches the unsaved open buffer and records its content identity")
        check(
            index.hits.filter { $0.url == csv }.map { $0.symbol.name } == ["Name", "Amount"],
            "Workspace Symbols includes first-record CSV headings")
        let live = try requireValue(hits.first(where: { $0.path == "First.py" }), "open file symbol")
        check(
            live.selection(in: fresh) == NSRange(location: 4, length: 9)
                && live.selection(in: "# changed\n" + fresh) == nil,
            "Workspace navigation checks the complete current text before selecting its stored range")
        var customized = catalog
        let indexOfPython = try requireValue(
            customized.profiles.firstIndex(where: { $0.id == "python" }), "Python profile")
        customized.profiles[indexOfPython].functionPattern = #"(?m)^def (test_\w+)"#
        let testsOnly = try WorkspaceSymbolIndex.scan(
            roots: [root], open: [first.path: source], excluded: [], catalog: customized, customized: ["python"],
            csvHeadings: false, progress: Progress(totalUnitCount: 1), cancellation: FolderSearchCancellation())
        check(
            testsOnly.hits.isEmpty, "Workspace Symbols keeps a saved rule that deliberately excludes ordinary functions"
        )
        let limited = try scan(csvHeadings: false, excluded: [second.path])
        check(
            limited.hits.map { $0.symbol.name } == ["live_name"] && limited.skipped == 1,
            "Workspace Symbols respects the saved CSV setting and skips excluded open buffers")
        let progress = Progress(totalUnitCount: 1)
        progress.cancel()
        rejects("A cancelled workspace scan has no published results") {
            _ = try scan(csvHeadings: true, progress: progress)
        }
    }

    @MainActor static func quickLookChecks(
        _ chooser: WorkspaceQuickOpen, panel: ChoicePanel, folder: URL, first: URL, recent: URL, missing: URL
    ) throws {
        let link = folder.appendingPathComponent("quick-look-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        defer { try? FileManager.default.removeItem(at: link) }
        check(
            WorkspaceQuickLook.probe(first) == first.path && WorkspaceQuickLook.probe(link) == nil
                && WorkspaceQuickLook.probe(folder) == nil && WorkspaceQuickLook.probe(missing) == nil,
            "Quick Look admits a local regular file, refusing a link, folder and missing file")
        check(
            !WorkspaceQuickLook.available(flags: UInt32(SF_DATALESS), ubiquitous: false, download: nil)
                && !WorkspaceQuickLook.available(flags: 0, ubiquitous: true, download: .notDownloaded)
                && !WorkspaceQuickLook.available(flags: 0, ubiquitous: true, download: nil)
                && WorkspaceQuickLook.available(flags: 0, ubiquitous: true, download: .current),
            "Quick Look refuses dataless files and unknown or unavailable iCloud downloads")
        let owner = panel.form.window
        func key(_ code: UInt16, _ text: String, in window: NSWindow) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code), "fixture: Quick Look key")
        }
        let space = try key(49, " ", in: owner)
        owner.makeFirstResponder(panel.filter)
        check(owner.localKeyDown?(space) == false, "Space still types a space in the Quick Open search field")
        let firstRow = try requireValue(
            panel.displayedRows.firstIndex { $0.title == first.lastPathComponent }, "fixture: first saved file")
        let lastRow = try requireValue(
            panel.displayedRows.firstIndex { $0.title == recent.lastPathComponent }, "fixture: recent file")
        let count = NSDocumentController.shared.documents.count
        let untitledRow = try requireValue(
            panel.displayedRows.firstIndex { $0.detail == "Not saved yet" }, "Quick Open has an untitled result")
        panel.table.selectRowIndexes([untitledRow], byExtendingSelection: false)
        chooser.previewSelection()
        check(
            !chooser.canPreviewSelection && chooser.quickLook.window == nil,
            "Quick Open never offers a disk preview for unsaved text without a file")
        panel.table.selectRowIndexes([firstRow], byExtendingSelection: false)
        check(
            chooser.canPreviewSelection && panel.table.accessibilityHelp()?.contains("Space") == true,
            "Quick Open shares its saved-row validation and exposes the Space key to assistive technology")
        let query = panel.filter.stringValue
        chooser.previewSelection()
        let fieldPreview = try requireValue(chooser.quickLook.window, "menu preview from Quick Open search")
        fieldPreview.sendEvent(try key(53, "\u{1b}", in: fieldPreview))
        check(
            chooser.quickLook.window == nil && panel.filter.stringValue == query && panel.table.selectedRow == firstRow
                && panel.filter.currentEditor() != nil && owner.firstResponder === panel.filter.currentEditor(),
            "Escape from menu preview preserves search focus, text and result")
        owner.sendEvent(try key(125, String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), in: owner))
        check(owner.firstResponder === panel.table, "Down Arrow takes the keyboard from the filter to results")
        owner.sendEvent(space)
        let preview = try requireValue(chooser.quickLook.window, "Space from Quick Open results opens Quick Look")
        spinUntil("Quick Look to display a saved file") { chooser.quickLook.presentedURL == first }
        check(preview.title.contains("Saved File"), "Quick Look identifies the version on disk")
        let down = try key(125, String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), in: preview)
        let up = try key(126, String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!), in: preview)
        preview.sendEvent(down)
        preview.sendEvent(up)
        check(panel.table.selectedRow == firstRow, "Up Arrow reverses Down Arrow while previewing files")
        for _ in panel.displayedRows.indices where panel.table.selectedRow != lastRow {
            preview.sendEvent(down)
        }
        spinUntil("Quick Look to discard superseded requests and preview the recent file") {
            chooser.quickLook.presentedURL == recent
        }
        preview.sendEvent(try key(49, " ", in: preview))
        check(
            chooser.quickLook.window == nil && chooser.panel === panel && panel.table.selectedRow == lastRow
                && owner.firstResponder === panel.table && NSDocumentController.shared.documents.count == count,
            "Space returns to the selected Quick Open result with the same keyboard focus and no new document")
    }

    /// Quick Open over open documents, recent files and workspace files.
    @MainActor static func quickOpenChecks(in root: URL) throws {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("quick-open")
        let support = root.appendingPathComponent("quick-open-support")
        for directory in [folder, support] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        func file(_ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let alphaURL = try file("alpha-open.txt"), betaURL = try file("beta-recent.txt")
        let goneURL = try file("gamma-gone.txt"), deltaURL = try file("delta-open.txt")
        _ = try file("epsilon-workspace.txt")
        let controller = WorkspaceBrowserController(
            storeURL: support.appendingPathComponent("WorkspaceBrowser.json"), recordsSystemRecent: false)
        let alpha = try controller.open(alphaURL)
        try controller.open(betaURL).close()
        try controller.open(goneURL).close()
        try manager.removeItem(at: goneURL)
        let untitled = DocumentFactory.makeUntitled()
        let delta = try controller.open(deltaURL)
        defer { [alpha, untitled, delta].filter(\.isOpen).forEach { $0.close() } }
        let untitledName = try requireValue(untitled.displayName, "fixture: the untitled document has a display name")
        try require(controller.store.state.folders.isEmpty, "fixture: this workspace has no folder")
        let host = try requireValue(alpha.presentation?.host, "fixture: the workspace window of the open documents")
        try require(host.active?.document === delta, "fixture: the document opened last is showing")

        controller.quickOpen(nil)
        let chooser = controller.fileChooser
        let panel = try requireValue(chooser.panel, "fixture: Quick Open is showing")
        @MainActor func rows(_ kind: String) -> [String] {
            panel.displayedRows.filter { $0.accessory == kind }.map(\.title)
        }
        check(
            rows("Open").contains("alpha-open.txt") && rows("Open").contains(untitledName)
                && rows("Recent").isEmpty && !chooser.isComplete,
            "Quick Open lists open documents at once, before any file has been looked at")
        spinUntil("Quick Open to finish checking recent files") { chooser.isComplete }
        let shown = panel.displayedRows
        let kinds = shown.map(\.accessory)
        check(
            kinds == kinds.filter { $0 == "Open" } + kinds.filter { $0 == "Recent" } && rows("Workspace").isEmpty
                && rows("Open").contains("alpha-open.txt") && rows("Open").contains("delta-open.txt")
                && rows("Recent").contains("beta-recent.txt"),
            "with no workspace folder Quick Open lists open documents, then recent files: \(shown.map(\.title))")
        check(
            shown.filter { $0.title == "alpha-open.txt" }.map(\.accessory) == ["Open"]
                && shown.filter { $0.title == "beta-recent.txt" }.map(\.accessory) == ["Recent"],
            "an open document is not listed again as the recent file it also is")
        check(
            !shown.contains { $0.title == "gamma-gone.txt" }
                && controller.store.state.recent.contains {
                    $0.lastPathComponent == "gamma-gone.txt"
                },
            "a recent file that no longer exists is not listed")
        let untitledRow = shown.first { $0.title == untitledName }
        check(
            untitledRow?.accessory == "Open" && untitledRow?.detail == "Not saved yet"
                && untitledRow?.accessoryLabel == "Open document",
            "an untitled open document is listed by its display name")
        let add = try requireValue(
            descendants(panel.form.window.contentView!).compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == WorkspaceQuickOpen.addFolderIdentifier
            }, "Quick Open's Add Folder button")
        let status = try requireValue(
            descendants(panel.form.window.contentView!).compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == WorkspaceQuickOpen.statusIdentifier
            }, "Quick Open's status line")
        check(
            !add.isHidden && add.isEnabled && add.title == "Add Folder…"
                && status.stringValue.hasSuffix("Add a folder to the workspace to find its files here too."),
            "DS-85 without a workspace folder Quick Open offers Add Folder: \(status.stringValue)")
        let cell = try requireValue(
            panel.table.view(atColumn: 0, row: 0, makeIfNecessary: true), "fixture: the first Quick Open row")
        check(
            descendants(cell).compactMap { ($0 as? NSTextField)?.stringValue }.last == "Open",
            "a row carries a small label for its kind")

        try quickLookChecks(chooser, panel: panel, folder: folder, first: alphaURL, recent: betaURL, missing: goneURL)

        // Choosing an open document shows its tab; it never opens a second copy.
        let openBefore = NSDocumentController.shared.documents.count, tabsBefore = host.presentations.count
        panel.filter.stringValue = "alpha-open"
        panel.refresh()
        let alphaRow = try requireValue(panel.displayedRows.first, "fixture: the row for alpha-open.txt")
        let choseAlpha = try panel.choose(alphaRow.id)
        check(
            alphaRow.title == "alpha-open.txt" && alphaRow.accessory == "Open" && choseAlpha,
            "the open document is found by name and can be chosen")
        check(
            host.active?.document === alpha && NSDocumentController.shared.documents.count == openBefore
                && host.presentations.count == tabsBefore,
            "choosing an open document selects its tab and opens no second copy")
        // The same when its tab is in the other group and that group is not the focused one.
        if host.setEditorLayout(.twoColumns), let alphaTab = alpha.presentation?.tabID,
            let deltaTab = delta.presentation
        {
            host.moveTabs([alphaTab], target: alphaTab, to: .second)
            host.show(deltaTab, sender: nil)
            try require(
                host.active?.document === delta && host.model.focusedGroup == .first,
                "fixture: the first group is focused and alpha-open.txt is in the second")
            panel.refresh()
            let grouped = try requireValue(panel.displayedRows.first, "fixture: the row for alpha-open.txt")
            let choseGrouped = try panel.choose(grouped.id)
            check(
                choseGrouped && host.active?.document === alpha && host.model.focusedGroup == .second
                    && NSDocumentController.shared.documents.count == openBefore
                    && host.presentations.count == tabsBefore,
                "an open document in another group is selected there, not opened again")
            check(
                controller.quickOpenDocuments().first { $0.name == "alpha-open.txt" }?.group
                    == host.groupLabel(.second),
                "with two groups an open document's row names its group")
            // A file opened by another spelling of its path while its document is in the other
            // group: the same file under a different case, and through a linked folder.
            host.show(deltaTab, sender: nil)
            try require(host.model.focusedGroup == .first, "fixture: the first group is focused again")
            let shoutedAlpha = folder.appendingPathComponent("ALPHA-OPEN.TXT")
            let linkedFolder = root.appendingPathComponent("quick-open-other-way")
            try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
            var respelled = [alphaURL, linkedFolder.appendingPathComponent("alpha-open.txt")]
            if manager.fileExists(atPath: shoutedAlpha.path) {
                respelled.append(shoutedAlpha)
            } else {
                print("SKIP Quick Open by another case: this volume tells names apart by case")
            }
            for url in respelled {
                host.show(deltaTab, sender: nil)
                let reopened = try controller.openOfferingEncoding(url)
                check(
                    reopened === alpha && host.active?.document === alpha && host.model.focusedGroup == .second
                        && NSDocumentController.shared.documents.count == openBefore
                        && host.presentations.count == tabsBefore,
                    "opening a file whose document is in the other group selects it there: \(url.lastPathComponent) in \(url.deletingLastPathComponent().lastPathComponent)"
                )
            }
            _ = host.setEditorLayout(.single)
        } else {
            print("SKIP Quick Open across groups: the two-column layout does not fit this screen")
        }
        // A recent file opens as a document; a document closed meanwhile is reported, not reopened.
        panel.filter.stringValue = "beta-recent"
        panel.refresh()
        let betaRow = try requireValue(panel.displayedRows.first, "fixture: the row for beta-recent.txt")
        let choseBeta = try panel.choose(betaRow.id)
        check(
            betaRow.title == "beta-recent.txt" && betaRow.accessory == "Recent" && choseBeta
                && NSDocumentController.shared.documents.count == openBefore + 1
                && (host.active?.document as? TextDocument)?.fileURL?.lastPathComponent == "beta-recent.txt",
            "choosing a recent file opens it")
        NSDocumentController.shared.document(for: betaURL)?.close()
        panel.filter.stringValue = "delta-open"
        panel.refresh()
        let deltaRow = try requireValue(
            panel.displayedRows.first { $0.title == "delta-open.txt" }, "fixture: the row for delta-open.txt")
        let replacement = DocumentFactory.makeUntitled()
        delta.close()
        rejects("a document closed while Quick Open was showing is not reopened") { _ = try panel.choose(deltaRow.id) }
        replacement.close()
        panel.form.close()
        check(chooser.panel == nil && chooser.list.entries.isEmpty, "closing Quick Open releases its list")

        // The pure list: one row a file, whichever names reach it, and bounded checking.
        let link = root.appendingPathComponent("quick-open-link")
        try manager.createSymbolicLink(at: link, withDestinationURL: folder)
        var list = QuickOpenList()
        list.add(open: [.init(id: "one", name: "alpha-open.txt", url: alphaURL, group: nil)], inspecting: true)
        list.add(recent: [
            link.appendingPathComponent("beta-recent.txt"), link.appendingPathComponent("alpha-open.txt"), goneURL,
            betaURL, folder
        ])
        list.add(workspace: WorkspaceFileIndex.scan([folder]).files)
        check(
            list.entries.map { "\($0.kind.label) \($0.title)" } == [
                "Open alpha-open.txt", "Recent beta-recent.txt", "Workspace delta-open.txt",
                "Workspace epsilon-workspace.txt"
            ] && !list.limited,
            "one row a file by file identity, in the order open, recent, workspace: \(list.entries.map(\.title))")
        check(
            list.matches("epsilon").map(\.title) == ["epsilon-workspace.txt"]
                && list.matches("-open.").map(\.title) == ["alpha-open.txt", "delta-open.txt"]
                && list.matches("").count == 4 && list.matches("no-such-file-name").isEmpty,
            "Quick Open matches names across the three kinds, an open document first among equals")
        var late = QuickOpenList()
        late.add(recent: [betaURL], deadline: 0)
        var many = QuickOpenList()
        many.add(recent: Array(repeating: goneURL, count: QuickOpenList.recentLimit) + [betaURL])
        check(
            late.entries.isEmpty && late.limited && many.entries.isEmpty && many.limited,
            "recent files are checked up to a count and a deadline, and one not checked is left out")

        // One file, three spellings: a link to an open file and the same name in another case.
        let alias = root.appendingPathComponent("quick-open-alias.txt")
        try manager.createSymbolicLink(at: alias, withDestinationURL: alphaURL)
        let shouted = folder.appendingPathComponent("ALPHA-OPEN.TXT")
        let caseBlind = manager.fileExists(atPath: shouted.path)
        if !caseBlind { print("SKIP Quick Open rows by another case: this volume tells names apart by case") }
        let openAlpha = QuickOpenList.OpenDocument(id: "one", name: "alpha-open.txt", url: alphaURL, group: nil)
        var spelled = QuickOpenList()
        spelled.add(open: [openAlpha], inspecting: true)
        spelled.add(recent: [alias, shouted, betaURL])
        check(
            spelled.entries.map { "\($0.kind.label) \($0.title)" } == ["Open alpha-open.txt", "Recent beta-recent.txt"],
            "a link to an open file and its name in another case are the open document, not more rows: \(spelled.entries.map(\.title))"
        )
        var linkedFirst = QuickOpenList()
        linkedFirst.add(recent: [alias, alphaURL] + (caseBlind ? [shouted] : []))
        check(
            linkedFirst.entries.map(\.title) == ["quick-open-alias.txt"],
            "a file reached by a link is listed once, under the name that came first")

        // A file system that never answers. The probe below does not return for one name until
        // these checks are over; nothing may wait for it beyond its bound.
        let gate = DispatchSemaphore(value: 0)
        let silentURL = folder.appendingPathComponent("never-answers.txt")
        let silent: FileProbePool.Probe = { url in
            if url.lastPathComponent == "never-answers.txt" {
                gate.wait()
                return nil
            }
            return QuickOpenList.inspect(url)
        }
        // The name that never answers is on a volume of its own, as a dead network volume is.
        let byName: FileProbePool.VolumeNames = { urls in
            urls.map { $0.path.contains("/dead/") || $0.lastPathComponent == "never-answers.txt" ? "dead" : "local" }
        }
        let small = FileProbePool(width: 2, ceiling: 2, reserve: 1, cooldown: 600, patience: 0.2, volumes: byName)
        let betaFile = try requireValue(QuickOpenList.inspect(betaURL), "fixture: beta-recent.txt is a file")
        var began = ProcessInfo.processInfo.systemUptime
        let answers = QuickOpenList.outcomes(
            recent: [silentURL, betaURL, goneURL], deadline: began + 0.5, pool: small, probe: silent)
        check(
            answers == [.unknown, .found(betaFile), .missing] && ProcessInfo.processInfo.systemUptime - began < 5
                && small.busy == 1,
            "a recent file that never answers is not known at the bound, and the others are answered: \(answers)")
        var bounded = QuickOpenList()
        bounded.add(recent: [silentURL, betaURL, goneURL], outcomes: answers)
        check(
            bounded.entries.map(\.title) == ["beta-recent.txt"] && bounded.limited,
            "a recent file whose existence is not known is left out and the list says so")
        _ = small.outcomes(for: [silentURL], until: ProcessInfo.processInfo.systemUptime + 0.2, probe: silent)
        began = ProcessInfo.processInfo.systemUptime
        let refused = small.outcomes(for: [silentURL, betaURL, silentURL], until: began + 3, probe: silent)
        check(
            refused == [.unknown, .found(betaFile), .unknown] && ProcessInfo.processInfo.systemUptime - began < 2
                && small.busy == 1,
            "a volume that let a deadline pass is not known at once and gets no more threads; other paths are answered: \(refused)"
        )

        // Five paths on a volume that has stopped answering, with local ones, over repeated uses.
        let alive = OSAllocatedUnfairLock(initialState: false)
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let deadGate = DispatchSemaphore(value: 0)
        let deadURLs = (1...5).map { URL(fileURLWithPath: "/dead/recent-\($0).txt") }
        let flaky: FileProbePool.Probe = { url in
            guard url.path.hasPrefix("/dead/") else { return QuickOpenList.inspect(url) }
            asked.withLock { $0 += 1 }
            if !alive.withLock({ $0 }) { deadGate.wait() }
            return alive.withLock { $0 } ? "dead:" + url.lastPathComponent : nil
        }
        let shared = FileProbePool(width: 4, ceiling: 6, cooldown: 2.5, patience: 0.2, volumes: byName)
        let mixed = [deadURLs[0], deadURLs[1], betaURL, deadURLs[2], deadURLs[3], alphaURL, deadURLs[4]]
        let alphaFile = try requireValue(QuickOpenList.inspect(alphaURL), "fixture: alpha-open.txt is a file")
        let localOnly: [FileProbePool.Outcome] = [
            .unknown, .unknown, .found(betaFile), .unknown, .unknown, .found(alphaFile), .unknown
        ]
        var uses: [String] = []
        for use in 1...6 {
            began = ProcessInfo.processInfo.systemUptime
            let outcomes = QuickOpenList.outcomes(
                recent: mixed, deadline: began + (use == 1 ? 0.4 : 5), pool: shared, probe: flaky)
            var list = QuickOpenList()
            list.add(recent: mixed, outcomes: outcomes)
            let took = ProcessInfo.processInfo.systemUptime - began
            if outcomes != localOnly || list.entries.map(\.title) != ["beta-recent.txt", "alpha-open.txt"]
                || shared.busy != 2 || took > 2 || asked.withLock({ $0 }) != 2
            {
                uses.append("use \(use): \(outcomes) busy \(shared.busy) asked \(asked.withLock { $0 }) in \(took) s")
            }
        }
        check(
            uses.isEmpty,
            "with a volume that never answers, local recent files are listed on every use and two threads at most are left with it: \(uses)"
        )
        // After the wait the volume would be tried again, but its questions are still out: no more threads.
        spinUntil("the volume's wait to pass") { ProcessInfo.processInfo.systemUptime - began > 2.6 }
        _ = shared.outcomes(for: mixed, until: ProcessInfo.processInfo.systemUptime + 0.3, probe: flaky)
        check(
            shared.busy == 2 && asked.withLock { $0 } == 2,
            "while its first questions are still out the volume is not asked again, whatever time has passed")
        // The volume answers again: the try after the wait finds it, and then all its paths.
        let everything: [FileProbePool.Outcome] = [
            .found("dead:recent-1.txt"), .found("dead:recent-2.txt"), .found(betaFile), .found("dead:recent-3.txt"),
            .found("dead:recent-4.txt"), .found(alphaFile), .found("dead:recent-5.txt")
        ]
        alive.withLock { $0 = true }
        for _ in 0..<2 { deadGate.signal() }
        spinUntil("the threads left with the volume to end") { shared.busy == 0 }
        let recovered = shared.outcomes(for: mixed, until: ProcessInfo.processInfo.systemUptime + 5, probe: flaky)
        check(
            recovered == everything && asked.withLock { $0 } == 7,
            "after the wait the volume is tried again and, once it answers, all its paths are: \(recovered)")
        // It stops answering once more, then answers late: it is left alone for the whole wait.
        spinUntil("the pool to be idle before the volume stops again") { shared.busy == 0 }
        alive.withLock { $0 = false }
        began = ProcessInfo.processInfo.systemUptime
        let stoppedAgain = shared.outcomes(for: mixed, until: began + 0.3, probe: flaky)
        // The wait was set as that call returned, so it has passed by this time whatever the
        // machine's speed; a time counted from before the call can fall short on a slow one.
        let waitOver = ProcessInfo.processInfo.systemUptime + 2.5
        alive.withLock { $0 = true }
        for _ in 0..<2 { deadGate.signal() }
        spinUntil("its late answers to arrive") { shared.busy == 0 }
        let duringWait = shared.outcomes(for: mixed, until: ProcessInfo.processInfo.systemUptime + 5, probe: flaky)
        check(
            stoppedAgain == localOnly && duringWait == localOnly && asked.withLock { $0 } == 9
                && ProcessInfo.processInfo.systemUptime - began < 2.5,
            "a late answer does not end the wait: until it passes the volume is not asked at all: \(duringWait)")
        spinUntil("the volume's second wait to pass") { ProcessInfo.processInfo.systemUptime > waitOver + 0.05 }
        let again = shared.outcomes(for: mixed, until: ProcessInfo.processInfo.systemUptime + 5, probe: flaky)
        check(
            again == everything && asked.withLock { $0 } == 14,
            "after that wait it is asked again and answers: \(again)")
        spinUntil("the pool to be idle") { shared.busy == 0 }

        let stuck = WorkspaceQuickOpen()
        stuck.probe = silent
        stuck.pool = FileProbePool(width: 4, ceiling: 8, cooldown: 0, volumes: byName)
        stuck.recentBound = 600
        stuck.show(
            roots: [folder], documents: [openAlpha], recent: [silentURL, betaURL], select: { _ in true },
            open: { _, _ in true }, addFolder: {})
        let waiting = try requireValue(stuck.panel, "fixture: Quick Open while a recent file never answers")
        check(
            waiting.displayedRows.map { "\($0.accessory) \($0.title)" } == ["Open alpha-open.txt"],
            "open documents are listed at once")
        spinUntil("workspace files to be listed while a recent file never answers") {
            waiting.displayedRows.contains { $0.accessory == "Workspace" }
        }
        check(
            !stuck.isComplete
                && waiting.displayedRows.map { "\($0.accessory) \($0.title)" } == [
                    "Open alpha-open.txt", "Workspace beta-recent.txt", "Workspace delta-open.txt",
                    "Workspace epsilon-workspace.txt"
                ],
            "workspace files do not wait for recent files: \(waiting.displayedRows.map(\.title))")
        waiting.form.close()
        stuck.recentBound = 0.5
        stuck.show(
            roots: [folder], documents: [openAlpha], recent: [silentURL, betaURL], select: { _ in true },
            open: { _, _ in true }, addFolder: {})
        let boundedPanel = try requireValue(stuck.panel, "fixture: Quick Open with a bound on recent files")
        spinUntil("Quick Open to stop waiting for the recent file at its bound") { stuck.isComplete }
        let boundedStatus =
            descendants(boundedPanel.form.window.contentView!).compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == WorkspaceQuickOpen.statusIdentifier }?.stringValue ?? ""
        check(
            boundedPanel.displayedRows.map { "\($0.accessory) \($0.title)" } == [
                "Open alpha-open.txt", "Recent beta-recent.txt", "Workspace delta-open.txt",
                "Workspace epsilon-workspace.txt"
            ] && boundedStatus.contains("Some recent files were not checked in time.")
                && !boundedStatus.contains("Reading") && stuck.pool.busy <= 8,
            "at the bound the panel is complete without the recent file that never answered: \(boundedStatus)")
        boundedPanel.form.close()
        for _ in 0..<64 { gate.signal() }
        spinUntil("the threads left behind to end once their calls return") { small.busy == 0 && stuck.pool.busy == 0 }

        // The panel with a workspace folder, and the Add Folder button of one without.
        let direct = WorkspaceQuickOpen()
        var added = 0, opened: [(URL?, URL)] = []
        direct.show(
            roots: [folder], documents: [.init(id: "one", name: "alpha-open.txt", url: alphaURL, group: nil)],
            recent: [betaURL, alphaURL], select: { _ in true },
            open: { root, url in
                opened.append((root, url))
                return true
            }, addFolder: { added += 1 })
        let withFolder = try requireValue(direct.panel, "fixture: Quick Open with a workspace folder")
        spinUntil("Quick Open to read the workspace folder") { direct.isComplete }
        check(
            withFolder.displayedRows.map { "\($0.accessory) \($0.title)" } == [
                "Open alpha-open.txt", "Recent beta-recent.txt", "Workspace delta-open.txt",
                "Workspace epsilon-workspace.txt"
            ],
            "with a workspace folder its files follow the open documents and recent files, each file once")
        let hiddenAdd = descendants(withFolder.form.window.contentView!).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == WorkspaceQuickOpen.addFolderIdentifier
        }
        check(hiddenAdd?.isHidden == true, "Add Folder is offered only while the workspace has no folder")
        let workspaceRow = try requireValue(
            withFolder.displayedRows.first { $0.title == "epsilon-workspace.txt" }, "fixture: a workspace row")
        let choseWorkspace = try withFolder.choose(workspaceRow.id)
        check(
            choseWorkspace && opened.count == 1 && opened.first?.0 == folder
                && opened.first?.1.lastPathComponent == "epsilon-workspace.txt",
            "a workspace file is opened with the folder it was found in")
        withFolder.form.close()
        direct.show(roots: [], documents: [], recent: [], select: { _ in true }, open: { _, _ in true }) { added += 1 }
        let empty = try requireValue(direct.panel, "fixture: Quick Open with nothing to list")
        let emptyAdd = try requireValue(
            descendants(empty.form.window.contentView!).compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == WorkspaceQuickOpen.addFolderIdentifier
            }, "the Add Folder button of an empty Quick Open")
        emptyAdd.performClick(nil)
        check(
            added == 1 && direct.panel == nil && !empty.form.window.isVisible,
            "Add Folder closes Quick Open and runs the workspace's Add Folder command once")

        // Shift-Command-O is a default that yields, and nothing else has the key.
        let item = controller.menuItem(.quickOpen)
        check(
            item is DefaultShortcutItem && item.keyEquivalent == "O" && item.keyEquivalentModifierMask == .command
                && ControlPresentation.shortcut(of: item) == "⇧⌘O" && item.target === controller,
            "Quick Open's shortcut is Shift-Command-O, a default that yields to one assigned in Settings")
        check(
            !EditorSettings.protectedShortcuts.contains("O") && !EditorCommand.defaultShortcuts.values.contains("O")
                && !EditorCommand.allCases.contains {
                    $0.extendedMenuShortcut.map { $0.key.lowercased() == "o" && $0.modifiers == [.command, .shift] }
                        == true
                },
            "the key is not a protected or default editor shortcut, so saved shortcuts still load")
        var settings = EditorSettings()
        settings.setShortcut("O", for: EditorCommand.upper.rawValue)
        (item as? DefaultShortcutItem)?.applyEditorOverrides(settings)
        check(
            item.keyEquivalent.isEmpty,
            "a person's own Shift-Command-O shortcut is kept, and Quick Open gives up the key")
        (item as? DefaultShortcutItem)?.applyEditorOverrides(EditorSettings())
        check(item.keyEquivalent == "O", "fixture: the default shortcut returns")
    }
    @MainActor static func main() {
        collectionRetagHelper()
        Checks.run("WorkspaceBrowserChecks") {
            // F148: there is no bundle here, so the suite names the bundled language catalog itself.
            LanguageController.bundledCatalogURL = TestPaths.resources.appendingPathComponent("LanguageProfiles.json")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "TextTankBrowser-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            setenv("TEXTTANK_SUPPORT_DIRECTORY", root.appendingPathComponent("support").path, 1)
            defer {
                NSDocumentController.shared.documents.forEach { $0.close() }
                try? FileManager.default.removeItem(at: root)
            }
            NativeFixtureEnvironment.install()
            defer { NativeFixtureEnvironment.restore() }
            _ = NSApplication.shared
            func scratch(_ name: String) throws -> URL {
                let url = root.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                return TextDocument.canonicalDiskURL(url)
            }
            try privateFolderChecks(scratch("privacy"))
            try collectionInventoryChecks(scratch("inventory"))
            try collectionMonitorChecks(scratch("monitor"))
            try collectionPanelChecks(scratch("panel"))
            let folder = root.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = folder.appendingPathComponent("café.txt")
            try Data("café 👩🏽‍💻\n".utf8).write(to: source)
            let nested = folder.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("hidden".utf8).write(to: folder.appendingPathComponent(".hidden"))
            let symlink = folder.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: source)
            let fifo = folder.appendingPathComponent("pipe")
            check(mkfifo(fifo.path, 0o600) == 0, "create FIFO")
            let listing = try WorkspaceBrowserStore.list(folder)
            check(listing.entries.count == 2 && listing.skipped == 3, "listing skips hidden symlink FIFO")
            check(listing.entries.first?.directory == true, "directories before files")
            var partialListing = listing
            partialListing.skipMetadataFailure(EDEADLK)
            partialListing.skipMetadataFailure(EACCES)
            check(
                partialListing.onlineOnly == 1 && partialListing.skipped == 4
                    && partialListing.entries.map(\.url) == listing.entries.map(\.url),
                "blocked child metadata preserves listed siblings and separate skip counts")
            check(
                try WorkspaceBrowserStore.list(folder, showHidden: true).entries.count == 3, "explicit hidden listing")
            check(try WorkspaceBrowserStore.list(folder, limit: 1).truncated, "listing cap visible")
            rejects("FIFO cannot be listed") { _ = try WorkspaceBrowserStore.list(fifo) }
            rejects("symlink cannot be listed") { _ = try WorkspaceBrowserStore.list(symlink) }
            let quickRoot = root.appendingPathComponent("quick-files")
            let quickNested = quickRoot.appendingPathComponent("Sources")
            try FileManager.default.createDirectory(at: quickNested, withIntermediateDirectories: true)
            let quickFiles = ["QuickCapture.swift", "QuarterlyChart.txt", "Notes.md"]
            for name in quickFiles { try Data(name.utf8).write(to: quickNested.appendingPathComponent(name)) }
            let quick = WorkspaceFileIndex.scan([folder, quickRoot, quickNested])
            check(
                quick.files.count == Set(quick.files.map { $0.url.standardizedFileURL.absoluteString }).count
                    && !quick.files.contains {
                        $0.url == fifo || $0.url == symlink || $0.url.lastPathComponent.hasPrefix(".")
                    },
                "Quick Open deduplicates overlapping workspace roots and skips hidden, linked and special entries")
            check(
                quick.matches("qckcp").map { $0.url.lastPathComponent } == ["QuickCapture.swift"]
                    && quick.matches("QuarterlyChart.txt").first?.url.lastPathComponent == "QuarterlyChart.txt",
                "Quick Open fuzzy name matching and exact basename ranking")
            check(
                WorkspaceFileIndex.scan([quickRoot], limit: 1).limited
                    && WorkspaceFileIndex.scan([quickRoot], directoryLimit: 1).limited
                    && WorkspaceFileIndex.scan([quickRoot], deadline: 0).limited,
                "file, directory and elapsed scan limits are observable")
            check(
                quick.matches("NoSuchOwnedName").isEmpty && WorkspaceFileIndex.scan([]).files.isEmpty,
                "a missing match and an empty workspace do not select a file")
            // F109: the limit applies to what is shown, after sorting; skipped entries do not use it up.
            let twoShown = try WorkspaceBrowserStore.list(folder, limit: 2)
            check(
                twoShown.entries.count == 2 && twoShown.skipped == 3 && !twoShown.truncated,
                "hidden, symlink and special entries do not count toward the listing limit")
            let crowded = root.appendingPathComponent("crowded")
            try FileManager.default.createDirectory(at: crowded, withIntermediateDirectories: true)
            for index in [
                17, 3, 29, 0, 11, 24, 8, 1, 20, 5, 14, 27, 2, 9, 22, 6, 18, 4, 26, 12, 7, 21, 10, 28, 13, 16, 23, 15,
                19, 25
            ] {
                try Data().write(to: crowded.appendingPathComponent(String(format: "file%02d.txt", index)))
                try Data().write(to: crowded.appendingPathComponent(String(format: ".hidden%02d", index)))
            }
            try FileManager.default.createDirectory(
                at: crowded.appendingPathComponent("zz-last-folder"), withIntermediateDirectories: true)
            let firstFive = try WorkspaceBrowserStore.list(crowded, limit: 5)
            check(
                firstFive.entries.map(\.url.lastPathComponent)
                    == ["zz-last-folder", "file00.txt", "file01.txt", "file02.txt", "file03.txt"]
                    && firstFive.truncated && firstFive.skipped == 30,
                "a truncated listing shows the first entries in display order, not in directory order")
            let whole = try WorkspaceBrowserStore.list(crowded)
            check(
                whole.entries.count == 31 && !whole.truncated
                    && Array(whole.entries.prefix(5)) == firstFive.entries,
                "the truncated listing is a prefix of the whole listing")
            let folderLink = root.appendingPathComponent("project-link")
            try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: folder)
            let configuration = root.appendingPathComponent("state/browser.json")
            let store = WorkspaceBrowserStore(url: configuration)
            try store.addFolder(folder)
            try store.addFolder(folder)
            check(store.state.folders.count == 1, "duplicate root no-op")
            let reloaded = WorkspaceBrowserStore(url: configuration)
            check(reloaded.state.folders.map(\.path) == [folder.standardizedFileURL.path], "folder survives restart")
            try store.noteRecent(source)
            try store.noteRecent(source)
            check(store.state.recent.map(\.path) == [source.standardizedFileURL.path], "recent dedup")
            rejects("a stale workspace cannot erase newer history") { try reloaded.save(reloaded.state) }
            check(WorkspaceBrowserStore(url: configuration).state == store.state, "concurrent workspace bytes survive")
            // F93: one rule, the standardized path, for every comparison.
            try store.addFolder(URL(fileURLWithPath: folder.path, isDirectory: false))
            check(store.state.folders.count == 1, "a folder spelled without its trailing slash is the same root")
            try store.noteRecent(URL(fileURLWithPath: source.path, isDirectory: true))
            check(store.state.recent.count == 1, "a recent file spelled with a trailing slash is the same file")
            var localhost = try requireValue(
                URLComponents(url: folder, resolvingAgainstBaseURL: false), "fixture: folder URL components")
            localhost.host = "localhost"
            try store.addFolder(try requireValue(localhost.url, "fixture: localhost spelling of the folder"))
            check(store.state.folders.count == 1, "a localhost spelling of the folder is the same root")
            let respelled = WorkspaceBrowserStore(url: configuration)
            check(
                respelled.loadError == nil && respelled.state == store.state,
                "the stored workspace still loads after the respelled entries")
            rejects("a symbolic-link folder is refused with an explanation", message: "is a symbolic link") {
                try store.addFolder(folderLink)
            }
            rejects("a folder that does not exist is still refused") {
                try store.addFolder(root.appendingPathComponent("absent-folder"))
            }
            check(store.state.folders.count == 1, "a refused folder is not added")
            var invalid = store.state
            invalid.version = 2
            let before = try Data(contentsOf: configuration)
            rejects("future version rejected") { try store.save(invalid) }
            check(try Data(contentsOf: configuration) == before, "invalid save leaves prior bytes")
            let controller = WorkspaceBrowserController(storeURL: configuration, recordsSystemRecent: false)
            let document = try controller.open(source)
            check(document.editor.text == "café 👩🏽‍💻\n" && !document.isDocumentEdited, "browser opens exact clean Unicode")
            document.editor.replaceSelection("dirty ")
            let text = document.editor.text, revision = document.editor.revision
            try Data("externally changed".utf8).write(to: source)
            let again = try controller.open(source)
            check(
                again === document && document.editor.text == text && document.editor.revision == revision,
                "existing dirty document preserved")
            rejects("FIFO open rejects without blocking") { _ = try controller.open(fifo) }
            rejects("symlink open rejects") { _ = try controller.open(symlink) }
            let bad = folder.appendingPathComponent("bad.txt")
            try Data([0xFF]).write(to: bad)
            let documents = NSDocumentController.shared.documents.count
            rejects("bad UTF8 open rejects") { _ = try controller.open(bad) }
            check(NSDocumentController.shared.documents.count == documents, "failed decode creates no document")
            // The browser reads the bytes itself; the UTF-16 LE offer is still made for them.
            let nulFirst = folder.appendingPathComponent("nul-first-utf16.txt")
            try Data([0xFF, 0xFE, 0x00, 0x00, 0x68, 0x00, 0x69, 0x00]).write(to: nulFirst)
            var offer: ExplicitEncodingOpener?
            rejects(
                "a UTF-32-looking file opened from the browser offers the explicit UTF-16 LE open",
                where: {
                    offer = ($0 as NSError).recoveryAttempter as? ExplicitEncodingOpener
                    return offer?.url == nulFirst && offer?.encoding == .utf16LE
                        && ($0 as NSError).localizedRecoveryOptions == ["Open as UTF-16 LE", "Cancel"]
                }
            ) { _ = try controller.open(nulFirst) }
            check(NSDocumentController.shared.documents.count == documents, "the refused open creates no document")
            let explicit = try requireValue(offer, "fixture: the offer carries its opener").open(display: false)
            check(
                explicit.editor.text == "\0hi" && explicit.format == FileFormat(encoding: .utf16LE, bom: true),
                "accepting the offer opens the same bytes as UTF-16 LE")
            explicit.close()
            // Later fixtures install other workspace hosts; this browser stays with the one it has.
            let sidebarHost = WorkspaceWindowController.current
            controller.host = { sidebarHost }
            let restoreRoom = WorkspaceRoom.grant(sidebarHost)
            defer { restoreRoom() }
            controller.show(nil)
            check(
                controller.isShown && sidebarHost.sidebarSplit.sidebar === controller.sidebarView
                    && controller.sidebarView.window === sidebarHost.window
                    && !NSApp.windows.contains { $0 is NSPanel && $0.title == "Workspace" },
                "the browser is docked in the workspace window; there is no browser panel")
            let sectionTitles = (0..<controller.outlineView(controller.outline, numberOfChildrenOfItem: nil)).map {
                let section = controller.outlineView(controller.outline, child: $0, ofItem: nil)
                return controller.outlineView(controller.outline, objectValueFor: nil, byItem: section) as? String
            }
            check(sectionTitles == ["Open Files", "Folders", "Favorites"], "one sidebar shows Open Files above Folders")
            // F91: the Open Documents list follows the documents without Refresh and without the status line.
            try require(sectionTitles.count == 3, "fixture: all sidebar sections are available")
            let openFiles = controller.outlineView(controller.outline, child: 0, ofItem: nil)
            let folders = controller.outlineView(controller.outline, child: 1, ofItem: nil)
            @MainActor func listed() -> Int {
                controller.outlineView(controller.outline, numberOfChildrenOfItem: openFiles)
            }
            func pump() { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            check(
                listed() == NSDocumentController.shared.documents.count && listed() > 0,
                "the panel lists every open document when shown")
            let statusBeforeOpen = controller.statusText
            let extra = folder.appendingPathComponent("extra.txt")
            try Data("extra".utf8).write(to: extra)
            let listedBefore = listed()
            weak var closedDocument: TextDocument?
            let drained = DispatchGroup()
            try autoreleasepool {
                let opened = try controller.open(extra)
                closedDocument = opened
                pump()
                check(
                    listed() == listedBefore + 1
                        && controller.outlineView(controller.outline, child: listedBefore, ofItem: openFiles)
                            as? TextDocument
                            === opened,
                    "a newly opened document appears without Refresh")
                check(controller.statusText == statusBeforeOpen, "the quiet reload leaves the status line alone")
                let presenterQueue = opened.presentedItemOperationQueue
                opened.close()
                drained.enter()
                presenterQueue.addBarrierBlock { DispatchQueue.main.async { drained.leave() } }
            }
            // AppKit can release its last temporary owner after the presenter's barrier has run.
            // Give the run loop the existing ten-second budget to observe every close postcondition.
            let closeDeadline = Date().addingTimeInterval(10)
            while Date() < closeDeadline {
                let settled = autoreleasepool {
                    listed() == listedBefore && drained.wait(timeout: .now()) == .success && closedDocument == nil
                }
                if settled { break }
                autoreleasepool {
                    RunLoop.current.run(until: min(closeDeadline, Date().addingTimeInterval(0.01)))
                }
            }
            let rowRemoved = listed() == listedBefore, presenterDrained = drained.wait(timeout: .now()) == .success
            if let held = closedDocument {
                let managed = NSDocumentController.shared.documents.contains { $0 === held }
                let registered = NSFileCoordinator.filePresenters.contains { $0 as AnyObject === held }
                let dataSourceRow = (0..<listed()).contains {
                    controller.outlineView(controller.outline, child: $0, ofItem: openFiles) as? TextDocument === held
                }
                let outlineRow = (0..<controller.outline.numberOfRows).contains {
                    controller.outline.item(atRow: $0) as? TextDocument === held
                }
                print(
                    "Closed fixture retained: rowRemoved=\(rowRemoved) barrier=\(presenterDrained) "
                        + "managed=\(managed) presenter=\(registered) dataSourceRow=\(dataSourceRow) outlineRow=\(outlineRow) "
                        + "isClosed=\(held.isClosed) windowControllers=\(held.windowControllers.count) "
                        + "editorHasWindow=\(held.editor.window != nil) presenterOperations=\(held.presentedItemOperationQueue.operationCount)"
                )
            }
            if !presenterDrained { check(false, "the closed document's presenter callbacks drain") }
            check(rowRemoved, "a closed document leaves the list without Refresh")
            check(closedDocument == nil, "the list does not keep a closed document alive")
            // Refresh rebuilds the folder nodes, which is what re-reads the disk; expansion survives it.
            @MainActor func rootNode() throws -> WorkspaceBrowserNode {
                try require(
                    controller.outlineView(controller.outline, numberOfChildrenOfItem: folders) > 0,
                    "fixture: a saved root exists")
                return try requireValue(
                    controller.outlineView(controller.outline, child: 0, ofItem: folders) as? WorkspaceBrowserNode,
                    "fixture: the saved folder is listed")
            }
            @MainActor func names(_ node: WorkspaceBrowserNode) -> [String] {
                (0..<controller.outlineView(controller.outline, numberOfChildrenOfItem: node)).compactMap {
                    (controller.outlineView(controller.outline, child: $0, ofItem: node) as? WorkspaceBrowserNode)?
                        .entry.url.lastPathComponent
                }
            }
            let firstRoot = try rootNode()
            controller.outline.expandItem(firstRoot)
            let namesBefore = names(firstRoot)
            check(
                controller.outline.isItemExpanded(firstRoot) && namesBefore.contains("extra.txt")
                    && !namesBefore.contains("added-later.txt"), "fixture: the folder is expanded and listed")
            try Data("later".utf8).write(to: folder.appendingPathComponent("added-later.txt"))
            controller.refresh(nil)
            let secondRoot = try rootNode()
            check(
                secondRoot !== firstRoot && names(secondRoot).contains("added-later.txt"),
                "Refresh re-reads the folder from disk")
            check(controller.outline.isItemExpanded(secondRoot), "an expanded folder stays expanded across Refresh")
            check(
                controller.statusText.contains("Open documents:") && controller.statusText.contains("Saved folders:"),
                "Refresh still ends with the counts summary")
            try tagFilterChecks(controller, folder: folder, section: folders, root: secondRoot)
            controller.outline.collapseItem(folders)
            controller.outline.expandItem(folders)
            check(
                controller.outline.isItemExpanded(try rootNode()),
                "an expanded folder stays expanded when the Folders group is reopened")
            controller.outline.collapseItem(try rootNode())
            controller.refresh(nil)
            check(
                !controller.outline.isItemExpanded(try rootNode()), "a collapsed folder stays collapsed across Refresh")
            controller.outline.collapseItem(folders)
            controller.refresh(nil)
            check(
                !controller.outline.isItemExpanded(folders) && controller.outline.isItemExpanded(openFiles),
                "refresh preserves independently collapsed and expanded groups")
            let recentFiles = try requireValue(controller.recentFilesMenuItem().submenu, "fixture: recent files menu")
            controller.menuNeedsUpdate(recentFiles)
            check(
                recentFiles.delegate === controller && !recentFiles.items.isEmpty
                    && recentFiles.items.allSatisfy { $0.target === controller && $0.representedObject is URL },
                "recent native menu populated")
            let monitorItem = controller.menuItem(.monitor)
            check(
                controller.validateMenuItem(monitorItem) && monitorItem.state == .off
                    && monitorItem.title == "Monitor Current File",
                "DS-22 Monitor Current File validates unchecked while nothing is monitored")
            let latest = controller.store.state.recent
            rejects("an older browser cannot discard newer recent files") { try store.removeFolder(folder) }
            try controller.store.removeFolder(folder)
            let afterRemoval = WorkspaceBrowserStore(url: configuration)
            check(
                controller.store.state.folders.isEmpty && afterRemoval.state.folders.isEmpty
                    && afterRemoval.state.recent == latest && FileManager.default.fileExists(atPath: source.path),
                "remove folder preserves files")
            let corruptURL = root.appendingPathComponent("corrupt-state.json")
            let corruptBytes = Data("{invalid JSON, retain me".utf8)
            try corruptBytes.write(to: corruptURL)
            let corruptStore = WorkspaceBrowserStore(url: corruptURL)
            check(corruptStore.loadError != nil, "corrupt state reports load error")
            rejects("corrupt state cannot be silently replaced") { try corruptStore.noteRecent(source) }
            check(try Data(contentsOf: corruptURL) == corruptBytes, "corrupt state preserved after persistence attempt")
            let fresh = folder.appendingPathComponent("fresh.txt")
            try Data("fresh".utf8).write(to: fresh)
            let corruptController = WorkspaceBrowserController(storeURL: corruptURL, recordsSystemRecent: false)
            _ = try corruptController.open(fresh)
            check(
                try Data(contentsOf: corruptURL) == corruptBytes,
                "opening document preserves corrupt workspace evidence")
            let watched = try corruptController.open(fresh)
            // Document opens can outlast the settling window. Exercise both sides using the file's own timestamps.
            var freshStat = stat()
            try require(stat(fresh.path, &freshStat) == 0, "fixture: stat the monitored file")
            let lastWrite = Int64(max(freshStat.st_mtimespec.tv_sec, freshStat.st_ctimespec.tv_sec))
            let freshnessBoundary = lastWrite + FileSignature.settleSeconds
            let freshDigest = WorkspaceStore.fingerprint(Data("fresh".utf8))
            func openDescriptors() -> Int {
                (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
            }
            let descriptorsBefore = openDescriptors()
            let unsettled = DocumentMonitor.inspect(fresh, expected: freshDigest, now: freshnessBoundary)
            check(
                unsettled.status == .unchanged && unsettled.readFile && unsettled.sample == nil,
                "a file written a moment ago is read and leaves nothing to reuse")
            let firstLook = DocumentMonitor.inspect(fresh, expected: freshDigest, now: freshnessBoundary + 1)
            check(
                firstLook.status == .unchanged && firstLook.readFile && firstLook.sample?.digest == freshDigest,
                "the first inspection reads and hashes the file")
            let secondLook = DocumentMonitor.inspect(fresh, expected: freshDigest, known: firstLook.sample)
            check(
                secondLook.status == .unchanged && !secondLook.readFile && secondLook.sample == firstLook.sample,
                "an inspection of unchanged metadata does not read the file")
            let otherBaseline = DocumentMonitor.inspect(fresh, expected: "0", known: firstLook.sample)
            check(
                otherBaseline.status == .changed && !otherBaseline.readFile,
                "a new baseline is compared with the known digest without reading the file")
            let later = WorkspaceStore.currentSecond() + 60
            let inPlace = try FileHandle(forWritingTo: fresh)
            try inPlace.write(contentsOf: Data("FRESH".utf8))
            try inPlace.close()
            try require(
                utimensat(AT_FDCWD, fresh.path, [freshStat.st_atimespec, freshStat.st_mtimespec], 0) == 0,
                "fixture: put the modification time back")
            let sameSize = DocumentMonitor.inspect(fresh, expected: freshDigest, known: firstLook.sample, now: later)
            check(
                sameSize.status == .changed && sameSize.readFile,
                "a same-size rewrite with its modification time put back is read and reported as changed")
            try Data("fresh".utf8).write(to: fresh, options: .atomic)
            let replaced = DocumentMonitor.inspect(fresh, expected: freshDigest, known: firstLook.sample, now: later)
            check(
                replaced.status == .unchanged && replaced.readFile && replaced.sample != firstLook.sample,
                "an atomic replacement is read again even when its bytes are the same")
            try Data("other".utf8).write(to: fresh, options: .atomic)
            check(
                DocumentMonitor.inspect(fresh, expected: freshDigest, known: replaced.sample, now: later).status
                    == .changed, "an atomic replacement with other bytes is reported as changed")
            let big = folder.appendingPathComponent("big.log")
            try Data().write(to: big)
            try require(truncate(big.path, off_t(DocumentMonitor.maximumBytes) + 1) == 0, "fixture: sparse large file")
            let tooBig = DocumentMonitor.inspect(big, expected: freshDigest)
            check(
                tooBig.status
                    == .unavailable("The file is larger than 32 MiB, so its contents are not checked automatically.")
                    && !tooBig.readFile, "a file over the monitoring limit is reported without being read")
            try FileManager.default.removeItem(at: big)
            check(
                DocumentMonitor.inspect(big, expected: freshDigest, known: firstLook.sample).status == .missing,
                "a deleted file is reported missing")
            check(openDescriptors() == descriptorsBefore, "an inspection leaves no descriptor open")
            try Data("fresh".utf8).write(to: fresh)
            let monitor = DocumentMonitor()
            var published: [DocumentMonitorStatus] = []
            monitor.onStatus = { published.append($0) }
            try monitor.start(watched)
            @MainActor func waitFor(_ wanted: DocumentMonitorStatus, line: UInt = #line) {
                spinUntil("the document monitor to report \(wanted)", line: line) { monitor.status == wanted }
                check(monitor.status == wanted, "background monitor result", line: line)
            }
            waitFor(.unchanged)
            check(
                monitor.fileReads >= 1 && monitor.metadataOnlyPolls == 0,
                "the first polls of a just-written file read it")
            // The timestamps settle about three seconds after the write; from then on a poll is one fstat.
            spinUntil(timeout: 30, "a poll to be answered from metadata alone") {
                monitor.poll()
                return monitor.metadataOnlyPolls > 0
            }
            let readsOnceSettled = monitor.fileReads, quietPolls = monitor.metadataOnlyPolls
            spinUntil("three more polls") {
                monitor.poll()
                return monitor.metadataOnlyPolls >= quietPolls + 3
            }
            check(
                monitor.fileReads == readsOnceSettled && monitor.status == .unchanged,
                "an unchanged file is not read again by later polls")
            check(published == [.checking, .unchanged], "each status is published once, however many polls repeat it")
            // F87: a Save As that lands while a check is in flight is followed, not treated as a stop.
            let movedCopy = folder.appendingPathComponent("fresh-moved.txt")
            try Data("fresh".utf8).write(to: movedCopy)
            let completedBeforeMove = monitor.fileReads + monitor.metadataOnlyPolls
            monitor.poll()
            watched.fileURL = movedCopy
            spinUntil("the in-flight check and one more to complete") {
                monitor.poll()
                return monitor.fileReads + monitor.metadataOnlyPolls >= completedBeforeMove + 2
            }
            check(
                monitor.document === watched && monitor.status == .unchanged,
                "monitoring follows the document to its new file")
            watched.fileURL = fresh
            try Data("changed on disk".utf8).write(to: fresh)
            monitor.poll()
            waitFor(.changed)
            check(published == [.checking, .unchanged, .changed], "the change is published once")
            check(watched.editor.text == "fresh", "monitor never automatically reloads")
            watched.editor.replaceSelection("local edit")
            rejects("monitor cannot reload dirty document") {
                try monitor.reload(expectedRevision: watched.editor.revision)
            }
            check(watched.editor.text.contains("local edit"), "dirty monitor preserves edits")
            let staleRevision = watched.editor.revision
            watched.editor.replaceSelection("newer")
            rejects("monitor rejects stale explicit reload") { try monitor.reload(expectedRevision: staleRevision) }
            watched.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            watched.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            try monitor.reload(expectedRevision: watched.editor.revision)
            check(watched.editor.text == "changed on disk", "explicit clean monitor reload")
            try FileManager.default.removeItem(at: fresh)
            monitor.poll()
            waitFor(.missing)
            check(watched.editor.text == "changed on disk", "missing monitored file preserves text")
            monitor.stop()
            check(monitor.status == .stopped && monitor.document == nil, "monitor stops explicitly")
            // F117: a poll in flight must not own the document, or its last reference could be
            // dropped on the worker thread. AppKit lets go of a closed document only after a turn
            // of the main run loop, so the file is large: the read is then still going on, and
            // the poll's completion still to come, when the document is looked for. A poll that
            // owned its document could never be seen in that state; one that does not might, under
            // load, finish first, so a few attempts are allowed.
            let polled = folder.appendingPathComponent("polled.bin")
            try Data(repeating: 0x61, count: 30 * 1024 * 1024).write(to: polled)
            var releasedDuringPoll = false, stoppedAfterRelease = true
            for _ in 0..<5 where !releasedDuringPoll {
                weak var polledDocument: TextDocument?
                let dropped = DocumentMonitor()
                try autoreleasepool {
                    let document = TextDocument()
                    document.fileURL = polled
                    document.makeWindowControllers()
                    polledDocument = document
                    try dropped.start(document)
                    try require(dropped.status == .checking && dropped.document === document, "the monitor is polling")
                    // Setting fileURL registers the document as a file presenter; close() ends that.
                    document.close()
                }
                let turns = Date().addingTimeInterval(10)
                while polledDocument != nil && dropped.status == .checking && Date() < turns {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.001))
                }
                releasedDuringPoll = polledDocument == nil && dropped.status == .checking
                spinUntil("the monitor of a released document to stop") { dropped.status == .stopped }
                stoppedAfterRelease = stoppedAfterRelease && dropped.status == .stopped && dropped.document == nil
            }
            check(releasedDuringPoll, "F117 a poll in flight does not keep its document alive")
            check(stoppedAfterRelease, "F117 a monitor whose document was released stops at the next result")
            // The worker also must not own the monitor itself. Its only strong owner is
            // main-owned; deinit invalidates the timer synchronously on this same thread.
            let disposableDocument = TextDocument()
            disposableDocument.fileURL = polled
            disposableDocument.makeWindowControllers()
            weak var releasedMonitor: DocumentMonitor?
            try autoreleasepool {
                let disposableMonitor = DocumentMonitor()
                releasedMonitor = disposableMonitor
                try disposableMonitor.start(disposableDocument)
                try require(disposableMonitor.status == .checking, "fixture: disposable monitor started a poll")
            }
            check(releasedMonitor == nil, "F316 an in-flight inspection does not retain its main-owned monitor")
            disposableDocument.close()
            let app = AppDelegate()
            let previousServices = EditorServices.current
            app.installEditorServices()
            defer { EditorServices.current = previousServices }
            let python = folder.appendingPathComponent("extension-only.py")
            try Data("value = 1".utf8).write(to: python)
            let detected = try controller.open(python)
            check(
                detected.languageIdentifier == "python",
                "workspace filename assigned before extension language detection")
            // G373: a language chosen by hand survives Reload and Revert; only the first load detects.
            // Every run's colour, font and traits. Two languages can share one keyword colour, so the
            // first colour alone does not tell them apart.
            @MainActor func styling(_ editor: TTEditor) -> NSAttributedString {
                editor.attributedText(forSelection: false)
            }
            let scriptURL = folder.appendingPathComponent("manual-choice.py")
            try Data("return 42;".utf8).write(to: scriptURL)
            let manual = try controller.open(scriptURL)
            let manualReference = TTEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200)),
                pythonReference = TTEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            manualReference.text = "return 42;"
            pythonReference.text = "return 42;"
            check(
                manual.languageIdentifier == "python"
                    && app.languages.apply(identifier: "javascript", to: manual.editor)
                    && app.languages.apply(identifier: "javascript", to: manualReference)
                    && app.languages.apply(identifier: "python", to: pythonReference),
                "fixture: a Python file is switched to JavaScript by hand")
            manual.noteAppliedLanguage("javascript")
            check(
                styling(manualReference).length == 10 && styling(manualReference) != styling(pythonReference),
                "fixture: the two languages colour the sample differently")
            try manual.reload(using: .utf8)
            check(
                manual.languageIdentifier == "javascript" && manual.editor.text == "return 42;"
                    && styling(manual.editor) == styling(manualReference),
                "Reload with an encoding keeps the manually chosen language and its styling")
            try manual.revert(toContentsOf: scriptURL, ofType: "Plain Text")
            check(
                manual.languageIdentifier == "javascript" && styling(manual.editor) == styling(manualReference),
                "Revert keeps the manually chosen language and its styling")
            let untouched = try controller.open(python)
            try untouched.reload(using: .utf8)
            check(untouched.languageIdentifier == "python", "a detected language is kept across Reload as well")
            manual.close()
            let sessionText = "return 42;"
            let snapshot = SessionDocument(
                id: UUID(), originalURL: nil, text: sessionText, format: FileFormat(), isDirty: true,
                selection: SessionSelection(anchorByte: 0, caretByte: 0), bookmarks: [], language: "javascript",
                originalSHA256: nil)
            let restored = try WorkspaceController().restore(
                WorkspaceSession(
                    id: UUID(), name: "Language restoration", documents: [snapshot], activeDocumentID: snapshot.id))[0]
            let expected = TTEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            expected.text = sessionText
            check(
                app.languages.apply(identifier: "javascript", to: expected),
                "expected mapped JavaScript profile applies")
            let actualColor =
                restored.editor.attributedText(forSelection: false).attribute(
                    .foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            let expectedColor =
                expected.attributedText(forSelection: false).attribute(.foregroundColor, at: 0, effectiveRange: nil)
                as? NSColor
            check(
                restored.languageIdentifier == "javascript" && actualColor == expectedColor,
                "session uses mapped lexer and configured keyword styling")
            // F22: the comparison above is not trivially equal; the keyword is not plain text.
            let plain = TTEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            plain.text = sessionText
            check(
                app.languages.apply(identifier: LanguageProfile.plainTextID, to: plain) && actualColor != nil
                    && actualColor
                        != plain.attributedText(forSelection: false).attribute(
                            .foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                    && restored.editor.attributedText(forSelection: false)
                        == expected.attributedText(forSelection: false),
                "the restored JavaScript keyword is styled apart from plain text")
            check(
                restored.editor.text == sessionText && restored.isDocumentEdited,
                "session language restore preserves unsaved text")
            var missing = snapshot
            missing.language = "missing-profile"
            let fallback = try WorkspaceController().restore(
                WorkspaceSession(id: UUID(), name: "Unavailable language", documents: [missing], activeDocumentID: nil))[
                    0]
            check(
                fallback.languageIdentifier == LanguageProfile.plainTextID && fallback.editor.text == sessionText,
                "unknown session language safely falls back to plain text")
            // F96: one plain-text identifier. Sessions written before it existed say "null" or nothing.
            var legacy = snapshot
            for automatic in [true, false] {
                var saved = snapshot
                saved.language = LanguageProfile.plainTextID
                saved.originalURL = folder.appendingPathComponent("example.kt")
                saved.text = "val count = 12"
                saved.structureChoice = .init(usesFilename: automatic, filename: nil)
                let workspace = WorkspaceController()
                let reopened = try workspace.restore(
                    WorkspaceSession(id: UUID(), name: "Structure choice", documents: [saved], activeDocumentID: nil))[
                        0]
                if automatic {
                    _ = spinUntil(
                        "a saved automatic choice recognizes Kotlin in the restored snapshot",
                        { reopened.structureMap != nil })
                } else {
                    check(reopened.structureMap == nil, "a saved explicit Plain Text choice suppresses structure")
                }
                let again = try workspace.capture(name: "Restored structure choice")
                let recaptured = again.documents.first(where: { $0.id == reopened.recoveryID })
                check(
                    recaptured?.structureChoice == .init(usesFilename: automatic, filename: "example.kt"),
                    "resaving the untitled snapshot preserves its filename and automatic choice")
                check(
                    reopened.fileURL == nil && reopened.editor.text == saved.text,
                    "structure restoration keeps the snapshot unsaved and intact")
                reopened.close()
            }
            legacy.originalURL = folder.appendingPathComponent("older.kt")
            legacy.structureChoice = nil
            for stored in [LanguageProfile.plainTextID, "null", nil] as [String?] {
                legacy.language = stored
                let plain = try WorkspaceController().restore(
                    WorkspaceSession(id: UUID(), name: "Legacy plain", documents: [legacy], activeDocumentID: nil))[0]
                check(
                    plain.languageIdentifier == LanguageProfile.plainTextID && plain.structureMap == nil
                        && !plain.savedStructureChoice.usesFilename
                        && app.languages.profile(identifier: plain.languageIdentifier)?.lexer == "null"
                        && (plain.windowControllers.first as? EditorWindowController)?.status.stringValue.contains(
                            "unavailable") == false
                        && plain.editor.text == sessionText,
                    "a session that stored \(stored ?? "no language") restores as the Plain Text profile")
            }
            check(
                TextDocument().languageIdentifier == LanguageProfile.plainTextID
                    && app.languages.profile(identifier: TextDocument().languageIdentifier)?.title != nil,
                "a new document's language is a real profile, so style and function commands accept it")
            // F87: the monitor has its own label; neither message replaces the other.
            let labelled = folder.appendingPathComponent("labelled.txt")
            try Data("labelled".utf8).write(to: labelled)
            let labelledDocument = try controller.open(labelled)
            try controller.monitor.start(labelledDocument)
            spinUntil("the browser's monitor to report unchanged") { controller.monitor.status == .unchanged }
            check(
                controller.monitorStatusText == DocumentMonitorStatus.unchanged.message,
                "the monitor reports on its own label")
            try Data("labelled, changed".utf8).write(to: labelled)
            spinUntil("the browser's monitor to report changed") {
                controller.monitor.poll()
                return controller.monitor.status == .changed
            }
            controller.refresh(nil)
            let summary = controller.statusText
            check(
                controller.monitorStatusText == DocumentMonitorStatus.changed.message
                    && summary.contains("Open documents:"), "Refresh does not erase the monitor's changed notice")
            let completedPolls = controller.monitor.fileReads + controller.monitor.metadataOnlyPolls
            spinUntil("one more monitor poll to complete") {
                controller.monitor.poll()
                return controller.monitor.fileReads + controller.monitor.metadataOnlyPolls > completedPolls
            }
            check(
                controller.statusText == summary
                    && controller.monitorStatusText == DocumentMonitorStatus.changed.message,
                "a monitor poll does not replace the status line")
            controller.monitor.stop()
            check(
                controller.monitorStatusText == DocumentMonitorStatus.stopped.message
                    && controller.statusText == summary,
                "stopping the monitor is reported on its own label")
            // F138: the originals are inspected off the main thread behind a modal that ends itself.
            let checkedSnapshot = SessionDocument(
                id: UUID(), originalURL: labelled, text: "labelled", format: FileFormat(), isDirty: false,
                selection: SessionSelection(anchorByte: 0, caretByte: 0), bookmarks: [], language: nil,
                originalSHA256: WorkspaceStore.fingerprint(Data("labelled, changed".utf8)))
            var absent = checkedSnapshot
            absent.id = UUID()
            absent.originalURL = folder.appendingPathComponent("never-existed.txt")
            let checkedSession = WorkspaceSession(
                id: UUID(), name: "Checked", documents: [checkedSnapshot, absent], activeDocumentID: nil)
            check(
                WorkspaceController.checkOriginals(of: checkedSession)?.map(\.status) == [.unchanged, .missing],
                "Check Originals returns each original's status from the background inspection")
            // Hold enough bounded inspection work for the real Cancel action to interrupt it.
            // Repeated references are inert session data, all pointing at our owned fixture.
            let cancellableSession = WorkspaceSession(
                id: UUID(), name: "Cancelled native inspection",
                documents: (0..<1000).map { _ in
                    SessionDocument(
                        id: UUID(), originalURL: polled, text: "", format: FileFormat(), isDirty: false,
                        selection: SessionSelection(anchorByte: 0, caretByte: 0),
                        originalSHA256: String(repeating: "0", count: 64))
                })
            let cancelState = SessionCancelState(), cancelDeadline = Date().addingTimeInterval(3)
            let cancelTimer = Timer(timeInterval: 0.001, repeats: true) { _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated {
                    if Date() > cancelDeadline {
                        cancelState.timedOut = true
                        NSApp.abortModal()
                        return
                    }
                    guard !cancelState.pressed else { return }
                    guard let content = NSApp.modalWindow?.contentView,
                        let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                            $0.title == "Cancel"
                        })
                    else { return }
                    cancelState.pressed = true
                    button.performClick(nil)
                }
            }
            RunLoop.main.add(cancelTimer, forMode: .modalPanel)
            let cancelledInspection = WorkspaceController.checkOriginals(of: cancellableSession)
            cancelTimer.invalidate()
            check(
                cancelState.pressed && !cancelState.timedOut && cancelledInspection == nil && NSApp.modalWindow == nil,
                "F316 actual Check Originals Cancel returns no partial result and closes its modal")
            check(listed() > 0, "fixture: the sidebar lists documents before it is hidden")
            controller.show(nil)
            check(!controller.isShown && sidebarHost.sidebarSplit.sidebar == nil, "the same command hides the sidebar")
            check(listed() == 0, "a hidden sidebar holds no documents")
            try workspaceSymbolChecks(in: root)
            try quickOpenChecks(in: root)
            try ExternalFileObservationChecks.run(in: root)
            try ExternalFilePolicyChecks.run(in: root)
            try ExternalFileWatchChecks.run(in: root)
            try ConflictQueueChecks.run(in: root)
            Checks.summary { "WorkspaceBrowserChecks: \(Checks.count) assertions passed" }
        }
    }
}
