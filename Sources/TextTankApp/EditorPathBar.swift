// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// The document holds weak references, so clearing Forward or evicting an old visit releases its anchor.
@MainActor final class HistoryPosition {
    private weak var document: TextDocument?
    private let epoch: UInt
    private(set) var byte: Int
    private let originalLine: Data?
    private let offsetInLine: Int

    init(document: TextDocument, editor: TTEditor) {
        self.document = document
        epoch = document.loadEpoch
        byte = editor.selectionCaret
        let range = editor.physicalLineRange(at: byte)
        offsetInLine = byte - range.location
        originalLine = editor.historyLineSample(at: byte)
        document.historyPositions.add(self)
    }

    func edited(at start: Int, removed: Int, inserted: Int) {
        guard byte >= start else { return }
        byte = max(start, byte - removed) + inserted
    }

    var liveEditor: TTEditor? {
        guard let document, document.isOpen, document.loadEpoch == epoch else { return nil }
        return document.editor
    }

    var currentName: String? {
        guard liveEditor != nil else { return nil }
        return document?.historyName(at: byte)
    }

    var lineExcerpt: String? {
        guard let originalLine, let text = String(data: originalLine, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(72))
    }

    func resolve(in target: TextDocument) -> Int? {
        if target === document, target.loadEpoch == epoch, byte <= target.editor.byteLength { return byte }
        // After reopening or reloading, use a unique, complete matching line. An ambiguous
        // match falls back to the saved line and column instead of choosing another occurrence.
        guard let needle = originalLine, !needle.isEmpty,
            target.editor.byteLength <= SizePolicy.standard.functionNavigation,
            let bytes = target.editor.checkedUTF8Data
        else { return nil }
        var start = 0, match: Int?
        while start < bytes.count, let found = bytes.range(of: needle, in: start..<bytes.count) {
            if (found.lowerBound == 0 || [10, 13].contains(bytes[found.lowerBound - 1]))
                && (found.upperBound == bytes.count || [10, 13].contains(bytes[found.upperBound]))
            {
                guard match == nil else { return nil }
                match = found.lowerBound + min(offsetInLine, needle.count)
            }
            start = found.upperBound
        }
        return match
    }
}

/// Coordinates use the same one-based lines and columns as Go to Line.
@MainActor struct VisitedPlace: @MainActor Equatable {
    let tab: TabID
    var url: URL?
    var title: String
    let line: Int
    let column: Int
    let position: HistoryPosition
    private let context: String?
    private let csv: Bool
    init?(_ pane: EditorWindowController, editor: TTEditor? = nil) {
        guard let tab = pane.tabID, let doc = pane.document as? TextDocument else { return nil }
        let editor = editor ?? pane.activeEditor
        let status = editor.statusInfo
        position = HistoryPosition(document: doc, editor: editor)
        csv = doc.structureGrammar == "csv"
        context = doc.historyName(at: editor.selectionCaret)

        self.tab = tab
        url = doc.fileURL
        title = doc.displayName
        line = status.line
        column = status.column
    }
    var label: String {
        let editor = position.liveEditor
        let line = editor?.historyLine(at: position.byte) ?? self.line
        let column = editor?.historyColumn(at: position.byte) ?? self.column
        let name = position.currentName ?? context ?? (csv ? nil : position.lineExcerpt)
        if let context = name, !csv || EditorServices.current?.settings?.value.csvFirstRowAsHeadings != false {
            return "\(title) › \(context) · \(line):\(column)"
        }
        return "\(title) · \(line):\(column)"
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tab == rhs.tab && lhs.url == rhs.url && lhs.position.byte == rhs.position.byte
    }
}

@MainActor final class VisitHistory {
    private(set) var back: [VisitedPlace] = []
    private(set) var forward: [VisitedPlace] = []
    private(set) var navigating = false
    func relocated(from old: URL, to new: URL) {
        for i in back.indices where back[i].url == old {
            back[i].url = new
            back[i].title = new.lastPathComponent
        }
        for i in forward.indices where forward[i].url == old {
            forward[i].url = new
            forward[i].title = new.lastPathComponent
        }
    }
    func depart(_ place: VisitedPlace?) {
        guard !navigating, let place else { return }
        if back.last != place { back.append(place) }
        if back.count > 100 { back.removeFirst() }
        forward.removeAll()
    }

