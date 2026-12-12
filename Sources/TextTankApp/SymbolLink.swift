// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Symbol names name a definition in one local file and grammar. No source excerpt or line is serialized.
struct SymbolLink: Sendable {
    let file: URL
    let grammar: String
    let encoding: FileEncoding
    let name: String

    private static let prefix = "texttank://symbol?"
    private static let invalid = WorkspaceError.invalid("This symbol link is invalid.")
    static func recognizes(_ raw: String) -> Bool {
        String(decoding: raw.utf8.prefix(prefix.utf8.count), as: UTF8.self).lowercased() == prefix
    }

    init(file: URL, grammar: String, name: String, encoding: FileEncoding) throws {
        guard file.isFileURL, (file.host ?? "").isEmpty,
            (1...64).contains(grammar.utf8.count),
            grammar.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }),
            Self.validName(name)
        else { throw Self.invalid }
        self.file = try TextOpenRequest(path: file.path, line: nil).file
        self.encoding = encoding
        self.grammar = grammar
        self.name = name
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 512
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    init(_ raw: String) throws {
        guard raw.utf8.count <= 16 * 1024, Self.recognizes(raw),
            let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
            parts.percentEncodedHost?.lowercased() == "symbol", parts.fragment == nil,
            let items = parts.queryItems, items.count == 4
        else { throw Self.invalid }
        var fields: [String: String] = [:]
        for item in items {
            guard fields[item.name] == nil, let value = item.value else { throw Self.invalid }
            fields[item.name] = value
        }
        guard let path = fields["path"], let grammar = fields["grammar"], let name = fields["name"],
            let encoding = fields["encoding"].flatMap(FileEncoding.init(rawValue:))
        else {
            throw Self.invalid
        }
        try self.init(
            file: TextOpenRequest(path: path, line: nil).file, grammar: grammar, name: name, encoding: encoding)
    }

    func address() throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard let path = TextOpenRequest.encodedLocalPath(file),
            let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed)
        else { throw Self.invalid }
        let raw = "\(Self.prefix)path=\(path)&grammar=\(grammar)&name=\(encoded)&encoding=\(encoding.rawValue)"
        guard raw.utf8.count <= 16 * 1024 else { throw Self.invalid }
        return raw
    }
}

struct LinkedDefinition: Sendable {
    let name: String
    let range: NSRange
    let line: Int
    let byteOnLine: Int

    static func index(_ bytes: Data, grammar: String, progress: Progress) throws -> [Self] {
        guard bytes.count <= SizePolicy.standard.functionNavigation else { throw SymbolLinkNavigator.tooLarge }
        guard
            let tree = TTStructureSnapshot.parse(
                grammar: grammar, bytes: bytes, previous: nil, prefix: 0, suffix: 0, progress: progress),
            let ranges = tree.definitionNameRanges(in: bytes, progress: progress)
        else { throw WorkspaceError.invalid("The index could not read every definition in this file.") }
        var definitions: [Self] = []
        var line = 1, lineStart = 0, offset = 0
        for entry in ranges {
            if progress.isCancelled { throw CancellationError() }
            let range = entry.rangeValue
            guard range.location >= offset, NSMaxRange(range) <= bytes.count else { throw FormFailure.documentChanged }
            guard range.length <= 512 else {
                throw WorkspaceError.invalid(
                    "This file contains a definition longer than the 512-byte symbol-link limit.")
            }
            while offset < range.location {
                if bytes[offset] == 13 || bytes[offset] == 10 {
                    if bytes[offset] == 13 || offset == 0 || bytes[offset - 1] != 13 { line += 1 }
                    lineStart = offset + 1
                }
                offset += 1
            }
            guard let raw = String(data: bytes[range.location..<NSMaxRange(range)], encoding: .utf8) else { continue }
            let name =
                grammar == "markdown"
                ? MarkdownRenderer.headingTitle(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ") : raw
            if SymbolLink.validName(name) {
                definitions.append(
                    .init(name: name, range: range, line: line, byteOnLine: range.location - lineStart + 1))
            }
        }
        return definitions
    }

    @MainActor static func list(
        _ definitions: [Self], in file: URL, picker: ChoicePanel, choose: @escaping (Self) throws -> Void
    ) {
        if definitions.count > 200 {
            picker.form.note("Showing up to 200 definitions at a time. Filter by name or line to narrow the list.")
        }
        picker.filteredRows = { query in
            var rows: [ChoicePanel.Row] = []
            for (i, entry) in definitions.enumerated() {
                let location = "Line \(entry.line), byte \(entry.byteOnLine)"
                if query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
                    || location.localizedCaseInsensitiveContains(query)
                {
                    rows.append(
                        .init(id: String(i), title: entry.name, detail: "\(file.lastPathComponent) · \(location)"))
                    if rows.count == 200 { break }
                }
            }
            return rows
        }
        picker.emptyMessage = "No matching definitions."
        picker.choose = { id in
            guard let i = Int(id), definitions.indices.contains(i) else { return false }
            try choose(definitions[i])
            return true
        }
        picker.refresh()
    }
}

extension EditorWindowController {
    var canCopyLinkToSymbol: Bool {
        guard canCopyLinkToThisLine, let doc = document as? TextDocument, let grammar = doc.structureGrammar else {
            return false
        }
        return doc.editor.byteLength <= SizePolicy.standard.functionNavigation
            && TTStructureSnapshot.supportsDefinitionNames(grammar: grammar)
    }

