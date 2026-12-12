// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Local Markdown link uses, in Scintilla UTF-8 positions. The caller decides which
/// destinations are local and whether a path identifies the requested document.
package struct MarkdownLinkIndex: Sendable {
    package struct Use: Sendable {
        package let use: Range<Int>
        package let destination: Range<Int>
        package let address: String
        package let context: String
        package let repairable: Bool
    }
    package let uses: [Use]
    package let incomplete: Bool

    package static func scan(_ bytes: Data, progress: Progress) throws -> Self {
        let stopped = { progress.isCancelled || Task.isCancelled }
        if stopped() { throw CancellationError() }
        let skipped = Self(uses: [], incomplete: true)
        guard bytes.count <= ReadingStatistics.maximumBytes, ReviewUTF8.valid(bytes) else { return skipped }
        guard bytes.contains(PreviewByte.openBracket) else { return Self(uses: [], incomplete: false) }
        let source = Array(bytes)
        let lines = MarkdownText.lines(of: source, stoppingAfter: ReadingStatistics.maximumLines)
        guard lines.count <= ReadingStatistics.maximumLines else { return skipped }
        let first = ReadingStatistics.bodyStart(in: lines)
        if first == 0, let line = lines.first, line.elementsEqual("---".utf8) || line.elementsEqual("+++".utf8) {
            return skipped
        }
        let poll = CancellationPoll(stopped)
        let links = MarkdownLinkSource(lines: lines)
        var parser = MarkdownBlockParser(limits: .standard, poll: poll)
        parser.sourceLines = lines
        parser.links = links
        parser.codeLines = IndexSet(integersIn: 0..<first)
        do {
            _ = try parser.parse(Array(lines.dropFirst(first)), depth: 0, firstLine: first)
            if stopped() { throw CancellationError() }
            let raw = try MarkdownText.rawExamples(in: lines, codeLines: parser.codeLines ?? []).touched
            let renderer = MarkdownInlineRenderer(references: parser.references, poll: poll)
            let index = try links.resolve(source, excluding: raw, renderer: renderer)
            if stopped() { throw CancellationError() }
            return index
        } catch PreviewStop.cancelled {
            throw CancellationError()
        } catch PreviewStop.tooManyTableCells {
            return skipped
        } catch MarkdownLinkSource.Failure.nesting {
            return skipped
        }
    }
}

enum MarkdownLinkTarget {
    case inline(Range<Int>)
    case definition(String)
}

/// Only retained during an on-demand scan. Definitions can follow their uses.
final class MarkdownLinkSource {
    enum Failure: Error { case nesting }
    private struct Region {
        let spans: [Range<Int>]
        let line: Int
        var cell = false
        var discarded = false
    }

    private let lines: [MarkdownLine]
    private var regions: [Region] = []
    private var definitions: [String: (span: Range<Int>, line: Int)] = [:]
    private var tasks = Set<Int>()
    private var unsafe = Set<Range<Int>>()
    private var unknownReferences = false
    private var incomplete = false
    private var remaining = 256 * 1024
    private var uses: [MarkdownLinkIndex.Use] = []

    init(lines: [MarkdownLine]) { self.lines = lines }

    /// A tab at a container boundary can become padding. Anchor offsets at the
    /// unchanged end of the physical line, as for Markdown task editing.
    private func physical(_ range: Range<Int>, in row: MarkdownLine, at line: Int) -> Range<Int> {
        let offset = lines[line].endIndex - row.endIndex
        return (offset + range.lowerBound)..<(offset + range.upperBound)
    }

    func define(_ key: String, destination: Range<Int>, in row: MarkdownLine, at line: Int) {
        if let first = definitions[key] {
            unsafe.insert(first.span)
            incomplete = true
        } else {
            definitions[key] = (physical(destination, in: row, at: line), line)
        }
    }

    func omitTask(marker: Int) { tasks.insert(marker - 1) }

    func paragraph(_ rows: [MarkdownLine], at line: Int) {
        guard rows.contains(where: { $0.contains(PreviewByte.openBracket) }) else { return }
        let spans = rows.enumerated().map { i, row in physical(row.indices, in: row, at: line + i) }
        append(Region(spans: spans, line: line))
    }

    func record(_ text: MarkdownLine, in row: MarkdownLine, at line: Int, cell: Bool = false, discarded: Bool = false) {
        guard text.contains(PreviewByte.openBracket) else { return }
        append(Region(spans: [physical(text.indices, in: row, at: line)], line: line, cell: cell, discarded: discarded))
    }

    func tableRow(_ row: MarkdownLine, at line: Int, columns: Int) {
        var end = row.endIndex
        MarkdownBlockParser.visitTableCells(row, limit: columns) { cell in
            end = cell.endIndex
            record(MarkdownText.trimmingBlanks(cell), in: row, at: line, cell: true)
        }
        // An overflow cell is not rendered, but editing a shared definition
        // would still change its meaning. Never offer such a change.
        let tail = row[end...]
        guard tail.contains(PreviewByte.openBracket) else { return }
        guard tail.count <= 16 * 1024 else {
            unknownReferences = true
            return
        }
        MarkdownBlockParser.visitTableCells(tail) { cell in
            record(MarkdownText.trimmingBlanks(cell), in: row, at: line, cell: true, discarded: true)
        }
    }

