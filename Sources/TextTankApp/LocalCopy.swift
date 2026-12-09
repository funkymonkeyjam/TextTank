// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    private var canCopyFromSource: Bool {
        !statusClosed && isActiveTab && viewMode != .preview && !previewHasFocus
            && !CompareCommandScope.blocksWorkspace && EditorLifetime.isOpen(activeEditor)
            && sourceOwnsCommandFocus
    }

    var canCopyForThisMacOnly: Bool {
        guard canCopyFromSource else { return false }
        let editor = activeEditor
        return editor.selectionCount == 1 && !editor.selectionIsRectangular
            && (1...SizePolicy.standard.utilitySelection).contains(editor.selectionEnd - editor.selectionStart)
    }

    @objc func copyForThisMacOnly(_ sender: Any?) {
        guard canCopyForThisMacOnly, matchesSourceContext(sender) else { return }
        let editor = activeEditor, text = editor.selectedText
        guard text.utf8.count == editor.selectionEnd - editor.selectionStart,
            let board = RuntimeEnvironment.current.generalPasteboard()
        else {
            showTransientStatus("Couldn’t copy the selection. Try again.")
            return
        }
        // The option applies only to this write. No other copy or paste command changes.
        board.prepareForNewContents(with: .currentHostOnly)
        if board.setString(text, forType: .string) {
            showTransientStatus("Copied for this Mac only. Apps on this Mac can still read the clipboard.")
        } else {
            showTransientStatus("Couldn’t copy the selection. Try again.")
        }
    }

    var canCopyLinkToThisLine: Bool {
        canCopyFromSource && (document as? TextDocument)?.diskURL?.isFileURL == true
    }

    @objc func copyLinkToThisLine(_ sender: Any?) {
        guard canCopyLinkToThisLine, matchesSourceContext(sender), let file = (document as? TextDocument)?.diskURL
        else { return }
        let position = activeEditor.statusInfo
        let item = NSPasteboardItem()
        guard let link = TextOpenRequest.link(to: file, line: position.line, column: position.column),
            item.setString(link, forType: .string), item.setString(link, forType: .URL),
            let board = RuntimeEnvironment.current.generalPasteboard()
        else {
            showTransientStatus("Couldn’t copy the line link. Try again.")
            return
        }
        board.clearContents()
        if board.writeObjects([item]) {
            showTransientStatus("Link copied. It includes the full file path on this Mac.")
        } else {
            showTransientStatus("Couldn’t copy the line link. Try again.")
        }
    }
}
