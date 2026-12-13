// SPDX-License-Identifier: GPL-3.0-or-later
import AVFAudio
import Foundation
@testable import TextTankRuntime

extension DocumentChecks {
    @MainActor static func selectionVoiceChecks() throws {
        typealias Run = Proofreading.Run
        func passage(_ text: String) -> VoicePassage? {
            VoicePassage(text: text, runs: [Run(range: 0..<text.utf8.count, language: nil)])
        }

        let first = "Hello ", second = "cafe\u{301} 😀!", gap = "\r\n", third = "Salut toi."
        let source = first + second + gap + third
        let a = first.utf8.count, b = a + second.utf8.count, c = b + gap.utf8.count
        let voice = try requireValue(
            VoicePassage(
                text: source,
                runs: [
                    Run(range: 0..<a, language: "en_US"),
                    Run(range: a..<b, language: "fr"),
                    Run(range: b..<c, language: nil),
                    Run(range: c..<source.utf8.count, language: "auto")
                ]), "099 segmented speech")
        check(voice.parts.map(\.language) == ["en_US", "fr", "auto"], "099 language runs omit only whitespace")
        check(voice.parts.map(\.text) == [first, second, third], "099 exact utterance contents")
        let firstCue = voice.sentence(part: 0, word: NSRange(location: 0, length: 5))
        check(firstCue == NSRange(0..<b), "099 one sentence includes two voices")
        check(
            voice.sentence(part: 1, word: NSRange(location: 6, length: 2)) == firstCue,
            "099 emoji callback shares its sentence across language boundaries")
        check(
            voice.sentence(part: 2, word: NSRange(location: 6, length: 3)) == NSRange(c..<source.utf8.count),
            "099 CRLF and decomposed text preserve the next sentence byte offset")
        check(
            voice.sentenceForCallback(part: 1, word: NSRange(location: 0, length: 4)) == firstCue
                && voice.sentenceForCallback(part: 1, word: NSRange(location: 6, length: 1)) == nil,
            "099 delegate words ending before an accent still identify an intact sentence")
        for range in [
            NSRange(location: 6, length: 1), NSRange(location: 0, length: 4),
            NSRange(location: -1, length: 1), NSRange(location: 1, length: Int.max),
            NSRange(location: NSNotFound, length: 1), NSRange(location: 0, length: 0)
        ] {
            check(voice.sentence(part: 1, word: range) == nil, "099 malformed word range refused \(range)")
        }
        check(
            voice.sentence(part: 3, word: NSRange(location: 0, length: 1)) == nil,
            "099 unknown utterance refused")
        check(passage("") == nil && passage(" \n ") == nil && passage("a\0b") == nil, "099 no empty or null speech")
        let limit = String(repeating: "a", count: 32768)
        check(passage(limit) != nil && passage(limit + "a") == nil, "099 bounded selection")
        for bad in [[0..<1, 1..<3], [0..<2], [1..<3], [0..<2, 1..<3], [0..<2, 3..<4], [0..<4], [0..<0]] {
            check(
                VoicePassage(text: "é!", runs: bad.map { Run(range: $0, language: nil) }) == nil,
                "099 invalid language boundaries refused \(bad)")
        }
        let valid = "com.apple.voice.compact.en-US.Example"
        check(
            VoicePassage.eligible(valid, traits: [])
                && VoicePassage.eligible("com.apple.voice.super-compact.fr-FR.Example", traits: []),
            "099 installed compact families")
        check(
            !VoicePassage.eligible(valid, traits: .isPersonalVoice)
                && !VoicePassage.eligible(valid, traits: .isNoveltyVoice)
                && !VoicePassage.eligible("org.example." + valid, traits: [])
                && !VoicePassage.eligible("com.apple.voice.compactPlus.en-US.Example", traits: []),
            "099 personal, novelty and unknown providers excluded")
        let languages = ["en-gb", "en-us", "fr-fr"]
        check(
            VoicePassage.match("en_US", languages: languages) == 1
                && VoicePassage.match("fr", languages: languages) == 2
                && VoicePassage.match("es", languages: languages) == nil
                && VoicePassage.match("en", languages: []) == nil,
            "099 exact region preferred, only same language fallback, no voice refusal")

        // Invalid runs prevent even discovery. Stop must disarm pending work before the next start.
        let backend = MacSelectionVoice()
        var callbacks = 0
        let invalid = [Run(range: 0..<3, language: nil)]
        check(!backend.pause() && !backend.resume(), "099 idle speech controls")
        check(
            backend.start(text: "x", runs: invalid, authorize: { false }) { _ in callbacks += 1 },
            "099 queued validation")
        backend.stop()
        check(
            backend.start(text: "x", runs: invalid, authorize: { false }) { result in
                if case .failed = result { callbacks += 1 }
            }, "099 restart after cancellation")
        check(
            spinUntil("099 unavailable voice response") { callbacks == 1 },
            "099 only the current validation fails")
        backend.stop()
    }
}
