// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Foundation checks well-formedness. Formatting copies original UTF-8 slices so the parser's
/// normalization of attributes, entities, text and newlines never becomes an edit.
enum XMLSelection {
    private enum Kind { case start, empty, end, text, markup, cdata }
    private struct Token {
        let kind: Kind, range: Range<Int>
        var close: Int?
        var hasChild = false, hasText = false, preserve = false
        var indentChildren: Bool { hasChild && !hasText && !preserve }
    }
    private struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func apply(_ source: String, format: Bool) throws -> String {
        let bytes = Array(source.utf8)
        guard bytes.count <= SizePolicy.standard.utilitySelection else { throw UtilityFailure.tooLarge }
        var scanner = Scanner(bytes: bytes)
        var tokens = try scanner.scan()
        let delegate = Delegate()
        let parser = XMLParser(data: validationData(bytes, tokens: tokens))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        let valid = parser.parse()
        try Task.checkCancellation()
        guard valid, parser.parserError == nil, delegate.problem == nil else {
            throw Failure(
                message: "Invalid XML at line \\(max(1, parser.lineNumber)), column \\(max(1, parser.columnNumber)). "
                    + (delegate.problem ?? parser.parserError?.localizedDescription
                        ?? "Check the element names and nesting."))
        }
        guard format else { return "Valid XML." }
        var parents = [Int](), element = 0
        for i in tokens.indices {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            switch tokens[i].kind {
            case .start, .empty:
                guard element < delegate.preserve.count else {
                    throw Failure(message: "The XML could not be formatted safely.")
                }
                tokens[i].preserve = delegate.preserve[element]
                element += 1
                if let parent = parents.last { tokens[parent].hasChild = true }
                if tokens[i].kind == .start { parents.append(i) }
            case .end:
                guard let start = parents.popLast() else {
                    throw Failure(message: "The XML element has no opening tag.")
                }
                tokens[start].close = i
            case .markup:
                if let parent = parents.last { tokens[parent].hasChild = true }
            case .text, .cdata:
                if let parent = parents.last {
                    let text = bytes[tokens[i].range]
                    // Whitespace between inline elements can be intentional (e.g. two emphasized words).
                    if tokens[i].kind == .cdata || !text.allSatisfy({ [9, 10, 13, 32].contains($0) })
                        || !text.contains(10) && !text.contains(13)
                    {
                        tokens[parent].hasText = true
                    }
                }
            }
        }
        guard parents.isEmpty, element == delegate.preserve.count else {
            throw Failure(message: "The XML could not be formatted safely.")
        }
        let newline: [UInt8]
        switch LineEnding.detect(inUTF8: bytes) {
        case .lf: newline = [10]
        case .cr: newline = [13]
        case .crlf: newline = [13, 10]
        }
        var output = Data(), index = 0, depth = 0
        func append(_ range: Range<Int>) throws {
            guard range.count <= SizePolicy.standard.utilitySelection - output.count else {
                throw UtilityFailure.tooLarge
            }
            output.append(contentsOf: bytes[range])
        }
        func indent(_ count: Int) throws {
            guard newline.count + count * 2 <= SizePolicy.standard.utilitySelection - output.count else {
                throw UtilityFailure.tooLarge
            }
            output.append(contentsOf: newline)
            output.append(contentsOf: repeatElement(UInt8(32), count: count * 2))
        }
        while index < tokens.count {
            try Task.checkCancellation()
            let token = tokens[index]
            if token.kind == .end {
                depth -= 1
                try indent(depth)
            } else if depth > 0 {
                if token.kind == .text {
                    index += 1
                    continue
                }
                try indent(depth)
            }
            if token.kind == .start, let end = token.close, !token.indentChildren {
                try append(token.range.lowerBound..<tokens[end].range.upperBound)
                index = end + 1
            } else {
                try append(token.range)
                if token.kind == .start { depth += 1 }
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// The selected text has already been decoded by the editor. A declaration concerning its
    /// original on-disk encoding must not reinterpret the UTF-8 copy supplied to Foundation.
    private static func validationData(_ bytes: [UInt8], tokens: [Token]) -> Data {
        var data = Data(bytes)
        let start = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        guard bytes.dropFirst(start).starts(with: "<?xml".utf8), bytes.count > start + 5,
            [9, 10, 13, 32].contains(bytes[start + 5]),
            let first = tokens.first(where: { $0.range.lowerBound == start }),
            first.kind == .markup
        else { return data }
        let declaration = String(decoding: bytes[first.range], as: UTF8.self)
        let expression = #"\sencoding\s*=\s*(["'])([A-Za-z][A-Za-z0-9._-]*)\1"#
        guard let regex = try? NSRegularExpression(pattern: expression),
            let match = regex.firstMatch(in: declaration, range: NSRange(declaration.startIndex..., in: declaration)),
            let name = Range(match.range(at: 2), in: declaration)
        else { return data }
        let offset = start + declaration[..<name.lowerBound].utf8.count
        data.replaceSubrange(offset..<(offset + declaration[name].utf8.count), with: "UTF-8".utf8)
        return data
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var preserve = [Bool](), stack = [Bool](), problem: String?
        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName qName: String?, attributes attributeDict: [String: String]
        ) {
            if Task.isCancelled || stack.count >= 128 {
                problem = "The XML operation supports at most 128 nested elements."
                parser.abortParsing()
                return
            }
            let value = attributeDict["xml:space"].map { $0 == "preserve" } ?? stack.last ?? false
            preserve.append(value)
            stack.append(value)
        }
        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
        ) {
            _ = stack.popLast()
        }
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        private static let comment = Array("<!--".utf8), commentEnd = Array("-->".utf8)
        private static let cdata = Array("<![CDATA[".utf8), cdataEnd = Array("]]>".utf8)
        private static let pi = Array("<?".utf8), piEnd = Array("?>".utf8)
        func starts(_ prefix: [UInt8]) -> Bool { bytes[index...].starts(with: prefix) }
        mutating func advance() throws {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            index += 1
        }
        func failure(_ reason: String, at start: Int) -> Failure {
            var line = 1, col = 1, cr = false
            for b in bytes[..<start] {
                if b == 10 || b == 13 {
                    if b != 10 || !cr { line += 1 }
                    col = 1
                } else if (b & 0xc0) != 0x80 {
                    col += 1
                }
                cr = b == 13
            }
            return Failure(message: "Invalid XML at line \\(line), column \\(col). " + reason)
        }
        mutating func through(_ terminator: [UInt8], from start: Int) throws {
            while index < bytes.count {
                if starts(terminator) {
                    index += terminator.count
                    return
                }
                try advance()
            }
            throw failure("The markup is unfinished.", at: start)
        }
        mutating func scan() throws -> [Token] {
            var result = [Token]()
            while index < bytes.count {
                let start = index, kind: Kind
                guard result.count < 250_000 else {
                    throw Failure(message: "Select XML containing fewer than 250,000 markup and text segments.")
                }
                if bytes[index] != 60 {
                    kind = .text
                    repeat { try advance() } while index < bytes.count && bytes[index] != 60
                } else if starts(Self.comment) {
                    index += Self.comment.count
                    try through(Self.commentEnd, from: start)
                    kind = .markup
                } else if starts(Self.cdata) {
                    index += Self.cdata.count
                    try through(Self.cdataEnd, from: start)
                    kind = .cdata
                } else if starts(Self.pi) {
                    index += Self.pi.count
                    try through(Self.piEnd, from: start)
                    kind = .markup
                } else if bytes.dropFirst(index).starts(with: [60, 33]) {
                    throw failure("DTD and entity declarations are unsupported.", at: start)
                } else {
                    var quote: UInt8?, closed = false
                    while index < bytes.count {
                        let byte = bytes[index]
                        try advance()
                        if let current = quote {
                            if byte == current { quote = nil }
                        } else if byte == 34 || byte == 39 {
                            quote = byte
                        } else if byte == 62 {
                            closed = true
                            break
                        }
                    }
                    guard closed else { throw failure("The tag is unfinished.", at: start) }
                    kind = bytes[start + 1] == 47 ? .end : bytes[index - 2] == 47 ? .empty : .start
                }
                result.append(Token(kind: kind, range: start..<index))
            }
            return result
        }
    }
}
