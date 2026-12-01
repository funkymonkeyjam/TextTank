// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Binds responses to the invoking document, view, revision, selection and explicitly started server.
@MainActor struct LanguageCaretRequest {
    let binding: LanguageServerDocument
    let version: Int
    let caret: Int
    let anchor: Int
    weak var pane: EditorWindowController?
    weak var editor: TTEditor?
    let position: [String: Int]

    init(in pane: EditorWindowController, actions: LanguageDocumentActions) throws {
        guard let doc = pane.document as? TextDocument, pane.activeEditor.selectionCount == 1 else {
            throw LanguageServerFailure("Place a single caret on the symbol first.")
        }
        let editor = pane.activeEditor
        guard let position = LanguageServerDocument.position(in: editor, byte: editor.selectionCaret)
        else { throw FormFailure.changed }
        binding = try actions.connect(doc)
        version = binding.version
        caret = editor.selectionCaret
        anchor = editor.selectionAnchor
        self.position = position
        self.pane = pane
        self.editor = editor
    }
    func validate() throws -> (EditorWindowController, TTEditor) {
        guard binding.isCurrent(version), let pane, let editor, pane.document === binding.document,
            pane.activeEditor === editor, editor.selectionCount == 1, editor.selectionCaret == caret,
            editor.selectionAnchor == anchor
        else { throw FormFailure.changed }
        return (pane, editor)
    }
    var params: [String: Any] { ["textDocument": ["uri": binding.uri], "position": position] }
}

@MainActor extension LanguageDocumentActions {
    struct CompletionEdit {
        let range: NSRange
        let text: String
    }
    struct Completion {
        let title: String
        let detail: String
        let changes: [CompletionEdit]
    }
    func showCompletions(in pane: EditorWindowController) {
        do {
            let intent = try LanguageCaretRequest(in: pane, actions: self)
            let source = pane.activeEditor
            guard !source.readOnly else { throw LanguageServerFailure("This file is read-only.") }
            let capture = try ReviewSnapshotCapture.document(source)
            let prefix = (source.completionPrefix ?? "").utf8.count
            let fallback =
                intent.anchor == intent.caret
                ? NSRange(location: intent.caret - prefix, length: prefix)
                : NSRange(location: min(intent.anchor, intent.caret), length: abs(intent.anchor - intent.caret))
            let picker = ChoicePanel(
                title: "Language Completions", identifier: "language.completions",
                action: "Insert Completion", filterLabel: "Filter completions")
            var choices: [Completion] = []
            var inserted = false
            picker.rows = {
                choices.enumerated().map {
                    .init(id: String($0.offset), title: $0.element.title, detail: $0.element.detail)
                }
            }
            picker.emptyMessage = "Requesting completions…"
            picker.choose = { id in
                _ = try intent.validate()
                guard let index = Int(id), choices.indices.contains(index) else { throw FormFailure.changed }
                let request = ReviewRequest(capture: capture)
                let snapshot = capture.snapshot
                let edits = choices[index].changes.map { change in
                    let range = change.range.location..<NSMaxRange(change.range)
                    return ReviewEdit(
                        range: .init(snapshot: snapshot.id, lower: range.lowerBound, upper: range.upperBound),
                        expected: snapshot.bytes.subdata(in: range), replacement: Data(change.text.utf8))
                }
                guard let handle = request.issue(edits: edits) else { throw FormFailure.changed }
                switch handle.apply() {
                case .applied, .noChange:
                    inserted = true
                    return true
                case .rejected(let reason): throw reason
                }
            }
            let id = try session.request("textDocument/completion", intent.params) { [weak picker] result in
                guard let picker, picker.form.acceptsActions else { return }
                do {
                    let (_, editor) = try intent.validate()
                    let response = try result.get()
                    let items =
                        response as? [[String: Any]] ?? (response as? [String: Any])?["items"] as? [[String: Any]] ?? []
                    choices = items.prefix(256).compactMap {
                        Self.completion($0, editor: editor, snapshot: capture.snapshot, fallback: fallback)
                    }
                    picker.emptyMessage = "No matching completions."
                    picker.refresh()
                    Announce.say("\(choices.count) completions.", from: picker.form.window)
                } catch { picker.form.showValidation(error) }
            }
            picker.onClose = { [weak session, weak source] in
                session?.cancel(id)
                if inserted, let source { EditorLifetime.activate(source) }
            }
            picker.show()
        } catch { pane.setStatusMessage(error.localizedDescription) }
    }

    private static func completion(_ item: [String: Any], editor: TTEditor, snapshot: TextSnapshot, fallback: NSRange)
        -> Completion?
    {
        guard let label = item["label"] as? String, !label.isEmpty,
            (item["insertTextFormat"] as? Int ?? 1) == 1, item["command"] == nil
        else { return nil }
        func edit(_ range: NSRange, _ text: String) -> CompletionEdit? {
            guard range.location >= 0, NSMaxRange(range) <= snapshot.bytes.count, text.utf8.count <= 65536 else {
                return nil
            }
            return CompletionEdit(range: range, text: text)
        }
        var changes: [CompletionEdit] = []
        if let raw = item["textEdit"] {
            guard let value = raw as? [String: Any], let text = value["newText"] as? String,
                let span = LanguageServerDocument.range(value["range"] ?? value["replace"], in: editor),
                NSLocationInRange(editor.selectionCaret, span) || NSMaxRange(span) == editor.selectionCaret,
                let change = edit(span, text)
            else { return nil }
            changes.append(change)
        } else {
            guard let change = edit(fallback, item["insertText"] as? String ?? label) else { return nil }
            changes.append(change)
        }
        if let extra = item["additionalTextEdits"] {
            guard let list = extra as? [[String: Any]], list.count <= 32 else { return nil }
            for row in list {
                guard let text = row["newText"] as? String,
                    let range = LanguageServerDocument.range(row["range"], in: editor),
                    let change = edit(range, text)
                else { return nil }
                changes.append(change)
            }
        }
        changes.sort { $0.range.location < $1.range.location }
        for (previous, next) in zip(changes, changes.dropFirst()) {
            guard previous.range.location < next.range.location,
                NSMaxRange(previous.range) <= next.range.location
            else { return nil }
        }
        return Completion(
            title: String(label.prefix(256)), detail: String((item["detail"] as? String ?? "").prefix(256)),
            changes: changes)
    }
}

