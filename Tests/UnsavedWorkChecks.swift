// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// DS-D9: unsaved untitled text survives a quit. Every quit here goes through the application
/// delegate's own terminate path with the two AppKit calls observed, so no review is presented.
@MainActor enum UnsavedWorkChecks {
    private static func required<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
    private struct Place: Equatable {
        let name: String, group: GroupSlot, pinned: Bool, anchor: Int, caret: Int
    }
    /// Tab order, group, pin state and selection, with each tab named by what it shows.
    private static func places(_ host: WorkspaceWindowController, _ names: [UUID: String]) -> [Place] {
        let files = Dictionary(
            uniqueKeysWithValues: host.presentations.compactMap { $0.document as? TextDocument }.map {
                ($0.recoveryID, $0.fileURL?.lastPathComponent)
            })
        return host.captureSessionLayout().groups.flatMap { group in
            group.tabs.map { tab in
                let id = tab.documentID.rawValue
                return Place(
                    name: names[id] ?? (files[id] ?? nil) ?? "?", group: group.slot, pinned: tab.isPinned,
                    anchor: tab.anchorByte, caret: tab.caretByte)
            }
        }
    }
    static func untitledSurvivesQuit(app: NSApplication, controller: TextDocumentController) throws {
        precondition(!AppStorage.permitsLegacyDefaults && controller.documents.isEmpty)
        let root = AppStorage.supportDirectory, metadata = AppStorage.url(.lastSession)
        let store = TextDocument.recovery
        @MainActor func delegate() -> AppDelegate {
            let d = AppDelegate()
            d.installEditorServices()
            d.buildMenus()
            return d
        }
        func inventory(_ ids: [UUID]) throws -> RecoveryInventory {
            RecoveryInventory(headers: try store.scanHeaders().headers.filter { ids.contains($0.id) }, issues: [])
        }
        func document(_ id: UUID) -> TextDocument? {
            controller.documents.compactMap { $0 as? TextDocument }.first { $0.recoveryID == id }
        }
        func quiet(_ host: WorkspaceWindowController) -> Bool {
            NSApp.modalWindow == nil && host.window?.attachedSheet == nil
        }
        let first = delegate()
        first.restoreLaunchDocuments(review: { _ in }, report: { _ in check(false, "V9 initial launch notice") })
        controller.documents.forEach { $0.close() }
        let host = first.workspaceWindow
        let fileURL = root.appendingPathComponent("kept-file.txt")
        try Data("file body\nsecond\n".utf8).write(to: fileURL)

        let one = DocumentFactory.makeUntitled()
        _ = one.editor.replaceSelection("alpha KIWI\r\nsecond line café 🥝\r\n")
        one.editor.setLineEndingMode(.crlf)
        try one.convertEncoding(to: "utf16LE")
        try require(one.applyLanguage("swift", using: first.languages), "V9 fixture: a language is chosen")
        let file = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(fileURL), from: fileURL)
        let two = DocumentFactory.makeUntitled()
        _ = two.editor.replaceSelection("beta PLUM")
        let pinned = try required(one.presentation?.tabID)
        host.activate(try required(one.presentation))
        host.setPinnedTabs([pinned], target: pinned, pinned: true)
        _ = one.editor.setSelectionAnchor(3, caret: 7)
        _ = two.editor.setSelectionAnchor(5, caret: 1)
        host.activate(try required(two.presentation))
        let ids = [one.recoveryID, two.recoveryID], names = [ids[0]: "one", ids[1]: "two"]
        let before = places(host, names)
        let bytes = [try required(one.editor.checkedUTF8Data), try required(two.editor.checkedUTF8Data)]
        try require(
            before.map(\.name).sorted() == ["kept-file.txt", "one", "two"] && before.first?.pinned == true
                && before.first?.name == "one",
            "V9 fixture: a pinned untitled tab, a file and a second untitled tab")
        check(
            one.isDocumentEdited && two.isDocumentEdited && !one.isHeldForQuit && !file.isDocumentEdited,
            "V9 outside a quit an untitled document is edited as ever, so closing its tab still asks")

