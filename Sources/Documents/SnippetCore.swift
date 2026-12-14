// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package struct SnippetIssue: LocalizedError {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package struct SavedSnippet: Codable, Equatable, Identifiable, Sendable {
    package var id: UUID
    package var name: String
    package var body: String
    package init(id: UUID = UUID(), name: String, body: String) {
        self.id = id
        self.name = name
        self.body = body
    }
}

package struct SnippetLibrary: VersionedLibrary, Sendable {
    package var version = 1
    package var snippets: [SavedSnippet] = []
    package init() {}
    package static let maximumBytes = 1024 * 1024
    package static let libraryContext = "Saved snippets"
    package static var librarySizeError: Error {
        SnippetIssue("The snippets exceed 1 MB. Shorten or remove a snippet.")
    }
    package func validate() throws {
        guard version == 1, snippets.count <= 256, Set(snippets.map(\.id)).count == snippets.count else {
            throw SnippetIssue("The snippet list could not be read. Check its version and entries.")
        }
        for snippet in snippets {
            guard !snippet.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                snippet.name.utf8.count <= 128, !snippet.name.contains(where: { $0.isNewline })
            else {
                throw SnippetIssue("Give each snippet a short name on one line.")
            }
            _ = try SnippetExpansion(snippet.body)
        }
    }
}

package struct SnippetStop {
    package let number: Int
    package var range: NSRange
}

package struct SnippetExpansion {
    package let text: String
    package let stops: [SnippetStop]

    package init(_ body: String) throws {
        guard !body.isEmpty, body.utf8.count <= 65536 else { throw SnippetIssue("Enter snippet text of up to 64 KB.") }
        let input = Array(body.utf8)
        var parts: [(number: Int?, bytes: [UInt8])] = [], literal: [UInt8] = []
        var defaults: [Int: [UInt8]] = [:], hasEnd = false, count = 0, index = 0
        func digit(_ index: Int) -> Bool { index < input.count && (48...57).contains(input[index]) }
        func syntax() -> SnippetIssue { SnippetIssue("Use $1 or ${1:text} for a field and $0 for the final position.") }
        while index < input.count {
            let byte = input[index]
            index += 1
            if byte == 92, index < input.count, [36, 92, 125].contains(input[index]) {
                literal.append(input[index])
                index += 1
                continue
            }
            let braced = byte == 36 && index < input.count && input[index] == 123 && digit(index + 1)
            guard byte == 36 && (braced || digit(index)) else {
                literal.append(byte)
                continue
            }
            if !literal.isEmpty {
                parts.append((nil, literal))
                literal = []
            }
            if braced { index += 1 }
            var number = 0
            while digit(index) {
                number = number * 10 + Int(input[index] - 48)
                guard number <= 99 else { throw syntax() }
                index += 1
            }
            var value: [UInt8] = []
            if braced {
                if index < input.count && input[index] == 58 {
                    index += 1
                    while index < input.count && input[index] != 125 {
                        if input[index] == 92, index + 1 < input.count, [36, 92, 125].contains(input[index + 1]) {
                            index += 1
                        }
                        value.append(input[index])
                        index += 1
                    }
                }
                guard index < input.count && input[index] == 125 else { throw syntax() }
                index += 1
            }
            count += 1
            guard count <= 128 else { throw SnippetIssue("Use up to 128 fields per snippet.") }
            if number == 0 {
                guard !hasEnd && value.isEmpty else { throw syntax() }
                hasEnd = true
            } else if !value.isEmpty {
                guard defaults[number] == nil || defaults[number] == value else {
                    throw SnippetIssue("Give repeated fields with the same number the same starting text.")
                }
                defaults[number] = value
            }
            parts.append((number, []))
        }
        parts.append((nil, literal))
        var output: [UInt8] = [], fields: [SnippetStop] = []
        for (number, bytes) in parts {
            if let number {
                let value = defaults[number] ?? []
                fields.append(SnippetStop(number: number, range: NSRange(location: output.count, length: value.count)))
                output += value
            } else {
                output += bytes
            }
            guard output.count <= 65536 else {
                throw SnippetIssue("The expanded snippet exceeds 64 KB. Shorten a repeated field.")
            }
        }
        if !hasEnd { fields.append(SnippetStop(number: 0, range: NSRange(location: output.count, length: 0))) }
        text = String(decoding: output, as: UTF8.self)
        stops = fields
    }
}
