// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One source line without its line ending. Lines are slices of the source bytes, so nested
/// containers strip their markers without copying text.
typealias MarkdownLine = ArraySlice<UInt8>

/// A block of a Markdown document. Text is kept as unparsed bytes: inline syntax is rendered
/// only after every block is known, because a link may use a definition that comes later.
indirect enum MarkdownBlock {
    case paragraph([UInt8], task: MarkdownTaskSource? = nil)
    case heading(level: Int, text: [UInt8], sourceLine: Int)
    case code(language: [UInt8], content: [UInt8])
    case quote([MarkdownBlock])
    case list(MarkdownList)
    case table(MarkdownTable)
    case thematicBreak
}

struct MarkdownList {
    var isOrdered: Bool
    var start: Int
    /// A tight list writes its paragraphs without `<p>` tags.
    var isTight: Bool
    var items: [MarkdownListItem]
}

struct MarkdownListItem {
    /// nil for an ordinary item; otherwise whether the task-list box is checked.
    var isChecked: Bool?
    var task: MarkdownTaskSource?
    var blocks: [MarkdownBlock]
}

struct MarkdownTable {
    enum Alignment { case none, left, center, right }
    var alignments: [Alignment]
    var showsHeader: Bool { rows.isEmpty || header.contains(where: { !$0.isEmpty }) }
    var header: [[UInt8]]
    /// The cells of each row as written, at most as many as the header has. A shorter row is
    /// padded with empty cells when it is written, where the output limit applies.
    var rows: [[[UInt8]]]
}

/// The target of a reference link, from a `[label]: destination "title"` line.
struct MarkdownReference: Equatable, Sendable {
    var destination: [UInt8]
    var title: [UInt8]?
}

/// Line-level helpers shared by the block and inline parsers.
enum MarkdownText {
    static func isBlank(_ line: MarkdownLine) -> Bool { line.allSatisfy(PreviewByte.isBlank) }

    /// The width of the leading spaces and tabs. A tab advances to the next multiple of four
    /// columns. `startColumn` is the column the slice starts at, which matters for a tab that
    /// follows a list or quote marker; a line as a whole starts at column 0 of its container.
    static func indentColumns(_ line: MarkdownLine, startColumn: Int = 0) -> Int {
        var column = startColumn
        for byte in line {
            if byte == PreviewByte.space {
                column += 1
            } else if byte == PreviewByte.tab {
                column += 4 - column % 4
            } else {
                break
            }
        }
        return column - startColumn
    }

    /// Removes up to `columns` columns of leading spaces and tabs. A tab that straddles the
    /// boundary is replaced by the spaces that remain of it.
    static func removingIndent(_ line: MarkdownLine, columns: Int, startColumn: Int = 0) -> MarkdownLine {
        let endColumn = startColumn + columns
        var column = startColumn
        var index = line.startIndex
        while index < line.endIndex, column < endColumn {
            if line[index] == PreviewByte.space {
                column += 1
            } else if line[index] == PreviewByte.tab {
                let width = 4 - column % 4
                if column + width > endColumn {
                    let padding = [UInt8](repeating: PreviewByte.space, count: column + width - endColumn)
                    return (padding + line[(index + 1)...])[...]
                }
                column += width
            } else {
                break
            }
            index += 1
        }
        return line[index...]
    }

    static func trimmingLeadingBlanks(_ line: MarkdownLine) -> MarkdownLine {
        line.drop(while: PreviewByte.isBlank)
    }

    static func trimmingBlanks(_ line: MarkdownLine) -> MarkdownLine {
        var trimmed = line.drop(while: PreviewByte.isBlank)
        while let last = trimmed.last, PreviewByte.isBlank(last) { trimmed = trimmed.dropLast() }
        return trimmed
    }

    /// Removes each backslash that escapes an ASCII punctuation character.
    static func unescaped<Bytes: Collection>(_ bytes: Bytes) -> [UInt8] where Bytes.Element == UInt8 {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var pendingBackslash = false
        for byte in bytes {
            if pendingBackslash {
                if !PreviewByte.isPunctuation(byte) { result.append(PreviewByte.backslash) }
                result.append(byte)
                pendingBackslash = false
            } else if byte == PreviewByte.backslash {
                pendingBackslash = true
            } else {
                result.append(byte)
            }
        }
        if pendingBackslash { result.append(PreviewByte.backslash) }
        return result
    }

    /// The key a reference label is stored and looked up under: trimmed, inner whitespace
    /// collapsed to one space, lowercased.
    static func normalizedLabel<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let words = String(decoding: bytes, as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
        return words.joined(separator: " ").lowercased()
    }

    /// Splits source text into lines at LF, CRLF and CR.
    static func lines(of source: [UInt8], stoppingAfter limit: Int = .max) -> [MarkdownLine] {
        var lines: [MarkdownLine] = []
        var lineStart = 0
        var index = 0
        while index < source.count {
            let byte = source[index]
            if byte == PreviewByte.lineFeed || byte == PreviewByte.carriageReturn {
                lines.append(source[lineStart..<index])
                if lines.count > limit { return lines }
                let isCRLF =
                    byte == PreviewByte.carriageReturn && index + 1 < source.count
                    && source[index + 1] == PreviewByte.lineFeed
                index += isCRLF ? 2 : 1
                lineStart = index
            } else {
                index += 1
            }
        }
        if lineStart < source.count { lines.append(source[lineStart...]) }
        return lines
    }
}

/// The opening line of a fenced code block.
private struct MarkdownFence {
    let marker: UInt8
    let length: Int
    let indent: Int
    let info: MarkdownLine

    init?(opening line: MarkdownLine) {
        let indent = MarkdownText.indentColumns(line)
        guard indent < 4 else { return nil }
        let content = MarkdownText.trimmingLeadingBlanks(line)
        guard let marker = content.first, marker == PreviewByte.backtick || marker == PreviewByte.tilde else {
            return nil
        }
        let run = content.prefix(while: { $0 == marker })
        guard run.count >= 3 else { return nil }
        let info = MarkdownText.trimmingBlanks(content.dropFirst(run.count))
        // A backtick fence cannot have a backtick in its info string; that is an inline code span.
        if marker == PreviewByte.backtick, info.contains(PreviewByte.backtick) { return nil }
        self.marker = marker
        self.length = run.count
        self.indent = indent
        self.info = info
    }

    func isClosed(by line: MarkdownLine) -> Bool {
        guard MarkdownText.indentColumns(line) < 4 else { return false }
        let content = MarkdownText.trimmingBlanks(line)
        return content.count >= length && content.allSatisfy { $0 == marker }
    }
}

