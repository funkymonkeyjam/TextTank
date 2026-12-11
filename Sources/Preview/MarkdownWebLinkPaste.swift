// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

enum MarkdownWebLinkPaste {
    static let maximumLabelBytes = 2047
    // Leave room for the closing delimiter within the Markdown renderer's 2 KiB link part.
    private static let maximumURLBytes = 2047
    private static let urlName = NSPasteboard.PasteboardType("public.url-name")

    @MainActor static func markup(from board: NSPasteboard, label: String) -> String? {
        let generation = board.changeCount
        guard isSingleLineLabel(label), let items = board.pasteboardItems, items.count == 1, let item = items.first
        else { return nil }
        let hasTypedURL = item.types.contains(.URL)
        guard let raw = string(item, type: hasTypedURL ? .URL : .string, maxBytes: maximumURLBytes),
            let url = webURL(raw), board.changeCount == generation
        else { return nil }
        // Only the typed URL's own item can supply its title.
        let needsTitle = label.trimmingCharacters(in: .whitespaces).isEmpty
        let title = hasTypedURL && needsTitle ? string(item, type: urlName, maxBytes: maximumLabelBytes) : nil
        guard board.changeCount == generation else { return nil }
        return link(url: url, title: title, label: label)
    }

    @MainActor private static func string(
        _ item: NSPasteboardItem, type: NSPasteboard.PasteboardType, maxBytes: Int
    ) -> String? {
        guard let bytes = item.data(forType: type), bytes.count <= maxBytes else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func markup(url rawURL: String, title: String?, label: String) -> String? {
        guard let url = webURL(rawURL), isSingleLineLabel(label) else { return nil }
        return link(url: url, title: title, label: label)
    }

    private static func link(url: String, title: String?, label: String) -> String? {
        let suppliedTitle = title.flatMap {
            isSingleLineLabel($0)
                && !$0.unicodeScalars.contains(where: {
                    (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
                }) ? $0.trimmingCharacters(in: .whitespaces) : nil
        }
        let fallback = suppliedTitle.flatMap { $0.isEmpty ? nil : $0 } ?? url
        let caption = label.trimmingCharacters(in: .whitespaces).isEmpty ? fallback : label
        var escapedLabel = ""
        for scalar in caption.unicodeScalars {
            if "\\[]`*_!<>&~|".unicodeScalars.contains(scalar) { escapedLabel.append("\\") }
            escapedLabel.unicodeScalars.append(scalar)
        }
        let escapedURL = markdownDestination(url)
        guard escapedURL.utf8.count <= maximumURLBytes, escapedLabel.utf8.count <= maximumLabelBytes * 2 else {
            return nil
        }
        let destination = url.contains("(") || url.contains(")") ? "<\(escapedURL)>" : escapedURL
        return "[\(escapedLabel)](\(destination))"
    }

    private static func isSingleLineLabel(_ label: String) -> Bool {
        guard label.utf8.prefix(maximumLabelBytes + 1).count <= maximumLabelBytes else { return false }
        return !label.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
    }

    static func webURL(_ raw: String) -> String? {
        guard raw.utf8.prefix(maximumURLBytes + 1).count <= maximumURLBytes,
            !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        let bytes = Array(value.utf8)
        guard !value.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
            validURLBytes(bytes),
            let parts = URLComponents(string: value, encodingInvalidCharacters: bytes.contains { $0 >= 0x80 }),
            let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
            value.dropFirst(scheme.count).hasPrefix("://"),
            parts.user == nil, parts.password == nil,
            let url = parts.url?.absoluteString
        else { return nil }
        // Inspect the serialized authority so Foundation's IDNA conversion is checked
        // in the same form that will be inserted.
        let authorityBytes = url.utf8.dropFirst(scheme.utf8.count + 3).prefix { ![47, 63, 35].contains($0) }
        let authority = String(decoding: authorityBytes, as: UTF8.self)
        let hostEnd: String.Index
        if authority.hasPrefix("[") {
            guard let bracket = authority.firstIndex(of: "]") else { return nil }
            hostEnd = authority.index(after: bracket)
        } else {
            hostEnd = authority.firstIndex(of: ":") ?? authority.endIndex
        }
        guard let host = authority[..<hostEnd].removingPercentEncoding, validHost(host) else { return nil }
        if hostEnd != authority.endIndex {
            guard authority[hostEnd] == ":", let port = parts.port, (0...65535).contains(port) else { return nil }
        }
        return url
    }

    private static func validHost(_ host: String) -> Bool {
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            return String(host.dropFirst().dropLast()).withCString { inet_pton(AF_INET6, $0, &address) } == 1
        }
        let name: Substring = host.hasSuffix(".") ? host.dropLast() : host[...]
        return !name.isEmpty
            && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty
                    && label.utf8.allSatisfy {
                        PreviewByte.isAlphanumeric($0) || $0 == PreviewByte.minus || $0 == PreviewByte.underscore
                    }
            }
    }

    private static func validURLBytes(_ bytes: [UInt8]) -> Bool {
        let punctuation = Set("-._~:/?#[]@!$&'()*+,;=".utf8)
        var position = 0
        while position < bytes.count {
            let byte = bytes[position]
            if byte == UInt8(ascii: "%") {
                guard position + 2 < bytes.count,
                    PreviewByte.isHexDigit(bytes[position + 1]), PreviewByte.isHexDigit(bytes[position + 2]),
                    let decoded = UInt8(
                        String(decoding: bytes[(position + 1)...(position + 2)], as: UTF8.self), radix: 16),
                    decoded >= 0x20, decoded != 0x7f
                else { return false }
                position += 3
            } else {
                guard byte >= 0x80 || PreviewByte.isAlphanumeric(byte) || punctuation.contains(byte) else {
                    return false
                }
                position += 1
            }
        }
        return true
    }

    private static func markdownDestination(_ url: String) -> String {
        let bytes = Array(url.utf8)
        var escaped: [UInt8] = []
        for index in bytes.indices {
            // CommonMark can interpret a literal query string such as &amp; as an entity.
            if bytes[index] == PreviewByte.ampersand, HTMLText.entityLength(in: bytes, at: index) != nil {
                escaped.append(PreviewByte.backslash)
            }
            escaped.append(bytes[index])
        }
        return String(decoding: escaped, as: UTF8.self)
    }
}
