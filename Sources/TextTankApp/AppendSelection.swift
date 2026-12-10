// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

enum AppendDestination {
    case picked(URL, keep: Bool)
    case favorite(AppendFavorite)
}

private enum FavoriteChoice {
    case append(AppendFavorite), browse, cancel
}

extension EditorWindowController {
    var canAppendSelection: Bool {
        let editor = activeEditor
        return host.active === self && viewMode != .preview && !previewHasFocus && editor.selectionCount == 1
            && editor.selectionStart < editor.selectionEnd && !CompareCommandScope.blocksWorkspace
            && !((NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder is NSTextView)
    }

    @objc func appendSelectionToFile(_ sender: Any?) {
        Task { @MainActor in
            do {
                let message = try await appendSelection(destination: chooseAppendDestination)
                if let message { showTransientStatus(message) }
            } catch  where (error as NSError).code == NSUserCancelledError {
                return
            } catch { showTransientStatus(error.localizedDescription) }
        }
    }

    private func chooseAppendDestination() async throws -> AppendDestination? {
        guard let window = hostWindow, window.attachedSheet == nil else { return nil }
        let favorites = AppendFavorites.shared
        // A damaged or unsupported favorites list must not disable the ordinary file picker.
        let entries = try? favorites.entries()
        if let entries, !entries.isEmpty {
            switch await chooseFavorite(entries, in: window) {
            case .append(let favorite): return .favorite(favorite)
            case .cancel: return nil
            case .browse: break
            }
        }
        guard hostWindow === window, window.attachedSheet == nil else { return nil }
        let panel = NSOpenPanel()
        panel.title = "Append Selection to File"
        panel.prompt = "Append"
        panel.message = "Choose an existing text file to add the selection to."
        panel.directoryURL = (document as? TextDocument)?.fileURL?.deletingLastPathComponent()
        let pin = NSButton(checkboxWithTitle: "Keep as a favorite", target: nil, action: nil)
        pin.identifier = NSUserInterfaceItemIdentifier("append.keepFavorite")
        pin.sizeToFit()
        pin.isEnabled = (entries?.count ?? AppendFavorites.limit) < AppendFavorites.limit
        if !pin.isEnabled {
            pin.toolTip =
                entries == nil ? "The favorites list could not be read." : "Remove a favorite to keep another."
        }
        panel.accessoryView = pin
        panel.isAccessoryViewDisclosed = true
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        return .picked(url, keep: pin.isEnabled && pin.state == .on)
    }

    private func chooseFavorite(_ entries: [AppendFavorite], in window: NSWindow) async -> FavoriteChoice {
        await withCheckedContinuation { continuation in
            let form = FormPanel(
                title: "Append Selection", identifier: "append.favorites", size: NSSize(width: 550, height: 180))
            var remaining = entries
            var choice = FavoriteChoice.cancel
            let list = NSPopUpButton()
            list.identifier = NSUserInterfaceItemIdentifier("append.destinations")
            // Preserve each row even on volumes that allow canonically equivalent names.
            for entry in entries { list.menu?.addItem(withTitle: entry.path, action: nil, keyEquivalent: "") }
            list.selectItem(at: 0)
            let label = NSTextField(labelWithString: "Favorite destination")
            ControlPresentation.label("Favorite destination", control: list, caption: label)
            form.add(label)
            list.cell?.lineBreakMode = .byTruncatingMiddle
            list.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let remove = form.button("Remove Favorite") {
                let index = list.indexOfSelectedItem
                guard remaining.indices.contains(index) else { return }
                do {
                    try AppendFavorites.shared.remove(remaining[index])
                    remaining.remove(at: index)
                    list.removeItem(at: index)
                    form.clearValidation()
                    if remaining.isEmpty { form.close() } else { form.window.makeFirstResponder(list) }
                } catch { form.showValidation(error, field: list) }
            }
            remove.removeFromSuperview()
            let destinations = NSStackView(views: [list, remove])
            destinations.spacing = 8
            form.add(destinations)
            let browse = form.button("Choose Other File…") {
                choice = .browse
                form.close()
            }
            let cancel = form.button("Cancel", cancel: true) { form.close() }
            let append = form.button("Append", identifier: "append.confirm") {
                let index = list.indexOfSelectedItem
                guard remaining.indices.contains(index) else { return }
                choice = .append(remaining[index])
                form.close()
            }
            append.keyEquivalent = "\r"
            form.window.initialFirstResponder = list
            form.cycleTab(through: [list, remove, browse, cancel, append])
            form.onClose = { continuation.resume(returning: choice) }
            form.show(parent: window)
        }
    }

    func appendSelection(choosing choose: () async -> URL?) async throws -> String? {
        try await appendSelection(destination: { await choose().map { .picked($0, keep: false) } })
    }

    func appendSelection(destination choose: () async throws -> AppendDestination?) async throws -> String? {
        guard canAppendSelection, let source = document as? TextDocument else { return nil }
        let editor = activeEditor, revision = editor.revision, epoch = source.loadEpoch
        let selection = editor.selectionSnapshot
        guard editor.selectionEnd - editor.selectionStart <= SizePolicy.standard.editorTransform else {
            throw DocumentActionError.selectionTooLarge
        }
        let text = editor.selectedText
        func validateSource() throws {
            guard source.isOpen, source.loadEpoch == epoch, host.active === self, activeEditor === editor,
                editor.revision == revision, editor.selectionSnapshot == selection, viewMode != .preview
            else { throw WorkspaceError.invalid("The source selection changed. Select the text again.") }
        }
        guard !text.isEmpty, let choice = try await choose() else { return nil }
        let url: URL
        let favorite: AppendFavorite?
        let keep: Bool
        switch choice {
        case .favorite(let picked):
            url = picked.url
            favorite = picked
            keep = false
            try AppendFavorites.shared.validate(picked)
        case .picked(let picked, let pin):
            url = picked
            keep = pin
            favorite = pin ? try AppendFavorite(at: TextDocument.canonicalDiskURL(picked)) : nil
        }
        try validateSource()
        let disk = TextDocument.canonicalDiskURL(url)
        guard disk != source.diskURL else { throw WorkspaceError.invalid("Choose a file other than the source.") }
        guard disk.isFileURL, disk.pathExtension.lowercased() != WorkspaceStore.sessionFileExtension else {
            throw WorkspaceError.invalid("Choose a text file for the selection.")
        }

        func validateDestination() throws {
            try favorite?.validate()
            let signature = try WorkspaceStore.signature(ofRegularFileAt: disk, maximumBytes: Int.max)
            if let sourceURL = source.diskURL {
                let original = try? WorkspaceStore.signature(ofRegularFileAt: sourceURL, maximumBytes: Int.max)
                if [original, source.diskReadIdentity].compactMap({ $0 }).contains(where: {
                    $0.device == signature.device && $0.inode == signature.inode
                }) {
                    throw WorkspaceError.invalid("Choose a file other than the source.")
                }
            }
        }
        try validateDestination()
        let documents = NSDocumentController.shared
        let target: TextDocument
        if let existing = documents.document(for: url) as? TextDocument
            ?? documents.documents.compactMap({ $0 as? TextDocument }).first(where: { $0.diskURL == disk })
        {
            target = existing
        } else {
            do {
                let (opened, _) = try await documents.openDocument(withContentsOf: disk, display: false)
                guard let opened = opened as? TextDocument else { throw CocoaError(.fileReadUnsupportedScheme) }
                target = opened
            } catch {
                try validateSource()
                guard EncodingChoice.codecError(in: error) != nil, let controller = documents as? TextDocumentController
                else { throw error }
                guard let opened = try controller.openChoosingEncoding(disk, after: error, display: false)
                else { return nil }
                target = opened
            }
        }
        try validateSource()
        guard target !== source, target.isOpen, target.diskURL == disk else {
            throw WorkspaceError.invalid("The destination changed. Choose the file again.")
        }
        try validateDestination()
        if case .favorite(let selected) = choice { try AppendFavorites.shared.validate(selected) }
        if let favorite {
            guard favorite.refersTo(target.diskReadIdentity) else {
                throw WorkspaceError.invalid("The destination changed. Choose the file again.")
            }
        }
        let (message, savedFavorite) = try await target.appendPassage(text, favorite: favorite)
        if keep, let favorite {
            do {
                // A clean append has just completed a native safe save. Follow only the inode
                // proven by that write. A dirty target still has its original disk identity.
                let current = savedFavorite ?? favorite
                try AppendFavorites.shared.keep(current)
            } catch {
                return message + " The favorite could not be kept. " + error.localizedDescription
            }
        }
        return message
    }
}
