// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import libxml2

extension EditorTransform {
    static func horizontalSpace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\u{a0}"
    }

    static func paragraphBoundary(_ line: Substring) -> Bool {
        let content = line.drop(while: horizontalSpace)
        guard let first = content.first else { return true }
        if "#>|•".contains(first) || content.hasPrefix("```") { return true }
        let tail = content.drop(while: { $0.isNumber })
        let markers = tail.startIndex == content.startIndex ? "-*+" : ".)"
        guard let marker = tail.first, markers.contains(marker) else { return false }
        return tail.dropFirst().first.map(horizontalSpace) ?? true
    }

    // Remove PDF extraction artifacts without removing the joiners used by emoji and scripts.
    static func cleanPDF(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        var space = false
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\u{00AD}", "\u{200B}", "\u{2060}", "\u{FEFF}": continue
            case "\r", "\n":
                space = false
                output.append(scalar)
            default:
                if scalar.properties.generalCategory == .spaceSeparator {
                    space = true
                } else {
                    if space && !output.isEmpty && output.last != "\n" && output.last != "\r" { output.append(" ") }
                    space = false
                    output.append(scalar)
                }
            }
        }
        return String(output)
    }

    static func capitalizeLines(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        var atStart = true
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" {
                atStart = true
            } else if atStart && scalar.properties.isAlphabetic {
                atStart = false
                if scalar.properties.isLowercase {
                    output.append(contentsOf: scalar.properties.titlecaseMapping.unicodeScalars)
                    continue
                }
            }
            output.append(scalar)
        }
        return String(output)
    }

    // Columns are zero-based Scintilla columns. A selection can start between two tab stops.
    func convertTabs(_ text: String, width: Int, column: Int, inIndentation: Bool) -> String {
        var column = column, leading = inIndentation, spaces = 0
        var result = String.UnicodeScalarView()
        let width = max(1, width)
        func flushSpaces() {
            for _ in 0..<spaces { result.append(" ") }
            spaces = 0
        }
        for scalar in text.unicodeScalars {
            if scalar == " " && (self == .spacesToTabs || (self == .indentationToTabs && leading)) {
                spaces += 1
                column += 1
                if column.isMultiple(of: width) {
                    result.append(spaces == 1 ? " " : "\t")
                    spaces = 0
                }
                continue
            }
            flushSpaces()
            switch scalar {
            case "\r", "\n":
                column = 0
                leading = true
            case "\t":
                let count = width - column % width
                column += count
                if self == .tabsToSpaces {
                    for _ in 0..<count { result.append(" ") }
                    continue
                }
            default:
                if scalar != " " { leading = false }
                column += 1
            }
            result.append(scalar)
        }
        flushSpaces()
        return String(result)
    }

    static func encodeHTML(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            case "\u{A0}": result += "&nbsp;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    // Only decode terminated references. Never parse markup or recursively decode the result.
    static func decodeHTML(_ text: String) -> String {
        let bytes = text.utf8
        var output = "", start = bytes.startIndex
        for amp in bytes.indices where bytes[amp] == 38 {
            let body = bytes[bytes.index(after: amp)...].prefix(33).prefix { $0 != 59 && $0 != 38 }
            guard !body.isEmpty, body.endIndex < bytes.endIndex, bytes[body.endIndex] == 59,
                let scalar = entityValue(String(decoding: body, as: UTF8.self))
            else { continue }
            output += String(decoding: bytes[start..<amp], as: UTF8.self)
            output.unicodeScalars.append(scalar)
            start = bytes.index(after: body.endIndex)
        }
        output += String(decoding: bytes[start...], as: UTF8.self)
        return output
    }

    private static func entityValue(_ name: String) -> Unicode.Scalar? {
        if name.first == "#" {
            let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
            let digits = name.dropFirst(hex ? 2 : 1)
            guard digits.first != "+", let value = UInt32(digits, radix: hex ? 16 : 10), value != 0 else { return nil }
            return Unicode.Scalar(value)
        }
        guard name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }),
            let entity = htmlEntityLookup(name)
        else { return nil }
        return Unicode.Scalar(entity.pointee.value)
    }
}

/// Compare signed decimal keys exactly, including integers longer than a floating-point mantissa.
struct NumericLineKey: Comparable {
    let negative: Bool
    let integer: Substring
    let fraction: Substring

    init?(_ line: Substring) {
        var value = line.drop(while: { $0 == " " || $0 == "\t" }).prefix { $0 != " " && $0 != "\t" }
        let minus = value.first == "-"
        if minus || value.first == "+" { value = value.dropFirst() }
        guard !value.isEmpty, value != "." else { return nil }
        let whole = value.prefix { $0 != "." }
        let decimal = value.dropFirst(whole.count + 1)
        guard whole.utf8.allSatisfy({ (48...57).contains($0) }), decimal.utf8.allSatisfy({ (48...57).contains($0) })
        else { return nil }
        integer = whole.drop(while: { $0 == "0" })
        var end = decimal.endIndex
        while end > decimal.startIndex && decimal[decimal.index(before: end)] == "0" {
            end = decimal.index(before: end)
        }
        fraction = decimal[..<end]
        negative = minus && (!integer.isEmpty || !fraction.isEmpty)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.negative != rhs.negative { return lhs.negative }
        let (a, b) = lhs.negative ? (rhs, lhs) : (lhs, rhs)
        if a.integer.utf8.count != b.integer.utf8.count { return a.integer.utf8.count < b.integer.utf8.count }
        if a.integer != b.integer { return a.integer < b.integer }
        return a.fraction < b.fraction
    }
}
