// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A single, immutable Source snapshot. Run on a worker, including when only the selection
/// is being counted. A fence, reference definition or link label can start outside it.
package struct ReadingStatistics: Sendable {
    package static let maximumBytes = 2 * 1024 * 1024
    package static let maximumLines = 100_000
    package let words: Int
    package let sections: Int

    fileprivate enum Failure: LocalizedError {
        case size, range, lines, cells, syntax

        var errorDescription: String? {
            switch self {
            case .size: return Strings.text("reading.size", "Use a document up to 2 MiB for reading statistics.")
            case .range: return Strings.text("reading.range", "Couldn’t read this text. Select the passage again.")
            case .lines: return Strings.text("reading.lines", "Use a Markdown document with up to 100,000 lines.")
            case .syntax:
                return Strings.text(
                    "reading.syntax",
                    "A paragraph has too much markup. Turn off “Exclude Markdown syntax and link destinations” to count it."
                )
            case .cells:
                return Strings.text("reading.cells", "This document has too many table cells for reading statistics.")
            }
        }
    }

    package static func count(
        source: Data, selection: Range<Int>?, markdown: Bool,
        excludeCode: Bool, excludeMarkup: Bool, excludeFrontMatter: Bool
    ) throws -> Self {
        try Task.checkCancellation()
        guard source.count <= maximumBytes else { throw Failure.size }
        let bytes = Array(source)
        let scope = selection ?? bytes.indices
        guard String(validating: bytes, as: UTF8.self) != nil,
            [scope.lowerBound, scope.upperBound].allSatisfy({
                $0 == bytes.count || (bytes.indices.contains($0) && bytes[$0] & 0xC0 != 0x80)
            })
        else { throw Failure.range }
        guard markdown else { return try measure(bytes[scope], sections: 0) }

        let lines = MarkdownText.lines(of: bytes, stoppingAfter: maximumLines)
        guard lines.count <= maximumLines else { throw Failure.lines }
        let first = bodyStart(in: lines)
        let poll = CancellationPoll { Task.isCancelled }
        var parser = MarkdownBlockParser(limits: .standard, poll: poll)
        let prose = MarkdownProse(lines: lines, bytes: bytes, scope: scope)
        if first > 0, excludeFrontMatter { prose.omit(0..<lines[first - 1].endIndex) }
        if excludeCode { parser.codeLines = IndexSet() }
        if excludeMarkup { parser.prose = prose }
        do {
            // Even when including metadata in the word count, its closing rule must never
            // turn the last metadata line into a Setext heading.
            let parsed = try parser.parse(Array(lines.dropFirst(first)), depth: 0, firstLine: first)
            var sections = 0
            for (index, block) in parsed.blocks.enumerated() {
                guard case .heading(_, _, let line) = block else { continue }
                // A Setext title may span several lines. The underline is not part of the title.
                let last = max(line, first + parsed.lineRanges[index].upperBound - 2)
                if (lines[line].startIndex..<lines[last].endIndex).overlaps(scope) { sections += 1 }
            }
            if let code = parser.codeLines {
                for index in code { prose.omit(lines[index].indices) }
            }
            try prose.removeInlineMarkup(references: parser.references, poll: poll)
            return try measure(prose.selectedBytes(), sections: sections)
        } catch PreviewStop.cancelled {
            throw CancellationError()
        } catch PreviewStop.tooManyTableCells {
            throw Failure.cells
        }
    }

    /// Only a closed, unindented YAML or TOML header at the very start of the document.
    private static func bodyStart(in lines: [MarkdownLine]) -> Int {
        guard let first = lines.first else { return 0 }
        let yaml = first.elementsEqual("---".utf8)
        guard yaml || first.elementsEqual("+++".utf8) else { return 0 }
        for index in lines.indices.dropFirst() {
            let line = lines[index]
            if line.elementsEqual(first) || (yaml && line.elementsEqual("...".utf8)) { return index + 1 }
        }
        return 0
    }

    private static func measure(_ bytes: ArraySlice<UInt8>, sections: Int) throws -> Self {
        try Task.checkCancellation()
        let text = String(decoding: bytes, as: UTF8.self) as NSString
        var words = 0
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: text.length), options: [.byWords, .localized, .substringNotRequired]
        ) { _, _, _, stop in
            words += 1
            if words.isMultiple(of: 1024), Task.isCancelled { stop.pointee = true }
        }
        try Task.checkCancellation()
        return Self(words: words, sections: sections)
    }
}

