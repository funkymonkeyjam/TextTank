// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import NaturalLanguage

@MainActor protocol SpellingService: AnyObject {
    var proofreadingLanguages: [String] { get }
    func grammar(_ text: String, language: String?) async throws -> [GrammarIssue]
    func check(_ text: String, from byte: Int) async throws -> SpellingIssue?
    func check(_ text: String, from byte: Int, language: String?) async throws -> SpellingIssue?
    func misspellings(_ text: String, language: String?, limit: Int) async throws -> [Range<Int>]
    func learn(_ word: String)
    func ignore(_ word: String)
}

extension SpellingService {
    func grammar(_ text: String, language: String?) async throws -> [GrammarIssue] {
        throw ProofreadingWorker.Failure.unavailable
    }
    var proofreadingLanguages: [String] { [] }
    func check(_ text: String, from byte: Int, language: String?) async throws -> SpellingIssue? {
        try await check(text, from: byte)
    }
    func misspellings(_ text: String, language: String?, limit: Int) async throws -> [Range<Int>] {
        throw ProofreadingWorker.Failure.unavailable
    }
}

/// DS-97, DS-100, DS-107. The explicit-language AppKit methods are synchronous.
/// Serialize calls away from the editor, cap outstanding requests across documents and
/// discard cancelled work on either side of a system call that cannot be interrupted.
actor ProofreadingWorker {
    private static let shared = ProofreadingWorker()
    @MainActor private static var outstanding = 0
    enum Failure: Error { case busy, unavailable }

    @MainActor static func run<T: Sendable>(_ action: @Sendable (NSSpellChecker) throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard outstanding < 8 else { throw Failure.busy }
        outstanding += 1
        defer { outstanding -= 1 }
        let result = try await shared.perform(action)
        try Task.checkCancellation()
        return result
    }

    private func perform<T: Sendable>(_ action: @Sendable (NSSpellChecker) throws -> T) throws -> T {
        try Task.checkCancellation()
        return try action(.shared)
    }

    /// Automatic detection chooses an installed variant in the checker's preference order.
    /// An explicit choice never falls back to a different dictionary or changes shared settings.
    static func resolve(_ requested: String, in text: String, available: [String]) throws -> String {
        guard requested == "auto" else {
            guard available.contains(requested) else { throw Failure.unavailable }
            return requested
        }
        guard text.utf8.count <= 64 * 1024,
            let detected = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue,
            let code = Locale.Language(identifier: detected).languageCode,
            let installed = available.first(where: { Locale.Language(identifier: $0).languageCode == code })
        else { throw Failure.unavailable }
        return installed
    }
}

struct SpellingIssue: Sendable {
    let range: Range<Int>
    let word: String
    let suggestions: [String]

    /// Never round an AppKit UTF-16 range into an adjacent Scintilla character.
    static func byteRange(_ range: NSRange, in text: String) -> Range<Int>? {
        byteRanges([range], in: text)?.first
    }

    /// Advance through the UTF-16 view once. Reject the entire batch on a split
    /// character, an overlap or an out-of-order result, even after valid issues.
    static func byteRanges(_ ranges: [NSRange], in text: String) -> [Range<Int>]? {
        let units = text.utf16
        let count = units.count
        var index = text.startIndex
        var consumed = 0
        var result: [Range<Int>] = []
        for range in ranges {
            guard range.location >= consumed, range.location < count,
                range.length > 0, range.length <= count - range.location
            else { return nil }
            let start = units.index(index, offsetBy: range.location - consumed)
            index = units.index(start, offsetBy: range.length)
            guard let lower = start.samePosition(in: text), let upper = index.samePosition(in: text) else { return nil }
            let offset = text.utf8.distance(from: text.startIndex, to: lower)
            result.append(offset..<(offset + text.utf8.distance(from: lower, to: upper)))
            consumed = NSMaxRange(range)
        }
        return result
    }
}

/// One service per document. Cloned views share Ignore, and Learn is an explicit system-wide choice.
@MainActor final class NativeSpellingService: SpellingService {
    static let scopeLimit = 1_048_576
    private static let windowBytes = 64 * 1024
    let tag = NSSpellChecker.uniqueSpellDocumentTag()

    isolated deinit { NSSpellChecker.shared.closeSpellDocument(withTag: tag) }

    var proofreadingLanguages: [String] { NSSpellChecker.shared.availableLanguages }

    func learn(_ word: String) { NSSpellChecker.shared.learnWord(word) }

    func ignore(_ word: String) { NSSpellChecker.shared.ignoreWord(word, inSpellDocumentWithTag: tag) }

    private enum Failure: Error { case invalidScope, invalidResult, unavailable }

