// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore
import UniformTypeIdentifiers

/// Each review owns one immutable snapshot. Do the decoding, comparison, and disk I/O
/// outside AppKit. Never reopen a transfer file to obtain different items after review.
package struct PortableToolStore: Sendable {
    private let storage: URL
    private let snippetsURL: URL
    private let originalSnippets: Data?
    private let originalAutomations: Data
    private let snippets: SnippetLibrary
    private let automations: AutomationLibrary
    private let tools: PortableTools
    private let importing: Bool
    package let rows: [PortableTools.Row]

    static var changed: AutomationError {
        .invalid(
            Strings.text(
                "portable.changed",
                "Saved snippets or automations changed. Keep a copy of any unsaved library edits, reopen TextTank and try again."
            ))
    }

    static func withLock(at storage: URL, _ body: () throws -> Void) throws {
        let directory = try PrivateFileStore.directoryDescriptor(for: storage)
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            throw AutomationError.invalid(
                Strings.text("portable.lock", "Another copy of TextTank is saving changes. Try again."))
        }
        try body()
    }

    private static func readSnippets(_ url: URL) throws -> Data? {
        do { return try PrivateFileStore.read(url, maximumBytes: SnippetLibrary.maximumBytes) } catch
            where error.isFileNotFound
        { return nil }
    }

    package init(storage: URL, fingerprint: String, source: URL?) throws {
        self.storage = storage
        snippetsURL = AppStorage.url(.snippets, under: storage.deletingLastPathComponent())
        guard let bytes = try AutomationLibrary.storedData(at: storage),
            WorkspaceStore.fingerprint(bytes) == fingerprint
        else { throw Self.changed }
        originalAutomations = bytes
        automations = try AutomationLibrary.decodeLocal(bytes)
        originalSnippets = try Self.readSnippets(snippetsURL)
        snippets = try originalSnippets.map(SnippetLibrary.decode) ?? SnippetLibrary()
        let local = PortableTools(snippets: snippets, automations: automations)
        importing = source != nil
        if let source {
            let contents = try FileResidency.withoutDownloads {
                try AutomationFileInput.readData(source, limit: PortableTools.maximumBytes)
            }
            tools = try PortableTools.decode(contents)
            rows = try tools.review(against: local)
        } else {
            tools = local
            rows = try tools.review(against: nil)
        }
        guard !rows.isEmpty else {
            throw AutomationError.invalid(
                Strings.text("portable.empty", "There are no saved snippets or automations to transfer."))
        }
        guard rows.contains(where: { $0.issue == nil }) else {
            throw AutomationError.invalid(
                rows[0].issue ?? Strings.text("portable.unreadable", "None of these items can be reviewed."))
        }
    }

    private func verify(snippetBytes: Data?) throws {
        guard try Self.readSnippets(snippetsURL) == snippetBytes,
            try AutomationLibrary.storedData(at: storage) == originalAutomations
        else { throw Self.changed }
    }

    package func export(_ included: Set<Int>, to url: URL) throws {
        guard !importing else { throw Self.changed }
        let folder = url.deletingLastPathComponent()
        let support = storage.deletingLastPathComponent()
        func checkDestination() throws {
            var relationship = FileManager.URLRelationship.other
            try FileManager.default.getRelationship(
                &relationship, ofDirectoryAt: support, toItemAt: folder.resolvingSymlinksInPath())
            guard relationship == .other, try PreparedFileIdentity.capture(url) == .missing else {
                throw AutomationError.invalid(
                    Strings.text(
                        "portable.newFile",
                        "Choose a new filename outside TextTank’s settings folder. Existing files are kept."))
            }
        }
        try checkDestination()
        let destination = try PrivateFileStore.captureMissingOutputDirectory(for: url)
        let data = try tools.encoded(including: included)
        let staged = try PrivateFileStore.prepareOutput(
            data, to: url, maximumBytes: PortableTools.maximumBytes, expectedTarget: .missing,
            expectedDirectory: destination)
        defer { staged.cancel() }
        try Self.withLock(at: storage) {
            try verify(snippetBytes: originalSnippets)
            try checkDestination()
            try staged.commit(requireMissing: true)
        }
    }

    /// Two independent private files. Validate both results before the first write.
    /// Saving snippets first keeps the in-memory automation library consistent on failure.
    package func add(_ included: Set<Int>) throws -> (AutomationLibrary, String)? {
        try add(included, beforeAutomationWrite: {})
    }

    func add(_ included: Set<Int>, beforeAutomationWrite: () throws -> Void) throws -> (AutomationLibrary, String)? {
        guard importing else { throw Self.changed }
        var nextSnippets = snippets, nextAutomations = automations
        try tools.adding(included, to: &nextSnippets, automations: &nextAutomations)
        let addSnippets = nextSnippets.snippets.count != snippets.snippets.count
        let addAutomations = nextAutomations.workflows.count != automations.workflows.count
        if addAutomations {
            guard try AutomationLibrary.hasSameFields(originalAutomations, as: automations.localBytes()) else {
                throw AutomationError.invalid(
                    Strings.text(
                        "portable.newerAutomation",
                        "The saved automation library contains other settings. Importing would remove them."))
            }
        }
        if addSnippets, let originalSnippets,
            try !SnippetLibrary.hasSameFields(originalSnippets, as: snippets.encoded())
        {
            throw AutomationError.invalid(
                Strings.text(
                    "portable.newerSnippet",
                    "The saved snippet library contains other settings. Importing would remove them."))
        }
        let newSnippets = try addSnippets ? nextSnippets.encoded() : nil
        let newAutomations = try addAutomations ? nextAutomations.localBytes() : nil
        try Self.withLock(at: storage) {
            try verify(snippetBytes: originalSnippets)
            if let newSnippets {
                try PrivateFileStore.write(
                    newSnippets, to: snippetsURL, maximumBytes: SnippetLibrary.maximumBytes,
                    beforeCommit: { try verify(snippetBytes: originalSnippets) },
                    requireMissing: originalSnippets == nil)
            }
            if let newAutomations {
                do {
                    try beforeAutomationWrite()
                    try PrivateFileStore.write(
                        newAutomations, to: storage, maximumBytes: AutomationLibrary.maximumBytes,
                        beforeCommit: { try verify(snippetBytes: newSnippets ?? originalSnippets) })
                } catch {
                    guard addSnippets else { throw error }
                    throw AutomationError.invalid(
                        Strings.text(
                            "portable.partial",
                            "Snippets were added. Automations were not saved. Import again and choose only automations."
                        ) + "\n" + error.localizedDescription)
                }
            }
        }
        guard let newAutomations else { return nil }
        return (nextAutomations, WorkspaceStore.fingerprint(newAutomations))
    }
}

