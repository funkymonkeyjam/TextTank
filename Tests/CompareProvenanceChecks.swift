// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// Exercise the native headings, both editor accessibility names, and the actual Refresh path.
@MainActor enum CompareProvenanceChecks {
    private static func labels(_ view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels)
    }

    private static func settled(_ controller: CompareController) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while (controller.isBusy || controller.hasPendingGeometry)
            && ProcessInfo.processInfo.systemUptime < deadline
        {
            controller.window?.displayIfNeeded()
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try require(!controller.isBusy && !controller.hasPendingGeometry, "036 native comparison settles")
    }

    private static func verify(
        _ controller: CompareController, side: CompareSide, source: String, role: String, _ message: String
    ) throws {
        let heading = side == .original ? "Original" : "Modified"
        let pane = side == .original ? controller.left : controller.right
        let view = try requireValue(controller.window?.contentView, "036 comparison window content")
        let label = try requireValue(
            labels(view).first { $0.stringValue.hasPrefix(heading + " · ") }, "036 visible source heading")
        check(
            label.stringValue.hasPrefix("\(heading) · \(source) · \(role)\n")
                && label.accessibilityLabel()?.contains("\(source), \(role).") == true
                && pane.editor.accessibilityDocumentName?.contains(role) == true,
            message)
    }

    static func run(in root: URL) async throws {
        let service = CompareService()
        service.showWindows = false
        let a = DocumentFactory.makeUntitled(display: false, populate: { $0.editor.text = "A\n" })
        let b = DocumentFactory.makeUntitled(display: false, populate: { $0.editor.text = "B\n" })
        defer {
            a.close()
            b.close()
        }
        let pair = try await service.open(
            original: .document(CompareDocumentInput(a.editor)),
            modified: .document(CompareDocumentInput(b.editor)))
        defer { pair.window?.close() }
        try await settled(pair)
        try verify(
            pair, side: .original, source: "Open document", role: "available destination",
            "036 a writable live source advertises the role in its heading and accessibility names")
        check(pair.merge.chooseDestination(.original), "036 chooses the original through the merge command")
        try verify(
            pair, side: .original, source: "Open document", role: "merge destination",
            "036 the chosen destination appears visibly and on the focused editor")
        check(
            pair.merge.setSelection([0]) && pair.merge.canPerform(.applySelected),
            "036 the current destination can accept a selected change")
        _ = b.editor.replaceSelection("new bytes")
        pair.pollSources()
        try verify(
            pair, side: .original, source: "Open document", role: "merge destination, refresh to edit",
            "036 a stale opposite side blocks the otherwise current destination")
        check(!pair.merge.canPerform(.applySelected), "036 the stale pair cannot accept changes")
        pair.perform(.refresh)
        try await settled(pair)
        try verify(
            pair, side: .original, source: "Open document", role: "merge destination",
            "036 Refresh restores the same destination when both snapshots are current")
        a.editor.readOnly = true
        pair.pollSources()
        try verify(
            pair, side: .original, source: "Open document", role: "merge destination is read-only",
            "036 a read-only toggle does not tell the user Refresh will make the document writable")
        try recordReviewAppearances(
            try requireValue(pair.window, "036 native window for layout review"), as: "036-provenance")
        pair.window?.close()

        let path = root.appendingPathComponent("036-saved.txt")
        try Data("disk\n".utf8).write(to: path)
        let document = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(path), from: path, as: .utf8, display: false)
        defer { document.close() }
        let reviewed = try WorkspaceStore.signature(ofRegularFileAt: path, maximumBytes: 1024)
        let input = try CompareDocumentInput(document.editor)
        let differentBytes = try CompareSavedFileInput(
            input, expecting: reviewed, digest: WorkspaceStore.fingerprint(Data("other\n".utf8)))
        await rejects("031 Compare rejects a matching descriptor signature with a different reviewed raw digest") {
            _ = try await service.open(original: .document(input), modified: .savedFile(differentBytes))
        }
        let history = try TextSnapshot(
            bytes: Data("retained\n".utf8), source: .file(UUID()), label: "Retained save", inputScope: .comparison)
        let historical = try await service.open(
            original: .snapshot(history), modified: .file(path), provenance: (.localHistory, nil))
        defer { historical.window?.close() }
        try await settled(historical)
        try verify(
            historical, side: .modified, source: "Saved file on disk", role: "read-only",
            "036 a saved file side is read-only")
        try Data("updated disk\n".utf8).write(to: path, options: .atomic)
        historical.perform(.refresh)
        try await settled(historical)
        try verify(
            historical, side: .original, source: "Local history copy", role: "read-only",
            "036 Refresh retains a fixed side's provenance and read-only role")
        check(
            historical.original?.snapshot.bytes == history.bytes
                && historical.modified?.snapshot.bytes == Data("updated disk\n".utf8),
            "036 the refreshed disk side changes while the fixed history bytes stay bound")
    }
}
