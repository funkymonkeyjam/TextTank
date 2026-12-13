// SPDX-License-Identifier: GPL-3.0-or-later
import CoreServices
import Darwin
import Foundation
@testable import TextTankCore
@testable import TextTankRuntime

/// Counts real inventories and can suspend one after enumeration but before publication.
private final class InventoryProbe: @unchecked Sendable {
    private let lock = NSLock(), release = DispatchSemaphore(value: 0)
    private var calls = 0, active = 0, peak = 0
    private var pause = false, waiting = false, usedMain = false
    var count: Int { lock.withLock { calls } }
    var suspended: Bool { lock.withLock { waiting } }
    var serializedOffMain: Bool { lock.withLock { peak == 1 && !usedMain } }
    func suspendNext() { lock.withLock { pause = true } }
    func resume() { release.signal() }

    func scan(_ definition: SmartCollection) throws -> CollectionSnapshot {
        let block = lock.withLock {
            calls += 1
            active += 1
            peak = max(peak, active)
            usedMain = usedMain || Thread.isMainThread
            defer { pause = false }
            return pause
        }
        defer { lock.withLock { active -= 1 } }
        let snapshot = try CollectionInventory.scan(definition)
        if block {
            lock.withLock { waiting = true }
            defer { lock.withLock { waiting = false } }
            guard release.wait(timeout: .now() + 10) == .success else { throw POSIXError(.ETIMEDOUT) }
        }
        return snapshot
    }
}

@MainActor private final class CollectionHistory {
    var paths: Set<String>?
    var loads = 0, results = 0, failures = 0
    var deliveries: Int { loads + results + failures }
    func record(_ update: CollectionUpdate) {
        switch update {
        case .loading:
            paths = nil
            loads += 1
        case .result(let snapshot):
            paths = Set(snapshot.members.map { $0.url.path })
            results += 1
        case .failed(let message):
            paths = nil
            failures += 1
            check(!message.isEmpty, "043 failure includes visible feedback")
        }
    }

    func expect(_ files: [URL], _ label: String) throws {
        let expected = Set(files.map(\.path))
        try require(spinUntil("043 " + label) { self.paths == expected }, "043 " + label)
        check(paths == expected, "043 " + label)
    }
}

extension WorkspaceBrowserChecks {
    /// Write tags from a second process only on this suite's exact synthetic fixture.
    static func collectionRetagHelper() {
        let arguments = CommandLine.arguments
        guard arguments.dropFirst().first == "--collection-retag-fixture" else { return }
        guard arguments.count == 5, let token = UUID(uuidString: arguments[3]),
            ["add", "remove"].contains(arguments[4])
        else { exit(2) }
        do {
            var url = URL(fileURLWithPath: arguments[2])
            let temporary = TextDocument.canonicalDiskURL(FileManager.default.temporaryDirectory)
            let prefix = temporary.path + "/TextTankBrowser-"
            let suffix = "/monitor/Project/a/b/c/" + token.uuidString + ".md"
            let marker = Data(token.uuidString.utf8)
            guard url.path.utf8.starts(with: prefix.utf8),
                let run = UUID(uuidString: String(url.path.dropFirst(prefix.count).prefix(36))),
                url.path.utf8.elementsEqual((prefix + run.uuidString + suffix).utf8),
                TextDocument.canonicalDiskURL(url).path.utf8.elementsEqual(url.path.utf8),
                try WorkspaceLocationIdentity.metadata(url, directory: false).st_nlink == 1,
                try PrivateFileStore.read(url, maximumBytes: marker.count) == marker
            else { exit(3) }
            var values = URLResourceValues()
            values.tagNames = arguments[4] == "add" ? ["Discovery, Café"] : []
            try url.setResourceValues(values)
            exit(0)
        } catch { exit(4) }
    }

