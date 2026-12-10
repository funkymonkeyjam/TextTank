// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

enum CopyPathFormat: String, CaseIterable {
    case filename, relative, fileURL, shell

    var title: String {
        switch self {
        case .filename: return Strings.text("path.filename", "Filename")
        case .relative: return Strings.text("path.relative", "Workspace-Relative Path")
        case .fileURL: return Strings.text("path.url", "File URL")
        case .shell: return Strings.text("path.shell", "Shell-Quoted Path")
        }
    }

    func text(file: URL, root: URL?) -> String? {
        switch self {
        case .filename: return file.lastPathComponent
        case .fileURL: return file.absoluteString
        case .shell:
            let parts = file.path.unicodeScalars.split(separator: "'", omittingEmptySubsequences: false)
            return "'" + parts.map(String.init).joined(separator: "'\\''") + "'"
        case .relative:
            guard let root else { return nil }
            let path = root.standardizedFileURL.path
            return FolderSearch.relativeComponents(
                of: file.standardizedFileURL.path, under: path == "/" ? path : path + "/")?.joined(separator: "/")
        }
    }
}

extension TabCommandController {
    @MainActor func presentCopyPath(file: URL, parent: NSWindow, currentFile: @escaping () -> URL?) {
        func root() -> URL? { EditorServices.current?.workspaceBrowser?.store.state.workspaceFolder(for: file) }
        let base = root()
        let panel = ChoicePanel(
            title: Strings.text("path.copySheet", "Copy Path As"), identifier: "tab.copyPathAs",
            action: Strings.text("path.copy", "Copy"), filterLabel: Strings.text("path.find", "Find a path format"),
            cycleKeyboardFocus: true)
        panel.rows = {
            CopyPathFormat.allCases.map { format in
                let value = format.text(file: file, root: base)
                return ChoicePanel.Row(
                    id: format.rawValue, title: format.title,
                    detail: value ?? Strings.text("path.outside", "This file is outside the workspace folders."),
                    enabled: value != nil)
            }
        }
        if let base {
            panel.form.note(Strings.text("path.base", "Relative to this workspace folder") + "\n" + base.path)
        }
        panel.choose = { [weak self] id in
            guard let self, let format = CopyPathFormat(rawValue: id), currentFile() == file,
                format != .relative || root() == base, let value = format.text(file: file, root: base)
            else { throw FormFailure.changed }
            guard copyPath(value) else { throw AutomationError.invalid("The path could not be copied. Try again.") }
            return true
        }
        panel.show(parent: parent)
    }
}
