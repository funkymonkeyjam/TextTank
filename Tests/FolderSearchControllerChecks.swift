@testable import TextTankCore
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch
@main struct FolderSearchControllerChecks {
    @MainActor static func everyView(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { everyView($0) } }
    @MainActor static func action(_ controller: FolderSearchController, _ title: String) throws -> NSMenuItem {
        let menu = try requireValue(controller.savedSearches.menu, "Saved Searches menu")
        controller.menuNeedsUpdate(menu)
        return try requireValue(menu.item(withTitle: title), "saved search action")
    }
    @MainActor static func dispatch(_ item: NSMenuItem) throws {
        let selector = try requireValue(item.action, "saved search selector")
        try require(
            item.isEnabled && NSApp.sendAction(selector, to: item.target, from: item),
            "dispatch saved search action")
    }
    @MainActor static func saveSearch(_ author: FolderSearchController, as title: String) async throws {
        let window = try requireValue(author.window, "saved search host")
        try dispatch(action(author, "Save Current Search…"))
        await waitUntil("name sheet") { window.attachedSheet != nil }
        let content = try requireValue(window.attachedSheet?.contentView, "name sheet content")
        let field = try requireValue(
            everyView(content).compactMap { $0 as? NSTextField }.first(where: { $0.isEditable }), "search name field")
        field.stringValue = title
        let save = try requireValue(
            everyView(content).compactMap { $0 as? NSButton }.first(where: { $0.title == "Save" }), "Save button")
        save.performClick(nil)
        await waitUntil("name sheet dismissed") { window.attachedSheet == nil }
    }

    @MainActor static func namedSearchRoundTrip(in root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefs = root.appendingPathComponent("FolderSearchPreferences.json")
        let a = root.appendingPathComponent("First"), b = root.appendingPathComponent("Second")
        for dir in [a, b] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("TODO-1".utf8).write(to: a.appendingPathComponent("old.md"))
        let author = FolderSearchController(preferencesURL: prefs)
        let window = try requireValue(author.window, "saved search window")
        author.workspaceRoots = { [a] }
        author.queryField.stringValue = #"TODO-\d+"#
        author.replacementField.stringValue = "private draft replacement"
        author.scope.selectItem(at: 1)
        author.mode.selectItem(at: SearchOptions.Mode.regularExpression.rawValue)
        author.caseButton.state = .on
        author.wordButton.state = .on
        author.dotButton.state = .on
        author.hiddenButton.state = .on
        author.recursiveButton.state = .off
        author.filterField.stringValue = "*.md"
        author.extensionField.stringValue = "md"
        author.showSearch(nil)
        try await saveSearch(author, as: "Project TODOs")
        let store = NamedFolderSearchStore(url: AppStorage.url(.namedFolderSearches, under: root))
        await waitUntil("search stored") { (try? store.read().searches.count) == 1 }
        let entry = try requireValue(try store.read().searches.first, "saved definition")
        check(
            entry.name == "Project TODOs" && entry.settings.options.replacement.isEmpty && entry.settings.folder == nil
                && author.lastOutcome == nil,
            "saving records the definition without running it or keeping replacement text")
        author.workspaceSearches = [entry]
        author.queryField.stringValue = "other"
        let load = try requireValue(
            try action(author, "Load Workspace Search").submenu?.items.first, "workspace search")
        try dispatch(load)
        check(
            author.queryField.stringValue == entry.settings.options.query && author.lastOutcome == nil
                && !author.isSearching && author.replacementField.stringValue == "private draft replacement",
            "workspace search loads only after selection and never runs")
        author.workspaceSearches = []
        author.queryField.stringValue = "untouched"
        try dispatch(load)
        check(author.queryField.stringValue == "untouched", "retired workspace menu cannot load a definition")
        window.close()
        let reopened = FolderSearchController(preferencesURL: prefs)
        defer { reopened.window?.close() }
        reopened.workspaceRoots = { [b] }
        reopened.queryField.stringValue = "other"
        reopened.caseButton.state = .off
        reopened.mode.selectItem(at: 0)
        reopened.filterField.stringValue = "*.txt"
        reopened.replacementField.stringValue = "keep my draft"
        try Data("TODO-2 todo-3".utf8).write(to: b.appendingPathComponent("new.md"))
        try Data("TODO-4".utf8).write(to: b.appendingPathComponent("skip.txt"))
        try dispatch(action(reopened, "Project TODOs"))
        await waitUntil("saved workspace search completes") { !reopened.isSearching }
        let fileColumn = try requireValue(
            reopened.table.tableColumns.first(where: { $0.identifier.rawValue == "file" }), "file column")
        let rows = reopened.numberOfRows(in: reopened.table)
        let resultPath = reopened.tableView(reopened.table, objectValueFor: fileColumn, row: 0) as? String
        let expectedPath = TextDocument.canonicalDiskURL(b.appendingPathComponent("new.md"))
        check(
            rows == 1 && resultPath.map { TextDocument.canonicalDiskURL(URL(fileURLWithPath: $0)) } == expectedPath,
            "a fresh controller searches the current workspace with the saved filters (\(rows) rows, \(resultPath ?? "no path"))"
        )
        check(
            reopened.queryField.stringValue == #"TODO-\d+"# && reopened.caseButton.state == .on
                && reopened.wordButton.state == .on && reopened.dotButton.state == .on
                && reopened.recursiveButton.state == .off
                && reopened.hiddenButton.state == .on && reopened.replacementField.stringValue == "keep my draft",
            "a named run restores matching options and leaves the replacement field alone")
        var delayed: ((NSDocument?, Error?) -> Void)?
        let priorOpen = reopened.openResultDocument
        reopened.openResultDocument = { _, completion in delayed = completion }
        reopened.activateResult(row: 0)
        reopened.workspaceSearches = [entry]
        try dispatch(requireValue(try action(reopened, "Load Workspace Search").submenu?.items.first, "load again"))
        let message = reopened.status.stringValue
        let callback = try requireValue(delayed, "previous result pending")
        callback(nil, FormFailure.changed)
        await Task.yield()
        check(
            reopened.lastOutcome == nil && reopened.status.stringValue == message
                && reopened.numberOfRows(in: reopened.table) == 0,
            "retired results cannot overwrite workspace search feedback")
        reopened.openResultDocument = priorOpen
        reopened.workspaceSearches = []
        try Data("TODO-2 TODO-3".utf8).write(to: b.appendingPathComponent("new.md"))
        try dispatch(action(reopened, "Project TODOs"))
        await waitUntil("named search sees a later edit") { !reopened.isSearching }
        check(reopened.numberOfRows(in: reopened.table) == 2, "rerunning reads changed files")
        reopened.workspaceRoots = { [] }
        try dispatch(action(reopened, "Project TODOs"))
        check(
            reopened.lastOutcome == .needsInput && reopened.numberOfRows(in: reopened.table) == 0,
            "an empty workspace clears the previous matches")
        var fixed = entry.settings
        fixed.workspaceScope = false
        fixed.folder = a
        try store.add(name: "One folder", settings: fixed)
        try dispatch(action(reopened, "One folder"))
        await waitUntil("chosen folder search") { !reopened.isSearching }
        check(
            reopened.numberOfRows(in: reopened.table) == 1 && reopened.folderLabel.stringValue == a.path,
            "a chosen-folder search keeps its explicit folder")
        do {
            try store.add(name: " Project TODOs ", settings: fixed)
            check(false, "duplicate name refused")
        } catch {
            let count = try store.read().searches.count
            check(count == 2, "a duplicate leaves both original definitions intact")
        }
        reopened.showSearch(nil)
        let deleteMenu = try requireValue(
            try action(reopened, "Delete Saved Search").submenu, "delete saved search menu")
        let remove = try requireValue(deleteMenu.item(withTitle: entry.name), "delete the named search")
        try dispatch(remove)
        let parent = try requireValue(reopened.window, "saved search window")
        await waitUntil("delete confirmation") { parent.attachedSheet != nil }
        let confirmation = try requireValue(parent.attachedSheet?.contentView, "delete confirmation content")
        let deleteButton = try requireValue(
            everyView(confirmation).compactMap { $0 as? NSButton }.first(where: { $0.title == "Delete Search" }),
            "Delete Search button")
        deleteButton.performClick(nil)
        await waitUntil("named search removed") { (try? store.read().searches.count) == 1 }
        let remaining = try store.read().searches.map(\.name)
        check(remaining == ["One folder"], "deleting through Saved Searches preserves its neighbours")
        let corrupt = Data("broken library".utf8)
        try corrupt.write(to: store.url)
        do {
            try store.add(name: "Another", settings: fixed)
            check(false, "unreadable library refuses writes")
        } catch {
            let kept = try Data(contentsOf: store.url)
            check(kept == corrupt, "an unreadable library survives a failed save byte for byte")
        }
    }