/// The marker that starts a list item, and the first line of the item's content.
private struct MarkdownListMarker {
    let isOrdered: Bool
    /// The bullet character, or the `.` or `)` after an ordered item's number. Items belong to
    /// the same list only when this matches.
    let delimiter: UInt8
    let start: Int
    /// The column the item's content starts at. Later lines indented at least this far belong
    /// to the item.
    let contentColumn: Int
    let firstLine: MarkdownLine
    var startsEmpty: Bool { MarkdownText.isBlank(firstLine) }

    init?(_ line: MarkdownLine) {
        let indent = MarkdownText.indentColumns(line)
        guard indent < 4 else { return nil }
        let content = MarkdownText.trimmingLeadingBlanks(line)
        guard let first = content.first else { return nil }
        var markerLength = 1
        if first == PreviewByte.minus || first == PreviewByte.plus || first == PreviewByte.star {
            isOrdered = false
            delimiter = first
            start = 1
        } else {
            let digits = content.prefix(while: PreviewByte.isDigit)
            guard (1...9).contains(digits.count), digits.count < content.count else { return nil }
            let closer = content[content.startIndex + digits.count]
            guard closer == PreviewByte.dot || closer == PreviewByte.closeParen else { return nil }
            isOrdered = true
            delimiter = closer
            start = Int(String(decoding: digits, as: UTF8.self)) ?? 1
            markerLength = digits.count + 1
        }
        let rest = content.dropFirst(markerLength)
        if let next = rest.first, !PreviewByte.isBlank(next) { return nil }
        let markerEnd = indent + markerLength
        let spacing = MarkdownText.indentColumns(rest, startColumn: markerEnd)
        if MarkdownText.isBlank(rest) {
            contentColumn = markerEnd + 1
            firstLine = rest.suffix(0)
        } else if spacing >= 5 {
            // Five or more spaces after the marker: the content is an indented code block.
            contentColumn = markerEnd + 1
            firstLine = MarkdownText.removingIndent(rest, columns: 1, startColumn: markerEnd)
        } else {
            contentColumn = markerEnd + spacing
            firstLine = MarkdownText.removingIndent(rest, columns: spacing, startColumn: markerEnd)
        }
    }

    func continuesList(of other: MarkdownListMarker) -> Bool {
        isOrdered == other.isOrdered && delimiter == other.delimiter
    }
}

/// Decides whether an unmarked line may continue the paragraph a container ended on (a "lazy
/// continuation line"). It looks only at the container's previous line: lazy lines are allowed
/// after any non-blank line that is not inside a fenced code block and is not a heading or
/// thematic break.
private struct LazyContinuation {
    private var openFence: MarkdownFence?
    private(set) var isAllowed = false

    mutating func noteContainerLine(_ line: MarkdownLine) {
        if let fence = openFence {
            if fence.isClosed(by: line) { openFence = nil }
            isAllowed = false
        } else if let fence = MarkdownFence(opening: line) {
            openFence = fence
            isAllowed = false
        } else {
            isAllowed =
                !MarkdownText.isBlank(line) && MarkdownBlockParser.headingContent(line) == nil
                && !MarkdownBlockParser.isThematicBreak(line)
        }
    }

    /// A lazy line is stored indented by four columns. Indented text continues a paragraph but
    /// can never start a block or underline a heading, which is exactly what a lazy line may do.
    static func marked(_ line: MarkdownLine) -> MarkdownLine {
        let indent = [UInt8](repeating: PreviewByte.space, count: 4)
        return (indent + MarkdownText.trimmingLeadingBlanks(line))[...]
    }
}

/// Turns lines into blocks. Containers (block quotes and list items) strip their markers and
/// parse their content recursively, at most `maxNesting` levels deep; deeper markers stay text.
struct MarkdownBlockParser {
    struct Result {
        var blocks: [MarkdownBlock]
        /// True when a blank line separates two of `blocks`. This is what makes a list loose.
        var hasBlankLineBetweenBlocks: Bool
        /// For the outermost level only: the lines each of `blocks` was made from, as indices
        /// into the lines that were parsed. Empty for the content of a quote or a list item.
        var lineRanges: [Range<Int>] = []
    }

    let maxNesting: Int
    let maxTableColumns: Int
    let maxTableCells: Int
    let poll: CancellationPoll
    /// Link reference definitions found so far, by normalized label. The first definition wins.
    private(set) var references: [String: MarkdownReference] = [:]
    /// Table cells in the document so far, counting every row as wide as its header.
    private(set) var tableCellCount = 0
    var sourceLines: [MarkdownLine] = []
    /// Reading statistics and proofreading request per-block syntax ranges.
    var prose: MarkdownProse?
    /// Source spans for explicit link discovery. Keep positions out of reference equality.
    var links: MarkdownLinkSource?
    /// Opt in for task extraction and prose counting, including nested code.
    var codeLines: IndexSet?
    private(set) var editableTables: [MarkdownTableSource] = []
    private var sourceLineOffset = 0

    init(limits: PreviewLimits, poll: CancellationPoll) {
        self.maxNesting = limits.markdownMaxNesting
        self.maxTableColumns = limits.markdownMaxTableColumns
        self.maxTableCells = limits.markdownMaxTableCells
        self.poll = poll
    }

    mutating func parse(_ lines: [MarkdownLine], depth: Int, firstLine: Int = 0) throws -> Result {
        let previousOffset = sourceLineOffset
        sourceLineOffset = firstLine
        defer { sourceLineOffset = previousOffset }
        var blocks: [MarkdownBlock] = []
        var index = 0
        var sawBlankLine = false
        var hasBlankLineBetweenBlocks = false
        var lineRanges: [Range<Int>] = []
        while index < lines.count {
            try poll.checkpoint(lines[index].count + 1)
            if MarkdownText.isBlank(lines[index]) {
                sawBlankLine = true
                index += 1
                continue
            }
            let blockCountBefore = blocks.count
            let firstLine = index
            index = try parseBlock(at: index, in: lines, depth: depth, into: &blocks)
            if blocks.count > blockCountBefore {
                if sawBlankLine && blockCountBefore > 0 { hasBlankLineBetweenBlocks = true }
                sawBlankLine = false
                if codeLines != nil, case .code = blocks[blockCountBefore] {
                    codeLines?.insert(integersIn: (sourceLineOffset + firstLine)..<(sourceLineOffset + index))
                }
                if let prose {
                    let line = sourceLineOffset + firstLine
                    switch blocks[blockCountBefore] {
                    case .paragraph, .heading: prose.inline(line..<(sourceLineOffset + index))
                    case .table:
                        for row in firstLine..<index where row != firstLine + 1 {
                            prose.tableRow(lines[row], line: sourceLineOffset + row)
                        }
                    default: break
                    }
                }
                // A block is made of at least the line it starts on.
                if depth == 0 { lineRanges.append(firstLine..<max(firstLine + 1, index)) }
            }
        }
        return Result(
            blocks: blocks, hasBlankLineBetweenBlocks: hasBlankLineBetweenBlocks, lineRanges: lineRanges)
    }

