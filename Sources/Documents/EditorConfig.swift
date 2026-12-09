// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A snapshot of the supported properties for one file. Looking up project preferences never writes the file.
package struct EditorConfig: Equatable, Sendable {
    package var useTabs: Bool?
    package var indentSize: Int?
    package var tabWidth: Int?
    package var lineEnding: LineEnding?
    package var trimTrailingWhitespace = false
    package var insertFinalNewline = false

    package init() {}
    package static func read(for url: URL, requireResident: (URL) throws -> Void = FileResidency.requireLocal) -> Self {
        guard url.isFileURL else { return Self() }
        let file = url.standardizedFileURL
        var directory = file.deletingLastPathComponent()
        var matches = [[String: String]](), remaining = 1024 * 1024
        while !Task.isCancelled {
            let config = directory.appendingPathComponent(".editorconfig")
            let local = try? FileResidency.withoutDownloads {
                try requireResident(config)
                return try WorkspaceStore.readRegularFile(config, maximumBytes: 256 * 1024)
            }
            if let bytes = local {
                remaining -= bytes.count
                guard remaining >= 0 else { return Self() }
                if let text = String(data: bytes, encoding: .utf8) {
                    let relative = file.pathComponents.dropFirst(directory.pathComponents.count).joined(separator: "/")
                    let result = sectionValues(text, relative: relative)
                    matches.append(result.values)
                    if result.root { break }
                }
            }
            let parent = directory.deletingLastPathComponent()
            guard directory.path != "/", !parent.path.isEmpty, parent.path != directory.path else { break }
            directory = parent
        }
        guard !Task.isCancelled else { return Self() }
        let values = matches.reversed().reduce(into: [String: String]()) { $0.merge($1) { _, closer in closer } }
        var style = Self()
        switch values["indent_style"] {
        case "tab": style.useTabs = true
        case "space": style.useTabs = false
        default: break
        }
        func width(_ key: String) -> Int? {
            guard let value = values[key], let number = Int(value), (1...32).contains(number) else { return nil }
            return number
        }
        style.tabWidth = width("tab_width")
        style.indentSize = values["indent_size"] == "tab" ? style.tabWidth : width("indent_size")
        style.lineEnding = values["end_of_line"].flatMap { LineEnding(rawValue: $0.uppercased()) }
        style.trimTrailingWhitespace = values["trim_trailing_whitespace"] == "true"
        style.insertFinalNewline = values["insert_final_newline"] == "true"
        return style
    }

    private static func sectionValues(_ text: String, relative: String) -> (root: Bool, values: [String: String]) {
        var preamble = true, root = false, selected = false
        var values = [String: String]()
        let content = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        for raw in content.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.first == "#" || line.first == ";" { continue }
            if line.first == "[", line.last == "]" {
                preamble = false
                selected = ProjectGlob.matches(String(line.dropFirst().dropLast()), path: relative)
            } else if let equals = line.firstIndex(of: "=") {
                let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces).lowercased()
                if preamble, key == "root" { root = value == "true" }
                if selected { values[key] = value }
            }
        }
        return (root, values)
    }
}

/// All offsets refer to the captured UTF-8 text. Existing CR, LF and CRLF sequences stay byte-exact.
package struct ProjectWhitespaceEdits: Sendable {
    package let removals: [Range<Int>]
    package let finalNewline: String
    package let originalLength: Int

    package static func plan(for data: Data, style: EditorConfig, ending: LineEnding) throws -> Self? {
        guard !data.isEmpty, style.trimTrailingWhitespace || style.insertFinalNewline else { return nil }
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var removals = [Range<Int>](), contentEnd = bytes.count
            if style.trimTrailingWhitespace {
                var whitespace: Int?
                for (index, byte) in bytes.enumerated() {
                    if index.isMultiple(of: 65_536) { try Task.checkCancellation() }
                    switch byte {
                    case 9, 32:
                        if whitespace == nil { whitespace = index }
                    case 10, 13:
                        if let start = whitespace { removals.append(start..<index) }
                        whitespace = nil
                    default: whitespace = nil
                    }
                }
                if let whitespace {
                    removals.append(whitespace..<bytes.count)
                    contentEnd = whitespace
                }
            }
            var newline = ""
            if style.insertFinalNewline, contentEnd > 0, bytes[contentEnd - 1] != 10, bytes[contentEnd - 1] != 13 {
                switch ending {
                case .lf: newline = "\n"
                case .cr: newline = "\r"
                case .crlf: newline = "\r\n"
                }
            }
            guard !removals.isEmpty || !newline.isEmpty else { return nil }
            return Self(removals: removals, finalNewline: newline, originalLength: bytes.count)
        }
    }

    package func applying(to input: Data) throws -> Data {
        try input.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var result = Data(), start = 0
            result.reserveCapacity(bytes.count)
            for (index, range) in removals.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                result.append(contentsOf: bytes[start..<range.lowerBound])
                start = range.upperBound
            }
            result.append(contentsOf: bytes[start...])
            result.append(contentsOf: finalNewline.utf8)
            return result
        }
    }
}

/// Match possible positions, so repeated wildcards do not recursively retry each way to split a filename.
private struct ProjectGlob {
    private indirect enum Atom {
        case literal(Character), any, star, deep, directories
        case characters(Set<Character>, [ClosedRange<UInt32>], inverted: Bool), alternatives([[Atom]]), number(
            ClosedRange<Int>)
    }
    private let pattern: [Character]
    private var cursor = 0
    private var anchored = false

