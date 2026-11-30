// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// The selected name and the declaration containing it, in Scintilla's UTF-8 coordinates.
struct DeclarationLocation: Sendable {
    let title: String
    let name: NSRange
    let scope: NSRange

    static func read(_ tree: TTStructureSnapshot?, bytes: Data, progress: Progress) -> [Self] {
        guard bytes.count <= SizePolicy.standard.functionNavigation,
            let pairs = tree?.definitionLocations(in: bytes, progress: progress), pairs.count.isMultiple(of: 2)
        else { return [] }
        var result: [Self] = []
        for index in stride(from: 0, to: pairs.count, by: 2) {
            if progress.isCancelled { return [] }
            let name = pairs[index].rangeValue, scope = pairs[index + 1].rangeValue
            guard name.length > 0, name.length <= 512, NSMaxRange(scope) <= bytes.count,
                NSIntersectionRange(name, scope) == name,
                let title = String(data: bytes[name.location..<NSMaxRange(name)], encoding: .utf8),
                !title.contains(where: { $0.isNewline })
            else { continue }
            result.append(Self(title: title, name: name, scope: scope))
        }
        return result
    }

    static func enclosing(_ byte: Int, in locations: [Self]) -> Self? {
        locations.lazy.filter { NSLocationInRange(byte, $0.scope) }.min { $0.scope.length < $1.scope.length }
    }
}

@MainActor final class DocumentStructure {
    private(set) var grammar: String?
    private var base: TTStructureSnapshot?
    private(set) var locations: [DeclarationLocation] = []
    private var headings: [(name: String, start: Int)] = []
    private var columns: DelimitedTable.HistoryColumns?

    func historyName(at byte: Int) -> String? {
        if let columns { return columns.name(at: byte) }
        if grammar == "markdown" { return headings.last { $0.start <= byte }?.name }
        return DeclarationLocation.enclosing(byte, in: locations)?.title
    }

    private var baseRevision: UInt?
    private var observedRevision: UInt?
    private var observedLength = 0
    private var prefix: Int?
    private var suffix: Int?
    private var timer: Timer?
    private var deadline: Date?
    private var work: Progress?

    func map(for editor: TTEditor) -> TTStructureSnapshot? {
        baseRevision == editor.revision ? base : nil
    }

