// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    fileprivate var readingSourceAvailable: Bool {
        guard !isRetired, !statusClosed, isActiveTab, isPresented, !host.isMutatingGroups,
            viewMode != .preview, !CompareCommandScope.blocksWorkspace,
            let doc = document as? TextDocument, doc.isOpen, !doc.isHeldForQuit, !doc.hasPendingRelocation,
            EditorLifetime.isOpen(activeEditor)
        else { return false }
        return activeEditor.selectionCount == 1 && !activeEditor.selectionIsRectangular
            && activeEditor.byteLength <= ReadingStatistics.maximumBytes
    }

    var canShowReadingStatistics: Bool {
        readingSourceAvailable && sourceOwnsCommandFocus && !previewHasFocus
            && (hostWindow?.firstResponder as? NSView)?.isDescendant(of: activeEditor) == true
    }

    @objc func showReadingStatistics(_ sender: Any?) {
        guard canShowReadingStatistics, let window = hostWindow, let doc = document as? TextDocument else { return }
        let editor = activeEditor
        guard let bytes = editor.checkedUTF8Data, bytes.count == editor.byteLength else {
            showTransientStatus(Strings.text("reading.failed", "Couldn’t read this document. Try again."))
            return
        }
        let epoch = doc.loadEpoch, revision = editor.revision
        let anchor = editor.selectionAnchor, caret = editor.selectionCaret
        let markdown = previewKind == .markdown
        let review = ReadingStatisticsSheet(
            bytes: bytes, range: editor.selectionStart..<editor.selectionEnd, markdown: markdown
        ) { [weak self, weak doc, weak editor] in
            guard let self, let doc, let editor else { return false }
            return self.readingSourceAvailable && self.document === doc && self.activeEditor === editor
                && doc.loadEpoch == epoch && editor.revision == revision
                && editor.selectionAnchor == anchor && editor.selectionCaret == caret
                && (self.previewKind == .markdown) == markdown
        }
        review.begin(in: window)
    }
}

