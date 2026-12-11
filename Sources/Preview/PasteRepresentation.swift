// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore
import UniformTypeIdentifiers

/// Converts an already captured pasteboard representation. No document importer or renderer is involved.
enum PasteRepresentation: CaseIterable, Sendable {
    case plainText, richText, html, url, table

    static let maximumBytes = 256 * 1024

    var pasteboardTypes: [NSPasteboard.PasteboardType] {
        switch self {
        case .plainText: return [.string, .init(UTType.utf16ExternalPlainText.identifier)]
        case .richText: return [.rtf]
        case .html: return [.html]
        case .url: return [.URL]
        case .table: return [.tabularText]
        }
    }

    nonisolated func convert(_ data: Data, newline: String) -> String? {
        guard !data.isEmpty, data.count <= Self.maximumBytes, !Task.isCancelled else { return nil }
        let text: String?
        switch self {
        case .plainText:
            text = Self.plainText(data)
        case .richText:
            var reader = ClipboardRTF(bytes: Array(data))
            text = reader.text()
        case .html:
            text = AutomationHTMLText.plainText(from: data)
        case .url:
            text = Self.plainText(data).flatMap(MarkdownWebLinkPaste.webURL)
        case .table:
            guard let source = Self.plainText(data), ["\n", "\r", "\r\n"].contains(newline) else { return nil }
            var limits = PreviewLimits.standard
            limits.maxSourceBytes = Self.maximumBytes
            limits.maxOutputBytes = Self.maximumBytes
            limits.delimitedMaxRows = 2_048
            limits.delimitedMaxColumns = 128
            limits.markdownMaxTableCells = 32_768
            text = DelimitedTable.markdownTable(from: source, newline: newline, limits: limits)
        }
        guard let text, !text.isEmpty, !text.utf8.contains(0), text.utf8.count <= Self.maximumBytes,
            !Task.isCancelled
        else { return nil }
        return text
    }

    private static func plainText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return (try? FileCodec.decode(data))?.text
        }
        return data.withUnsafeBytes(FileCodec.decodeUTF8Content)
    }
}

/// Extracts text from clipboard RTF. Styles and known metadata are discarded. Unsupported text
/// controls and binary payloads fail conversion instead of being sent to a document importer.
private struct ClipboardRTF {
    private struct Scope {
        var ignored = false
        var hidden = false
        var fallbackLength = 1
    }

    private let bytes: [UInt8]
    private var scopes: [Scope] = []
    private var output: [UInt16] = []
    private var offset = 0
    private var fallback = 0
    private var sawHeader = false
    private var nonWesternCodePage = false
    private var usedLegacyBytes = false

    init(bytes: [UInt8]) { self.bytes = bytes }

    private static let nonTextDestinations: Set<String> = [
        "annotation", "author", "colortbl", "filetbl", "fldinst", "fonttbl", "footer", "footerf", "footerl",
        "footerr", "footnote", "generator", "header", "headerf", "headerl", "headerr", "info", "listoverridetable",
        "listtable", "object", "pict", "revtbl", "shp", "stylesheet", "themedata", "NeXTGraphic"
    ]
    private static let formatting: Set<String> = [
        "CocoaLigature", "adjusright", "ansi", "b", "cb", "cbpat", "cf", "chcbpat", "chshdng", "cocoaplatform",
        "cocoartf",
        "cocoatextscaling", "deff", "deflang", "deflangfe", "deftab", "dn", "f", "fi", "field", "fldrslt", "fs",
        "expnd", "expndtw", "highlight", "i", "intbl", "itap", "keep", "keepn", "kerning", "lang", "langfe", "li",
        "listtext", "ltrch", "ltrpar",
        "margb", "margl", "margr", "margt", "noproof", "nosupersub", "paperh", "paperw", "pararsid", "pard",
        "pardeftab", "pardirnatural", "partightenfactor", "qc", "qj", "ql", "qr", "ri", "rtlch", "rtlpar", "sa", "sb",
        "scaps", "shad", "sl", "slmult", "strike", "sub", "super", "tx", "ul", "ulnone", "uldb", "uld",
        "up", "viewh", "viewkind", "viewscale", "vieww", "widowctrl"
    ]
    private static let characters: [String: UInt16] = [
        "bullet": 0x2022, "cell": 0x09, "emdash": 0x2014, "emspace": 0x2003, "endash": 0x2013,
        "enspace": 0x2002, "ldblquote": 0x201C, "line": 0x0A, "lquote": 0x2018, "par": 0x0A,
        "ltrmark": 0x200E, "qmspace": 0x2005, "rdblquote": 0x201D, "row": 0x0A, "rquote": 0x2019,
        "rtlmark": 0x200F, "tab": 0x09, "zwj": 0x200D, "zwnj": 0x200C
    ]
    private static let windows1252: [UInt16?] = (0x80...0xFF).map { byte in
        (try? FileCodec.decode(Data([UInt8(byte)]), encoding: .windows1252))?.text.utf16.first
    }