    @objc func copyLinkToSymbol(_ sender: Any?) {
        guard canCopyLinkToSymbol, matchesSourceContext(sender), let parent = hostWindow, parent.attachedSheet == nil,
            let doc = document as? TextDocument, let file = doc.diskURL, let grammar = doc.structureGrammar,
            let bytes = activeEditor.checkedUTF8Data
        else { return }
        let revision = doc.editor.revision, epoch = doc.loadEpoch, editor = activeEditor
        let picker = ChoicePanel(
            title: "Copy Link to Symbol", identifier: "symbol-link.copy", action: "Copy Link",
            filterLabel: "Filter headings and declarations", cycleKeyboardFocus: true)
        picker.form.add(
            NSTextField(wrappingLabelWithString: "The link includes the full local file path and the selected name."))
        picker.emptyMessage = "Reading definitions…"
        let progress = Progress(totalUnitCount: 1)
        let worker = Task.detached(priority: .userInitiated) {
            try LinkedDefinition.index(bytes, grammar: grammar, progress: progress)
        }
        picker.onClose = {
            progress.cancel()
            worker.cancel()
        }
        picker.show(parent: parent)
        Task { @MainActor [weak picker, weak self] in
            do {
                let result = try await worker.value
                guard let picker, let self, picker.form.acceptsActions, !progress.isCancelled else { return }
                LinkedDefinition.list(result, in: file, picker: picker) { [weak self] definition in
                    guard let self, self.host.active === self, self.activeEditor === editor, doc.isOpen,
                        doc.diskURL == file, !doc.hasPendingRelocation, doc.structureGrammar == grammar,
                        doc.editor.revision == revision, doc.loadEpoch == epoch
                    else { throw FormFailure.documentChanged }
                    guard let identity = doc.diskReadIdentity,
                        let current = SymbolLinkNavigator.currentIdentity(of: file),
                        current.device == identity.device, current.inode == identity.inode
                    else {
                        throw WorkspaceError.invalid(
                            "This symbol link needs its original saved file on a local volume.")
                    }
                    let address = try SymbolLink(
                        file: file, grammar: grammar, name: definition.name, encoding: doc.savedFormat.encoding
                    ).address()
                    let item = NSPasteboardItem()
                    guard item.setString(address, forType: .URL), item.setString(address, forType: .string),
                        let board = RuntimeEnvironment.current.generalPasteboard()
                    else { throw WorkspaceError.invalid("Couldn’t copy the symbol link.") }
                    board.clearContents()
                    guard board.writeObjects([item]) else {
                        throw WorkspaceError.invalid("Couldn’t copy the symbol link.")
                    }
                    self.showTransientStatus("Symbol link copied.")
                }
                Announce.say("\(result.count) definitions.", from: picker.form.window)
            } catch {
                if !progress.isCancelled { picker?.form.showValidation(error) }
            }
        }
    }
}

/// Resolve first. A missing definition or cancelled duplicate choice must never publish a new tab.
@MainActor final class SymbolLinkNavigator {
    nonisolated static let tooLarge = WorkspaceError.invalid("Symbol links support files up to 2 MiB.")
    private static let navigationChanged = WorkspaceError.invalid(
        Strings.text(
            "link.symbol.navigationChanged",
            "The starting view or document changed. Open the symbol link again when you’re ready to navigate."))
    private(set) var picker: ChoicePanel?
    private(set) var loading = false

