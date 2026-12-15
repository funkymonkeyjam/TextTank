// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum ComparisonLinkChecks {
    private static func wait(_ label: String, until done: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while !done(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try require(done(), "019 " + label)
    }

    private static func settle(_ owner: CompareController) async throws {
        try await wait("comparison settled") {
            owner.window?.displayIfNeeded()
            return !owner.isBusy && !owner.hasPendingGeometry && owner.projection != nil
        }
    }

    private static func parse(_ link: ComparisonLink) throws {
        let raw = link.string
        let file = link.modified.escaped
        let substitutes = [
            "/tmp/../file", "/tmp/./file", "//host/a", "relative", "/tmp//a", "/tmp/a%00b",
            "/tmp/a%0Ab", "/tmp/%E2%80%AEtext", "/tmp/%FF", "/tmp/%2Ftext", link.original.escaped
        ]
        for (i, replacement) in substitutes.enumerated() {
            rejects("019 rejects unsafe or duplicate path \(i)") {
                _ = try ComparisonLink(raw.replacingOccurrences(of: file, with: replacement))
            }
        }
        let bad = [
            raw + "#text", raw + "&view=00000", raw + "&merge=left", raw + "&excerpt=s",
            raw + String(repeating: "0", count: 8192),
            raw.replacingOccurrences(of: "//compare", with: "//user:secret@compare"),
            raw.replacingOccurrences(of: "//compare", with: "//compare:443"),
            raw.replacingOccurrences(of: "originalEncoding=", with: "originalEncoding=bad"),
            raw.replacingOccurrences(of: "originalVersion=", with: "originalVersion=gg"),
            raw.replacingOccurrences(of: "v=1", with: "v=2"), String(raw.dropLast()) + "2"
        ]
        for (i, value) in bad.enumerated() {
            rejects("019 rejects invalid comparison field \(i)") { _ = try ComparisonLink(value) }
        }
        let start = ProcessInfo.processInfo.systemUptime
        var observed = Set<String>()
        for value in 0..<32 {
            let bits = String(String(32 + value, radix: 2).dropFirst())
            let variant = String(raw.dropLast(5)) + bits
            let parsed = try ComparisonLink(variant)
            observed.insert(parsed.view.flags)
            try require(parsed.string.utf8.elementsEqual(variant.utf8) && parsed.view.flags == bits, "019 filter flags")
        }
        print("COMPARISON_LINK_MS 32 view combinations", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        check(observed.count == 32, "019 all 32 global view combinations round-trip")
    }

    @MainActor private struct Review {
        let window: NSWindow
        let original: NSTextView
        let modified: NSTextView
        let run: NSButton
        let open: NSButton?
        let status: AnnouncingLabel
        let cancel: NSButton

        init(_ review: ComparisonLinkSheet) throws {
            window = review.form.window
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let controls = descendants(try requireValue(window.contentView, "019 form content"))
            func item<T: NSView>(_ name: String) throws -> T {
                try requireValue(
                    controls.first { $0.identifier?.rawValue == "comparisonLink." + name } as? T, "019 " + name)
            }
            original = try item("original")
            modified = try item("modified")
            run = try item("run")
            open = controls.first { $0.identifier?.rawValue == "comparisonLink.open" } as? NSButton
            status = try item("status")
            cancel = try item("cancel")
        }

        func inspect(_ name: String) throws {
            let controls: [NSView] = [original, modified, run, status, cancel] + [open].compactMap { $0 }
            check(
                controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }
                    && !original.isEditable && !modified.isEditable, "019 \(name) names and fixed paths")
            check(
                run.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}" && (open?.keyEquivalent ?? "").isEmpty,
                "019 \(name) Return has no default external action")
            let content = try requireValue(window.contentView, "019 review view")
            window.setContentSize(window.contentMinSize)
            content.layoutSubtreeIfNeeded()
            check(
                controls.allSatisfy {
                    let view: NSView = $0.enclosingScrollView ?? $0
                    return !view.visibleRect.isEmpty && content.bounds.contains(view.convert(view.bounds, to: content))
                }, "019 \(name) minimum geometry")
            try recordReviewAppearances(window, as: "019-" + name)
            window.makeFirstResponder(original)
            window.sendEvent(try key(48, "\t"))
            check(window.firstResponder === modified, "019 \(name) Tab follows path order")
            window.sendEvent(try key(48, "\t", shift: true))
            check(window.firstResponder === original, "019 \(name) Shift-Tab returns to Original")
        }

        func key(_ code: UInt16, _ text: String, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code), "019 owned event")
        }
    }

    private static func tabEligibility(_ url: URL, in service: CompareService) async throws {
        let doc = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(url), from: url, as: .utf8, display: false)
        defer { doc.close() }
        func capture(selection: Bool = false) async throws -> CompareSource {
            try await service.capture(
                .document(CompareDocumentInput(doc.editor, selection: selection)), token: ReviewCancellation())
        }
        let saved = try await capture()
        check(ComparisonLink.Input(saved) != nil, "019 whole saved tab eligible")
        _ = doc.editor.setSelectionAnchor(0, caret: 3)
        let excerpt = try await capture(selection: true)
        check(ComparisonLink.Input(excerpt) == nil, "019 no selection link")
        _ = doc.editor.replaceSelection("new")
        let edited = try await capture()
        check(
            ComparisonLink.Input(saved) == nil && ComparisonLink.Input(edited) == nil,
            "019 no stale or unsaved tab link")
        _ = doc.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(!doc.hasUnsavedState && doc.editor.checkedUTF8Data == saved.snapshot.bytes, "019 tab Undo intact")
    }

    static func run(in root: URL) async throws {
        let dir = root.appendingPathComponent("Comparison links", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let a = dir.appendingPathComponent("A & 雪 + %23.md")
        let second = dir.appendingPathComponent("B #", isDirectory: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: false)
        let b = second.appendingPathComponent(a.lastPathComponent)
        let left = "secretLeft\r\n" + String(repeating: "line\n", count: 36)
        let original = Data(left.utf8)
        let modified = try FileCodec.encode(
            "secretRight\n" + String(repeating: "line\n", count: 36),
            format: FileFormat(encoding: .utf16LE, bom: true))
        try original.write(to: a, options: .withoutOverwriting)
        try modified.write(to: b, options: .withoutOverwriting)
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var env = RuntimeEnvironment.current
        env.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = env
        let app = AppDelegate()
        let service = app.compare
        let count = NSDocumentController.shared.documents.count
        defer {
            ComparisonLinkSheet.incoming?.close()
            service.windows.forEach { $0.window?.close() }
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        try await tabEligibility(a, in: service)
        let owner = try await service.open(original: .file(a), modified: .file(b))
        try await settle(owner)
        for command in [CompareCommand.linked, .collapse, .whitespace, .wrap, .unified] {
            owner.perform(command)
            try await settle(owner)
        }
        let expected = ComparisonLink.View(
            unified: true, linked: false, collapsed: true, whitespace: true, wrapped: true)
        try require(owner.comparisonLinkView == expected && owner.canCopyComparisonLink, "019 file pair eligible")
        board.clearContents()
        _ = board.setString("Unchanged", forType: .string)
        owner.perform(.copyComparisonLink)
        let review = try Review(requireValue(owner.comparisonLinkSheet, "019 copy review"))
        try await wait("copy sheet") { review.window.isVisible }
        try review.inspect("copy")
        check(
            review.original.string.utf8.elementsEqual(a.path.utf8)
                && review.modified.string.utf8.elementsEqual(b.path.utf8)
                && board.string(forType: .string) == "Unchanged", "019 review ordered full paths before copy")
        check(try review.window.performKeyEquivalent(with: review.key(53, "\u{1b}")), "019 Escape cancels")
        try await wait("copy dismissed") { owner.comparisonLinkSheet == nil && owner.window?.attachedSheet == nil }
        check(board.string(forType: .string) == "Unchanged", "019 canceled copy preserves private board")
        owner.perform(.copyComparisonLink)
        let copy = try Review(requireValue(owner.comparisonLinkSheet, "019 second copy review"))
        try await wait("copy ready") { copy.window.isVisible }
        copy.run.performClick(nil)
        try await wait("copy completed") { owner.comparisonLinkSheet == nil && owner.window?.attachedSheet == nil }
        let raw = try requireValue(board.string(forType: .string), "019 comparison link")
        let link = try ComparisonLink(raw)
        check(
            link.view == expected && raw.contains("%26") && raw.contains("%2B") && raw.contains("%23")
                && !raw.contains("secret") && !raw.contains("merge") && !raw.contains("credentials"),
            "019 escaped paths and view flags without source text or merge authority")
        try parse(link)
        let same = try await link.checkedVersions()
        check(
            same.original == link.original.version && same.modified == link.modified.version,
            "019 both saved versions match")
        rejects("019 unsettled metadata alone cannot validate a different digest") {
            let current = try ComparisonLink.Capture.read(a.path, encoding: .utf8)
            let wrong = ComparisonLink.File(path: a.path, encoding: .utf8, version: same.modified)
            try ComparisonLink.Capture(
                file: wrong, identity: current.identity, snapshot: current.snapshot, settled: false
            ).verify()
        }
        try original.write(to: a, options: .atomic)
        let replaced = try await link.checkedVersions()
        check(
            replaced.original != same.original && replaced.modified == same.modified,
            "019 identical replacement changes only Original")
        owner.perform(.copyComparisonLink)
        let stale = try Review(requireValue(owner.comparisonLinkSheet, "019 stale copy"))
        try await wait("stale copy ready") { stale.window.isVisible }
        let boardCount = board.changeCount
        stale.run.performClick(nil)
        try await wait("stale copy refused") {
            stale.run.isEnabled && stale.status.stringValue.contains("Check for changes")
        }
        check(board.changeCount == boardCount, "019 refuse stale copy before clipboard write")
        stale.cancel.performClick(nil)
        try await wait("stale review closed") { owner.comparisonLinkSheet == nil && owner.window?.attachedSheet == nil }
        owner.window?.close()
        try await wait("original closed") { service.windows.isEmpty }
        try link.review(in: app)
        let canceled = try Review(requireValue(ComparisonLinkSheet.incoming, "019 cancel checking"))
        try await wait("cancel test ready") { canceled.window.isVisible }
        canceled.run.performClick(nil)
        canceled.cancel.performClick(nil)
        try await wait("cancel checking finished") { ComparisonLinkSheet.incoming == nil }
        check(service.windows.isEmpty, "019 canceled check opens no comparison")
        try link.review(in: app)
        let incoming = try Review(requireValue(ComparisonLinkSheet.incoming, "019 incoming review"))
        try await wait("incoming ready") { incoming.window.isVisible }
        let open = try requireValue(incoming.open, "019 Compare Files")
        check(
            !open.isEnabled && incoming.run.isEnabled && service.windows.isEmpty,
            "019 URL only presents a review before access")
        rejects("019 concurrent incoming review refused") { try link.review(in: app) }
        incoming.run.performClick(nil)
        try await wait("files checked") { open.isEnabled }
        check(
            incoming.status.stringValue.contains("Original changed")
                && incoming.status.stringValue.contains("Modified matches")
                && service.windows.isEmpty, "019 changed original needs explicit confirmation")
        try incoming.inspect("incoming")
        var replacement = original
        replacement[0] = 78
        try replacement.write(to: a)
        open.performClick(nil)
        try await wait("changed since inspection refused") { incoming.run.isEnabled && !open.isEnabled }
        check(service.windows.isEmpty, "019 stale confirmation opens nothing")
        incoming.run.performClick(nil)
        try await wait("rechecked") { open.isEnabled }
        let start = ProcessInfo.processInfo.systemUptime
        open.performClick(nil)
        try await wait("comparison presented") { service.windows.count == 1 && ComparisonLinkSheet.incoming == nil }
        let result = try requireValue(service.windows.first, "019 linked result")
        try await settle(result)
        print("COMPARISON_LINK_MS reopen", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        check(
            result.comparisonLinkView == expected && !result.unifiedTableView.isHiddenOrHasHiddenAncestor
                && result.unifiedTableView.numberOfRows > 0, "019 restore Unified and all four display switches")
        let expectedModified = try FileCodec.decode(modified)
        check(
            result.original?.snapshot.bytes == replacement
                && result.modified?.snapshot.bytes == Data(expectedModified.text.utf8)
                && result.original?.snapshot.label.contains("Changed since link") == true
                && result.modified?.snapshot.label.contains("Matches link") == true,
            "019 order, encoding and version labels")
        check(
            !result.merge.canChoose(.original) && !result.merge.canChoose(.modified)
                && !result.merge.canPerform(.applySelected) && !result.merge.canPerform(.chooseDestination)
                && !result.canCopyComparisonLink && !result.allowsPatchFileExport,
            "019 snapshot pair cannot authorize a merge")
        try recordReviewAppearances(try requireValue(result.window, "019 result window"), as: "019-comparison")
        result.window?.close()
        let sideBySide = try ComparisonLink(String(raw.dropLast(5)) + "01001")
        let approved = try await sideBySide.checkedVersions()
        await rejects("019 cancellation stops admission") {
            _ = try await sideBySide.open(in: service, confirmed: approved) { false }
        }
        let side = try await sideBySide.open(in: service, confirmed: approved) { true }
        try await settle(side)
        check(
            side.comparisonLinkView.flags == "01001" && side.unifiedTableView.isHiddenOrHasHiddenAncestor
                && !side.left.editor.isHiddenOrHasHiddenAncestor && !side.right.editor.isHiddenOrHasHiddenAncestor,
            "019 restore Side by Side with linked scrolling and wrapping")
        side.window?.close()
        check(
            try Data(contentsOf: a) == replacement && Data(contentsOf: b) == modified
                && NSDocumentController.shared.documents.count == count, "019 no new editable tabs or file writes")
        if geteuid() != 0 {
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: a.path)
            await rejects("019 unreadable path rejected") { _ = try await link.checkedVersions() }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: a.path)
        }
        try fm.removeItem(at: a)
        await rejects("019 unavailable path rejected") { _ = try await link.checkedVersions() }
        try URL.writeBookmarkData(b.bookmarkData(options: .suitableForBookmarkFile), to: a)
        await rejects("019 Finder alias rejected") { _ = try await link.checkedVersions() }
        try fm.removeItem(at: a)
        try fm.createSymbolicLink(at: a, withDestinationURL: b)
        await rejects("019 symbolic link rejected") { _ = try await link.checkedVersions() }
        try fm.removeItem(at: a)
        try fm.linkItem(at: b, to: a)
        await rejects("019 hard-linked pair rejected") { _ = try await link.checkedVersions() }
    }
}
