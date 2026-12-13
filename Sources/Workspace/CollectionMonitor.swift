// SPDX-License-Identifier: GPL-3.0-or-later
import CoreServices
import Foundation
import TextTankCore

enum CollectionUpdate: Sendable {
    case loading
    case result(CollectionSnapshot)
    case failed(String)
}

/// FSEvents invalidates an inventory. Never infer membership from an event path or a rename pair.
@MainActor final class CollectionMonitor {
    private let scan: @Sendable (SmartCollection) throws -> CollectionSnapshot
    private var definition: SmartCollection?
    private var receive: ((CollectionUpdate) -> Void)?
    private var watch: CollectionWatch?
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var pending = false, loading = false

    init(
        scan: @escaping @Sendable (SmartCollection) throws -> CollectionSnapshot = { try CollectionInventory.scan($0) }
    ) {
        self.scan = scan
    }

    deinit {
        timer?.cancel()
        worker?.cancel()
    }

    func start(_ definition: SmartCollection, receive: @escaping (CollectionUpdate) -> Void) {
        stop()
        self.definition = definition
        self.receive = receive
        refresh()
    }

    func stop() {
        definition = nil
        receive = nil
        retire()
    }

    private func retire() {
        generation = UUID()
        watch = nil
        timer?.cancel()
        timer = nil
        pending = false
        loading = false
        // Keep the worker slot occupied until cancellation is acknowledged, even across scope changes.
        worker?.cancel()
    }

    func refresh() {
        guard definition != nil else { return }
        pending = true
        if !loading {
            loading = true
            receive?(.loading)
        }
        advance()
    }

    /// Dropped events, wrapped IDs and MustScanSubDirs all request the same bounded, full inventory.
    /// A root change retires the stream itself. Retry establishes a new stream after checking identity.
    func changed(_ flags: FSEventStreamEventFlags) {
        guard definition != nil else { return }
        if flags & UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount) != 0 {
            retire()
            receive?(
                .failed(
                    Strings.text(
                        "collection.rootChanged",
                        "The folder moved or became unavailable. Check the folder and refresh.")))
            return
        }
        // Fixed window from the first event. Further events cannot push the deadline back.
        if !pending {
            timer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                self?.timer = nil
                self?.advance()
            }
        }
        refresh()
    }

    private enum Output: Sendable {
        case watching(CollectionWatch)
        case inventory(CollectionSnapshot)
    }

    private func advance() {
        guard pending, timer == nil, worker == nil, let definition else { return }
        pending = false
        let token = generation, attach = watch == nil, scan = scan
        let signal: @MainActor @Sendable (UInt32) -> Void = { [weak self] flags in
            guard let self, self.generation == token else { return }
            self.changed(flags)
        }
        worker = Task.detached(priority: .utility) { [weak self] in
            let output = Result<Output, Error> {
                try Task.checkCancellation()
                try definition.verifyRoot()
                try Task.checkCancellation()
                if attach { return .watching(try CollectionWatch(definition.root, signal: signal)) }
                let snapshot = try scan(definition)
                try Task.checkCancellation()
                try definition.verifyRoot()
                return .inventory(snapshot)
            }
            await self?.finished(output, token: token)
        }
    }

    private func finished(_ output: Result<Output, Error>, token: UUID) {
        worker = nil
        guard token == generation else {
            advance()
            return
        }
        switch output {
        case .success(.watching(let stream)):
            watch = stream
            pending = true
            advance()
        case .success(.inventory(let snapshot)):
            // A change during enumeration invalidates that result before it can become actionable.
            guard !pending else {
                advance()
                return
            }
            loading = false
            receive?(.result(snapshot))
        case .failure(let error):
            retire()
            receive?(.failed(error.localizedDescription))
        }
    }
}

/// The callback owns no paths. Merge flag bits into one dispatch source even when the main queue
/// is busy. The stream's context retains the signal until the last callback is finished.
private final class CollectionSignal: @unchecked Sendable {
    let source = DispatchSource.makeUserDataOrSource(queue: .main)
    init(_ receive: @escaping @MainActor @Sendable (UInt32) -> Void) {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = UInt32(truncatingIfNeeded: self.source.data)
            MainActor.assumeIsolated { receive(flags) }
        }
        source.activate()
    }
    deinit { source.cancel() }
}

/// An immutable handle. Creation and start happen on a worker. Teardown runs on the serial
/// callback queue, never on the main actor or concurrently with an event callback.
private final class CollectionWatch: Sendable {
    private static let queue = DispatchQueue(label: "TextTank.collection-watch", qos: .utility)
    private struct Handle: @unchecked Sendable {
        let stream: FSEventStreamRef
    }
    private let handle: Handle
    private enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? {
            Strings.text(
                "collection.watchFailed", "Cannot watch this folder for changes. Check the folder and refresh.")
        }
    }

    init(_ root: URL, signal: @escaping @MainActor @Sendable (UInt32) -> Void) throws {
        let sink = CollectionSignal(signal)
        defer { withExtendedLifetime(sink) {} }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<CollectionSignal>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                if let info { Unmanaged<CollectionSignal>.fromOpaque(info).release() }
            }, copyDescription: nil)
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard
            let stream = FSEventStreamCreate(
                nil,
                { _, info, count, _, flags, _ in
                    guard let info, count > 0 else { return }
                    let sink = Unmanaged<CollectionSignal>.fromOpaque(info).takeUnretainedValue()
                    var merged: UInt32 = 0
                    for i in 0..<count { merged |= flags[i] }
                    // A zero-flag event also invalidates the inventory.
                    sink.source.or(data: UInt(merged) | (1 << 32))
                }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.12, options)
        else { throw Failure.unavailable }
        FSEventStreamSetDispatchQueue(stream, Self.queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw Failure.unavailable
        }
        handle = Handle(stream: stream)
    }

    deinit {
        Self.queue.async { [handle] in
            FSEventStreamStop(handle.stream)
            FSEventStreamInvalidate(handle.stream)
            FSEventStreamRelease(handle.stream)
        }
    }
}
