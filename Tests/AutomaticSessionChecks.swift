import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum AutomaticSessionChecks {
    private static func required<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }
    @MainActor private static func wrappedSplitChecks(_ host: WorkspaceWindowController, root: URL) throws {
        func paint(_ pane: TTEditor) throws {
            pane.layoutSubtreeIfNeeded()
            let rep = try required(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
            pane.cacheDisplay(in: pane.bounds, to: rep)
        }
        let line = String(repeating: "Orchid café 🌷 ", count: 1700)
        let samples = [
            ("wrap-final.txt", line),
            (
                "wrap-safety.swift",
                String(repeating: "a", count: SizePolicy.standard.largeLineThreshold + 1)
            )
        ]
        var docs = [TextDocument]()
        defer { for document in docs { document.close() } }
        for (name, text) in samples {
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            docs.append(
                try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(url), from: url, display: false))
        }
        let ids = docs.map { DocumentID($0.recoveryID) }
        let mapping = Dictionary(uniqueKeysWithValues: zip(ids, docs))
        var views = ids.map { id in
            var t = WorkspaceLayoutState.Tab(
                documentID: id, isPinned: false, anchorByte: 8, caretByte: 2, firstVisibleLine: 37)
            t.split = .init(
                otherAnchorByte: 0, otherCaretByte: 6, otherFirstVisibleLine: 0,
                otherHorizontalOffset: 25, activeHorizontalOffset: 0, secondaryActive: true, primaryFraction: 0.31)
            t.split?.activeWrapping = .wrapped(documentLine: 0, subline: 37)
            t.split?.otherWrapping = .unwrapped
            return t
        }
        views[1].split?.activeWrapping = .wrapped(documentLine: Int.max, subline: Int.max)
        views[1].split?.otherWrapping = .wrapped(documentLine: 0, subline: 12)
        var state = WorkspaceLayoutState(
            layout: .single, focusedGroup: .first,
            groups: [.init(slot: .first, activeTabIndex: 1, tabs: views)])
        check(host.restoreSessionLayout(state, documents: mapping), "wrapped split layout accepted")
        let deferred = try required(docs[1].presentation)
        check(
            docs[1].deferredLargeFileLanguage != nil && !deferred.primaryEditor.wrap
                && deferred.secondary?.wrap == false && deferred.activeEditor.firstVisibleLine == 0,
            "a new large-file policy wins over both saved wrapping settings and unbounded offsets")
        let hidden = try required(docs[0].presentation)
        let captured = host.captureSessionLayout()
        check(
            captured.groups[0].tabs[0] == views[0],
            "a checkpoint before mounting retains the hidden split's wrap, viewport, and divider")
        host.activate(hidden)
        let a = hidden.primaryEditor, b = try required(hidden.secondary)
        check(
            host.captureSessionLayout().groups[0].tabs[0].split?.activeWrapping
                == .wrapped(documentLine: 0, subline: 37),
            "an immediate checkpoint after mounting retains a pending native wrap anchor")
        try paint(a)
        try paint(b)
        check(
            !a.wrap && b.wrap && b.firstVisibleDocumentLine == 0 && b.firstVisibleSubline == 37
                && b.firstVisibleLine == 37 && a.horizontalScrollOffset == 25,
            "the first real paints restore both distinct pane wrap settings and a final physical line's subrow")
        let width = hidden.split.bounds.width - hidden.split.dividerThickness
        check(
            abs(a.frame.width / width - 0.31) < 0.02 && a.selectionCaret == 6 && b.selectionCaret == 2,
            "off-center divider and both selections remain independent of the saved vertical scroll")
        b.scrollTo(documentLine: 0, subline: 24)
        a.wrap = true
        try paint(a)
        a.scrollTo(documentLine: 0, subline: 53)
        state = host.captureSessionLayout()
        check(
            state.groups[0].tabs[0].split?.activeWrapping == .wrapped(documentLine: 0, subline: 24)
                && state.groups[0].tabs[0].split?.otherWrapping == .wrapped(documentLine: 0, subline: 53),
            "capture stores independent wrapped locations for both panes")
        if var old = state.groups[0].tabs[0].split {
            old.activeWrapping = nil
            old.otherWrapping = nil
            var legacy = state
            legacy.groups[0].tabs[0].split = old
            check(
                host.restoreSessionLayout(legacy, documents: mapping) && a.wrap && b.wrap,
                "older split metadata keeps each pane's existing wrapping policy")
            try paint(a)
            try paint(b)
            check(
                a.firstVisibleLine == 53 && b.firstVisibleLine == 24,
                "legacy display rows on the last wrapped line survive without the new optional keys")
        }
        b.wrap = false
        try paint(b)
        check(host.restoreSessionLayout(state, documents: mapping), "the native view awaits a new wrap paint")
        _ = b.setSelectionAnchor(0, caret: 0)
        try paint(b)
        check(
            b.firstVisibleLine == 0 && b.selectionCaret == 0,
            "a new user caret wins over the unresolved restoration")
        let frame = NSRect(x: 0, y: 0, width: 559, height: 300)
        let offscreen = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        for supersede in [false, true] {
            let fresh = TTEditor(frame: frame)
            offscreen.contentView = fresh
            check(fresh.loadDocumentText("first owned line\n" + line), "fresh wrapped scroll fixture loaded")
            fresh.wrap = true
            fresh.restoreClosedTabView(anchor: 8, caret: 17, firstVisibleLine: 0)
            fresh.scrollTo(documentLine: 1, subline: 52)
            check(fresh.sessionTopSubline == 52, "checkpoint retains target while layout is pending")
            if supersede { _ = fresh.setSelectionAnchor(0, caret: 0) }
            try paint(fresh)
            if supersede {
                check(
                    fresh.firstVisibleLine == 0 && fresh.selectionCaret == 0,
                    "a late native wrap cannot supersede the user's new selection")
            } else {
                check(
                    fresh.firstVisibleDocumentLine == 1 && fresh.firstVisibleSubline == 52
                        && fresh.selectionCaret == 17,
                    "first paint restores the target inside the second physical line")
            }
        }
        var invalid = state
        invalid.groups[0].tabs[0].split?.otherWrapping = .wrapped(documentLine: 0, subline: -1)
        rejects("negative wrapped subrow invalidates the layout") { try invalid.validate() }
        var oversized = state
        oversized.groups[0].tabs[0].split?.activeWrapping = .wrapped(documentLine: Int.max, subline: Int.max)
        check(
            host.restoreSessionLayout(oversized, documents: mapping),
            "huge positive wrap positions remain clamped position requests")
        try paint(b)
        check(
            b.firstVisibleDocumentLine == 0 && b.firstVisibleLine < line.utf8.count
                && docs[0].editor.checkedUTF8Data == Data(line.utf8) && !docs[0].isDocumentEdited,
            "native row clamping keeps shortened originals clean")
    }
    static func run(app: NSApplication, controller: TextDocumentController) throws {
        precondition(!AppStorage.permitsLegacyDefaults && controller.documents.isEmpty)
        let root = AppStorage.supportDirectory
        try namedWorkspaceChecks(in: root.appendingPathComponent("named-workspace-tests", isDirectory: true))
        let metadata = AppStorage.url(.lastSession)
        @MainActor func delegate() -> AppDelegate {
            let d = AppDelegate()
            d.installEditorServices()
            d.buildMenus()
            return d
        }
        let first = delegate()
        // This fixture exercises the native review path. Item 19 covers the default automatic restore path.
        var reviewSettings = first.settings.value
        reviewSettings.keepUntitledOnQuit = false
        _ = try first.settings.save(reviewSettings)
        first.restoreLaunchDocuments(review: { _ in }, report: { _ in check(false, "initial launch notice") })
        check(
            controller.documents.count == 1 && controller.documents[0].fileURL == nil,
            "empty first run creates one blank")
        controller.documents[0].close()
        let host = first.workspaceWindow
        try wrappedSplitChecks(host, root: root)
        var docs = [TextDocument](), urls = [URL](), expectedBytes = [Data]()
        for i in 0..<8 {
            let url = root.appendingPathComponent("original-\(i).txt")
            // Wider than a pane, so the horizontal offsets recorded below are real scroll positions.
            let wideLine = "second line " + String(repeating: "wide ", count: 120) + "\n"
            let text = "original content SALMON-\(i) 🦊\n" + String(repeating: wideLine, count: 400)
            let bytes = i == 5 ? try required(text.data(using: .utf16LittleEndian)) : Data(text.utf8)
            try bytes.write(to: url)
            let read = try WorkspaceStore.captureRegularFile(url)
            docs.append(try DocumentFactory.openCaptured(read, from: url, as: i == 5 ? .utf16LE : nil, display: false))
            urls.append(url)
            expectedBytes.append(bytes)
        }
        let ids = docs.map { DocumentID($0.recoveryID) }
        let tabs = ids.enumerated().map { i, id in
            WorkspaceLayoutState.Tab(
                documentID: id, isPinned: i == 0 || i == 4,
                anchorByte: 200 + i, caretByte: 230 + i, firstVisibleLine: 7 + i)
        }
        let layout = WorkspaceLayoutState(
            layout: .twoColumns, focusedGroup: .second,
            groups: [
                .init(slot: .first, activeTabIndex: 1, tabs: Array(tabs[0..<4])),
                .init(slot: .second, activeTabIndex: 2, tabs: Array(tabs[4..<8]))
            ])
        check(
            host.restoreSessionLayout(layout, documents: Dictionary(uniqueKeysWithValues: zip(ids, docs))),
            "two-column setup")
        // A v1 tab without optional split metadata still opens as a single pane.
        check(host.presentations.allSatisfy { $0.secondary == nil }, "legacy v1 tabs restore one pane each")
        let backgroundSplit = try required(docs[3].presentation)
        let foregroundSplit = try required(docs[6].presentation)
        for presentation in [backgroundSplit, foregroundSplit] {
            presentation.clone(nil)
            let clone = try required(presentation.secondary)
            // V4: one pane of each split has its own zoom, set before its viewport is placed.
            if presentation === backgroundSplit {
                presentation.primaryEditor.zoomLevel = 6
            } else {
                clone.zoomLevel = -2
            }
            presentation.split.setPosition(presentation.split.bounds.width * 0.63, ofDividerAt: 0)
            presentation.primaryEditor.restoreClosedTabView(anchor: 43, caret: 32, firstVisibleLine: 3)
            clone.restoreClosedTabView(anchor: 83, caret: 74, firstVisibleLine: 8)
            presentation.primaryEditor.horizontalScrollOffset = 17
            clone.horizontalScrollOffset = 41
            if presentation === backgroundSplit { host.window?.makeFirstResponder(presentation.primaryEditor) }
        }
        // V4: a zoom chosen for one tab or pane is part of its session record; the default is not.
        // The two splits above each have one zoomed pane.
        let zoomed = try required(docs[4].presentation)
        zoomed.primaryEditor.zoomLevel = 4
        // Return to the original group-active tabs without changing their last-focused panes.
        host.activate(try required(docs[1].presentation))
        host.activate(foregroundSplit)
        check(foregroundSplit.activeEditor === foregroundSplit.secondary, "setup focuses the clone in the active tab")
        let expected = host.captureSessionLayout()
        let expectedTabs = Dictionary(
            uniqueKeysWithValues: expected.groups.flatMap(\.tabs).map { ($0.documentID, $0) })
        check(
            expectedTabs[ids[4]]?.zoom == 4 && expectedTabs[ids[3]]?.split?.secondaryActive == false
                && expectedTabs[ids[3]]?.zoom == 6 && expectedTabs[ids[3]]?.split?.otherZoom == nil
                && expectedTabs[ids[6]]?.split?.secondaryActive == true && expectedTabs[ids[6]]?.zoom == -2
                && expectedTabs[ids[6]]?.split?.otherZoom == nil,
            "V4 the session records each zoomed pane's level against the pane that has it")
        check(
            [0, 1, 2, 5, 7].allSatisfy { expectedTabs[ids[$0]]?.zoom == nil && expectedTabs[ids[$0]]?.split == nil },
            "V4 a tab at the default zoom records no zoom")
        first.checkpointSession()
        let stop = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: metadata.path) && Date() < stop {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let periodic = try LastSessionLayout.read(metadata)
        check(
            periodic?.layout == expected && periodic?.files.count == 8,
            "periodic production checkpoint preserves eight files and all group view metadata")
        let initialBytes = try Data(contentsOf: metadata)
        check(!String(decoding: initialBytes, as: UTF8.self).contains("SALMON"), "no document contents serialized")
        _ = docs[0].editor.replaceSelection("dirty unsaved text")
        let dirtyBytes = docs[0].editor.utf8Data
        let openDocuments = Set(controller.documents.map(ObjectIdentifier.init))
        var replies = [Bool](), requests = 0
        first.requestUnsavedReview = { _ in requests += 1 }
        first.replyToTerminate = { replies.append($0) }
        check(first.applicationShouldTerminate(app) == .terminateLater, "dirty quit defers to native review")
        guard spinUntil("first dirty quit to request native review", { requests >= 1 }) else { return }
        first.checkpointSession()
        first.reviewed(controller, didReviewAll: false, contextInfo: nil)
        let canceledBytes = try Data(contentsOf: metadata)
        check(requests == 1 && replies == [false], "cancel replies once to the first native review request")
        check(canceledBytes == initialBytes, "cancel retains the exact preceding periodic file")
        check(
            openDocuments.count == 8 && Set(controller.documents.map(ObjectIdentifier.init)) == openDocuments,
            "cancel keeps all eight original documents open")
        check(
            docs[0].isDocumentEdited && docs[0].editor.utf8Data == dirtyBytes
                && docs[0].editor.text.contains("dirty unsaved text"), "cancel retains the exact dirty editor contents")
        check(first.applicationShouldTerminate(app) == .terminateLater, "second dirty attempt still requires review")
        guard spinUntil("second dirty quit to request native review", { requests >= 2 }) else { return }
        check(requests == 2, "second dirty quit requests native review exactly once")
        // AppKit is allowed to have closed reviewed documents before the callback.
        docs[1].close()
        first.reviewed(controller, didReviewAll: true, contextInfo: nil)
        let final = try required(LastSessionLayout.read(metadata))
        check(
            replies == [false, true] && controller.documents.isEmpty && final.files.count == 8
                && final.layout.layout == .twoColumns,
            "committed dirty quit preserves captured tab removed during review before teardown")
        try FileManager.default.removeItem(at: urls[2])
        let second = delegate()
        var notices = [[String]](), draft: TextDocument?, beforeRecover: WorkspaceLayoutState?,
            savedDocs = [URL: TextDocument]()
        var recoveryError: Error?
        second.restoreLaunchDocuments(
            review: { originals in
                savedDocs = originals
                beforeRecover = second.workspaceWindow.captureSessionLayout()
                let active = second.workspaceWindow.active
                let responder = second.workspaceWindow.window?.firstResponder as? NSView
                let ownsFocus = active?.secondary.map { responder?.isDescendant(of: $0) == true } ?? false
                check(
                    active?.document === originals[urls[6]] && ownsFocus && active?.activeEditor === active?.secondary,
                    "restoration focuses the saved secondary Scintilla pane before recovery review")

                let snap = RecoverySnapshot(
                    id: UUID(), text: "RECOVER-ONLY-AVOCADO", format: FileFormat(),
                    originalURL: urls[6].absoluteString, revision: 14)
                do { draft = try second.openRecovered([snap], originals: originals).first } catch {
                    recoveryError = error
                }
            }, report: { notices.append($0) })
        if let recoveryError { throw recoveryError }
        check(
            notices.count == 1 && notices[0].count == 1 && notices[0][0].contains("original-2.txt"),
            "one notice for missing local file")
        let restored = try required(beforeRecover)
        check(
            restored.layout == .twoColumns && restored.focusedGroup == .second
                && restored.groups.map { $0.tabs.count } == [3, 4] && restored.groups.map(\.activeTabIndex) == [1, 2]
                && restored.groups.map { $0.tabs.map(\.isPinned) } == [
                    [true, false, false], [true, false, false, false]
                ],
            "originals reopen with two columns, mixed pins, active tabs and missing tab removed")
        let names = savedDocs.reduce(into: [DocumentID: String]()) {
            $0[DocumentID($1.value.recoveryID)] = $1.key.lastPathComponent
        }
        check(
            restored.groups.flatMap(\.tabs).compactMap { names[$0.documentID] }
                == [0, 1, 3, 4, 5, 6, 7].map { "original-\($0).txt" },
            "preserves per-group tab order after skipping a missing path")
        let pinned = try required(savedDocs.values.first { $0.fileURL?.lastPathComponent == "original-5.txt" })
        check(
            pinned.revertEncoding == .utf16LE && pinned.editor.text.hasPrefix("original content SALMON-5"),
            "noninteractive restore preserves a user-selected encoding for BOM-less UTF-16")
        let u6 = try required(savedDocs.first { $0.key.lastPathComponent == "original-6.txt" }?.value)
        let good = try Data(contentsOf: urls[6])
        check(
            good == expectedBytes[6] && u6.editor.checkedUTF8Data == good && draft?.fileURL == nil
                && draft?.editor.text == "RECOVER-ONLY-AVOCADO" && draft?.isDocumentEdited == true
                && draft?.recoveredOrigin?.contains("Group 2") == true,
            "recovered draft associates with reopened original group and keeps both byte streams distinct")
        check(
            controller.documents.count == 8
                && Set(
                    controller.documents.compactMap { ($0 as? TextDocument)?.presentation?.host }.map(
                        ObjectIdentifier.init)
                ).count == 1,
            "seven surviving originals plus one reviewed draft share one workspace and no blank")
        let positions = Dictionary(
            uniqueKeysWithValues: final.layout.groups.flatMap(\.tabs).map { ($0.documentID, $0) })
        let expectedByName = Dictionary(
            uniqueKeysWithValues: final.files.compactMap { item in
                positions[item.id].map { (item.url.lastPathComponent, $0) }
            })
        check(
            restored.groups.flatMap(\.tabs).allSatisfy { tab in
                guard let name = names[tab.documentID], let prior = expectedByName[name] else { return false }
                return tab.anchorByte == prior.anchorByte && tab.caretByte == prior.caretByte
                    && tab.firstVisibleLine == prior.firstVisibleLine
            }, "restored byte selections and first-visible lines match every surviving presentation")
        draft?.flushRecovery()
        let recoveries = try TextDocument.recovery.scan().snapshots
        check(
            recoveries.contains { $0.id == draft?.recoveryID && $0.originalURL == urls[6].absoluteString },
            "a second interrupted recovery retains its informational original path")
        draft?.close()
        let shown = try required(u6.presentation)
        let hidden = try required(savedDocs[urls[3]]?.presentation)
        let hiddenClone = try required(hidden.secondary)
        let shownClone = try required(shown.secondary)
        check(
            hidden.activeEditor === hidden.primaryEditor && shown.activeEditor === shownClone
                && shown.primaryEditor.selectionAnchor == 43 && shown.primaryEditor.selectionCaret == 32
                && shownClone.selectionAnchor == 83 && shownClone.selectionCaret == 74
                && hiddenClone.selectionAnchor == 83 && hiddenClone.selectionCaret == 74,
            "an inactive split tab and the active split retain each pane's directed byte range and focused side")
        for (presentation, clone, name) in [
            (shown, shownClone, "original-6.txt"), (hidden, hiddenClone, "original-3.txt")
        ] {
            second.workspaceWindow.activate(presentation)
            let fraction =
                presentation.primaryEditor.frame.width
                / (presentation.split.bounds.width - presentation.split.dividerThickness)
            let prior = try required(expectedByName[name]?.split)
            check(
                abs(fraction - prior.primaryFraction) < 0.02
                    && presentation.primaryEditor.firstVisibleLine == 3 && clone.firstVisibleLine == 8
                    && presentation.primaryEditor.horizontalScrollOffset == 17 && clone.horizontalScrollOffset == 41,
                "mounted split restores its divider and both native viewports " + name)
        }
        // V4: the zoomed panes come back zoomed, every other pane follows the Settings default.
        let rezoomed = try required(savedDocs[urls[4]]?.presentation)
        check(
            rezoomed.primaryEditor.zoomLevel == 4 && !rezoomed.primaryEditor.followsDefaultZoom
                && hidden.primaryEditor.zoomLevel == 6 && hiddenClone.zoomLevel == 0 && hiddenClone.followsDefaultZoom
                && shownClone.zoomLevel == -2 && shown.primaryEditor.zoomLevel == 0
                && shown.primaryEditor.followsDefaultZoom,
            "V4 relaunch restores the zoom of a single tab and of one pane of each split, and no other pane's")
        check(
            [0, 1, 5, 7].allSatisfy { index in
                guard let editor = savedDocs[urls[index]]?.presentation?.primaryEditor else { return false }
                return editor.zoomLevel == 0 && editor.followsDefaultZoom
            }, "V4 tabs saved at the default zoom reopen at the default zoom")
        @MainActor func textSize(_ presentation: EditorWindowController) -> [String] {
            // The text size is one of the statistics the position field shows in its tooltip.
            presentation.statusStatistics.filter { $0.hasPrefix("Text size ") && $0.hasSuffix(" pt") }
        }
        second.workspaceWindow.activate(rezoomed)
        check(
            spinUntil("the restored tab's text-size readout", { textSize(rezoomed) == ["Text size 18 pt"] }),
            "V4 the status text-size readout shows a restored tab's zoomed size")
        second.workspaceWindow.activate(shown)
        _ = second.workspaceWindow.window?.makeFirstResponder(shownClone)
        check(
            spinUntil("the restored clone's text-size readout", { textSize(shown) == ["Text size 12 pt"] }),
            "V4 the status text-size readout follows the restored zoom of the focused pane")
        let restoredDefault = try required(savedDocs[urls[7]]?.presentation)
        second.workspaceWindow.activate(restoredDefault)
        check(
            spinUntil("an unzoomed tab's text-size readout", { textSize(restoredDefault) == ["Text size 14 pt"] }),
            "V4 the status text-size readout of a tab restored at the default zoom is the Settings size")
        rezoomed.primaryEditor.resetZoomLevel()
        check(
            rezoomed.primaryEditor.zoomLevel == 0
                && rezoomed.sessionTab(documentID: DocumentID(UUID()), pinned: false).zoom == nil,
            "V4 Actual Size returns a restored zoomed tab to the Settings default and its record drops the zoom")
        second.workspaceWindow.activate(shown)
        _ = second.workspaceWindow.window?.makeFirstResponder(shownClone)
        // A local file may become shorter, or an old byte position may now lie inside a scalar.
        let originalState = shown.sessionTab(documentID: DocumentID(u6.recoveryID), pinned: false)
        var stale = originalState
        let emojiByte = "original content SALMON-6 ".utf8.count
        stale.caretByte = emojiByte + 2
        stale.anchorByte = Int.max
        stale.split?.otherCaretByte = Int.max
        stale.split?.otherAnchorByte = emojiByte + 1
        stale.split?.otherFirstVisibleLine = Int.max
        stale.split?.otherHorizontalOffset = Int.max
        shown.restoreSessionTab(stale)
        let length = try required(u6.editor.checkedUTF8Data).count
        check(
            shownClone.selectionAnchor == length && shownClone.selectionCaret == emojiByte
                && shown.primaryEditor.selectionAnchor == emojiByte && shown.primaryEditor.selectionCaret == length
                && shown.primaryEditor.firstVisibleLine < 402 && shown.primaryEditor.horizontalScrollOffset < Int32.max,
            "each restored range clamps to existing UTF-8 and both viewports fit the current document")
        shown.restoreSessionTab(originalState)
        var invalid = expected
        invalid.groups[1].tabs[2].split?.primaryFraction = 1.2
        rejects("invalid optional divider geometry still refuses an invalid session layout") { try invalid.validate() }
        let prior = shown.primaryEditor.checkedUTF8Data
        let edited = shownClone.replaceSelection("shared clone smoke")
        check(
            edited && shown.primaryEditor.text.contains("shared clone smoke"), "restored split edits one shared buffer")
        shown.primaryEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            shownClone.checkedUTF8Data == prior && u6.isDocumentEdited == false,
            "Undo through the other restored pane returns to identical bytes and save point")
        second.workspaceWindow.activate(shown)
        shown.closeSplit(nil)
        check(
            second.applicationShouldTerminate(app) == .terminateNow && controller.documents.isEmpty,
            "ordinary clean quit commits before closing each document")
        let afterUnsplit = try required(LastSessionLayout.read(metadata))
        let remainingSplits = Set(
            afterUnsplit.layout.groups.flatMap(\.tabs).filter { $0.split != nil }.map(\.documentID))
        check(
            remainingSplits == Set(afterUnsplit.files.filter { $0.url == urls[3] }.map(\.id)),
            "the next accepted clean quit removes only the explicitly closed split")
        let saved = try Data(contentsOf: metadata)
        let third = delegate()
        let reused = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(urls[4]), from: urls[4], display: false)
        _ = reused.editor.replaceSelection("preexisting dirty startup buffer")
        let previous = reused.editor.checkedUTF8Data
        third.restoreLaunchDocuments(
            review: { originals in
                check(
                    originals.values.contains { $0 === reused } && reused.editor.checkedUTF8Data == previous
                        && reused.isDocumentEdited,
                    "explicit startup document reuses dirty instance and does not reload it")
            }, report: { _ in check(false, "unexpected notice reopening saved surviving paths") })
        check(
            controller.documents.count == 7 && third.workspaceWindow.active?.document === reused
                && third.workspaceWindow.model.layout == .single,
            "coexisting launch document retains focus and its layout with no duplicate")
        third.closeAllForTermination()
        let optOut = delegate()
        var options = optOut.settings.value
        check(options.reopensLastSession, "missing launch setting defaults to restore")
        let previousForms = Set(FormPanel.visible.map { ObjectIdentifier($0.window) })
        optOut.settings.showSettings(nil)
        func descendant(_ view: NSView) -> NSPopUpButton? {
            if view.identifier?.rawValue == "settings.atLaunch" { return view as? NSPopUpButton }
            return view.subviews.lazy.compactMap { descendant($0) }.first
        }
        let openedForms = FormPanel.visible.filter { !previousForms.contains(ObjectIdentifier($0.window)) }
        try require(
            openedForms.count == 1 && openedForms.first?.window.identifier?.rawValue == "TextTank.Settings",
            "showSettings presents one new Settings form for this launch preference")
        let form = openedForms[0]
        defer { form.close() }
        let popup = try required(form.window.contentView.flatMap { descendant($0) })
        check(popup.titleOfSelectedItem == "Reopen last session", "native Settings popup reflects the default")
        popup.selectItem(at: 1)
        let change = try required(popup.action)
        check(
            app.sendAction(change, to: popup.target, from: popup) && !optOut.settings.value.reopensLastSession,
            "native At launch change writes New document")
        form.close()
        let cold = try EditorSettings.decode(Data(contentsOf: optOut.settings.url))
        check(
            !cold.reopensLastSession,
            "cold settings decoder reads the persisted launch preference")
        optOut.restoreLaunchDocuments(
            review: { originals in
                check(
                    originals.isEmpty && controller.documents.isEmpty, "opt-out still runs recovery review before blank"
                )
            }, report: { _ in check(false, "unexpected notice for new-document preference") })
        check(
            controller.documents.count == 1 && controller.documents[0].fileURL == nil,
            "new-document preference opens exactly one blank")
        optOut.closeAllForTermination()
        options.reopenLastSession = true
        _ = try optOut.settings.save(options)
        let future = Data("{\"version\":99,\"files\":[],\"layout\":{}}".utf8)
        try future.write(to: metadata)
        let broken = delegate()
        var warnings = 0
        broken.restoreLaunchDocuments(review: { _ in }, report: { _ in warnings += 1 })
        broken.checkpointSession()
        check(
            broken.applicationShouldTerminate(app) == .terminateNow && warnings == 1,
            "unsupported automatic manifest permits normal clean quit and reports once")
        let preserved = try Data(contentsOf: metadata)
        check(preserved == future, "periodic and committed quit preserve unreadable/newer automatic session bytes")
        try saved.write(to: metadata)
        try checkPublication(in: root, host: broken.workspaceWindow)
        try AutomaticSessionQuitChecks.checkBoth(in: root)
        withExtendedLifetime([first, second]) {}
    }
    private static func checkPublication(in root: URL, host: WorkspaceWindowController) throws {
        let previous = try LastSessionLayout(
            files: [],
            layout: .init(
                layout: .twoColumns, focusedGroup: .first,
                groups: [
                    .init(slot: .first, activeTabIndex: nil, tabs: []),
                    .init(slot: .second, activeTabIndex: nil, tabs: [])
                ]))
        let known = try previous.encoded()
        var unknown = try required(JSONSerialization.jsonObject(with: known) as? [String: Any])
        unknown["futureProperty"] = "this spelling belongs to another writer"
        let equivalent = try JSONSerialization.data(withJSONObject: unknown, options: [.prettyPrinted])
        let future = Data("{\"version\":99,\"future\":18446744073709551617}".utf8)
        for (name, foreign, existing) in [
            ("future", future, true), ("invalid", Data([0xff, 0x00]), true),
            ("otherV1", equivalent, true), ("appeared", future, false)
        ] {
            let file = root.appendingPathComponent("owned-" + name + ".json")
            if existing { try known.write(to: file) }
            let writer = AutomaticSession(url: file)
            let opened = try writer.read()
            check((opened != nil) == existing, "distinguishes observed baseline and absent target " + name)
            try foreign.write(to: file, options: .atomic)
            var conflict: Error?
            writer.checkpoint(host) { conflict = $0 }
            let deadline = Date().addingTimeInterval(5)
            while conflict == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            let afterCheckpoint = try Data(contentsOf: file)
            let committed = try writer.commit(host)
            let afterQuit = try Data(contentsOf: file)
            check(
                conflict != nil && !committed && afterCheckpoint == foreign && afterQuit == foreign,
                "periodic checkpoint and accepted quit preserve exact newer or undecodable bytes " + name)
            if existing {
                try known.write(to: file, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: file)
            }
            let retried = try writer.commit(host)
            let actual = try LastSessionLayout.read(file)
            let desired = try OpenSessionLayout(host).diskLayout()
            check(
                retried && actual == desired,
                "restoring the observed prior content permits a fresh valid commit " + name)
        }
        let unseen = root.appendingPathComponent("unobserved.json")
        let unstarted = AutomaticSession(url: unseen)
        let skipped = try unstarted.commit(host)
        check(
            !skipped && !FileManager.default.fileExists(atPath: unseen.path),
            "writer that never observed its target cannot publish")
    }

}

