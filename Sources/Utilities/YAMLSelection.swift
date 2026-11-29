// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Keep the original YAML spelling and comments. The parser checks both sides of an edit.
enum YAMLSelection {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Node: Equatable {
        let kind: yaml_event_type_t
        var anchor: Data?
        var tag: Data?
        var value: Data?
        var style: UInt32 = 0
    }
    private struct Layout {
        var scalarLines = [Int: Int]()
        var separators = [Int: Set<Int>]()
    }

    static func apply(_ source: String, format: Bool) throws -> String {
        let input = Data(source.utf8)
        guard input.count <= SizePolicy.standard.utilitySelection else { throw UtilityFailure.tooLarge }
        let original = try events(input, capture: format)
        guard format else { return "Valid YAML." }
        let layout = try layout(input)
        let result = try indent(input, layout: layout)
        guard result != input else { return source }
        guard try events(result, capture: true) == original else {
            throw Failure(message: "This selection could not be reformatted without changing its YAML content.")
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func parse<T>(_ data: Data, _ body: (inout yaml_parser_t) throws -> T) throws -> T {
        var parser = yaml_parser_t()
        guard yaml_parser_initialize(&parser) != 0 else { throw UtilityFailure.tooLarge }
        defer { yaml_parser_delete(&parser) }
        // LibYAML requires a non-null input pointer even for an empty stream.
        var empty: UInt8 = 0
        return try withUnsafePointer(to: &empty) { fallback in
            try data.withUnsafeBytes { bytes in
                yaml_parser_set_input_string(
                    &parser, bytes.bindMemory(to: UInt8.self).baseAddress ?? fallback, bytes.count)
                return try body(&parser)
            }
        }
    }
    private static func invalid(_ mark: yaml_mark_t, _ message: String) -> Failure {
        Failure(message: "Invalid YAML at line \(mark.line + 1), column \(mark.column + 1). " + message)
    }
    private static func problem(_ parser: yaml_parser_t) -> Failure {
        invalid(parser.problem_mark, parser.problem.map { String(cString: $0) } ?? "Check the indentation and syntax.")
    }
    private static func text(_ pointer: UnsafePointer<UInt8>?) -> Data? {
        guard let pointer else { return nil }
        let length = strlen(UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self))
        return Data(bytes: pointer, count: length)
    }
    private static func events(_ data: Data, capture: Bool) throws -> [Node] {
        try parse(data) { parser in
            var nodes = [Node](), anchors = Set<Data>(), count = 0, depth = 0
            while true {
                try Task.checkCancellation()
                var event = yaml_event_t()
                guard yaml_parser_parse(&parser, &event) != 0 else { throw problem(parser) }
                defer { yaml_event_delete(&event) }
                var node = Node(kind: event.type)
                count += 1
                guard count <= 250_000 else { throw Failure(message: "Select YAML with fewer than 250,000 events.") }
                switch event.type {
                case YAML_DOCUMENT_START_EVENT: anchors.removeAll(keepingCapacity: true)
                case YAML_SCALAR_EVENT:
                    let scalar = event.data.scalar
                    node.anchor = text(scalar.anchor)
                    if capture {
                        node.tag = text(scalar.tag)
                        node.value = Data(bytes: scalar.value, count: scalar.length)
                        node.style = scalar.style.rawValue
                    }
                case YAML_SEQUENCE_START_EVENT:
                    depth += 1
                    node.anchor = text(event.data.sequence_start.anchor)
                    node.tag = text(event.data.sequence_start.tag)
                    node.style = event.data.sequence_start.style.rawValue
                case YAML_MAPPING_START_EVENT:
                    depth += 1
                    node.anchor = text(event.data.mapping_start.anchor)
                    node.tag = text(event.data.mapping_start.tag)
                    node.style = event.data.mapping_start.style.rawValue
                case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT: depth -= 1
                case YAML_ALIAS_EVENT:
                    node.value = text(event.data.alias.anchor)
                    guard let name = node.value, anchors.contains(name) else {
                        throw invalid(event.start_mark, "The alias has no preceding anchor in this document.")
                    }
                case YAML_STREAM_END_EVENT: return nodes
                default: break
                }
                guard depth <= 128 else { throw Failure(message: "Select YAML with at most 128 nested collections.") }
                if let anchor = node.anchor { anchors.insert(anchor) }
                if capture { nodes.append(node) }
            }
        }
    }

    private static func layout(_ data: Data) throws -> Layout {
        try parse(data) { parser in
            var result = Layout(), flow = 0, count = 0
            while true {
                try Task.checkCancellation()
                var token = yaml_token_t()
                guard yaml_parser_scan(&parser, &token) != 0 else { throw problem(parser) }
                defer { yaml_token_delete(&token) }
                count += 1
                guard count <= 500_000 else { throw UtilityFailure.tooLarge }
                let start = token.start_mark, end = token.end_mark
                switch token.type {
                case YAML_FLOW_SEQUENCE_START_TOKEN, YAML_FLOW_MAPPING_START_TOKEN: flow += 1
                case YAML_FLOW_SEQUENCE_END_TOKEN, YAML_FLOW_MAPPING_END_TOKEN: flow -= 1
                case YAML_FLOW_ENTRY_TOKEN, YAML_VALUE_TOKEN:
                    if flow > 0 { result.separators[end.line, default: []].insert(end.column) }
                case YAML_SCALAR_TOKEN where start.line < end.line:
                    let limit = end.line + (end.column > 0 ? 1 : 0)
                    guard limit <= 250_000 else { throw UtilityFailure.tooLarge }
                    for line in (start.line + 1)..<limit { result.scalarLines[line] = start.line }
                case YAML_STREAM_END_TOKEN: return result
                default: break
                }
            }
        }
    }

    private static func indent(_ data: Data, layout: Layout) throws -> Data {
        let bytes = Array(data)
        var result = Data(), levels = [Int](), shifts = [Int](), start = 0
        while start < bytes.count {
            try Task.checkCancellation()
            let line = shifts.count
            guard line < 250_000 else { throw UtilityFailure.tooLarge }
            var end = start
            while end < bytes.count && bytes[end] != 10 && bytes[end] != 13 { end += 1 }
            var first = start
            while first < end && bytes[first] == 32 { first += 1 }
            let old = first - start
            var width = old
            if let header = layout.scalarLines[line] {
                if old > 0 { width = max(0, old + shifts[header]) }
            } else if first < end {
                if bytes[first] == 35 {
                    if let index = levels.lastIndex(of: old) { width = index * 2 }
                } else {
                    while let top = levels.last, top > old { levels.removeLast() }
                    if levels.last != old { levels.append(old) }
                    width = (levels.count - 1) * 2
                }
            }
            shifts.append(width - old)
            var after = end
            if after < bytes.count {
                after += 1
                if bytes[end] == 13 && after < bytes.count && bytes[after] == 10 { after += 1 }
            }
            let separators = layout.separators[line] ?? []
            guard width + after - first + separators.count <= SizePolicy.standard.utilitySelection - result.count else {
                throw UtilityFailure.tooLarge
            }
            result.append(contentsOf: repeatElement(UInt8(32), count: width))
            if separators.isEmpty {
                result.append(contentsOf: bytes[first..<after])
            } else {
                var column = old
                for byte in bytes[first..<end] {
                    if byte & 0xc0 != 0x80 {
                        if separators.contains(column) && ![9, 32, 93, 125, 44].contains(byte) { result.append(32) }
                        column += 1
                    }
                    result.append(byte)
                }
                result.append(contentsOf: bytes[end..<after])
            }
            start = after
        }
        return result
    }
}
