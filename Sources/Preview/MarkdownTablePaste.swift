// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canPasteMarkdownTable: Bool {
        isActiveTab && viewMode != .preview && !activeEditor.readOnly && activeEditor.selectionCount == 1
            && !CompareCommandScope.blocksWorkspace
    }

    @objc func pasteAsMarkdownTable(_ sender: Any?) {
        let editor = activeEditor
        guard canPasteMarkdownTable, (try? editor.requireWritable()) != nil else { return }
        let revision = editor.revision, anchor = editor.selectionAnchor, caret = editor.selectionCaret
        guard let board = RuntimeEnvironment.current.generalPasteboard(),
            let text = board.string(forType: .tabularText) ?? board.string(forType: .string),
            !text.isEmpty, text.utf8.count <= PreviewLimits.standard.maxSourceBytes
        else {
            showTransientStatus("Copy spreadsheet cells or tab-separated text first.")
            return
        }
        let newline: String
        switch editor.statusInfo.eol.lineEnding {
        case .lf: newline = "\n"
        case .crlf: newline = "\r\n"
        case .cr: newline = "\r"
        }
        Task { [weak self] in
            let table = await Task.detached(priority: .userInitiated) {
                DelimitedTable.markdownTable(from: text, newline: newline)
            }.value
            guard let self, canPasteMarkdownTable, activeEditor === editor, editor.revision == revision,
                editor.selectionAnchor == anchor, editor.selectionCaret == caret
            else { return }
            guard let table else {
                showTransientStatus("The copied cells could not be converted within the Markdown table limits.")
                return
            }
            let start = min(anchor, caret), end = max(anchor, caret)
            var prefix = "", suffix = ""
            if start > 0 {
                let line = editor.physicalLineRange(at: start)
                if start > line.location {
                    prefix = newline + newline
                } else if editor.physicalLineRange(at: start - 1).length > 0 {
                    prefix = newline
                }
            }
            if end < editor.byteLength {
                suffix = end < NSMaxRange(editor.physicalLineRange(at: end)) ? newline + newline : newline
            }
            let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
                in: editor, reason: "Pasting a Markdown table is not recorded in macros yet.")
            let prior = editor.exchangeNextUndoName("Paste as Markdown Table")
            let changed = editor.replaceSelection(prefix + table + suffix)
            _ = editor.exchangeNextUndoName(prior)
            finish?(changed)
        }
    }
}
