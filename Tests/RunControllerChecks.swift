@testable import TextTankCore
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch
@main struct RunControllerChecks {
    @MainActor static func main() {
        Checks.run("RunControllerChecks") {
            let isolatedSupport = try IsolatedSupportDirectory("TextTankRunControllerChecks")
            defer { isolatedSupport.restore() }
            NativeFixtureEnvironment.install()
            defer { NativeFixtureEnvironment.restore() }
            _ = NSApplication.shared
            try firstRunChecks()
            try outgoingInputChecks()
            try workspaceBuildChecks()
            let document = TextDocument()
            document.makeWindowControllers()
            document.editor.text = "original"
            document.editor.resetUndoHistory()
            let controller = RunController(), sample = ConfiguredRun.uppercaseSample
            controller.confirmFirstRun = { _, _ in true }
            // F278: applying a result is an unrecorded change; showing or refusing one is not.
            var unrecordable = 0
            controller.onUnrecordableAction = { unrecordable += 1 }
            try controller.persist([sample])
            let originalConfiguration = try Data(contentsOf: controller.storage)
            let oversized = ConfiguredRun(
                name: "Too large", executable: "/usr/bin/printf",
                arguments: [String(repeating: "x", count: 600000), String(repeating: "y", count: 600000)])
            var refused = false
            do { try controller.persist([oversized]) } catch { refused = true }
            let preservedConfiguration = try Data(contentsOf: controller.storage)
            check(
                refused && preservedConfiguration == originalConfiguration,
                "oversized save preserves exact existing file")
            check(
                controller.makeMenu().items.contains { ($0.representedObject as? String) == sample.id.uuidString },
                "rejected save preserves active command identity")
            let restarted = RunController()
            check(
                restarted.makeMenu().items.contains { ($0.representedObject as? String) == sample.id.uuidString },
                "saved library restarts with original command identity")
            var boundary = ConfiguredRun(name: "Boundary", executable: "/usr/bin/printf", arguments: [""])
            let overhead = try ConfiguredRun.encodeLibrary([boundary]).count
            boundary.arguments = [String(repeating: "x", count: ConfiguredRun.maximumLibraryBytes - overhead)]
            try controller.persist([boundary])
            let boundaryRestart = RunController()
            check(
                boundaryRestart.makeMenu().items.contains {
                    ($0.representedObject as? String) == boundary.id.uuidString
                }, "exact 1 MiB saved file remains readable after restart")
            try controller.persist([sample])
            let result = RunResult(
                stdout: Data("FIRST".utf8), stderr: Data(), status: 0, reason: .finished)
            @MainActor func button() -> NSButton {
                NSApp.windows.flatMap { ($0.contentView as? NSStackView)?.views ?? [] }.compactMap { $0 as? NSButton }
                    .last { $0.identifier?.rawValue == "run.apply" }!
            }
            controller.show(
                .success(result), command: sample, target: document.editor, revision: document.editor.revision,
                selection: false, anchor: 0, caret: 0)
            let old = button()
            controller.show(
                .success(
                    RunResult(
                        stdout: Data("SECOND".utf8), stderr: Data(), status: 0, reason: .finished)),
                command: sample, target: document.editor, revision: document.editor.revision, selection: false,
                anchor: 0, caret: 0)
            let current = button()
            controller.apply(old)
            check(document.editor.text == "original" && !old.isEnabled, "old preview cannot apply a newer result")
            check(unrecordable == 0, "showing a result and refusing a superseded one report no unrecordable action")
            controller.apply(current)
            check(document.editor.text == "SECOND", "current preview applies explicit matching result")
            check(unrecordable == 1, "applying an extension result reports one unrecordable action")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(document.editor.text == "original", "extension apply one Undo")
            let special = "\u{FEFF}identity\0tail"
            controller.show(
                .success(
                    RunResult(stdout: Data(special.utf8), stderr: Data(), status: 0, reason: .finished)
                ), command: sample, target: document.editor, revision: document.editor.revision, selection: false,
                anchor: 0, caret: 0)
            controller.apply(button())
            check(
                document.editor.text.utf8.elementsEqual(special.utf8),
                "extension output preserves leading FEFF and embedded NUL")
            controller.show(
                .success(result), command: sample, target: document.editor, revision: document.editor.revision,
                selection: false, anchor: 0, caret: 0)
            // Package 21 (F293, F294, G400): the result window is a panel that leaves the document
            // window main; Escape closes it only when no result is waiting to be applied.
            let resultPanel = try requireValue(
                NSApp.windows.last { $0.title == sample.name && $0.isVisible } as? NSPanel,
                "the Run result window is a panel")
            // A panel is not listed in the Window menu by AppKit, and this one has no command that
            // shows it again, so it lists itself: covered by the document window it stays reachable.
            if NSApp.windowsMenu == nil { NSApp.windowsMenu = NSMenu(title: "Window") }
            resultPanel.orderFront(nil)
            check(
                NSApp.windowsMenu?.items.filter { $0.target === resultPanel && $0.title == resultPanel.title }.count
                    == 1,
                "the Run result panel is listed once in the Window menu while it is showing")
            check(
                !resultPanel.canBecomeMain && !resultPanel.hidesOnDeactivate && !resultPanel.isFloatingPanel
                    && resultPanel.level == .normal && resultPanel.defaultButtonCell == nil,
                "the Run result panel cannot become main, does not float, stays when the application is deactivated and has no default button"
            )
            resultPanel.cancelOperation(nil)
            check(
                resultPanel.isVisible && button().isEnabled,
                "Escape does not discard a result that has not been applied")
            let cancelItem = try requireValue(
                controller.makeMenu().items.first { $0.title == "Cancel Running Command" },
                "fixture: the Cancel Running Command item")
            let configureItem = try requireValue(
                controller.makeMenu().items.first { $0.title == "Configure Command…" },
                "fixture: the Configure Command item")
            check(
                !controller.isRunning && !controller.validateMenuItem(cancelItem)
                    && controller.validateMenuItem(configureItem),
                "Cancel Running Command is disabled while nothing is running; the other Run items stay enabled")
            let stale = button()
            document.editor.text = "new edit"
            // F207: a result that can no longer be applied says why instead of beeping.
            rejects("a stale extension result says the document changed", expecting: RunFailure.documentChanged) {
                try controller.applyResult(stale)
            }
            check(
                document.editor.text == "new edit" && !stale.isEnabled, "stale extension result preserves newer edits")
            try controller.applyResult(stale)
            check(document.editor.text == "new edit", "a dropped extension result cannot be applied by a second click")
            controller.show(
                .success(result), command: sample, target: document.editor, revision: document.editor.revision,
                selection: false, anchor: 0, caret: 0)
            let locked = button()
            document.editor.readOnly = true
            rejects(
                "an extension result for a read-only document says it is read-only",
                message: "This document is read-only"
            ) { try controller.applyResult(locked) }
            check(
                document.editor.text == "new edit" && !locked.isEnabled,
                "a read-only document is not changed by an extension result")
            controller.editor = { document.editor }
            rejects("an extension is not started for a read-only document", message: "This document is read-only") {
                try controller.start(sample)
            }
            document.editor.readOnly = false
            // A second command while one runs is refused with the reason, and the first still finishes.
            let slow = ConfiguredRun(name: "Slow", executable: "/bin/sleep", arguments: ["30"])
            try controller.start(slow)
            rejects("a command started while another runs says one is already running", expecting: RunFailure.busy) {
                try controller.start(slow)
            }
            controller.perform(NSSelectorFromString("cancel:"), with: nil)
            var finished = false
            spinUntil(timeout: 20, "the cancelled command to finish") {
                if !finished { finished = (try? controller.start(sample)) != nil }
                return finished
            }
            spinUntil(timeout: 20, "the extension sample to finish") {
                NSApp.windows.contains { $0.title == sample.name && $0.isVisible }
            }
            // G338: a result captured through a split pane follows the document when the pane closes.
            let pane = TTEditor(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            pane.shareDocument(with: document.editor)
            controller.show(
                .success(result), command: sample, target: pane, revision: pane.revision, selection: false, anchor: 0,
                caret: 0)
            let moved = button()
            pane.retire(inFavorOf: document.editor)
            controller.apply(moved)
            check(
                document.editor.text == "FIRST" && !moved.isEnabled,
                "a whole-document result captured through a closed pane applies through the remaining view")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            _ = pane.setSelectionAnchor(0, caret: 3)
            controller.show(
                .success(result), command: sample, target: pane, revision: pane.revision, selection: true, anchor: 0,
                caret: 3)
            let withdrawn = button()
            pane.retire(inFavorOf: document.editor)
            controller.apply(withdrawn)
            check(
                document.editor.text == "new edit" && !withdrawn.isEnabled,
                "a selection result captured through a closed pane is withdrawn, never applied elsewhere")
            controller.show(
                .success(result), command: sample, target: document.editor, revision: document.editor.revision,
                selection: false, anchor: 0, caret: 0)
            let closed = button()
            document.close()
            rejects("an extension result for a closed document says it is closed", expecting: RunFailure.documentClosed)
            {
                try controller.applyResult(closed)
            }
            check(document.editor.text == "new edit", "detached editor cannot receive extension result")
            let spent = try requireValue(
                NSApp.windows.last { $0.title == sample.name && $0.isVisible } as? NSPanel,
                "fixture: the result panel with nothing left to apply")
            spent.cancelOperation(nil)
            check(!spent.isVisible, "Escape closes the Run result panel once nothing is waiting to be applied")
            Checks.section("apply gating") { try applyGating(controller, sample, button) }
            Checks.section("library") { try libraryChecks(controller, sample) }
            Checks.section("library manager close") { try managerCloseChecks() }
            Checks.section("explicit runs") { try explicitRunChecks(controller) }
            Checks.section("lifetime") { try lifetimeChecks(controller, sample, button) }
            Checks.summary { "PASS RunControllerChecks: \(Checks.count) assertions" }
        }
    }
    /// The text of the result window titled `title`, if it is open.
    @MainActor static func workspaceBuildChecks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("project.txt"),
            marker = folder.appendingPathComponent("observed.txt")
        let original = Data("on disk".utf8), edited = Data("edited text".utf8)
        try original.write(to: source)
        let sibling = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try original.write(to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("elsewhere"), withDestinationURL: sibling)
        let rootWithoutSlash = URL(fileURLWithPath: folder.path, isDirectory: false)
        let location = try WorkspaceBuildPreparation.sourceFile(named: "project.txt", in: rootWithoutSlash)
        check(
            location.path == WorkspaceBuildPreparation.canonical(source).path,
            "workspace roots without a trailing slash resolve a relative build problem")
        check(
            (try? WorkspaceBuildPreparation.sourceFile(named: "elsewhere", in: folder)) == nil
                && (try? WorkspaceBuildPreparation.sourceFile(named: sibling.path, in: folder)) == nil,
            "a problem cannot open an unrelated file by absolute path or symbolic link")
        let document = TextDocument()
        document.fileURL = source
        document.fileType = "Plain Text"
        try document.read(from: source, ofType: "Plain Text")
        NSDocumentController.shared.addDocument(document)
        defer { document.close() }
        document.makeWindowControllers()
        document.editor.text = "edited text"
        document.updateChangeCount(.changeDone)
        let runner = RunController()
        runner.file = { source }
        runner.editor = { document.editor }
        runner.workspaceFolders = { [folder] }
        var reviews = 0
        runner.confirmFirstRun = { _, dir in
            reviews += 1
            check(dir == WorkspaceBuildPreparation.canonical(folder), "approval shows the chosen workspace directory")
            return true
        }
        var build = ConfiguredRun(
            name: "Inspect saved project", executable: "/bin/zsh",
            arguments: ["-c", "cat project.txt > observed.txt"], shellMode: true)
        build.buildTimeoutSeconds = 120
        func choose(_ id: String) throws {
            try runner.start(build)
            guard
                let form = NSApp.windows.first(where: { $0.identifier?.rawValue == "build.saveReview" && $0.isVisible }
                ),
                let root = form.contentView,
                let button = descendants(root).first(where: { $0.identifier?.rawValue == id }) as? NSButton
            else { throw FormFailure.changed }
            button.performClick(nil)
        }
        try choose("build.cancelReview")
        check(
            reviews == 0 && !FileManager.default.fileExists(atPath: marker.path)
                && (try? Data(contentsOf: source)) == original,
            "Cancel keeps edits, leaves disk alone and starts no build")
        try choose("build.useSaved")
        spinUntil("build of saved files to finish") {
            !runner.isRunning && FileManager.default.fileExists(atPath: marker.path)
        }
        check(
            (try? Data(contentsOf: marker)) == original && document.editor.text == "edited text",
            "build of saved files reads the old disk text and preserves the editor")
        try FileManager.default.removeItem(at: marker)
        try choose("build.save")
        spinUntil("build after project save to finish") {
            !runner.isRunning && FileManager.default.fileExists(atPath: marker.path)
        }
        check(
            (try? Data(contentsOf: marker)) == edited && (try? Data(contentsOf: source)) == edited && reviews == 1,
            "Save and Build writes the project before launch and reuses its approval")
        NSApp.windows.filter { $0.identifier?.rawValue == "build.output" && $0.isVisible }.forEach {
            $0.performClose(nil)
        }
    }

