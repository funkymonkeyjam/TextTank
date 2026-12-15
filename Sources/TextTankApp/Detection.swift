// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// A single ordinary Source selection. Direct review can reuse this without running a detector.
@MainActor struct DetectionSelection {
    static let maximumBytes = 32 * 1024
    let text: String
    let range: Range<Int>
    private let current: @MainActor () -> Bool

    init?(_ tab: EditorWindowController) {
        let editor = tab.activeEditor
        guard tab.canReviewSelection, let doc = tab.document as? TextDocument,
            let selected = editor.selectedText(upToBytes: UInt(Self.maximumBytes)),
            selected.utf8.count == editor.selectionEnd - editor.selectionStart, !selected.utf8.contains(0)
        else { return nil }
        text = selected
        range = editor.selectionStart..<editor.selectionEnd
        let epoch = doc.loadEpoch, revision = editor.revision, syntax = doc.languageIdentifier
        let selection = editor.selectionSnapshot
        current = { [weak tab, weak doc, weak editor] in
            guard let tab, let doc, let editor, tab.document === doc, tab.activeEditor === editor,
                tab.selectionReviewAvailable, doc.loadEpoch == epoch, doc.languageIdentifier == syntax,
                editor.revision == revision, editor.selectionSnapshot == selection
            else { return false }
            return editor.selectedText(upToBytes: UInt(Self.maximumBytes))?.utf8.elementsEqual(selected.utf8) == true
        }
    }

    func isCurrent() -> Bool { current() }
}

extension EditorWindowController {
    fileprivate var selectionReviewAvailable: Bool {
        guard !isRetired, !statusClosed, isActiveTab, isPresented, viewMode != .preview, !previewHasFocus,
            !CompareCommandScope.blocksWorkspace, !host.isMutatingGroups, !host.tabCommands.isBusy,
            !host.tabCommands.isTerminating, !host.tabCommands.isReopening,
            let doc = document as? TextDocument, doc.isOpen, !doc.isHeldForQuit, !doc.hasPendingRelocation,
            EditorLifetime.isOpen(activeEditor), activeEditor.window === hostWindow,
            activeEditor.selectionCount == 1, !activeEditor.selectionIsRectangular,
            (activeEditor.rotorTextView as? NSTextInputClient)?.hasMarkedText() != true
        else { return false }
        return (1...DetectionSelection.maximumBytes).contains(activeEditor.selectionEnd - activeEditor.selectionStart)
    }

    var canReviewSelection: Bool {
        sourceOwnsCommandFocus && selectionReviewAvailable && hostWindow?.firstResponder === activeEditor.rotorTextView
    }

    var canDetectInformation: Bool {
        guard canReviewSelection, let doc = document as? TextDocument, doc.deferredLargeFileLanguage == nil,
            doc.editor.byteLength <= ProseSnapshot.limit,
            doc.structureGrammar == nil || doc.structureGrammar == "markdown"
        else { return false }
        return doc.languageIdentifier == LanguageProfile.plainTextID || doc.languageIdentifier == "markdown"
    }
}

struct DetectedInformation: Sendable {
    enum Kind: Sendable {
        case date(Date)
        case phone
        case address
        case web(URL?)
    }
    let value: String
    let kind: Kind

    init?(_ result: NSTextCheckingResult, in passage: String, source: Data, offset: Int) {
        guard result.range.length > 0, let range = Range(result.range, in: passage) else { return nil }
        let exact = String(passage[range])
        guard exact.utf8.count <= 2047,
            !exact.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
            })
        else { return nil }
        value = exact
        switch result.resultType {
        case .date:
            guard let date = result.date else { return nil }
            kind = .date(date)
        case .phoneNumber:
            guard (7...15).contains(exact.filter(\.isNumber).count) else { return nil }
            kind = .phone
        case .address:
            kind = .address
        case .link:
            guard let scheme = result.url?.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
                return nil
            }
            // A selection edge, Markdown emphasis or omitted entity can split one URL.
            // Inspect only the adjacent source delimiters. Never offer a partial URL.
            let start = offset + passage.utf8.distance(from: passage.utf8.startIndex, to: range.lowerBound)
            let end = start + exact.utf8.count
            guard start == 0 || source[start - 1] <= 32,
                end == source.count || source[end] <= 32
                    || ([33, 44, 46, 59].contains(source[end]) && (end + 1 == source.count || source[end + 1] <= 32))
            else { return nil }
            // Never launch a normalized, inferred or hidden destination.
            if let raw = MarkdownWebLinkPaste.webURL(exact), raw.utf8.elementsEqual(exact.utf8),
                let url = URL(string: raw), result.url?.absoluteString.utf8.elementsEqual(raw.utf8) == true
            {
                kind = .web(url)
            } else {
                kind = .web(nil)
            }
        default: return nil
        }
    }
}

/// Native detection may finish after cancellation. Serialize work and never retain a document in this actor.
actor InformationDetector {
    static let shared = InformationDetector()
    struct Findings: Sendable {
        var items: [DetectedInformation] = []
        var partial = false
    }

    func scan(_ source: Data, selection: Range<Int>) throws -> Findings {
        try Task.checkCancellation()
        let ranges = try ProseRanges.collect(source, markdown: true, detecting: selection)
        let types: NSTextCheckingResult.CheckingType = [.date, .phoneNumber, .address, .link]
        let detector = try NSDataDetector(types: types.rawValue)
        var output = Findings()
        for span in ranges {
            try Task.checkCancellation()
            let passage = try Self.text(source, span: span, selection: selection)
            // One combined detector lets Foundation adjudicate overlaps, e.g. digits inside a URL.
            var end = 0
            for match in detector.matches(in: passage, range: NSRange(location: 0, length: passage.utf16.count)) {
                try Task.checkCancellation()
                guard match.range.location >= end,
                    let item = DetectedInformation(match, in: passage, source: source, offset: span.lowerBound)
                else { continue }
                if output.items.count == 64 {
                    output.partial = true
                    return output
                }
                end = NSMaxRange(match.range)
                output.items.append(item)
            }
        }
        return output
    }

    private static func text(_ source: Data, span: Range<Int>, selection: Range<Int>) throws -> String {
        guard span.lowerBound >= selection.lowerBound, span.upperBound <= selection.upperBound,
            let passage = String(data: source[span], encoding: .utf8)
        else { throw DocumentActionError.changeRejected }
        return passage
    }
}