/// Optional source annotations from the existing Markdown passes. Keep original offsets
/// until after clipping to the requested byte range, even inside a hidden link destination.
final class MarkdownProse {
    private let lines: [MarkdownLine]
    private let scope: Range<Int>
    private let bytes: [UInt8]
    private enum Projection { case source, omitted, separator }
    private var projection: [Projection]
    private var paragraphs: [Range<Int>] = []

    init(lines: [MarkdownLine], bytes: [UInt8], scope: Range<Int>) {
        self.lines = lines
        self.bytes = bytes
        self.projection = Array(repeating: .source, count: bytes.count)
        self.scope = scope
    }

    func omit(_ range: Range<Int>) {
        for index in range { projection[index] = .omitted }
    }

    func omitLine(_ line: Int) { omit(lines[line].indices) }

    func omitMarker(line: Int, remaining: MarkdownLine, isTask: Bool) {
        let source = lines[line]
        let content = MarkdownText.trimmingLeadingBlanks(remaining)
        let start = source.endIndex - content.count
        omit(source.startIndex..<start)
        if isTask, content.count >= 3, content.first == PreviewByte.openBracket,
            content[content.startIndex + 2] == PreviewByte.closeBracket,
            [PreviewByte.space, UInt8(ascii: "x"), UInt8(ascii: "X")].contains(content[content.startIndex + 1])
        {
            omit(start..<(start + 3))
        }
    }

    func inline(_ range: Range<Int>) {
        let span = lines[range.lowerBound].startIndex..<lines[range.upperBound - 1].endIndex
        if scope.overlaps(span) { paragraphs.append(span) }
    }

    /// Each cell has its own inline context. Even inside a nested container, the end of
    /// the parsed row is the end of the original physical line.
    func tableRow(_ row: MarkdownLine, line: Int) {
        let offset = lines[line].endIndex - row.endIndex
        MarkdownBlockParser.visitTableCells(row) { cell in
            let span = (offset + cell.startIndex)..<(offset + cell.endIndex)
            if scope.overlaps(span), cell.contains(where: Self.hasSyntax) { paragraphs.append(span) }
        }
    }

    func removeInlineMarkup(references: [String: MarkdownReference], poll: CancellationPoll) throws {
        let renderer = MarkdownInlineRenderer(references: references, poll: poll)
        for span in paragraphs {
            try poll.checkpoint(span.count)
            guard bytes[span].contains(where: Self.hasSyntax) else { continue }
            let text = span.map { index -> UInt8 in
                if projection[index] == .omitted { return PreviewByte.space }
                let byte = bytes[index]
                return byte == PreviewByte.carriageReturn ? PreviewByte.lineFeed : byte
            }
            // The normal renderer allocates nodes and delimiter stacks per paragraph.
            // Bound that expansion separately from the document's raw byte budget.
            if text.count > 65_536 {
                var markers = 0
                for byte in text
                where Self.hasSyntax(byte) || byte == PreviewByte.backslash || byte == PreviewByte.lessThan {
                    markers += 1
                    if markers > 65_536 { throw ReadingStatistics.Failure.syntax }
                }
            }
            try renderer.markSyntax(text) { range in
                let start = span.lowerBound + range.lowerBound
                self.omit(start..<(span.lowerBound + range.upperBound))
                // Entity spellings are syntax, but dropping the separator in fish&nbsp;chips
                // would merge two words. Preserve a boundary without counting the entity name.
                if text[range.lowerBound] == PreviewByte.ampersand { self.projection[start] = .separator }
            }
        }
    }

    private static func hasSyntax(_ byte: UInt8) -> Bool {
        switch byte {
        case PreviewByte.openBracket, PreviewByte.ampersand, PreviewByte.star,
            PreviewByte.underscore, PreviewByte.backtick:
            return true
        default: return false
        }
    }

    func selectedBytes() -> ArraySlice<UInt8> {
        var output: [UInt8] = []
        output.reserveCapacity(scope.count)
        for index in scope {
            switch projection[index] {
            case .source: output.append(bytes[index])
            case .separator: output.append(PreviewByte.space)
            case .omitted: continue
            }
        }
        return output[...]
    }
}
