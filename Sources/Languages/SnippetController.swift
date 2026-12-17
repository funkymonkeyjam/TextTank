// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
import TextTankCore

@MainActor final class SnippetController: NSObject, NSMenuItemValidation {
    private let editorProvider: () -> TTEditor?
    private let storage: URL
    private var manager: LibraryManager?
    var isManaging: Bool { manager != nil }
    private var picker: ChoicePanel?

    init(editor: @escaping () -> TTEditor?, storage: URL = AppStorage.url(.snippets)) {
        editorProvider = editor
        self.storage = storage
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(insertSnippet(_:)) || editorProvider()?.readOnly == false
    }

    private func storedBytes() throws -> Data? {
        do { return try PrivateFileStore.read(storage, maximumBytes: SnippetLibrary.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }
    private func load(_ bytes: Data?) throws -> SnippetLibrary {
        try bytes.map(SnippetLibrary.decode) ?? SnippetLibrary()
    }

    @objc func insertSnippet(_ sender: Any?) {
        if let picker {
            picker.showAgain()
            return
        }
        guard let editor = editorProvider(), !editor.readOnly else { return }
        do {
            let library = try load(storedBytes())
            guard !library.snippets.isEmpty else {
                manageSnippets(nil)
                return
            }
            let revision = editor.revision, selection = editor.selectionSnapshot
            let epoch = EditorLifetime.document(for: editor)?.loadEpoch
            let panel = ChoicePanel(
                title: "Insert Snippet", identifier: "snippet.choose", action: "Insert", filterLabel: "Find a snippet")
            picker = panel
            panel.onClose = { [weak self] in self?.picker = nil }
            panel.rows = { library.snippets.map { .init(id: $0.id.uuidString, title: $0.name) } }
            panel.choose = { [weak editor, weak self] id in
                guard let self, let editor, EditorLifetime.isOpen(editor), EditorLifetime.isVisible(editor),
                    editor.revision == revision, editor.selectionSnapshot == selection,
                    EditorLifetime.document(for: editor)?.loadEpoch == epoch
                else {
                    throw SnippetIssue(
                        "The document or selection changed. Close this list and choose Insert Snippet again.")
                }
                let latest = try self.load(self.storedBytes())
                guard let entry = library.snippets.first(where: { $0.id.uuidString == id }),
                    let current = latest.snippets.first(where: { $0.id == entry.id }),
                    current.body.utf8.elementsEqual(entry.body.utf8)
                else {
                    throw SnippetIssue("This snippet changed. Close the list and choose it again.")
                }
                try SnippetSession.insert(entry.body, in: editor)
                EditorLifetime.activate(editor)
                return true
            }
            panel.show()
        } catch { showReadError(error) }
    }

    @objc func manageSnippets(_ sender: Any?) {
        if let manager {
            manager.form.window.makeKeyAndOrderFront(nil)
            return
        }
        do {
            let baseline = try storedBytes()
            var working = try load(baseline)
            let initial = try working.encoded()
            let panel = LibraryManager(title: "Manage Snippets", identifier: "snippet.manager") {
                (try? working.encoded()) != initial
            }
            manager = panel
            panel.onClose = { [weak self] in self?.manager = nil }
            panel.rows = { working.snippets.map { .init(id: $0.id, name: $0.name) } }
            panel.rename = { id, name in
                if let index = working.snippets.firstIndex(where: { $0.id == id }) {
                    working.snippets[index].name = name
                }
            }
            func edit(_ existing: SavedSnippet?) {
                Self.edit(existing, parent: panel.form.window) { result in
                    if let index = working.snippets.firstIndex(where: { $0.id == result.id }) {
                        working.snippets[index] = result
                    } else {
                        working.snippets.append(result)
                    }
                    panel.reload(select: result.id)
                }
            }
            panel.add = { edit(nil) }
            panel.action("Add…", identifier: "snippet.manager.add") { [weak panel] in panel?.beginAdd() }
            panel.action("Edit…", identifier: "snippet.manager.edit", needsSelection: true) { [weak panel] in
                guard let id = panel?.selectedID, let entry = working.snippets.first(where: { $0.id == id }) else {
                    return
                }
                edit(entry)
            }
            panel.action("Delete…", identifier: "snippet.manager.delete", needsSelection: true) { [weak panel] in
                panel?.confirmDelete { id in working.snippets.removeAll { $0.id == id } }
            }
            panel.save = { [weak self] in
                guard let self else { return false }
                let bytes = try working.encoded()
                guard bytes != initial else { return true }
                try PrivateFileStore.prepareDirectory(self.storage.deletingLastPathComponent())
                // All snippet writers compare and publish under the same directory lock.
                let directory = try PrivateFileStore.directoryDescriptor(for: self.storage)
                defer { Darwin.close(directory) }
                guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
                    throw SnippetIssue("Another copy of TextTank is saving snippets. Try Save again.")
                }
                // The replacement policy must also see a publication followed by a sync error.
                defer { EditorServices.current?.settings?.refreshReplacementSnippets() }
                try PrivateFileStore.write(
                    bytes, to: self.storage, maximumBytes: SnippetLibrary.maximumBytes,
                    temporaryPrefix: ".snippets-",
                    beforeCommit: {
                        guard try self.storedBytes() == baseline else {
                            throw SnippetIssue(
                                "The saved snippets changed while this window was open. Keep a copy of your edits and reopen Manage Snippets."
                            )
                        }
                    }, requireMissing: baseline == nil)
                return true
            }
            panel.show()
        } catch { showReadError(error) }
    }

    private static func edit(_ existing: SavedSnippet?, parent: NSWindow, save: @escaping (SavedSnippet) -> Void) {
        let form = FormPanel(
            title: existing == nil ? "Add Snippet" : "Edit Snippet", identifier: "snippet.edit",
            size: NSSize(width: 540, height: 360))
        let name = form.field("Name", value: existing?.name ?? "", identifier: "snippet.edit.name")
        form.note(
            "Use ${1:name} for the first field, $2 for the next and $0 for the final cursor position. Repeat a number to fill its copies together."
        )
        let text = JSONLibraryEditor.makeTextView(size: NSSize(width: 480, height: 160))
        text.editor.identifier = .init("snippet.edit.body")
        ControlPresentation.label("Snippet text", control: text.editor)
        text.editor.string = existing?.body ?? ""
        form.add(text.scroll)
        text.scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
        form.button("Done", identifier: "snippet.edit.done") {
            do {
                let snippet = SavedSnippet(id: existing?.id ?? UUID(), name: name.stringValue, body: text.editor.string)
                var check = SnippetLibrary()
                check.snippets = [snippet]
                try check.validate()
                save(snippet)
                form.close()
            } catch { form.showValidation(error, field: name.stringValue.isEmpty ? name : text.editor) }
        }
        form.button("Cancel", identifier: "snippet.edit.cancel", cancel: true) { form.close() }
        form.window.initialFirstResponder = name
        form.show(parent: parent)
    }

    private func showReadError(_ error: Error) {
        let form = FormPanel(title: "Saved Snippets", identifier: "snippet.error")
        form.note("TextTank could not read the saved snippets. Check Snippets.json and open Manage Snippets again.")
        form.showValidation(error)
        form.button("Close", cancel: true) { form.close() }
        form.show()
    }
}