@MainActor extension LanguageDocumentActions {
    struct Definition {
        let file: URL
        let range: [String: Any]
        let line: Int
    }

    func fileInWorkspace(_ value: Any?) -> URL? {
        guard let raw = value as? String, let url = URL(string: raw), url.isFileURL,
            url.host == nil || url.host == "" || url.host == "localhost",
            url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
            url.pathExtension.lowercased() != WorkspaceStore.sessionFileExtension,
            store.state.workspaceFolder(for: url) == root, WorkspaceBuildPreparation.contains(url, in: root)
        else { return nil }
        return WorkspaceBuildPreparation.canonical(url)
    }

    func showDefinitions(in pane: EditorWindowController) {
        do {
            let intent = try LanguageCaretRequest(in: pane, actions: self)
            let picker = ChoicePanel(
                title: "Go to Definition", identifier: "language.definitions",
                action: "Go to Location", filterLabel: "Filter definitions")
            var locations: [Definition] = []
            var opening: Task<Void, Never>?
            picker.rows = {
                locations.enumerated().map { index, location in
                    .init(
                        id: String(index), title: "\(location.file.lastPathComponent) · Line \(location.line + 1)",
                        detail: String(
                            location.file.path.dropFirst(WorkspaceBuildPreparation.canonical(root).path.count)))
                }
            }
            picker.emptyMessage = "Finding definitions…"
            picker.choose = { [weak picker] key in
                _ = try intent.validate()
                guard let picker, let index = Int(key), locations.indices.contains(index), opening == nil else {
                    return false
                }
                let place = locations[index]
                opening = Task { [weak picker] in
                    defer { opening = nil }
                    guard let picker else { return }
                    do {
                        let existing = { NSDocumentController.shared.document(for: place.file) as? TextDocument }
                        let pinnedURL = TextDocument.canonicalDiskURL(place.file)
                        var captured: CapturedFileRead?
                        if existing() == nil {
                            captured = try await Task.detached(priority: .userInitiated) {
                                try WorkspaceStore.captureRegularFile(
                                    pinnedURL, maximumBytes: SizePolicy.standard.functionNavigation)
                            }.value
                        }
                        let (sourcePane, _) = try intent.validate()
                        guard !Task.isCancelled, picker.form.acceptsActions,
                            fileInWorkspace(place.file.absoluteString) == place.file
                        else { throw FormFailure.changed }
                        let from = VisitedPlace(sourcePane)
                        let target: TextDocument
                        if let open = existing() {
                            target = open
                        } else if let captured {
                            target = try DocumentFactory.openCaptured(
                                captured, from: place.file, expectedDiskURL: pinnedURL)
                        } else {
                            throw FormFailure.changed
                        }
                        guard let destination = target.presentation,
                            target.editor.byteLength <= SizePolicy.standard.functionNavigation,
                            let range = LanguageServerDocument.range(place.range, in: target.editor)
                        else { throw FormFailure.changed }
                        target.showWindows()
                        let editor = destination.activeEditor
                        editor.setSelectionAnchor(range.location, caret: NSMaxRange(range))
                        editor.scrollCaretIntoView()
                        if from != VisitedPlace(destination) { destination.host.visitHistory.depart(from) }
                        picker.form.close()
                        EditorLifetime.activate(editor)
                    } catch { if !Task.isCancelled { picker.form.showValidation(error) } }
                }
                return false
            }
            let id = try session.request("textDocument/definition", intent.params) { [weak picker] result in
                guard let picker, picker.form.acceptsActions else { return }
                do {
                    _ = try intent.validate()
                    let value = try result.get()
                    let rows = value as? [[String: Any]] ?? (value as? [String: Any]).map { [$0] } ?? []
                    locations = rows.prefix(256).compactMap { row in
                        guard let url = fileInWorkspace(row["targetUri"] ?? row["uri"]),
                            let span = (row["targetSelectionRange"] ?? row["range"]) as? [String: Any],
                            let start = span["start"] as? [String: Any],
                            let line = start["line"] as? Int, line >= 0, line <= Int32.max
                        else { return nil }
                        return Definition(file: url, range: span, line: line)
                    }
                    picker.emptyMessage = "No matching definitions in this folder."
                    picker.refresh()
                    Announce.say("\(locations.count) definitions.", from: picker.form.window)
                } catch { picker.form.showValidation(error) }
            }
            picker.onClose = { [weak session] in
                opening?.cancel()
                session?.cancel(id)
            }
            picker.show()
        } catch { pane.setStatusMessage(error.localizedDescription) }
    }
}
