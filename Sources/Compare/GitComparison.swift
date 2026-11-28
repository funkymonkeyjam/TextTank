// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

enum GitComparison {
    /// Look up one local blob using the selected file’s containing folder. Git variables from a
    /// shell-launched editor must not redirect the lookup to a different repository or object store.
    static func read(_ file: URL, encoding: FileEncoding?) async throws -> TextSnapshot {
        try Task.checkCancellation()
        let run = RunExecution(environment: [
            "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": ""
        ])
        let command = ConfiguredRun(
            name: "Read last commit", executable: "/usr/bin/git",
            arguments: [
                "--no-pager", "--no-lazy-fetch", "--no-replace-objects", "--no-optional-locks",
                "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                "cat-file", "blob", "HEAD:./" + file.lastPathComponent
            ])
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let result = try run.execute(command, workingDirectory: file.deletingLastPathComponent())
                switch result.reason {
                case .cancelled: throw CancellationError()
                case .finished where result.status == 0: break
                case .finished:
                    let detail = String(decoding: result.stderr.prefix(1500), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    throw GitReadError(message: "Git could not read this file from the last local commit. " + detail)
                default: throw GitReadError(message: result.statusLine)
                }
                let decoded =
                    try encoding.map { try FileCodec.decode(result.stdout, encoding: $0) }
                    ?? FileCodec.decode(result.stdout)
                return try TextSnapshot(
                    bytes: Data(decoded.text.utf8), source: .checkpoint(UUID()),
                    label: file.lastPathComponent + " — last commit", format: decoded.format)
            }.value
        } onCancel: {
            run.cancel()
        }
    }

    private struct GitReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
