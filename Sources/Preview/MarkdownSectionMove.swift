// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A reviewable rotation of two adjacent byte spans in a single immutable document.
/// The outline supplies navigation positions. The block parser must agree on every
/// section boundary, including headings the selected section will pass on the way.
package struct MarkdownSectionMove: Sendable {
    package struct Heading: Equatable, Sendable {
        package let start: Int
        package let level: Int
        package init(start: Int, level: Int) {
            self.start = start
            self.level = level
        }
    }

    package let range: Range<Int>
    package let replacement: Data
    package let sourceLines: ClosedRange<Int>
    package let descendants: Int
    package let newStart: Int
    package let newLine: Int
    package let projectedOutline: [Heading]

    private enum Failure: LocalizedError {
        case limit, cells, unclear, raw, siblings, unchanged, structure

        var errorDescription: String? {
            switch self {
            case .limit:
                return Strings.text(
                    "section.move.limit",
                    "Use a Markdown document up to 2 MiB with at most 100,000 lines and 10,000 headings.")
            case .cells:
                return Strings.text(
                    "section.move.cells",
                    "This document has too many table cells to move sections. Try a smaller document.")
            case .unclear:
                return Strings.text(
                    "section.move.unclear",
                    "The section boundaries are unclear. Check for empty headings, headings inside lists or quotes, or unfinished front matter."
                )
            case .raw:
                return Strings.text(
                    "section.move.raw",
                    "The move would split an HTML comment or code example. Check the section boundaries.")
            case .siblings:
                return Strings.text(
                    "section.move.siblings", "Choose another heading at the same level under the same parent.")
            case .unchanged:
                return Strings.text(
                    "section.move.unchanged", "This move would leave the text unchanged. Choose another position.")
            case .structure:
                return Strings.text(
                    "section.move.structure",
                    "This move would change Markdown headings or link definitions. Check section breaks and code fences."
                )
            }
        }
    }

    /// Both indexes refer to the full source order, including collapsed descendants.
    /// Lines for the review are one-based. All byte positions are zero-based.
    package static func plan(
        source: Data, outline: [Heading], moving: Int, relativeTo target: Int, after: Bool
    ) throws -> Self {
        try Task.checkCancellation()
        guard source.count <= ReadingStatistics.maximumBytes, outline.count <= 10_000 else { throw Failure.limit }
        guard outline.indices.contains(moving), outline.indices.contains(target), moving != target else {
            throw Failure.siblings
        }
        guard ReviewUTF8.valid(source) else { throw Failure.unclear }
        let bytes = Array(source)
        let original = try parse(bytes)
        guard original.headings == outline else { throw Failure.unclear }
        let level = outline[moving].level
        func parent(_ index: Int) -> Int? { outline[..<index].lastIndex { $0.level < level } }
        func end(_ index: Int) -> Int {
            outline[(index + 1)...].firstIndex { $0.level <= level } ?? outline.count
        }
        guard outline[target].level == level, parent(moving) == parent(target) else { throw Failure.siblings }

        let stop = end(moving)
        let insertion = after ? end(target) : target
        guard insertion < moving || insertion > stop else { throw Failure.unchanged }
        let first = min(insertion, moving), middle = insertion < moving ? moving : stop, last = max(stop, insertion)
        let lower = outline[first].start, split = outline[middle].start
        let upper = last == outline.count ? bytes.count : outline[last].start
        let range = lower..<upper

        // Keep each section's own endings. If the last physical line has no terminator,
        // keep the existing separator between the spans, including CRLF and blank lines.
        // No newline is fabricated or discarded, and the last line stays unterminated.
        var separator = split
        if upper == bytes.count && !isEnding(bytes[upper - 1]) {
            while separator > lower && isEnding(bytes[separator - 1]) { separator -= 1 }
        }
        var replacement = Data(capacity: range.count)
        replacement.append(contentsOf: bytes[split..<upper])
        replacement.append(contentsOf: bytes[separator..<split])
        replacement.append(contentsOf: bytes[lower..<separator])
        guard !replacement.elementsEqual(bytes[range]) else { throw Failure.unchanged }
        var result = bytes
        result.replaceSubrange(range, with: replacement)
        let next = try parse(result)
        var expected = outline
        let right = outline[middle..<last].map { Heading(start: lower + ($0.start - split), level: $0.level) }
        let left = outline[first..<middle].map { Heading(start: $0.start + (upper - separator), level: $0.level) }
        expected.replaceSubrange(first..<last, with: right + left)
        guard next.headings == expected, next.references == original.references else { throw Failure.structure }
        try Task.checkCancellation()
        let moved = insertion < moving ? first : first + right.count
        let lastLine = stop == outline.count ? original.lineCount : original.lines[stop] - 1
        return Self(
            range: range, replacement: replacement, sourceLines: original.lines[moving]...lastLine,
            descendants: stop - moving - 1, newStart: next.headings[moved].start, newLine: next.lines[moved],
            projectedOutline: next.headings)
    }

    private static func isEnding(_ byte: UInt8) -> Bool {
        byte == PreviewByte.carriageReturn || byte == PreviewByte.lineFeed
    }

    private struct Index {
        let headings: [Heading]
        let lines: [Int]
        let lineCount: Int
        let references: [String: MarkdownReference]
    }

    private static func parse(_ bytes: [UInt8]) throws -> Index {
        try Task.checkCancellation()
        let lines = MarkdownText.lines(of: bytes, stoppingAfter: ReadingStatistics.maximumLines)
        guard lines.count <= ReadingStatistics.maximumLines else { throw Failure.limit }
        let first = ReadingStatistics.bodyStart(in: lines)
        if first == 0, let initial = lines.first,
            initial.elementsEqual("---".utf8) || initial.elementsEqual("+++".utf8)
        {
            throw Failure.unclear
        }
        var parser = MarkdownBlockParser(limits: .standard, poll: CancellationPoll { Task.isCancelled })
        // Neither metadata nor Markdown code can open a raw example in the body.
        if bytes.contains(PreviewByte.lessThan) { parser.codeLines = IndexSet(integersIn: 0..<first) }
        let parsed: MarkdownBlockParser.Result
        do {
            parsed = try parser.parse(Array(lines.dropFirst(first)), depth: 0, firstLine: first)
        } catch PreviewStop.cancelled {
            throw CancellationError()
        } catch PreviewStop.tooManyTableCells {
            throw Failure.cells
        }
        let literal = try parser.codeLines.map { try MarkdownText.rawExamples(in: lines, codeLines: $0).insideAtStart }
        var headings: [Heading] = [], numbers: [Int] = []
        for block in parsed.blocks {
            guard case .heading(let level, let text, let line) = block else { continue }
            guard literal?.contains(line) != true else { throw Failure.raw }
            guard !text.isEmpty else { throw Failure.unclear }
            guard headings.count < 10_000 else { throw Failure.limit }
            headings.append(Heading(start: lines[line].startIndex, level: level))
            numbers.append(line + 1)
        }
        return Index(headings: headings, lines: numbers, lineCount: lines.count, references: parser.references)
    }
}