    /// Parses the block that starts at the non-blank line `index` and returns the index of the
    /// first line after it.
    private mutating func parseBlock(
        at index: Int, in lines: [MarkdownLine], depth: Int, into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        let line = lines[index]
        if MarkdownText.indentColumns(line) >= 4 {
            return try parseIndentedCode(at: index, in: lines, into: &blocks)
        }
        if let fence = MarkdownFence(opening: line) {
            return try parseFencedCode(fence, at: index, in: lines, into: &blocks)
        }
        if let heading = Self.headingContent(line) {
            links?.record(heading.text, in: line, at: sourceLineOffset + index)
            blocks.append(
                .heading(level: heading.level, text: Array(heading.text), sourceLine: sourceLineOffset + index))
            return index + 1
        }
        if Self.isThematicBreak(line) {
            blocks.append(.thematicBreak)
            return index + 1
        }
        if depth < maxNesting {
            if Self.quoteContent(line) != nil {
                return try parseQuote(at: index, in: lines, depth: depth, into: &blocks)
            }
            if let marker = MarkdownListMarker(line) {
                return try parseList(marker, at: index, in: lines, depth: depth, into: &blocks)
            }
        } else if links != nil || prose?.proofreading == true,
            Self.quoteContent(line) != nil || MarkdownListMarker(line) != nil
        {
            // Rendering can leave deeper markers literal. Link and prose scans cannot
            // tell where a nested example ends or which definitions it hides.
            throw MarkdownLinkSource.Failure.nesting
        }
        if let table = Self.tableStart(at: index, in: lines, maxColumns: maxTableColumns) {
            return try parseTable(table, at: index, in: lines, into: &blocks)
        }
        return try parseParagraph(at: index, in: lines, into: &blocks)
    }

    // MARK: Leaf blocks

    /// An ATX heading: one to six `#`, then a space or the end of the line.
    static func headingContent(_ line: MarkdownLine) -> (level: Int, text: MarkdownLine)? {
        guard MarkdownText.indentColumns(line) < 4 else { return nil }
        let content = MarkdownText.trimmingBlanks(line)
        let level = content.prefix(while: { $0 == PreviewByte.hash }).count
        guard (1...6).contains(level) else { return nil }
        let rest = content.dropFirst(level)
        if let next = rest.first, !PreviewByte.isBlank(next) { return nil }
        var text = MarkdownText.trimmingBlanks(rest)
        // An optional closing run of `#` is dropped when a space comes before it.
        let withoutClosingRun = text.prefix(
            text.count - text.reversed().prefix(while: { $0 == PreviewByte.hash }).count)
        if withoutClosingRun.isEmpty {
            text = withoutClosingRun
        } else if withoutClosingRun.count < text.count, let last = withoutClosingRun.last, PreviewByte.isBlank(last) {
            text = MarkdownText.trimmingBlanks(withoutClosingRun)
        }
        return (level, text)
    }

    /// Three or more `*`, `-` or `_` with nothing but spaces between them.
    static func isThematicBreak(_ line: MarkdownLine) -> Bool {
        guard MarkdownText.indentColumns(line) < 4 else { return false }
        let content = MarkdownText.trimmingLeadingBlanks(line)
        guard let marker = content.first,
            marker == PreviewByte.star || marker == PreviewByte.minus || marker == PreviewByte.underscore
        else { return false }
        var count = 0
        for byte in content {
            if byte == marker {
                count += 1
            } else if !PreviewByte.isBlank(byte) {
                return false
            }
        }
        return count >= 3
    }

    /// The level of a setext heading underline: a line of only `=` (1) or only `-` (2).
    private static func setextLevel(_ line: MarkdownLine) -> Int? {
        guard MarkdownText.indentColumns(line) < 4 else { return nil }
        let content = MarkdownText.trimmingBlanks(line)
        guard let marker = content.first, content.allSatisfy({ $0 == marker }) else { return nil }
        if marker == PreviewByte.equals { return 1 }
        if marker == PreviewByte.minus { return 2 }
        return nil
    }

    private func parseIndentedCode(
        at start: Int, in lines: [MarkdownLine], into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        var codeLines: [MarkdownLine] = []
        var endOfCode = start
        var index = start
        while index < lines.count {
            let line = lines[index]
            try poll.checkpoint(line.count + 1)
            let isBlank = MarkdownText.isBlank(line)
            guard isBlank || MarkdownText.indentColumns(line) >= 4 else { break }
            codeLines.append(MarkdownText.removingIndent(line, columns: 4))
            index += 1
            if !isBlank { endOfCode = index }
        }
        // Blank lines after the last code line are not part of the block.
        var content: [UInt8] = []
        for line in codeLines.prefix(endOfCode - start) {
            content.append(contentsOf: line)
            content.append(PreviewByte.lineFeed)
        }
        blocks.append(.code(language: [], content: content))
        return endOfCode
    }

