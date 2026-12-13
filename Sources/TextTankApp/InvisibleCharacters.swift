// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

// DS-20–24, DS-44, DS-61–62, DS-67, DS-70–73, DS-107.
// Inspect the focused Source view, including read-only text and multiple selections.
// The sheet is a point-in-time report. It never selects a range or stores source text.
extension EditorWindowController {
    var canInspectInvisibleCharacters: Bool {
        guard isActiveTab, isPresented, !statusClosed, viewMode != .preview, !previewHasFocus,
            workspaceOwnsCommandFocus, !CompareCommandScope.blocksWorkspace,
            let document = document as? TextDocument, document.isOpen
        else { return false }
        let editor = activeEditor
        return EditorLifetime.isOpen(editor) && hostWindow?.firstResponder === editor.rotorTextView
            && (editor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
    }

    @objc func toggleInvisibleCharacters(_ sender: Any?) {
        guard canInspectInvisibleCharacters else { return }
        let editor = activeEditor
        editor.showsInvisibleCharacters.toggle()
        if !editor.showsInvisibleCharacters {
            showTransientStatus(Strings.text("invisible.off", "Invisible character marks are off in this view."))
        } else if editor.visibleInvisibleCharacters().partial {
            showTransientStatus(
                Strings.text(
                    "invisible.limited", "Some marks may be missing. Choose Tools › Inspect Invisible Characters."))
        } else {
            showTransientStatus(
                Strings.text(
                    "invisible.on",
                    "Marks are on in this view. Choose Tools › Inspect Invisible Characters for details."))
        }
    }

    @objc func inspectInvisibleCharacters(_ sender: Any?) {
        guard canInspectInvisibleCharacters, let parent = hostWindow else { return }
        let editor = activeEditor
        let report = editor.visibleInvisibleCharacters()
        let form = FormPanel(
            title: Strings.text("invisible.title", "Invisible Characters"), identifier: "invisible.report",
            size: NSSize(width: 640, height: 430))
        form.window.contentMinSize = NSSize(width: 480, height: 340)
        let message = Self.invisibleSummary(report)
        let summary = NSTextField(wrappingLabelWithString: message)
        summary.identifier = .init("invisible.summary")
        summary.font = .preferredFont(forTextStyle: .headline)
        form.add(summary)
        form.note(
            Strings.text(
                "invisible.legend",
                "Triangles mark direction controls, rectangles mark nonbreaking spaces and diamonds mark zero-width characters. Marks can overlap. These characters can be intentional."
            ))
        let scroll = NSTextView.scrollableTextView()
        guard let results = scroll.documentView as? NSTextView else { return }
        scroll.borderType = .bezelBorder
        results.identifier = .init("invisible.results")
        results.isRichText = false
        results.isEditable = false
        results.isSelectable = true
        results.font = .preferredFont(forTextStyle: .body)
        results.textContainerInset = NSSize(width: 6, height: 6)
        results.setAccessibilityLabel(Strings.text("invisible.results", "Invisible characters in visible Source rows"))
        results.string = report.items.map(Self.invisibleRow).joined(separator: "\n")
        results.setSelectedRange(NSRange(location: 0, length: 0))
        form.add(scroll)
        form.note(
            Strings.text(
                "invisible.scope",
                "Visible rows include text beyond the window edges. Editor UTF-8 byte offsets start at 0. Checks cover up to 256 marks in the first 2 MiB, skip lines over 16 KiB and can stop earlier on dense text."
            ))
        let done = form.button(Strings.text("invisible.done", "Done"), identifier: "invisible.done", cancel: true) {
            [weak form] in form?.close()
        }
        form.window.initialFirstResponder = results
        form.cycleTab(through: [results, done])
        form.onClose = { [weak self, weak editor, weak parent] in
            guard let self, let editor, let parent, self.isPresented, self.isActiveTab,
                self.activeEditor === editor, editor.window === parent, self.viewMode != .preview,
                EditorLifetime.isOpen(editor), parent.attachedSheet == nil
            else { return }
            parent.makeFirstResponder(editor.rotorTextView)
        }
        form.show(parent: parent)
        Announce.say(message, from: form.window)
    }

    private static func invisibleSummary(_ report: TTInvisibleReport) -> String {
        if report.partial {
            return String(
                format: Strings.text("invisible.partial", "Partial results for visible rows · %@ listed"),
                Strings.count(report.items.count, .character))
        }
        if report.items.isEmpty {
            return Strings.text(
                "invisible.empty", "No matching characters in visible rows. Scroll in Source to check other rows.")
        }
        return String(
            format: Strings.text("invisible.count", "Visible rows · %@ listed"),
            Strings.count(report.items.count, .character))
    }

    private static func invisibleRow(_ item: TTInvisibleCharacter) -> String {
        let shape: String
        switch item.kind {
        case 1: shape = Strings.text("invisible.triangle", "Triangle")
        case 2: shape = Strings.text("invisible.rectangle", "Rectangle")
        default: shape = Strings.text("invisible.diamond", "Diamond")
        }
        let codePoint = String(format: "U+%04X", item.scalarValue)
        let name =
            Unicode.Scalar(item.scalarValue)?.properties.name ?? Strings.text("invisible.unknown", "Unnamed character")
        return String(
            format: Strings.text("invisible.row", "Line %@ · UTF-8 byte %@ · %@ %@ · %@"),
            Strings.number(item.lineNumber), Strings.number(item.byteOffset), codePoint, name, shape)
    }
}