    @MainActor static func shortcutSearchChecks(in root: URL) async throws {
        let fixed = root.appendingPathComponent("fixed"), workspace = root.appendingPathComponent("workspace")
        for folder in [fixed, workspace] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let file = fixed.appendingPathComponent("a.txt"), bytes = Data("雪 雪\r\n雪".utf8)
        try bytes.write(to: file)
        try bytes.write(to: fixed.appendingPathComponent("excluded.md"))
        let other = workspace.appendingPathComponent("b.txt")
        try Data("雪".utf8).write(to: other)
        let store = NamedFolderSearchStore(url: AppStorage.url(.namedFolderSearches, under: root))
        let settings = FolderSearchSettings(folder: fixed, filters: "*.txt", options: SearchOptions(query: "雪"))
        try store.add(name: "Fixed", settings: settings)
        var current = settings
        current.workspaceScope = true
        try store.add(name: "Current", settings: current)
        let entries = try store.read().searches
        let saved = try requireValue(entries.first { $0.name == "Fixed" }, "056 fixed definition")
        let live = try requireValue(entries.first { $0.name == "Current" }, "056 workspace definition")
        var picker = NamedFolderSearchLibrary()
        picker.searches = (1...60).map { NamedFolderSearch(id: UUID(), name: "Fixed \($0)", settings: settings) }
        picker.searches.append(saved)
        let names = picker.matchingNames("fixed")
        check(
            names.count == 50 && names.first?.id == saved.id && picker.matchingNames(" ").isEmpty,
            "056 exact typed name precedes partial matches and blank input suggests nothing")
        let panel = FolderSearchController(preferencesURL: root.appendingPathComponent("preferences.json"))
        defer { panel.window?.close() }
        panel.workspaceRoots = { [workspace] }
        panel.replacementField.stringValue = "retain my draft"
        var confirmations = 0
        panel.confirmReplacement = { _ in
            confirmations += 1
            return false
        }
        let start = ContinuousClock.now
        let count = try await panel.runShortcutSearch(id: saved.id, returnCount: true)
        print("056 fixed search including panel presentation", start.duration(to: .now))
        check(
            count == 3 && panel.window?.isVisible == true && panel.numberOfRows(in: panel.table) == 3
                && panel.folderLabel.stringValue == fixed.path,
            "056 counts occurrences and honors intentional exclusions")
        check(
            !FileManager.default.fileExists(atPath: root.appendingPathComponent("preferences.json").path),
            "056 shortcut does not persist private replacement text")
        check(
            panel.queryField.currentEditor() === panel.window?.firstResponder
                && panel.queryField.currentEditor() != nil,
            "056 query retains keyboard focus")
        panel.window?.close()
        check(
            !FileManager.default.fileExists(atPath: root.appendingPathComponent("preferences.json").path),
            "056 closing untouched results keeps preferences private")
        panel.showSearch(nil)
        panel.window?.close()
        check(
            !FileManager.default.fileExists(atPath: root.appendingPathComponent("preferences.json").path),
            "056 reopening and closing untouched results still keeps preferences private")
        let cancelledAtOutput = Task { @MainActor in
            // Switch scope so the completed result can be distinguished from the previous one.
            return try await panel.runShortcutSearch(id: live.id, returnCount: true) {
                if panel.lastOutcome != nil && panel.numberOfRows(in: panel.table) == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return true
            }
        }
        do {
            _ = try await cancelledAtOutput.value
            check(false, "056 cancellation at final validation cannot release a count")
        } catch is CancellationError {
            check(true, "056 cancellation at final validation cannot release a count")
        }
        let hidden = try await panel.runShortcutSearch(id: live.id, returnCount: false)
        check(
            hidden == nil && panel.numberOfRows(in: panel.table) == 1, "056 workspace results without count disclosure")
        try Data("different".utf8).write(to: other)
        let zero = try await panel.runShortcutSearch(id: live.id, returnCount: true)
        check(zero == 0 && panel.numberOfRows(in: panel.table) == 0, "056 complete zero is distinct from no output")

        @MainActor func rejected(_ id: UUID, count: Bool = true, _ label: String) async {
            do {
                _ = try await panel.runShortcutSearch(id: id, returnCount: count)
                check(false, label)
            } catch { check(!error.localizedDescription.isEmpty, label) }
        }
        panel.extensionField.stringValue = String(repeating: "x", count: 4097)
        await rejected(saved.id, "056 invalid prior criteria cannot be overwritten")
        check(panel.extensionField.stringValue.utf8.count == 4097, "056 invalid prior criteria stay intact")
        panel.extensionField.stringValue = ""
        panel.workspaceRoots = { [] }
        await rejected(live.id, "056 an empty workspace cannot report zero")
        panel.workspaceRoots = { [workspace] }
        panel.requireResident = { url in
            if url.lastPathComponent == "a.txt" { throw FileResidency.Failure.onlineOnly }
            try FileResidency.requireLocal(url)
        }
        await rejected(saved.id, "056 incomplete disk coverage cannot return a count")
        check(!panel.showSkipped.isHidden, "056 partial search keeps visible online-only feedback")
        await rejected(saved.id, count: false, "056 partial coverage still fails with output disabled")

        final class ReadGate: @unchecked Sendable {
            private let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            func hold(_ url: URL) throws {
                if url.lastPathComponent == "a.txt" {
                    entered.signal()
                    if release.wait(timeout: .now() + 15) == .timedOut { throw FormFailure.busy }
                }
                try FileResidency.requireLocal(url)
            }
            var reached: Bool { entered.wait(timeout: .now()) == .success }
            func open() { release.signal() }
        }
        @MainActor func interrupted(_ label: String, change: @MainActor (Task<Int?, Error>) async throws -> Void)
            async throws
        {
            let gate = ReadGate()
            panel.requireResident = { try gate.hold($0) }
            let request = Task { @MainActor in try await panel.runShortcutSearch(id: saved.id, returnCount: true) }
            defer { gate.open() }
            await waitUntil("056 worker reading a synthetic file") { gate.reached }
            panel.requireResident = { try FileResidency.requireLocal($0) }
            try await change(request)
            gate.open()
            do {
                _ = try await request.value
                check(false, label)
            } catch { check(true, label) }
        }
        try await interrupted("056 cancellation withholds counts") { request in
            await rejected(live.id, "056 busy controller refuses a second shortcut")
            check(
                panel.isSearching && panel.folderLabel.stringValue == fixed.path,
                "056 busy refusal keeps the original scope")
            request.cancel()
        }
        await waitUntil("056 cancelled worker finishes") { !panel.isSearching }
        try await interrupted("056 an older invocation cannot claim a successor") { request in
            panel.queryField.stringValue = "absent"
            let search = try requireValue(panel.queryField.action, "056 Return action")
            try require(
                NSApp.sendAction(search, to: panel.queryField.target, from: panel.queryField),
                "056 Return starts successor")
            request.cancel()
        }
        await waitUntil("056 successor finishes") { !panel.isSearching }
        check(
            panel.lastOutcome
                == .searched(matches: 0, filesSearched: 1, skipped: 1, cancelled: false, limitReached: false),
            "056 cancellation never stops the succeeding Return search")
        try await interrupted("056 changed query cannot export an earlier total") { _ in
            panel.queryField.stringValue = "different"
        }
        try await interrupted("056 a revised saved definition invalidates an in-flight result") { _ in
            var changed = saved.settings
            changed.options.query = "changed"
            try store.update(saved, settings: changed)
        }
        try store.remove(saved.id)
        try store.add(name: saved.name, settings: settings)
        panel.workspaceSearches = [saved]
        await rejected(saved.id, "056 neither same-name replacement nor workspace snapshot revives a deleted UUID")
        check(
            try Data(contentsOf: file) == bytes && Data(contentsOf: other) == Data("different".utf8)
                && confirmations == 0 && panel.replacementField.stringValue == "retain my draft",
            "056 preserves disk and the separate replacement draft")
    }