    nonisolated static func currentIdentity(of file: URL) -> FileSignature? {
        FileProbePool.shared.value(for: file, within: 0.08) { url in
            try FileResidency.withoutDownloads {
                let local = try TextOpenRequest.localFile(url)
                return try WorkspaceStore.signature(ofRegularFileAt: local, maximumBytes: Int.max)
            }
        }
    }

    private static func existing(at url: URL, identity: FileSignature) throws -> TextDocument? {
        let documents = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        if let exact = documents.first(where: { $0.diskURL == url }) { return exact }
        let aliases = documents.filter {
            $0.diskReadIdentity?.device == identity.device && $0.diskReadIdentity?.inode == identity.inode
        }
        guard aliases.count <= 1 else {
            throw WorkspaceError.invalid(
                "Several open documents refer to this file. Open its link from the intended document.")
        }
        return aliases.first
    }

    private nonisolated static func capture(
        _ url: URL, encoding: FileEncoding, grammar: String, catalog: LanguageCatalog?
    ) throws -> (CapturedFileRead, Data) {
        let read = try FileResidency.withoutDownloads {
            try FileResidency.requireLocal(url)
            return try WorkspaceStore.captureRegularFile(url, maximumBytes: SizePolicy.standard.functionNavigation)
        }
        guard read.sample.readIdentity != nil else { throw FormFailure.documentChanged }
        let text = try FileCodec.decode(read.data, encoding: encoding).text
        guard !text.utf8.contains(where: { $0 < 32 && !(9...13).contains($0) }) else {
            throw WorkspaceError.invalid("The requested file contains binary control bytes.")
        }
        let profile = catalog?.detect(filename: url.lastPathComponent, text: text) ?? LanguageProfile.plainTextID
        guard
            DocumentStructure.grammar(profile: profile, filename: url.lastPathComponent, detectByName: true) == grammar
        else {
            throw WorkspaceError.invalid("The file’s current language does not match this symbol link.")
        }
        return (read, Data(text.utf8))
    }

