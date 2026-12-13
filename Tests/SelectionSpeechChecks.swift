// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
@testable import TextTankRuntime

@MainActor private final class SilentVoice: SelectionVoice {
    var permission: (@MainActor () -> Bool)?
    var received: String?
    var languages: [Proofreading.Run] = []
    var event: (@MainActor (VoiceEvent) -> Void)?
    var stopped = false
    var available = true
    var canPause = true

    func start(
        text: String, runs: [Proofreading.Run], authorize: @escaping @MainActor () -> Bool,
        event: @escaping @MainActor (VoiceEvent) -> Void
    ) -> Bool {
        permission = authorize
        received = text
        languages = runs
        self.event = event
        return available
    }

    func pause() -> Bool {
        if canPause { event?(.paused) }
        return canPause
    }
    func resume() -> Bool {
        event?(.resumed)
        return true
    }
    func stop() {
        stopped = true
        event?(.finished)
    }
}

extension DocumentChecks {
    @MainActor static func selectionSpeechChecks() throws {
        let doc = TextDocument()
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        defer { if !doc.isClosed { doc.close() } }
        let tab = try requireValue(doc.presentation, "speech tab")
        let window = try requireValue(tab.hostWindow, "speech window")
        let editor = tab.activeEditor
        let prefix = "omit 🌲", part = "Un cafe\u{301}.", passage = part + "\r\nשלום 👩🏽‍💻!"
        let lower = prefix.utf8.count, upper = lower + passage.utf8.count
        editor.text = prefix + passage + "\nprivate"
        editor.resetUndoHistory()
        editor.setSavePoint()
        let original = editor.text, revision = editor.revision
        try require(window.makeFirstResponder(editor) && editor.setSelectionAnchor(lower, caret: lower), "speech focus")
        let voice = SilentVoice()
        tab.makeSelectionVoice = { voice }
        tab.speakSelection(nil)
        check(!tab.canSpeakSelection && voice.received == nil, "no implicit fallback to the whole document")
        try require(
            editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 1), TTSelectionRange(anchor: 2, caret: 3)]),
            "multiple")
        tab.speakSelection(nil)
        check(voice.received == nil, "never concatenate selections")
        try require(editor.setSelectionAnchor(upper, caret: lower), "reversed speech")
        let originalSelection = editor.selectionSnapshot
        let range = lower..<(lower + part.utf8.count)
        try require(doc.proofreading.set("fr", in: range), "passage language")
        editor.readOnly = true
        let focus = window.firstResponder
        tab.toggleSpeechHighlight(nil)
        tab.speakSelection(nil)
        try require(tab.speech?.state == .starting && !tab.canSpeakSelection, "one read-only speech session")
        check(
            voice.received?.utf8.elementsEqual(passage.utf8) == true
                && voice.languages == [
                    .init(range: 0..<part.utf8.count, language: "fr"),
                    .init(range: part.utf8.count..<passage.utf8.count, language: nil)
                ], "only exact bytes and relative language runs")
        voice.event?(.started)
        voice.event?(.sentence(NSRange(location: 0, length: part.utf8.count)))
        tab.pauseSelectionSpeech(nil)
        check(tab.speech?.state == .paused, "pause")
        tab.resumeSelectionSpeech(nil)
        check(tab.speech?.state == .speaking, "resume")
        tab.stopSelectionSpeech(nil)
        check(
            voice.stopped && tab.speech == nil && editor.readOnly && editor.selectionSnapshot == originalSelection
                && editor.text.utf8.elementsEqual(original.utf8) && editor.revision == revision && !editor.modified
                && sci(editor, 2174) == 0 && window.firstResponder === focus, "speech never edits or moves focus")
        editor.readOnly = false
        func restart() -> SilentVoice {
            let next = SilentVoice()
            tab.makeSelectionVoice = { next }
            tab.speakSelection(nil)
            next.event?(.started)
            return next
        }
        let pending = SilentVoice()
        tab.makeSelectionVoice = { pending }
        tab.speakSelection(nil)
        try require(pending.permission?() == true, "captured source still current")
        let previousProbe = tab.host.attachedSheetProbe
        tab.host.attachedSheetProbe = { true }
        check(pending.permission?() == false, "099 attached sheet blocks delayed speech")
        tab.host.attachedSheetProbe = previousProbe
        check(pending.permission?() == true, "099 original workspace owns command focus again")
        _ = editor.setSelectionAnchor(0, caret: lower)
        check(pending.permission?() == false, "selection changed during voice preparation")
        pending.event?(.failed)
        _ = editor.setSelectionAnchor(upper, caret: lower)
        let next = restart()
        voice.event?(.finished)
        voice.event?(.sentence(NSRange(location: Int.max, length: 1)))
        check(tab.speech?.state == .speaking && !next.stopped, "retired callbacks cannot affect new reading")
        next.canPause = false
        tab.pauseSelectionSpeech(nil)
        check(next.stopped && tab.speech == nil, "failed pause stops playback")
        let unavailable = SilentVoice()
        unavailable.available = false
        tab.makeSelectionVoice = { unavailable }
        tab.speakSelection(nil)
        check(unavailable.stopped && tab.speech == nil, "voice unavailable")
        let changed = restart()
        _ = doc.proofreading.set("en", in: nil)
        check(changed.stopped && tab.speech == nil, "language change invalidates speech")
        _ = doc.proofreading.set(nil, in: range)
        let discovery = CommandDiscovery()
        let menu = NSMenu(title: "Speech")
        menu.addItem(
            withTitle: "Speak Selection", action: #selector(EditorWindowController.speakSelection(_:)),
            keyEquivalent: ""
        ).target = tab
        let entry = try requireValue(
            discovery.commands(in: menu).first {
                $0.item.action == #selector(EditorWindowController.speakSelection(_:)) && $0.row.enabled
            }, "palette speech")
        _ = editor.setSelectionAnchor(0, caret: lower)
        check(!discovery.perform(entry, in: menu) && tab.speech == nil, "stale palette cannot speak replacement text")
        _ = editor.setSelectionAnchor(upper, caret: lower)
        let switching = restart()
        tab.pauseSelectionSpeech(nil)
        tab.clone(nil)
        try require(
            tab.activeEditor !== editor && switching.stopped && tab.speech == nil,
            "paused speech stops on a split switch")
        let clone = tab.activeEditor
        try require(window.makeFirstResponder(editor), "return to source")
        let shared = restart()
        _ = clone.setSelectionAnchor(0, caret: 0)
        try require(clone.replaceSelection("X"), "shared edit")
        check(shared.stopped && tab.speech == nil, "clone edits stop speech without an override")
        tab.closeSplit(nil)
        _ = editor.setSelectionAnchor(upper + 1, caret: lower + 1)
        let interrupted = restart()
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
        check(interrupted.stopped && tab.speech == nil, "stop on deactivation")
        let editing = restart()
        try require(editor.replaceSelection("typed"), "normal edit during playback")
        check(editing.stopped && tab.speech == nil && sci(editor, 2174) != 0, "typing stops speech and preserves Undo")
        editor.text = String(repeating: "a", count: SelectionSpeech.limit + 1)
        _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
        check(!tab.canSpeakSelection, "refuse excessive scope")
        _ = editor.setSelectionAnchor(0, caret: 12)
        for invalid in [" \r\n\t", "a\0b"] {
            editor.text = invalid
            _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
            check(!tab.canSpeakSelection, "099 no speech for whitespace or null characters")
        }
        editor.text = "last passage"
        _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
        let closing = restart()
        doc.close()
        check(closing.stopped && tab.speech == nil, "close stops reading")
    }
}
