// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor enum ReferenceSearchChecks {
    private static func finish<T>(_ work: @escaping @MainActor () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { @MainActor in
            do { result = .success(try await work()) } catch { result = .failure(error) }
        }
        try require(spinUntil(timeout: 15, "reference result") { result != nil }, "reference operation completed")
        return try requireValue(result, "reference operation outcome").get()
    }

    static func run(_ root: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = TextDocument.canonicalDiskURL(root).appendingPathComponent("Links", isDirectory: true)
        let subfolder = folder.appendingPathComponent("Notes", isDirectory: true)
        try fs.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("A # % 雪.md")
        let source = subfolder.appendingPathComponent("Report.markdown")
        let destination = MarkdownHeadingLink.destination(file: target, source: source, fragment: "same-1")
        let whole = MarkdownHeadingLink.destination(file: target, source: source, fragment: nil)
        let resolved = try requireValue(
            ReferenceSearch.resolve(destination, from: source, root: folder), "relative Markdown address")
        check(
            resolved.file.path.utf8.elementsEqual(target.path.utf8) && resolved.fragment == "same-1",
            "escaped path and duplicate heading suffix round-trip")
        for address in [
            "#same-1", "/A.md#x", "//example/A.md#x", "https://example/A.md", "file:///A.md",
            "../../A.md", "%2e%2E/A.md", ".%2E/A.md", "%2e/A.md", "..%2FA.md", "A.md#x#y", "A.md?x",
            "A%00.md", "A%5C.md", "A%xx.md", "A//B.md"
        ] {
            check(
                ReferenceSearch.resolve(address, from: source, root: folder) == nil,
                "ignore unsafe, nonlocal or ambiguous address \(address)")
        }
        try Data("# Same\n# Same\n[self](#same-1)".utf8).write(to: target)
        let markup = "[the section](\(destination))"
        let content = "Intro 雪\r\nSee \(markup) now.\r\n[whole](\(whole))\r[other](\(whole)#same)\n"
        let saved = try FileCodec.encode(content, format: FileFormat(encoding: .utf16LE, bom: true))
        try saved.write(to: source)
        try Data(markup.utf8).write(to: subfolder.appendingPathComponent(".hidden.md"))
        try Data(markup.utf8).write(to: subfolder.appendingPathComponent("plain.txt"))
        try Data([0, 1, 2]).write(to: subfolder.appendingPathComponent("binary.md"))
        try Data(count: SizePolicy.standard.functionNavigation + 1).write(
            to: subfolder.appendingPathComponent("big.md"))
        try fs.createSymbolicLink(at: subfolder.appendingPathComponent("alias.md"), withDestinationURL: source)
        let hidden = subfolder.appendingPathComponent("invisible.md")
        try Data(markup.utf8).write(to: hidden)
        try require(chflags(hidden.path, UInt32(UF_HIDDEN)) == 0, "mark synthetic file hidden")
        try Data(markup.utf8).write(to: subfolder.appendingPathComponent(".\u{301}hidden.md"))
        let package = subfolder.appendingPathComponent("Private.bundle", isDirectory: true)
        try fs.createDirectory(at: package, withIntermediateDirectories: false)
        try Data(markup.utf8).write(to: package.appendingPathComponent("Inner.md"))
        let hard = subfolder.appendingPathComponent("hard.md")
        try Data(markup.utf8).write(to: hard)
        try fs.linkItem(at: hard, to: subfolder.appendingPathComponent("other.md"))
        func scan(_ fragment: String? = "same-1", progress: Progress = Progress(totalUnitCount: 1)) throws
            -> ReferenceSearch
        {
            try finish {
                try await ReferenceSearch.scan(root: folder, target: target, fragment: fragment, progress: progress)
            }
        }
        let initial = NSDocumentController.shared.documents.count
        let report = try scan()
        check(
            report.hits.count == 1 && report.scanned == 1 && report.skipped >= 9 && !report.limited,
            "one incoming Markdown file, with hidden, binary, oversized and linked items counted")
        let hit = try requireValue(report.hits.first, "a heading reference")
        check(
            hit.relative == "Notes/Report.markdown" && hit.line == 2 && hit.link.context.contains("See ")
                && Data(content.utf8)[hit.link.use] == Data(markup.utf8),
            "the exact use and sentence are editor UTF-8 ranges after a CRLF")
        let all = try scan(nil)
        check(all.hits.map(\.line) == [2, 3, 4], "file-wide references include whole files and both headings")
        let excluding = try finish {
            try await ReferenceSearch.scan(
                root: folder, target: target, fragment: nil, progress: Progress(totalUnitCount: 1), excluding: source)
        }
        check(excluding.hits.isEmpty, "the renamed target can be excluded from incoming repairs")
        let uncertain = subfolder.appendingPathComponent("Ambiguous.md")
        try Data("[possible](alias/../\(destination))".utf8).write(to: uncertain)
        let guarded = try scan()
        check(
            guarded.hits.count == 1 && guarded.skipped > report.skipped,
            "a path that could traverse a linked folder cannot identify a section")
        try fs.removeItem(at: uncertain)
        let cancelled = Progress(totalUnitCount: 1)
        cancelled.cancel()
        rejects("a cancelled scan cannot publish partial hits") { _ = try scan(progress: cancelled) }
        check(NSDocumentController.shared.documents.count == initial, "scans leave the registry untouched")
        var checks = 0
        rejects("an obsolete target cancels before publication") {
            _ = try finish {
                try await ReferenceSearch.open(hit) {
                    checks += 1
                    return checks == 1
                }
            }
        }
        check(checks == 2 && NSDocumentController.shared.documents.count == initial, "late rejection registers no tab")
        let document = try finish { try await ReferenceSearch.open(hit) }
        defer { if !document.isClosed { document.close() } }
        let pane = try requireValue(document.presentation, "reference presentation")
        check(
            document.editor.selectedText == markup && document.format == hit.format && !document.hasUnsavedState,
            "opening a closed UTF-16 source selects the exact link without editing")
        pane.clone(nil)
        let clone = try requireValue(pane.secondary, "reference clone")
        let unsaved = "[edited](\(destination))"
        _ = clone.setSelectionAnchor(0, caret: clone.byteLength)
        clone.replaceSelection(unsaved)
        let liveReport = try scan()
        let live = try requireValue(liveReport.hits.first, "edited reference")
        check(
            liveReport.hits.count == 1 && live.live?.id == document.runtimeID && live.line == 1,
            "the edited clone replaces disk text exactly once")
        let reused = try finish { try await ReferenceSearch.open(live) }
        check(
            reused === document && pane.activeEditor.selectedText == unsaved && document.hasUnsavedState,
            "Open uses the current live document and preserves its dirty state")
        _ = pane.activeEditor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(document.editor.checkedUTF8Data == Data(content.utf8), "the original edit is still next in Undo")
        rejects("an expired editor revision cannot navigate") {
            _ = try finish { try await ReferenceSearch.open(live) }
        }
        check(try Data(contentsOf: source) == saved, "scan and navigation preserve exact saved bytes")
        document.close()
        let current = try requireValue(try scan().hits.first, "cold reference before replacement")
        let renamed = folder.appendingPathComponent("Other", isDirectory: true)
        try fs.moveItem(at: subfolder, to: renamed)
        try fs.createSymbolicLink(at: subfolder, withDestinationURL: renamed)
        rejects("a substituted parent link cannot authorize an identical file") {
            _ = try finish { try await ReferenceSearch.open(current) }
        }
        try fs.removeItem(at: subfolder)
        try fs.moveItem(at: renamed, to: subfolder)
        try saved.write(to: source, options: .atomic)
        rejects("an identical replacement is a different source") {
            _ = try finish { try await ReferenceSearch.open(current) }
        }
        check(NSDocumentController.shared.documents.count == initial, "a stale cold hit opens no document")
        let prior = try requireValue(try scan().hits.first, "cold reference before root replacement")
        let moved = folder.deletingLastPathComponent().appendingPathComponent("Before", isDirectory: true)
        try fs.moveItem(at: folder, to: moved)
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        try fs.moveItem(at: moved.appendingPathComponent("Notes", isDirectory: true), to: subfolder)
        rejects("same source identity under a replaced workspace root is rejected") {
            _ = try finish { try await ReferenceSearch.open(prior) }
        }
        try bounds(in: folder.deletingLastPathComponent())
    }

    private static func bounds(in root: URL) throws {
        let folder = root.appendingPathComponent("Bounded", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("After.md")
        let references = String(repeating: "[a](After.md#b)\n\n", count: ReferenceSearch.maximumHits + 1)
        try Data(references.utf8).write(to: folder.appendingPathComponent("A.md"))
        let start = ProcessInfo.processInfo.systemUptime
        let report = try finish {
            try await ReferenceSearch.scan(
                root: folder, target: target, fragment: "b", progress: Progress(totalUnitCount: 1))
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("REFERENCE_SEARCH \(report.scanned) files, \(report.hits.count) results, \(elapsed * 1000) ms")
        check(
            report.limited && report.hits.count == ReferenceSearch.maximumHits,
            "a capped search reports partial coverage")
    }
}
