// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankCore
@testable import TextTankRuntime

extension WorkspaceBrowserChecks {
    @MainActor static func collectionPanelChecks(_ root: URL) throws {
        let fm = FileManager.default, folder = root.appendingPathComponent("Work", isDirectory: true)
        let nested = folder.appendingPathComponent("Drafts", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let tag = "Café, ملاحظات"
        func fixture(_ name: String, tagged: Bool = true) throws -> URL {
            var url = nested.appendingPathComponent(name)
            try Data("Keep these bytes.\r\n".utf8).write(to: url, options: .withoutOverwriting)
            if tagged {
                var values = URLResourceValues()
                values.tagNames = [tag]
                try url.setResourceValues(values)
            }
            return url
        }
        let target = try fixture("Notes.md")
        _ = try fixture("untagged.md", tagged: false)
        _ = try fixture("Notes.txt")
        let old = try fixture("old.md")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: old.path)
        let store = SmartCollectionStore(url: root.appendingPathComponent("private/collections.json"))
        var roots = [folder], opened: [CollectionMember] = []
        let panel = SmartCollectionsPanel(store: store, roots: { roots }, open: { _, member in opened.append(member) })
        let window = panel.window
        defer { window.close() }
        func wait(_ label: String, _ ready: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while !ready(), ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            try require(ready(), "043 " + label)
        }
        func control<T: NSView>(_ id: String, in parent: NSWindow) throws -> T {
            let content = try requireValue(parent.contentView, "043 content")
            return try requireValue(
                descendants(content).first { $0.identifier?.rawValue == "collection." + id } as? T, "043 " + id)
        }
        func key(_ code: UInt16, _ text: String, in parent: NSWindow) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: parent.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false, keyCode: code), "043 key")
        }
        panel.show()
        let new: NSButton = try control("new", in: window)
        let edit: NSButton = try control("edit", in: window)
        let delete: NSButton = try control("delete", in: window)
        let open: NSButton = try control("open", in: window)
        let table: NSTableView = try control("list", in: window)
        let picker: NSPopUpButton = try control("picker", in: window)
        let status: NSTextField = try control("status", in: window)
        try wait("new available") { window.isVisible && new.isEnabled }
        check(table.numberOfRows == 0 && !open.isEnabled && !delete.isEnabled, "043 initial empty state")
        new.performClick(nil)
        try wait("New sheet") { window.attachedSheet?.identifier?.rawValue == "collection.sheet" }
        let sheet = try requireValue(window.attachedSheet, "043 sheet")
        let name: NSTextField = try control("name", in: sheet)
        let scope: NSPopUpButton = try control("root", in: sheet)
        let suffix: NSTextField = try control("extension", in: sheet)
        let tagField: NSTextField = try control("tag", in: sheet)
        let enabled: NSButton = try control("dateEnabled", in: sheet)
        let date: NSDatePicker = try control("date", in: sheet)
        let save: NSButton = try control("save", in: sheet)
        let controls: [NSView] = [
            new, edit, open, delete, table, picker, name, scope, suffix, tagField, enabled, date, save
        ]
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "043 named controls")
        check(
            sheet.firstResponder === name.currentEditor() && name.currentEditor() != nil
                && scope.selectedItem?.representedObject == nil, "043 name focus and no implicit root")
        name.stringValue = "Drafts · قريبًا"
        let choice = try requireValue(
            scope.itemArray.first(where: { ($0.representedObject as? URL)?.path == folder.path }), "043 scoped folder")
        scope.select(choice)
        _ = scope.sendAction(scope.action, to: scope.target)
        suffix.stringValue = "md"
        tagField.stringValue = tag
        enabled.performClick(nil)
        date.dateValue = Date().addingTimeInterval(-86400)
        check(scope.title.contains("Work"), "043 selected folder name remains visible in the choice")
        try recordReviewAppearances(sheet, as: "043-editor")
        save.performClick(nil)
        try wait("live after save") { window.attachedSheet == nil && table.numberOfRows == 1 && edit.isEnabled }
        let original = try requireValue(try store.read().first, "043 saved criteria")
        check(
            original.filters.tag == tag && original.filters.modifiedSince != nil && original.fileExtension == "md"
                && original.root.path == folder.path && original.id == picker.selectedItem?.representedObject as? UUID,
            "043 saved criteria and picker agree")
        table.selectRowIndexes([0], byExtendingSelection: false)
        window.makeFirstResponder(table)
        try wait("Open enabled") { open.isEnabled }
        table.keyDown(with: try key(36, "\r", in: window))
        try wait("Return opens") { opened.count == 1 }
        check(opened[0].url.path == target.path, "043 Return opens only the qualifying file")
        try require(
            window.makeFirstResponder(table) && window.firstResponder === table,
            "043 list has keyboard focus before automatic update")
        let earlier = try fixture("A.md")
        try wait("insert before selection") { table.numberOfRows == 2 && open.isEnabled }
        check(window.firstResponder === table, "043 live refresh retains list focus")
        try recordReviewAppearances(window, as: "043-live")
        open.performClick(nil)
        try wait("open after reorder") { opened.count == 2 }
        check(opened[1].url.path == target.path, "043 refresh preserves selection by file identity")
        try fm.removeItem(at: target)
        let replacement = try fixture("Notes.md", tagged: false)
        open.performClick(nil)
        try wait("automatic membership change") { table.numberOfRows == 1 && !open.isEnabled }
        check(opened.count == 2 && table.selectedRow == -1, "043 stale row cannot open a replacement or its neighbor")
        edit.performClick(nil)
        try wait("Edit sheet") { window.attachedSheet != nil }
        let change = try requireValue(window.attachedSheet, "043 edit")
        let changedName: NSTextField = try control("name", in: change)
        changedName.stringValue = "Do not save"
        try require(change.performKeyEquivalent(with: key(53, "\u{1b}", in: change)), "043 Escape cancels edit")
        try wait("cancel edited definition") { window.attachedSheet == nil }
        check(try store.read() == [original], "043 Cancel keeps saved definition")
        edit.performClick(nil)
        try wait("edit again") { window.attachedSheet != nil }
        let rename = try requireValue(window.attachedSheet, "043 rename")
        let revised: NSTextField = try control("name", in: rename)
        let update: NSButton = try control("save", in: rename)
        let preserved: NSPopUpButton = try control("root", in: rename)
        try require(
            (preserved.selectedItem?.representedObject as? URL)?.path == folder.path,
            "043 editing through live updates retains the reviewed workspace folder")
        revised.stringValue = "Edited collection"
        update.performClick(nil)
        try wait("edited collection refresh") {
            window.attachedSheet == nil && table.numberOfRows == 1 && panel.hasCurrentResults
        }
        let edited = try requireValue(try store.read().first, "043 updated collection")
        check(
            edited.name == "Edited collection" && edited.id == original.id && edited.filters == original.filters
                && edited.identity == original.identity, "043 edit preserves identity and criteria")
        let refresh: NSButton = try control("refresh", in: window)
        try require(window.makeFirstResponder(refresh), "043 focus Refresh")
        let extra = try fixture("BBB.md")
        try wait("second live refresh") { table.numberOfRows == 2 }
        check(window.firstResponder === refresh, "043 background updates leave another control focused")
        try fm.removeItem(at: extra)
        try wait("second live removal") { table.numberOfRows == 1 }
        roots = []
        panel.rootsChanged()
        try wait("removed scope inactive") { table.numberOfRows == 0 && !open.isEnabled && !status.stringValue.isEmpty }
        try recordReviewAppearances(window, as: "043-unavailable")
        window.close()
        roots = [folder]
        _ = try fixture("New.md")
        panel.show()
        try wait("fresh on reopen") { table.numberOfRows == 2 && delete.isEnabled }
        delete.performClick(nil)
        try wait("confirm removal") { window.attachedSheet != nil }
        let confirm: NSButton = try control("confirmDelete", in: requireValue(window.attachedSheet, "043 confirmation"))
        try require(confirm.hasDestructiveAction && confirm.keyEquivalent.isEmpty, "043 deletion is explicit")
        confirm.performClick(nil)
        try wait("deleted") { window.attachedSheet == nil && table.numberOfRows == 0 && !delete.isEnabled }
        check(
            try store.read().isEmpty && Data(contentsOf: earlier) == Data("Keep these bytes.\r\n".utf8)
                && FinderTags.read(earlier) == [tag] && FinderTags.read(replacement).isEmpty,
            "043 deletion leaves files and Finder metadata intact")
    }
}