    func open(_ link: SymbolLink, in app: AppDelegate, recovered: MovedLinks.Target? = nil) async throws {
        let host = app.workspaceWindow
        guard !loading, picker == nil, app.canManageWorkspaces, !host.tabCommands.isBusy else {
            throw WorkspaceError.invalid("Finish the current task, then open the symbol link again.")
        }
        let origin = host.active, editor = origin?.activeEditor
        let caret = editor?.selectionCaret, anchor = editor?.selectionAnchor, originalRevision = editor?.revision
        let navigationStillCurrent = ExactLocation.navigationStillCurrent()
        func requireOrigin() throws {
            guard host.active === origin, origin?.activeEditor === editor, editor?.selectionCaret == caret,
                editor?.selectionAnchor == anchor, editor?.revision == originalRevision,
                !host.isMutatingGroups, !host.tabCommands.isBusy, !host.tabCommands.isTerminating,
                !TextDocument.quitIsCertain, !CompareCommandScope.blocksWorkspace
            else { throw Self.navigationChanged }
        }
        loading = true
        defer { loading = false }
        let (url, identity) = try await Task.detached(priority: .userInitiated) {
            try FileResidency.withoutDownloads {
                let local = TextDocument.canonicalDiskURL(try TextOpenRequest.localFile(link.file))
                return (local, try WorkspaceStore.signature(ofRegularFileAt: local, maximumBytes: Int.max))
            }
        }.value
        try requireOrigin()
        try Task.checkCancellation()
        let doc = try Self.existing(at: url, identity: identity)
        if let recovered {
            guard recovered.identity == identity, try recovered.existing() === doc else {
                throw FormFailure.documentChanged
            }
        }
        let revision = doc?.editor.revision, epoch = doc?.loadEpoch, capturedURL = doc?.diskURL
        let bytes: Data?
        if let doc {
            guard doc.editor.byteLength <= SizePolicy.standard.functionNavigation else { throw Self.tooLarge }
            guard doc.structureGrammar == link.grammar, !doc.hasPendingRelocation,
                let snapshot = doc.editor.checkedUTF8Data
            else {
                throw WorkspaceError.invalid("The file’s current language does not match this symbol link.")
            }
            bytes = snapshot
        } else {
            bytes = nil
        }
        let catalog = app.languages.catalog
        let progress = Progress(totalUnitCount: 1)
        let worker = Task.detached(priority: .userInitiated) { () throws -> (CapturedFileRead?, [LinkedDefinition]) in
            let read: CapturedFileRead?, source: Data
            if let bytes {
                read = nil
                source = bytes
            } else {
                (read, source) = try Self.capture(url, encoding: link.encoding, grammar: link.grammar, catalog: catalog)
            }
            let definitions = try LinkedDefinition.index(source, grammar: link.grammar, progress: progress)
            return (read, definitions.filter { $0.name.utf8.elementsEqual(link.name.utf8) })
        }
        let (read, matches) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            progress.cancel()
            worker.cancel()
        }
        try Task.checkCancellation()
        @MainActor func validateTarget() throws {
            try requireOrigin()
            guard try Self.existing(at: url, identity: identity) === doc else { throw FormFailure.documentChanged }
            if let doc {
                guard doc.isOpen, !doc.hasPendingRelocation, doc.editor.revision == revision,
                    doc.loadEpoch == epoch, doc.diskURL == capturedURL, doc.structureGrammar == link.grammar
                else { throw FormFailure.documentChanged }
            }
        }
        try validateTarget()
        // Once shown, the duplicate chooser owns keyboard focus and revalidates its target separately.
        guard app.canManageWorkspaces, navigationStillCurrent() else {
            throw Self.navigationChanged
        }
        guard let first = matches.first else {
            throw WorkspaceError.invalid(
                "The linked definition could not be found. It may have been renamed or removed.")
        }
        @MainActor func navigate(_ match: LinkedDefinition) throws {
            try validateTarget()
            if let recovered {
                guard recovered.isCurrent(), try recovered.existing() === doc,
                    (read?.sample.digest ?? doc?.originalDiskFingerprint) == recovered.digest
                else { throw FormFailure.documentChanged }
            }
            let signature = recovered?.identity ?? Self.currentIdentity(of: link.file)
            guard let signature, signature.device == identity.device, signature.inode == identity.inode,
                read.map({ $0.sample.readIdentity == signature }) ?? true
            else { throw FormFailure.documentChanged }
            let from = origin.flatMap { VisitedPlace($0) }
            let target: TextDocument
            if let doc {
                target = doc
            } else if let read {
                target = try FileResidency.withoutDownloads {
                    return try DocumentFactory.openCaptured(
                        read, from: url, expectedDiskURL: url, as: link.encoding, display: false
                    ) { candidate in
                        guard candidate.structureGrammar == link.grammar,
                            NSMaxRange(match.range) <= candidate.editor.byteLength
                        else {
                            throw FormFailure.documentChanged
                        }
                    }
                }
            } else {
                throw FormFailure.documentChanged
            }
            picker?.form.close()
            target.showWindows()
            guard let pane = target.presentation else { throw FormFailure.documentChanged }
            let destination = pane.activeEditor
            EditorLifetime.activate(destination)
            let move = {
                destination.revealLocation(anchor: match.range.location, caret: NSMaxRange(match.range))
                return true
            }
            if EditorServices.current?.macros?.unrecordedJump(
                in: destination, reason: "Symbol links are not recorded in macros yet.", move) ?? move()
            {
                if VisitedPlace(pane) != from { host.visitHistory.depart(from) }
            }
            pane.refreshStatusDetails()
        }
        if matches.count == 1 {
            try navigate(first)
        } else {
            let chooser = ChoicePanel(
                title: "Choose a Definition", identifier: "symbol-link.open", action: "Go to Definition",
                filterLabel: "Filter definitions by name or line", cycleKeyboardFocus: true)
            picker = chooser
            chooser.onClose = { [weak self] in self?.picker = nil }
            LinkedDefinition.list(matches, in: url, picker: chooser, choose: navigate)
            chooser.show(parent: host.window)
        }
    }
}
