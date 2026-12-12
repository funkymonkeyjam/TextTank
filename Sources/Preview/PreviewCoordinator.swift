// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Keeps one tab's preview pane in step with the unsaved text of its document.
///
/// Invariants:
/// - It works only while the tab is live: open, showing Preview or Both, and on screen. When
///   the tab is hidden or returns to Source, pending and running work is cancelled, and nothing
///   is done until the tab is live again; then one render brings a stale preview up to date.
/// - At most one render runs at a time. A newer request cancels the older one.
/// - A render reads one immutable copy of the text taken on the main actor and runs on a
///   background task. Its result is applied only if the tab is still live and the document's
///   revision, preview kind and saved location are the ones the render was started for;
///   otherwise it is dropped.
/// - When the web content process ends, the page is rendered again once. If it ends a second
///   time for the same text, the pane says so and nothing more is done until the text changes.
/// - It never saves, reloads or edits the document and never touches Undo.
@MainActor final class PreviewCoordinator {
    /// What the coordinator needs to know about its tab. All of it is read at the moment of use.
    struct Tab {
        /// The view whose document is previewed. Every view of a document shares its revision.
        var editor: @MainActor () -> TTEditor?
        /// The preview that applies now, or nil when the document has none.
        var kind: @MainActor () -> PreviewKind?
        /// True while the tab is open, shows Preview or Both, and is on screen.
        var isLive: @MainActor () -> Bool
        var documentName: @MainActor () -> String
        /// Where the document is saved, or nil for an untitled document.
        var documentURL: @MainActor () -> URL?
        /// The source panes that are beside the preview, the one used last first; empty unless
        /// the tab shows Both. The preview follows them and they follow it.
        var syncEditors: @MainActor () -> [TTEditor] = { [] }
        /// True while "Sync scrolling in Both" is on.
        var wantsScrollSync: @MainActor () -> Bool = { false }
        var readerPreferences: @MainActor () -> MarkdownReaderPreferences = { .init() }
    }

    let pane: PreviewPane
    private let tab: Tab
    /// Follows scrolling between the source and the preview while the tab shows Both.
    let scrollSync: PreviewScrollSync

    /// Makes content from a request. Replaced by checks to make a render slow or observable.
    var renderer: @Sendable (PreviewRequest) -> PreviewContent? = { PreviewRenderer.render($0) }
    /// The delay after an edit. Replaced by checks that need a known interval.
    var debounceInterval: (Int) -> TimeInterval = { PreviewRenderer.debounceInterval(byteCount: $0) }
    var onRenderedFindContentChanged: (() -> Void)?

    /// What the pane shows: the revision, kind and location of the last applied render.
    private var shown: (revision: UInt, kind: PreviewKind, documentURL: URL?)?
    private var debounce: Task<Void, Never>?
    private typealias RenderResult = (content: PreviewContent, rows: PreparedJSONRows?)
    private var render: (work: Task<RenderResult?, Never>, delivery: Task<Void, Never>)?
    /// Raised for every request, so a result can tell whether it is still the newest.
    private var generation = 0
    /// The revision the scheduled or running render is for.
    private var requestedRevision: UInt?
    private var headingToReveal: (line: Int, revision: UInt)?

    func revealHeading(line: Int, revision: UInt) {
        if isCurrent, let presenter = pane.webPresenter {
            presenter.requestedHeadingLine = line
            presenter.revealRequestedHeading()
        } else {
            headingToReveal = (line, revision)
        }
    }

    /// How many times the web content process ended while the pane showed `revision`.
    private var contentLosses: (revision: UInt, count: Int, at: TimeInterval)?
    /// After this many losses for the same text, the preview stops trying.
    static let contentLossLimit = 2
    /// Losses further apart than this many seconds are unrelated.
    static let contentLossWindow: TimeInterval = 30

    /// Renders started, and results applied to the pane, since the coordinator was made. Read
    /// only by the checks.
    private(set) var renderCount = 0
    private(set) var appliedCount = 0
    /// Seconds the main thread spent applying the last result to the pane (DS-101). Read only by
    /// the checks.
    private(set) var lastApplySeconds = 0.0
    /// True when no render is scheduled or running.
    var isIdle: Bool { debounce == nil && render == nil }
    /// True when the pane shows the document as it is now.
    var showsCurrentDocument: Bool {
        guard let shown else { return false }
        return shown.kind == tab.kind() && shown.documentURL == tab.documentURL()
    }
    var isCurrent: Bool {
        guard let shown, let editor = tab.editor() else { return false }
        return shown.revision == editor.revision && showsCurrentDocument
    }

    var renderedFindAvailability: RenderedFindAvailability {
        guard tab.isLive(), Self.supportsRenderedFind(tab.kind()) else { return .unavailable }
        guard isCurrent else { return .waiting }
        if let web = pane.webPresenter, !web.view.isHidden {
            guard web.isSettled else { return .waiting }
            return web.settledScrollMap == nil ? .unavailable : .available
        }
        if let table = pane.tablePresenter, !table.scrollView.isHidden, table.table != nil { return .available }
        return .unavailable
    }

