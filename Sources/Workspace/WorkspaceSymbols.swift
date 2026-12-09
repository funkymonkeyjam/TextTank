// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CryptoKit
import EditorBridge
import TextTankCore

/// Text captured from an open editor takes precedence over the copy on disk.
struct WorkspaceSymbolBuffer: Sendable {
    let text: String
    let profileID: String
    let grammar: String?
}

struct WorkspaceSymbolIndex: Sendable {
    struct Hit: Sendable {
        let root: URL
        let url: URL
        let path: String
        let symbol: LanguageSymbol
        let digest: Data

        func selection(in text: String) -> NSRange? {
            guard WorkspaceSymbolIndex.digest(text) == digest else { return nil }
            return SearchCore.byteRange(symbol.range, in: text)
        }
    }
    var hits: [Hit] = []
    var skipped = 0
    var onlineOnly = 0
    var limited = false

    static func digest(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    static func scan(
        roots: [URL], open: [String: WorkspaceSymbolBuffer], excluded: Set<String>, catalog: LanguageCatalog,
        customized: Set<String>, csvHeadings: Bool, progress: Progress, cancellation: FolderSearchCancellation,
        requireResident: (URL) throws -> Void = FileResidency.requireLocal
    ) throws -> Self {
        let end = ProcessInfo.processInfo.systemUptime + 30
        let files = WorkspaceFileIndex.scan(roots)
        var result = Self(skipped: files.unreadable, onlineOnly: files.onlineOnly, limited: files.limited)
        var remaining = SizePolicy.standard.folderInspection
        var known: [URL: (fd: Int32, path: String)] = [:]
        defer { for root in known.values { close(root.fd) } }
        let profiles = Dictionary(uniqueKeysWithValues: catalog.profiles.map { ($0.id, $0) })
        for file in files.files {
            try Task.checkCancellation()
            if progress.isCancelled { throw CancellationError() }
            guard remaining > 0, result.hits.count < 10000, ProcessInfo.processInfo.systemUptime < end else {
                result.limited = true
                break
            }
            let key = file.url.standardizedFileURL.path
            if excluded.contains(key) {
                result.skipped += 1
                continue
            }
            do {
                let text: String, grammar: String?, profileID: String
                if let buffer = open[key] {
                    text = buffer.text
                    grammar = buffer.grammar
                    profileID = buffer.profileID
                    guard text.utf8.count <= remaining else {
                        result.limited = true
                        break
                    }
                    remaining -= text.utf8.count
                } else {
                    if known[file.root] == nil { known[file.root] = try FolderSearch.openCanonicalDirectory(file.root) }
                    guard let root = known[file.root] else { continue }
                    let bytes = try FolderSearch.readFile(
                        file.url, root: file.root, rootFD: root.fd,
                        maximumBytes: SizePolicy.standard.functionNavigation,
                        inspectionRemaining: remaining, deadline: end, cancellation: cancellation,
                        requireResident: requireResident
                    ) { remaining -= $0 }
                    text = try FileCodec.decode(bytes).text
                    profileID =
                        catalog.detect(filename: file.url.lastPathComponent, text: text) ?? LanguageProfile.plainTextID
                    grammar = DocumentStructure.grammar(
                        profile: profileID, filename: file.url.lastPathComponent, detectByName: true)
                }
                guard text.utf8.count <= SizePolicy.standard.functionNavigation else {
                    result.skipped += 1
                    continue
                }
                guard let profile = profiles[profileID] else { continue }
                let symbols: [LanguageSymbol]
                if customized.contains(profileID) || profile.udl != nil || grammar == nil {
                    symbols = try LanguageFunctions.symbols(text: text, profile: profile)
                } else if grammar == "csv" {
                    symbols = csvHeadings ? try DelimitedTable.columnHeadings(in: text) : []
                } else if let grammar, TTStructureSnapshot.supportsDefinitionNames(grammar: grammar) {
                    symbols = try DocumentDefinitions.symbols(in: text, grammar: grammar, progress: progress)
                } else {
                    symbols = try LanguageFunctions.symbols(text: text, profile: profile)
                }
                guard !symbols.isEmpty else { continue }
                let digest = Self.digest(text)
                let capacity = 10000 - result.hits.count
                if symbols.count > capacity { result.limited = true }
                for symbol in symbols.prefix(capacity) {
                    result.hits.append(
                        .init(root: file.root, url: file.url, path: file.relative, symbol: symbol, digest: digest))
                }
            } catch is CancellationError { throw CancellationError() } catch FileResidency.Failure.onlineOnly {
                result.onlineOnly += 1
            } catch { result.skipped += 1 }
        }
        return result
    }
}

@MainActor final class WorkspaceSymbolChooser {
    private(set) var panel: ChoicePanel?