@MainActor struct PortableToolPanels {
    static func prepare(_ job: Task<PortableToolStore, Error>, parent: NSWindow) async throws -> PortableToolStore {
        var progress: FormPanel?
        let delay = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, parent.isVisible, parent.attachedSheet == nil else { return }
            let form = FormPanel(
                title: Strings.text("portable.progress.title", "Preparing Review"),
                identifier: "portable.progress", size: NSSize(width: 410, height: 150))
            let message = Strings.text("portable.progress.note", "Checking snippets and automations…")
            form.note(message)
            let indicator = NSProgressIndicator()
            indicator.setAccessibilityLabel(message)
            indicator.isIndeterminate = true
            indicator.startAnimation(nil)
            form.add(indicator)
            let stop = form.button(Strings.text("portable.stop", "Stop"), identifier: "portable.stop", cancel: true) {
                [weak form] in
                job.cancel()
                form?.close()
            }
            form.shouldCloseWindow = {
                job.cancel()
                return true
            }
            form.window.initialFirstResponder = stop
            progress = form
            form.show(parent: parent)
        }
        defer {
            delay.cancel()
            progress?.close()
        }
        let result = await job.result
        guard !job.isCancelled else { throw CancellationError() }
        return try result.get()
    }

    var choose: (NSWindow, Bool) async -> URL? = { parent, importing in
        let panel: NSSavePanel
        if importing {
            let open = NSOpenPanel()
            open.resolvesAliases = false
            open.canChooseDirectories = false
            open.title = Strings.text("portable.open", "Choose a Snippets and Automations File")
            open.prompt = Strings.text("portable.inspect", "Review")
            panel = open
        } else {
            panel = NSSavePanel()
            panel.nameFieldStringValue = "TextTank Tools.json"
            panel.message = Strings.text("portable.create", "Choose a new file. Existing files won’t be replaced.")
            panel.prompt = Strings.text("portable.write", "Export")
        }
        panel.allowedContentTypes = [.json]
        return await panel.beginSheetModal(for: parent) == .OK ? panel.url : nil
    }
}
