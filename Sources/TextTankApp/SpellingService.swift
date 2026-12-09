// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

@MainActor protocol SpellingService: AnyObject {
    func check(_ text: String, from byte: Int) async throws -> SpellingIssue?
    func learn(_ word: String)
    func ignore(_ word: String)
}

struct SpellingIssue: Sendable {
    let range: Range<Int>
    let word: String
    let suggestions: [String]

    /// Never round an AppKit UTF-16 range into an adjacent Scintilla character.
    static func byteRange(_ range: NSRange, in text: String) -> Range<Int>? {
        let count = text.utf16.count
        guard range.location >= 0, range.location < count, range.length > 0,
            range.length <= count - range.location, let span = Range(range, in: text),
            span.lowerBound.samePosition(in: text) != nil, span.upperBound.samePosition(in: text) != nil
        else { return nil }
        let start = text.utf8.distance(from: text.startIndex, to: span.lowerBound)
        return start..<(start + text[span].utf8.count)
    }
}

/// One service per document. Cloned views share Ignore, and Learn is an explicit system-wide choice.
@MainActor final class NativeSpellingService: SpellingService {
    static let scopeLimit = 1_048_576
    private static let windowBytes = 64 * 1024
    private let tag = NSSpellChecker.uniqueSpellDocumentTag()

    isolated deinit { NSSpellChecker.shared.closeSpellDocument(withTag: tag) }

    func learn(_ word: String) { NSSpellChecker.shared.learnWord(word) }

    func ignore(_ word: String) { NSSpellChecker.shared.ignoreWord(word, inSpellDocumentWithTag: tag) }

    private enum Failure: Error { case invalidScope, invalidResult, unavailable }

    func check(_ text: String, from byte: Int) async throws -> SpellingIssue? {
        let bytes = text.utf8
        guard bytes.count <= Self.scopeLimit, (0...bytes.count).contains(byte),
            let start = String.Index(bytes.index(bytes.startIndex, offsetBy: byte), within: text)
        else { throw Failure.invalidScope }
        guard start < text.endIndex else { return nil }
        guard !NSSpellChecker.shared.availableLanguages.isEmpty else { throw Failure.unavailable }

        // Include the beginning of a word under the caret, then skip results starting before it.
        // Small requests bound AppKit's result array and allow cancellation between windows.
        var lower = start
        while lower > text.startIndex {
            let previous = text.index(before: lower)
            if text[previous].isWhitespace { break }
            lower = previous
            guard bytes.distance(from: lower, to: start) <= Self.windowBytes else { throw Failure.invalidScope }
        }
        while lower < text.endIndex {
            try Task.checkCancellation()
            var upper = text.endIndex
            if let limit = bytes.index(lower, offsetBy: Self.windowBytes, limitedBy: text.endIndex),
                limit != text.endIndex
            {
                // A byte cutoff can land inside an emoji or CRLF. Only a whole whitespace
                // character can delimit two independent checks without splitting a word.
                let candidates = text[lower...].indices.prefix { $0 < limit }
                guard let boundary = candidates.last(where: { text[$0].isWhitespace && text.index(after: $0) <= limit })
                else {
                    throw Failure.invalidScope
                }
                upper = text.index(after: boundary)
            }
            let window = String(text[lower..<upper])
            let offset = bytes.distance(from: text.startIndex, to: lower)
            let minimum = lower < start ? text[lower..<start].utf16.count : 0
            if let range = await firstMisspelling(in: window, startingAt: minimum) {
                try Task.checkCancellation()
                guard let span = SpellingIssue.byteRange(range, in: window), span.count <= 256,
                    let wordRange = Range(range, in: window)
                else { throw Failure.invalidResult }
                let word = String(window[wordRange])
                let guesses =
                    NSSpellChecker.shared.guesses(
                        forWordRange: range, in: window, language: nil, inSpellDocumentWithTag: tag) ?? []
                let suggestions = guesses.prefix(12).filter {
                    (1...256).contains($0.utf8.count) && $0 != word
                        && $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
                }
                return SpellingIssue(
                    range: (offset + span.lowerBound)..<(offset + span.upperBound), word: word, suggestions: suggestions
                )
            }
            lower = upper
        }
        try Task.checkCancellation()
        return nil
    }

    private func firstMisspelling(in text: String, startingAt minimum: Int) async -> NSRange? {
        await withCheckedContinuation { continuation in
            NSSpellChecker.shared.requestChecking(
                of: text, range: NSRange(location: 0, length: text.utf16.count),
                types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil, inSpellDocumentWithTag: tag
            ) { @Sendable _, results, _, _ in
                let first = results.first { $0.resultType == .spelling && $0.range.location >= minimum }
                continuation.resume(returning: first?.range)
            }
        }
    }
}