    /// A fenced block runs to its closing fence, or to the end of its container when the fence
    /// is never closed.
    private func parseFencedCode(
        _ fence: MarkdownFence, at start: Int, in lines: [MarkdownLine], into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        var content: [UInt8] = []
        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            try poll.checkpoint(line.count + 1)
            index += 1
            if fence.isClosed(by: line) { break }
            content.append(contentsOf: MarkdownText.removingIndent(line, columns: fence.indent))
            content.append(PreviewByte.lineFeed)
        }
        prose?.omitLine(sourceLineOffset + start)
        let language = fence.info.prefix(while: { !PreviewByte.isBlank($0) })
        blocks.append(.code(language: MarkdownText.unescaped(language), content: content))
        return index
    }

    private mutating func parseParagraph(
        at start: Int, in lines: [MarkdownLine], into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        var textLines = [MarkdownText.trimmingLeadingBlanks(lines[start])]
        var headingLevel: Int?
        var underline: MarkdownLine?
        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            try poll.checkpoint(line.count + 1)
            if MarkdownText.isBlank(line) { break }
            if let level = Self.setextLevel(line) {
                headingLevel = level
                underline = line
                index += 1
                break
            }
            if Self.startsBlock(line) || Self.tableStart(at: index, in: lines, maxColumns: maxTableColumns) != nil {
                break
            }
            textLines.append(MarkdownText.trimmingLeadingBlanks(line))
            index += 1
        }
        // Reference definitions are only recognized at the start of a paragraph.
        var firstTextLine = 0
        while firstTextLine < textLines.count, let definition = Self.referenceDefinition(textLines[firstTextLine]) {
            links?.define(
                definition.label, destination: definition.span, in: textLines[firstTextLine],
                at: sourceLineOffset + start + firstTextLine)
            prose?.omitLine(sourceLineOffset + start + firstTextLine)
            if references[definition.label] == nil { references[definition.label] = definition.reference }
            firstTextLine += 1
        }
        textLines.removeFirst(firstTextLine)
        if textLines.isEmpty {
            // Only definitions came before the underline, so it is ordinary text.
            if let underline { blocks.append(.paragraph(Array(MarkdownText.trimmingBlanks(underline)))) }
            return index
        }
        links?.paragraph(textLines, at: sourceLineOffset + start + firstTextLine)
        var text: [UInt8] = []
        for (offset, line) in textLines.enumerated() {
            if offset > 0 { text.append(PreviewByte.lineFeed) }
            text.append(contentsOf: line)
        }
        while let last = text.last, PreviewByte.isBlank(last) { text.removeLast() }
        if let headingLevel {
            blocks.append(
                .heading(level: headingLevel, text: text, sourceLine: sourceLineOffset + start + firstTextLine))
        } else {
            var task: MarkdownTaskSource?
            if !sourceLines.isEmpty, Self.checkedState(text) != nil {
                let physical = sourceLineOffset + start + firstTextLine
                var spans = textLines.enumerated().map { offset, content in
                    let end = sourceLines[physical + offset].endIndex
                    return (end - content.count)..<end
                }
                let marker = spans[0].lowerBound + 1
                let afterBox = textLines[0].dropFirst(3).drop(while: PreviewByte.isBlank)
                spans[0] = (spans[0].upperBound - afterBox.count)..<spans[0].upperBound
                // Keep terminal whitespace outside the edit, including a blank label's padding.
                let last = spans.count - 1
                let padding = textLines[last].reversed().prefix(while: PreviewByte.isBlank).count
                spans[last] = spans[last].lowerBound..<max(spans[last].lowerBound, spans[last].upperBound - padding)
                task = MarkdownTaskSource(marker: marker, lines: spans)
            }
            blocks.append(.paragraph(text, task: task))
        }
        return index
    }

    /// True when `line` begins a block and so cannot continue the text before it.
    ///
    /// Directly after a paragraph (`interruptingParagraph`), a list item counts only when it is
    /// not empty and, if numbered, starts at 1; this keeps a wrapped line such as "2019. A year"
    /// in its paragraph. A lazy continuation line of a block quote or list item is stricter:
    /// there every list marker starts a block.
    static func startsBlock(_ line: MarkdownLine, interruptingParagraph: Bool = true) -> Bool {
        guard MarkdownText.indentColumns(line) < 4 else { return false }
        if MarkdownFence(opening: line) != nil || headingContent(line) != nil { return true }
        if isThematicBreak(line) || quoteContent(line) != nil { return true }
        guard let marker = MarkdownListMarker(line) else { return false }
        if !interruptingParagraph { return true }
        return !marker.startsEmpty && (!marker.isOrdered || marker.start == 1)
    }

    /// Parses `[label]: destination "title"` written on one line.
    private static func referenceDefinition(_ line: MarkdownLine) -> (
        label: String, reference: MarkdownReference, span: Range<Int>
    )? {
        guard line.first == PreviewByte.openBracket else { return nil }
        guard let labelEnd = closingBracket(in: line, after: line.startIndex) else { return nil }
        let label = MarkdownText.normalizedLabel(line[(line.startIndex + 1)..<labelEnd])
        guard !label.isEmpty, labelEnd + 1 < line.endIndex, line[labelEnd + 1] == PreviewByte.colon else { return nil }
        var rest = MarkdownText.trimmingBlanks(line[(labelEnd + 2)...])
        guard let first = rest.first else { return nil }
        let destination: MarkdownLine
        if first == PreviewByte.lessThan {
            guard let close = rest.firstIndex(of: PreviewByte.greaterThan) else { return nil }
            destination = rest[(rest.startIndex + 1)..<close]
            rest = rest[(close + 1)...]
        } else {
            destination = rest.prefix(while: { !PreviewByte.isBlank($0) })
            rest = rest.dropFirst(destination.count)
        }
        let title = MarkdownText.trimmingBlanks(rest)
        if title.isEmpty {
            return (
                label, MarkdownReference(destination: MarkdownText.unescaped(destination), title: nil),
                destination.indices
            )
        }
        // A title needs a space before it and matching quotes or parentheses around it.
        guard title.count < rest.count, title.count >= 2, let opener = title.first, let closer = title.last else {
            return nil
        }
        let isQuoted =
            (opener == PreviewByte.quote && closer == PreviewByte.quote)
            || (opener == PreviewByte.apostrophe && closer == PreviewByte.apostrophe)
            || (opener == PreviewByte.openParen && closer == PreviewByte.closeParen)
        guard isQuoted else { return nil }
        let reference = MarkdownReference(
            destination: MarkdownText.unescaped(destination),
            title: MarkdownText.unescaped(title.dropFirst().dropLast()))
        return (label, reference, destination.indices)
    }

    /// The index of the `]` that closes the `[` at `open`, when the label between them has no
    /// unescaped bracket and is at most 999 bytes long.
    static func closingBracket(in bytes: MarkdownLine, after open: Int) -> Int? {
        var index = open + 1
        let limit = min(bytes.endIndex, open + 1001)
        while index < limit {
            let byte = bytes[index]
            if byte == PreviewByte.backslash {
                index += 2
                continue
            }
            if byte == PreviewByte.openBracket { return nil }
            if byte == PreviewByte.closeBracket { return index }
            index += 1
        }
        return nil
    }

    // MARK: Containers

    /// The text after a block quote marker, or nil when the line does not start with `>`.
    static func quoteContent(_ line: MarkdownLine) -> MarkdownLine? {
        let indent = MarkdownText.indentColumns(line)
        guard indent < 4 else { return nil }
        let content = MarkdownText.trimmingLeadingBlanks(line)
        guard content.first == PreviewByte.greaterThan else { return nil }
        return MarkdownText.removingIndent(content.dropFirst(), columns: 1, startColumn: indent + 1)
    }

    private mutating func parseQuote(
        at start: Int, in lines: [MarkdownLine], depth: Int, into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        var inner: [MarkdownLine] = []
        var lazy = LazyContinuation()
        var index = start
        while index < lines.count {
            let line = lines[index]
            try poll.checkpoint(line.count + 1)
            if let content = Self.quoteContent(line) {
                inner.append(content)
                lazy.noteContainerLine(content)
            } else if lazy.isAllowed, !MarkdownText.isBlank(line), !Self.startsBlock(line, interruptingParagraph: false)
            {
                inner.append(LazyContinuation.marked(line))
            } else {
                break
            }
            index += 1
        }
        blocks.append(.quote(try parse(inner, depth: depth + 1, firstLine: sourceLineOffset + start).blocks))
        return index
    }

    private mutating func parseList(
        _ firstMarker: MarkdownListMarker, at start: Int, in lines: [MarkdownLine], depth: Int,
        into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        var list = MarkdownList(
            isOrdered: firstMarker.isOrdered, start: firstMarker.start, isTight: true, items: [])
        var marker = firstMarker
        var index = start
        while true {
            var itemLines = [marker.firstLine]
            var lazy = LazyContinuation()
            lazy.noteContainerLine(marker.firstLine)
            // Blank lines belong to the item only if more of the item follows them.
            var pendingBlankLines = 0
            var next = index + 1
            while next < lines.count {
                let line = lines[next]
                try poll.checkpoint(line.count + 1)
                if MarkdownText.isBlank(line) {
                    pendingBlankLines += 1
                } else if MarkdownText.indentColumns(line) >= marker.contentColumn {
                    // An item that starts with an empty line ends at the first blank line.
                    if pendingBlankLines > 0, itemLines.count == 1, marker.startsEmpty { break }
                    for _ in 0..<pendingBlankLines {
                        itemLines.append(line.suffix(0))
                        lazy.noteContainerLine(line.suffix(0))
                    }
                    pendingBlankLines = 0
                    let content = MarkdownText.removingIndent(line, columns: marker.contentColumn)
                    itemLines.append(content)
                    lazy.noteContainerLine(content)
                } else if pendingBlankLines == 0, lazy.isAllowed, !Self.startsBlock(line, interruptingParagraph: false)
                {
                    itemLines.append(LazyContinuation.marked(line))
                } else {
                    break
                }
                next += 1
            }
            let content = try parse(itemLines, depth: depth + 1, firstLine: sourceLineOffset + index)
            if content.hasBlankLineBetweenBlocks { list.isTight = false }
            let item = Self.listItem(content.blocks)
            if let task = item.task { links?.omitTask(marker: task.marker) }
            prose?.omitMarker(
                line: sourceLineOffset + index, remaining: marker.firstLine, isTask: item.isChecked != nil)
            list.items.append(item)

            let hasNextItem: Bool
            if next < lines.count, !Self.isThematicBreak(lines[next]), let following = MarkdownListMarker(lines[next]),
                following.continuesList(of: marker)
            {
                marker = following
                hasNextItem = true
            } else {
                hasNextItem = false
            }
            guard hasNextItem else {
                blocks.append(.list(list))
                // The blank lines after the last item are left for the enclosing container.
                return next - pendingBlankLines
            }
            if pendingBlankLines > 0 { list.isTight = false }
            index = next
        }
    }

    private static func checkedState(_ text: [UInt8]) -> Bool? {
        guard text.count >= 3, text[0] == PreviewByte.openBracket, text[2] == PreviewByte.closeBracket,
            text.count == 3 || PreviewByte.isBlank(text[3]) || text[3] == PreviewByte.lineFeed
        else { return nil }
        switch text[1] {
        case PreviewByte.space: return false
        case UInt8(ascii: "x"), UInt8(ascii: "X"): return true
        default: return nil
        }
    }

    private static func listItem(_ blocks: [MarkdownBlock]) -> MarkdownListItem {
        guard case .paragraph(let text, let task)? = blocks.first, let isChecked = checkedState(text)
        else { return MarkdownListItem(isChecked: nil, blocks: blocks) }
        var remaining = blocks
        remaining[0] = .paragraph(Array(text.dropFirst(4).drop(while: PreviewByte.isBlank)))
        return MarkdownListItem(isChecked: isChecked, task: task, blocks: remaining)
    }

    // MARK: Tables

    private struct TableStart {
        var header: [[UInt8]]
        var alignments: [MarkdownTable.Alignment]
    }

    /// A table starts at a line with a pipe whose next line is a delimiter row (`| --- | :-: |`)
    /// with the same number of cells, at most `maxColumns` of them.
    private static func tableStart(at index: Int, in lines: [MarkdownLine], maxColumns: Int) -> TableStart? {
        guard index + 1 < lines.count else { return nil }
        let headerLine = lines[index]
        let delimiterLine = lines[index + 1]
        guard MarkdownText.indentColumns(headerLine) < 4, MarkdownText.indentColumns(delimiterLine) < 4 else {
            return nil
        }
        // Reject quickly: a delimiter row starts with a pipe, colon or hyphen.
        guard let first = MarkdownText.trimmingLeadingBlanks(delimiterLine).first,
            first == PreviewByte.pipe || first == PreviewByte.colon || first == PreviewByte.minus,
            delimiterLine.contains(PreviewByte.pipe), headerLine.contains(PreviewByte.pipe)
        else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        // Examine one extra cell to distinguish a row at the cap from an
        // over-wide row. Never allocate the discarded tail of a long row.
        guard maxColumns > 0 else { return nil }
        for cell in tableCells(delimiterLine, limit: min(maxColumns, delimiterLine.count) + 1) {
            guard let alignment = columnAlignment(cell) else { return nil }
            alignments.append(alignment)
        }
        guard !alignments.isEmpty, alignments.count <= maxColumns else { return nil }
        let header = tableCells(headerLine, limit: alignments.count + 1)
        guard header.count == alignments.count else { return nil }
        return TableStart(header: header, alignments: alignments)
    }

    private static func columnAlignment(_ cell: [UInt8]) -> MarkdownTable.Alignment? {
        var dashes = cell[...]
        let startsWithColon = dashes.first == PreviewByte.colon
        if startsWithColon { dashes = dashes.dropFirst() }
        let endsWithColon = dashes.last == PreviewByte.colon
        if endsWithColon { dashes = dashes.dropLast() }
        guard !dashes.isEmpty, dashes.allSatisfy({ $0 == PreviewByte.minus }) else { return nil }
        switch (startsWithColon, endsWithColon) {
        case (true, true): return .center
        case (true, false): return .left
        case (false, true): return .right
        case (false, false): return MarkdownTable.Alignment.none
        }
    }

    /// Splits a table row at each `|` that is not escaped as `\|`. One leading and one trailing
    /// pipe are optional. Cells are trimmed, and `\|` becomes `|`.
    private static func tableCells(_ line: MarkdownLine, limit: Int) -> [[UInt8]] {
        var cells: [[UInt8]] = []
        visitTableCells(line, limit: limit) { raw in
            let value = MarkdownText.trimmingBlanks(raw)
            var result: [UInt8] = []
            var i = value.startIndex
            while i < value.endIndex {
                let byte = value[i]
                if byte == PreviewByte.backslash, i + 1 < value.endIndex {
                    if value[i + 1] != PreviewByte.pipe { result.append(byte) }
                    i += 1
                }
                result.append(value[i])
                i += 1
            }
            cells.append(result)
        }
        return cells
    }

    /// Keep the source spelling and padding until the caller decides how to use each cell.
    static func visitTableCells(_ line: MarkdownLine, limit: Int = .max, visit: (MarkdownLine) -> Void) {
        guard limit > 0 else { return }
        var remaining = limit
        var content = MarkdownText.trimmingBlanks(line)
        if content.first == PreviewByte.pipe { content = content.dropFirst() }
        var start = content.startIndex, index = start
        while index < content.endIndex {
            let byte = content[index]
            if byte == PreviewByte.backslash, index + 1 < content.endIndex {
                index += 2
                continue
            }
            if byte == PreviewByte.pipe {
                visit(content[start..<index])
                remaining -= 1
                if remaining == 0 { return }
                start = index + 1
            }
            index += 1
        }
        if start < content.endIndex || content.isEmpty { visit(content[start..<content.endIndex]) }
    }

    /// Rows are kept as written and never padded here: padding every short row of a wide table
    /// would cost far more memory than the source. The cell budget counts the padded size.
    private mutating func parseTable(
        _ start: TableStart, at index: Int, in lines: [MarkdownLine], into blocks: inout [MarkdownBlock]
    ) throws -> Int {
        let columnCount = start.header.count
        var table = MarkdownTable(alignments: start.alignments, header: start.header, rows: [])
        tableCellCount += columnCount
        var next = index + 2
        while next < lines.count, !MarkdownText.isBlank(lines[next]), !Self.startsBlock(lines[next]) {
            try poll.checkpoint(lines[next].count + 1)
            tableCellCount += columnCount
            guard tableCellCount <= maxTableCells else { throw PreviewStop.tooManyTableCells }
            table.rows.append(Self.tableCells(lines[next], limit: columnCount))
            next += 1
        }
        if !sourceLines.isEmpty {
            // Container parsing can turn an indenting tab into spaces. Everything after
            // leading indentation remains an exact suffix of the original physical line.
            func sourceRow(_ i: Int) -> Range<Int> {
                let end = sourceLines[sourceLineOffset + i].endIndex
                let count = MarkdownText.trimmingLeadingBlanks(lines[i]).count
                return (end - count)..<end
            }
            editableTables.append(
                MarkdownTableSource(
                    columns: columnCount, showsHeader: table.showsHeader, header: sourceRow(index),
                    delimiter: sourceRow(index + 1),
                    body: ((index + 2)..<next).map(sourceRow)))
        }
        if let links {
            for row in index..<next where row != index + 1 {
                links.tableRow(lines[row], at: sourceLineOffset + row, columns: columnCount)
            }
        }
        blocks.append(.table(table))
        return next
    }
}

