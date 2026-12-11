// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

enum PreviewFormattedProse {
    static let limit = 256 * 1_024
    static let externalUTF16 = NSPasteboard.PasteboardType("public.utf16-external-plain-text")

    struct Selection: Equatable {
        let address: URL
        let ticket: Int
        let scope: Int
    }

    struct Payload {
        let html: Data
        let text: String
        let externalText: Data

        init?(html: String, text: String) {
            guard !html.isEmpty, !text.isEmpty,
                html.utf8.prefix(limit + 1).count <= limit,
                text.utf8.prefix(limit + 1).count <= limit,
                text.utf16.prefix(limit / 2).count < limit / 2,
                let externalText = text.data(using: .utf16), externalText.count <= limit
            else { return nil }
            self.html = Data(html.utf8)
            self.text = text
            self.externalText = externalText
        }

        @MainActor func item() -> NSPasteboardItem? {
            let item = NSPasteboardItem()
            guard item.setData(html, forType: .html), item.setString(text, forType: .string),
                item.setData(externalText, forType: externalUTF16)
            else { return nil }
            return item
        }
    }

    enum Capture {
        case ready(Payload)
        case stale, empty, tooLarge, unavailable
    }

    @MainActor static func menuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: Strings.text("preview.formattedCopy.command", "Copy as Formatted Prose"),
            action: #selector(EditorWindowController.copyAsFormattedProse(_:)), keyEquivalent: "")
        item.toolTip = Strings.text(
            "preview.formattedCopy.help", "Copy the selected Markdown preview with formatting and plain text.")
        return item
    }
}

extension EditorWindowController {
    private struct FormattedCopyContext: Equatable {
        let presenter: ObjectIdentifier
        let responder: ObjectIdentifier
        let selection: PreviewFormattedProse.Selection
        let document: ObjectIdentifier
        let revision: UInt
        let loadEpoch: UInt
        let mode: DocumentViewMode
    }

    private var formattedCopyTarget: (PreviewWebPresenter, FormattedCopyContext)? {
        guard isActiveTab, isPresented, workspaceOwnsCommandFocus, !statusClosed, !CompareCommandScope.blocksWorkspace,
            viewMode != .source, let document = document as? TextDocument, document.isOpen,
            let coordinator = previewCoordinator, coordinator.isCurrent, let presenter = coordinator.pane.webPresenter,
            let web = presenter.webView, let responder = hostWindow?.firstResponder as? NSView,
            responder.isDescendant(of: web), let selection = presenter.formattedCopySelection
        else { return nil }
        return (
            presenter,
            FormattedCopyContext(
                presenter: ObjectIdentifier(presenter), responder: ObjectIdentifier(responder), selection: selection,
                document: ObjectIdentifier(document), revision: document.editor.revision, loadEpoch: document.loadEpoch,
                mode: viewMode)
        )
    }

    func canCopyAsFormattedProse(_ sender: Any?) -> Bool {
        guard let (_, current) = formattedCopyTarget else { return false }
        if let captured = (sender as? NSMenuItem)?.representedObject as? FormattedCopyContext {
            return captured == current
        }
        return true
    }

    func formattedCopyContextMenuItem() -> NSMenuItem? {
        guard let (_, current) = formattedCopyTarget else { return nil }
        let item = PreviewFormattedProse.menuItem()
        item.target = self
        // Context menu tracking can outlast a selection, render, or tab.
        item.representedObject = current
        return item
    }

    @objc func copyAsFormattedProse(_ sender: Any?) {
        guard canCopyAsFormattedProse(sender), let (presenter, context) = formattedCopyTarget else { return }
        guard let board = RuntimeEnvironment.current.generalPasteboard() else {
            tellFormattedCopyFailure("preview.formattedCopy.failed", "Couldn’t copy the formatted selection.")
            return
        }
        let changeCount = board.changeCount
        Task { [weak self, weak presenter] in
            guard let presenter else { return }
            let result = await presenter.captureFormattedProse(context.selection)
            guard let self else { return }
            switch result {
            case .stale:
                self.tellFormattedCopyStale()
            case .empty:
                self.tellFormattedCopyFailure("preview.formattedCopy.empty", "Select text in Markdown Preview to copy.")
            case .tooLarge:
                self.tellFormattedCopyFailure(
                    "preview.formattedCopy.limit", "The formatted selection is too large to copy. Select less text.")
            case .unavailable:
                self.tellFormattedCopyFailure("preview.formattedCopy.failed", "Couldn’t copy the formatted selection.")
            case .ready(let payload):
                guard let item = payload.item() else {
                    self.tellFormattedCopyFailure(
                        "preview.formattedCopy.failed", "Couldn’t copy the formatted selection.")
                    return
                }
                guard await presenter.confirmFormattedCopySelection(context.selection),
                    self.formattedCopyTarget?.1 == context
                else {
                    self.tellFormattedCopyStale()
                    return
                }
                guard board.changeCount == changeCount else {
                    self.tellFormattedCopyFailure(
                        "preview.formattedCopy.clipboardChanged",
                        "The clipboard changed before the selection was copied.")
                    return
                }
                board.clearContents()
                if board.writeObjects([item]) {
                    self.showTransientStatus(Strings.text("preview.formattedCopy.copied", "Formatted prose copied."))
                } else {
                    self.tellFormattedCopyFailure(
                        "preview.formattedCopy.failed", "Couldn’t copy the formatted selection.")
                }
            }
        }
    }

    private func tellFormattedCopyStale() {
        tellFormattedCopyFailure("preview.formattedCopy.stale", "The Preview selection changed before it was copied.")
    }

    private func tellFormattedCopyFailure(_ key: String, _ english: String) {
        guard isActiveTab, isPresented, workspaceOwnsCommandFocus else { return }
        showTransientStatus(Strings.text(key, english))
    }
}
