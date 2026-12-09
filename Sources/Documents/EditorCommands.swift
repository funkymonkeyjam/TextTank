// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package enum EditorTransform: String, CaseIterable {
    case sortAscending, sortDescending, sortCaseInsensitive, sortLength, reverseLines, uniqueLines, removeEmptyLines,
        trimLeading, trimBoth, invertCase, titleCase, sentenceCase
    case cleanPDFText, unwrapParagraphs, capitalizeLines, tabsToSpaces, indentationToTabs, spacesToTabs
    case htmlEncode, htmlDecode, numericAscending, numericDescending
    /// Locale-aware order, beside the code-point order of `sortAscending`; see `LineOrder`.
    case sortLocalized
    package var title: String {
        switch self {
        case .cleanPDFText: return "Clean Up PDF Text"
        case .unwrapParagraphs: return "Unwrap Paragraphs"
        case .capitalizeLines: return "Capitalize Each Line"
        case .tabsToSpaces: return "Tabs to Spaces"
        case .indentationToTabs: return "Leading Spaces to Tabs"
        case .spacesToTabs: return "Spaces to Tabs"
        case .htmlEncode: return "HTML Entity Encode"
        case .htmlDecode: return "HTML Entity Decode"
        case .numericAscending: return "Sort Lines Numerically Ascending"
        case .numericDescending: return "Sort Lines Numerically Descending"
        case .sortAscending: return "Sort Lines Ascending"
        case .sortDescending: return "Sort Lines Descending"
        case .sortCaseInsensitive: return "Sort Lines Ignoring Case"
        case .sortLength: return "Sort Lines by Length"
        case .reverseLines: return "Reverse Line Order"
        case .uniqueLines: return "Remove Duplicate Lines"
        case .removeEmptyLines: return "Remove Empty Lines"
        case .trimLeading: return "Trim Leading Whitespace"
        case .trimBoth: return "Trim Leading and Trailing Whitespace"
        case .invertCase: return "Invert Case"
        case .titleCase: return "Title Case"
        case .sentenceCase: return "Sentence Case"
        case .sortLocalized: return "Sort Lines in Locale Order"
        }
    }
    package func transform(_ text: String, tabWidth: Int = 4, column: Int = 0, inIndentation: Bool = true) -> String {
        switch self {
        case .cleanPDFText: return Self.cleanPDF(text)
        case .capitalizeLines: return Self.capitalizeLines(text)
        case .tabsToSpaces, .spacesToTabs, .indentationToTabs:
            return convertTabs(text, width: tabWidth, column: column, inIndentation: inIndentation)
        case .htmlEncode: return Self.encodeHTML(text)
        case .htmlDecode: return Self.decodeHTML(text)
        default: break
        }
        if self == .titleCase { return text.capitalized(with: Locale(identifier: "en_US_POSIX")) }
        if self == .sentenceCase { return Self.capitalizingSentenceStarts(in: text) }
        if self == .invertCase {
            // One scalar in, one scalar out, so the text never changes length: a mapping that would
            // expand (sharp s to "SS", a ligature to two letters) leaves the scalar as it is, and
            // so does a titlecase digraph. Upper if that changes the scalar, else lower.
            var inverted = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                // ASCII, the bulk of most text, needs no property lookup and no temporary string.
                if scalar.value < 0x80 {
                    let v = scalar.value
                    let letter = (v | 0x20) >= 0x61 && (v | 0x20) <= 0x7A
                    inverted.append(letter ? Unicode.Scalar(UInt8(v ^ 0x20)) : scalar)
                    continue
                }
                let properties = scalar.properties, original = String(scalar)
                let mapped =
                    properties.generalCategory == .titlecaseLetter
                    ? original
                    : (properties.uppercaseMapping == original
                        ? properties.lowercaseMapping : properties.uppercaseMapping)
                inverted.append(mapped.unicodeScalars.count == 1 ? mapped.unicodeScalars.first! : scalar)
            }
            return String(inverted)
        }
        // Keep original separators by position for reordering, and move separators
        // with retained rows for deletion. A terminal newline is not an empty row.
        // Rows are slices of the text found by scanning its UTF-8 bytes for CR, LF and CR LF,
        // so nothing is copied or allocated per character.
        struct Row { var content: Substring, separator: Substring }
        var rows: [Row] = []
        let utf8 = text.utf8
        var rowStart = utf8.startIndex, i = utf8.startIndex
        while i < utf8.endIndex {
            let byte = utf8[i]
            guard byte == 13 || byte == 10 else {
                i = utf8.index(after: i)
                continue
            }
            var next = utf8.index(after: i)
            if byte == 13, next < utf8.endIndex, utf8[next] == 10 { next = utf8.index(after: next) }
            rows.append(Row(content: text[rowStart..<i], separator: text[i..<next]))
            rowStart = next
            i = next
        }
        if rowStart < utf8.endIndex || rows.isEmpty { rows.append(Row(content: text[rowStart...], separator: "")) }
        switch self {
        case .unwrapParagraphs:
            var result = ""
            var joining = false
            for index in rows.indices {
                let row = rows[index]
                let next = index + 1
                let join =
                    next < rows.count && !Self.paragraphBoundary(rows[next].content)
                    && !Self.paragraphBoundary(row.content)
                var content = row.content
                if joining { content = content.drop(while: Self.horizontalSpace) }
                if join {
                    while let last = content.last, Self.horizontalSpace(last) { content = content.dropLast() }
                    let hyphenated = content.last == "-" || content.last == "\u{ad}"
                    if content.last == "\u{ad}" { content = content.dropLast() }
                    result += content
                    if !hyphenated { result += " " }
                } else {
                    result += content
                    result += row.separator
                }
                joining = join
            }
            return result
        case .trimLeading, .trimBoth:
            rows = rows.map { row in
                var content = row.content.drop { $0 == " " || $0 == "\t" }
                if self == .trimBoth {
                    while let last = content.last, last == " " || last == "\t" { content = content.dropLast() }
                }
                return Row(content: content, separator: row.separator)
            }
        case .removeEmptyLines: rows = rows.filter { !$0.content.isEmpty }
        case .uniqueLines:
            // A duplicate final row without a line ending must not leave the previous row's behind.
            let unterminated = rows.last?.separator.isEmpty == true
            var seen = Set<Data>()
            rows = rows.filter { seen.insert(Data($0.content.utf8)).inserted }
            if unterminated, !rows.isEmpty { rows[rows.count - 1].separator = "" }
        default:
            // Each sort key is computed once per row; ties keep their original order.
            var order = Array(rows.indices)
            switch self {
            case .reverseLines: order.reverse()
            case .numericAscending, .numericDescending:
                let keys = rows.map { NumericLineKey($0.content) }
                order.sort { left, right in
                    guard let a = keys[left] else { return false }
                    guard let b = keys[right] else { return true }
                    return self == .numericAscending ? a < b : b < a
                }
            case .sortDescending:
                order.sort { rows[$0].content == rows[$1].content ? $0 < $1 : rows[$0].content > rows[$1].content }
            case .sortCaseInsensitive:
                let keys = rows.map { $0.content.lowercased() }
                order.sort { keys[$0] == keys[$1] ? $0 < $1 : keys[$0] < keys[$1] }
            case .sortLength:
                // User-facing character counts and native Scintilla lengths count Unicode scalars.
                let keys = rows.map { $0.content.unicodeScalars.count }
                order.sort { keys[$0] == keys[$1] ? $0 < $1 : keys[$0] < keys[$1] }
            case .sortLocalized:
                let keys = rows.map { String($0.content) }
                order.sort {
                    keys[$0].utf8.elementsEqual(keys[$1].utf8)
                        ? $0 < $1 : LineOrder.localizedAscending(keys[$0], keys[$1])
                }
            default:
                let keys = rows.map { String($0.content) }
                order.sort { keys[$0] == keys[$1] ? $0 < $1 : LineOrder.codePointAscending(keys[$0], keys[$1]) }
            }
            rows = zip(order, rows).map { index, row in Row(content: rows[index].content, separator: row.separator) }
        }
        var output = ""
        output.reserveCapacity(utf8.count)
        for row in rows {
            output += row.content
            output += row.separator
        }
        return output
    }

    private static let abbreviations: Set<String> = ["dr", "mr", "mrs", "ms", "prof", "sr", "jr", "vs"]

    private static func endsToken(in text: String.UnicodeScalarView, at index: String.Index) -> Bool {
        let next = text.index(after: index)
        guard next < text.endIndex else { return true }
        let following = text[next].properties
        return following.isWhitespace || following.isQuotationMark || following.generalCategory == .closePunctuation
    }

    private static func followsAbbreviation(in text: String.UnicodeScalarView, at period: String.Index) -> Bool {
        // The longest abbreviation above is four letters. Bound work and allocation for a long word.
        let limit = text.index(period, offsetBy: -5, limitedBy: text.startIndex) ?? text.startIndex
        var start = period
        while start > limit {
            let previous = text.index(before: start)
            guard text[previous].properties.isAlphabetic else { break }
            start = previous
        }
        if start < period && text.index(after: start) == period && start > text.startIndex {
            let dot = text.index(before: start)
            if text[dot] == "." && dot > text.startIndex && text[text.index(before: dot)].properties.isAlphabetic {
                return true // e.g., i.e., U.S.
            }
        }
        return abbreviations.contains(String(text[start..<period]).lowercased())
    }

    private static func capitalizingSentenceStarts(in text: String) -> String {
        let scalars = text.unicodeScalars
        var output = "", unchanged = scalars.startIndex
        var sentenceStart = true, sawLineBreak = false
        var inURL = false
        for index in scalars.indices {
            let scalar = scalars[index]
            if scalar.properties.isWhitespace { inURL = false }
            if scalar == "\r" || scalar == "\n" || scalar == "\u{2029}" {
                if scalar == "\n" && index > scalars.startIndex && scalars[scalars.index(before: index)] == "\r" {
                    continue
                }
                // A blank line or paragraph separator starts a paragraph. A hard-wrapped line continues it.
                if sawLineBreak || scalar == "\u{2029}" { sentenceStart = true }
                sawLineBreak = true
                continue
            }
            let properties = scalar.properties
            if properties.isWhitespace { continue }
            sawLineBreak = false
            if scalar == ":", scalars[index...].starts(with: "://".unicodeScalars) { inURL = true }
            if properties.isSentenceTerminal || scalar == "…" {
                if (scalar == "." || inURL) && !endsToken(in: scalars, at: index) { continue }
                if scalar == "." && followsAbbreviation(in: scalars, at: index) { continue }
                sentenceStart = true
            } else if sentenceStart && (properties.isAlphabetic || properties.numericType != nil) {
                sentenceStart = false
                if properties.isLowercase {
                    output.unicodeScalars.append(contentsOf: scalars[unchanged..<index])
                    output += properties.titlecaseMapping
                    unchanged = scalars.index(after: index)
                }
            }
        }
        guard unchanged != scalars.startIndex else { return text }
        output.unicodeScalars.append(contentsOf: scalars[unchanged...])
        return output
    }
}