    @MainActor private struct FilterSheet {
        let window: NSWindow
        let folder, tag: NSTextField
        let language, open: NSPopUpButton
        let dateEnabled, clear, cancel, apply: NSButton
        let since: NSDatePicker
        let removals: [NSButton]
        let status: NSTextField

        init(_ parent: NSWindow) async throws {
            await waitUntil("047 filter sheet") { parent.attachedSheet?.identifier?.rawValue == "tokens.sheet" }
            window = try requireValue(parent.attachedSheet, "047 filter sheet")
            let views = FolderSearchControllerChecks.everyView(
                try requireValue(window.contentView, "047 sheet content"))
            func item<T: NSView>(_ id: String) throws -> T {
                try requireValue(views.first { $0.identifier?.rawValue == "tokens." + id } as? T, "047 " + id)
            }
            folder = try item("folder")
            tag = try item("tag")
            language = try item("language")
            open = try item("open")
            dateEnabled = try item("dateEnabled")
            since = try item("modifiedSince")
            clear = try item("clear")
            cancel = try item("cancel")
            apply = try item("apply")
            status = try item("status")
            removals = try ["folder", "language", "tag", "open", "modifiedSince"].map { try item("remove." + $0) }
            check(
                folder.currentEditor() != nil && window.firstResponder === folder.currentEditor(),
                "047 initial folder focus")
        }

