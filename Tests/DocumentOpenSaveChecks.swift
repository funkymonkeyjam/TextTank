@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
// Audit package 6: document open, save and recovery correctness. These sections run inside
// document-checks after the sections in DocumentChecks.swift and share its support directory
// and document controller. The quotation Service review uses only owned, synthetic inputs.
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch

/// Exercise the real menu during its own native tracking loop, without global input.
@MainActor private final class ServiceMenuSelection: NSObject {
    let title: String
    var tracked: NSMenu?
    var selected = false

    init(title: String) { self.title = title }

    @objc func beganTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, menu.title == "Run TextTank Automation" else { return }
        tracked = menu
        let timer = Timer(timeInterval: 0.02, repeats: false) { [self] _ in
            MainActor.assumeIsolated {
                guard let menu = tracked else { return }
                let index = menu.indexOfItem(withTitle: title)
                if index >= 0 {
                    selected = true
                    menu.performActionForItem(at: index)
                }
                menu.cancelTrackingWithoutAnimation()
            }
        }
        for mode: RunLoop.Mode in [.eventTracking, .common, .modalPanel] { RunLoop.main.add(timer, forMode: mode) }
    }
}

@MainActor private final class DelayedServiceReply: NSObject, @MainActor NSPasteboardItemDataProvider {
    let provide: () -> Data
    init(provide: @escaping () -> Data) { self.provide = provide }
    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard Thread.isMainThread else { return }
        let bytes = MainActor.assumeIsolated { provide() }
        item.setData(bytes, forType: type)
    }
}

