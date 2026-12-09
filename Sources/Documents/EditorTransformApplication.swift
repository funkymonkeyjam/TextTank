import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

extension EditorTransform {
    private var keepsSelection: Bool {
        switch self {
        case .titleCase, .sentenceCase, .capitalizeLines, .cleanPDFText, .unwrapParagraphs, .tabsToSpaces,
            .indentationToTabs, .spacesToTabs, .htmlEncode, .htmlDecode, .numericAscending, .numericDescending:
            return true
        default: return false
        }
    }

    @MainActor func apply(to editor: TTEditor) throws {
        try editor.requireWritable()
        guard editor.selectionCount == 1 else {
            throw DocumentActionError.multipleSelections
        }
        let start = editor.selectionStart
        let end = editor.selectionEnd
        let selection = start != end
        guard (selection ? end - start : editor.byteLength) <= SizePolicy.standard.editorTransform else {
            throw DocumentActionError.selectionTooLarge
        }
        let source = selection ? editor.selectedText : editor.text
        let output: String
        switch self {
        case .tabsToSpaces, .spacesToTabs, .indentationToTabs:
            let position = selection ? start : 0
            output = transform(
                source, tabWidth: editor.statusInfo.tabWidth, column: editor.historyColumn(at: position) - 1,
                inIndentation: editor.isInIndentation(at: position))
        default: output = transform(source)
        }
        guard output != source else { return }
        editor.beginUndoGroup(named: title)
        defer { editor.endUndoGroup() }
        let reversed = editor.selectionCaret < editor.selectionAnchor
        // The whole-document case replaces only the span that differs, keeping bookmarks and the caret line.
        guard selection ? editor.replaceSelection(output) : editor.replaceDocumentText(output) else {
            throw DocumentActionError.changeRejected
        }
        if selection && keepsSelection {
            let newEnd = start + output.utf8.count
            _ = editor.setSelectionAnchor(reversed ? newEnd : start, caret: reversed ? start : newEnd)
        }
    }
}
