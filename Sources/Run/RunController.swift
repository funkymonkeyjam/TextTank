import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

@MainActor final class RunController: NSObject, NSMenuItemValidation {
    var editor: () -> TTEditor? = { nil }
    var file: () -> URL? = { nil }
    var comparisonService: () -> CompareService? = { nil }
    private var formatterChooser: ChoicePanel?
    var workspaceFolders: () -> [URL] = { [] }
    var openBuildLocation: (URL, Int, Int) throws -> Bool = { _, _, _ in throw FormFailure.changed }
    private let buildPreparation = WorkspaceBuildPreparation()
    private var buildOutput: WorkspaceBuildOutput?
    var toolSearchPath: () -> String? = { nil }
    /// Called when a configured command is actually started and again before its result is
    /// applied to the document. Neither is ever part of a macro recording.
    var onUnrecordableAction: () -> Void = {}
    var confirmFirstRun: (@MainActor (_ invocation: ConfiguredRun, _ directory: URL) -> Bool)?
    var buildLibraryChanged: () -> Void = {}
    var buildAvailabilityChanged: () -> Void = {}
    private(set) var builds: [ConfiguredRun] = []
    private var selectedBuildID: UUID?
    var selectedBuild: ConfiguredRun? {
        builds.first { $0.id == selectedBuildID } ?? builds.first
    }
    var canRunBuild: Bool {
        !builds.isEmpty && !isRunning && !askingBeforeRun && !buildPreparation.busy
            && !CompareCommandScope.blocksWorkspace && !workspaceFolders().isEmpty
    }
    var canStopBuild: Bool { isRunning && buildOutput != nil }
    @objc func runSelectedBuild(_ sender: Any?) {
        guard canRunBuild, let selectedBuild else { return }
        do { try start(selectedBuild) } catch { TTAlert.present(error) }
    }
    @objc func stopWorkspaceBuild(_ sender: Any?) {
        if canStopBuild { execution?.cancel() }
    }
    @objc func selectWorkspaceBuild(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, builds.contains(where: { $0.id == id }) else { return }
        selectedBuildID = id
        buildLibraryChanged()
    }
    private func updateBuilds() {
        builds = commands.filter { $0.buildTimeoutSeconds != nil }
        selectedBuildID = selectedBuild?.id
        buildLibraryChanged()
    }
    private var askingBeforeRun = false { didSet { buildAvailabilityChanged() } }
    private var commands: [ConfiguredRun] = []
    let loadState: StoreLoadState
    private var loadError: Error? {
        get { loadState.error }
        set { loadState.error = newValue }
    }
    private var execution: RunExecution? {
        didSet {
            manager?.refresh()
            buildAvailabilityChanged()
        }
    }
    private let menu = NSMenu(title: "Run Commands")
    private var resultWindow: NSWindow?
    private weak var applyButton: NSButton?
    /// The result that Apply would insert. The editor is weak: a result window must not keep a
    /// closed document's editor alive, and a worker thread must never hold its last reference.
    private struct Pending {
        weak var editor: TTEditor?
        let revision: UInt, output: String, selection: Bool, anchor: Int, caret: Int
    }
    private var pending: Pending?
    private var retirementObserver: NSObjectProtocol?
    let storage: URL
    override init() {
        storage = AppStorage.url(.commands)
        loadState = StoreLoadState(url: storage, displayName: "Run commands")
        super.init()
        retirementObserver = NotificationCenter.default.addObserver(
            forName: .TTEditorWillRetire, object: nil, queue: nil
        ) { [weak self] note in
            // TTEditor posts retirement synchronously from its main-thread-only route.
            precondition(Thread.isMainThread)
            let retiring = note.object as? TTEditor
            let successor = note.userInfo?[TTEditorSuccessorKey] as? TTEditor
            MainActor.assumeIsolated {
                guard let self, let pending = self.pending, let retiring,
                    pending.editor === retiring
                else { return }
                if !pending.selection, let successor {
                    // A whole-document result does not depend on which view shows the document.
                    self.pending?.editor = successor
                } else {
                    // A selection result belongs to the closed view's selection and cannot be applied.
                    self.pending = nil
                    self.applyButton?.isEnabled = false
                }
            }
        }
        do {
            commands = try ConfiguredRun.decodeLibrary(
                WorkspaceStore.readRegularFile(storage, maximumBytes: ConfiguredRun.maximumLibraryBytes))
        } catch  where error.isFileNotFound {} catch {
            loadError = error
            commands = []
        }
        updateBuilds()
    }
    deinit {
        precondition(Thread.isMainThread)
        MainActor.assumeIsolated {
            if let retirementObserver { NotificationCenter.default.removeObserver(retirementObserver) }
        }
    }
    func makeMenu() -> NSMenu {
        rebuild()
        return menu
    }
    private func rebuild() {
        menu.removeAllItems()
        for (title, action) in [
            ("Configure Command…", #selector(configure(_:))), ("Manage Commands…", #selector(manage(_:))),
            ("Add Sample Text Extension", #selector(addSample(_:))),
            ("Choose Formatter for This Language…", #selector(chooseFormatter(_:))),
            ("Cancel Running Command", #selector(cancel(_:)))
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for command in commands {
            let item = NSMenuItem(title: command.menuTitle, action: #selector(run(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = command.id.uuidString
            // The name is free text; the tooltip says what choosing the item executes.
            item.toolTip = command.summary()
            menu.addItem(item)
        }
    }
    func persist(_ updated: [ConfiguredRun]) throws {
        try loadState.requireWritable()
        let data = try ConfiguredRun.encodeLibrary(updated)
        try PrivateFileStore.prepareDirectory(storage.deletingLastPathComponent())
        try PrivateFileStore.write(
            data, to: storage, maximumBytes: ConfiguredRun.maximumLibraryBytes, temporaryPrefix: ".commands-")
        commands = updated
        loadError = nil
        rebuild()
        updateBuilds()
    }
    /// The saved commands as the text Manage Commands shows: the version-1 library, indented.
    func libraryText() throws -> String {
        try ConfiguredRun.validateLibrary(commands)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(commands), as: UTF8.self)
    }
    /// Replaces the saved commands with an edited library. Refuses while the file on disk could
    /// not be read, so unreadable bytes are never overwritten. Nothing is executed.
    func replaceLibrary(json: Data) throws {
        if let loadError { throw loadError }
        // Indentation is not counted against the 1 MiB limit; persist applies that limit to the
        // compact form that is stored. This bound only keeps the decoder's input finite.
        guard json.count <= 4 * ConfiguredRun.maximumLibraryBytes else { throw RunFailure.configurationTooLarge }
        let updated = try JSONInputFailure.decode([ConfiguredRun].self, from: json, context: "Run commands")
        // Compare stable encoded models, not Swift String equality: canonically equivalent
        // Unicode strings can carry distinct command bytes (V32-02). Both encodes keep every
        // existing validation and byte ceiling; default persistence formatting is unchanged.
        let updatedBytes = try ConfiguredRun.encodeLibrary(updated, sortedKeys: true)
        let currentBytes = try ConfiguredRun.encodeLibrary(commands, sortedKeys: true)
        guard updatedBytes != currentBytes else { return }
        try persist(updated)
    }
    static let manageHelp =
        "Each entry is one saved command: name, executable (an absolute path), arguments, shellMode and extensionMode. Edit an entry to change it, or remove an entry to delete it. Keep id to keep a command's identity. Saving never runs a command."
    private var manager: LibraryManager?
    @objc private func manage(_ sender: Any?) {
        if let manager {
            manager.form.window.makeKeyAndOrderFront(nil)
            return
        }
        do {
            guard try StoreRecovery.ensureWritable(loadState) else { return }
            var working = commands
            let baseline = try SavedConfiguration.bytes(commands)
            let panel = LibraryManager(title: "Run Commands", identifier: "run.manager") {
                (try? SavedConfiguration.bytes(working)) != baseline
            }
            manager = panel
            panel.retainController(self)
            panel.onClose = { [weak self] in self?.manager = nil }
            panel.rows = { working.map { .init(id: $0.id, name: $0.name) } }
            panel.canEdit = { [weak self] in self.map { !$0.isRunning } ?? false }
            panel.rename = { id, name in
                if let i = working.firstIndex(where: { $0.id == id }) { working[i].name = name }
            }
            panel.save = { [weak self, weak panel] in
                guard let self, !self.isRunning else { throw FormFailure.busy }
                for command in working {
                    do { try command.validate() } catch {
                        panel?.reveal(command.id)
                        throw error
                    }
                }
                try ConfiguredRun.validateLibrary(working)
                try SavedConfiguration.requireUnchanged(self.commands, since: baseline)
                guard try StoreRecovery.ensureWritable(self.loadState) else { return false }
                try SavedConfiguration.requireUnchanged(self.commands, since: baseline)
                // The existing byte-exact no-op path preserves file identity and Unicode bytes.
                let encoder = JSONEncoder()
                try self.replaceLibrary(json: encoder.encode(working))
                return true
            }
            panel.add = { [weak self, weak panel] in
                guard let self, let panel else { return }
                self.editCommand(nil, parent: panel.form.window) { command in
                    working.append(command)
                    panel.reload(select: command.id)
                }
            }
            panel.action("Add…", identifier: "run.manager.add") { [weak panel] in panel?.beginAdd() }
            panel.action("Edit…", identifier: "run.manager.edit", needsSelection: true) { [weak self, weak panel] in
                guard let self, let panel, let id = panel.selectedID,
                    let command = working.first(where: { $0.id == id })
                else { return }
                self.editCommand(command, parent: panel.form.window) { updated in
                    if let i = working.firstIndex(where: { $0.id == id }) { working[i] = updated }
                    panel.reload(select: id)
                }
            }
            panel.action("Duplicate", identifier: "run.manager.duplicate", needsSelection: true) { [weak panel] in
                guard let panel, let id = panel.selectedID, var command = working.first(where: { $0.id == id }) else {
                    return
                }
                command.id = UUID()
                command.formatterLanguages = nil
                working.append(command)
                panel.reload(select: command.id)
            }
            panel.action("Delete…", identifier: "run.manager.delete", needsSelection: true) { [weak panel] in
                panel?.confirmDelete { id in working.removeAll { $0.id == id } }
            }
            panel.secondaryAction("Advanced JSON…", identifier: "run.manager.advanced") { [weak panel] in
                guard let panel, panel.canEdit() else { return }
                let form = FormPanel(
                    title: "Advanced Run Command Configuration", identifier: "run.json",
                    size: NSSize(width: 700, height: 530))
                form.note(Self.manageHelp)
                let text = JSONLibraryEditor.makeTextView(size: NSSize(width: 640, height: 330))
                ControlPresentation.label("Saved Run commands as JSON", control: text.editor)
                text.editor.identifier = NSUserInterfaceItemIdentifier("run.manage.text")
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    text.editor.string = String(decoding: try encoder.encode(working), as: UTF8.self)
                } catch {
                    panel.form.showValidation(error)
                    return
                }
                form.add(text.scroll)
                text.scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
                form.button("Use Changes", identifier: "run.json.save") {
                    guard form.commitEditing() else { return }
                    do {
                        let data = Data(text.editor.string.utf8)
                        guard data.count <= 4 * ConfiguredRun.maximumLibraryBytes else {
                            throw RunFailure.configurationTooLarge
                        }
                        let updated = try JSONInputFailure.decode(
                            [ConfiguredRun].self, from: data, context: "Run commands")
                        _ = try ConfiguredRun.encodeLibrary(updated)
                        working = updated
                        form.close()
                        panel.reload()
                    } catch { form.showValidation(error, field: text.editor) }
                }
                form.button("Cancel", identifier: "run.json.cancel", cancel: true) { form.close() }
                form.show(parent: panel.form.window)
                panel.refresh()
            }
            panel.show()
        } catch { TTAlert.present(error) }
    }
    @objc private func addSample(_ sender: Any?) {
        do {
            if let error = loadError { throw error }
            if !commands.contains(where: { $0.extensionMode && $0.executable == "/usr/bin/tr" }) {
                try persist(commands + [.uppercaseSample])
            }
        } catch { TTAlert.present(error) }
    }
    static let configureHelp =
        "Runs only when explicitly selected. Arguments stay separate; use {file}, {directory}, or {selection} as a complete argument. A selection that begins with - is read by the tool as an option, so put -- or the tool's own pattern flag (for example -e) before {selection} where the tool supports it. The command starts in the saved document's folder, or in your home folder. Shell mode deliberately executes the argument as shell code."
    @objc private func configure(_ sender: Any?) {
        manage(sender)
        manager?.beginAdd()
        manager?.refresh()
    }
    private func editCommand(_ initial: ConfiguredRun?, parent: NSWindow, accept: @escaping (ConfiguredRun) -> Void) {
        let form = FormPanel(
            title: initial == nil ? "New Run Command" : "Edit Run Command", identifier: "run.command",
            size: NSSize(width: 720, height: 520))
        form.window.contentMinSize = NSSize(width: 680, height: 440)
        form.note(Self.configureHelp)
        form.note(
            "Use Changes returns to the manager. The command runs only when you explicitly invoke its saved definition."
        )
        let name = form.field("Name", value: initial?.name ?? "", identifier: "run.command.name")
        let path = form.field(
            "Executable", value: initial?.executable ?? "/usr/bin/printf", identifier: "run.command.executable")
        let argumentText: String
        if let initial {
            argumentText =
                initial.shellMode
                ? initial.arguments[1]
                : String(decoding: (try? JSONEncoder().encode(initial.arguments)) ?? Data(), as: UTF8.self)
        } else {
            argumentText = "[\"%s\\n\",\"{file}\"]"
        }
        let args = form.field("Arguments", value: argumentText, identifier: "run.command.arguments")
        let shell = NSButton(checkboxWithTitle: "Intentional shell mode (/bin/zsh -c)", target: nil, action: nil)
        shell.identifier = NSUserInterfaceItemIdentifier("run.command.shell")
        shell.state = initial?.shellMode == true ? .on : .off
        shell.setAccessibilityLabel("Intentional shell mode for this Run command")
        shell.cell?.setAccessibilityLabel("Intentional shell mode for this Run command")
        let ext = NSButton(
            checkboxWithTitle: "Text extension (input → preview → explicit Apply)", target: nil, action: nil)
        ext.identifier = NSUserInterfaceItemIdentifier("run.command.extension")
        ext.state = initial?.extensionMode == true ? .on : .off
        ext.setAccessibilityLabel("Text extension mode for this Run command")
        ext.cell?.setAccessibilityLabel("Text extension mode for this Run command")
        form.add(shell)
        form.add(ext)
        let buildLimit = form.field(
            "Workspace build time limit (seconds)", value: initial?.buildTimeoutSeconds.map(String.init) ?? "",
            identifier: "run.command.buildTimeout")
        buildLimit.placeholderString = "Leave blank for a regular Run command"
        let id = initial?.id ?? UUID()
        form.button("Use Changes", identifier: "run.command.save") {
            guard form.commitEditing() else { return }
            do {
                let shellMode = shell.state == .on
                let argv =
                    shellMode
                    ? ["-c", args.stringValue]
                    : try JSONInputFailure.decode(
                        [String].self, from: Data(args.stringValue.utf8), context: "Arguments")
                var command = ConfiguredRun(
                    name: name.stringValue, executable: shellMode ? "/bin/zsh" : path.stringValue, arguments: argv,
                    shellMode: shellMode, extensionMode: ext.state == .on)
                let limit = buildLimit.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !limit.isEmpty {
                    guard let seconds = Int(limit), (1...300).contains(seconds) else {
                        form.showValidation(
                            RunFailure.configuration(
                                field: .mode, message: "Enter 1–300 seconds for a workspace build."), field: buildLimit)
                        return
                    }
                    command.buildTimeoutSeconds = seconds
                }
                command.id = id
                command.formatterLanguages = initial?.formatterLanguages
                try command.validate()
                accept(command)
                form.close()
            } catch {
                let field: NSView
                if case RunFailure.configuration(let invalid, _) = error {
                    switch invalid {
                    case .name: field = name
                    case .executable: field = path
                    case .arguments, .argument: field = args
                    case .mode, .shell: field = ext
                    default: field = name
                    }
                } else {
                    field = args
                }
                form.showValidation(error, field: field)
            }
        }
        form.button("Cancel", identifier: "run.command.cancel", cancel: true) { form.close() }
        form.window.initialFirstResponder = name
        form.show(parent: parent)
    }
    @objc private func cancel(_ sender: Any?) { execution?.cancel() }
    /// True while a configured command is running.
    var isRunning: Bool { execution != nil }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // Cancel Running Command is available only while there is something to cancel.
        if item.action == #selector(formatDocument(_:)) {
            guard !CompareCommandScope.blocksWorkspace, !isRunning, !askingBeforeRun, let target = editor(),
                !target.readOnly, target.byteLength <= SizePolicy.standard.runIO
            else { return false }
            return formatter(for: target) != nil
        }
        if item.action == #selector(chooseFormatter(_:)) {
            return !CompareCommandScope.blocksWorkspace && !isRunning && !askingBeforeRun
                && editor().flatMap(EditorLifetime.document(for:)) != nil
        }
        if item.action == #selector(runSelectedBuild(_:)) { return canRunBuild }
        if item.action == #selector(stopWorkspaceBuild(_:)) { return canStopBuild }
        if item.action == #selector(cancel(_:)) { return isRunning }
        if item.action == #selector(configure(_:)) { return !isRunning }
        return true
    }
    /// For quitting: stops a running command and waits, on the worker's own signal, until its
    /// process group is gone. It does not depend on the main queue, so it may block the main thread.
    func cancelAndWait(timeout: TimeInterval) -> Bool { execution?.cancelAndWait(timeout: timeout) ?? true }
    /// Where a command starts: the saved document's folder, or the home folder when the document
    /// is unsaved or its folder is no longer there (a missing folder would fail the launch).
    static func workingDirectory(for file: URL?) -> URL {
        if let directory = file?.deletingLastPathComponent() {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
            {
                return directory
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
    private func askBeforeRunning(
        _ command: ConfiguredRun, directory: URL, toolSearchPath: String?, parent: NSWindow?,
        inputLabel: String?, standardInput: Data?, launch: @escaping () throws -> Void
    ) {
        let form = FormPanel(title: "Run “" + command.name + "”?", identifier: "run.approval")
        if standardInput != nil { form.window.contentMinSize = NSSize(width: 480, height: 420) }
        let explanation: String
        if command.shellMode {
            explanation =
                "Shell mode runs the script argument through /bin/zsh. Confirm only if you intend to run the full script shown below."
        } else if inputLabel != nil {
            explanation = "Review the command and the text it will receive for this run."
        } else {
            explanation =
                "Review the executable, arguments and working directory. TextTank will remember this command after it runs."
        }
        form.add(NSTextField(wrappingLabelWithString: explanation))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        struct Invocation: Encodable {
            let argv: [String], workingDirectory: String, toolSearchPath: String?, mode: String
        }
        let value = Invocation(
            argv: [command.executable] + command.arguments, workingDirectory: directory.path,
            toolSearchPath: toolSearchPath,
            mode: command.shellMode ? "Shell" : command.extensionMode ? "Text extension" : "Executable")
        guard let bytes = try? encoder.encode(value) else {
            askingBeforeRun = false
            return
        }
        func reviewText(_ string: String, label: String, identifier: String) -> NSTextView {
            let text = NSTextView()
            text.isEditable = false
            text.isSelectable = true
            text.isRichText = false
            text.isAutomaticLinkDetectionEnabled = false
            text.isContinuousSpellCheckingEnabled = false
            text.isAutomaticDataDetectionEnabled = false
            text.writingToolsBehavior = .none
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.layoutManager?.allowsNonContiguousLayout = true
            text.string = string
            text.setAccessibilityLabel(label)
            text.identifier = .init(identifier)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 110))
            scroll.hasVerticalScroller = true
            scroll.documentView = text
            text.frame = scroll.contentView.bounds
            text.autoresizingMask = [.width]
            text.isVerticallyResizable = true
            form.add(scroll)
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
            return text
        }
        let text = reviewText(
            String(decoding: bytes, as: UTF8.self), label: "Full command and working directory",
            identifier: "run.approval.invocation")
        var fields = [text]
        if let inputLabel {
            form.note(inputLabel)
            if let standardInput {
                fields.append(
                    reviewText(
                        String(decoding: standardInput, as: UTF8.self),
                        label: "Text sent on standard input", identifier: "run.approval.input"))
            }
        }
        var parentObservation: NSObjectProtocol?
        if let parent {
            parentObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: parent, queue: .main
            ) { [weak form] _ in MainActor.assumeIsolated { form?.close() } }
        }
        form.onClose = { [weak self] in
            if let parentObservation { NotificationCenter.default.removeObserver(parentObservation) }
            self?.askingBeforeRun = false
        }
        let confirm = form.button("Run Command", identifier: "run.approval.confirm") { [weak form] in
            do {
                try launch()
                form?.close()
            } catch {
                form?.showValidation(error)
            }
        }
        confirm.hasDestructiveAction = true
        let cancel = form.button("Cancel", identifier: "run.approval.cancel", cancel: true) { [weak form] in
            form?.close()
        }
        form.cycleTab(through: [cancel, confirm] + fields)
        form.window.initialFirstResponder = cancel
        form.show(parent: parent)
    }

    @objc private func run(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
            let configured = commands.first(where: { $0.id.uuidString == id })
        else { return }
        do { try start(configured) } catch { TTAlert.present(error) }
    }
    /// Starts one configured command. Throws, starting nothing, while another is running, when the
    /// configuration cannot be resolved, or when an extension has no writable single selection.
    func start(_ configured: ConfiguredRun) throws {
        guard configured.buildTimeoutSeconds != nil else {
            try start(configured, formatting: nil)
            return
        }
        try configured.validate()
        guard execution == nil, !askingBeforeRun, !buildPreparation.busy else { throw RunFailure.busy }
        let saved = commands.contains { $0.id == configured.id }
        let originalFile = file(), origin = editor(), searchPath = toolSearchPath()
        let revision = origin?.revision, anchor = origin?.selectionAnchor, caret = origin?.selectionCaret
        let usesSelection = !configured.shellMode && configured.arguments.contains("{selection}")
        let ranges = try Self.secondarySelectionSnapshot(origin, usesSelection: usesSelection)
        let identity = try configured.approvalDigest(toolSearchPath: searchPath)
        try buildPreparation.choose(folders: workspaceFolders(), file: originalFile, parent: origin?.window) {
            [weak self, weak origin] workspace, useDisk in
            guard let self else { return }
            let currentRanges = try Self.secondarySelectionSnapshot(origin, usesSelection: usesSelection)
            guard file() == originalFile, editor() === origin, toolSearchPath() == searchPath,
                !usesSelection
                    || (origin?.revision == revision && origin?.selectionAnchor == anchor
                        && origin?.selectionCaret == caret
                        && currentRanges == ranges)
            else { throw FormFailure.documentChanged }
            let current = commands.first(where: { $0.id == configured.id })
            guard try !saved || current?.approvalDigest(toolSearchPath: searchPath) == identity else {
                throw FormFailure.changed
            }
            try start(configured, formatting: nil, workspace: workspace, useDisk: useDisk)
        }
    }
    // The bridge's generation is a paint cache key and can change with identical ranges.
    // Follow the bridge's interactive selection limit before constructing per-range objects.
    private static func secondarySelectionSnapshot(_ editor: TTEditor?, usesSelection: Bool) throws
        -> [TTSelectionRange]?
    {
        guard usesSelection, let editor, editor.selectionCount > 1 else { return nil }
        guard editor.selectionCount <= 10_000 else {
            throw RunFailure.configuration(
                field: .arguments,
                message: "Choose at most 10,000 selections to pass as a command argument.")
        }
        return editor.selectionRanges
    }

    private struct FormatterInput {
        let original: CompareDocumentInput
        let language: String
        let file: URL?
        @MainActor init(_ editor: TTEditor) throws {
            original = try CompareDocumentInput(editor, inputScope: .review)
            let (document, _) = try original.capture.resolve()
            language = document.languageIdentifier
            file = document.fileURL
        }
        @MainActor func validate() throws {
            try original.validateMetadata()
            let (document, _) = try original.capture.resolve()
            guard document.languageIdentifier == language, document.fileURL == file else {
                throw FormFailure.documentChanged
            }
        }
    }
    private func start(
        _ configured: ConfiguredRun, formatting: FormatterInput?, workspace: URL? = nil, useDisk: Bool = false
    ) throws {
        guard execution == nil, !askingBeforeRun, !buildPreparation.busy else { throw RunFailure.busy }
        let target = editor(), selected = (target?.selectionStart != target?.selectionEnd),
            revision = target?.revision ?? 0
        let anchor = target?.selectionAnchor ?? 0, caret = target?.selectionCaret ?? 0
        func validateDestination() throws {
            guard configured.extensionMode else { return }
            guard let target else { throw RunFailure.noDocument }
            try target.requireWritable()
            if let formatting {
                try formatting.validate()
                guard formatter(for: target)?.id == configured.id else { throw FormFailure.changed }
            } else if target.selectionCount != 1 {
                throw RunFailure.multipleSelections
            }
        }
        do {
            try validateDestination()
            let document = file()
            let selectionArguments =
                configured.shellMode ? 0 : configured.arguments.filter { $0 == "{selection}" }.count
            let sendsText = selectionArguments > 0 || configured.extensionMode
            let selectionCount = target?.selectionCount
            let ranges = try Self.secondarySelectionSnapshot(target, usesSelection: selectionArguments > 0)
            let originalDocument = target.flatMap(EditorLifetime.document(for:))
            let loadEpoch = originalDocument?.loadEpoch
            let selectionText: String
            if selectionArguments > 0, let target {
                // Repeated placeholders share a String but the displayed argv and the OS copy each one.
                let limit = min(SizePolicy.standard.runArgument, SizePolicy.standard.runIO / selectionArguments)
                guard let text = target.selectedText(upToBytes: UInt(limit)) else {
                    throw RunFailure.selectionUnsuitable
                }
                selectionText = text
            } else {
                selectionText = ""
            }
            let command = try configured.resolved(file: document, selection: selectionText)
            let input: Data
            var inputLabel: String?
            if configured.extensionMode, let target {
                let wholeDocument = formatting != nil || !selected
                if let formatting {
                    input = formatting.original.capture.snapshot.bytes
                } else if wholeDocument {
                    guard target.byteLength <= SizePolicy.standard.runIO, let bytes = target.checkedUTF8Data,
                        bytes.count == target.byteLength
                    else { throw RunFailure.tooLarge }
                    input = bytes
                } else if selectionArguments > 0 {
                    input = Data(selectionText.utf8)
                } else {
                    guard let text = target.selectedText(upToBytes: UInt(SizePolicy.standard.runIO)) else {
                        throw RunFailure.tooLarge
                    }
                    input = Data(text.utf8)
                }
                let scope = wholeDocument ? "Whole document" : "Selection"
                let argumentNote = selectionArguments > 0 ? " The arguments above also include the selection." : ""
                inputLabel =
                    "\(scope) to standard input · \(Strings.bytes(input.count))." + argumentNote
                    + (formatting == nil
                        ? " Use Apply to insert the result." : " Review the result in Compare before applying changes.")
            } else {
                input = Data()
                if selectionArguments > 0 {
                    inputLabel =
                        "The arguments above include the selection. TextTank displays the output without applying it to the editor."
                }
            }
            let directory = workspace ?? Self.workingDirectory(for: document)
            let approvalFolder = storage.deletingLastPathComponent().appendingPathComponent(
                "RunApprovals", isDirectory: true)
            let approvalFile = approvalFolder.appendingPathComponent(configured.id.uuidString + ".sha256")
            let searchPath = toolSearchPath()
            let digest = try configured.approvalDigest(toolSearchPath: searchPath, workspace: workspace)
            // An unavailable approval record never authorizes a command. Explicit review still works.
            let known = (try? PrivateFileStore.read(approvalFile, maximumBytes: 32)) == digest
            let fromLibrary = commands.contains { $0.id == configured.id }
            func launch() throws {
                if let workspace {
                    guard workspaceFolders().contains(where: { WorkspaceBuildPreparation.canonical($0) == workspace }),
                        (try? workspace.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                        useDisk || WorkspaceBuildPreparation.edited(in: workspace).isEmpty
                    else { throw FormFailure.changed }
                }
                if !known || sendsText {
                    if configured.extensionMode, target?.readOnly == true {
                        throw RunFailure.configuration(
                            field: .identity,
                            message: "The document became read-only during review. Nothing was run.")
                    }
                    try validateDestination()
                    let current = commands.first { $0.id == configured.id }
                    guard toolSearchPath() == searchPath else {
                        throw RunFailure.configuration(
                            field: .identity,
                            message: "The tool search path changed during review. Choose the command again.")
                    }
                    if fromLibrary {
                        // Another TextTank process can independently edit or remove this saved definition.
                        let stored = try? ConfiguredRun.decodeLibrary(
                            WorkspaceStore.readRegularFile(storage, maximumBytes: ConfiguredRun.maximumLibraryBytes))
                        let savedCommand = stored?.first { $0.id == configured.id }
                        guard try current?.approvalDigest(toolSearchPath: searchPath, workspace: workspace) == digest,
                            try savedCommand?.approvalDigest(toolSearchPath: searchPath, workspace: workspace) == digest
                        else {
                            throw RunFailure.configuration(
                                field: .identity,
                                message: "The saved command changed during review or is unavailable. Choose it again.")
                        }
                    }
                    guard file() == document, editor() === target,
                        target.flatMap(EditorLifetime.document(for:)) === originalDocument,
                        originalDocument?.loadEpoch == loadEpoch,
                        target?.selectionCount == selectionCount,
                        try Self.secondarySelectionSnapshot(target, usesSelection: selectionArguments > 0) == ranges,
                        target?.revision ?? 0 == revision,
                        target?.selectionAnchor ?? 0 == anchor, target?.selectionCaret ?? 0 == caret
                    else { throw RunFailure.documentChanged }
                }
                pending = nil
                applyButton?.isEnabled = false
                resultWindow?.close()
                resultWindow = nil
                buildOutput?.close()
                let output = workspace.map {
                    WorkspaceBuildOutput(name: configured.name, workspace: $0, open: openBuildLocation)
                }
                buildOutput = output
                let run = RunExecution()
                output?.show { run.cancel() }
                execution = run
                onUnrecordableAction()
                // Capture weak UI references on main; the worker holds only this delivery
                // and immutable command/input values, never strengthening an editor/controller.
                let deliver: @MainActor @Sendable (Result<RunResult, Error>) -> Void = {
                    [weak self, weak target] outcome in
                    self?.execution = nil
                    var approvalError: Error?
                    if !known, case .success(let result) = outcome, result.didLaunch {
                        do {
                            try PrivateFileStore.prepareDirectory(approvalFolder)
                            try PrivateFileStore.write(digest, to: approvalFile, maximumBytes: 32)
                        } catch { approvalError = error }
                    }
                    if let output {
                        output.finish(outcome)
                    } else if let formatting, let self {
                        self.finishFormatter(outcome, command: command, input: formatting)
                    } else {
                        self?.show(
                            outcome, command: command, target: target, revision: revision, selection: selected,
                            anchor: anchor, caret: caret)
                    }
                    if let approvalError { TTAlert.present(approvalError) }
                }
                let stream: (@Sendable (Data, Data) -> Void)?
                if let output {
                    stream = { stdout, stderr in DispatchQueue.main.async { output.append(stdout, stderr) } }
                } else {
                    stream = nil
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = Result {
                        try run.execute(
                            command, input: input,
                            timeout: configured.buildTimeoutSeconds.map(Double.init) ?? RunExecution.defaultTimeout,
                            workingDirectory: directory, toolSearchPath: searchPath, onOutput: stream)
                    }
                    DispatchQueue.main.async { deliver(outcome) }
                }
            }
            guard !known || sendsText else {
                try launch()
                return
            }
            askingBeforeRun = true
            if let confirmFirstRun {
                defer { askingBeforeRun = false }
                if confirmFirstRun(command, directory) { try launch() }
            } else {
                let parent = target?.window ?? NSApp.keyWindow
                askBeforeRunning(
                    command, directory: directory, toolSearchPath: searchPath, parent: parent,
                    inputLabel: inputLabel, standardInput: configured.extensionMode ? input : nil, launch: launch)
            }
        }
    }
    func show(
        _ outcome: Result<RunResult, Error>, command: ConfiguredRun, target: TTEditor?, revision: UInt, selection: Bool,
        anchor: Int, caret: Int
    ) {
        pending = nil
        applyButton?.isEnabled = false
        resultWindow?.close()
        resultWindow = nil
        switch outcome {
        case .failure(let error): TTAlert.present(error)
        case .success(let result):
            let decoded = String(decoding: result.stdout, as: UTF8.self)
            let output: String? = decoded.utf8.elementsEqual(result.stdout) ? decoded : nil
            let status = result.statusLine
            let view = NSTextView()
            view.isEditable = false
            view.isRichText = false
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.string =
                status + "\n\n" + (output ?? "Output is not valid UTF-8") + "\n\nStandard error:\n"
                + String(decoding: result.stderr, as: UTF8.self)
            let scroll = NSScrollView()
            scroll.documentView = view
            scroll.hasVerticalScroller = true
            view.autoresizingMask = [.width]
            view.isVerticallyResizable = true
            let button = NSButton(title: "Apply Extension Result", target: self, action: #selector(apply(_:)))
            button.identifier = NSUserInterfaceItemIdentifier("run.apply")
            applyButton = button
            pending = nil
            if command.extensionMode, result.status == 0, result.reason == .finished, let target, let output {
                pending = Pending(
                    editor: target, revision: revision, output: output, selection: selection, anchor: anchor,
                    caret: caret)
            }
            button.isEnabled = pending != nil
            let stack = NSStackView(views: [scroll, button])
            stack.orientation = .vertical
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
            // A panel, so the document window stays main while the result is key, and one that
            // stays on screen when the application is deactivated. Escape closes it, except
            // while it holds a result that has not been applied: that would discard the result.
            // Apply is deliberately not the default button. This window takes the keyboard when
            // the command finishes, and a Return typed for the editor must not change the document.
            let window = ToolPanel(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled, .closable, .resizable])
            window.allowsEscapeToClose = { [weak self] in self?.pending == nil }
            window.listedInWindowMenu = true
            window.title = command.name
            window.isReleasedWhenClosed = false
            window.contentView = stack
            window.initialFirstResponder = view
            WindowFrames.track(window, as: "TextTank.RunResult")
            resultWindow = window
            window.makeKeyAndOrderFront(nil)
        }
    }
    @objc func apply(_ sender: NSButton) {
        do { try applyResult(sender) } catch { TTAlert.present(error) }
    }
    /// Applies the pending extension result. A result that can no longer be applied is dropped and
    /// the reason is thrown; a click on the button of a replaced preview does nothing.
    func applyResult(_ sender: NSButton) throws {
        guard sender === applyButton, let result = pending else { return }
        let target: TTEditor
        do {
            // The editor is held weakly, and one that is gone belonged to a closed document. A
            // closed document is also marked read-only and may still sit in its closed window,
            // so closure is recognised first and reported as what it is.
            guard let editor = result.editor, EditorLifetime.isOpen(editor) else { throw RunFailure.documentClosed }
            try editor.requireWritable()
            guard editor.revision == result.revision, editor.selectionCount == 1,
                !result.selection
                    || (editor.selectionAnchor == result.anchor && editor.selectionCaret == result.caret)
            else { throw RunFailure.documentChanged }
            target = editor
        } catch {
            pending = nil
            sender.isEnabled = false
            throw error
        }
        onUnrecordableAction()
        target.beginUndoGroup()
        defer { target.endUndoGroup() }
        if result.selection { target.replaceSelection(result.output) } else { target.text = result.output }
        pending = nil
        sender.isEnabled = false
    }
}

extension RunController {
    private func formatter(for target: TTEditor) -> ConfiguredRun? {
        guard let language = EditorLifetime.document(for: target)?.languageIdentifier else { return nil }
        return commands.first { $0.formatterLanguages?.contains(language) == true }
    }

    @objc func chooseFormatter(_ sender: Any?) {
        if let formatterChooser {
            formatterChooser.form.window.makeKeyAndOrderFront(nil)
            return
        }
        guard !CompareCommandScope.blocksWorkspace, !isRunning, !askingBeforeRun,
            let target = editor(), let document = EditorLifetime.document(for: target)
        else { return }
        do {
            if let loadError { throw loadError }
            let language = document.languageIdentifier
            let name = EditorServices.current?.languages?.displayName(identifier: language) ?? language
            let baseline = try SavedConfiguration.bytes(commands)
            let panel = ChoicePanel(
                title: "Formatter for " + name, identifier: "run.formatter",
                action: "Use Formatter", filterLabel: "Filter saved text extensions")
            let current = formatter(for: target)?.id
            let rows = commands.filter(\.extensionMode).map { command in
                ChoicePanel.Row(
                    id: command.id.uuidString, title: command.name, detail: command.summary(),
                    accessory: current == command.id ? "Current" : "")
            }
            panel.form.note("Choose a saved text extension. To add one, use Tools → Run Commands → Configure Command…")
            let choices = rows + [.init(id: "none", title: "No Formatter", accessory: current == nil ? "Current" : "")]
            panel.rows = { choices.filter { !$0.accessory.isEmpty } + choices.filter { $0.accessory.isEmpty } }
            panel.choose = { [weak self, weak document] value in
                guard let self, let document, document.isOpen, document.languageIdentifier == language,
                    !self.isRunning, !self.askingBeforeRun
                else { throw FormFailure.documentChanged }
                try SavedConfiguration.requireUnchanged(self.commands, since: baseline)
                let id = UUID(uuidString: value)
                var updated = self.commands
                for index in updated.indices {
                    var languages = updated[index].formatterLanguages ?? []
                    guard languages.contains(language) != (updated[index].id == id) else { continue }
                    languages.removeAll { $0 == language }
                    if updated[index].id == id { languages.append(language) }
                    updated[index].formatterLanguages = languages.isEmpty ? nil : languages.sorted()
                }
                if updated != self.commands { try self.persist(updated) }
                return true
            }
            panel.onClose = { [weak self] in self?.formatterChooser = nil }
            formatterChooser = panel
            panel.show(parent: target.window)
        } catch { TTAlert.present(error) }
    }

    @objc func formatDocument(_ sender: Any?) {
        do { try startFormatter() } catch { TTAlert.present(error) }
    }

    func startFormatter() throws {
        guard !CompareCommandScope.blocksWorkspace, let target = editor(), let configured = formatter(for: target)
        else { throw RunFailure.noDocument }
        try target.requireWritable()
        guard target.byteLength <= SizePolicy.standard.runIO else { throw RunFailure.tooLarge }
        try start(configured, formatting: FormatterInput(target))
    }

    private func finishFormatter(
        _ outcome: Result<RunResult, Error>, command: ConfiguredRun, input: FormatterInput
    ) {
        func showDiagnostics() {
            show(outcome, command: command, target: nil, revision: 0, selection: false, anchor: 0, caret: 0)
        }
        guard case .success(let result) = outcome, result.didLaunch, result.reason == .finished, result.status == 0,
            String(data: result.stdout, encoding: .utf8) != nil
        else {
            showDiagnostics()
            return
        }
        do {
            try input.validate()
            let original = input.original
            guard let service = comparisonService() else { throw ReviewRejection.closed }
            let snapshot = try TextSnapshot(
                bytes: result.stdout, source: .freeText(UUID()),
                label: command.name + " — Output", format: original.capture.snapshot.format)
            if !result.stderr.isEmpty { showDiagnostics() }
            Task {
                do {
                    _ = try await service.open(
                        original: .document(original), modified: .formatterResult(snapshot), destination: .original)
                } catch { TTAlert.present(error) }
            }
        } catch { TTAlert.present(error) }
    }
}
