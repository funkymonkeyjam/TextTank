// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// One explicit reading in one Source view. A discarded transport cannot finish its successor.
@MainActor final class SelectionSpeech: NSObject {
    enum State { case starting, speaking, pausing, paused, resuming }
    static let limit = 32 * 1024
    private weak var tab: EditorWindowController?
    private weak var editor: TTEditor?
    private weak var document: TextDocument?
    private let voice: SelectionVoice
    private let epoch, revision, language: UInt
    private let anchor, caret: Int
    private var sentence: NSRange?
    private var timeout: Task<Void, Never>?
    private(set) var state = State.starting

    init(tab: EditorWindowController, document: TextDocument, voice: SelectionVoice) {
        let editor = tab.activeEditor
        self.tab = tab
        self.editor = editor
        self.document = document
        self.voice = voice
        epoch = document.loadEpoch
        language = document.proofreading.generation
        revision = editor.revision
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(deactivated), name: NSApplication.willResignActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(
            self, selector: #selector(deactivated), name: NSWindow.willMiniaturizeNotification, object: tab.hostWindow)
    }

    private var current: Bool {
        guard let tab, tab.speech === self, let document, tab.document === document, !document.isClosed,
            document.loadEpoch == epoch, document.proofreading.generation == language,
            tab.isActiveTab, tab.isPresented, !tab.statusClosed, tab.viewMode != .preview, !tab.previewHasFocus,
            let editor, EditorLifetime.isOpen(editor), tab.activeEditor === editor,
            (tab.hostWindow?.firstResponder as? NSView)?.isDescendant(of: editor) == true,
            (tab.hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
            editor.window === tab.hostWindow, editor.revision == revision, editor.selectionCount == 1,
            !editor.selectionIsRectangular, editor.selectionAnchor == anchor, editor.selectionCaret == caret
        else { return false }
        return true
    }

    func revalidate() {
        if !current { stop() }
    }

    @objc private func deactivated() { stop() }

    func start(text: String) {
        guard current, let document else {
            stop()
            return
        }
        let lower = min(anchor, caret), upper = max(anchor, caret)
        let runs = document.proofreading.runs(in: lower..<upper).map {
            Proofreading.Run(
                range: ($0.range.lowerBound - lower)..<($0.range.upperBound - lower), language: $0.language)
        }
        wait(for: .starting)
        if !voice.start(
            text: text, runs: runs,
            authorize: { [weak self] in
                guard let self, self.current, let tab = self.tab else { return false }
                return tab.workspaceOwnsCommandFocus && !CompareCommandScope.blocksWorkspace
            },
            event: { [weak self] event in self?.receive(event) })
        {
            fail()
        }
    }

    private func wait(for transition: State) {
        state = transition
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if self?.state == transition { self?.fail() }
        }
    }

    func pause() {
        guard current, state == .speaking else {
            revalidate()
            return
        }
        wait(for: .pausing)
        if !voice.pause() { fail() }
    }

    func resume() {
        guard current, state == .paused else {
            revalidate()
            return
        }
        wait(for: .resuming)
        if !voice.resume() { fail() }
    }

    private func fail() {
        stop(
            Strings.text(
                "speech.failed", "Couldn’t read the selection. Check the language and installed voices, then try again."
            ))
    }

    func stop(_ message: String? = nil) {
        guard let tab, tab.speech === self else { return }
        tab.speech = nil
        if document?.activeSpeech === self { document?.activeSpeech = nil }
        NotificationCenter.default.removeObserver(self)
        timeout?.cancel()
        if let editor, EditorLifetime.isOpen(editor) { _ = editor.setSpokenRange(NSRange()) }
        voice.stop()
        if let message, tab.isActiveTab, !tab.statusClosed { tab.showTransientStatus(message) }
    }

    private func receive(_ event: VoiceEvent) {
        guard current else {
            stop()
            return
        }
        switch event {
        case .started where state == .starting, .resumed where state == .resuming:
            timeout?.cancel()
            state = .speaking
            tab?.showTransientStatus(Strings.text("speech.playing", "Reading the selection aloud."))
        case .paused where state == .pausing:
            timeout?.cancel()
            state = .paused
            tab?.showTransientStatus(Strings.text("speech.paused", "Speech paused."))
        case .sentence(let range):
            let length = abs(anchor - caret)
            guard range.location >= 0, range.location < length, range.length > 0,
                range.length <= length - range.location
            else {
                fail()
                return
            }
            sentence = NSRange(location: min(anchor, caret) + range.location, length: range.length)
            updateHighlight()
        case .finished: stop(Strings.text("speech.finished", "Finished reading the selection."))
        case .failed: fail()
        default: break
        }
    }

    func updateHighlight() {
        guard current, let editor, let tab else {
            stop()
            return
        }
        let mark = tab.highlightSpeech ? sentence : nil
        if !editor.setSpokenRange(mark ?? NSRange()) {
            tab.showTransientStatus(
                Strings.text("speech.noHighlight", "Reading aloud without highlighting this sentence."))
        }
    }
}

extension EditorWindowController {
    private var readableSelection: String? {
        guard speech == nil, spellingSourceAvailable, isPresented,
            (hostWindow?.firstResponder as? NSView)?.isDescendant(of: activeEditor) == true
        else { return nil }
        let editor = activeEditor
        let count = editor.selectionEnd - editor.selectionStart
        guard (1...SelectionSpeech.limit).contains(count),
            let text = editor.selectedText(upToBytes: UInt(SelectionSpeech.limit)),
            text.utf8.count == count, !text.utf8.contains(0), !text.allSatisfy(\.isWhitespace)
        else { return nil }
        return text
    }

    var canSpeakSelection: Bool { readableSelection != nil }

    @objc func speakSelection(_ sender: Any?) {
        guard matchesSourceContext(sender), let text = readableSelection, let doc = document as? TextDocument else {
            return
        }
        let session = SelectionSpeech(tab: self, document: doc, voice: makeSelectionVoice())
        doc.activeSpeech?.stop()
        doc.activeSpeech = session
        speech = session
        session.start(text: text)
    }

    @objc func pauseSelectionSpeech(_ sender: Any?) { speech?.pause() }
    @objc func resumeSelectionSpeech(_ sender: Any?) { speech?.resume() }
    @objc func stopSelectionSpeech(_ sender: Any?) {
        speech?.stop(Strings.text("speech.stopped", "Stopped reading the selection."))
    }
    @objc func toggleSpeechHighlight(_ sender: Any?) {
        highlightSpeech.toggle()
        speech?.updateHighlight()
    }
}
