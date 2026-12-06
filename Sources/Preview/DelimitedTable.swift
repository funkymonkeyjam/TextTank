// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Something in delimited text that does not follow the quoting rules. The text is still shown.
package struct DelimitedDiagnostic: Sendable, Equatable {
    package enum Kind: Sendable, Equatable {
        /// A quoted value was opened and the document ended before its closing quote.
        case unterminatedQuote
        /// A quote appeared inside a value that is not quoted, or text followed a closing quote.
        /// The value is then every byte between its delimiters, quotes included.
        case strayQuote
    }

    package var kind: Kind
    /// The 1-based number of the row the problem is in.
    package var row: Int
    /// The 1-based source line the row starts on.
    package var line: Int

    package var message: String {
        switch kind {
        case .unterminatedQuote:
            return String(
                format: Strings.text(
                    "preview.table.unterminatedQuote",
                    "Row %@ opens a quoted value that is never closed. The rest of the document is shown as one value."
                ), Strings.number(row))
        case .strayQuote:
            return String(
                format: Strings.text(
                    "preview.table.strayQuote",
                    "Row %@ has a quotation mark in an unexpected place. It is shown as written."),
                Strings.number(row))
        }
    }
}

/// Comma- or tab-separated text as rows of cells.
///
/// Every cell is the text exactly as written: no trimming, no number or date detection, no
/// formula evaluation. Only the quoting is interpreted (RFC 4180: a value may be wrapped in
/// double quotes, inside which a doubled quote stands for one quote and delimiters and line
/// breaks are ordinary text).
///
/// Cells are stored as one byte buffer and an end offset per cell, which keeps a table of
/// millions of short cells compact; `cell(row:column:)` makes a `String` on request.
package struct DelimitedTable: Sendable, Equatable {
    /// The most diagnostics that are kept. `diagnosticCount` still counts all of them.
    package static let maxListedDiagnostics = 100

    /// The bytes of every cell, one after another: unquoted for a well-formed quoted value.
    private var cellBytes: [UInt8] = []
    /// For each cell, the offset in `cellBytes` just after it. A document is at most
    /// `PreviewLimits.maxSourceBytes` long, far below what 32 bits can hold.
    private var cellEnds: [UInt32] = []
    /// For each row, the index of its first cell, followed by the total number of cells.
    private var rowStarts: [Int] = [0]
    /// For each row, the 1-based source line it starts on.
    package private(set) var rowLines: [Int] = []
    /// The original bytes of each record, including field quoting and embedded line endings,
    /// excluding the record terminator. Set by the parser, even for a truncated final table.
    package fileprivate(set) var rowSourceRanges: [Range<Int>] = []
    /// The widest row, in cells. Narrower rows read as empty text in their missing columns.
    package private(set) var columnCount = 0
    package private(set) var diagnostics: [DelimitedDiagnostic] = []
    package private(set) var diagnosticCount = 0
    /// The limits that cut the table short, in the order they were reached.
    package private(set) var limitsReached: [PreviewLimit] = []

    package var rowCount: Int { rowLines.count }
    /// True when rows or columns were left out because a limit was reached.
    package var isTruncated: Bool { !limitsReached.isEmpty }

    /// How many cells the row has in the source, before padding.
    package func cellCount(inRow row: Int) -> Int { rowStarts[row + 1] - rowStarts[row] }

    /// The text of a cell, or empty text when the row is shorter than `column`.
    package func cell(row: Int, column: Int) -> String {
        guard column < cellCount(inRow: row) else { return "" }
        let index = rowStarts[row] + column
        let start = index == 0 ? 0 : Int(cellEnds[index - 1])
        return String(decoding: cellBytes[start..<Int(cellEnds[index])], as: UTF8.self)
    }

    /// One row padded with empty text to `columnCount` cells.
    package func row(_ row: Int) -> [String] {
        (0..<columnCount).map { cell(row: row, column: $0) }
    }

    /// Every row, padded. This copies the whole table; a table view should ask for cells.
    package var rows: [[String]] { (0..<rowCount).map(row) }

    fileprivate mutating func beginRow(line: Int) { rowLines.append(line) }

    fileprivate mutating func appendCell(_ bytes: [UInt8]) {
        cellBytes.append(contentsOf: bytes)
        cellEnds.append(UInt32(cellBytes.count))
    }

    fileprivate mutating func endRow() {
        rowStarts.append(cellEnds.count)
        columnCount = max(columnCount, cellCount(inRow: rowLines.count - 1))
    }

    fileprivate mutating func note(_ kind: DelimitedDiagnostic.Kind) {
        diagnosticCount += 1
        guard diagnostics.count < Self.maxListedDiagnostics else { return }
        diagnostics.append(DelimitedDiagnostic(kind: kind, row: rowLines.count, line: rowLines.last ?? 1))
    }

    fileprivate mutating func noteLimit(_ limit: PreviewLimit) {
        if !limitsReached.contains(limit) { limitsReached.append(limit) }
    }
}

