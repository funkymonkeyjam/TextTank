// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

/// A file is the unit of review. The caller supplies every hit for that file
/// and revalidates the saved rename and source snapshot before applying edits.
nonisolated struct RepairPlan: Sendable {
    struct Change: Sendable {
        let range: Range<Int>
        let before: String
        let after: String
    }
    let hit: ReferenceSearch.Hit
    let edits: [Change]

    private static func path(_ url: URL) -> String { FileResidency.noFollowPath(url.path) }

    static func make(_ hits: [ReferenceSearch.Hit], from old: URL, to file: URL) -> RepairPlan? {
        guard let first = hits.first, hits.count <= ReferenceSearch.maximumHits, old.isFileURL, file.isFileURL,
            [old, file].allSatisfy({ ($0.host ?? "").isEmpty && $0.query == nil && $0.fragment == nil }),
            path(old.deletingLastPathComponent()).utf8.elementsEqual(path(file.deletingLastPathComponent()).utf8),
            !path(old).utf8.elementsEqual(path(file).utf8),
            !path(first.file).utf8.elementsEqual(path(file).utf8),
            !path(first.file).utf8.elementsEqual(path(old).utf8)
        else { return nil }

        // Keep the original path prefix, including its spelling of percent
        // escapes. Only the new leaf needs encoding. ASCII also works in legacy files.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let name = file.lastPathComponent.addingPercentEncoding(withAllowedCharacters: allowed),
            !name.isEmpty, name.utf8.count < 2048
        else { return nil }
        var seen = [Range<Int>: String]()
        var edits = [Change]()
        var remaining = 256 * 1024
        for hit in hits {
            let link = hit.link
            guard !Task.isCancelled, hit.root == first.root, hit.source.identity == first.source.identity,
                hit.source.digest == first.source.digest, hit.digest == first.digest, hit.live == first.live,
                hit.format == first.format, path(hit.file).utf8.elementsEqual(path(first.file).utf8),
                link.repairable, link.destination.lowerBound >= 0,
                link.destination.upperBound <= SizePolicy.standard.functionNavigation,
                link.destination.count == link.address.utf8.count,
                let match = ReferenceSearch.resolve(link.address, from: hit.file, root: hit.root.url),
                !match.ambiguous, path(match.file).utf8.elementsEqual(path(old).utf8)
            else { return nil }

            // Multiple uses of one reference definition request just one edit.
            if let prior = seen[link.destination] {
                guard prior.utf8.elementsEqual(link.address.utf8) else { return nil }
                continue
            }
            seen[link.destination] = link.address
            let bytes = link.address.utf8
            let raw = bytes.prefix { $0 != 35 }
            let before = String(decoding: raw, as: UTF8.self)
            let leaf = raw.lastIndex(of: 47).map { raw.index(after: $0) } ?? raw.startIndex
            let prefix = raw[..<leaf]
            let after = String(decoding: prefix, as: UTF8.self) + name
            let suffix = String(decoding: bytes.dropFirst(raw.count), as: UTF8.self)
            let proposed = after + suffix
            guard proposed.utf8.count < 2048, after.utf8.count <= remaining,
                let resolved = ReferenceSearch.resolve(proposed, from: hit.file, root: hit.root.url),
                path(resolved.file).utf8.elementsEqual(path(file).utf8),
                (try? FileCodec.encode(after, format: hit.format)) != nil
            else { return nil }
            remaining -= after.utf8.count
            let start = link.destination.lowerBound
            edits.append(Change(range: start..<(start + raw.count), before: before, after: after))
        }
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }
        guard zip(edits, edits.dropFirst()).allSatisfy({ $0.range.upperBound <= $1.range.lowerBound }) else {
            return nil
        }
        return Self(hit: first, edits: edits)
    }
}
