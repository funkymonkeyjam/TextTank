// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

@MainActor extension LanguageDocumentActions {
    func rename(in pane: EditorWindowController) {
        do {
            let intent = try LanguageCaretRequest(in: pane, actions: self)
            let form = FormPanel(title: "Rename Symbol", identifier: "language.rename")
            form.note("Enter a new name to review the changes in this folder.")
            let name = form.field("New name", value: "", identifier: "language.rename.name")
            var request: Int?
            var preparing: Task<Void, Never>?
            let review = form.button("Review Changes", identifier: "language.rename.review") { [weak form] in
                guard let form, request == nil, preparing == nil else { return }
                do {
                    _ = try intent.validate()
                    let text = name.stringValue
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        !text.contains(where: { $0.isNewline }), text.utf8.count <= 1024
                    else {
                        throw LanguageServerFailure("Enter a name on one line.")
                    }
                    var params = intent.params
                    params["newName"] = text
                    let states = LanguageRenameReview.openStates(for: self)
                    form.clearValidation()
                    form.setActionEnabled("language.rename.review", false)
                    request = try session.request("textDocument/rename", params) { [weak form] reply in
                        request = nil
                        guard let form, form.acceptsActions else { return }
                        do {
                            _ = try intent.validate()
                            let plan = try LanguageRenamePlan(response: reply.get(), actions: self)
                            preparing = Task { [weak form] in
                                defer { preparing = nil }
                                guard let form else { return }
                                do {
                                    let review = try await LanguageRenameReview(plan, actions: self, states: states)
                                    try Task.checkCancellation()
                                    _ = try intent.validate()
                                    guard form.acceptsActions else { return }
                                    form.close()
                                    review.show(intent: intent)
                                } catch {
                                    if form.acceptsActions && !Task.isCancelled {
                                        form.showValidation(error)
                                        form.setActionEnabled("language.rename.review", true)
                                    }
                                }
                            }
                        } catch {
                            form.showValidation(error)
                            form.setActionEnabled("language.rename.review", true)
                        }
                    }
                } catch {
                    form.showValidation(error, field: name)
                    form.setActionEnabled("language.rename.review", true)
                }
            }
            review.keyEquivalent = "\r"
            let cancel = form.button("Cancel", identifier: "language.rename.cancel", cancel: true) { [weak form] in
                form?.close()
            }
            form.cycleTab(through: [name, review, cancel])
            form.onClose = { [weak session] in
                if let request { session?.cancel(request) }
                preparing?.cancel()
            }
            form.window.initialFirstResponder = name
            form.show()
        } catch { pane.setStatusMessage(error.localizedDescription) }
    }
}
