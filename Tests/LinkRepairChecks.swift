// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum LinkRepairChecks {
    private static func finish<T>(_ operation: @escaping @MainActor () async throws -> T) throws -> T {
        var outcome: Result<T, Error>?
        Task { @MainActor in
            do { outcome = .success(try await operation()) } catch { outcome = .failure(error) }
        }
        try require(spinUntil(timeout: 15, "repair result") { outcome != nil }, "repair completed")
        return try requireValue(outcome, "repair outcome").get()
    }

    private static func rename(_ doc: TextDocument, to file: URL) throws {
        var done = false, failure: String?
        let old = try requireValue(doc.diskURL, "rename source")
        doc.changeLocation(from: old, to: file) {
            failure = $0
            done = true
        }
        try require(spinUntil("rename for repair") { done }, "rename completed")
        try require(failure == nil, "successful rename for repair \(failure ?? "")")
    }

    static func run(_ root: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let base = TextDocument.canonicalDiskURL(root)
        let old = base.appendingPathComponent("Guide.md"), file = base.appendingPathComponent("New #.md")
        let source = base.appendingPathComponent("Notes.md")
        let targetBytes = Data("# Town\r\n".utf8)
        try targetBytes.write(to: old)
        let target = try TextOpenRequest(path: old.path, line: nil).open()
        defer { target.close() }
        check(LinkRepair(target) == nil, "a file without a TextTank rename has no repair authority")
        try rename(target, to: file)
        let repair = try requireValue(LinkRepair(target), "same-directory repair")
        try require(repair.valid(), "verified fresh rename")
        let content = "Snow 雪\r\n[visit](Guide.md#town \"Day\")\r\n[map](Guide.md)\r\n"
        let expected = content.replacingOccurrences(of: "Guide.md", with: "New%20%23.md")
        let format = FileFormat(encoding: .utf16BE, bom: true)
        let disk = try FileCodec.encode(content, format: format)
        try disk.write(to: source)
        func scan() throws -> ReferenceSearch {
            try finish {
                try await ReferenceSearch.scan(
                    root: base, target: old, fragment: nil, progress: Progress(totalUnitCount: 1), excluding: file)
            }
        }
        func proposal() throws -> RepairPlan {
            let report = try scan()
            return try requireValue(RepairPlan.make(report.hits, from: old, to: file), "complete proposal")
        }
        let cold = try proposal()
        try require(cold.edits.count == 2, "both incoming locations")
        let count = NSDocumentController.shared.documents.count
        try targetBytes.write(to: old, options: .withoutOverwriting)
        check(!repair.valid(), "even identical bytes at a reused prior path prevent repair")
        rejects("old path reuse stops cold opening") { try finish { try await repair.apply(cold) } }
        try fs.removeItem(at: old)
        try fs.createSymbolicLink(at: old, withDestinationURL: base.appendingPathComponent("Missing.md"))
        check(!repair.valid(), "a dangling link also occupies the prior name")
        try fs.removeItem(at: old)
        rejects("cancel before opening") {
            try finish {
                withUnsafeCurrentTask { $0?.cancel() }
                try await repair.apply(cold)
            }
        }
        rejects("a removed workspace prevents repair") { try finish { try await repair.apply(cold) { false } } }
        check(NSDocumentController.shared.documents.count == count, "failed checks publish no referring documents")
        try disk.write(to: source, options: .atomic)
        rejects("a different source with identical bytes cannot authorize edits") {
            try finish { try await repair.apply(cold) }
        }
        let verified = try proposal()
        let start = ProcessInfo.processInfo.systemUptime
        try finish { try await repair.apply(verified) }
        print("LINK_REPAIR cold two edits, \((ProcessInfo.processInfo.systemUptime - start) * 1000) ms")
        let doc = try requireValue(NSDocumentController.shared.document(for: source) as? TextDocument, "repaired tab")
        defer { doc.close() }
        check(
            doc.hasUnsavedState && doc.editor.checkedUTF8Data == Data(expected.utf8) && doc.format == format,
            "one open unsaved editor preserves text, Unicode, CRLF, title, fragment and encoding")
        check(
            try Data(contentsOf: source) == disk && Data(contentsOf: file) == targetBytes
                && !fs.fileExists(atPath: old.path),
            "repair writes neither file and keeps the rename")
        doc.flushRecovery()
        check(
            try TextDocument.recovery.load(id: doc.recoveryID).text.utf8.elementsEqual(expected.utf8),
            "ordinary recovery includes the exact unsaved repair")
        _ = doc.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(doc.editor.checkedUTF8Data == Data(content.utf8) && !doc.hasUnsavedState, "one Undo restores both paths")
        _ = doc.editor.executeCommand(EditorCommand.redo.nativeIdentifier)
        check(doc.editor.checkedUTF8Data == Data(expected.utf8), "one Redo restores the complete repair")
        _ = doc.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        let live = try proposal()
        doc.editor.readOnly = true
        rejects("a read-only editor stays unchanged") { try finish { try await repair.apply(live) } }
        doc.editor.readOnly = false
        let partial = RepairPlan(hit: live.hit, edits: Array(live.edits.prefix(1)))
        rejects("a partial plan is rejected against the complete live Markdown") {
            try finish { try await repair.apply(partial) }
        }
        check(doc.editor.checkedUTF8Data == Data(content.utf8) && !doc.hasUnsavedState, "rejections add no edits")
        let pane = try requireValue(doc.presentation, "referring tab")
        pane.clone(nil)
        let clone = try requireValue(pane.secondary, "a clone of the referring tab")
        _ = clone.setSelectionAnchor(0, caret: 0)
        clone.replaceSelection("Draft ")
        rejects("a clone edit invalidates the original review") { try finish { try await repair.apply(live) } }
        let dirty = try proposal()
        try finish { try await repair.apply(dirty) }
        check(
            clone.checkedUTF8Data == Data(("Draft " + expected).utf8)
                && NSDocumentController.shared.documents.count == count + 1,
            "a new review edits the shared dirty source once")
        _ = clone.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(doc.editor.checkedUTF8Data == Data(("Draft " + content).utf8), "Undo retains the earlier draft")
        _ = clone.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(!doc.hasUnsavedState && target.diskURL == file, "the previous Undo and renamed target survive")
        let many = String(repeating: "[x](Guide.md)\n\n", count: ReferenceSearch.maximumHits + 1)
        try Data(many.utf8).write(to: base.appendingPathComponent("Z.md"))
        let capped = try scan()
        check(
            capped.limited && capped.skipped > 0 && capped.hits.count == 2
                && capped.hits.allSatisfy { $0.file == source },
            "a capped repair keeps only complete source files")
        _ = target.editor.setSelectionAnchor(0, caret: 0)
        target.editor.replaceSelection("Changed ")
        check(!repair.valid(), "an edited rename target invalidates its review")
        _ = target.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        try targetBytes.write(to: old, options: .withoutOverwriting)
        let other = try TextOpenRequest(path: old.path, line: nil).open()
        defer { other.close() }
        try rename(other, to: base.appendingPathComponent("Second.md"))
        check(
            LinkRepair(target) == nil && LinkRepair(other) == nil,
            "two historical moves from one path leave both repair choices ambiguous")
        let directory = base.appendingPathComponent("Elsewhere", isDirectory: true)
        try fs.createDirectory(at: directory, withIntermediateDirectories: false)
        try rename(other, to: directory.appendingPathComponent("Second.md"))
        check(LinkRepair(other) == nil, "moving to another folder is outside the rename workflow")
    }
}
