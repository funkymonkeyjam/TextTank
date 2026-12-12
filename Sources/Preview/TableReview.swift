// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One immutable projection over a complete delimited preview. Row identifiers always refer
/// to the input, including when the visible records have been reordered. Run on a worker.
package struct TableReview: Sendable {
    package struct Sort: Sendable, Equatable {
        package let column: Int
        package let numeric: Bool
        package let descending: Bool

        package init(column: Int, numeric: Bool, descending: Bool) {
            self.column = column
            self.numeric = numeric
            self.descending = descending
        }
    }

    package enum Failure: Error, Equatable {
        case incomplete, invalidSort, limit, unsafeRewrite, stale
    }

    package enum Risk: Sendable, CaseIterable {
        case leadingZero, date, formula, multiline
    }

    package struct Sample: Sendable {
        /// Zero-based coordinates in the original table.
        package let row: Int
        package let column: Int
        package let value: String
        package let reasons: [Risk]
    }

    private let snapshot: DelimitedTable
    package let filter: String
    package let header: Bool
    package let sorts: [Sort]
    package let rows: [Int]
    package let hiddenCount: Int
    package let canApplySort: Bool
    package let riskCount: Int
    package let riskCounts: [Risk: Int]
    package let samples: [Sample]

    package static func build(
        _ table: DelimitedTable, filter: String, header: Bool, sorts: [Sort]
    ) throws -> TableReview {
        try Task.checkCancellation()
        guard !table.isTruncated, table.diagnosticCount == 0 else { throw Failure.incomplete }
        let limits = PreviewLimits.standard
        guard table.rowCount <= limits.delimitedMaxRows, table.columnCount <= limits.delimitedMaxColumns,
            (table.rowSourceRanges.last?.upperBound ?? 0) <= limits.maxSourceBytes,
            filter.utf16.prefix(257).count <= 256
        else { throw Failure.limit }
        guard sorts.count <= 4, Set(sorts.map(\.column)).count == sorts.count,
            sorts.allSatisfy({ (0..<table.columnCount).contains($0.column) })
        else { throw Failure.invalidSort }

        // Bound per-cell work in the native grid, including grapheme segmentation.
        for row in 0..<table.rowCount {
            try Task.checkCancellation()
            for column in 0..<table.cellCount(inRow: row) {
                if table.cell(row: row, column: column).utf8.count > 65536 { throw Failure.limit }
            }
        }
        var records = [Int]()
        let first = header && table.rowCount > 0 ? 1 : 0
        for row in first..<table.rowCount {
            try Task.checkCancellation()
            if filter.isEmpty
                || (0..<table.cellCount(inRow: row)).contains(where: { column in
                    table.cell(row: row, column: column).range(of: filter, options: [.literal, .caseInsensitive]) != nil
                })
            {
                records.append(row)
            }
        }
        // Stable passes from the last key to the first retain source order for all ties.
        // Decode and classify each key once per pass, never inside the comparison loop.
        for sort in sorts.reversed() {
            var keys = [OrderKey](repeating: .empty, count: table.rowCount)
            for row in records {
                try Task.checkCancellation()
                keys[row] = OrderKey(table.cell(row: row, column: sort.column), numeric: sort.numeric)
            }
            try records.sort { left, right in
                try Task.checkCancellation()
                return keys[left].precedes(keys[right], descending: sort.descending)
            }
        }
        if first == 1 { records.insert(0, at: 0) }

        var count = 0
        var counts = [Risk: Int]()
        var samples = [Sample]()
        for row in records {
            try Task.checkCancellation()
            for column in 0..<table.cellCount(inRow: row) {
                let value = table.cell(row: row, column: column)
                guard !value.utf8.contains(0) else { throw Failure.incomplete }
                let risks = reasons(value)
                guard !risks.isEmpty else { continue }
                count += 1
                for risk in risks { counts[risk, default: 0] += 1 }
                if samples.count < 8 {
                    let excerpt = value.unicodeScalars.prefix(80)
                    let text = String(excerpt) + (excerpt.endIndex == value.endIndex ? "" : "…")
                    samples.append(Sample(row: row, column: column, value: text, reasons: risks))
                }
            }
        }
        try Task.checkCancellation()
        return TableReview(
            snapshot: table, filter: filter, header: header, sorts: sorts, rows: records,
            hiddenCount: table.rowCount - records.count,
            canApplySort: filter.isEmpty && !sorts.isEmpty && !records.elementsEqual(0..<table.rowCount),
            riskCount: count, riskCounts: counts, samples: samples)
    }

    /// These are warnings about common receiver conversions, not predictions of its locale
    /// or a general-purpose formula sanitizer. Detect prefixes even after whitespace and BOMs.
    private static func reasons(_ value: String) -> [Risk] {
        guard !value.isEmpty else { return [] }
        var result = [Risk]()
        let text = value.unicodeScalars.drop(while: {
            $0.properties.isWhitespace || $0.properties.generalCategory == .format || $0.value < 32
        })
        if let first = text.first {
            if "=+-@＝＋－＠".unicodeScalars.contains(first) { result.append(.formula) }
            let start = first == "-" || first == "+" ? text.dropFirst() : text
            let prefix = Array(start.prefix(12))
            if prefix.count > 1, prefix[0] == "0", prefix[1].properties.numericType == .decimal {
                result.append(.leadingZero)
            }
            let digits = prefix.prefix(while: { $0.properties.numericType == .decimal }).count
            if (1...4).contains(digits), prefix.count > digits + 1,
                prefix[digits] == "/" || prefix[digits] == "-", prefix[digits + 1].properties.numericType == .decimal
            {
                result.append(.date)
            }
        }
        if value.utf8.contains(where: { $0 == 10 || $0 == 13 }) { result.append(.multiline) }
        return result
    }

    /// The unquoted value used by the review grid and by TSV serialization.
    package static func exportValue(_ value: String, literal: Bool) -> String {
        literal && !reasons(value).isEmpty ? "'" + value : value
    }

    /// Keep ragged rows ragged. A one-cell empty row must be quoted, even if it is last.
    /// Quoting uses bytes so a combining mark next to a quote cannot hide the delimiter.
    package func export(_ table: DelimitedTable, literal: Bool) throws -> String {
        try Task.checkCancellation()
        guard table == snapshot else { throw Failure.stale }
        var bytes = [UInt8]()
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            if index > 0 { bytes.append(10) }
            let width = table.cellCount(inRow: row)
            for column in 0..<width {
                if column > 0 { bytes.append(9) }
                let value = Self.exportValue(table.cell(row: row, column: column), literal: literal)
                let quoted =
                    (width == 1 && value.isEmpty)
                    || value.utf8.contains(where: { $0 == 9 || $0 == 10 || $0 == 13 || $0 == 34 })
                    || (index == 0 && column == 0 && value.utf8.starts(with: [239, 187, 191]))
                if quoted { bytes.append(34) }
                if quoted {
                    for byte in value.utf8 {
                        if byte == 34 { bytes.append(34) }
                        bytes.append(byte)
                    }
                    bytes.append(34)
                } else {
                    bytes.append(contentsOf: value.utf8)
                }
                guard bytes.count <= PreviewLimits.standard.maxOutputBytes else { throw Failure.limit }
            }
        }
        try Task.checkCancellation()
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Move complete records, never physical lines. Keep a leading BOM and the exact original
    /// sequence of line terminators in place. A blank record moved after the last terminator,
    /// adjacent CR and LF around a blank record, or a new leading BOM can change the parse.
    /// Reject such permutations instead of silently altering the data.
    package func sortedSource(_ source: Data, table: DelimitedTable) throws -> String {
        try Task.checkCancellation()
        guard canApplySort else { throw Failure.unsafeRewrite }
        guard table == snapshot, source.count <= PreviewLimits.standard.maxSourceBytes,
            String(data: source, encoding: .utf8) != nil, !source.contains(0)
        else { throw Failure.stale }
        // DelimitedTable does not store the delimiter. Verify the source against the original
        // parsed cells and byte ranges before indexing it, even for a stale caller.
        guard
            let delimiter = try [Character]([",", "\t"]).first(where: { separator in
                try Task.checkCancellation()
                guard case .parsed(let parsed) = DelimitedTable.parse(source, delimiter: separator) else {
                    return false
                }
                return parsed == snapshot
            })
        else {
            try Task.checkCancellation()
            throw Failure.stale
        }
        let bytes = Array(source)
        let ranges = table.rowSourceRanges
        var output = Array(bytes.prefix(ranges[0].lowerBound))
        var expected = [Range<Int>]()
        for (destination, row) in rows.enumerated() {
            try Task.checkCancellation()
            let start = output.count
            output.append(contentsOf: bytes[ranges[row]])
            expected.append(start..<output.count)
            let end = destination + 1 < ranges.count ? ranges[destination + 1].lowerBound : bytes.count
            output.append(contentsOf: bytes[ranges[destination].upperBound..<end])
        }
        guard case .parsed(let verified) = DelimitedTable.parse(Data(output), delimiter: delimiter),
            !verified.isTruncated, verified.diagnosticCount == 0, verified.rowSourceRanges == expected
        else {
            try Task.checkCancellation()
            throw Failure.unsafeRewrite
        }
        try Task.checkCancellation()
        return String(decoding: output, as: UTF8.self)
    }
}

