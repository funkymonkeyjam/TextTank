// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Only an editor with active fields intercepts Tab. Edits elsewhere and Undo return it to ordinary typing.
@MainActor final class SnippetSession {
    private struct Field {
        let number: Int
        var range: NSRange
    }
    private weak var editor: TTEditor?
    private var fields: [Field]
    private let order: [Int]
    private var current = 0

    private init(editor: TTEditor, expansion: SnippetExpansion, starts: [Int]) {
        self.editor = editor
        fields = starts.flatMap { start in
            expansion.stops.map {
                Field(number: $0.number, range: NSRange(location: start + $0.range.location, length: $0.range.length))
            }
        }
        order = Set(expansion.stops.map(\.number)).filter { $0 > 0 }.sorted() + [0]
    }

    static func insert(_ body: String, in editor: TTEditor) throws {
        try editor.requireWritable()
        let eol = editor.statusInfo.eol == .crlf ? "\r\n" : editor.statusInfo.eol == .cr ? "\r" : "\n"
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let expansion = try SnippetExpansion(normalized.replacingOccurrences(of: "\n", with: eol))
        let ranges = editor.selectionRanges.sorted { min($0.anchor, $0.caret) < min($1.anchor, $1.caret) }
        guard !ranges.isEmpty, expansion.text.utf8.count * ranges.count <= SizePolicy.standard.reviewText,
            ranges.count * expansion.stops.count <= 10000
        else {
            throw SnippetIssue("This snippet has too many copies or fields. Select fewer places and try again.")
        }
        var delta = 0, starts: [Int] = []
        for range in ranges {
            starts.append(min(range.anchor, range.caret) + delta)
            delta += expansion.text.utf8.count - abs(range.caret - range.anchor)
        }
        let previousName = editor.exchangeNextUndoName("Insert Snippet")
        defer { _ = editor.exchangeNextUndoName(previousName) }
        let recording = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor, reason: "Snippet fields are not recorded in macros yet.")
        guard
            editor.replaceSelections(
                Array(repeating: expansion.text, count: ranges.count), expectedRevision: editor.revision)
        else {
            recording?(false)
            throw SnippetIssue("The selected text could not be replaced. Select the insertion point and try again.")
        }
        recording?(true)
        let session = SnippetSession(editor: editor, expansion: expansion, starts: starts)
        editor.onSnippetKey = { session.move($0) }
        editor.onSnippetEdit = { session.edited(at: $0, removed: $1, inserted: $2, undo: $3) }
        session.select()
    }

    private func close() {
        editor?.onSnippetKey = nil
        editor?.onSnippetEdit = nil
    }

    private var active: [Field] { fields.filter { $0.number == order[current] } }

    private func select() {
        guard let editor else { return }
        let ranges = active.map { TTSelectionRange(anchor: $0.range.location, caret: NSMaxRange($0.range)) }
        if !editor.setSelectionRanges(ranges) || order[current] == 0 { close() }
    }

    private func move(_ direction: Int) -> Bool {
        guard let editor else { return false }
        let selections = editor.selectionRanges.sorted { min($0.anchor, $0.caret) < min($1.anchor, $1.caret) }
        let targets = active
        guard !editor.readOnly, targets.count == selections.count,
            zip(targets, selections).allSatisfy({ field, selection in
                min(selection.anchor, selection.caret) >= field.range.location
                    && max(selection.anchor, selection.caret) <= NSMaxRange(field.range)
            })
        else {
            close()
            return false
        }
        if direction == 0 {
            close()
            return true
        }
        current = max(0, min(order.count - 1, current + direction))
        select()
        return true
    }

    private func edited(at start: Int, removed: Int, inserted: Int, undo: Bool) {
        let end = start + removed
        guard !undo,
            let index = fields.firstIndex(where: {
                $0.number == order[current] && start >= $0.range.location && end <= NSMaxRange($0.range)
            })
        else {
            close()
            return
        }
        fields[index].range.length += inserted - removed
        for next in fields.indices where next > index {
            fields[next].range.location += inserted - removed
        }
    }
}
