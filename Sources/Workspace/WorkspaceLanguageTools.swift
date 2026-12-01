// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

@MainActor final class WorkspaceLanguageTools {
    private var sessions: [String: WorkspaceLanguageSession] = [:]
    private var forms: [String: FormPanel] = [:]
    var searchPath: () -> String? = { nil }

    func session(for folder: URL) -> WorkspaceLanguageSession? {
        sessions[WorkspaceBrowserState.identity(folder)]
    }
    func remove(_ folder: URL) {
        let key = WorkspaceBrowserState.identity(folder)
        forms[key]?.close()
        sessions.removeValue(forKey: key)?.stop(immediately: true)
    }
    func stopAll() {
        for session in sessions.values { session.stop(immediately: true) }
    }
    func show(folder: URL, store: WorkspaceBrowserStore) {
        let key = WorkspaceBrowserState.identity(folder)
        guard store.contains(folder) else { return }
        if let form = forms[key] {
            form.window.makeKeyAndOrderFront(nil)
            return
        }
        let session = sessions[key] ?? WorkspaceLanguageSession(folder: folder)
        sessions[key] = session
        let saved = store.state.languageTools?[key]
        let form = FormPanel(
            title: "Language Server — " + folder.lastPathComponent, identifier: "workspace.languageServer")
        forms[key] = form
        form.note(
            "Start runs the local tool for this session. Using a language action shares that file and its edits with the tool until you close the file or stop the tool."
        )
        let path = form.field("Executable", value: saved?.executable ?? "", identifier: "languageServer.path")
        let choose = form.button("Choose…", identifier: "languageServer.choose") { [weak form] in
            guard let form else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Choose Tool"
            panel.beginSheetModal(for: form.window) { result in
                if result == .OK, let url = panel.url { path.stringValue = url.path }
            }
        }
        let caption = NSTextField(labelWithString: "Arguments (one per line)")
        form.add(caption)
        let scroll = NSTextView.scrollableTextView()
        let arguments = scroll.documentView as! NSTextView
        arguments.identifier = .init("languageServer.arguments")
        arguments.isRichText = false
        arguments.isAutomaticQuoteSubstitutionEnabled = false
        arguments.isAutomaticDashSubstitutionEnabled = false
        arguments.setAccessibilityLabel(caption.stringValue)
        arguments.string = saved?.arguments.joined(separator: "\n") ?? ""
        form.add(scroll)
        scroll.heightAnchor.constraint(equalToConstant: 64).isActive = true
        let status = NSTextField(wrappingLabelWithString: session.status)
        status.identifier = .init("languageServer.status")
        status.setAccessibilityLabel("Language server status")
        form.add(status)
        func configuration() -> WorkspaceLanguageTool {
            WorkspaceLanguageTool(
                executable: path.stringValue,
                arguments: arguments.string.isEmpty ? [] : arguments.string.components(separatedBy: "\n"))
        }
        let save = form.button("Save", identifier: "languageServer.save") { [weak form] in
            guard let form, session.phase == .stopped else { return }
            do {
                try store.setLanguageTool(path.stringValue.isEmpty ? nil : configuration(), for: folder)
                form.clearValidation()
                status.stringValue = path.stringValue.isEmpty ? "Tool removed" : "Saved · Stopped"
                Announce.say(status.stringValue, from: form.window)
            } catch { form.showValidation(error, field: path) }
        }
        let start = form.button("Start", identifier: "languageServer.start") { [weak self, weak form] in
            guard let self, let form, session.phase == .stopped else { return }
            do {
                let tool = configuration()
                try store.setLanguageTool(tool, for: folder)
                form.clearValidation()
                try session.start(tool, searchPath: self.searchPath())
            } catch { form.showValidation(error, field: path) }
        }
        let stop = form.button("Stop", identifier: "languageServer.stop") { session.stop() }
        let done = form.button("Close", identifier: "languageServer.close", cancel: true) { [weak form] in form?.close()
        }
        let refresh = { [weak session, weak form] in
            guard let session, let form else { return }
            let editable = session.phase == .stopped
            path.isEditable = editable
            arguments.isEditable = editable
            choose.isEnabled = editable
            save.isEnabled = editable
            start.isEnabled = editable
            stop.isEnabled = session.phase == .starting || session.phase == .running
            status.stringValue = session.status
            if form.window.isVisible { Announce.say(session.status, from: form.window) }
        }
        session.changed = refresh
        form.onClose = { [weak self, weak session] in
            session?.changed = nil
            self?.forms.removeValue(forKey: key)
        }
        path.nextKeyView = arguments
        arguments.nextKeyView = choose
        form.cycleTab(through: [path, arguments, choose, save, start, stop, done])
        form.window.initialFirstResponder = path
        refresh()
        form.show()
    }
}
