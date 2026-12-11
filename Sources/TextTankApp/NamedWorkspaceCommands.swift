// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

extension AppDelegate {
    @objc func manageNamedWorkspaces(_ sender: Any?) {
        guard canManageWorkspaces else { return }
        if let existing = FormPanel.visible.first(where: { $0.window.identifier?.rawValue == "namedWorkspaces.manager" }
        ) {
            existing.window.makeKeyAndOrderFront(nil)
            return
        }
        NamedWorkspacePanel(
            capture: { [weak self] name in
                guard let self, self.canManageWorkspaces else { throw FormFailure.busy }
                let searches = try await Task.detached {
                    try NamedFolderSearchStore(url: AppStorage.url(.namedFolderSearches)).read().searches
                }.value
                guard self.canManageWorkspaces, !self.workspaceWindow.tabCommands.isBusy else { throw FormFailure.busy }
                if let error = self.workspaceBrowser.store.loadError { throw error }
                let snapshot = OpenSessionLayout(self.workspaceWindow)
                guard !snapshot.documents.contains(where: { $0.hasPendingRelocation }) else { throw FormFailure.busy }
                let definition = NamedWorkspace(
                    id: UUID(), name: name, session: try snapshot.diskLayout(),
                    folders: self.workspaceBrowser.store.state.folders, searches: searches)
                return try await Task.detached { try definition.capturingIdentities() }.value
            }, open: { [weak self] value in self?.openNamedWorkspace(value) }
        ).show()
    }

    private func openNamedWorkspace(_ value: NamedWorkspace) {
        guard canManageWorkspaces else {
            TTAlert.present(FormFailure.busy)
            return
        }
        let progress = FormPanel(
            title: "Opening Workspace", identifier: "namedWorkspaces.progress",
            size: NSSize(width: 480, height: 160))
        let label = NSTextField(labelWithString: "Checking local folders and documents…")
        progress.add(label)
        progress.note("Cancel keeps files and folders already opened.")
        progress.button("Cancel", identifier: "namedWorkspaces.stop", cancel: true) { [weak progress] in
            progress?.close()
        }
        progress.onClose = { [weak self] in self?.namedWorkspaceTask?.cancel() }
        progress.show()
        namedWorkspaceTask = Task { @MainActor in
            defer {
                progress.onClose = nil
                progress.close()
                self.namedWorkspaceTask = nil
            }
            do {
                let notices = try await NamedWorkspaceOpen.reopen(
                    value, in: self.workspaceWindow, browser: self.workspaceBrowser
                ) { count, total in
                    label.stringValue = "Opening documents… \(count) of \(total) processed"
                }
                self.folderSearch.workspaceSearches = value.searches
                if notices.isEmpty {
                    self.workspaceWindow.showTabMessage("Opened “\(value.name)”.")
                } else {
                    Self.showWorkspaceReport(notices)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { TTAlert.present(error) }
            }
        }
    }

    static func showWorkspaceReport(_ notices: [String]) {
        let report = FormPanel(title: "Workspace Open Results", identifier: "namedWorkspaces.results")
        report.note("Review what changed. Use Locate in Named Workspaces to update a saved path.")
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        guard let text = scroll.documentView as? NSTextView else { return }
        text.isEditable = false
        text.autoresizingMask = [.width]
        text.font = .preferredFont(forTextStyle: .body)
        text.setAccessibilityLabel("Workspace open results")
        text.string = notices.joined(separator: "\n\n")
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        report.add(scroll)
        let done = report.button("Done", identifier: "namedWorkspaces.done", cancel: true) { [weak report] in
            report?.close()
        }
        report.window.initialFirstResponder = text
        report.cycleTab(through: [text, done])
        report.show()
    }
}
