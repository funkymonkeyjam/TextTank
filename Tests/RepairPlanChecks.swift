// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum RepairPlanChecks {
    static func run(_ root: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = TextDocument.canonicalDiskURL(root)
        let anchor = try NavigationFavorite(at: folder)
        let notes = folder.appendingPathComponent("Notes", isDirectory: true)
        try fs.createDirectory(at: notes, withIntermediateDirectories: false)
        let source = notes.appendingPathComponent("Notes.md")
        let old = folder.appendingPathComponent("Old #.md")
        let new = folder.appendingPathComponent("New % (雪)&.md")
        let path = "../Old%20%23.md"
        let replacement = "../New%20%25%20%28%E9%9B%AA%29%26.md"
        func body(_ path: String) -> String {
            "עברית 🍊e\u{301} [inline](\(path)#du%70-1 \"keep title\")\r\n"
                + "[whole](<\(path)>)\r\n[one][same] and [same][]\r\r"
                + "[same]: <\(path)#a%2fb> 'other title'\n"
        }
        let text = body(path)
        let format = FileFormat(encoding: .utf16BE, bom: true)
        let original = try FileCodec.encode(text, format: format)
        try original.write(to: source, options: .withoutOverwriting)
        let target = MovedLinks.Target(
            url: source, identity: try MovedLinks.Target.signature(source),
            digest: WorkspaceStore.fingerprint(original))
        func hits(_ input: String) throws -> [ReferenceSearch.Hit] {
            let bytes = Data(input.utf8)
            let index = try MarkdownLinkIndex.scan(bytes, progress: Progress(totalUnitCount: 1))
            try require(!index.incomplete, "017 complete synthetic reference scan")
            let digest = WorkspaceStore.fingerprint(bytes)
            return index.uses.map { link in
                ReferenceSearch.Hit(
                    root: anchor, source: target, relative: "Notes/Notes.md",
                    line: 1, link: link, live: nil, format: format, digest: digest)
            }
        }
        let all = try hits(text)
        let plan = try requireValue(
            RepairPlan.make(Array(all.reversed()), from: old, to: new),
            "017 plan the reviewed same-directory rename")
        check(
            all.count == 4 && plan.edits.count == 3 && plan.hit.format == format,
            "017 two definition uses produce exactly one definition edit")
        var output = Data(text.utf8)
        for change in plan.edits.reversed() {
            try require(
                output[change.range].elementsEqual(change.before.utf8)
                    && change.before == path && change.after == replacement,
                "017 exact path bytes and safe percent encoding")
            output.replaceSubrange(change.range, with: change.after.utf8)
        }
        let saved = try Data(contentsOf: source)
        check(
            output == Data(body(replacement).utf8) && saved == original,
            "017 preserve fragment spelling, titles, labels, Unicode, mixed line endings and saved UTF-16 bytes")
        let caseOnly = folder.appendingPathComponent("old #.md")
        check(
            RepairPlan.make(all, from: old, to: caseOnly)?.edits.first?.after == "../old%20%23.md",
            "017 case-only plan keeps the new spelling pending filesystem verification")
        check(
            RepairPlan.make(all, from: old, to: notes.appendingPathComponent("Moved.md")) == nil
                && RepairPlan.make(all, from: new, to: old) == nil && RepairPlan.make(all, from: old, to: old) == nil,
            "017 reject moves, wrong targets and unchanged names")
        let basic = "[ok](\(path))\n\n"
        let reference = "[label][a]\n\n[a]: \(path)\n\n"
        for conflict in [
            reference + "![image][a]",
            reference + "| Only |\n| --- |\n| visible | ![image][a] |",
            reference + "| Only |\n| --- |\n| visible | " + String(repeating: "z|", count: 10_000) + "![image][a]|",
            "[ambiguous](../alias/../Old%20%23.md)",
            "[unsafe](../Old%20\\%23.md)",
            "[too long](\(path)#" + String(repeating: "a", count: 2020) + ")"
        ] {
            let input = try hits(basic + conflict)
            check(
                input.count == 2 && RepairPlan.make(input, from: old, to: new) == nil,
                "017 one unsafe destination excludes the entire referring document")
        }
        let other = try hits(basic)
        check(
            RepairPlan.make(other + all, from: old, to: new) == nil,
            "017 never mix snapshots of one document")
    }
}
