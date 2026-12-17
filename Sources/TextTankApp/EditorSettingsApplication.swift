import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

/// Synchronous application effects installed by the composition root, outside the value/store layer.
@MainActor enum EditorSettingsApplication {
    static func apply(_ value: EditorSettings, replacing previous: EditorSettings?) {
        if let previous, previous.markdownReader != value.markdownReader {
            for doc in NSDocumentController.shared.documents.compactMap({ $0 as? TextDocument }) {
                for tab in doc.presentations { tab.previewCoordinator?.readerPreferencesChanged() }
            }
            var sourceSettings = value
            sourceSettings.markdownReader = previous.markdownReader
            if sourceSettings == previous { return }
        }
        if previous?.keepsLocalHistory == true, !value.keepsLocalHistory {
            EditorServices.current?.compare?.cancelEarlierVersions()
        }
        let themeChanged = TTEditor.whiteCharcoalTheme != (value.whiteCharcoalTheme == true)
        TTEditor.whiteCharcoalTheme = value.whiteCharcoalTheme == true
        NSApp.appearance =
            value.appearance == "system" ? nil : NSAppearance(named: value.appearance == "dark" ? .darkAqua : .aqua)
        let font =
            previous?.fontName != value.fontName || previous?.basePointSize != value.basePointSize
            ? value.resolvedBaseFont : nil
        for doc in NSDocumentController.shared.documents.compactMap({ $0 as? TextDocument }) {
            if previous?.diskChangeBehavior != value.diskChangeBehavior {
                doc.externalFile.setPolicy(value.diskChangeBehavior)
            }
            if themeChanged { doc.presentations.forEach { $0.editorThemeChanged() } }
            if previous?.pathBar != value.pathBar { doc.presentations.forEach { $0.updatePathBarVisibility() } }
            if previous?.systemTextReplacements != value.systemTextReplacements {
                doc.replacementPrefix = nil
                for tab in doc.presentations {
                    for editor in tab.views {
                        tab.configureSystemReplacements(editor, enabled: value.systemTextReplacements == true)
                    }
                }
            }
            let focusMode = doc.presentations.first?.host.isInFocusMode == true
            let views = doc.presentations.flatMap(\.views)
            for editor in views.isEmpty ? [doc.editor] : views {
                if let font { editor.setBaseFontName(font.fontName, size: font.pointSize) }
                if previous?.initialZoom != value.initialZoom { editor.applyDefaultZoomLevel(value.initialZoom) }
                editor.autoIndentEnabled = value.autoIndentEnabled
                editor.autoPairEnabled = value.autoPairEnabled
                editor.automaticWordSuggestions = value.wordSuggestions == true
                editor.braceHighlightEnabled = value.braceHighlightEnabled
                editor.focusLineInGutter = focusMode
                editor.currentLineHighlightEnabled = value.currentLineHighlightEnabled
                editor.paragraphFocusEnabled = value.paragraphFocusEnabled
                editor.indentGuidesEnabled = value.indentGuidesEnabled
                editor.lineNumbersVisible = value.lineNumbersEnabled
                editor.whitespaceVisible = value.showWhitespaceEnabled
                editor.lineEndingsVisible = value.showLineEndingsEnabled
                applyChangeBars(value.changeBarsEnabled, to: editor, of: doc)
                editor.centeredColumnCharacters =
                    focusMode || value.centeredColumnEnabled ? value.centeredColumnCharacters : 0
                if let previous {
                    let info = editor.statusInfo
                    if !doc.usesProjectIndentation,
                        previous.tabWidth != value.tabWidth || previous.useTabs != value.useTabs,
                        info.tabWidth == previous.tabWidth, info.useTabs == previous.useTabs
                    {
                        editor.configureTabWidth(value.tabWidth, useTabs: value.useTabs)
                    }
                    if doc.deferredLargeFileLanguage == nil, previous.wrap != value.wrap, editor.wrap == previous.wrap {
                        editor.wrap = value.wrap
                    }
                } else {
                    if !doc.usesProjectIndentation { editor.configureTabWidth(value.tabWidth, useTabs: value.useTabs) }
                    if doc.deferredLargeFileLanguage == nil { editor.wrap = value.wrap }
                }
            }
            if previous?.tabWidth != value.tabWidth || previous?.useTabs != value.useTabs {
                doc.applyProjectIndentationDefaults(value)
            }
        }
        if let previous, !previous.changeBarsEnabled, value.changeBarsEnabled { explainMissingChangeBars() }
        if !value.changeBarsEnabled { awaitingChangeBarsExplanation.removeAllObjects() }
        if previous?.fontName != value.fontName || previous?.basePointSize != value.basePointSize
            || previous?.initialZoom != value.initialZoom
        {
            for comparison in EditorServices.current?.compare?.windows ?? [] {
                comparison.applyFontSettings(value)
            }
        }
        if let menu = NSApp.mainMenu { applyShortcuts(value, to: menu) }
    }
    /// Change bars are never shown, and changes never recorded, for a document in large-file mode
    /// (above the highlighting limit), so typing and loading there cost what they always did.
    static func applyChangeBars(_ enabled: Bool, to editor: TTEditor, of document: TextDocument) {
        if document.deferredLargeFileLanguage != nil {
            if editor.changeBarsVisible || editor.changeTrackingActive { editor.stopChangeTracking() }
        } else {
            editor.changeBarsVisible = enabled
        }
    }
    /// What the person is told in a tab whose document cannot record changes yet.
    static let changeBarsPendingMessage =
        "This document was edited before Change Bars was turned on. Its change bars start after it is reverted or reopened."
    /// Scintilla starts a change record only while a document has no Undo history, and TextTank
    /// never clears Undo to get one. A document edited before Change Bars was turned on shows the
    /// margin with no bars; its tabs say why (DS-81), and the record starts at its next load.
    private static func explainMissingChangeBars() {
        awaitingChangeBarsExplanation.removeAllObjects()
        for doc in NSDocumentController.shared.documents.compactMap({ $0 as? TextDocument })
        where doc.deferredLargeFileLanguage == nil && !doc.editor.changeTrackingActive {
            for tab in doc.presentations {
                // A tab on screen says it now. A tab behind another keeps it for when it is next
                // shown, so the explanation is never spent where nobody can read it.
                if tab.isPresented { explainChangeBars(in: tab) } else { awaitingChangeBarsExplanation.add(tab) }
            }
        }
    }
    /// Tabs that owe the person the explanation above. Weak: a closed tab simply leaves.
    private static let awaitingChangeBarsExplanation = NSHashTable<EditorWindowController>.weakObjects()
    static func awaitsChangeBarsExplanation(_ tab: EditorWindowController) -> Bool {
        awaitingChangeBarsExplanation.contains(tab)
    }
    private static func explainChangeBars(in tab: EditorWindowController) {
        // Announced only for the tab the person is working in.
        tab.showTransientStatus(changeBarsPendingMessage, seconds: 8, announce: tab.host.active === tab)
    }
    /// Called when a tab comes on screen. Says why the tab has no change bars if that is still
    /// true: the document may have been reverted, or Change Bars turned off, in the meantime.
    static func tabWasShown(_ tab: EditorWindowController) {
        guard awaitingChangeBarsExplanation.contains(tab), tab.isPresented else { return }
        awaitingChangeBarsExplanation.remove(tab)
        guard let doc = tab.document as? TextDocument, doc.deferredLargeFileLanguage == nil,
            EditorServices.current?.settings?.value.changeBarsEnabled == true, tab.primaryEditor.changeBarsVisible,
            !tab.primaryEditor.changeTrackingActive
        else { return }
        explainChangeBars(in: tab)
    }
    /// The standing explanation, for the menu item and the Settings row (DS-85): it is there
    /// whenever the person looks, whatever happened to the status message.
    static let changeBarsHelp =
        "Marks the lines changed since each document was opened: a wide bar for a change that is not saved, a narrow bar for a saved one. A document you had already edited when this was turned on shows no bars until you revert or reopen it."
    static func applyShortcuts(_ value: EditorSettings, to menu: NSMenu) {
        ShortcutCatalog.apply(value, to: menu)
        if menu === NSApp.mainMenu { TaskHelp.shared.refresh() }
    }
}

