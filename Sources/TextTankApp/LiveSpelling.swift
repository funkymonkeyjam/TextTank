// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// A bounded source capture, shared by continuous spelling and on-demand sentence review.
/// No spelling service ever receives the excluded text between runs. DS-97, DS-100.
struct ProseSnapshot: Sendable {
    static let limit = 128 * 1024
    static let commentGrammars: Set<String> = [
        "swift", "c", "cpp", "javascript", "typescript", "go", "rust", "java", "python"
    ]
    let source: Data
    let grammar: String?
    let tree: TTStructureSnapshot?
    let policy: Proofreading
    let revision: UInt
    let epoch: UInt
    let syntax: String

    @MainActor static func supports(_ doc: TextDocument) -> Bool {
        guard doc.editor.byteLength <= limit, doc.deferredLargeFileLanguage == nil else { return false }
        if let grammar = doc.structureGrammar { return grammar == "markdown" || commentGrammars.contains(grammar) }
        return doc.languageIdentifier == LanguageProfile.plainTextID || doc.languageIdentifier == "markdown"
    }

    @MainActor static func composing(_ doc: TextDocument) -> Bool {
        doc.presentations.contains { ($0.hostWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true }
    }

    @MainActor init?(_ doc: TextDocument) {
        guard doc.isOpen, Self.supports(doc), !Self.composing(doc), let data = doc.editor.checkedUTF8Data,
            data.count == doc.editor.byteLength
        else { return nil }
        source = data
        syntax = doc.languageIdentifier
        grammar = doc.structureGrammar
        tree = doc.structureMap
        policy = doc.proofreading
        revision = doc.editor.revision
        epoch = doc.loadEpoch
    }

    @MainActor func current(_ doc: TextDocument) -> Bool {
        !Task.isCancelled && doc.isOpen && doc.editor.revision == revision && doc.loadEpoch == epoch
            && doc.structureGrammar == grammar && doc.languageIdentifier == syntax
            && doc.proofreading.generation == policy.generation && !Self.composing(doc)
    }

    struct Passage: Sendable {
        let range: Range<Int>
        let language: String?
        let text: String
    }

    nonisolated func passages() async throws -> (items: [Passage], partial: Bool) {
        let progress = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var comments: [Range<Int>]?
            if let grammar, Self.commentGrammars.contains(grammar) {
                guard let tree, tree.byteLength == source.count,
                    let values = tree.proofreadingComments(progress: progress)
                else { throw DocumentActionError.changeRejected }
                for i in source.indices where source[i] == 13 {
                    guard i + 1 < source.count, source[i + 1] == 10 else { throw DocumentActionError.changeRejected }
                }
                comments = values.map {
                    let range = $0.rangeValue
                    return range.location..<NSMaxRange(range)
                }
            }
            let spans = try ProseRanges.collect(
                source, markdown: grammar == "markdown" || syntax == "markdown", comments: comments)
            var output: [Passage] = []
            for span in spans {
                try Task.checkCancellation()
                for run in policy.runs(in: span) {
                    if output.count == 128 { return (output, true) }
                    guard run.range.lowerBound >= 0, run.range.upperBound <= source.count, run.range.count <= 65536,
                        let text = String(data: source[run.range], encoding: .utf8)
                    else { throw DocumentActionError.changeRejected }
                    output.append(Passage(range: run.range, language: run.language, text: text))
                }
            }
            return (output, false)
        } onCancel: {
            progress.cancel()
        }
    }
}

/// Only allocated after the document opts in. A shared Scintilla indicator follows all views.
/// Changes coalesce before any snapshot, syntax traversal or service call. DS-61, DS-73, DS-107.
@MainActor final class LiveSpelling {
    private var task: Task<Void, Never>?
    private var queued = false
    private(set) var ranges: [Range<Int>] = []
    private(set) var finished = false
    private var partial = false
    private var failed = false
    private var painted = false
    private var checkedVersion: (revision: UInt, epoch: UInt, policy: UInt)?

    func stop(_ doc: TextDocument) {
        task?.cancel()
        task = nil
        doc.observeProseIndex(nil)
        clear(doc)
    }

    private func clear(_ doc: TextDocument) {
        if painted { _ = doc.editor.setProofreadingHighlights([]) }
        painted = false
        ranges = []
    }

    func schedule(_ doc: TextDocument) {
        task?.cancel()
        finished = false
        checkedVersion = nil
        ranges = []
        guard !queued else { return }
        queued = true
        // Do not enter Scintilla or allocate a new task for every edit of a grouped operation.
        Task { [weak self, weak doc] in
            guard let self, let doc, doc.isOpen, doc.liveSpelling === self else { return }
            self.queued = false
            self.begin(doc)
        }
    }

