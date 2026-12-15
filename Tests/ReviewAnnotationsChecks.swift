// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func checkReviewAnnotations(in root: URL) throws {
        let phrase = "same 🍋e\u{301} שלום"
        let prefix = phrase + "\r\n\t"
        let data = Data((prefix + phrase + "\r\nprivate source text").utf8)
        let url = root.appendingPathComponent("Annotations + #1.md")
        try data.write(to: url, options: .withoutOverwriting)
        let doc = try TextOpenRequest(path: url.path, line: nil).open()
        defer { if !doc.isClosed { doc.close() } }
        let app = AppDelegate()
        let pane = try requireValue(doc.presentation, "119 source")
        let window = try requireValue(pane.hostWindow, "119 workspace")
        app.noteActive(pane)
        let editor = pane.activeEditor
        let start = prefix.utf8.count
        let end = start + phrase.utf8.count
        let store = ReviewAnnotationStore(url: root.appendingPathComponent("private-119/annotations.json"))

        func visit(_ note: ReviewAnnotation) throws -> TextDocument {
            var result: Result<TextDocument, Error>?
            Task { @MainActor in
                do { result = .success(try await note.visit()) } catch { result = .failure(error) }
            }
            try require(spinUntil("119 checked source") { result != nil }, "119 visit finished")
            return try requireValue(result, "119 visit").get()
        }

        window.makeFirstResponder(editor)
        _ = editor.setSelectionAnchor(0, caret: 0)
        rejects("119 empty selection") { _ = try ReviewAnnotationTarget(in: app) }
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)])
        rejects("119 multiple selections") { _ = try ReviewAnnotationTarget(in: app) }
        _ = editor.setSelectionAnchor(end, caret: start)
        let target = try ReviewAnnotationTarget(in: app)
        let note = ReviewAnnotation(location: target.location, comment: "Which version? 🐬")
        let captured = try note.link
        check(
            target.location.contains("Annotations%20%2B%20%231.md")
                && FileResidency.noFollowPath(captured.file.path).utf8.elementsEqual(
                    FileResidency.noFollowPath(url.path).utf8)
                && !note.appearsDetached, "119 canonical local path preserves escaped punctuation and remains attached")
        for invalid in ["Annotations%20+%20%231.md", "../Annotations%20%2B%20%231.md"] {
            rejects("119 refuses unescaped or traversing location") {
                var wrong = note
                wrong.location = target.location.replacingOccurrences(of: "Annotations%20%2B%20%231.md", with: invalid)
                _ = try wrong.link
            }
        }
        let library = ReviewAnnotationLibrary(notes: [note])
        try store.save(library, replacing: ReviewAnnotationLibrary())
        let stored = try Data(contentsOf: store.url)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        check(
            (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600
                && !String(decoding: stored, as: UTF8.self).contains("same")
                && !String(decoding: stored, as: UTF8.self).contains("private source text"),
            "119 private record omits passage and context")
        let alias = root.appendingPathComponent("linked-support")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let linked = ReviewAnnotationStore(url: alias.appendingPathComponent("private-119/annotations.json"))
        rejects("119 linked ancestor cannot read comments") { _ = try linked.read() }
        rejects("119 linked ancestor cannot update private file") {
            try linked.save(ReviewAnnotationLibrary(), replacing: library)
        }
        check(try Data(contentsOf: store.url) == stored, "119 unavailable path preserves prior library")
        let decoded = try store.read()
        check(
            try decoded.encoded() == stored && decoded.notes.first?.id == note.id,
            "119 private identity survives reload")
        rejects("119 blank comment") { try ReviewAnnotationLibrary.validateComment(" ") }
        rejects("119 excessive bytes") {
            try ReviewAnnotationLibrary.validateComment(String(repeating: "🐬", count: 513))
        }
        rejects("119 duplicate identity") { try ReviewAnnotationLibrary(notes: [note, note]).validate() }
        rejects("119 malformed location") {
            var invalid = note
            invalid.location += "&oops"
            try ReviewAnnotationLibrary(notes: [invalid]).validate()
        }
        let large = ReviewAnnotationLibrary(
            notes: (0..<500).map { index in
                ReviewAnnotation(
                    location: target.location, comment: "Review \(index)" + String(repeating: "é", count: 520))
            })
        let time = Date()
        let encoded = try large.encoded()
        let roundTrip = try ReviewAnnotationLibrary.decode(encoded)
        print("PERF 119 synthetic 500 annotations encode and decode ms \(Date().timeIntervalSince(time)*1000)")
        check(roundTrip.notes.count == 500, "119 full list round-trip")
        rejects("119 count limit") { try ReviewAnnotationLibrary(notes: large.notes + [note]).validate() }
        rejects("119 byte limit") { _ = try ReviewAnnotationLibrary.decode(Data(count: 1_048_577)) }

        _ = editor.setSelectionAnchor(0, caret: 0)
        _ = editor.configureTabWidth(8, useTabs: false)
        check(
            try visit(note) === doc && editor.selectionAnchor == end && editor.selectionCaret == start,
            "119 reversed second occurrence survives a tab-width change")
        let savedRecovery = doc.recoveryID
        let revision = editor.revision
        try inspectReviewAnnotations(app: app, store: store, doc: doc, note: note, start: start, end: end)
        check(
            try editor.revision == revision && doc.recoveryID == savedRecovery && editor.checkedUTF8Data == data
                && Data(contentsOf: url) == data && !doc.hasUnsavedState,
            "119 management preserves bytes, revision and recovery")

        doc.showWindows()
        window.makeFirstResponder(editor)
        pane.clone(nil)
        let split = try requireValue(pane.secondary, "119 clone")
        window.makeFirstResponder(split)
        _ = split.setSelectionAnchor(end, caret: start)
        let draft = try ReviewAnnotationTarget(in: app)
        pane.closeSplit(nil)
        var validation: Result<Void, Error>?
        Task { @MainActor in
            do { validation = .success(try await draft.validate(in: app)) } catch { validation = .failure(error) }
        }
        try require(spinUntil("119 retired split validation") { validation != nil }, "119 split check")
        rejects("119 retired view cannot publish a draft") { try requireValue(validation, "119 result").get() }
        check(try visit(note) === doc && editor.selectionAnchor == end, "119 published note survives clone retirement")
        _ = editor.setSelectionAnchor(0, caret: 0)
        editor.replaceSelection("new ")
        let selection = editor.selectionSnapshot
        check(note.appearsDetached, "119 changed context marked detached")
        rejects("119 no fuzzy matching after context edit") { _ = try visit(note) }
        check(selection == editor.selectionSnapshot, "119 detached visit preserves selection")
        _ = editor.setSelectionAnchor(end + 4, caret: start + 4)
        let updated = try ReviewAnnotationTarget(in: app)
        let live = ReviewAnnotation(location: updated.location, comment: "Unsaved")
        check(try visit(live) === doc, "119 edited version works in originating document")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.checkedUTF8Data == data, "119 visit leaves one original Undo")
        rejects("119 undone live revision detached") { _ = try visit(live) }
        doc.close()
        let cold = try visit(note)
        check(
            cold.editor.selectionAnchor == end && cold.editor.selectionCaret == start,
            "119 cold reopen restores exact selection")
        cold.close()

        let moved = root.appendingPathComponent("Moved review.md")
        try FileManager.default.moveItem(at: url, to: moved)
        rejects("119 moved file needs deliberate relocation") { _ = try visit(note) }
        try data.write(to: url, options: .atomic)
        rejects("119 equal-byte replacement remains detached") { _ = try visit(note) }
        let destination = try TextOpenRequest(path: moved.path, line: nil).open()
        defer { destination.close() }
        let relocatedPane = try requireValue(destination.presentation, "119 moved destination")
        app.noteActive(relocatedPane)
        relocatedPane.hostWindow?.makeFirstResponder(destination.editor)
        _ = destination.editor.setSelectionAnchor(0, caret: phrase.utf8.count)
        let relocated = try ReviewAnnotationTarget(in: app)
        var previous = try store.read()
        previous.notes = [note]
        try store.save(previous, replacing: store.read())
        var next = previous
        next.notes[0].resolved = true
        next.notes[0].location = relocated.location
        try store.save(next, replacing: previous)
        rejects("119 stale writer cannot restore old location") { try store.save(previous, replacing: previous) }
        check(
            try visit(next.notes[0]) === destination && next.notes[0].id == note.id && next.notes[0].resolved,
            "119 relocated note retains identity and resolution")
        _ = destination.editor.setSelectionAnchor(0, caret: 0)
        destination.editor.replaceSelection("additional ")
        var saved = false
        var failure: Error?
        destination.save(to: moved, ofType: "Plain Text", for: .saveOperation) {
            failure = $0
            saved = true
        }
        try require(spinUntil("119 normal save") { saved } && failure == nil, "119 changed fixture saved")
        rejects("119 saved changed version requires new location") { _ = try visit(next.notes[0]) }
        try store.save(ReviewAnnotationLibrary(), replacing: next)
        rejects("119 stale writer cannot resurrect deleted notes") { try store.save(next, replacing: next) }
        let malformed = Data("bad".utf8)
        try malformed.write(to: store.url, options: .atomic)
        rejects("119 malformed library rejected") { _ = try store.read() }
        rejects("119 malformed library never overwritten") {
            try store.save(library, replacing: ReviewAnnotationLibrary())
        }
        check(try Data(contentsOf: store.url) == malformed, "119 original malformed bytes remain")
    }

    @MainActor private static func inspectReviewAnnotations(
        app: AppDelegate, store: ReviewAnnotationStore, doc: TextDocument, note: ReviewAnnotation, start: Int, end: Int
    ) throws {
        let editor = doc.editor
        let clock = Date()
        let folder = store.url.standardizedFileURL.deletingLastPathComponent().path
        let displayStore = ReviewAnnotationStore(
            url: URL(fileURLWithPath: folder + "//./" + store.url.lastPathComponent, isDirectory: false))
        let traversal = ReviewAnnotationStore(
            url: URL(fileURLWithPath: folder + "/../private-119/" + store.url.lastPathComponent, isDirectory: false))
        rejects("119 parent traversal in private library path refused") { _ = try traversal.read() }
        ReviewAnnotationsPanel(app: app, store: displayStore).show()
        let panel = try requireValue(
            FormPanel.visible.first { $0.window.identifier?.rawValue == "annotations.manager" }, "119 manager")
        defer { panel.close() }
        let window = panel.window
        func control<T: NSView>(_ name: String, in owner: NSWindow? = nil) throws -> T {
            let views = descendants(try requireValue((owner ?? window).contentView, "119 content"))
            return try requireValue(
                views.first { $0.identifier?.rawValue == "annotations." + name } as? T, "119 " + name)
        }
        func button(_ name: String, in owner: NSWindow? = nil) throws -> NSButton { try control(name, in: owner) }
        func draft(_ name: String) throws -> NSWindow {
            try button(name).performClick(nil)
            try require(
                spinUntil("119 draft") { window.attachedSheet?.identifier?.rawValue == "annotations.draft" },
                "119 draft displayed")
            return try requireValue(window.attachedSheet, "119 sheet")
        }
        func finish(_ sheet: NSWindow, _ action: String) throws {
            try button(action, in: sheet).performClick(nil)
            try require(
                spinUntil("119 draft dismissed") { try window.attachedSheet == nil && button("add").isEnabled },
                "119 manager restored")
        }
        let list: NSTableView = try control("list")
        let detail: NSTextView = try control("detail")
        let status: AnnouncingLabel = try control("status")
        try require(spinUntil("119 loaded") { list.numberOfRows == 1 && list.isEnabled }, "119 list loaded")
        print("PERF 119 manager to first list ms \(Date().timeIntervalSince(clock)*1000)")
        check(
            detail.string.contains(note.comment) && status.stringValue.contains("Unresolved"),
            "119 initial status and comment")
        let controls: [NSView] =
            [list, detail]
            + (try ["add", "edit", "filter", "resolve", "relocate", "delete", "close", "visit"].map { try button($0) })
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "119 accessible control names")
        window.setContentSize(window.contentMinSize)
        let content = try requireValue(window.contentView, "119 content")
        content.layoutSubtreeIfNeeded()
        check(
            controls.allSatisfy {
                let item = $0.enclosingScrollView ?? $0
                return !item.visibleRect.isEmpty && content.bounds.contains(item.convert(item.bounds, to: content))
            }, "119 controls fit minimum window")
        try recordReviewAppearances(window, as: "119-review")
        func tab(_ reverse: Bool) throws {
            let event = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: reverse ? [.shift] : [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t",
                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48), "119 tab")
            window.sendEvent(event)
        }
        window.makeFirstResponder(list)
        try tab(false)
        check(window.firstResponder === detail, "119 Tab reaches full comment")
        try tab(true)
        check(window.firstResponder === list, "119 Shift-Tab returns to list")
        let resolve = try button("resolve")
        try require(resolve.sendAction(resolve.action, to: resolve.target), "119 begin explicit resolution")
        try require(ReviewAnnotationsPanel.blocksQuit(), "119 pending write blocks Quit")
        check(app.applicationShouldTerminate(NSApp) == .terminateCancel, "119 Quit during private write refused")
        try require(
            spinUntil("119 resolved") { try button("resolve").title == "Reopen" && list.isEnabled },
            "119 resolved state")
        check(
            try store.read().notes[0].resolved && status.stringValue.contains("Resolved"),
            "119 resolution persisted and announced")
        try button("filter").performClick(nil)
        check(list.numberOfRows == 0 && !detail.isEditable, "119 unresolved filter excludes resolved row")
        try button("filter").performClick(nil)
        try button("resolve").performClick(nil)
        try require(
            spinUntil("119 reopened") { try button("resolve").title == "Resolve" && list.isEnabled }, "119 reopened")
        check(try !store.read().notes[0].resolved, "119 reopened state persists")
        let edit = try draft("edit")
        let field: NSTextField = try control("comment", in: edit)
        edit.makeFirstResponder(nil)
        field.stringValue = "Private draft"
        try require(ReviewAnnotationsPanel.blocksQuit(), "119 draft blocks Quit")
        check(
            app.applicationShouldTerminate(NSApp) == .terminateCancel && field.stringValue == "Private draft"
                && window.attachedSheet === edit, "119 Quit preserves private input")
        check(
            !field.isAutomaticTextCompletionEnabled && !field.allowsWritingTools,
            "119 private input disables completion and Writing Tools")
        try recordReviewAppearances(edit, as: "119-quit-draft")
        field.stringValue = " "
        try button("apply", in: edit).performClick(nil)
        check(
            try window.attachedSheet === edit && store.read().notes[0].comment == note.comment,
            "119 invalid edit retains sheet")
        try finish(edit, "cancel")
        let remove = try draft("delete")
        let delete = try button("apply", in: remove)
        check(delete.hasDestructiveAction && delete.keyEquivalent != "\r", "119 Return cannot delete")
        try recordReviewAppearances(remove, as: "119-deletion")
        try finish(remove, "cancel")
        check(try store.read().notes.count == 1, "119 cancelling deletion preserves note")
        let add = try draft("add")
        let input: NSTextField = try control("comment", in: add)
        add.makeFirstResponder(nil)
        input.stringValue = "Second reviewer"
        try recordReviewAppearances(add, as: "119-add")
        try finish(add, "apply")
        check(try list.numberOfRows == 2 && store.read().notes.last?.comment == input.stringValue, "119 explicit add")
        _ = editor.setSelectionAnchor(0, caret: 4)
        let relocate = try draft("relocate")
        relocate.setContentSize(relocate.contentMinSize)
        relocate.contentView?.layoutSubtreeIfNeeded()
        let previous: NSTextView = try control("detail", in: relocate)
        let destination: NSTextView = try control("destination", in: relocate)
        let path = try WorkspaceReferencePresentation.singleLine(note.link.file.path)
        check(
            previous.string.hasPrefix("Line 2, column ")
                && previous.string.contains("\n" + path + "\n\nSecond reviewer")
                && destination.string.hasPrefix("Line 1, column 1 to line 1, column 5\n" + path)
                && [previous, destination].allSatisfy {
                    $0.visibleRect.minY <= 1 && $0.visibleRect.height >= 24
                        && $0.enclosingScrollView?.hasVerticalScroller == true
                }, "119 both endpoint lines visible before full scrollable paths and prior comment")
        try recordReviewAppearances(relocate, as: "119-relocate")
        try finish(relocate, "apply")
        let updated = try requireValue(store.read().notes.last, "119 relocated note")
        check(
            try updated.link.anchor.line == 1 && updated.comment == "Second reviewer", "119 deliberate relocation only")
        _ = editor.setSelectionAnchor(0, caret: 0)
        window.makeFirstResponder(list)
        let enter = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
            "119 Return")
        list.keyDown(with: enter)
        try require(
            spinUntil("119 inspect") { list.isEnabled && editor.selectionCaret == 4 }, "119 show selected passage")
        check(
            editor.selectionAnchor == 0 && editor.selectionCaret == 4,
            "119 Return navigates to explicitly relocated range")
        window.makeKeyAndOrderFront(nil)
        let confirmed = try draft("delete")
        try finish(confirmed, "apply")
        check(
            try list.numberOfRows == 1 && store.read().notes.first?.id == note.id,
            "119 confirmed deletion removes selected ID only")
        let stale = try draft("add")
        let staleText: NSTextField = try control("comment", in: stale)
        stale.makeFirstResponder(nil)
        staleText.stringValue = "Keep this draft"
        _ = editor.setSelectionAnchor(end, caret: start)
        try button("apply", in: stale).performClick(nil)
        try require(spinUntil("119 stale refused") { try button("apply", in: stale).isEnabled }, "119 stale guard")
        check(
            try window.attachedSheet === stale && staleText.stringValue == "Keep this draft"
                && store.read().notes.count == 1, "119 changed selection preserves draft without publishing")
        try finish(stale, "cancel")
        do {
            let physical = URL(fileURLWithPath: FileResidency.noFollowPath(store.url.path), isDirectory: false)
            let before = try Data(contentsOf: physical)
            let library = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(physical), from: physical, as: .utf8, display: false)
            defer { library.close() }
            try require(resolve.sendAction(resolve.action, to: resolve.target), "119 request update of open library")
            try require(spinUntil("119 open library refusal") { list.isEnabled }, "119 update completed")
            check(
                try !panel.validation.isHidden && panel.validation.stringValue.contains("Close the annotation library")
                    && Data(contentsOf: physical) == before && library.editor.checkedUTF8Data == before
                    && !library.hasUnsavedState,
                "119 open library via system alias refuses publishing and preserves bytes")
        }
        check(try button("close").keyEquivalent == "\u{1b}", "119 Escape closes review")
        window.cancelOperation(nil)
        check(!window.isVisible && !ReviewAnnotationsPanel.blocksQuit(), "119 review dismissed without a Quit hold")
    }
}
