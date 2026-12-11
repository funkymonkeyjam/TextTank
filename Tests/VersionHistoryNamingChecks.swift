// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankCore
@testable import TextTankRuntime

/// Exercises 034 and 035 through the owned native controls and a disposable history store.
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

        // The asynchronous name write must run even when the caller passes no completion.
        reopened.setName("async name", forPath: path, version: newest.id, completion: nil)
        reopened.waitUntilIdle()
        check(
            try reopened.versions(forPath: path).first?.name == "async name",
            "035 naming through the asynchronous path writes even without a completion handler")

        try checkInteriorGap(in: folder)
        try await checkPanel(in: folder)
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
    private static func checkInteriorGap(in folder: URL) throws {
        let day: TimeInterval = 86_400
        let base = Date()
        let clock = HistoryVersionClock(base.addingTimeInterval(-2 * day))
        let directory = folder.appendingPathComponent("interior-gap-store", isDirectory: true)
        var limits = LocalHistoryLimits()
        limits.maximumAge = 3 * day
        let store = LocalHistoryStore(directory: directory, limits: limits, clock: { clock.now })
        let path = folder.appendingPathComponent("interior-gap.txt").path
        store.record(path: path, bytes: Data("Still retained\n".utf8))
        store.waitUntilIdle()
        // A wall-clock adjustment can put an older timestamp between two unexpired saves.
        clock.set(base.addingTimeInterval(-10 * day))
        store.record(path: path, bytes: Data("To expire\n".utf8))
        store.waitUntilIdle()
        clock.set(base)
        store.record(path: path, bytes: Data("Also retained\n".utf8))
        store.waitUntilIdle()
        let versions = try LocalHistoryStore(directory: directory, limits: limits).versions(forPath: path)
        check(
            versions.count == 2 && versions.first?.earlierVersionsPruned == true
                && versions.last?.earlierVersionsPruned != true,
            "034 an age limit can leave a known, durable gap between surviving versions")
    }

    private static func checkPanel(in folder: URL) async throws {
        let priorServices = EditorServices.current, priorStore = LocalHistory.store
        let priorAllowance = LocalHistory.allowsIsolatedSupport
        let delegate = AppDelegate()
        delegate.installEditorServices()
        let settings = delegate.settings.value
        var historyOn = settings
        historyOn.keepLocalHistory = true
        _ = try delegate.settings.save(historyOn)
        defer {
            _ = try? delegate.settings.save(settings)
            EditorServices.current = priorServices
            LocalHistory.store = priorStore
            LocalHistory.allowsIsolatedSupport = priorAllowance
        }
        let live = folder.appendingPathComponent("live.txt")
        let copy = folder.appendingPathComponent("checkpoint-copy.txt")
        let race = folder.appendingPathComponent("checkpoint-race.txt")
        let movedCopy = folder.appendingPathComponent("checkpoint-moved.txt")
        let cancelledCopy = folder.appendingPathComponent("checkpoint-cancelled.txt")
        let liveBytes = Data("Different from both history sources\n".utf8)
        try liveBytes.write(to: live)
        let document = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(live), from: live, as: .utf8, display: false)
        let path = try requireValue(document.diskURL?.path, "canonical history path")
        defer { document.close() }
        let service = delegate.compare
        service.showWindows = false
        defer { Array(service.windows).forEach { $0.window?.close() } }

        let old = "€\r\nCommon\r\n", new = old + "A new line\r\n"
        let olderFormat = FileFormat(encoding: .windows1252, bom: false)
        let newerFormat = FileFormat(encoding: .utf16BE, bom: false)
        let olderBytes = try FileCodec.encode(old, format: olderFormat)
        let newerBytes = try FileCodec.encode(new, format: newerFormat)
        var limits = LocalHistoryLimits()
        limits.versionsPerFile = 2
        let clock = HistoryWorkerGate()
        let namePublication = HistoryWorkerGate()
        let storeURL = folder.appendingPathComponent("panel-store", isDirectory: true)
        let store = LocalHistoryStore(
            directory: storeURL, limits: limits,
            beforeReviewedNamePublication: { namePublication.pauseIfArmed() },
            clock: {
                clock.pauseIfArmed()
                return Date()
            })

        LocalHistory.store = store
        LocalHistory.allowsIsolatedSupport = true
        store.record(path: path, bytes: Data("Pruned.\n".utf8))
        store.record(path: path, bytes: olderBytes, format: olderFormat)
        store.record(path: path, bytes: newerBytes, format: newerFormat)
        store.waitUntilIdle()
        let retained = try LocalHistoryStore(directory: storeURL, limits: limits).versions(forPath: path)
        try require(retained.count == 2, "034 fixture reopened its two kept copies")
        check(
            retained[1].earlierVersionsPruned == true && retained[0].earlierVersionsPruned != true,
            "034 actual retention removal survives reopening the history store")

        let panel = EarlierVersionsPanel(service: service, document: document, path: path, store: store)
        panel.show()
        defer { panel.close() }
        let window = try requireValue(
            FormPanel.visible.last { $0.window.identifier?.rawValue == "TextTank.EarlierVersions" }?.window,
            "034 earlier versions native picker")
        let review = try button("earlierVersions.review", in: window)
        let name = try button("earlierVersions.name", in: window)
        let saveCopy = try button("earlierVersions.copy", in: window)
        let refresh = try button("earlierVersions.refresh", in: window)
        let table: NSTableView = try control("earlierVersions.list", in: window)
        let status: NSTextField = try control("earlierVersions.status", in: window)
        let note: NSTextField = try control("earlierVersions.retention", in: window)
        _ = await waitUntil("034 bounded timeline preview for selected row") { review.isEnabled }
        let summary = table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTextField
        let gap = table.view(atColumn: 1, row: 1, makeIfNecessary: true) as? NSTextField
        check(
            summary?.stringValue == "+1 −0 lines" && summary?.accessibilityLabel() == "+1 −0 lines"
                && gap?.stringValue == "Earlier copies expired",
            "034 real picker summarizes the previous retained copy and marks the actual retention gap")
        check(
            note.stringValue.contains("30-day age limit") && note.stringValue.contains("2 versions")
                && note.stringValue.contains("200 MB") && note.stringValue.contains("sooner"),
            "035 the visible retention note explains that age, count and total capacity can expire a name")
        try recordReviewAppearances(window, as: "034-035-earlier-versions")

        review.performClick(nil)
        _ = await waitUntil("034 comparison jumps to first displayed change") {
            service.windows.first?.currentChange == 0
        }
        let comparison = try requireValue(service.windows.first, "034 Review Changes opens real Compare")
        check(
            comparison.original?.snapshot.bytes == Data(old.utf8)
                && comparison.modified?.snapshot.bytes == Data(new.utf8)
                && comparison.original?.provenance == .localHistory
                && comparison.modified?.provenance == .localHistory
                && comparison.merge.destination == nil,
            "034 Review Changes uses the same explicit historical encodings and read-only snapshots as the summary")
        comparison.window?.close()
        _ = await waitUntil("035 picker is ready for naming") { name.isEnabled }

        name.performClick(nil)
        let sheet = try requireValue(window.attachedSheet, "035 Name opens its native sheet")
        let field: NSTextField = try control("earlierVersion.name.field", in: sheet)
        if let editor = field.currentEditor() {
            editor.string = "  Before chapter rewrite  "
        } else {
            field.stringValue = "  Before chapter rewrite  "
        }
        try button("earlierVersion.name.save", in: sheet).performClick(nil)
        _ = await waitUntil("035 the named row reloads") {
            name.isEnabled && status.stringValue.contains("Before chapter rewrite")
        }
        let renamed = try store.versions(forPath: path)
        check(
            renamed.first?.name == "Before chapter rewrite" && renamed.first?.sha256 == retained.first?.sha256
                && renamed.last?.name == nil && renamed.first?.savedAt == retained.first?.savedAt,
            "035 Name saves only the selected version’s label without changing its bytes or age")

        // Cancelling the native destination route makes no staged output. Exercise the same
        // button with the test's disposable chooser so no system file picker uses real paths.
        panel.chooseCopyDestination = { _ in nil }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 cancelling destination returns to picker") { saveCopy.isEnabled }
        check(!FileManager.default.fileExists(atPath: copy.path), "035 cancelling the destination writes no file")

        panel.chooseCopyDestination = { _ in live }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 original filename is refused") { status.stringValue.contains("own location") }
        check(try Data(contentsOf: live) == liveBytes, "035 Save Copy preserves the original saved file")

        if try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        {
            let alternate = live.deletingLastPathComponent().appendingPathComponent(live.lastPathComponent.uppercased())
            try FileManager.default.removeItem(at: live)
            defer { if !FileManager.default.fileExists(atPath: live.path) { try? liveBytes.write(to: live) } }
            panel.chooseCopyDestination = { _ in alternate }
            saveCopy.performClick(nil)
            _ = await waitUntil("035 the missing original’s alternate case is refused") {
                status.stringValue.contains("own location")
            }
            check(
                !FileManager.default.fileExists(atPath: alternate.path),
                "035 Save Copy cannot recreate the missing original under an alternate case")
            try liveBytes.write(to: live)
        }

        panel.chooseCopyDestination = { _ in copy }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 the exclusive copy commits") { status.stringValue == "Saved a copy of this version." }
        check(
            try Data(contentsOf: copy) == newerBytes && Data(contentsOf: live) == liveBytes,
            "035 Save Copy exports the selected exact UTF-16BE bytes without rewriting the original")
        saveCopy.performClick(nil)
        _ = await waitUntil("035 existing destination refused") { status.stringValue.contains("already exists") }
        check(try Data(contentsOf: copy) == newerBytes, "035 Save Copy never overwrites an existing filename")

        let stage = panel.stageCopy
        func holdStaging(_ gate: HistoryWorkerGate) {
            gate.arm()
            panel.stageCopy = { bytes, url, directory in
                let prepared = try await stage(bytes, url, directory)
                await Task.detached { gate.pauseIfArmed() }.value
                return prepared
            }
        }
        let raceGate = HistoryWorkerGate()
        holdStaging(raceGate)
        panel.chooseCopyDestination = { _ in race }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 a staging race is held before publication") { raceGate.isWaiting }
        let racingBytes = Data("Another process owns this file.".utf8)
        try racingBytes.write(to: race)
        raceGate.release()
        _ = await waitUntil("035 publication rejected concurrent creation") {
            status.stringValue.contains("already exists")
        }
        check(try Data(contentsOf: race) == racingBytes, "035 an existing file wins a race at exclusive publication")

        // A queued private store cannot hold the AppKit callback or cause old preview results
        // to be acted on before refreshing to the new retained pair.
        panel.stageCopy = stage
        clock.arm()
        store.record(path: path, bytes: Data("A later save.\n".utf8))
        _ = await waitUntil("034 serialized private history worker is busy") { clock.isWaiting }
        let started = ProcessInfo.processInfo.systemUptime
        defer { clock.release() }
        let refreshAction = try requireValue(refresh.action, "034 refresh action")
        let dispatched = NSApp.sendAction(refreshAction, to: refresh.target, from: refresh)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        clock.release()
        print("TIMING 034 busy-store Refresh callback \(elapsed) seconds")
        check(
            dispatched && elapsed < 0.100,
            "034 AppKit Refresh returns within 100 ms while the history worker is blocked")
        _ = await waitUntil("034 Refresh preserves the selected version as it moves to the oldest row") {
            saveCopy.isEnabled && table.selectedRow == 1
        }
        check(!review.isEnabled, "034 the retained selection now sits after an expired predecessor")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        _ = await waitUntil("034 the new selected version has a reviewed predecessor") { review.isEnabled }

        // A stale version stays actionable until the explicit check observes the removal.
        _ = try store.clear(path: path)
        review.performClick(nil)
        _ = await waitUntil("034 refreshing is requested for a removed pair") {
            status.stringValue.localizedCaseInsensitiveContains("versions changed")
        }
        check(service.windows.isEmpty, "034 a removed retained row does not publish a late comparison")

        store.record(path: path, bytes: olderBytes, format: olderFormat)
        store.record(path: path, bytes: newerBytes, format: newerFormat)
        store.waitUntilIdle()
        refresh.performClick(nil)
        _ = await waitUntil("035 refreshed list allows export") { saveCopy.isEnabled }
        let movedGate = HistoryWorkerGate()
        holdStaging(movedGate)
        panel.chooseCopyDestination = { _ in movedCopy }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 source path race is held before publication") { movedGate.isWaiting }
        let original = document.fileURL
        document.fileURL = folder.appendingPathComponent("different-location.txt")
        movedGate.release()
        _ = await waitUntil("035 changed document refuses the selected export") {
            status.stringValue.localizedCaseInsensitiveContains("versions changed")
        }
        check(
            !FileManager.default.fileExists(atPath: movedCopy.path), "035 Save Copy refuses a changed source location")
        document.fileURL = original
        panel.showAgain()
        _ = await waitUntil("035 restored fixture location is ready") { saveCopy.isEnabled }

        let cancelledGate = HistoryWorkerGate()
        holdStaging(cancelledGate)
        panel.chooseCopyDestination = { _ in cancelledCopy }
        saveCopy.performClick(nil)
        _ = await waitUntil("035 pending copy is staged") { cancelledGate.isWaiting }
        try button("earlierVersions.done", in: window).performClick(nil)
        cancelledGate.release()
        _ = await waitUntil("035 staging is discarded after Done") {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return !names.contains(where: { $0.hasPrefix(".texttank-patch-") })
        }
        check(
            !window.isVisible && !FileManager.default.fileExists(atPath: cancelledCopy.path),
            "035 Done cancels a staged copy without publishing or leaving a temporary file")

        let reopened = EarlierVersionsPanel(service: service, document: document, path: path, store: store)
        reopened.show()
        defer { reopened.close() }
        let reopenedWindow = try requireValue(
            FormPanel.visible.last { $0.window.identifier?.rawValue == "TextTank.EarlierVersions" }?.window,
            "035 reopened history picker for the name publication race")
        let rename = try button("earlierVersions.name", in: reopenedWindow)
        let listReady = await waitUntil("035 the reopened picker can name a version") { rename.isEnabled }
        try require(listReady, "035 Name action ready")
        let home = storeURL.appendingPathComponent(WorkspaceStore.fingerprint(Data(path.utf8)), isDirectory: true)
        let manifest = home.appendingPathComponent("manifest.json")
        let unchangedManifest = try Data(contentsOf: manifest)
        let unchangedVersions = try store.versions(forPath: path)

        rename.performClick(nil)
        let renameSheet = try requireValue(reopenedWindow.attachedSheet, "035 Name reopens its native sheet")
        let nameField: NSTextField = try control("earlierVersion.name.field", in: renameSheet)
        if let editor = nameField.currentEditor() {
            editor.string = "Must stay unpublished"
        } else {
            nameField.stringValue = "Must stay unpublished"
        }
        namePublication.arm()
        defer { namePublication.release() }
        try button("earlierVersion.name.save", in: renameSheet).performClick(nil)
        let atPublication = await waitUntil("035 Name has reached final manifest publication") {
            namePublication.isWaiting && reopenedWindow.attachedSheet == nil
        }
        try require(atPublication, "035 native Name race reached the final publication barrier")
        try button("earlierVersions.done", in: reopenedWindow).performClick(nil)
        namePublication.release()
        await Task.detached { store.waitUntilIdle() }.value
        check(
            try !reopenedWindow.isVisible && Data(contentsOf: manifest) == unchangedManifest
                && store.versions(forPath: path) == unchangedVersions,
            "035 closing at final Name publication preserves the previous manifest and checkpoint names")
    }

    private static func button(_ identifier: String, in window: NSWindow) throws -> NSButton {
        try control(identifier, in: window)
    }

    private static func control<T: NSView>(_ identifier: String, in window: NSWindow) throws -> T {
        func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
        let content = try requireValue(window.contentView, "owned native form content")
        return try requireValue(
            descendants(content).first { $0.identifier?.rawValue == identifier } as? T,
            "native control \(identifier)")
    }
}

/// Controls a single owned worker without blocking AppKit or depending on storage latency.
private final class HistoryWorkerGate: @unchecked Sendable {
    private let lock = NSLock()
    private let resumed = DispatchSemaphore(value: 0)
    private var armed = false, waiting = false
    var isWaiting: Bool { lock.withLock { waiting } }
    func arm() { lock.withLock { armed = true } }
    func pauseIfArmed() {
        let pause = lock.withLock {
            guard armed else { return false }
            armed = false
            waiting = true
            return true
        }
        guard pause else { return }
        _ = resumed.wait(timeout: .now() + 4)
        lock.withLock { waiting = false }
    }
    func release() { resumed.signal() }
}

private final class HistoryVersionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ date: Date) { value = date }
    var now: Date { lock.withLock { value } }
    func set(_ date: Date) { lock.withLock { value = date } }
}
