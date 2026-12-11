// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// 031: the conflict queue lists each open document with a pending external change once, and
/// its Keep Both reuses the document's own reviewed path. Synthetic files only.
@MainActor enum ConflictQueueChecks {
    static func run(in root: URL) throws {
        let folder = root.appendingPathComponent("conflict-queue", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("queue.txt")
        let saved = Data("first\n".utf8)
        try saved.write(to: file)
        let doc = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(file), from: file, as: .utf8, display: false)
        defer { doc.close() }
        let pane = try requireValue(doc.presentation, "queue document view")
        let window = try requireValue(pane.hostWindow, "queue document window")
        let delegate = AppDelegate()
        func activate() {
            let previous = NSApp.delegate
            NSApp.delegate = delegate
            defer { NSApp.delegate = previous }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }
        func waitFor(_ message: String) {
            _ = spinUntil(timeout: 1, message) { doc.externalFile.notice?.contains(message) == true }
        }
        // A second, unchanged document must never appear in the list.
        let quietFile = folder.appendingPathComponent("quiet.txt")
        try Data("quiet\n".utf8).write(to: quietFile)
        let quiet = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(quietFile), from: quietFile, as: .utf8, display: false)
        defer { quiet.close() }

        pane.clone(nil)
        check(pane.secondary?.sharesDocument(with: doc.editor) == true, "031 fixture opens a real cloned editor")
        _ = doc.editor.replaceSelection("my unsaved edit")
        var dirty = doc.editor.text
        try Data("second\n".utf8).write(to: file, options: .atomic)
        pane.host.activate(pane, focus: false)
        waitFor("Changed on disk")

        var settled = false
        doc.externalFile.check(prioritized: true) { settled = true }
        check(
            spinUntil(timeout: 1, "check completion") { settled },
            "031 a check reports completion only after its notice is settled")

        let rows = ConflictQueue.rows()
        let mine = rows.filter { $0.id == doc.runtimeID }
        check(
            mine.count == 1 && rows.count == Set(rows.map(\.id)).count,
            "031 one row per open document with a pending change, clones included")
        check(
            !rows.contains { $0.id == quiet.runtimeID },
            "031 an unchanged document is not listed")
        check(
            mine.first?.offersReload == true && mine.first?.offersKeepBoth == true
                && mine.first?.notice == "Changed on disk",
            "031 the row offers the document's own Reload and Keep Both with its current notice")
        check(
            mine.first?.title.contains("Edited") == true
                && mine.first?.path == TextDocument.canonicalDiskURL(file).path,
            // \(mine.first?.title ?? "none") \(mine.first?.path ?? "none")
            "031 the row names the edited document and its path")

