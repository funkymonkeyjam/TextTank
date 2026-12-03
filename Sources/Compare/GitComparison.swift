// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

enum GitComparison {
    /// Look up one local blob using the selected file’s containing folder. Git variables from a
    /// shell-launched editor must not redirect the lookup to a different repository or object store.
    static func read(_ file: URL, encoding: FileEncoding?) async throws -> TextSnapshot {
        let bytes = try await LocalGit.read(
            ["cat-file", "blob", "HEAD:./" + file.lastPathComponent], in: file.deletingLastPathComponent(),
            output: .comparisonBlob)
        let decoded = try encoding.map { try FileCodec.decode(bytes, encoding: $0) } ?? FileCodec.decode(bytes)
        return try TextSnapshot(
            bytes: Data(decoded.text.utf8), source: .checkpoint(UUID()),
            label: file.lastPathComponent + " — last commit", format: decoded.format, inputScope: .comparison)
    }
}

enum LocalGit {
    static func singleLine(_ data: Data) throws -> String {
        guard var value = String(data: data, encoding: .utf8), value.hasSuffix("\n") else { throw FormFailure.changed }
        value.removeLast()
        guard !value.isEmpty else { throw FormFailure.changed }
        return value
    }
    static func line(_ arguments: [String], in directory: URL) async throws -> String {
        try await singleLine(read(arguments, in: directory))
    }

    static func execute(_ arguments: [String], in directory: URL, output: RunExecution.OutputPurpose = .command)
        async throws -> RunResult
    {
        try Task.checkCancellation()
        let run = RunExecution(
            environment: [
                "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "", "GIT_LITERAL_PATHSPECS": "1"
            ], output: output)
        let command = ConfiguredRun(
            name: "Read last commit", executable: "/usr/bin/git",
            arguments: [
                "--no-pager", "--no-lazy-fetch", "--no-replace-objects", "--no-optional-locks",
                "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"
            ] + arguments)
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let result = try run.execute(command, workingDirectory: directory)
                if result.reason == .cancelled { throw CancellationError() }
                return result
            }.value
        } onCancel: {
            run.cancel()
        }
    }
    static func read(_ arguments: [String], in directory: URL, output: RunExecution.OutputPurpose = .command)
        async throws -> Data
    {
        let result = try await execute(arguments, in: directory, output: output)
        if output == .comparisonBlob && result.reason == .outputLimit { throw ReviewRejection.budgetExceeded }
        guard result.reason == .finished && result.status == 0 else {
            let detail = String(decoding: result.stderr.prefix(1500), as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            throw GitReadError(
                message: "Git could not read this file from the last local commit. "
                    + (detail.isEmpty ? result.statusLine : detail))
        }
        return result.stdout
    }
    private struct GitReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
