// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Both ranges are UTF-8 offsets in the original submitted passage. DS-90, DS-97, DS-100, DS-107.
struct GrammarIssue: Sendable, Equatable {
    let sentence: Range<Int>
    let range: Range<Int>
    let explanation: String
    let corrections: [String]

    enum Failure: Error { case invalidResult, limit }
    static let maximumIssues = 32
    static let maximumBytes = 64 * 1024

    /// AppKit supplies a UTF-16 sentence and details relative to that sentence.
    /// Validate the whole batch, even details without a usable description.
    nonisolated static func details(_ details: [[String: Any]], sentence: NSRange, in text: String) throws
        -> [GrammarIssue]
    {
        try Task.checkCancellation()
        guard text.utf8.count <= maximumBytes, details.count <= maximumIssues else { throw Failure.limit }
        guard let context = SpellingIssue.byteRange(sentence, in: text) else { throw Failure.invalidResult }
        var positions: [(range: NSRange, item: [String: Any])] = []
        for item in details {
            var relative = NSRange(location: 0, length: sentence.length)
            if let value = item[NSGrammarRange] {
                guard let boxed = value as? NSValue,
                    strcmp(boxed.objCType, NSValue(range: relative).objCType) == 0
                else { throw Failure.invalidResult }
                relative = boxed.rangeValue
            }
            guard relative.location >= 0, relative.location < sentence.length, relative.length > 0,
                relative.length <= sentence.length - relative.location
            else { throw Failure.invalidResult }
            positions.append((NSRange(location: sentence.location + relative.location, length: relative.length), item))
        }
        positions.sort { $0.range.location < $1.range.location }
        guard let targets = SpellingIssue.byteRanges(positions.map(\.range), in: text) else {
            throw Failure.invalidResult
        }
        var issues: [GrammarIssue] = []
        for (entry, target) in zip(positions, targets) {
            try Task.checkCancellation()
            let item = entry.item
            guard let message = item[NSGrammarUserDescription] as? String,
                (1...4096).contains(message.utf8.count),
                message.rangeOfCharacter(from: .controlCharacters) == nil,
                !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            var options: [String] = []
            // An absent range denotes the whole sentence. It is safe to explain but
            // never treat an unscoped word suggestion as a sentence replacement.
            if item[NSGrammarRange] != nil, target != context, target.count <= 256,
                let suggestions = item[NSGrammarCorrections] as? NSArray
            {
                let original = text.utf8.dropFirst(target.lowerBound).prefix(target.count)
                for case let suggestion as String in suggestions.prefix(12) {
                    guard (1...256).contains(suggestion.utf8.count),
                        suggestion.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                        !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        !original.elementsEqual(suggestion.utf8),
                        !options.contains(suggestion)
                    else { continue }
                    options.append(suggestion)
                }
            }
            issues.append(GrammarIssue(sentence: context, range: target, explanation: message, corrections: options))
        }
        return issues
    }
}

extension NativeSpellingService {
    /// Check only the supplied prose. Do not change checker preferences or ask for rewrites.
    func grammar(_ text: String, language: String?) async throws -> [GrammarIssue] {
        try Task.checkCancellation()
        guard text.utf8.count <= GrammarIssue.maximumBytes else { throw GrammarIssue.Failure.limit }
        guard !text.isEmpty else { return [] }
        defer { withExtendedLifetime(self) {} }
        return try await ProofreadingWorker.run { [tag] checker in
            let available = checker.availableLanguages
            guard !available.isEmpty else { throw ProofreadingWorker.Failure.unavailable }
            let dictionary = try language.map {
                try ProofreadingWorker.resolve($0, in: text, available: available)
            }
            let length = text.utf16.count
            var cursor = 0
            var issues: [GrammarIssue] = []
            for _ in 0..<GrammarIssue.maximumIssues {
                try Task.checkCancellation()
                if cursor == length || issues.count == GrammarIssue.maximumIssues { return issues }
                var raw: NSArray?
                let sentence = checker.checkGrammar(
                    of: text, startingAt: cursor, language: dictionary,
                    wrap: false, inSpellDocumentWithTag: tag, details: &raw)
                try Task.checkCancellation()
                if sentence.location == NSNotFound { return issues }
                guard sentence.location >= cursor, sentence.location < length, sentence.length > 0,
                    sentence.length <= length - sentence.location, let raw, raw.count <= GrammarIssue.maximumIssues,
                    let entries = raw as? [[String: Any]]
                else { throw GrammarIssue.Failure.invalidResult }
                let checked = try GrammarIssue.details(entries, sentence: sentence, in: text)
                issues.append(contentsOf: checked.prefix(GrammarIssue.maximumIssues - issues.count))
                cursor = NSMaxRange(sentence)
            }
            guard cursor == length || issues.count == GrammarIssue.maximumIssues else {
                throw GrammarIssue.Failure.limit
            }
            return issues
        }
    }
}
