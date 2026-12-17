// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

/// Capture exactly what would leave the editor for the spelling service. No dictionary calls.
@MainActor private final class LiveFixture: SpellingService {
    var proofreadingLanguages = ["en", "fr"]
    var requests: [(text: String, language: String?, limit: Int)] = []
    var pauseNext = false
    var pending: CheckedContinuation<Void, Never>?
    var resumed = 0
    var unexpected = false

    func check(_ text: String, from byte: Int) async throws -> SpellingIssue? {
        unexpected = true
        return nil
    }
    func learn(_ word: String) { unexpected = true }
    func ignore(_ word: String) { unexpected = true }

    func misspellings(_ text: String, language: String?, limit: Int) async throws -> [Range<Int>] {
        requests.append((text, language, limit))
        if pauseNext {
            pauseNext = false
            // A system request can complete after cancellation. The receiver must still validate it.
            await withCheckedContinuation { pending = $0 }
            resumed += 1
        }
        let bytes = Data(text.utf8), marker = Data("wrng".utf8)
        var result: [Range<Int>] = []
        var cursor = 0
        while result.count < limit, let hit = bytes.range(of: marker, in: cursor..<bytes.count) {
            result.append(hit)
            cursor = hit.upperBound
        }
        return result
    }

    func resume() {
        let continuation = pending
        pending = nil
        continuation?.resume()
    }
}

