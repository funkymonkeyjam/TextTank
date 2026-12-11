// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankCore
@testable import TextTankRuntime

/// 033: the recovery review names the saved file's current state without recovering, discarding
/// or writing anything. Synthetic store and file only.
@MainActor enum RecoveryReviewChecks {
    static func run(in root: URL) async throws {
        let folder = root.appendingPathComponent("recovery-review", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = RecoveryStore(directory: folder.appendingPathComponent("store", isDirectory: true))
        let saved = folder.appendingPathComponent("draft.txt")
        try Data("saved text\n".utf8).write(to: saved)
        let id = UUID()
        let draft = RecoverySnapshot(
            id: id, text: "recovered text\n", format: .init(encoding: .utf8, bom: false),
            originalURL: saved.absoluteString, revision: 4,
            savedAt: Date(timeIntervalSince1970: 1_765_000_000))
        try store.save(draft)
        let header = try requireValue(try store.scanHeaders().headers.first, "recovery header")
        let listed = try store.load(listed: header)

        let differs = await RecoveryReview.inspectSavedFile(header)
        check(
            differs == .differs,
            "033 a saved file with other bytes is reported as different from the draft (got \(differs))")

        try Data(draft.text.utf8).write(to: saved, options: .atomic)
        let matching = await RecoveryReview.inspectSavedFile(header)
        check(matching == .same, "033 a saved file with the draft's bytes is reported as matching (got \(matching))")

        try FileManager.default.removeItem(at: saved)
        let missing = await RecoveryReview.inspectSavedFile(header)
        check(missing == .missing, "033 a missing saved file is reported without reading anything")

        // The same text in UTF-16 is the same draft text, not a different version.
        let utf16Bytes = try FileCodec.encode(draft.text, format: .init(encoding: .utf16LE, bom: true))
        try utf16Bytes.write(to: saved)
        let utf16 = await RecoveryReview.inspectSavedFile(header)
        check(utf16 == .same, "033 the same text in another encoding matches the draft")

        // A version 1 header recorded a record digest, not a text digest; it must not claim either.
        let legacy = RecoveryHeader(
            RecoverySnapshot(
                id: UUID(), text: "legacy", format: .init(), originalURL: saved.absoluteString, revision: 1),
            legacyDigest: "not-a-text-digest")
        let legacyState = await RecoveryReview.inspectSavedFile(legacy)
        check(legacyState == .unknown, "033 a legacy header never reports a false match or difference")

        let untitled = RecoveryHeader(
            RecoverySnapshot(id: UUID(), text: "no original", format: .init(), originalURL: nil, revision: 1))
        let absent = await RecoveryReview.inspectSavedFile(untitled)
        check(absent == .missing, "033 a draft with no original has no saved file to compare")

        check(
            try store.load(listed: header) == listed && (try? Data(contentsOf: saved)) == utf16Bytes,
            "033 inspecting the saved file neither changed the recovery copy nor wrote the file")
        let panel = RecoveryReview(headers: [header]) { _ in }
        check(!panel.isVisible, "033 the review panel starts closed and never recovers on its own")
        _ = panel
    }
}