    func visit(_ place: VisitedPlace, backwards: Bool, from pane: EditorWindowController) {
        let source = backwards ? back : forward
        guard let index = source.lastIndex(where: { $0.position === place.position }), let current = VisitedPlace(pane)
        else { return }
        navigating = true
        defer { navigating = false }
        let host = pane.host
        let target: EditorWindowController?
        if let existing = host.presentation(for: place.tab) {
            target = existing
        } else if let url = place.url {
            do {
                let reopened = try EditorServices.current?.workspaceBrowser?.openOfferingEncoding(url)
                target = reopened.flatMap { host.presentation(for: $0.runtimeID) }
            } catch {
                pane.setStatusMessage(error.localizedDescription)
                return
            }
        } else {
            return
        }
        guard let target else { return }
        target.revealSource()
        host.activate(target)
        let editor = target.activeEditor
        let tracked = (target.document as? TextDocument).flatMap { place.position.resolve(in: $0) }
        _ = EditorWindowController.goTo(
            line: tracked.map { editor.historyLine(at: $0) } ?? min(place.line, editor.lineCount),
            column: tracked.map { editor.historyColumn(at: $0) } ?? place.column,
            in: editor, macros: EditorServices.current?.macros)
        let skipped = source[(index + 1)...].reversed()
        if backwards {
            forward += [current] + skipped
            back.removeSubrange(index...)
        } else {
            back += [current] + skipped
            forward.removeSubrange(index...)
        }
        target.refreshStatusDetails()
    }
}

@MainActor final class EditorPathBar: NSStackView, NSMenuDelegate {
    private weak var pane: EditorWindowController?
    private let previous = NSPopUpButton(frame: .zero, pullsDown: true)
    private let next = NSPopUpButton(frame: .zero, pullsDown: true)
    let file = NSPopUpButton(frame: .zero, pullsDown: true)
    private let declaration = NSPopUpButton(frame: .zero, pullsDown: true)
    var keyboardControls: [NSControl] { [previous, next, file, declaration].filter(\.isEnabled) }
    var focusTarget: NSView? { keyboardControls.first }
    private var lastMap: TTStructureSnapshot?
    private var lastCaret = -1
    private var lastURL: URL?
    private var lastTitle = ""

