// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

@MainActor enum GitBlameWindow {
    static func show(in pane: EditorWindowController, file: URL, currentLine: Bool) {
        guard let doc = pane.document as? TextDocument, doc.isOpen, doc.fileURL == file else { return }
        let editor = pane.activeEditor
        guard editor.byteLength <= SizePolicy.standard.runIO else {
            pane.setStatusMessage(GitBlame.Failure.unavailable.localizedDescription)
            return
        }
        guard let bytes = editor.checkedUTF8Data else {
            pane.setStatusMessage("The editor could not capture this file for Git blame.")
            return
        }
        let version = editor.revision, encoding = doc.format.encoding
        let line = currentLine ? editor.historyLine(at: editor.selectionCaret) : nil
        let panel = ChoicePanel(
            title: "Git Blame — " + file.lastPathComponent, identifier: "git.blame",
            action: "Go to Line", filterLabel: "Find a line, author or commit")
        panel.emptyMessage = "Reading local Git history…"
        panel.show()
        let read = Task { [weak panel, weak doc, weak pane, weak editor] in
            do {
                let results = try await GitBlame.read(file: file, encoding: encoding, current: bytes, only: line)
                try Task.checkCancellation()
                guard let panel, let doc, doc.isOpen, doc.fileURL == file, editor?.revision == version else {
                    throw FormFailure.changed
                }
                let rows: [ChoicePanel.Row] = results.map { line in
                    let prefix = "Line \(line.number) · "
                    if let credit = line.credit {
                        let date = credit.date.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
                        return .init(
                            id: String(line.number), title: prefix + credit.author,
                            detail: String(credit.hash.prefix(12)) + date + " · " + credit.subject)
                    }
                    return .init(id: String(line.number), title: prefix + "Uncommitted change")
                }
                panel.emptyMessage = rows.isEmpty ? "There is no file content on this line." : "No matching lines."
                panel.filteredRows = { query in
                    query.isEmpty
                        ? rows
                        : rows.filter {
                            $0.title.localizedCaseInsensitiveContains(query)
                                || $0.detail.localizedCaseInsensitiveContains(query)
                        }
                }
                panel.choose = { [weak pane, weak doc, weak editor] id in
                    guard let pane, let doc, let editor, doc.isOpen, doc.fileURL == file,
                        doc.editor.revision == version,
                        pane.document === doc, EditorLifetime.isOpen(editor),
                        let match = results.first(where: { String($0.number) == id })
                    else { throw FormFailure.changed }
                    let origin = EditorLifetime.visitOrigin(for: editor)
                    EditorLifetime.activate(editor)
                    editor.setSelectionAnchor(match.offset, caret: match.offset)
                    if origin != EditorLifetime.visitOrigin(for: editor) {
                        EditorLifetime.recordJump(from: origin, in: editor)
                    }
                    return true
                }
                panel.refresh()
            } catch {
                guard !Task.isCancelled, let panel else { return }
                panel.emptyMessage = "Git blame is unavailable."
                panel.refresh()
                panel.form.showValidation(error)
            }
        }
        panel.onClose = { read.cancel() }
    }
}
