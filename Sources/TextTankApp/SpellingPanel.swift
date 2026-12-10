// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Review one issue without giving an AppKit text view ownership of the source.
/// The caller revalidates the issue after the sheet closes. DS-41–44, DS-67, DS-70–74, DS-107.
@MainActor final class SpellingPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum Choice {
        case replace(String), next, ignore, learn, cancel
    }

    private let form = FormPanel(
        title: "Check Spelling", identifier: "spelling.review", size: NSSize(width: 600, height: 360))
    private let table = NSTableView()
    private var suggestions: [String] = []
    private var choice = Choice.cancel

    func show(
        in parent: NSWindow, word: String, suggestions: [String], readOnly: Bool,
        completion: @escaping (Choice) -> Void
    ) {
        self.suggestions = suggestions
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 580, height: 340)
        let source = NSTextField(labelWithString: word)
        source.identifier = .init("spelling.word")
        source.setAccessibilityLabel("Possible misspelling")
        source.lineBreakMode = .byTruncatingMiddle
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        source.toolTip = word
        form.add(NSStackView(views: [NSTextField(labelWithString: "Check spelling of"), source, NSView()]))

        let column = NSTableColumn(identifier: .init("suggestion"))
        column.title = suggestions.isEmpty ? "No suggestions available" : "Suggested replacements"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.identifier = .init("spelling.suggestions")
        table.setAccessibilityLabel(column.title)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsEmptySelection = false
        table.rowHeight = 28
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 88).isActive = true
        form.add(scroll)
        table.reloadData()
        if !suggestions.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        if readOnly { form.note("This document is read-only. You can review spelling but can’t replace words.") }
        form.note(
            "Ignore skips this word in this document. Learn adds it to the Mac spelling dictionary for all documents.")

        let cancel = form.button("Cancel", identifier: "spelling.cancel", cancel: true) { [weak self] in
            self?.form.close()
        }
        let ignore = form.button("Ignore Spelling", identifier: "spelling.ignore") { [weak self] in
            self?.finish(.ignore)
        }
        let learn = form.button("Learn Spelling", identifier: "spelling.learn") { [weak self] in
            self?.finish(.learn)
        }
        let next = form.button("Find Next", identifier: "spelling.next") { [weak self] in self?.finish(.next) }
        next.keyEquivalent = ";"
        next.keyEquivalentModifierMask = .command
        let replace = form.button("Replace", identifier: "spelling.replace") { [weak self] in
            guard let self, !readOnly, self.suggestions.indices.contains(self.table.selectedRow) else { return }
            self.finish(.replace(self.suggestions[self.table.selectedRow]))
        }
        replace.isEnabled = !readOnly && !suggestions.isEmpty
        form.cycleTab(through: [table, cancel, ignore, learn, next, replace])
        form.window.initialFirstResponder = table
        form.onClose = { [weak self] in completion(self?.choice ?? .cancel) }
        form.show(parent: parent)
    }

    private func finish(_ choice: Choice) {
        self.choice = choice
        form.close()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { suggestions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard suggestions.indices.contains(row) else { return nil }
        let label = NSTextField(labelWithString: suggestions[row])
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = label.stringValue
        return label
    }
}