        var requests = 0, replies = [Bool]()
        first.requestUnsavedReview = { _ in requests += 1 }
        first.replyToTerminate = { replies.append($0) }
        check(
            first.applicationShouldTerminate(app) == .terminateNow && requests == 0 && replies.isEmpty
                && controller.documents.isEmpty,
            "V9 quitting with unsaved untitled text presents no review and terminates at once")
        let saved = try required(LastSessionLayout.read(metadata))
        check(
            saved.version == 2 && saved.files.map(\.url.lastPathComponent) == ["kept-file.txt"]
                && Set(saved.untitled?.map(\.id.rawValue) ?? []) == Set(ids)
                && saved.untitled?.first { $0.id.rawValue == ids[0] }?.language == "swift"
                && saved.untitled?.first { $0.id.rawValue == ids[0] }?.lineEnding == "CRLF"
                && saved.untitled?.first { $0.id.rawValue == ids[1] }?.language == nil
                && saved.untitled?.first { $0.id.rawValue == ids[1] }?.lineEnding == "LF",
            "V9 the committed session names both untitled documents with language and line ending")
        check(
            !String(decoding: try Data(contentsOf: metadata), as: UTF8.self).contains("KIWI"),
            "V9 the session file holds no document text")
        let copies = try ids.map { try store.load(id: $0) }
        check(
            zip(copies, bytes).allSatisfy { Data($0.text.utf8) == $1 }
                && copies[0].format == FileFormat(encoding: .utf16LE, bom: true) && copies[0].originalURL == nil,
            "V9 each untitled document's exact text and encoding are its recovery copy after the quit")

