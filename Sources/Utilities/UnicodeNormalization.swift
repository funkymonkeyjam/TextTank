// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

package enum UnicodeNormalization: String, CaseIterable, Sendable {
    case nfc = "NFC", nfd = "NFD", nfkc = "NFKC", nfkd = "NFKD"

    private func normalized(_ text: String) -> String {
        switch self {
        case .nfc: return text.precomposedStringWithCanonicalMapping
        case .nfd: return text.decomposedStringWithCanonicalMapping
        case .nfkc:
            // Compatibility decomposition can introduce new pairs that compose together.
            return text.decomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping
        case .nfkd: return text.decomposedStringWithCompatibilityMapping
        }
    }

    package struct Change: Sendable {
        package let before: String
        package let after: String
        package let prefix: String
        package let suffix: String
        package fileprivate(set) var count: Int
    }

    package struct Preview: Sendable {
        package let output: String
        package let changes: [Change]
        package var count: Int { changes.reduce(0) { $0 + $1.count } }
    }

    /// Compare exact UTF-8 because Swift considers canonically equivalent strings equal.
    /// Match against the whole normalized result, including changes spanning multiple input characters.
    package func preview(_ input: String) throws -> Preview {
        let output = normalized(input)
        if input.utf8.elementsEqual(output.utf8) { return Preview(output: input, changes: []) }
        var changes: [Change] = []
        var indexes: [Data: Int] = [:]
        var remaining = output.utf8[...]
        var start = input.startIndex
        while start < input.endIndex {
            try Task.checkCancellation()
            var end = input.index(after: start)
            let original = input[start..<end].utf8
            if remaining.starts(with: original) {
                remaining = remaining.dropFirst(original.count)
                start = end
                continue
            }
            var replacement = normalized(String(input[start..<end]))
            while !remaining.starts(with: replacement.utf8) {
                try Task.checkCancellation()
                guard end < input.endIndex, input[start..<end].utf8.count < 4096 else {
                    throw WorkspaceError.invalid("The changes could not be previewed. Select a smaller passage.")
                }
                end = input.index(after: end)
                replacement = normalized(String(input[start..<end]))
            }
            let key = Data(input[start..<end].utf8)
            if let index = indexes[key] {
                changes[index].count += 1
            } else {
                guard changes.count < 4096 else {
                    throw WorkspaceError.invalid("More than 4,096 distinct changes. Select a smaller passage.")
                }
                indexes[key] = changes.count
                changes.append(
                    Change(
                        before: String(input[start..<end]), after: replacement,
                        prefix: String(input[..<start].suffix(22)), suffix: String(input[end...].prefix(22)), count: 1))
            }
            remaining = remaining.dropFirst(replacement.utf8.count)
            start = end
        }
        guard remaining.isEmpty else { throw WorkspaceError.invalid("The changes could not be previewed.") }
        return Preview(output: output, changes: changes)
    }
}
