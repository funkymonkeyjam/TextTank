// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// 036: each comparison side names its source and where edits can go, in visible and accessible
/// words that refresh cannot blur.
@MainActor enum CompareProvenanceChecks {
    private static func snapshot(_ text: String, _ name: String) throws -> TextSnapshot {
        try TextSnapshot(
            bytes: Data(text.utf8), source: .file(UUID()), label: name, inputScope: .comparison)
    }
    static func run(in root: URL) throws {
        let folder = root.appendingPathComponent("compare-provenance", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.txt"), b = folder.appendingPathComponent("b.txt")
        let service = CompareService()
        let diskLeft = CompareSource(snapshot: try snapshot("a\n", "a.txt"), input: .file(a))
        let historyRight = CompareSource(
            snapshot: try snapshot("b\n", "b.txt — earlier version"), input: .snapshot(try snapshot("b\n", "b")),
            provenance: .localHistory)
        let controller = CompareController(service: service, original: diskLeft, modified: historyRight)
        defer { controller.window?.close() }
        let left = controller.sourceHeading(.original)
        check(
            left.text.hasPrefix("Original · Saved file on disk · read-only\n")
                && left.accessibility.hasPrefix("Original side. Saved file on disk, read-only. "),
            "036 a disk side is named as a saved file and read-only, visibly and to assistive technology")
        let right = controller.sourceHeading(.modified)
        check(
            right.text.hasPrefix("Modified · Local history copy · read-only\n"),
            "036 an earlier version is named as a local history copy rather than captured text")

        let doc = DocumentFactory.makeUntitled(display: false)
        defer { doc.close() }
        let input = try CompareDocumentInput(doc.activeEditor)
        let live = CompareSource(snapshot: try snapshot("live\n", "Untitled"), input: .document(input))
        let other = CompareSource(snapshot: try snapshot("x\n", "x.txt"), input: .file(b))
        let liveController = CompareController(service: service, original: live, modified: other)
        defer { liveController.window?.close() }
        check(
            liveController.sourceHeading(.original).text.hasPrefix(
                "Original · Open document · choose as destination to apply changes\n"),
            "036 an editable side says where edits will go once a destination is chosen")
        check(
            liveController.sourceHeading(.modified).text.hasPrefix("Modified · Saved file on disk · read-only\n"),
            "036 a fixed side stays read-only beside an editable one")
    }
}
