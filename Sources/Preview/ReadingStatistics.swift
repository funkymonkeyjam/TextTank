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
    static func bodyStart(in lines: [MarkdownLine]) -> Int {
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
    var proofreading = false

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
            try renderer.markSyntax(text, proofreading: proofreading) { range in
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

/// DS-97, DS-100, DS-107. Proofread original bytes only. Never join words across
/// omitted syntax or submit a filtered copy with offsets that differ from Source.
package enum ProseRanges {
    enum Failure: Error { case uncertain, limit }

    package static func collect(
        _ source: Data, markdown: Bool, comments: [Range<Int>]? = nil, detecting selection: Range<Int>? = nil
    ) throws -> [Range<Int>] {
        try Task.checkCancellation()
        guard source.count <= 128 * 1024 else { throw Failure.limit }
        let bytes = Array(source)
        guard let text = String(validating: bytes, as: UTF8.self), !bytes.contains(0) else { throw Failure.uncertain }

        // Preserve physical offsets while parsing fences across consecutive line comments.
        // A single line may also contain several block comments separated by code.
        var projected = bytes
        var bodies: [Range<Int>] = []
        if let comments {
            guard !markdown, comments.count <= 4096 else { throw Failure.uncertain }
            if comments.isEmpty { return [] }
            projected = bytes.map { $0 == 10 || $0 == 13 ? $0 : PreviewByte.space }
            var last = 0
            for range in comments {
                try Task.checkCancellation()
                guard range.lowerBound >= last, range.upperBound <= bytes.count, !range.isEmpty,
                    range.upperBound == bytes.count || bytes[range.upperBound] & 0xC0 != 0x80
                else { throw Failure.uncertain }
                last = range.upperBound
                var body = bytes[range]
                if body.starts(with: "/*".utf8) {
                    guard body.count >= 4, body.suffix(2).elementsEqual("*/".utf8) else { throw Failure.uncertain }
                    body = body.dropFirst(2).dropLast(2)
                    let slash = UInt8(ascii: "/"), star = PreviewByte.star
                    if zip(body, body.dropFirst()).contains(where: { a, b in
                        (a == slash && b == star) || (a == star && b == slash)
                    }) {
                        throw Failure.uncertain
                    }
                } else {
                    if body.starts(with: "//".utf8) {
                        body = body.drop(while: { $0 == UInt8(ascii: "/") })
                    } else if body.first == PreviewByte.hash {
                        body = body.dropFirst()
                    } else {
                        throw Failure.uncertain
                    }
                    // Several bundled grammars end a line comment at LF, including the
                    // preceding CR in its node. Never admit an interior line break.
                    if body.last == PreviewByte.lineFeed { body = body.dropLast() }
                    if body.last == PreviewByte.carriageReturn, body.endIndex < bytes.count,
                        bytes[body.endIndex] == PreviewByte.lineFeed
                    {
                        body = body.dropLast()
                    }
                    guard !body.contains(PreviewByte.lineFeed), !body.contains(PreviewByte.carriageReturn)
                    else { throw Failure.uncertain }
                }
                if body.first == PreviewByte.space { body = body.dropFirst() }
                guard !body.isEmpty else { continue }
                bodies.append(body.indices)
                for i in body.indices { projected[i] = bytes[i] }
            }
        }
        var lines = MarkdownText.lines(of: projected, stoppingAfter: 32_768)
        guard lines.count <= 32_768 else { throw Failure.limit }
        if let selection {
            guard comments == nil, selection.lowerBound >= 0, selection.upperBound <= source.count else {
                throw Failure.uncertain
            }
        }
        let prose = MarkdownProse(lines: lines, bytes: projected, scope: selection ?? bytes.indices)
        prose.proofreading = true
        if comments != nil {
            var cursor = 0
            for body in bodies {
                prose.omit(cursor..<body.lowerBound)
                cursor = body.upperBound
            }
            prose.omit(cursor..<bytes.count)
            var index = 0
            for i in lines.indices {
                let row = lines[i]
                while index < bodies.count && bodies[index].upperBound <= row.startIndex { index += 1 }
                guard index < bodies.count, bodies[index].overlaps(row.indices) else { continue }
                if bodies[index].lowerBound >= row.startIndex {
                    lines[i] = row[bodies[index].lowerBound...]
                } else {
                    // A decorated multiline comment can contain a fenced example.
                    let content = MarkdownText.trimmingLeadingBlanks(row)
                    if content.first == PreviewByte.star {
                        let rest = content.dropFirst()
                        lines[i] = rest.first == PreviewByte.space ? rest.dropFirst() : rest
                        prose.omit(row.startIndex..<lines[i].startIndex)
                    }
                }
            }
        }

        // Plain text and comments may contain Markdown examples too. Use the same
        // bounded parser rather than guessing context from the visible lines.
        let first = ReadingStatistics.bodyStart(in: lines)
        if first == 0, let start = lines.first {
            let row = MarkdownText.trimmingBlanks(start.starts(with: [0xEF, 0xBB, 0xBF]) ? start.dropFirst(3) : start)
            if row.elementsEqual("---".utf8) || row.elementsEqual("+++".utf8) { return [] }
        }
        let poll = CancellationPoll { Task.isCancelled }
        var parser = MarkdownBlockParser(limits: .standard, poll: poll)
        parser.prose = prose
        parser.codeLines = IndexSet(integersIn: 0..<first)
        do {
            _ = try parser.parse(Array(lines.dropFirst(first)), depth: 0, firstLine: first)
            let code = parser.codeLines ?? []
            let examples = try MarkdownText.rawExamples(in: lines, codeLines: code).touched
            for index in code.union(examples) { prose.omitLine(index) }
            try prose.removeInlineMarkup(references: parser.references, poll: poll)
            if let selection { return try prose.detectableRanges(in: selection) }
            try prose.excludeAddressTokens()
            try Task.checkCancellation()
            return try prose.sourceRanges(in: text)
        } catch PreviewStop.cancelled { throw CancellationError() }
    }
}

extension MarkdownProse {
    /// Keep URL punctuation and numerals only for explicit detection. Never join
    /// fragments across a literal or send unselected context to a data detector.
    fileprivate func detectableRanges(in selection: Range<Int>) throws -> [Range<Int>] {
        var spans: [Range<Int>] = []
        for row in lines where selection.overlaps(row.indices) {
            try Task.checkCancellation()
            // Skip apparent data rows, tags and assignments even in plain text.
            let text = String(decoding: row, as: UTF8.self)
            guard !text.contains(where: { "\t|{}<>".contains($0) }),
                text.range(
                    of: #"^\s*(?:[\[\]]|//|(?:let |var |const )?[\w.-]+\s*=|["'][^"']+["']\s*:)"#,
                    options: .regularExpression) == nil
            else { continue }
            let part = row.indices.clamped(to: selection)
            var cursor = part.lowerBound
            while cursor < part.upperBound {
                if projection[cursor] != .source {
                    cursor += 1
                    continue
                }
                let start = cursor
                while cursor < part.upperBound && projection[cursor] == .source { cursor += 1 }
                guard spans.count < 512 else { throw ProseRanges.Failure.limit }
                spans.append(start..<cursor)
            }
        }
        return spans
    }

    /// Inspect entire original tokens before splitting at markup. For example, a URL
    /// can contain emphasis or an entity that would expose part of its path as prose.
    /// Delimiters in an already omitted link destination do not hide its visible label.
    fileprivate func excludeAddressTokens() throws {
        var index = 0
        while index < bytes.count {
            try Task.checkCancellation()
            if bytes[index] <= 32 {
                index += 1
                continue
            }
            let start = index
            var skip = false
            while index < bytes.count, bytes[index] > 32 {
                if projection[index] == .source {
                    switch bytes[index] {
                    case UInt8(ascii: "/"), UInt8(ascii: "@"), PreviewByte.backslash: skip = true
                    case UInt8(ascii: "."), UInt8(ascii: ":"):
                        if index > start && index + 1 < bytes.count && bytes[index + 1] > 32
                            && projection[index - 1] == .source && projection[index + 1] == .source
                        {
                            skip = true
                        }
                    default: break
                    }
                }
                index += 1
            }
            if skip { omit(start..<index) }
        }
    }

    fileprivate func sourceRanges(in original: String) throws -> [Range<Int>] {
        var result: [Range<Int>] = []
        var pending: Range<Int>?
        func flush() throws {
            guard let span = pending else { return }
            guard result.count < 4096 else { throw ProseRanges.Failure.limit }
            let utf8 = original.utf8
            for offset in [span.lowerBound, span.upperBound] {
                guard String.Index(utf8.index(utf8.startIndex, offsetBy: offset), within: original) != nil
                else { throw ProseRanges.Failure.uncertain }
            }
            result.append(span)
            pending = nil
        }
        var index = 0
        while index < bytes.count {
            try Task.checkCancellation()
            if projection[index] != .source || bytes[index] == 10 || bytes[index] == 13 {
                try flush()
                index += 1
                continue
            }
            if PreviewByte.isBlank(bytes[index]) {
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, projection[index] == .source, bytes[index] > 32 { index += 1 }
            if start == index { throw ProseRanges.Failure.uncertain }
            guard index - start <= 65_536 else { throw ProseRanges.Failure.limit }
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            guard Self.ordinaryWord(token) else {
                try flush()
                continue
            }
            if let span = pending, index - span.lowerBound > 65_536 { try flush() }
            pending = (pending?.lowerBound ?? start)..<index
        }
        try flush()
        return result
    }

    /// Prefer skipping an ambiguous token to checking a fragment of an identifier,
    /// address, path, call or qualified name. Keep normal sentence punctuation.
    private static func ordinaryWord(_ token: String) -> Bool {
        var letters = 0, internalStop = false
        for character in token {
            if character.isLetter {
                guard !internalStop else { return false }
                if character.isUppercase && letters > 0 { return false }
                letters += 1
            } else if character.isNumber || "_/@\\`$#<>{}[]()=|+%*&~".contains(character) {
                return false
            } else if ".:".contains(character) && letters > 0 {
                internalStop = true
            }
        }
        return letters > 0
    }
}