/// All choices apply only to this snapshot. Changing scope never moves the source selection.
@MainActor final class ReadingStatisticsSheet: NSObject, NSWindowDelegate {
    private let sheet = ToolPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 300), styleMask: [.titled])
    private let scope = NSSegmentedControl(
        labels: [Strings.text("reading.selection", "Selection"), Strings.text("reading.document", "Document")],
        trackingMode: .selectOne, target: nil, action: nil)
    private let code = NSButton(
        checkboxWithTitle: Strings.text("reading.code", "Exclude code blocks"), target: nil, action: nil)
    private let markup = NSButton(
        checkboxWithTitle: Strings.text("reading.markup", "Exclude Markdown syntax and link destinations"), target: nil,
        action: nil)
    private let frontMatter = NSButton(
        checkboxWithTitle: Strings.text("reading.frontMatter", "Exclude front matter"), target: nil, action: nil)
    private let result = AnnouncingLabel(wrappingLabelWithString: "")
    private let bytes: Data
    private let range: Range<Int>
    private let markdown: Bool
    private let current: () -> Bool
    private var task: Task<Void, Never>?

    init(bytes: Data, range: Range<Int>, markdown: Bool, current: @escaping () -> Bool) {
        self.bytes = bytes
        self.range = range
        self.markdown = markdown
        self.current = current
        super.init()
    }

    func begin(in window: NSWindow) {
        sheet.delegate = self
        sheet.title = Strings.text("reading.title", "Reading Statistics")
        sheet.isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: sheet.title)
        title.font = .preferredFont(forTextStyle: .headline)
        scope.identifier = .init("reading.scope")
        scope.setAccessibilityLabel(Strings.text("reading.scope", "Text to count"))
        scope.setEnabled(!range.isEmpty, forSegment: 0)
        scope.selectedSegment = range.isEmpty ? 1 : 0
        scope.target = self
        scope.action = #selector(refresh)
        let header = NSStackView(views: [title, NSView(), scope])
        header.orientation = .horizontal
        result.identifier = .init("reading.result")
        result.font = .preferredFont(forTextStyle: .title3)
        result.maximumNumberOfLines = 0
        let speed = NSTextField(labelWithString: Strings.text("reading.speed", "Estimated at 200 words per minute."))
        speed.textColor = .secondaryLabelColor
        let close = NSButton(title: Strings.text("reading.close", "Close"), target: self, action: #selector(end))
        close.identifier = .init("reading.close")
        close.setAccessibilityLabel(close.title)
        close.keyEquivalent = "\u{1b}"
        let footer = NSStackView(views: [NSView(), close])
        footer.orientation = .horizontal
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for view in [header, result, speed] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(18, after: header)
        stack.setCustomSpacing(16, after: speed)
        if markdown {
            code.identifier = .init("reading.code")
            markup.identifier = .init("reading.markup")
            frontMatter.identifier = .init("reading.frontMatter")
            for option in [code, markup, frontMatter] {
                option.state = .on
                option.target = self
                option.action = #selector(refresh)
                option.setAccessibilityLabel(option.title)
                stack.addArrangedSubview(option)
            }
        }
        stack.addArrangedSubview(footer)
        guard let content = sheet.contentView else { return }
        content.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            result.widthAnchor.constraint(equalTo: stack.widthAnchor),
            result.heightAnchor.constraint(greaterThanOrEqualToConstant: 39),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            close.widthAnchor.constraint(greaterThanOrEqualToConstant: 82)
        ])
        sheet.contentMinSize = content.fittingSize
        sheet.setContentSize(sheet.contentMinSize)
        let controls: [NSView] = markdown ? [scope, code, markup, frontMatter, close] : [scope, close]
        FormPanel.cycleTab(in: sheet, through: controls)
        let previous = window.firstResponder as? NSView
        window.beginSheet(sheet) { [self, weak window, weak previous] _ in
            task?.cancel()
            if let window, let previous, previous.window === window, window.attachedSheet == nil {
                window.makeFirstResponder(previous)
            }
        }
        sheet.makeFirstResponder(scope)
        refresh()
    }

    private static func summary(_ stats: ReadingStatistics, markdown: Bool) -> String {
        let words = String(
            format: stats.words == 1
                ? Strings.text("reading.word", "%@ word") : Strings.text("reading.words", "%@ words"),
            Strings.number(stats.words))
        let time: String
        switch stats.words {
        case 1..<200: time = Strings.text("reading.short", "Under 1 min")
        default:
            time = String(format: Strings.text("reading.minutes", "%@ min"), Strings.number((stats.words + 100) / 200))
        }
        guard markdown else {
            return String(format: Strings.text("reading.prose", "%1$@ · %2$@"), words, time)
        }
        let headings = String(
            format: stats.sections == 1
                ? Strings.text("reading.heading", "%@ heading") : Strings.text("reading.headings", "%@ headings"),
            Strings.number(stats.sections))
        return String(format: Strings.text("reading.markdown", "%1$@ · %2$@ · %3$@"), words, headings, time)
    }

    @objc private func refresh() {
        task?.cancel()
        let selected = scope.selectedSegment == 0 ? range : nil
        let skipCode = code.state == .on, skipMarkup = markup.state == .on, skipMetadata = frontMatter.state == .on
        result.stringValue = Strings.text("reading.progress", "Counting…")
        let worker = Task.detached(priority: .userInitiated) { [bytes, markdown] in
            try ReadingStatistics.count(
                source: bytes, selection: selected, markdown: markdown,
                excludeCode: skipCode, excludeMarkup: skipMarkup, excludeFrontMatter: skipMetadata)
        }
        task = Task { [weak self] in
            let outcome = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, self.sheet.sheetParent != nil else { return }
            guard self.current() else {
                self.result.stringValue = Strings.text(
                    "reading.changed", "The source changed. Close this sheet and count again.")
                return
            }
            switch outcome {
            case .success(let stats): self.result.stringValue = Self.summary(stats, markdown: self.markdown)
            case .failure(let error): self.result.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func end() {
        task?.cancel()
        sheet.sheetParent?.endSheet(sheet)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        end()
        return false
    }
}