    private func begin(_ doc: TextDocument) {
        task = Task { [weak self, weak doc] in
            guard let self, let doc, !Task.isCancelled, doc.isOpen, doc.liveSpelling === self else { return }
            self.clear(doc)
            do {
                try await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, doc.isOpen, doc.liveSpelling === self else { return }
                guard let snapshot = ProseSnapshot(doc) else { throw DocumentActionError.changeRejected }
                let spans = try await snapshot.passages()
                var hits: [Range<Int>] = []
                for part in spans.items {
                    guard snapshot.current(doc), doc.liveSpelling === self else {
                        throw DocumentActionError.changeRejected
                    }
                    let issues = try await doc.spellingService.misspellings(
                        part.text, language: part.language, limit: 128 - hits.count)
                    for issue in issues {
                        guard issue.lowerBound >= 0, !issue.isEmpty, issue.upperBound <= part.range.count,
                            hits.count < 128
                        else { throw DocumentActionError.changeRejected }
                        let offset = part.range.lowerBound
                        hits.append((offset + issue.lowerBound)..<(offset + issue.upperBound))
                    }
                    if hits.count == 128 { break }
                }
                guard snapshot.current(doc), doc.liveSpelling === self else { throw DocumentActionError.changeRejected }
                if !hits.isEmpty {
                    guard
                        doc.editor.setProofreadingHighlights(
                            hits.map { TTByteRange(location: $0.lowerBound, length: $0.count) })
                    else { throw DocumentActionError.changeRejected }
                    self.painted = true
                }
                self.checkedVersion = (snapshot.revision, snapshot.epoch, snapshot.policy.generation)
                self.ranges = hits
                self.partial = spans.partial || hits.count == 128
                self.failed = false
            } catch {
                guard !Task.isCancelled, doc.isOpen, doc.liveSpelling === self else { return }
                self.failed = true
            }
            self.finished = true
            self.task = nil
        }
    }

    func navigate(_ tab: EditorWindowController) {
        guard let doc = tab.document as? TextDocument, doc.liveSpelling === self else { return }
        if let checkedVersion, checkedVersion != (doc.editor.revision, doc.loadEpoch, doc.proofreading.generation) {
            schedule(doc)
        }
        if !finished {
            tab.showTransientStatus(Strings.text("live.wait", "Checking prose. Try again after you finish typing."))
            return
        }
        if failed {
            if ProseSnapshot.supports(doc) {
                schedule(doc)
                tab.showTransientStatus(
                    Strings.text("live.retry", "Checking again. If the issue continues, check the language and syntax.")
                )
                return
            }
            tab.showTransientStatus(
                Strings.text(
                    "live.paused",
                    "Checking paused. Check the language and syntax, or select a shorter passage and use Check Spelling in Selection."
                ))
            return
        }
        let editor = tab.activeEditor
        guard let range = ranges.first(where: { $0.lowerBound >= editor.selectionEnd }) ?? ranges.first else {
            tab.showTransientStatus(
                partial
                    ? Strings.text("live.nonePartial", "No words underlined in the checked portion.")
                    : Strings.text("live.none", "No words underlined in eligible prose."))
            return
        }
        if EditorWindowController.selectSpellingIssue(range, in: editor, macros: EditorServices.current?.macros) {
            tab.showTransientStatus(
                partial
                    ? Strings.text(
                        "live.partial", "Selected a possible misspelling. Only part of the document was checked.")
                    : Strings.text(
                        "live.selected", "Possible misspelling selected. Use Check Spelling in Selection to review it.")
            )
        }
    }
}

extension EditorWindowController {
    var canToggleLiveSpelling: Bool {
        guard let doc = document as? TextDocument else { return false }
        return doc.liveSpelling != nil
            ? isActiveTab && workspaceOwnsCommandFocus : canChooseProofreadingLanguage && ProseSnapshot.supports(doc)
    }

    @objc func toggleLiveSpelling(_ sender: Any?) {
        guard canToggleLiveSpelling, let doc = document as? TextDocument else { return }
        if let live = doc.liveSpelling {
            live.stop(doc)
            doc.liveSpelling = nil
            showTransientStatus(Strings.text("live.off", "Live spelling is off for this document."))
        } else {
            let live = LiveSpelling()
            doc.liveSpelling = live
            doc.observeProseIndex { [weak doc] in
                guard let doc, let grammar = doc.structureGrammar, ProseSnapshot.commentGrammars.contains(grammar)
                else { return }
                doc.liveSpelling?.schedule(doc)
            }
            live.schedule(doc)
            showTransientStatus(
                Strings.text(
                    "live.on",
                    "Checking eligible prose with the Mac spelling checker. Use Next Underlined Word to review results."
                ))
        }
    }

    @objc func nextLiveSpellingIssue(_ sender: Any?) {
        guard canChooseProofreadingLanguage, let doc = document as? TextDocument else { return }
        doc.liveSpelling?.navigate(self)
    }
}