extension DocumentChecks {
    @MainActor static func openSaveRecovery(root: URL, documents: TextDocumentController, section: SectionRunner) {
        let files = FileManager.default
        let area = root.appendingPathComponent("package-6", isDirectory: true)
        /// A clean document loaded from `bytes` at `url`, as the open path leaves it.
        @MainActor func loaded(_ url: URL, _ bytes: Data) throws -> TextDocument {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? url.checkResourceIsReachable()) != true { try bytes.write(to: url) }
            let document = TextDocument()
            document.fileURL = url
            document.fileType = "Plain Text"
            try document.read(from: bytes, ofType: "Plain Text")
            return document
        }
        func isSymbolicLink(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
        }
        @MainActor func edit(_ document: TextDocument, _ text: String) {
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "selectAll"))
            document.editor.replaceSelection(text)
        }

        section("Rename preserves every view, recovery and the conflict baseline", #line) {
            for invalid in [
                "", " ", ".", "..", "a/b", "a/\u{301}b", "a:b", "a\0b", "name.txt", String(repeating: "z", count: 256)
            ] {
                check(
                    DocumentRenameSheet.validationError(invalid, original: "name.txt") != nil,
                    "reject invalid and unchanged names")
            }
            let folder = area.appendingPathComponent("relocation", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = folder.appendingPathComponent("name.txt")
            let saved = Data("saved\r\nsecond\r".utf8)
            try Data("before saving".utf8).write(to: original)
            var tagged = original
            var attributes = URLResourceValues()
            let tags = ["Metadata exercise", "Résumé"]
            attributes.tagNames = tags
            try tagged.setResourceValues(attributes)
            let annotation = Data([0, 66, 255, 0, 19])
            let key = "app.texttank.test-annotation"
            try require(
                annotation.withUnsafeBytes { setxattr(original.path, key, $0.baseAddress, $0.count, 0, 0) } == 0,
                "fixture sets binary file annotation")
            try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: original.path)
            let alias = folder.appendingPathComponent("Original alias")
            let bookmark = try original.bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(bookmark, to: alias)
            func checkMetadata(at url: URL, using savedAlias: URL, after operation: String) throws {
                var fresh = URL(fileURLWithPath: url.path)
                fresh.removeAllCachedResourceValues()
                let names = try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
                check(Set(names) == Set(tags), "Finder tags survive \(operation)")
                var bytes = [UInt8](repeating: 0, count: annotation.count)
                check(
                    getxattr(url.path, key, &bytes, bytes.count, 0, 0) == annotation.count && Data(bytes) == annotation,
                    "binary extended attribute survives \(operation)")
                let mode = try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
                check(mode?.intValue == 0o640, "file permissions survive \(operation)")
                let target = try URL(resolvingAliasFileAt: savedAlias, options: [.withoutUI, .withoutMounting])
                let targetIdentity = try WorkspaceStore.signature(ofRegularFileAt: target)
                check(
                    try targetIdentity == WorkspaceStore.signature(ofRegularFileAt: url)
                        && Data(contentsOf: target) == saved,
                    "preexisting Finder alias reaches saved bytes after \(operation)")
            }
            let doc = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(original), from: original,
                display: false)
            defer { doc.close() }
            edit(doc, String(decoding: saved, as: UTF8.self))
            let saveURL = try requireValue(doc.fileURL, "open file URL for native Save")
            try doc.writeSafely(to: saveURL, ofType: "Plain Text", for: .saveOperation)
            try checkMetadata(at: original, using: alias, after: "Save")
            // Native safe Save can replace the inode. An alias created for that new version
            // must follow both renames, even if an older alias relies on the previous path.
            let renameAlias = folder.appendingPathComponent("Saved version alias")
            let savedBookmark = try original.bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(savedBookmark, to: renameAlias)
            let pane = try requireValue(doc.presentation, "file-backed presentation")
            let host = pane.host
            host.activate(pane, focus: false)
            let tab = try requireValue(pane.tabID, "first tab")
            try require(host.setEditorLayout(.twoColumns), "split workspace")
            defer { _ = host.setEditorLayout(.single) }
            let second = try requireValue(host.openView(tab, in: .second), "second view")
            let clone = try requireValue(host.presentation(for: second), "second presentation")
            host.activate(pane, focus: false)
            let stale = try requireValue(DocumentLocationTarget(pane), "capture before editing")
            let text = "שלום 👩🏽‍💻\r\ncafe\u{301}\n"
            edit(doc, text)
            _ = pane.activeEditor.setSelectionAnchor(1, caret: 0)
            _ = clone.activeEditor.setSelectionAnchor(0, caret: clone.activeEditor.byteLength)
            let firstSelection = pane.activeEditor.selectionSnapshot,
                secondSelection = clone.activeEditor.selectionSnapshot
            let revision = doc.editor.revision, recovery = doc.recoveryID, id = doc.runtimeID
            let base = try requireValue(doc.diskURL, "saved source").deletingLastPathComponent()
            @MainActor func attempt(_ destination: URL, target: DocumentLocationTarget? = nil, cancel: Bool = false)
                throws
                -> String?
            {
                let captured = try requireValue(target ?? DocumentLocationTarget(pane), "capture open document")
                var finished = false, failure: String?
                captured.submit(destination) {
                    failure = $0
                    finished = true
                }
                if cancel { doc.cancelRelocation() }
                try require(spinUntil("location result") { finished }, "location completed")
                return failure
            }
            let renamed = base.appendingPathComponent("新しい 👩🏽‍💻.md")
            let collision = base.appendingPathComponent("taken.txt")
            try Data("other".utf8).write(to: collision)
            check(try attempt(renamed, target: stale) != nil, "stale revision cannot move the file")
            check(try attempt(collision) != nil && Data(contentsOf: collision) == Data("other".utf8), "no replacement")
            check(
                try attempt(renamed, cancel: true) != nil && Data(contentsOf: original) == saved, "cancel before commit"
            )
            let changeCase = base.appendingPathComponent("NAME.txt")
            let result = try attempt(changeCase)
            try require(result == nil, "case-only rename: \(result ?? "")")
            check(
                try files.contentsOfDirectory(atPath: base.path).contains("NAME.txt"),
                "actual directory spelling changed")
            try checkMetadata(at: changeCase, using: renameAlias, after: "case-only Rename")
            let failure = try attempt(renamed)
            try require(failure == nil, "rename succeeds: \(failure ?? "")")
            try checkMetadata(at: renamed, using: renameAlias, after: "Rename")
            check(
                try doc.diskURL == renamed && Data(contentsOf: renamed) == saved && doc.diskState() == .unchanged
                    && !files.fileExists(atPath: changeCase.path), "saved bytes and baseline follow the file")
            check(
                host.presentation(for: tab) === pane && host.presentation(for: second) === clone
                    && pane.activeEditor.selectionSnapshot == firstSelection
                    && clone.activeEditor.selectionSnapshot == secondSelection
                    && doc.editor.revision == revision && doc.runtimeID == id && doc.recoveryID == recovery
                    && doc.isDocumentEdited
                    && doc.editor.checkedUTF8Data == Data(text.utf8),
                "views, selections, identities and edited bytes survive")
            spinUntil("recovery follows the new path") {
                let copy = try TextDocument.recovery.load(id: recovery)
                return copy.originalURL == renamed.absoluteString && copy.text.utf8.elementsEqual(text.utf8)
            }
            let folder2 = base.appendingPathComponent("moved", isDirectory: true)
            let destination = folder2.appendingPathComponent(renamed.lastPathComponent)
            check(
                try attempt(destination) != nil && Data(contentsOf: renamed) == saved,
                "unavailable folder preserves original")
            try files.createDirectory(at: folder2, withIntermediateDirectories: false)
            // Exercise a private relocation with live clones and unsaved edits. Check the
            // registration decision without handing any URL to the system recent list.
            let browser = WorkspaceBrowserController(
                storeURL: area.appendingPathComponent("private-move.json"), recordsSystemRecent: false)
            var services = EditorServices.current ?? EditorServices()
            services.workspaceBrowserProvider = { browser }
            EditorServices.current = services
            try browser.store.addFolder(folder2)
            try browser.recordRecent(renamed)
            let exclusion = try NavigationFavorite(at: folder2)
            try browser.setPrivate(true, folder: exclusion, expected: browser.store.state)
            let prior = documents.recordsRecentDocuments
            defer { documents.recordsRecentDocuments = prior }
            documents.recordsRecentDocuments = true
            let allowsPublic = documents.permitsRecentRegistration(renamed)
            documents.recordsRecentDocuments = false
            check(
                allowsPublic && !documents.permitsRecentRegistration(renamed),
                "133 public registrations remain eligible only outside isolation")
            let moving = try requireValue(DocumentLocationTarget(pane), "move capture")
            moving.move(to: folder2)
            try require(
                spinUntil("move to folder") { doc.canChangeLocation && doc.diskURL == destination }, "file moved")
            check(
                try Data(contentsOf: destination) == saved && !files.fileExists(atPath: renamed.path)
                    && doc.editor.revision == revision && doc.isDocumentEdited && doc.recoveryID == recovery
                    && pane.activeEditor.selectionSnapshot == firstSelection
                    && clone.activeEditor.selectionSnapshot == secondSelection,
                "Move transfers saved bytes while both views keep unsaved edits and selections")
            documents.recordsRecentDocuments = true
            let allowsPrivate = documents.permitsRecentRegistration(destination)
            documents.recordsRecentDocuments = false
            check(
                !allowsPrivate && browser.store.state.recent.isEmpty
                    && WorkspaceBrowserStore(url: browser.store.url).state.recent.isEmpty,
                "133 Move retires the old public path without registering its private destination")
            spinUntil("recovery follows Move") {
                let copy = try TextDocument.recovery.load(id: recovery)
                return copy.originalURL == destination.absoluteString && copy.text.utf8.elementsEqual(text.utf8)
            }
            try require(try attempt(renamed) == nil, "move back before Undo")
            check(
                browser.store.state.recent == [renamed.standardizedFileURL]
                    && WorkspaceBrowserStore(url: browser.store.url).state.recent == [renamed.standardizedFileURL],
                "133 Move out of a private folder restores ordinary local recents")
            clone.activeEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(doc.editor.checkedUTF8Data == saved, "the original Undo stack survives in both views")
            try saved.write(to: renamed, options: .atomic)
            check(
                try attempt(changeCase) != nil && Data(contentsOf: renamed) == saved,
                "refuse same-byte inode replacement")
        }

        section("The active title-bar proxy offers only the current saved file", #line) {
            let url = area.appendingPathComponent("proxy.txt")
            let saved = Data("disk bytes".utf8)
            try saved.write(to: url)
            let doc = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(url), from: url, display: false)
            defer { doc.close() }
            let pane = try requireValue(doc.presentation, "file-backed tab")
            let host = pane.host
            host.activate(pane, focus: false)
            let window = try requireValue(host.window, "proxy window")
            let event = try requireValue(
                NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                "source event")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            @MainActor func drag() -> Bool {
                window.delegate?.window?(window, shouldDragDocumentWith: event, from: .zero, with: board) == true
            }
            check(drag(), "a clean file can be dragged from the title bar")
            board.clearContents()
            let represented = try requireValue(doc.fileURL, "represented saved URL")
            board.setPropertyList([represented.path], forType: .init("NSFilenamesPboardType"))
            let nativeGeneration = board.changeCount, nativeTypes = board.pasteboardItems?.first?.types
            check(
                drag() && board.changeCount == nativeGeneration && board.pasteboardItems?.first?.types == nativeTypes,
                "AppKit's verified native file item retains its original pasteboard ownership and representations")
            board.clearContents()
            let mixed = NSPasteboardItem()
            mixed.setString(represented.absoluteString, forType: .fileURL)
            mixed.setString("unrelated synthetic data", forType: .string)
            board.writeObjects([mixed])
            check(!drag(), "a file item with extra text is refused")
            board.clearContents()
            board.writeObjects([represented as NSURL, area.appendingPathComponent("other.txt") as NSURL])
            check(!drag(), "two offered files cannot be dragged as one document")
            board.clearContents()
            board.setString("https://example.invalid" + represented.path, forType: .fileURL)
            check(!drag(), "a nonfile URL with the same path is refused")
            let responder = window.firstResponder
            edit(doc, "only in the editor")
            let selection = doc.editor.selectionSnapshot
            board.clearContents()
            check(drag(), "an edited file can be dragged from the title bar")
            let offered = board.string(forType: .fileURL).flatMap(URL.init(string:))
            check(
                try board.pasteboardItems?.count == 1 && board.types?.contains(.string) == false
                    && offered == doc.fileURL && Data(contentsOf: url) == saved
                    && doc.isDocumentEdited && doc.editor.text == "only in the editor"
                    && doc.editor.selectionSnapshot == selection && window.firstResponder === responder,
                "the drag writes one disk URL and preserves bytes, focus, selection and edits")
            let icon = try requireValue(window.standardWindowButton(.documentIconButton), "system document icon")
            check(
                icon.toolTip?.contains("saved file") == true && icon.accessibilityHelp() == icon.toolTip,
                "native tooltip and accessibility help describe the disk version")
            board.clearContents()
            board.setString(area.appendingPathComponent("other.txt").absoluteString, forType: .fileURL)
            check(!drag(), "a stale native drag URL is refused")
            board.clearContents()
            try saved.write(to: url, options: .atomic)
            check(!drag(), "a same-byte replacement file is refused")
            doc.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(doc.editor.checkedUTF8Data == saved, "one Undo restores pre-drag editor bytes")
            let link = area.appendingPathComponent("proxy-link.txt")
            try files.createSymbolicLink(at: link, withDestinationURL: url)
            let linked = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(url), from: link, display: false)
            defer { linked.close() }
            let linkedPane = try requireValue(linked.presentation, "tab opened via symbolic link")
            host.activate(linkedPane, focus: false)
            check(
                drag() && board.string(forType: .fileURL).flatMap(URL.init(string:)) == linked.fileURL,
                "a drag from a symbolic link preserves the opened spelling")
            try files.removeItem(at: link)
            let other = area.appendingPathComponent("proxy-other.txt")
            try saved.write(to: other)
            try files.createSymbolicLink(at: link, withDestinationURL: other)
            check(!drag(), "a retargeted symbolic link cannot offer another file")
            let draft = TextDocument()
            defer { draft.close() }
            draft.makeWindowControllers()
            let draftPane = try requireValue(draft.presentation, "untitled tab")
            host.activate(draftPane, focus: false)
            check(window.representedURL == nil && !drag(), "an untitled active tab cannot offer the previous file")
        }

        section("Cross-volume transfer verifies a private copy before retiring the source", #line) {
            let folder = area.appendingPathComponent("volumes", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("source.txt")
            let bytes = Data(repeating: 65, count: 1_048_577)
            try bytes.write(to: url)
            let read = try WorkspaceStore.captureRegularFile(url)
            let doc = try DocumentFactory.openCaptured(read, from: url, display: false)
            defer { doc.close() }
            let source = try requireValue(doc.diskURL, "canonical source")
            let destination = source.deletingLastPathComponent().appendingPathComponent("copy.txt")
            let job = DocumentRelocation(
                document: doc, source: source, destination: destination,
                identity: try requireValue(read.sample.readIdentity, "file identity"), digest: read.sample.digest,
                forceCopy: true)
            var transferred: Result<FileSignature, Error>?
            let start = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                do { transferred = .success(try await job.run()) } catch { transferred = .failure(error) }
            }
            try require(spinUntil("verified copy") { transferred != nil }, "transfer completed")
            let result = try requireValue(transferred, "result").get()
            print("MEASURE verified transfer 1048577 bytes seconds", ProcessInfo.processInfo.systemUptime - start)
            check(
                try Data(contentsOf: destination) == bytes && !files.fileExists(atPath: source.path)
                    && WorkspaceStore.signature(ofRegularFileAt: destination).inode == result.inode
                    && result.inode != read.sample.readIdentity?.inode, "verified new inode and exact bytes")
            check(try files.contentsOfDirectory(atPath: folder.path) == ["copy.txt"], "no transfer residue")
        }

        section("Duplicate Document keeps independent untitled state and Undo", #line) {
            let url = area.appendingPathComponent("duplicate.py")
            let original = Data("saved\n".utf8)
            let source = try loaded(url, original)
            documents.addDocument(source)
            defer { source.close() }
            source.makeWindowControllers()
            let tab = try requireValue(source.presentation, "source tab for Duplicate Document")
            tab.host.activate(tab, focus: false)
            let text = "\u{feff}cafe\u{301} 👩🏽‍💻\r\nשלום\0\nend\r"
            edit(source, text)
            source.format = .init(encoding: .utf16LE, bom: true)
            try require(source.applyLanguage("python", using: EditorServices.current?.languages), "Python language")
            try require(source.editor.setLineEndingMode(.cr), "different insertion ending")
            source.choseLineEnding = true
            source.editor.readOnly = true
            _ = source.editor.setSelectionAnchor(source.editor.byteLength, caret: 3)
            let selection = source.editor.selectionSnapshot, revision = source.editor.revision
            try require(tab.canDuplicateDocument, "a read-only file can be duplicated")
            tab.duplicateAsUntitled(nil)
            check(!tab.canDuplicateDocument, "another Duplicate waits for this one")
            guard spinUntil("duplicate of the edited file", { !source.isDuplicating }) else { return }
            let copy = try requireValue(documents.documents.first { $0 !== source } as? TextDocument, "new document")
            defer { copy.close() }
            check(
                copy.fileURL == nil && copy.diskURL == nil && copy.isDocumentEdited && !copy.editor.readOnly
                    && copy.runtimeID != source.runtimeID && copy.recoveryID != source.recoveryID
                    && !copy.editor.sharesDocument(with: source.editor) && tab.host.active?.document === copy,
                "Duplicate opens an editable untitled document in the workspace with independent identities")
            check(
                copy.editor.checkedUTF8Data == Data(text.utf8) && copy.format == source.format
                    && copy.editor.statusInfo.eol == .cr && copy.choseLineEnding && copy.languageIdentifier == "python",
                "Duplicate preserves edited bytes, encoding, BOM, language and the chosen insertion ending")
            spinUntil("independent recovery for Duplicate") {
                let snapshot = try TextDocument.recovery.load(id: copy.recoveryID)
                return snapshot.originalURL == nil && snapshot.text.utf8.elementsEqual(text.utf8)
            }
            let undo = TTEditorCommandIdentifier(rawValue: "undo")
            copy.editor.executeCommand(undo)
            check(copy.editor.checkedUTF8Data == Data(text.utf8), "no source Undo step travels with the copy")
            edit(copy, "new copy contents")
            check(copy.editor.text == "new copy contents", "the copy can be edited")
            copy.editor.executeCommand(undo)
            check(
                copy.editor.checkedUTF8Data == Data(text.utf8) && copy.isDocumentEdited,
                "Undo restores the independent copy and still requires Save")
            check(
                try Data(contentsOf: url) == original && source.editor.checkedUTF8Data == Data(text.utf8)
                    && source.editor.revision == revision && source.editor.selectionSnapshot == selection
                    && source.isDocumentEdited && source.editor.readOnly,
                "Duplicate and its Undo leave the original file, selection and edited state alone")
            source.editor.readOnly = false
            source.editor.executeCommand(undo)
            check(source.editor.checkedUTF8Data == original, "the original still has its own Undo history")
        }

        section("Duplicate cancellation and stale document guards", #line) {
            let source = DocumentFactory.makeUntitled(display: false)
            defer { source.close() }
            let tab = try requireValue(source.presentation, "untitled source")
            tab.host.activate(tab, focus: false)
            tab.duplicateAsUntitled(nil)
            let status = try requireValue(StatusOperationCenter.shared.operations.last, "cancel Duplicate")
            StatusOperationCenter.shared.cancel(status.id)
            guard spinUntil("cancelled duplicate", { !source.isDuplicating }) else { return }
            check(documents.documents.count == 1 && !source.isDocumentEdited, "Cancel creates no empty tab")
            tab.duplicateAsUntitled(nil)
            source.format = .init(encoding: .utf16BE, bom: true)
            guard spinUntil("metadata change during duplicate", { !source.isDuplicating }) else { return }
            check(documents.documents.count == 1, "changing only the encoding invalidates a pending duplicate")
            tab.duplicateAsUntitled(nil)
            edit(source, "changed while duplicating")
            guard spinUntil("stale duplicate", { !source.isDuplicating }) else { return }
            check(
                documents.documents.count == 1 && source.editor.text == "changed while duplicating",
                "an intervening edit rejects stale duplicate contents")
            edit(source, "")
            tab.duplicateAsUntitled(nil)
            guard spinUntil("empty duplicate", { !source.isDuplicating }) else { return }
            let copy = try requireValue(documents.documents.first { $0 !== source } as? TextDocument, "empty copy")
            defer { copy.close() }
            check(
                copy.editor.byteLength == 0 && copy.fileURL == nil && copy.isDocumentEdited,
                "even an empty untitled document can be duplicated")
        }

        section("Duplicate respects size and long-line safeguards", #line) {
            let line = String(repeating: "x", count: SizePolicy.standard.largeLineThreshold + 1)
            let source = try loaded(area.appendingPathComponent("long-copy.py"), Data(line.utf8))
            documents.addDocument(source)
            defer { source.close() }
            source.makeWindowControllers()
            let tab = try requireValue(source.presentation, "long-line source")
            tab.host.activate(tab, focus: false)
            let start = ProcessInfo.processInfo.systemUptime
            tab.duplicateAsUntitled(nil)
            let returned = ProcessInfo.processInfo.systemUptime
            guard spinUntil("long-line duplicate", { !source.isDuplicating }) else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            print(
                "OBSERVED Duplicate bytes=\(line.utf8.count) dispatchSeconds=\(returned - start) elapsedSeconds=\(elapsed)"
            )
            let copy = try requireValue(documents.documents.first { $0 !== source } as? TextDocument, "long-line copy")
            defer { copy.close() }
            check(
                copy.editor.checkedUTF8Data == Data(line.utf8) && copy.deferredLargeFileLanguage != nil
                    && copy.deferredLargeFileLanguage == source.deferredLargeFileLanguage && !copy.editor.wrap,
                "a long line retains large-file protections and the deferred language")
            let copyTab = try requireValue(copy.presentation, "long-line duplicate tab")
            try require(
                copy.editor.loadDocumentText(String(repeating: "x", count: SizePolicy.standard.editorTransform + 1)),
                "load above Duplicate limit")
            check(!copyTab.canDuplicateDocument, "oversized duplication is disabled before capture")
            copyTab.duplicateAsUntitled(nil)
            check(!copy.isDuplicating && documents.documents.count == 2, "direct dispatch also enforces the limit")
        }

        section("project whitespace cleanup on a successful Save", #line) {
            let project = area.appendingPathComponent("save-style", isDirectory: true)
            try files.createDirectory(at: project, withIntermediateDirectories: true)
            let rule = "root = true\n[*.txt]\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n"
            try Data(rule.utf8).write(to: project.appendingPathComponent(".editorconfig"))
            let url = project.appendingPathComponent("notes.txt")
            let document = try loaded(url, Data("first version\r\n".utf8))
            defer { document.close() }
            let original = "café  \r\n\tline two\t"
            let expected = "café\r\n\tline two\r\n"
            edit(document, original)
            try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            let matches =
                try Data(contentsOf: url) == Data(expected.utf8)
                && document.editor.checkedUTF8Data == Data(expected.utf8)
            check(matches, "Save applies requested whitespace cleanup to disk and the open editor")
            guard matches else { return }
            check(!document.isDocumentEdited, "the cleaned text is the saved document")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                document.editor.text == original && document.isDocumentEdited,
                "one Undo returns both trailing whitespace and the missing final line break")

            @MainActor func saveNormally(
                to destination: URL? = nil, for operation: NSDocument.SaveOperationType = .saveOperation,
                cancel: Bool = false, afterStart: () -> Void = {}
            ) throws {
                var finished = false, failure: Error?
                document.save(to: destination ?? url, ofType: "Plain Text", for: operation) {
                    failure = $0
                    finished = true
                }
                afterStart()
                if cancel {
                    let progress = try requireValue(StatusOperationCenter.shared.operations.last, "pending Save")
                    StatusOperationCenter.shared.cancel(progress.id)
                }
                guard spinUntil("native project Save completion", { finished }) else { return }
                if let failure { throw failure }
            }
            try Data("existing disk version".utf8).write(to: url)
            rejects("an external conflict refuses the write before applying project cleanup") {
                try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            }
            check(
                try document.editor.text == original && Data(contentsOf: url) == Data("existing disk version".utf8),
                "a refused Save preserves both editor whitespace and external disk bytes")
            try Data(expected.utf8).write(to: url)
            rejects("cancelling native Save preparation returns an error") { try saveNormally(cancel: true) }
            check(document.editor.text == original, "cancelling Save preserves the open text")
            rejects("an edit made before writing invalidates the prepared Save") {
                try saveNormally { edit(document, "edited while preparing  ") }
            }
            check(
                try document.editor.text == "edited while preparing  " && Data(contentsOf: url) == Data(expected.utf8),
                "an invalidated preparation preserves the new edit and the previous file")
            edit(document, original)
            try saveNormally()
            check(
                try document.editor.text == expected && Data(contentsOf: url) == Data(expected.utf8),
                "the native Save completion and the editor agree with the cleaned file")

            edit(document, "mine  ")
            document.dependencies.duringWrite = { edit(document, "newer edit  ") }
            defer { document.dependencies.duringWrite = nil }
            try saveNormally()
            check(document.editor.text == "newer edit  ", "an edit during the native write remains in the editor")
            check(document.isDocumentEdited, "the native Save completion keeps the newer edit dirty")
            check(try Data(contentsOf: url) == Data("mine\r\n".utf8), "disk receives the captured cleanup")
            document.dependencies.duringWrite = nil
            let copy = project.appendingPathComponent("copy.txt")
            try document.writeSafely(to: copy, ofType: "Plain Text", for: .saveToOperation)
            check(
                try Data(contentsOf: copy) == Data("newer edit  ".utf8) && document.isDocumentEdited,
                "Save Copy preserves the captured document and its dirty state")
            let other = project.appendingPathComponent("notes.raw")
            try saveNormally(to: other, for: .saveAsOperation)
            check(
                try Data(contentsOf: other) == Data("newer edit  ".utf8) && document.editor.text == "newer edit  ",
                "Save As uses rules for the new filename")
            let wideURL = project.appendingPathComponent("wide.txt")
            let encoding = FileFormat(encoding: .utf16LE, bom: true)
            let wide = try loaded(wideURL, FileCodec.encode("雪 \r\n", format: encoding))
            defer { wide.close() }
            edit(wide, "雪 \r\n  café\t")
            try wide.writeSafely(to: wideURL, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: wideURL) == FileCodec.encode("雪\r\n  café\r\n", format: encoding)
                    && wide.format == encoding,
                "project cleanup preserves the saved encoding and byte-order mark")
        }

        section("project indentation on native open", #line) {
            let project = area.appendingPathComponent("project-style", isDirectory: true)
            try files.createDirectory(at: project, withIntermediateDirectories: true)
            let rule = "root = true\n[*.txt]\nindent_style = space\nindent_size = 7\n"
            try Data(rule.utf8).write(to: project.appendingPathComponent(".editorconfig"))
            let file = project.appendingPathComponent("notes.txt")
            let bytes = Data("notes  \n".utf8)
            try bytes.write(to: file)
            let document = TextDocument()
            defer { document.close() }
            document.fileURL = file
            try document.read(from: file, ofType: "Plain Text")
            document.makeWindowControllers()
            let deadline = Date().addingTimeInterval(2)
            while document.editor.statusInfo.tabWidth != 7 && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            check(
                document.editor.statusInfo.tabWidth == 7 && !document.editor.statusInfo.useTabs,
                "opening a project file applies its requested indentation")
            var newDefaults = EditorSettings()
            newDefaults.tabWidth = 2
            newDefaults.useTabs = true
            document.applyProjectIndentationDefaults(newDefaults)
            check(
                document.editor.statusInfo.tabWidth == 7 && !document.editor.statusInfo.useTabs,
                "changing defaults respects project-owned indentation")
            document.choseDocumentIndentation()
            document.editor.configureTabWidth(3, useTabs: true)
            let moved = project.appendingPathComponent("renamed.txt")
            document.fileURL = moved
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            check(
                document.editor.statusInfo.tabWidth == 3 && document.editor.statusInfo.useTabs,
                "a manual indentation choice survives a fresh project lookup")
            check(
                document.editor.utf8Data == bytes && !document.isDocumentEdited,
                "reading project style leaves all document bytes untouched")
        }

        section("large native text types use the streamed first read", #line) {
            try files.createDirectory(at: area, withIntermediateDirectories: true)
            let limit = SizePolicy.standard.streamedImportThreshold
            var bytes = Data(repeating: 0x20, count: limit)
            for index in stride(from: 127, to: limit, by: 128) { bytes[index] = 0x0A }
            let formats = [("swift", "let value = 0"), ("json", "null"), ("xml", "<v/>")]
            for (ext, prefix) in formats {
                try autoreleasepool {
                    let url = area.appendingPathComponent("native-type." + ext)
                    bytes.replaceSubrange(0..<32, with: Data(repeating: 0x20, count: 32))
                    bytes.replaceSubrange(0..<prefix.utf8.count, with: prefix.utf8)
                    try bytes.write(to: url)
                    let type = try documents.typeForContents(of: url)
                    let signature = try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: limit)
                    let document = TextDocument()
                    let streamed = try document.readInitialUTF8IfEligible(from: url, signature: signature, ofType: type)
                    check(
                        streamed && document.editor.byteLength == limit && !document.isDocumentEdited,
                        "actual native type for ." + ext + " uses the validated first-read loader")
                }
            }
            let url = area.appendingPathComponent("native-type.swift")
            let signature = try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: limit)
            let document = TextDocument()
            for type in ["public.rtf", "public.data", "app.texttank.session", "org.example.unregistered"] {
                let streamed = try document.readInitialUTF8IfEligible(from: url, signature: signature, ofType: type)
                check(!streamed && document.editor.byteLength == 0, type + " retains the ordinary read path")
            }
            bytes[bytes.count - 1] = 0xFF
            try bytes.write(to: url)
            let invalidSignature = try WorkspaceStore.signature(ofRegularFileAt: url, maximumBytes: limit)
            let nativeType = try documents.typeForContents(of: url)
            let originalRevision = document.editor.revision
            var rejected = false
            do {
                _ = try document.readInitialUTF8IfEligible(from: url, signature: invalidSignature, ofType: nativeType)
            } catch FileCodecError.invalidBytes(.utf8) { rejected = true }
            check(
                rejected && document.editor.byteLength == 0 && document.editor.revision == originalRevision,
                "late invalid UTF-8 leaves the existing native document untouched")
            document.editor.replaceSelection("keep")
            let editedRevision = document.editor.revision
            let streamed = try document.readInitialUTF8IfEligible(
                from: url, signature: invalidSignature, ofType: nativeType)
            check(
                !streamed && document.editor.text == "keep" && document.editor.revision == editedRevision,
                "an edited native document retains its bytes when the first-read path declines")
        }

        section("size-scaled automatic recovery", #line) {
            let mib = 1024 * 1024
            let scales: [(Int, Double?)] = [
                (0, 1), (8 * mib, 1), (8 * mib + 1, 2), (32 * mib, 2),
                (32 * mib + 1, 4), (64 * mib, 4), (128 * mib, 4), (128 * mib + 1, 8), (256 * mib, 8),
                (256 * mib + 1, nil)
            ]
            check(
                scales.allSatisfy { TextDocument.automaticRecoveryScale(byteCount: $0.0) == $0.1 },
                "actual UTF-8 byte boundaries retain small timings and pause only above 256 MiB")
            let writer = RecoveryWriter(), entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let valid = DispatchSemaphore(value: 0), invalid = DispatchSemaphore(value: 0),
                wrote = DispatchSemaphore(value: 0)
            writer.submit {
                entered.signal()
                _ = release.wait(timeout: .now() + 3)
            }
            guard entered.wait(timeout: .now() + 2) == .success else { throw CocoaError(.fileWriteUnknown) }
            writer.submitPrepared({ { wrote.signal() } }, didPrepare: { valid.signal() }, completion: { _ in })
            writer.submitPrepared(
                { throw EditorCaptureError.invalidUTF8 }, didPrepare: { invalid.signal() }, completion: { _ in })
            guard valid.wait(timeout: .now() + 2) == .success, invalid.wait(timeout: .now() + 2) == .success else {
                release.signal()
                throw CocoaError(.fileWriteUnknown)
            }
            let waiter = DispatchSemaphore(value: 0), completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                waiter.signal()
                writer.waitForPendingWrites()
                completed.signal()
            }
            _ = waiter.wait(timeout: .now() + 2)
            check(completed.wait(timeout: .now()) == .timedOut, "oversized flush waits for its eligible predecessor")
            release.signal()
            check(
                completed.wait(timeout: .now() + 2) == .success && wrote.wait(timeout: .now()) == .success,
                "an invalid newer capture cannot displace the last valid queued draft at the cutoff")
        }

        section("bundled command-line request contents and receipt", #line) {
            let sender = try TTInvocation(create: true)
            let recipient = try TTInvocation(id: sender.id, create: false)
            try sender.publish(.request) { try $0.write(contentsOf: JSONEncoder().encode(TTRequest.input(wait: true))) }
            let content = Data("first\r\n雪".utf8)
            try sender.publish(.input) { try $0.write(contentsOf: content) }
            check(try recipient.claim() && !recipient.claim(), "one receiver claims the request once")
            let bytes = try requireValue(try recipient.read(.processing), "receiver can inspect claimed request")
            guard case .input(let wait) = try JSONDecoder().decode(TTRequest.self, from: bytes) else {
                throw TTToolError("The request changed during handoff.")
            }
            check(
                try wait && recipient.consumeInput() == content && recipient.read(.input) == nil,
                "UTF-8 input survives handoff and private input is retired after capture")
            try recipient.report(.closed)
            let reply = try requireValue(try sender.read(.reply), "client receives document close")
            let receipt = try JSONDecoder().decode(TTReply.self, from: reply)
            check(
                receipt.pid == ProcessInfo.processInfo.processIdentifier && receipt.state == .closed,
                "completion carries the responding process identity and closed state")
        }
        section("Source sends and receives text through the native Services responder chain", #line) {
            let source = DocumentFactory.makeUntitled(display: true)
            defer { source.close() }
            let tab = try requireValue(source.presentation, "Services source tab")
            let editor = tab.activeEditor
            let selected = "雪\r\ne\u{301}🙂"
            let original = "a" + selected + "z"
            edit(source, original)
            tab.host.activate(tab, focus: true)
            tab.hostWindow?.makeKeyAndOrderFront(nil)
            try require(tab.hostWindow?.makeFirstResponder(editor) == true, "source acquired focus")
            let responder = try requireValue(tab.hostWindow?.firstResponder, "source responder")
            @MainActor func selectText() { _ = editor.setSelectionAnchor(editor.byteLength - 1, caret: 1) }
            @MainActor func request(_ returns: NSPasteboard.PasteboardType? = .string) -> SourceServiceRequest? {
                responder.validRequestor(forSendType: .string, returnType: returns) as? SourceServiceRequest
            }
            let board = NSPasteboard.withUniqueName(), unrelated = NSPasteboard.withUniqueName()
            defer {
                board.releaseGlobally()
                unrelated.releaseGlobally()
            }
            selectText()
            let exchange = try requireValue(request(), "AppKit resolves the source's plain-text Services requestor")
            try require(exchange.writeSelection(to: board, types: [.string]), "write to invocation pasteboard")
            check(
                board.string(forType: .string).map { Data($0.utf8) } == Data(selected.utf8),
                "only the selected Unicode bytes leave the source")
            board.clearContents()
            try require(board.setData(Data("\u{feff}返\r\n".utf8), forType: .string), "fixture returned plain text")
            check(
                !exchange.readSelection(from: unrelated) && exchange.readSelection(from: board)
                    && !exchange.readSelection(from: board), "only one reply from the matching exchange is applied")
            check(editor.checkedUTF8Data == Data("a\u{feff}返\r\nz".utf8), "outside bytes survive returned edit")
            _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
            check(editor.checkedUTF8Data == Data(original.utf8), "one Undo restores the source bytes")

            selectText()
            let stale = try requireValue(request(), "second Services exchange")
            try require(stale.writeSelection(to: board, types: [.string]), "send before moving caret")
            _ = editor.setSelectionAnchor(0, caret: 1)
            board.clearContents()
            _ = board.setString("unwanted", forType: .string)
            let revision = editor.revision
            check(
                !stale.readSelection(from: board) && editor.revision == revision,
                "a returned edit cannot land on a different selection")
            selectText()
            let delayed = try requireValue(request(), "exchange with a promised pasteboard item")
            try require(delayed.writeSelection(to: board, types: [.string]), "send before deferred reply")
            let provider = DelayedServiceReply {
                _ = editor.setSelectionAnchor(0, caret: 1)
                return Data("late".utf8)
            }
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            board.clearContents()
            try require(board.writeObjects([item]), "publish promised reply")
            _ = withExtendedLifetime(provider) {
                check(
                    !delayed.readSelection(from: board) && editor.revision == revision && editor.selectionStart == 0,
                    "revalidate the source after AppKit materializes promised text")
            }

            selectText()
            @MainActor func reject(_ bytes: Data) throws {
                let guarded = try requireValue(request(), "guarded Services exchange")
                try require(guarded.writeSelection(to: board, types: [.string]), "send guarded selection")
                board.clearContents()
                try require(board.setData(bytes, forType: .string), "publish test data")
                check(
                    !guarded.readSelection(from: board) && editor.revision == revision,
                    "unsupported reply preserves source and Undo")
            }
            try reject(Data([0xff]))
            try reject(Data(repeating: 65, count: SizePolicy.standard.editorTransform + 1))
            source.format = FileFormat(encoding: .latin1)
            try reject(Data("界".utf8))
            source.format = FileFormat()
            editor.readOnly = true
            check(request() == nil && request(nil) != nil, "read-only selection allows send-only Services")
            editor.readOnly = false
            _ = editor.setSelectionRanges([
                TTSelectionRange(anchor: 0, caret: 1),
                TTSelectionRange(anchor: 1, caret: editor.byteLength)
            ])
            check(request() == nil, "disjoint selections are unavailable")
        }

        section("Quotation Service", #line) { try quotationChecks(documents) }

        section("macOS Services selected text", #line) {
            let originalProvider = NSApp.servicesProvider
            defer { NSApp.servicesProvider = originalProvider }
            let delegate = AppDelegate()
            delegate.installTextServices()
            let provider = try requireValue(
                NSApp.servicesProvider as? TextServices, "native Services provider installed")
            let board = NSPasteboard(name: .init("org.texttank.tests.service." + UUID().uuidString))
            defer { board.releaseGlobally() }
            let selected = "first\r\n雪\n"
            _ = board.setString(selected, forType: .string)
            var failure: NSString?
            let before = documents.documents.count
            provider.newTextTankDocument(board, userData: nil, error: &failure)
            let doc = try requireValue(documents.documents.last as? TextDocument, "Services routes into TextDocument")
            defer { doc.close() }
            check(
                failure == nil && documents.documents.count == before + 1 && doc.fileURL == nil
                    && doc.editor.checkedUTF8Data == Data(selected.utf8) && board.string(forType: .string) == selected,
                "selection opens as an independent untitled document")
            let libraryURL = AppStorage.url(.automations)
            let old = try? Data(contentsOf: libraryURL)
            defer {
                if let old {
                    try? old.write(to: libraryURL, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: libraryURL)
                }
            }
            let good = AutomationDefinition(
                id: UUID(), name: "Duplicate removal", input: .selection, steps: [.init(kind: .deduplicateLines)],
                output: .editor)
            var bad = good
            bad.id = UUID()
            bad.name = "External"
            bad.output = .reminders
            let lib = try AutomationLibrary(workflows: [good, bad]).encoded()
            try lib.write(to: libraryURL, options: .atomic)
            let run = TextServices(
                newDocument: { _ in check(false, "transform opened a document") },
                choose: { options in
                    check(options.map(\.id) == [good.id], "chooser offers only supplied-text automations")
                    return options.first
                })
            _ = board.setString("a\na\nb", forType: .string)
            run.runTextTankAutomation(board, userData: nil, error: &failure)
            check(
                try failure == nil && board.string(forType: .string) == "a\nb"
                    && documents.documents.count == before + 1 && Data(contentsOf: libraryURL) == lib,
                "Services returns transformed selection through only the supplied pasteboard")
            // A Services client writes its selection in a separate process. An in-process fixture
            // owns the board and can setString directly, hiding an invalid cross-process reply.
            let externalID = UUID()
            let externalBoard = NSPasteboard(name: .init("org.texttank.tests.service." + externalID.uuidString))
            defer { externalBoard.releaseGlobally() }
            let sender = Process()
            sender.executableURL = try requireValue(Bundle.main.executableURL, "document checks executable")
            sender.arguments = ["--write-service-selection", externalID.uuidString]
            try sender.run()
            sender.waitUntilExit()
            let incoming = "cafe\u{301}\nA\nA"
            check(
                sender.terminationStatus == 0
                    && externalBoard.string(forType: .string)?.utf8.elementsEqual(incoming.utf8) == true,
                "foreign Services client owns the exact decomposed UTF-8 selection")
            let generation = externalBoard.changeCount
            failure = nil
            run.runTextTankAutomation(externalBoard, userData: nil, error: &failure)
            check(
                failure == nil && externalBoard.changeCount > generation
                    && externalBoard.string(forType: .string)?.utf8.elementsEqual("cafe\u{301}\nA".utf8) == true,
                "Services returns the transformed bytes to a different pasteboard owner")
            // A workflow called Cancel must remain distinguishable from the actual cancellation command.
            var namedCancel = good
            namedCancel.id = UUID()
            namedCancel.name = "Cancel"
            namedCancel.steps = [.init(kind: .sortLines)]
            try AutomationLibrary(workflows: [good, namedCancel, bad]).encoded().write(to: libraryURL, options: .atomic)
            for (title, expected) in [("Run “Cancel”", "a\na\nb"), ("Cancel", "b\na\na")] {
                let selection = ServiceMenuSelection(title: title)
                NotificationCenter.default.addObserver(
                    selection, selector: #selector(ServiceMenuSelection.beganTracking(_:)),
                    name: NSMenu.didBeginTrackingNotification, object: nil)
                defer { NotificationCenter.default.removeObserver(selection) }
                _ = board.setString("b\na\na", forType: .string)
                failure = nil
                provider.runTextTankAutomation(board, userData: nil, error: &failure)
                check(
                    failure == nil && selection.selected && board.string(forType: .string) == expected,
                    "actual Services tracking dispatches \(title) synchronously to the invocation pasteboard")
            }
            try lib.write(to: libraryURL, options: .atomic)
            let staleWorkflow = TextServices(
                newDocument: { _ in },
                choose: { options in
                    do {
                        try AutomationLibrary(workflows: [bad]).encoded().write(to: libraryURL, options: .atomic)
                    } catch { check(false, "owned automation change failed") }
                    return options.first
                })
            _ = board.setString("a\na\nb", forType: .string)
            staleWorkflow.runTextTankAutomation(board, userData: nil, error: &failure)
            check(
                failure?.contains("saved automation changed") == true && board.string(forType: .string) == "a\na\nb",
                "removal of the selected workflow while choosing leaves supplied bytes intact")
            try lib.write(to: libraryURL, options: .atomic)
            failure = nil
            let cancel = TextServices(newDocument: { _ in }, choose: { _ in nil })
            let gen = board.changeCount
            cancel.runTextTankAutomation(board, userData: nil, error: &failure)
            check(failure == nil && board.changeCount == gen, "cancel preserves invocation pasteboard")
            let mutation = TextServices(
                newDocument: { _ in },
                choose: { options in
                    _ = board.setString("newer selection", forType: .string)
                    return options.first
                })
            mutation.runTextTankAutomation(board, userData: nil, error: &failure)
            check(
                failure != nil && board.string(forType: .string) == "newer selection",
                "stale service refuses to replace the changed selection")
        }

        section("explicit local text URL", #line) {
            let folder = area.appendingPathComponent("explicit-url", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try checkTextURL(in: folder, delegate: AppDelegate())
            try checkRangeLink(in: folder)
            try checkReviewAnnotations(in: folder)
            try checkNamedBookmarkSets(in: folder)
        }
        section("invalid editor bytes preserve saved files and recovery", #line) {
            let source = area.appendingPathComponent("checked-capture.txt"), disk = Data("saved file".utf8)
            let doc = try loaded(source, disk)
            defer { doc.close() }
            doc.dependencies.automaticRecoveryDelay = 0.02
            doc.dependencies.recoveryFailureNotice = { _, _ in false }
            let good = "\u{feff}draft\0\r\n😀"
            doc.editor.text = good
            doc.flushRecovery()
            let snapshotURL = TextDocument.recovery.fileURL(for: doc.recoveryID)
            let previous = try Data(contentsOf: snapshotURL)
            check(
                try TextDocument.recovery.load(id: doc.recoveryID).text == good,
                "valid recovery preserves content BOM and NUL")

            // Bypass normal UTF-8-producing input only in this owned fixture (SCI_APPENDTEXT).
            var bad: UInt8 = 0xff
            _ = withUnsafePointer(to: &bad) { sci(doc.editor, 2282, 1, Int(bitPattern: $0)) }
            let damaged = Data(good.utf8) + Data([0xff])
            check(doc.editor.checkedUTF8Data == damaged, "invalid byte reaches the real owned document")
            rejects("save refuses invalid editor bytes", expecting: EditorCaptureError.invalidUTF8) {
                try doc.writeSafely(to: source, ofType: "Plain Text", for: .saveOperation)
            }
            rejects("data representation refuses invalid editor bytes", expecting: EditorCaptureError.invalidUTF8) {
                _ = try doc.data(ofType: "Plain Text")
            }
            rejects("print refuses invalid editor bytes", expecting: EditorCaptureError.invalidUTF8) {
                _ = try doc.printOperation(withSettings: [:])
            }
            let originalFormat = doc.format
            rejects("format conversion refuses invalid editor bytes", expecting: EditorCaptureError.invalidUTF8) {
                try doc.convertEncoding(to: "utf16BE")
            }
            spinUntil("recovery timer delivers the checked capture error") {
                doc.lastRecoveryError as? EditorCaptureError == .invalidUTF8
            }
            check(
                try Data(contentsOf: snapshotURL) == previous,
                "failed automatic capture preserves the prior JSON exactly")
            doc.flushRecovery()
            check(
                try Data(contentsOf: snapshotURL) == previous
                    && doc.lastRecoveryError as? EditorCaptureError == .invalidUTF8,
                "failed synchronous capture preserves the prior JSON exactly")
            check(
                try Data(contentsOf: source) == disk && doc.editor.modified && doc.editor.checkedUTF8Data == damaged
                    && doc.format == originalFormat,
                "refusal preserves the file, damaged buffer, format and dirty state")
            doc.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(doc.editor.checkedUTF8Data == Data(good.utf8), "undo removes just the injected byte")
            doc.flushRecovery()
            check(
                try TextDocument.recovery.load(id: doc.recoveryID).text == good && doc.lastRecoveryError == nil,
                "repaired editor clears the failure and writes a readable v1 snapshot")
            let printed = try doc.printOperation(withSettings: [:]).view as? NSTextView
            check(printed?.string == good, "printing preserves a content BOM, NUL and Unicode")
            try doc.writeSafely(to: source, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: source) == Data(good.utf8) && !doc.editor.modified,
                "normal save resumes and sets the checkpoint on exact submitted bytes")
        }

        section("F316 actual document completion transport ownership", #line) {
            let shared = NSDocumentController.shared
            let url = area.appendingPathComponent("completion-owned.txt")
            var directCalls = 0
            let direct = TextDocumentController.OpenDelivery(documents, url: url, display: false) {
                document, alreadyOpen, error in
                directCalls += 1
                check(
                    Thread.isMainThread && document == nil && alreadyOpen && error == nil,
                    "F316 live-owner completion preserves its arguments and direct main turn")
            }
            direct.receive(nil, true, nil)
            check(directCalls == 1, "F316 actual production completion transport invokes main input synchronously once")
            for absentOwner in [false, true] {
                let owner: TextDocumentController? = absentOwner ? nil : documents
                var callbacks = 0, onMain = false, receivedAlreadyOpen = false
                var receivedCode: Int?
                let delivery = TextDocumentController.OpenDelivery(owner, url: url, display: false) {
                    document, alreadyOpen, error in
                    callbacks += 1
                    onMain = Thread.isMainThread && document == nil
                    receivedAlreadyOpen = alreadyOpen
                    receivedCode = (error as NSError?)?.code
                }
                check(
                    NSDocumentController.shared === documents,
                    "F316 live and nil-owner completion setup keeps the existing document-controller singleton")
                let posted = DispatchSemaphore(value: 0)
                let worker = Thread {
                    delivery.receive(nil, true, CocoaError(.fileReadUnknown))
                    posted.signal()
                }
                worker.start()
                try require(
                    posted.wait(timeout: .now() + 5) == .success,
                    "F316 framework-style worker completion returns without waiting for main")
                check(callbacks == 0, "F316 worker completion does not invoke caller UI captures inline")
                spinUntil(timeout: 1, "F316 completion reaches its owned main turn") { callbacks == 1 }
                check(
                    onMain && receivedAlreadyOpen && receivedCode == CocoaError.fileReadUnknown.rawValue,
                    "F316 live and nil-owner deliveries preserve callback arguments on main")
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                check(
                    callbacks == 1 && NSDocumentController.shared === shared,
                    "F316 production delivery completes exactly once without replacing the shared document controller")
            }
        }

        // F127
        section("legacy encodings open by explicit choice", #line) {
            check(NSDocumentController.shared === documents, "the shared document controller is TextTank's own")
            let latinBytes = Data([0x63, 0x61, 0x66, 0xE9]), latinURL = area.appendingPathComponent("latin1.txt")
            try files.createDirectory(at: area, withIntermediateDirectories: true)
            try latinBytes.write(to: latinURL)
            let before = NSDocumentController.shared.documents.count
            var automatic: Error?
            let plain = TextDocument()
            do { try plain.read(from: latinURL, ofType: "Plain Text") } catch { automatic = error }
            plain.close()
            check(
                automatic.flatMap(EncodingChoice.codecError(in:)) == .invalidBytes(.utf8),
                "opening a Latin-1 file through the default path still rejects with the codec error")
            let latin = try TextDocument.open(latinURL, as: .latin1, display: false)
            check(
                latin.editor.text == "café" && latin.format == FileFormat(encoding: .latin1, bom: false)
                    && !latin.isDocumentEdited && latin.fileURL == latinURL,
                "explicit Latin-1 open decodes the text and records the format without a BOM")
            check(try latin.diskState() == .unchanged, "explicitly opened legacy file has an exact disk baseline")
            edit(latin, "changed")
            latin.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                try latin.data(ofType: "Plain Text") == latinBytes,
                "edit and undo leave the legacy file's bytes exact")
            try latin.writeSafely(to: latinURL, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: latinURL) == latinBytes && latin.diskState() == .unchanged,
                "a no-op save writes the original legacy bytes back")
            latin.close()
            let undefinedURL = area.appendingPathComponent("undefined-1252.txt")
            try Data([0x81]).write(to: undefinedURL)
            rejects(
                "a wrong explicit choice surfaces the codec error", expecting: FileCodecError.invalidBytes(.windows1252)
            ) { _ = try TextDocument.open(undefinedURL, as: .windows1252, display: false) }
            check(NSDocumentController.shared.documents.count == before, "a failed explicit open creates no document")

            // Matching survives AppKit wrapping the thrown error.
            let wrapped = NSError(
                domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError,
                userInfo: [
                    NSUnderlyingErrorKey: NSError(
                        domain: "outer", code: 1,
                        userInfo: [NSUnderlyingErrorKey: FileCodecError.unsupportedUTF32 as NSError])
                ])
            check(
                EncodingChoice.codecError(in: FileCodecError.invalidBytes(.utf8)) == .invalidBytes(.utf8)
                    && EncodingChoice.codecError(in: wrapped) == .unsupportedUTF32,
                "a decode failure is recognised directly and inside wrapped errors")
            check(
                EncodingChoice.codecError(in: FileCodecError.unrepresentable(.latin1)) == nil
                    && EncodingChoice.codecError(in: CocoaError(.fileNoSuchFile)) == nil
                    && EncodingChoice.codecError(in: POSIXError(.ELOOP)) == nil,
                "errors that are not a decode failure are never answered with an encoding choice")
            let afterUTF8 = EncodingChoice.popUp(after: FileCodecError.invalidBytes(.utf8))
            check(
                afterUTF8.itemTitles == ["UTF-16 LE", "UTF-16 BE", "Windows-1252", "ISO-8859-1"]
                    && EncodingChoice.selection(of: afterUTF8) == .windows1252
                    && afterUTF8.accessibilityLabel()?.isEmpty == false,
                "the chooser omits the encoding that failed, preselects Windows-1252 and is labelled")
            let afterUTF32 = EncodingChoice.popUp(after: FileCodecError.unsupportedUTF32)
            check(
                afterUTF32.numberOfItems == FileEncoding.allCases.count
                    && EncodingChoice.selection(of: afterUTF32) == .utf16LE,
                "an apparent UTF-32 signature offers every encoding with UTF-16 LE preselected")
            afterUTF8.selectItem(withTitle: "ISO-8859-1")
            check(EncodingChoice.selection(of: afterUTF8) == .latin1, "the chooser returns the selected encoding")
            check(
                EncodingChoice.selection(of: EncodingChoice.popUp(after: FileCodecError.invalidBytes(.windows1252)))
                    == .latin1, "after Windows-1252 fails the chooser preselects ISO-8859-1")

            // The interactive route of File > Open, Recent and Finder, with the chooser injected.
            let mixedURL = area.appendingPathComponent("mixed-high-bytes.txt")
            try Data([0x63, 0x81, 0xE9]).write(to: mixedURL)
            var asked: [FileCodecError?] = []
            var answers: [FileEncoding?] = [.windows1252, .latin1]
            let standardChooser = documents.chooseEncoding
            defer { documents.chooseEncoding = standardChooser }
            documents.chooseEncoding = { url, error in
                asked.append(EncodingChoice.codecError(in: error))
                return url == mixedURL || url == latinURL ? answers.removeFirst() : nil
            }
            let chosen = try requireValue(
                try documents.openChoosingEncoding(
                    mixedURL, after: FileCodecError.invalidBytes(.utf8), display: false),
                "the second encoding choice opens the file")
            check(
                asked == [.invalidBytes(.utf8), .invalidBytes(.windows1252)],
                "a failed choice asks again with the new codec error")
            check(
                chosen.editor.text == "c\u{81}é" && chosen.format.encoding == .latin1 && !chosen.isDocumentEdited
                    && NSDocumentController.shared.document(for: mixedURL) === chosen,
                "the chosen encoding opens one clean registered document")
            check(
                try chosen.data(ofType: "Plain Text") == Data([0x63, 0x81, 0xE9]),
                "no byte of the legacy file was substituted")
            chosen.close()
            answers = [nil]
            asked = []
            check(
                try documents.openChoosingEncoding(latinURL, after: wrapped, display: false) == nil
                    && asked.count == 1 && NSDocumentController.shared.documents.count == before,
                "Cancel in the encoding chooser creates no document")
            asked = []
            rejects("an open failure that is not a decode failure is passed through without asking") {
                _ = try documents.openChoosingEncoding(
                    latinURL, after: CocoaError(.fileReadNoPermission), display: false)
            }
            check(asked.isEmpty, "the chooser is not shown for an unrelated open failure")

            // What File > Open does with the answer of the stock open. AppKit hands the read
            // error back wrapped, with the codec error under NSUnderlyingErrorKey.
            let fromAppKit = NSError(
                domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                userInfo: [NSUnderlyingErrorKey: FileCodecError.invalidBytes(.utf8)])
            var answered: (NSDocument?, Bool, Error?)?
            answers = [.latin1]
            asked = []
            documents.finishOpen(latinURL, display: false, presenting: false, nil, false, fromAppKit) {
                answered = ($0, $1, $2)
            }
            check(
                asked.isEmpty && answered?.0 == nil && (answered?.2 as NSError?) === fromAppKit
                    && NSDocumentController.shared.documents.count == before,
                "an open that is not displayed passes the decode error on and never asks")
            answered = nil
            documents.finishOpen(latinURL, display: true, presenting: false, nil, false, fromAppKit) {
                answered = ($0, $1, $2)
            }
            let viaOpen = try requireValue(
                answered?.0 as? TextDocument, "a displayed open answers a wrapped decode error with the chooser")
            check(
                asked == [.invalidBytes(.utf8)] && viaOpen.editor.text == "café" && viaOpen.format.encoding == .latin1
                    && answered?.2 == nil && NSDocumentController.shared.document(for: latinURL) === viaOpen,
                "the displayed open completes with the document opened in the chosen encoding")
            answered = nil
            asked = []
            documents.finishOpen(latinURL, display: true, presenting: false, viaOpen, true, nil) {
                answered = ($0, $1, $2)
            }
            check(
                asked.isEmpty && answered?.0 === viaOpen && answered?.1 == true && answered?.2 == nil,
                "a successful open is passed through untouched")
            edit(viaOpen, "private draft")
            _ = viaOpen.editor.setSelectionAnchor(0, caret: 7)
            rejects("failed reinterpretation retains the prior decoder") {
                try viaOpen.reload(using: .utf8, discard: true)
            }
            check(
                viaOpen.editor.selectedText == "private" && viaOpen.isDocumentEdited
                    && viaOpen.format.encoding == .latin1,
                "failed reinterpretation keeps the dirty selection and its previously selected encoding")
            try viaOpen.revert(toContentsOf: latinURL, ofType: TextDocument.plainTextType)
            check(
                viaOpen.editor.text == "café" && viaOpen.format.encoding == .latin1 && !viaOpen.isDocumentEdited,
                "Revert preserves the legacy encoding selected through the actual open completion")
            viaOpen.close()
            answers = [nil]
            asked = []
            answered = nil
            documents.finishOpen(latinURL, display: true, presenting: false, nil, false, fromAppKit) {
                answered = ($0, $1, $2)
            }
            check(
                asked.count == 1 && answered?.0 == nil && (answered?.2 as? CocoaError)?.code == .userCancelled
                    && NSDocumentController.shared.documents.count == before,
                "Cancel in a displayed open completes as cancelled, with no document and nothing to present")
            answered = nil
            let denied = CocoaError(.fileReadNoPermission)
            documents.finishOpen(latinURL, display: true, presenting: false, nil, false, denied) {
                answered = ($0, $1, $2)
            }
            check(
                asked.count == 1 && answered?.0 == nil && (answered?.2 as? CocoaError)?.code == .fileReadNoPermission,
                "a displayed open passes an unrelated failure on without asking")

            // BOM-less UTF-16 with non-ASCII content.
            let wideFormat = FileFormat(encoding: .utf16LE, bom: false),
                wideBytes = try FileCodec.encode("héllo wörld", format: wideFormat),
                wideURL = area.appendingPathComponent("bomless-utf16.txt")
            try wideBytes.write(to: wideURL)
            rejects("BOM-less UTF-16 is not guessed") { _ = try FileCodec.decode(wideBytes) }
            documents.chooseEncoding = { _, _ in .utf16LE }
            let wide = try requireValue(
                try documents.openChoosingEncoding(wideURL, after: FileCodecError.invalidBytes(.utf8), display: false),
                "BOM-less UTF-16 opens by explicit choice")
            check(
                wide.editor.text == "héllo wörld" && wide.format == wideFormat && !wide.isDocumentEdited,
                "BOM-less UTF-16 opens with its text and stays BOM-less")
            edit(wide, "private draft")
            try wide.revert(toContentsOf: wideURL, ofType: TextDocument.plainTextType)
            check(
                wide.editor.text == "héllo wörld" && wide.format == wideFormat && !wide.isDocumentEdited,
                "Revert keeps the chosen BOM-less UTF-16 interpretation and clears the discarded draft")
            edit(wide, "héllo")
            try wide.writeSafely(to: wideURL, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: wideURL) == (try FileCodec.encode("héllo", format: wideFormat)),
                "a BOM-less UTF-16 file opened by choice saves back without a BOM")
            wide.close()

            let autoURL = area.appendingPathComponent("monitored-auto-encoding.txt")
            try Data("plain".utf8).write(to: autoURL)
            let autoDocument = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(autoURL), from: autoURL, display: false)
            let autoMonitor = DocumentMonitor()
            try autoMonitor.start(autoDocument)
            try autoMonitor.reload(expectedRevision: autoDocument.editor.revision)
            autoMonitor.stop()
            let marked = FileFormat(encoding: .utf16BE, bom: true)
            try FileCodec.encode("new representation", format: marked).write(to: autoURL)
            try autoDocument.revert(toContentsOf: autoURL, ofType: TextDocument.plainTextType)
            check(
                autoDocument.format == marked && autoDocument.editor.text == "new representation",
                "monitor reload of an automatically decoded document keeps Revert's encoding detection")
            autoDocument.close()

            // The workspace browser: only row activation asks; open(_:) itself never does.
            let browser = WorkspaceBrowserController(
                storeURL: area.appendingPathComponent("browser-state.json"), recordsSystemRecent: false)
            var browserAsked = 0
            browser.chooseEncoding = { _, _ in
                browserAsked += 1
                return nil
            }
            rejects("the browser's non-interactive open still rejects a legacy file") { _ = try browser.open(latinURL) }
            check(browserAsked == 0, "the browser's non-interactive open never asks for an encoding")
            check(
                try browser.openOfferingEncoding(latinURL) == nil && browserAsked == 1
                    && NSDocumentController.shared.documents.count == before,
                "Cancel from a browser row creates no document")
            browser.chooseEncoding = { _, _ in .windows1252 }
            let fromBrowser = try requireValue(
                try browser.openOfferingEncoding(latinURL), "a browser row opens a legacy file by explicit choice")
            check(
                try fromBrowser.editor.text == "café" && fromBrowser.format.encoding == .windows1252
                    && !fromBrowser.isDocumentEdited && fromBrowser.diskState() == .unchanged,
                "the browser's explicit choice decodes the bytes it read and keeps the baseline")
            fromBrowser.close()
            let browserLink = area.appendingPathComponent("browser-link.txt")
            try files.createSymbolicLink(at: browserLink, withDestinationURL: latinURL)
            browserAsked = 0
            browser.chooseEncoding = { _, _ in
                browserAsked += 1
                return .latin1
            }
            rejects("a symlinked browser entry is still refused, not offered an encoding") {
                _ = try browser.openOfferingEncoding(browserLink)
            }
            check(
                browserAsked == 0 && NSDocumentController.shared.documents.count == before,
                "the refused symlink asked nothing and opened nothing")
        }

        // F192
        section("documents reached through symbolic links", #line) {
            let home = area.appendingPathComponent("links", isDirectory: true)
            let real = home.appendingPathComponent("real", isDirectory: true)
            try files.createDirectory(at: real, withIntermediateDirectories: true)
            let alias = home.appendingPathComponent("alias", isDirectory: true)
            try files.createSymbolicLink(at: alias, withDestinationURL: real)
            // The pitfall the audit names: /tmp and /var are themselves links to /private.
            check(
                TextDocument.canonicalDiskURL(URL(fileURLWithPath: "/tmp/texttank-not-created.txt")).path
                    == "/private/tmp/texttank-not-created.txt",
                "a name that does not exist yet resolves through its folder, keeping /private")
            check(
                TextDocument.canonicalDiskURL(alias.appendingPathComponent("absent.txt")).path
                    == TextDocument.canonicalDiskURL(real).path + "/absent.txt"
                    && TextDocument.canonicalDiskURL(real).path.hasPrefix("/private/"),
                "the resolved location is the real folder under /private")

            let target = real.appendingPathComponent("target.txt"), leaf = home.appendingPathComponent("leaf.txt")
            try Data("through a link\n".utf8).write(to: target)
            try files.createSymbolicLink(at: leaf, withDestinationURL: target)
            let inside = alias.appendingPathComponent("inside.txt")
            try Data("inside a linked folder\n".utf8).write(to: real.appendingPathComponent("inside.txt"))
            // The framework can set fileURL from its own queue. Canonical metadata must be
            // immediately visible without draining main, while the existing recovery increment
            // remains queued for main. This fixture owns both aliases and never calls the editor
            // from the worker.
            let setterDocument = TextDocument()
            let setterBase = setterDocument.recoveryBase
            let setterDone = DispatchSemaphore(value: 0)
            let setterThread = Thread {
                setterDocument.fileURL = leaf
                setterDone.signal()
            }
            setterThread.start()
            try require(
                setterDone.wait(timeout: .now() + 5) == .success,
                "F316 owned off-main fileURL setter completes without main coordination")
            check(
                setterDocument.fileURL == leaf && setterDocument.diskURL == TextDocument.canonicalDiskURL(target),
                "F316 off-main fileURL setter publishes its canonical location synchronously")
            check(
                setterDocument.recoveryBase == setterBase,
                "F316 off-main setter preserves queued recovery metadata timing")
            spinUntil(timeout: 1, "F316 owned setter recovery metadata reaches main") {
                setterDocument.recoveryBase == setterBase + 1
            }
            check(
                setterDocument.recoveryBase == setterBase + 1,
                "F316 off-main setter increments recovery metadata on its original main-queue turn")
            setterDocument.close()
            for (label, url, actual) in [
                ("symlink leaf", leaf, target),
                ("symlinked parent folder", inside, real.appendingPathComponent("inside.txt"))
            ] {
                let bytes = try Data(contentsOf: actual)
                let document = try loaded(url, bytes)
                check(
                    document.fileURL == url && document.diskURL?.path == TextDocument.canonicalDiskURL(actual).path,
                    "\(label): the document keeps the opened path and resolves its real location once")
                check(try document.diskState() == .unchanged, "\(label): external-change check reads the real file")
                check(
                    DocumentMonitor.inspect(url, expected: document.originalDiskFingerprint).status != .unchanged
                        && DocumentMonitor.inspect(document.diskURL!, expected: document.originalDiskFingerprint)
                            .status == .unchanged,
                    "\(label): monitoring the resolved location reports unchanged")
                edit(document, "saved \(label)\n")
                // NSDocument reads fileURL from its file-presenter queue. Only the thread doing
                // the write may see the resolved destination; any other keeps the opened path.
                let seenElsewhere = FileURLObservation()
                var seenByWriter: URL?
                document.dependencies.duringWrite = {
                    seenByWriter = document.fileURL
                    let done = DispatchSemaphore(value: 0)
                    let other = Thread {
                        seenElsewhere.set(document.fileURL)
                        done.signal()
                    }
                    other.start()
                    _ = done.wait(timeout: .now() + 5)
                }
                try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
                document.dependencies.duringWrite = nil
                check(
                    seenByWriter == document.diskURL && seenElsewhere.value == url && document.fileURL == url,
                    "\(label): only the writing thread sees the resolved location during an in-place Save")
                check(
                    try Data(contentsOf: actual) == Data("saved \(label)\n".utf8) && !document.isDocumentEdited
                        && document.diskState() == .unchanged, "\(label): Save writes the real file in place")
                check(
                    isSymbolicLink(url) == (url == leaf) && isSymbolicLink(alias) && !isSymbolicLink(actual),
                    "\(label): the link is still a link after Save")
                try Data("changed elsewhere\n".utf8).write(to: actual)
                check(try document.diskState() == .changed, "\(label): an external change is still detected")
                rejects(
                    "\(label): a changed file is still not overwritten", message: "The file changed outside TextTank"
                ) { try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation) }
                try document.reload(using: .utf8, discard: true)
                check(
                    document.editor.text == "changed elsewhere\n" && !document.isDocumentEdited,
                    "\(label): Reload with Encoding reads the real file")
                document.close()
            }

            // Save As to a new name inside a linked folder, then an ordinary Save.
            let fresh = TextDocument()
            fresh.fileType = "Plain Text"
            fresh.editor.text = "first save"
            let freshURL = alias.appendingPathComponent("new-name.txt")
            try fresh.writeSafely(to: freshURL, ofType: "Plain Text", for: .saveAsOperation)
            fresh.fileURL = freshURL
            edit(fresh, "second save")
            try fresh.writeSafely(to: freshURL, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: real.appendingPathComponent("new-name.txt")) == Data("second save".utf8)
                    && fresh.diskState() == .unchanged && !fresh.isDocumentEdited,
                "Save As into a linked folder is followed by a working Save")
            fresh.close()

            // A link swapped in after open is refused, never followed.
            let swapped = real.appendingPathComponent("swapped.txt"),
                elsewhere = real.appendingPathComponent("other.txt")
            let victim = try loaded(swapped, Data("mine".utf8))
            try Data("someone else's".utf8).write(to: elsewhere)
            try files.removeItem(at: swapped)
            try files.createSymbolicLink(at: swapped, withDestinationURL: elsewhere)
            edit(victim, "must not land in the other file")
            rejects("Save refuses a file replaced by a symbolic link after open", message: "is now a symbolic link") {
                try victim.writeSafely(to: swapped, ofType: "Plain Text", for: .saveOperation)
            }
            rejects("Save As onto the same swapped path is refused as well", message: "is now a symbolic link") {
                try victim.writeSafely(to: swapped, ofType: "Plain Text", for: .saveAsOperation)
            }
            rejects("the external-change check names the swapped link", message: swapped.lastPathComponent) {
                _ = try victim.diskState()
            }
            check(
                try Data(contentsOf: elsewhere) == Data("someone else's".utf8) && isSymbolicLink(swapped)
                    && victim.isDocumentEdited && victim.editor.text == "must not land in the other file",
                "the link's target is untouched and the edits are kept")
            let aside = real.appendingPathComponent("kept-aside.txt")
            try victim.writeSafely(to: aside, ofType: "Plain Text", for: .saveAsOperation)
            check(
                try Data(contentsOf: aside) == Data("must not land in the other file".utf8),
                "Save As to another name still works after the refusal")
            victim.close()
            // The folder itself swapped for a link.
            let folder = home.appendingPathComponent("folder", isDirectory: true)
            let moved = try loaded(folder.appendingPathComponent("note.txt"), Data("note".utf8))
            try files.moveItem(at: folder, to: home.appendingPathComponent("folder-moved", isDirectory: true))
            try files.createSymbolicLink(at: folder, withDestinationURL: home.appendingPathComponent("folder-moved"))
            edit(moved, "edited")
            rejects(
                "Save refuses when the document's folder was replaced by a link", message: "its folder was replaced"
            ) {
                try moved.writeSafely(to: moved.fileURL!, ofType: "Plain Text", for: .saveOperation)
            }
            check(
                try Data(contentsOf: home.appendingPathComponent("folder-moved/note.txt")) == Data("note".utf8),
                "the file behind the replaced folder is untouched")
            moved.close()
        }

        section("missing-file choices preserve the editor and Locate verifies saved bytes", #line) {
            let folder = area.appendingPathComponent("located", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = folder.appendingPathComponent("before.txt")
            let moved = folder.appendingPathComponent("after.txt")
            let other = folder.appendingPathComponent("other.txt")
            let copy = folder.appendingPathComponent("saved copy.txt")
            let bytes = Data("saved\r\n".utf8)
            try bytes.write(to: original)
            try Data("wrong\r\n".utf8).write(to: other)
            let doc = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(original), from: original, display: false)
            defer { doc.close() }
            let pane = try requireValue(doc.presentation, "saved document presentation")
            pane.host.activate(pane, focus: false)
            edit(doc, "edited 👩🏽‍💻\r\n")
            let edited = doc.editor.checkedUTF8Data, revision = doc.editor.revision, recovery = doc.recoveryID
            let old = try requireValue(doc.diskURL, "original canonical path")
            try files.moveItem(at: original, to: moved)
            let target = try requireValue(DocumentLocationTarget(pane), "missing document and source pane")
            let window = try requireValue(pane.hostWindow, "missing file workspace")
            doc.checkExternalChanges(nil)
            try require(spinUntil("missing-file check") { window.attachedSheet != nil }, "file check completes")
            let sheet = try requireValue(window.attachedSheet, "checking a missing file offers its choices")
            @MainActor func controls(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(controls)
            }
            let buttons = sheet.contentView.map(controls) ?? []
            check(
                ["Locate…", "Save Copy…", "Keep Editing"].allSatisfy { title in buttons.contains { $0.title == title }
                },
                "Locate, Save Copy and Keep Editing are reachable from the document sheet")
            try requireValue(buttons.first { $0.title == "Keep Editing" }, "keep-editing button").performClick(nil)
            try require(spinUntil("keep editing") { window.attachedSheet == nil }, "missing file review closes")
            target.saveCopy(to: original)
            check(!files.fileExists(atPath: original.path), "Save Copy must use a separate path")
            if pathconf(folder.path, _PC_CASE_SENSITIVE) == 0 {
                target.saveCopy(to: folder.appendingPathComponent("BEFORE.TXT"))
                check(!files.fileExists(atPath: original.path), "case-only copy cannot recreate original")
            }
            let dangling = folder.appendingPathComponent("link")
            try files.createSymbolicLink(at: dangling, withDestinationURL: original)
            target.saveCopy(to: dangling)
            check(
                !files.fileExists(atPath: original.path) && isSymbolicLink(dangling),
                "Save Copy preserves a dangling alias")
            target.saveCopy(to: copy)
            let preparing = try requireValue(
                StatusOperationCenter.shared.operations.last, "cancellable copy preparation")
            StatusOperationCenter.shared.cancel(preparing.id)
            try require(
                spinUntil("copy cancelled") { StatusOperationCenter.shared.operations.isEmpty }, "cancel completed")
            check(
                !files.fileExists(atPath: copy.path) && doc.editor.revision == revision,
                "Cancel preserves destination and editor")
            target.saveCopy(to: copy)
            let competing = Data("published by another writer".utf8)
            try competing.write(to: copy)
            try require(
                spinUntil("copy collision rechecked") { StatusOperationCenter.shared.operations.isEmpty },
                "copy revalidated")
            check(try Data(contentsOf: copy) == competing, "late destination creation is never overwritten")
            target.saveCopy(to: copy)
            try bytes.write(to: copy, options: .atomic)
            try require(
                spinUntil("copy replacement rechecked") { StatusOperationCenter.shared.operations.isEmpty },
                "replacement revalidated")
            check(try Data(contentsOf: copy) == bytes, "late replacement of reviewed destination is preserved")
            try files.removeItem(at: copy)
            let chosen = folder.appendingPathComponent("chosen", isDirectory: true)
            try files.createDirectory(at: chosen, withIntermediateDirectories: false)
            let child = chosen.appendingPathComponent("copy.txt")
            target.saveCopy(to: child)
            try files.moveItem(at: chosen, to: folder.appendingPathComponent("moved folder"))
            try files.createDirectory(at: chosen, withIntermediateDirectories: false)
            try require(
                spinUntil("copy folder rechecked") { StatusOperationCenter.shared.operations.isEmpty },
                "copy folder revalidated")
            check(!files.fileExists(atPath: child.path), "a replacement folder never receives the copy")
            target.saveCopy(to: copy)
            try require(spinUntil("separate copy ready") { files.fileExists(atPath: copy.path) }, "Save Copy completes")
            check(
                try Data(contentsOf: copy) == edited && doc.diskURL == old && doc.isDocumentEdited,
                "Save Copy preserves unsaved bytes and leaves the missing source open")
            target.locate(at: other)
            try require(
                spinUntil("wrong located file") { StatusOperationCenter.shared.operations.isEmpty }, "Locate finished")
            check(
                doc.diskURL == old && doc.editor.revision == revision,
                "same-size different bytes cannot rebind the document")
            target.locate(at: moved)
            let verification = try requireValue(StatusOperationCenter.shared.operations.last, "cancellable Locate")
            StatusOperationCenter.shared.cancel(verification.id)
            try require(spinUntil("cancel Locate") { !doc.checkingFileLocation }, "Locate cancellation completed")
            check(doc.diskURL == old, "cancelled Locate keeps old binding")
            target.locate(at: moved)
            try bytes.write(to: original)
            try require(spinUntil("original returned") { !doc.checkingFileLocation }, "returned original rechecked")
            check(doc.diskURL == old, "Locate refuses a reappearing original")
            try files.removeItem(at: original)
            target.locate(at: moved)
            let expected = TextDocument.canonicalDiskURL(moved)
            try require(
                spinUntil("located document") { doc.diskURL == expected }, "Locate adopts only matching saved bytes")
            check(
                try Data(contentsOf: moved) == bytes && !files.fileExists(atPath: original.path)
                    && doc.editor.checkedUTF8Data == edited && doc.editor.revision == revision && doc.isDocumentEdited
                    && doc.recoveryID == recovery,
                "locating the external move preserves the open document and both disk paths")
            check(
                doc.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                    && doc.editor.checkedUTF8Data == bytes,
                "one Undo restores the pre-edit bytes after Locate")
        }

        // F6
        section("saving back to a missing or changed file", #line) {
            let folder = area.appendingPathComponent("missing", isDirectory: true)
            let goneURL = folder.appendingPathComponent("deleted.txt")
            let gone = try loaded(goneURL, Data("before".utf8))
            try files.removeItem(at: goneURL)
            check(try gone.diskState() == .missing, "fixture: the document's file was deleted externally")
            edit(gone, "written again")
            try gone.writeSafely(to: goneURL, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: goneURL) == Data("written again".utf8),
                "Save recreates a file that was deleted externally with the exact bytes")
            check(
                try gone.diskState() == .unchanged && !gone.isDocumentEdited && !gone.editor.modified,
                "after recreating the file the document is clean with a current baseline")
            gone.close()

            let changedURL = folder.appendingPathComponent("changed.txt")
            let changed = try loaded(changedURL, Data("before".utf8))
            edit(changed, "mine")
            try Data("external".utf8).write(to: changedURL)
            rejects(
                "plain Save still refuses to overwrite a changed file", message: "The file changed outside TextTank"
            ) {
                try changed.writeSafely(to: changedURL, ofType: "Plain Text", for: .saveOperation)
            }
            rejects(
                "Save Copy onto the document's own changed file is still refused",
                message: "The file changed outside TextTank"
            ) { try changed.writeSafely(to: changedURL, ofType: "Plain Text", for: .saveToOperation) }
            check(
                try Data(contentsOf: changedURL) == Data("external".utf8) && changed.isDocumentEdited,
                "the refused saves leave the external bytes and the edits in place")
            try changed.writeSafely(to: changedURL, ofType: "Plain Text", for: .saveAsOperation)
            check(
                try Data(contentsOf: changedURL) == Data("mine".utf8) && changed.diskState() == .unchanged
                    && !changed.isDocumentEdited,
                "Save As onto the document's own changed file is the deliberate overwrite")
            edit(changed, "mine again")
            try changed.writeSafely(to: changedURL, ofType: "Plain Text", for: .saveOperation)
            check(try Data(contentsOf: changedURL) == Data("mine again".utf8), "the Save after that overwrite succeeds")
            changed.close()

            let blockedURL = folder.appendingPathComponent("became-folder.txt")
            let blocked = try loaded(blockedURL, Data("file".utf8))
            try files.removeItem(at: blockedURL)
            try files.createDirectory(at: blockedURL, withIntermediateDirectories: false)
            edit(blocked, "edits")
            rejects("Save refuses a path that has become a folder") {
                try blocked.writeSafely(to: blockedURL, ofType: "Plain Text", for: .saveOperation)
            }
            var isDirectory: ObjCBool = false
            check(
                files.fileExists(atPath: blockedURL.path, isDirectory: &isDirectory) && isDirectory.boolValue
                    && blocked.isDocumentEdited, "the folder is left alone and the edits are kept")
            blocked.close()
        }

        section("Finder lock, file permissions and the editor switch are independent", #line) {
            let url = area.appendingPathComponent("lock-status/original.txt")
            let saved = Data("saved\r\n".utf8), text = "unsaved 👩‍💻\r\n"
            let document = try loaded(url, saved)
            defer { document.close() }
            let recovery = document.recoveryID
            @MainActor func checkPresentedSaveError(_ reason: FileWriteRestriction) throws {
                var done = false
                var presented: NSError?
                document.save(to: url, ofType: "Plain Text", for: .saveOperation) { error in
                    if let error { presented = document.willPresentError(error) as NSError }
                    done = true
                }
                try require(spinUntil("native Save completion") { done }, "the restricted Save completes")
                check(
                    presented?.localizedDescription == reason.errorDescription
                        && presented?.localizedRecoverySuggestion == reason.recoverySuggestion,
                    "the presented Save error names the verified restriction and a recovery action")
            }
            edit(document, text)
            let revision = document.editor.revision, selection = document.editor.selectionSnapshot
            document.editor.readOnly = true
            check(try FileWriteRestriction.inspect(url) == nil, "editor Read Only does not set a disk restriction")
            document.editor.readOnly = false
            defer {
                _ = chflags(url.path, 0)
                _ = chmod(url.path, 0o600)
            }
            try require(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0, "set the owned Finder lock")
            check(try FileWriteRestriction.inspect(url) == .finderLock, "user immutable is identified as a Finder lock")
            rejects("Save rechecks a Finder lock set after open", expecting: FileWriteRestriction.finderLock) {
                try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            }
            try checkPresentedSaveError(.finderLock)
            let copy = url.deletingLastPathComponent().appendingPathComponent("copy.txt")
            try document.writeSafely(to: copy, ofType: "Plain Text", for: .saveToOperation)
            check(
                try Data(contentsOf: copy) == Data(text.utf8), "Save Copy to a writable destination remains available")
            try require(
                chflags(url.path, 0) == 0 && chmod(url.path, 0o400) == 0, "switch from lock to permission denial")
            check(
                try FileWriteRestriction.inspect(url) == .permissions,
                "fresh permissions are distinct from the Finder lock")
            rejects("Save reports current write permission failure", expecting: FileWriteRestriction.permissions) {
                try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            }
            try checkPresentedSaveError(.permissions)
            check(
                try Data(contentsOf: url) == saved && document.editor.checkedUTF8Data == Data(text.utf8)
                    && document.editor.revision == revision && document.editor.selectionSnapshot == selection
                    && document.recoveryID == recovery && document.isDocumentEdited,
                "failed saves preserve exact disk and buffer bytes, selection, revision and recovery identity")
            try require(chmod(url.path, 0o600) == 0, "restore write access")
            let folder = url.deletingLastPathComponent()
            try require(chmod(folder.path, 0o500) == 0, "temporarily restrict the writable file’s folder")
            defer { _ = chmod(folder.path, 0o700) }
            check(try FileWriteRestriction.inspect(url) == .folderPermissions, "folder access is reported separately")
            rejects("native Save respects current directory permissions") {
                try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            }
            try require(chmod(folder.path, 0o700) == 0, "restore folder access")
            try document.writeSafely(to: url, ofType: "Plain Text", for: .saveOperation)
            check(try Data(contentsOf: url) == Data(text.utf8), "Save rechecks and accepts restored access")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(document.editor.checkedUTF8Data == saved, "one Undo still restores the original bytes")
        }

        // F10
        section("Save Copy name and same-file target", #line) {
            let folder = area.appendingPathComponent("copies", isDirectory: true)
            let source = try loaded(folder.appendingPathComponent("main.swift"), Data("let a = 1\n".utf8))
            let makefile = try loaded(folder.appendingPathComponent("Makefile"), Data("all:\n".utf8))
            let untitled = TextDocument()
            check(
                source.suggestedCopyName == "main-copy.swift" && makefile.suggestedCopyName == "Makefile-copy"
                    && untitled.suggestedCopyName == "Untitled-copy.txt",
                "Save Copy suggests the source's own extension, none for an extensionless name, .txt when untitled")
            makefile.close()
            untitled.close()
            @MainActor func copyOutcome(_ document: TextDocument, to url: URL) -> Error? {
                var outcome: Error??
                document.writeCopy(to: url) { outcome = .some($0) }
                spinUntil("Save Copy to \(url.lastPathComponent) to finish") { outcome != nil }
                return outcome ?? nil
            }
            edit(source, "let a = 2\n")
            let other = folder.appendingPathComponent("elsewhere.swift")
            check(copyOutcome(source, to: other) == nil, "Save Copy to another file succeeds")
            check(try Data(contentsOf: other) == Data("let a = 2\n".utf8), "Save Copy writes exact bytes to the copy")
            check(source.isDocumentEdited && source.editor.modified, "Save Copy to another file keeps the source dirty")
            check(
                try Data(contentsOf: source.fileURL!) == Data("let a = 1\n".utf8) && source.diskState() == .unchanged,
                "Save Copy to another file leaves the source file and its baseline alone")
            check(copyOutcome(source, to: source.fileURL!) == nil, "Save Copy onto the document's own file succeeds")
            check(
                try Data(contentsOf: source.fileURL!) == Data("let a = 2\n".utf8),
                "Save Copy onto the document's own file writes the buffer")
            check(
                try source.diskState() == .unchanged && !source.isDocumentEdited && !source.editor.modified,
                "Save Copy onto the document's own file is a Save: clean, with a current baseline")
            edit(source, "let a = 3\n")
            try source.writeSafely(to: source.fileURL!, ofType: "Plain Text", for: .saveOperation)
            check(
                try Data(contentsOf: source.fileURL!) == Data("let a = 3\n".utf8),
                "the next Save after a same-file Save Copy reports no external change")
            // The same file named through a linked folder is still the document's own file.
            let alias = area.appendingPathComponent("copies-alias", isDirectory: true)
            try files.createSymbolicLink(at: alias, withDestinationURL: folder)
            edit(source, "let a = 4\n")
            check(
                try copyOutcome(source, to: alias.appendingPathComponent("main.swift")) == nil
                    && !source.isDocumentEdited && source.diskState() == .unchanged,
                "Save Copy onto another spelling of the document's own path is also a Save")
            edit(source, "let a = 5\n")
            try Data("external".utf8).write(to: source.fileURL!)
            let refusal = copyOutcome(source, to: source.fileURL!)
            check(
                refusal?.localizedDescription.contains("The file changed outside TextTank") == true,
                "Save Copy onto the document's own changed file is refused")
            check(
                try Data(contentsOf: source.fileURL!) == Data("external".utf8) && source.isDocumentEdited,
                "the refused same-file copy keeps the external bytes and the edits")
            source.close()
        }

        // F133
        section("recovery prompt and recovered documents show their origin", #line) {
            let folder = area.appendingPathComponent("recovered", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = folder.appendingPathComponent("shopping list.txt"), originalBytes = Data("on disk".utf8)
            try originalBytes.write(to: original)
            let stamp = Date(timeIntervalSince1970: 1_763_000_000), stampText = SnapshotLabel.savedAt(stamp)
            var named = RecoverySnapshot(
                id: UUID(), text: "draft text", format: FileFormat(), originalURL: original.absoluteString, revision: 3)
            named.savedAt = stamp
            var nameless = RecoverySnapshot(
                id: UUID(), text: "never saved", format: FileFormat(), originalURL: nil, revision: 1)
            nameless.savedAt = stamp
            let prompt = AppDelegate.recoveryPromptText([named, nameless])
            check(
                prompt.contains("Found 2 recovery snapshots") && prompt.contains("original files are not changed"),
                "the recovery prompt still states the count and that originals are untouched")
            check(
                prompt.contains("shopping list.txt in \(folder.path), saved \(stampText)"),
                "the recovery prompt names each draft's original file, folder and time")
            check(
                prompt.contains("Untitled, saved \(stampText)"),
                "the recovery prompt lists an untitled draft with its time")
            let many = AppDelegate.recoveryPromptText(Array(repeating: named, count: 15), limit: 12)
            check(
                many.components(separatedBy: "\n").filter { $0.hasPrefix("• ") }.count == 12
                    && many.hasSuffix("…and 3 more"), "a long recovery list is capped with a count of the rest")
            check(
                AppDelegate.recoveryPromptText([named]).contains("Found 1 recovery snapshot."),
                "one snapshot is described in the singular")

            let recovered = try TextDocument.openRecovered(named)
            let status = (recovered.windowControllers[0] as! EditorWindowController).status
            check(
                recovered.fileURL == nil && recovered.isDocumentEdited
                    && recovered.displayName == "Recovered shopping list.txt",
                "a recovered document is unsaved and titled after the file it is a draft of")
            check(
                status.stringValue.contains("Recovered draft of shopping list.txt")
                    && status.stringValue.contains("saved \(stampText)") && status.textColor == .labelColor
                    && status.font?.fontDescriptor.symbolicTraits.contains(.bold) == false,
                "the status line of a recovered document says what it came from and when")
            edit(recovered, "draft text, edited")
            recovered.flushRecovery()
            check(
                status.stringValue.contains("Recovered draft of shopping list.txt")
                    && recovered.lastRecoveryError == nil,
                "the origin stays in the status line while the draft is edited")
            check(
                try Data(contentsOf: original) == originalBytes,
                "recovery shows the origin without touching the original file")
            let keptURL = folder.appendingPathComponent("kept.txt")
            try recovered.writeSafely(to: keptURL, ofType: "Plain Text", for: .saveAsOperation)
            recovered.fileURL = keptURL
            recovered.flushRecovery()
            check(
                recovered.recoveredOrigin == nil && recovered.displayName == files.displayName(atPath: keptURL.path)
                    && !status.stringValue.contains("Recovered draft"),
                "once saved under its own name the document is no longer labelled as a recovered draft")
            check(
                try Data(contentsOf: original) == originalBytes,
                "saving the recovered draft elsewhere leaves the original file alone")
            recovered.close()
            let anonymous = try TextDocument.openRecovered(nameless)
            check(
                (anonymous.windowControllers[0] as! EditorWindowController).status.stringValue.contains(
                    "Recovered untitled draft · saved \(stampText)") && anonymous.fileURL == nil,
                "an untitled recovered draft says so, with its time")
            anonymous.close()
        }

        // G363
        section("session snapshot prompt, extension and routing", #line) {
            let stamp = Date(timeIntervalSince1970: 1_763_000_000)
            func entry(_ name: String?, dirty: Bool) -> SessionDocument {
                SessionDocument(
                    id: UUID(), originalURL: name.map { area.appendingPathComponent($0) }, text: "x",
                    format: FileFormat(), isDirty: dirty, selection: SessionSelection(anchorByte: 0, caretByte: 0))
            }
            var session = WorkspaceSession(
                id: UUID(), name: "Prompt", documents: [entry("absent.txt", dirty: true), entry(nil, dirty: false)])
            session.savedAt = stamp
            let text = WorkspaceController.restorePromptText(session, session.inspectReferencedFiles())
            check(
                text.contains("Saved \(SnapshotLabel.savedAt(stamp))")
                    && text.contains("open as new unsaved documents"),
                "the session restore prompt shows when the snapshot was saved")
            check(
                text.contains("absent.txt: \(SessionFileStatus.missing.description) · had unsaved edits")
                    && text.contains("Untitled: \(SessionFileStatus.untitled.description) · no unsaved edits"),
                "the session restore prompt shows each document's captured dirty state")
            // One extension, declared to the system and proposed by the save panel.
            let plist = try requireValue(
                NSDictionary(contentsOf: TestPaths.resources.appendingPathComponent("Info.plist")) as? [String: Any],
                "fixture: Info.plist is readable")
            let exported = (plist["UTExportedTypeDeclarations"] as? [[String: Any]]) ?? []
            let tags =
                exported.first { $0["UTTypeIdentifier"] as? String == "app.texttank.session" }?[
                    "UTTypeTagSpecification"]
                as? [String: Any]
            check(
                WorkspaceStore.sessionFileExtension == "texttanksession"
                    && tags?["public.filename-extension"] as? [String] == [WorkspaceStore.sessionFileExtension],
                "the session extension the app proposes is the one Info.plist exports")
            check(
                ((plist["CFBundleDocumentTypes"] as? [[String: Any]]) ?? []).contains {
                    ($0["LSItemContentTypes"] as? [String]) == ["app.texttank.session"]
                }, "Info.plist declares a document type for session snapshots")
            // File > Open or Finder on a snapshot goes to the restore prompt, not an editable JSON document.
            let sessionURL = area.appendingPathComponent("routed." + WorkspaceStore.sessionFileExtension)
            try files.createDirectory(at: area, withIntermediateDirectories: true)
            try WorkspaceStore.save(session, to: sessionURL)
            var routed: [URL] = []
            let standardRoute = documents.openSessionFile
            defer { documents.openSessionFile = standardRoute }
            documents.openSessionFile = { routed.append($0) }
            var completion: (NSDocument?, Bool, Error?)?
            documents.openDocument(withContentsOf: sessionURL, display: true) { completion = ($0, $1, $2) }
            check(
                routed == [sessionURL] && NSDocumentController.shared.documents.isEmpty,
                "opening a session snapshot is routed to the restore prompt and opens no text document")
            check(
                completion != nil && completion?.0 == nil && (completion?.2 as? CocoaError)?.code == .userCancelled,
                "the routed open completes without a document and without an error to present")
            // The workspace browser's interactive open takes the same route.
            let browser = WorkspaceBrowserController(
                storeURL: area.appendingPathComponent("browser-session-state.json"), recordsSystemRecent: false)
            routed = []
            check(
                try browser.openOfferingEncoding(sessionURL) == nil && routed == [sessionURL]
                    && NSDocumentController.shared.documents.isEmpty,
                "a session snapshot activated in the workspace browser is routed to the restore prompt")
            // Reading never depends on the extension.
            let renamed = area.appendingPathComponent("older-snapshot.json")
            try WorkspaceStore.save(session, to: renamed)
            check(try WorkspaceStore.load(from: renamed) == session, "a snapshot saved under any name still loads")
        }
        section("workspace links search", #line) {
            try DailyTasksChecks.run(area.appendingPathComponent("daily-tasks", isDirectory: true))
            try ReferenceSearchChecks.run(area.appendingPathComponent("reference-search", isDirectory: true))
        }
        section("workspace links panel", #line) {
            try BacklinkPanelChecks.run(area.appendingPathComponent("backlink-panel", isDirectory: true))
        }
        section("workspace links repair-plan", #line) {
            try RepairPlanChecks.run(area.appendingPathComponent("repair-plan", isDirectory: true))
        }
        section("workspace links link-repair", #line) {
            try LinkRepairChecks.run(area.appendingPathComponent("link-repair", isDirectory: true))
        }
        section("workspace links repair-panel", #line) {
            try RepairPanelChecks.run(area.appendingPathComponent("repair-panel", isDirectory: true))
        }
        section("recover moved local links", #line) {
            try MovedLinkChecks.run(area.appendingPathComponent("moved-links", isDirectory: true))
        }
        section("local symbol links preserve headings, declarations and exact names", #line) {
            let url = area.appendingPathComponent("definitions & #.md")
            let bytes = Data("# First\r\n\r\n## **A & 雪**\r\n\r\n## **A & 雪**\n".utf8)
            let definitions = try LinkedDefinition.index(
                bytes, grammar: "markdown", progress: Progress(totalUnitCount: 1))
            check(
                definitions.map(\.name) == ["First", "A & 雪", "A & 雪"] && definitions.map(\.line) == [1, 3, 5],
                "the Markdown grammar preserves duplicate display names and counts physical CRLF lines")
            let code = Data("def locate():\n    pass\n".utf8)
            let functions = try LinkedDefinition.index(code, grammar: "python", progress: Progress(totalUnitCount: 1))
            check(
                functions.count == 1 && functions[0].name == "locate"
                    && functions[0].range == NSRange(location: 4, length: 6),
                "declaration links select exact indexed UTF-8 byte ranges")
            let board = NSPasteboard.withUniqueName()
            let saved = RuntimeEnvironment.dependencies
            var effects = RuntimeEnvironment.current
            effects.generalPasteboard = { board }
            RuntimeEnvironment.dependencies = effects
            defer {
                RuntimeEnvironment.dependencies = saved
                board.releaseGlobally()
            }
            try bytes.write(to: url)
            let doc = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
            defer { doc.close() }
            let pane = try requireValue(doc.presentation, "a live source tab")
            let editor = pane.activeEditor
            EditorLifetime.activate(editor)
            let initial = editor.selectionSnapshot
            pane.copyLinkToSymbol(nil)
            let form = try requireValue(
                FormPanel.visible.last { $0.window.identifier?.rawValue == "symbol-link.copy" }, "copy chooser")
            defer { form.close() }
            let table = try requireValue(
                form.body.arrangedSubviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first,
                "keyboard-operable definition list")
            guard spinUntil("three indexed Markdown headings", { table.numberOfRows == 3 }) else { return }
            table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
            let item = try requireValue(table.target as? ChoicePanel, "definition choice controller")
            try require(try item.choose("2"), "copy the third heading through the private pasteboard")
            let raw = try requireValue(board.string(forType: .URL), "symbol URL on private pasteboard")
            let link = try SymbolLink(raw)
            check(
                link.name == "A & 雪" && link.grammar == "markdown"
                    && link.file.standardizedFileURL == url.standardizedFileURL && board.string(forType: .string) == raw
                    && !raw.contains("First") && editor.selectionSnapshot == initial && !doc.isDocumentEdited,
                "the link includes its chosen name and encoded path, retaining source bytes, selection and clean state")
            for bad in [
                raw + "&line=20", raw + "#fragment", raw.replacingOccurrences(of: "grammar=markdown", with: "name=x"),
                "texttank://symbol?path=//host/file&grammar=markdown&name=Test",
                "texttank://symbol?path=/file&grammar=markdown&name=%FF",
                "texttank://symbol?path=/file&grammar=markdown&name=a%00b",
                "texttank://symbol?path=/file&grammar=markdown&name=" + String(repeating: "a", count: 513)
            ] {
                rejects("strict symbol URL validation") { _ = try SymbolLink(bad) }
            }
            rejects("symbol indexing enforces the document bound") {
                _ = try LinkedDefinition.index(
                    Data(repeating: 32, count: SizePolicy.standard.functionNavigation + 1), grammar: "markdown",
                    progress: Progress(totalUnitCount: 1))
            }
        }
        section("symbol navigation from a loading Preview", #line) {
            let file = area.appendingPathComponent("one-heading.md")
            try Data("# Arrival\n".utf8).write(to: file)
            let doc = try TextOpenRequest(path: file.path, line: nil).open()
            defer { doc.close() }
            let pane = try requireValue(doc.presentation, "symbol tab")
            let window = try requireValue(pane.hostWindow, "symbol window")
            let delegate = AppDelegate()
            delegate.workspaceWindow = pane.host
            delegate.noteActive(pane)
            try require(doc.applyLanguage("markdown", using: delegate.languages), "fixture: apply the Markdown profile")
            let link = try SymbolLink(file: file, grammar: "markdown", name: "Arrival", encoding: .utf8)
            guard case .parsed(let table) = DelimitedTable.parse(Data("item,value".utf8), delimiter: ",") else {
                throw WorkspaceError.invalid("Preview table fixture did not parse.")
            }
            for movesToField in [true, false] {
                _ = pane.setViewMode(.preview)
                let preview = try requireValue(pane.previewCoordinator?.pane, "loading symbol origin")
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
                preview.addSubview(field)
                defer { field.removeFromSuperview() }
                let selection = pane.activeEditor.selectionSnapshot
                var outcome: Result<Void, Error>?
                Task { @MainActor in
                    preview.show(.message("Loading"), documentURL: nil)
                    window.makeFirstResponder(preview)
                    // This runs at the first suspension after the navigator captures its origin.
                    Task { @MainActor in
                        if movesToField { window.makeFirstResponder(field) }
                        preview.show(.table(table), documentURL: nil)
                    }
                    do {
                        try await delegate.symbolLinks.open(link, in: delegate)
                        outcome = .success(())
                    } catch { outcome = .failure(error) }
                }
                try require(spinUntil("symbol navigation completed") { outcome != nil }, "symbol navigation completed")
                let resolved = try requireValue(outcome, "symbol result")
                if movesToField {
                    guard case .failure(let error) = resolved else {
                        throw WorkspaceError.invalid("Symbol navigation took focus from a chosen field.")
                    }
                    check(
                        error.localizedDescription.contains("symbol link again") && field.currentEditor() != nil
                            && window.firstResponder === field.currentEditor() && pane.viewMode == .preview
                            && pane.activeEditor.selectionSnapshot == selection,
                        "a chosen field keeps its focus and selection with an actionable symbol link error")
                } else {
                    try resolved.get()
                    check(
                        pane.viewMode == .both && pane.sourceOwnsCommandFocus
                            && pane.activeEditor.selectedText == "Arrival"
                            && !doc.isDocumentEdited,
                        "an automatic Preview handoff preserves unique symbol navigation to Source")
                }
            }
        }
    }
    @MainActor private static func checkSourceCopy(_ doc: TextDocument, disk: Data) throws {
        let pane = try requireValue(doc.presentation, "fixture: open source for clipboard commands")
        let editor = pane.activeEditor
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }

        let linkItem = SourceAction.lineLink.item(), copyItem = SourceAction.localCopy.item()
        let initial = editor.selectionSnapshot
        check(pane.validateMenuItem(linkItem) && !pane.validateMenuItem(copyItem), "a caret has a line but no passage")
        check(NSApp.sendAction(linkItem.action!, to: pane, from: linkItem), "dispatch the line link command")
        let link = try requireValue(board.string(forType: .string), "line link as plain text")
        let request = try TextOpenRequest(link)
        let fields = URLComponents(string: link)?.queryItems
        check(
            board.string(forType: .URL) == link && fields?.count == 3
                && fields?.first(where: { $0.name == "path" })?.value == doc.diskURL?.path
                && link.contains("%23") && link.contains("%2B") && link.contains("%26") && link.contains("%25")
                && link.contains("%3F") && !link.contains("first"),
            "line link carries only the encoded local path and caret coordinates in text and URL forms")
        // URL standardization can spell /private/var as /var. Compare the resolved file.
        check(
            TextDocument.canonicalDiskURL(request.file) == doc.diskURL && request.line == 2 && request.column == 6
                && editor.selectionSnapshot == initial,
            "line link resolves to the original saved file without changing the caret")
        let generation = board.changeCount
        pane.copyForThisMacOnly(nil)
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)])
        pane.copyForThisMacOnly(nil)
        check(
            !pane.validateMenuItem(copyItem) && board.changeCount == generation,
            "empty and disjoint local copy leave the clipboard alone")
        editor.show(line: 1, column: 1)
        check(
            try request.open() === doc && editor.selectionSnapshot == initial,
            "copied link returns to the same tab-expanded column after an emoji")

        let extra = "e\u{301}\0 שלום"
        _ = editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength)
        editor.replaceSelection(extra)
        let revision = editor.revision
        _ = editor.setSelectionAnchor(editor.byteLength, caret: 5)
        let selection = editor.selectionSnapshot
        editor.readOnly = true
        check(pane.validateMenuItem(copyItem), "local copy is available for read-only text")
        check(NSApp.sendAction(copyItem.action!, to: pane, from: copyItem), "dispatch the local copy command")
        editor.readOnly = false
        check(
            board.string(forType: .string).map { Data($0.utf8) } == disk.dropFirst(5) + Data(extra.utf8)
                && board.string(forType: .URL) == nil && editor.revision == revision
                && editor.selectionSnapshot == selection && doc.isDocumentEdited,
            "local copy keeps exact multiline Unicode, source selection, revision and edited state")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.checkedUTF8Data == disk, "one Undo still reaches the edit preceding local copy")
    }

    @MainActor static func checkPreviewNavigationFocus(_ pane: EditorWindowController) throws {
        let preview = try requireValue(pane.previewCoordinator?.pane, "mounted Preview")
        let window = try requireValue(pane.hostWindow, "mounted Preview window")
        guard case .parsed(let table) = DelimitedTable.parse(Data("item,value".utf8), delimiter: ",") else {
            throw WorkspaceError.invalid("Preview table fixture did not parse.")
        }
        preview.show(.message("Loading"), documentURL: nil)
        try require(window.makeFirstResponder(preview), "loading Preview has keyboard focus")
        let origin = ExactLocation.navigationStillCurrent()
        preview.show(.table(table), documentURL: nil)
        check(
            window.firstResponder === preview.tablePresenter?.tableView && origin(),
            "rendering moves focus from loading Preview to its presenter and keeps the pending location")

        preview.show(.message("Loading"), documentURL: nil)
        try require(window.makeFirstResponder(preview), "loading Preview regains focus")
        let otherOrigin = ExactLocation.navigationStillCurrent()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        preview.addSubview(field)
        defer { field.removeFromSuperview() }
        try require(window.makeFirstResponder(field), "different field accepts focus during loading")
        preview.show(.table(table), documentURL: nil)
        check(
            field.currentEditor() != nil && window.firstResponder === field.currentEditor() && !otherOrigin(),
            "choosing a field during Preview loading keeps its keyboard focus and cancels the pending location")
    }

    @MainActor static func checkRangeLink(in folder: URL) throws {
        let data = Data("prefix\r\n甲\t🍋e\u{301}\r\nשלום xyz".utf8)
        let file = folder.appendingPathComponent("range +&%#? 雪.md")
        try data.write(to: file)
        let opened = try TextOpenRequest(path: file.path, line: nil).open()
        defer { if !opened.isClosed { opened.close() } }
        let pane = try requireValue(opened.presentation, "range source pane")
        let editor = pane.activeEditor
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        func request(_ raw: String) throws -> TextDocument {
            let link = try SourceRangeLink(raw)
            var answer: Result<TextDocument, Error>?
            Task { @MainActor in
                do { answer = .success(try await link.open()) } catch { answer = .failure(error) }
            }
            try require(spinUntil("range link completed") { answer != nil }, "range link completed")
            return try requireValue(answer, "range result").get()
        }
        _ = editor.configureTabWidth(4, useTabs: false)
        let last = editor.byteLength
        // A backward selection from the end to the tab-expanded position after the emoji.
        let first = Data("prefix\r\n甲\t🍋".utf8).count
        try require(editor.setSelectionAnchor(last, caret: first), "backward range created")
        let original = editor.selectionSnapshot
        pane.copyLinkToRange(nil)
        let raw = try requireValue(board.string(forType: .string), "range link on private board")
        let link = try SourceRangeLink(raw)
        check(
            link.anchor.line == 3 && link.caret == SourceLocation(line: 2, column: 6)
                && link.width == 4 && !raw.contains("prefix") && board.string(forType: .URL) == raw
                && original == editor.selectionSnapshot && !opened.isDocumentEdited,
            "range URL omits passage bytes and copying preserves the selection and save point")
        _ = editor.configureTabWidth(8, useTabs: false)
        _ = editor.setSelectionAnchor(0, caret: 0)
        check(
            try request(raw) === opened && editor.selectionAnchor == last && editor.selectionCaret == first
                && pane.sourceOwnsCommandFocus && editor.checkedUTF8Data == data,
            "range restores original direction and focus using the recorded tab width")
        let origin = ExactLocation.navigationStillCurrent()
        _ = editor.setSelectionAnchor(0, caret: 0)
        check(!origin(), "a newer caret cancels pending exact navigation")
        let originTab = ExactLocation.navigationStillCurrent()
        let other = DocumentFactory.makeUntitled()
        check(!originTab(), "a different active tab cancels pending exact navigation")
        other.close()
        opened.showWindows()
        _ = pane.setViewMode(.preview)
        try checkPreviewNavigationFocus(pane)
        check(
            try request(raw) === opened && pane.viewMode == .both && pane.sourceOwnsCommandFocus,
            "a valid range reveals Source from a Preview-only tab")
        _ = pane.setViewMode(.source)
        let hardlink = folder.appendingPathComponent("alternate-range.md")
        try FileManager.default.linkItem(at: file, to: hardlink)
        let path = try requireValue(TextOpenRequest.encodedLocalPath(hardlink), "encoded hard link path")
        let aliasRequest = "texttank://range?path=" + path + "&" + raw.split(separator: "&", maxSplits: 1)[1]
        check(aliasRequest != raw, "alternate request addresses a different directory entry")
        rejects("hard-linked pathname refuses to redirect to the other open tab") { _ = try request(aliasRequest) }
        _ = editor.setSelectionAnchor(0, caret: 0)
        let before = editor.selectionSnapshot
        for invalid in [
            raw + "&extra=no", raw + "#x", raw.replacingOccurrences(of: "caretLine=", with: "anchorLine="),
            raw.replacingOccurrences(of: "caretColumn=6", with: "caretColumn=0"),
            raw.replacingOccurrences(of: "tabWidth=4", with: "tabWidth=33"),
            raw.replacingOccurrences(of: "texttank://range?", with: "texttank://user@range?"),
            raw + String(repeating: "x", count: 16_384)
        ] {
            rejects("invalid range grammar") { _ = try SourceRangeLink(invalid) }
        }
        for invalid in [
            raw.replacingOccurrences(of: "caretColumn=6", with: "caretColumn=3"),
            raw.replacingOccurrences(of: "anchorLine=3", with: "anchorLine=4"),
            raw.replacingOccurrences(of: "caretColumn=6", with: "caretColumn=65539")
        ] {
            rejects("unrepresentable range") { _ = try request(invalid) }
            check(editor.selectionSnapshot == before, "failed request moves nothing")
        }
        let interior = Data("prefix\r".utf8).count
        _ = editor.setSelectionAnchor(0, caret: interior)
        check(SourceRangeLink.link(for: opened, editor: editor) == nil, "CRLF interior is not a point")
        _ = editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)])
        let boardGeneration = board.changeCount
        pane.copyLinkToRange(nil)
        check(board.changeCount == boardGeneration && !pane.canCopyLinkToRange, "multiple ranges leave the board alone")
        _ = editor.setSelectionAnchor(0, caret: 0)
        editor.replaceSelection("new ")
        _ = editor.setSelectionAnchor(0, caret: 3)
        let live = try requireValue(SourceRangeLink.link(for: opened, editor: editor), "live unsaved range")
        rejects("edited buffer invalidates saved link") { _ = try request(raw) }
        _ = editor.setSelectionAnchor(1, caret: 1)
        check(
            try request(live) === opened && editor.selectionAnchor == 0 && editor.selectionCaret == 3,
            "an unsaved range works in its exact open revision")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.checkedUTF8Data == data, "range navigation adds no Undo step")
        rejects("previous live revision is stale") { _ = try request(live) }
        opened.close()
        let restored = try request(raw)
        defer { if !restored.isClosed { restored.close() } }
        check(
            restored.editor.selectionAnchor == last && restored.editor.selectionCaret == first,
            "a saved range survives closing and reopening the file")
        restored.close()
        let count = NSDocumentController.shared.documents.count
        try data.write(to: file, options: .atomic)
        rejects("equal-byte replacement at the original path expires the range") { _ = try request(raw) }
        check(NSDocumentController.shared.documents.count == count, "rejected cold open creates no tab")
        for encoding in [FileEncoding.utf16LE, .utf16BE] {
            let wide = folder.appendingPathComponent(encoding.rawValue + ".txt")
            try FileCodec.encode("wide雪", format: FileFormat(encoding: encoding, bom: false)).write(to: wide)
            let source = try TextDocument.open(wide, as: encoding)
            _ = source.editor.setSelectionAnchor(0, caret: 4)
            let link = try requireValue(SourceRangeLink.link(for: source, editor: source.editor), "wide source link")
            source.close()
            let restored = try request(link)
            check(
                restored.editor.selectedText == "wide" && restored.format.encoding == encoding,
                "BOM-less UTF-16 range reopens using its explicitly saved encoding")
            restored.close()
        }
        let huge = TTEditor(frame: .zero)
        huge.text = String(repeating: "a", count: 4 * 1_048_576) + "\nend"
        check(
            huge.exactByte(line: 1, column: 65_537, tabWidth: 4) == 65_536
                && huge.exactByte(line: 1, column: 65_538, tabWidth: 4) == NSNotFound
                && huge.exactByte(line: 2, column: 4, tabWidth: 4) == huge.byteLength,
            "long lines bound the inspected prefix while later lines remain addressable")
    }

    @MainActor static func checkNamedBookmarkSets(in root: URL) throws {
        let url = root.appendingPathComponent("named mark #1.txt")
        let body = Data("private fixture\r\nsecond line\r\nthird".utf8)
        try body.write(to: url)
        let document = try TextOpenRequest(path: url.path, line: nil).open()
        defer { if !document.isClosed { document.close() } }
        let pane = try requireValue(document.presentation, "bookmark set source")
        pane.clone(nil)
        let editor = try requireValue(pane.secondary, "bookmark set clone")
        check(
            editor.setBookmarks([0, 1, 2]) && editor.firstBookmarkLines(2) == [0, 1],
            "existing line bookmark selection has a bounded prefix shared by clone and primary")
        var mark = try NamedLineBookmark.capture(document: document, editor: editor, line: 2)
        mark.note = "Private annotation."
        var second = mark
        second.id = UUID()
        second.note = nil
        let set = NamedBookmarkSet(name: "Review", marks: [mark, second])
        var library = NamedBookmarkLibrary(sets: [set])
        let store = NamedBookmarkStore(url: root.appendingPathComponent("private-bookmarks/sets.json"))
        try store.save(library, replacing: NamedBookmarkLibrary())
        let stored = try Data(contentsOf: store.url)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        check(
            try store.read() == library && mode?.intValue == 0o600
                && !String(decoding: stored, as: UTF8.self).contains("private fixture"),
            "duplicate labels retain different IDs and only supplied local notes are stored")
        func visit(_ mark: NamedLineBookmark) throws -> TextDocument {
            var result: Result<TextDocument, Error>?
            Task { @MainActor in
                do { result = .success(try await ExactLocation.open(bookmark: mark)) } catch {
                    result = .failure(error)
                }
            }
            try require(spinUntil("bookmark navigation finished") { result != nil }, "bookmark navigation finished")
            return try requireValue(result, "bookmark navigation result").get()
        }
        let originalMarkers = editor.bookmarkLines
        check(
            try visit(mark) === document && editor.historyLine(at: editor.selectionCaret) == 2
                && editor.bookmarkLines == originalMarkers && editor.checkedUTF8Data == body,
            "Go to Bookmark selects the correct physical line through a clone without changing normal markers")
        _ = editor.setSelectionAnchor(0, caret: 0)
        editor.replaceSelection("inserted\n")
        let before = editor.selectionSnapshot
        rejects("changed text requires explicit Locate") { _ = try visit(mark) }
        check(editor.selectionSnapshot == before, "failed stale navigation leaves caret and Undo untouched")
        let updated = mark.located(at: try NamedLineBookmark.capture(document: document, editor: editor, line: 3))
        check(
            updated.label == mark.label && updated.id == mark.id && updated.note == mark.note && updated.line == 3,
            "Locate preserves label, note and identity while replacing the reviewed source line")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.checkedUTF8Data == body, "a bookmark never inserts an Undo step")
        let untitled = DocumentFactory.makeUntitled()
        rejects("untitled bookmarks require a saved local target") {
            _ = try NamedLineBookmark.capture(document: untitled, editor: untitled.editor, line: 1)
        }
        untitled.close()
        let previous = library
        let compact = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: stored))
        try compact.write(to: store.url, options: .atomic)
        check(try store.read() == previous, "compact existing JSON reads with the same marks")
        library.sets[0].marks[0].note = nil
        try store.save(library, replacing: previous)
        rejects("stale bookmark writers cannot reintroduce a cleared note") {
            try store.save(previous, replacing: previous)
        }
        check(
            try !String(decoding: Data(contentsOf: store.url), as: UTF8.self).contains("Private annotation."),
            "clearing a note removes it from the private library")
        document.close()
        let reopened = try visit(mark)
        check(
            reopened.editor.historyLine(at: reopened.editor.selectionCaret) == 2,
            "a saved bookmark opens its closed document at the verified line")
        try store.save(NamedBookmarkLibrary(), replacing: library)
        reopened.close()
        try body.write(to: url, options: .atomic)
        let count = NSDocumentController.shared.documents.count
        rejects("an equal-byte file replacement requires explicit Locate") { _ = try visit(mark) }
        check(NSDocumentController.shared.documents.count == count, "refusing a stale cold bookmark leaves no new tab")
    }

    @MainActor static func checkTextURL(in root: URL, delegate: AppDelegate) throws {
        let name = "space # +&%? and 雪.txt", file = root.appendingPathComponent(name)
        let disk = Data("first\r\n甲\t🍋é\r\nlast".utf8)
        try disk.write(to: file)
        func address(_ url: URL, _ line: String?, _ column: String?) -> String {
            var request = URLComponents()
            request.scheme = "texttank"
            request.host = "open"
            request.queryItems = [.init(name: "path", value: url.path)]
            if let line { request.queryItems?.append(.init(name: "line", value: line)) }
            if let column { request.queryItems?.append(.init(name: "column", value: column)) }
            return request.string!
        }
        func event(_ url: String) -> NSAppleEventDescriptor {
            let input = NSAppleEventDescriptor(
                eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID))
            input.setParam(NSAppleEventDescriptor(string: url), forKeyword: keyDirectObject)
            return input
        }
        let docs = NSDocumentController.shared
        let count = docs.documents.count
        let raw = address(file, "2", "6")
        let reply = NSAppleEventDescriptor.list()
        delegate.handleOpenTextURL(event(raw), reply: reply)
        let doc = try requireValue(
            docs.document(for: file) as? TextDocument, "URL opens exactly the encoded local path")
        defer { doc.close() }
        doc.editor.configureTabWidth(4, useTabs: false)
        let again = try TextOpenRequest(raw).open()
        check(
            again === doc && docs.documents.count == count + 1 && !doc.isDocumentEdited
                && doc.editor.statusInfo.line == 2 && doc.editor.statusInfo.column == 6,
            "one-based line and tab-expanded column reuse the same native document")
        try checkSourceCopy(doc, disk: disk)
        let end = try TextOpenRequest(address(file, "1000", "99999")).open()
        check(end === doc && doc.editor.selectionCaret == disk.count, "coordinates past EOF clamp to last line end")
        doc.editor.replaceSelection(" unsaved")
        let changed = doc.editor.checkedUTF8Data
        _ = try TextOpenRequest(address(file, "1", "1")).open()
        check(
            try doc.editor.checkedUTF8Data == changed && doc.isDocumentEdited && doc.editor.selectionCaret == 0
                && Data(contentsOf: file) == disk,
            "reopening navigates without reloading or saving an existing dirty original")
        let retained = docs.documents.count
        for invalid in [
            "texttank://run?path=/owned", "texttank://open?path=relative", "texttank://open?path=/a&path=/b",
            "texttank://open?path=//server/share", "texttank://open?path=/a&command=no",
            "texttank://open?path=/a&line=-1", "texttank://open?path=/a&column=0", "texttank://open?path=/a#x",
            "texttank://open?path=//%CC%81server/share", "texttank://open?path=/%2F%CC%81server/share",
            "texttank://open:?path=/a", "texttank://open?path=/a&line=1&%6cine=2", "texttank://open?path=/%FF",
            "texttank://open?path=/a%00b", "texttank://open?path=/a&line=999999999999999999999999999",
            "texttank://open?path=/" + String(repeating: "a", count: 16384),
            "texttank://user@open?path=/a", "texttank://open?path=%00", "https://open?path=/a"
        ] {
            rejects("invalid open request is refused") { _ = try TextOpenRequest(invalid) }
        }
        let bin = root.appendingPathComponent("binary.txt")
        try Data([0, 1, 2, 3]).write(to: bin)
        let alias = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        for invalid in [root, bin, alias, root.appendingPathComponent("missing.txt")] {
            rejects("nonregular, missing or binary URL cannot register a document") {
                _ = try TextOpenRequest(address(invalid, nil, nil)).open()
            }
        }
        check(
            docs.documents.count == retained && doc.editor.checkedUTF8Data == changed,
            "rejections preserve the document registry and dirty text")
        let valid16 = root.appendingPathComponent("utf16.txt")
        try FileCodec.encode("wide雪", format: FileFormat(encoding: .utf16LE, bom: true)).write(to: valid16)
        let utf16 = try TextOpenRequest(address(valid16, nil, nil)).open()
        defer { utf16.close() }
        check(utf16.editor.text == "wide雪", "BOM-marked UTF-16 remains eligible text")
    }

}