    static func supportsRenderedFind(_ kind: PreviewKind?) -> Bool {
        switch kind?.format {
        case .markdown, .delimited: return true
        default: return false
        }
    }

    func searchRenderedText(_ query: String, completion: @escaping @MainActor (RenderedFindCount?) -> Void) {
        guard renderedFindAvailability == .available else { return completion(nil) }
        if let web = pane.webPresenter, !web.view.isHidden {
            web.searchRenderedText(query, completion: completion)
        } else if let table = pane.tablePresenter, !table.scrollView.isHidden {
            table.searchRenderedText(query, completion: completion)
        } else {
            completion(nil)
        }
    }

    func revealRenderedMatch(_ index: Int) -> String? {
        guard renderedFindAvailability == .available else { return nil }
        if let web = pane.webPresenter, !web.view.isHidden {
            web.revealRenderedMatch(index)
        } else if let table = pane.tablePresenter, !table.scrollView.isHidden {
            scrollSync.revealTableSearchMatch { table.revealRenderedMatch(index) }
            return table.renderedFindMatchLocation(index)
        }
        return nil
    }

    func clearRenderedFind() {
        pane.webPresenter?.clearRenderedFind()
        pane.tablePresenter?.clearRenderedFind()
    }

    private static var cachedStylesheet: String?
    /// The bundled stylesheet. Unbundled check processes read it from the repository instead.
    static var stylesheetURL =
        Bundle.main.url(
            forResource: PreviewStylesheet.resourceName, withExtension: PreviewStylesheet.resourceExtension)
    static var stylesheet: String {
        if let cachedStylesheet { return cachedStylesheet }
        let text = stylesheetURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        cachedStylesheet = text
        return text
    }

    /// CSS media queries also follow an appearance change while this page is already open.
    private static func markdownColours() -> String {
        func properties(_ name: NSAppearance.Name) -> String {
            guard let appearance = NSAppearance(named: name) else { return "" }
            var rules = ""
            appearance.performAsCurrentDrawingAppearance {
                for (key, colour) in [("canvas", TTEditor.editorCanvasColor), ("ink", TTEditor.editorInkColor)] {
                    guard let rgb = colour.usingColorSpace(.sRGB) else { continue }
                    let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                    let hex = channels.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
                    rules += "--editor-\(key):#\(hex);"
                }
            }
            return ":root{\(rules)}"
        }
        return properties(.aqua) + "@media(prefers-color-scheme:dark){" + properties(.darkAqua) + "}"
    }

    init(pane: PreviewPane, tab: Tab) {
        self.pane = pane
        self.tab = tab
        scrollSync = PreviewScrollSync(
            pane: pane, editors: tab.syncEditors,
            isEligible: {
                tab.isLive() && PreviewScrollSync.follows(tab.kind()) && !tab.syncEditors().isEmpty
            }, isOn: tab.wantsScrollSync)
        scrollSync.isPreviewCurrent = { [weak self] in self?.isCurrent ?? false }
        pane.onContentLost = { [weak self] in self?.contentWasLost() }
        pane.onRenderedFindAvailabilityChanged = { [weak self] in self?.onRenderedFindContentChanged?() }
    }

    /// The web content process ended. Render again once; a second loss for the same text ends
    /// the attempts with a sentence, so a page that stops the process cannot do so in a loop.
    private func contentWasLost() {
        guard tab.isLive(), let editor = tab.editor(), let kind = tab.kind() else {
            shown = nil
            return
        }
        let revision = editor.revision
        // Only losses close together count: a page that stops the process does so as it loads,
        // while an unrelated loss long after a good render deserves a fresh attempt.
        let now = ProcessInfo.processInfo.systemUptime
        let repeated = contentLosses.map { $0.revision == revision && now - $0.at < Self.contentLossWindow } ?? false
        let count = (repeated ? contentLosses?.count ?? 0 : 0) + 1
        contentLosses = (revision, count, now)
        guard count >= Self.contentLossLimit else {
            shown = nil
            refresh(after: 0)
            return
        }
        cancelWork()
        // Recorded as showing this revision, so nothing renders until the text changes.
        apply(.message(PreviewMessages.stoppedRepeatedly), revision, kind, tab.documentURL())
    }

    // MARK: Triggers

    /// The document's text or state may have changed ("look again").
    func documentStateChanged() {
        // The pane in use or the clone split may be what changed.
        scrollSync.refresh()
        pane.webPresenter?.updateTaskAvailability()
        guard tab.isLive(), !isCurrent, let editor = tab.editor() else { return }
        // A caret move or another notification for text that is already on its way changes nothing.
        if !isIdle, requestedRevision == editor.revision { return }
        refresh(after: debounceInterval(editor.byteLength))
    }

