// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func captureChecks(root: URL) throws {
        let settings = SettingsController(url: root.appendingPathComponent("Capture-settings.json"))
        let prior = DocumentFactory.makeUntitled()
        defer { prior.close() }
        let pane = try requireValue(prior.presentation, "079 previous tab")
        let host = pane.host
        let priorText = "Preserve this unsaved draft."
        _ = prior.editor.replaceSelection(priorText)
        let previousRevision = prior.editor.revision
        let previousID = prior.recoveryID
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("Private test clipboard", forType: .string)
        let generation = board.changeCount
        let old = RuntimeEnvironment.dependencies
        defer { RuntimeEnvironment.dependencies = old }
        var dependencies = RuntimeEnvironment.current
        var reads = 0
        dependencies.generalPasteboard = {
            reads += 1
            return board
        }
        RuntimeEnvironment.dependencies = dependencies
        var menus = [NSMenu]()
        var removals = 0
        var returns = 0
        var permitted = true
        var alreadyActive = false
        var suspendOnActivation = false
        let controller = CaptureController(
            settings: settings, available: { permitted },
            install: { menu in
                menus.append(menu)
                return { removals += 1 }
            },
            activate: {
                if suspendOnActivation { permitted = false }
                if alreadyActive { return nil }
                return { returns += 1 }
            })
        defer { controller.stop() }
        settings.onCaptureChange = { [weak controller] in controller?.refresh() }
        let start = Date()
        for _ in 0..<1000 { controller.refresh() }
        print("PERF 079 disabled refresh 1000 iterations ms=\(Date().timeIntervalSince(start)*1000)")
        check(!controller.enabled && menus.isEmpty && removals == 0, "079 no menu or side effects by default")
        let before = NSDocumentController.shared.documents.count
        controller.newCapture(nil)
        check(NSDocumentController.shared.documents.count == before, "079 opt-in required")
        controller.toggle(nil)
        controller.refresh()
        try require(controller.enabled && menus.count == 1, "079 single menu installed on opt-in")
        check(SettingsController(url: settings.url).value.showCapture == true, "079 opt-in persists")
        let menu = try requireValue(menus.first, "079 menu")
        let new = try requireValue(menu.item(withTitle: "New Capture"), "079 new")
        let done = try requireValue(menu.item(withTitle: "Finish Capture"), "079 finish")
        let cancel = try requireValue(menu.item(withTitle: "Cancel Empty Capture"), "079 cancel")
        check(
            menu.items.allSatisfy {
                $0.target === controller && !$0.title.isEmpty && $0.toolTip?.isEmpty == false
                    && $0.keyEquivalent.isEmpty
            }, "079 scoped menu commands with no global shortcut")
        check(
            controller.validateMenuItem(new) && !controller.validateMenuItem(done)
                && !controller.validateMenuItem(cancel), "079 only new available initially")
        permitted = false
        controller.newCapture(nil)
        check(
            !controller.validateMenuItem(new) && NSDocumentController.shared.documents.count == before,
            "079 lifecycle guard prevents new capture")
        permitted = true
        suspendOnActivation = true
        controller.newCapture(nil)
        check(
            !permitted && NSDocumentController.shared.documents.count == before,
            "079 activation cannot bypass a new review")
        suspendOnActivation = false
        permitted = true
        let priorProbe = host.attachedSheetProbe
        host.attachedSheetProbe = { true }
        controller.newCapture(nil)
        host.attachedSheetProbe = priorProbe
        check(NSDocumentController.shared.documents.count == before, "079 parent sheet protects workspace focus")
        func begin() throws -> TextDocument {
            let started = Date()
            try require(
                NSApp.sendAction(#selector(CaptureController.newCapture(_:)), to: controller, from: new),
                "079 menu dispatch")
            let doc = try requireValue(host.active?.document as? TextDocument, "079 active document")
            try require(
                doc !== prior && doc.fileURL == nil && doc.presentation?.host === host,
                "079 ordinary untitled Source tab")
            print("PERF 079 new capture ms=\(Date().timeIntervalSince(started)*1000)")
            return doc
        }
        let blank = try begin()
        defer { if blank.isOpen { blank.close() } }
        check(
            blank.editor.byteLength == 0 && reads == 0 && board.changeCount == generation,
            "079 does not sample clipboard")
        check(host.window?.firstResponder === blank.editor.rotorTextView, "079 keyboard focus moves to draft")
        check(controller.validateMenuItem(cancel) && !controller.validateMenuItem(done), "079 empty capture can cancel")
        let repeated = try begin()
        check(
            repeated === blank && NSDocumentController.shared.documents.count == before + 1,
            "079 repeated empty request reuses the tab")
        controller.cancelCapture(nil)
        try require(spinUntil("079 blank tab closes") { !blank.isOpen }, "079 untouched capture cancellation")
        check(host.active === pane && returns == 1, "079 cancellation restores prior tab and focus")
        let draft = try begin()
        defer { draft.close() }
        let text = "Café مرحبا 🥝\r\n"
        _ = draft.editor.replaceSelection(text)
        controller.cancelCapture(nil)
        check(
            draft.isEditedUntitled && !controller.validateMenuItem(cancel) && controller.validateMenuItem(done),
            "079 edited capture cannot be silently cancelled")
        check(draft.holdForQuit(), "079 normal Quit verifies private recovery")
        defer { draft.releaseQuitHold() }
        let snapshot = try TextDocument.recovery.load(id: draft.recoveryID)
        check(
            snapshot.text.utf8.elementsEqual(text.utf8) && !controller.validateMenuItem(done),
            "079 verified recovery contains the exact captured draft")
        draft.releaseQuitHold()
        check(draft.isDocumentEdited, "079 cancelled Quit restores edited state")
        controller.finishCapture(nil)
        check(
            host.active === pane && returns == 2 && draft.isOpen && draft.isEditedUntitled,
            "079 finish keeps draft and restores prior tab")
        let firstNote = try begin()
        defer { firstNote.close() }
        _ = firstNote.editor.replaceSelection("First note")
        alreadyActive = true
        let nextNote = try begin()
        defer { nextNote.close() }
        _ = nextNote.editor.replaceSelection("Next note")
        controller.finishCapture(nil)
        check(
            returns == 3 && host.active === firstNote.presentation && firstNote.editor.text == "First note"
                && nextNote.isEditedUntitled && nextNote.editor.text == "Next note",
            "079 repeated edited capture preserves original app handoff and both drafts")
        alreadyActive = false
        let switched = try begin()
        defer { switched.close() }
        _ = switched.editor.replaceSelection("Keep me")
        controller.didResign(Notification(name: NSApplication.didResignActiveNotification, object: NSApp))
        controller.finishCapture(nil)
        check(
            returns == 3 && switched.isEditedUntitled && host.active === firstNote.presentation,
            "079 independent deactivation forgets former app handoff")
        host.activate(pane)
        let second = try begin()
        defer { second.close() }
        check(
            second.recoveryID != draft.recoveryID && second.editor.byteLength == 0, "079 repeated notes are independent"
        )
        _ = second.editor.replaceSelection("keep undo")
        second.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        controller.cancelCapture(nil)
        check(
            second.isOpen && !controller.validateMenuItem(cancel) && controller.validateMenuItem(done),
            "079 changed then emptied draft retains Undo")
        second.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "redo"))
        check(second.editor.text == "keep undo", "079 ordinary Redo after rejected cancellation")
        host.activate(pane)
        controller.finishCapture(nil)
        check(
            returns == 3 && host.active === pane && !controller.validateMenuItem(done),
            "079 stale capture cannot redirect another tab")
        second.showWindows()
        controller.toggle(nil)
        check(
            removals == 1 && !controller.enabled && SettingsController(url: settings.url).value.showCapture == false,
            "079 opt-out removes item and persists")
        check(
            second.isEditedUntitled && second.editor.text == "keep undo" && draft.editor.text == text,
            "079 opt-out preserves all draft bytes")
        controller.toggle(nil)
        check(menus.count == 2 && !controller.validateMenuItem(done), "079 re-enable creates one fresh session")
        try settings.save(EditorSettings())
        check(removals == 2 && !controller.enabled, "079 settings reset removes item")
        check(
            prior.recoveryID == previousID && prior.editor.revision == previousRevision
                && prior.editor.text == priorText, "079 original unsaved tab untouched")
        check(reads == 0 && board.changeCount == generation, "079 no automatic pasteboard access")
    }
}