private enum OrderKey {
    case number(ExactDecimal)
    case text(String)
    case empty

    init(_ value: String, numeric: Bool) {
        if value.isEmpty {
            self = .empty
        } else if numeric, let number = ExactDecimal(value) {
            self = .number(number)
        } else {
            self = .text(value.lowercased())
        }
    }

    /// Descending reverses each class independently. Numbers precede other values and empty
    /// cells (including missing cells in ragged records) are always last.
    func precedes(_ other: OrderKey, descending: Bool) -> Bool {
        switch (self, other) {
        case (.number(let lhs), .number(let rhs)): return descending ? rhs < lhs : lhs < rhs
        case (.text(let lhs), .text(let rhs)): return descending ? rhs < lhs : lhs < rhs
        case (.number, _), (.text, .empty): return true
        default: return false
        }
    }
}

/// Strict signed base-ten values with an optional decimal point. No binary rounding,
/// locale-dependent grouping, scientific notation or finite-precision conversion.
private struct ExactDecimal: Comparable {
    let negative: Bool
    let width: Int
    let digits: [UInt8]

    init?(_ value: String) {
        let input = value.utf8
        let unsigned = input.dropFirst(input.first == 43 || input.first == 45 ? 1 : 0)
        let integer = unsigned.prefix(while: { (48...57).contains($0) })
        var fraction = unsigned.dropFirst(integer.count)
        if fraction.first == 46 { fraction = fraction.dropFirst() }
        guard integer.count + fraction.count > 0, fraction.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let whole = integer.drop(while: { $0 == 48 })
        var normalized = Array(whole)
        normalized.append(contentsOf: fraction)
        while normalized.last == 48 { normalized.removeLast() }
        negative = input.first == 45 && !normalized.isEmpty
        width = whole.count
        digits = normalized
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.negative != rhs.negative { return lhs.negative }
        let (a, b) = lhs.negative ? (rhs, lhs) : (lhs, rhs)
        if a.width != b.width { return a.width < b.width }
        return a.digits.lexicographicallyPrecedes(b.digits)
    }
}
