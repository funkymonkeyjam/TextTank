@testable import TextTankCore
import Foundation

/// These same checks also compile and run without AppKit or an editor bridge.
enum DocumentCoreChecks {
    static func run(root: URL) throws {
        let project = root.appendingPathComponent("editorconfig-root", isDirectory: true)
        let nested = project.appendingPathComponent("src/deeper", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(
            """
            root = true
            [*.{swift,c}]
            indent_style = tab
            indent_size = 4
            tab_width = 8
            end_of_line = crlf
            [src/**/part{1..3}.swift]
            indent_size = 2
            """.utf8
        ).write(to: project.appendingPathComponent(".editorconfig"))
        try Data(
            """
            [part[12].swift]
            tab_width = unset
            [part2.swift]
            indent_style = space
            """.utf8
        ).write(to: nested.appendingPathComponent(".editorconfig"))
        let style = EditorConfig.read(for: nested.appendingPathComponent("part2.swift"))
        check(
            style.useTabs == false && style.indentSize == 2 && style.tabWidth == nil && style.lineEnding == .crlf,
            "nearer sections override or unset matching ancestor rules")
        let localStyle = EditorConfig.read(for: nested.appendingPathComponent("part2.swift")) { candidate in
            if candidate.deletingLastPathComponent().path == nested.path { throw FileResidency.Failure.onlineOnly }
            try FileResidency.requireLocal(candidate)
        }
        check(
            localStyle.useTabs == true && localStyle.tabWidth == 8,
            "offline configuration is skipped while local ancestor rules apply")
        let unmatched = EditorConfig.read(for: nested.appendingPathComponent("part2.txt"))
        check(unmatched == EditorConfig(), "unmatched project sections leave editor defaults intact")
        var cleanup = EditorConfig()
        cleanup.trimTrailingWhitespace = true
        cleanup.insertFinalNewline = true
        for (before, after) in [
            ("", ""), (" \t", ""), ("a  \r\nb\t\rc\n", "a\r\nb\rc\n"),
            ("\tα \t\n  β", "\tα\n  β\r"), ("alpha\n\n", "alpha\n\n")
        ] {
            let bytes = Data(before.utf8)
            let edits = try ProjectWhitespaceEdits.plan(for: bytes, style: cleanup, ending: .cr)
            check(
                try (edits?.applying(to: bytes) ?? bytes) == Data(after.utf8),
                "project cleanup preserves existing line endings, indentation and empty files")
            check((edits == nil) == (before == after), "identical text has no cleanup undo step")
        }
        let special = project.appendingPathComponent("special", isDirectory: true)
        for (trim, final, expected) in [(true, false, "a"), (false, true, "a  \n"), (false, false, "a  ")] {
            cleanup.trimTrailingWhitespace = trim
            cleanup.insertFinalNewline = final
            let bytes = Data("a  ".utf8)
            let edits = try ProjectWhitespaceEdits.plan(for: bytes, style: cleanup, ending: .lf)
            check(
                try (edits?.applying(to: bytes) ?? bytes) == Data(expected.utf8), "each Save rule works independently")
        }
        try FileManager.default.createDirectory(at: special, withIntermediateDirectories: true)
        try Data("\u{feff}root=true\n[a**z.c]\nindent_size=3\n[c**/z.c]\nindent_size=6\n".utf8)
            .write(to: special.appendingPathComponent(".editorconfig"))
        check(
            EditorConfig.read(for: special.appendingPathComponent("ab/sub/z.c")).indentSize == 3,
            "a double star can match directory separators inside an unanchored pattern")
        check(
            EditorConfig.read(for: special.appendingPathComponent("cz.c")).indentSize == nil,
            "a slash after a partial component remains required")
        let classes = nested.appendingPathComponent("classes", isDirectory: true)
        try FileManager.default.createDirectory(at: classes, withIntermediateDirectories: true)
        try Data("root=true\n[log[2-5].txt]\ntab_width=5\n[log[!2-5].txt]\ntab_width=8\n".utf8)
            .write(to: classes.appendingPathComponent(".editorconfig"))
        check(
            EditorConfig.read(for: classes.appendingPathComponent("log3.txt")).tabWidth == 5
                && EditorConfig.read(for: classes.appendingPathComponent("log8.txt")).tabWidth == 8,
            "positive and negative project character classes keep their range boundaries")
        let url = root.appendingPathComponent("audit29-foundation-settings.json")
        let store = SettingsStore(url: url)
        check(
            store.loadError == nil && store.value == EditorSettings(),
            "F285 a Foundation settings store reads defaults without creating or presenting anything")
        var value = EditorSettings()
        value.tabWidth = 6
        value.useTabs = false
        value.setShortcut("k", for: "deleteLine")
        try store.save(value)
        check(
            SettingsStore(url: url).value == value,
            "F285 the Foundation store saves and reloads the unchanged settings schema")
        let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?
            .intValue
        check(mode == 0o600, "F285 extracted settings writes retain exact private permissions")
        let invalid = Data("{\"version\":2}".utf8)
        try invalid.write(to: url)
        let unreadable = SettingsStore(url: url)
        rejects("F285 a Foundation failed-load latch refuses a save") { try unreadable.save(value) }
        check(
            try Data(contentsOf: url) == invalid,
            "F285 the extracted store preserves the unreadable original bytes")
        check(
            EditorTransform.removeEmptyLines.transform("one\n\ntwo\r\n") == "one\ntwo\r\n",
            "F285 pure line transforms need neither AppKit nor an editor instance")
        let catalog = try LanguageCatalog.decode(
            Data(contentsOf: TestPaths.resources.appendingPathComponent("LanguageProfiles.json")))
        let python = try requireValue(catalog.profiles.first { $0.id == "python" }, "F285 fixture: Python comments")
        let plan = try CommentCommand.lineComment.plan(
            text: "value\n", selections: [EditorSelection(anchor: 0, caret: 0)], profile: python)
        check(
            plan.text == "# value\n" && plan.edits.count == 1,
            "F285 pure comment planning exposes the same bounded edit plan without AppKit")
    }
}
