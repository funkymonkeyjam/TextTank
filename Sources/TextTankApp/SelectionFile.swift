// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers

/// DS-90, DS-97. A file promise can outlive the source tab. Never consult the live editor
/// after handoff and never derive a path from the heading when fulfilling a promise.
final class SelectionFile: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let data: Data
    let name: String
    let type: UTType
    private let failed: @MainActor @Sendable () -> Void
    private static let writer: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(data: Data, stem: String, markdown: Bool, failed: @escaping @MainActor @Sendable () -> Void) {
        self.data = data
        self.name = stem + (markdown ? ".md" : ".txt")
        self.type = markdown ? UTType(filenameExtension: "md", conformingTo: .data) ?? .plainText : .plainText
        self.failed = failed
    }

    // Only parse the bounded selection. A private heading elsewhere in the file must never
    // appear in the suggested name. Strip controls and direction overrides from the name alone.
    static func suggestedStem(_ bytes: Data) -> String {
        let token = Progress(totalUnitCount: 1)
        let tree = TTStructureSnapshot.parse(
            grammar: "markdown", bytes: bytes, previous: nil, prefix: 0, suffix: 0, progress: token)
        let fallback = Strings.text("promise.fallback", "Selection")
        // The navigation index skips long names and generates unique slugs for every section.
        // Only the first heading is relevant here, even when its title exceeds 512 bytes.
        guard let first = tree?.definitionNameRanges(in: bytes, progress: token)?.first?.rangeValue,
            NSMaxRange(first) <= bytes.count,
            let raw = String(data: bytes[first.location..<NSMaxRange(first)], encoding: .utf8)
        else { return fallback }
        let heading = MarkdownRenderer.headingTitle(raw)
        let unsafe = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
            .union(CharacterSet(charactersIn: "/:"))
        var result = ""
        for character in heading {
            let next: Character = character.unicodeScalars.contains(where: unsafe.contains) ? " " : character
            if result.isEmpty && (next == " " || next == ".") || next == " " && result.last == " " { continue }
            guard result.utf8.count + next.utf8.count <= 120 else { break }
            result.append(next)
        }
        let stem = result.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return stem.isEmpty ? fallback : stem
    }

    @MainActor func provider() -> NSFilePromiseProvider {
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = self // The delegate is weak. Keep the snapshot until AppKit releases the provider.
        return provider
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String)
        -> String
    {
        name
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.writer }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        // AppKit coordinates the receiver's request. Honor its exact URL, including any collision suffix.
        do {
            try PrivateFileStore.write(
                data, to: url, maximumBytes: DragExcerpt.maximumBytes, requireMissing: true)
            completionHandler(nil)
        } catch {
            completionHandler(error)
            Task { @MainActor in failed() }
        }
    }
}

/// DS-42, DS-70–73, DS-107. The file icon and keyboard route use the same reviewed format.
/// Only a confirmed Save or an accepted file promise can publish a new file.
@MainActor final class SelectionFileSheet: NSObject, NSOpenSavePanelDelegate {
    typealias Choose = @MainActor (SelectionFile, @escaping @MainActor (URL?) -> Void) -> Void
    private let format = NSPopUpButton()
    private let handle = ExcerptDragHandle(frame: .zero)
    private let name = NSTextField(labelWithString: "")
    private let alert = NSAlert()
    private let data: Data
    private let stem: String
    private weak var window: NSWindow?
    private weak var tab: EditorWindowController?
    private let current: () -> Bool

    init(data: Data, stem: String, window: NSWindow, tab: EditorWindowController, current: @escaping () -> Bool) {
        self.data = data
        self.stem = stem
        self.window = window
        self.tab = tab
        self.current = current
        super.init()
    }

    private static var failure: String {
        Strings.text("promise.failure", "Couldn’t create the file. Choose a new name or a writable folder.")
    }