extension DocumentChecks {
    @MainActor private static func captureLiveSpelling(_ editor: TTEditor) throws {
        guard let path = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = editor.appearance
        defer { editor.appearance = original }
        for (appearance, name) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            editor.appearance = NSAppearance(named: appearance)
            editor.layoutSubtreeIfNeeded()
            editor.displayIfNeeded()
            let bitmap = try requireValue(editor.bitmapImageRepForCachingDisplay(in: editor.bounds), "spelling bitmap")
            editor.cacheDisplay(in: editor.bounds, to: bitmap)
            let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "spelling PNG")
            try png.write(to: directory.appendingPathComponent("live-" + name + ".png"), options: .atomic)
        }
    }

    /// DS-20–22, DS-60–62, DS-73, DS-90, DS-97, DS-100–101, DS-107.
    @MainActor static func liveSpellingChecks() throws {
        try systemReplacementChecks()
        let unicode = "🌿e\u{301} wrng"
        let first = NSRange(location: 0, length: 2), last = NSRange(location: 5, length: 4)
        check(
            SpellingIssue.byteRanges([first, last], in: unicode) == [0..<4, 8..<12],
            "a native batch maps UTF-16 results after emoji and combining marks to exact UTF-8 offsets")
        for invalid in [
            [first, first], [last, first], [first, NSRange(location: 2, length: 1)],
            [first, NSRange(location: 5, length: Int.max)], [NSRange(location: 1, length: 1)]
        ] {
            check(
                SpellingIssue.byteRanges(invalid, in: unicode) == nil,
                "a malformed, overlapping or partial-character result rejects the batch")
        }

        let doc = TextDocument(), service = LiveFixture()
        doc.spellingService = service
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer {
            service.resume()
            doc.close()
        }
        let tab = try requireValue(doc.presentation, "live spelling tab")
        let parent = try requireValue(tab.hostWindow, "live spelling workspace")
        let editor = tab.activeEditor
        let toggle = NSMenuItem(
            title: "", action: #selector(EditorWindowController.toggleLiveSpelling(_:)), keyEquivalent: "")
        let next = NSMenuItem(
            title: "", action: #selector(EditorWindowController.nextLiveSpellingIssue(_:)), keyEquivalent: "")
        let indicator: UInt32 = 2507, canUndo: UInt32 = 2174
        let prefix = "Cafe\u{301} 🌿 is ", passage = "Voici le mot wrng."
        let before = prefix + "wrng here.\r\nhttps://example.org/wrng under_score_wrng\r\n"
        let source = before + passage + "\n"
        let start = prefix.utf8.count, end = before.utf8.count + "Voici le mot ".utf8.count
        let expected = [start..<(start + 4), end..<(end + 4)]
        editor.text = source
        editor.resetUndoHistory()
        editor.setSavePoint()
        try require(parent.makeFirstResponder(editor) && editor.setSelectionAnchor(0, caret: 0), "active source")
        let revision = editor.revision
        doc.proofreading.set("en", in: nil)
        doc.proofreading.set("fr", in: before.utf8.count..<(before.utf8.count + passage.utf8.count))
        try require(
            doc.liveSpelling == nil && tab.validateMenuItem(toggle) && toggle.state == .off
                && !tab.validateMenuItem(next) && service.requests.isEmpty, "live spelling starts off")
        tab.toggleLiveSpelling(nil)
        try require(tab.validateMenuItem(toggle) && toggle.state == .on && doc.liveSpelling != nil, "document opt-in")
        try require(
            spinUntil("live spelling byte ranges") { doc.liveSpelling?.ranges == expected }, "two eligible issues")
        check(
            !service.requests.contains { $0.text.contains("example") || $0.text.contains("under_score") }
                && service.requests.filter { $0.text.contains("wrng") }.map(\.language) == ["en", "fr"],
            "excluded words stay outside native requests and passage languages follow the source")
        check(
            editor.utf8Data == Data(source.utf8) && editor.revision == revision && !editor.modified
                && sci(editor, canUndo) == 0 && editor.selectionCaret == 0 && editor.selectionAnchor == 0,
            "underlining preserves bytes, direction, revision and Undo")
        check(
            (0..<editor.byteLength).allSatisfy { byte in
                (sci(editor, indicator, 28, byte) != 0) == expected.contains { $0.contains(byte) }
            }, "the dedicated spelling indicator covers only eligible original bytes")
        try captureLiveSpelling(editor)
        try require(tab.validateMenuItem(next), "keyboard issue navigation available")
        for range in expected {
            tab.nextLiveSpellingIssue(nil)
            check(
                editor.selectionStart == range.lowerBound && editor.selectionEnd == range.upperBound,
                "next live spelling issue selects its exact original bytes")
        }
        try require(
            editor.setSearchHighlights([TTByteRange(location: start, length: 4)])
                && editor.setLanguageDiagnostics([TTByteRange(location: end, length: 4)]), "independent marks")
        tab.clone(nil)
        let clone = try requireValue(tab.secondary, "live spelling clone")
        try require(parent.makeFirstResponder(clone) && tab.activeEditor === clone, "focus clone")
        check(
            tab.validateMenuItem(toggle) && toggle.state == .on && sci(clone, indicator, 28, start) != 0,
            "one document policy and marks shared with the clone")
        tab.toggleLiveSpelling(nil)
        try require(doc.liveSpelling == nil, "clone can switch off live spelling")
        check(
            sci(editor, indicator, 28, start) == 0 && sci(clone, indicator, 28, end) == 0
                && sci(editor, indicator, 20, start) != 0 && sci(editor, indicator, 27, end) != 0
                && sci(editor, canUndo) == 0 && editor.revision == revision,
            "disabling clears only live marks, preserves search, diagnostics and Undo")
        tab.closeSplit(nil)
        try require(parent.makeFirstResponder(editor) && tab.activeEditor === editor, "return to source")

        service.requests.removeAll()
        editor.text = "wrng."
        service.pauseNext = true
        tab.toggleLiveSpelling(nil)
        try require(spinUntil("suspended live check") { service.pending != nil }, "live service paused")
        editor.text = "Fine now."
        service.resume()
        try require(
            spinUntil("live check after editing") {
                service.resumed == 1 && service.requests.contains { $0.text.contains("Fine") }
            }, "updated source checked")
        check(
            doc.liveSpelling?.ranges.isEmpty == true && sci(editor, indicator, 28, 0) == 0,
            "late response cannot apply an obsolete underline")
        service.pauseNext = true
        editor.text = "wrng again."
        try require(spinUntil("live request before disable") { service.pending != nil }, "request in progress")
        tab.toggleLiveSpelling(nil)
        service.resume()
        try require(spinUntil("late response after disable") { service.resumed == 2 }, "service returned")
        check(
            doc.liveSpelling == nil && sci(editor, indicator, 28, 0) == 0, "disabled checks cannot revive stale marks")

        service.requests.removeAll()
        editor.text = "let name = \"wrng literal\" // wrng comment\n"
        try require(doc.applyLanguage("swift", using: EditorServices.current?.languages), "Swift source")
        let offset = "let name = \"wrng literal\" // ".utf8.count
        try require(spinUntil("Swift comment syntax") { doc.structureMap != nil }, "syntax available")
        tab.toggleLiveSpelling(nil)
        try require(
            spinUntil("only comment issue") { doc.liveSpelling?.ranges == [offset..<(offset + 4)] }, "comment issue")
        check(
            service.requests.allSatisfy { !$0.text.contains("literal") && !$0.text.contains("name") },
            "the Swift string and code never reach the checker")
        tab.toggleLiveSpelling(nil)
        doc.usePlainTextLanguage()
        service.requests.removeAll()
        editor.text = String(repeating: "a", count: 128 * 1024 + 1)
        check(!tab.validateMenuItem(toggle), "oversized source cannot start a live check")
        tab.toggleLiveSpelling(nil)
        try require(doc.liveSpelling == nil && service.requests.isEmpty, "oversized source stays local and unchecked")

        editor.text = String(repeating: "wrng ", count: 140)
        tab.toggleLiveSpelling(nil)
        try require(
            spinUntil("bounded live issue list") { doc.liveSpelling?.finished == true }, "issue collection complete")
        check(
            doc.liveSpelling?.ranges.count == 128 && sci(editor, indicator, 28, 635) != 0
                && sci(editor, indicator, 28, 640) == 0,
            "only the first 128 issues are painted")
        service.requests.removeAll()
        editor.text = "wrng."
        _ = editor.setSelectionAnchor(0, caret: 0)
        let input = try requireValue(parent.firstResponder as? NSTextInputClient, "live spelling source input")
        let current = NSRange(location: NSNotFound, length: 0)
        input.setMarkedText("雪", selectedRange: NSRange(location: 1, length: 0), replacementRange: current)
        try require(input.hasMarkedText(), "provisional text active")
        RunLoop.current.run(until: Date().addingTimeInterval(0.65))
        check(
            service.requests.isEmpty && !tab.validateMenuItem(next) && ProseSnapshot(doc) == nil,
            "composition blocks both checking and live navigation")
        input.insertText("雪 ", replacementRange: current)
        try require(
            spinUntil("committed composition") { doc.liveSpelling?.ranges == [4..<8] },
            "live spelling resumes only after composition commits")
        tab.toggleLiveSpelling(nil)
        service.requests.removeAll()

        let base = "wrng.\n" + String(repeating: "A short sentence.\n", count: 1024)
        for enabled in [false, true] {
            editor.text = base
            try require(editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength), "typing position")
            if enabled { tab.toggleLiveSpelling(nil) }
            let began = ProcessInfo.processInfo.systemUptime
            for _ in 0..<40 { try require(editor.replaceSelection("a"), "simulated typing") }
            let elapsed = (ProcessInfo.processInfo.systemUptime - began) * 1000
            print("NOTE 082 40 source insertions live=\(enabled) bytes=\(editor.byteLength) elapsed_ms=\(elapsed)")
            check(
                service.requests.isEmpty && same(editor.text, base + String(repeating: "a", count: 40)),
                "no synchronous service request during a burst of literal edits")
        }
        try require(spinUntil("debounced result") { doc.liveSpelling?.ranges == [0..<4] }, "last revision checked")
        let requests = service.requests.count
        RunLoop.current.run(until: Date().addingTimeInterval(0.65))
        check(
            requests > 0 && requests <= 128 && service.requests.count == requests
                && service.requests.allSatisfy { $0.text.utf8.count <= 65536 && (1...128).contains($0.limit) },
            "bounded requests stop when idle")
        print(
            "NOTE 082 live service requests=\(requests) additional idle requests=\(service.requests.count - requests)")
        service.requests.removeAll()
        editor.beginUndoGroup(named: "Repeated edits")
        for _ in 0..<256 { try require(editor.replaceSelection("a"), "grouped editing") }
        editor.endUndoGroup()
        check(service.requests.isEmpty, "grouped edits never dispatch synchronous service work")
        try require(
            spinUntil("coalesced grouped edits") { doc.liveSpelling?.ranges == [0..<4] },
            "live spelling resumes after the group")
        let priorEpoch = doc.loadEpoch
        let replacement = Data(String(repeating: "New content.\r\n", count: 12000).utf8)
        service.requests.removeAll()
        try doc.read(from: replacement, ofType: TextDocument.plainTextType)
        let afterLoad = editor.selectionSnapshot
        tab.nextLiveSpellingIssue(nil)
        check(
            doc.loadEpoch != priorEpoch && editor.byteLength > 128 * 1024
                && doc.liveSpelling?.ranges.isEmpty == true && editor.selectionSnapshot == afterLoad
                && sci(editor, indicator, 28, 0) == 0 && editor.utf8Data == replacement && sci(editor, canUndo) == 0,
            "immediate navigation after an oversized reload cannot follow old marks or change the new source")
        check(tab.validateMenuItem(toggle) && toggle.state == .on, "can still turn off live spelling above its limit")
        tab.toggleLiveSpelling(nil)
        check(
            doc.liveSpelling == nil && service.requests.isEmpty, "disable after reload without checking oversized text")
        check(!service.unexpected, "live checks never request guesses, learn or ignore")
    }
}

