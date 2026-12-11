// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

/// Searches the strings supplied to the table cells, before AppKit clips them to fit each column.
/// The snapshot and matches contain no view state. Run the search on a cancellable worker.
enum PreviewTableFind {
    struct Match: Equatable, Sendable {
        let row: Int
        let column: Int
        let utf16Range: Range<Int>
    }

    struct Results: Sendable {
        let hits: [Match]
        let partial: Bool
    }

    static let displayLimit = 1_000
    private static let queryLimit = 256
    private static let cellLimit = 250_000
    private static let textLimit = 2 * 1_024 * 1_024
    private static let matchLimit = 1_000

    static func displayedCellText(_ value: String) -> String {
        let end = value.index(value.startIndex, offsetBy: displayLimit, limitedBy: value.endIndex) ?? value.endIndex
        var text = end == value.endIndex ? value : String(value[..<end]) + "…"
        if text.contains(where: \.isNewline) {
            text = String(text.map { $0.isNewline ? "⏎" : $0 })
        }
        return text
    }

    static func search(_ table: DelimitedTable, query: String) -> Results? {
        let queryUnits = query.utf16.prefix(queryLimit + 1).count
        guard !Task.isCancelled, queryUnits > 0, queryUnits <= queryLimit else { return nil }
        var hits: [Match] = []
        var cells = 0
        var units = 0
        func finish(stopped: Bool = false) -> Results? {
            guard !Task.isCancelled else { return nil }
            return Results(hits: hits, partial: stopped || table.isTruncated)
        }

        for row in 0..<table.rowCount {
            for column in 0..<table.cellCount(inRow: row) {
                if cells.isMultiple(of: 128), Task.isCancelled { return nil }
                guard cells < cellLimit else { return finish(stopped: true) }
                cells += 1
                let text = displayedCellText(table.cell(row: row, column: column)) as NSString
                let length = text.length
                guard length <= textLimit - units else { return finish(stopped: true) }
                units += length
                var start = 0
                while queryUnits <= length - start {
                    let remaining = NSRange(location: start, length: length - start)
                    let hit = text.range(of: query, options: .literal, range: remaining)
                    guard hit.location != NSNotFound else { break }
                    // Only a further hit makes an otherwise complete list of matchLimit hits partial.
                    guard hits.count < matchLimit else { return finish(stopped: true) }
                    start = hit.location + hit.length
                    hits.append(Match(row: row, column: column, utf16Range: hit.location..<start))
                    if hits.count.isMultiple(of: 128), Task.isCancelled { return nil }
                }
            }
        }
        return finish()
    }
}
