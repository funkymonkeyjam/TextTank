import AppKit
@testable import TextTankCore
@testable import TextTankRuntime
import EditorBridge
import NativeSearch
import Darwin

@MainActor private final class IntegrationCheckContext {
    let isolated: IsolatedSupportDirectory
    init() throws { isolated = try IsolatedSupportDirectory("TabIntegrationProcess") }
}
@MainActor private final class IntegrationCheckDelegate: NSObject, NSApplicationDelegate {
    var launched: (() -> Void)?
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ note: Notification) { launched?() }
}
@MainActor enum TabIntegrationNativeChecks {
    static func runApplicationProcess() -> Never {
        do {
            let context = try IntegrationCheckContext()
            LanguageController.bundledCatalogURL = TestPaths.resources.appendingPathComponent("LanguageProfiles.json")
            NativeFixtureEnvironment.install()
            let documents = TextDocumentController(), app = NSApplication.shared, delegate = IntegrationCheckDelegate()
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            delegate.launched = {
                let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
                    MainActor.assumeIsolated { () -> Void in
                        Checks.run("TabIntegrationNativeChecks") {
                            defer {
                                context.isolated.restore()
                                NativeFixtureEnvironment.restore()
                            }
                            check(
                                NSDocumentController.shared === documents && app.isRunning,
                                "T4 owned actual AppKit controller/loop")
                            try run(root: context.isolated.url)
                            Checks.summary { "PASS TabIntegrationNativeChecks: \(Checks.count) native assertions" }
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .default)
            }
            withExtendedLifetime(delegate) { app.run() }
        } catch { Checks.fail("T4 native setup: \(error)", file: #filePath, line: #line) }
        Checks.finish("TabIntegrationNativeChecks")
    }
    @MainActor private static func pasteViews(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(pasteViews)
    }

    @MainActor static func pasteThroughChecks() throws {
        let isolated = try IsolatedSupportDirectory("PasteThroughWorkflow")
        defer { isolated.restore() }
        let doc = DocumentFactory.makeUntitled(display: false, populate: { _ = $0.editor.loadDocumentText("A 雪 B") })
        let neighbor = DocumentFactory.makeUntitled(
            display: false, populate: { _ = $0.editor.loadDocumentText("other") })
        defer {
            doc.close()
            neighbor.close()
        }
        var editor = doc.editor
        let app = AutomationController(editorProvider: { editor }, newDocument: { _ in })
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        app.pasteboard = board
        var workflow = AutomationDefinition.recipeFixture
        workflow.id = UUID()
        workflow.name = "Private clipboard transform"
        workflow.steps = [.init(kind: .replaceLiteral, find: "cat", replacement: "犬")]
        workflow.input = .file
        workflow.output = .newDocument
        workflow.previewBeforeApply = false
        try app.persistLibrary(.init(workflows: [workflow]))
        let store = AppStorage.url(.automations), saved = try Data(contentsOf: store)
        let paste = app.pasteThroughMenu()
        let action = try requireValue(
            paste.items.first { $0.representedObject as? String == workflow.id.uuidString },
            "explicit saved Paste Through menu item")
        let first = try requireValue(action.action, "Paste Through selector")
        let recorder = MacroController(editorProvider: { editor })
        var committed = 0
        app.prepareTransformedPaste = { target in
            let finish = recorder.prepareUnrecordedChange(in: target, reason: "A transformed paste was committed.")
            return { applied in
                if applied { committed += 1 }
                finish?(applied)
            }
        }
        _ = doc.editor.setSelectionAnchor(2, caret: 5)
        doc.editor.resetUndoHistory()
        board.clearContents()
        _ = board.setString("cat\r\n", forType: .string)
        let originalChange = board.changeCount
        check(NSApp.sendAction(first, to: action.target, from: action), "real saved transformation action dispatches")
        check(
            doc.editor.text == "A 犬\r\n B" && neighbor.editor.text == "other" && committed == 1,
            "saved step replaces only the captured multibyte selection")
        _ = doc.editor.executeCommand(.init(rawValue: "undo"))
        check(
            doc.editor.text == "A 雪 B" && board.changeCount == originalChange
                && board.string(forType: .string) == "cat\r\n",
            "one Undo restores bytes and transformed paste never writes the clipboard")
        let fresh = AutomationController(editorProvider: { editor }, newDocument: { _ in })
        check(
            fresh.pasteThroughMenu().items.first { $0.representedObject as? String == workflow.id.uuidString }?.state
                == .on,
            "a fresh controller reads the last successful choice from its separate store")
        check(try Data(contentsOf: store) == saved, "invocation preserves every byte of the saved workflow library")
        _ = doc.editor.setSelectionAnchor(1, caret: 1)
        try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
        check(doc.editor.text == "A犬\r\n 雪 B", "caret-only invocation inserts the same transformed text")
        _ = doc.editor.executeCommand(.init(rawValue: "undo"))
        board.clearContents()
        let emptyBoardCount = board.changeCount
        recorder.startRecording()
        do {
            try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
            check(false, "empty clipboard rejected")
        } catch {}
        do {
            try app.runSavedAutomation(id: UUID(), pasteThrough: true)
            check(false, "missing workflow rejected")
        } catch {}
        check(
            doc.editor.text == "A 雪 B" && board.changeCount == emptyBoardCount && recorder.isRecording(in: doc.editor),
            "empty and missing cases preserve document, clipboard and active macro capture")
        _ = board.setString("cat", forType: .string)
        _ = doc.editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 5)]
        )
        do {
            try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
            check(false, "multiple selections rejected")
        } catch {}
        check(
            doc.editor.text == "A 雪 B" && recorder.isRecording(in: doc.editor), "invalid selection keeps text and macro"
        )
        _ = doc.editor.setSelectionAnchor(0, caret: 0)
        _ = doc.editor.executeCommand(.init(rawValue: "newLine"))
        recorder.stopRecording()
        _ = doc.editor.executeCommand(.init(rawValue: "undo"))
        workflow.previewBeforeApply = true
        try app.persistLibrary(.init(workflows: [workflow]))
        let beforeCancel = try Data(contentsOf: store), originalText = doc.editor.text
        var confirmed = false, didRespond = false, changeDestination = false
        let response = Timer(timeInterval: 0.03, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let content = NSApp.modalWindow?.contentView,
                    let button = pasteViews(content).compactMap({ $0 as? NSButton }).first(where: {
                        $0.title == (confirmed ? "Apply" : "Cancel")
                    })
                else { return }
                editor = neighbor.editor
                if changeDestination { _ = doc.editor.replaceSelection("outside ") }
                if confirmed {
                    app.pasteboard?.clearContents()
                    _ = app.pasteboard?.setString("different clipboard after capture", forType: .string)
                }
                didRespond = true
                button.performClick(nil)
            }
        }
        RunLoop.main.add(response, forMode: .modalPanel)
        defer { response.invalidate() }
        try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
        check(
            try didRespond && doc.editor.text == originalText && neighbor.editor.text == "other"
                && Data(contentsOf: store) == beforeCancel && committed == 2,
            "Cancel after focus moves leaves both editors, saved library and committed-action count intact")
        confirmed = true
        didRespond = false
        editor = doc.editor
        _ = doc.editor.setSelectionAnchor(0, caret: 0)
        try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
        check(
            try didRespond && doc.editor.text == "犬" + originalText && neighbor.editor.text == "other"
                && board.string(forType: .string) == "different clipboard after capture"
                && Data(contentsOf: store) == beforeCancel,
            "confirmed paste uses the frozen input and captured caret even after focus and clipboard change")
        _ = doc.editor.executeCommand(.init(rawValue: "undo"))
        check(doc.editor.text == originalText, "one native Undo reverses the confirmed captured paste")
        editor = doc.editor
        changeDestination = true
        _ = doc.editor.setSelectionAnchor(0, caret: 0)
        do {
            try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
            check(false, "stale captured destination rejected")
        } catch {}
        check(
            try doc.editor.text == "outside " + originalText && neighbor.editor.text == "other"
                && committed == 3 && Data(contentsOf: store) == beforeCancel,
            "confirmed stale paste keeps the external edit")
        editor = doc.editor
        workflow.previewBeforeApply = false
        workflow.steps = [.init(kind: .replaceLiteral, find: "cat", replacement: "")]
        try app.persistLibrary(.init(workflows: [workflow]))
        _ = doc.editor.setSelectionAnchor(0, caret: 7)
        board.clearContents()
        _ = board.setString("cat", forType: .string)
        let selectedText = doc.editor.text, boardCount = board.changeCount
        try app.runSavedAutomation(id: workflow.id, pasteThrough: true)
        check(
            doc.editor.text == selectedText && board.changeCount == boardCount && committed == 3,
            "empty transformed output leaves the selected range and clipboard intact")
    }

    private static func focusModeRecovery(_ draft: TextDocument, tab: EditorWindowController) throws {
        // This process owns the recovery directory. Block only this draft's metadata file.
        draft.flushRecovery()
        let store = TextDocument.recovery
        let file = store.fileURL(for: draft.recoveryID)
        let backup = file.deletingPathExtension().appendingPathExtension("fixture-backup")
        let manager = FileManager.default
        try manager.moveItem(at: file, to: backup)
        defer { if manager.fileExists(atPath: backup.path) { try? manager.moveItem(at: backup, to: file) } }
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        draft.flushRecovery()
        try manager.removeItem(at: file)
        try manager.moveItem(at: backup, to: file)
        tab.showTransientStatus("Temporary search result", announce: false)
        tab.presentationRoot.layoutSubtreeIfNeeded()
        let warning = DocumentChecks.descendants(tab.presentationRoot).compactMap { $0 as? NSTextField }.first {
            $0.identifier?.rawValue == "focus.recoveryWarning"
        }
        check(
            tab.host.isInFocusMode && warning?.isHiddenOrHasHiddenAncestor == false
                && warning?.stringValue.contains("Recovery copy") == true
                && warning?.stringValue.contains("Save") == true && draft.lastRecoveryError != nil,
            "a failed recovery write stays visible above the text through transient messages in Focus Mode")
        if let warning {
            let frame = warning.convert(warning.bounds, to: tab.presentationRoot)
            let text = tab.viewContainer.convert(tab.viewContainer.bounds, to: tab.presentationRoot)
            check(
                frame.minY >= text.maxY && frame.height > 0,
                "the recovery warning occupies its own row above the editor")
        }
        let host = tab.host
        let source = try requireValue(tab.tabID, "fixture: draft tab")
        check(host.setEditorLayout(.twoColumns), "open a second group while recovery has failed")
        let copy = try requireValue(host.openView(source, in: .second), "fixture: second view of the same draft")
        let second = try requireValue(host.presentation(for: copy), "fixture: second draft presentation")
        let secondWarning = DocumentChecks.descendants(second.presentationRoot).first {
            $0.identifier?.rawValue == "focus.recoveryWarning"
        }
        check(secondWarning?.isHidden == false, "opening another view carries the existing recovery warning")
        draft.flushRecovery()
        check(secondWarning?.isHidden == true, "successful recovery clears the warning in both views")
        // Collapsing groups keeps the focused copy. Restore the original view before changing layout.
        host.activate(tab, focus: true)
        check(
            host.setEditorLayout(.single) && host.active === tab,
            "restore the original draft view after the split check")
        let recovered = try store.load(id: draft.recoveryID)
        check(
            recovered.text == draft.editor.text && draft.lastRecoveryError == nil && warning?.isHidden == true
                && tab.host.isInFocusMode, "a successful recovery write clears the warning and keeps Focus Mode active")
    }

    private static func focusModeSave(_ draft: TextDocument, destination: URL) throws {
        let original = Data("Saved version".utf8)
        try original.write(to: destination, options: .withoutOverwriting)
        let bytes = draft.editor.checkedUTF8Data
        var finished = false
        var outcome: Error?
        draft.save(to: destination, ofType: TextDocument.plainTextType, for: .saveAsOperation) { error in
            outcome = error
            finished = true
        }
        let buttons = NSApp.windows.filter(\.isVisible).compactMap(\.contentView)
            .flatMap(DocumentChecks.descendants).compactMap { $0 as? NSButton }
        let cancel = buttons.first {
            !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == "Cancel saving the document"
        }
        check(cancel?.isEnabled == true, "Focus Mode still offers a visible Cancel while preparing a save")
        let panel = cancel?.window as? NSPanel
        let escape = panel.flatMap {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: $0.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
            )
        }
        let escaped = escape.flatMap { panel?.performKeyEquivalent(with: $0) } == true
        check(
            panel?.title.contains(destination.lastPathComponent) == true && NSApp.modalWindow == nil && escaped,
            "the modeless Focus Mode save window names the destination and handles Escape")
        if !escaped, let operation = StatusOperationCenter.shared.operation(for: [draft.editor]) {
            // Keep the private destination intact while reproducing a missing visible control.
            StatusOperationCenter.shared.cancel(operation.id)
        }
        guard spinUntil("the cancelled save returns", { finished }) else { return }
        let disk = try Data(contentsOf: destination)
        check(
            (outcome as? CocoaError)?.code == .userCancelled && disk == original
                && draft.editor.checkedUTF8Data == bytes
                && draft.isDocumentEdited && draft.presentation?.host.isInFocusMode == true
                && panel?.isVisible == false,
            "cancelling save preparation preserves both the previous file and the edited draft in Focus Mode")
    }

    private static func focusModeOpen(_ url: URL, beside neighbor: TextDocument) throws {
        let tab = try requireValue(neighbor.presentation, "fixture: edited tab for Focus Mode")
        let host = tab.host
        let menu = host.groupCommands.menu()
        guard let toggle = menu.items.first(where: { $0.title == "Focus Mode" }), let action = toggle.action else {
            check(false, "View offers Focus Mode in Editor Groups")
            return
        }
        let toolbar = try requireValue(host.window?.toolbar, "fixture: workspace toolbar")
        let toolbarWasVisible = toolbar.isVisible
        let column = neighbor.editor.centeredColumnCharacters
        let text = neighbor.editor.checkedUTF8Data
        let status = try requireValue(
            DocumentChecks.descendants(tab.presentationRoot).first { $0 is StatusBadgeRow }, "fixture: status row")
        check(NSApp.sendAction(action, to: toggle.target, from: toggle), "enter Focus Mode through its command")
        host.window?.contentView?.layoutSubtreeIfNeeded()
        check(
            host.tabStrips.allSatisfy { $0.isHidden && $0.frame.height == 0 }
                && status.isHidden && host.window?.toolbar?.isVisible != true
                && neighbor.editor.centeredColumnCharacters > 0,
            "Focus Mode reclaims the tab strip, hides status and toolbar, and centers the existing editor")
        try focusModeRecovery(neighbor, tab: tab)
        let controller = NSDocumentController.shared
        var delivered = false
        var outcome: Error?
        controller.openDocument(withContentsOf: url, display: true) { _, _, error in
            outcome = error
            delivered = true
        }
        let panel = NSApp.windows.compactMap { $0 as? NSPanel }.first {
            $0.isVisible && $0.title.contains(url.lastPathComponent)
        }
        let controls = panel?.contentView.map(DocumentChecks.descendants) ?? []
        let cancel = controls.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }
        check(
            panel != nil && NSApp.modalWindow == nil && status.isHidden
                && controls.contains { $0 is NSProgressIndicator }
                && cancel?.accessibilityLabel() == "Cancel opening the document",
            "large Open in Focus Mode leaves the bottom hidden and offers modeless progress with Cancel")
        cancel?.performClick(nil)
        _ = spinUntil("Focus Mode open completes", { delivered })
        check(
            (outcome as? CocoaError)?.code == .userCancelled && controller.document(for: url) == nil
                && panel?.isVisible == false && host.active === tab && neighbor.editor.checkedUTF8Data == text
                && neighbor.isDocumentEdited,
            "Cancel in Focus Mode preserves the selected draft and dismisses progress")
        controller.document(for: url)?.close()
        try focusModeSave(
            neighbor, destination: url.deletingLastPathComponent().appendingPathComponent("focus-save.txt"))
        _ = NSApp.sendAction(action, to: toggle.target, from: toggle)
        host.window?.contentView?.layoutSubtreeIfNeeded()
        check(
            host.tabStrips.allSatisfy { !$0.isHidden && $0.frame.height == 32 } && !status.isHidden
                && host.window?.toolbar === toolbar && toolbar.isVisible == toolbarWasVisible
                && neighbor.editor.centeredColumnCharacters == column,
            "leaving Focus Mode restores tab, status, toolbar and column preferences")
    }

    /// File > Open must leave the workspace available to cancel before it publishes a large file.
    private static func cancelLargeOpen(root: URL) throws {
        let controller = NSDocumentController.shared
        let center = StatusOperationCenter.shared
        let previousDelay = center.revealDelay
        center.revealDelay = 0
        defer { center.revealDelay = previousDelay }
        let url = root.appendingPathComponent("large-open-progress.txt")
        var block = Data(repeating: 65, count: 1024 * 1024)
        for index in stride(from: 79, to: block.count, by: 80) { block[index] = 10 }
        try block.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.seekToEnd()
            for _ in 1..<64 { try handle.write(contentsOf: block) }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        var requested = false
        var delivered = false
        var outcome: Error?
        var opened: NSDocument?
        let observer = NotificationCenter.default.addObserver(
            forName: StatusOperationCenter.didChange, object: center, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard !requested, !delivered, let operation = center.operation(for: []) else { return }
                requested = true
                // The user's next input must be able to run between showing progress and finishing the open.
                DispatchQueue.main.async { center.cancel(operation.id) }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        controller.openDocument(withContentsOf: url, display: true) { document, _, error in
            opened = document
            outcome = error
            delivered = true
        }
        let panel = NSApp.windows.compactMap { $0 as? NSPanel }.first {
            $0.isVisible && $0.title.contains(url.lastPathComponent)
        }
        let controls = panel?.contentView.map(DocumentChecks.descendants) ?? []
        let cancel = controls.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }
        check(
            panel != nil && NSApp.modalWindow == nil && cancel?.accessibilityLabel() == "Cancel opening the document"
                && controls.contains { $0 is NSProgressIndicator },
            "Finder open without an editor presents modeless named progress and keyboard Cancel")
        guard spinUntil("large open completes or reports cancellation", { delivered }) else { return }
        check(requested, "a displayed large open exposes a cancellable workspace status operation")
        check(
            (outcome as? CocoaError)?.code == .userCancelled && opened == nil && controller.document(for: url) == nil,
            "cancelling a large open completes as cancelled without publishing a document")
        check(center.operations.isEmpty, "a completed large open releases its progress")
        opened?.close()
        check(panel?.isVisible == false, "cancelling dismisses the first-window progress panel")
        NotificationCenter.default.removeObserver(observer)

        let neighbor = DocumentFactory.makeUntitled()
        neighbor.editor.replaceSelection("kept draft")
        defer { neighbor.close() }
        try focusModeOpen(url, beside: neighbor)
        var replies: [(NSDocument?, Bool, Error?)] = []
        for _ in 0..<2 {
            controller.openDocument(withContentsOf: url, display: true) { replies.append(($0, $1, $2)) }
        }
        check(
            center.operation(for: [neighbor.editor]) != nil
                && !NSApp.windows.contains {
                    $0 is NSPanel && $0.isVisible && $0.title.contains(url.lastPathComponent)
                },
            "an existing editor uses the status row for overlapping large opens")
        guard spinUntil(timeout: 30, "both displayed opens complete", { replies.count == 2 }),
            let doc = replies[0].0 as? TextDocument
        else {
            check(false, "large file was published")
            return
        }
        defer { doc.close() }
        check(
            replies[0].2 == nil && replies[1].2 == nil && !replies[0].1 && replies[1].1
                && replies[1].0 === doc && controller.document(for: url) === doc,
            "two concurrent opens publish one native document and report which request already had it")
        let expected = try WorkspaceStore.fingerprint(ofRegularFileAt: url, maximumBytes: Int.max)
        check(
            doc.originalDiskFingerprint == expected
                && doc.editor.checkedUTF8Data.map { WorkspaceStore.fingerprint($0) } == expected
                && !doc.isDocumentEdited && doc.fileModificationDate != nil
                && NSFileCoordinator.filePresenters.contains { ($0 as AnyObject) === doc },
            "the fully read bytes, modification date and native file presenter survive opening")
        check(
            neighbor.editor.text == "kept draft" && neighbor.isDocumentEdited && center.operations.isEmpty,
            "opening a large file preserves an unrelated unsaved document and clears progress")

        // The large-file path also preserves the ordinary strict UTF-16 codec and its disk format.
        let utf16URL = root.appendingPathComponent("large-open-utf16.txt")
        var encoded = Data([0xFF, 0xFE])
        var words = Data(repeating: 0, count: 1024 * 1024)
        for position in stride(from: 0, to: words.count, by: 2) {
            words[position] = position % 256 == 254 ? 10 : 65
        }
        for _ in 0..<32 { encoded.append(words) }
        try encoded.write(to: utf16URL)
        var encodedReply: (NSDocument?, Error?)?
        controller.openDocument(withContentsOf: utf16URL, display: true) { document, _, error in
            encodedReply = (document, error)
        }
        guard spinUntil(timeout: 45, "large UTF-16 open completes", { encodedReply != nil }),
            let decoded = encodedReply?.0 as? TextDocument
        else {
            check(false, "the normal UTF-16 opening path publishes its document")
            return
        }
        defer { decoded.close() }
        check(
            encodedReply?.1 == nil && decoded.format == FileFormat(encoding: .utf16LE, bom: true)
                && decoded.editor.byteLength == 16 * 1024 * 1024 && !decoded.isDocumentEdited
                && decoded.originalDiskFingerprint == WorkspaceStore.fingerprint(encoded),
            "large UTF-16 opening retains the BOM, encoding, decoded length and original-byte fingerprint")
    }

    private static func structureFoldingChecks(root: URL) throws {
        let url = root.appendingPathComponent("Folding.cpp")
        let source = "int total()\n{\n    if (true)\n    {\n        return 3;\n    }\n    return 0;\n}\n"
        try Data(source.utf8).write(to: url)
        let doc = TextDocument()
        doc.fileURL = url
        try doc.read(from: url, ofType: "public.plain-text")
        defer { doc.close() }
        guard spinUntil("opened C++ has structure for folding", { doc.structureMap != nil }) else { return }
        let editor = doc.editor
        let split = TTEditor(frame: .zero)
        split.shareDocument(with: editor)
        let revision = editor.revision
        _ = editor.setSelectionAnchor(0, caret: 0)
        _ = editor.executeCommand(.init(rawValue: "foldCurrent"))
        check(
            editor.lineIsVisible(1) && !editor.lineIsVisible(2) && !editor.lineIsVisible(8)
                && editor.lineIsVisible(9) && split.lineIsVisible(2),
            "folding at the C++ function name hides the separate brace and keeps the other view open")
        _ = split.executeCommand(.init(rawValue: "foldLevel2"))
        check(
            split.lineIsVisible(3) && !split.lineIsVisible(4) && !split.lineIsVisible(6) && split.lineIsVisible(7),
            "the nested if is the second-level header in a split view")
        _ = editor.executeCommand(.init(rawValue: "unfoldAll"))
        check((1...9).allSatisfy { editor.lineIsVisible($0) }, "Unfold All restores the full document")
        check(
            editor.revision == revision && !editor.modified && editor.text == source,
            "folding preserves the text and Undo"
        )
        doc.usePlainTextLanguage()
        _ = editor.executeCommand(.init(rawValue: "foldAll"))
        check(
            (1...9).allSatisfy { editor.lineIsVisible($0) && split.lineIsVisible($0) },
            "switching to Plain Text expands both views and removes structure arrows")
    }

    static func structureMapChecks(root: URL) throws {
        check(
            DocumentStructure.grammar(profile: "javascript.js", filename: "Part.vue", detectByName: true) == "vue",
            "an automatically recognized Vue file uses its native component grammar")
        check(
            DocumentStructure.grammar(profile: "javascript.js", filename: "Part.vue", detectByName: false)
                == "javascript",
            "a manually chosen JavaScript profile keeps its grammar")
        let url = root.appendingPathComponent("Structure.json")
        try Data("{\"key\":12}".utf8).write(to: url)
        let document = TextDocument()
        document.fileURL = url
        try document.read(from: url, ofType: "public.plain-text")
        defer { document.close() }
        guard
            spinUntil(
                "opened JSON has a document structure map",
                {
                    document.structureMap?.nodeKind(atByte: 7) == "number"
                })
        else { return }
        let editor = document.editor
        _ = editor.setSelectionAnchor(7, caret: 9)
        check(editor.replaceSelection("true"), "ordinary editor input replaces the captured number")
        check(document.structureMap == nil, "the previous syntax map is hidden immediately on edit")
        guard
            spinUntil(
                "the edited revision has a boolean node",
                {
                    document.structureMap?.nodeKind(atByte: 7) == "true"
                })
        else { return }
        editor.executeCommand(.init(rawValue: "undo"))
        guard
            spinUntil(
                "one native Undo restores the number and its structure",
                {
                    document.structureMap?.nodeKind(atByte: 7) == "number"
                })
        else { return }
        check(editor.text == "{\"key\":12}", "structure updates preserve the authoritative text")
        let secondView = TTEditor(frame: .zero)
        secondView.shareDocument(with: editor)
        _ = secondView.setSelectionAnchor(7, caret: 9)
        _ = secondView.replaceSelection("null")
        guard
            spinUntil(
                "an edit from a second view updates the one document map",
                {
                    document.structureMap?.nodeKind(atByte: 7) == "null"
                })
        else { return }
        document.usePlainTextLanguage()
        check(document.structureMap == nil, "explicit Plain Text releases the tree")
        let largeURL = root.appendingPathComponent("large-structure.json")
        try Data(String(repeating: " ", count: SizePolicy.standard.largeLineThreshold + 4).utf8).write(to: largeURL)
        let large = TextDocument()
        large.fileURL = largeURL
        try large.read(from: largeURL, ofType: "public.plain-text")
        defer { large.close() }
        let kotlinURL = root.appendingPathComponent("structure.kt")
        try Data("val amount = 12\n".utf8).write(to: kotlinURL)
        let kotlin = TextDocument()
        kotlin.fileURL = kotlinURL
        try kotlin.read(from: kotlinURL, ofType: "public.plain-text")
        guard spinUntil("a newly opened Kotlin source gets a structure map", { kotlin.structureMap != nil }) else {
            kotlin.close()
            return
        }
        check(
            large.deferredLargeFileLanguage != nil && large.structureMap == nil, "large-file mode stays outside parsing"
        )
        func firstDisplayStyle() -> UInt8 {
            let view = kotlin.editor.subviews[0]
            let selector = NSSelectorFromString("message:wParam:lParam:")
            typealias Message = @convention(c) (AnyObject, Selector, UInt32, UInt, Int) -> Int
            let send = unsafeBitCast(view.method(for: selector), to: Message.self)
            var style: UInt8 = 0
            withUnsafeMutablePointer(to: &style) { byte in
                let args = [UInt(0), 1, UInt(bitPattern: byte)]
                args.withUnsafeBufferPointer { buffer in
                    _ = send(view, selector, 4013, 0x5454434C, Int(bitPattern: buffer.baseAddress))
                }
            }
            return style
        }
        check(
            firstDisplayStyle() != 0,
            "a freshly opened Kotlin declaration uses a grammar color without a native profile")
        kotlin.usePlainTextLanguage()
        check(
            firstDisplayStyle() == 0 && kotlin.structureMap == nil,
            "explicit Plain Text clears filename-only grammar colors and keeps the file text")
        check(kotlin.editor.text == "val amount = 12\n", "changing syntax colors preserves the Kotlin file")
        _ = kotlin.editor.replaceSelection("x")
        kotlin.close()
        check(kotlin.structureMap == nil, "closing a document releases its tree and pending parse")
        check((try? Data(contentsOf: url)) == Data("{\"key\":12}".utf8), "background parsing preserves the source file")
    }

    static func run(root: URL) throws {
        try pasteThroughChecks()
        let priorDelegate = NSApp.delegate, priorServices = EditorServices.current,
            front = NSWorkspace.shared.frontmostApplication
        let app = AppDelegate()
        NSApp.delegate = app
        app.installEditorServices()
        app.buildMenus()
        let host = app.workspaceWindow, commands = host.tabCommands
        defer {
            commands.isTerminating = true
            NSDocumentController.shared.documents.forEach { $0.close() }
            commands.isTerminating = false
            host.window?.orderOut(nil)
            EditorServices.current = priorServices
            NSApp.delegate = priorDelegate
            front?.activate(options: [.activateAllWindows])
        }
        try structureMapChecks(root: root)
        try structureFoldingChecks(root: root)
        try cancelLargeOpen(root: root)
        func reset() {
            commands.isTerminating = true
            NSDocumentController.shared.documents.forEach { $0.close() }
            commands.isTerminating = false
            commands.clearHistory()
            _ = host.setEditorLayout(.single)
        }
        func saved(_ name: String, _ text: String = "alpha beta\n") throws -> TextDocument {
            let url = root.appendingPathComponent(name + ".txt")
            try Data(text.utf8).write(to: url)
            return try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
        }
        func id(_ doc: TextDocument, _ slot: GroupSlot? = nil) -> TabID {
            host.model.groups.filter { slot == nil || $0.slot == slot }.flatMap(\.tabs).first {
                $0.documentID == doc.runtimeID
            }!.id
        }
        let automation = try requireValue(EditorServices.current?.automations, "T4 real automation service")
        var workflow = AutomationDefinition(
            id: UUID(), name: "mutable data name", input: .selection,
            steps: [.init(kind: .replaceLiteral, find: "alpha", replacement: "OMEGA")], output: .editor,
            previewBeforeApply: true)
        try automation.persistLibrary(AutomationLibrary(workflows: [workflow]))
        // Actual workflow preview is held while the workspace changes. Every unrelated byte/revision stays fixed.
        for operation in [
            "switch", "focus", "move", "layout", "collapse", "closeOrigin", "secondEdit", "undo", "reload", "reopen"
        ] {
            reset()
            let source = try saved("source-" + operation), sourceID = id(source)
            let other = try saved("other-" + operation, "unrelated\n"), otherID = id(other)
            _ = host.setEditorLayout(.twoColumns)
            let sibling = try requireValue(host.openView(sourceID, in: .second), "T4 additional source view")
            let siblingEditor = try requireValue(host.presentation(for: sibling)?.primaryEditor, "T4 sibling")
            host.activate(host.presentation(for: sourceID)!)
            source.editor.restoreClosedTabView(anchor: 5, caret: 0, firstVisibleLine: 0)
            let unrelatedRevision = other.editor.revision
            var acted = false, timeout = false
            let start = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let modal = NSApp.modalWindow, !acted else { return }
                    if ProcessInfo.processInfo.systemUptime - start > 8 {
                        timeout = true
                        NSApp.abortModal()
                        return
                    }
                    guard let content = modal.contentView,
                        let apply = DocumentChecks.descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                            $0.title == "Apply"
                        })
                    else { return }
                    acted = true
                    switch operation {
                    case "switch": host.activate(host.presentation(for: otherID)!)
                    case "focus": host.focusGroup(.second)
                    case "move": host.moveTabs([sourceID], target: sourceID, to: .second)
                    case "layout": _ = host.setEditorLayout(.grid2x2)
                    case "collapse":
                        host.focusGroup(.second)
                        _ = host.setEditorLayout(.single)
                    case "closeOrigin": host.closeTab(sourceID, sender: nil)
                    case "secondEdit": siblingEditor.text = "changed through sibling\n"
                    case "undo":
                        siblingEditor.text = "temporary"
                        siblingEditor.executeCommand(.init(rawValue: "undo"))
                    case "reload": try? source.revert(toContentsOf: source.fileURL!, ofType: TextDocument.plainTextType)
                    case "reopen":
                        let url = source.fileURL!
                        source.close()
                        _ = try? DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
                    default: break
                    }
                    apply.performClick(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            let stale = ["secondEdit", "undo", "reload", "reopen"].contains(operation)
            var rejected = false
            do { try automation.runSavedAutomation(id: workflow.id) } catch {
                rejected = true
                check(
                    error.localizedDescription.contains("changed") || error.localizedDescription.contains("closed"),
                    "T4 named stale rejection: \(operation)")
            }
            timer.invalidate()
            check(acted && !timeout, "T4 actual automation held across \(operation)")
            check(rejected == stale, "T4 stale policy \(operation)")
            check(
                other.editor.text == "unrelated\n" && other.editor.revision == unrelatedRevision,
                "T4 unrelated document unchanged \(operation)")
            if !stale {
                check(source.editor.text == "OMEGA beta\n", "T4 exact original document receives result \(operation)")
                source.editor.executeCommand(.init(rawValue: "undo"))
                check(source.editor.text == "alpha beta\n", "T4 one Undo restores whole automation \(operation)")
            } else if source.isOpen {
                check(!source.editor.text.contains("OMEGA"), "T4 stale result never applied \(operation)")
            }
        }
        // Main selection need not be the earliest range. Retiring its view keeps each result paired.
        reset()
        let multi = try saved("multi", "alpha | alpha"), multiID = id(multi)
        _ = host.setEditorLayout(.twoColumns)
        _ = host.openView(multiID, in: .second)
        host.activate(host.presentation(for: multiID)!)
        _ = multi.editor.setSelectionRanges([
            TTSelectionRange(anchor: 13, caret: 8), TTSelectionRange(anchor: 0, caret: 5)
        ])
        var previews = 0
        let multiTimer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, let view = window.contentView,
                    let accept = DocumentChecks.descendants(view).compactMap({ $0 as? NSButton }).first(where: {
                        $0.title == "Accept"
                    })
                else { return }
                if previews == 0 { host.closeTab(multiID, sender: nil) }
                previews += 1
                accept.performClick(nil)
            }
        }
        RunLoop.main.add(multiTimer, forMode: .modalPanel)
        defer { multiTimer.invalidate() }
        try automation.runSavedAutomation(id: workflow.id)
        multiTimer.invalidate()
        check(
            previews == 2 && multi.editor.text == "OMEGA | OMEGA",
            "T4 retired reversed-order multiple selections apply with paired outputs")
        multi.editor.executeCommand(.init(rawValue: "undo"))
        check(multi.editor.text == "alpha | alpha", "T4 retired multiselection one Undo")
        reset()
        let direct = try saved("direct"), directID = id(direct)
        _ = host.setEditorLayout(.grid2x2)
        let directView = try requireValue(host.openView(directID, in: .fourth), "T4 fourth group view")
        let directEditor = host.presentation(for: directView)!.primaryEditor
        directEditor.restoreClosedTabView(anchor: 0, caret: 5, firstVisibleLine: 0)
        workflow.previewBeforeApply = false
        workflow.name = "renamed workflow, same UUID"
        try automation.persistLibrary(AutomationLibrary(workflows: [workflow]))
        try automation.runSavedAutomation(id: workflow.id)
        check(
            direct.editor.text == "OMEGA beta\n" && NSApp.modalWindow == nil,
            "T4 direct apply in fourth group has no new dialog; name is data")
        directEditor.readOnly = true
        rejects("T4 read-only target rejection names document", message: direct.displayName) {
            try automation.runSavedAutomation(id: workflow.id)
        }
        directEditor.readOnly = false
        // Source-bound external results must not outlive or apply stale source bytes.
        // Read-only whole-document sources may export, and caret-only changes are irrelevant.
        for operation in [
            "documentClose", "selectionClose", "edit", "undo", "reload", "selectionDrift", "caret", "readOnly",
            "clipboard"
        ] {
            reset()
            let source = try saved("external-" + operation), sourceID = id(source)
            let bystander = try saved("external-other-" + operation, "unrelated\n")
            let unrelatedRevision = bystander.editor.revision, sourceRevision = source.editor.revision
            host.activate(host.presentation(for: sourceID)!)
            _ = source.editor.setSelectionAnchor(5, caret: 0)
            if operation == "readOnly" { source.editor.readOnly = true }
            var export = workflow
            export.input = operation == "selectionClose" || operation == "selectionDrift" ? .selection : .document
            export.output = .newDocument
            export.previewBeforeApply = true
            if operation == "clipboard" {
                export.input = .clipboard
                let board = NSPasteboard.withUniqueName()
                board.setString("alpha from private board", forType: .string)
                automation.pasteboard = board
            }
            try automation.persistLibrary(AutomationLibrary(workflows: [export]))
            var acted = false, timedOut = false
            let started = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let modal = NSApp.modalWindow, !acted else { return }
                    if ProcessInfo.processInfo.systemUptime - started > 8 {
                        timedOut = true
                        NSApp.abortModal()
                        return
                    }
                    guard let content = modal.contentView,
                        let apply = DocumentChecks.descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                            $0.title == "Apply"
                        })
                    else { return }
                    acted = true
                    switch operation {
                    case "documentClose", "selectionClose", "clipboard": source.close()
                    case "edit": source.editor.text = "later source edit"
                    case "undo":
                        source.editor.text = "temporary"
                        source.editor.executeCommand(.init(rawValue: "undo"))
                    case "reload": try? source.revert(toContentsOf: source.fileURL!, ofType: TextDocument.plainTextType)
                    case "selectionDrift", "caret": _ = source.editor.setSelectionAnchor(3, caret: 3)
                    default: break
                    }
                    apply.performClick(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            var error: Error?
            do { try automation.runSavedAutomation(id: export.id) } catch let failure { error = failure }
            timer.invalidate()
            automation.pasteboard = nil
            let stale = !["caret", "readOnly", "clipboard"].contains(operation)
            check(acted && !timedOut && (error != nil) == stale, "T4 external source validation \(operation)")
            let after = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
            let originals: Set<DocumentID> =
                source.isOpen ? [source.runtimeID, bystander.runtimeID] : [bystander.runtimeID]
            let results = after.filter { !originals.contains($0.runtimeID) }
            check(
                bystander.editor.text == "unrelated\n" && bystander.editor.revision == unrelatedRevision,
                "T4 external output never mutates unrelated document \(operation)")
            if stale {
                check(
                    results.isEmpty && Set(after.map(\.runtimeID)) == originals,
                    "T4 stale external output creates no result or revived document \(operation)")
                check(
                    error?.localizedDescription.contains(source.displayName) == true,
                    "T4 stale external rejection names source \(operation)")
            } else {
                let expected = operation == "clipboard" ? "OMEGA from private board" : "OMEGA beta\n"
                check(
                    results.count == 1 && results[0].editor.text == expected,
                    "T4 current external snapshot exports correctly \(operation)")
                check(
                    !source.isOpen
                        || (source.editor.text == "alpha beta\n" && source.editor.revision == sourceRevision),
                    "T4 allowed external output preserves source bytes/revision \(operation)")
            }
        }
        try automation.persistLibrary(AutomationLibrary(workflows: [workflow]))
        // A modeless palette captures at Run, after a genuine focused-group change.
        reset()
        let paletteA = try saved("palette-A"), paletteAID = id(paletteA)
        let paletteB = try saved("palette-B"), paletteBID = id(paletteB)
        _ = host.setEditorLayout(.twoColumns)
        host.moveTabs([paletteBID], target: paletteBID, to: .second)
        host.activate(host.presentation(for: paletteAID)!)
        _ = paletteA.editor.setSelectionAnchor(0, caret: 5)
        _ = paletteB.editor.setSelectionAnchor(0, caret: 5)
        automation.showPalette()
        let palette = try requireValue(
            FormPanel.visible.first { $0.window.identifier?.rawValue == "automation.palette" }, "T4 actual palette")
        host.focusGroup(.second)
        let run = try requireValue(
            DocumentChecks.descendants(palette.window.contentView!).compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "automation.palette.choose"
            }, "T4 actual palette Run")
        run.performClick(nil)
        check(
            paletteA.editor.text == "alpha beta\n" && paletteB.editor.text == "OMEGA beta\n",
            "T4 palette Run chooses current focused view, not opening view")
        reset()
        let a = try saved("snapshot-A", "é\nalpha\n"), aid = id(a)
        let b = try saved("snapshot-B", "other\n"), bid = id(b)
        _ = host.setEditorLayout(.grid2x2)
        host.setPinnedTabs([aid], target: aid, pinned: true)
        let a2 = try requireValue(host.openView(aid, in: .second), "T4 session shared view")
        host.presentation(for: aid)!.primaryEditor.restoreClosedTabView(anchor: 0, caret: 2, firstVisibleLine: 0)
        host.presentation(for: a2)!.primaryEditor.restoreClosedTabView(anchor: 3, caret: 8, firstVisibleLine: 1)
        host.activate(host.presentation(for: bid)!)
        host.focusGroup(.second)
        a.editor.text = "é\n" + (0..<80).map { "line \($0) alphabet" }.joined(separator: "\n")
        host.presentation(for: aid)!.primaryEditor.restoreClosedTabView(anchor: 3, caret: 8, firstVisibleLine: 3)
        host.presentation(for: a2)!.primaryEditor.restoreClosedTabView(anchor: 8, caret: 3, firstVisibleLine: 30)
        a.flushRecovery()
        let captured = try app.workspace.capture(name: "Stage4")
        check(
            captured.documents.count == 2 && captured.layoutState?.groups.flatMap(\.tabs).count == 3,
            "T4 capture stores text once and three views")
        check(captured.layoutState?.groups[0].tabs[0].isPinned == true, "T4 capture pin prefix")
        let recovery = try TextDocument.recovery.scan().snapshots.filter { $0.id == a.recoveryID }
        check(recovery.count == 1, "T4 shared document writes one recovery snapshot")
        let encoded = try captured.encoded()
        check(!String(decoding: encoded, as: UTF8.self).contains("history"), "T4 session contains no closed history")
        // Actual save/read/restore uses new independent runtime and recovery identities.
        let url = root.appendingPathComponent("layout.texttanksession")
        try WorkspaceStore.save(captured, to: url)
        let loaded = try WorkspaceStore.load(from: url)
        reset()
        let restored = try app.workspace.restore(loaded)
        check(
            restored.count == 2 && host.model.layout == .grid2x2 && host.model.focusedGroup == .second,
            "T4 scenario H restores layout and focus")
        check(
            Set(restored.map(\.runtimeID)).isDisjoint(with: [a.runtimeID, b.runtimeID])
                && Set(restored.map(\.recoveryID)).isDisjoint(with: Set(captured.documents.map(\.id))),
            "T4 restores fresh runtime and recovery identities")
        let savedLayout = try requireValue(captured.layoutState, "T4 saved layout")
        for (savedGroup, actualGroup) in zip(savedLayout.groups, host.model.groups) {
            check(
                savedGroup.tabs.map(\.isPinned) == actualGroup.tabs.map(\.isPinned), "T4 restored pin flags and order")
            check(
                savedGroup.activeTabIndex == actualGroup.tabs.firstIndex { $0.id == actualGroup.activeTab },
                "T4 restored per-group active index")
            for (savedTab, actualTab) in zip(savedGroup.tabs, actualGroup.tabs) {
                let editor = host.presentation(for: actualTab.id)!.primaryEditor
                check(
                    editor.selectionAnchor == savedTab.anchorByte && editor.selectionCaret == savedTab.caretByte,
                    "T4 exact per-view oriented UTF8 selection restored")
                check(editor.firstVisibleLine == savedTab.firstVisibleLine, "T4 exact per-view scroll restored")
            }
        }
        let av = host.presentations.filter { ($0.document as? TextDocument) === restored[0] }
        check(
            av.count == 2 && av[0].primaryEditor.sharesDocument(with: av[1].primaryEditor),
            "T4 restored views share authoritative Scintilla")
        av[0].primaryEditor.text = "shared edit"
        check(av[1].primaryEditor.text == "shared edit", "T4 restored shared edits")
        av[1].primaryEditor.executeCommand(.init(rawValue: "undo"))
        check(av[0].primaryEditor.text == captured.documents[0].text, "T4 restored shared Undo")
        check(restored.allSatisfy { $0.fileURL == nil && $0.isDocumentEdited }, "T4 all snapshots remain unsaved")
        _ = host.setEditorLayout(.single)
        check(
            NSDocumentController.shared.documents.count == 2 && host.presentations.count == 2,
            "T4 restored collapse deduplicates views without documents")
        // Persisted view coordinates are advisory, clamped independently from strict snapshot selection.
        var clamp = loaded
        clamp.layoutState!.groups[0].tabs[0].anchorByte = 1 // continuation byte of é
        clamp.layoutState!.groups[0].tabs[0].caretByte = Int.max
        clamp.layoutState!.groups[0].tabs[0].firstVisibleLine = Int.max
        reset()
        let clamped = try app.workspace.restore(clamp)
        let clampEditor = host.presentation(for: host.model.groups[0].tabs[0].id)!.primaryEditor
        check(
            clampEditor.selectionAnchor == 0 && clampEditor.selectionCaret == clamped[0].editor.byteLength,
            "T4 out-of-range and mid-UTF8 view coordinates clamp")
        check(clampEditor.firstVisibleLine < 100, "T4 extreme scroll clamped")
        // Empty focused pane wins over the legacy activeDocument field.
        var emptyFocus = loaded
        emptyFocus.layoutState!.focusedGroup = .fourth
        reset()
        _ = try app.workspace.restore(emptyFocus)
        check(
            host.model.focusedGroup == .fourth && host.active == nil,
            "T4 saved empty focus obeyed over legacy active document")
        // Unfit / invalid explicit layouts fall back only in an empty workspace.
        for invalid in [false, true] {
            reset()
            var session = loaded
            if invalid { session.layoutState!.groups[0].tabs[0].documentID = DocumentID() }
            _ = try app.workspace.restore(session, availableContent: TabGroupExtent(width: 100, height: 100))
            check(
                host.model.layout == .single && host.presentations.count == 2 && host.model.groups[0].tabs.count == 2,
                "T4 empty fallback keeps every document once")
            check(host.lastTabMessage.contains("will not be applied"), "T4 fallback notice visible and announced")
            reset()
            let existing = try saved("existing-\(invalid)"), existingID = id(existing)
            _ = host.setEditorLayout(.grid2x2)
            host.focusGroup(.third)
            _ = try app.workspace.restore(session, availableContent: TabGroupExtent(width: 100, height: 100))
            check(
                host.model.layout == .grid2x2 && host.model.groups[0].tabs[0].id == existingID
                    && host.model.groups[2].tabs.count == 2,
                "T4 nonempty safety preserves Grid and appends to captured group")
            check(
                existing.editor.text == "alpha beta\n" && host.lastTabMessage.contains("Existing tabs"),
                "T4 merge keeps originals and announces policy")
        }
        reset()
        let old = try WorkspaceStore.load(
            from: TestPaths.fixtures.appendingPathComponent("persistence/Session.texttanksession"))
        _ = host.setEditorLayout(.twoColumns)
        host.focusGroup(.second)
        let legacy = try app.workspace.restore(old)
        check(
            legacy.count == 1 && host.model.layout == .twoColumns && host.model.groups[1].tabs.count == 1,
            "T4 legacy absent layout restores as before in focused group")
        reset()
        if let snapshot = recovery.first {
            let recovered = try TextDocument.openRecovered(snapshot)
            check(host.presentations.count == 1, "T4 recovery opens one document/view without layout")
            let copies = try app.workspace.restore(loaded)
            check(
                copies.count == 2 && copies.allSatisfy { $0 !== recovered }
                    && NSDocumentController.shared.documents.count == 3,
                "T4 explicit session intentionally creates independent copies beside recovery")
        }
        reset()
        try namedWorkspaceChecks(in: host, root: root)
    }

    private static func namedWorkspaceChecks(in host: WorkspaceWindowController, root: URL) throws {
        let previous = EditorServices.current
        let browser = WorkspaceBrowserController(
            storeURL: root.appendingPathComponent("named-browser.json"), recordsSystemRecent: false)
        var services = try requireValue(previous, "T4 injected workspace services")
        services.workspaceBrowserProvider = { browser }
        EditorServices.current = services
        let restoreRoom = WorkspaceRoom.grant(host)
        defer {
            restoreRoom()
            EditorServices.current = previous
        }
        let folder = TextDocument.canonicalDiskURL(root).appendingPathComponent("Named Test", isDirectory: true)
        let extra = folder.appendingPathComponent("Extra", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: extra, withIntermediateDirectories: true)
        let primary = folder.appendingPathComponent("original.txt")
        let missing = folder.appendingPathComponent("missing.txt")
        let link = folder.appendingPathComponent("unsafe.txt")
        let duplicate = folder.appendingPathComponent("other-name.txt")
        let bytes = Data("雪\r\nÀ test\n".utf8)
        try bytes.write(to: primary)
        try files.createSymbolicLink(at: link, withDestinationURL: primary)
        try files.linkItem(at: primary, to: duplicate)
        try browser.store.addFolder(folder)
        try browser.store.setGitMarks(true, for: folder)
        let references = try [primary, missing, link, duplicate].map {
            try LastSessionLayout.File(id: DocumentID(), url: $0)
        }
        var tabs = references.map {
            WorkspaceLayoutState.Tab(
                documentID: $0.id, isPinned: false, anchorByte: 0, caretByte: 0, firstVisibleLine: 0)
        }
        tabs[0].isPinned = true
        tabs[0].caretByte = 3
        var other = tabs[0]
        other.isPinned = false
        other.anchorByte = 7
        other.caretByte = 5
        other.zoom = 3
        other.split = WorkspaceLayoutState.Split(
            otherAnchorByte: 3, otherCaretByte: 0, otherFirstVisibleLine: 0, otherHorizontalOffset: 0,
            activeHorizontalOffset: 0, secondaryActive: true, primaryFraction: 0.45)
        let layout = WorkspaceLayoutState(
            layout: .twoColumns, focusedGroup: .second,
            groups: [
                .init(slot: .first, activeTabIndex: 0, tabs: tabs),
                .init(slot: .second, activeTabIndex: 0, tabs: [other])
            ])
        let definition = NamedWorkspace(
            id: UUID(), name: "Review", session: try LastSessionLayout(files: references, layout: layout),
            folders: [extra], searches: [])
        func reopen(_ value: NamedWorkspace, cancel: Bool = false, stopAfterFirst: Bool = false) throws -> [String] {
            var result: Result<[String], Error>?
            let work = Task { @MainActor in
                do {
                    result = .success(
                        try await NamedWorkspaceOpen.reopen(value, in: host, browser: browser) { count, _ in
                            if stopAfterFirst && count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                        })
                } catch { result = .failure(error) }
            }
            if cancel { work.cancel() }
            spinUntil("named workspace completion") { result != nil }
            return try requireValue(result, "T4 named workspace completion").get()
        }
        do {
            _ = try reopen(definition, cancel: true)
            check(false, "cancelled reopen must not report success")
        } catch is CancellationError {
            check(
                host.presentations.isEmpty && !browser.store.contains(extra),
                "cancel before publication leaves no changes")
        }
        let started = ProcessInfo.processInfo.systemUptime
        let notices = try reopen(definition)
        print(
            "NOTE named workspace including run-loop wait: \((ProcessInfo.processInfo.systemUptime - started) * 1000) ms"
        )
        check(
            notices.contains { $0.contains("missing.txt") } && notices.contains { $0.contains("unsafe.txt") }
                && notices.contains { $0.contains("other-name.txt") },
            "named workspace discloses missing, symbolic and duplicate references")
        check(
            browser.store.contains(folder) && browser.store.contains(extra)
                && browser.store.state.gitFolders?.count == 1 && browser.automaticGitState.gitFolders?.isEmpty != false,
            "add roots without losing existing settings or authorizing Git to run")
        try require(
            host.model.layout == .twoColumns && host.model.groups.map { $0.tabs.count } == [1, 1],
            "named workspace restores both groups after unavailable files are omitted")
        let active = try requireValue(host.active, "named workspace active view")
        let clone = try requireValue(active.secondary, "named workspace split")
        let document = try requireValue(active.document as? TextDocument, "named workspace document")
        check(
            host.model.focusedGroup == .second && host.model.groups[0].tabs[0].isPinned
                && !host.model.groups[1].tabs[0].isPinned && clone.zoomLevel == 3
                && clone.selectionAnchor == 7 && clone.selectionCaret == 5
                && active.primaryEditor.selectionAnchor == 3 && active.primaryEditor.selectionCaret == 0
                && document.editor.sharesDocument(with: clone) && document.editor.utf8Data == bytes
                && !document.isDocumentEdited && NSDocumentController.shared.documents.count == 1,
            "named workspace restores pin order, split focus, zoom and oriented UTF-8 selections over one clean document"
        )
        _ = clone.replaceSelection("edited")
        let dirty = document.editor.utf8Data, revision = document.editor.revision, selection = clone.selectionSnapshot
        let originalIDs = host.model.groups.flatMap(\.tabs).map(\.id)
        try Data("newly available".utf8).write(to: missing)
        let merged = try reopen(definition)
        check(
            merged.contains { $0.contains("current layout") } && NSDocumentController.shared.documents.count == 2
                && host.active === active && active.secondary === clone
                && host.model.groups.flatMap(\.tabs).filter { $0.documentID == document.runtimeID }.map(\.id)
                    == originalIDs
                && clone.selectionSnapshot == selection && document.editor.revision == revision
                && document.editor.utf8Data == dirty && document.isDocumentEdited,
            "reopen adds the newly available file while preserving existing views, edited bytes and selection")
        document.editor.executeCommand(.init(rawValue: "undo"))
        check(
            try clone.utf8Data == bytes && Data(contentsOf: primary) == bytes && !document.isDocumentEdited,
            "Undo still works across live views and the saved file never changed")
        let sample = Data(repeating: 65, count: 128 * 1024)
        let batch = try (0..<8).map { number in
            let url = folder.appendingPathComponent("batch-\(number).txt")
            try sample.write(to: url)
            return try LastSessionLayout.File(id: DocumentID(), url: url)
        }
        let views = batch.map {
            WorkspaceLayoutState.Tab(
                documentID: $0.id, isPinned: false, anchorByte: 0, caretByte: 0, firstVisibleLine: 0)
        }
        let group = WorkspaceLayoutState(
            layout: .single, focusedGroup: .first,
            groups: [.init(slot: .first, activeTabIndex: 0, tabs: views)])
        let multiple = NamedWorkspace(
            id: UUID(), name: "Eight", session: try LastSessionLayout(files: batch, layout: group),
            folders: [], searches: [])
        let start = ProcessInfo.processInfo.systemUptime
        _ = try reopen(multiple)
        print(
            "NOTE named workspace 8 × 128 KiB with live split: \((ProcessInfo.processInfo.systemUptime - start) * 1000) ms"
        )
        check(
            NSDocumentController.shared.documents.count == 10 && host.active === active && active.secondary === clone,
            "multiple newly opened files retain the existing split and focus")
        let added = folder.appendingPathComponent("Partial", isDirectory: true)
        try files.createDirectory(at: added, withIntermediateDirectories: true)
        let pair = try batch.prefix(2).map { reference in
            let url = added.appendingPathComponent(reference.url.lastPathComponent)
            try bytes.write(to: url)
            return try LastSessionLayout.File(id: reference.id, url: url)
        }
        let partial = NamedWorkspace(
            id: UUID(), name: "Partial", session: try LastSessionLayout(files: pair, layout: group),
            folders: [added], searches: [])
        do {
            _ = try reopen(partial, stopAfterFirst: true)
            check(false, "cancellation stops a multi-file reopen between admissions")
        } catch is CancellationError {
            let roots = browser.outlineView(browser.outline, child: 1, ofItem: nil)
            check(
                browser.store.contains(added)
                    && browser.outlineView(browser.outline, numberOfChildrenOfItem: roots) == 3
                    && NSDocumentController.shared.documents.count == 11 && host.active === active,
                "partial cancellation keeps the visible folder tree and first file without disturbing focus")
        }

    }
}
