// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

/// DS-90, DS-97. Snapshot only the visible style attributes for one selected passage.
struct DragExcerpt {
    static let maximumBytes = 32 * 1024
    let plain: String
    let formatted: Data

    @MainActor init?(editor: TTEditor) {
        guard let text = editor.displayedExcerpt(maximumBytes: Self.maximumBytes, maximumStyleRuns: 1024),
            text.string.utf8.count == editor.selectionEnd - editor.selectionStart,
            let rtf = text.rtf(
                from: NSRange(location: 0, length: text.length), documentAttributes: [:]),
            rtf.count <= 1024 * 1024
        else { return nil }
        plain = text.string
        formatted = rtf
    }

    @MainActor func pasteboardItem() -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        // Without an explicit UTF-16 representation AppKit can derive it from RTF,
        // which normalizes line endings and Unicode composition.
        let externalText = NSPasteboard.PasteboardType(UTType.utf16ExternalPlainText.identifier)
        guard let utf16 = plain.data(using: .utf16), item.setData(formatted, forType: .rtf),
            item.setString(plain, forType: .string), item.setData(utf16, forType: externalText)
        else { return nil }
        return item
    }
}

/// This separate drag source has no reference to an editor and never dispatches a deletion.
@MainActor final class ExcerptDragHandle: NSImageView, NSDraggingSource {
    var currentItem: (() -> NSPasteboardItem?)?
    var currentFile: (() -> NSFilePromiseProvider?)?
    private var press: NSPoint?

    override func mouseDown(with event: NSEvent) { press = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { press = nil }

    override func mouseDragged(with event: NSEvent) {
        guard let press, hypot(event.locationInWindow.x - press.x, event.locationInWindow.y - press.y) >= 3
        else { return }
        self.press = nil
        let writer: NSPasteboardWriting? = currentFile?() ?? (currentItem?() as NSPasteboardWriting?)
        guard let item = writer, let image else { return }
        let drag = NSDraggingItem(pasteboardWriter: item)
        drag.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [drag], event: event, source: self).animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if let sheet = window { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }
}

extension EditorWindowController {
    var canDragExcerpt: Bool {
        canShareSelection && activeEditor.selectionEnd - activeEditor.selectionStart <= DragExcerpt.maximumBytes
    }

    @objc func dragExcerpt(_ sender: Any?) {
        guard canDragExcerpt, matchesSourceContext(sender), let window = hostWindow,
            let document = document as? TextDocument, document.isOpen, !document.isHeldForQuit
        else { return }
        let editor = activeEditor
        guard let excerpt = DragExcerpt(editor: editor) else {
            showTransientStatus(
                Strings.text("share.excerpt.limit", "Choose a shorter passage to drag with formatting."))
            return
        }
        let revision = editor.revision, epoch = document.loadEpoch
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        let alert = NSAlert()
        alert.messageText = Strings.text("share.excerpt.title", "Drag a copy of the selection")
        alert.informativeText = Strings.text(
            "share.excerpt.instructions",
            "Drag the text icon to a destination, or choose Copy. The destination can use formatted or plain text.")
        alert.addButton(withTitle: Strings.text("share.excerpt.copy", "Copy"))
        alert.addButton(withTitle: Strings.text("share.excerpt.cancel", "Cancel")).keyEquivalent = "\u{1b}"
        let sheet = alert.window
        let handle = ExcerptDragHandle(frame: NSRect(x: 0, y: 0, width: 48, height: 48))
        handle.identifier = NSUserInterfaceItemIdentifier("share.excerpt.handle")
        let label = Strings.text("share.excerpt.handle", "Selected text")
        handle.image = NSImage(systemSymbolName: "text.document", accessibilityDescription: label)
        handle.imageScaling = .scaleProportionallyUpOrDown
        handle.contentTintColor = .labelColor
        handle.setAccessibilityElement(true)
        handle.setAccessibilityLabel(label)
        handle.setAccessibilityHelp(alert.informativeText)
        handle.toolTip = alert.informativeText
        alert.accessoryView = handle

        let currentItem: () -> NSPasteboardItem? = { [weak self, weak window, weak sheet] in
            guard let self else { return nil }
            guard self.isActiveTab, self.isPresented, self.hostWindow === window, !self.host.isMutatingGroups,
                self.document === document, self.activeEditor === editor, self.viewMode != .preview,
                document.isOpen, !document.isHeldForQuit, document.loadEpoch == epoch, editor.revision == revision,
                editor.selectionAnchor == anchor,
                editor.selectionCaret == caret, editor.selectionCount == 1, !editor.selectionIsRectangular
            else {
                if let window, let sheet, sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
                self.showTransientStatus(
                    Strings.text("share.excerpt.changed", "The selection changed. Choose Drag Excerpt again."))
                return nil
            }
            return excerpt.pasteboardItem()
        }
        handle.currentItem = { [weak sheet, weak window] in
            guard let sheet, let window, sheet.sheetParent === window, window.attachedSheet === sheet else {
                return nil
            }
            return currentItem()
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            handle.currentItem = nil
            guard response == .alertFirstButtonReturn, let item = currentItem() else { return }
            guard let board = RuntimeEnvironment.current.generalPasteboard() else {
                self?.showTransientStatus(Strings.text("share.excerpt.copyFailed", "Couldn’t copy the excerpt."))
                return
            }
            board.clearContents()
            if !board.writeObjects([item]) {
                self?.showTransientStatus(Strings.text("share.excerpt.copyFailed", "Couldn’t copy the excerpt."))
            }
        }
    }
}