/// The task's first paragraph. Container prefixes, nested children and subsequent blocks
/// are outside the line spans supplied by the block parser.
package struct MarkdownTaskSource: Equatable, Sendable {
    package let marker: Int
    let lines: [Range<Int>]

    package struct Label: Sendable {
        package let range: Range<Int>
        package let text: String
        let needsSpace: Bool
        let separators: [String]
        let continuation: String

        package func replacement(for draft: String) -> String? {
            let limit = PreviewLimits.standard.maxSourceBytes
            guard !draft.utf8.contains(where: { $0 == 0 || $0 == 13 }), draft.utf8.count <= limit else { return nil }
            var result = needsSpace && !draft.isEmpty ? " " : ""
            var size = result.utf8.count + draft.utf8.count
            for (index, line) in draft.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 {
                    let separator = index <= separators.count ? separators[index - 1] : continuation
                    size += separator.utf8.count - 1
                    guard size <= limit else { return nil }
                    result += separator
                }
                result += line
            }
            return result
        }
    }

    package func label(in source: Data) -> Label? {
        guard let first = lines.first, let last = lines.last,
            marker > source.startIndex, first.lowerBound >= marker + 2, last.upperBound <= source.endIndex
        else { return nil }
        let separators = zip(lines, lines.dropFirst()).map { before, after in
            String(decoding: source[before.upperBound..<after.lowerBound], as: UTF8.self)
        }
        var start = marker - 1
        while start > source.startIndex, ![10, 13].contains(source[start - 1]) { start -= 1 }
        // Continue a single-line task in the same list and quote. List punctuation
        // occupies indentation columns on continuation lines, while quote markers repeat.
        let indent = source[start..<(marker - 1)].map { byte in
            byte == 62 || PreviewByte.isBlank(byte) ? byte : PreviewByte.space
        }
        let ending =
            source[first.upperBound...].firstIndex { $0 == 10 || $0 == 13 }
            ?? source[..<start].lastIndex { $0 == 10 || $0 == 13 }
        let eol: String
        if let ending, source[ending] == 13 {
            eol = ending + 1 < source.endIndex && source[ending + 1] == 10 ? "\r\n" : "\r"
        } else if let ending, ending > 0, source[ending - 1] == 13 {
            eol = "\r\n"
        } else {
            eol = "\n"
        }
        let text = lines.map { String(decoding: source[$0], as: UTF8.self) }.joined(separator: "\n")
        return Label(
            range: first.lowerBound..<last.upperBound, text: text,
            needsSpace: first.lowerBound == marker + 2, separators: separators,
            continuation: separators.last ?? (eol + String(decoding: indent, as: UTF8.self)))
    }
}

