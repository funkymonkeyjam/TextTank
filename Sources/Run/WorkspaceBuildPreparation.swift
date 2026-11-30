// SPDX-License-Identifier: GPL-3.0-or-later
import Cocoa
import TextTankCore

@MainActor final class WorkspaceBuildPreparation {
    private weak var prompt: FormPanel?
    private var saving = false
    var busy: Bool { saving || prompt != nil }

    nonisolated static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    nonisolated static func contains(_ file: URL, in folder: URL) -> Bool {
        canonical(file).pathComponents.starts(with: canonical(folder).pathComponents)
    }

    static func sourceFile(named path: String, in workspace: URL) throws -> URL {
        let url =
            (path as NSString).isAbsolutePath ? URL(fileURLWithPath: path) : workspace.appendingPathComponent(path)
        let target = canonical(url)
        guard contains(target, in: workspace),
            (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else {
            throw RunFailure.configuration(
                field: .mode, message: "This location does not name a file in the build folder.")
        }
        return target
    }

    static func edited(in folder: URL) -> [TextDocument] {
        NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.filter {
            guard !$0.isClosed, let url = $0.fileURL, contains(url, in: folder) else { return false }
            return $0.isDocumentEdited || $0.editor.modified
        }
    }

    func choose(folders: [URL], file: URL?, parent: NSWindow?, launch: @escaping (URL, Bool) throws -> Void) throws {
        guard !busy else { throw RunFailure.busy }
        guard !folders.isEmpty else {
            throw RunFailure.configuration(field: .mode, message: "Add a workspace folder before running a build.")
        }
        let enclosing = folders.filter { root in file.map { Self.contains($0, in: root) } ?? false }
        if let root = enclosing.max(by: { $0.pathComponents.count < $1.pathComponents.count })
            ?? (folders.count == 1 ? folders.first : nil)
        {
            try review(Self.canonical(root), parent: parent, launch: launch)
            return
        }
        let picker = ChoicePanel(
            title: "Build in Workspace Folder", identifier: "build.folder", action: "Choose Folder",
            filterLabel: "Find a workspace folder")
        picker.rows = { folders.map { .init(id: $0.path, title: $0.lastPathComponent, detail: $0.path) } }
        prompt = picker.form
        picker.onClose = { [weak self, weak picker] in
            if self?.prompt === picker?.form { self?.prompt = nil }
        }
        picker.choose = { [weak self, weak picker] path in
            guard let self, let folder = folders.first(where: { $0.path == path }) else { throw FormFailure.changed }
            picker?.form.close()
            try review(Self.canonical(folder), parent: parent, launch: launch)
            return true
        }
        picker.show(parent: parent)
    }

    private func review(_ root: URL, parent: NSWindow?, launch: @escaping (URL, Bool) throws -> Void) throws {
        let files = Self.edited(in: root)
        guard !files.isEmpty else {
            try launch(root, false)
            return
        }
        let form = FormPanel(title: "Build with Unsaved Edits?", identifier: "build.saveReview")
        prompt = form
        let targets = files.compactMap { doc in doc.fileURL.map { (doc, $0, doc.editor.revision) } }
        form.note("These files in \(root.lastPathComponent) have edits. The build reads the versions on disk.")
        form.note(
            targets.prefix(8).map { $0.1.lastPathComponent }.joined(separator: "\n")
                + (targets.count > 8 ? "\n…and \(targets.count - 8) more" : ""))
        let save = form.button("Save and Build", identifier: "build.save") { [weak self, weak form] in
            guard let self, let form else { return }
            form.close()
            saving = true
            Task { @MainActor in
                do {
                    for (doc, url, revision) in targets {
                        guard !doc.isClosed, doc.fileURL == url, doc.editor.revision == revision,
                            Self.contains(url, in: root),
                            let type = doc.fileType
                        else { throw FormFailure.changed }
                        try await doc.save(to: url, ofType: type, for: .saveOperation)
                    }
                    guard Self.edited(in: root).isEmpty else { throw FormFailure.changed }
                    self.saving = false
                    try launch(root, false)
                } catch {
                    self.saving = false
                    if (error as NSError).code != NSUserCancelledError { TTAlert.present(error) }
                }
            }
        }
        let lastSaved = form.button("Build Last Saved Versions", identifier: "build.useSaved") { [weak form] in
            form?.close()
            do { try launch(root, true) } catch { TTAlert.present(error) }
        }
        let cancel = form.button("Cancel", identifier: "build.cancelReview", cancel: true) { [weak form] in
            form?.close()
        }
        form.cycleTab(through: [cancel, save, lastSaved])
        form.window.initialFirstResponder = cancel
        form.onClose = { [weak self, weak form] in if self?.prompt === form { self?.prompt = nil } }
        form.show(parent: parent)
    }
}