package enum DelimitedParsing: Sendable, Equatable {
    case parsed(DelimitedTable)
    /// The document is too large to read at all.
    case limited(PreviewLimit)
    case cancelled
}

extension DelimitedTable {
    /// Source cell starts and header indexes, without retaining a second copy of the CSV.
    package struct HistoryColumns: Sendable {
        fileprivate var names: [String]
        fileprivate var cells: [(byte: UInt32, column: UInt32)] = []
        package func name(at byte: Int) -> String? {
            var low = 0, high = cells.count
            while low < high {
                let middle = low + (high - low) / 2
                if cells[middle].byte <= byte { low = middle + 1 } else { high = middle }
            }
            guard low > 0 else { return nil }
            let column = Int(cells[low - 1].column)
            return column < names.count ? names[column] : nil
        }
    }

    package static func historyColumns(in bytes: Data, progress: Progress) -> HistoryColumns? {
        guard !bytes.isEmpty, bytes.count <= SizePolicy.standard.functionNavigation else { return nil }
        var reader = DelimitedReader(
            bytes: Array(bytes), delimiter: 44, limits: .standard,
            poll: CancellationPoll { progress.isCancelled })
        return try? reader.historyColumns()
    }

    /// Names are decoded as CSV. Each navigation range includes its original quoting.
    package static func columnHeadings(in text: String) throws -> [LanguageSymbol] {
        guard text.utf8.count <= SizePolicy.standard.functionNavigation else {
            throw LanguageError.invalid("This file is too large for Function List.")
        }
        try Task.checkCancellation()
        var reader = DelimitedReader(
            bytes: Array(text.utf8), delimiter: 44, limits: .standard,
            poll: CancellationPoll { Task.isCancelled })
        return try reader.readHeadings()
    }

    /// Parses UTF-8 text. `delimiter` is a comma or a tab; any other ASCII character also works.
    /// A delimiter that is not ASCII is a programming error and stops the program: it could only
    /// be read as some other character, which would show a table the document does not contain.
    ///
    /// A byte order mark is skipped. Rows end at LF, CRLF or CR; a line break at the very end of
    /// the document does not start another row. Bytes that are not valid UTF-8 are shown as the
    /// replacement character. The parser reads malformed quoting the way it is most likely
    /// meant and records a diagnostic.
    package static func parse(
        _ source: Data, delimiter: Character, limits: PreviewLimits = .standard,
        isCancelled: @escaping () -> Bool = { Task.isCancelled }
    ) -> DelimitedParsing {
        guard source.count <= limits.maxSourceBytes, source.count <= Int(UInt32.max) else {
            return .limited(.sourceTooLarge(maxBytes: limits.maxSourceBytes))
        }
        guard let delimiterByte = delimiter.asciiValue else {
            preconditionFailure("DelimitedTable.parse needs an ASCII delimiter")
        }
        var reader = DelimitedReader(
            bytes: Array(source), delimiter: delimiterByte, limits: limits, poll: CancellationPoll(isCancelled))
        do {
            try reader.readAll()
            return .parsed(reader.table)
        } catch {
            return .cancelled
        }
    }

    package static func parse(
        _ source: String, delimiter: Character, limits: PreviewLimits = .standard,
        isCancelled: @escaping () -> Bool = { Task.isCancelled }
    ) -> DelimitedParsing {
        parse(Data(source.utf8), delimiter: delimiter, limits: limits, isCancelled: isCancelled)
    }
}