        delegate.reviewConflicts(nil)
        let queue = try requireValue(
            NSApp.windows.first { $0.identifier?.rawValue == "conflictQueue" && $0.isVisible },
            "031 menu command opens the conflict queue")
        defer { if queue.isVisible { queue.performClose(nil) } }
        let controls = WorkspaceBrowserChecks.descendants(try requireValue(queue.contentView, "031 queue content"))
        let table = try requireValue(
            controls.compactMap { $0 as? NSTableView }.first { $0.identifier?.rawValue == "conflictQueue.list" },
            "031 conflict table")
        func select(_ document: TextDocument) throws {
            let row = try requireValue(
                (0..<table.numberOfRows).first { row in
                    let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true)
                    return cell?.identifier?.rawValue
                        == "conflictQueue.document." + document.runtimeID.rawValue.uuidString
                },
                "031 queue renders the target fixture row")
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        try select(doc)
        let keep = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "conflictQueue.keepBoth" },
            "031 Keep Both button")
        let reload = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "conflictQueue.reload" },
            "031 Reload button")
        let show = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "conflictQueue.show" },
            "031 Show Document button")
        let status = try requireValue(
            controls.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "conflictQueue.status" },
            "031 queue feedback")
        try recordReviewAppearances(queue, as: "031-conflict-queue")
        let before = Set(NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.runtimeID })

        try require(keep.isEnabled && reload.isEnabled && show.isEnabled, "031 fixture actions begin enabled")
        let resume = DispatchSemaphore(value: 0)
        let inspect = doc.externalFile.inspect
        doc.externalFile.inspect = { url, expected, known in
            _ = resume.wait(timeout: .now() + 2)
            return inspect(url, expected, known)
        }
        keep.performClick(nil)
        do {
            try Data("third\n".utf8).write(to: file, options: .atomic)
        } catch {
            resume.signal()
            throw error
        }
        resume.signal()
        doc.externalFile.inspect = inspect
        check(
            spinUntil(timeout: 2, "stale disk row completes") { keep.isEnabled }
                && status.stringValue.contains("changed during review") && doc.editor.text == dirty
                && NSDocumentControllerCopy.first(notIn: before, text: "third\n") == nil,
            "031 a still-actionable replacement is refused by the actual Keep Both button")
        NSDocumentControllerCopy.first(notIn: before, text: "third\n")?.close()

        _ = doc.editor.replaceSelection("later edit")
        dirty = doc.editor.text
        reload.performClick(nil)
        check(
            spinUntil(timeout: 2, "stale editor row completes") { reload.isEnabled }
                && window.attachedSheet == nil && doc.editor.text == dirty,
            "031 a later editor revision is refused before asking to Reload")
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }

        try Data("second\n".utf8).write(to: file, options: .atomic)
        // A stale observation remains stale even if the notice and available actions look identical.
        var checked = false
        doc.externalFile.check(prioritized: true) { checked = true }
        _ = spinUntil(timeout: 2, "updated disk check completes") { checked }
        delegate.reviewConflicts(nil)
        check(keep.isEnabled, "031 the same explicit command can be retried after review")
        keep.performClick(nil)
        let opened = spinUntil(timeout: 2, "Keep Both opens the disk copy") {
            NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.contains {
                !before.contains($0.runtimeID) && $0.editor.text == "second\n"
            }
        }
        let copy = NSDocumentControllerCopy.first(notIn: before, text: "second\n")
        defer { copy?.close() }
        check(
            opened && copy != nil,
            "031 Keep Both opens the changed disk bytes as a separate unsaved document")
        check(
            doc.editor.text == dirty && doc.isDocumentEdited && doc.fileURL == file
                && (try? Data(contentsOf: file)) == Data("second\n".utf8),
            "031 Keep Both leaves the original edits and the disk file unchanged")
        check(
            doc.externalFile.notice == "Changed on disk",
            "031 the original still waits for its own decision after Keep Both")

        queue.makeKeyAndOrderFront(nil)
        show.performClick(nil)
        let focus = doc.presentation?.keyboardFocusView
        check(
            queue.isVisible && !queue.isKeyWindow && pane.host.active?.document === doc
                && (window.firstResponder === focus
                    || ((window.firstResponder as? NSView).map { responder in
                        focus.map { responder.isDescendant(of: $0) } ?? false
                    } ?? false)),
            "031 Show Document returns focus to the workspace and keeps the queue open; "
                + "active=\(pane.host.active?.document === doc) responder=\(String(describing: window.firstResponder)) "
                + "queueVisible=\(queue.isVisible) queueKey=\(queue.isKeyWindow)")

        queue.makeKeyAndOrderFront(nil)
        reload.performClick(nil)
        let sheetAppeared = spinUntil(timeout: 2, "dirty reload confirmation") { window.attachedSheet != nil }
        check(sheetAppeared, "031 dirty Reload reaches the original confirmation sheet")
        if let sheet = window.attachedSheet {
            let cancel = WorkspaceBrowserChecks.descendants(try requireValue(sheet.contentView, "031 sheet content"))
                .compactMap { $0 as? NSButton }.first { $0.title == "Keep Editing" }
            try requireValue(cancel, "031 Keep Editing button").performClick(nil)
        }
        check(
            spinUntil(timeout: 2, "dirty reload cancels") { window.attachedSheet == nil }
                && doc.editor.text == dirty && (try? Data(contentsOf: file)) == Data("second\n".utf8),
            "031 cancelling Reload preserves disk bytes and the editor revision")

        _ = quiet.editor.replaceSelection("keep my background edit")
        let quietEditor = quiet.editor.utf8Data
        try Data("updated background\n".utf8).write(to: quietFile, options: .atomic)
        var checkedBackground = false
        quiet.externalFile.check(prioritized: true) { checkedBackground = true }
        try require(
            spinUntil(timeout: 2, "background change is listed") { checkedBackground && table.numberOfRows >= 2 },
            "031 fixture has two changed files")
        try select(quiet)
        try require(keep.isEnabled && pane.host.active?.document === doc, "031 inactive target offers Keep Both")
        let priorCopies = Set(NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.runtimeID })
        keep.performClick(nil)
        check(
            spinUntil(timeout: 2, "background Keep Both creates the reviewed copy") {
                NSDocumentControllerCopy.first(notIn: priorCopies, text: "updated background\n") != nil
            } && quiet.editor.utf8Data == quietEditor,
            "031 Keep Both acts on the clicked inactive row and keeps its edited buffer")
        NSDocumentControllerCopy.first(notIn: priorCopies, text: "updated background\n")?.close()

        try select(doc)
        let done = try requireValue(
            controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "conflictQueue.done" },
            "031 Done button")
        let finishCheck = DispatchSemaphore(value: 0)
        doc.externalFile.inspect = { url, expected, known in
            _ = finishCheck.wait(timeout: .now() + 2)
            return inspect(url, expected, known)
        }
        keep.performClick(nil)
        try require(!keep.isEnabled, "031 action is awaiting its fresh check")
        done.performClick(nil)
        doc.externalFile.inspect = inspect
        finishCheck.signal()
        var closedCheckCompleted = false
        doc.externalFile.check(prioritized: true) { closedCheckCompleted = true }
        check(
            spinUntil(timeout: 2, "the check settles after the queue closes") { closedCheckCompleted }
                && !queue.isVisible && doc.editor.text == dirty
                && NSDocumentControllerCopy.first(notIn: priorCopies, text: "second\n") == nil,
            "031 Done releases the queue and prevents its pending action from opening a late copy")

        // When the disk returns to the bytes the document was saved from, the row clears.
        try saved.write(to: file, options: .atomic)
        pane.host.activate(pane, focus: false)
        _ = spinUntil(timeout: 1, "notice clears") { doc.externalFile.notice == nil }
        check(
            !ConflictQueue.rows().contains { $0.id == doc.runtimeID },
            "031 a resolved change leaves the queue")
    }
}

@MainActor private enum NSDocumentControllerCopy {
    static func first(notIn before: Set<DocumentID>, text: String) -> TextDocument? {
        NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.first {
            !before.contains($0.runtimeID) && $0.editor.text == text
        }
    }
}
