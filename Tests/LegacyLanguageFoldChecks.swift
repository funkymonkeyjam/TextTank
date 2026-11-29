// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

private struct LegacyFoldExample: Decodable {
    let source: String
    // One-based editor lines after Fold All. Nil records an unavailable linked lexer.
    let hidden: [Int]?
}

@MainActor func checkLegacyLanguageFolds(_ controller: LanguageController, catalog: LanguageCatalog) throws {
    let url = TestPaths.fixtures.appendingPathComponent("legacy-language-folds.json")
    let cases = try JSONDecoder().decode([String: LegacyFoldExample].self, from: Data(contentsOf: url))
    let profiles = catalog.profiles.filter {
        DocumentStructure.grammar(profile: $0.id, filename: nil, detectByName: false) == nil
    }
    check(
        Set(cases.keys) == Set(profiles.map(\.id)),
        "every built-in profile without a structure grammar has a folding example")
    for profile in profiles {
        let example = try requireValue(cases[profile.id], "folding example for \(profile.title)")
        let editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        editor.text = example.source
        let revision = editor.revision
        let applied = controller.apply(identifier: profile.id, to: editor)
        guard let expected = example.hidden else {
            check(!applied, "\(profile.title) reports its unavailable lexer")
            continue
        }
        let count = example.source.components(separatedBy: "\n").count
        check(applied && editor.executeCommand(.init(rawValue: "foldAll")), "\(profile.title) accepts Fold All")
        let hidden = (1...count).filter { !editor.lineIsVisible($0) }
        check(hidden == expected, "\(profile.title) folds the expected lines in its example")
        check(
            editor.executeCommand(.init(rawValue: "unfoldAll")) && (1...count).allSatisfy { editor.lineIsVisible($0) }
                && editor.text == example.source && editor.revision == revision,
            "\(profile.title) restores every line and preserves the source")
    }
}
