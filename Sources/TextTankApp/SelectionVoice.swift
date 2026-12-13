// SPDX-License-Identifier: GPL-3.0-or-later
import AVFAudio
import Foundation
import NaturalLanguage

enum VoiceEvent: Sendable {
    case started, paused, resumed, sentence(NSRange), finished, failed
}

@MainActor protocol SelectionVoice: AnyObject {
    func start(
        text: String, runs: [Proofreading.Run], authorize: @escaping @MainActor () -> Bool,
        event: @escaping @MainActor (VoiceEvent) -> Void
    ) -> Bool
    func pause() -> Bool
    func resume() -> Bool
    func stop()
}

/// Sentence boundaries belong to the whole selection, even when the voice changes mid-sentence.
/// AVFoundation reports UTF-16 *within one utterance*. Only exact source byte ranges leave here.
struct VoicePassage: Sendable {
    struct Part: Sendable {
        let text: String
        let language: String?
        let offset: Int
        let length: Int
    }

    let parts: [Part]
    private let sentences: [NSRange]
    private let bytes: [Range<Int>]

    init?(text: String, runs: [Proofreading.Run]) {
        let source = text.utf8
        guard (1...32768).contains(source.count), (1...129).contains(runs.count), !source.contains(0),
            !text.allSatisfy(\.isWhitespace)
        else { return nil }
        var cursor = 0, units = 0
        var pieces: [Part] = []
        for run in runs {
            guard run.range.lowerBound == cursor, !run.range.isEmpty, run.range.upperBound <= source.count,
                let a = String.Index(source.index(source.startIndex, offsetBy: cursor), within: text),
                let b = String.Index(source.index(source.startIndex, offsetBy: run.range.upperBound), within: text)
            else { return nil }
            let piece = String(text[a..<b])
            let length = piece.utf16.count
            if !piece.allSatisfy(\.isWhitespace) {
                pieces.append(Part(text: piece, language: run.language, offset: units, length: length))
            }
            cursor = run.range.upperBound
            units += length
        }
        guard cursor == source.count, !pieces.isEmpty else { return nil }
        parts = pieces
        var ranges: [NSRange] = []
        let contents = text as NSString
        contents.enumerateSubstrings(
            in: NSRange(location: 0, length: units), options: [.bySentences, .substringNotRequired]
        ) { _, range, _, _ in
            // Sentence enumeration on macOS can include the following line separator.
            let visible = contents.rangeOfCharacter(
                from: .whitespacesAndNewlines.inverted, options: .backwards, range: range)
            guard visible.location != NSNotFound else { return }
            let end = NSMaxRange(contents.rangeOfComposedCharacterSequence(at: visible.location))
            guard end <= NSMaxRange(range) else { return }
            ranges.append(NSRange(location: range.location, length: end - range.location))
        }
        // A tokenizer boundary inside a grapheme must never be rounded for display.
        sentences = ranges
        bytes = SpellingIssue.byteRanges(ranges, in: text) ?? []
    }

    // The system can report a word without its final combining accent. Its first
    // complete character identifies the sentence. Never paint a partial character.
    func sentenceForCallback(part: Int, word: NSRange) -> NSRange? {
        guard parts.indices.contains(part), word.location >= 0, word.length > 0,
            word.location < parts[part].length, word.length <= parts[part].length - word.location
        else { return nil }
        let text = parts[part].text as NSString
        let first = text.rangeOfComposedCharacterSequence(at: word.location)
        guard first.location == word.location, first.length <= word.length else { return nil }
        return sentence(part: part, word: first)
    }

    func sentence(part: Int, word: NSRange) -> NSRange? {
        guard parts.indices.contains(part), !bytes.isEmpty else { return nil }
        let piece = parts[part]
        guard word.location >= 0, word.location < piece.length, word.length > 0,
            word.length <= piece.length - word.location,
            (piece.text as NSString).rangeOfComposedCharacterSequences(for: word) == word
        else { return nil }
        let position = piece.offset + word.location
        var low = 0, high = sentences.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(sentences[middle]) <= position { low = middle + 1 } else { high = middle }
        }
        guard low < sentences.count, sentences[low].location <= position else { return nil }
        return NSRange(bytes[low])
    }

    /// Restrict discovery to known installed voice families. Do not request Personal Voice access
    /// or use a nil voice, which would let the system select a different provider.
    static func eligible(_ id: String, traits: AVSpeechSynthesisVoice.Traits) -> Bool {
        traits.isEmpty
            && ["compact", "super-compact", "enhanced", "premium"].contains {
                id.hasPrefix("com.apple.voice.\($0).")
            }
    }

    static func match(_ requested: String, languages: [String]) -> Int? {
        let tag = requested.replacingOccurrences(of: "_", with: "-").lowercased()
        guard !tag.isEmpty else { return nil }
        if let exact = languages.firstIndex(of: tag) { return exact }
        guard let language = tag.split(separator: "-").first else { return nil }
        return languages.firstIndex { $0.split(separator: "-").first == language }
    }
}