extension DocumentChecks {
    /// DS-70–74, DS-97, DS-100, DS-107. Query only the app veto, never the Mac dictionary.
    @MainActor private static func systemReplacementChecks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var library = SnippetLibrary()
        library.snippets = [.init(name: "Reserved", body: "synthetic")]
        let snippets = AppStorage.url(.snippets, under: folder)
        try library.encoded().write(to: snippets)
        let settings = SettingsController(
            url: AppStorage.url(.settings, under: folder), onApply: EditorSettingsApplication.apply)
        let prior = EditorServices.current
        var services = prior ?? EditorServices()
        services.settingsProvider = { settings }
        EditorServices.current = services
        defer { EditorServices.current = prior }
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { doc.close() }
        let tab = try requireValue(doc.presentation, "087 Source tab")
        let window = try requireValue(tab.hostWindow, "087 host window")
        let editor = tab.activeEditor
        try require(window.makeFirstResponder(editor), "087 Source responder")
        check(editor.allowsSystemReplacement == nil, "087 no typing hook by default")
        var value = settings.value
        value.systemTextReplacements = true
        try settings.save(value)
        try require(
            spinUntil("087 reserved names ready") { settings.replacementSnippets.permits("sample") },
            "087 snippet index loads without consulting Mac replacements")
        let allow = try requireValue(editor.allowsSystemReplacement, "087 applies to the open Source editor")
        func eligible(_ source: String, _ token: String = "sample") -> Bool {
            editor.text = source
            return allow(token, NSRange(location: editor.byteLength - token.utf8.count, length: token.utf8.count))
        }
        check(eligible("📕 cafe\u{301} sample") && eligible("文 語", "語"), "087 Unicode prose uses UTF-8 positions")
        check(!eligible("A reserved", "reserved"), "087 a saved snippet name wins before system lookup")
        check(!allow("reserved", NSRange(location: Int.max, length: 8)), "087 stale range is harmless")
        doc.noteAppliedLanguage("swift")
        check(!eligible("sample"), "087 code language blocks plain-looking text")
        doc.noteAppliedLanguage("markdown")
        check(eligible("Title\r\n\r\nA sample"), "087 ordinary Markdown prose")
        for source in [
            "```swift\nsample", "~~~\nsample", "    sample", "\tsample", "`x sample", "[label sample",
            "---\ntitle sample", "<pre>\nsample", "data = sample", "let x = \" sample", "| example | sample",
            "https://example.test sample", "/*\nsample", "Here $ sample"
        ] {
            check(!eligible(source), "087 literal or ambiguous context stays unchanged")
        }
        check(
            eligible("ABC\nsample") && !eligible("```\nsample"), "087 same-length prefix edit invalidates eligibility")
        check(eligible("- Prose sample"), "087 regular Markdown list prose is eligible")
        for source in ["-     sample", "1.     sample", "*     sample", "- 2.     sample"] {
            check(!eligible(source), "087 indented list code vetoes system lookup")
        }
        check(!eligible(String(repeating: "a", count: 4096) + " sample"), "087 oversized line skipped")
        let long = String(repeating: "A paragraph.\n", count: 5000)
        check(!eligible(long + long + "sample"), "087 oversized source skipped")
        let start = ContinuousClock.now
        var accepted = eligible(long + "sample")
        for _ in 0..<100 {
            accepted = allow("sample", NSRange(location: editor.byteLength - 6, length: 6)) && accepted
        }
        print("TIMING 087 65,006 bytes, 101 Source policy calls \(start.duration(to: .now))")
        check(accepted, "087 bounded long prose remains eligible")
        settings.replacementSnippets.publishing = true
        check(!eligible("sample"), "087 replacement pauses during snippet import")
        settings.replacementSnippets.publishing = false
        try Data("invalid".utf8).write(to: snippets)
        settings.refreshReplacementSnippets()
        check(!eligible("sample"), "087 pending or invalid snippet index fails closed")
        value.systemTextReplacements = nil
        try settings.save(value)
        check(
            editor.allowsSystemReplacement == nil && doc.replacementPrefix == nil,
            "087 switching off retires the typing hook and context")
    }
}