    /// A live pass receives only one admitted prose span. Never ask for guesses
    /// or share partial marks after a cancellation or invalid dictionary result.
    func misspellings(_ text: String, language: String?, limit: Int) async throws -> [Range<Int>] {
        try Task.checkCancellation()
        guard text.utf8.count <= Self.windowBytes, (0...128).contains(limit) else { throw Failure.invalidScope }
        guard !text.isEmpty, limit > 0 else { return [] }
        defer { withExtendedLifetime(self) {} }
        return try await ProofreadingWorker.run { [tag] checker in
            let available = checker.availableLanguages
            guard !available.isEmpty else { throw ProofreadingWorker.Failure.unavailable }
            let length = text.utf16.count
            var ranges: [NSRange] = []
            if let language {
                if language == "auto" && !text.contains(where: { $0.isLetter }) { return [] }
                let installed = try ProofreadingWorker.resolve(language, in: text, available: available)
                // This API returns one issue at a time. Keep the same input and
                // advance the cursor instead of copying and rescanning suffixes.
                var cursor = 0
                while cursor < length && ranges.count < limit {
                    try Task.checkCancellation()
                    let range = checker.checkSpelling(
                        of: text, startingAt: cursor, language: installed, wrap: false, inSpellDocumentWithTag: tag,
                        wordCount: nil)
                    if range.location == NSNotFound { break }
                    guard range.location >= cursor, range.location < length,
                        range.length > 0, range.length <= length - range.location
                    else { throw Failure.invalidResult }
                    ranges.append(range)
                    cursor = NSMaxRange(range)
                }
            } else {
                // Unified checking follows the Mac's automatic-language setting.
                try Task.checkCancellation()
                let results = checker.check(
                    text, range: NSRange(location: 0, length: length),
                    types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil,
                    inSpellDocumentWithTag: tag, orthography: nil, wordCount: nil)
                ranges = results.lazy.filter { $0.resultType == .spelling }.prefix(limit).map { $0.range }
            }
            try Task.checkCancellation()
            guard let spans = SpellingIssue.byteRanges(ranges, in: text), spans.allSatisfy({ $0.count <= 256 })
            else { throw Failure.invalidResult }
            return spans
        }
    }

    func check(_ text: String, from byte: Int) async throws -> SpellingIssue? {
        try await check(text, from: byte, language: nil)
    }

    func check(_ text: String, from byte: Int, language: String?) async throws -> SpellingIssue? {
        try Task.checkCancellation()
        defer { withExtendedLifetime(self) {} }
        let bytes = text.utf8
        guard bytes.count <= Self.scopeLimit, (0...bytes.count).contains(byte),
            let start = String.Index(bytes.index(bytes.startIndex, offsetBy: byte), within: text)
        else { throw Failure.invalidScope }
        guard start < text.endIndex else { return nil }
        guard !proofreadingLanguages.isEmpty else { throw Failure.unavailable }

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
            if let issue = try await firstIssue(in: window, startingAt: minimum, language: language) {
                return SpellingIssue(
                    range: (offset + issue.range.lowerBound)..<(offset + issue.range.upperBound),
                    word: issue.word, suggestions: issue.suggestions)
            }
            lower = upper
        }
        try Task.checkCancellation()
        return nil
    }

    private func firstIssue(in text: String, startingAt minimum: Int, language: String?) async throws -> SpellingIssue?
    {
        // Keep the system-default 081 request. An orthography hint on that request
        // does not enforce a chosen language, so use checkSpelling for explicit choices.
        let systemRange: NSRange?
        if language == nil {
            systemRange = await firstMisspelling(in: text, startingAt: minimum)
            try Task.checkCancellation()
            guard systemRange != nil else { return nil }
        } else {
            systemRange = nil
        }
        return try await ProofreadingWorker.run { [tag] checker in
            let range: NSRange
            let dictionary: String?
            if let systemRange {
                range = systemRange
                dictionary = nil
            } else if let language {
                if language == "auto" && !text.contains(where: { $0.isLetter }) { return nil }
                let installed = try ProofreadingWorker.resolve(
                    language, in: text, available: checker.availableLanguages)
                dictionary = installed
                guard
                    let found = try Self.firstExplicitIssue(
                        checker, in: text, minimum: minimum, language: installed, tag: tag)
                else { return nil }
                range = found
            } else {
                throw Failure.invalidScope
            }
            guard let span = SpellingIssue.byteRange(range, in: text), span.count <= 256,
                let wordRange = Range(range, in: text)
            else { throw Failure.invalidResult }
            let word = String(text[wordRange])
            try Task.checkCancellation()
            let guesses =
                checker.guesses(forWordRange: range, in: text, language: dictionary, inSpellDocumentWithTag: tag) ?? []
            let suggestions = guesses.prefix(12).filter {
                (1...256).contains($0.utf8.count) && $0 != word
                    && $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            }
            return SpellingIssue(range: span, word: word, suggestions: suggestions)
        }
    }

    // Starting in the middle of a word can flag its suffix. Check from the token
    // boundary and skip preceding issues without wrapping around the window.
    private nonisolated static func firstExplicitIssue(
        _ checker: NSSpellChecker, in text: String, minimum: Int, language: String, tag: Int
    ) throws -> NSRange? {
        var cursor = 0
        let length = text.utf16.count
        for _ in 0..<256 {
            try Task.checkCancellation()
            let range = checker.checkSpelling(
                of: text, startingAt: cursor, language: language, wrap: false, inSpellDocumentWithTag: tag,
                wordCount: nil)
            if range.location == NSNotFound { return nil }
            guard range.location >= cursor, range.location < length,
                range.length > 0, range.length <= length - range.location
            else { throw Failure.invalidResult }
            if range.location >= minimum { return range }
            cursor = NSMaxRange(range)
            if cursor == length { return nil }
        }
        throw Failure.invalidScope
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
