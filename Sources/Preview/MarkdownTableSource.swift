// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Physical UTF-8 spans from the same parse that produced the rendered tables, in DOM order.
package struct MarkdownTableSource: Equatable, Sendable {
    let columns: Int
    let showsHeader: Bool
    let header: Range<Int>
    let delimiter: Range<Int>
    let body: [Range<Int>]

    package struct Cell: Sendable {
        package let range: Range<Int>
        package let text: String
        let prefix: String
        let suffix: String
        var openStart = false
        var openEnd = false
        var needsHeaderPipe = false

        /// Keep inline Markdown, escaping only a pipe that would split the row, or a final
        /// backslash that could consume the next delimiter. Newlines belong to separate rows.
        package func replacement(for draft: String) -> String? {
            guard !draft.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { return nil }
            let onlyBlanks = draft.utf8.allSatisfy(PreviewByte.isBlank)
            var bytes = Array(prefix.utf8)
            if openStart {
                let probe = Array((openEnd ? draft : draft + " |").utf8)[...]
                if needsHeaderPipe || onlyBlanks || probe.first.map(PreviewByte.isBlank) == true
                    || MarkdownBlockParser.startsBlock(probe, interruptingParagraph: false)
                {
                    bytes.append(contentsOf: "| ".utf8)
                }
            }
            var escaping = false
            for byte in draft.utf8 {
                if byte == 124 && !escaping { bytes.append(92) }
                bytes.append(byte)
                escaping = byte == 92 && !escaping
            }
            if escaping { bytes.append(92) }
            bytes.append(contentsOf: suffix.utf8)
            if openEnd && onlyBlanks { bytes.append(contentsOf: " |".utf8) }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    package func contains(header: Bool, row: Int, column: Int) -> Bool {
        (0..<columns).contains(column) && (header ? row == 0 : body.indices.contains(row))
    }

    package func cell(in data: Data, header isHeader: Bool, row: Int, column: Int) -> Cell? {
        guard contains(header: isHeader, row: row, column: column) else { return nil }
        let span = isHeader ? header : body[row]
        guard span.lowerBound >= data.startIndex, span.upperBound <= data.endIndex else { return nil }
        let line = Array(data[span])[...]
        let content = MarkdownText.trimmingBlanks(line)
        var count = 0, found: MarkdownLine?
        MarkdownBlockParser.visitTableCells(line) { raw in
            if count == column { found = raw }
            count += 1
        }
        let start = span.lowerBound
        if let raw = found {
            let trimmed = MarkdownText.trimmingBlanks(raw)
            let i = trimmed.isEmpty ? raw.startIndex + min(raw.count, 1) : trimmed.startIndex
            let end = trimmed.isEmpty ? i : trimmed.endIndex
            // Outer delimiters keep empty or newly block-like edge cells inside the table.
            return Cell(
                range: (start + i)..<(start + end), text: String(decoding: trimmed, as: UTF8.self),
                prefix: "", suffix: "", openStart: column == 0 && content.first != 124,
                openEnd: raw.endIndex == content.endIndex,
                needsHeaderPipe: isHeader && columns == 1 && raw.endIndex == content.endIndex)
        }
        // Short body rows render with empty cells. Materialize just the missing columns up
        // to the one being edited. A final escaped pipe belongs to the last value.
        var slashes = 0
        if content.last == 124 { slashes = content.dropLast().reversed().prefix { $0 == 92 }.count }
        let closed = content.last == 124 && slashes.isMultiple(of: 2)
        let at = start + content.endIndex
        return Cell(
            range: at..<at, text: "",
            prefix: (closed ? "" : " |") + String(repeating: "  |", count: column - count) + " ", suffix: " |")
    }
}

extension MarkdownTableSource {
    package enum Action: String, CaseIterable, Sendable {
        case rowAbove = "Add Row Above"
        case rowBelow = "Add Row Below"
        case columnLeft = "Add Column to the Left"
        case columnRight = "Add Column to the Right"
        case deleteRow = "Delete Row"
        case deleteColumn = "Delete Column"
    }

    package struct SourceEdit: Sendable {
        package let range: Range<Int>
        package let text: String
    }

    package var cellCount: Int { columns * (body.count + 1) }

    /// The header always precedes the alignment line, even when it is hidden in Preview.
    package func canPerform(_ action: Action, header: Bool, documentCells: Int) -> Bool {
        let limits = PreviewLimits.standard
        switch action {
        case .deleteRow, .deleteColumn: return true
        case .rowAbove, .rowBelow:
            return !(header && action == .rowAbove) && documentCells <= limits.markdownMaxTableCells - columns
        case .columnLeft, .columnRight:
            return columns < limits.markdownMaxTableColumns
                && documentCells <= limits.markdownMaxTableCells - body.count - 1
        }
    }

    package func edits(
        for action: Action, in source: Data, header isHeader: Bool, row: Int, column: Int, documentCells: Int
    ) -> [SourceEdit]? {
        guard contains(header: isHeader, row: row, column: column),
            canPerform(action, header: isHeader, documentCells: documentCells)
        else { return nil }
        switch action {
        case .deleteRow:
            if isHeader {
                if body.isEmpty { return [removeTable(in: source)] }
                // Markdown requires a structural header. Empty cells hide it in Preview.
                let empty = "|" + String(repeating: "  |", count: columns)
                let text =
                    source.count - header.count + empty.utf8.count <= PreviewLimits.standard.maxSourceBytes
                    ? empty : String(repeating: "|", count: columns + 1)
                return [SourceEdit(range: header, text: text)]
            }
            if !showsHeader && body.count == 1 { return [removeTable(in: source)] }
            let previousEnd = row == 0 ? delimiter.upperBound : body[row - 1].upperBound
            let end = body[row].upperBound
            // At EOF consume the preceding newline to retain the missing final newline.
            let range =
                end == source.endIndex
                ? previousEnd..<end : afterNewline(at: previousEnd, in: source)..<afterNewline(at: end, in: source)
            return [SourceEdit(range: range, text: "")]
        case .deleteColumn:
            if columns == 1 { return [removeTable(in: source)] }
            var edits: [SourceEdit] = []
            for span in [header, delimiter] + body {
                guard !Task.isCancelled else { return nil }
                if let edit = removeColumn(column, from: span, in: source) { edits.append(edit) }
            }
            return edits
        case .rowAbove, .rowBelow:
            let index = isHeader ? 0 : row + (action == .rowBelow ? 1 : 0)
            let preceding = index == 0 ? delimiter : body[index - 1]
            let at = preceding.upperBound
            // The alignment line is always a continuation: its prefix contains the
            // quote markers and indentation needed here, never a list bullet.
            let lineStart = source[..<delimiter.lowerBound].lastIndex { $0 == 10 || $0 == 13 }.map { $0 + 1 } ?? 0
            let prefix = String(decoding: source[lineStart..<delimiter.lowerBound], as: UTF8.self)
            let ending: Int
            if at < source.count {
                ending = at
            } else if index > 1 {
                ending = body[index - 2].upperBound
            } else {
                ending = index == 1 ? delimiter.upperBound : header.upperBound
            }
            let eol = source[ending] == 13 ? (source[ending...].dropFirst().first == 10 ? "\r\n" : "\r") : "\n"
            let text = eol + prefix + "|" + String(repeating: "  |", count: columns)
            return source.count + text.utf8.count <= PreviewLimits.standard.maxSourceBytes
                ? [SourceEdit(range: at..<at, text: text)] : nil
        case .columnLeft, .columnRight:
            let index = column + (action == .columnRight ? 1 : 0)
            var edits: [SourceEdit] = []
            var size = source.count
            for span in [header, delimiter] + body {
                guard !Task.isCancelled else { return nil }
                let line = Array(source[span])[...]
                let content = MarkdownText.trimmingBlanks(line)
                let cell = span == delimiter ? " --- " : "  "
                var count = 0, boundary: Int?, end = content.startIndex
                MarkdownBlockParser.visitTableCells(line) { raw in
                    if count == index { boundary = raw.startIndex }
                    count += 1
                    end = raw.endIndex
                }
                // Missing trailing cells are already empty in the rendered row.
                guard index <= count else { continue }
                let insertion: String
                let offset: Int
                if content.elementsEqual([PreviewByte.pipe]) {
                    // A lone pipe spells one empty cell with no closing delimiter.
                    offset = content.endIndex
                    insertion = "  |  |"
                } else if let boundary {
                    offset = boundary
                    insertion = (index == 0 && content.first != PreviewByte.pipe ? "|" : "") + cell + "|"
                } else {
                    offset = content.endIndex
                    // If there was no outer pipe, first close the previous last cell.
                    insertion = (end == offset ? " |" : "") + cell + "|"
                }
                size += insertion.utf8.count
                guard size <= PreviewLimits.standard.maxSourceBytes else { return nil }
                let at = span.lowerBound + offset
                edits.append(SourceEdit(range: at..<at, text: insertion))
            }
            return edits
        }
    }

    private func afterNewline(at end: Int, in source: Data) -> Int {
        guard end < source.endIndex else { return end }
        return source[end] == 13 && end + 1 < source.endIndex && source[end + 1] == 10 ? end + 2 : end + 1
    }

    private func removeTable(in source: Data) -> SourceEdit {
        let start = source[..<header.lowerBound].lastIndex { $0 == 10 || $0 == 13 }.map { $0 + 1 } ?? 0
        let end = (body.last ?? delimiter).upperBound
        // A list marker belongs to its item. Keep it and its newline for any following child blocks.
        let hasListMarker = source[start..<header.lowerBound].contains {
            !PreviewByte.isBlank($0) && $0 != PreviewByte.greaterThan
        }
        let range = hasListMarker ? header.lowerBound..<end : start..<afterNewline(at: end, in: source)
        return SourceEdit(range: range, text: "")
    }

    private func removeColumn(_ column: Int, from span: Range<Int>, in source: Data) -> SourceEdit? {
        let line = Array(source[span])[...]
        let content = MarkdownText.trimmingBlanks(line)
        var count = 0, selected: Range<Int>?
        MarkdownBlockParser.visitTableCells(line) { raw in
            if count == column { selected = raw.startIndex..<raw.endIndex }
            count += 1
        }
        // Short rows have no bytes for padded cells.
        guard let cell = selected else { return nil }
        let base = span.lowerBound
        if count == 1 {
            // Keep an empty body row inside the table when its only written cell goes away.
            return SourceEdit(range: (base + content.startIndex)..<(base + content.endIndex), text: "|")
        }
        var start = cell.lowerBound, end = cell.upperBound
        if column + 1 < count {
            // An open first cell leaves its following pipe as the new leading delimiter.
            if column != 0 || content.first == PreviewByte.pipe { end += 1 }
        } else if end < content.endIndex {
            // Keep the outer pipe. For an open last cell, its preceding pipe becomes the outer pipe.
            start -= 1
        }
        return SourceEdit(range: (base + start)..<(base + end), text: "")
    }
}

extension MarkdownTableSource {
    package struct BlockPaste: Sendable {
        package static let byteLimit = 256 * 1024
        package let edits: [SourceEdit]
        package let rows: Int
        package let width: Int
        package let addedRows: Int
        package let replacements: Int
        package let differences: String
    }

    package enum PasteIssue: Error, Equatable {
        case invalid, tooLarge, multiLine, ragged, noChange, structure
        case tooWide(copied: Int, available: Int)
    }

    /// Preserve literal spreadsheet text. Protect spaces the Markdown parser would trim.
    /// A newline in a quoted field cannot be represented as a pipe cell.
    private static func literalCell(_ value: String) throws -> String {
        guard !value.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) else {
            throw PasteIssue.multiLine
        }
        let bytes = value.utf8
        var result: [UInt8] = []
        for i in bytes.indices {
            let byte = bytes[i]
            switch byte {
            case 10, 13: throw PasteIssue.multiLine
            case 9: result.append(contentsOf: "&#9;".utf8)
            case 32 where i == bytes.startIndex || bytes.index(after: i) == bytes.endIndex:
                result.append(contentsOf: "&#32;".utf8)
            default:
                if byte == 96 || "\\|*_~[]!<>&".utf8.contains(byte) { result.append(92) }
                result.append(byte)
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Visit each touched row once. Keep all bytes outside the rectangle, including any
    /// surplus cells the renderer hides. Pad short rows only up to the new rectangle.
    private func pasteRow(
        in source: Data, span: Range<Int>, column: Int, values: [String], previous: inout [String]
    ) throws -> SourceEdit? {
        guard span.count <= BlockPaste.byteLimit else { throw PasteIssue.tooLarge }
        let line = Array(source[span])[...]
        let content = MarkdownText.trimmingBlanks(line)
        var start: Int?, end = content.startIndex, upper = content.endIndex, count = 0
        MarkdownBlockParser.visitTableCells(line) { raw in
            if count == column { start = raw.startIndex }
            if (column..<(column + values.count)).contains(count) {
                previous.append(String(decoding: MarkdownText.trimmingBlanks(raw), as: UTF8.self))
                upper = raw.endIndex
            }
            end = raw.endIndex
            count += 1
        }
        previous.append(contentsOf: repeatElement("", count: values.count - previous.count))
        guard !zip(previous, values).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return nil }
        let lower = start ?? content.endIndex
        var prefix = ""
        if start == nil {
            prefix = (end == content.endIndex ? " |" : "") + String(repeating: "  |", count: column - count)
        } else if column == 0, content.first != PreviewByte.pipe {
            prefix = "|"
        }
        let text = prefix + " " + values.joined(separator: " | ") + (upper == content.endIndex ? " |" : " ")
        return SourceEdit(range: (span.lowerBound + lower)..<(span.lowerBound + upper), text: text)
    }

    /// A value must not be able to reorder the review labels or introduce another review row.
    private static func reviewText(_ value: String) -> String {
        var result = ""
        for scalar in value.debugDescription.unicodeScalars {
            if scalar.properties.isBidiControl || scalar.properties.generalCategory == .control
                || CharacterSet.newlines.contains(scalar) || scalar.value == 0xFEFF
            {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    package func planPaste(
        _ clipboard: String, in source: Data, header isHeader: Bool, row: Int, column: Int, documentCells: Int
    ) throws -> BlockPaste {
        guard contains(header: isHeader, row: row, column: column), !isHeader || showsHeader,
            source.startIndex == 0, (body.last ?? delimiter).upperBound <= source.endIndex,
            !clipboard.isEmpty, clipboard.utf8.count <= BlockPaste.byteLimit, !clipboard.utf8.contains(0)
        else { throw PasteIssue.invalid }
        // The clipboard contains text. A leading U+FEFF belongs to the first value.
        let input = clipboard.utf8.starts(with: [239, 187, 191]) ? "\u{FEFF}" + clipboard : clipboard
        var pasteLimits = PreviewLimits.standard
        pasteLimits.delimitedMaxColumns = pasteLimits.markdownMaxTableColumns
        guard case .parsed(let copied) = DelimitedTable.parse(input, delimiter: "\t", limits: pasteLimits),
            copied.diagnosticCount == 0, copied.columnCount > 0, copied.rowCount > 0
        else { throw PasteIssue.invalid }
        let width = copied.columnCount
        guard !copied.isTruncated, copied.rowCount <= 4096 / width else { throw PasteIssue.tooLarge }
        guard width <= columns - column else {
            throw PasteIssue.tooWide(copied: width, available: columns - column)
        }
        let first = isHeader ? -1 : row
        let growth = max(0, first + copied.rowCount - body.count)
        let limits = PreviewLimits.standard
        guard documentCells <= limits.markdownMaxTableCells - growth * columns else { throw PasteIssue.tooLarge }
        var edits: [SourceEdit] = []
        var changes = "", replacements = 0, appended = ""
        var continuation = ""
        if growth > 0 {
            // Use the same indentation and line ending as Add Row Below.
            guard
                let blank = self.edits(
                    for: .rowBelow, in: source, header: body.isEmpty, row: max(0, body.count - 1),
                    column: column, documentCells: documentCells)?.first
            else { throw PasteIssue.tooLarge }
            continuation = String(blank.text.dropLast(columns * 3))
            guard continuation.utf8.count <= BlockPaste.byteLimit / growth else { throw PasteIssue.tooLarge }
        }
        var changedBytes = 0
        for i in 0..<copied.rowCount {
            try Task.checkCancellation()
            guard copied.cellCount(inRow: i) == width else { throw PasteIssue.ragged }
            let target = first + i
            let values = try copied.row(i).map(Self.literalCell)
            var previous: [String] = []
            if target < body.count {
                if let edit = try pasteRow(
                    in: source, span: target < 0 ? header : body[target], column: column, values: values,
                    previous: &previous)
                {
                    edits.append(edit)
                    changedBytes += edit.text.utf8.count
                }
            } else {
                appended += continuation + String(repeating: "  |", count: column)
                appended += " " + values.joined(separator: " | ") + " |"
                appended += String(repeating: "  |", count: columns - column - width)
            }
            guard changedBytes + appended.utf8.count <= BlockPaste.byteLimit * 2 else { throw PasteIssue.tooLarge }
            for j in values.indices {
                let old = previous.isEmpty ? "" : previous[j]
                if !old.isEmpty, !old.utf8.elementsEqual(values[j].utf8) { replacements += 1 }
                let number = target + (showsHeader ? 2 : 1)
                changes += "\(number), \(column + j + 1)    \(Self.reviewText(old))  →  \(Self.reviewText(values[j]))\n"
                guard changes.utf8.count <= BlockPaste.byteLimit * 2 else { throw PasteIssue.tooLarge }
            }
        }
        if !appended.isEmpty {
            let at = (body.last ?? delimiter).upperBound
            edits.append(SourceEdit(range: at..<at, text: appended))
        }
        guard !edits.isEmpty else { throw PasteIssue.noChange }
        // Reparse once on the worker. Reject an edit that would hide the header or
        // change the shape of the table, including through enclosing list syntax.
        var candidate = Data()
        var cursor = 0
        for edit in edits {
            candidate.append(source[cursor..<edit.range.lowerBound])
            candidate.append(contentsOf: edit.text.utf8)
            cursor = edit.range.upperBound
        }
        candidate.append(source[cursor...])
        guard candidate.count <= limits.maxSourceBytes else { throw PasteIssue.tooLarge }
        guard let map = MarkdownRenderer.renderWithScrollMap(candidate).map,
            map.tableCellCount == documentCells + growth * columns,
            let updated = map.editableTables.first(where: { $0.header.lowerBound == header.lowerBound }),
            updated.columns == columns, updated.showsHeader == showsHeader, updated.body.count == body.count + growth
        else { throw PasteIssue.structure }
        return BlockPaste(
            edits: edits, rows: copied.rowCount, width: width, addedRows: growth, replacements: replacements,
            differences: changes)
    }
}