    @MainActor static func firstRunChecks() throws {
        let controller = RunController(),
            file = controller.storage.deletingLastPathComponent().appendingPathComponent("owned input.txt")
        try Data("owned source".utf8).write(to: file)
        controller.file = { file }
        var command = ConfiguredRun(name: "Owned print", executable: "/usr/bin/printf", arguments: ["%s", "{file}"])
        try controller.persist([command])
        var invalidations = 0
        controller.onUnrecordableAction = { invalidations += 1 }
        @MainActor func decide(_ c: RunController, _ command: ConfiguredRun, run: Bool) throws -> (
            [String], String, Bool
        ) {
            let item = try requireValue(
                c.makeMenu().items.first { ($0.representedObject as? String) == command.id.uuidString },
                "owned command menu")
            var argv: [String] = [], directory = "", shellWarning = false
            check(
                NSApp.sendAction(item.action!, to: item.target, from: item), "saved Run dispatches its actual menu item"
            )
            let form = try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "run.approval" }, "owned Run confirmation")
            let views = descendants(form.window.contentView!)
            let text = try requireValue(
                views.compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "run.approval.invocation" },
                "complete invocation text")
            let json = try requireValue(
                try JSONSerialization.jsonObject(with: Data(text.string.utf8)) as? [String: Any],
                "resolved invocation JSON")
            check(
                json["toolSearchPath"] as? String == c.toolSearchPath(),
                "the review shows the additional folders for this invocation")
            argv = try requireValue(json["argv"] as? [String], "resolved argv")
            directory = try requireValue(json["workingDirectory"] as? String, "resolved working directory")
            shellWarning = views.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Shell mode") }
            let action = try requireValue(
                views.compactMap { $0 as? NSButton }.first {
                    run ? $0.identifier?.rawValue == "run.approval.confirm" : $0.title == "Cancel"
                }, "explicit decision")
            check(
                NSApp.modalWindow == nil && action.isEnabled,
                "Run review leaves AppKit’s application-modal session unused")
            let cancel = try requireValue(
                views.first { $0.identifier?.rawValue == "run.approval.cancel" }, "review Cancel")
            let confirm = try requireValue(
                views.first { $0.identifier?.rawValue == "run.approval.confirm" }, "review Run Command")
            check(form.window.firstResponder === cancel, "Run approval opens with Cancel focused")
            func tab(_ flags: NSEvent.ModifierFlags = []) throws {
                let event = try requireValue(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: form.window.windowNumber, context: nil, characters: "\t",
                        charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48), "Tab event")
                form.window.sendEvent(event)
            }
            try tab()
            check(
                form.window.firstResponder === confirm && !c.isRunning, "Tab focuses Run Command without launching it")
            try tab(.shift)
            check(form.window.firstResponder === cancel, "Shift-Tab returns to Cancel")
            action.performClick(nil)
            return (argv, directory, shellWarning)
        }
        let previous = ConfiguredRun(name: "Earlier owned result", executable: "/usr/bin/printf", arguments: ["older"])
        controller.show(
            .success(RunResult(stdout: Data("earlier result".utf8), stderr: Data(), status: 0, reason: .finished)),
            command: previous, target: nil, revision: 0, selection: false, anchor: 0, caret: 0)
        let record = controller.storage.deletingLastPathComponent().appendingPathComponent("RunApprovals")
            .appendingPathComponent(command.id.uuidString + ".sha256")
        let rejected = try decide(controller, command, run: false)
        check(
            rejected.0 == ["/usr/bin/printf", "%s", file.path] && rejected.1 == file.deletingLastPathComponent().path,
            "native first-run review shows exact resolved argv and working directory")
        check(
            !controller.isRunning && invalidations == 0 && !FileManager.default.fileExists(atPath: record.path)
                && resultText(previous.name)?.contains("earlier result") == true,
            "Cancel preserves the earlier result, macro state and approval store")
        let accepted = try decide(controller, command, run: true)
        spinUntil("approved harmless print result") { !controller.isRunning }
        check(
            try accepted.0 == rejected.0 && resultText(command.name)?.contains(file.path) == true
                && Data(contentsOf: record) == command.approvalDigest() && invalidations == 1,
            "approved argv launches once and remembers the exact saved command digest")
        let restarted = RunController()
        restarted.file = { file }
        var asked = 0
        restarted.confirmFirstRun = { _, _ in
            asked += 1
            return false
        }
        try choose(restarted, command)
        spinUntil("remembered print") { !restarted.isRunning }
        check(asked == 0, "unchanged saved digest survives a fresh controller without asking again")
        let oldDigest = try Data(contentsOf: record)
        restarted.confirmFirstRun = nil
        restarted.toolSearchPath = { "/opt/homebrew/bin" }
        _ = try decide(restarted, command, run: false)
        check(
            try !restarted.isRunning && Data(contentsOf: record) == oldDigest,
            "a new tool search path requires review and Cancel preserves the previous approval")
        restarted.confirmFirstRun = { _, _ in
            restarted.toolSearchPath = { "/usr/local/bin" }
            return true
        }
        do {
            try restarted.start(command)
            check(false, "a tool search path changed during review cannot launch")
        } catch {
            check(
                !restarted.isRunning && error.localizedDescription.contains("tool search path changed"),
                "a tool search path changed during review cannot launch")
        }
        restarted.toolSearchPath = { nil }
        restarted.confirmFirstRun = { _, _ in
            asked += 1
            return false
        }
        command.arguments = ["%s", "changed owned output"]
        try restarted.persist([command])
        try choose(restarted, command)
        check(
            try asked == 1 && Data(contentsOf: record) == oldDigest && !restarted.isRunning,
            "editing argv triggers review; cancellation keeps the prior saved identity")
        var updated = command
        updated.name = "Newer saved command"
        restarted.confirmFirstRun = { _, _ in
            try? restarted.persist([updated])
            return true
        }
        do {
            try restarted.start(command)
            check(false, "Run stale command after modal review")
        } catch {
            check(
                try !restarted.isRunning && Data(contentsOf: record) == oldDigest,
                "changing the saved command during review keeps the approval and launches nothing")
        }
        let corrupt = Data(repeating: 7, count: 48)
        try corrupt.write(to: record)
        restarted.confirmFirstRun = { _, _ in
            asked += 1
            return false
        }
        try restarted.start(updated)
        check(
            try asked == 2 && Data(contentsOf: record) == corrupt && !restarted.isRunning,
            "an unreadable approval asks again; cancel preserves prior bytes")
        let shell = ConfiguredRun(
            name: "Owned shell print", executable: "/bin/zsh",
            arguments: ["-c", "printf '%s' 'owned shell text'"], shellMode: true)
        let shellHost = RunController()
        try shellHost.persist([shell])
        let reviewed = try decide(shellHost, shell, run: true)
        spinUntil("approved owned shell print") { !shellHost.isRunning }
        check(
            reviewed.0 == ["/bin/zsh", "-c", "printf '%s' 'owned shell text'"] && reviewed.2
                && resultText(shell.name)?.contains("owned shell text") == true,
            "shell review includes its exact script and explicit shell warning")
        for becomesReadOnly in [true, false] {
            let target = TTEditor(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
            target.text = "one two"
            _ = target.setSelectionAnchor(0, caret: 3)
            let window = NSWindow(
                contentRect: target.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = target
            let owner = RunController()
            owner.editor = { target }
            var starts = 0
            owner.onUnrecordableAction = { starts += 1 }
            let process = ConfiguredRun(
                name: "Owned harmless extension", executable: "/usr/bin/printf", arguments: ["owned"],
                extensionMode: true)
            let receipt = owner.storage.deletingLastPathComponent().appendingPathComponent("RunApprovals")
                .appendingPathComponent(process.id.uuidString + ".sha256")
            try owner.start(process)
            let sheet = try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "run.approval" }, "active extension review")
            check(sheet.window.sheetParent === window, "extension review is attached to the captured editor window")
            if becomesReadOnly {
                target.readOnly = true
            } else {
                _ = target.setSelectionRanges([
                    TTSelectionRange(anchor: 0, caret: 3), TTSelectionRange(anchor: 4, caret: 7)
                ])
            }
            let confirm = try requireValue(
                descendants(sheet.window.contentView!).compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "run.approval.confirm"
                }, "review confirmation")
            confirm.performClick(nil)
            check(
                !owner.isRunning && starts == 0 && !FileManager.default.fileExists(atPath: receipt.path)
                    && !sheet.validation.stringValue.isEmpty,
                "a changed selection count or new read-only state preserves editor, process and approval")
            window.close()
            check(!sheet.acceptsActions && !owner.isRunning, "closing the original window cancels the pending review")
            owner.confirmFirstRun = { _, _ in false }
            try owner.start(ConfiguredRun(name: "Later", executable: "/usr/bin/printf", arguments: ["later"]))
            check(starts == 0, "closing the owner releases the pending confirmation gate")
        }
        NSApp.windows.filter { [command.name, previous.name, shell.name].contains($0.title) }.forEach { $0.close() }
    }

    @MainActor static func outgoingInputChecks() throws {
        let editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
        let owner = RunController()
        owner.editor = { editor }
        let file = owner.storage.deletingLastPathComponent()
        let approvals = file.appendingPathComponent("RunApprovals")
        try PrivateFileStore.prepareDirectory(approvals)
        func markKnown(_ command: ConfiguredRun) throws {
            try PrivateFileStore.write(
                command.approvalDigest(),
                to: approvals.appendingPathComponent(
                    command.id.uuidString + ".sha256"), maximumBytes: 32)
        }
        func openReview(_ command: ConfiguredRun) throws -> FormPanel {
            try owner.start(command)
            return try requireValue(
                FormPanel.visible.last { $0.window.identifier?.rawValue == "run.approval" },
                "text-bearing command opens its input review")
        }
        func control<T: NSView>(_ form: FormPanel, _ id: String, _: T.Type) throws -> T {
            try requireValue(descendants(form.window.contentView!).first { $0.identifier?.rawValue == id } as? T, id)
        }
        var launches = 0
        owner.onUnrecordableAction = { launches += 1 }
        let command = ConfiguredRun(
            name: "Owned local receiver", executable: "/bin/cat", arguments: [],
            extensionMode: true)
        try markKnown(command)
        editor.text = "é\r\n👩🏽‍💻\u{0}tail"
        editor.resetUndoHistory()
        for selection in [false, true] {
            _ = editor.setSelectionAnchor(0, caret: selection ? 2 : 0)
            let form = try openReview(command)
            let text = try control(form, "run.approval.input", NSTextView.self)
            let expected = selection ? "é" : editor.text
            check(
                text.string.utf8.elementsEqual(expected.utf8) && !text.isEditable && text.isSelectable,
                "known extension reviews exact UTF-8 standard input, including CRLF, NUL and Unicode")
            try control(form, "run.approval.cancel", NSButton.self).performClick(nil)
            check(!owner.isRunning && launches == 0, "Cancel keeps a remembered extension unstarted")
        }
        let args = ConfiguredRun(
            name: "Owned arguments", executable: "/usr/bin/printf",
            arguments: ["%s", "{selection}", "{selection}"])
        try markKnown(args)
        editor.text = "a-b-c"
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)])
        let form = try openReview(args)
        let view = try control(form, "run.approval.invocation", NSTextView.self)
        let invocation = try JSONSerialization.jsonObject(with: Data(view.string.utf8)) as? [String: Any]
        check(
            invocation?["argv"] as? [String] == ["/usr/bin/printf", "%s", "a\nb", "a\nb"],
            "the actual review includes every expanded multi-selection argument")
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 4, caret: 5)])
        try control(form, "run.approval.confirm", NSButton.self).performClick(nil)
        check(
            !form.validation.stringValue.isEmpty && !owner.isRunning && launches == 0,
            "a changed secondary selection refuses the reviewed command")
        try control(form, "run.approval.cancel", NSButton.self).performClick(nil)
        try owner.persist([args])
        let savedReview = try openReview(args)
        try FileManager.default.removeItem(at: owner.storage)
        try control(savedReview, "run.approval.confirm", NSButton.self).performClick(nil)
        check(
            !savedReview.validation.stringValue.isEmpty && launches == 0,
            "a locally removed command cannot run from its earlier review")
        try control(savedReview, "run.approval.cancel", NSButton.self).performClick(nil)
        editor.text = String(repeating: "x", count: SizePolicy.standard.runIO + 1)
        _ = editor.setSelectionAnchor(0, caret: 0)
        rejects("oversized whole-document stdin", expecting: RunFailure.tooLarge) { try owner.start(command) }
        _ = editor.setSelectionAnchor(0, caret: SizePolicy.standard.runArgument + 1)
        rejects("oversized selection argument", expecting: RunFailure.selectionUnsuitable) { try owner.start(args) }
        check(launches == 0, "oversized inputs never start a receiver")
        editor.text = "private owned e\u{301}\r\n👩🏽‍💻"
        let captured = editor.text
        _ = editor.setSelectionAnchor(0, caret: 0)
        let accepted = try openReview(command)
        try control(accepted, "run.approval.confirm", NSButton.self).performClick(nil)
        spinUntil("owned local receiver echoes the reviewed bytes") { !owner.isRunning }
        let output = resultText(command.name) ?? ""
        check(
            launches == 1 && Data(output.utf8).range(of: Data(captured.utf8)) != nil,
            "only explicit approval passes the reviewed Unicode and CRLF to the local receiver")
        NSApp.windows.filter { $0.title == command.name }.forEach { $0.close() }

    }

    @MainActor static func resultText(_ title: String) -> String? {
        for window in NSApp.windows where window.title == title && window.isVisible {
            guard let stack = window.contentView as? NSStackView else { continue }
            for case let scroll as NSScrollView in stack.views {
                if let text = scroll.documentView as? NSTextView { return text.string }
            }
        }
        return nil
    }
    /// Chooses the command's own menu item, which is the only way the app starts a command.
    @MainActor static func choose(_ controller: RunController, _ command: ConfiguredRun) throws {
        let item = try requireValue(
            controller.makeMenu().items.first { ($0.representedObject as? String) == command.id.uuidString },
            "the Run menu has an item for \(command.name)")
        NSApp.sendAction(try requireValue(item.action, "the item has an action"), to: item.target, from: item)
    }
    static func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
    /// Waits, without running the main run loop, for a command to write its process id to `file`.
    static func processID(in file: URL) -> pid_t? {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), text.hasSuffix("\n"),
                let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return pid
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }
    @MainActor static func applyGating(
        _ controller: RunController, _ sample: ConfiguredRun, _ button: @MainActor () -> NSButton
    ) throws {
        let document = TextDocument()
        document.makeWindowControllers()
        defer { document.close() }
        document.editor.text = "kept text"
        let editor = document.editor
        @MainActor func shown(_ result: RunResult, command: ConfiguredRun? = nil, selection: Bool = false) -> NSButton {
            controller.show(
                .success(result), command: command ?? sample, target: editor, revision: editor.revision,
                selection: selection, anchor: editor.selectionAnchor, caret: editor.selectionCaret)
            return button()
        }
        let good = Data("REPLACED".utf8)
        for reason in RunTermination.allCases where reason != .finished {
            let apply = shown(RunResult(stdout: good, stderr: Data(), status: 0, reason: reason))
            controller.apply(apply)
            check(
                !apply.isEnabled && editor.text == "kept text",
                "F65 a result that ended as \(reason) cannot be applied")
            check(
                resultText(sample.name)?.contains(reason.summary) == true
                    && resultText(sample.name)?.contains("cancelled/timed out") == false,
                "F65 the result window says the run ended as \(reason)")
        }
        for status: Int32 in [1, -1] {
            let apply = shown(RunResult(stdout: good, stderr: Data(), status: status, reason: .finished))
            controller.apply(apply)
            check(
                !apply.isEnabled && editor.text == "kept text", "a result with exit status \(status) cannot be applied")
        }
        let invalid = shown(RunResult(stdout: Data([0x41, 0xFF]), stderr: Data(), status: 0, reason: .finished))
        controller.apply(invalid)
        check(!invalid.isEnabled && editor.text == "kept text", "output that is not valid UTF-8 cannot be applied")
        var plain = sample
        plain.extensionMode = false
        let ordinary = shown(RunResult(stdout: good, stderr: Data(), status: 0, reason: .finished), command: plain)
        controller.apply(ordinary)
        check(!ordinary.isEnabled && editor.text == "kept text", "an ordinary command's output cannot be applied")
        try require(editor.setSelectionAnchor(0, caret: 4), "selection set")
        let moved = shown(RunResult(stdout: good, stderr: Data(), status: 0, reason: .finished), selection: true)
        try require(editor.setSelectionAnchor(5, caret: 9), "selection set")
        // F207: the refusal is explained, so the throwing form is used here instead of the alert.
        rejects("a result whose selection changed says the document changed", expecting: RunFailure.documentChanged) {
            try controller.applyResult(moved)
        }
        check(editor.text == "kept text", "a result cannot be applied after the selection changed")
        try require(editor.setSelectionAnchor(0, caret: 4), "selection set")
        let same = shown(RunResult(stdout: good, stderr: Data(), status: 0, reason: .finished), selection: true)
        check(same.isEnabled, "a finished exit-0 UTF-8 extension result can be applied")
        controller.apply(same)
        check(editor.text == "REPLACED text", "the result replaces the unchanged selection only")
    }
    @MainActor static func libraryChecks(_ controller: RunController, _ sample: ConfiguredRun) throws {
        let other = ConfiguredRun(name: "Other", executable: "/usr/bin/printf", arguments: ["%s\n", "{file}"])
        func ids(_ menu: NSMenu) -> [String] { menu.items.compactMap { $0.representedObject as? String } }
        try controller.persist([sample, other])
        let menu = controller.makeMenu()
        let titles = menu.items.map(\.title)
        let separator = try requireValue(menu.items.firstIndex { $0.isSeparatorItem }, "the Run menu has a separator")
        let manage = try requireValue(titles.firstIndex(of: "Manage Commands…"), "the Run menu has Manage Commands…")
        check(
            manage < separator && menu.items[manage].action != nil && menu.items[manage].target === controller,
            "F137 Manage Commands… is in the fixed group above the saved commands")
        check(ids(menu) == [sample.id.uuidString, other.id.uuidString], "F137 saved commands keep their order")
        for command in [sample, other] {
            let item = try requireValue(
                menu.items.first { ($0.representedObject as? String) == command.id.uuidString }, "item for command")
            check(
                item.title == command.name + " — " + (command.executable as NSString).lastPathComponent
                    && item.toolTip?.contains(command.executable) == true && item.toolTip == command.summary(),
                "F137 the item for \(command.name) shows what it executes")
        }
        check(
            menu.items.first { ($0.representedObject as? String) == sample.id.uuidString }?.toolTip?.hasPrefix(
                "text extension: ") == true, "F137 a text extension is marked in its tooltip")

        // Inspect: the text shown is the whole library and saving it unchanged changes nothing.
        let text = try controller.libraryText()
        check(
            text.contains("\"/usr/bin/tr\"") && text.contains(other.id.uuidString) && text.contains("\n"),
            "F137 the managed text shows each command's executable, arguments and id")
        check(
            try ConfiguredRun.decodeLibrary(Data(text.utf8)) == [sample, other],
            "F137 the managed text is the version-1 library")
        let before = try Data(contentsOf: controller.storage)
        let beforeIdentity =
            try FileManager.default.attributesOfItem(atPath: controller.storage.path)[.systemFileNumber] as? NSNumber
        try controller.replaceLibrary(json: Data(text.utf8))
        check(
            try FileManager.default.attributesOfItem(atPath: controller.storage.path)[.systemFileNumber] as? NSNumber
                == beforeIdentity,
            "F137 saving an unchanged library preserves the file identity instead of rewriting it")
        check(
            try Data(contentsOf: controller.storage) == before, "F137 saving the managed text unchanged keeps the file")

        // V32-02: Swift String equality treats NFC and NFD as equal; persisted command
        // strings still have exact bytes. Exercise the actual controller, file and restart.
        for startsDecomposed in [false, true] {
            let initial = startsDecomposed ? "e\u{0301}" : "\u{00E9}"
            let replacement = startsDecomposed ? "\u{00E9}" : "e\u{0301}"
            for field in ["name", "executable", "argument"] {
                var original = other
                original.name = "Caf" + initial
                original.executable = "/tmp/caf" + initial
                original.arguments = [initial]
                try controller.persist([sample, original])
                var updated = original
                switch field {
                case "name": updated.name = "Caf" + replacement
                case "executable": updated.executable = "/tmp/caf" + replacement
                default: updated.arguments[0] = replacement
                }
                func bytes(_ command: ConfiguredRun) -> [UInt8] {
                    switch field {
                    case "name": return Array(command.name.utf8)
                    case "executable": return Array(command.executable.utf8)
                    default: return Array(command.arguments[0].utf8)
                    }
                }
                check(
                    original == updated && bytes(original) != bytes(updated),
                    "fixture: canonically equal \(field) values carry distinct UTF-8 bytes")
                try controller.replaceLibrary(json: try JSONEncoder().encode([sample, updated]))
                let savedBytes = try Data(contentsOf: controller.storage)
                let stored = try ConfiguredRun.decodeLibrary(savedBytes)[1]
                let restarted = try ConfiguredRun.decodeLibrary(Data(RunController().libraryText().utf8))[1]
                check(
                    bytes(stored) == bytes(updated) && bytes(restarted) == bytes(updated),
                    "F137 a byte-only Unicode \(field) edit is stored and reloaded exactly")
                let identity = try requireValue(
                    FileManager.default.attributesOfItem(atPath: controller.storage.path)[.systemFileNumber]
                        as? NSNumber, "fixture: the Run library has a file identity")
                let formatted = JSONEncoder()
                formatted.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try controller.replaceLibrary(json: try formatted.encode([sample, updated]))
                check(
                    try FileManager.default.attributesOfItem(atPath: controller.storage.path)[.systemFileNumber]
                        as? NSNumber == identity && Data(contentsOf: controller.storage) == savedBytes,
                    "F137 reformatting a Unicode \(field) library preserves its bytes and file identity")
            }
        }
        try controller.persist([sample, other])

        // Edit: same id, new name and arguments.
        var edited = other
        edited.name = "Renamed"
        edited.arguments = ["%s", "{selection}"]
        try controller.replaceLibrary(json: try JSONEncoder().encode([sample, edited]))
        let editedItem = RunController().makeMenu().items.first {
            ($0.representedObject as? String) == other.id.uuidString
        }
        check(
            editedItem?.title == edited.menuTitle && editedItem?.toolTip == edited.summary(),
            "F137 an edited command keeps its id and shows its new name after restart")

        // Delete: removing the entry removes the command, here and after restart.
        try controller.replaceLibrary(json: try JSONEncoder().encode([sample]))
        check(
            ids(controller.makeMenu()) == [sample.id.uuidString]
                && ids(RunController().makeMenu()) == [sample.id.uuidString],
            "F137 a removed command is gone from the menu and after restart")
        try controller.persist([sample, other])
        try controller.persist([sample])
        check(
            !ids(controller.makeMenu()).contains(other.id.uuidString)
                && !ids(RunController().makeMenu()).contains(other.id.uuidString), "F137 delete round-trips")

        // Rejected edits leave the file and the menu alone.
        let saved = try Data(contentsOf: controller.storage)
        rejects("F137 text that is not a library is refused") {
            try controller.replaceLibrary(json: Data("{ not json".utf8))
        }
        var relative = other
        relative.executable = "printf"
        rejects(
            "F137 an edited command with a relative executable is refused",
            where: {
                if case RunFailure.configuration(field: .executable, message: _) = $0 { return true }
                return false
            }
        ) {
            try controller.replaceLibrary(json: try JSONEncoder().encode([sample, relative]))
        }
        rejects(
            "F137 two entries with one id are refused",
            where: {
                if case RunFailure.configuration(field: .identity, message: _) = $0 { return true }
                return false
            }
        ) {
            try controller.replaceLibrary(json: try JSONEncoder().encode([sample, sample]))
        }
        check(
            try Data(contentsOf: controller.storage) == saved && ids(controller.makeMenu()) == [sample.id.uuidString],
            "F137 a refused edit preserves the saved file and the menu")

        // A library at the 1 MiB limit can still be opened in Manage and saved, although its
        // indented text is longer than the limit.
        var boundary = ConfiguredRun(name: "Boundary", executable: "/usr/bin/printf", arguments: [""])
        let overhead = try ConfiguredRun.encodeLibrary([boundary]).count
        boundary.arguments = [String(repeating: "x", count: ConfiguredRun.maximumLibraryBytes - overhead)]
        try controller.persist([boundary])
        let boundaryText = Data(try controller.libraryText().utf8)
        check(
            boundaryText.count > ConfiguredRun.maximumLibraryBytes, "the indented text of a full library is over 1 MiB")
        try controller.replaceLibrary(json: boundaryText)
        check(
            ids(RunController().makeMenu()) == [boundary.id.uuidString],
            "F137 a library at the limit can be saved from Manage Commands")
        check(
            (controller.makeMenu().items.last?.toolTip?.count ?? .max) <= 301,
            "F137 the tooltip is bounded for a 1 MiB argument")
        try controller.persist([sample])

        // An unreadable file is never overwritten.
        let corrupt = Data("{invalid JSON, retain me".utf8)
        try corrupt.write(to: controller.storage)
        let damaged = RunController()
        check(ids(damaged.makeMenu()).isEmpty, "an unreadable library loads no commands")
        rejects("F198 the direct Run persistence boundary cannot overwrite an unreadable library") {
            try damaged.persist([sample])
        }
        rejects("F137 Manage Commands cannot save over an unreadable library") {
            try damaged.replaceLibrary(json: try JSONEncoder().encode([sample]))
        }
        rejects("F137 an empty library cannot replace an unreadable one") {
            try damaged.replaceLibrary(json: Data("[]".utf8))
        }
        check(
            try Data(contentsOf: damaged.storage) == corrupt,
            "F137 an unreadable RunCommands.json is left byte for byte")
        var revealed: [URL] = []
        let originalReveal = StoreRecovery.reveal
        StoreRecovery.reveal = { revealed.append($0) }
        defer { StoreRecovery.reveal = originalReveal }
        @MainActor func recovery(_ identifier: String, action: (@MainActor () throws -> Bool)? = nil) throws -> Bool {
            let deadline = Date().addingTimeInterval(5)
            var clicked = false
            let tick: @MainActor @Sendable () -> Void = {
                guard let content = NSApp.modalWindow?.contentView else { return }
                if Date() > deadline {
                    NSApp.abortModal()
                    return
                }
                guard
                    let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                        $0.identifier?.rawValue == identifier
                    })
                else { return }
                clicked = true
                button.performClick(nil)
            }
            let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated { tick() }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            let writable: Bool
            if let action {
                writable = try action()
            } else {
                writable = try StoreRecovery.ensureWritable(damaged.loadState)
            }
            check(clicked, "fixture: explicit recovery choice dispatched")
            return writable
        }
        check(
            try !recovery("store.recover.cancel") && damaged.loadState.error != nil
                && Data(contentsOf: damaged.storage) == corrupt && revealed.isEmpty,
            "F198 Cancel preserves the load latch, bytes and Finder isolation")
        check(
            try !recovery("store.recover.reveal") && damaged.loadState.error != nil
                && Data(contentsOf: damaged.storage) == corrupt && revealed == [damaged.storage],
            "F198 Reveal calls only the injected fixture handler and preserves the load latch and bytes")
        check(
            try recovery("store.recover.move") && damaged.loadState.error == nil
                && !FileManager.default.fileExists(atPath: damaged.storage.path),
            "F198 explicit Move Aside clears the latch after renaming the entry")
        let retained = try FileManager.default.contentsOfDirectory(
            at: damaged.storage.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("RunCommands.previous-") }
        check(
            try retained.count == 1 && Data(contentsOf: retained[0]) == corrupt,
            "F198 recovery retains the exact unreadable bytes under a unique sibling name")
        try damaged.persist([sample])
        check(
            ids(RunController().makeMenu()) == [sample.id.uuidString],
            "F198 only an explicit move-aside permits a later save and reload")
        let preferenceURL = damaged.storage.deletingLastPathComponent().appendingPathComponent("damaged-find.json")
        let preferenceBytes = Data("retain failed preference bytes".utf8)
        try preferenceBytes.write(to: preferenceURL)
        let finder = SearchController(preferencesURL: preferenceURL)
        finder.queryField.stringValue = "reset this query"
        check(
            finder.preferenceNotice.isHidden == false,
            "F212 failed Find preferences expose persistent recovery")
        _ = try recovery(
            "store.recover.move",
            action: {
                finder.resetSavedPreferences(nil)
                return true
            })
        let preferenceBackups = try FileManager.default.contentsOfDirectory(
            at: preferenceURL.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("damaged-find.previous-") }
        check(
            finder.queryField.stringValue.isEmpty && finder.preferenceNotice.isHidden == true
                && finder.resetPreferencesButton.superview?.isHidden == false
                && preferenceBackups.count == 1,
            "F212 explicit preference reset uses common recovery and restores default controls")
        if let backup = preferenceBackups.first {
            check(
                try Data(contentsOf: backup) == preferenceBytes
                    && FindPreferences.decode(Data(contentsOf: preferenceURL)).options.query.isEmpty,
                "F212 preference reset retains unreadable bytes beside readable defaults")
        }
        try controller.persist([sample])
        check(RunController.manageHelp.contains("never runs"), "F137 the dialog says saving runs nothing")
        try manageDialogChecks(controller, sample, other)
        try configureRetryChecks(controller)
        check(
            RunController.configureHelp.contains("--") && RunController.configureHelp.contains("{selection}")
                && RunController.configureHelp.contains("option"),
            "F143 Configure explains a selection that begins with -")
    }
    @MainActor static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    /// Opens Manage Commands… from its menu item and calls `step` each time a modal window is up,
    /// with a count of the calls so far, until the dialogs are gone. False if it had to be aborted.
    @MainActor static func manage(
        _ controller: RunController, title: String = "Manage Commands…", commit: Bool = true,
        _ step: @escaping @MainActor @Sendable (Int, [NSView]) -> Void
    ) throws -> Bool {
        let item = try requireValue(
            controller.makeMenu().items.first { $0.title == title }, "the requested Run configuration item")
        let configure = title == "Configure Command…"
        let route = ManagerChildRoute(
            managerID: "run.manager", openerID: configure ? "run.manager.add" : "run.manager.advanced",
            childID: configure ? "run.command" : "run.json", commit: commit)
        let deadline = Date().addingTimeInterval(8)
        var calls = 0, aborted = false, finished = false
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = presentedFormWindow, let content = window.contentView else { return }
                if Date() > deadline {
                    aborted = true
                    window.performClose(nil)
                    return
                }
                let views = descendants(content)
                if !finished {
                    finished = route.step(window, views: views) {
                        step(calls, views)
                        calls += 1
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        NSApp.sendAction(try requireValue(item.action, "its action"), to: item.target, from: item)
        waitForModelessForms(timeout: 8)
        return finished && !aborted
    }
    @MainActor static func configureRetryChecks(_ controller: RunController) throws {
        var stage = 0, kept = false
        let completed = try manage(controller, title: "Configure Command…") { _, views in
            let fields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
            guard fields.count >= 3,
                let save = views.compactMap({ $0 as? NSButton }).first(where: {
                    $0.identifier?.rawValue == "run.command.save"
                })
            else {
                views.compactMap { $0 as? NSButton }.first { $0.title == "OK" }?.performClick(nil)
                return
            }
            if stage == 0 {
                fields[0].window?.makeFirstResponder(nil)
                fields[0].stringValue = "Fixture retained Run draft"
                fields[2].stringValue = "[ invalid JSON"
                stage = 1
                save.performClick(nil)
            } else if stage == 1 {
                kept =
                    fields[0].stringValue == "Fixture retained Run draft" && fields[2].stringValue == "[ invalid JSON"
                fields[2].window?.makeFirstResponder(nil)
                fields[2].stringValue = "[]"
                stage = 2
                save.performClick(nil)
            }
        }
        check(
            completed && stage == 2 && kept,
            "F214 a Run configuration error retains the name and invalid arguments for correction")
        check(
            RunController().makeMenu().items.contains { $0.title == "Fixture retained Run draft — printf" },
            "F214 corrected Run configuration persists only after the next explicit Save")
        for invalidKind in ["name", "executable", "mode"] {
            var fieldStage = 0, focusedCorrectly = false, retainedName = false
            let expectedName = "Fixture corrected \(invalidKind)"
            let retried = try manage(controller, title: "Configure Command…") { _, views in
                let fields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
                let buttons = views.compactMap { $0 as? NSButton }
                guard fields.count >= 3,
                    let save = buttons.first(where: { $0.identifier?.rawValue == "run.command.save" }),
                    let shell = buttons.first(where: { $0.identifier?.rawValue == "run.command.shell" }),
                    let ext = buttons.first(where: { $0.identifier?.rawValue == "run.command.extension" })
                else {
                    buttons.first { $0.title == "OK" }?.performClick(nil)
                    return
                }
                if fieldStage == 0 {
                    fields[0].window?.makeFirstResponder(nil)
                    fields[0].stringValue = invalidKind == "name" ? "" : expectedName
                    fields[1].stringValue = invalidKind == "executable" ? "relative" : "/usr/bin/printf"
                    fields[2].stringValue = "[]"
                    if invalidKind == "mode" {
                        shell.state = .on
                        ext.state = .on
                    }
                    fieldStage = 1
                    save.performClick(nil)
                } else if fieldStage == 1 {
                    let invalidControl: NSView =
                        invalidKind == "name" ? fields[0] : invalidKind == "executable" ? fields[1] : ext
                    let firstResponder = presentedFormWindow?.firstResponder
                    let focusedField = (firstResponder as? NSTextView)?.delegate as AnyObject?
                    focusedCorrectly =
                        (firstResponder === invalidControl || focusedField === invalidControl)
                        && invalidControl.accessibilityHelp()?.isEmpty == false
                    retainedName = fields[0].stringValue == (invalidKind == "name" ? "" : expectedName)
                    fields[0].window?.makeFirstResponder(nil)
                    fields[0].stringValue = expectedName
                    fields[1].stringValue = "/usr/bin/printf"
                    shell.state = .off
                    ext.state = .off
                    fieldStage = 2
                    save.performClick(nil)
                }
            }
            check(
                retried && fieldStage == 2 && retainedName && focusedCorrectly,
                "F214 Run \(invalidKind) rejection preserves the draft and identifies/focuses its actual control")
            check(
                RunController().makeMenu().items.contains { $0.title == expectedName + " — printf" },
                "F214 Run \(invalidKind) correction persists only on explicit Save")
        }
    }
    @MainActor static func manageDialogChecks(
        _ controller: RunController, _ sample: ConfiguredRun, _ other: ConfiguredRun
    ) throws {
        func editor(_ views: [NSView]) -> NSTextView? {
            views.compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "run.manage.text" }
        }
        func press(_ title: String, _ views: [NSView]) {
            views.compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHidden }?.performClick(nil)
        }
        func ids() -> [String] { RunController().makeMenu().items.compactMap { $0.representedObject as? String } }
        try controller.persist([sample, other])
        let both = try Data(contentsOf: controller.storage)
        let onlySample = String(decoding: try JSONEncoder().encode([sample]), as: UTF8.self)
        var opened = "", labelled = false
        let cancelled = try manage(controller, commit: false) { _, views in
            guard let text = editor(views) else { return }
            opened = text.string
            labelled = text.accessibilityLabel() == "Saved Run commands as JSON" && text.isEditable
            text.string = onlySample
            press("Cancel", views)
        }
        check(
            try cancelled && opened == controller.libraryText() && labelled,
            "F137 Manage Commands… opens on the saved commands in a labelled editor")
        check(try Data(contentsOf: controller.storage) == both, "F137 Cancel in Manage Commands saves nothing")
        var keptAfterError = false
        let refused = try manage(controller, commit: false) { call, views in
            if let text = editor(views) {
                if call == 0 {
                    text.string = "[ not a library"
                    press("Use Changes", views)
                } else {
                    keptAfterError = text.string == "[ not a library"
                    press("Cancel", views)
                }
            } else {
                press("OK", views)
            }
        }
        check(
            try refused && keptAfterError && Data(contentsOf: controller.storage) == both,
            "F137 a refused Save reports the error, keeps the edited text and saves nothing")
        let saved = try manage(controller) { _, views in
            guard let text = editor(views) else { return }
            text.string = onlySample
            press("Use Changes", views)
        }
        check(saved && ids() == [sample.id.uuidString], "F137 Save in Manage Commands deletes the removed command")
        try controller.persist([sample])
    }
    @MainActor static func managerCloseChecks() throws {
        let isolated = try IsolatedSupportDirectory("RunManagerCloseChecks")
        defer { isolated.restore() }
        let controller = RunController()
        var entry = ConfiguredRun(name: "Original", executable: "/usr/bin/true", arguments: [])
        try controller.persist([entry])
        let original = try Data(contentsOf: controller.storage)
        func manager() throws -> NSWindow {
            let item = try requireValue(
                controller.makeMenu().items.first { $0.title == "Manage Commands…" }, "manager command")
            NSApp.sendAction(try requireValue(item.action, "manager action"), to: item.target, from: item)
            return try requireValue(
                FormPanel.visible.first { $0.window.identifier?.rawValue == "run.manager" }?.window, "manager")
        }
        func button(_ window: NSWindow, _ title: String) throws -> NSButton {
            let view = try requireValue(window.contentView, "manager content")
            return try requireValue(descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title }, title)
        }
        func useChanges(_ name: String, in parent: NSWindow) throws {
            try button(parent, "Advanced JSON…").performClick(nil)
            let child = try requireValue(parent.attachedSheet, "advanced editor sheet")
            let editor = try requireValue(
                descendants(try requireValue(child.contentView, "child content")).compactMap { $0 as? NSTextView }
                    .first, "editable JSON")
            var edited = entry
            edited.name = name
            editor.string = String(decoding: try JSONEncoder().encode([edited]), as: UTF8.self)
            try button(child, "Use Changes").performClick(nil)
            spinUntil("child edit accepted") { parent.attachedSheet == nil }
        }
        func review(_ parent: NSWindow, choose title: String) throws {
            parent.performClose(nil)
            let sheet = try requireValue(parent.attachedSheet, "dirty manager close review")
            let keep = try button(sheet, "Keep Editing"), discard = try button(sheet, "Discard Changes")
            check(
                keep.keyEquivalent == "\u{1b}" && discard.hasDestructiveAction && discard.keyEquivalent != "\r",
                "Escape keeps the working copy and Return never discards it")
            try button(sheet, title).performClick(nil)
            spinUntil("manager close choice applied") { parent.attachedSheet == nil }
        }
        let clean = try manager()
        clean.performClose(nil)
        check(!clean.isVisible && clean.attachedSheet == nil, "an unchanged manager closes without prompting")
        let parent = try manager()
        try useChanges("Accepted", in: parent)
        check(
            try parent.isDocumentEdited && Data(contentsOf: controller.storage) == original,
            "an accepted child edit marks the manager without writing disk")
        try review(parent, choose: "Keep Editing")
        check(
            try parent.isVisible && parent.isDocumentEdited && Data(contentsOf: controller.storage) == original,
            "Keep Editing preserves the unsaved library")
        try review(parent, choose: "Save")
        check(
            try !parent.isVisible
                && JSONDecoder().decode([ConfiguredRun].self, from: Data(contentsOf: controller.storage)).first?.name
                    == "Accepted",
            "close review Save persists the accepted edit")
        let saved = try Data(contentsOf: controller.storage)
        let discard = try manager()
        try useChanges("Unwanted", in: discard)
        try review(discard, choose: "Discard Changes")
        check(
            try !discard.isVisible && Data(contentsOf: controller.storage) == saved,
            "discarding a working copy preserves all saved bytes")
        let conflicted = try manager()
        try useChanges("Working edit", in: conflicted)
        entry.name = "Newer saved value"
        try controller.persist([entry])
        let newer = try Data(contentsOf: controller.storage)
        try review(conflicted, choose: "Save")
        check(
            try conflicted.isVisible && conflicted.isDocumentEdited && Data(contentsOf: controller.storage) == newer,
            "a refused stale Save retains the working copy and newer disk bytes")
        try button(conflicted, "Cancel").performClick(nil)
        check(
            !conflicted.isVisible && conflicted.attachedSheet == nil,
            "explicit manager Cancel retains its discard convention")
        check(
            RunController().makeMenu().items.contains { $0.title == entry.menuTitle },
            "reopening the library retains the newer saved value")
    }
    @MainActor static func explicitRunChecks(_ controller: RunController) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TextTankRunController-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let previous = try Data(contentsOf: controller.storage)
        defer { try? controller.replaceLibrary(json: previous) }

        // No process without an explicit Run action: loading, listing, inspecting and saving a
        // library that contains a command do not execute it; choosing its menu item does.
        let marker = folder.appendingPathComponent("marker")
        let touch = ConfiguredRun(name: "Leaves a marker", executable: "/usr/bin/touch", arguments: [marker.path])
        try controller.persist([touch])
        let restarted = RunController()
        let item = restarted.makeMenu().items.last
        _ = item?.toolTip
        try restarted.replaceLibrary(json: Data(try restarted.libraryText().utf8))
        restarted.show(
            .success(RunResult(stdout: Data(), stderr: Data(), status: 0, reason: .finished)), command: touch,
            target: nil, revision: 0, selection: false, anchor: 0, caret: 0)
        let delegate = AppDelegate()
        delegate.runner.confirmFirstRun = { _, _ in true }
        _ = delegate.runner.makeMenu()
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        check(
            !FileManager.default.fileExists(atPath: marker.path),
            "no command runs when a library is loaded, listed, inspected, saved or shown")
        NSApp.windows.filter { $0.title == touch.name }.forEach { $0.close() }
        try choose(controller, touch)
        spinUntil("the chosen command to finish") { resultText(touch.name) != nil }
        check(FileManager.default.fileExists(atPath: marker.path), "choosing the command's menu item runs it")
        check(resultText(touch.name)?.hasPrefix("Exit 0 · finished") == true, "the result window reports the exit")

        // F142: the command starts in the document's folder, or at home when there is none.
        let pwd = ConfiguredRun(name: "Where am I", executable: "/bin/pwd", arguments: [])
        try controller.persist([pwd])
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let home = FileManager.default.homeDirectoryForCurrentUser
        func ranIn() throws -> String? {
            NSApp.windows.filter { $0.title == pwd.name }.forEach { $0.close() }
            try choose(controller, pwd)
            spinUntil("pwd to finish") { resultText(pwd.name) != nil }
            return (resultText(pwd.name)?.components(separatedBy: "\n").dropFirst(2).first).map {
                resolved(URL(fileURLWithPath: $0))
            }
        }
        controller.file = { folder.appendingPathComponent("saved.txt") }
        check(try ranIn() == resolved(folder), "F142 a command starts in the saved document's folder")
        controller.file = { nil }
        check(try ranIn() == resolved(home), "F142 a command for an unsaved document starts in the home folder")
        controller.file = { folder.appendingPathComponent("removed/saved.txt") }
        check(
            try ranIn() == resolved(home),
            "F142 a command for a document whose folder is gone still launches, from the home folder")
        controller.file = { nil }
        check(
            RunController.workingDirectory(for: folder.appendingPathComponent("marker/inside.txt")).path == home.path,
            "F142 a document path under a regular file falls back to the home folder")

        // F116: the wait is signalled by the worker, so it works while the main run loop is not
        // running, which is the situation at quit.
        func sleeper(_ name: String, _ file: URL) -> ConfiguredRun {
            ConfiguredRun(
                name: name, executable: "/bin/zsh",
                arguments: ["-c", "echo $$ > '\(file.path)'; exec /bin/sleep 30"], shellMode: true)
        }
        check(controller.cancelAndWait(timeout: 0), "F116 cancel and wait with nothing running returns at once")
        let first = folder.appendingPathComponent("first.pid"), long = sleeper("Sleeps", first)
        try controller.persist([long])
        try choose(controller, long)
        let firstPid = try requireValue(processID(in: first), "the command started")
        let asked = Date()
        let stopped = controller.cancelAndWait(timeout: 5), took = Date().timeIntervalSince(asked)
        check(stopped && took < 2, "F116 cancel and wait stops a running command without the main run loop")
        check(isGone(firstPid), "F116 the command's process is gone when cancel and wait returns")
        spinUntil("the cancelled run to be shown") { resultText(long.name) != nil }
        check(resultText(long.name)?.contains("· cancelled") == true, "F65 the cancelled run is shown as cancelled")

        // The quit hook itself.
        let second = folder.appendingPathComponent("second.pid"), atQuit = sleeper("Running at quit", second)
        try delegate.runner.persist([atQuit])
        try choose(delegate.runner, atQuit)
        let secondPid = try requireValue(processID(in: second), "the command started under the app delegate")
        check(!isGone(secondPid), "the command is running before the quit")
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(isGone(secondPid), "F116 a command still running when TextTank quits is stopped")
        spinUntil("the run stopped at quit to be shown") { resultText(atQuit.name) != nil }
        NSApp.windows.filter { [touch.name, pwd.name, long.name, atQuit.name].contains($0.title) }.forEach {
            $0.close()
        }
    }
    @MainActor static func lifetimeChecks(
        _ controller: RunController, _ sample: ConfiguredRun, _ button: @MainActor () -> NSButton
    ) throws {
        // F117: a shown result does not keep an editor alive. A bare editor is used because a
        // closed document's own editor is not released promptly whatever Run does.
        weak var shownEditor: TTEditor?
        autoreleasepool {
            let editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            editor.text = "short lived"
            shownEditor = editor
            controller.show(
                .success(RunResult(stdout: Data("X".utf8), stderr: Data(), status: 0, reason: .finished)),
                command: sample, target: editor, revision: editor.revision, selection: false, anchor: 0, caret: 0)
            check(button().isEnabled, "a result for a live editor is offered for Apply")
        }
        check(shownEditor == nil, "F117 a shown result does not keep an editor alive")
        let orphaned = button()
        // F207: the refusal is explained, so the throwing form is used here instead of the alert.
        rejects("F117 Apply for a deallocated editor says its document is closed", expecting: RunFailure.documentClosed)
        {
            try controller.applyResult(orphaned)
        }
        check(!orphaned.isEnabled, "F117 Apply for a deallocated editor does nothing and disables itself")

        // F117: neither does a run in flight, whose worker block must not own the editor.
        let slow = ConfiguredRun(
            name: "Slow extension", executable: "/bin/sleep", arguments: ["0.6"], extensionMode: true)
        let previous = try Data(contentsOf: controller.storage)
        defer { try? controller.replaceLibrary(json: previous) }
        try controller.persist([slow])
        weak var runningEditor: TTEditor?
        var provided: TTEditor?
        controller.editor = { provided }
        defer { controller.editor = { nil } }
        try autoreleasepool {
            let editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            editor.text = "in flight"
            runningEditor = editor
            provided = editor
            try choose(controller, slow)
            provided = nil
        }
        check(resultText(slow.name) == nil, "the slow command is still running")
        check(runningEditor == nil, "F117 a running command does not keep an editor alive")
        spinUntil("the slow command to finish") { resultText(slow.name) != nil }
        check(!button().isEnabled, "F117 a result for an editor released during the run cannot be applied")
        NSApp.windows.filter { $0.title == slow.name }.forEach { $0.close() }
    }
}