/// Read only the first physical label line. A Markdown paragraph can include unrelated
/// unindented prose as a lazy continuation. Never include it in a proposed external action.
package enum ReminderTasks {
    package struct Item: Sendable {
        /// UTF-8 from the opening bracket through the trimmed first-line label.
        package let range: Range<Int>
        package let title: String
        package let line: Int
    }

    package static let maximumBytes = PreviewLimits.standard.maxSourceBytes
    package static let maximumItems = 10_000
    private static let maximumLines = 100_000

    /// Both review routes need original line positions and examples outside the selected bytes.
    fileprivate static func structure(of bytes: [UInt8]) throws -> (
        [MarkdownLine], MarkdownBlockParser.Result, IndexSet, (touched: IndexSet, insideAtStart: IndexSet)
    ) {
        let lines = MarkdownText.lines(of: bytes, stoppingAfter: maximumLines)
        guard lines.count <= maximumLines else {
            throw AutomationError.invalid("To review tasks, use a document with up to 100,000 lines.")
        }
        let poll = CancellationPoll { Task.isCancelled }
        var parser = MarkdownBlockParser(limits: .standard, poll: poll)
        parser.sourceLines = lines
        parser.codeLines = IndexSet()
        let parsed: MarkdownBlockParser.Result
        do {
            parsed = try parser.parse(lines, depth: 0)
        } catch PreviewStop.cancelled {
            throw CancellationError()
        } catch PreviewStop.tooManyTableCells {
            throw AutomationError.invalid(
                "This document has too many table cells to review tasks. Use a smaller document.")
        }

        let examples = try MarkdownText.rawExamples(in: lines, codeLines: parser.codeLines ?? [])
        return (lines, parsed, parser.codeLines ?? [], examples)
    }

    /// Scopes are UTF-8 offsets in the original document. Parse before narrowing the range:
    /// the selection can start in a code block or inside a list with its own indentation.
    package static func extract(
        _ text: String, selection: Range<Int>? = nil, sectionAt: Int? = nil
    ) throws -> [Item] {
        try Task.checkCancellation()
        guard text.utf8.count <= maximumBytes else {
            throw AutomationError.invalid("To review tasks, use a document up to \(SizePolicy.describe(maximumBytes)).")
        }
        let bytes = Array(text.utf8)
        let scope = selection ?? bytes.indices
        func isBoundary(_ offset: Int) -> Bool {
            offset == bytes.count || (bytes.indices.contains(offset) && bytes[offset] & 0xC0 != 0x80)
        }
        guard isBoundary(scope.lowerBound), isBoundary(scope.upperBound),
            sectionAt.map({ selection == nil && isBoundary($0) }) ?? true
        else { throw AutomationError.invalid("The task range changed. Select the text again.") }

        let (lines, parsed, _, examples) = try structure(of: bytes)
        var blocks = parsed.blocks.indices
        if let sectionAt {
            // Include child sections. Before the first heading, limit review to the preamble.
            var level = Int.max
            for index in parsed.blocks.indices {
                guard case .heading(let depth, _, _) = parsed.blocks[index] else { continue }
                let start = parsed.lineRanges[index].lowerBound
                guard !examples.insideAtStart.contains(start) else { continue }
                if lines[start].startIndex <= sectionAt {
                    blocks = index..<parsed.blocks.endIndex
                    level = depth
                } else if depth <= level {
                    blocks = blocks.lowerBound..<index
                    break
                }
            }
        }
        var items: [Item] = []
        var line = 0
        func collect(_ block: MarkdownBlock) throws {
            // Quoted checklists are examples, not tasks belonging to this document.
            guard case .list(let list) = block else { return }
            for item in list.items {
                try Task.checkCancellation()
                if item.isChecked == false, let task = item.task, let first = task.lines.first {
                    let label = MarkdownText.trimmingBlanks(bytes[first])
                    // Source order is depth first. Advance just once over the physical lines.
                    while lines[line].endIndex <= task.marker { line += 1 }
                    if !examples.touched.contains(line), !label.isEmpty, scope.lowerBound <= task.marker - 1,
                        label.endIndex <= scope.upperBound
                    {
                        guard items.count < maximumItems else {
                            throw AutomationError.invalid("Choose a smaller section or select up to 10,000 tasks.")
                        }
                        guard label.count <= SizePolicy.standard.reminderItem, !label.contains(0) else {
                            throw AutomationError.invalid("Use task titles up to 1 MiB without null characters.")
                        }
                        let title = String(decoding: label, as: UTF8.self)
                        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            items.append(Item(range: (task.marker - 1)..<label.endIndex, title: title, line: line + 1))
                        }
                    }
                }
                for child in item.blocks { try collect(child) }
            }
        }
        for block in parsed.blocks[blocks] { try collect(block) }
        try Task.checkCancellation()
        return items
    }

}

