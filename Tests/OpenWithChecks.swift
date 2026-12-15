// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// Inject recipient discovery. These checks never register or launch an application.
enum OpenWithFileChecks {
    static func run(root: URL, verify: (Bool, String) -> Void) throws {
        let manager = FileManager.default
        let support = root.appendingPathComponent("OpenWith-test", isDirectory: true)
        let worker = OpenWithFiles(support: support, filename: "Résumé.txt", stillInstalled: { _ in true })
        let url = root.appendingPathComponent(worker.filename)
        let data = Data("first\r\nsecond\r".utf8)
        try data.write(to: url, options: .withoutOverwriting)
        let signature = try OpenWithFiles.signature(url)
        let saved = OpenWithFiles.Saved(url: url, identity: signature, digest: WorkspaceStore.fingerprint(data))
        let app = OpenWithApplication(
            url: URL(fileURLWithPath: "/Applications/Fixture.app", isDirectory: true),
            bundle: signature, executable: signature, info: signature)
        let choices: OpenWithFiles.Discover = { _, _ in [app] }
        let text = "👋🏽 e\u{301} שלום\r\n🐈\r"
        let format = FileFormat(encoding: .utf16BE, bom: true)
        let draft = OpenWithFiles.Version.copy(Data(text.utf8), format)
        func refused(_ task: () throws -> URL, _ reason: String) {
            do {
                _ = try task()
                verify(false, reason)
            } catch { verify(true, reason) }
        }
        verify(try worker.prepare(.saved(saved), for: app, discover: choices) == url, "028 saved URL is the original")
        var altered = signature
        altered.inode &+= 1
        let replacement = OpenWithApplication(url: app.url, bundle: signature, executable: altered, info: signature)
        refused(
            { try worker.prepare(.saved(saved), for: app) { _, _ in [replacement] } },
            "028 replaced recipient at same path refused")
        let stale = OpenWithFiles(support: support, filename: worker.filename, stillInstalled: { $0 == replacement })
        refused(
            { try stale.prepare(.saved(saved), for: app, discover: choices) },
            "028 selected installation replaced after discovery refused")
        let linked = root.appendingPathComponent("Hard Link.txt")
        try manager.linkItem(at: url, to: linked)
        let hardLink = OpenWithFiles.Saved(
            url: linked, identity: try OpenWithFiles.signature(linked), digest: saved.digest)
        refused(
            { try worker.prepare(.saved(hardLink), for: app, discover: choices) }, "028 hard-linked document refused")
        try manager.removeItem(at: linked)
        let alias = root.appendingPathComponent("Finder Alias.txt")
        try URL.writeBookmarkData(url.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let aliasFile = OpenWithFiles.Saved(
            url: alias, identity: try OpenWithFiles.signature(alias),
            digest: try WorkspaceStore.fingerprint(ofRegularFileAt: alias))
        refused({ try worker.prepare(.saved(aliasFile), for: app, discover: choices) }, "028 Finder alias refused")
        let tamper = root.appendingPathComponent("tamper.txt")
        try data.write(to: tamper, options: .withoutOverwriting)
        let observed = try OpenWithFiles.signature(tamper)
        let probe = OpenWithFiles.Saved(url: tamper, identity: observed, digest: saved.digest)
        refused(
            {
                try worker.prepare(.saved(probe), for: app) { _, _ in
                    try? Data(repeating: 66, count: data.count).write(to: tamper)
                    try? FileManager.default.setAttributes(
                        [.modificationDate: observed.modificationDate], ofItemAtPath: tamper.path)
                    return [app]
                }
            }, "028 in-place edit while checking receiver refused")
        verify(!manager.fileExists(atPath: support.path), "028 saved mode creates no directory")
        refused({ try worker.prepare(draft, for: app) { _, _ in [] } }, "028 uninstalled app refused")
        refused(
            {
                try worker.prepare(.copy(Data(text.utf8), .init(encoding: .latin1)), for: app, discover: choices)
            }, "028 cannot silently replace unencodable text")
        refused(
            {
                try worker.prepare(.copy(Data([0xff]), format), for: app, discover: choices)
            }, "028 rejects invalid UTF-8")
        refused(
            {
                try OpenWithFiles(support: support, filename: "../outside").prepare(draft, for: app, discover: choices)
            }, "028 rejects escaping names")
        verify(!manager.fileExists(atPath: support.path), "028 preparation failures reveal no draft")
        let copy = try worker.prepare(draft, for: app, discover: choices)
        verify(
            try Data(contentsOf: copy) == FileCodec.encode(text, format: format),
            "028 exact current bytes, BOM and mixed endings")
        func mode(_ path: URL) -> mode_t {
            var info = stat()
            return lstat(path.path, &info) == 0 ? info.st_mode & 0o777 : 0
        }
        verify(
            mode(copy) == 0o600 && mode(copy.deletingLastPathComponent()) == 0o700 && mode(worker.folder) == 0o700,
            "028 private permissions")
        let outside = Data("outside changes\n".utf8)
        try outside.write(to: copy, options: .atomic)
        let sidecar = copy.appendingPathExtension("bak")
        try outside.write(to: sidecar)
        let another = try worker.prepare(draft, for: app, discover: choices)
        verify(
            try another != copy && Data(contentsOf: copy) == outside && Data(contentsOf: sidecar) == outside,
            "028 unique copy preserves another app’s replacement and sidecar")
        verify(try Data(contentsOf: url) == data, "028 copies never save original")
        refused(
            {
                try worker.prepare(draft, for: app) { file, _ in
                    if let file { try? outside.write(to: file, options: .atomic) }
                    return [app]
                }
            }, "028 copy replaced during compatibility check refused")
        refused(
            {
                try worker.prepare(.saved(saved), for: app) { _, _ in
                    try? data.write(to: url, options: .atomic)
                    return [app]
                }
            }, "028 same bytes at a new identity refused immediately before dispatch")
        refused({ try worker.prepare(.saved(saved), for: app, discover: choices) }, "028 stale saved identity refused")
        let wrong = OpenWithFiles.Saved(
            url: url, identity: try OpenWithFiles.signature(url), digest: WorkspaceStore.fingerprint(outside))
        refused({ try worker.prepare(.saved(wrong), for: app, discover: choices) }, "028 wrong digest refused")
        try manager.removeItem(at: url)
        try manager.createSymbolicLink(at: url, withDestinationURL: copy)
        refused({ try worker.prepare(.saved(saved), for: app, discover: choices) }, "028 symlink refused")
        let unsafe = OpenWithFiles(
            support: root.appendingPathComponent("link", isDirectory: true), filename: "copy.txt")
        try manager.createSymbolicLink(at: unsafe.support, withDestinationURL: support)
        refused({ try unsafe.prepare(draft, for: app, discover: choices) }, "028 linked support path refused")
        verify(
            !OpenWithFiles.visible("doc\u{202e}txt") && !OpenWithFiles.visible("a\nb"), "028 misleading names rejected")
        let large = OpenWithFiles.Version.copy(Data(repeating: 65, count: SizePolicy.standard.editorTransform), .init())
        let start = Date()
        let largeURL = try worker.prepare(large, for: app, discover: choices)
        let elapsed = Date().timeIntervalSince(start) * 1000
        print("PERF 028 copy 16 MiB encode, publish, verify ms=\(elapsed)")
        verify(try OpenWithFiles.signature(largeURL).size == SizePolicy.standard.editorTransform, "028 full copy limit")
        refused(
            {
                try worker.prepare(
                    .copy(Data(repeating: 65, count: SizePolicy.standard.editorTransform + 1), .init()), for: app,
                    discover: choices)
            }, "028 copy limit plus one refused")
        for n in try manager.contentsOfDirectory(atPath: worker.folder.path).count..<OpenWithFiles.maximumFolders {
            try manager.createDirectory(
                at: worker.folder.appendingPathComponent(String(n)), withIntermediateDirectories: false)
        }
        refused({ try worker.prepare(draft, for: app, discover: choices) }, "028 storage cap refuses more copies")
        verify(
            try Data(contentsOf: copy) == outside && Data(contentsOf: sidecar) == outside,
            "028 quota pressure preserves edits and sidecars")
    }
}

extension DocumentChecks {
    @MainActor static func openWithChecks(root: URL) throws {
        try OpenWithFileChecks.run(root: root) { ok, name in check(ok, name) }
        let file = root.appendingPathComponent("Open With notes.txt")
        let saved = Data("saved\r\n".utf8)
        try saved.write(to: file, options: .withoutOverwriting)
        let doc = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(file), from: file)
        defer { doc.close() }
        let pane = try requireValue(doc.presentation, "028 presentation")
        let parent = try requireValue(pane.hostWindow, "028 window")
        let editor = pane.activeEditor
        _ = editor.setSelectionAnchor(0, caret: 0)
        _ = editor.replaceSelection("uncommitted 🐈\n")
        _ = editor.setSelectionAnchor(4, caret: 2)
        let dirty = editor.checkedUTF8Data, revision = editor.revision, selection = editor.selectionSnapshot
        let recovery = doc.recoveryID
        let support = root.appendingPathComponent("OpenWith-workspace", isDirectory: true)
        let identity = try OpenWithFiles.signature(file)
        func fixture(_ folder: String) -> OpenWithApplication {
            OpenWithApplication(
                url: URL(fileURLWithPath: folder + "/Fixture.app", isDirectory: true),
                bundle: identity, executable: identity, info: identity)
        }
        let first = fixture("/Applications"), second = fixture("/Applications/Tests")
        var requests = [(file: URL, app: URL)](), shown = [URL]()
        var accepted = false
        func present(
            _ owner: EditorWindowController, apps: [OpenWithApplication] = [first, second],
            pause: DispatchSemaphore? = nil
        ) throws
            -> OpenWithFixture
        {
            owner.host.activate(owner, focus: false)
            parent.makeKeyAndOrderFront(nil)
            try require(parent.makeFirstResponder(owner.activeEditor), "028 document focused")
            try require(
                owner.validateMenuItem(item(#selector(EditorWindowController.openWith(_:)))), "028 valid command")
            let start = Date()
            owner.beginOpenWith(
                support: support,
                discover: { url, _ in
                    if url != nil { _ = pause?.wait(timeout: .now() + 5) }
                    return apps
                },
                stillInstalled: { apps.contains($0) },
                reveal: {
                    shown.append($0)
                    return true
                }
            ) {
                url, app, completion in
                requests.append((url, app))
                completion(accepted)
            }
            let sheet = try OpenWithFixture(parent)
            print("PERF 028 sheet and fixture discovery ms=\(Date().timeIntervalSince(start) * 1000)")
            return sheet
        }
        func dismissed() throws {
            try require(spinUntil("028 sheet dismissal") { parent.attachedSheet == nil }, "028 dismissed")
        }
        defer { parent.attachedSheet?.cancelOperation(nil) }
        let review = try present(pane)
        check(
            review.version.selectedTag() == 2 && review.version.numberOfItems == 2 && !review.open.isEnabled,
            "028 edited file offers both versions without recipient consent")
        check(
            review.application.numberOfItems == 3 && review.application.indexOfSelectedItem == 0,
            "028 equal names retain distinct paths and require a choice")
        try review.selectApp(2)
        check(
            review.path.stringValue == second.url.path && review.open.title == "Create and Open Copy",
            "028 recipient path and copy action")
        try review.inspect("028-copy")
        try review.keyboard()
        try dismissed()
        check(
            (parent.firstResponder as? NSView)?.isDescendant(of: editor) == true || parent.firstResponder === editor,
            "028 Escape restores editor focus")
        check(
            requests.isEmpty && !FileManager.default.fileExists(atPath: support.path),
            "028 Escape has no handoff or copy")

        let original = try present(pane)
        try original.selectSaved()
        check(
            !original.open.isEnabled && original.application.indexOfSelectedItem == 0,
            "028 switching versions resets consent")
        try original.selectApp(1)
        check(
            original.open.title == "Open Saved File"
                && original.details.stringValue.contains("without your unsaved edits"),
            "028 review explains unsaved edits excluded from original")
        try original.inspect("028-saved")
        accepted = true
        original.open.performClick(nil)
        try dismissed()
        try require(requests.count == 1, "028 exactly one request")
        check(requests[0].file == doc.diskURL && requests[0].app == first.url, "028 exact original and first recipient")
        check(
            try Data(contentsOf: file) == saved && !FileManager.default.fileExists(atPath: support.path),
            "028 opening saved file leaves bytes and private storage alone")

        let copy = try present(pane)
        try copy.selectApp(2)
        accepted = false
        copy.open.performClick(nil)
        try dismissed()
        try require(requests.count == 2, "028 receiver failure cannot trigger retry")
        let external = requests[1].file
        try require(external != file && external.path.hasPrefix(support.path + "/"), "028 separate file")
        check(
            try Data(contentsOf: external) == dirty && requests[1].app == second.url,
            "028 failed callback preserves exact edits at selected recipient")
        let changed = Data("edited outside\n".utf8)
        try changed.write(to: external, options: .atomic)
        let manage = try present(pane)
        manage.copies.performClick(nil)
        try require(spinUntil("028 reveal callback") { !shown.isEmpty }, "028 explicit Finder route")
        check(
            shown.first == external.deletingLastPathComponent().deletingLastPathComponent(),
            "028 reveals only copies folder")
        manage.cancel.performClick(nil)
        try dismissed()

        let quit = try present(pane)
        try quit.selectApp(1)
        pane.host.tabCommands.isTerminating = true
        quit.open.performClick(nil)
        pane.host.tabCommands.isTerminating = false
        check(
            try requests.count == 2 && !quit.open.isEnabled && Data(contentsOf: external) == changed,
            "028 termination guard preserves outside edits and prevents launch")
        quit.cancel.performClick(nil)
        try dismissed()
        check(
            doc.recoveryID == recovery && doc.isDocumentEdited && editor.checkedUTF8Data == dirty
                && editor.revision == revision && editor.selectionSnapshot == selection,
            "028 recovery, revision and selection unchanged")
        let gate = DispatchSemaphore(value: 0)
        let stopping = try present(pane, pause: gate)
        try stopping.selectApp(1)
        stopping.open.performClick(nil)
        try require(stopping.cancel.title == "Stop", "028 handoff preparation supports Stop")
        stopping.cancel.performClick(nil)
        gate.signal()
        try dismissed()
        let unavailable = try present(pane, apps: [])
        check(requests.count == 2, "028 delayed compatibility cannot dispatch after Stop")
        check(
            !unavailable.open.isEnabled && !unavailable.application.isEnabled
                && !unavailable.status.stringValue.isEmpty, "028 no compatible apps explained")
        unavailable.cancel.performClick(nil)
        try dismissed()

        let changedSource = try present(pane)
        try changedSource.selectApp(1)
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(editor.checkedUTF8Data == saved, "028 editor Undo still targets original edit")
        changedSource.open.performClick(nil)
        check(!changedSource.open.isEnabled && requests.count == 2, "028 edited source refuses stale handoff")
        changedSource.cancel.performClick(nil)
        try dismissed()
        let untitled = DocumentFactory.makeUntitled()
        defer { untitled.close() }
        let draft = try present(try requireValue(untitled.presentation, "028 untitled"))
        check(draft.version.numberOfItems == 1 && draft.version.selectedTag() == 2, "028 untitled has no saved option")
        draft.cancel.performClick(nil)
        try dismissed()
        check(
            try Data(contentsOf: file) == saved && Data(contentsOf: external) == changed && requests.count == 2,
            "028 no late launch, file overwrite or external cleanup")
    }
}

@MainActor private struct OpenWithFixture {
    let window: NSWindow
    let version: NSPopUpButton
    let application: NSPopUpButton
    let path: NSTextField
    let details: NSTextField
    let status: NSTextField
    let copies: NSButton
    let cancel: NSButton
    let open: NSButton

    init(_ parent: NSWindow) throws {
        try require(
            spinUntil("028 sheet attached") { parent.attachedSheet?.identifier?.rawValue == "openWith.sheet" },
            "028 sheet")
        window = try requireValue(parent.attachedSheet, "028 sheet window")
        let views = DocumentChecks.descendants(try requireValue(window.contentView, "028 content"))
        func control<T: NSView>(_ name: String) throws -> T {
            try requireValue(views.first { $0.identifier?.rawValue == "openWith." + name } as? T, "028 " + name)
        }
        version = try control("version")
        application = try control("application")
        path = try control("path")
        details = try control("details")
        status = try control("status")
        copies = try control("copies")
        cancel = try control("cancel")
        open = try control("open")
        try require(spinUntil("028 initial discovery") { copies.isEnabled }, "028 ready")
    }

    func selectSaved() throws {
        version.selectItem(withTag: 1)
        try require(version.sendAction(version.action, to: version.target), "028 select saved")
        try require(spinUntil("028 saved discovery") { application.isEnabled }, "028 saved choices")
    }

    func selectApp(_ index: Int) throws {
        application.selectItem(at: index)
        try require(
            application.sendAction(application.action, to: application.target) && open.isEnabled, "028 selected app")
    }

    func inspect(_ name: String) throws {
        let content = try requireValue(window.contentView, "028 review content")
        window.setContentSize(window.contentMinSize)
        content.layoutSubtreeIfNeeded()
        let controls: [NSControl] = [version, application, path, copies, cancel, open]
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "028 accessible names " + name)
        check(
            controls.allSatisfy {
                !$0.visibleRect.isEmpty && content.bounds.contains($0.convert($0.visibleRect, to: content))
            },
            "028 controls fit minimum size " + name)
        try recordReviewAppearances(window, as: name)
    }

    func keyboard() throws {
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code), "028 key event")
        }
        try require(window.makeFirstResponder(version), "028 version focus")
        window.sendEvent(try key(48, "\t"))
        check(window.firstResponder === application, "028 Tab reaches application")
        window.sendEvent(try key(48, "\t", .shift))
        check(window.firstResponder === version, "028 reverse Tab reaches version")
        let enter = try key(36, "\r"), escape = try key(53, "\u{1b}")
        check(
            open.keyEquivalent.isEmpty && !window.performKeyEquivalent(with: enter),
            "028 Return is not default approval")
        try require(
            cancel.keyEquivalent == "\u{1b}" && window.performKeyEquivalent(with: escape),
            "028 Escape cancels")
    }
}
