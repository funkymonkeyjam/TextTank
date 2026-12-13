// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import TextTankCore

extension DocumentChecks {
    @MainActor static func proseRangeChecks() throws {
        func pieces(_ text: String, markdown: Bool = true, comments: [Range<Int>]? = nil) throws -> [String] {
            let bytes = Data(text.utf8)
            let ranges = try ProseRanges.collect(bytes, markdown: markdown, comments: comments)
            var end = 0
            return try ranges.map { span in
                try require(
                    span.lowerBound >= end && !span.isEmpty && span.upperBound <= bytes.count && span.count <= 65_536,
                    "eligible ranges are ordered, bounded and disjoint")
                end = span.upperBound
                return try requireValue(String(data: bytes[span], encoding: .utf8), "range contains whole UTF-8")
            }
        }
        let before = "Écrire une phrase. שלום e\u{301}."
        let after = "These are the next words."
        let markdown =
            "---\r\nsecret: omitted\r\n---\r\n" + before + "\r\n\r\n"
            + "> ~~~swift\n> private literal\n> ~~~\n\n    hidden example\n\n"
            + "Keep `inline literal` [label](https://example.org/invisible) now.\n\n"
            + "<pre>not prose</pre>\r\n" + after
        let parts = try pieces(markdown)
        check(
            parts == [before, "Keep", "label", "now.", after], "markup and examples leave only the original prose spans"
        )
        check(try pieces("+++\nsecret = value").isEmpty, "an unfinished header cannot leak its contents")
        check(try pieces("Visible `unfinished literal") == ["Visible"], "an unfinished code span stays private")
        check(try pieces("Ok\n\n```\nhidden words").elementsEqual(["Ok"]), "an unfinished fence hides the rest")
        let literal =
            "begin userName HTTPServer snake_case path/to/file test.swift https://example.net/hello user@example.org final."
        check(try pieces(literal, markdown: false) == ["begin", "final."], "skip identifiers, paths and addresses")
        let addresses =
            "See https://example.org/path/*private* https://example.org/?a=one&amp;private "
            + "www.example.org?name=*private* [label](https://example.org/path/*private*) now."
        check(
            try pieces(addresses) == ["See", "label", "now."],
            "emphasis and entities inside addresses cannot expose private fragments or hide a link label")
        var program = ""
        var comments: [Range<Int>] = []
        for fragment in [
            "// ordinary words", "// ```", "// private example", "// ```", "/* another sentence. */", "# Python comment"
        ] {
            program += "let variable = \"ignored\"; "
            let start = program.utf8.count
            program += fragment
            comments.append(start..<program.utf8.count)
            program += "\r\n"
        }
        let bodies = try pieces(program, markdown: false, comments: comments)
        check(
            bodies == ["ordinary words", "another sentence.", "Python comment"],
            "only comment bodies survive, excluding fenced content")
        check(
            try pieces(program, markdown: false, comments: []).isEmpty,
            "code without comments is never submitted as prose")
        let crlf = "// prose here.\r\nlet secret = true"
        let cr = "// prose here.\r".utf8.count
        check(
            try pieces(crlf, markdown: false, comments: [0..<cr]) == ["prose here."],
            "a line comment node can include the CR of a CRLF without admitting the next line")
        for invalid in [[0..<2], [comments[0], comments[0]], [comments[0], 0..<Int.max]] {
            do {
                _ = try pieces(program, markdown: false, comments: invalid)
                check(false, "reject a malformed comment map")
            } catch ProseRanges.Failure.uncertain {}
        }
        do {
            _ = try ProseRanges.collect(Data(repeating: 65, count: 131_073), markdown: false)
            check(false, "reject oversized prose")
        } catch ProseRanges.Failure.limit {}
    }
}
