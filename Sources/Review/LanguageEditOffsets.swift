// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Map every requested endpoint in one pass over an already validated, immutable UTF-8 snapshot.
package struct LanguageEditPosition: Hashable, Comparable, Sendable {
    package let line: Int
    package let character: Int
    package init?(line: Int, character: Int) {
        guard line >= 0, line <= Int32.max, character >= 0, character <= Int32.max else { return nil }
        self.line = line
        self.character = character
    }
    package static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.line, lhs.character) < (rhs.line, rhs.character)
    }
    package static func offsets(for positions: Set<Self>, in snapshot: TextSnapshot) throws -> [Self: Int] {
        let ordered = positions.sorted()
        var result: [Self: Int] = [:]
        try snapshot.bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var line = 0, column = 0, index = 0
            for target in ordered {
                while (line, column) < (target.line, target.character) {
                    guard index < bytes.count else { throw ReviewRejection.invalidRange }
                    let lead = bytes[index]
                    if lead == 10 || lead == 13 {
                        index += 1
                        if lead == 13, index < bytes.count, bytes[index] == 10 { index += 1 }
                        line += 1
                        column = 0
                    } else {
                        let width: Int
                        switch lead {
                        case 0..<0x80: width = 1
                        case 0xC2..<0xE0: width = 2
                        case 0xE0..<0xF0: width = 3
                        case 0xF0...0xF4: width = 4
                        default: throw ReviewRejection.invalidText
                        }
                        index += width
                        column += width == 4 ? 2 : 1
                    }
                }
                guard line == target.line, column == target.character else { throw ReviewRejection.invalidRange }
                result[target] = index
            }
        }
        return result
    }
}
