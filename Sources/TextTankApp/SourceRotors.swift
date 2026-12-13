// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// AppKit keeps a weak search delegate. Each view retains its own delegate and
/// each result is valid only in the view and source generation that produced it.
@MainActor final class SourceRotors: NSObject, @MainActor NSAccessibilityCustomRotorItemSearchDelegate {
    typealias Rotor = NSAccessibilityCustomRotor
    private enum Kind: Int { case headings, symbols, diagnostics, bookmarks, changes }
    private weak var tab: EditorWindowController?
    private weak var editor: TTEditor?
    private let index = RotorIndex()
    private var rotors: [Rotor] = []

    @MainActor private final class Position {
        let kind: Kind
        let row: Int
        let value: RotorTarget
        let revision, epoch: UInt
        let syntax: String
        init(_ kind: Kind, row: Int, value: RotorTarget, document: TextDocument) {
            self.kind = kind
            self.row = row
            self.value = value
            revision = document.editor.revision
            epoch = document.loadEpoch
            syntax = document.languageIdentifier
        }
    }
    private let positions = NSMapTable<Rotor.ItemResult, Position>.weakToStrongObjects()

    init(_ tab: EditorWindowController, _ editor: TTEditor) {
        self.tab = tab
        self.editor = editor
        super.init()
        rotors = [
            Rotor(rotorType: .heading, itemSearchDelegate: self),
            Rotor(label: Strings.text("rotor.symbols", "Symbols"), itemSearchDelegate: self),
            Rotor(label: Strings.text("rotor.diagnostics", "Diagnostics"), itemSearchDelegate: self),
            Rotor(label: Strings.text("rotor.bookmarks", "Bookmarks"), itemSearchDelegate: self),
            Rotor(label: Strings.text("rotor.changes", "Changes"), itemSearchDelegate: self)
        ]
        editor.rotorTextView.setAccessibilityCustomRotors(rotors)
    }

    func rotor(_ rotor: Rotor, resultFor parameters: Rotor.SearchParameters) -> Rotor.ItemResult? {
        guard let tab, let editor, let document = tab.document as? TextDocument, document.isOpen,
            !tab.isRetired, tab.isPresented, tab.isActiveTab, tab.viewMode != .preview, !tab.previewHasFocus,
            tab.workspaceOwnsCommandFocus, !CompareCommandScope.blocksWorkspace, tab.activeEditor === editor,
            EditorLifetime.isOpen(editor),
            tab.hostWindow?.firstResponder === editor.rotorTextView,
            (editor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true,
            let slot = rotors.firstIndex(where: { $0 === rotor }), let kind = Kind(rawValue: slot)
        else { return nil }

        let step = parameters.searchDirection == .next ? 1 : -1
        let filter = parameters.filterString
        guard filter.utf8.count <= 256 else { return nil }
        // Navigation queries cannot select, reveal, unfold or activate anything.
        // Resolve just the chosen physical line to UTF-16, never every prefix.
        let rows: [RotorTarget]
        let lines: [NSNumber]
        switch kind {
        case .headings, .symbols:
            rows = index.structure(document, headings: kind == .headings)
            lines = []
        case .diagnostics:
            rows = index.diagnostics(document)
            lines = []
        case .bookmarks, .changes:
            guard editor.byteLength <= 2 * 1024 * 1024, editor.lineCount <= 20000 else { return nil }
            rows = []
            lines = kind == .bookmarks ? editor.firstBookmarkLines(2049) : editor.rotorChangeLines() ?? []
            guard lines.count <= 2048 else { return nil }
        }

        let count = rows.count + lines.count
        guard count > 0 else { return nil }
        let format = Strings.text("rotor.line", "Line %ld")
        func label(_ row: Int) -> String {
            lines.isEmpty ? rows[row].label : String(format: format, lines[row].intValue + 1)
        }
        func target(_ row: Int) -> RotorTarget? {
            guard !lines.isEmpty else { return rows[row] }
            let byte = editor.languageByte(line: lines[row].intValue, character: 0)
            guard byte != NSNotFound else { return nil }
            let range = editor.rotorTextRange(editor.physicalLineRange(at: byte))
            guard range.location != NSNotFound else { return nil }
            return RotorTarget(label: label(row), range: range)
        }

        var row = step > 0 ? 0 : count - 1
        if let previous = parameters.currentItem {
            guard previous.targetElement === editor.rotorTextView, let prior = positions.object(forKey: previous),
                prior.kind == kind, prior.epoch == document.loadEpoch, prior.revision == document.editor.revision,
                prior.syntax == document.languageIdentifier, prior.row < count,
                prior.value.range == previous.targetRange, prior.value == target(prior.row)
            else { return nil }
            row = prior.row + step
        }
        while row >= 0, row < count {
            if filter.isEmpty || label(row).localizedCaseInsensitiveContains(filter) {
                guard let value = target(row) else { return nil }
                let result = Rotor.ItemResult(targetElement: editor.rotorTextView)
                result.targetRange = value.range
                result.customLabel = value.label
                positions.setObject(Position(kind, row: row, value: value, document: document), forKey: result)
                return result
            }
            row += step
        }
        return nil
    }
}