/// Only the worker's opened URL crosses this test's file-presenter wait. No UI or callback
/// enters the lock; all mutable state is private and displaced values release after unlock.
private final class FileURLObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?
    func set(_ next: URL?) {
        lock.lock()
        let displaced = stored
        stored = next
        lock.unlock()
        withExtendedLifetime(displaced) {}
    }
    var value: URL? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

extension DocumentChecks {
    @MainActor private static func quotationChecks(_ documents: TextDocumentController) throws {
        let board = NSPasteboard(name: .init("org.texttank.tests.quotation." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let original = DocumentFactory.makeUntitled()
        defer { original.close() }
        _ = original.editor.replaceSelection("Private text")
        let parent = try requireValue(original.presentation?.hostWindow, "006 parent")
        parent.makeFirstResponder(original.editor.rotorTextView)
        let focus = parent.firstResponder, revision = original.editor.revision
        let before = documents.documents.count
        var allowed = true
        var created: [TextDocument] = []
        defer { for doc in created { doc.close() } }
        let service = TextServices(
            newDocument: { input in
                created.append(DocumentFactory.makeUntitled(populate: { $0.editor.text = input }))
            }, permitsQuotation: { allowed })
        func invoke() -> NSString? {
            var error: NSString?
            service.captureTextTankQuotation(board, userData: nil, error: &error)
            return error
        }
        let quote = "Café e\u{301}\r\nשלום 👩🏽‍💻\t\n"
        let url = "https://example.org/p?x=%2b&UtM_source=one&x=+&fbclid=two#s"
        let trimmed = "https://example.org/p?x=%2b&x=+#s"
        func item(_ text: String) -> NSPasteboardItem {
            let value = NSPasteboardItem()
            value.setString(text, forType: .string)
            return value
        }
        func supply(_ items: [NSPasteboardItem]) throws {
            board.clearContents()
            try require(board.writeObjects(items), "006 supply")
        }
        try supply([item(quote), item("wrong source")])
        check(invoke() != nil && service.quotation == nil, "006 mixed items refused")
        let bad = NSPasteboardItem()
        bad.setData(Data([0xff]), forType: .string)
        try supply([bad])
        check(invoke() != nil, "006 malformed UTF-8 refused")
        for value in [" ", "a\0b", String(repeating: "x", count: 32769)] {
            try supply([item(value)])
            check(invoke() != nil, "006 invalid or oversize selection refused")
        }
        let hidden = item(quote)
        hidden.setString("A\u{202e}B", forType: .init("public.url-name"))
        try supply([hidden])
        check(invoke() != nil, "006 hidden direction override refused")
        try supply([item(String(repeating: "x", count: 32768))])
        let start = Date()
        for _ in 0..<20 { _ = try Quotation(board) }
        print("TIMING 006 twenty 32 KiB invocation reads ms", Date().timeIntervalSince(start) * 1000)
        try supply([item(quote)])
        allowed = false
        check(invoke() != nil && service.quotation == nil, "006 launch or Quit review guard")
        allowed = true
        try require(invoke() == nil, "006 plain selection")
        let blank = try requireValue(service.quotation, "006 plain review")
        defer { blank.form.close() }
        check(blank.attribution.string.isEmpty && !blank.tracking.isEnabled, "006 no invented metadata")
        check(invoke() != nil && service.quotation === blank, "006 no overlapping requests")
        let panel = blank.form.window
        func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false, keyCode: code), "006 key")
        }
        check((panel.firstResponder as? NSTextView)?.identifier?.rawValue == "quotation.passage", "006 initial focus")
        panel.sendEvent(try key(48, "\t"))
        check(blank.titleField.currentEditor() === panel.firstResponder, "006 Tab to title")
        panel.sendEvent(try key(48, "\t", .shift))
        check((panel.firstResponder as? NSTextView)?.identifier?.rawValue == "quotation.passage", "006 reverse Tab")
        let escape = try key(53, "\u{1b}")
        try require(panel.performKeyEquivalent(with: escape), "006 Escape")
        try require(
            spinUntil("006 close") { parent.attachedSheet == nil && parent.firstResponder === focus },
            "006 focus restored")
        check(created.isEmpty && documents.documents.count == before, "006 cancellation creates nothing")
        check(
            Quotation.removingTracking(from: url) == trimmed, "006 preserve duplicate fields, plus and percent escapes")
        check(
            Quotation.removingTracking(from: "https://x.org/?gclid=t#q?x") == "https://x.org/#q?x",
            "006 preserve fragment")
        check(
            Quotation.removingTracking(from: "https://x.org/?utm_source=a&&keep&gclid=1&") == "https://x.org/?&keep&",
            "006 preserve empty fields")
        let attributed = item(quote)
        attributed.setString("Étude", forType: .init("public.url-name"))
        attributed.setString("2026-12-16", forType: .init("app.texttank.source-date"))
        attributed.setString(url, forType: .URL)
        try supply([attributed])
        let generation = board.changeCount
        try require(invoke() == nil, "006 attributed selection")
        let review = try requireValue(service.quotation, "006 review")
        defer { review.form.close() }
        let window = review.form.window
        let root = try requireValue(window.contentView, "006 body")
        let button = try requireValue(
            descendants(root).first { $0.identifier?.rawValue == "quotation.create" } as? NSButton, "006 create")
        window.setContentSize(window.contentMinSize)
        root.layoutSubtreeIfNeeded()
        check(
            !button.visibleRect.isEmpty && button.keyEquivalent.isEmpty
                && review.attribution.accessibilityLabel()?.isEmpty == false
                && review.sourceField.accessibilityLabel()?.isEmpty == false,
            "006 minimum review and accessible controls")
        check(
            review.attribution.string == "Étude\n2026-12-16\n" + url && review.tracking.state == .off,
            "006 original URL by default")
        review.tracking.performClick(nil)
        check(
            review.sourceField.stringValue == url && review.attribution.string.hasSuffix(trimmed),
            "006 compare original and cleaned link")
        try recordReviewAppearances(window, as: "006-quotation")
        func edit(_ field: NSTextField, _ value: String) {
            field.stringValue = value
            review.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        edit(review.sourceField, "https://user:pass@example.org/")
        review.submit()
        check(
            created.isEmpty && !review.form.validation.isHidden && review.tracking.state == .off,
            "006 credentials refused and link edit resets removal")
        _ = window.makeFirstResponder(review.attribution)
        edit(review.sourceField, url)
        review.tracking.performClick(nil)
        review.titleField.stringValue = "Unreviewed"
        review.submit()
        check(created.isEmpty && !review.form.validation.isHidden, "006 stale preview cannot publish changed fields")
        edit(review.titleField, "Revised")
        allowed = false
        review.submit()
        check(created.isEmpty && review.form.acceptsActions, "006 Quit preflight blocks pending creation")
        allowed = true
        check(board.changeCount == generation && created.isEmpty, "006 no invocation write or automatic creation")
        try supply([item("late input")])
        button.performClick(nil)
        review.submit()
        let draft = try requireValue(created.first, "006 resulting document")
        let expected = "“" + quote + "”\n\nRevised\n2026-12-16\n" + trimmed
        check(
            created.count == 1 && draft.isEditedUntitled && draft.recoveryID != original.recoveryID,
            "006 exactly one independent edited tab")
        check(
            draft.editor.checkedUTF8Data == Data(expected.utf8),
            "006 exact reviewed Unicode and mixed line endings from captured item")
        try require(draft.holdForQuit(), "006 recovery hold")
        defer { draft.releaseQuitHold() }
        let recovered = try TextDocument.recovery.load(id: draft.recoveryID)
        check(recovered.text.utf8.elementsEqual(expected.utf8), "006 exact recoverable quotation")
        check(
            original.editor.revision == revision && original.editor.text == "Private text",
            "006 previous document unchanged")
        original.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(original.editor.byteLength == 0, "006 previous Undo intact")
    }
}
