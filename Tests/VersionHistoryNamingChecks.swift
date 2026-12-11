// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankCore
@testable import TextTankRuntime

/// 035: names label exact kept bytes and never change retention; 034: the row summary counts
/// whole lines. Store and counters only; no document is touched.
@MainActor enum VersionHistoryNamingChecks {
    static func run(in root: URL) async throws {
        let folder = root.appendingPathComponent("history-names", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = LocalHistoryStore(directory: folder.appendingPathComponent("store", isDirectory: true))
        let path = folder.appendingPathComponent("named.txt").path
        store.record(path: path, bytes: Data("one\n".utf8))
        store.record(path: path, bytes: Data("two\n".utf8))
        store.waitUntilIdle()
        let versions = try store.versions(forPath: path)
        check(versions.count == 2 && versions.allSatisfy { $0.name == nil }, "035 kept versions start unnamed")
        let newest = try requireValue(versions.first, "newest kept version")
        try store.setName("  Draft for review\n", forPath: path, version: newest.id)
        let named = try store.versions(forPath: path)
        check(
            named.first?.name == "Draft for review" && named.first?.sha256 == newest.sha256,
            "035 a name is trimmed, stored and leaves the bytes identity unchanged")
        let reopened = LocalHistoryStore(directory: folder.appendingPathComponent("store", isDirectory: true))
        check(
            try reopened.versions(forPath: path).first?.name == "Draft for review",
            "035 a name survives reopening the store")
        try reopened.setName(nil, forPath: path, version: newest.id)
        check(
            try reopened.versions(forPath: path).first?.name == nil,
            "035 removing a name keeps the version and its bytes")
        rejects("035 naming an unknown version is refused") {
            try reopened.setName("x", forPath: path, version: UUID())
        }
        check(
            LocalHistoryStore.normalizedVersionName(String(repeating: "a", count: 400))?.count == 120
                && LocalHistoryStore.normalizedVersionName("  \n\t ") == nil,
            "035 names are bounded and blank names are removed")

        // A two-version timeline computes one summary without reading past the list.
        let currentURL = folder.appendingPathComponent("named.txt")
        try Data("two\nthree\n".utf8).write(to: currentURL)
        let current = try TextSnapshot(
            bytes: Data("two\nthree\n".utf8), source: .file(UUID()), label: "named.txt", inputScope: .comparison)
        let newestAgain = try requireValue(try reopened.versions(forPath: path).first, "version for summary")
        var applied: [(Int, EarlierVersionsPanel.Summary)] = []
        await EarlierVersionsPanel.computeSummaries(
            versions: try reopened.versions(forPath: path), current: current, path: path, store: reopened,
            isCancelled: { false }
        ) { applied.append(($0, $1)) }
        check(
            applied.count == 2 && applied.first?.1 == .counts(added: 1, removed: 0),
            "034 a two-version timeline summarizes every row against the saved file without overrunning the list")

        // The asynchronous name write must run even when the caller passes no completion.
        reopened.setName("async name", forPath: path, version: newestAgain.id, completion: nil)
        reopened.waitUntilIdle()
        check(
            try reopened.versions(forPath: path).first?.name == "async name",
            "035 naming through the asynchronous path writes even without a completion handler")

        // Save Copy never targets the document's own file.
        let document = DocumentFactory.makeUntitled(display: false)
        defer { document.close() }
        check(
            !EarlierVersionsPanel.isDocument(currentURL, of: document),
            "035 Save Copy has no document to protect for an untitled buffer")
        let savedDoc = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(currentURL), from: currentURL, as: .utf8, display: false)
        defer { savedDoc.close() }
        check(
            EarlierVersionsPanel.isDocument(currentURL, of: savedDoc)
                && !EarlierVersionsPanel.isDocument(folder.appendingPathComponent("other.txt"), of: savedDoc),
            "035 Save Copy refuses the document's own file and allows another name")

        let sample = Data("a\r\nb\rc\nd".utf8)
        func range(_ lower: Int, _ upper: Int) -> ReviewByteRange {
            .init(snapshot: SnapshotID(), lower: lower, upper: upper)
        }
        check(
            EarlierVersionsPanel.lineCount(sample, range(0, sample.count)) == 4
                && EarlierVersionsPanel.lineCount(sample, range(0, 3)) == 1
                && EarlierVersionsPanel.lineCount(sample, range(3, 5)) == 1
                && EarlierVersionsPanel.lineCount(sample, range(5, 5)) == 0,
            "034 the change summary counts CRLF, CR and LF lines once and ignores an empty range")
        _ = store.limits
    }
}