    mutating func text() -> String? {
        guard bytes.starts(with: [0x7B, 0x5C, 0x72, 0x74, 0x66, 0x31]) else { return nil }
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            switch byte {
            case 0x7B:
                guard scopes.count < 64 else { return nil }
                scopes.append(scopes.last ?? Scope())
                fallback = 0
            case 0x7D:
                guard !scopes.isEmpty else { return nil }
                scopes.removeLast()
                fallback = 0
                if scopes.isEmpty {
                    guard sawHeader, bytes[offset...].allSatisfy({ [9, 10, 13, 32].contains($0) }),
                        !usedLegacyBytes || !nonWesternCodePage
                    else { return nil }
                    let result = String(decoding: output, as: UTF16.self)
                    return result.utf16.elementsEqual(output) ? result : nil
                }
            case 0x5C:
                guard control() else { return nil }
            case 0x0A, 0x0D:
                break // Physical RTF source line breaks aren't text.
            default:
                guard appendLegacy(byte) else { return nil }
            }
        }
        return nil // No closing group.
    }

    private mutating func control() -> Bool {
        guard offset < bytes.count, let scope = scopes.indices.last else { return false }
        let start = offset
        let symbol = bytes[offset]
        offset += 1
        if !Self.isLetter(symbol) {
            if symbol == 0x27 {
                guard offset + 2 <= bytes.count, PreviewByte.isHexDigit(bytes[offset]),
                    PreviewByte.isHexDigit(bytes[offset + 1]),
                    let byte = UInt8(String(decoding: bytes[offset..<(offset + 2)], as: UTF8.self), radix: 16)
                else { return false }
                offset += 2
                return appendLegacy(byte)
            }
            if symbol == 0x0D, offset < bytes.count, bytes[offset] == 0x0A { offset += 1 }
            if skipFallback() { return true }
            switch symbol {
            case 0x2A: scopes[scope].ignored = true // An ignorable destination.
            case 0x5C, 0x7B, 0x7D: append(UInt16(symbol)) // Literal backslash or brace.
            case 0x7E: append(0x00A0) // Nonbreaking space.
            case 0x5F: append(0x2011) // Nonbreaking hyphen.
            case 0x2D: append(0x00AD) // Optional hyphen.
            case 0x0A, 0x0D: append(0x0A) // Backslash followed by a source line break.
            default: return scopes[scope].ignored
            }
            return true
        }
        while offset < bytes.count, Self.isLetter(bytes[offset]) { offset += 1 }
        guard offset - start <= 64 else { return false }
        let word = String(decoding: bytes[start..<offset], as: UTF8.self)
        let argumentStart = offset
        if offset + 1 < bytes.count, bytes[offset] == 0x2D, (48...57).contains(bytes[offset + 1]) { offset += 1 }
        while offset < bytes.count, (48...57).contains(bytes[offset]) { offset += 1 }
        guard offset - argumentStart <= 10 else { return false }
        let argument = Int(String(decoding: bytes[argumentStart..<offset], as: UTF8.self))
        if offset < bytes.count, bytes[offset] == 0x20 { offset += 1 }
        if !sawHeader {
            sawHeader = word == "rtf" && argument == 1 && scope == 0
            return sawHeader
        }
        if word == "bin" { return false }
        if skipFallback() { return true }
        if word == "cpg" || word == "ansicpg" {
            if argument != 1252 { nonWesternCodePage = true }
            return true
        }
        if word == "fcharset" {
            if argument != 0 && argument != 1 { nonWesternCodePage = true }
            return true
        }
        if scopes[scope].ignored { return true }
        if Self.nonTextDestinations.contains(word) {
            scopes[scope].ignored = true
            return true
        }
        if let character = Self.characters[word] {
            append(character)
            return true
        }
        switch word {
        case "u":
            guard let argument, (-32_768...65_535).contains(argument) else { return false }
            // AppKit emits unsigned UTF-16 values. Other writers use the signed RTF form.
            append(UInt16(truncatingIfNeeded: argument))
            fallback = scopes[scope].fallbackLength
        case "uc":
            guard let argument, (0...16).contains(argument) else { return false }
            scopes[scope].fallbackLength = argument
        case "v":
            scopes[scope].hidden = argument != 0
        case "plain":
            scopes[scope].hidden = false
        case "mac", "pc", "pca":
            nonWesternCodePage = true
        default:
            return Self.formatting.contains(word)
        }
        return true
    }

    private mutating func skipFallback() -> Bool {
        guard fallback > 0 else { return false }
        fallback -= 1
        return true
    }

    private mutating func appendLegacy(_ byte: UInt8) -> Bool {
        if skipFallback() { return true }
        if scopes.last?.ignored == true || scopes.last?.hidden == true { return true }
        if byte < 0x80 {
            append(UInt16(byte))
        } else {
            guard let value = Self.windows1252[Int(byte) - 0x80] else { return false }
            usedLegacyBytes = true
            append(value)
        }
        return true
    }

    private mutating func append(_ word: UInt16) {
        guard let scope = scopes.last, !scope.ignored, !scope.hidden else { return }
        output.append(word)
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
}
