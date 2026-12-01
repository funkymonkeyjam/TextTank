// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

@MainActor struct LanguageDocumentActions {
    let session: WorkspaceLanguageSession
    let root: URL
    let store: WorkspaceBrowserStore

    static func available(for file: URL) -> Self? {
        guard let browser = EditorServices.current?.workspaceBrowser,
            let root = browser.store.state.workspaceFolder(for: file),
            WorkspaceBuildPreparation.contains(file, in: root),
            let session = browser.languageTools.session(for: root), session.phase == .running
        else { return nil }
        return Self(session: session, root: root, store: browser.store)
    }

    func connect(_ document: TextDocument) throws -> LanguageServerDocument {
        guard let url = document.fileURL, document.isOpen, document.deferredLargeFileLanguage == nil,
            document.editor.byteLength <= SizePolicy.standard.functionNavigation
        else { throw LanguageServerFailure("Language tools are available for files up to 2 MiB.") }
        let urlKey = WorkspaceBuildPreparation.canonical(url)
        let current = session.documents[urlKey.absoluteString]
        if let current, current.document === document {
            do {
                try current.synchronize()
                return current
            } catch { current.close() }
        }
        guard session.documents[urlKey.absoluteString] == nil else { throw FormFailure.changed }
        document.languageDocument?.close()
        let binding = LanguageServerDocument(document: document, file: urlKey, session: session) { [weak store, root] in
            store?.state.workspaceFolder(for: url) == root && WorkspaceBuildPreparation.contains(url, in: root)
        }
        try binding.synchronize()
        session.documents[binding.uri] = binding
        document.languageDocument = binding
        return binding
    }

    func supports(_ capability: String) -> Bool {
        if let flag = session.capabilities[capability] as? Bool { return flag }
        return session.capabilities[capability] is [String: Any]
    }

    func showHover(in pane: EditorWindowController) {
        guard let doc = pane.document as? TextDocument else { return }
        let form = FormPanel(title: "Hover Information", identifier: "language.hover")
        let label = NSTextField(wrappingLabelWithString: "Requesting information…")
        label.isSelectable = true
        label.identifier = .init("language.hover.text")
        form.add(label)
        form.button("Close", identifier: "language.hover.close", cancel: true) { [weak form] in form?.close() }
        form.show()
        do {
            let binding = try connect(doc), version = binding.version, caret = pane.activeEditor.selectionCaret
            guard let position = LanguageServerDocument.position(in: pane.activeEditor, byte: caret)
            else { throw FormFailure.changed }
            let id = try session.request(
                "textDocument/hover", ["textDocument": ["uri": binding.uri], "position": position]
            ) {
                [weak form, weak label, weak pane] result in
                guard let form, form.acceptsActions, let label else { return }
                do {
                    guard binding.isCurrent(version), pane?.document === doc, pane?.activeEditor.selectionCaret == caret
                    else { throw FormFailure.changed }
                    let value = try result.get() as? [String: Any]
                    label.stringValue = Self.hoverText(value?["contents"]) ?? "No hover information at this position."
                    Announce.say(label.stringValue, from: form.window)
                } catch { form.showValidation(error) }
            }
            form.onClose = { [weak session] in session?.cancel(id) }
        } catch { form.showValidation(error) }
    }

    private static func hoverText(_ raw: Any?) -> String? {
        let parts = raw as? [Any] ?? raw.map { [$0] } ?? []
        let value = parts.prefix(16).compactMap {
            ($0 as? String) ?? (($0 as? [String: Any])?["value"] as? String)
        }.map { String($0.prefix(2048)) }.joined(separator: "\n\n")
        return value.isEmpty ? nil : String(value.prefix(4096))
    }

    func showDiagnostics(in pane: EditorWindowController) {
        guard let doc = pane.document as? TextDocument else { return }
        do {
            let binding = try connect(doc)
            binding.diagnosticsPanel?.showAgain()
            if binding.diagnosticsPanel != nil { return }
            let picker = ChoicePanel(
                title: "Language Diagnostics", identifier: "language.diagnostics",
                action: "Go to Location", filterLabel: "Filter diagnostics")
            binding.diagnosticsPanel = picker
            var targets: [String: (Int, Int, NSRange)] = [:]
            picker.rows = { [weak binding, weak picker] in
                targets.removeAll()
                guard let binding else { return [] }
                picker?.emptyMessage =
                    binding.receivedDiagnostics ? "No matching diagnostics." : "No diagnostics received."
                return binding.diagnostics.enumerated().map { index, diagnostic in
                    let key = "\(binding.version)-\(index)"
                    targets[key] = (binding.version, index, diagnostic.span)
                    return .init(
                        id: key, title: diagnostic.title, detail: diagnostic.detail,
                        enabled: diagnostic.locationConfirmed)
                }
            }
            var navigated = false
            picker.choose = { [weak pane, weak binding] key in
                guard let binding, let (version, index, span) = targets[key], binding.isCurrent(version),
                    binding.diagnostics.indices.contains(index), binding.diagnostics[index].span == span,
                    binding.diagnostics[index].locationConfirmed,
                    let pane, pane.document === binding.document
                else { throw FormFailure.changed }
                let from = VisitedPlace(pane)
                pane.activeEditor.setSelectionAnchor(span.location, caret: NSMaxRange(span))
                pane.activeEditor.scrollCaretIntoView()
                if from != VisitedPlace(pane) { pane.host.visitHistory.depart(from) }
                navigated = true
                return true
            }
            binding.refreshDiagnostics = { [weak picker] in picker?.refresh() }
            picker.onClose = { [weak binding, weak pane] in
                if navigated, let pane, pane.document === binding?.document {
                    EditorLifetime.activate(pane.activeEditor)
                }
                binding?.refreshDiagnostics = nil
                binding?.diagnosticsPanel = nil
            }
            picker.show()
        } catch { pane.setStatusMessage(error.localizedDescription) }
    }
}