/// DS-97, DS-100, DS-107. Snippets have names, not a second abbreviation field.
/// Keep only reserved names, and never read a file on the typing path.
@MainActor final class ReplacementSnippetNames {
    private var names: Set<String>?
    private var pending: Task<Void, Never>?
    var publishing = false

    func refresh(from file: URL?) {
        pending?.cancel()
        pending = nil
        names = nil
        guard let file, !publishing else { return }
        pending = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> Set<String>? in
                do {
                    let data = try PrivateFileStore.read(file, maximumBytes: SnippetLibrary.maximumBytes)
                    let library = try SnippetLibrary.decode(data)
                    return Set(
                        library.snippets.map {
                            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        })
                } catch  where error.isFileNotFound { return [] } catch { return nil }
            }.value
            guard let self, !Task.isCancelled else { return }
            self.names = result
            self.pending = nil
        }
    }

    func permits(_ token: String) -> Bool {
        !publishing && names?.contains(token.lowercased()) == false
    }
}

/// Source has no up-to-date parse tree while typing. Reject possible multiline literals
/// conservatively, even when a delimiter might already have closed. Cache only the decision
/// before the current line. Edits to the line itself always lead to a fresh line check.
struct ReplacementPrefix {
    static let limit = 64 * 1024
    let lineStart: Int
    let epoch: UInt
    var revision: UInt
    let eligible: Bool

