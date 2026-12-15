// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func detectionChecks() throws {
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "066 source")
        let editor = tab.activeEditor, parent = try requireValue(tab.hostWindow, "066 parent")
        let first = "https://example.org/202-555-0173", second = "https://example.com/public"
        let prefix = "https://private.example.org/\r\n"
        let chosen = "👩🏽‍💻 e\u{301} \(first)\n`https://hidden.example.com`\n\(second)"
        let source = prefix + chosen + "\r\nhttps://private.example.org/"
        let start = prefix.utf8.count, end = start + chosen.utf8.count
        editor.text = source
        editor.resetUndoHistory()
        editor.setSavePoint()
        try require(parent.makeFirstResponder(editor) && editor.setSelectionAnchor(start, caret: start), "066 focus")
        check(!tab.canDetectInformation, "066 no implicit whole document")
        try require(
            editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)]),
            "066 multiple")
        check(!tab.canDetectInformation, "066 no ambiguous multiple selection")
        try require(editor.setSelectionAnchor(end, caret: start), "066 reverse")
        editor.readOnly = true
        let revision = editor.revision, selection = editor.selectionSnapshot, focus = parent.firstResponder
        let capture = try requireValue(DetectionSelection(tab), "066 capture")
        check(capture.isCurrent() && capture.text.utf8.elementsEqual(chosen.utf8), "066 exact selected bytes")
        var copies: [String] = [], links: [URL] = []
        func show() throws -> NSWindow {
            tab.beginDetection(
                copy: {
                    copies.append($0)
                    return false
                },
                open: {
                    links.append($0)
                    return false
                })
            return try requireValue(parent.attachedSheet, "066 sheet")
        }
        func control<T: NSView>(_ sheet: NSWindow, _ id: String, _ type: T.Type) throws -> T {
            let root = try requireValue(sheet.contentView, "066 sheet content")
            return try requireValue(
                descendants(root).first { $0.identifier?.rawValue == "detection." + id } as? T, "066 " + id)
        }
        let sheet = try show()
        let popup = try control(sheet, "choices", NSPopUpButton.self)
        let copy = try control(sheet, "copy", NSButton.self), open = try control(sheet, "open", NSButton.self)
        let cancel = try control(sheet, "cancel", NSButton.self)
        let value = try control(sheet, "value", NSTextView.self)
        let status = try control(sheet, "status", NSTextField.self)
        try require(spinUntil("066 detection") { popup.isEnabled }, "066 loaded")
        check(
            popup.numberOfItems == 2 && value.string == first && copies.isEmpty && links.isEmpty,
            "066 only selected prose and no nested phone result or automatic actions")
        check(
            !value.isEditable && !value.isSelectable && value.accessibilityLabel()?.isEmpty == false
                && popup.accessibilityLabel()?.isEmpty == false && open.accessibilityLabel()?.isEmpty == false,
            "066 exact read-only result and accessible controls")
        sheet.setContentSize(sheet.contentMinSize)
        sheet.contentView?.layoutSubtreeIfNeeded()
        check(
            sheet.firstResponder === popup && open.isEnabled && open.keyEquivalent.isEmpty && !value.visibleRect.isEmpty
                && !cancel.visibleRect.isEmpty && !open.visibleRect.isEmpty,
            "066 minimum size with explicit open and initial focus")
        try recordReviewAppearances(sheet, as: "detection")
        func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: sheet.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code), "066 key")
        }
        let tabKey = try key(48, "\t")
        sheet.sendEvent(tabKey)
        check(sheet.firstResponder === value, "066 Tab reaches the review area")
        sheet.sendEvent(tabKey)
        check(sheet.firstResponder === cancel, "066 Tab reaches Cancel")
        sheet.sendEvent(tabKey)
        check(sheet.firstResponder === copy, "066 Tab reaches Copy")
        sheet.sendEvent(tabKey)
        check(sheet.firstResponder === open, "066 Tab reaches Open Link")
        sheet.sendEvent(try key(48, "\t", .shift))
        check(sheet.firstResponder === copy, "066 reverse Tab reaches Copy")
        popup.selectItem(at: 1)
        try require(
            NSApp.sendAction(try requireValue(popup.action, "066 chooser action"), to: popup.target, from: popup),
            "066 select")
        check(value.string == second && links.isEmpty, "066 explicit choice shows exact next value")
        open.performClick(nil)
        check(
            links.map(\.absoluteString) == [second] && !status.stringValue.isEmpty && parent.attachedSheet === sheet,
            "066 unavailable handoff keeps review open without retry or surrounding data")
        check(copy.title == "Copy Link", "066 copy names the selected kind")
        copy.performClick(nil)
        check(copies == [second] && !status.stringValue.isEmpty, "066 unavailable copy reports failure for exact item")
        try require(editor.setSelectionAnchor(start, caret: end), "066 reverse during review")
        open.performClick(nil)
        check(
            links.count == 1 && !capture.isCurrent() && !copy.isEnabled && value.string.isEmpty,
            "066 stale selection rejects dispatch and retires results")
        let escape = try key(53, "\u{1b}")
        try require(cancel.keyEquivalent == "\u{1b}" && sheet.performKeyEquivalent(with: escape), "066 Escape")
        try require(
            spinUntil("066 close") { parent.attachedSheet == nil && parent.firstResponder === focus }, "066 back")
        try require(editor.setSelectionAnchor(end, caret: start), "066 restore reverse")
        let pending = try show()
        try control(pending, "cancel", NSButton.self).performClick(nil)
        try require(spinUntil("066 cancel") { parent.attachedSheet == nil }, "066 cancelled")
        check(
            editor.revision == revision && editor.selectionSnapshot == selection && editor.readOnly
                && editor.checkedUTF8Data == Data(source.utf8) && !editor.modified && sci(editor, 2174) == 0
                && copies.count == 1 && links.count == 1,
            "066 cancellation preserves source state, bytes, selection and Undo")
        editor.readOnly = false
        editor.text = source + "!"
        try require(editor.setSelectionAnchor(end, caret: start), "066 same interval")
        check(!capture.isCurrent(), "066 same text at same range after revision is stale")
        let large = String(repeating: "a", count: DetectionSelection.maximumBytes + 1)
        editor.text = large
        try require(editor.setSelectionAnchor(0, caret: large.utf8.count), "066 large selection")
        check(!tab.canDetectInformation && DetectionSelection(tab) == nil, "066 oversize selection rejected")
        try detectionBoundaryChecks()
    }

    @MainActor private static func detectionBoundaryChecks() throws {
        let link = "https://example.com/path"
        let literal = "~~~\r\n" + link + "\r\n~~~"
        let spans = try ProseRanges.collect(Data(literal.utf8), markdown: true, detecting: 5..<(5 + link.utf8.count))
        check(spans.isEmpty, "066 fence starts outside the chosen passage")
        let structured = Data("{\"link\": \"https://example.org/\"}\nlet url = \"https://example.com/\"".utf8)
        let dataSpans = try ProseRanges.collect(structured, markdown: false, detecting: structured.indices)
        check(dataSpans.isEmpty, "066 plain text data and assignments excluded")
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        func item(_ text: String, suffix: String = "") throws -> DetectedInformation? {
            let match = try requireValue(
                detector.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)), "066 match")
            return DetectedInformation(match, in: text, source: Data((text + suffix).utf8), offset: 0)
        }
        let truncated = try item(link, suffix: "/private"), split = try item(link, suffix: "*extra*")
        check(truncated == nil && split == nil, "066 refuse partial targets at selection and markup boundaries")
        let unsafe = try item("https://user:pass@example.com")
        if case .web(.some) = unsafe?.kind {
            check(false, "066 no credential handoff")
        } else {
            check(true, "066 no credential handoff")
        }
        let native = try NSDataDetector(
            types: NSTextCheckingResult.CheckingType([.date, .phoneNumber, .address]).rawValue)
        for (index, text) in ["04/05/2028", "+44 20 7946 0958", "1 Apple Park Way, Cupertino, CA 95014"].enumerated() {
            let match = try requireValue(
                native.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)), "066 native detail")
            let detail = try requireValue(
                DetectedInformation(match, in: text, source: Data(text.utf8), offset: 0), "066 recognized")
            let correct: Bool
            switch (index, detail.kind) {
            case (0, .date), (1, .phone), (2, .address): correct = true
            default: correct = false
            }
            check(
                correct && detail.value == text, "066 original ambiguous date, international number or address \(index)"
            )
        }
    }
}
