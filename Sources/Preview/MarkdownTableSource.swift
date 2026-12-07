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