extension AutomaticSessionChecks {
    private static func namedWorkspaceChecks(in root: URL) throws {
        let folder = root.appendingPathComponent("Notes", isDirectory: true)
        let nested = folder.appendingPathComponent("旅行", isDirectory: true)
        let neighbor = root.appendingPathComponent("Notes Old", isDirectory: true)
        let document = nested.appendingPathComponent("a #1.txt", isDirectory: false)
        let sibling = neighbor.appendingPathComponent("a #1.txt", isDirectory: false)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let source = Data("PRIVATE-SOURCE-🚴\r\n".utf8)
        try source.write(to: document)
        let file = try LastSessionLayout.File(id: DocumentID(), url: document, encoding: .utf16LE)
        let other = try LastSessionLayout.File(id: DocumentID(), url: sibling)
        var tab = WorkspaceLayoutState.Tab(
            documentID: file.id, isPinned: true, anchorByte: 4, caretByte: 2, firstVisibleLine: 3)
        tab.viewMode = .both
        tab.zoom = 4
        let secondary = WorkspaceLayoutState.Tab(
            documentID: other.id, isPinned: false, anchorByte: 0, caretByte: 0, firstVisibleLine: 0)
        var layout = WorkspaceLayoutState(
            layout: .twoColumns, focusedGroup: .second,
            groups: [
                .init(slot: .first, activeTabIndex: 0, tabs: [tab]),
                .init(slot: .second, activeTabIndex: 1, tabs: [tab, secondary])
            ])
        layout.sidebarShown = true
        layout.sidebarWidth = 294
        let search = NamedFolderSearch(
            id: UUID(), name: "Travel notes", settings: .init(folder: nested, options: .init(query: "City")))
        let entry = NamedWorkspace(
            id: UUID(), name: "Café", session: try LastSessionLayout(files: [file, other], layout: layout),
            folders: [folder, nested, neighbor], searches: [search])
        let url = root.appendingPathComponent("NamedWorkspaces.json", isDirectory: false)
        let store = NamedWorkspaceStore(url: url)
        check(try store.read().isEmpty, "a missing workspace library starts empty")
        try store.save([entry], replacing: [])
        let initial = try Data(contentsOf: url)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        check(
            try NamedWorkspaceStore(url: url).read() == [entry] && permissions?.intValue == 0o600,
            "private workspace round-trip keeps missing files, searches, pins, groups, clones and view state")
        let json = String(decoding: initial, as: UTF8.self)
        check(
            !json.contains("PRIVATE-SOURCE") && !json.contains("\"text\"") && !json.contains("\"kept\"")
                && !json.contains("\"untitled\"") && !json.contains("\"languageTools\""),
            "workspace stores references without snapshot text, recovery records or commands")
        try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: true)
        try source.write(to: sibling)
        let hostileName = "part\nTo: misleading\u{202E}name\\u{A}"
        check(
            WorkspaceReferencePresentation.singleLine(hostileName) == "part\\u{A}To: misleading\\u{202E}name\\\\u{A}",
            "paths in the review cannot introduce another row or change its text direction")
        let captured = try entry.capturingIdentities()
        let replacement = root.appendingPathComponent("New #2", isDirectory: true)
        let movedFolder = replacement.appendingPathComponent("旅行", isDirectory: true)
        let movedDocument = movedFolder.appendingPathComponent("a #1.txt", isDirectory: false)
        try FileManager.default.moveItem(at: folder, to: replacement)
        let review = try WorkspaceRelinkReview(captured, from: folder, to: replacement)
        check(
            try review.rows.map(\.match) == [.selected, .confirmed, .confirmed, .confirmed]
                && review.rows.last?.label.contains(search.name) == true
                && (try Data(contentsOf: url)) == initial,
            "previewing a real folder move lists nested roots, files and searches and writes nothing")
        let moved = try review.applied(includePathMatches: false)
        check(
            moved.folders.map(\.path) == [replacement.path, movedFolder.path, neighbor.path]
                && moved.session.files.map(\.path) == [movedDocument.path, sibling.path]
                && moved.session.files.first?.encoding == .utf16LE && moved.session.layout == layout
                && moved.searches.first?.settings.folder?.path == movedFolder.path
                && moved.searches.first?.id == search.id,
            "applying verified references keeps sibling prefixes, encodings, layout and saved search identity")
        let redundantDestination = URL(
            fileURLWithPath: root.path + "//" + replacement.lastPathComponent, isDirectory: true)
        let redundantReview = try WorkspaceRelinkReview(captured, from: folder, to: redundantDestination)
        let redundantResult = try redundantReview.applied(includePathMatches: false)
        check(
            redundantResult.session.files[0].path == moved.session.files[0].path,
            "document identities use the same path spelling as the session codec")
        var spellings = entry
        // Foundation's String-based file URL initializer decomposes both paths on macOS.
        // Build these saved URL spellings from the actual UTF-8 filenames.
        let composed = URL(fileURLWithFileSystemRepresentation: root.path + "/Café", isDirectory: true, relativeTo: nil)
        let decomposed = URL(
            fileURLWithFileSystemRepresentation: root.path + "/Cafe\u{301}", isDirectory: true, relativeTo: nil)
        check(!composed.path.utf8.elementsEqual(decomposed.path.utf8), "the fixture contains distinct path bytes")
        spellings.folders = [composed]
        var alternateSearch = search.settings
        alternateSearch.folder = decomposed
        spellings.searches = [NamedFolderSearch(id: search.id, name: search.name, settings: alternateSearch)]
        let exactReview = try WorkspaceRelinkReview(spellings, from: composed, to: replacement)
        let exactResult = try exactReview.applied(includePathMatches: true)
        check(
            exactReview.rows.count == 1
                && exactResult.searches.first?.settings.folder?.path.utf8.elementsEqual(decomposed.path.utf8) == true,
            "a canonically equivalent but byte-distinct unreviewed search path is preserved")
        let accentedSuffix = "Café %2F #?"
        let accentedFolder = URL(
            fileURLWithFileSystemRepresentation: composed.path + "/" + accentedSuffix, isDirectory: true,
            relativeTo: nil)
        spellings.folders.append(accentedFolder)
        let accentedReview = try WorkspaceRelinkReview(spellings, from: composed, to: replacement)
        check(
            accentedReview.rows.count == 2
                && accentedReview.rows.last?.destination.lastPathComponent.utf8.elementsEqual(accentedSuffix.utf8)
                    == true,
            "reviewed descendant paths preserve the saved suffix spelling")
        let composedFile = URL(
            fileURLWithFileSystemRepresentation: root.path + "/Résumé.txt", isDirectory: false, relativeTo: nil)
        let fileJSON = try JSONEncoder().encode(other)
        var fileFields = try required(JSONSerialization.jsonObject(with: fileJSON) as? [String: Any])
        fileFields["path"] = composedFile.path
        let savedFile = try JSONDecoder().decode(
            LastSessionLayout.File.self, from: JSONSerialization.data(withJSONObject: fileFields))
        spellings.session = try LastSessionLayout(files: [file, savedFile], layout: layout)
        let preserved = try WorkspaceRelinkReview(spellings, from: composed, to: replacement)
            .applied(includePathMatches: true)
        check(
            preserved.session.files[1].path.utf8.elementsEqual(composedFile.path.utf8),
            "an unreviewed document decoded from a saved definition retains the exact recorded path")
        try source.write(to: composedFile)
        let selectedFile = try WorkspaceRelinkReview(spellings, from: composedFile, to: composedFile)
        let stored = try selectedFile.applied(includePathMatches: false).session.files[1]
        let reopen = URL(fileURLWithPath: stored.path, isDirectory: false)
        check(
            try stored.path.utf8.elementsEqual(composedFile.standardizedFileURL.path.utf8)
                && WorkspaceLocationIdentity.inspect(reopen, directory: false) == selectedFile.rows.first?.identity,
            "the stored session path reopens the reviewed document")
        rejects("a different document at the session codec's spelling cannot be published") {
            try selectedFile.requireCurrent(includePathMatches: false) { url, directory in
                let identity = try WorkspaceLocationIdentity.inspect(url, directory: directory)
                if url.path.utf8.elementsEqual(composedFile.path.utf8) { return identity }
                return WorkspaceLocationIdentity(
                    device: identity.device, inode: identity.inode &+ 1, createdSeconds: identity.createdSeconds,
                    createdNanoseconds: identity.createdNanoseconds)
            }
        }
        let legacyReview = try WorkspaceRelinkReview(entry, from: folder, to: replacement)
        let legacyDefault = try legacyReview.applied(includePathMatches: false)
        check(
            legacyReview.rows.filter { $0.match == .pathOnly }.count == 3 && legacyDefault.folders[1] == nested
                && legacyDefault.session.files == entry.session.files,
            "path-only descendants in older definitions need explicit inclusion")
        check(
            try legacyReview.applied(includePathMatches: true).session.files == moved.session.files,
            "explicit legacy-path consent updates the reviewed document")
        rejects("relocation onto another document fails") {
            _ = try WorkspaceRelinkReview(moved, from: movedDocument, to: sibling).applied(includePathMatches: false)
        }
        rejects("relocation onto another folder fails") {
            _ = try WorkspaceRelinkReview(moved, from: replacement, to: neighbor).applied(includePathMatches: false)
        }
        rejects("unknown location is stale") { _ = try WorkspaceRelinkReview(moved, from: folder, to: replacement) }
        let held = root.appendingPathComponent("Held", isDirectory: true)
        try FileManager.default.moveItem(at: movedFolder, to: held)
        let missing = try WorkspaceRelinkReview(captured, from: folder, to: replacement)
        check(
            missing.rows.filter { $0.match == .missing }.count == 3, "missing paths are distinct from identity changes")
        try FileManager.default.createSymbolicLink(at: movedFolder, withDestinationURL: held)
        let escaped = try WorkspaceRelinkReview(captured, from: folder, to: replacement)
        check(
            try escaped.rows.filter { $0.match == .unavailable }.count == 3
                && (try escaped.applied(includePathMatches: true)).session.files == entry.session.files,
            "symbolically linked subtrees cannot redirect a document or saved search")
        try FileManager.default.removeItem(at: movedFolder)
        try FileManager.default.moveItem(at: held, to: movedFolder)
        let heldFile = root.appendingPathComponent("Held file", isDirectory: false)
        try FileManager.default.moveItem(at: movedDocument, to: heldFile)
        try source.write(to: movedDocument)
        let changed = try WorkspaceRelinkReview(captured, from: folder, to: replacement)
        check(
            try changed.rows.contains { $0.match == .different }
                && (try changed.applied(includePathMatches: true)).session.files == entry.session.files,
            "a replacement at the expected relative path retains its original reference")
        rejects("substituting a reviewed target before publishing aborts the write") {
            try store.save([moved], replacing: [entry]) { try review.requireCurrent(includePathMatches: false) }
        }
        check(try Data(contentsOf: url) == initial, "stale target refusal keeps the whole saved definition")
        try FileManager.default.removeItem(at: movedDocument)
        try FileManager.default.moveItem(at: heldFile, to: movedDocument)
        try FileManager.default.moveItem(at: replacement, to: folder)
        let fileOnly = try WorkspaceRelinkReview(moved, from: movedDocument, to: document).applied(
            includePathMatches: false)
        check(
            fileOnly.session.files == entry.session.files && fileOnly.folders == moved.folders,
            "locating a file alone preserves other references and encoding")
        var invalid = entry
        invalid.name = "Bad\nName"
        rejects("a workspace name must fit on one line") { try invalid.validate() }
        invalid = entry
        invalid.id = UUID()
        invalid.name = "CAFÉ"
        rejects("workspace names are unique across case") { try store.save([entry, invalid], replacing: [entry]) }
        invalid = entry
        invalid.name = "Different"
        rejects("workspace identities are unique") { try store.save([entry, invalid], replacing: [entry]) }
        invalid = entry
        invalid.folders = [try required(URL(string: "https://example.invalid/folder"))]
        rejects("nonlocal workspace folders are rejected") { try invalid.validate() }
        invalid.folders = (0...100).map { root.appendingPathComponent(String($0), isDirectory: true) }
        rejects("workspace folder count is bounded") { try invalid.validate() }
        invalid = entry
        invalid.session = try LastSessionLayout(files: [file], untitled: [.init(id: other.id)], layout: layout)
        rejects("untitled recovery links never enter a named workspace") { try invalid.validate() }
        let kept = LastSessionLayout.KeptFile(
            revision: 1, originalDigest: String(repeating: "0", count: 64), canonicalPath: document.path,
            signature: try WorkspaceStore.signature(ofRegularFileAt: document), language: "text", lineEnding: "LF",
            structureChoice: nil)
        invalid.session = try LastSessionLayout(
            files: [.init(id: file.id, url: document, kept: kept), other], layout: layout)
        rejects("kept-file recovery records never enter a named workspace") { try invalid.validate() }
        var extreme = layout
        extreme.groups[0].tabs[0].firstVisibleLine = Int.max
        invalid.session = try LastSessionLayout(files: [file, other], layout: extreme)
        rejects("unbounded viewport coordinates are rejected") { try invalid.validate() }
        let compact = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: initial))
        try compact.write(to: url, options: .atomic)
        var renamed = entry
        renamed.name = "Cafe\u{301}"
        try store.save([renamed], replacing: [entry])
        rejects("canonically equivalent names with different bytes still conflict") {
            try store.save([], replacing: [entry])
        }
        let latest = try store.read()
        check(
            latest.first?.name.utf8.elementsEqual(renamed.name.utf8) == true,
            "a stale operation preserves the exact newer workspace spelling")
        try store.save([], replacing: latest)
        check(
            try store.read().isEmpty && Data(contentsOf: document) == source,
            "deleting a workspace leaves its actual file untouched")
        for bytes in [Data([0xff]), Data("{\"version\":2,\"entries\":[]}".utf8)] {
            try bytes.write(to: url, options: .atomic)
            rejects("a bad or future workspace library is refused") { _ = try store.read() }
            rejects("a refused library cannot be replaced as new") { try store.save([entry], replacing: []) }
            check(try Data(contentsOf: url) == bytes, "unreadable workspace bytes remain intact")
        }
    }
}
