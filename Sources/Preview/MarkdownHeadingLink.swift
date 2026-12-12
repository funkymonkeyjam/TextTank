// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

struct MarkdownHeading: Sendable {
    let title: String
    let fragment: String
    let byte: Int

    static func read(_ tree: TTStructureSnapshot?, bytes: Data, progress: Progress) -> [Self] {
        index(tree, bytes: bytes, progress: progress, requireComplete: false) ?? []
    }

    static func index(_ tree: TTStructureSnapshot?, bytes: Data, progress: Progress, requireComplete: Bool) -> [Self]? {
        guard bytes.count <= SizePolicy.standard.functionNavigation,
            let ranges = tree?.definitionNameRanges(in: bytes, progress: progress)
        else { return nil }
        var headings: [Self] = []
        var used = Set<String>()
        var nextSuffix: [String: Int] = [:]
        for value in ranges {
            if progress.isCancelled { return nil }
            let range = value.rangeValue
            guard range.length <= 512, NSMaxRange(range) <= bytes.count,
                let raw = String(data: bytes[range.location..<NSMaxRange(range)], encoding: .utf8)
            else {
                if requireComplete { return nil }
                continue
            }
            let title = MarkdownRenderer.headingTitle(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let stem = String(
                title.lowercased().compactMap { char -> Character? in
                    if char.isWhitespace { return "-" }
                    if char.isLetter || char.isNumber || char == "-" || char == "_" { return char }
                    return nil
                })
            let base = stem.isEmpty ? "section" : stem
            var slug = base
            var suffix = nextSuffix[base, default: 1]
            while !used.insert(slug).inserted {
                slug = "\(base)-\(suffix)"
                suffix += 1
            }
            nextSuffix[base] = suffix
            var start = range.location
            while start > 0 && bytes[start - 1] != 10 && bytes[start - 1] != 13 { start -= 1 }
            headings.append(Self(title: title, fragment: slug, byte: start))
        }
        return headings
    }
}

struct MarkdownHeadingLink: Codable {
    let file: URL
    let fragment: String
    let title: String

    private static let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    static let pasteboardType = NSPasteboard.PasteboardType("app.texttank.markdown-heading-link")

    func markup(relativeTo source: URL?) -> String {
        // Existing structured pasteboards carry this exact fallback. Keep their representation stable.
        let label = title.reduce(into: "") { text, char in
            if "\\[]`*_!<>".contains(char) { text.append("\\") }
            text.append(char)
        }
        return "[\(label)](\(Self.destination(file: file, source: source, fragment: fragment)))"
    }

    static func destination(file: URL, source: URL?, fragment: String?) -> String {
        var path = [file.lastPathComponent]
        if let source {
            let folder = source.standardizedFileURL.deletingLastPathComponent().pathComponents
            let target = file.standardizedFileURL.pathComponents
            let common = zip(folder, target).prefix { $0.utf8.elementsEqual($1.utf8) }.count
            path = Array(repeating: "..", count: folder.count - common) + Array(target.dropFirst(common))
            if fragment != nil, source.standardizedFileURL == file.standardizedFileURL { path = [] }
        }
        let pathText = path.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
            .joined(separator: "/")
        guard let fragment else { return pathText }
        return pathText + "#" + (fragment.addingPercentEncoding(withAllowedCharacters: allowed) ?? fragment)
    }

    static func markup(file: URL, source: URL?, fragment: String?, label: String) -> String {
        var escaped = ""
        for scalar in label.unicodeScalars {
            if "\\[]`*_!<>&~|".unicodeScalars.contains(scalar) { escaped.append("\\") }
            escaped.unicodeScalars.append(scalar)
        }
        return "[\(escaped)](\(destination(file: file, source: source, fragment: fragment)))"
    }

    static func resolve(_ address: String, from source: URL?) -> (URL, String)? {
        guard address.utf8.count <= 8192, let source, source.isFileURL,
            let parts = URLComponents(string: address), parts.scheme == nil,
            parts.host == nil, parts.query == nil, let fragment = parts.fragment, !fragment.isEmpty,
            !parts.path.hasPrefix("/"), !parts.path.contains("\\"),
            !parts.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        let file = parts.path.isEmpty ? source : source.deletingLastPathComponent().appendingPathComponent(parts.path)
        guard PreviewKind.kind(languageID: "", fileExtension: file.pathExtension) == .markdown else { return nil }
        return (file.standardizedFileURL, fragment)
    }
}

extension EditorWindowController {
    var currentMarkdownHeading: MarkdownHeading? {
        guard isActiveTab, sourceOwnsCommandFocus, let doc = document as? TextDocument, let file = doc.fileURL,
            previewKind == .markdown,
            PreviewKind.kind(languageID: "", fileExtension: file.pathExtension) == .markdown
        else { return nil }
        return doc.markdownHeadings.last { $0.byte <= activeEditor.selectionCaret }
    }

