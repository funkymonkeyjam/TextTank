// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func mapAddressChecks() throws {
        let address = "12 Rue de l’Été #5+6 & 7, Montréal\nQuébec, H1A 1A1"
        let start = Date()
        let samples = [
            address, "東京都千代田区丸の内1丁目", "١٢ شارع النيل، شقة ٤", "4 % + ? &query=other #5", "Rue Victor Hugo, Lyon"
        ]
        for value in samples {
            let url = try requireValue(MapAddress.request(value), "067 accepts international address")
            let components = try requireValue(URLComponents(url: url, resolvingAgainstBaseURL: false), "067 parse")
            check(
                components.scheme == "https" && components.host == "maps.apple.com" && components.path == "/search"
                    && components.fragment == nil && components.queryItems == [.init(name: "query", value: value)],
                "067 exact single address query")
        }
        for value in [
            "", "   ", "secret memo", "call me now", "\t12 Main St", "12", "Address", "https://example.com/2",
            "12 test@example.org", "12 Lane\u{202e}", "12 Lane\0", String(repeating: "1a", count: 257)
        ] {
            check(MapAddress.request(value) == nil, "067 invalid or oversized address refused")
        }
        for _ in 0..<1000 { _ = MapAddress.request(address) }
        print("TIMING 067 1000 address requests ms", Date().timeIntervalSince(start) * 1000)
        let doc = DocumentFactory.makeUntitled()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "067 tab")
        let parent = try requireValue(tab.hostWindow, "067 parent")
        let editor = tab.activeEditor
        let prefix = "private 👋 "
        _ = editor.replaceSelection(prefix + "12 St" + " private")
        _ = editor.setSelectionAnchor(prefix.utf8.count + 5, caret: prefix.utf8.count)
        _ = parent.makeFirstResponder(editor.rotorTextView)
        let original = editor.checkedUTF8Data, revision = editor.revision, selection = editor.selectionSnapshot,
            recovery = doc.recoveryID
        let target = try requireValue(DetectionSelection(tab), "067 capture")
        let review = AddressReview(target, address: target.text)
        var sent = [URL]()
        review.send = { url, done in
            sent.append(url)
            done(false)
        }
        review.show(in: parent, owner: tab)
        defer { review.form.close() }
        check(review.field.string == "12 St" && sent.isEmpty, "067 private surroundings excluded before consent")
        review.field.string = ""
        review.submit()
        check(sent.isEmpty && !review.form.validation.isHidden, "067 invalid input stays for correction")
        func confirm(_ review: AddressReview) throws {
            let box = try requireValue(
                descendants(review.form.window.contentView!).first { $0.identifier?.rawValue == "mapAddress.confirm" }
                    as? NSButton, "067 consent")
            box.performClick(nil)
        }
        review.field.string = "12 Main St\nprivate notes"
        review.submit()
        check(sent.isEmpty, "067 unconfirmed surrounding prose never sent")
        try confirm(review)
        review.field.string = address
        review.submit()
        check(sent.isEmpty, "067 changed value requires fresh approval")
        review.textDidChange(Notification(name: NSText.didChangeNotification))
        try confirm(review)
        review.submit()
        check(
            sent == [MapAddress.request(address)!] && review.field.isEditable && !review.form.validation.isHidden,
            "067 only edited address sent and failure recoverable")
        check(
            editor.checkedUTF8Data == original && editor.revision == revision && editor.selectionSnapshot == selection
                && doc.recoveryID == recovery, "067 document selection and recovery unchanged")
        _ = editor.setSelectionAnchor(0, caret: 0)
        review.submit()
        check(sent.count == 1, "067 stale selection rejected")
        review.form.close()
        _ = editor.setSelectionAnchor(prefix.utf8.count + 5, caret: prefix.utf8.count)
        _ = parent.makeFirstResponder(editor.rotorTextView)
        let success = AddressReview(try requireValue(DetectionSelection(tab), "067 recapture"), address: address)
        success.send = { url, done in
            sent.append(url)
            done(true)
        }
        success.show(in: parent, owner: tab)
        try confirm(success)
        success.submit()
        success.submit()
        check(sent.count == 2 && !success.form.acceptsActions, "067 success closes and duplicate action refused")
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(editor.byteLength == 0, "067 editor Undo still targets the original edit")
        let detail = "42 Wallaby Way, Sydney NSW 2000, Australia"
        let sample = "https://example.org/public\n" + detail
        editor.text = sample
        _ = parent.makeFirstResponder(editor.rotorTextView)
        _ = editor.setSelectionAnchor(sample.utf8.count, caret: 0)
        tab.beginDetection(copy: { _ in false }, open: { _ in false })
        let sheet = try requireValue(parent.attachedSheet, "067 detection sheet")
        let views = descendants(sheet.contentView!)
        let choices = try requireValue(
            views.first { $0.identifier?.rawValue == "detection.choices" } as? NSPopUpButton, "067 choices")
        let map = try requireValue(
            views.first { $0.identifier?.rawValue == "detection.map" } as? NSButton, "067 map action")
        try require(spinUntil("067 detection") { choices.isEnabled }, "067 results")
        check(map.isHidden, "067 web result hides address action")
        choices.selectItem(at: 1)
        try require(
            NSApp.sendAction(
                try requireValue(choices.action, "067 selection action"), to: choices.target, from: choices),
            "067 choose address")
        check(!map.isHidden && map.isEnabled, "067 address result offers review")
        map.performClick(nil)
        try require(
            spinUntil("067 transition") { parent.attachedSheet != nil && parent.attachedSheet !== sheet },
            "067 address review replaces detection")
        let mapped = try requireValue(parent.attachedSheet, "067 review")
        let controls = descendants(mapped.contentView!)
        let field = try requireValue(
            controls.first { $0.identifier?.rawValue == "mapAddress.value" } as? NSTextView, "067 exact review")
        check(field.string == detail && mapped.firstResponder === field, "067 address only without link or prose")
        let cancel = try requireValue(
            controls.first { $0.identifier?.rawValue == "mapAddress.cancel" } as? NSButton, "067 cancel")
        cancel.performClick(nil)
        check(editor.checkedUTF8Data == Data(sample.utf8), "067 cancellation leaves source unchanged")
    }
}