    private func validateSelection() -> Bool {
        guard current() else {
            if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .cancel) }
            tab?.showTransientStatus(Strings.text("promise.changed", "The selection changed. Choose the text again."))
            return false
        }
        return true
    }

    private func snapshot() -> SelectionFile? {
        guard validateSelection() else { return nil }
        return SelectionFile(data: data, stem: stem, markdown: format.indexOfSelectedItem == 1) { [weak tab] in
            tab?.showTransientStatus(Self.failure)
        }
    }

    @objc private func updateName(_ sender: NSPopUpButton? = nil) {
        name.stringValue = stem + (format.indexOfSelectedItem == 1 ? ".md" : ".txt")
        name.toolTip = name.stringValue
        handle.setAccessibilityLabel(name.stringValue)
        handle.toolTip = name.stringValue
        if sender != nil { Announce.say(name.stringValue, from: handle) }
    }

    func present(choose: Choose?) {
        guard let window, window.attachedSheet == nil else { return }
        alert.messageText = Strings.text("promise.title", "Create a file from the selection")
        alert.informativeText = Strings.text(
            "promise.instructions",
            "Drag the file icon to Finder or choose Save. Both formats copy the selected text as UTF-8.")
        let save = alert.addButton(withTitle: Strings.text("promise.save", "Save…"))
        save.identifier = NSUserInterfaceItemIdentifier("promise.save")
        save.setAccessibilityLabel(save.title)
        alert.addButton(withTitle: Strings.text("form.cancel", "Cancel")).keyEquivalent = "\u{1b}"
        format.addItems(withTitles: [
            Strings.text("promise.text", "Plain Text (.txt)"), Strings.text("promise.markdown", "Markdown (.md)")
        ])
        format.identifier = NSUserInterfaceItemIdentifier("promise.format")
        format.setAccessibilityLabel(Strings.text("promise.format", "File format"))
        format.target = self
        format.action = #selector(updateName)
        handle.identifier = NSUserInterfaceItemIdentifier("promise.handle")
        handle.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        handle.imageScaling = .scaleProportionallyUpOrDown
        handle.contentTintColor = .labelColor
        handle.setAccessibilityElement(true)
        handle.setAccessibilityHelp(alert.informativeText)
        handle.currentFile = { [weak self] in
            guard let self, let window = self.window, window.attachedSheet === self.alert.window else { return nil }
            return self.snapshot()?.provider()
        }
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let fields = NSStackView(views: [name, format])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 6
        let row = NSStackView(views: [handle, fields])
        row.spacing = 12
        row.setFrameSize(NSSize(width: 300, height: 62))
        NSLayoutConstraint.activate([
            handle.widthAnchor.constraint(equalToConstant: 48),
            handle.heightAnchor.constraint(equalToConstant: 48),
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 230)
        ])
        alert.accessoryView = row
        updateName()
        alert.window.initialFirstResponder = format
        alert.beginSheetModal(for: window) { [self] response in
            handle.currentFile = nil
            guard response == .alertFirstButtonReturn, let file = snapshot() else { return }
            let destination: Choose = choose ?? chooseDestination
            destination(file) { [self] url in
                guard let url, validateSelection() else { return }
                saveFile(file, to: url)
            }
        }
    }

    private func chooseDestination(_ file: SelectionFile, completion: @escaping @MainActor (URL?) -> Void) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.delegate = self
        panel.allowedContentTypes = [file.type]
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = file.name
        panel.message = Strings.text("promise.missing", "Choose a new filename. Existing files are kept.")
        panel.beginSheetModal(for: window) { [weak panel] result in
            completion(result == .OK ? panel?.url : nil)
        }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let panel = sender as? NSSavePanel, let directory = panel.directoryURL else { return filename }
        let suffix = format.indexOfSelectedItem == 1 ? ".md" : ".txt"
        let target = filename.lowercased().hasSuffix(suffix) ? filename : filename + suffix
        var entry = stat()
        guard
            lstat(directory.appendingPathComponent(filename).path, &entry) == 0
                || (filename != target && lstat(directory.appendingPathComponent(target).path, &entry) == 0)
        else { return filename }
        panel.message = Strings.text("promise.collision", "That name is in use. Choose another name.")
        Announce.say(panel.message, from: panel)
        return nil
    }

    private func saveFile(_ file: SelectionFile, to url: URL) {
        do {
            let directory = try PrivateFileStore.captureMissingOutputDirectory(for: url)
            let worker = Task.detached(priority: .userInitiated) {
                try PrivateFileStore.prepareOutput(
                    file.data, to: url, maximumBytes: DragExcerpt.maximumBytes, expectedTarget: .missing,
                    expectedDirectory: directory)
            }
            Task { [self] in
                do {
                    let output = try await worker.value
                    guard validateSelection() else { return }
                    try output.commit(requireMissing: true)
                    tab?.showTransientStatus(Strings.text("promise.saved", "Saved a copy of the selection."))
                } catch { tab?.showTransientStatus(Self.failure) }
            }
        } catch { tab?.showTransientStatus(Self.failure) }
    }
}

extension EditorWindowController {
    var canDragSelectionFile: Bool { canDragExcerpt && hostWindow?.attachedSheet == nil }

    @objc func dragSelectionFile(_ sender: Any?) {
        guard matchesSourceContext(sender) else { return }
        beginSelectionFile()
    }

    func beginSelectionFile(choose: SelectionFileSheet.Choose? = nil) {
        guard canDragSelectionFile, let window = hostWindow, let document = document as? TextDocument,
            document.isOpen, !document.isHeldForQuit, let text = selectionForSharing()
        else { return }
        let editor = activeEditor, epoch = document.loadEpoch, revision = editor.revision
        let fileURL = document.fileURL, anchor = editor.selectionAnchor, caret = editor.selectionCaret
        let current = { [weak self, weak document, weak editor, weak window] in
            guard let self, let document, let editor, let window else { return false }
            return self.hostWindow === window && self.isActiveTab && self.isPresented && !self.host.isMutatingGroups
                && self.document === document && document.isOpen && !document.isHeldForQuit
                && document.loadEpoch == epoch
                && document.fileURL == fileURL && self.activeEditor === editor && self.viewMode != .preview
                && editor.revision == revision && editor.selectionCount == 1 && !editor.selectionIsRectangular
                && editor.selectionAnchor == anchor && editor.selectionCaret == caret
        }
        let data = Data(text.utf8)
        let work = Task.detached(priority: .userInitiated) { SelectionFile.suggestedStem(data) }
        Task { [weak self, weak window] in
            let stem = await work.value
            guard let self, let window, current(), self.canDragSelectionFile else { return }
            SelectionFileSheet(data: data, stem: stem, window: window, tab: self, current: current).present(
                choose: choose)
        }
    }
}
