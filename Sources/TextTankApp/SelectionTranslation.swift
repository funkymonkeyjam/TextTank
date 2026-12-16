// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore
import Translation

/// Intentionally accepts only a language pair. No sample text is needed to discover resources.
struct TranslationProvider: Sendable {
    typealias Language = Locale.Language
    typealias Progress = @MainActor @Sendable (Int, Int) -> Void
    let languages: @Sendable () async -> [Language]
    let run: @Sendable (Language, Language, TranslationPassage, @escaping Progress) async throws -> String

    static let apple = TranslationProvider(
        languages: { await LanguageAvailability(preferredStrategy: .lowLatency).supportedLanguages },
        run: { source, destination, passage, progress in
            let support = LanguageAvailability(preferredStrategy: .lowLatency)
            switch await support.status(from: source, to: destination) {
            case .installed: break
            case .supported: throw TranslationProblem.resources
            case .unsupported: throw TranslationProblem.unsupported
            @unknown default: throw TranslationProblem.unavailable
            }
            try Task.checkCancellation()
            // Installed-only sessions cannot request a download, even if assets disappear during a run.
            let session = TranslationSession(
                installedSource: source, target: destination, preferredStrategy: .lowLatency)
            guard !session.canRequestDownloads else { throw TranslationProblem.unavailable }
            do {
                return try await passage.translate(progress: progress) { text in
                    let response = try await session.translate(text)
                    guard response.sourceText.utf8.elementsEqual(text.utf8) else { throw TranslationProblem.failed }
                    return response.targetText
                }
            } catch TranslationError.notInstalled {
                throw TranslationProblem.resources
            }
        })
}

enum TranslationProblem: LocalizedError {
    case unavailable, unsupported, resources, failed, input
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return Strings.text(
                "translation.unavailable",
                "Apple Translation is unavailable. Nothing changed. Check Translation Languages in System Settings.")
        case .unsupported:
            return Strings.text(
                "translation.unsupported", "Apple Translation doesn’t support this pair. Choose different languages.")
        case .resources:
            return Strings.text(
                "translation.resources",
                "Download both languages in System Settings → General → Language & Region → Translation Languages, then try again. TextTank won’t download them."
            )
        case .failed:
            return Strings.text(
                "translation.failed",
                "Translation failed. Nothing changed. Check the selected languages or try a shorter passage.")
        case .input:
            return Strings.text(
                "translation.input",
                "Select text up to 16 KB and 128 nonblank lines in Source. Exclude null characters.")
        }
    }
}

/// Translate each nonblank physical line separately. Neither a model nor a paste operation
/// decides how many line breaks, tabs at the margins or blank lines belong to this document.
struct TranslationPassage: Sendable {
    static let maximumBytes = 16 * 1024
    static let resultBytes = 64 * 1024
    let text: String
    private var ranges: [Range<String.Index>] = []

    init(_ text: String) throws {
        guard text.utf8.count <= Self.maximumBytes, !text.utf8.contains(0) else { throw TranslationProblem.input }
        self.text = text
        var start: String.Index?
        var end = text.startIndex
        for i in text.indices {
            let c = text[i]
            if c.isNewline {
                if let start { ranges.append(start..<end) }
                start = nil
            } else if !c.isWhitespace {
                if start == nil { start = i }
                end = text.index(after: i)
            }
        }
        if let start { ranges.append(start..<end) }
        guard (1...128).contains(ranges.count) else { throw TranslationProblem.input }
    }

    func translate(
        progress: TranslationProvider.Progress, line: (String) async throws -> String
    ) async throws -> String {
        var output = ""
        var cursor = text.startIndex
        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            await progress(index + 1, ranges.count)
            try Task.checkCancellation()
            let translated = try await line(String(text[range]))
            try Task.checkCancellation()
            output += text[cursor..<range.lowerBound]
            guard translated.utf8.count <= Self.resultBytes - output.utf8.count,
                !translated.utf8.contains(0), !translated.contains(where: { $0.isNewline }),
                translated.contains(where: { !$0.isWhitespace })
            else { throw TranslationProblem.failed }
            output += translated
            cursor = range.upperBound
        }
        output += text[cursor...]
        guard output.utf8.count <= Self.resultBytes else { throw TranslationProblem.failed }
        return output
    }
}
