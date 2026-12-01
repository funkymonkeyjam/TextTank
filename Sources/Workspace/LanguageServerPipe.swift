// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import TextTankCore

struct LanguageServerFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// One explicitly started stdio process group. The group leader remains our child until
/// the exit source has cleaned up the group, so a delayed stop cannot signal a reused PID.
@MainActor final class LanguageServerPipe {
    private var pid: pid_t = 0
    private var exitSource: DispatchSourceProcess?
    private var writer: FileHandle?
    // Closing the write end wakes both workers, even if a grandchild retains a stdio pipe.
    private let cancellation = Pipe()
    private let writes = DispatchQueue(label: "app.texttank.language-server.write")
    private var queuedBytes = 0
    private let receive: ([String: Any]) -> Void
    private let ended: (String?) -> Void
    var expectsExit = false
    private var failure: String?
    static let limit = SizePolicy.standard.runIO

    init(receive: @escaping ([String: Any]) -> Void, ended: @escaping (String?) -> Void) {
        self.receive = receive
        self.ended = ended
    }
    /// JSONSerialization creates an immutable object graph on the reader. After framing,
    /// the main actor is its only consumer.
    private struct ReceivedFrame: @unchecked Sendable { let message: [String: Any] }
    func launch(_ tool: WorkspaceLanguageTool, folder: URL, searchPath: String?) throws {
        try tool.validate()
        try EditorSettings.validateToolSearchPath(searchPath)
        let input = Pipe(), output = Pipe()
        let inputFD = input.fileHandleForReading.fileDescriptor
        let outputFD = output.fileHandleForWriting.fileDescriptor
        let writeHandle = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        for fd in [writeHandle.fileDescriptor, reader.fileDescriptor] {
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        }
        guard fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        var actions: posix_spawn_file_actions_t?, attr: posix_spawnattr_t?
        func check(_ code: Int32) throws {
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        try check(posix_spawn_file_actions_adddup2(&actions, inputFD, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, outputFD, STDOUT_FILENO))
        try check(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        try check(posix_spawn_file_actions_addchdir(&actions, folder.path))
        try check(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attr, 0))
        var environment = ProcessInfo.processInfo.environment
        if let searchPath { environment["PATH"] = searchPath + ":" + (environment["PATH"] ?? "/usr/bin:/bin") }
        var argv = ([tool.executable] + tool.arguments).map { strdup($0) } + [nil]
        var env = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer {
            argv.forEach { free($0) }
            env.forEach { free($0) }
        }
        var child: pid_t = 0
        try check(posix_spawn(&child, tool.executable, &actions, &attr, &argv, &env))
        pid = child
        writer = writeHandle
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        source.setEventHandler { [self] in reap() }
        exitSource = source
        source.resume()
        let cancelFD = cancellation.fileHandleForReading.fileDescriptor
        DispatchQueue.global(qos: .utility).async { [self] in
            do {
                try Self.readFrames(reader, cancelFD: cancelFD) { message in
                    let frame = ReceivedFrame(message: message)
                    DispatchQueue.main.sync { if self.pid != 0 { self.receive(frame.message) } }
                }
                DispatchQueue.main.async {
                    if !self.expectsExit { self.abort("The language server closed its output.") }
                }
            } catch {
                let detail = error.localizedDescription
                DispatchQueue.main.async { self.abort(detail) }
            }
        }
    }
    nonisolated private static func wait(_ fd: Int32, for event: Int16, cancelFD: Int32) throws {
        var fds = [pollfd(fd: fd, events: event, revents: 0), pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0)]
        var result: Int32
        repeat { result = poll(&fds, 2, -1) } while result < 0 && errno == EINTR
        guard result > 0 else { throw POSIXError(.EIO) }
        guard fds[1].revents == 0 else { throw CancellationError() }
    }
    nonisolated private static func write(_ packet: Data, to fd: Int32, cancelFD: Int32) throws {
        try packet.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                try wait(fd, for: Int16(POLLOUT), cancelFD: cancelFD)
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                sent += count
            }
        }
    }
    nonisolated private static func readFrames(_ reader: FileHandle, cancelFD: Int32, receive: ([String: Any]) -> Void)
        throws
    {
        defer { try? reader.close() }
        let delimiter = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var needed: Int?
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            try wait(reader.fileDescriptor, for: Int16(POLLIN), cancelFD: cancelFD)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(reader.fileDescriptor, $0.baseAddress!, $0.count) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { throw POSIXError(.EIO) }
            if count == 0 { break }
            buffer.append(contentsOf: chunk.prefix(count))
            while true {
                if needed == nil {
                    guard let divider = buffer.range(of: delimiter) else {
                        if buffer.count > 8192 {
                            throw LanguageServerFailure("The language server sent an oversized header.")
                        }
                        break
                    }
                    guard divider.lowerBound - buffer.startIndex <= 8192,
                        let header = String(data: buffer[..<divider.lowerBound], encoding: .ascii)
                    else { throw LanguageServerFailure("The language server sent an invalid header.") }
                    let lengths = header.components(separatedBy: "\r\n").compactMap { row -> String? in
                        let pair = row.split(separator: ":", maxSplits: 1)
                        guard pair.count == 2, pair[0].lowercased() == "content-length" else { return nil }
                        return String(pair[1]).trimmingCharacters(in: .whitespaces)
                    }
                    guard lengths.count == 1, lengths[0].utf8.allSatisfy({ (48...57).contains($0) }),
                        let size = Int(lengths[0]), (1...SizePolicy.standard.runIO).contains(size)
                    else { throw LanguageServerFailure("The language server sent an invalid message length.") }
                    needed = size
                    buffer.removeSubrange(..<divider.upperBound)
                }
                guard let size = needed, buffer.count >= size else { break }
                guard let message = try JSONSerialization.jsonObject(with: buffer.prefix(size)) as? [String: Any],
                    message["jsonrpc"] as? String == "2.0"
                else { throw LanguageServerFailure("The language server sent an invalid message.") }
                buffer.removeFirst(size)
                needed = nil
                receive(message)
            }
        }
        if needed != nil || !buffer.isEmpty {
            throw LanguageServerFailure("The language server sent an incomplete message.")
        }
    }
    func send(_ message: [String: Any]) throws {
        guard pid > 0, let writer else { throw LanguageServerFailure("The language server has stopped.") }
        let data = try JSONSerialization.data(withJSONObject: message)
        var frame = Data("Content-Length: \(data.count)\r\n\r\n".utf8)
        guard data.count <= Self.limit, queuedBytes <= 2 * Self.limit - data.count - frame.count else {
            throw LanguageServerFailure("The language server message queue is full.")
        }
        frame.append(data)
        let packet = frame
        queuedBytes += packet.count
        let cancelFD = cancellation.fileHandleForReading.fileDescriptor
        writes.async { [self] in
            do { try Self.write(packet, to: writer.fileDescriptor, cancelFD: cancelFD) } catch {
                let detail = error.localizedDescription
                DispatchQueue.main.async { self.abort(detail) }
            }
            DispatchQueue.main.async { self.queuedBytes -= packet.count }
        }
    }
    func abort(_ cause: String? = nil) {
        guard pid > 0 else { return }
        if failure == nil { failure = cause }
        try? cancellation.fileHandleForWriting.close()
        kill(-pid, SIGKILL)
    }
    private func reap() {
        guard pid > 0 else { return }
        try? cancellation.fileHandleForWriting.close()
        let child = pid
        kill(-child, SIGKILL)
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        pid = 0
        exitSource?.cancel()
        exitSource = nil
        writer = nil
        ended(failure ?? (status == 0 ? nil : "The language server exited unexpectedly."))
    }
}
