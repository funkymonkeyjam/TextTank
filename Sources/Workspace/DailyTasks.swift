// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-90, 97, 100, 107. No folder enumeration, inferred paths, index or background refresh.
/// Each result refers to the exact first physical line parsed by the Markdown checklist reader.
struct DailyTasks: Sendable {
    enum Origin: Sendable { case disk, open, edits }
    struct Row: Sendable {
        let location: ReferenceSearch.Location
        let origin: Origin
        let date: DailyTasksDate
        let title: String
        let line: Int
    }
    struct Omission: Sendable {
        let file: URL
        let reason: String
    }

    static let fileLimit = 32
    static let rowLimit = 500
    private static let byteLimit = 16 * 1024 * 1024
    let today: String
    let rows: [Row]
    let skipped: [Omission]
    let limited: Bool

    /// Transfer a bounded snapshot, never a mutable editor reference, to the parser.
    @MainActor private static func capture(_ source: MovedLinks.Target) throws -> (
        ReferenceSearch.Version, Data, Origin
    )? {
        try Task.checkCancellation()
        return try FileResidency.withoutDownloads {
            guard let overlay = try ReferenceSearch.overlay(source) else {
                return nil
            }
            return (overlay.0, overlay.1, overlay.2 ? .edits : .open)
        }
    }

    @MainActor static func scan(_ files: [URL]) async throws -> Self {
        guard !files.isEmpty, files.count <= fileLimit else { throw WorkspaceError.unsafeLocation }
        try Task.checkCancellation()
        let cancellation = FolderSearchCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await collect(files, cancellation: cancellation)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
            worker.cancel()
        }
    }

    private static func collect(_ files: [URL], cancellation: FolderSearchCancellation) async throws -> Self {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        let today = DailyTasksDate.today()
        var remaining = byteLimit
        var rows = [Row](), skipped = [Omission]()
        var limited = false
        var seen = [FileSignature]()
        for chosen in files {
            try Task.checkCancellation()
            let timeUp = ProcessInfo.processInfo.systemUptime >= deadline
            if limited || timeUp || remaining <= 0 || rows.count == rowLimit {
                limited = true
                skipped.append(
                    Omission(
                        file: chosen,
                        reason: Strings.text("dailyTasks.limit", "Search limit reached. Choose fewer or smaller files.")
                    ))
                continue
            }
            do {
                guard chosen.isFileURL, (chosen.host ?? "").isEmpty, FileResidency.onLocalMount(chosen.path),
                    PreviewKind.kind(languageID: "", fileExtension: chosen.pathExtension) == .markdown
                else { throw WorkspaceError.unsafeLocation }
                let file = URL(fileURLWithPath: FileResidency.noFollowPath(chosen.path), isDirectory: false)
                let root = try FileResidency.withoutDownloads {
                    try ReferenceSearch.directory(file.deletingLastPathComponent())
                }
                let (source, raw) = try ReferenceSearch.read(
                    file, under: root, remaining: remaining, deadline: deadline, cancellation: cancellation
                ) { remaining -= $0 }
                guard
                    !seen.contains(where: { $0.device == source.identity.device && $0.inode == source.identity.inode })
                else {
                    skipped.append(
                        Omission(
                            file: file, reason: Strings.text("dailyTasks.repeat", "This file was already checked.")))
                    continue
                }
                let live = try await capture(source)
                let bytes: Data, format: FileFormat
                if let live {
                    bytes = live.1
                    format = live.0.format
                } else {
                    let decoded = try FileCodec.decode(raw)
                    bytes = Data(decoded.text.utf8)
                    format = decoded.format
                }
                let extra = max(0, bytes.count - raw.count)
                guard extra <= remaining, bytes.count <= SizePolicy.standard.functionNavigation,
                    !bytes.contains(where: { $0 < 32 && !(9...13).contains($0) }),
                    let text = bytes.withUnsafeBytes(FileCodec.decodeUTF8Content)
                else { throw WorkspaceError.unsafeLocation }
                remaining -= extra
                let tasks = try ReminderTasks.extract(text)
                let digest = WorkspaceStore.fingerprint(bytes)
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline,
                    try FileResidency.withoutDownloads({ try MovedLinks.Target.signature(file) }) == source.identity
                else { throw WorkspaceError.unsafeLocation }
                let version = live?.0
                try await MainActor.run {
                    try FileResidency.withoutDownloads {
                        guard try source.existing().map(ReferenceSearch.Version.init) == version else {
                            throw FormFailure.documentChanged
                        }
                    }
                }
                seen.append(source.identity)
                for task in tasks {
                    try Task.checkCancellation()
                    guard rows.count < rowLimit, ProcessInfo.processInfo.systemUptime < deadline else {
                        limited = true
                        break
                    }
                    let location = ReferenceSearch.Location(
                        root: root, source: source, range: task.range,
                        live: version, format: format, digest: digest)
                    // Keep the full range for navigation, but never lay out a megabyte-long title.
                    let preview =
                        task.title.utf8.count > 512
                        ? String(task.title.unicodeScalars.prefix(128)) + "…" : task.title
                    rows.append(
                        Row(
                            location: location, origin: live?.2 ?? .disk, date: DailyTasksDate.parse(task.title),
                            title: WorkspaceReferencePresentation.singleLine(preview), line: task.line))
                }
            } catch {
                try Task.checkCancellation()
                let message =
                    FileResidency.blocked(error) || error is FileResidency.Failure
                    ? Strings.text("dailyTasks.cloud", "Check that the file is downloaded in Finder, then refresh.")
                    : Strings.text(
                        "dailyTasks.skip",
                        "Check for changes and choose readable local Markdown files up to 2 MiB. Avoid aliases and hidden files."
                    )
                skipped.append(Omission(file: chosen, reason: message))
            }
        }
        try Task.checkCancellation()
        // Stable sorting preserves chosen-file order and parser order within a day.
        rows.sort { $0.date.key < $1.date.key }
        return Self(today: today, rows: rows, skipped: skipped, limited: limited)
    }
}
