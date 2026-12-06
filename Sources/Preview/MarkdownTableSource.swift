// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Physical UTF-8 spans from the same parse that produced the rendered tables, in DOM order.
package struct MarkdownTableSource: Equatable, Sendable {
    let columns: Int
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
    package enum Insertion: String, CaseIterable, Sendable {
        case rowAbove = "Add Row Above"
        case rowBelow = "Add Row Below"
        case columnLeft = "Add Column to the Left"
        case columnRight = "Add Column to the Right"
    }

    package struct InsertedText: Sendable {
        package let offset: Int
        package let text: String
    }

    package var cellCount: Int { columns * (body.count + 1) }

    /// The header always precedes the alignment line, even when it is hidden in Preview.
    package func canInsert(_ action: Insertion, header: Bool, documentCells: Int) -> Bool {
        let limits = PreviewLimits.standard
        switch action {
        case .rowAbove, .rowBelow:
            return !(header && action == .rowAbove) && documentCells <= limits.markdownMaxTableCells - columns
        case .columnLeft, .columnRight:
            return columns < limits.markdownMaxTableColumns
                && documentCells <= limits.markdownMaxTableCells - body.count - 1
        }
    }

    package func insertions(
        for action: Insertion, in source: Data, header isHeader: Bool, row: Int, column: Int, documentCells: Int
    ) -> [InsertedText]? {
        guard contains(header: isHeader, row: row, column: column),
            canInsert(action, header: isHeader, documentCells: documentCells)
        else { return nil }
        switch action {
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
                ? [InsertedText(offset: at, text: text)] : nil
        case .columnLeft, .columnRight:
            let index = column + (action == .columnRight ? 1 : 0)
            var edits: [InsertedText] = []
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
                edits.append(InsertedText(offset: span.lowerBound + offset, text: insertion))
            }
            return edits
        }
    }
}
