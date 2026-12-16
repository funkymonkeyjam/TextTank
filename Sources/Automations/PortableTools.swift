// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A transfer contains only the fields explicitly listed here. Local identities,
/// bindings, examples and saved destinations never participate in its encoding.
package struct PortableTools: Sendable {
    package static let maximumBytes = 4 * 1024 * 1024
    package struct Row: Sendable {
        package let name: String
        package let kind: String
        package let detail: String
        package let proposedName: String
        package let conflict: Bool
        package let issue: String?
        package var requiredRows: [Int] = []
    }

    private struct File: Codable {
        let version: Int
        let items: [Item]
    }

    private enum Item: Codable, Sendable {
        case snippet(name: String, body: String)
        case automation(
            name: String, input: AutomationDefinition.Input, output: AutomationDefinition.Output,
            rules: [AutomationDefinition.Step])

        var name: String {
            switch self {
            case .snippet(let name, _), .automation(let name, _, _, _): return name
            }
        }
        var isSnippet: Bool {
            if case .snippet = self { return true }
            return false
        }
        var kind: String { isSnippet ? "Snippet" : "Automation" }
        // Keep the original Unicode, including emoji joiners. Ignore hidden
        // distinctions only when matching names, never when saving the text.
        static func hidden(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.generalCategory == .format
                || scalar == "\u{2800}"
        }
        static func mark(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .spacingMark, .nonspacingMark, .enclosingMark: return true
            default: return false
            }
        }
        var safeName: Bool {
            guard name.utf8.count <= 1024 else { return false }
            var visible = false
            for scalar in name.unicodeScalars {
                let properties = scalar.properties
                if properties.isBidiControl || properties.generalCategory == .control || scalar == "\u{2028}"
                    || scalar == "\u{2029}"
                {
                    return false
                }
                if !properties.isWhitespace && !Self.hidden(scalar) && !Self.mark(scalar) { visible = true }
            }
            return visible
        }
        static func folded(_ value: String) -> String {
            var scalars = String.UnicodeScalarView()
            for scalar in value.unicodeScalars where !hidden(scalar) { scalars.append(scalar) }
            return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        func key(_ candidate: String) -> String { kind + Self.folded(candidate) }

        // Match AutomationController.rebuild, including the transient Stop item.
        static let commands = Set(
            [
                "Run Automation…", "Manage Automations…",
                Strings.text("portable.import", "Import Snippets and Automations…"),
                Strings.text("portable.export", "Export Snippets and Automations…"),
                "Send Unchecked Markdown Tasks to Reminders…",
                Strings.text("reminders.suggestions.stop", "Stop Suggesting Tasks"),
                Strings.text("reminders.suggestions.menu", "Suggest Tasks from Selection…"),
                "Review Reminder Export History…", "Restore Default Automations…"
            ].flatMap { title in
                let key = folded(title)
                return title.hasSuffix("…") ? [key, String(key.dropLast()) + "..."] : [key]
            })

        static func escaped(_ scalar: Unicode.Scalar) -> String {
            let category = scalar.properties.generalCategory
            return scalar.escaped(
                asASCII: hidden(scalar) || mark(scalar) || category == .lineSeparator
                    || category == .paragraphSeparator || category == .control)
        }
        static func display(_ value: String) -> String {
            value.unicodeScalars.map(escaped).joined()
        }
        var links: [UUID] {
            guard case .automation(_, _, _, let rules) = self else { return [] }
            return rules.compactMap(\.sourceAutomation)
        }

        func remapping(_ ids: [UUID: UUID]) throws -> Self {
            guard case .automation(let name, let input, let output, var rules) = self else { return self }
            for index in rules.indices {
                guard let source = rules[index].sourceAutomation else { continue }
                guard let target = ids[source] else {
                    throw AutomationError.invalid(
                        "Include every linked automation with the rules that use it. Nothing was saved.")
                }
                rules[index].sourceAutomation = target
            }
            return .automation(name: name, input: input, output: output, rules: rules)
        }

        func add(
            as newName: String, id: UUID, to snippets: inout SnippetLibrary, _ automations: inout AutomationLibrary
        ) {
            switch self {
            case .snippet(_, let body):
                snippets.snippets.append(SavedSnippet(name: newName, body: body))
            case .automation(_, let input, let output, let rules):
                automations.workflows.append(
                    AutomationDefinition(
                        id: id, name: newName,
                        input: input, steps: rules, output: output, previewBeforeApply: true))
            }
        }

        /// DS-80–84, DS-97. Escape literal quotes, control and direction changes.
        /// The review never interprets a field as a template or evaluates a rule.
        func contents(targets: [UUID: String]) throws -> String {
            var result = isSnippet ? "Snippet “\(Self.display(name))”" : "Automation “\(Self.display(name))”"
            func quote(_ value: String) throws -> String {
                guard value.utf8.count <= itemLimit else { throw tooLarge }
                var text = "\""
                for scalar in value.unicodeScalars {
                    text += Self.escaped(scalar)
                    guard text.utf8.count <= itemLimit else { throw tooLarge }
                }
                return text + "\""
            }
            switch self {
            case .snippet(_, let body):
                result += "\nText  \(try quote(body))"
            case .automation(_, let input, let output, let rules):
                result += "\nInput  \(input.displayName)\nOutput  \(output.displayName)"
                if rules.isEmpty {
                    result += "\n" + Strings.text("portable.noRules", "No rules. The input passes through unchanged.")
                }
                for (index, rule) in rules.enumerated() {
                    result += "\n\n\(index + 1). \(rule.kind.label)"
                    if let source = rule.sourceAutomation {
                        guard let target = targets[source] else {
                            throw AutomationError.invalid("A linked automation is unavailable. Check the saved rules.")
                        }
                        result += "\nInclude " + target + ". Only its rules are reused."
                    }
                    if let find = rule.find { result += "\n\(rule.kind.findTitle)  \(try quote(find))" }
                    if rule.askForFind == true { result += "\nAsk for text when running" }
                    if let replacement = rule.replacement { result += "\nReplace with  \(try quote(replacement))" }
                    if rule.askForReplacement == true { result += "\nAsk for replacement when running" }
                    guard result.utf8.count <= itemLimit else { throw tooLarge }
                }
            }
            guard result.utf8.count <= itemLimit else { throw tooLarge }
            return result
        }
    }

    private static let itemLimit = 256 * 1024
    private static let tooLarge = AutomationError.invalid(
        "An item exceeds 256 KiB of review text. Shorten it or skip it. Nothing was saved.")
    private let items: [Item]
    private let local: AutomationLibrary?
    // A file-scoped token denotes its row, never a source or destination library identity.
    // Reindex on subset export and allocate fresh identities for every import.
    private static func token(_ index: Int) -> UUID {
        return UUID(
            uuid: (
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(truncatingIfNeeded: index >> 8),
                UInt8(truncatingIfNeeded: index)
            ))
    }

    private func identity(at index: Int) -> UUID {
        guard let local else { return Self.token(index) }
        return local.workflows[index - (items.count - local.workflows.count)].id
    }

    private var targets: [UUID: String] {
        var names = [UUID: String]()
        for index in items.indices where !items[index].isSnippet && items[index].safeName {
            names[identity(at: index)] = "row \(index + 1) “\(Item.display(items[index].name))”"
        }
        return names
    }
    private static func version(_ items: [Item]) -> Int {
        items.contains { !$0.links.isEmpty } ? 2 : 1
    }

    package init(snippets: SnippetLibrary, automations: AutomationLibrary) {
        items =
            snippets.snippets.map { .snippet(name: $0.name, body: $0.body) }
            + automations.workflows.map {
                .automation(name: $0.name, input: $0.input, output: $0.output, rules: $0.steps)
            }
        local = automations
    }
    private init(_ decoded: [Item]) {
        items = decoded
        local = nil
    }

    private static func bytes(_ items: [Item]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(File(version: version(items), items: items))
        guard data.count <= maximumBytes else {
            throw AutomationError.invalid("The file exceeds 4 MiB. Export fewer items at a time. Nothing was saved.")
        }
        return data
    }
    package static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else {
            throw AutomationError.invalid("The file exceeds 4 MiB. Choose a smaller export. Nothing was imported.")
        }
        let file = try JSONInputFailure.decode(File.self, from: data, context: "Snippets and automations")
        // Require the exact compact representation for this version. Duplicate keys, foreign
        // metadata and unknown fields must not silently change the reviewed file.
        guard file.version == version(file.items), !file.items.isEmpty, file.items.count <= 456,
            try bytes(file.items) == data
        else {
            throw AutomationError.invalid("Choose an unchanged file exported by TextTank. Nothing was imported.")
        }
        let result = Self(file.items)
        try result.validate()
        return result
    }
    private func validate() throws {
        var snippets = SnippetLibrary(), automations = AutomationLibrary(workflows: [])
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            guard item.safeName else {
                throw AutomationError.invalid(
                    "Use a visible name on one line, up to 1 KiB without control characters. Nothing was saved.")
            }
            item.add(as: item.name, id: Self.token(index), to: &snippets, &automations)
        }
        try snippets.validate()
        try automations.validate()
    }

    private func selected(_ included: Set<Int>) throws -> [Int] {
        guard !included.isEmpty, included.allSatisfy(items.indices.contains) else {
            throw AutomationError.invalid("Choose at least one available item. Nothing was saved.")
        }
        return included.sorted()
    }
    package func encoded(including included: Set<Int>) throws -> Data {
        let indices = try selected(included)
        var ids = [UUID: UUID]()
        for (offset, index) in indices.enumerated() where !items[index].isSnippet {
            guard ids.updateValue(Self.token(offset), forKey: identity(at: index)) == nil else {
                throw AutomationError.invalid("Two automations have the same identity. Check the saved rules.")
            }
        }
        let chosen = try indices.map { try items[$0].remapping(ids) }
        let transfer = Self(chosen)
        try transfer.validate()
        let names = transfer.targets
        for item in chosen { _ = try item.contents(targets: names) }
        return try Self.bytes(chosen)
    }

    /// Assign all names before choosing a subset. Skipping one row must never
    /// change another row's reviewed name, even with repeated incoming names.
    package func review(against receiver: PortableTools?) throws -> [Row] {
        var matches = [String: [Item]](), used = Set<String>(), incoming = [String: Int]()
        // Local automations may fit the older 120-character limit while
        // exceeding the transfer byte limit. Reserve those names too.
        for item in receiver?.items ?? [] {
            try Task.checkCancellation()
            let key = item.key(item.name.precomposedStringWithCanonicalMapping)
            matches[key, default: []].append(item)
            used.insert(key)
        }
        for item in items where item.safeName {
            let key = item.key(item.name)
            incoming[key, default: 0] += 1
            used.insert(key)
        }
        var next = [String: Int]()
        func reserved(_ item: Item, _ name: String) throws -> Bool {
            if item.isSnippet { return false }
            return try receiver?.local?.hasHistoricalShortcutName(name) == true
        }
        func copyName(_ item: Item) throws -> String {
            // Different long names can truncate to the same stem. Share the
            // cursor for that stem, and leave room for all four suffix digits.
            let value = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var prefix = String(value.prefix(110))
            while prefix.utf8.count > (item.isSnippet ? 118 : 1014) { prefix.removeLast() }
            if Item.folded(prefix).isEmpty { prefix = item.kind }
            let key = item.key(prefix)
            var number = next[key] ?? 1
            // At most 4096 historical names plus 400 local and incoming
            // automation names and 200 newly assigned copies can be occupied.
            while number <= 5000 {
                try Task.checkCancellation()
                let name = prefix + (number == 1 ? " Copy" : " Copy \(number)")
                number += 1
                let proposed = item.key(name)
                guard !used.contains(proposed), try !reserved(item, name) else { continue }
                next[key] = number
                used.insert(proposed)
                return name
            }
            throw AutomationError.invalid("Rename this item before transferring it. Nothing was saved.")
        }
        var remaining = 16 * 1024 * 1024
        var comparisons = [String: String]()
        let names = targets, existing = receiver?.targets ?? [:]
        var positions = [UUID: Int]()
        for index in items.indices where !items[index].isSnippet { positions[identity(at: index)] = index }
        return try items.map { item in
            try Task.checkCancellation()
            func unavailable(_ message: String) -> Row {
                let name = item.safeName ? item.name : "Unavailable name"
                return Row(
                    name: name, kind: item.kind, detail: message, proposedName: name, conflict: true, issue: message)
            }
            guard item.safeName else {
                return unavailable(
                    "Use a visible name on one line, up to 1 KiB without control characters before exporting.")
            }
            let key = item.key(item.name)
            var name = item.name, detail: String
            do { detail = try item.contents(targets: names) } catch { return unavailable(error.localizedDescription) }
            if receiver != nil {
                let historical = try reserved(item, name)
                let repeated = incoming[key, default: 0] > 1
                let command = !item.isSnippet && Item.commands.contains(Item.folded(name))
                if historical || repeated || command || matches[key] != nil {
                    name = try copyName(item)
                    if command {
                        detail += "\n\n" + Strings.text("portable.commandName", "A menu command uses this name.")
                    }
                    if historical { detail += "\n\nAn earlier automation used this name." }
                    if repeated { detail += "\n\nThis name appears more than once in the file." }
                }
                detail += "\n\nAdd as “\(Item.display(name))”"
                if let originals = matches[key] {
                    if comparisons[key] == nil {
                        var text = ""
                        for original in originals {
                            guard original.name.utf8.count <= 1024,
                                let value = try? original.contents(targets: existing),
                                text.utf8.count + value.utf8.count + 20 <= Self.itemLimit
                            else {
                                text = ""
                                break
                            }
                            text += "\n\nOn this Mac\n" + value
                        }
                        comparisons[key] = text
                    }
                    guard let comparison = comparisons[key], !comparison.isEmpty else {
                        return unavailable(
                            "A matching item on this Mac exceeds the review limits. Rename the incoming item before importing it."
                        )
                    }
                    detail += comparison
                }
                remaining -= detail.utf8.count
                guard remaining >= 0 else {
                    throw AutomationError.invalid(
                        "The review exceeds 16 MiB. Export fewer items at a time. Nothing was imported.")
                }
            }
            return Row(
                name: item.name, kind: item.kind, detail: detail, proposedName: name, conflict: name != item.name,
                issue: nil, requiredRows: item.links.compactMap { positions[$0] })
        }
    }

    package func adding(
        _ included: Set<Int>, to snippets: inout SnippetLibrary,
        automations: inout AutomationLibrary
    ) throws {
        let indices = try selected(included)
        let rows = try review(against: Self(snippets: snippets, automations: automations))
        var added = snippets, merged = automations
        var ids = [UUID: UUID]()
        for index in indices where !items[index].isSnippet {
            ids[identity(at: index)] = UUID()
        }
        for index in indices {
            if let issue = rows[index].issue { throw AutomationError.invalid(issue) }
            let item = try items[index].remapping(ids)
            let id: UUID
            if item.isSnippet {
                id = UUID()
            } else if let remapped = ids[identity(at: index)] {
                id = remapped
            } else {
                throw AutomationError.invalid("An automation is missing. Choose it again.")
            }
            item.add(as: rows[index].proposedName, id: id, to: &added, &merged)
        }
        _ = try added.encoded()
        _ = try merged.localBytes()
        try Task.checkCancellation()
        snippets = added
        automations = merged
    }
}