    /// The tab was shown or hidden, or changed between Source, Preview and Both, or its
    /// document's kind or location changed.
    func tabStateChanged() {
        // A tab that is hidden, or shows Preview alone, follows nothing.
        scrollSync.refresh()
        pane.webPresenter?.updateTaskAvailability()
        guard tab.isLive() else {
            cancelWork()
            return
        }
        pane.setDocumentName(tab.documentName())
        readerPreferencesChanged()
        if !isCurrent, isIdle { refresh(after: 0) }
    }

    func readerPreferencesChanged() {
        guard tab.isLive(), tab.kind()?.format == .markdown else { return }
        pane.webPresenter?.setReaderPreferences(tab.readerPreferences())
    }

    func editorThemeChanged() {
        guard tab.kind()?.format == .markdown else { return }
        shown = nil
        cancelWork()
        if tab.isLive() { refresh(after: 0) }
    }

    /// Stops everything and releases the pane's presenters. The coordinator is not used again.
    func invalidate() {
        cancelWork()
        clearRenderedFind()
        scrollSync.stop()
        pane.tearDown()
    }

    private func cancelWork() {
        generation += 1
        debounce?.cancel()
        debounce = nil
        render?.work.cancel()
        render?.delivery.cancel()
        render = nil
    }

    // MARK: Pipeline

    private func refresh(after delay: TimeInterval) {
        cancelWork()
        requestedRevision = tab.editor()?.revision
        let requested = generation
        debounce = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self, !Task.isCancelled, self.generation == requested else { return }
            self.debounce = nil
            self.startRender()
        }
        onRenderedFindContentChanged?()
    }

    private func startRender() {
        guard tab.isLive(), let editor = tab.editor(), let kind = tab.kind() else { return }
        let revision = editor.revision
        let documentURL = tab.documentURL()
        let limit = PreviewLimits.standard.maxSourceBytes
        guard editor.byteLength <= limit else {
            // Too large: say so without copying or reading the text.
            apply(.message(PreviewLimit.sourceTooLarge(maxBytes: limit).message), revision, kind, documentURL)
            return
        }
        let request = PreviewRequest(
            kind: kind, source: editor.utf8Data, revision: revision, title: tab.documentName(),
            stylesheet: kind.format == .markdown ? Self.stylesheet + Self.markdownColours() : Self.stylesheet)
        let renderer = self.renderer
        let requested = generation
        renderCount += 1
        let previousWidth: Int?
        if let outline = pane.outlinePresenter {
            previousWidth = outline.expandedRootWidth
        } else {
            previousWidth = 0
        }
        let work = Task.detached(priority: .userInitiated) { () -> RenderResult? in
            guard let content = renderer(request), !Task.isCancelled else { return nil }
            guard case .tree(let tree, _, _) = content, let previousWidth else { return (content, nil) }
            let rows = PreparedJSONRows(tree, previousWidth: previousWidth)
            guard !Task.isCancelled else { return nil }
            return (content, rows)
        }
        let delivery = Task { [weak self] in
            let result = await work.value
            guard let self, self.generation == requested else { return }
            self.render = nil
            // Drop a result for text, a kind, a location or a tab state that is no longer the
            // current one. The location decides which local files a page may load, so a page
            // rendered before Save As must not be shown with the folder it had then.
            guard let result, self.tab.isLive(), let editor = self.tab.editor(), EditorLifetime.isOpen(editor),
                editor.revision == revision, self.tab.kind() == kind, self.tab.documentURL() == documentURL
            else {
                if self.tab.isLive(), !self.isCurrent { self.refresh(after: 0) }
                return
            }
            self.apply(result.content, revision, kind, documentURL, preparedRows: result.rows)
        }
        render = (work, delivery)
    }

    private func apply(
        _ content: PreviewContent, _ revision: UInt, _ kind: PreviewKind, _ documentURL: URL?,
        preparedRows: PreparedJSONRows? = nil
    ) {
        let started = ProcessInfo.processInfo.systemUptime
        // Recorded first: showing content can move the keyboard focus, which comes back here
        // through the tab's visibility check, and must find the preview already current.
        shown = (revision, kind, documentURL)
        pane.setDocumentName(tab.documentName())
        scrollSync.contentWillChange()
        pane.show(
            content, documentURL: documentURL, readerPreferences: tab.readerPreferences(), preparedRows: preparedRows)
        if let headingToReveal {
            pane.webPresenter?.requestedHeadingLine = headingToReveal.revision == revision ? headingToReveal.line : nil
            self.headingToReveal = nil
        }
        // Another presenter may be showing now: a table where there was a sentence.
        scrollSync.refresh()
        appliedCount += 1
        lastApplySeconds = ProcessInfo.processInfo.systemUptime - started
        onRenderedFindContentChanged?()
    }
}