        func key(_ code: UInt16, _ chars: String) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
                ),
                "047 keyboard event")
        }

        func choose(_ popup: NSPopUpButton, _ index: Int) throws {
            try require(popup.itemArray.indices.contains(index), "047 filter choice available")
            popup.selectItem(at: index)
            try require(popup.sendAction(popup.action, to: popup.target), "047 filter choice dispatched")
        }

        func inspect() throws {
            let fields: [NSView] = [folder, language, tag, open, dateEnabled, since, clear, cancel, apply]
            let controls = fields + removals
            check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "047 spoken control names")
            check(Set(removals.compactMap { $0.accessibilityLabel() }).count == 5, "047 distinct removal names")
            window.setContentSize(window.contentMinSize)
            window.contentView?.layoutSubtreeIfNeeded()
            check(
                controls.allSatisfy { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty },
                "047 all controls visible at minimum size")
            try recordReviewAppearances(window, as: "047-filters")
        }
    }

    @MainActor static func fileFilterChecks(in root: URL) async throws {
        let files = root.appendingPathComponent("workspace")
        let tag = "Café, North", folder = "Notes/2026", profile = "markdown"
        let today = Calendar.current.startOfDay(for: Date())
        try FileManager.default.createDirectory(
            at: files.appendingPathComponent(folder), withIntermediateDirectories: true)
        // One positive and one near miss per filter. Every file contains the same literal text on disk.
        let names = ["closed.md", "open.md", "old.md", "plain.txt", "untagged.md", "outside.md"]
        for name in names {
            var url = files.appendingPathComponent(name == "outside.md" ? name : folder + "/" + name)
            try Data("needle".utf8).write(to: url, options: .withoutOverwriting)
            if name != "untagged.md" {
                var values = URLResourceValues()
                values.tagNames = [tag]
                try url.setResourceValues(values)
            }
            if name == "old.md" {
                try FileManager.default.setAttributes(
                    [.modificationDate: today.addingTimeInterval(-60)], ofItemAtPath: url.path)
            }
        }
        let catalog = LanguageCatalog(
            sourceCommit: "047", sourceHashes: [:], limitations: [],
            profiles: [
                LanguageProfile(
                    id: profile, title: "Markdown", lexer: profile, extensions: ["md"],
                    keywordLists: [:], referenceKeywordClasses: [:], properties: [:], styles: [])
            ])
        func path(_ name: String) -> URL {
            TextDocument.canonicalDiskURL(files.appendingPathComponent(folder + "/" + name))
        }
        let openPath = Data(path("open.md").path.utf8)
        let controller = FolderSearchController(
            preferencesURL: root.appendingPathComponent("FolderSearchPreferences.json"))
        let window = try requireValue(controller.window, "047 search host")
        defer { window.close() }
        controller.workspaceRoots = { [files] }
        controller.filterCatalog = { catalog }
        controller.openFilePaths = { [openPath] }
        controller.scope.selectItem(at: 1)
        controller.recursiveButton.state = .on
        controller.queryField.stringValue = "needle"
        controller.replacementField.stringValue = "private draft"
        controller.filterField.stringValue = "*.md *.txt"
        controller.showSearch(nil)
        let buttons = everyView(try requireValue(window.contentView, "047 controls")).compactMap { $0 as? NSButton }
        let edit = try requireValue(buttons.first { $0.identifier?.rawValue == "tokens.edit" }, "047 edit filters")
        let replace = try requireValue(buttons.first { $0.title == "Replace Matched Files…" }, "047 replace")
        let preview = try requireValue(
            buttons.first { $0.action == #selector(FolderSearchController.previewFolderPatch(_:)) }, "047 preview")
        let export = try requireValue(
            buttons.first { $0.action == #selector(FolderSearchController.exportFolderPatch(_:)) }, "047 export")
        let column = try requireValue(
            controller.table.tableColumns.first { $0.identifier.rawValue == "file" }, "047 file column")
        func search() async throws {
            let field = controller.queryField
            try require(field.sendAction(field.action, to: field.target), "047 search dispatched")
            await waitUntil("047 search complete") { !controller.isSearching }
        }
        func verifyOnly(_ name: String) throws {
            try require(controller.numberOfRows(in: controller.table) == 1, "047 one match for " + name)
            let result = try requireValue(
                controller.tableView(controller.table, objectValueFor: column, row: 0) as? String, "047 result")
            check(TextDocument.canonicalDiskURL(URL(fileURLWithPath: result)) == path(name), "047 exact result " + name)
        }
        func retired() -> Bool {
            !controller.isSearching && controller.lastOutcome == nil
                && controller.numberOfRows(in: controller.table) == 0
                && controller.details.string.isEmpty && !replace.isEnabled && !preview.isEnabled && !export.isEnabled
        }
        try await search()
        try require(
            controller.numberOfRows(in: controller.table) == names.count && preview.isEnabled, "047 unfiltered search")
        preview.performClick(nil)
        await waitUntil("047 patch ready") { !controller.isSearching }
        try require(export.isEnabled && replace.isEnabled, "047 initial patch can be exported")
        edit.performClick(nil)
        let draft = try await FilterSheet(window)
        draft.window.sendEvent(try draft.key(48, "\t"))
        check(draft.window.firstResponder === draft.language, "047 Tab skips inactive folder removal")
        try draft.choose(draft.open, 1)
        try require(
            draft.cancel.keyEquivalent == "\u{1b}" && draft.window.performKeyEquivalent(with: draft.key(53, "\u{1b}")),
            "047 Escape cancels the draft")
        await waitUntil("047 cancelled sheet returns focus") {
            window.attachedSheet == nil && window.firstResponder === edit
        }
        check(
            export.isEnabled && replace.isEnabled && controller.numberOfRows(in: controller.table) == names.count,
            "047 Cancel keeps the reviewed results and patch")

        edit.performClick(nil)
        let sheet = try await FilterSheet(window)
        check(
            sheet.open.indexOfSelectedItem == 0 && !sheet.since.isEnabled, "047 cancellation leaves no active criteria")
        sheet.folder.stringValue = folder
        sheet.tag.stringValue = tag
        try sheet.choose(sheet.language, sheet.language.indexOfItem(withRepresentedObject: profile))
        try sheet.choose(sheet.open, 2)
        sheet.dateEnabled.performClick(nil)
        sheet.since.dateValue = today
        try sheet.inspect()
        try require(sheet.window.makeFirstResponder(sheet.cancel), "047 focus Cancel")
        sheet.window.sendEvent(try sheet.key(48, "\t"))
        check(sheet.window.firstResponder === sheet.apply, "047 Tab reaches Apply")
        // AppKit drops the Return equivalent while the harness window is inactive.
        // The default cell still identifies which action Return would select.
        check(sheet.window.defaultButtonCell === sheet.apply.cell, "047 Apply is the default for current filters")
        sheet.apply.performClick(nil)
        await waitUntil("047 applied sheet returns focus") {
            window.attachedSheet == nil && window.firstResponder === edit
        }
        check(retired(), "047 Apply retires previous results, replacement and patch without running")
        try await search()
        try verifyOnly("closed.md")
        try recordReviewAppearances(window, as: "047-search")

        preview.performClick(nil)
        await waitUntil("047 filtered preview") { !controller.isSearching }
        try require(export.isEnabled, "047 filtered patch ready")
        controller.workspaceRoots = { [root] }
        controller.workspaceRootsChanged()
        check(retired(), "047 same-count workspace change retires filtered results and patch")
        controller.workspaceRoots = { [files] }
        try await search()
        try verifyOnly("closed.md")
        controller.workspaceRoots = { [] }
        try await search()
        check(
            !replace.isEnabled && !preview.isEnabled && controller.numberOfRows(in: controller.table) == 0,
            "047 missing workspace cannot retain a previous replacement scope")
        controller.workspaceRoots = { [files] }
        try await search()
        try verifyOnly("closed.md")

        let title = "Reviewed notes"
        try await saveSearch(controller, as: title)
        let store = NamedFolderSearchStore(url: AppStorage.url(.namedFolderSearches, under: root))
        let original = try requireValue(try store.read().searches.first, "047 saved search")
        let saved = original.settings.fileFilters
        check(
            saved.folder == folder && saved.language == profile && saved.tag == tag && saved.open == false
                && saved.modifiedSince == today && original.settings.options.replacement.isEmpty,
            "047 saved exact criteria without replacement")
        func editSaved() async throws -> FilterSheet {
            let menu = try action(controller, "Edit Filters").submenu
            try dispatch(requireValue(menu?.item(withTitle: title + "…"), "047 named filter editor"))
            return try await FilterSheet(window)
        }
        var settings = original.settings
        settings.fileFilters.modifiedSince = today.addingTimeInterval(-30)
        try store.update(original, settings: settings)
        controller.queryField.stringValue = "different query"
        let update = try await editSaved()
        check(
            update.window.defaultButtonCell !== update.apply.cell && update.apply.keyEquivalent.isEmpty,
            "047 updating a saved search requires explicit Apply")
        check(update.since.toolTip?.isEmpty == false, "047 a non-midnight saved boundary explains its local time")
        try update.choose(update.open, 1)
        update.apply.performClick(nil)
        await waitUntil("047 saved filters updated") { window.attachedSheet == nil }
        settings.fileFilters.open = true
        let expected = NamedFolderSearch(id: original.id, name: original.name, settings: settings)
        check(
            try store.read().searches == [expected],
            "047 editing preserves the UUID, name, query and unrelated criteria")
        check(
            retired() && controller.queryField.stringValue == "needle"
                && controller.replacementField.stringValue == "private draft",
            "047 edited definition loads for review without running or disturbing replacement")
        try dispatch(action(controller, title))
        await waitUntil("047 saved run complete") { !controller.isSearching }
        try verifyOnly("open.md")

        controller.filterCatalog = { nil }
        try dispatch(action(controller, title))
        await waitUntil("047 unavailable language refused") { !controller.isSearching }
        check(
            controller.numberOfRows(in: controller.table) == 0 && !replace.isEnabled && !preview.isEnabled
                && controller.status.stringValue.localizedCaseInsensitiveContains("unavailable"),
            "047 a lost syntax cannot broaden a run")
        let missing = try await editSaved()
        check(
            missing.language.selectedItem?.representedObject as? String == profile && !missing.status.isHidden
                && !missing.status.stringValue.isEmpty, "047 unavailable syntax stays selected with a warning")
        try recordReviewAppearances(missing.window, as: "047-unavailable")
        if missing.apply.isEnabled { missing.apply.performClick(nil) }
        check(
            try window.attachedSheet === missing.window && store.read().searches == [expected],
            "047 unresolved syntax cannot be saved")
        for button in missing.removals {
            try require(button.isEnabled, "047 active filter can be removed")
            button.performClick(nil)
        }
        check(
            missing.folder.stringValue.isEmpty && missing.language.indexOfSelectedItem == 0
                && missing.tag.stringValue.isEmpty
                && missing.open.indexOfSelectedItem == 0 && missing.dateEnabled.state == .off
                && !missing.since.isEnabled,
            "047 the five independent removal controls clear their criteria")
        missing.apply.performClick(nil)
        await waitUntil("047 removed filters saved") { window.attachedSheet == nil }
        settings.fileFilters = FileFilters()
        let cleared = NamedFolderSearch(id: original.id, name: original.name, settings: settings)
        check(
            try store.read().searches == [cleared] && retired(),
            "047 explicit removal repairs the saved search in place")
        try await search()
        check(
            controller.numberOfRows(in: controller.table) == names.count,
            "047 cleared filters restore all eligible files")
    }

    @MainActor static func main() {
        // An async CLI main can exit when AppKit's nested modal run loop stops, before
        // replacement continuations resume. Own the outer AppKit loop until Checks finishes.
        Task { await runChecks() }
        NSApplication.shared.run()
        check(false, "the AppKit test host returned before the native suite completed")
        Checks.finish("FolderSearchControllerChecks")
    }
    @MainActor static func runChecks() async {
        await Checks.run("FolderSearchControllerChecks") {
            let isolatedSupport = try IsolatedSupportDirectory("TextTankFolderUIChecks"), support = isolatedSupport.url
            defer { isolatedSupport.restore() }
            NativeFixtureEnvironment.install()
            defer { NativeFixtureEnvironment.restore() }
            _ = NSApplication.shared
            try await namedSearchRoundTrip(in: support.appendingPathComponent("named-search-checks"))
            try await fileFilterChecks(in: support.appendingPathComponent("file-filter-checks"))
            try await shortcutSearchChecks(in: support.appendingPathComponent("shortcut-search-checks"))
            let protectedSuite = "TextTankFolderProtected-" + UUID().uuidString
            let protected = try requireValue(UserDefaults(suiteName: protectedSuite), "fixture: protected defaults")
            protected.set(Data("sentinel".utf8), forKey: "TextTank.FolderSearch.v1")
            var providerCalls = 0
            let provider = RuntimeEnvironment.dependencies
            var effects = RuntimeEnvironment.current
            effects.sharedDefaultsProvider = {
                providerCalls += 1
                return protected
            }
            RuntimeEnvironment.dependencies = effects
            defer {
                RuntimeEnvironment.dependencies = provider
                protected.removePersistentDomain(forName: protectedSuite)
            }
            let implicit = FolderSearchController()
            check(
                implicit.queryField.stringValue.isEmpty && providerCalls == 0,
                "an absolute override skips even obtaining shared folder legacy defaults")
            let url = URL(fileURLWithPath: "/tmp/isolated-folder-result.txt")
            let match = FolderSearchMatch(
                url: url, line: 1, columnUTF16: 4, utf16Range: .init(location: 3, length: 4),
                utf8Range: .init(location: 5, length: 4), preview: "🥑 Test",
                previewMatchRange: .init(location: 3, length: 4), isMatchTruncatedInPreview: false)
            // F52: these checks call the one function Open Result itself uses. They used to call
            // a literal-only validator the app never ran.
            func hits(_ text: String, _ query: String, matchCase: Bool = true, wholeWord: Bool = false) -> [SearchHit]?
            {
                var options = SearchOptions()
                options.query = query
                options.matchCase = matchCase
                options.wholeWord = wholeWord
                return try? SearchCore.search(text, options: options).hits
            }
            @MainActor func select(
                _ match: FolderSearchMatch, _ editor: TTEditor, _ found: [SearchHit]?, snapshot: String? = nil,
                revision: UInt? = nil
            ) -> Bool {
                FolderSearchController.selectResult(
                    match, in: editor, snapshot: snapshot ?? editor.text, revision: revision ?? editor.revision,
                    hits: found)
            }
            let document = TextDocument()
            document.editor.text = "🥑 Test"
            document.makeWindowControllers()
            let editor = document.editor
            let beforeNavigation = editor.revision
            check(select(match, editor, hits("🥑 Test", "Test")), "result navigates current native buffer")
            check(
                editor.selectedText == "Test" && editor.selectionAnchor == 5 && editor.selectionCaret == 9,
                "native selection uses validated UTF8 byte range")
            check(
                editor.revision == beforeNavigation && document.isDocumentEdited,
                "navigation preserves dirty content and revision")
            editor.text = "🥑 TEST"
            _ = editor.setSelectionAnchor(0, caret: 0)
            check(
                select(match, editor, hits("🥑 TEST", "Test", matchCase: false)) && editor.selectedText == "TEST",
                "case insensitive live match validated")
            check(
                !select(match, editor, hits("🥑 TEST", "Test")) && editor.selectedText == "TEST",
                "a result of a case-sensitive search is stale once only the case differs")
            editor.text = "🥑 Tests"
            _ = editor.setSelectionAnchor(0, caret: 4)
            check(
                !select(match, editor, hits("🥑 Tests", "Test", wholeWord: true)) && editor.selectionAnchor == 0
                    && editor.selectionCaret == 4,
                "a whole-word result is stale once the word has grown")
            editor.text = "🥑 changed"
            _ = editor.setSelectionAnchor(0, caret: 4)
            check(
                !select(match, editor, hits("🥑 changed", "Test")) && editor.selectionAnchor == 0
                    && editor.selectionCaret == 4, "stale result leaves native selection unchanged")
            editor.text = "x"
            check(!select(match, editor, hits("x", "Test")), "shorter buffer result rejected")
            editor.text = "🥑 Test"
            _ = editor.setSelectionAnchor(0, caret: 0)
            let current = hits("🥑 Test", "Test")
            check(
                !select(match, editor, current, snapshot: "🥑 Test ")
                    && !select(match, editor, current, revision: editor.revision &- 1)
                    && !select(match, editor, nil) && editor.selectionCaret == 0,
                "a changed buffer, a changed revision or a failed search selects nothing")
            let shifted = FolderSearchMatch(
                url: url, line: 1, columnUTF16: 4, utf16Range: .init(location: 3, length: 4),
                utf8Range: .init(location: 3, length: 4), preview: "🥑 Test",
                previewMatchRange: .init(location: 3, length: 4), isMatchTruncatedInPreview: false)
            check(
                !select(shifted, editor, current) && editor.selectionCaret == 0,
                "a result whose recorded byte range no longer fits the text selects nothing")
            let suite = "TextTankFolderNative-" + UUID().uuidString
            let isolated = try requireValue(UserDefaults(suiteName: suite), "fixture: isolated defaults suite")
            defer { isolated.removePersistentDomain(forName: suite) }
            let controller = FolderSearchController(defaults: isolated)
            check(
                controller.window?.title == "Find in Folder"
                    && controller.status.stringValue.contains("Regular expression ·"),
                "native title and status expose search modes")
            check(
                controller.table.tableColumns.count == 3 && controller.details.isSelectable,
                "native results and skip details selectable")
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            controller.retainReplacementOutcomes([
                FolderReplacementOutcome(
                    url: url, status: .replaced, message: "committed before close",
                    backup: URL(fileURLWithPath: "/tmp/review-backup"),
                    recoveryReport: URL(fileURLWithPath: "/tmp/review-backup.json"))
            ])
            controller.showReplacementReport(nil)
            check(
                controller.lastReplacementOutcomes.count == 1
                    && controller.details.string.contains("committed before close")
                    && controller.details.string.contains("review-backup.json"),
                "replacement completion retained after close with durable report path")
            controller.filterField.stringValue = "*.txt !+\\build"
            controller.extensionField.stringValue = "txt"
            controller.queryField.stringValue = "needle"
            controller.replacementField.stringValue = "replacement"
            controller.mode.selectItem(at: 1)
            controller.scope.selectItem(at: 1)
            controller.hiddenButton.state = .on
            controller.recursiveButton.state = .off
            try controller.saveSettings()
            let restored = FolderSearchController(defaults: isolated)
            check(
                restored.filterField.stringValue == "*.txt !+\\build" && restored.extensionField.stringValue == "txt"
                    && restored.queryField.stringValue == "needle"
                    && restored.replacementField.stringValue == "replacement" && restored.mode.indexOfSelectedItem == 1
                    && restored.scope.indexOfSelectedItem == 1 && restored.hiddenButton.state == .on
                    && restored.recursiveButton.state == .off, "native restart restores all folder search controls")
            let first = support.appendingPathComponent("workspace-one"),
                second = support.appendingPathComponent("workspace-two")
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            try Data("needle".utf8).write(to: first.appendingPathComponent("one.txt"))
            try Data("needle".utf8).write(to: second.appendingPathComponent("two.txt"))
            try Data("needle".utf8).write(to: second.appendingPathComponent("skip.log"))
            restored.workspaceRoots = { [first, second] }
            restored.mode.selectItem(at: 0)
            check(
                NSApp.sendAction(
                    restored.queryField.action!, to: restored.queryField.target, from: restored.queryField),
                "native workspace search action dispatched")
            check(
                restored.isSearching && restored.lastOutcome == nil,
                "a started folder search reports that it is searching")
            await waitUntil("the workspace search to finish") { !restored.isSearching }
            var searchedTwo = false
            if case .searched(matches: 2, filesSearched: 2, skipped: _, cancelled: false, limitReached: false)? =
                restored.lastOutcome
            {
                searchedTwo = true
            } else {
                print("NOTE folder outcome \(String(describing:restored.lastOutcome))")
            }
            check(
                searchedTwo && restored.numberOfRows(in: restored.table) == 2,
                "native saved workspace roots search respects filename filters")
            let corrupt = Data("invalid settings".utf8)
            isolated.set(corrupt, forKey: "TextTank.FolderSearch.v1")
            let invalidURL = support.appendingPathComponent("invalid-preferences.json")
            let invalid = FolderSearchController(defaults: isolated, preferencesURL: invalidURL)
            invalid.queryField.stringValue = "new"
            do {
                try invalid.saveSettings()
                check(false, "corrupt legacy settings latch blocks save")
            } catch { check(true, "corrupt legacy settings latch blocks save") }
            check(
                isolated.data(forKey: "TextTank.FolderSearch.v1") == corrupt
                    && !FileManager.default.fileExists(atPath: invalidURL.path)
                    && providerCalls == 0
                    && protected.data(forKey: "TextTank.FolderSearch.v1") == Data("sentinel".utf8),
                "native corrupt settings stay preserved after attempted save")
            // F111 and G370: while a replacement runs, Return in the query field must not cancel it
            // and a result must not be opened. The first commit is held open to make the window.
            final class CommitGate: @unchecked Sendable {
                private let lock = NSLock(), release = DispatchSemaphore(value: 0)
                private var held = false
                var isHolding: Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return held
                }
                func holdFirst() {
                    lock.lock()
                    let first = !held
                    held = true
                    lock.unlock()
                    if first { release.wait() }
                }
                func open() { release.signal() }
            }
            let busyRoot = support.appendingPathComponent("busy-flow")
            try FileManager.default.createDirectory(at: busyRoot, withIntermediateDirectories: true)
            let busyFiles = ["a.txt", "b.txt", "c.txt"].map { busyRoot.appendingPathComponent($0) }
            for file in busyFiles { try Data("needle here\n".utf8).write(to: file) }
            try Data([0xFF]).write(to: busyRoot.appendingPathComponent("broken.txt"))
            try Data("needle".utf8).write(to: busyRoot.appendingPathComponent("one.log"))
            try Data("needle".utf8).write(to: busyRoot.appendingPathComponent("two.log"))
            try Data("needle".utf8).write(to: busyRoot.appendingPathComponent(".hidden.txt"))
            let busySuite = "TextTankFolderBusy-" + UUID().uuidString
            let busyDefaults = try requireValue(UserDefaults(suiteName: busySuite), "fixture: isolated defaults suite")
            defer { busyDefaults.removePersistentDomain(forName: busySuite) }
            let busy = FolderSearchController(
                defaults: busyDefaults, preferencesURL: support.appendingPathComponent("busy-preferences.json"))
            busy.workspaceRoots = { [busyRoot] }
            busy.scope.selectItem(at: 1)
            busy.mode.selectItem(at: 0)
            busy.filterField.stringValue = "*.txt"
            busy.queryField.stringValue = "needle"
            busy.replacementField.stringValue = "pin"
            var openedResults: [URL] = [], confirmations: [String] = []
            busy.openResultDocument = { url, completion in
                openedResults.append(url)
                completion(
                    nil,
                    NSError(
                        domain: "TextTank.Checks", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "not opened in checks"]))
            }
            busy.confirmReplacement = { explanation in
                confirmations.append(explanation)
                return true
            }
            let gate = CommitGate()
            busy.replacementBeforeCommit = { _ in gate.holdFirst() }
            @MainActor func pressReturn() -> Bool {
                NSApp.sendAction(busy.queryField.action!, to: busy.queryField.target, from: busy.queryField)
            }
            // A preflight rejects one synthetic file. No real provider, Finder or network request.
            busy.requireResident = { url in
                if url.lastPathComponent == "b.txt" { throw FileResidency.Failure.onlineOnly }
                try FileResidency.requireLocal(url)
            }
            var revealed: [URL] = []
            busy.revealSkipped = { revealed.append($0) }
            try require(pressReturn(), "search with an offline file")
            await waitUntil("partial cloud results") { !busy.isSearching }
            check(
                busy.numberOfRows(in: busy.table) == 2 && busy.status.stringValue.contains("Partial results")
                    && busy.details.string.contains("Skipped 1 online-only item.")
                    && busy.details.string.contains("b.txt")
                    && busy.details.string.contains("Retry Search") && !busy.showSkipped.isHidden && revealed.isEmpty,
                "online-only omissions are counted, listed and never automatically downloaded")
            busy.showSkipped.performClick(nil)
            check(
                revealed.count == 1 && revealed.first?.lastPathComponent == "b.txt" && !busy.isSearching,
                "explicit Finder action reveals only the first skipped item without starting another read")
            busy.previewFolderPatch(nil)
            await waitUntil("partial patch preview") { !busy.isSearching }
            check(
                busy.details.string.hasPrefix("Partial search results.")
                    && busy.status.stringValue.hasPrefix("Partial results.")
                    && !busy.showSkipped.isHidden && confirmations.isEmpty,
                "preview keeps the incomplete scope and explicit retry available without writing")
            busy.requireResident = { try FileResidency.requireLocal($0) }
            let retry = try requireValue(
                everyView(busy.window!.contentView!).compactMap { $0 as? NSButton }
                    .first { $0.title == "Retry Search" }, "retry action")
            retry.performClick(nil)
            await waitUntil("explicit retry") { !busy.isSearching }
            check(
                busy.showSkipped.isHidden && retry.title == "Search" && busy.numberOfRows(in: busy.table) == 3
                    && confirmations.isEmpty, "resident item returns on retry without replacing any text")
            try require(pressReturn(), "fixture: busy-flow search dispatched")
            await waitUntil("the busy-flow search to finish") { !busy.isSearching }
            try require(busy.numberOfRows(in: busy.table) == 3, "fixture: three files matched on disk")
            // F42: what the filters left out is counted; only the file that could not be read is listed.
            check(
                busy.status.stringValue
                    == "3 matches in 3 files searched. Not searched: 1. Excluded: 3. Status: Partial results.",
                "the status separates files that could not be searched from files the filters left out")
            check(
                busy.details.string.contains("Not searched (1):")
                    && busy.details.string.contains("broken.txt: not valid text")
                    && busy.details.string.contains("Excluded by filters or settings (3): 2 filename filter · 1 hidden")
                    && !busy.details.string.contains("one.log") && !busy.details.string.contains(".hidden.txt"),
                "the details list the unreadable file and summarise the exclusions by reason")
            check(
                busy.lastOutcome
                    == .searched(matches: 3, filesSearched: 3, skipped: 4, cancelled: false, limitReached: false),
                "the search outcome still counts every skipped entry")
            var flood = FolderSearchReport()
            for number in 0..<250 {
                flood.skip(URL(fileURLWithPath: "/tmp/unreadable-\(number)"), .unreadable("denied"), listing: false)
            }
            for _ in 0..<60_000 { flood.skip(url, .filenameFiltered, listing: false) }
            let floodLines = FolderSearchController.skipDetails(flood).components(separatedBy: "\n")
            check(
                flood.skipped.count == 250 && floodLines.count == 203 && floodLines[0] == "Not searched (250):"
                    && floodLines[201] == "… and 50 more not listed."
                    && floodLines[202] == "Excluded by filters or settings (60000): 60000 filename filter",
                "sixty thousand filtered files are one line and the problem list is capped")
            busy.activateResult(row: 0)
            await waitUntil("the idle result activation to report") {
                busy.lastOutcome == .failed("not opened in checks")
            }
            check(openedResults.map(\.lastPathComponent) == ["a.txt"], "an idle result opens its file")
            let documentsBefore = NSDocumentController.shared.documents.count
            check(
                NSApp.sendAction(NSSelectorFromString("replaceMatchedFiles:"), to: busy, from: nil)
                    && confirmations.count == 1
                    && confirmations[0].contains("private recovery batch in TextTank Application Support"),
                "Replace Matched Files asks once, with the explanation, through the confirmation seam")
            await waitUntil("the replacement to reach its first commit") { gate.isHolding }
            busy.queryField.stringValue = "other"
            let pressed = pressReturn()
            check(
                pressed && busy.status.stringValue.hasPrefix("Replacement in progress.") && busy.isSearching
                    && busy.numberOfRows(in: busy.table) == 3,
                "Return during a replacement is refused and the results stay")
            check(
                try FolderSearchSettings.decode(
                    Data(contentsOf: support.appendingPathComponent("busy-preferences.json"))
                ).options.query == "needle",
                "a refused Return saves nothing")
            busy.activateResult(row: 1)
            check(
                openedResults.count == 1 && NSDocumentController.shared.documents.count == documentsBefore
                    && busy.status.stringValue == "Replacement in progress; open results after it finishes.",
                "a result is not opened while a replacement is running")
            gate.open()
            await waitUntil("the held replacement to finish") { !busy.isSearching }
            check(
                try busyFiles.allSatisfy { try Data(contentsOf: $0) == Data("pin here\n".utf8) }
                    && busy.lastReplacementOutcomes.count == 3
                    && busy.lastReplacementOutcomes.allSatisfy { $0.status == .replaced },
                "every file is replaced and none is cancelled by the refused Return")
            check(
                busy.lastOutcome == .replaced(replaced: 3, notReplaced: 0)
                    && busy.status.stringValue.hasPrefix("3 files replaced")
                    && busy.details.string.contains("a.txt: Replaced"),
                "the replacement report is shown when the held replacement ends")
            busy.queryField.stringValue = "pin"
            let operations = StatusOperationCenter.shared
            let usualReveal = operations.revealDelay
            operations.revealDelay = 0
            defer { operations.revealDelay = usualReveal }
            let started = pressReturn(), restarted = pressReturn()
            check(started && restarted && busy.isSearching, "Return while a search is running starts the search again")
            // The folder search is one status-row operation, shown in whichever tab is on
            // screen; the amount of work is unknown, so it is indeterminate (DS-51).
            let folderOperation = operations.operation(for: [])
            check(
                operations.operations.count == 1 && folderOperation?.title == "Searching the folder"
                    && folderOperation?.fraction == nil && folderOperation?.cancelLabel == "Stop the folder search",
                "SR-3 a folder search is one indeterminate status-row operation, also after a restart: \(operations.operations.map(\.title))"
            )
            await waitUntil("the restarted search to finish") { !busy.isSearching }
            check(operations.operations.isEmpty, "SR-3 the folder search's operation ends with the search")
            let stoppable = pressReturn()
            let stopping = operations.operation(for: [])
            if let stopping { operations.cancel(stopping.id) }
            await waitUntil("the stopped search to finish") { !busy.isSearching }
            check(
                stoppable && stopping != nil && operations.operations.isEmpty
                    && busy.status.stringValue.contains("Cancelled"),
                "SR-3 Cancel in the status row stops the folder search: \(busy.status.stringValue)")
            let again = pressReturn()
            check(again, "fixture: the search runs once more after the stop")
            await waitUntil("the search after the stop to finish") { !busy.isSearching }
            let privateManifest = try requireValue(
                busy.lastReplacementOutcomes.first?.recoveryReport, "private batch location")
            check(
                try busy.lastOutcome
                    == .searched(matches: 3, filesSearched: 3, skipped: 4, cancelled: false, limitReached: false)
                    && busy.numberOfRows(in: busy.table) == 3
                    && FolderReplacementBatch.read(privateManifest).entries.count == 3
                    && !FileManager.default.contentsOfDirectory(atPath: busyRoot.path).contains {
                        $0.hasPrefix(".texttank-")
                    },
                "the restarted search sees only four fixture exclusions and all three backups are private")
            busy.activateResult(row: 2)
            check(
                openedResults.map(\.lastPathComponent) == ["a.txt", "c.txt"],
                "results open again after the replacement")
            // F111: closing the window during a replacement cancels it, but the controller stays busy
            // until the file being committed is done, so nothing can search or open underneath it.
            let closeGate = CommitGate()
            busy.replacementBeforeCommit = { _ in closeGate.holdFirst() }
            busy.replacementField.stringValue = "tack"
            try require(
                NSApp.sendAction(NSSelectorFromString("replaceMatchedFiles:"), to: busy, from: nil),
                "fixture: second replacement dispatched")
            await waitUntil("the second replacement to reach its first commit") { closeGate.isHolding }
            busy.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            let pressedAfterClose = pressReturn()
            busy.activateResult(row: 0)
            check(
                pressedAfterClose && busy.isSearching
                    && busy.status.stringValue == "Replacement in progress; open results after it finishes."
                    && openedResults.count == 2,
                "closing the window during a replacement does not let a search or a result through")
            closeGate.open()
            await waitUntil("the replacement interrupted by closing to end") { !busy.isSearching }
            check(
                try busy.lastReplacementOutcomes.count == 3 && busy.numberOfRows(in: busy.table) == 0
                    && busyFiles.allSatisfy {
                        let bytes = try Data(contentsOf: $0)
                        return bytes == Data("pin here\n".utf8) || bytes == Data("tack here\n".utf8)
                    },
                "the interrupted replacement keeps its outcomes, drops its stale results and leaves whole files")
            let searchedAgain = pressReturn()
            check(searchedAgain && busy.isSearching, "searching works again once the interrupted replacement ended")
            await waitUntil("the search after the interrupted replacement to finish") { !busy.isSearching }
            // F253: Replace Matched Files through the controller, which is the only place that works
            // out which result files are open. One result is open with unsaved edits.
            let replaceRoot = support.appendingPathComponent("replace-flow")
            try FileManager.default.createDirectory(at: replaceRoot, withIntermediateDirectories: true)
            let closedFile = replaceRoot.appendingPathComponent("closed.txt"),
                openFile = replaceRoot.appendingPathComponent("open.txt")
            try Data("needle closed\n".utf8).write(to: closedFile)
            try Data("needle open\n".utf8).write(to: openFile)
            let openDocument = TextDocument()
            openDocument.fileURL = openFile
            try openDocument.read(from: Data("needle open\n".utf8), ofType: "Plain Text")
            NSDocumentController.shared.addDocument(openDocument)
            _ = openDocument.editor.setSelectionAnchor(0, caret: 0)
            openDocument.editor.replaceSelection("unsaved ")
            let flowSuite = "TextTankFolderReplaceFlow-" + UUID().uuidString
            let flowDefaults = try requireValue(UserDefaults(suiteName: flowSuite), "fixture: isolated defaults suite")
            defer { flowDefaults.removePersistentDomain(forName: flowSuite) }
            let flow = FolderSearchController(
                defaults: flowDefaults, preferencesURL: support.appendingPathComponent("flow-preferences.json"))
            flow.workspaceRoots = { [replaceRoot] }
            flow.scope.selectItem(at: 1)
            flow.mode.selectItem(at: 0)
            flow.filterField.stringValue = "*.txt"
            flow.queryField.stringValue = "needle"
            flow.replacementField.stringValue = "pin"
            check(
                NSApp.sendAction(flow.queryField.action!, to: flow.queryField.target, from: flow.queryField),
                "fixture: replace-flow search dispatched")
            await waitUntil("the replace-flow search to finish") { !flow.isSearching }
            try require(flow.numberOfRows(in: flow.table) == 2, "fixture: both files matched on disk")
            let buttons = everyView(try requireValue(flow.window?.contentView, "folder patch buttons")).compactMap {
                $0 as? NSButton
            }
            let dryRun = try requireValue(
                buttons.first { $0.action == #selector(FolderSearchController.previewFolderPatch(_:)) }, "Preview Patch"
            )
            let export = try requireValue(
                buttons.first { $0.action == #selector(FolderSearchController.exportFolderPatch(_:)) }, "Export Preview"
            )
            dryRun.performClick(nil)
            await waitUntil("replacement patch preview") { !flow.isSearching }
            check(
                export.isEnabled && flow.details.string.contains("+pin closed")
                    && !flow.details.string.contains("+pin open") && flow.status.stringValue.contains("1 open"),
                "actual Preview Patch shows closed-file change and explicitly counts the skipped dirty document")
            flow.choosePatchFile = { _ in nil }
            export.performClick(nil)
            await waitUntil("cancel export") { !flow.isSearching }
            check(
                try flow.status.stringValue.contains("cancelled")
                    && Data(contentsOf: closedFile) == Data("needle closed\n".utf8),
                "save panel cancel leaves staged files unchanged")
            flow.choosePatchFile = { _ in closedFile }
            export.performClick(nil)
            await waitUntil("protect selected source") { !flow.isSearching }
            check(
                try flow.status.stringValue.contains("Could not export")
                    && Data(contentsOf: closedFile) == Data("needle closed\n".utf8),
                "ordinary export refuses a selected source")
            let destination = support.appendingPathComponent("explicit-folder.patch")
            flow.choosePatchFile = { _ in destination }
            export.performClick(nil)
            await waitUntil("export the previewed bytes") { !flow.isSearching }
            check(
                try String(contentsOf: destination, encoding: .utf8) == flow.details.string
                    && Data(contentsOf: openFile) == Data("needle open\n".utf8)
                    && openDocument.editor.text.hasPrefix("unsaved "),
                "Export Preview writes only selected destination while disk originals and dirty editor stay intact")
            var confirmed = false
            let giveUp = Date().addingTimeInterval(10)
            let confirm = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard !confirmed, let modal = NSApp.modalWindow, let content = modal.contentView else { return }
                    if let go = everyView(content).compactMap({ $0 as? NSButton }).first(where: {
                        $0.identifier?.rawValue == "folder.replace.confirm"
                    }) {
                        confirmed = true
                        go.performClick(nil)
                    } else if Date() > giveUp {
                        NSApp.abortModal()
                    }
                }
            }
            RunLoop.main.add(confirm, forMode: .modalPanel)
            let replaceSent = NSApp.sendAction(NSSelectorFromString("replaceMatchedFiles:"), to: flow, from: nil)
            confirm.invalidate()
            check(replaceSent && confirmed, "Replace Matched Files asks for confirmation before changing any file")
            await waitUntil("the folder replacement to finish") { !flow.isSearching }
            let byFile = Dictionary(
                flow.lastReplacementOutcomes.map { ($0.url.lastPathComponent, $0) },
                uniquingKeysWith: { first, _ in first })
            check(
                try Data(contentsOf: closedFile) == Data("pin closed\n".utf8)
                    && byFile["closed.txt"]?.status == .replaced && byFile["closed.txt"]?.backup != nil,
                "the closed result file is replaced and has a backup")
            check(
                try Data(contentsOf: openFile) == Data("needle open\n".utf8) && byFile["open.txt"]?.status == .skipped
                    && byFile["open.txt"]?.backup == nil,
                "a result file that is open in TextTank is skipped on disk and reported as skipped")
            check(
                openDocument.editor.text == "unsaved needle open\n" && openDocument.isDocumentEdited,
                "the open document keeps its unsaved text")
            check(
                flow.lastOutcome == .replaced(replaced: 1, notReplaced: 1) && flow.lastReplacementOutcomes.count == 2
                    && flow.numberOfRows(in: flow.table) == 0,
                "the replacement report counts one replaced and one skipped file and clears the stale results")
            let coldFolder = FolderSearchController(
                preferencesURL: support.appendingPathComponent("reopened-folder.json"))
            let coldWindow = try requireValue(coldFolder.window, "cold folder window")
            let undoButton = try requireValue(
                coldWindow.contentView.flatMap {
                    everyView($0).compactMap { $0 as? NSButton }
                        .first { $0.action == #selector(FolderSearchController.undoLastFolderReplace(_:)) }
                }, "named folder Undo command")
            coldFolder.scope.selectItem(at: 1)
            coldFolder.workspaceRoots = { [replaceRoot] }
            coldFolder.queryField.stringValue = "pin closed"
            try require(
                coldFolder.queryField.sendAction(coldFolder.queryField.action, to: coldFolder.queryField.target),
                "047 search before Undo")
            await waitUntil("047 search ready before Undo") { !coldFolder.isSearching }
            let previousReplace = try requireValue(
                coldWindow.contentView.flatMap {
                    everyView($0).compactMap { $0 as? NSButton }.first { $0.title == "Replace Matched Files…" }
                }, "047 replacement action")
            try require(previousReplace.isEnabled, "047 reviewed workspace eligible before Undo")
            enum UndoReview { case cancel, removeScope, restore }
            for review in [UndoReview.cancel, .removeScope, .restore] {
                let shouldRestore = review == .restore
                undoButton.performClick(nil)
                await waitUntil("the owned folder Undo confirmation to appear") { coldWindow.attachedSheet != nil }
                let sheet = try requireValue(coldWindow.attachedSheet?.contentView, "owned Undo confirmation sheet")
                let buttons = everyView(sheet).compactMap { $0 as? NSButton }
                let confirm = try requireValue(
                    buttons.first { $0.identifier?.rawValue == "folder.undo.confirm" }, "restore choice")
                check(confirm.hasDestructiveAction, "restoring originals requires an explicit destructive choice")
                let cancel = try requireValue(buttons.first { $0.title == "Cancel" }, "cancel choice")
                if review == .removeScope {
                    coldFolder.workspaceRoots = { [] }
                    coldFolder.workspaceRootsChanged()
                }
                (shouldRestore ? confirm : cancel).performClick(nil)
                await waitUntil("the owned folder Undo command to finish") { !coldFolder.isSearching }
                if review == .cancel {
                    check(
                        previousReplace.isEnabled && coldFolder.numberOfRows(in: coldFolder.table) == 1,
                        "047 ordinary Cancel keeps the reviewed replacement eligible")
                } else if review == .removeScope {
                    check(
                        !previousReplace.isEnabled && coldFolder.numberOfRows(in: coldFolder.table) == 0,
                        "047 cancelled Undo cannot reactivate withdrawn workspace results")
                }
                let expected = shouldRestore ? "needle closed\n" : "pin closed\n"
                check(
                    try Data(contentsOf: closedFile) == Data(expected.utf8)
                        && openDocument.editor.text == "unsaved needle open\n" && openDocument.isDocumentEdited,
                    shouldRestore
                        ? "a fresh window restores its recorded replacement and preserves the unsaved neighbor"
                        : "Cancel leaves replacement and unsaved neighbor unchanged")
            }
            check(
                coldFolder.lastOutcome == .restored(restored: 1, other: 0)
                    && coldFolder.details.string.contains(closedFile.lastPathComponent),
                "Undo shows its per-file report")
            let manifest = try requireValue(byFile["closed.txt"]?.recoveryReport, "reviewed batch location")
            coldFolder.showRecoveryBatches(nil)
            let history = try requireValue(
                FormPanel.visible.last { $0.window.identifier?.rawValue == "TextTank.FolderReplacementBackups" },
                "actual recovery history window")
            let controls = everyView(try requireValue(history.window.contentView, "history contents"))
            let delete = try requireValue(
                controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "folder.backups.delete" },
                "review deletion button")
            let reviewedFiles = try requireValue(
                controls.compactMap { $0 as? NSTextView }.first {
                    $0.accessibilityLabel() == "Files and recovery states"
                },
                "reviewed files view")
            await waitUntil("the fresh history window to read its selected batch") {
                delete.isEnabled && reviewedFiles.string.contains("closed.txt")
            }
            check(
                reviewedFiles.string.contains("restored") && reviewedFiles.string.contains(closedFile.path),
                "actual history displays original path and recovered file state")
            let age: NSPopUpButton = try requireValue(
                controls.compactMap { $0 as? NSPopUpButton }.first { $0.menu?.item(withTag: 90) != nil },
                "retention picker")
            for accept in [false, true] {
                age.selectItem(withTag: 7)
                _ = NSApp.sendAction(age.action!, to: age.target, from: age)
                let content = try requireValue(history.window.attachedSheet?.contentView, "retention confirmation")
                let button = try requireValue(
                    everyView(content).compactMap { $0 as? NSButton }.first {
                        $0.title == (accept ? "Apply Retention" : "Cancel")
                    },
                    "retention choice")
                button.performClick(nil)
                await waitUntil("retention choice to settle") {
                    (try? FolderReplacementHistory.retention()) == (accept ? .week : .keep)
                        && history.window.attachedSheet == nil && age.isEnabled
                }
                check(
                    try FolderReplacementHistory.retention() == (accept ? .week : .keep),
                    "only explicit confirmation changes the stored age policy")
            }
            await waitUntil("review to settle after retention") {
                delete.isEnabled && reviewedFiles.string.contains("closed.txt")
            }
            for accept in [false, true] {
                delete.performClick(nil)
                let content = try requireValue(
                    history.window.attachedSheet?.contentView, "selected batch deletion sheet")
                let button = try requireValue(
                    everyView(content).compactMap { $0 as? NSButton }.first {
                        $0.title == (accept ? "Delete Batch" : "Cancel")
                    },
                    "batch deletion choice")
                button.performClick(nil)
                await waitUntil("private deletion choice to settle") {
                    history.window.attachedSheet == nil
                        && FileManager.default.fileExists(atPath: manifest.path) != accept
                }
                check(
                    try FileManager.default.fileExists(atPath: manifest.path) != accept
                        && Data(contentsOf: closedFile) == Data("needle closed\n".utf8),
                    "deletion confirmation governs only the displayed private batch")
            }
            history.close()
            openDocument.close()
            document.close()
            // Package 21 (F293, G391, G400): Find in Folder is a panel that leaves the document
            // window main, and a listed result opens from the keyboard.
            do {
                let panel = try requireValue(flow.window as? NSPanel, "the Find in Folder window is a panel")
                check(
                    !panel.canBecomeMain && panel.canBecomeKey && !panel.hidesOnDeactivate && !panel.isFloatingPanel
                        && panel.level == .normal && !panel.styleMask.contains(.utilityWindow),
                    "the Find in Folder panel cannot become main, does not float and stays when the application is deactivated"
                )
                check(
                    panel.defaultButtonCell == nil && panel.initialFirstResponder === flow.queryField
                        && flow.queryField.action == NSSelectorFromString("startSearch:")
                        && flow.queryField.target === flow,
                    "Return in the query field still starts the search, once: there is no default button beside it")
                check(
                    flow.table.accessibilityLabel() == "Folder search results", "the result list has a VoiceOver label")
                // DocumentWindowMenuChecks also covers opening a result from the keyboard and Escape.
            }
            Checks.summary { "PASS FolderSearchControllerChecks: \(Checks.count) assertions" }
        }
    }
}