/// Local, deliberately conservative English cues. Only complete selected sentences can
/// supply words. Keep original bytes for review even when removing a cue from a title.
package enum ProseTasks {
    package struct Item: Sendable {
        package let title: String
        package let sentence: String
        package let line: Int
    }

    package static let maximumSelectionBytes = 64 * 1024
    package static let maximumItems = 100

    package static func extract(_ text: String, selection: Range<Int>) throws -> [Item] {
        try Task.checkCancellation()
        guard text.utf8.count <= ReminderTasks.maximumBytes else {
            throw AutomationError.invalid(
                "To suggest tasks, use a document up to \(SizePolicy.describe(ReminderTasks.maximumBytes)).")
        }
        guard selection.lowerBound >= 0, selection.upperBound <= text.utf8.count, !selection.isEmpty else {
            throw AutomationError.invalid("Select the meeting notes to review.")
        }
        guard selection.count <= maximumSelectionBytes else {
            throw AutomationError.invalid("Select up to 64 KiB of meeting notes.")
        }
        let bytes = Array(text.utf8)
        guard bytes[selection.lowerBound] & 0xC0 != 0x80,
            selection.upperBound == bytes.count || bytes[selection.upperBound] & 0xC0 != 0x80,
            !bytes[selection].contains(0)
        else { throw AutomationError.invalid("Select complete text without null characters.") }

        let (lines, parsed, code, examples) = try ReminderTasks.structure(of: bytes)
        var items: [Item] = []
        for (block, range) in zip(parsed.blocks, parsed.lineRanges) {
            try Task.checkCancellation()
            let list: Bool
            switch block {
            case .paragraph: list = false
            case .list: list = true
            default: continue
            }
            for row in range {
                let line = lines[row]
                guard selection.overlaps(line.indices), !code.contains(row), !examples.touched.contains(row),
                    MarkdownText.indentColumns(line) < 4
                else { continue }
                // Only simple list entries. Do not follow a checkbox or quote into a lazy continuation.
                let marker = MarkdownListMarker(line)
                if list && marker == nil { continue }
                // Get the span from the original bytes. The parser can expand a partially indented tab.
                let entry = MarkdownText.trimmingLeadingBlanks(line)
                let body = MarkdownText.trimmingBlanks(
                    marker == nil ? entry : entry.drop(while: { !PreviewByte.isBlank($0) }))
                guard !body.isEmpty, body.first != PreviewByte.openBracket, body.first != PreviewByte.greaterThan,
                    try !quoted(body)
                else { continue }
                try collect(body, line: row + 1, selection: selection, into: &items)
            }
        }
        try Task.checkCancellation()
        return items
    }

    /// A quoted example can have several sentences and start outside the selection.
    /// Apostrophes inside words are common in commitments and names.
    private static func quoted(_ line: MarkdownLine) throws -> Bool {
        for i in line.indices {
            if i & 4095 == 0 { try Task.checkCancellation() }
            switch line[i] {
            case PreviewByte.backtick, PreviewByte.quote: return true
            case PreviewByte.apostrophe:
                if i == line.startIndex || PreviewByte.isBlank(line[i - 1]) { return true }
            case 0xE2: // Opening curly quotes
                if i + 2 < line.endIndex && line[i + 1] == 0x80 && (line[i + 2] == 0x9C || line[i + 2] == 0x98) {
                    return true
                }
            case 0xC2: // Left guillemet
                if i + 1 < line.endIndex && line[i + 1] == 0xAB { return true }
            default: break
            }
        }
        return false
    }

    /// A line break ends a meeting note. Inside a line require sentence punctuation and
    /// whitespace. Inspect the original neighbors so a clipped prefix never creates a cue.
    private static func collect(
        _ body: MarkdownLine, line: Int, selection: Range<Int>, into items: inout [Item]
    ) throws {
        let scope = body.indices.clamped(to: selection)
        guard !scope.isEmpty else { return }
        var start = scope.lowerBound
        if start > body.startIndex {
            var prior = start
            while prior > body.startIndex, PreviewByte.isBlank(body[prior - 1]) { prior -= 1 }
            if !isEnd(body, at: prior - 1) { start = body.startIndex }
        }
        for index in scope {
            if index & 4095 == 0 { try Task.checkCancellation() }
            if index == start && PreviewByte.isBlank(body[index]) {
                start += 1
                continue
            }
            guard index == body.endIndex - 1 || isEnd(body, at: index) else { continue }
            let span = start...index
            start = index + 1
            guard span.lowerBound >= scope.lowerBound, span.count >= 5 else { continue }
            let sentence = String(decoding: body[span], as: UTF8.self)
            guard let title = title(for: sentence) else { continue }
            guard items.count < maximumItems else {
                throw AutomationError.invalid("Select fewer notes to review up to 100 possible tasks.")
            }
            items.append(Item(title: title, sentence: sentence, line: line))
        }
    }

    private static let abbreviations: Set<String> = [
        "dr", "mr", "ms", "mrs", "prof", "sr", "jr", "e.g", "i.e", "etc", "a.m", "p.m", "vs", "no", "inc", "ltd", "co",
        "corp"
    ]

    private static func isEnd(_ body: MarkdownLine, at index: Int) -> Bool {
        let mark = body[index]
        guard mark == PreviewByte.dot || mark == PreviewByte.bang || mark == UInt8(ascii: "?"),
            PreviewByte.isBlank(body[index + 1])
        else { return false }
        guard mark == PreviewByte.dot else { return true }
        let word = body[..<index].suffix(8).reversed().prefix { PreviewByte.isLetter($0) || $0 == PreviewByte.dot }
        guard !word.isEmpty else { return true }
        return word.count > 1 && !abbreviations.contains(String(decoding: word.reversed(), as: UTF8.self).lowercased())
    }

    private static let uncertain: Set<Substring> = [
        "no", "not", "never", "cannot", "without", "unless", "if", "maybe", "perhaps", "might", "already",
        "done", "completed", "cancelled", "canceled", "instead"
    ]

    private static func title(for sentence: String) -> String? {
        var content = sentence[...]
        if let last = content.last, ".!?".contains(last) { content.removeLast() }
        guard let last = content.last, !".!?,:;".contains(last) else { return nil }
        let words = content.split(maxSplits: 4, whereSeparator: \.isWhitespace)
        guard words.count >= 2 else { return nil }
        let first = words[0].lowercased().replacingOccurrences(of: "’", with: "'")
        let second = words[1].lowercased()
        let cue: Int
        if ["please", "action:", "task:", "todo:", "follow-up:"].contains(first) {
            cue = 1
        } else if ["can", "could", "would", "will"].contains(first), second == "you" {
            cue = words.count > 2 && words[2].lowercased() == "please" ? 3 : 2
        } else if (first == "action" && second == "item:") || (first == "next" && second == "step:") {
            cue = 2
        } else {
            guard sentence.last != "?" else { return nil }
            let verb: Int
            if first == "i'll" || first == "we'll" {
                verb = 1
            } else {
                guard second == "will", words.count >= 3,
                    first == "i" || first == "we"
                        || (words[0].first?.isUppercase == true && words[0].allSatisfy(\.isLetter)),
                    !["it", "this", "that", "there", "what", "when", "who", "how"].contains(first)
                else { return nil }
                verb = 2
            }
            guard words[verb].first?.isLetter == true, !["be", "have"].contains(words[verb].lowercased())
            else { return nil }
            cue = 0
        }
        guard words.indices.contains(cue),
            !content.contains(where: { "“”‘«»".contains($0) || $0.isNewline })
        else { return nil }
        let tokens = content.lowercased().replacingOccurrences(of: "’", with: "'").split {
            !$0.isLetter && $0 != "'"
        }
        guard !tokens.contains(where: { uncertain.contains($0) || $0.hasSuffix("n't") }),
            words[cue...].contains(where: { $0.contains(where: \.isLetter) })
        else { return nil }
        return String(content[words[cue].startIndex...])
    }
}