    @MainActor static func collectionMonitorChecks(_ root: URL) throws {
        let fm = FileManager.default, scope = root.appendingPathComponent("Project", isDirectory: true)
        let nested = scope.appendingPathComponent("a/b/c", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        func definition(_ url: URL, tagged: Bool = false) throws -> SmartCollection {
            var filters = FileFilters()
            if tagged { filters.tag = "Discovery, Café" }
            return SmartCollection(
                id: UUID(), name: "Project", root: url,
                identity: try WorkspaceLocationIdentity.inspect(url, directory: true), fileExtension: "md",
                filters: filters)
        }
        let plain = try definition(scope), tagged = try definition(scope, tagged: true)
        let probe = InventoryProbe(), history = CollectionHistory()
        let monitor = CollectionMonitor { try probe.scan($0) }
        defer {
            monitor.stop()
            probe.resume()
        }
        monitor.start(plain, receive: history.record)
        try history.expect([], "initial empty inventory")
        let token = UUID(), file = nested.appendingPathComponent(token.uuidString + ".md")
        let bytes = Data(token.uuidString.utf8)
        let began = ProcessInfo.processInfo.systemUptime
        try bytes.write(to: file, options: .withoutOverwriting)
        try history.expect([file], "nested creation updates membership automatically")
        print("043 nested visibility ms", Int(1000 * (ProcessInfo.processInfo.systemUptime - began)))
        let moved = scope.appendingPathComponent("moved.md")
        try fm.moveItem(at: file, to: moved)
        try history.expect([moved], "move retires the old path")
        try fm.removeItem(at: moved)
        try history.expect([], "deletion removes the member")

        try bytes.write(to: file, options: .withoutOverwriting)
        monitor.start(tagged, receive: history.record)
        try history.expect([], "no tag means no match")
        func retag(_ operation: String) throws {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--collection-retag-fixture", file.path, token.uuidString, operation]
            try child.run()
            try require(
                spinUntil("043 external tag writer") { !child.isRunning } && child.terminationStatus == 0,
                "043 other process changed synthetic Finder tags")
        }
        try retag("add")
        try history.expect([file], "external Finder tag addition appears without manual refresh")
        try retag("remove")
        try history.expect([], "external Finder tag removal retires the member")
        check(try Data(contentsOf: file) == bytes, "043 tag changes leave document bytes alone")

        monitor.start(plain, receive: history.record)
        try history.expect([file], "switching definitions reads current membership")
        let beforeBurst = probe.count
        let additions = (0..<64).map { nested.appendingPathComponent("report-\($0).md") }
        for url in additions { try bytes.write(to: url, options: .withoutOverwriting) }
        try history.expect(additions + [file], "a burst reconciles all 64 additions")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        print("043 burst of 64, inventories", probe.count - beforeBurst)
        let beforeIdle = probe.count, deliveries = history.deliveries
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        print("043 idle 1 s test process CPU ms", Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e6)
        check(probe.count == beforeIdle && history.deliveries == deliveries, "043 idle does not poll or republish")

        let previousResults = history.results
        try fm.moveItem(at: scope, to: root.appendingPathComponent("Former"))
        try fm.createDirectory(at: scope, withIntermediateDirectories: false)
        let unrelated = scope.appendingPathComponent("unrelated.md")
        try bytes.write(to: unrelated, options: .withoutOverwriting)
        try require(spinUntil("043 root replacement refused") { history.failures > 0 }, "043 root replacement detected")
        monitor.refresh()
        try require(spinUntil("043 retry checks identity") { history.failures > 1 }, "043 retry refused")
        check(
            history.paths == nil && history.results == previousResults,
            "043 replacement at same path cannot inherit a watch")

        let replacement = try definition(scope)
        monitor.start(replacement, receive: history.record)
        try history.expect([unrelated], "an explicit new identity allows a fresh watch")
        let beforeLoss = probe.count, previousLoads = history.loads
        probe.suspendNext()
        monitor.refresh()
        try require(spinUntil("043 inventory held before publication") { probe.suspended }, "043 hold scan")
        let lost = UInt32(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagEventIdsWrapped)
        for _ in 0..<4096 { monitor.changed(lost) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        check(
            probe.count == beforeLoss + 1 && history.loads == previousLoads + 1 && history.paths == nil,
            "043 event loss keeps actions invalid and queues no concurrent scan")
        let beforeRelease = history.results
        probe.resume()
        try history.expect([unrelated], "a full scan recovers after injected event loss")
        check(
            probe.count == beforeLoss + 2 && history.results == beforeRelease + 1,
            "043 4096 loss notifications coalesce to one follow-up and retire the in-flight result")

        probe.suspendNext()
        monitor.refresh()
        try require(spinUntil("043 superseded inventory") { probe.suspended }, "043 hold superseded scan")
        let stale = history.deliveries, next = CollectionHistory()
        monitor.start(try definition(scope, tagged: true), receive: next.record)
        probe.resume()
        try next.expect([], "a replacement selection gets only its own results")
        check(
            history.deliveries == stale && probe.serializedOffMain,
            "043 delayed completion is discarded and inventories never overlap or run on main")
        monitor.changed(UInt32(kFSEventStreamEventFlagItemCreated))
        check(next.paths == nil, "043 the first change invalidates eligibility before coalescing")
        monitor.stop()
        let retired = next.deliveries, stoppedCount = probe.count
        try fm.removeItem(at: unrelated)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        check(
            next.deliveries == retired && probe.count == stoppedCount,
            "043 stopping retires the stream, pending timer and follow-up work")
    }
}