        // Relaunch.
        let second = delegate()
        var liveAtReview = Set<UUID>()
        second.restoreLaunchDocuments(
            recovery: try inventory(ids),
            review: { _ in
                liveAtReview = Set(controller.documents.compactMap { ($0 as? TextDocument)?.recoveryID })
            }, report: { _ in check(false, "V9 unexpected session notice at relaunch") })
        let r1 = try requireValue(document(ids[0]), "V9 first untitled document reopened")
        let r2 = try requireValue(document(ids[1]), "V9 second untitled document reopened")
        let rf = try requireValue(
            controller.documents.compactMap { $0 as? TextDocument }.first { $0.fileURL != nil },
            "V9 the file reopened")
        check(
            controller.documents.count == 3 && liveAtReview.isSuperset(of: ids) && quiet(second.workspaceWindow),
            "V9 relaunch reopens the untitled documents before the recovery review, with no question")
        check(
            r1.editor.checkedUTF8Data == bytes[0] && r2.editor.checkedUTF8Data == bytes[1],
            "V9 relaunch restores each untitled document's exact text")
        check(
            r1.fileURL == nil && r2.fileURL == nil && r1.isDocumentEdited && r2.isDocumentEdited
                && r1.recoveredOrigin == nil && r1.displayName.hasPrefix("Untitled"),
            "V9 restored documents are still untitled and still marked edited")
        check(
            r1.format == FileFormat(encoding: .utf16LE, bom: true) && r1.editor.statusInfo.eol == .crlf
                && r1.languageIdentifier == "swift" && r2.format == FileFormat(encoding: .utf8, bom: false)
                && r2.editor.statusInfo.eol == .lf && r2.languageIdentifier == LanguageProfile.plainTextID,
            "V9 relaunch restores encoding, line endings and language")
        check(
            places(second.workspaceWindow, names) == before,
            "V9 relaunch restores tab order, group, pin state, caret and selection")
        check(
            second.workspaceWindow.active?.document === r2, "V9 relaunch returns to the tab that was active")
        check(
            second.workspaceWindow.lastTabMessage == AppDelegate.restoredUntitledNotice(2)
                && AppDelegate.restoredUntitledNotice(2).contains("2 untitled documents")
                && AppDelegate.restoredUntitledNotice(1).contains("1 untitled document "),
            "V9 a status message, not an alert, says that unsaved text was restored")
        r1.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            r1.editor.checkedUTF8Data == bytes[0],
            "V9 limitation: a recovery copy holds no Undo history, so Undo has nothing to undo after relaunch")
        check(
            try store.load(id: ids[0]).revision > copies[0].revision,
            "V9 a reopened document's later copies supersede the one that was kept")

        // A copy that cannot be written and verified falls back to the review for that document.
        second.requestUnsavedReview = { _ in requests += 1 }
        second.replyToTerminate = { replies.append($0) }
        r1.dependencies.beforeQuitHold = { throw POSIXError(.EIO) }
        _ = r2.editor.replaceSelection(" more")
        let grown = try required(r2.editor.checkedUTF8Data)
        check(
            second.applicationShouldTerminate(app) == .terminateLater, "V9 a failed flush defers the quit to the review"
        )
        guard spinUntil("V9 the review request after a failed flush", { requests == 1 }) else { return }
        check(
            r1.isDocumentEdited && !r1.isHeldForQuit && r1.lastRecoveryError != nil && r2.isHeldForQuit
                && !r2.isDocumentEdited && controller.documents.filter(\.isDocumentEdited).count == 1,
            "V9 the review asks about exactly the document whose copy failed")
        check(
            r2.currentSaveStateStatus.hasPrefix("Edited"),
            "V9 a held document's status still says Edited while the review is open")
        second.reviewed(controller, didReviewAll: false, contextInfo: nil)
        check(
            replies == [false] && controller.documents.count == 3 && r1.isDocumentEdited && r2.isDocumentEdited
                && !r2.isHeldForQuit && r2.editor.checkedUTF8Data == grown,
            "V9 cancelling that review leaves every document open and edited")

        // A file whose draft cannot be kept still gets its own review.
        r1.dependencies.beforeQuitHold = nil
        rf.dependencies.beforeQuitHold = { throw POSIXError(.ENOSPC) }
        _ = rf.editor.replaceSelection("DIRTY ")
        let fileCopy = rf.recoveryID
        check(
            second.applicationShouldTerminate(app) == .terminateLater,
            "V9 an edited file still defers the quit to the review")
        guard spinUntil("V9 the review request for an edited file", { requests == 2 }) else { return }
        check(
            rf.isDocumentEdited && r1.isHeldForQuit && r2.isHeldForQuit
                && controller.documents.filter(\.isDocumentEdited).map { $0 as? TextDocument } == [rf],
            "V9 the review covers the edited file only")
        // Fix round 1, finding 1. AppKit's review closes a held document as clean while the file's
        // review can still be cancelled. That close is only noted.
        let placed = places(second.workspaceWindow, names), revisionBefore = r1.editor.revision
        r1.close()
        check(
            r1.isOpen && r1.quitCloseDeferred && !controller.documents.contains(r1)
                && second.workspaceWindow.presentations.contains { $0.document === r1 }
                && places(second.workspaceWindow, names) == placed,
            "quit fix 1: a close during a quit that can still be cancelled leaves the held tab where it is")
        second.reviewed(controller, didReviewAll: false, contextInfo: nil)
        check(
            replies == [false, false] && controller.documents.contains(r1) && controller.documents.count == 3
                && r1.isDocumentEdited && !r1.isHeldForQuit && !r1.quitCloseDeferred
                && r1.editor.checkedUTF8Data == bytes[0] && r1.editor.revision == revisionBefore
                && places(second.workspaceWindow, names) == placed,
            "quit fix 1: the cancelled quit leaves that document open, registered and edited, with nothing changed")
        check(
            second.applicationShouldTerminate(app) == .terminateLater,
            "quit fix 1: fixture: the quit is asked for again")
        guard spinUntil("quit fix 1: the second review request", { requests == 3 }) else { return }
        r1.close()
        check(r1.isOpen && r1.isHeldForQuit, "quit fix 1: the held document is still open until the quit is certain")
        // The native review closes a file after the person chooses Don't Save.
        rf.close()
        second.reviewed(controller, didReviewAll: true, contextInfo: nil)
        let afterReview = try required(LastSessionLayout.read(metadata))
        check(!r1.isOpen, "quit fix 1: once the quit is certain the noted close is carried out")
        check(
            replies == [false, false, true] && controller.documents.isEmpty && afterReview.untitled?.count == 2
                && afterReview.files.count == 1,
            "V9 the reviewed quit keeps both untitled documents in the session")
        check(
            try Data(store.load(id: ids[1]).text.utf8) == grown
                && Data(contentsOf: fileURL) == Data("file body\nsecond\n".utf8)
                && (try? store.load(id: fileCopy)) == nil,
            "V9 the kept copy is the latest text; the file is unchanged and its discarded draft is gone")

        // The setting off: exactly the earlier behaviour.
        let third = delegate()
        var options = third.settings.value
        check(options.keepsUntitledOnQuit, "V9 the setting is on unless it is stored off")
        options.keepUntitledOnQuit = false
        _ = try third.settings.save(options)
        var offered = Set<UUID>()
        third.restoreLaunchDocuments(
            recovery: try inventory(ids),
            review: { _ in
                offered = Set(ids).subtracting(controller.documents.compactMap { ($0 as? TextDocument)?.recoveryID })
            }, report: { _ in check(false, "V9 unexpected notice with the setting off") })
        check(
            controller.documents.count == 1 && controller.documents[0].fileURL != nil && offered == Set(ids)
                && third.workspaceWindow.lastTabMessage != AppDelegate.restoredUntitledNotice(2),
            "V9 off: untitled copies are not reopened silently; they are left for the Recover question")
        let asked = DocumentFactory.makeUntitled()
        _ = asked.editor.replaceSelection("ask about me")
        asked.flushRecovery()
        let askedID = asked.recoveryID
        third.requestUnsavedReview = { _ in requests += 1 }
        third.replyToTerminate = { replies.append($0) }
        check(
            third.applicationShouldTerminate(app) == .terminateLater,
            "V9 off: an edited untitled document defers the quit")
        guard spinUntil("V9 off: the review request", { requests == 4 }) else { return }
        check(asked.isDocumentEdited && !asked.isHeldForQuit, "V9 off: the review asks about the untitled document")
        third.reviewed(controller, didReviewAll: true, contextInfo: nil)
        let offSession = try required(LastSessionLayout.read(metadata))
        check(
            controller.documents.isEmpty && offSession.version == 1 && offSession.untitled == nil
                && (try? store.load(id: askedID)) == nil,
            "V9 off: the discarded untitled document's copy is deleted and the session lists files only")
        check(
            try ids.map { try store.load(id: $0).text.utf8.count } == [bytes[0].count, grown.count],
            "V9 off: copies kept by an earlier quit are not touched")

        // On again. No session names the two copies now, as after a crash: they still reopen.
        options.keepUntitledOnQuit = nil
        _ = try third.settings.save(options)
        let fourth = delegate()
        fourth.restoreLaunchDocuments(
            recovery: try inventory(ids), review: { _ in },
            report: { _ in check(false, "V9 unexpected notice after a crash-style launch") })
        let c1 = try requireValue(document(ids[0]), "V9 crash-style launch reopened the first copy")
        let c2 = try requireValue(document(ids[1]), "V9 crash-style launch reopened the second copy")
        check(
            controller.documents.count == 3 && c1.editor.checkedUTF8Data == bytes[0]
                && c2.editor.checkedUTF8Data == grown && c1.isDocumentEdited && c2.isDocumentEdited
                && c1.fileURL == nil && quiet(fourth.workspaceWindow)
                && fourth.workspaceWindow.lastTabMessage == AppDelegate.restoredUntitledNotice(2),
            "V9 untitled copies that no session names reopen silently, with the same notice")
        check(
            places(fourth.workspaceWindow, names).map(\.name) == ["kept-file.txt", "one", "two"],
            "V9 they open as tabs after the session's own, oldest copy first")

        // Bounds: a document beyond them is asked about, never dropped.
        fourth.requestUnsavedReview = { _ in requests += 1 }
        fourth.replyToTerminate = { replies.append($0) }
        fourth.keptUntitledLimits.count = 1
        check(fourth.applicationShouldTerminate(app) == .terminateLater, "V9 over the count bound the quit is reviewed")
        guard spinUntil("V9 the review request over the count bound", { requests == 5 }) else { return }
        check(
            c1.isHeldForQuit && !c2.isHeldForQuit && c2.isDocumentEdited,
            "V9 the count bound keeps the first tab and asks about the next")
        fourth.reviewed(controller, didReviewAll: false, contextInfo: nil)
        fourth.keptUntitledLimits = (count: 256, bytes: bytes[0].count + grown.count - 1)
        check(fourth.applicationShouldTerminate(app) == .terminateLater, "V9 over the size bound the quit is reviewed")
        guard spinUntil("V9 the review request over the size bound", { requests == 6 }) else { return }
        check(
            c1.isHeldForQuit && !c2.isHeldForQuit && c2.isDocumentEdited && c2.editor.checkedUTF8Data == grown,
            "V9 the size bound asks about the document that does not fit and keeps its text")
        fourth.reviewed(controller, didReviewAll: false, contextInfo: nil)
        fourth.keptUntitledLimits = (
            count: SizePolicy.standard.keptUntitledCount, bytes: SizePolicy.standard.keptUntitledTotal
        )

        let extra = DocumentFactory.makeUntitled()
        _ = extra.editor.replaceSelection("about to be saved under a name")
        let extraID = extra.recoveryID
        // Text typed while the review is open is written again before anything closes.
        let reviewFile = try required(rfEdit(controller))
        reviewFile.dependencies.beforeQuitHold = { throw POSIXError(.ENOSPC) }
        _ = reviewFile.editor.replaceSelection("X")
        check(fourth.applicationShouldTerminate(app) == .terminateLater, "V9 fixture: a review is open")
        guard spinUntil("V9 the review request before a late edit", { requests == 7 }) else { return }
        _ = c2.editor.replaceSelection(" late")
        let late = try required(c2.editor.checkedUTF8Data)
        // Fix round 1, finding 5: a held document that is saved under a name before it closes is
        // a file. Its recovery copy must not bring it back as a second, untitled tab.
        let named = try requireValue(document(extraID), "quit fix 5: fixture: the third untitled document")
        check(
            named.isHeldForQuit && (try? store.load(id: extraID)) != nil,
            "quit fix 5: fixture: it is held, with a verified copy")
        let destination = root.appendingPathComponent("became-a-file.txt")
        var completed = false, saveError: Error?
        named.save(to: destination, ofType: TextDocument.plainTextType, for: .saveAsOperation) {
            saveError = $0
            completed = true
        }
        try require(
            spinUntil("Save As finishes during review", { completed }) && saveError == nil,
            "The held document was saved under its new name before quitting")
        reviewFile.close()
        fourth.reviewed(controller, didReviewAll: true, contextInfo: nil)
        let afterNaming = try required(LastSessionLayout.read(metadata))
        check(
            (try? store.load(id: extraID)) == nil && Set(afterNaming.untitled?.map(\.id.rawValue) ?? []) == Set(ids)
                && afterNaming.files.contains { $0.url.lastPathComponent == "became-a-file.txt" },
            "quit fix 5: a held document that became a file leaves no recovery copy and is not named as untitled")
        check(
            try controller.documents.isEmpty && Data(store.load(id: ids[1]).text.utf8) == late,
            "V9 an edit made during the review is in the kept copy")

        // A kept copy that can no longer be read is left for the Recover question.
        let body = try required(
            FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil).first {
                $0.lastPathComponent.hasPrefix(ids[1].uuidString + ".") && $0.pathExtension == "utf8"
            })
        var damaged = try Data(contentsOf: body)
        damaged[0] ^= 0x01
        try damaged.write(to: body)
        let fifth = delegate()
        var unopened = Set<UUID>()
        fifth.restoreLaunchDocuments(
            recovery: try inventory(ids),
            review: { _ in
                unopened = Set(ids).subtracting(controller.documents.compactMap { ($0 as? TextDocument)?.recoveryID })
            }, report: { _ in })
        check(
            document(ids[0])?.editor.checkedUTF8Data == bytes[0] && unopened == [ids[1]]
                && FileManager.default.fileExists(atPath: body.path)
                && fifth.workspaceWindow.lastTabMessage == AppDelegate.restoredUntitledNotice(1),
            "V9 a damaged copy is not opened and not deleted; the readable one is restored")
        fifth.closeAllForTermination()
        for file in try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        where ids.contains(where: { file.lastPathComponent.hasPrefix($0.uuidString) }) {
            try FileManager.default.removeItem(at: file)
        }
        try? FileManager.default.removeItem(at: metadata)
        // Fix round 2. AppKit's own review was accepted, so the held document's close is noted
        // and it has left the list of open documents. Its text then changes, and the second
        // hold cannot write the newer copy. The quit is refused; the earlier copy is still there.
        let sixth = delegate()
        let keep = DocumentFactory.makeUntitled()
        _ = keep.editor.replaceSelection("first text")
        let keepID = keep.recoveryID
        controller.willReviewOpenDocuments?()
        try require(keep.isHeldForQuit, "R2 fixture: the review's start held the untitled document")
        keep.close()
        controller.didReviewOpenDocuments?(true)
        try require(
            keep.quitCloseDeferred && !controller.documents.contains(keep),
            "R2 fixture: the accepted review left the close noted")
        _ = keep.editor.replaceSelection(" changed")
        keep.dependencies.beforeQuitHold = { throw POSIXError(.ENOSPC) }
        let refused = sixth.applicationShouldTerminate(app)
        check(
            refused == .terminateCancel && keep.isOpen && controller.documents.contains(keep),
            "R2 a newer copy that cannot be verified refuses the quit and leaves the document open")
        check(
            try store.load(id: keepID).text == "first text" && keep.editor.text == "first text changed"
                && keep.isDocumentEdited && !keep.isHeldForQuit && !keep.quitCloseDeferred
                && sixth.workspaceWindow.lastTabMessage == AppDelegate.unkeptTextNotice,
            "R2 the earlier verified copy still exists, the newer text is in the open tab, and the status line says why"
        )
        keep.dependencies.beforeQuitHold = nil
        check(
            try sixth.applicationShouldTerminate(app) == .terminateNow && !keep.isOpen
                && store.load(id: keepID).text == "first text changed",
            "R2 once the copy can be written the same quit goes ahead and keeps the newer text")
        for file in try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(keepID.uuidString) { try FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: metadata)

        // A file whose close is only noted is still found when it is opened again.
        let seventh = delegate()
        let again = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(fileURL), from: fileURL)
        // AppKit's own close-all, as at quit: nothing is edited, so nothing is asked, and the
        // clean file's close is noted.
        controller.closeAllDocuments(withDelegate: NSApp, didCloseAllSelector: nil, contextInfo: nil)
        try require(
            again.isOpen && again.quitCloseDeferred && !controller.documents.contains(again),
            "R2 fixture: a file's close is noted by a quit review")
        var link = URLComponents()
        link.scheme = "texttank"
        link.host = "open"
        link.queryItems = [URLQueryItem(name: "path", value: fileURL.path)]
        let tabs = seventh.workspaceWindow.presentations.count
        let reopened = try TextOpenRequest(try required(link.string)).open()
        check(
            controller.document(for: fileURL) === again && reopened === again
                && seventh.workspaceWindow.presentations.count == tabs && !controller.documents.contains(again),
            "R2 opening a noted file again selects its tab instead of making a second document")
        seventh.closeAllForTermination()
        check(!again.isOpen && !controller.isReviewingOpenDocuments, "R2 the certain quit carries the noted close out")

        // Fix round 3. A review reports "all reviewed" although the holds were released while it
        // ran. An edited untitled document is never closed unkept on that word: the holds are
        // taken again, and when that fails the quit is refused.
        let eighth = delegate()
        let heldLate = DocumentFactory.makeUntitled()
        _ = heldLate.editor.replaceSelection("late text")
        let lateID = heldLate.recoveryID
        let dirty = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(fileURL), from: fileURL)
        dirty.dependencies.beforeQuitHold = { throw POSIXError(.ENOSPC) }
        _ = dirty.editor.replaceSelection("DIRTY ")
        eighth.requestUnsavedReview = { _ in requests += 1 }
        eighth.replyToTerminate = { replies.append($0) }
        let askedBefore = requests
        check(
            eighth.applicationShouldTerminate(app) == .terminateLater, "R3 fixture: the delegate's review is requested")
        guard spinUntil("R3 the review request", { requests == askedBefore + 1 }) else { return }
        try require(heldLate.isHeldForQuit, "R3 fixture: the untitled document is held with a verified copy")
        controller.didReviewOpenDocuments?(false)
        try require(
            !heldLate.isHeldForQuit && heldLate.isDocumentEdited,
            "R3 fixture: the holds were released during the review")
        heldLate.dependencies.beforeQuitHold = { throw POSIXError(.EIO) }
        eighth.reviewed(controller, didReviewAll: true, contextInfo: nil)
        check(
            replies.last == false && heldLate.isOpen && dirty.isOpen && controller.documents.contains(heldLate)
                && controller.documents.contains(dirty) && heldLate.isDocumentEdited && dirty.isDocumentEdited,
            "R3 a late accepted review does not close an edited untitled document that is not kept: the quit is refused"
        )
        check(
            try store.load(id: lateID).text == "late text" && heldLate.editor.text == "late text"
                && eighth.workspaceWindow.lastTabMessage == AppDelegate.unkeptTextNotice,
            "R3 its recovery copy is intact and the status line says why")

        // A held, noted document that grows past a bound before the second hold.
        heldLate.dependencies.beforeQuitHold = nil
        dirty.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        try require(!dirty.isDocumentEdited, "R3 fixture: the file is clean again")
        controller.willReviewOpenDocuments?()
        try require(heldLate.isHeldForQuit, "R3 fixture: the review's start held the untitled document")
        heldLate.close()
        controller.didReviewOpenDocuments?(true)
        _ = heldLate.editor.replaceSelection(" and more")
        eighth.keptUntitledLimits.bytes = heldLate.editor.byteLength - 1
        check(
            eighth.applicationShouldTerminate(app) == .terminateCancel && heldLate.isOpen
                && controller.documents.contains(heldLate) && heldLate.isDocumentEdited && !heldLate.isHeldForQuit,
            "R3 a held document that outgrew a bound before the second hold refuses the quit and stays open")
        check(
            try store.load(id: lateID).text == "late text" && heldLate.editor.text == "late text and more",
            "R3 its earlier verified copy is still on disk")
        eighth.keptUntitledLimits.bytes = SizePolicy.standard.keptUntitledTotal
        check(
            try eighth.applicationShouldTerminate(app) == .terminateNow && controller.documents.isEmpty
                && store.load(id: lateID).text == "late text and more",
            "R3 within the bounds again the quit goes ahead and keeps the newer text")
        for file in try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(lateID.uuidString) { try FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: metadata)
        withExtendedLifetime([first, second, third, fourth, fifth, sixth, seventh, eighth]) {}
    }
    static func namedFileSurvivesQuit(app: NSApplication, controller: TextDocumentController) throws {
        let url = AppStorage.supportDirectory.appendingPathComponent("saved-notes.txt")
        let original = Data("on disk\r\n".utf8)
        try original.write(to: url)
        let delegate = AppDelegate()
        delegate.installEditorServices()
        delegate.restoreLaunchDocuments(createUntitledIfEmpty: false, review: { _ in }, report: { _ in })
        let document = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
        let scratch = DocumentFactory.makeUntitled()
        _ = scratch.editor.replaceSelection("untitled draft")
        _ = document.editor.replaceSelection("café 🌺 ")
        let expected = try required(document.editor.checkedUTF8Data)
        let ids = [document.recoveryID, scratch.recoveryID]
        delegate.requestUnsavedReview = { _ in }
        defer { controller.documents.forEach { $0.close() } }
        let response = delegate.applicationShouldTerminate(app)
        try require(
            response == .terminateNow,
            "Item 19 one switch keeps verified named and untitled edits together on ordinary Quit")
        check(controller.documents.isEmpty, "Item 19 both tabs close after their copies are verified")
        let store = TextDocument.recovery
        let saved = try store.load(id: ids[0])
        check(
            Data(saved.text.utf8) == expected && saved.originalURL != nil,
            "Item 19 named copy keeps exact text and original path")
        let reopened = AppDelegate()
        reopened.installEditorServices()
        let inventory = try store.scanHeaders()
        reopened.restoreLaunchDocuments(
            createUntitledIfEmpty: false, recovery: inventory, review: { _ in }, report: { _ in })
        let docs = controller.documents.compactMap { $0 as? TextDocument }
        let named = try requireValue(
            docs.first { $0.diskURL == TextDocument.canonicalDiskURL(url) }, "Item 19 original file reopened")
        check(
            named.isDocumentEdited && named.editor.checkedUTF8Data == expected,
            "Item 19 restored named tab has its original path, exact edits and unsaved indicator")
        check(
            docs.contains { $0.fileURL == nil && $0.editor.text == "untitled draft" && $0.isDocumentEdited },
            "Item 19 restored untitled tab remains unsaved")
        check(try Data(contentsOf: url) == original, "Item 19 quit and restore preserve every byte on disk")
    }
    static func refusesUnrecordedNamedDraft(app: NSApplication, controller: TextDocumentController) throws {
        let original = AppStorage.supportDirectory.appendingPathComponent("original.txt")
        let saved = Data("saved".utf8)
        try saved.write(to: original)
        let delegate = AppDelegate()
        delegate.installEditorServices()
        delegate.restoreLaunchDocuments(createUntitledIfEmpty: false, review: { _ in }, report: { _ in })
        let document = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(original), from: original)
        defer { controller.documents.forEach { $0.close() } }
        _ = document.editor.replaceSelection("unsaved ")
        let metadata = AppStorage.url(.lastSession)
        let otherWriter = Data("a different session".utf8)
        try otherWriter.write(to: metadata)
        let response = delegate.applicationShouldTerminate(app)
        let untouched = try Data(contentsOf: original), session = try Data(contentsOf: metadata)
        check(
            response == .terminateCancel && document.isDocumentEdited && !document.isHeldForQuit
                && document.editor.text == "unsaved saved" && controller.documents.contains(document)
                && untouched == saved && session == otherWriter,
            "Item 19 a session conflict refuses Quit, keeps all edits open and preserves both files")
    }

    static func interruptedHold(app: NSApplication, controller: TextDocumentController) throws {
        let original = AppStorage.supportDirectory.appendingPathComponent("held.txt")
        try Data("last saved".utf8).write(to: original)
        let delegate = AppDelegate()
        delegate.installEditorServices()
        delegate.restoreLaunchDocuments(createUntitledIfEmpty: false, review: { _ in }, report: { _ in })
        let document = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(original), from: original)
        defer { controller.documents.forEach { $0.close() } }
        _ = document.editor.replaceSelection("unsaved ")
        let store = TextDocument.recovery, id = document.recoveryID
        try require(document.holdForQuit(), "fixture: a named draft was verified before the review")
        let snapshot = try store.load(id: id)
        try store.remove(id: id, throughRevision: snapshot.revision)
        let response = delegate.applicationShouldTerminate(app)
        let recovered = try? store.load(id: id)
        let refused =
            response == .terminateCancel && controller.documents.contains(document)
            && document.isDocumentEdited && document.editor.text == snapshot.text
        check(
            refused || (response == .terminateNow && recovered?.text == snapshot.text && recovered?.id == id),
            "Item 19 losing a held copy during a review cannot silently close the only remaining text")
    }

    enum ChangedOriginal { case edited, missing, replaced }

    static func protectsChangedOriginal(
        _ change: ChangedOriginal, app: NSApplication,
        controller: TextDocumentController
    ) throws {
        let root = AppStorage.supportDirectory, url = root.appendingPathComponent("original.txt")
        let saved = Data("saved".utf8), external = Data("written by another application".utf8)
        try saved.write(to: url)
        let first = AppDelegate()
        first.installEditorServices()
        first.restoreLaunchDocuments(createUntitledIfEmpty: false, review: { _ in }, report: { _ in })
        let doc = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
        _ = doc.editor.replaceSelection("私の編集 ")
        let expected = try required(doc.editor.checkedUTF8Data), id = doc.recoveryID
        defer { controller.documents.forEach { $0.close() } }
        try require(
            first.applicationShouldTerminate(app) == .terminateNow, "Item 19 fixture stored the named edits before Quit"
        )
        switch change {
        case .edited: try external.write(to: url)
        case .missing: try FileManager.default.removeItem(at: url)
        case .replaced: try saved.write(to: url, options: .atomic)
        }
        let next = AppDelegate()
        next.installEditorServices()
        let store = TextDocument.recovery
        var availableToReview = false
        next.restoreLaunchDocuments(
            createUntitledIfEmpty: false, recovery: try store.scanHeaders(),
            review: { _ in
                let live = controller.documents.compactMap { ($0 as? TextDocument)?.recoveryID }
                availableToReview =
                    !live.contains(id) && (try? store.load(id: id)).map { Data($0.text.utf8) } == expected
            }, report: { _ in })
        check(
            availableToReview && !controller.documents.contains { $0.isDocumentEdited },
            "Item 19 original changed, replaced or missing: preserve the named draft for Recover")
        let current = try? Data(contentsOf: url)
        check(
            current == (change == .missing ? nil : change == .edited ? external : saved),
            "Item 19 original changed, replaced or missing: a relaunch never writes the source")
    }

    static func sharedSwitchOff(app: NSApplication, controller: TextDocumentController) throws {
        let url = AppStorage.supportDirectory.appendingPathComponent("review-me.txt")
        try Data("disk".utf8).write(to: url)
        let delegate = AppDelegate()
        delegate.installEditorServices()
        var settings = delegate.settings.value
        settings.keepUntitledOnQuit = false
        _ = try delegate.settings.save(settings)
        delegate.restoreLaunchDocuments(createUntitledIfEmpty: false, review: { _ in }, report: { _ in })
        let named = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url)
        let scratch = DocumentFactory.makeUntitled()
        _ = named.editor.replaceSelection("named ")
        _ = scratch.editor.replaceSelection("untitled ")
        defer { controller.documents.forEach { $0.close() } }
        var requested = false
        delegate.requestUnsavedReview = { _ in requested = true }
        delegate.replyToTerminate = { _ in }
        try require(
            delegate.applicationShouldTerminate(app) == .terminateLater && spinUntil("Item 19 review", { requested }),
            "Item 19 the one saved off choice requests a review")
        check(
            named.isDocumentEdited && scratch.isDocumentEdited && !named.isHeldForQuit && !scratch.isHeldForQuit,
            "Item 19 turning the one switch off leaves both kinds of document in the review")
        delegate.reviewed(controller, didReviewAll: false, contextInfo: nil)
        let diskAfterCancel = try Data(contentsOf: url)
        check(
            controller.documents.count == 2 && named.editor.text == "named disk" && scratch.editor.text == "untitled "
                && diskAfterCancel == Data("disk".utf8),
            "Item 19 Cancel keeps both edits and the on-disk original")
    }

    private static func rfEdit(_ controller: TextDocumentController) -> TextDocument? {
        controller.documents.compactMap { $0 as? TextDocument }.first { $0.fileURL != nil }
    }
}
