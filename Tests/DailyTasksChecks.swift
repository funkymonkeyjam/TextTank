// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum DailyTasksChecks {
    private static func finish<T>(_ work: @escaping @MainActor () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { @MainActor in
            do { result = .success(try await work()) } catch { result = .failure(error) }
        }
        try require(spinUntil(timeout: 15, "daily tasks result") { result != nil }, "070 operation completed")
        return try requireValue(result, "070 result").get()
    }

    private static func dates() throws {
        let valid = DailyTasksDate.due("2024-02-29")
        check(DailyTasksDate.parse("Call Alex @due(2024-02-29)") == valid, "070 accepts leap day")
        for example in [
            "@due(1900-02-29)", "@due(2025-02-29)", "@due(2026-00-10)", "@due(2026-01-00)",
            "@due(2026-04-31)", "@due(2026-02-02) @due(2026-02-03)", "@due(tonight)", "@due(2024-02-29) later"
        ] {
            check(DailyTasksDate.parse(example) == .unclear, "070 retains unclear date " + example)
        }
        for example in [
            "Call Alex", "\\@due(2024-02-29)", "Read ` @due(2024-02-29)`",
            "[Call @due(2024-02-29)](tel:0)", "a@due(2024-02-29)"
        ] {
            check(DailyTasksDate.parse(example) == .undated, "070 undated example " + example)
        }
        let midnight = Date(timeIntervalSince1970: 1_704_067_200)
        let utc = try requireValue(TimeZone(secondsFromGMT: 0), "070 UTC")
        let west = try requireValue(TimeZone(secondsFromGMT: -18000), "070 western zone")
        check(
            DailyTasksDate.today(midnight, in: utc) == "2024-01-01"
                && DailyTasksDate.today(midnight.addingTimeInterval(-1), in: utc) == "2023-12-31"
                && DailyTasksDate.today(midnight, in: west) == "2023-12-31", "070 civil dates across midnight and zones"
        )
        let checklist =
            "- [ ] First\r\n  - [ ] Nested\r\n- [x] Done\n\n> - [ ] Quoted\n\n```\n- [ ] Code\n```\n\n<!--\n- [ ] Hidden\n-->\n"
        let tasks = try ReminderTasks.extract(checklist)
        check(
            tasks.map(\.title) == ["First", "Nested"] && tasks.map(\.line) == [1, 2],
            "070 shares unchecked Markdown structure and exclusions with Reminders")
    }

    private static func limits(_ folder: URL) throws {
        let file = folder.appendingPathComponent("Bound.md")
        let data = Data(String(repeating: "- [ ] Tea @due(2026-11-06)\n", count: DailyTasks.rowLimit + 1).utf8)
        try data.write(to: file)
        let start = ProcessInfo.processInfo.systemUptime
        let report = try finish { try await DailyTasks.scan([file]) }
        print(
            "DAILY_TASKS \(data.count) bytes, \(report.rows.count) rows, \((ProcessInfo.processInfo.systemUptime - start) * 1000) ms"
        )
        check(
            report.limited && report.rows.count == DailyTasks.rowLimit && report.rows.last?.line == DailyTasks.rowLimit,
            "070 duplicate rows stay in source order with visible truncation")
        rejects("070 too many files refused") {
            _ = try finish { try await DailyTasks.scan(Array(repeating: file, count: DailyTasks.fileLimit + 1)) }
        }
        rejects("070 cancellation suppresses results", where: { $0 is CancellationError }) {
            _ = try finish {
                let task = Task { @MainActor in try await DailyTasks.scan([file]) }
                task.cancel()
                return try await task.value
            }
        }
        let bad = folder.appendingPathComponent("Alias.md")
        try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: file)
        let missing = folder.appendingPathComponent("Missing.md")
        let binary = folder.appendingPathComponent("Binary.md")
        try Data([1, 0, 2]).write(to: binary)
        let large = folder.appendingPathComponent("Large.md")
        try Data(count: SizePolicy.standard.functionNavigation + 1).write(to: large)
        let empty = folder.appendingPathComponent("Empty.md")
        try Data().write(to: empty)
        let skips = try finish { try await DailyTasks.scan([bad, missing, binary, large, empty]) }
        check(
            skips.rows.isEmpty && skips.skipped.map(\.file) == [bad, missing, binary, large],
            "070 no alias traversal or undocumented omissions in an empty result")
        rejects("070 resident policy refuses placeholders") {
            try FileResidency.check(flags: UInt32(SF_DATALESS), ubiquitous: false, download: nil)
        }
    }

    static func run(_ root: URL) throws {
        try dates()
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = TextDocument.canonicalDiskURL(root)
        try limits(folder)
        let liveURL = folder.appendingPathComponent("Errands.md")
        let savedURL = folder.appendingPathComponent("Notes.markdown")
        let prefix = "List 🌿\r\n\r\n- "
        let duplicate = "[ ] Café 雪 @due(2027-01-15)"
        let first = prefix + duplicate + "\r\n"
        let second = "- " + duplicate + "\r\n"
        let disk = try FileCodec.encode(
            "\u{FEFF}" + first + "- [ ] Read\r- [ ] Check @due(2027-02-29)\n",
            format: FileFormat(encoding: .utf16LE, bom: true))
        try disk.write(to: savedURL)
        let bytes = Data(first.utf8)
        try bytes.write(to: liveURL)
        let files = [liveURL, savedURL]
        let cold = try finish { try await DailyTasks.scan(files) }
        check(
            cold.rows.map(\.line) == [3, 3, 5, 4]
                && cold.rows.map(\.date) == [
                    .due("2027-01-15"), .due("2027-01-15"), .unclear, .undated
                ],
            "070 due dates sort before unclear and undated with mixed endings")
        let original = try requireValue(cold.rows.first, "070 first occurrence")
        let live = try TextOpenRequest(path: liveURL.path, line: nil).open()
        defer { if !live.isClosed { live.close() } }
        let pane = try requireValue(live.presentation, "070 live pane")
        defer { NSDocumentController.shared.document(for: savedURL)?.close() }
        rejects("070 a newly opened document invalidates a disk jump") {
            _ = try finish { try await ReferenceSearch.openLocation(original.location) }
        }
        pane.clone(nil)
        let clone = try requireValue(pane.secondary, "070 split editor")
        _ = clone.setSelectionAnchor(clone.byteLength, caret: clone.byteLength)
        try require(clone.replaceSelection(second), "070 duplicate added to clone")
        let edited = try finish { try await DailyTasks.scan(files) }
        try require(
            edited.rows.count == 5 && edited.rows[1].origin == .edits && edited.rows[2].origin == .disk
                && edited.rows[1].line == 4 && edited.rows[2].line == 3, "070 overlay occurs once across clones")
        let chosen = edited.rows[1]
        let expected = first.utf8.count + 2
        check(
            chosen.location.range == expected..<(expected + duplicate.utf8.count),
            "070 absolute UTF-8 range points to the second occurrence")
        let parent = try requireValue(pane.hostWindow, "070 workspace")
        let action = NSMenuItem(
            title: "Daily Tasks…", action: #selector(EditorWindowController.showDailyTasks(_:)), keyEquivalent: "")
        try require(pane.canShowDailyTasks && pane.validateMenuItem(action), "070 menu available")
        let selection = pane.activeEditor.selectionSnapshot
        let before = NSDocumentController.shared.documents.count
        func begin() throws -> Sheet {
            let start = ProcessInfo.processInfo.systemUptime
            DailyTasksSheet(pane, files: files).show(in: parent)
            let sheet = try Sheet(parent)
            try sheet.waitForRows()
            print("DAILY_TASKS focus \((ProcessInfo.processInfo.systemUptime - start) * 1000) ms")
            return sheet
        }
        let sheet = try begin()
        try sheet.stopAndRefresh()
        check(!pane.canShowDailyTasks && !pane.validateMenuItem(action), "070 sheet disables reentry")
        try sheet.inspect()
        check(sheet.detail.string.contains("Unsaved edits"), "070 detail identifies open edits")
        sheet.list.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        check(
            sheet.detail.string.contains("On disk") && sheet.detail.string.contains("Notes.markdown"),
            "070 disk detail identifies the file")
        try sheet.escape()
        check(
            pane.activeEditor.selectionSnapshot == selection && NSDocumentController.shared.documents.count == before,
            "070 browsing and Escape preserve selection and open tabs")
        let stale = try begin()
        try disk.write(to: savedURL, options: .atomic)
        stale.list.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        let summary = stale.status.stringValue
        stale.open.performClick(nil)
        check(
            parent.attachedSheet === stale.window && stale.status.stringValue.contains("Refresh")
                && NSDocumentController.shared.document(for: savedURL) == nil,
            "070 equal-byte replacement stays in review")
        check(
            summary.contains("Open tasks 5") && stale.status.stringValue.hasPrefix(summary),
            "070 stale warning retains snapshot date and coverage")
        stale.list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        check(stale.status.stringValue == summary, "070 another task retains original coverage")
        stale.refresh.performClick(nil)
        try stale.waitForRows()
        stale.list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        stale.list.keyDown(with: try stale.key(36, "\r"))
        try require(
            spinUntil("070 Return opens exact occurrence") {
                parent.attachedSheet == nil && pane.activeEditor.selectionStart == expected
                    && pane.activeEditor.selectedText == duplicate
            }, "070 Return selects the second unsaved occurrence")
        _ = pane.activeEditor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(live.editor.checkedUTF8Data == bytes, "070 one Undo still removes only the unsaved edit")
        rejects("070 changed revision rejects a jump") {
            _ = try finish { try await ReferenceSearch.openLocation(chosen.location) }
        }
        let current = try finish { try await DailyTasks.scan(files) }
        let liveHit = try requireValue(current.rows.first, "070 open occurrence")
        check(liveHit.origin == .open, "070 pristine open tab differs from disk")
        live.close()
        rejects("070 closed tab rejects a jump") {
            _ = try finish { try await ReferenceSearch.openLocation(liveHit.location) }
        }
        let savedHit = try requireValue(current.rows.first { $0.origin == .disk }, "070 disk occurrence")
        let moved = folder.appendingPathComponent("Moved.md")
        try fs.moveItem(at: savedURL, to: moved)
        rejects("070 renamed source rejects a jump") {
            _ = try finish { try await ReferenceSearch.openLocation(savedHit.location) }
        }
        try fs.moveItem(at: moved, to: savedURL)
        let final = try finish { try await DailyTasks.scan([savedURL]) }
        let diskHit = try requireValue(final.rows.first, "070 reopened occurrence")
        let saved = try finish { try await ReferenceSearch.openLocation(diskHit.location) }
        check(
            saved.editor.selectionStart == prefix.utf8.count + 3 && saved.editor.selectedText == duplicate
                && !saved.hasUnsavedState, "070 disk jump selects UTF-16 content after emoji and CRLF")
        check(
            try Data(contentsOf: liveURL) == bytes && Data(contentsOf: savedURL) == disk,
            "070 captured and reviewed file bytes unchanged")
    }

    @MainActor private struct Sheet {
        let window: NSWindow
        let list: NSTableView
        let detail: NSTextView
        let status: AnnouncingLabel
        let refresh: NSButton
        let stop: NSButton
        let open: NSButton
        let cancel: NSButton

        init(_ parent: NSWindow) throws {
            try require(
                spinUntil("070 review appears") { parent.attachedSheet?.identifier?.rawValue == "dailyTasks.review" },
                "070 review is a sheet")
            window = try requireValue(parent.attachedSheet, "070 sheet")
            let views = DocumentChecks.descendants(try requireValue(window.contentView, "070 content"))
            func control<T: NSView>(_ suffix: String) throws -> T {
                try requireValue(
                    views.first { $0.identifier?.rawValue == "dailyTasks." + suffix } as? T, "070 " + suffix)
            }
            list = try control("list")
            detail = try control("detail")
            status = try control("status")
            refresh = try control("refresh")
            stop = try control("stop")
            open = try control("open")
            cancel = try control("cancel")
        }

        func waitForRows() throws {
            try require(
                spinUntil("070 tasks ready") {
                    list.numberOfRows == 5 && refresh.isEnabled && !stop.isEnabled && open.isEnabled
                        && window.firstResponder === list
                }, "070 task list has focus")
        }

        func key(_ code: UInt16, _ characters: String, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code), "070 key")
        }

        func stopAndRefresh() throws {
            // Dispatch both actions on one main-actor turn, before a tiny file can finish.
            let refreshAction = try requireValue(refresh.action, "070 Refresh action")
            let stopAction = try requireValue(stop.action, "070 Stop action")
            try require(
                NSApp.sendAction(refreshAction, to: refresh.target, from: refresh)
                    && stop.isEnabled && !open.isEnabled
                    && NSApp.sendAction(stopAction, to: stop.target, from: stop), "070 Stop dispatched")
            check(
                spinUntil("070 stopped") {
                    refresh.isEnabled && !stop.isEnabled && !open.isEnabled && list.numberOfRows == 0
                        && status.stringValue.contains("Refresh")
                }, "070 Stop drops late results and retains Refresh")
            refresh.performClick(nil)
            try waitForRows()
        }

        func inspect() throws {
            let first = list.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField
            check(
                first?.stringValue.contains("Errands.md") == true && first?.stringValue.contains("@due") == false
                    && detail.string.contains("@due(2027-01-15)"),
                "070 date shown once in list and literal marker in detail")
            check(
                [refresh, stop, open, cancel].map(\.title) == ["Refresh", "Stop", "Go to Task", "Cancel"],
                "070 sheet presents named actions")
            let controls: [NSView] = [list, detail, refresh, stop, open, cancel, status]
            check(
                controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "070 controls have accessible names")
            check(!status.stringValue.isEmpty && !detail.isEditable, "070 announced result and read-only detail")
            let content = try requireValue(window.contentView, "070 content")
            let original = window.appearance
            defer { window.appearance = original }
            window.setContentSize(window.contentMinSize)
            for (appearance, name) in [
                (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
            ] {
                window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                check(
                    controls.allSatisfy {
                        let view: NSView = $0.enclosingScrollView ?? $0
                        return !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
                            && content.bounds.contains(view.convert(view.bounds, to: content))
                    }, "070 minimum size fits in " + name)
                if let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    content.displayIfNeeded()
                    let bitmap = try requireValue(
                        content.bitmapImageRepForCachingDisplay(in: content.bounds), "070 bitmap")
                    content.cacheDisplay(in: content.bounds, to: bitmap)
                    let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "070 PNG")
                    try png.write(to: directory.appendingPathComponent("dailyTasks-" + name + ".png"), options: .atomic)
                }
            }
            window.sendEvent(try key(48, "\t"))
            check(window.firstResponder === detail, "070 Tab reaches detail")
            window.sendEvent(try key(48, "\t", shift: true))
            check(window.firstResponder === list, "070 reverse Tab reaches list")
            list.keyDown(with: try key(125, "\u{f701}"))
            check(
                list.selectedRow == 1 && detail.string.contains("Line 4"),
                "070 Down Arrow advances to exact repeated title")
        }

        func escape() throws {
            let event = try key(53, "\u{1b}")
            try require(
                cancel.keyEquivalent == "\u{1b}" && window.performKeyEquivalent(with: event), "070 Escape cancels")
            try require(spinUntil("070 dismissed") { window.sheetParent == nil }, "070 sheet dismissed")
        }
    }
}
