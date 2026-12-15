// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

extension CompareProjection {
    /// Render only requested rows. The spans are already line-validated by CompareProjection.
    /// Keep excerpts out of the separately reviewed, location-only Share summary.
    func summaryText(at index: Int) -> String {
        guard changes.blocks.indices.contains(index) else { return "" }
        let block = changes.blocks[index]
        let before = summarySample(block.original, in: original)
        let after = summarySample(block.modified, in: modified)
        let description: String
        switch block.kind {
        case .insert:
            description = String(format: Strings.text("comparison.summary.added", "Added %@."), after)
        case .delete:
            description = String(format: Strings.text("comparison.summary.removed", "Removed %@."), before)
        case .modify where before == after:
            description = Strings.text(
                "comparison.summary.similar",
                "Replaced text. The excerpts look the same. Check both lines for the difference.")
        case .modify:
            description = String(
                format: Strings.text("comparison.summary.replaced", "Replaced %@ with %@."), before, after)
        }
        return [
            description, lineDescription(block.original, side: .original, compact: true),
            lineDescription(block.modified, side: .modified, compact: true)
        ].joined(separator: " ")
    }

    private func summarySample(_ span: ReviewByteRange, in snapshot: TextSnapshot) -> String {
        guard span.lower < span.upper else { return "" }
        // Avoid decoding a whole line or scanning an unbounded combining sequence.
        let bytes = snapshot.bytes
        var end = min(span.upper, span.lower + 64)
        while end < span.upper && bytes[end] & 0xc0 == 0x80 { end -= 1 }
        let prefix = String(decoding: bytes[span.lower..<end], as: UTF8.self)
        var result = ""
        var omitted = end < span.upper
        func escaped(_ scalar: Unicode.Scalar) -> String {
            let piece: String
            switch scalar {
            case "\u{200D}": piece = String(scalar)
            case "\n": piece = "\\n"
            case "\r": piece = "\\r"
            case "\t": piece = "\\t"
            case "\\": piece = "\\\\"
            case "“", "”": piece = "\\" + String(scalar)
            default:
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator:
                    piece = String(format: "\\u{%04X}", scalar.value)
                default: piece = String(scalar)
                }
            }
            return piece
        }
        for cluster in prefix {
            let piece = cluster.unicodeScalars.map(escaped).joined()
            if result.utf8.count + piece.utf8.count > 56 {
                omitted = true
                break
            }
            result += piece
        }
        // Isolate the excerpt from its surrounding labels even for right-to-left text.
        return "“\u{2068}" + result + "\u{2069}”" + (omitted ? "…" : "")
    }
}