extension MarkdownText {
    /// Preview escapes raw HTML. Exclude comments and code examples from task export
    /// and prevent section moves from splitting them at an apparent heading.
    static func rawExamples(
        in lines: [MarkdownLine], codeLines: IndexSet
    ) throws -> (touched: IndexSet, insideAtStart: IndexSet) {
        let tags = ["pre", "code", "script", "style", "textarea"].map { (Array("<\($0)".utf8), Array("</\($0)>".utf8)) }
        // A heading with a trailing HTML comment still ends the previous section.
        // Ignore heading syntax only if the line began inside a raw block.
        var touched = IndexSet(), insideAtStart = IndexSet()
        var closing: [UInt8]?
        for index in lines.indices {
            try Task.checkCancellation()
            if closing == nil, codeLines.contains(index) { continue }
            var line = lines[index]
            if closing != nil {
                insideAtStart.insert(index)
                touched.insert(index)
            }
            while let start = line.firstIndex(of: closing?.first ?? PreviewByte.lessThan) {
                let rest = line[start...]
                line = rest.dropFirst()
                if let end = closing {
                    if rest.starts(with: end, by: { PreviewByte.lowercased($0) == $1 }) {
                        closing = nil
                        line = rest.dropFirst(end.count)
                    }
                } else if rest.starts(with: "<!--".utf8) {
                    closing = Array("-->".utf8)
                    line = rest.dropFirst(4)
                } else {
                    for (open, end) in tags where rest.starts(with: open, by: { PreviewByte.lowercased($0) == $1 }) {
                        let tail = rest.dropFirst(open.count)
                        if let next = tail.first, next != PreviewByte.greaterThan && !PreviewByte.isBlank(next) {
                            continue
                        }
                        // A literal tag such as `<pre>` in prose does not open an HTML block.
                        if tail.first == PreviewByte.greaterThan, start > lines[index].startIndex,
                            lines[index][start - 1] == PreviewByte.backtick
                        {
                            let before = lines[index][..<start].reversed().prefix { $0 == PreviewByte.backtick }
                            let after = tail.dropFirst().prefix { $0 == PreviewByte.backtick }
                            if before.count == after.count { break }
                        }
                        closing = end
                        line = tail
                        break
                    }
                }
                if closing != nil { touched.insert(index) }
            }
        }
        return (touched, insideAtStart)
    }
}
