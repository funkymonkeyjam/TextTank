// SPDX-License-Identifier: GPL-3.0-or-later
import EditorBridge
import Foundation
import TextTankCore

/// AppKit expects a range in the document's UTF-16 coordinates.
struct RotorTarget: Equatable {
    let label: String
    let range: NSRange
}

/// DS-70, DS-97, DS-100, DS-107. One view's last query. No subscription, parsing,
/// document retention or additional work on the typing path.
@MainActor final class RotorIndex {
    private weak var snapshot: TTStructureSnapshot?
    private var names: [RotorTarget] = []
    private weak var binding: LanguageServerDocument?
    private var publication: UInt = 0
    private var messages: [RotorTarget] = []

    func structure(_ doc: TextDocument, headings: Bool) -> [RotorTarget] {
        guard doc.isOpen, doc.deferredLargeFileLanguage == nil, doc.editor.byteLength <= 64 * 1024,
            let grammar = doc.structureGrammar, headings == (grammar == "markdown"),
            EditorServices.current?.languages?.customizedFunctionLists.contains(doc.languageIdentifier) != true,
            let tree = doc.structureMap, TTStructureSnapshot.supportsDefinitionNames(grammar: grammar)
        else { return [] }
        if snapshot !== tree {
            names = Self.readNames(doc, tree: tree, headings: headings)
            snapshot = tree
        }
        return names
    }

    private static func readNames(_ doc: TextDocument, tree: TTStructureSnapshot, headings: Bool) -> [RotorTarget] {
        // The callable scopes in declarationLocations omit classes and other symbols.
        // Reuse the Function List name query on the current tree, including its text predicates.
        guard let bytes = doc.editor.checkedUTF8Data,
            let spans = tree.definitionNameRanges(in: bytes, progress: Progress(totalUnitCount: 1)),
            spans.count <= 2048,
            let symbols = try? LanguageFunctions.symbols(
                in: String(decoding: bytes, as: UTF8.self), byteRanges: spans.map(\.rangeValue))
        else { return [] }
        let titles = headings ? doc.markdownHeadings : []
        var next = 0
        return symbols.enumerated().map { index, symbol in
            var label = symbol.name
            if next < titles.count {
                let line = doc.editor.physicalLineRange(at: spans[index].rangeValue.location)
                if titles[next].byte == line.location {
                    if !titles[next].title.isEmpty { label = titles[next].title }
                    next += 1
                }
            }
            return RotorTarget(label: displayName(label), range: symbol.range)
        }
    }

    func diagnostics(_ doc: TextDocument) -> [RotorTarget] {
        guard let current = doc.languageDocument, current.hasCurrentDiagnostics(for: doc) else { return [] }
        if binding !== current || publication != current.diagnosticPublication {
            let confirmed = current.diagnostics.filter(\.locationConfirmed).sorted {
                $0.span.location < $1.span.location
            }
            messages = Self.readMessages(confirmed, editor: doc.editor)
            binding = current
            publication = current.diagnosticPublication
        }
        return messages
    }

    // Bound what VoiceOver has to announce, without shortening the actual text target.
    static func displayName(_ name: String) -> String {
        guard name.utf8.count > 512 else { return WorkspaceReferencePresentation.singleLine(name) }
        var prefix = ""
        for character in name {
            guard prefix.utf8.count + character.utf8.count <= 512 else { break }
            prefix.append(character)
        }
        return WorkspaceReferencePresentation.singleLine(prefix) + "…"
    }

    private static func readMessages(_ rows: [LanguageServerDocument.Diagnostic], editor: TTEditor) -> [RotorTarget] {
        guard !rows.isEmpty, let bytes = editor.checkedUTF8Data else {
            return []
        }
        // Diagnostics can overlap or be zero-width. Visit each endpoint in byte order
        // so 256 late-file diagnostics never scan the same 2 MiB prefix 256 times.
        let endpoints = Set(rows.flatMap { [$0.span.location, NSMaxRange($0.span)] })
        var offsets: [Int: Int] = [:]
        var start = 0, units = 0
        for end in endpoints.sorted() {
            guard end >= start, end <= bytes.count else { return [] }
            units += String(decoding: bytes[start..<end], as: UTF8.self).utf16.count
            offsets[end] = units
            start = end
        }
        return rows.compactMap { row in
            guard let lower = offsets[row.span.location], let upper = offsets[NSMaxRange(row.span)] else { return nil }
            let title = displayName(row.title)
            return RotorTarget(label: title + " · " + row.detail, range: NSRange(lower..<upper))
        }
    }
}
