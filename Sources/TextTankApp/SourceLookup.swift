// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// The pointer can be outside the selection. Keep the location, never the user's text,
/// while AppKit tracks the context menu in a nested run loop.
@MainActor private final class LookupLocation {
    weak var editor: TTEditor?
    weak var document: TextDocument?
    let byte: Int
    let epoch, revision: UInt
    let anchor, caret: Int

    init(_ editor: TTEditor, _ document: TextDocument, byte: Int) {
        self.editor = editor
        self.document = document
        self.byte = byte
        epoch = document.loadEpoch
        revision = editor.revision
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
    }

    func matches(_ editor: TTEditor, _ document: TextDocument) -> Bool {
        self.editor === editor && self.document === document && document.loadEpoch == epoch
            && editor.revision == revision && editor.selectionAnchor == anchor && editor.selectionCaret == caret
    }
}

extension EditorWindowController {
    static var lookupTitle: String { Strings.text("lookup.title", "Look Up") }
    static var lookupHelp: String {
        Strings.text(
            "lookup.help", "Look up a word or selection using your Mac’s sources, which can include online results.")
    }

    func lookupItem(in editor: TTEditor, byte: Int) -> NSMenuItem? {
        guard editor === activeEditor, let doc = document as? TextDocument, byte != NSNotFound else { return nil }
        let item = NSMenuItem(title: Self.lookupTitle, action: #selector(lookUpSource(_:)), keyEquivalent: "")
        item.toolTip = Self.lookupHelp
        item.target = self
        item.representedObject = LookupLocation(editor, doc, byte: byte)
        return lookupTarget(item) != nil ? item : nil
    }

    func lookupTarget(_ sender: Any?) -> (String, Int)? {
        guard spellingSourceAvailable, isPresented, let doc = document as? TextDocument, !doc.isClosed,
            (hostWindow?.firstResponder as? NSView)?.isDescendant(of: activeEditor) == true
        else { return nil }
        let editor = activeEditor
        var byte = -1
        if let location = (sender as? NSMenuItem)?.representedObject as? LookupLocation {
            guard location.matches(editor, doc) else { return nil }
            byte = location.byte
        }
        guard let term = editor.lookupText(at: byte) else { return nil }
        return (term, byte)
    }

    @objc func lookUpSource(_ sender: Any?) {
        guard let (term, byte) = lookupTarget(sender) else { return }
        if !presentDefinition(activeEditor, term, byte) {
            showTransientStatus(Strings.text("lookup.unavailable", "Bring the word into view and try Look Up again."))
        }
    }
}