    private func append(_ region: Region) {
        guard regions.count < 8192, let first = region.spans.first, let last = region.spans.last,
            last.upperBound - first.lowerBound <= 128 * 1024
        else {
            incomplete = true
            return
        }
        regions.append(region)
    }

    func resolve(_ source: [UInt8], excluding raw: IndexSet, renderer: MarkdownInlineRenderer) throws
        -> MarkdownLinkIndex
    {
        for region in regions {
            try renderer.poll.checkpoint()
            if uses.count >= 1024 || remaining <= 0 {
                incomplete = true
                break
            }
            // Match Preview's line joining and escaped table pipes. Every real
            // byte has an exact source offset, even for CRLF inside a quote.
            var text: [UInt8] = [], offsets: [Int] = []
            for span in region.spans {
                try renderer.poll.checkpoint(span.count)
                if let last = offsets.last {
                    text.append(PreviewByte.lineFeed)
                    offsets.append(last + 1)
                }
                var index = span.lowerBound
                while index < span.upperBound {
                    if region.cell, source[index] == PreviewByte.backslash, index + 1 < span.upperBound {
                        if source[index + 1] != PreviewByte.pipe {
                            text.append(source[index])
                            offsets.append(index)
                        }
                        index += 1
                    }
                    text.append(source[index])
                    offsets.append(index)
                    index += 1
                }
            }
            while let last = text.last, PreviewByte.isBlank(last) {
                text.removeLast()
                offsets.removeLast()
            }
            if let start = offsets.first, tasks.contains(start) {
                for i in text.indices.prefix(3) { text[i] = PreviewByte.space }
            }
            let touched = raw.intersects(integersIn: region.line..<(region.line + region.spans.count))
            let complete = try renderer.indexLinks(text) { use, target, image in
                self.collect(
                    use, target: target, image: image || region.discarded, text: text, offsets: offsets,
                    source: source, raw: raw, touched: touched)
            }
            if !complete { incomplete = true }
        }
        // An image that follows a reference can use the very same definition.
        // With incomplete coverage no shared definition is safe to rewrite.
        let protected = uses.map { hit in
            MarkdownLinkIndex.Use(
                use: hit.use, destination: hit.destination, address: hit.address,
                context: hit.context,
                repairable: hit.repairable && !unsafe.contains(hit.destination)
                    && ((!incomplete && !unknownReferences) || hit.use.contains(hit.destination.lowerBound)))
        }
        return MarkdownLinkIndex(uses: protected, incomplete: incomplete)
    }

    private func collect(
        _ range: Range<Int>, target: MarkdownLinkTarget, image: Bool, text: [UInt8],
        offsets: [Int], source: [UInt8], raw: IndexSet, touched: Bool
    ) {
        let destination: Range<Int>
        switch target {
        case .inline(let span):
            guard !image, !span.isEmpty else { return }
            destination = offsets[span.lowerBound]..<(offsets[span.upperBound - 1] + 1)
        case .definition(let key):
            guard let definition = definitions[key], !raw.contains(definition.line) else {
                incomplete = true
                return
            }
            destination = definition.span
            if image {
                unsafe.insert(destination)
                return
            }
        }
        guard !destination.isEmpty else { return }
        guard !touched, destination.count < 2048, destination.count <= remaining, uses.count < 1024 else {
            incomplete = true
            return
        }
        remaining -= destination.count
        let original = source[destination]
        let address = MarkdownText.unescaped(original)
        guard !address.contains(PreviewByte.lineFeed), !address.contains(PreviewByte.carriageReturn),
            let decoded = String(bytes: address, encoding: .utf8)
        else {
            incomplete = true
            return
        }
        let use = offsets[range.lowerBound]..<(offsets[range.upperBound - 1] + 1)
        uses.append(
            .init(
                use: use, destination: destination, address: decoded, context: Self.context(text, range),
                repairable: !original.contains(PreviewByte.backslash)))
    }

    /// Bound both lookup and retention even when a long line contains thousands of links.
    private static func context(_ text: [UInt8], _ range: Range<Int>) -> String {
        var start = max(0, range.lowerBound - 160)
        var end = min(text.count, range.upperBound + 160)
        while start < range.lowerBound && text[start] & 0xc0 == 0x80 { start += 1 }
        while end < text.count && text[end] & 0xc0 == 0x80 { end -= 1 }
        func terminal(_ i: Int) -> Bool {
            (text[i] == 46 || text[i] == 33 || text[i] == 63)
                && (i + 1 == text.count || PreviewByte.isWhitespace(text[i + 1]))
        }
        if let previous = (start..<range.lowerBound).last(where: terminal) { start = previous + 1 }
        if let next = (range.upperBound..<end).first(where: terminal) { end = next + 1 }
        func clean(_ bytes: ArraySlice<UInt8>) -> String {
            String(decoding: bytes, as: UTF8.self).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        if end - start > 640 {
            var cut = range.lowerBound + 256
            while text[cut] & 0xc0 == 0x80 { cut -= 1 }
            return clean(text[start..<cut]) + "… " + clean(text[range.upperBound..<end])
        }
        return clean(text[start..<end])
    }
}