    static func matches(_ source: String, path: String) -> Bool {
        guard !source.isEmpty, source.count <= 1024 else { return false }
        var parser = Self(pattern: Array(source))
        if parser.pattern.first == "/" {
            parser.anchored = true
            parser.cursor += 1
        }
        let atoms = parser.sequence(depth: 0)
        let input = Array(path)
        var starts: Set<Int> = [0]
        if !parser.anchored {
            for i in input.indices where input[i] == "/" { starts.insert(i + 1) }
        }
        return match(atoms, input: input, from: starts).contains(input.count)
    }

    private mutating func sequence(depth: Int) -> [Atom] {
        var result = [Atom]()
        while cursor < pattern.count {
            let c = pattern[cursor]
            if depth > 0, c == "," || c == "}" { break }
            cursor += 1
            switch c {
            case "\\" where cursor < pattern.count:
                let literal = pattern[cursor]
                cursor += 1
                if literal == "/" { anchored = true }
                result.append(.literal(literal))
            case "?": result.append(.any)
            case "*":
                if cursor < pattern.count && pattern[cursor] == "*" {
                    cursor += 1
                    if cursor < pattern.count && pattern[cursor] == "/" && (cursor == 2 || pattern[cursor - 3] == "/") {
                        anchored = true
                        cursor += 1
                        result.append(.directories)
                    } else {
                        result.append(.deep)
                    }
                } else {
                    result.append(.star)
                }
            case "[":
                result += characterClass()
            case "{" where depth < 20:
                let start = cursor
                var alternatives = [sequence(depth: depth + 1)]
                while cursor < pattern.count && pattern[cursor] == "," {
                    cursor += 1
                    alternatives.append(sequence(depth: depth + 1))
                }
                if cursor < pattern.count && pattern[cursor] == "}" {
                    let body = String(pattern[start..<cursor])
                    cursor += 1
                    let parts = body.components(separatedBy: "..")
                    if alternatives.count > 1 {
                        result.append(.alternatives(alternatives))
                    } else if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a < b {
                        result.append(.number(a...b))
                    } else {
                        result += [.literal("{")] + alternatives[0] + [.literal("}")]
                    }
                } else {
                    // An unmatched opening brace is literal. Consume the already parsed input once.
                    result.append(.literal("{"))
                    for (i, branch) in alternatives.enumerated() {
                        if i > 0 { result.append(.literal(",")) }
                        result += branch
                    }
                }
            default:
                if c == "/" { anchored = true }
                result.append(.literal(c))
            }
        }
        return result
    }

    private mutating func characterClass() -> [Atom] {
        let start = cursor
        let inverted = cursor < pattern.count && pattern[cursor] == "!"
        var i = cursor + (inverted ? 1 : 0)
        var members = [(value: Character, escaped: Bool)]()
        while i < pattern.count && pattern[i] != "]" {
            let escaped = pattern[i] == "\\" && i + 1 < pattern.count
            if escaped { i += 1 }
            members.append((pattern[i], escaped))
            i += 1
        }
        guard i < pattern.count, !members.isEmpty else { return [.literal("[")] }
        cursor = i + 1
        if members.contains(where: { $0.value == "/" }) {
            return [.literal("[")] + pattern[start..<cursor].map(Atom.literal)
        }
        var literals = Set<Character>(), ranges = [ClosedRange<UInt32>]()
        i = 0
        while i < members.count {
            if i + 2 < members.count, members[i + 1].value == "-", !members[i + 1].escaped,
                let lower = members[i].value.asciiValue, let upper = members[i + 2].value.asciiValue, lower <= upper
            {
                ranges.append(UInt32(lower)...UInt32(upper))
                i += 3
            } else {
                literals.insert(members[i].value)
                i += 1
            }
        }
        return [.characters(literals, ranges, inverted: inverted)]
    }

    private static func match(_ atoms: [Atom], input: [Character], from start: Set<Int>) -> Set<Int> {
        var positions = start
        for atom in atoms {
            guard !positions.isEmpty, !Task.isCancelled else { return [] }
            var next = Set<Int>()
            switch atom {
            case .star, .deep, .directories:
                var reachable = false
                for i in 0...input.count {
                    if positions.contains(i) {
                        reachable = true
                        next.insert(i)
                    }
                    guard reachable, i < input.count else { continue }
                    switch atom {
                    case .star where input[i] == "/": reachable = false
                    case .directories where input[i] != "/": break
                    default: next.insert(i + 1)
                    }
                }
            case .alternatives(let choices):
                for choice in choices { next.formUnion(match(choice, input: input, from: positions)) }
            case .number(let range):
                for i in positions where i < input.count {
                    var end = input[i] == "-" ? i + 1 : i
                    while end < input.count, end - i < 21, input[end].isASCII && input[end].isNumber {
                        end += 1
                        let digits = String(input[i..<end])
                        if let number = Int(digits), String(number) == digits, range.contains(number) {
                            next.insert(end)
                        }
                    }
                }
            default:
                for i in positions where i < input.count {
                    let c = input[i]
                    switch atom {
                    case .literal(let expected) where c == expected: next.insert(i + 1)
                    case .any where c != "/": next.insert(i + 1)
                    case .characters(let chars, let ranges, let inverted) where c != "/":
                        let inRange =
                            c.asciiValue.map { value in ranges.contains { $0.contains(UInt32(value)) } } ?? false
                        if (inRange || chars.contains(c)) != inverted { next.insert(i + 1) }
                    default: break
                    }
                }
            }
            positions = next
        }
        return positions
    }
}