    func show(in app: AppDelegate) {
        if let panel {
            panel.showAgain()
            return
        }
        guard let catalog = app.languages.catalog else {
            TTAlert.explain("Workspace Symbols needs a readable language catalog.")
            return
        }
        let roots = app.workspaceBrowser.store.state.folders
        let picker = ChoicePanel(
            title: "Workspace Symbols", identifier: "workspace.symbols", action: "Go to",
            filterLabel: "Filter by symbol name")
        panel = picker
        let status = NSTextField(
            wrappingLabelWithString: roots.isEmpty
                ? "Add a workspace folder to search for symbols." : "Reading symbols in workspace folders…")
        status.identifier = .init("workspace.symbols.status")
        picker.form.add(status)
        if roots.isEmpty {
            picker.form.button("Add Folder…", identifier: "workspace.symbols.addFolder") { [weak app, weak picker] in
                picker?.form.close()
                app?.workspaceBrowser.addFolder(nil)
            }
        }
        var result = WorkspaceSymbolIndex()
        var reading = !roots.isEmpty
        picker.filteredRows = { query in
            var rows: [ChoicePanel.Row] = []
            for (index, hit) in result.hits.enumerated()
            where query.isEmpty || hit.symbol.name.localizedCaseInsensitiveContains(query) {
                rows.append(
                    .init(
                        id: String(index), title: hit.symbol.name,
                        detail: "\(roots.count == 1 ? hit.path : hit.url.path) · line \(hit.symbol.line)"))
                if rows.count == 200 { break }
            }
            if !reading && !roots.isEmpty {
                let total = result.hits.count
                var message =
                    total == 1 ? "\(rows.count) of 1 symbol shown." : "\(rows.count) of \(total) symbols shown."
                if result.skipped > 0 || result.onlineOnly > 0 || result.limited { message += " Partial results." }
                if result.onlineOnly > 0 {
                    message +=
                        result.onlineOnly == 1
                        ? " One online-only item skipped."
                        : " \(result.onlineOnly) online-only items skipped."
                    message += " Download in Finder and reopen Workspace Symbols."
                }
                if result.skipped == 1 {
                    message += " One entry could not be read."
                } else if result.skipped > 1 {
                    message += " \(result.skipped) entries could not be read."
                }
                if result.limited { message += " The search reached its limit." }
                status.stringValue = message
            }
            return rows
        }
        picker.choose = { [weak app] id in
            guard let app, let i = Int(id), result.hits.indices.contains(i) else { return false }
            let hit = result.hits[i]
            guard app.workspaceBrowser.store.contains(hit.root) else {
                throw LanguageError.invalid("This folder left the workspace. Reopen Workspace Symbols.")
            }
            let origin = app.workspaceWindow.active.flatMap { VisitedPlace($0) }
            guard let doc = try app.workspaceBrowser.openOfferingEncoding(hit.url) else { return false }
            let editor = doc.editor
            guard editor.byteLength <= SizePolicy.standard.functionNavigation else { throw FormFailure.documentChanged }
            let text = editor.text
            guard let range = hit.selection(in: text),
                editor.setSelectionAnchor(range.location, caret: NSMaxRange(range))
            else { throw LanguageError.invalid("This file changed. Reopen Workspace Symbols to refresh the list.") }
            if let origin, origin.tab == app.workspaceWindow.active?.tabID {
                app.workspaceWindow.visitHistory.depart(origin)
            }
            return true
        }
        let progress = Progress(totalUnitCount: 1)
        let cancellation = FolderSearchCancellation()
        let customized = app.languages.customizedFunctionLists
        let csvHeadings = app.settings.value.csvFirstRowAsHeadings != false
        var buffers: [String: WorkspaceSymbolBuffer] = [:], excluded = Set<String>()
        var remaining = SizePolicy.standard.folderInspection
        for case let doc as TextDocument in NSDocumentController.shared.documents {
            guard let url = doc.fileURL else { continue }
            let path = url.standardizedFileURL.path
            guard
                roots.contains(where: { root in
                    let prefix = root.standardizedFileURL.path
                    return FolderSearch.relativeComponents(
                        of: path, under: prefix.hasSuffix("/") ? prefix : prefix + "/") != nil
                })
            else { continue }
            guard doc.editor.byteLength <= min(remaining, SizePolicy.standard.functionNavigation) else {
                excluded.insert(path)
                continue
            }
            remaining -= doc.editor.byteLength
            buffers[path] = WorkspaceSymbolBuffer(
                text: doc.editor.text, profileID: doc.languageIdentifier, grammar: doc.structureGrammar)
        }
        let worker = Task.detached(priority: .utility) { [buffers, excluded] in
            try WorkspaceSymbolIndex.scan(
                roots: roots, open: buffers, excluded: excluded, catalog: catalog,
                customized: customized, csvHeadings: csvHeadings, progress: progress, cancellation: cancellation)
        }
        picker.onClose = { [weak self] in
            progress.cancel()
            cancellation.cancel()
            worker.cancel()
            self?.panel = nil
        }
        picker.show()
        Task { @MainActor [weak self, weak picker] in
            do {
                let index = try await worker.value
                guard let picker, self?.panel === picker, !progress.isCancelled else { return }
                result = index
                reading = false
                picker.refresh()
                Announce.say(status.stringValue, from: picker.form.window)
            } catch {
                if !progress.isCancelled { status.stringValue = error.localizedDescription }
            }
        }
    }
}

extension AppDelegate {
    @objc func showWorkspaceSymbols(_ sender: Any?) { symbolChooser.show(in: self) }
}
