// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Physical UTF-8 spans from the same parse that produced the rendered tables, in DOM order.
package struct MarkdownTableSource: Equatable, Sendable {
    let columns: Int
    let header: Range<Int>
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

    package func cell(in data: Data, header isHeader: Bool, row: Int, column: Int) -> Cell? {
        guard (0..<columns).contains(column), isHeader ? row == 0 : body.indices.contains(row) else { return nil }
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