    @objc func copyLinkToHeading(_ sender: Any?) {
        guard let heading = currentMarkdownHeading, let file = (document as? TextDocument)?.fileURL,
            let board = RuntimeEnvironment.current.generalPasteboard()
        else { return }
        let link = MarkdownHeadingLink(file: file, fragment: heading.fragment, title: heading.title)
        let item = NSPasteboardItem()
        item.setString(link.markup(relativeTo: nil), forType: .string)
        if let data = try? JSONEncoder().encode(link) {
            item.setData(data, forType: MarkdownHeadingLink.pasteboardType)
        }
        board.clearContents()
        if board.writeObjects([item]) { showTransientStatus("Heading link copied.") }
    }

    func relativeHeadingLinkForPaste() -> String? {
        guard previewKind == .markdown, let file = (document as? TextDocument)?.fileURL,
            let board = RuntimeEnvironment.current.generalPasteboard(),
            let data = board.data(forType: MarkdownHeadingLink.pasteboardType), data.count <= 16384,
            let link = try? JSONDecoder().decode(MarkdownHeadingLink.self, from: data), link.file.isFileURL,
            board.string(forType: .string) == link.markup(relativeTo: nil)
        else { return nil }
        return link.markup(relativeTo: file)
    }

    func followHeadingLink(_ address: String, from block: Range<Int>) {
        guard host.active === self, previewKind == .markdown,
            let (file, fragment) = MarkdownHeadingLink.resolve(address, from: (document as? TextDocument)?.fileURL),
            let browser = EditorServices.current?.workspaceBrowser
        else { return }
        let editor = activeEditor
        if !block.contains(editor.selectionCaret) {
            _ = editor.setSelectionAnchor(block.lowerBound, caret: block.lowerBound)
        }
        let origin = VisitedPlace(self)
        do {
            guard let doc = try browser.openOfferingEncoding(file),
                let target = host.presentation(for: doc.runtimeID)
            else { return }
            let revision = doc.editor.revision, epoch = doc.loadEpoch
            let request = UUID(), destination = target.activeEditor
            let selection = destination.selectionGeneration
            target.headingLinkRequest = request
            func jump(_ headings: [MarkdownHeading]) {
                guard host.active === target, target.headingLinkRequest == request, target.activeEditor === destination,
                    destination.selectionGeneration == selection, doc.isOpen, doc.editor.revision == revision,
                    doc.loadEpoch == epoch
                else {
                    return
                }
                guard let heading = headings.first(where: { $0.fragment == fragment }) else {
                    target.showTransientStatus("Heading “\(fragment)” could not be found.")
                    return
                }
                target.revealSource()
                EditorLifetime.activate(destination)
                let move = { destination.setSelectionAnchor(heading.byte, caret: heading.byte) }
                let moved =
                    EditorServices.current?.macros?.unrecordedJump(
                        in: destination, reason: "Heading links are not recorded in macros yet.", move) ?? move()
                if moved, target.viewMode != .source {
                    target.previewCoordinator?.revealHeading(
                        line: destination.historyLine(at: heading.byte) - 1, revision: revision)
                }
                if moved, origin != VisitedPlace(target) { host.visitHistory.depart(origin) }
                target.refreshStatusDetails()
            }
            guard doc.editor.byteLength <= SizePolicy.standard.functionNavigation else {
                target.showTransientStatus("This file exceeds the heading navigation size limit.")
                return
            }
            if doc.structureMap != nil, doc.structureGrammar == "markdown" {
                jump(doc.markdownHeadings)
                return
            }
            guard let bytes = doc.editor.checkedUTF8Data else { return }
            Task { @MainActor in
                let headings = await Task.detached(priority: .userInitiated) {
                    let progress = Progress(totalUnitCount: 1)
                    let tree = TTStructureSnapshot.parse(
                        grammar: "markdown", bytes: bytes, previous: nil, prefix: 0, suffix: 0, progress: progress)
                    return MarkdownHeading.read(tree, bytes: bytes, progress: progress)
                }.value
                jump(headings)
            }
        } catch { showTransientStatus(error.localizedDescription) }
    }
}