/// Serialize potentially slow system discovery away from the main actor. Check *all* languages
/// before speaking any part of a private passage. DS-97, DS-100, DS-107.
private actor VoicePreparation {
    static let shared = VoicePreparation()
    func prepare(_ text: String, runs: [Proofreading.Run]) -> (VoicePassage, [AVSpeechSynthesisVoice])? {
        guard !Task.isCancelled, let passage = VoicePassage(text: text, runs: runs) else { return nil }
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            VoicePassage.eligible($0.identifier, traits: $0.voiceTraits)
        }
        let languages = candidates.map { $0.language.lowercased() }
        let system = AVSpeechSynthesisVoice.currentLanguageCode()
        var installed: [String: AVSpeechSynthesisVoice] = [:]
        var available = languages
        var voices: [AVSpeechSynthesisVoice] = []
        for part in passage.parts {
            guard !Task.isCancelled else { return nil }
            var language = part.language ?? system
            if language == "auto" {
                language = NLLanguageRecognizer.dominantLanguage(for: part.text)?.rawValue ?? system
            }
            while true {
                guard !Task.isCancelled, let index = VoicePassage.match(language, languages: available) else {
                    return nil
                }
                let id = candidates[index].identifier
                // Resolution by identifier returns nil for a voice that still needs a download.
                guard let voice = installed[id] ?? AVSpeechSynthesisVoice(identifier: id),
                    voice.identifier == id, VoicePassage.eligible(id, traits: voice.voiceTraits)
                else {
                    available[index] = ""
                    continue
                }
                installed[id] = voice
                voices.append(voice)
                break
            }
        }
        return (passage, voices)
    }
}

@MainActor final class MacSelectionVoice: NSObject, SelectionVoice, AVSpeechSynthesizerDelegate {
    private var preparation: Task<Void, Never>?
    private var engine: AVSpeechSynthesizer?
    private var event: (@MainActor (VoiceEvent) -> Void)?
    private var passage: VoicePassage?
    private var utterances: [AVSpeechUtterance] = []
    private var index = 0
    private var started = false
    private var lastCue: NSRange?
    private var transition: Task<Void, Never>?

    func start(
        text: String, runs: [Proofreading.Run], authorize: @escaping @MainActor () -> Bool,
        event: @escaping @MainActor (VoiceEvent) -> Void
    ) -> Bool {
        guard self.event == nil, (1...32768).contains(text.utf8.count), (1...129).contains(runs.count) else {
            return false
        }
        self.event = event
        preparation = Task { [weak self] in
            let result = await VoicePreparation.shared.prepare(text, runs: runs)
            guard !Task.isCancelled, let self else { return }
            guard let (passage, voices) = result, authorize() else {
                self.end(.failed)
                return
            }
            let engine = AVSpeechSynthesizer()
            self.engine = engine
            self.passage = passage
            engine.delegate = self
            self.utterances = zip(passage.parts, voices).map { part, voice in
                let utterance = AVSpeechUtterance(string: part.text)
                utterance.voice = voice
                utterance.prefersAssistiveTechnologySettings = false
                return utterance
            }
            // Discovery can outlive a tab, an edit or a change of focus. Recheck before
            // releasing any text to the synthesizer, including after a reentrant call.
            for utterance in self.utterances {
                guard !Task.isCancelled, self.engine === engine else { return }
                guard authorize() else {
                    self.end(.failed)
                    return
                }
                engine.speak(utterance)
            }
        }
        return true
    }

    func pause() -> Bool {
        guard let engine, engine.pauseSpeaking(at: .immediate) else { return false }
        // AVFoundation doesn't send didPause for a pause between utterances.
        transition?.cancel()
        event?(.paused)
        return true
    }

    func resume() -> Bool {
        guard let engine, engine.continueSpeaking() else { return false }
        if !started { waitForNextPart() }
        event?(.resumed)
        return true
    }

    func stop() {
        event = nil
        preparation?.cancel()
        preparation = nil
        transition?.cancel()
        transition = nil
        engine?.delegate = nil
        engine?.stopSpeaking(at: .immediate)
        engine = nil
        passage = nil
        lastCue = nil
        utterances.removeAll()
        index = 0
        started = false
    }

    private func end(_ result: VoiceEvent) {
        let callback = event
        stop()
        callback?(result)
    }

    private func waitForNextPart() {
        transition?.cancel()
        transition = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, self.engine?.isPaused == false else { return }
            self.end(.failed)
        }
    }

    // The AV objects are non-Sendable. Forward only identity and value types in callback order.
    private enum Signal: Sendable { case start, word(NSRange), finish, cancel }
    private nonisolated func forward(_ utterance: AVSpeechUtterance, _ signal: Signal) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.utterances.indices.contains(self.index),
                ObjectIdentifier(self.utterances[self.index]) == id
            else { return }
            self.receive(signal)
        }
    }

    private func receive(_ signal: Signal) {
        switch signal {
        case .start:
            guard !started else { return }
            started = true
            transition?.cancel()
            transition = nil
            if index == 0 { event?(.started) }
        case .word(let word):
            if started, let range = passage?.sentenceForCallback(part: index, word: word), range != lastCue {
                lastCue = range
                event?(.sentence(range))
            }
        case .finish:
            guard started else {
                end(.failed)
                return
            }
            started = false
            index += 1
            guard index < utterances.count else {
                end(.finished)
                return
            }
            waitForNextPart()
        case .cancel:
            end(.failed)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        forward(utterance, .start)
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        forward(utterance, .finish)
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        forward(utterance, .cancel)
    }
    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        forward(utterance, .word(characterRange))
    }
}
