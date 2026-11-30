// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// The native subtitle belongs to the selected tab in this window. A Git lookup for a
/// previous selection must never replace the new folder's subtitle.
@MainActor final class WorkspaceTitleContext {
    private var file: URL?
    private var folders: [URL] = []
    private var gitFolders: [URL] = []
    private var generation: UInt = 0
    private var read: Task<Void, Never>?
    private var watch: ExternalFileWatch?
    private var lastHead: URL?
    private weak var window: NSWindow?

    func update(_ window: NSWindow?, file: URL?, state: WorkspaceBrowserState?) {
        let folders = state?.folders ?? [], enabled = state?.gitFolders ?? []
        guard self.window !== window || self.file != file || self.folders != folders || gitFolders != enabled else {
            return
        }
        self.window = window
        self.file = file
        self.folders = folders
        gitFolders = enabled
        generation &+= 1
        read?.cancel()
        watch = nil
        lastHead = nil
        guard let window, let file, let folder = state?.workspaceFolder(for: file) else {
            window?.subtitle = ""
            return
        }
        window.subtitle = folder.lastPathComponent
        guard state?.gitFolder(for: file) != nil else { return }
        lookup(file: file, folder: folder)
    }

    private func lookup(file: URL, folder: URL) {
        let version = generation
        read?.cancel()
        read = Task { [weak self] in
            guard WorkspaceBuildPreparation.contains(file, in: folder) else { return }
            let directory = file.deletingLastPathComponent()
            do {
                let path = try await LocalGit.line(
                    ["rev-parse", "--path-format=absolute", "--git-path", "HEAD"], in: directory)
                try Task.checkCancellation()
                guard let self, self.generation == version else { return }
                let url = URL(fileURLWithPath: path)
                if self.lastHead != url {
                    self.lastHead = url
                    let watch = ExternalFileWatch { [weak self] event in
                        guard let self, self.generation == event else { return }
                        self.lookup(file: file, folder: folder)
                    }
                    self.watch = watch
                    watch.follow(url, generation: version)
                }
                let branch = try await LocalGit.execute(["symbolic-ref", "--quiet", "--short", "HEAD"], in: directory)
                guard branch.reason == .finished else { throw FormFailure.changed }
                let name: String
                switch branch.status {
                case 0:
                    name = try LocalGit.singleLine(branch.stdout)
                case 1:
                    let commit = try await LocalGit.line(["rev-parse", "--short", "--verify", "HEAD"], in: directory)
                    guard commit.allSatisfy(\.isHexDigit) else { throw FormFailure.changed }
                    name = "Detached at " + commit
                default: throw FormFailure.changed
                }
                try Task.checkCancellation()
                guard self.generation == version else { return }
                self.window?.subtitle = folder.lastPathComponent + " · " + name
            } catch {
                guard !Task.isCancelled, let self, self.generation == version else { return }
                self.window?.subtitle = folder.lastPathComponent
            }
        }
    }
}