    mutating func edited(at byte: Int, revision next: UInt) {
        if byte >= lineStart, revision &+ 1 == next { revision = next }
    }

    private static let multiline = ["`", "~~~", "---", "+++", "<", "[", "{", "$", "/*", "\"\"\"", "'''", "\\"].map {
        Data($0.utf8)
    }
    static func permitsPrefix(_ bytes: Data) -> Bool {
        !bytes.contains(0) && !multiline.contains { bytes.range(of: $0) != nil }
    }

    static func permitsLine(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty, !bytes.starts(with: "  ".utf8), !bytes.starts(with: "---".utf8),
            // Markdown list markers can introduce indented code even on the first line.
            !bytes.starts(with: "+++".utf8), bytes.range(of: Data("     ".utf8)) == nil
        else { return false }
        // Exclude apparent code, markup, links, tables, paths, addresses and quoted examples.
        return bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            for byte in "\0\t`~<>[]{}()\\|/=;:$@_^\"'".utf8 where memchr(base, Int32(byte), buffer.count) != nil {
                return false
            }
            return true
        }
    }
}

extension EditorWindowController {
    func configureSystemReplacements(_ editor: TTEditor, enabled: Bool) {
        guard enabled else {
            editor.allowsSystemReplacement = nil
            return
        }
        editor.allowsSystemReplacement = { [weak self, weak editor] token, range in
            guard let self, let editor, self.isPresented, self.isActiveTab, self.sourceOwnsCommandFocus,
                self.activeEditor === editor, self.viewMode != .preview,
                let responder = self.hostWindow?.firstResponder as? NSView, responder.isDescendant(of: editor),
                let doc = self.document as? TextDocument, doc.isOpen,
                let settings = EditorServices.current?.settings, settings.value.systemTextReplacements == true,
                settings.replacementSnippets.permits(token),
                doc.deferredLargeFileLanguage == nil,
                doc.languageIdentifier == LanguageProfile.plainTextID || doc.languageIdentifier == "markdown",
                doc.structureGrammar == nil || doc.structureGrammar == "markdown",
                editor.byteLength <= ReplacementPrefix.limit
            else { return false }
            if let name = doc.fileURL?.lastPathComponent ?? doc.savedStructureChoice.filename,
                !["txt", "text", "md", "mdown", "markdown", "mkd", "mdwn"].contains(
                    (name as NSString).pathExtension.lowercased())
            {
                return false
            }
            return doc.permitsReplacement(in: editor, token: token, range: range)
        }
    }
}

extension TextDocument {
    func permitsReplacement(in view: TTEditor, token: String, range: NSRange) -> Bool {
        guard view.byteLength <= ReplacementPrefix.limit, range.location >= 0, range.length > 0,
            range.location < view.byteLength, range.length <= view.byteLength - range.location,
            range.length == token.utf8.count
        else { return false }
        let line = view.physicalLineRange(at: range.location)
        guard line.location >= 0, range.location >= line.location, NSMaxRange(range) <= NSMaxRange(line),
            let sample = view.replacementLine(at: range.location), sample.count == line.length,
            sample[(range.location - line.location)..<(NSMaxRange(range) - line.location)].elementsEqual(token.utf8),
            ReplacementPrefix.permitsLine(sample)
        else { return false }
        if line.location == 0 { return true }
        if let cache = replacementPrefix, cache.lineStart == line.location, cache.epoch == loadEpoch,
            cache.revision == editor.revision
        {
            return cache.eligible
        }
        guard let bytes = view.checkedUTF8Data, bytes.count == view.byteLength else { return false }
        let eligible = ReplacementPrefix.permitsPrefix(bytes.prefix(line.location))
        replacementPrefix = ReplacementPrefix(
            lineStart: line.location, epoch: loadEpoch, revision: editor.revision, eligible: eligible)
        return eligible
    }
}