    func configure(_ next: String?, editor: TTEditor, reset: Bool = false) {
        guard reset || next != grammar else { return }
        if next != grammar { editor.applyStructureFolds(nil) }
        stop()
        grammar = next
        if next != nil { schedule(editor) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        deadline = nil
        work?.cancel()
        work = nil
        grammar = nil
        base = nil
        baseRevision = nil
        locations = []
        headings = []
        columns = nil
        observedRevision = nil
        prefix = nil
        suffix = nil
    }

    func edited(in editor: TTEditor, at start: Int, removed: Int, inserted: Int) {
        guard grammar != nil else { return }
        let length = editor.byteLength
        // Bound all changes since the last published tree using the prefix and suffix that
        // still match. This works for multiple selections, shared views and grouped Undo.
        if base != nil, let prior = observedRevision, editor.revision == prior &+ 1,
            start >= 0, start <= observedLength, removed >= 0, removed <= observedLength - start,
            inserted >= 0, inserted <= length, length - inserted == observedLength - removed
        {
            let tail = observedLength - start - removed
            prefix = min(prefix ?? start, start)
            suffix = min(suffix ?? tail, tail)
        } else {
            base = nil
            baseRevision = nil
            prefix = nil
            suffix = nil
        }
        observedRevision = editor.revision
        observedLength = length
        schedule(editor)
    }

    private func schedule(_ editor: TTEditor) {
        work?.cancel()
        work = nil
        let now = Date()
        let last = deadline ?? now.addingTimeInterval(0.35)
        let when = min(now.addingTimeInterval(0.08), last)
        deadline = last
        if let timer {
            timer.fireDate = when
            return
        }
        let timer = Timer(fire: when, interval: 0, repeats: false) { [weak self, weak editor] _ in
            MainActor.assumeIsolated {
                guard let self, let editor else { return }
                self.timer = nil
                self.deadline = nil
                self.parse(editor)
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func parse(_ editor: TTEditor) {
        guard let grammar, let bytes = editor.checkedUTF8Data else { return }
        let revision = editor.revision
        let previous = base
        let start = UInt(prefix ?? 0)
        let end = UInt(suffix ?? 0)
        let token = Progress(totalUnitCount: 1)
        work = token
        let task = Task.detached(priority: .utility) {
            let tree = TTStructureSnapshot.parse(
                grammar: grammar, bytes: bytes, previous: previous, prefix: start, suffix: end, progress: token)
            var headings: [(name: String, start: Int)] = []
            if grammar == "markdown", bytes.count <= SizePolicy.standard.functionNavigation,
                let ranges = tree?.definitionNameRanges(in: bytes, progress: token)
            {
                for value in ranges {
                    let range = value.rangeValue
                    guard !token.isCancelled, NSMaxRange(range) <= bytes.count else { break }
                    if range.length <= 512,
                        let name = String(data: bytes[range.location..<NSMaxRange(range)], encoding: .utf8)
                    {
                        var start = range.location
                        while start > 0 && bytes[start - 1] != 10 && bytes[start - 1] != 13 { start -= 1 }
                        headings.append((String(name.prefix(96)), start))
                    }
                }
            }
            let columns = grammar == "csv" ? DelimitedTable.historyColumns(in: bytes, progress: token) : nil
            return (tree, DeclarationLocation.read(tree, bytes: bytes, progress: token), headings, columns)
        }
        Task { @MainActor [weak self, weak editor] in
            let (result, locations, headings, columns) = await task.value
            guard let self, let editor, self.work === token, !token.isCancelled, editor.revision == revision else {
                return
            }
            self.work = nil
            editor.applyStructureFolds(result)
            self.locations = locations
            self.headings = headings
            self.columns = columns
            self.base = result
            self.baseRevision = result == nil ? nil : revision
            self.observedRevision = revision
            self.observedLength = editor.byteLength
            self.prefix = nil
            self.suffix = nil
        }
    }

    /// Existing language choices take precedence. A freshly detected Plain Text fallback can
    /// still have a known grammar even when TextTank has no matching Lexilla profile.
    nonisolated static func grammar(profile: String, filename: String?, detectByName: Bool) -> String? {
        let name = filename?.lowercased() ?? ""
        let ext = (name as NSString).pathExtension
        let candidate: String
        switch profile {
        case LanguageProfile.plainTextID:
            guard detectByName else { return nil }
            if name == "dockerfile" || name.hasPrefix("dockerfile.") {
                candidate = "dockerfile"
            } else {
                guard let found = filenameGrammars[ext] else { return nil }
                candidate = found
            }
        case "typescript": candidate = ext == "tsx" ? "tsx" : "typescript"
        case "caml":
            guard ext != "sml" && ext != "thy" else { return nil }
            candidate = ext == "mli" ? "ocaml_interface" : "ocaml"
        case "cs": candidate = "c_sharp"
        case "javascript.js": candidate = detectByName && ext == "vue" ? "vue" : "javascript"
        case "makefile": candidate = "make"
        case "tex": candidate = "latex"
        default: candidate = profile
        }
        return TTStructureSnapshot.supportsGrammar(candidate) ? candidate : nil
    }

    nonisolated private static let filenameGrammars = [
        "bat": "batch", "cmd": "batch", "clj": "clojure", "cljc": "clojure", "cljs": "clojure",
        "csv": "csv", "dart": "dart", "dockerfile": "dockerfile", "ex": "elixir", "exs": "elixir",
        "gql": "graphql", "graphql": "graphql", "hcl": "hcl", "jl": "julia", "jsx": "javascript",
        "kt": "kotlin", "kts": "kotlin", "nix": "nix", "rst": "rst", "sc": "scala",
        "scala": "scala", "scss": "scss", "svelte": "svelte", "tf": "terraform", "tfvars": "terraform",
        "tsx": "tsx", "vue": "vue", "zig": "zig", "zon": "zig"
    ]
}

enum StructureSelectionCommand: String, CaseIterable {
    case expand = "structure.expandSelection"
    case shrink = "structure.shrinkSelection"

    var title: String { self == .expand ? "Expand Selection" : "Shrink Selection" }

    @MainActor func isAvailable(in editor: TTEditor, map: TTStructureSnapshot?) -> Bool {
        switch self {
        case .expand: return map.map { editor.canExpandSelection(using: $0) } ?? false
        case .shrink: return editor.canShrinkStructureSelection
        }
    }

    @MainActor func perform(in editor: TTEditor, map: TTStructureSnapshot?) -> Bool {
        switch self {
        case .expand: return map.map { editor.expandSelection(using: $0) } ?? false
        case .shrink: return editor.shrinkStructureSelection()
        }
    }
}
