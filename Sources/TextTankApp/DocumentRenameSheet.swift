// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// DS-42, DS-44, DS-45, DS-70, DS-73. The sheet owns the proposed name until the
/// coordinated operation finishes. A cancellation request is not a rollback.
@MainActor final class DocumentRenameSheet: NSObject, NSTextFieldDelegate {
    private let form = FormPanel(
        title: "Rename Document", identifier: "document.rename", size: NSSize(width: 480, height: 230))
    private let original: String
    private let submit: (String, @escaping (String?) -> Void) -> Void
    private let cancel: () -> Void
    private var reviewedName: String?
    private var pending = false
    private var cancelling = false
    private lazy var name = form.field("New name", value: original, identifier: "document.rename.name")
    private lazy var rename = form.button("Rename", identifier: "document.rename.submit") { [weak self] in
        self?.renameDocument()
    }

    private init(
        original: String, submit: @escaping (String, @escaping (String?) -> Void) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.original = original
        self.submit = submit
        self.cancel = cancel
        super.init()
    }

    static func present(
        in window: NSWindow, original: String, submit: @escaping (String, @escaping (String?) -> Void) -> Void,
        cancel: @escaping () -> Void
    ) {
        guard window.attachedSheet == nil else { return }
        DocumentRenameSheet(original: original, submit: submit, cancel: cancel).show(in: window)
    }

    nonisolated static func validationError(_ name: String, original: String) -> String? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name != ".", name != ".." else {
            return "Enter a file name other than “.” or “..”."
        }
        // A combining mark can make a slash part of a larger Swift Character.
        guard !name.utf8.contains(47), !name.utf8.contains(58),
            !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
            name.rangeOfCharacter(from: .newlines) == nil
        else { return "Use a single name without a slash, colon, line break or control character." }
        guard name.utf16.count <= 255 else { return "Enter a shorter file name." }
        guard !name.utf8.elementsEqual(original.utf8) else { return "Enter a different file name." }
        return nil
    }

    private func show(in parent: NSWindow) {
        form.retainPresentationOwner(self)
        form.note("Rename the file in its current folder. Your unsaved edits stay in this document.")
        name.delegate = self
        name.usesSingleLineMode = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        form.add(NSView())
        let dismiss = form.button("Cancel", identifier: "document.rename.cancel", cancel: true) { [weak self] in
            self?.requestCancel()
        }
        rename.keyEquivalent = "\r"
        form.cycleTab(through: [name, dismiss, rename])
        form.shouldCloseWindow = { [weak self] in
            self?.requestCancel()
            return false
        }
        form.window.initialFirstResponder = name
        form.show(parent: parent)
        let stem = (original as NSString).deletingPathExtension
        if let editor = name.currentEditor() as? NSTextView, editor.string.utf8.elementsEqual(original.utf8) {
            editor.setSelectedRange(NSRange(location: 0, length: stem.utf16.count))
        }
    }

    private func requestCancel() {
        guard pending else { return form.close() }
        guard !cancelling else { return }
        cancelling = true
        form.setActionEnabled("document.rename.cancel", false)
        cancel()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else {
            return false
        }
        renameDocument()
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        form.clearValidation()
        reviewedName = nil
        setTitle("Rename")
    }

    private func setTitle(_ title: String) {
        rename.title = title
        ControlPresentation.label("\(title) in Rename Document", control: rename)
    }

    private func explain(_ message: String) {
        let error = NSError(domain: "TextTank.Rename", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        form.showValidation(error, field: name)
    }

    private func renameDocument() {
        guard !pending, form.commitEditing() else { return }
        let proposed = name.stringValue
        if let message = Self.validationError(proposed, original: original) {
            explain(message)
            return
        }
        let newExtension = (proposed as NSString).pathExtension
        let oldExtension = (original as NSString).pathExtension
        if !newExtension.utf8.elementsEqual(oldExtension.utf8), reviewedName?.utf8.elementsEqual(proposed.utf8) != true
        {
            reviewedName = proposed
            setTitle("Change Extension")
            explain(
                "Changing the file extension may change which app opens the file. Choose Change Extension to rename it."
            )
            return
        }
        form.clearValidation()
        pending = true
        name.isEnabled = false
        rename.isEnabled = false
        setTitle("Renaming…")
        submit(proposed) { [weak self] error in
            guard let self, self.pending else { return }
            self.pending = false
            guard let error, !self.cancelling else { return self.form.close() }
            self.name.isEnabled = true
            self.rename.isEnabled = true
            self.reviewedName = nil
            self.setTitle("Rename")
            self.explain(error)
        }
    }
}
