// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankCore
@testable import TextTankRuntime

private actor RecoveryReadGate {
    private var reads = 0
    private var released = false
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var paused = false
    func afterReading() async {
        reads += 1
        guard reads == 2, !released else { return }
        paused = true
        await withCheckedContinuation { pending = $0 }
    }
    func release() {
        released = true
        pending?.resume()
        pending = nil
    }
}

@MainActor enum RecoveryReviewChecks {
    static func run(in root: URL) async throws {
        let folder = root.appendingPathComponent("recovery-review", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = folder.appendingPathComponent("draft #1.txt")
        let store = RecoveryStore(directory: folder.appendingPathComponent("store", isDirectory: true))
        let draft = RecoverySnapshot(
            id: UUID(), text: "recovered text €\r\n", format: .init(encoding: .windows1252),
            originalURL: saved.absoluteString, revision: 4, savedAt: Date(timeIntervalSince1970: 1_765_000_000))
        try store.save(draft)
        let header = try requireValue(try store.scanHeaders().headers.first, "recovery header")
        let listed = try store.load(listed: header)
        do {
            _ = try store.load(listed: header, maximumTextBytes: 1)
            check(false, "033 refuses a v2 draft above its review read limit")
        } catch PrivateFileError.tooLarge {
            check(try store.load(listed: header) == listed, "033 the review limit leaves ordinary recovery intact")
        }
        let oldDraft = RecoverySnapshot(
            id: UUID(), text: String(repeating: "\u{1}", count: 15_000), format: .init(),
            originalURL: saved.absoluteString, revision: 1)
        let oldEnvelope = try JSONEncoder().encode(oldDraft)
        try oldEnvelope.write(to: store.fileURL(for: oldDraft.id))
        let oldHeader = RecoveryHeader(oldDraft, legacyDigest: WorkspaceStore.fingerprint(oldEnvelope))
        do {
            _ = try store.load(listed: oldHeader, maximumTextBytes: 1)
            check(false, "033 refuses a v1 envelope above its review read limit")
        } catch PrivateFileError.tooLarge {
            check(
                try store.load(listed: oldHeader).text.utf8.elementsEqual(oldDraft.text.utf8),
                "033 ordinary recovery still reads the legacy envelope and preserves its exact text")
        }
        let other = try FileCodec.encode("saved text €\r\n", format: draft.format)
        let matching = try FileCodec.encode(draft.text, format: draft.format)
        try other.write(to: saved)
        let differs = await RecoveryReview.inspectSavedFile(header)
        check(differs.state == .differs, "033 explicit Windows-1252 compares as text in the saved-file inspection")
        try matching.write(to: saved, options: .atomic)
        let same = await RecoveryReview.inspectSavedFile(header)
        check(same.state == .same, "033 exact legacy text matches the recovery body")
        try Data([0x81]).write(to: saved, options: .atomic)
        let invalid = await RecoveryReview.inspectSavedFile(header)
        if case .unreadable = invalid.state {
            check(invalid.stamp == nil, "033 undefined Windows-1252 bytes never become an actionable comparison")
        } else {
            check(false, "033 invalid explicit legacy bytes are reported")
        }

        let legacyBOMLikeText = "ï»¿valid legacy text"
        try FileCodec.encode(legacyBOMLikeText, format: draft.format).write(to: saved)
        let legacyBOMLikeFile = try await RecoveryReview.captureOriginal(header)
        check(
            legacyBOMLikeFile.snapshot.bytes == Data(legacyBOMLikeText.utf8),
            "033 an explicit legacy format preserves text resembling a Unicode BOM")

        let utf16Format = FileFormat(encoding: .utf16BE, bom: true)
        let utf16Bytes = try FileCodec.encode(draft.text, format: utf16Format)
        try utf16Bytes.write(to: saved)
        let defaultUTF8 = RecoveryHeader(
            RecoverySnapshot(
                id: UUID(), text: draft.text, format: .init(), originalURL: saved.absoluteString, revision: 1),
            generation: UUID(), bytes: Data(draft.text.utf8))
        let utf16 = await RecoveryReview.inspectSavedFile(defaultUTF8)
        check(utf16.state == .same, "033 UTF-8 defaults permit strictly decoding a Unicode BOM")
        let utf16LE = FileFormat(encoding: .utf16LE, bom: true)
        let leadingNUL = "\0leading NUL"
        try FileCodec.encode(leadingNUL, format: utf16LE).write(to: saved)
        let ambiguousBOM = RecoveryHeader(
            RecoverySnapshot(
                id: UUID(), text: leadingNUL, format: utf16LE, originalURL: saved.absoluteString, revision: 1),
            generation: UUID(), bytes: Data(leadingNUL.utf8))
        let utf16NUL = await RecoveryReview.inspectSavedFile(ambiguousBOM)
        check(utf16NUL.state == .same, "033 explicit UTF-16LE admits BOM plus a leading NUL")
        let utf16WithoutBOM = FileFormat(encoding: .utf16LE, bom: false)
        try FileCodec.encode(draft.text, format: utf16WithoutBOM).write(to: saved)
        let bomless = RecoveryHeader(
            RecoverySnapshot(
                id: UUID(), text: draft.text, format: utf16WithoutBOM, originalURL: saved.absoluteString, revision: 1),
            generation: UUID(), bytes: Data(draft.text.utf8))
        let bomlessFile = await RecoveryReview.inspectSavedFile(bomless)
        check(bomlessFile.state == .same, "033 the recorded encoding strictly decodes BOM-less UTF-16")
        let legacy = RecoveryHeader(draft, legacyDigest: "not-a-text-digest")
        try other.write(to: saved, options: .atomic)
        let legacyInspection = await RecoveryReview.inspectSavedFile(legacy)
        check(
            legacyInspection.state == .unknown && legacyInspection.stamp != nil,
            "033 legacy headers offer comparison without claiming a match or difference")
        let unsafe = RecoveryHeader(
            RecoverySnapshot(
                id: UUID(), text: "untrusted location", format: .init(),
                originalURL: "file://nonlocal.invalid" + saved.absoluteString.dropFirst(7), revision: 1))
        let invalidPath = await RecoveryReview.inspectSavedFile(unsafe)
        check(invalidPath.stamp == nil, "033 nonlocal file URLs are not rewritten into local paths")

        let service = CompareService()
        let beforeDocuments = NSDocumentController.shared.documents.count
        let panel = RecoveryReview(headers: [header], store: store, compare: service) { _ in
            check(false, "033 Compare never triggers recovery")
        }
        panel.show()
        let controls = try Controls()
        defer {
            controls.form.close()
            service.windows.forEach { $0.window?.close() }
        }
        check(
            controls.form.window.initialFirstResponder === controls.table
                && controls.done.keyEquivalent == "\u{1b}"
                && controls.compare.accessibilityLabel() != nil,
            "033 review starts in its labelled table and provides an Escape action")
        _ = await waitUntil("033 inspected row enables Compare") { controls.compare.isEnabled }
        try recordReviewAppearances(controls.form.window, as: "033-recovery")
        let date =
            controls.table.delegate?.tableView?(
                controls.table, viewFor: controls.table.tableColumns[1], row: 0) as? NSTextField
        let diskDate =
            controls.table.delegate?.tableView?(
                controls.table, viewFor: controls.table.tableColumns[2], row: 0) as? NSTextField
        check(
            date?.stringValue == SnapshotLabel.savedAt(header.savedAt)
                && diskDate?.accessibilityLabel()?.contains("Modified") == true
                && controls.status.stringValue.contains("Saved file modified"),
            "033 review exposes recovery and saved-file timestamps")
        controls.compare.performClick(nil)
        _ = await waitUntil("033 Compare presents its result") { service.windows.count == 1 }
        let result = try requireValue(service.windows.first, "033 comparison result")
        check(
            result.original?.snapshot.bytes == Data(draft.text.utf8)
                && result.modified?.snapshot.bytes == Data("saved text €\r\n".utf8)
                && result.modified?.snapshot.format == draft.format
                && result.original?.provenance == .recoveryDraft && result.modified?.provenance == .savedDisk,
            "033 clicked Compare uses the same strict explicit encoding and exact buffers as review")
        check(
            !result.merge.canPerform(.chooseDestination) && !result.merge.canPerform(.applySelected),
            "033 both versions are fixed read-only values with no merge destination")
        let patchReady = await waitUntil("033 recovery comparison reaches patch readiness") {
            result.merge.canPerform(.copyPatch)
        }
        try require(patchReady, "033 verifies the file-export opt-out on a complete comparison")
        var patchChooserOpened = false
        result.merge.choosePatchFile = { _ in
            patchChooserOpened = true
            return nil
        }
        result.merge.exportPatch()
        check(
            !result.merge.canPerform(.exportPatch) && !result.merge.isBusy && !patchChooserOpened,
            "033 a ready recovery comparison cannot export a patch over either source")
        result.window?.close()
        controls.done.performClick(nil)
        check(
            try store.load(listed: header) == listed && Data(contentsOf: saved) == other
                && NSDocumentController.shared.documents.count == beforeDocuments,
            "033 comparing and closing leave the original bytes, recovery copy and workspace documents untouched")

        try FileManager.default.removeItem(at: saved)
        let missing = await RecoveryReview.inspectSavedFile(header)
        check(missing.state == .missing, "033 a removed original is identified through the bounded reader")
        var recoverCount = 0
        let missingPanel = RecoveryReview(headers: [header], store: store, compare: service) { selected in
            check(selected == header, "033 Recover Selected provides the exact listed draft")
            recoverCount += 1
        }
        missingPanel.show()
        let missingControls = try Controls()
        defer { missingControls.form.close() }
        _ = await waitUntil("033 missing state") { missingControls.status.stringValue.contains("missing") }
        check(
            !missingControls.compare.isEnabled && missingControls.recover.isEnabled,
            "033 a missing original disables Compare and preserves explicit recovery")
        missingControls.recover.performClick(nil)
        check(!missingPanel.isVisible && recoverCount == 1, "033 recovering the only row consumes its review action")
        try other.write(to: saved)

        try await exerciseRace(.replace, saved: saved, diskBytes: other, store: store, listed: header)
        try await exerciseRace(.remove, saved: saved, diskBytes: other, store: store, listed: header)
        try other.write(to: saved)
        try await exerciseRace(.cancel, saved: saved, diskBytes: other, store: store, listed: header)
        try await exerciseRace(.newRecovery, saved: saved, diskBytes: other, store: store, listed: header)
    }

    private enum Race: String {
        case replace, remove, cancel, newRecovery
    }

    private static func exerciseRace(
        _ race: Race, saved: URL, diskBytes: Data, store: RecoveryStore, listed header: RecoveryHeader
    ) async throws {
        let compare = CompareService()
        let gate = RecoveryReadGate()
        let count = NSDocumentController.shared.documents.count
        let panel = RecoveryReview(
            headers: [header], store: store, compare: compare,
            readOriginal: { header in
                let captured = try await RecoveryReview.captureOriginal(header)
                await gate.afterReading()
                return captured
            }
        ) { _ in
            check(false, "033 interrupted review must not recover a draft")
        }
        panel.show()
        let controls = try Controls()
        defer {
            controls.form.close()
            compare.windows.forEach { $0.window?.close() }
        }
        _ = await waitUntil("033 race initial review") { controls.compare.isEnabled }
        controls.compare.performClick(nil)
        let deadline = Date().addingTimeInterval(5)
        while !(await gate.paused), Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        let paused = await gate.paused
        check(paused, "033 \(race.rawValue) suspends the comparison after both captures")
        switch race {
        case .replace: try diskBytes.write(to: saved, options: .atomic)
        case .remove: try FileManager.default.removeItem(at: saved)
        case .cancel: controls.done.performClick(nil)
        case .newRecovery:
            try store.save(
                .init(
                    id: header.id, text: "new recovery body", format: .init(),
                    originalURL: header.originalURL, revision: header.revision + 1))
        }
        await gate.release()
        _ = await waitUntil("033 \(race.rawValue) completes") { !panel.isComparing }
        check(
            compare.windows.isEmpty && NSDocumentController.shared.documents.count == count,
            "033 \(race.rawValue) never presents a late comparison or opens a workspace document")
        switch race {
        case .replace, .remove:
            check(
                controls.status.stringValue.contains("changed or became unavailable"),
                "033 \(race.rawValue) reports stale review and asks for another decision")
        case .newRecovery:
            check(
                controls.status.stringValue.contains("newer recovery snapshot") && !controls.recover.isEnabled
                    && !controls.compare.isEnabled && (try? store.load(id: header.id).text) == "new recovery body",
                "033 newer recovery generation blocks both old actions and remains on disk")
        case .cancel:
            check(!panel.isVisible && (try? store.load(listed: header)) != nil, "033 cancellation keeps the draft")
        }
    }

    @MainActor private struct Controls {
        let form: FormPanel
        let table: NSTableView
        let status: NSTextField
        let compare: NSButton
        let recover: NSButton
        let done: NSButton

        init() throws {
            let form = try requireValue(
                FormPanel.visible.last { $0.window.identifier?.rawValue == "recoveryReview" }, "033 review form")
            self.form = form
            let view = try requireValue(form.window.contentView, "033 review root view")
            let controls = Self.descendants(view)
            func find<Value: NSView>(_ id: String, _: Value.Type) throws -> Value {
                try requireValue(
                    controls.first { $0.identifier?.rawValue == "recoveryReview." + id } as? Value, "033 " + id)
            }
            table = try find("list", NSTableView.self)
            status = try find("status", NSTextField.self)
            compare = try find("compare", NSButton.self)
            recover = try find("recover", NSButton.self)
            done = try find("done", NSButton.self)
        }

        private static func descendants(_ root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap(descendants)
        }
    }
}