private struct DelimitedReader {
    private enum FieldEnd { case delimiter, lineBreak, endOfInput }

    private let bytes: [UInt8]
    private let delimiter: UInt8
    private let limits: PreviewLimits
    private let poll: CancellationPoll
    private var position = 0
    /// The 1-based line that `position` is on.
    private var line = 1
    private(set) var table = DelimitedTable()

    init(bytes: [UInt8], delimiter: UInt8, limits: PreviewLimits, poll: CancellationPoll) {
        self.bytes = bytes
        self.delimiter = delimiter
        self.limits = limits
        self.poll = poll
        let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]
        if bytes.starts(with: byteOrderMark) { position = byteOrderMark.count }
    }

    mutating func historyColumns() throws -> DelimitedTable.HistoryColumns {
        var headers = self
        let names = try headers.readHeadings().map { String($0.name.prefix(96)) }
        var result = DelimitedTable.HistoryColumns(names: names)
        var column: UInt32 = 0
        while true {
            result.cells.append((UInt32(position), column))
            var value: [UInt8] = []
            switch try readField(into: &value) {
            case .delimiter: column += 1
            case .lineBreak:
                column = 0
                if position == bytes.count {
                    result.cells.append((UInt32(position), UInt32.max))
                    return result
                }
            case .endOfInput: return result
            }
        }
    }

    mutating func readHeadings() throws -> [LanguageSymbol] {
        guard position < bytes.count else { return [] }
        var offset = String(decoding: bytes[..<position], as: UTF8.self).utf16.count
        var symbols: [LanguageSymbol] = []
        table.beginRow(line: line)
        while true {
            let start = position, firstLine = line
            var field: [UInt8] = []
            let end = try readField(into: &field)
            guard table.diagnosticCount == 0 else {
                throw LanguageError.invalid(
                    "Check the quotation marks in the first CSV row, then reopen Function List.")
            }
            var stop = position
            switch end {
            case .delimiter: stop -= 1
            case .lineBreak:
                stop -= 1
                if bytes[stop] == 10 && stop > start && bytes[stop - 1] == 13 { stop -= 1 }
            case .endOfInput: break
            }
            let value = String(decoding: field, as: UTF8.self)
            let title =
                value.isEmpty
                ? "Column \(symbols.count + 1)"
                : value
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            let length = String(decoding: bytes[start..<stop], as: UTF8.self).utf16.count
            symbols.append(
                LanguageSymbol(name: title, range: NSRange(location: offset, length: length), line: firstLine))
            guard end == .delimiter else { return symbols }
            guard symbols.count < 10_000 else {
                throw LanguageError.invalid("The first CSV row exceeds 10,000 columns.")
            }
            offset += length + 1
        }
    }

    mutating func readAll() throws {
        while position < bytes.count {
            guard table.rowCount < limits.delimitedMaxRows else {
                table.noteLimit(.tooManyRows(shown: limits.delimitedMaxRows))
                return
            }
            try readRow()
        }
    }

    private mutating func readRow() throws {
        let rowStart = position
        table.beginRow(line: line)
        var column = 0
        var end = FieldEnd.delimiter
        while end == .delimiter {
            var field: [UInt8] = []
            end = try readField(into: &field)
            if column < limits.delimitedMaxColumns {
                table.appendCell(field)
            } else {
                table.noteLimit(.tooManyColumns(shown: limits.delimitedMaxColumns))
            }
            column += 1
        }
        var rowEnd = position
        if end == .lineBreak {
            rowEnd -= 1
            if bytes[rowEnd] == 10, rowEnd > rowStart, bytes[rowEnd - 1] == 13 { rowEnd -= 1 }
        }
        table.rowSourceRanges.append(rowStart..<rowEnd)
        table.endRow()
    }

    /// Reads one value and the delimiter or line break after it.
    private mutating func readField(into field: inout [UInt8]) throws -> FieldEnd {
        // Counted here as well, so that a row of empty values is polled too.
        try poll.checkpoint()
        let fieldStart = position
        var hasStrayQuote = false
        var hasTextAfterClosingQuote = false
        if position < bytes.count, bytes[position] == PreviewByte.quote {
            position += 1
            guard try readQuotedText(into: &field) else {
                table.note(.unterminatedQuote)
                return .endOfInput
            }
            hasTextAfterClosingQuote = position < bytes.count && !isFieldEnd(bytes[position])
            hasStrayQuote = hasTextAfterClosingQuote
        }
        while position < bytes.count, !isFieldEnd(bytes[position]) {
            try poll.checkpoint()
            if bytes[position] == PreviewByte.quote { hasStrayQuote = true }
            field.append(bytes[position])
            position += 1
        }
        // The quotes of such a value were not quoting, so nothing is removed: the value is its
        // bytes as written. This keeps "shown as written" true for malformed rows as well.
        if hasTextAfterClosingQuote { field = Array(bytes[fieldStart..<position]) }
        if hasStrayQuote { table.note(.strayQuote) }
        guard position < bytes.count else { return .endOfInput }
        if bytes[position] == delimiter {
            position += 1
            return .delimiter
        }
        consumeLineBreak()
        return .lineBreak
    }

    /// Reads up to and past the closing quote. Returns false when the input ends first.
    private mutating func readQuotedText(into field: inout [UInt8]) throws -> Bool {
        while position < bytes.count {
            try poll.checkpoint()
            let byte = bytes[position]
            if byte == PreviewByte.quote {
                position += 1
                guard position < bytes.count, bytes[position] == PreviewByte.quote else { return true }
                field.append(PreviewByte.quote)
                position += 1
            } else if byte == PreviewByte.lineFeed || byte == PreviewByte.carriageReturn {
                let start = position
                consumeLineBreak()
                field.append(contentsOf: bytes[start..<position])
            } else {
                field.append(byte)
                position += 1
            }
        }
        return false
    }

    private func isFieldEnd(_ byte: UInt8) -> Bool {
        byte == delimiter || byte == PreviewByte.lineFeed || byte == PreviewByte.carriageReturn
    }

    /// Moves past the LF, CRLF or CR at `position` and counts the line.
    private mutating func consumeLineBreak() {
        let isCRLF =
            bytes[position] == PreviewByte.carriageReturn && position + 1 < bytes.count
            && bytes[position + 1] == PreviewByte.lineFeed
        position += isCRLF ? 2 : 1
        line += 1
    }
}