    init(_ pane: EditorWindowController) {
        self.pane = pane
        super.init(frame: .zero)
        identifier = .init("editor.pathBar")
        orientation = .horizontal
        alignment = .centerY
        distribution = .fill
        spacing = 3
        edgeInsets = .init(top: 0, left: 6, bottom: 0, right: 6)
        for (button, label, id) in [
            (previous, "Back", "back"), (next, "Forward", "forward"),
            (file, "File path", "file"), (declaration, "Current definition", "definition")
        ] {
            button.identifier = .init("pathBar." + id)
            button.bezelStyle = .inline
            button.controlSize = .small
            button.setAccessibilityLabel(label)
            button.toolTip = label
            button.addItem(withTitle: label)
            button.menu?.delegate = self
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addArrangedSubview(button)
        }
        previous.item(at: 0)?.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: "Back")
        next.item(at: 0)?.image = NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: "Forward")
        previous.item(at: 0)?.title = ""
        next.item(at: 0)?.title = ""
        let filler = NSView()
        filler.setContentHuggingPriority(.init(1), for: .horizontal)
        addArrangedSubview(filler)
    }
    required init?(coder: NSCoder) { nil }

    func refresh(_ doc: TextDocument) {
        guard let pane, !isHidden else { return }
        let history = pane.host.visitHistory
        previous.isEnabled = history.back.contains { pane.host.presentation(for: $0.tab) != nil || $0.url != nil }
        next.isEnabled = history.forward.contains { pane.host.presentation(for: $0.tab) != nil || $0.url != nil }
        if lastURL != doc.fileURL || lastTitle != doc.displayName {
            lastURL = doc.fileURL
            lastTitle = doc.displayName
            file.item(at: 0)?.title = doc.fileURL?.abbreviatedPath ?? doc.displayName
            file.toolTip = doc.fileURL?.path ?? doc.displayName
            file.isEnabled = doc.fileURL != nil
        }
        let map = doc.structureMap, caret = pane.activeEditor.selectionCaret
        if lastMap !== map || lastCaret != caret {
            lastMap = map
            lastCaret = caret
            let locations = doc.declarationLocations
            let current = DeclarationLocation.enclosing(caret, in: locations)
            declaration.item(at: 0)?.title = current?.title ?? "Definitions"
            declaration.isEnabled = !locations.isEmpty
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let pane, let doc = pane.document as? TextDocument else { return }
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        if menu === previous.menu || menu === next.menu {
            let backwards = menu === previous.menu
            let places = backwards ? pane.host.visitHistory.back : pane.host.visitHistory.forward
            var section = menu
            for place in places.reversed() where pane.host.presentation(for: place.tab) != nil || place.url != nil {
                section = nextPage(of: section)
                add(place.label, to: section) { [weak pane] in
                    guard let pane else { return }
                    pane.host.visitHistory.visit(place, backwards: backwards, from: pane)
                }
            }
        } else if menu === file.menu, let url = doc.fileURL {
            var component = url
            while true {
                let captured = component
                let row = NSMenuItem(
                    title: component.lastPathComponent.isEmpty ? "/" : component.lastPathComponent,
                    action: nil, keyEquivalent: "")
                let options = NSMenu(title: row.title)
                add("Show in Finder", to: options) { NSWorkspace.shared.activateFileViewerSelecting([captured]) }
                let folder = component == url ? component.deletingLastPathComponent() : component
                add("Open File Here…", to: options) { [weak pane] in
                    guard let pane, let window = pane.hostWindow else { return }
                    let panel = NSOpenPanel()
                    panel.directoryURL = folder
                    panel.beginSheetModal(for: window) { response in
                        guard response == .OK, let chosen = panel.url else { return }
                        do { _ = try EditorServices.current?.workspaceBrowser?.openOfferingEncoding(chosen) } catch {
                            pane.setStatusMessage(error.localizedDescription)
                        }
                    }
                }
                if component == url {
                    if pane.canRelocateDocument {
                        add("Rename…", to: options) { [weak pane, weak doc] in
                            guard let pane, let doc, pane.document === doc, doc.fileURL == url else { return }
                            pane.renameOpenDocument(nil)
                        }
                        add("Move To…", to: options) { [weak pane, weak doc] in
                            guard let pane, let doc, pane.document === doc, doc.fileURL == url else { return }
                            pane.moveOpenDocument(nil)
                        }
                    }
                    if let actions = LanguageDocumentActions.available(for: url) {
                        if actions.supports("renameProvider") {
                            add("Rename Symbol…", to: options) { [weak pane] in
                                if let pane { actions.rename(in: pane) }
                            }
                        }
                        if actions.supports("completionProvider") {
                            add("Language Completions…", to: options) { [weak pane] in
                                if let pane { actions.showCompletions(in: pane) }
                            }
                        }
                        if actions.supports("definitionProvider") {
                            add("Go to Definition…", to: options) { [weak pane] in
                                if let pane { actions.showDefinitions(in: pane) }
                            }
                        }
                        if actions.supports("hoverProvider") {
                            add("Hover Information…", to: options) { [weak pane] in
                                if let pane { actions.showHover(in: pane) }
                            }
                        }
                        add("Language Diagnostics…", to: options) { [weak pane] in
                            if let pane { actions.showDiagnostics(in: pane) }
                        }
                    }
                    add("Git Blame for Current Line…", to: options) { [weak pane] in
                        if let pane { GitBlameWindow.show(in: pane, file: url, currentLine: true) }
                    }
                    add("Git Blame for File…", to: options) { [weak pane] in
                        if let pane { GitBlameWindow.show(in: pane, file: url, currentLine: false) }
                    }
                }
                row.submenu = options
                menu.addItem(row)
                if component.path == "/" { break }
                component = component.deletingLastPathComponent()
            }
        } else if menu === declaration.menu {
            let revision = doc.editor.revision
            let locations = doc.declarationLocations
            let current = DeclarationLocation.enclosing(pane.activeEditor.selectionCaret, in: locations)
            var section = menu
            for item in locations.prefix(100) {
                section = nextPage(of: section)
                let row = add(item.title, to: section) { [weak pane, weak doc] in
                    guard let pane, let doc, doc.isOpen, doc.editor.revision == revision,
                        pane.document === doc
                    else { return }
                    let editor = pane.activeEditor
                    let from = VisitedPlace(pane)
                    let jump = { editor.setSelectionAnchor(item.name.location, caret: NSMaxRange(item.name)) }
                    let moved =
                        EditorServices.current?.macros?.unrecordedJump(
                            in: editor,
                            reason: "Path bar navigation is not recorded in macros yet.", jump) ?? jump()
                    if moved {
                        if from != VisitedPlace(pane) { pane.host.visitHistory.depart(from) }
                        EditorLifetime.activate(editor)
                    }
                }
                row.state = item.name == current?.name ? .on : .off
            }
            if locations.count > 100 {
                add("Function List…", to: menu) { EditorServices.current?.languages?.functions() }
            }
        }
    }

    private func nextPage(of menu: NSMenu) -> NSMenu {
        guard menu.numberOfItems >= 16 else { return menu }
        let row = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
        let child = NSMenu(title: "More")
        row.submenu = child
        menu.addItem(row)
        return child
    }

    @MainActor private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func invoke(_ sender: Any?) { run() }
    }
    @discardableResult private func add(_ title: String, to menu: NSMenu, run: @escaping () -> Void) -> NSMenuItem {
        let action = Action(run)
        let item = NSMenuItem(title: title, action: #selector(Action.invoke(_:)), keyEquivalent: "")
        item.representedObject = action
        item.target = action
        menu.addItem(item)
        return item
    }
}

private extension URL {
    var abbreviatedPath: String { (path as NSString).abbreviatingWithTildeInPath }
}
