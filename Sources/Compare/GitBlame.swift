// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

enum GitBlame {
    struct Credit {
        let hash: String, author: String, subject: String
        let date: Date?
    }
    struct Line {
        let number: Int, offset: Int
        let credit: Credit?
    }
    enum Failure: LocalizedError {
        case incomplete, unavailable
        var errorDescription: String? {
            switch self {
            case .incomplete: return "Git could not match these lines to a complete local history result."
            case .unavailable: return "This file is too large to show Git blame."
            }
        }
    }

    /// Incremental blame names a run of final lines and emits each commit's metadata only once.
    /// Read named positions because Git may emit those runs in any order.
    static func credits(_ data: Data, in requested: ClosedRange<Int>) throws -> [Int: Credit] {
        let records = String(decoding: data, as: UTF8.self).split(separator: "\n")
        var known: [String: Credit] = [:], result: [Int: Credit] = [:]
        var cursor = records.startIndex
        while cursor < records.endIndex {
            try Task.checkCancellation()
            let header = records[cursor].split(separator: " ")
            guard header.count == 4, [40, 64].contains(header[0].count), header[0].allSatisfy(\.isHexDigit),
                let start = Int(header[2]), requested.contains(start), let count = Int(header[3]),
                count > 0, count - 1 <= requested.upperBound - start
            else { throw Failure.incomplete }
            let hash = String(header[0])
            var author: String?, subject = "", date: Date?
            repeat {
                cursor += 1
                guard cursor < records.endIndex else { throw Failure.incomplete }
                let field = records[cursor]
                if field.hasPrefix("author ") { author = String(field.dropFirst(7)) }
                if field.hasPrefix("summary ") { subject = String(field.dropFirst(8)) }
                if field.hasPrefix("author-time "), let seconds = Int64(field.dropFirst(12)) {
                    date = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
            } while !records[cursor].hasPrefix("filename ")
            if let author { known[hash] = Credit(hash: hash, author: author, subject: subject, date: date) }
            guard let credit = known[hash] else { throw Failure.incomplete }
            for line in start..<(start + count) {
                guard result.updateValue(credit, forKey: line) == nil else { throw Failure.incomplete }
            }
            cursor += 1
        }
        guard result.count == requested.count else { throw Failure.incomplete }
        return result
    }

    static func read(file: URL, encoding: FileEncoding, current: Data, only line: Int?) async throws -> [Line] {
        guard current.count <= SizePolicy.standard.runIO else { throw Failure.unavailable }
        let folder = file.deletingLastPathComponent()
        let baseline = try await GitMarkBaseline.load(file: file, folder: folder, encoding: encoding)
        let live = try TextSnapshot(bytes: current, source: .checkpoint(UUID()), label: "Current editor")
        let changes = await ReviewDiffEngine.compare(baseline.snapshot, live)
        guard changes.completeness == .complete else { throw Failure.incomplete }
        let projection = try await CompareProjection.build(
            original: baseline.snapshot, modified: live, changes: changes)
        let lines = projection.modifiedLines
        let indices = line.map { n in lines.indices.contains(n - 1) ? [n - 1] : [] } ?? Array(lines.indices)
        // Git numbers lines in the stored bytes using LF. Map those to the editor's physical
        // lines, including CR-only text and UTF-16. Refuse ambiguous spans instead of guessing.
        var gitLines: [Int?] = []
        var rawLine = 1
        for original in projection.originalLines {
            try Task.checkCancellation()
            let bytes = baseline.snapshot.bytes[original.range.lower..<original.range.upper]
            let stored: Data
            if encoding == .utf16LE || encoding == .utf16BE {
                stored = try FileCodec.encode(String(decoding: bytes, as: UTF8.self), format: .init(encoding: encoding))
            } else {
                stored = Data(bytes)
            }
            let breaks = stored.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
            let expected = original.ending.contains("LF") ? 1 : 0
            gitLines.append(breaks == expected ? rawLine : nil)
            rawLine += breaks
        }
        let mapped: [(Int, Int?)] = try indices.map { index in
            let row = projection.rows[projection.modifiedToRow[index]]
            guard row.change == nil, let old = row.original, baseline.trackedCommit != nil else { return (index, nil) }
            guard let n = gitLines[old] else { throw Failure.incomplete }
            return (index, n)
        }
        var credits: [Int: Credit] = [:]
        let wanted = mapped.compactMap { $0.1 }
        if let start = wanted.min(), let end = wanted.max(), let hash = baseline.trackedCommit {
            let output = try await LocalGit.read(
                [
                    "blame", "--incremental", "--no-textconv", "-L", "\(start),\(end)", hash, "--",
                    file.lastPathComponent
                ],
                in: folder)
            credits = try Self.credits(output, in: start...end)
        }
        return mapped.map { index, n in
            Line(number: index + 1, offset: lines[index].range.lower, credit: n.flatMap { credits[$0] })
        }
    }
}