extension DelimitedTable {
    /// Pipe tables need a header line. Use empty cells there when all copied rows are data.
    package static func markdownTable(
        from text: String, newline: String, firstRowIsHeader: Bool = true, limits: PreviewLimits = .standard
    ) -> String? {
        guard !text.isEmpty, !text.utf8.contains(0),
            case .parsed(let table) = parse(text, delimiter: "\t", limits: limits),
            !table.isTruncated, table.columnCount > 0, table.rowCount > 0,
            table.rowCount + (firstRowIsHeader ? 0 : 1) <= limits.markdownMaxTableCells / table.columnCount
        else { return nil }
        let escape = Set("\\|`*_~[]!<>&".utf8)
        let separator = newline + "|" + String(repeating: " --- |", count: table.columnCount)
        var bytes: [UInt8] = []
        if !firstRowIsHeader {
            bytes.append(
                contentsOf: ("|" + String(repeating: "  |", count: table.columnCount) + separator + newline).utf8)
        }
        for row in 0..<table.rowCount {
            if row > 0 { bytes.append(contentsOf: newline.utf8) }
            bytes.append(124)
            for column in 0..<table.columnCount {
                bytes.append(32)
                let value = table.cell(row: row, column: column).utf8
                var previous: UInt8?
                for index in value.indices {
                    let byte = value[index]
                    switch byte {
                    case 13: bytes.append(32)
                    case 10: if previous != 13 { bytes.append(32) }
                    case 9: bytes.append(contentsOf: "&#9;".utf8)
                    case 32 where index == value.startIndex || value.index(after: index) == value.endIndex:
                        bytes.append(contentsOf: "&#32;".utf8)
                    default:
                        if escape.contains(byte) { bytes.append(92) }
                        bytes.append(byte)
                    }
                    previous = byte
                    guard bytes.count <= limits.maxOutputBytes else { return nil }
                }
                bytes.append(contentsOf: " |".utf8)
            }
            if row == 0 && firstRowIsHeader { bytes.append(contentsOf: separator.utf8) }
            guard bytes.count <= limits.maxOutputBytes else { return nil }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
