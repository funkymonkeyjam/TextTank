@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

@main struct AutomationChecks {
    static func suppliedTextReader() throws {
        let privateArea = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: privateArea, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: privateArea) }
        let url = privateArea.appendingPathComponent("Automations.json")
        check(
            try AutomationLibrary.readIfPresent(at: url) == nil
                && AutomationLibrary.forSuppliedText(at: url).workflows == [AutomationDefinition.remindersExample]
                && !FileManager.default.fileExists(atPath: url.path),
            "fresh read-only library offers only Add to Reminders, without writing")
        // A read-only consumer never applies the launch-time retirement and never writes.
        let untouched = try AutomationLibrary(workflows: RetiredFactoryAutomation.definitions.suffix(1) + [])
            .encoded()
        try untouched.write(to: url)
        check(
            try AutomationLibrary.forSuppliedText(at: url).workflows.map(\.id) == [RetiredFactoryAutomation.id]
                && Data(contentsOf: url) == untouched
                && FileManager.default.contentsOfDirectory(atPath: privateArea.path) == ["Automations.json"],
            "a read-only consumer reads a file that still holds the retired recipe and leaves it byte-identical")
        try FileManager.default.removeItem(at: url)
        let wf = AutomationDefinition(
            id: UUID(), name: "Clean", input: .selection, steps: [.init(kind: .removeBlankLines)], output: .editor)
        let data = try AutomationLibrary(workflows: [wf]).encoded()
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        json["newerMetadata"] = ["opaque": 42]
        let stored = try JSONSerialization.data(withJSONObject: json)
        try stored.write(to: url)
        let value = try AutomationLibrary.forSuppliedText(at: url)
        check(
            try value.namedForSuppliedText("Clean").id == wf.id && Data(contentsOf: url) == stored,
            "known workflows load without rewriting unknown fields")
        var other = wf
        other.id = UUID()
        rejects("duplicate automation names do not select an arbitrary workflow") {
            _ = try AutomationLibrary(workflows: [wf, other]).namedForSuppliedText("Clean")
        }
        var renamed = wf
        renamed.name = "Tidy"
        let changed = AutomationLibrary(workflows: [renamed]).preservingShortcutNames(from: value)
        let local = try changed.localBytes()
        try local.write(to: url)
        let reopened = try AutomationLibrary.forSuppliedText(at: url)
        check(
            try reopened.legacyShortcut("Clean").id == wf.id
                && reopened.suppliedTextAutomation(id: wf.id).name == "Tidy" && Data(contentsOf: url) == local,
            "saved and legacy Shortcuts follow a rename without rewriting the library")
        rejects("import cannot inject historical shortcuts") {
            _ = try AutomationLibrary.decode(local).legacyShortcut("Clean")
        }
        let reused = AutomationLibrary(workflows: [renamed, other]).preservingShortcutNames(from: reopened)
        rejects("a reused legacy name cannot run either operation") { _ = try reused.legacyShortcut("Clean") }
        check(
            try reused.suppliedTextAutomation(id: wf.id).name == "Tidy", "name reuse never redirects a stable Shortcut")
        let removed = changed.preservingShortcutNames(from: reused)
        rejects("removing one name owner does not erase ambiguity") { _ = try removed.legacyShortcut("Clean") }
        let deleted = AutomationLibrary(workflows: [other]).preservingShortcutNames(from: changed)
        rejects("a missing identity does not fall back to the old name") {
            _ = try deleted.suppliedTextAutomation(id: wf.id)
        }
        rejects("a deleted legacy owner is unavailable") { _ = try deleted.legacyShortcut("Tidy") }
        renamed.output = .reminders
        rejects("saved shortcut checks live eligibility after editing") {
            _ = try AutomationLibrary(workflows: [renamed]).suppliedTextAutomation(id: wf.id)
        }
        var corrupted = try JSONSerialization.jsonObject(with: local) as! [String: Any]
        corrupted["shortcutNames"] = NSNull()
        try JSONSerialization.data(withJSONObject: corrupted).write(to: url)
        rejects("an explicit null cannot erase legacy name ownership") {
            _ = try AutomationLibrary.forSuppliedText(at: url)
        }
        corrupted["shortcutNames"] = ["version": 99]
        try JSONSerialization.data(withJSONObject: corrupted).write(to: url)
        rejects("damaged history cannot silently redirect a legacy shortcut") {
            _ = try AutomationLibrary.forSuppliedText(at: url)
        }
        for output in [AutomationDefinition.Output.clipboard, .file, .reminders, .newDocument] {
            other.output = output
            rejects("headless read refuses interactive and external outputs") { try other.requireSuppliedText() }
        }
        other = wf
        other.previewBeforeApply = true
        rejects("headless read preserves explicit preview requirement") { try other.requireSuppliedText() }
        other = wf
        other.steps = [.init(kind: .replaceLiteral, find: "x", replacement: "y", askForFind: true)]
        rejects("headless read refuses configured prompts") { try other.requireSuppliedText() }
        try Data("invalid".utf8).write(to: url)
        rejects("unreadable existing library does not fall back to presets") {
            _ = try AutomationLibrary.forSuppliedText(at: url)
        }
        check(try Data(contentsOf: url) == Data("invalid".utf8), "failed read preserves stored bytes")
    }
    static func portableTools() throws {
        let raw = "e\u{301}\r\n\0雪\r👩🏽‍🚀\n\u{202E}\"\\"
        var source = SnippetLibrary()
        source.snippets = [.init(name: "Café", body: raw), .init(name: "Private", body: "NEVER EXPORT")]
        let workflow = AutomationDefinition(
            id: UUID(), name: "Clean", input: .selection,
            steps: [
                .init(kind: .replaceLiteral, find: raw, replacement: "", askForFind: true, askForReplacement: false)
            ],
            output: .reminders, shortcut: "j", destinationID: "PRIVATE LIST", previewBeforeApply: false,
            pinToToolbar: true)
        var second = AutomationDefinition.insertableExample()
        second.name = "Former"
        var library = AutomationLibrary(workflows: [workflow, second])
        library.ruleTests[workflow.id.uuidString] = [.init(input: "PRIVATE INPUT", expected: "PRIVATE RESULT")]
        let tools = PortableTools(snippets: source, automations: library)
        let export = try tools.review(against: nil)
        check(
            export.map(\.kind) == ["Snippet", "Snippet", "Automation", "Automation"]
                && export.allSatisfy { !$0.conflict && $0.issue == nil },
            "128 export order preserves library positions and duplicate names do not imply replacement")
        check(
            export[0].detail.contains("\\r\\n") && !export[0].detail.contains("\u{202E}")
                && !export[0].detail.contains("\0") && export[2].detail.contains("Ask for text")
                && export[2].detail.contains("Replace with  \"\""),
            "128 review escapes controls and shows prompts and empty values")
        let data = try tools.encoded(including: [3, 0, 2])
        let json = String(decoding: data, as: UTF8.self)
        for hidden in [
            "NEVER EXPORT", "PRIVATE", "destinationID", "shortcut", "ruleTests", "pinToToolbar",
            "previewBeforeApply", source.snippets[0].id.uuidString, workflow.id.uuidString, second.id.uuidString
        ] {
            check(!json.contains(hidden), "128 omits local bindings, examples, identities and unselected items")
        }
        let incoming = try PortableTools.decode(data)
        check(try incoming.encoded(including: [0, 1, 2]) == data, "128 compact export round-trips in file order")
        var local = SnippetLibrary()
        local.snippets = [
            .init(name: "CAFE\u{301}", body: "First original"),
            .init(name: "café", body: "Second original"), .init(name: "Café Copy", body: "Existing copy")
        ]
        var previous = second
        previous.name = "Renamed"
        var current = AutomationLibrary(workflows: [workflow, previous])
            .preservingShortcutNames(from: AutomationLibrary(workflows: [second]))
        current.ruleTests[workflow.id.uuidString] = [.init(input: raw, expected: "é")]
        let old = current
        let rows = try incoming.review(against: PortableTools(snippets: local, automations: current))
        check(
            rows.map(\.proposedName) == ["Café Copy 2", "Clean Copy", "Former Copy"]
                && rows.allSatisfy { $0.conflict } && rows[0].detail.contains("First original")
                && rows[0].detail.contains("Second original") && rows[2].detail.contains("earlier automation"),
            "128 compares all matching local names, avoids existing copies and reserves old shortcut names")
        try incoming.adding([0, 1, 2], to: &local, automations: &current)
        let added = current.workflows[2]
        check(
            local.snippets[3].id != source.snippets[0].id && local.snippets[3].body.utf8.elementsEqual(raw.utf8)
                && local.snippets[3].name == rows[0].proposedName && added.name == rows[1].proposedName
                && added.steps.first?.find?.utf8.elementsEqual(raw.utf8) == true && added.steps == workflow.steps,
            "128 fresh snippets and rules retain reviewed names, exact UTF-8, line endings, NUL and prompt flags")
        check(
            added.id != workflow.id && added.destinationID == nil && added.shortcut == nil
                && added.pinToToolbar != true && added.previewBeforeApply == true && added.output == .reminders
                && current.ruleTests == old.ruleTests && Array(current.workflows.prefix(2)) == old.workflows,
            "128 incoming automation remains unbound and cannot inherit local examples or replace its namesake")
        check(
            try current.hasHistoricalShortcutName("Former") && current.legacyShortcut("Former").id == second.id,
            "128 prior name ownership is retained")
        rejects("128 headless execution cannot invoke an imported transformation") {
            _ = try current.suppliedTextAutomation(id: current.workflows[3].id)
        }
        for indices in [Set<Int>(), Set([-1]), Set([2, 4])] {
            rejects("128 rejects invalid choices on export") { _ = try tools.encoded(including: indices) }
            rejects("128 rejects invalid choices on import") {
                try incoming.adding(indices, to: &local, automations: &current)
            }
        }
        for invalid in [
            "{}", #"{"items":[],"version":1}"#,
            json.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            json.replacingOccurrences(of: #""version":1"#, with: #""version":1,"version":1"#),
            json.replacingOccurrences(of: #""name":"Clean""#, with: #""destinationID":"x","name":"Clean""#),
            json.replacingOccurrences(of: "replaceLiteral", with: "unknownRule")
        ] {
            rejects("128 refuses malformed, future, duplicate and unreviewed data") {
                _ = try PortableTools.decode(Data(invalid.utf8))
            }
        }
        rejects("128 rejects over-limit bytes before decoding", message: "4 MiB") {
            _ = try PortableTools.decode(Data(count: PortableTools.maximumBytes + 1))
        }
        var invalid = SnippetLibrary()
        invalid.snippets = [.init(name: "Unclosed", body: "$100")]
        rejects("128 validates placeholder syntax") {
            _ = try PortableTools(snippets: invalid, automations: library).encoded(including: [0])
        }
        var large = workflow
        large.steps[0].find = String(repeating: "s", count: 256 * 1024)
        let extra = PortableTools(snippets: source, automations: .init(workflows: [large]))
        check(
            try extra.review(against: nil)[2].issue != nil && !extra.encoded(including: [0]).isEmpty,
            "128 one oversized automation does not block unrelated exports")
        rejects("128 refuses unreviewable automation", message: "256 KiB") {
            _ = try extra.encoded(including: [2])
        }
        var full = SnippetLibrary()
        full.snippets = (0..<256).map { .init(name: "Item \($0)", body: "saved") }
        let before = try full.encoded(), unchanged = try current.localBytes()
        rejects("128 preflights both merged libraries") {
            try incoming.adding([0, 1], to: &full, automations: &current)
        }
        check(
            try full.encoded() == before && current.localBytes() == unchanged,
            "128 failed planning cannot commit the other library")
        let longName = String(repeating: "é", count: 64)
        var duplicates = SnippetLibrary()
        duplicates.snippets = (0..<256).map { .init(name: longName, body: "Example \($0)") }
        let repeated = PortableTools(snippets: duplicates, automations: .init(workflows: []))
        let start = ProcessInfo.processInfo.systemUptime
        let repeatedData = try repeated.encoded(including: Set(0..<256))
        let decoded = try PortableTools.decode(repeatedData)
        let empty = AutomationLibrary(workflows: [])
        let collisions = try decoded.review(against: PortableTools(snippets: SnippetLibrary(), automations: empty))
        print(
            "128 export, decode and review 256 repeated names in \((ProcessInfo.processInfo.systemUptime - start) * 1000) ms"
        )
        check(
            collisions.allSatisfy { $0.conflict && $0.proposedName.utf8.count <= 128 }
                && Set(collisions.map(\.proposedName)).count == 256,
            "128 repeated maximum-length names get unique bounded copies")
        var subset = SnippetLibrary(), noAutomations = empty
        try decoded.adding([255], to: &subset, automations: &noAutomations)
        check(
            subset.snippets.first?.name == collisions[255].proposedName && subset.snippets.first?.body == "Example 255",
            "128 skipped occurrences do not affect reviewed names")
    }
    static func portableNames() throws {
        func tools(_ names: [String]) -> PortableTools {
            let workflows = names.map {
                AutomationDefinition(
                    id: UUID(), name: $0, input: .document,
                    steps: [], output: .clipboard)
            }
            return PortableTools(snippets: .init(), automations: .init(workflows: workflows))
        }
        for hidden in ["\u{200B}", " \u{200D}\u{FE0F}", "\u{0301}\u{20DD}", "\u{2800}\u{3164}", "\u{061C}", "\u{00AD}"]
        {
            let blank = tools([hidden])
            check(try blank.review(against: nil)[0].issue != nil, "128 disables invisible export names")
            rejects("128 invisible names cannot be transferred") { _ = try blank.encoded(including: [0]) }
        }
        let joined = "👩‍🚀"
        let incoming = try PortableTools.decode(tools(["Ne\u{200B}w", joined]).encoded(including: [0, 1]))
        let collision = try incoming.review(against: tools(["New", "New Copy"]))
        check(
            collision[0].conflict && collision[0].proposedName == "Ne\u{200B}w Copy 2"
                && !collision[0].detail.contains("\u{200B}") && collision[0].detail.contains("200B")
                && collision[0].detail.contains("passes through unchanged") && collision[1].detail.contains("200D"),
            "128 hidden characters cannot conceal collisions and no-rule output is disclosed")
        var empty = SnippetLibrary(), imported = AutomationLibrary(workflows: [])
        try incoming.adding([1], to: &empty, automations: &imported)
        check(
            imported.workflows.first?.name.utf8.elementsEqual(joined.utf8) == true,
            "128 preserves meaningful joiners in saved names")
        let commands = tools([
            "Run Automation…", "Manage Automations...", "Stop Suggesting Tasks",
            "Import Snippets and Automations…", "Export Snippets and Automations…",
            "Send Unchecked Markdown Tasks to Reminders…", "Suggest Tasks from Selection…",
            "Review Reminder Export History…", "Restore Default Automations…"
        ])
        check(
            try commands.review(against: tools([])).allSatisfy { $0.conflict && $0.detail.contains("menu command") },
            "128 fixed menu actions cannot be impersonated by imported automations")
        let oversized = String(repeating: "\u{1100}\u{1161}\u{11A8}", count: 115)
        let shorter = String(repeating: "각", count: 115)
        let blocked = try tools([shorter]).review(against: tools([oversized]))
        check(
            oversized == shorter && oversized.utf8.count > 1024 && blocked[0].issue != nil
                && !blocked[0].detail.contains(oversized),
            "128 reserves oversized local aliases without displaying unsafe text")
        let stem = String(repeating: "a", count: 110)
        let names = (0..<200).map { stem + String($0) }
        let occupied = (1...200).map { stem + ($0 == 1 ? " Copy" : " Copy \($0)") }
        let repeated = tools(names + occupied)
        let copies = try tools(names).review(against: repeated)
        check(
            copies.first?.proposedName == stem + " Copy 201" && copies.last?.proposedName == stem + " Copy 400",
            "128 different names with the same truncated stem share bounded suffix lookup")
    }
    static func reuseChecks() throws {
        typealias Workflow = AutomationDefinition
        typealias Step = Workflow.Step
        func link(_ id: UUID) -> Step { Step(kind: .reuseRules, sourceAutomation: id) }
        func workflow(_ steps: [Step]) -> Workflow {
            Workflow(id: UUID(), name: "Similar", input: .document, steps: steps, output: .editor)
        }
        var base = workflow([.init(kind: .trimWhitespace)])
        base.input = .file
        base.output = .reminders
        base.destinationID = "DO NOT EXPORT"
        var middle = workflow([link(base.id), .init(kind: .removeBlankLines)])
        middle.input = .clipboard
        middle.output = .file
        var root = workflow([link(middle.id), .init(kind: .deduplicateLines)])
        let group = [base, middle, root]
        var library = AutomationLibrary(workflows: group)
        let input = " 雪 \r\n\r\n雪\r\n", expected = "雪\r\n"
        let cases = [RuleTestCase(input: input, expected: expected)]
        library.ruleTests[root.id.uuidString] = cases
        try library.validate()
        let limit = Workflow.maximumTransformBytes
        let exact = String(repeating: "雪", count: limit / 3) + String(repeating: "x", count: limit % 3)
        var capacity = limit
        try Workflow.chargeLinkedOutput(exact, remaining: &capacity)
        check(capacity == 0, "142 accepts exact linked UTF-8 output limit")
        rejects("142 linked selection aggregate refuses one extra byte") {
            try Workflow.chargeLinkedOutput("x", remaining: &capacity)
        }
        capacity = limit
        rejects("142 single editable preview refuses one extra byte") {
            try Workflow.chargeLinkedOutput(exact + "x", remaining: &capacity)
        }
        check(capacity == limit, "142 rejected preview consumes no capacity")
        let expanded = try root.expanded(in: group)
        check(
            expanded.id == root.id && expanded.input == .document && expanded.output == .editor
                && expanded.destinationID == nil
                && expanded.steps.map(\.kind) == [.trimWhitespace, .removeBlankLines, .deduplicateLines],
            "142 only linked rules expand in order")
        check(try expanded.transform(input) == expected, "142 nested Unicode and CRLF")
        check(
            try RuleTestCase.run(cases, steps: expanded.steps, control: AutomationRunControl()) == [expected],
            "142 private test cases exercise nested rules without dispatching destinations")
        check(
            library.affected(by: base.id).map(\.id) == [middle.id, root.id] && library.affected(by: root.id).isEmpty,
            "142 direct and indirect callers with duplicate names")
        library.workflows[0].name = "Renamed"
        let portable = try AutomationLibrary.decode(library.encoded())
        check(
            try root.expanded(in: portable.workflows).transform(input) == expected && portable.ruleTests.isEmpty,
            "142 library rename and JSON round trip keep links private from test cases")
        rejects("142 links without a library cannot run") { _ = try root.transform(input) }
        rejects("142 links cannot gain supplied text authority") { try root.requireSuppliedText() }
        rejects("142 unresolved reference on deletion") { try AutomationLibrary(workflows: [root]).validate() }
        rejects("142 unknown rule link in a standalone file") {
            _ = try AutomationRuleSet(name: "Unsafe", steps: root.steps).encoded()
        }
        let flattened = try AutomationRuleImport.ruleSets(from: library.encoded())
        check(flattened.sets.last?.steps == expanded.steps, "142 Load Rules copies self-contained rules")
        rejects("142 link without an identity") { try Step(kind: .reuseRules).validate() }
        rejects("142 link on an unrelated rule") { try Step(kind: .sortLines, sourceAutomation: root.id).validate() }
        rejects("142 link with a hidden parameter") {
            try Step(kind: .reuseRules, find: "x", sourceAutomation: root.id).validate()
        }
        rejects("142 expired time budget") {
            _ = try expanded.transform(input, control: AutomationRunControl(deadline: 0))
        }
        rejects("142 mixed endings fail without partial output") { _ = try expanded.transform("x\ny\r\n") }
        let stop = AutomationRunControl()
        stop.cancel()
        rejects("142 cancelled during expansion") { _ = try root.expanded(in: group, control: stop) }
        let control = AutomationRunControl()
        control.onProgress = { [weak control] count, _ in if count == 1 { control?.cancel() } }
        rejects("142 cancelled after a nested step") { _ = try expanded.transform(input, control: control) }
        var asking = base
        asking.steps = [.init(kind: .clearLinesEqualTo, askForFind: true)]
        let prompted = try root.expanded(in: [asking, middle, root])
        check(try prompted.resolvingParameters { _, _, _ in nil } == nil, "142 nested prompt cancellation")
        rejects("142 runtime prompt budget") {
            _ = try prompted.resolvingParameters(linked: true) { _, _, _ in String(repeating: "x", count: 1_048_577) }
        }
        rejects("142 tests refuse missing parameter defaults") {
            _ = try RuleTestCase.run(cases, steps: prompted.steps, control: AutomationRunControl())
        }
        var sequence = [base]
        for _ in 1...8 { sequence.append(workflow([link(sequence.last!.id)])) }
        try AutomationLibrary(workflows: sequence).validate()
        sequence.append(workflow([link(sequence.last!.id)]))
        rejects("142 maximum eight links") { try AutomationLibrary(workflows: sequence).validate() }
        let huge = workflow(Array(repeating: link(base.id), count: 51))
        rejects("142 repeated expansion limited including links") { _ = try huge.expanded(in: [base]) }
        var large = base
        large.steps = [.init(kind: .replaceLiteral, find: "x", replacement: String(repeating: "y", count: 1024 * 1024))]
        rejects("142 linked parameter memory bound") { _ = try root.expanded(in: [large, middle]) }
        root.steps = [link(root.id)]
        rejects("142 direct cycle") { try AutomationLibrary(workflows: [root]).validate() }
        root.steps = [link(middle.id)]
        middle.steps = [link(root.id)]
        rejects("142 indirect cycle") { try AutomationLibrary(workflows: [middle, root]).validate() }

        let snippets = SnippetLibrary()
        let tools = PortableTools(snippets: snippets, automations: library)
        rejects("142 portable export cannot omit a dependency") { _ = try tools.encoded(including: [1, 2]) }
        let data = try tools.encoded(including: [0, 1, 2])
        let json = String(decoding: data, as: UTF8.self)
        check(
            group.allSatisfy { !json.contains($0.id.uuidString) } && !json.contains("DO NOT EXPORT")
                && !json.contains("ruleTests"),
            "142 transfer keeps local identifiers and private fields out")
        let transfer = try PortableTools.decode(data)
        check(try transfer.encoded(including: [0, 1, 2]) == data, "142 portable link encoding deterministic")
        let rows = try transfer.review(against: tools)
        check(rows[2].detail.contains("row 2") && rows[1].detail.contains("Renamed"), "142 review names required rows")
        check(rows[2].requiredRows == [1] && rows[1].requiredRows == [0], "142 review requires linked rows")
        let damaged = json.replacingOccurrences(of: "00000000-0000-0000-0000-000000000000", with: UUID().uuidString)
        rejects("142 portable foreign identity refused") { _ = try PortableTools.decode(Data(damaged.utf8)) }
        var local = library, empty = snippets
        rejects("142 subset cannot bind to a local namesake") {
            try transfer.adding([2], to: &empty, automations: &local)
        }
        check(local == library, "142 failed import is atomic")
        try transfer.adding([0, 1, 2], to: &empty, automations: &local)
        let copies = Array(local.workflows.dropFirst(3))
        check(
            copies.count == 3 && copies[2].steps.first?.sourceAutomation == copies[1].id
                && copies[1].steps.first?.sourceAutomation == copies[0].id
                && Set(copies.map(\.id)).isDisjoint(with: group.map(\.id))
                && Set(copies.map(\.name)).count == 3, "142 portable fresh copies reuse only fresh identities")
        check(
            try copies[2].expanded(in: copies).transform(input) == expected,
            "142 transferred sequence runs independently")
        var mixed = SnippetLibrary()
        mixed.snippets = [.init(name: "Skip", body: "x"), .init(name: "Keep", body: "y")]
        let ordered = AutomationLibrary(workflows: [workflow([]), group[2], group[1], group[0]])
        let source = PortableTools(snippets: mixed, automations: ordered)
        let subset = try source.encoded(including: [1, 3, 4, 5])
        let forward = try PortableTools.decode(subset)
        let forwardRows = try forward.review(against: nil)
        check(
            forwardRows[1].requiredRows == [2] && forwardRows[2].requiredRows == [3],
            "142 mixed subset reindexes forward links after omitted rows")
        let wrong = String(decoding: subset, as: UTF8.self).replacingOccurrences(
            of: "00000000-0000-0000-0000-000000000002", with: "00000000-0000-0000-0000-000000000000")
        rejects("142 forward link cannot target a snippet") { _ = try PortableTools.decode(Data(wrong.utf8)) }
        var imported = AutomationLibrary(workflows: []), kept = SnippetLibrary()
        try forward.adding([0, 1, 2, 3], to: &kept, automations: &imported)
        check(
            try kept.snippets.map(\.body) == ["y"]
                && imported.workflows.first?.expanded(in: imported.workflows).transform(input) == expected,
            "142 imported mixed subset links to fresh later rows")
        let start = ProcessInfo.processInfo.systemUptime
        let full = workflow(Array(repeating: link(base.id), count: 50))
        for _ in 0..<1000 { _ = try full.expanded(in: [base]) }
        print(
            "TIMING_MS 142 expand 1000 sequences of 100 entries", (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    static func ruleTestCases() throws {
        let raw = "e\u{301}\r\n\0雪\r👩🏽‍🚀\n"
        let example = RuleTestCase(input: raw, expected: "é\r\n\0雪\r👩🏽‍🚀\n")
        let empty = RuleTestCase(input: "", expected: "")
        check(
            example != RuleTestCase(input: example.expected, expected: example.expected)
                && example != RuleTestCase(input: raw, expected: raw), "143 both fields compare exact UTF-8")
        let results = try RuleTestCase.run([empty, example, example], steps: [], control: AutomationRunControl())
        check(
            results.map { Data($0.utf8) } == [Data(), Data(raw.utf8), Data(raw.utf8)],
            "143 empty, repeated, mixed endings, NUL and normalized mismatch return actual bytes in order")
        let step = AutomationDefinition.Step(kind: .replaceLiteral, find: "x", replacement: "y", askForFind: true)
        let pair = RuleTestCase(input: "xx", expected: "yy")
        check(
            try RuleTestCase.run([pair], steps: [step], control: AutomationRunControl()) == ["yy"],
            "143 runs saved defaults without a prompt")
        var missing = step
        missing.find = nil
        rejects("143 refuses missing defaults", message: "needs a value") {
            _ = try RuleTestCase.run([pair], steps: [missing], control: AutomationRunControl())
        }
        let control = AutomationRunControl()
        control.onProgress = { [weak control] _, _ in control?.cancel() }
        rejects("143 cancellation at final checkpoint discards all results", message: "cancelled") {
            _ = try RuleTestCase.run([pair], steps: [step], control: control)
        }
        rejects("143 cancellation before empty rules", message: "cancelled") {
            _ = try RuleTestCase.run([empty], steps: [], control: control)
        }
        let full = String(repeating: "🧪", count: 16_384)
        let maximum = RuleTestCase(input: full, expected: full)
        let suite = Array(repeating: maximum, count: 12)
        let started = ProcessInfo.processInfo.systemUptime
        let outputs = try RuleTestCase.run(suite, steps: [step], control: AutomationRunControl())
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        check(
            outputs.count == 12 && outputs.allSatisfy { $0.utf8.elementsEqual(full.utf8) },
            "143 accepts twelve pairs of exact 64 KiB fields")
        print("143 twelve 64 KiB samples, one literal rule, elapsed ms \(elapsed * 1000)")
        rejects("143 identifies the failing case", message: "Test 2 failed") {
            _ = try RuleTestCase.run(
                [pair, .init(input: "a\rb\nc", expected: "")], steps: [.init(kind: .sortLines)],
                control: AutomationRunControl())
        }
        rejects("143 rejects 13 cases", message: "1–12") { try RuleTestCase.validate(suite + [empty]) }
        rejects("143 refuses input of 65537 bytes", message: "64 KiB") {
            try RuleTestCase.validate([.init(input: full + "a", expected: "")])
        }
        rejects("143 refuses expectation of 65537 bytes", message: "64 KiB") {
            try RuleTestCase.validate([.init(input: "", expected: full + "a")])
        }
        let hit = SearchHit(
            range: NSRange(location: 0, length: 2), replacement: String(repeating: "z", count: 1_048_576))
        let report = SearchReport(hits: [hit], truncated: false, purpose: .allMatches)
        let search = AutomationRunControl { _, _, _, _ in (report, 0) }
        let regex = AutomationDefinition.Step(kind: .replaceRegex, find: "xx", replacement: "z")
        let batch = Array(repeating: pair, count: 4)
        check(
            try RuleTestCase.run(batch, steps: [regex], control: search).count == 4,
            "143 four complete 1 MiB results fit the suite")
        rejects("143 no partial results above total limit", message: "4 MiB") {
            _ = try RuleTestCase.run(batch + [pair], steps: [regex], control: search)
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Automations.json")
        let workflow = AutomationDefinition.insertableExample()
        let key = workflow.id.uuidString
        var library = AutomationLibrary(workflows: [workflow])
        let portable = try library.encoded()
        library.ruleTests[key] = [empty, example]
        let bytes = try library.localBytes()
        try bytes.write(to: url)
        check(
            try library.encoded() == portable && AutomationLibrary.decode(bytes).ruleTests.isEmpty,
            "143 portable encoding and imports omit local test cases")
        check(
            try AutomationLibrary.readIfPresent(at: url)?.localBytes() == bytes,
            "143 local bytes round trip deterministically")
        var renamed = library
        renamed.workflows[0].name = "New label"
        let updated = try renamed.preservingShortcutNames(from: library).localBytes()
        try updated.write(to: url)
        let reopened = try AutomationLibrary.readIfPresent(at: url)
        check(
            try reopened?.ruleTests[key] == [empty, example]
                && reopened?.legacyShortcut(workflow.name).id == workflow.id,
            "143 saved cases and previous shortcut names survive rename together")
        var malformed = try JSONSerialization.jsonObject(with: updated) as! [String: Any]
        malformed["ruleTests"] = NSNull()
        try JSONSerialization.data(withJSONObject: malformed).write(to: url)
        rejects("143 invalid local metadata cannot silently erase cases") {
            _ = try AutomationLibrary.readIfPresent(at: url)
        }
        library.workflows.append(RetiredFactoryAutomation.definitions[0])
        check(
            library.removingRetiredFactoryItems()?.ruleTests == library.ruleTests,
            "143 retiring another automation preserves attached tests")
        library.ruleTests[RetiredFactoryAutomation.id.uuidString] = [pair]
        check(library.removingRetiredFactoryItems() == nil, "143 a factory automation with tests is user-owned")
        library.ruleTests[key] = []
        rejects("143 rejects an empty test list", message: "1–12") { _ = try library.localBytes() }
        library.ruleTests = [UUID().uuidString: [pair]]
        rejects("143 rejects detached tests", message: "unknown automation") { _ = try library.localBytes() }
        library = AutomationLibrary(workflows: (0..<3).map { _ in .insertableExample() })
        for item in library.workflows {
            library.ruleTests[item.id.uuidString] = Array(repeating: maximum, count: 10)
        }
        let first = library.workflows[0].id.uuidString
        library.ruleTests[first] = suite
        check((try? library.validate()) != nil, "143 library accepts 4 MiB of local samples")
        check(library.availableTestBytes(for: UUID()) == 0, "143 no room for new pairs beyond 4 MiB")
        check(
            library.availableTestBytes(for: library.workflows[0].id)
                == library.ruleTests[library.workflows[0].id.uuidString]!.reduce(0) { $0 + $1.byteCount },
            "143 editing a suite releases its own bytes")
        library.ruleTests[library.workflows[1].id.uuidString]?.append(.init(input: "", expected: "x"))
        rejects("143 library rejects one extra byte", message: "4 MiB") { _ = try library.localBytes() }
    }
    /// The matcher and the pure migration. The launch-time write is in AutomationControllerChecks.
    static func retiredFactoryRecipe() throws {
        typealias Step = AutomationDefinition.Step
        let factoryID = "A931733F-310A-4EBF-9C48-38C59202D586"
        // The two installed definitions, written out here as their saved JSON so that the check
        // does not depend on the constants it tests.
        func saved(name: String, kinds: [String], extra: String = "") -> String {
            let pattern = #"(?i)^[ \\t]*(?:Ingredients|Cups|Metric|Garnish[ \\t]*\\(optional\\))[ \\t]*$"#
            let first = #"{"kind":"removeMatchingLines","find":""# + pattern + #""}"#
            let steps = ([first] + kinds.map { #"{"kind":""# + $0 + #""}"# }).joined(separator: ",")
            return #"{"version":1,"id":""# + factoryID + #"","name":""# + name
                + #"","input":"document","steps":["# + steps
                + #"],"output":"editor","previewBeforeApply":false,"pinToToolbar":true"# + extra + "}"
        }
        let common = [
            "keepMarkedListRows", "removeMarkdownHeadings", "removeListMarkers", "removeMarkdownFormatting",
            "removeCheckboxMarkers", "removeNoteReferences"
        ]
        let firstKinds = common + ["removeBlankLines"], secondKinds = common + ["trimWhitespace", "removeBlankLines"]
        func decoded(_ json: String) throws -> AutomationDefinition {
            try JSONDecoder().decode(AutomationDefinition.self, from: Data(json.utf8))
        }
        let first = try decoded(saved(name: "Clean up text", kinds: firstKinds))
        let second = try decoded(saved(name: "Clean up recipe list", kinds: secondKinds))
        check(
            RetiredFactoryAutomation.definitions == [first, second] && first.id.uuidString == factoryID,
            "the retired record is exactly the two definitions earlier builds saved")
        check(
            RetiredFactoryAutomation.isUntouched(first) && RetiredFactoryAutomation.isUntouched(second),
            "both installed definitions are recognised as untouched")
        check(
            RetiredFactoryAutomation.isUntouched(
                try decoded(saved(name: "Clean up recipe list", kinds: secondKinds, extra: #","shortcut":"""#))),
            "an empty stored shortcut counts as no shortcut")

        // Everything the user could have done to it keeps it.
        var kept: [(String, AutomationDefinition)] = []
        func keep(_ what: String, _ change: (inout AutomationDefinition) -> Void) {
            for original in [first, second] {
                var changed = original
                change(&changed)
                kept.append((what, changed))
            }
        }
        keep("renamed") { $0.name = "My recipe tidy" }
        keep("named as the other build's definition") {
            $0.name = $0.name == "Clean up text" ? "Clean up recipe list" : "Clean up text"
        }
        keep("name differing only in case") { $0.name = $0.name.uppercased() }
        keep("a rule removed") { $0.steps.removeLast() }
        keep("a rule added") { $0.steps.append(Step(kind: .sortLines)) }
        keep("rules reordered") { $0.steps.swapAt(1, 2) }
        keep("the pattern edited") { $0.steps[0].find = "(?i)^Ingredients$" }
        keep("a rule set to ask when run") { $0.steps[0].askForFind = true }
        keep("an explicit false ask flag") { $0.steps[0].askForFind = false }
        keep("a shortcut") { $0.shortcut = "k" }
        keep("not a favorite") { $0.pinToToolbar = false }
        keep("favorite flag removed") { $0.pinToToolbar = nil }
        keep("preview turned on") { $0.previewBeforeApply = true }
        keep("preview flag removed") { $0.previewBeforeApply = nil }
        keep("a destination") { $0.destinationID = "list-identifier" }
        keep("another input") { $0.input = .selection }
        keep("another output") { $0.output = .clipboard }
        keep("an independent copy under another identifier") { $0.id = UUID() }
        for (what, definition) in kept {
            check(!RetiredFactoryAutomation.isUntouched(definition), "kept: \(what) (\(definition.name))")
        }
        let otherContent = AutomationDefinition(
            id: RetiredFactoryAutomation.id, name: "Old name", input: .selection, steps: [], output: .editor)
        check(!RetiredFactoryAutomation.isUntouched(otherContent), "kept: other content under the factory identifier")
        check(
            !RetiredFactoryAutomation.isUntouched(.remindersExample)
                && !RetiredFactoryAutomation.isUntouched(.insertableExample()),
            "kept: the reminders preset and the inserted example")

        // The migration removes only that item and keeps everything else in order.
        let mine = AutomationDefinition(
            id: UUID(), name: "Clean up recipe list", input: .document, steps: second.steps, output: .editor,
            previewBeforeApply: false, pinToToolbar: true)
        for factory in [first, second] {
            var renamedCopy = kept[0].1
            renamedCopy.id = UUID()
            let library = AutomationLibrary(workflows: [mine, factory, .remindersExample, renamedCopy])
            let migrated = library.removingRetiredFactoryItems()
            check(
                migrated?.workflows == [library.workflows[0], library.workflows[2], library.workflows[3]]
                    && migrated?.version == 1,
                "retiring ‘\(factory.name)’ keeps every other automation in order, including one with the same name")
            check(
                migrated?.removingRetiredFactoryItems() == nil,
                "a second pass over the result finds nothing to retire")
        }
        check(
            AutomationLibrary(workflows: []).removingRetiredFactoryItems() == nil
                && AutomationLibrary(workflows: [mine, .remindersExample]).removingRetiredFactoryItems() == nil
                && AutomationLibrary(workflows: kept.prefix(1).map(\.1)).removingRetiredFactoryItems() == nil,
            "an empty library, a library without the item and a library with an edited item are unchanged")
        check(
            AutomationLibrary(workflows: [second]).removingRetiredFactoryItems() == AutomationLibrary(workflows: []),
            "a library holding only the untouched item becomes an empty library")
        check(
            try AutomationLibrary.decode(AutomationLibrary(workflows: [first, mine]).encoded())
                .removingRetiredFactoryItems()?.workflows == [mine],
            "the item is recognised after a round trip through the saved format")
    }
    static func progressReentry(_ mode: String) throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { exit(70) }
        let control = AutomationRunControl(), done = DispatchSemaphore(value: 0)
        if mode == "release" {
            installProgressCapture(control, done)
            control.onProgress = nil
        } else if mode == "invoke" {
            control.onProgress = { _, _ in
                control.onProgress = nil
                control.cancel()
                done.signal()
            }
            try control.checkpoint(completed: 0, total: 1)
        } else {
            throw ProgressReentryFailure.unknownMode
        }
        check(
            done.wait(timeout: .now() + 1) == .success,
            "progress callback reentry completes outside the control lock")
        rejects("progress callback reentry reaches the actual cancellation state", message: "Automation cancelled") {
            try control.checkCancellation()
        }
    }
    static func installProgressCapture(_ control: AutomationRunControl, _ done: DispatchSemaphore) {
        let token = AutomationProgressCapture(control: control, done: done)
        control.onProgress = { _, _ in withExtendedLifetime(token) {} }
    }
    static func main() {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--progress-reentry" {
            Checks.run("AutomationProgressReentryChecks") {
                try progressReentry(CommandLine.arguments[2])
                Checks.summary { "PASS AutomationProgressReentryChecks: \(Checks.count) assertions" }
            }
        }
        Checks.run("AutomationChecks") {
            try suppliedTextReader()
            Checks.section("142 reusable rules") { try reuseChecks() }
            Checks.section("128 portable snippets and automations") {
                try portableTools()
                try portableNames()
            }
            Checks.section("143 local rule test cases") { try ruleTestCases() }
            for mode in ["release", "invoke"] {
                let child = Process(), output = Pipe()
                child.executableURL = Checks.executable
                child.arguments = ["--progress-reentry", mode]
                child.standardOutput = output
                child.standardError = output
                try child.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                child.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self)
                check(
                    child.terminationReason == .exit && child.terminationStatus == 0
                        && text.contains("PASS AutomationProgressReentryChecks: 2 assertions"),
                    "F316 actual progress callback \(mode) can reenter its control without deadlock")
            }
            let concurrentControl = AutomationRunControl(), concurrentObservations = AutomationProgressObservations()
            concurrentControl.onProgress = { step, _ in concurrentObservations.record(step) }
            DispatchQueue.concurrentPerform(iterations: 100) { step in
                _ = try? concurrentControl.checkpoint(completed: step, total: 100)
            }
            check(
                concurrentObservations.completed.sorted() == Array(0..<100),
                "F316 actual concurrent progress callbacks retain every completed checkpoint")
            var definition = AutomationDefinition.recipeFixture
            // This older generic bullet-only configuration intentionally keeps unmarked rows.
            definition.steps = [.init(kind: .removeListMarkers), .init(kind: .removeBlankLines)]
            let input =
                "• 2 eggs\r\n\r\n- ½ cup flour\r\n* 1½ cups café\r\n1/2 tsp salt\r\n2–3 cloves garlic\r\n2 eggs\r\n2 eggs\r\n1. 5 cups\r\n"
            let expected =
                "2 eggs\r\n½ cup flour\r\n1½ cups café\r\n1/2 tsp salt\r\n2–3 cloves garlic\r\n2 eggs\r\n2 eggs\r\n1. 5 cups\r\n"
            check(
                try definition.transform(input) == expected,
                "quantities fractions ranges names duplicates CRLF preserved")
            let id = definition.id
            definition.shortcut = "r"
            definition.destinationID = "selected-list-identifier"
            var library = AutomationLibrary(workflows: [definition])
            library.workflows[0].name = "Scott chooses this name"
            let decoded = try AutomationLibrary.decode(library.encoded())
            check(
                decoded.workflows[0].id == id && decoded.workflows[0].shortcut == "r"
                    && decoded.workflows[0].steps == definition.steps
                    && decoded.workflows[0].destinationID == "selected-list-identifier",
                "rename roundtrip preserves ID parameters shortcut")
            check(try decoded.workflows[0].transform(input) == expected, "name cannot select behavior")
            definition.steps = [.init(kind: .deduplicateLines)]
            check(try definition.transform("a\nb\na\n") == "a\nb\n", "explicit dedupe stable")
            definition.steps = [.init(kind: .sortLines)]
            check(try definition.transform("z\na") == "a\nz", "sort retains missing final EOL")
            check(try definition.transform("z\ra\r") == "a\rz\r", "CR retained")
            definition.steps = [.init(kind: .replaceLiteral, find: "$()", replacement: "½")]
            check(try definition.transform("$() eggs") == "½ eggs", "metacharacters are literal data")
            definition.steps = [.init(kind: .removeListMarkers)]
            check(
                try definition.transform("• x\r\n- y\nz\r") == "x\r\ny\nz\r", "marker removal preserves mixed exact EOL"
            )
            definition.steps = [.init(kind: .removeBlankLines)]
            rejects("mixed EOL not silently normalized") { _ = try definition.transform("a\r\nb\n") }
            definition.version = 2
            rejects("unknown version", message: "Unsupported workflow version") { try definition.validate() }
            definition.version = 1
            definition.steps = [.init(kind: .replaceLiteral, find: "", replacement: "x")]
            rejects("empty literal find") { try definition.validate() }
            var invalid = library
            invalid.workflows.append(invalid.workflows[0])
            rejects("duplicate stable IDs", message: "identifiers must be unique") { try invalid.validate() }
            invalid.workflows[1].id = UUID()
            rejects("duplicate shortcut") { try invalid.validate() }
            invalid = library
            invalid.version = 2
            rejects("unknown library schema", message: "Unsupported library version") {
                _ = try AutomationLibrary.decode(JSONEncoder().encode(invalid))
            }
            var json = String(data: try library.encoded(), encoding: .utf8)!
            json = json.replacingOccurrences(of: "removeListMarkers", with: "executeShell")
            rejects("unknown executable step", where: { ($0 as? JSONInputFailure)?.underlying is DecodingError }) {
                _ = try AutomationLibrary.decode(Data(json.utf8))
            }
            var sameNames = library
            var second = sameNames.workflows[0]
            second.id = UUID()
            second.shortcut = nil
            sameNames.workflows.append(second)
            check(
                try AutomationLibrary.decode(sameNames.encoded()).workflows.count == 2,
                "same names preserve distinct identities")
            var fileExport = definition
            fileExport.steps = []
            fileExport.input = .file
            fileExport.output = .reminders
            let fileLibrary = try AutomationLibrary.decode(AutomationLibrary(workflows: [fileExport]).encoded())
            check(
                fileLibrary.workflows[0].input == .file && fileLibrary.workflows[0].output == .reminders,
                "file and reminders definitions roundtrip without execution")
            let fixtures = TestPaths.fixtures
            let recipe = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-markdown-input.txt"), encoding: .utf8)
            let cleaned = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-cleaned-expected.txt"), encoding: .utf8)
            let actual = try AutomationDefinition.recipeFixture.transform(recipe)
            fixtureCheck(
                recipe.split(separator: "\n").filter { $0.hasPrefix("- ") }.count == 28,
                "independently count source28 ingredient rows")
            fixtureCheck(cleaned.split(separator: "\n").count == 28, "expected28 ingredient rows")
            check(actual == cleaned, "exact user Markdown recipe cleanup: \(actual.debugDescription)")
            check(
                AutomationDefinition.recipeFixture.input == .document
                    && AutomationDefinition.recipeFixture.output == .editor,
                "cleanup targets current editor")
            check(
                AutomationDefinition.recipeFixture.previewBeforeApply == false
                    && AutomationDefinition.recipeFixture.pinToToolbar == true, "direct cleanup favorite defaults")
            check(
                AutomationDefinition.remindersExample.output == .reminders
                    && AutomationDefinition.remindersExample.id != AutomationDefinition.recipeFixture.id,
                "separate reusable reminder output")
            let noNewKeys = Data(
                "{\"version\":1,\"workflows\":[{\"version\":1,\"id\":\"A931733F-310A-4EBF-9C48-38C59202D586\",\"name\":\"Old name\",\"input\":\"selection\",\"steps\":[],\"output\":\"editor\"}]}"
                    .utf8)
            let legacy = try AutomationLibrary.decode(noNewKeys).workflows[0]
            check(
                legacy.previewBeforeApply == nil && legacy.pinToToolbar == nil,
                "old libraries remain decodable with flags absent")
            var format = AutomationDefinition.recipeFixture
            format.steps = [.init(kind: .removeMarkdownFormatting)]
            check(
                try format.transform("2 * 3 * 4, snake_case, **salt** and *pepper*")
                    == "2 * 3 * 4, snake_case, salt and pepper",
                "formatting preserves multiplication and intraword underscores")
            check(
                try format.transform("[salt](https://example.invalid/a_(b)) (optional)") == "salt (optional)",
                "balanced URL parentheses do not eat ingredient options")
            check(try format.transform("[salt](broken") == "[salt](broken", "malformed links retained")
            check(try format.transform(#"\*literal\*"#) == "*literal*", "escaped stars remain literal")
            var notes = AutomationDefinition.recipeFixture
            notes.steps = [.init(kind: .removeNoteReferences)]
            check(
                try notes.transform("1 cup flour (optional, Note 2) (finely sifted)")
                    == "1 cup flour (optional) (finely sifted)",
                "remove explicit note while preserving parenthetical options")
            check(
                try notes.transform("1 notebook (optional) — 2 eggs") == "1 notebook (optional) — 2 eggs",
                "ordinary note-like words unchanged")
            var marks = AutomationDefinition.recipeFixture
            marks.steps = [.init(kind: .removeCheckboxMarkers)]
            check(
                try marks.transform("▢2 eggs\n☐salt to taste\n[x] pepper\n[ ] ½ cup flour")
                    == "2 eggs\nsalt to taste\npepper\n½ cup flour",
                "checkbox glyphs and ASCII boxes independent of numeric content")
            var filtered = AutomationDefinition.recipeFixture
            filtered.steps = [.init(kind: .keepMarkedListRows)]
            check(
                try filtered.transform("Heading:\n\n▢salt to taste\n▢2 eggs\n") == "▢salt to taste\n▢2 eggs\n",
                "explicit marked-row filter removes structural headers")
            check(
                try filtered.transform("salt to taste\n2 eggs\n½ cup flour") == "salt to taste\n2 eggs\n½ cup flour",
                "unmarked plain lists do not require checkboxes")
            rejects("unmarked continuation never silently lost") {
                _ = try filtered.transform("• 2 eggs\nunmarked continuation\n")
            }
            rejects("optional ingredient cannot be guessed as heading") {
                _ = try filtered.transform("Salt (optional)\n▢2 eggs\n")
            }
            check(try filtered.transform("# Any heading\n▢salt\n") == "▢salt\n", "explicit Markdown heading accepted")
            let plain = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-plain-copy-derived.txt"), encoding: .utf8)
            // G380: the derived plain copy has its own stored expected bytes.
            let plainExpected = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-plain-copy-expected.txt"), encoding: .utf8)
            fixtureCheck(
                plainExpected != cleaned
                    && plainExpected.split(separator: "\n").count == cleaned.split(separator: "\n").count,
                "plain-copy expected fixture differs from the Markdown expected fixture only within a row")
            check(
                try AutomationDefinition.recipeFixture.transform(plain) == plainExpected,
                "configured optional heading removed from derived copy")
            let explicit = plain.replacingOccurrences(of: "Garnish (optional)", with: "# Garnish (optional)")
            check(
                try AutomationDefinition.recipeFixture.transform(explicit) == plainExpected,
                "plain copied28 rows retain quantities after explicit heading markup")
            let native = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-browser-plain-input.txt"), encoding: .utf8)
            let nativeExpected = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-browser-cleaned-expected.txt"), encoding: .utf8)
            check(
                try AutomationDefinition.recipeFixture.transform(native) == nativeExpected,
                "observed native browser copy cleans28 exactly: \(try AutomationDefinition.recipeFixture.transform(native).debugDescription)"
            )
            fixtureCheck(nativeExpected.split(separator: "\n").count == 28, "native expected28 ingredient rows")
            rejects("unknown unmarked ingredient aborts entire transform") {
                _ = try AutomationDefinition.recipeFixture.transform(native + "salt to taste\n")
            }
            var matching = AutomationDefinition.recipeFixture
            matching.steps = [.init(kind: .clearLinesMatching, find: "Ingredients")]
            check(
                try matching.transform("Ingredients\n2 cups Ingredients mix\n") == "\n2 cups Ingredients mix\n",
                "regex filter requires full-line match")
            matching.steps = [.init(kind: .clearLinesMatching, find: "[")]
            rejects("invalid heading regex") { try matching.validate() }
            matching.steps = [.init(kind: .clearLinesMatching, find: "", replacement: "x")]
            rejects("invalid heading parameters") { try matching.validate() }
            var renamed = AutomationDefinition.recipeFixture
            renamed.name = "My chosen label"
            check(
                try renamed.transform(native) == nativeExpected, "configured recipe behavior independent of user name")
            matching.steps = [.init(kind: .clearLinesMatching, find: "(a+)+$")]
            let regexStarted = ProcessInfo.processInfo.systemUptime
            rejects("pathological regex interrupted before applying", message: "exceeded its time limit") {
                _ = try matching.transform(String(repeating: "a", count: 32) + "!")
            }
            check(
                ProcessInfo.processInfo.systemUptime - regexStarted < 10,
                "regex timeout returns well inside the hang guard")
            var prompted = AutomationDefinition.recipeFixture
            prompted.steps = [
                .init(
                    kind: .replaceLiteral, find: "saved", replacement: "default", askForFind: true,
                    askForReplacement: true)
            ]
            var labels: [String] = []
            let resolved = try prompted.resolvingParameters { index, label, value in
                labels.append(label)
                return label == "Text to match" ? "½" : "$()"
            }
            check(
                try resolved?.transform("½ cup") == "$() cup" && labels == ["Text to match", "Replace with"],
                "runtime parameters are ordered literal data")
            check(prompted.steps[0].find == "saved", "runtime parameters do not mutate saved defaults")
            check(
                try prompted.resolvingParameters { _, _, _ in nil } == nil,
                "parameter cancellation returns no runnable definition")
            rejects("runtime empty find rejected") {
                _ = try prompted.resolvingParameters { _, label, _ in label == "Text to match" ? "" : "value" }
            }
            prompted.steps = [.init(kind: .removeBlankLines, askForFind: true)]
            rejects("irrelevant parameter prompt rejected") { try prompted.validate() }
            let control = AutomationRunControl()
            control.cancel()
            rejects("cancelled transform cannot produce output", message: "Automation cancelled") {
                _ = try AutomationDefinition.recipeFixture.transform(native, control: control)
            }
            let progress = AutomationRunControl()
            let progressObservations = AutomationProgressObservations()
            progress.onProgress = { step, _ in progressObservations.record(step) }
            _ = try AutomationDefinition.recipeFixture.transform(native, control: progress)
            check(
                progressObservations.completed.first == 0
                    && progressObservations.completed.last == AutomationDefinition.recipeFixture.steps.count,
                "progress reaches all steps")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "AutomationFiles-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let utf8 = root.appendingPathComponent("sample.txt")
            try Data("café\u{0}👩🏽‍💻".utf8).write(to: utf8)
            check(try AutomationFileInput.read(utf8) == "café\u{0}👩🏽‍💻", "file input preserves Unicode and NUL")
            rejects("file bound") { _ = try AutomationFileInput.read(utf8, limit: 2) }
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: utf8)
            // F72: the error is the system's own reason, and a size message names the limit in force.
            rejects("symlink input is refused as a symbolic link", where: { $0.posixCode == .ELOOP }) {
                _ = try AutomationFileInput.read(link)
            }
            rejects("F72 a missing input file is reported as missing", where: { $0.posixCode == .ENOENT }) {
                _ = try AutomationFileInput.read(root.appendingPathComponent("absent.txt"))
            }
            rejects("F72 an oversized input names the limit that applies", message: "larger than the 2 bytes limit") {
                _ = try AutomationFileInput.read(utf8, limit: 2)
            }
            rejects("F72 a folder is refused as not a regular file", message: "must be a regular file") {
                _ = try AutomationFileInput.readData(root, limit: 1_048_576)
            }
            check(
                AutomationFileInput.describe(limit: 1_048_576) == "1 MiB"
                    && AutomationFileInput.describe(limit: 32 * 1024 * 1024) == "32 MiB"
                    && AutomationFileInput.describe(limit: 65536) == "64 KiB"
                    && AutomationFileInput.describe(limit: 1500) == "1500 bytes",
                "F72 a limit is described in the unit it was given in")
            let fifo = root.appendingPathComponent("fifo")
            try require(mkfifo(fifo.path, 0o600) == 0, "fixture: FIFO created")
            let started = ProcessInfo.processInfo.systemUptime
            rejects("FIFO input rejects without blocking", message: "must be a regular file") {
                _ = try AutomationFileInput.read(fifo)
            }
            check(
                ProcessInfo.processInfo.systemUptime - started < 10, "FIFO rejection returns well inside the hang guard"
            )
            // Friendly literal rules must never reinterpret typed punctuation as regex.
            let literalKinds: [AutomationDefinition.Step.Kind] = [
                .clearLinesEqualTo, .clearLinesContaining, .clearLinesStartingWith
            ]
            for kind in literalKinds {
                var rule = AutomationDefinition.recipeFixture
                rule.steps = [.init(kind: kind, find: "Note")]
                let source = "Note\r\n Note\r\nnote\r\nNote: optional\r\n2 eggs\r\n2 eggs\r\n½–¾ cup café\r\n"
                let expected: String
                switch kind {
                case .clearLinesEqualTo:
                    expected = "\r\n Note\r\nnote\r\nNote: optional\r\n2 eggs\r\n2 eggs\r\n½–¾ cup café\r\n"
                case .clearLinesContaining: expected = "\r\n\r\nnote\r\n\r\n2 eggs\r\n2 eggs\r\n½–¾ cup café\r\n"
                default: expected = "\r\n Note\r\nnote\r\n\r\n2 eggs\r\n2 eggs\r\n½–¾ cup café\r\n"
                }
                check(
                    try rule.transform(source) == expected,
                    "\(kind.rawValue) case-sensitive literal rows preserve CRLF quantities and duplicates")
                rule.steps = [.init(kind: kind, find: "[x].*")]
                let punctuationInput: String
                switch kind {
                case .clearLinesEqualTo: punctuationInput = "[x].*\n[x] pepper\n2 eggs\n"
                case .clearLinesContaining: punctuationInput = "before [x].* after\n[x] pepper\n2 eggs\n"
                default: punctuationInput = "[x].* annotation\n[x] pepper\n2 eggs\n"
                }
                check(
                    try rule.transform(punctuationInput) == "\n[x] pepper\n2 eggs\n",
                    "\(kind.rawValue) brackets dots and stars remain literal data")
                rule.steps = [.init(kind: kind, find: "drop")]
                check(
                    try rule.transform("drop\r\nkeep\nkeep\rdrop") == "\r\nkeep\nkeep\r",
                    "\(kind.rawValue) clears matching content but retains exact mixed separators")
                check(try rule.transform("drop") == "", "\(kind.rawValue) removes final unterminated matching row")
                check(try rule.transform("keep") == "keep", "\(kind.rawValue) preserves missing final newline")
                rule.steps = [.init(kind: kind, find: "")]
                rejects("\(kind.rawValue) rejects empty search text") { try rule.validate() }
                rule.steps = [.init(kind: kind)]
                rejects("\(kind.rawValue) requires search text") { try rule.validate() }
                rule.steps = [.init(kind: kind, find: "x", replacement: "")]
                rejects("\(kind.rawValue) rejects replacement parameter") { try rule.validate() }
                rule.steps = [.init(kind: kind, find: "x", askForReplacement: true)]
                rejects("\(kind.rawValue) rejects replacement prompt") { try rule.validate() }
                rule.steps = [.init(kind: kind, find: "saved", askForFind: true)]
                let promptedRule = try rule.resolvingParameters { _, label, value in
                    check(
                        label == "Text to match" && value == "saved",
                        "\(kind.rawValue) prompts with saved literal default")
                    return "drop"
                }
                check(
                    try promptedRule?.transform("drop\nkeep\n") == "\nkeep\n" && rule.steps[0].find == "saved",
                    "\(kind.rawValue) runtime text changes only invocation")
                check(
                    try rule.resolvingParameters { _, _, _ in nil } == nil,
                    "\(kind.rawValue) prompt cancellation yields no runnable rule")
            }
            var trimming = AutomationDefinition.recipeFixture
            trimming.steps = [.init(kind: .trimWhitespace)]
            check(
                try trimming.transform(" \t½ cup café \t\r\n\t2 eggs\t\n \t \r👩🏽‍💻  \r\n")
                    == "½ cup café\r\n2 eggs\n\r👩🏽‍💻\r\n",
                "trim removes only line-edge whitespace and preserves mixed separators and Unicode")
            check(
                try trimming.transform(" 2  eggs\u{0} \t") == "2  eggs\u{0}",
                "trim preserves interior spacing and NUL content")
            check(
                try trimming.transform("") == "" && trimming.transform("\r\n\n\r") == "\r\n\n\r",
                "trim preserves empty input and empty-line boundaries")
            trimming.steps = [.init(kind: .trimWhitespace, find: "x")]
            rejects("trim rejects unexpected find") { try trimming.validate() }
            trimming.steps = [.init(kind: .trimWhitespace, replacement: "x")]
            rejects("trim rejects unexpected replacement") { try trimming.validate() }
            trimming.steps = [.init(kind: .trimWhitespace, askForFind: true)]
            rejects("trim rejects meaningless runtime find prompt") { try trimming.validate() }
            var friendly = AutomationDefinition.recipeFixture
            friendly.steps = [
                .init(kind: .clearLinesStartingWith, find: "Serves:"), .init(kind: .trimWhitespace),
                .init(kind: .clearLinesEqualTo, find: "Ingredients"),
                .init(kind: .clearLinesContaining, find: "(advertisement)"), .init(kind: .removeBlankLines)
            ]
            let friendlyLibrary = AutomationLibrary(workflows: [friendly])
            check(
                try AutomationLibrary.decode(friendlyLibrary.encoded()) == friendlyLibrary,
                "all friendly rules persist without changing schema or stable IDs")
            check(
                try friendly.transform(
                    "Serves: 4\r\n Ingredients \r\n ½ cup flour \r\n2 eggs\r\n2 eggs\r\ninline (advertisement)\r\n")
                    == "½ cup flour\r\n2 eggs\r\n2 eggs\r\n",
                "ordered friendly-rule recipe pipeline preserves ingredient quantities and duplicates")
            // Sample testing is a pure, bounded transform, even for external-output definitions.
            var sampleOnly = friendly
            sampleOnly.input = .file
            sampleOnly.output = .reminders
            check(
                try sampleOnly.testSample("Serves: 4\n Ingredients \n ½ cup flour \n2 eggs\n2 eggs\n")
                    == "½ cup flour\n2 eggs\n2 eggs\n",
                "sample test uses supplied text only regardless file input or reminder output")
            var emptyRules = AutomationDefinition.recipeFixture
            emptyRules.steps = []
            check(
                try emptyRules.testSample(String(repeating: "a", count: 65536)).utf8.count == 65536,
                "sample accepts exact 64 KiB boundary")
            rejects("sample rejects oversized source before transformation") {
                _ = try emptyRules.testSample(String(repeating: "a", count: 65537))
            }
            let cancelledSample = AutomationRunControl()
            cancelledSample.cancel()
            rejects("sample cancellation applies even with zero rules", message: "Automation cancelled") {
                _ = try emptyRules.testSample("preserved", control: cancelledSample)
            }
            var expanding = AutomationDefinition.recipeFixture
            expanding.steps = Array(repeating: .init(kind: .replaceLiteral, find: "a", replacement: "aa"), count: 100)
            let expansionStarted = ProcessInfo.processInfo.systemUptime
            rejects("sample repeated expansion fails before an oversized intermediate", message: "sample-result limit")
            { _ = try expanding.testSample(String(repeating: "a", count: 65536)) }
            check(
                ProcessInfo.processInfo.systemUptime - expansionStarted < 10,
                "sample exponential expansion rejects well inside the hang guard")
            expanding.steps = [
                .init(kind: .replaceLiteral, find: "a", replacement: String(repeating: "b", count: 1048577))
            ]
            rejects("sample oversized replacement rejected before allocation") { _ = try expanding.testSample("a") }
            expanding.steps = [.init(kind: .replaceLiteral, find: "a", replacement: String(repeating: "b", count: 100))]
            rejects("sample single-step multiplicative expansion preflight") {
                _ = try expanding.testSample(String(repeating: "a", count: 65536))
            }
            expanding.steps = [.init(kind: .replaceLiteral, find: "a", replacement: "aa")]
            check(try expanding.testSample("a") == "aa", "sample permits ordinary growing replacement")
            let cancelDuring = AutomationRunControl()
            cancelDuring.onProgress = { completed, total in if completed == total { cancelDuring.cancel() } }
            rejects("sample observes cancellation between completed steps", message: "Automation cancelled") {
                _ = try expanding.testSample("a", control: cancelDuring)
            }
            let portable = AutomationRuleSet(
                name: "Literal heading cleanup",
                steps: [
                    .init(kind: .clearLinesEqualTo, find: "Ingredients", askForFind: true),
                    .init(kind: .removeBlankLines)
                ])
            let portableData = try portable.encoded()
            let portableDecoded = try AutomationRuleSet.decode(portableData)
            check(
                portableDecoded.name == portable.name && portableDecoded.steps == portable.steps,
                "portable rule file roundtrip preserves ordered rules and parameter flags")
            let portableObject = try JSONSerialization.jsonObject(with: portableData) as! [String: Any]
            check(
                Set(portableObject.keys) == Set(["version", "name", "steps"]),
                "portable rules exclude workflow triggers destinations and external outputs")
            var futurePortable = portable
            futurePortable.version = 2
            rejects("future portable version rejects encoding", message: "Unsupported rule-set version") {
                _ = try futurePortable.encoded()
            }
            rejects("future portable version rejects loading", message: "Unsupported rule-set version") {
                _ = try AutomationRuleSet.decode(JSONEncoder().encode(futurePortable))
            }
            rejects(
                "malformed portable file rejected", where: { ($0 as? JSONInputFailure)?.underlying is DecodingError }
            ) {
                _ = try AutomationRuleSet.decode(Data("{bad".utf8))
            }
            rejects("oversized portable file rejected before decode") {
                _ = try AutomationRuleSet.decode(Data(repeating: 32, count: 1048577))
            }
            var invalidPortable = portable
            invalidPortable.steps = [.init(kind: .clearLinesEqualTo, find: "")]
            rejects("invalid portable rule rejects loading") {
                _ = try AutomationRuleSet.decode(JSONEncoder().encode(invalidPortable))
            }
            invalidPortable.name = ""
            rejects("invalid portable name rejects export") { _ = try invalidPortable.encoded() }
            var bounded = AutomationDefinition.recipeFixture
            bounded.steps = [
                .init(
                    kind: .replaceLiteral, find: "x",
                    replacement: String(repeating: "y", count: AutomationDefinition.maximumTransformBytes + 1))
            ]
            rejects("production replacement rejects oversized output before appending") {
                _ = try bounded.transform("x")
            }
            bounded.steps = []
            rejects("production no-step input remains bounded") {
                _ = try bounded.transform(String(repeating: "x", count: AutomationDefinition.maximumTransformBytes + 1))
            }
            bounded.steps = [.init(kind: .replaceLiteral, find: "x", replacement: "yy")]
            check(
                try bounded.transform("x café x") == "yy café yy",
                "bounded replacement preserves unmatched Unicode and order")
            let cancelledProduction = AutomationRunControl()
            cancelledProduction.cancel()
            rejects("production replacement respects cancellation", message: "Automation cancelled") {
                _ = try bounded.transform("x", control: cancelledProduction)
            }
            rejects("oversized automation configuration rejected at decode", message: "exceeds 32 MiB") {
                _ = try AutomationLibrary.decode(Data(repeating: 32, count: AutomationLibrary.maximumBytes + 1))
            }
            bounded.steps = [.init(kind: .removeMarkdownFormatting)]
            let malformed = String(repeating: "[", count: 20000)
            let malformedStart = ProcessInfo.processInfo.systemUptime
            check(try bounded.transform(malformed) == malformed, "malformed nested brackets remain literal data")
            let balanced = malformed + String(repeating: "]", count: 20000)
            check(try bounded.transform(balanced) == balanced, "balanced nonlink brackets remain literal data")
            check(
                ProcessInfo.processInfo.systemUptime - malformedStart < 10,
                "nested nonlink scan completes well inside the hang guard")
            let activeCancellation = AutomationRunControl()
            let activeText = String(repeating: "[", count: 2 * 1024 * 1024)
            // Cancel from the checkpoint that precedes the only step: the request is then
            // pending while that step runs, with no timer and no dependence on speed.
            let cancellationObservations = AutomationProgressObservations()
            activeCancellation.onProgress = { completed, _ in
                if completed == 0 {
                    activeCancellation.cancel()
                    cancellationObservations.markCancelled()
                }
            }
            rejects("active Markdown transformation observes cancellation", message: "Automation cancelled") {
                _ = try bounded.transform(activeText, control: activeCancellation)
            }
            check(
                cancellationObservations.cancelledAtCheckpoint,
                "active transformation was cancelled from its own progress checkpoint")
            let escapedMalformed = "[" + String(repeating: "\\x", count: 20000)
            check(
                try bounded.transform(escapedMalformed) == escapedMalformed,
                "odd-offset escaped malformed link preserves bytes with threshold checkpoints")
            // Audit package 14. Each group names the finding it guards.
            var rule = AutomationDefinition.recipeFixture
            // F55: the regex budget is charged for regex work, not for the number of lines.
            rule.steps = [
                .init(kind: .clearLinesMatching, find: AutomationDefinition.recipeHeadingPattern),
                .init(kind: .clearLinesMatching, find: AutomationDefinition.colonLabelPattern)
            ]
            // The 100 ms cumulative production budget includes VM scheduling delays.
            // Keep the full timing check on a dedicated Mac and exercise both patterns on hosted CI.
            let sharedRunner = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
            let lineCount = sharedRunner ? 20_000 : 200_000
            if sharedRunner { print("SKIP F55 200,000-line timing case on a shared runner; testing 20,000 lines") }
            let manyLines = String(repeating: "2 cups flour, sifted\n", count: lineCount)
            check(
                try rule.transform(manyLines).utf8.elementsEqual(manyLines.utf8),
                "F55 two heading patterns leave \(lineCount) short non-matching lines unchanged without a false time limit"
            )
            rule.steps = [.init(kind: .clearLinesMatching, find: "(a+)+$")]
            let slowLines = String(repeating: "aaaaaaaaaaaaaaaaaaaaaaaa!\n", count: 5000)
            let slowLinesStarted = ProcessInfo.processInfo.systemUptime
            rejects("F55 a pathological pattern over thousands of lines is still rejected", message: "time limit") {
                _ = try rule.transform(slowLines)
            }
            check(
                ProcessInfo.processInfo.systemUptime - slowLinesStarted < 10,
                "F55 the pathological many-line rejection returns well inside the hang guard")
            // F58 and F110: Keep marked list rows is linear and observes cancellation.
            rule.steps = [.init(kind: .keepMarkedListRows)]
            let markedRows = (0..<100_000).map { "- item \($0)\n" }.joined()
            let markedStarted = ProcessInfo.processInfo.systemUptime
            check(
                try rule.transform(markedRows).utf8.elementsEqual(markedRows.utf8),
                "F58 100,000 distinct marked rows are kept exactly")
            check(
                ProcessInfo.processInfo.systemUptime - markedStarted < 10,
                "F58 Keep marked list rows over 100,000 rows is not quadratic")
            rejects("F58 the first unmarked row is still reported by line number", message: "Line 3 has no list marker")
            { _ = try rule.transform("- a\n\nplain\n- b\nplain again\n") }
            let markedCancel = AutomationRunControl()
            markedCancel.onProgress = { completed, _ in if completed == 0 { markedCancel.cancel() } }
            // Without a cancellation check inside the step the unmarked last row would be reported instead.
            rejects("F110 Keep marked list rows observes a pending cancellation", message: "Automation cancelled") {
                _ = try rule.transform(markedRows + "unmarked last row\n", control: markedCancel)
            }
            // F62: note removal tidies only the lines it changed.
            rule.steps = [.init(kind: .removeNoteReferences)]
            check(
                try rule.transform("    indented code\n\tTabbed") == "    indented code\n\tTabbed",
                "F62 note removal leaves indentation alone on lines without a note")
            check(
                try rule.transform("a  \r\nb (Note 1)\r\n") == "a  \r\nb\r\n",
                "F62 note removal trims only the line whose note was removed")
            check(
                try rule.transform("1/2 tsp herbs (Note 4)") == "1/2 tsp herbs",
                "F62 the gap left by a removed note is still tidied")
            check(
                try AutomationDefinition.recipeFixture.transform("- 2 eggs  \n") == "2 eggs\n",
                "F62 the strict recipe cleanup still trims line edges")
            // F63: a whole-line match is anchored, in validation and in the run alike.
            rule.steps = [.init(kind: .clearLinesMatching, find: "Cups|Cups Metric")]
            check(
                try rule.transform("Cups Metric\n2 Cups Metric flour\n") == "\n2 Cups Metric flour\n",
                "F63 an alternation clears a line its longer branch matches entirely")
            rule.steps = [.init(kind: .clearLinesMatching, find: "(?i)cups")]
            check(try rule.transform("CUPS") == "", "F63 inline flags still apply inside the anchored pattern")
            rule.steps = [.init(kind: .clearLinesMatching, find: "(?x) Cups # label")]
            check(
                try rule.transform("Cups\nCups x") == "\nCups x",
                "F63 a free-spacing pattern ending in a comment still validates and clears its line")
            rule.steps = [.init(kind: .clearLinesMatching, find: #"\QCups"#)]
            check(
                try rule.transform("Cups\nCups x") == "\nCups x",
                "F63 an unterminated quoted literal still validates and clears its line")
            rule.steps = [.init(kind: .clearLinesMatching, find: AutomationDefinition.colonLabelPattern)]
            check(
                try rule.transform("Sauce:\nSauce: 2 tbsp") == "\nSauce: 2 tbsp",
                "F63 the colon-label pattern clears a label and keeps a line with text after the colon")
            // G345: literal rules and dedupe compare bytes, as Find and Remove Duplicate Lines do.
            rule.steps = [.init(kind: .deduplicateLines)]
            check(
                try rule.transform("\u{E9}\ne\u{301}\n").utf8.elementsEqual("\u{E9}\ne\u{301}\n".utf8),
                "G345 dedupe keeps precomposed and decomposed spellings as different rows")
            rule.steps = [.init(kind: .clearLinesContaining, find: "\u{1F469}")]
            check(
                try rule.transform("\u{1F469}\u{200D}\u{1F467}") == "",
                "G345 contains finds a scalar inside a joined emoji sequence")
            rule.steps = [.init(kind: .clearLinesContaining, find: "e")]
            check(try rule.transform("cafe\u{301}") == "", "G345 contains finds the base letter of a decomposed accent")
            rule.steps = [.init(kind: .clearLinesStartingWith, find: "e")]
            check(
                try rule.transform("e\u{301}x") == "", "G345 starts-with matches the base letter of a decomposed accent"
            )
            rule.steps = [.init(kind: .clearLinesEqualTo, find: "\u{E9}")]
            check(
                try rule.transform("e\u{301}").utf8.elementsEqual("e\u{301}".utf8),
                "G345 equal-to does not treat a decomposed spelling as the precomposed text")
            rule.steps = [.init(kind: .trimWhitespace)]
            check(
                try rule.transform("\u{A0}2 eggs\u{A0}") == "2 eggs",
                "G345 trim still removes no-break spaces at line edges")
            rule.steps = [.init(kind: .replaceLiteral, find: "\u{E9}", replacement: "E")]
            check(
                try rule.transform("e\u{301} \u{E9}").utf8.elementsEqual("e\u{301} E".utf8),
                "G345 literal replacement leaves a decomposed spelling untouched")
            // G351: mixed endings that run together are refused, not reordered.
            for kind in [
                AutomationDefinition.Step.Kind.sortLines, .removeBlankLines, .deduplicateLines, .keepMarkedListRows
            ] {
                rule.steps = [.init(kind: kind)]
                rejects(
                    "G351 \(kind.rawValue) refuses CR, CRLF and LF that run together", message: "uniform line endings"
                ) { _ = try rule.transform(kind == .keepMarkedListRows ? "- a\r\r\n\n- b" : "a\r\r\n\nb") }
            }
            rule.steps = [.init(kind: .sortLines)]
            rejects("G351 a longer run of mixed endings is refused", message: "uniform line endings") {
                _ = try rule.transform("a\r\n\r\r\n\n\r\nb")
            }
            check(
                try rule.transform("b\r\n\r\na") == "\r\na\r\nb", "G351 uniform CRLF with an empty line still sorts")
            // G378: Markdown removal does not edit spacing it did not create.
            check(try format.transform("a , b **c**") == "a , b c", "G378 unrelated space before a comma is kept")
            check(try format.transform("x ; y *z*") == "x ; y z", "G378 unrelated space before a semicolon is kept")
            check(
                try format.transform("**salt *, fine***") == "salt, fine",
                "G378 padding before a nested opening delimiter is still removed")
            check(
                try format.transform("salt *, fine*") == "salt, fine",
                "G378 padding before an opening delimiter is still removed")
            check(
                try format.transform("salt _; fine_ and __, x__") == "salt; fine and, x",
                "G378 underscore delimiters take their padding the same way")
            check(
                try format.transform("salt *, fine") == "salt *, fine",
                "G378 an unmatched delimiter keeps its padding")
            // G382: the preview charges one regex budget across all pattern rules, as a run does.
            let catastrophic = String(repeating: "a", count: 32) + "!"
            rule.steps = [
                .init(kind: .clearLinesMatching, find: "(a+)+$"), .init(kind: .clearLinesMatching, find: "Ingredients")
            ]
            rejects("G382 the preview rejects a pathological pattern rule", message: "time limit") {
                _ = try rule.testSample(catastrophic)
            }
            // Find a line that one pattern rule handles in a few milliseconds, then repeat the rule
            // 100 times: one shared 0.1 s budget is exhausted, a fresh budget per rule never is.
            var length = 10, single = 0.0
            rule.steps = [.init(kind: .clearLinesMatching, find: "(a+)+$")]
            while length < 24 {
                let line = String(repeating: "a", count: length) + "!"
                single = .infinity
                for _ in 0..<3 {
                    let began = ProcessInfo.processInfo.systemUptime
                    guard (try? rule.transform(line)) != nil else {
                        single = .infinity
                        break
                    }
                    single = min(single, ProcessInfo.processInfo.systemUptime - began)
                }
                if single >= 0.004 { break }
                length += 1
            }
            try require(single >= 0.004 && single < 0.05, "fixture: one pattern rule takes a few milliseconds")
            rule.steps = Array(repeating: rule.steps[0], count: 100)
            rejects("G382 the preview shares one regex budget across pattern rules", message: "time limit") {
                _ = try rule.testSample(String(repeating: "a", count: length) + "!")
            }
            // F71: a rule that asks for its text when running may be saved with no default.
            for kind in literalKinds + [.clearLinesMatching, .replaceLiteral] {
                var asking = AutomationDefinition.recipeFixture
                asking.steps = [
                    .init(kind: kind, find: "", replacement: kind == .replaceLiteral ? "" : nil, askForFind: true)
                ]
                check((try? asking.validate()) != nil, "F71 \(kind.rawValue) may ask at run time with an empty default")
                asking.steps[0].find = nil
                check((try? asking.validate()) != nil, "F71 \(kind.rawValue) may ask at run time with no default")
                check(
                    try AutomationLibrary.decode(AutomationLibrary(workflows: [asking]).encoded()).workflows == [
                        asking
                    ],
                    "F71 \(kind.rawValue) ask-only rule persists")
                rejects("F71 \(kind.rawValue) run without a value explains what is missing", message: "needs a value") {
                    _ = try asking.transform("text")
                }
                rejects("F71 \(kind.rawValue) test without a value explains what is missing", message: "needs a value")
                { _ = try asking.testSample("text") }
                rejects("F71 \(kind.rawValue) an empty answer at run time is rejected", message: "needs a value") {
                    _ = try asking.resolvingParameters { _, _, _ in "" }
                }
                let answered = try asking.resolvingParameters { _, _, initial in initial.isEmpty ? "drop" : initial }
                check(
                    try answered?.transform("drop\nkeep") == "\nkeep",
                    "F71 \(kind.rawValue) runs with the value supplied at run time")
            }
            let regexRule = AutomationDefinition.Step(kind: .replaceRegex, find: "(雪)([0-9]+)", replacement: "$2·$1")
            let regexSample = try AutomationDefinition.testRules([regexRule], sample: "雪12\r\n👩🏽‍🚀雪3")
            check(regexSample == "12·雪\r\n👩🏽‍🚀3·雪", "Regex Replace uses Find captures and preserves unmatched Unicode")
            let zeroMatches = try AutomationDefinition.testRules([regexRule], sample: "unchanged")
            check(zeroMatches == "unchanged", "Regex Replace with zero matches preserves bytes")
            let zeroWidth = try AutomationDefinition.testRules(
                [.init(kind: .replaceRegex, find: "(?=雪)", replacement: "A")], sample: "雪雪")
            check(zeroWidth == "A雪A雪", "Regex Replace advances after zero-width Unicode matches")
            // Matching has its own timeout. Exercise the preview's byte limit with completed matches.
            let sampleLimit = SizePolicy.standard.automationSample
            let padded = String(repeating: "雪", count: sampleLimit / 3)
            let tail = String(repeating: "a", count: sampleLimit % 3)
            let hits = [
                SearchHit(range: NSRange(location: 0, length: 1), replacement: padded),
                SearchHit(range: NSRange(location: 1, length: 1), replacement: tail)
            ]
            check(
                try SearchCore.replacing("xx", with: hits, maximumResultBytes: sampleLimit) == padded + tail,
                "Regex Replace accepts a complete sample result of exactly 1 MiB")
            rejects("Regex Replace rejects partial sample results", message: "1 MiB") {
                _ = try SearchCore.replacing("xx!", with: hits, maximumResultBytes: sampleLimit)
            }
            // A completed search lets Test Rules exercise the actual 1 MiB policy independently
            // of how long the native matcher takes to format the replacement on this machine.
            let completed = SearchReport(hits: hits, truncated: false, purpose: .allMatches)
            let completedSearch = AutomationRunControl { _, _, _, _ in (completed, 0) }
            let sampleRule = AutomationDefinition.Step(kind: .replaceRegex, find: "x", replacement: "x")
            check(sampleLimit == 1_048_576, "Test Rules uses a 1 MiB UTF-8 result limit")
            check(
                try AutomationDefinition.testRules([sampleRule], sample: "xx", control: completedSearch) == padded
                    + tail,
                "Test Rules accepts a complete Regex Replace result at the byte limit")
            rejects(
                "Test Rules uses the sample byte limit for Regex Replace",
                expecting: SearchFailure.replacementByteLimit(sampleLimit)
            ) {
                _ = try AutomationDefinition.testRules([sampleRule], sample: "xx!", control: completedSearch)
            }
            // When matching exhausts the budget, the command must return that error before assembly.
            let lateSearch = AutomationRunControl { _, _, _, remaining in (completed, remaining + 1) }
            rejects("Test Rules checks the regex deadline before the result size", message: "regex time limit") {
                _ = try AutomationDefinition.testRules([sampleRule], sample: "xx!", control: lateSearch)
            }
            // F188: Swift names say what a rule does; the stored spellings are pinned.
            check(
                AutomationDefinition.Step.Kind.allCases.map(\.rawValue) == [
                    "removeListMarkers", "removeBlankLines", "sortLines", "deduplicateLines", "replaceLiteral",
                    "removeLinesEqualTo", "removeLinesContaining", "removeLinesStartingWith", "trimWhitespace",
                    "removeMatchingLines", "removeMarkdownHeadings", "removeMarkdownFormatting",
                    "removeCheckboxMarkers", "removeNoteReferences", "keepMarkedListRows", "sortLinesLocalized",
                    "replaceRegex", "reuseRules"
                ], "F188 every persisted step spelling and its order is unchanged")
            check(
                AutomationDefinition.Step.Kind.clearLinesEqualTo.rawValue == "removeLinesEqualTo"
                    && AutomationDefinition.Step.Kind.clearLinesContaining.rawValue == "removeLinesContaining"
                    && AutomationDefinition.Step.Kind.clearLinesStartingWith.rawValue == "removeLinesStartingWith"
                    && AutomationDefinition.Step.Kind.clearLinesMatching.rawValue == "removeMatchingLines"
                    && AutomationDefinition.Step.Kind.clearMarkdownHeadings.rawValue == "removeMarkdownHeadings",
                "F188 the clear rules keep their stored remove spellings")
            let storedSpellings = Data(
                #"{"version":1,"workflows":[{"version":1,"id":"A931733F-310A-4EBF-9C48-38C59202D586","name":"Stored","input":"document","output":"editor","steps":[{"kind":"removeLinesEqualTo","find":"a"},{"kind":"removeLinesContaining","find":"b"},{"kind":"removeLinesStartingWith","find":"c"},{"kind":"removeMatchingLines","find":"d"},{"kind":"removeMarkdownHeadings"}]}]}"#
                    .utf8)
            let storedLibrary = try AutomationLibrary.decode(storedSpellings)
            check(
                storedLibrary.workflows[0].steps.map(\.kind) == [
                    .clearLinesEqualTo, .clearLinesContaining, .clearLinesStartingWith, .clearLinesMatching,
                    .clearMarkdownHeadings
                ], "F188 a library written with the stored spellings decodes to the renamed cases")
            let reencoded = String(data: try storedLibrary.encoded(), encoding: .utf8) ?? ""
            check(
                [
                    "removeLinesEqualTo", "removeLinesContaining", "removeLinesStartingWith", "removeMatchingLines",
                    "removeMarkdownHeadings"
                ].allSatisfy { reencoded.contains("\"\($0)\"") } && !reencoded.contains("clear"),
                "F188 encoding writes the stored spellings back")
            check(
                try storedLibrary.workflows[0].transform("a\nxbx\ncc\nd\n# h\nkeep\n") == "\n\n\n\n\nkeep\n",
                "F188 the clear rules empty a matching line and keep its line ending")
            // G347: a locale-aware sort beside the unchanged code-point sort.
            rule.steps = [.init(kind: .sortLines)]
            check(
                try rule.transform("apples\nZucchini\n\u{C9}clairs\nbananas\nitem 10\nitem 9\n")
                    == "Zucchini\napples\nbananas\nitem 10\nitem 9\n\u{C9}clairs\n",
                "G347 the default sort is still code-point order")
            rule.steps = [.init(kind: .sortLinesLocalized)]
            check(
                try rule.transform("apples\r\nZucchini\r\n\u{C9}clairs\r\nbananas\r\nitem 10\r\nitem 9")
                    == "apples\r\nbananas\r\n\u{C9}clairs\r\nitem 9\r\nitem 10\r\nZucchini",
                "G347 the locale sort puts case and accents second and numbers by value")
            check(
                try rule.transform("e\u{301}\n\u{E9}\ne\u{301}\n").utf8.elementsEqual(
                    "e\u{301}\ne\u{301}\n\u{E9}\n".utf8)
                    && rule.transform("\u{E9}\ne\u{301}\n").utf8.elementsEqual("e\u{301}\n\u{E9}\n".utf8),
                "G347 lines the locale treats as equal get one fixed order and keep their bytes")
            rejects("G347 the locale sort refuses mixed line endings", message: "uniform line endings") {
                _ = try rule.transform("b\r\na\n")
            }
            check(
                try AutomationLibrary.decode(AutomationLibrary(workflows: [rule]).encoded()).workflows[0].steps
                    == [.init(kind: .sortLinesLocalized)], "G347 the locale sort rule persists")
            rule.steps = [.init(kind: .sortLinesLocalized, find: "x")]
            rejects("G347 the locale sort takes no parameter") { try rule.validate() }
            let sortCancel = AutomationRunControl()
            let sortObservations = AutomationProgressObservations()
            sortCancel.onProgress = { completed, _ in
                if completed == 0 { sortCancel.cancel() } else { sortObservations.markComparison() }
            }
            rule.steps = [.init(kind: .sortLinesLocalized)]
            rejects("G347 the locale sort observes cancellation", message: "Automation cancelled") {
                _ = try rule.transform((0..<20_000).map { "row \(20_000 - $0)\n" }.joined(), control: sortCancel)
            }
            check(!sortObservations.comparisonsSeen, "G347 a cancelled sort never reports its step complete")
            check(
                LineOrder.codePointAscending("Z", "a") && !LineOrder.localizedAscending("Z", "a")
                    && LineOrder.localizedAscending("item 9", "item 10")
                    && !LineOrder.codePointAscending("item 9", "item 10"),
                "G347 the shared comparators differ exactly on case and numbers")
            // G376: no recipe automation is shipped; the fixture stands in for a user's strict cleanup.
            check(
                AutomationDefinition.recipeFixture.id != RetiredFactoryAutomation.id
                    && !RetiredFactoryAutomation.isUntouched(.recipeFixture),
                "the recipe fixture is not the retired factory automation")
            let userSample = try String(
                contentsOf: fixtures.appendingPathComponent("recipe-user-sample1-input.txt"), encoding: .utf8)
            rejects(
                "G376 the strict cleanup refuses a list that mixes marked and unmarked rows", message: "no list marker"
            ) { _ = try AutomationDefinition.recipeFixture.transform(userSample) }
            check(
                AutomationDefinition.recipeFixture.steps.first?.find == AutomationDefinition.recipeHeadingPattern,
                "G376 the strict cleanup uses the one named heading pattern")
            // G377: templates are bundled rule files with no sample-specific text.
            let templateFolder = TestPaths.resources.appendingPathComponent("AutomationTemplates")
            check(
                Set(try FileManager.default.contentsOfDirectory(atPath: templateFolder.path))
                    == Set(AutomationTemplates.resourceNames.map { $0 + ".rules.json" }),
                "G377 every bundled template file is listed and every listed template exists")
            let bundled = AutomationTemplates.loadAll()
            check(
                bundled.problems.isEmpty && bundled.sets.count == AutomationTemplates.resourceNames.count,
                "G377 every bundled template decodes and validates: \(bundled.problems)")
            check(
                bundled.sets.map(\.name) == [
                    "Trim and remove empty lines", "Sort unique lines", "Recipe ingredient cleanup"
                ], "G377 the template names and order are unchanged")
            check(
                bundled.sets.count == 3
                    && bundled.sets[0].steps == [.init(kind: .trimWhitespace), .init(kind: .removeBlankLines)]
                    && bundled.sets[1].steps == [.init(kind: .sortLines), .init(kind: .deduplicateLines)],
                "G377 the two general templates keep their rules")
            if bundled.sets.count == 3 {
                let recipeTemplate = bundled.sets[2].steps
                check(
                    recipeTemplate.prefix(2).map(\.find) == [
                        AutomationDefinition.recipeHeadingPattern, AutomationDefinition.colonLabelPattern
                    ], "G377 the recipe template uses the two named patterns")
                check(
                    recipeTemplate.map(\.kind) == [
                        .clearLinesMatching, .clearLinesMatching, .clearMarkdownHeadings, .removeListMarkers,
                        .removeMarkdownFormatting, .removeCheckboxMarkers, .removeNoteReferences, .trimWhitespace,
                        .removeBlankLines
                    ] && recipeTemplate.dropFirst(2).allSatisfy { $0.find == nil && $0.replacement == nil },
                    "G377 the recipe template holds only general rules")
            }
            rejects("G377 a missing template is an error, not an empty rule list") {
                _ = try AutomationTemplates.load("no-such-template")
            }
            // F141: clipboard HTML becomes text by a local scan; nothing is rendered or fetched.
            func html(_ text: String) -> String? { AutomationHTMLText.plainText(from: Data(text.utf8)) }
            check(
                html(
                    #"<ul><li>2 eggs</li><li>½ cup flour</li></ul><img src="http://127.0.0.1:1/x.png"><script>alert("x")</script>"#
                ) == "2 eggs\n½ cup flour\n", "F141 list items become rows; images and scripts leave nothing behind")
            check(
                html("<p>a &amp; b &lt;c&gt; &quot;d&quot; &#233; &#xE9; &nbsp;e &bogus; &#0; x&y</p>")
                    == "a & b <c> \"d\" \u{E9} \u{E9} \u{A0}e &bogus; &#0; x&y\n",
                "F141 basic character references are decoded and unknown ones are kept as text")
            check(
                html("<div>one<br>two<br/><br>three</div><h2>Head</h2><table><tr><td>a</td><td>b</td></tr></table>")
                    == "one\ntwo\n\nthree\nHead\nab\n", "F141 line breaks and block ends become line endings")
            check(
                html(
                    "<html><head><title>T</title><style>p{color:red}</style></head><body><style>x{}</style>  keep \n  this  <!-- not <b>this</b> --></body></html>"
                ) == "keep this", "F141 head, style and comments are dropped and white space is collapsed")
            check(
                html("<head><meta charset=utf-8><body><p title=\"a > b\">kept</p>") == "kept\n",
                "F141 an unclosed head ends at body and a quoted > does not end a tag")
            check(html("<pre>a\n  b</pre>c") == "a\n  b\nc", "F141 preformatted text keeps its spacing")
            check(
                html("2 < 3 and <notclosed") == "2 < 3 and", "F141 a bare < is text and an unterminated tag is dropped")
            check(
                html("text<script>never closed") == "text" && html("a<!-- never closed") == "a",
                "F141 unterminated script and comment content never becomes text")
            check(
                html("<img src=\"x.png\">") == nil && html("") == nil && html("<p> \n </p>") == nil,
                "F141 markup with no text yields nothing")
            check(
                AutomationHTMLText.plainText(from: Data([0xFF, 0xFE]) + "<b>hi</b>".data(using: .utf16LittleEndian)!)
                    == "hi"
                    && AutomationHTMLText.plainText(from: Data([0xEF, 0xBB, 0xBF]) + Data("<i>hi</i>".utf8)) == "hi"
                    && AutomationHTMLText.plainText(from: Data([0xC3, 0x28])) == nil,
                "F141 UTF-16 and UTF-8 byte order marks are accepted and invalid bytes are refused")
            check(
                html("<SCRIPT type='x'>var a = '</p>';</SCRIPT><P>ok</P>") == "ok\n",
                "F141 tag names are matched without regard to case")
            Checks.section("audit package 15: rule editor support") {
                typealias Step = AutomationDefinition.Step
                let kinds = Step.Kind.allCases
                // G383: Test Rules is independent of the automation's name; Save is not.
                check(
                    try AutomationDefinition.testRules(
                        friendly.steps, sample: "Serves: 4\n Ingredients \n ½ cup flour \n2 eggs\n2 eggs\n")
                        == "½ cup flour\n2 eggs\n2 eggs\n", "G383 rule preview is independent of the workflow name")
                var blankName = friendly
                blankName.name = ""
                rejects("G383 definition with blank name still fails validate", message: "needs a name") {
                    try blankName.validate()
                }
                rejects("G383 a sample test of a blank-named definition still fails", message: "needs a name") {
                    _ = try blankName.testSample("x")
                }
                rejects("G383 the rule preview keeps the 64 KiB sample limit", message: "64 KiB") {
                    _ = try AutomationDefinition.testRules([], sample: String(repeating: "a", count: 65537))
                }
                let cancelledPreview = AutomationRunControl()
                cancelledPreview.cancel()
                rejects("G383 the rule preview honours cancellation", message: "Automation cancelled") {
                    _ = try AutomationDefinition.testRules([], sample: "x", control: cancelledPreview)
                }
                // G387: one list of find-accepting kinds, used by validation.
                check(
                    Set(kinds.filter(\.acceptsFind)) == [
                        .replaceLiteral, .replaceRegex, .clearLinesMatching, .clearLinesEqualTo, .clearLinesContaining,
                        .clearLinesStartingWith
                    ] && kinds.filter(\.acceptsReplacement) == [.replaceLiteral, .replaceRegex],
                    "G387 the kinds that take text to match and a replacement are listed once on the kind")
                for kind in kinds {
                    let withFind = Step(kind: kind, find: "x", replacement: kind.acceptsReplacement ? "y" : nil)
                    check(
                        ((try? withFind.validate()) != nil) == kind.acceptsFind,
                        "G387 \(kind.rawValue): validation accepts text to match exactly when the kind does")
                    let asking = Step(kind: kind, find: kind.acceptsFind ? "x" : nil, askForReplacement: true)
                    check(
                        (try? asking.validate()) == nil || kind.acceptsReplacement,
                        "G387 \(kind.rawValue): a replacement prompt is refused unless the kind takes a replacement")
                }
                check(
                    Step.configured(
                        kind: .trimWhitespace, find: "", replacement: "", askForFind: false, askForReplacement: false,
                        from: Step(kind: .trimWhitespace)) == Step(kind: .trimWhitespace),
                    "G387 a rule saved unchanged equals the rule that was opened")
                for step in AutomationDefinition.recipeFixture.steps + [
                    Step(kind: .replaceLiteral, find: "a", replacement: ""),
                    Step(kind: .clearLinesEqualTo, find: "", askForFind: true),
                    Step(kind: .replaceLiteral, find: "a", replacement: "b", askForFind: false, askForReplacement: true)
                ] {
                    check(
                        Step.configured(
                            kind: step.kind, find: step.find ?? "", replacement: step.replacement ?? "",
                            askForFind: step.askForFind == true, askForReplacement: step.askForReplacement == true,
                            from: step) == step, "G387 \(step.summary) round-trips unchanged through the rule dialog")
                }
                let offFlags = Step.configured(
                    kind: .replaceLiteral, find: "a", replacement: "b", askForFind: false, askForReplacement: false,
                    from: Step(kind: .removeBlankLines))
                check(
                    offFlags.askForFind == nil && offFlags.askForReplacement == nil,
                    "G387 a prompt flag that is off is left out, not written as false")
                let exportedOff = String(
                    data: try AutomationRuleSet(name: "n", steps: [offFlags]).encoded(), encoding: .utf8)!
                check(
                    !exportedOff.contains("askFor"), "G387 an exported rule with no prompts carries no prompt keys")
                let changedKind = Step.configured(
                    kind: .trimWhitespace, find: "left over", replacement: "left over", askForFind: true,
                    askForReplacement: true, from: Step(kind: .replaceLiteral, find: "a", replacement: "b"))
                check(
                    changedKind == Step(kind: .trimWhitespace),
                    "G387 fields and prompts the chosen kind does not take are dropped")
                let explicitFalse = Data(
                    #"{"version":1,"name":"old","steps":[{"kind":"trimWhitespace","askForFind":false,"askForReplacement":false}]}"#
                        .utf8)
                check(
                    try AutomationRuleSet.decode(explicitFalse).steps
                        == [Step(kind: .trimWhitespace, askForFind: false, askForReplacement: false)],
                    "G387 an old file with explicit false prompt flags still decodes")
                rejects("G387 a single rule validates without a probe definition", message: "needs text to match") {
                    try Step(kind: .clearLinesContaining, find: "").validate()
                }
                rejects("G387 a rule that asks with no value is named as this rule when it has no position") {
                    try Step(kind: .clearLinesContaining, find: "", askForFind: true).validate(requiringValues: true)
                }
                // G381: the JSON reference and the messages are generated from the kinds.
                let reference = AutomationDefinition.ruleKindReference
                check(
                    kinds.allSatisfy { reference.contains($0.rawValue + " — " + $0.label) },
                    "G381 the Advanced JSON reference lists every rule kind with its label")
                check(
                    reference.components(separatedBy: "\n").count == kinds.count,
                    "G381 the reference has one line for each kind")
                check(
                    Set(kinds.map(\.label)).count == kinds.count && Set(kinds.map(\.rawValue)).count == kinds.count,
                    "G381 every rule kind has its own label")
                let help = AutomationDefinition.advancedHelp
                check(
                    help.contains("askForFind") && help.contains("askForReplacement") && help.contains("favorite")
                        && help.contains(AutomationDefinition.favoriteHelp)
                        && help.contains("Favorites appear first in the Automations drop-down")
                        && !help.contains("adds its toolbar button")
                        && help.contains("No automation runs when saved or imported."),
                    "G381 the Advanced JSON help names prompt fields, working favorite buttons and no implicit execution"
                )
                rejects(
                    "G381 a stray find on a kind that takes none is reported with the kind's label",
                    message: "“Trim spaces at line edges” (trimWhitespace in JSON) takes no text to match"
                ) { try Step(kind: .trimWhitespace, find: "x").validate() }
                rejects(
                    "G381 a pattern error names the rule by its label and JSON kind",
                    message: "“Clear lines matching a pattern (advanced)” (removeMatchingLines in JSON)"
                ) { try Step(kind: .clearLinesMatching, find: "[").validate() }
                rejects(
                    "G381 a literal line rule with a replacement is reported for that kind",
                    message: "“Clear lines equal to text” (removeLinesEqualTo in JSON) needs text to match"
                ) { try Step(kind: .clearLinesEqualTo, find: "x", replacement: "y").validate() }
                // G381: a run-time prompt uses the names the rule dialog uses.
                var promptLabels: [String] = []
                var asking = AutomationDefinition.recipeFixture
                asking.steps = [
                    Step(kind: .clearLinesMatching, find: "a+", askForFind: true),
                    Step(kind: .replaceLiteral, find: "x", replacement: "y", askForFind: true, askForReplacement: true)
                ]
                _ = try asking.resolvingParameters { _, label, value in
                    promptLabels.append(label)
                    return value
                }
                check(
                    promptLabels == ["Pattern", "Text to match", "Replace with"]
                        && promptLabels[0] == Step.Kind.clearLinesMatching.findTitle
                        && promptLabels[2] == Step.Kind.replacementTitle,
                    "G381 run-time prompts are labelled as the rule dialog labels the same fields")
                // G389: the reference document's table cannot drift from the kinds.
                let rulesDocument = try String(
                    contentsOf: TestPaths.repoRoot.appendingPathComponent("docs/AUTOMATION-RULES.md"), encoding: .utf8)
                check(
                    kinds.allSatisfy { rulesDocument.contains("| \($0.label) | `\($0.rawValue)` |") },
                    "G389 the rules reference lists every kind with its builder label and JSON name")
                for kind in kinds {
                    let row = rulesDocument.components(separatedBy: "\n").first {
                        $0.contains("| `\(kind.rawValue)` |")
                    }
                    check(
                        (row?.contains("`find`") == true) == kind.acceptsFind
                            && (row?.contains("`replacement`") == true) == kind.acceptsReplacement,
                        "G389 \(kind.rawValue): the reference names exactly the parameters the kind takes")
                }
                // G386: a row shows the replacement and the prompt flags.
                check(
                    Step(kind: .replaceLiteral, find: "x", replacement: "y").summary
                        == "Find and replace text  ·  “x” → “y”", "G386 a replace rule's row shows its replacement")
                check(
                    Step(kind: .replaceLiteral, find: "x", replacement: "").summary
                        != Step(kind: .replaceLiteral, find: "x", replacement: "z").summary,
                    "G386 replace rules with the same text to match are told apart by their rows")
                check(
                    Step(kind: .clearLinesEqualTo, find: "a\nb", askForFind: true).summary
                        == "Clear lines equal to text  ·  “a↵b”  ·  asks for the text when run"
                        && Step(
                            kind: .replaceLiteral, find: "x", replacement: "y", askForFind: true,
                            askForReplacement: true
                        ).summary.hasSuffix("asks for both when run")
                        && Step(kind: .replaceLiteral, find: "x", replacement: "y", askForReplacement: true).summary
                            .hasSuffix("asks for the replacement when run"),
                    "G386 a row marks a rule that asks for its values when run")
                check(
                    Step(kind: .removeBlankLines).summary == "Remove empty lines"
                        && Step.Kind.sortLines.label == "Sort lines (case-sensitive)"
                        && Step.Kind.clearLinesMatching.findTitle == "Pattern"
                        && Step.Kind.replaceLiteral.findTitle == "Text to match",
                    "G386 the sort rule says it is case-sensitive and the pattern rule calls its field Pattern")
                // G379: the rule list as a value.
                func rule(_ text: String) -> Step { Step(kind: .clearLinesEqualTo, find: text) }
                var list = RuleListDraft([rule("a"), rule("b"), rule("c")])
                check(list.selected == 0 && !list.canMoveUp && list.canMoveDown, "G379 a list opens on its first rule")
                check(
                    list.duplicateSelected() && list.steps.map(\.find) == ["a", "a", "b", "c"] && list.selected == 1,
                    "G379 duplicate inserts after the selected rule and selects the copy")
                check(
                    list.moveSelectedDown() && list.moveSelectedDown() && list.steps.map(\.find) == ["a", "b", "c", "a"]
                        && list.selected == 3, "G379 move down carries the selection with the rule")
                check(
                    !list.moveSelectedDown() && !list.canMoveDown && list.selected == 3,
                    "G379 the last rule cannot move down")
                check(
                    list.moveSelectedUp() && list.selected == 2 && list.steps.map(\.find) == ["a", "b", "a", "c"],
                    "G379 move up carries the selection with the rule")
                list.select(3)
                check(
                    list.removeSelected() && list.steps.map(\.find) == ["a", "b", "a"] && list.selected == 2,
                    "G379 removing the last rule clamps the selection to the new last rule")
                list.select(0)
                check(
                    list.removeSelected() && list.selected == 0 && list.steps.map(\.find) == ["b", "a"]
                        && !list.moveSelectedUp(),
                    "G379 removing the first rule keeps the selection on the first row")
                list.select(-1)
                check(
                    list.selected == nil && !list.removeSelected() && !list.duplicateSelected()
                        && !list.moveSelectedUp()
                        && !list.moveSelectedDown() && !list.replaceSelected(with: rule("z"))
                        && list.steps.map(\.find) == ["b", "a"], "G379 with no selection nothing is changed")
                list.select(7)
                check(list.selected == nil, "G379 a row that does not exist is no selection")
                check(
                    list.add(rule("new")) && list.selected == 2 && list.steps.last == rule("new"),
                    "G379 a new rule goes last and is selected")
                check(
                    list.replaceSelected(with: rule("edited")) && list.steps.map(\.find) == ["b", "a", "edited"]
                        && list.selected == 2, "G379 an edited rule replaces the selected one in place")
                check(
                    list.removeSelected() && list.removeSelected() && list.removeSelected() && list.steps.isEmpty
                        && list.selected == nil && !list.removeSelected(),
                    "G379 removing every rule leaves an empty list with no selection")
                var full = RuleListDraft(Array(repeating: rule("r"), count: RuleListDraft.maximumRules - 1))
                check(full.canAdd && full.canDuplicate, "G379 one below the limit a rule can still be added")
                check(
                    full.duplicateSelected() && full.steps.count == 100 && !full.canAdd && !full.canDuplicate,
                    "G379 the hundredth rule closes Add and Duplicate")
                check(
                    !full.add(rule("x")) && !full.duplicateSelected() && full.steps.count == 100,
                    "G379 the 100-rule limit refuses a further rule")
                check(
                    (try? AutomationDefinition(
                        id: UUID(), name: "n", input: .document, steps: full.steps, output: .editor
                    ).validate()) != nil, "G379 a list at the limit is a valid automation")
                full.replaceAll(with: [])
                check(full.steps.isEmpty && full.selected == nil, "G379 loading an empty rule set clears the selection")
                full.replaceAll(with: [rule("a"), rule("b")])
                check(full.selected == 0, "G379 loaded rules select the first rule")
                check(RuleListDraft([]).selected == nil, "G379 an empty list has no selection")
                // G379 and G385: which test outcome may be shown.
                var preview = RulePreviewState()
                check(!preview.invalidate(), "G385 with nothing shown and nothing running there is nothing stale")
                let first = preview.begin()
                check(preview.isRunning && !preview.showsOutcome, "G379 a started test is running")
                check(preview.invalidate(), "G379 an edit during a test is something to report as stale")
                check(!preview.finish(first), "G379 a result that arrives after an edit is refused")
                check(!preview.invalidate(), "G385 a refused result leaves nothing stale")
                let second = preview.begin(), third = preview.begin()
                check(second != third && !preview.finish(second), "G379 an earlier test's result is refused")
                check(
                    preview.finish(third) && preview.showsOutcome && !preview.isRunning,
                    "G379 the current test's result is accepted")
                check(!preview.finish(third), "G379 a result is accepted once")
                check(
                    preview.invalidate() && !preview.showsOutcome,
                    "G379 an edit after a shown result makes it stale")
                // G388: what Load Rules → Import File makes of a file.
                let ruleFile = try AutomationRuleSet(name: "Heading cleanup", steps: [rule("Ingredients")]).encoded()
                let importedRules = try AutomationRuleImport.ruleSets(from: ruleFile)
                check(
                    !importedRules.fromLibrary && importedRules.sets.count == 1
                        && importedRules.sets[0].name == "Heading cleanup"
                        && importedRules.sets[0].steps == [rule("Ingredients")], "G388 a rule file imports as its rules"
                )
                var twoAutomations = AutomationLibrary(workflows: [.recipeFixture, .remindersExample])
                twoAutomations.workflows[1].destinationID = "list-identifier"
                let importedLibrary = try AutomationRuleImport.ruleSets(from: twoAutomations.encoded())
                check(
                    importedLibrary.fromLibrary
                        && importedLibrary.sets.map(\.name) == twoAutomations.workflows.map(\.name)
                        && importedLibrary.sets.map(\.steps) == twoAutomations.workflows.map(\.steps),
                    "G388 a library export is recognised and offers each automation's rules")
                rejects("G388 an empty library export has no rules to load", message: "holds no automations") {
                    _ = try AutomationRuleImport.ruleSets(from: AutomationLibrary(workflows: []).encoded())
                }
                for (text, what) in [("{bad", "malformed JSON"), ("[1,2]", "other JSON"), ("plain text", "plain text")]
                {
                    rejects("G388 \(what) is reported as not a rule file", message: "not a rule file") {
                        _ = try AutomationRuleImport.ruleSets(from: Data(text.utf8))
                    }
                }
                let blankNamed = Data(#"{"version":1,"name":"  ","steps":[{"kind":"removeBlankLines"}]}"#.utf8)
                check(
                    try AutomationRuleImport.ruleSets(from: blankNamed).sets.first?.name
                        == AutomationRuleImport.fallbackName, "G388 a rule file with a blank name still imports")
                rejects("G388 a blank name still refuses the strict rule-file decode", message: "needs a name") {
                    _ = try AutomationRuleSet.decode(blankNamed)
                }
                rejects("G388 an invalid rule in an imported file is still refused", message: "needs text to match") {
                    _ = try AutomationRuleImport.ruleSets(
                        from: Data(
                            #"{"version":1,"name":"n","steps":[{"kind":"removeLinesContaining","find":""}]}"#.utf8))
                }
                rejects("G388 a future rule-set version is still refused on import", message: "Unsupported rule-set") {
                    _ = try AutomationRuleImport.ruleSets(from: Data(#"{"version":2,"name":"n","steps":[]}"#.utf8))
                }
                rejects("G388 an oversized file is refused before decoding", message: "at most 1 MiB") {
                    _ = try AutomationRuleImport.ruleSets(from: Data(repeating: 32, count: 1_048_577))
                }
                // G364: the presets a new installation starts with, for the explicit restore.
                check(
                    AutomationDefinition.firstRunPresets == [AutomationDefinition.remindersExample],
                    "G364 the only first-run preset is Add to Reminders")
                let inserted = AutomationDefinition.insertableExample()
                check(
                    inserted.id != AutomationDefinition.insertableExample().id
                        && inserted.id != RetiredFactoryAutomation.id && inserted.name == "Trim and remove empty lines"
                        && inserted.steps.map(\.kind) == [.trimWhitespace, .removeBlankLines]
                        && (try? inserted.validate()) != nil,
                    "Insert Example is a general automation under a new identifier each time")
            }
            Checks.section("retiring the untouched factory recipe") { try retiredFactoryRecipe() }
            Checks.summary {
                "PASS AutomationChecks: \(Checks.count) assertions (pure core; native UI and external outputs not covered)"
            }
        }
    }
}

private enum ProgressReentryFailure: Error { case unknownMode }

/// Only this fixture's complete mutable observation state is protected by its lock.
private final class AutomationProgressObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [Int] = []
    private var cancelled = false
    private var compared = false
    func record(_ step: Int) {
        lock.lock()
        steps.append(step)
        lock.unlock()
    }
    func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
    func markComparison() {
        lock.lock()
        compared = true
        lock.unlock()
    }
    var completed: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return steps
    }
    var cancelledAtCheckpoint: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
    var comparisonsSeen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return compared
    }
}

private final class AutomationProgressCapture: Sendable {
    let control: AutomationRunControl
    let done: DispatchSemaphore
    init(control: AutomationRunControl, done: DispatchSemaphore) {
        self.control = control
        self.done = done
    }
    deinit {
        control.cancel()
        done.signal()
    }
}
