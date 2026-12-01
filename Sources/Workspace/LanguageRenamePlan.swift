// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

/// An inert response to an explicit rename. File operations and server-supplied commands have no execution path.
@MainActor struct LanguageRenamePlan {
    struct Edit: Sendable {
        let start: LanguageEditPosition
        let end: LanguageEditPosition
        let text: String
        init(_ row: [String: Any]) throws {
            func point(_ raw: Any?) -> LanguageEditPosition? {
                guard let value = raw as? [String: Any], let line = value["line"] as? Int,
                    let character = value["character"] as? Int
                else { return nil }
                return LanguageEditPosition(line: line, character: character)
            }
            guard let span = row["range"] as? [String: Any], let start = point(span["start"]),
                let end = point(span["end"]),
                start <= end, let text = row["newText"] as? String
            else { throw ReviewRejection.invalidRange }
            self.start = start
            self.end = end
            self.text = text
        }
    }
    struct Change: Sendable {
        let file: URL
        let version: Int?
        let edits: [Edit]
    }
    let changes: [Change]

    init(response: Any, actions: LanguageDocumentActions) throws {
        guard let workspace = response as? [String: Any] else {
            throw LanguageServerFailure("The server returned no rename changes.")
        }
        var files: [URL: Change] = [:]
        var editCount = 0
        func add(uri: Any?, version: Int?, edits: Any?) throws {
            guard let file = actions.fileInWorkspace(uri), files[file] == nil, files.count < 64,
                let rows = edits as? [[String: Any]], !rows.isEmpty, rows.count <= 2048 - editCount
            else {
                throw LanguageServerFailure("The rename includes an unsupported file, edit or location.")
            }
            editCount += rows.count
            files[file] = Change(file: file, version: version, edits: try rows.map(Edit.init))
        }
        if let list = workspace["documentChanges"] as? [[String: Any]], workspace["changes"] == nil {
            for entry in list {
                guard entry["kind"] == nil, let identity = entry["textDocument"] as? [String: Any] else {
                    throw LanguageServerFailure(
                        "Rename supports text edits. This request also changes files or folders.")
                }
                let version = identity["version"]
                guard version == nil || version is NSNull || version is Int else { throw FormFailure.changed }
                try add(uri: identity["uri"], version: version as? Int, edits: entry["edits"])
            }
        } else if let map = workspace["changes"] as? [String: Any], workspace["documentChanges"] == nil {
            for (uri, edits) in map { try add(uri: uri, version: nil, edits: edits) }
        } else {
            throw LanguageServerFailure("The server returned an unsupported workspace edit.")
        }
        guard !files.isEmpty else { throw LanguageServerFailure("No occurrences to rename.") }
        changes = files.values.sorted { $0.file.path < $1.file.path }
    }
}
