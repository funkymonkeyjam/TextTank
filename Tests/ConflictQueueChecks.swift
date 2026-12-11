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

        _ = doc.editor.replaceSelection("my unsaved edit")
        let dirty = doc.editor.text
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

        let before = Set(NSDocumentController.shared.documents.compactMap { ($0 as? TextDocument)?.runtimeID })
        doc.externalFile.keepBoth()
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

        // When the disk returns to the bytes the document was saved from, the row clears.
        try saved.write(to: file, options: .atomic)
        pane.host.activate(pane, focus: false)
        _ = spinUntil(timeout: 1, "notice clears") { doc.externalFile.notice == nil }
        check(
            !ConflictQueue.rows().contains { $0.id == doc.runtimeID },
            "031 a resolved change leaves the queue")
        _ = window
    }
}

@MainActor private enum NSDocumentControllerCopy {
    static func first(notIn before: Set<DocumentID>, text: String) -> TextDocument? {
        NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.first {
            !before.contains($0.runtimeID) && $0.editor.text == text
        }
    }
}
