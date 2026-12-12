// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import UniformTypeIdentifiers
import WebKit

/// One File → Print request owns its preparation sheet and detached preview. The system print
/// panel still owns paper size, page ranges, printer selection and Save as PDF.
@MainActor final class DocumentPrintSession: NSObject, NSOpenSavePanelDelegate {
    enum Scope: Int, CaseIterable {
        case source, preview, selection

        var title: String {
            switch self {
            case .source: return Strings.text("print.scope.source", "Source")
            case .preview: return Strings.text("print.scope.preview", "Preview")
            case .selection: return Strings.text("print.scope.selection", "Selection")
            }
        }
    }

    private weak var document: TextDocument?
    private weak var tab: EditorWindowController?
    private weak var window: NSWindow?
    private weak var selectionEditor: TTEditor?
    private let epoch: UInt
    private let revision: UInt
    private let sourceSelection: Range<Int>?
    private let previewKind: PreviewKind?
    private let documentURL: URL?
    private let scope = NSPopUpButton()
    private let wrap = NSButton(
        checkboxWithTitle: Strings.text("print.wrap", "Wrap Long Lines"), target: nil, action: nil)
    private let numbers = NSButton(
        checkboxWithTitle: Strings.text("print.lineNumbers", "Show Line Numbers"), target: nil, action: nil)
    private var preparation: TTAlert?
    private var afterPreparation: (() -> Void)?
    private var publicationTask: Task<Void, Never>?
    private var nativePDF: NativePDF?
    private struct NativePDF: Sendable {
        let url: URL
        let markerBase: URL
        let metadata: PDFPublicationPage.Metadata
        var omittedAssets: Int
        let title: String
    }
    private var render: Task<PreviewPrintResult?, Never>?
    private var preview: PrintWebPage?

    init(document: TextDocument, tab: EditorWindowController, window: NSWindow) {
        self.document = document
        self.tab = tab
        self.window = window
        epoch = document.loadEpoch
        revision = document.editor.revision
        documentURL = document.fileURL
        previewKind = tab.previewKind
        let editor = tab.activeEditor
        let focus = window.firstResponder as? NSView
        if focus?.isDescendant(of: editor) == true, tab.viewMode != .preview, tab.sourceOwnsCommandFocus,
            editor.selectionCount == 1, !editor.selectionIsRectangular,
            editor.selectionStart < editor.selectionEnd
        {
            selectionEditor = editor
        }
        sourceSelection = selectionEditor.map { $0.selectionStart..<$0.selectionEnd }
        super.init()
    }

    private var sharing = false
    private var shareEdited = false
    func beginPublishing(forSharing: Bool = false) {
        sharing = forSharing
        shareEdited = document?.isDocumentEdited == true
        open(.preview, publishing: true)
    }

    func begin() {
        guard let window, window.attachedSheet == nil else { return finish() }
        let alert = TTAlert()
        alert.messageText = Strings.text("print.options", "Print Options")
        let label = NSTextField(labelWithString: Strings.text("print.scope.label", "Content"))
        scope.setAccessibilityLabel(label.stringValue)
        scope.autoenablesItems = false
        for item in Scope.allCases {
            scope.addItem(withTitle: item.title)
            scope.lastItem?.tag = item.rawValue
            scope.lastItem?.isEnabled =
                switch item {
                case .source: true
                case .preview: previewKind != nil
                case .selection: selectionEditor != nil
                }
        }
        scope.target = self
        scope.action = #selector(changeScope)
        wrap.state = .on
        let controls = NSStackView(views: [label, scope, wrap, numbers])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        controls.frame.size = NSSize(width: 260, height: 108)
        alert.accessoryView = controls
        alert.window.initialFirstResponder = scope
        alert.addButton(withTitle: Strings.text("print.continue", "Continue"))
        alert.addButton(withTitle: Strings.text("form.cancel", "Cancel"), role: .cancel)
        alert.beginSheetModal(for: window) { [weak self] result in
            guard let self else { return }
            guard result == .alertFirstButtonReturn, let choice = Scope(rawValue: scope.selectedTag()) else {
                return finish()
            }
            open(choice)
        }
    }

    @objc private func changeScope() {
        let sourceOptions = scope.selectedTag() != Scope.preview.rawValue
        wrap.isEnabled = sourceOptions
        numbers.isEnabled = sourceOptions
    }

    private var isCurrent: Bool {
        guard let document, let tab, let window else { return false }
        return !document.isClosed && tab.isActiveTab && !tab.isRetired && tab.hostWindow === window
            && document.loadEpoch == epoch && document.editor.revision == revision && document.fileURL == documentURL
            && tab.previewKind == previewKind
            && (!sharing
                || (tab.document === document && document.isOpen && !document.isHeldForQuit
                    && tab.isPresented && tab.currentMarkdownPage
                    && document.isDocumentEdited == shareEdited && !CompareCommandScope.blocksWorkspace))
    }

    private func open(_ choice: Scope, publishing: Bool = false) {
        guard let document, isCurrent else { return stale() }
        do {
            switch choice {
            case .preview:
                try preparePreview(document, publishing: publishing)
            case .source:
                guard document.shouldBeginPrinting() else { return finish() }
                guard isCurrent else { return stale() }
                run(try sourceOperation(document, selection: nil))
            case .selection:
                guard let editor = currentSelectionEditor else { return stale() }
                if let warning = document.largePrintWarning(bytes: editor.selectionEnd - editor.selectionStart),
                    !document.confirmLargePrint(warning.message, warning.detail)
                {
                    return finish()
                }
                guard isCurrent, currentSelectionEditor === editor else { return stale() }
                run(try sourceOperation(document, selection: editor))
            }
        } catch {
            finish()
            document.presentError(error)
        }
    }

    private var currentSelectionEditor: TTEditor? {
        guard let editor = selectionEditor, let tab, tab.activeEditor === editor, EditorLifetime.isOpen(editor),
            tab.viewMode != .preview, editor.selectionCount == 1, !editor.selectionIsRectangular,
            editor.selectionStart < editor.selectionEnd, editor.selectionStart..<editor.selectionEnd == sourceSelection
        else { return nil }
        return editor
    }

    private func sourceOperation(_ document: TextDocument, selection: TTEditor?) throws -> NSPrintOperation {
        let text: String
        let firstLine: Int
        if let selection {
            let length = selection.selectionEnd - selection.selectionStart
            guard let selected = selection.selectedText(upToBytes: UInt(length)), selected.utf8.count == length else {
                throw EditorCaptureError.invalidUTF8
            }
            text = selected
            firstLine = selection.historyLine(at: selection.selectionStart)
        } else {
            text = try document.capturedPrintSource()
            firstLine = 1
        }
        if wrap.state != .on {
            var bytesOnLine = 0
            for byte in text.utf8 {
                bytesOnLine = byte == 10 || byte == 13 ? 0 : bytesOnLine + 1
                if bytesOnLine > 16_384 {
                    throw PrintPreparationError.message(
                        Strings.text(
                            "print.unwrappedTooWide",
                            "This line is too wide to print without wrapping. Turn on Wrap Long Lines and try again."))
                }
            }
        }
        return document.sourcePrintOperation(
            text: numbers.state == .on ? Self.numbered(text, startingAt: firstLine) : text,
            wraps: wrap.state == .on)
    }

    /// Number physical Source lines without interpreting other Unicode separators as line endings.
    static func numbered(_ text: String, startingAt first: Int) -> String {
        var output = ""
        var line = first
        var start = text.startIndex
        for index in text.indices where text[index] == "\r" || text[index] == "\n" || text[index] == "\r\n" {
            let end = text.index(after: index)
            output += "\(line)  \(text[start..<end])"
            start = end
            line += 1
        }
        if start < text.endIndex { output += "\(line)  \(text[start...])" }
        return output
    }

    private func preparePreview(_ document: TextDocument, publishing: Bool) throws {
        guard let kind = previewKind, let window else { return stale() }
        let limit = PreviewLimits.standard.maxSourceBytes
        guard document.editor.byteLength <= limit else {
            throw PrintPreparationError.message(PreviewLimit.sourceTooLarge(maxBytes: limit).message)
        }
        guard let source = document.editor.checkedUTF8Data else { throw EditorCaptureError.invalidUTF8 }
        let request = PreviewRequest(
            kind: kind, source: source, revision: revision, title: document.displayName,
            stylesheet: PreviewCoordinator.stylesheet)
        beginPreparation(
            in: window,
            title: publishing
                ? Strings.text("pdf.publish.preparing", "Preparing PDF")
                : Strings.text("print.preparing", "Preparing Preview for Printing"))
        let work = Task.detached(priority: .userInitiated) {
            PreviewPrintResult.make(request)
        }
        render = work
        Task { [weak self] in
            guard let result = await work.value, let self, render != nil else { return }
            render = nil
            guard isCurrent else { return stale() }
            switch result {
            case .message(let message): fail(message)
            case .page(let page):
                preview = PrintWebPage(page: page, documentURL: documentURL)
                preview?.load { [weak self] ready in
                    guard let self, preview != nil else { return }
                    guard isCurrent else { return stale() }
                    guard ready, let preview, let document = self.document else {
                        return fail(
                            Strings.text("print.prepareFailed", "The Preview could not be prepared for printing."))
                    }
                    if publishing {
                        preparePDF(preview: preview, document: document)
                    } else if let operation = preview.printOperation(with: document.printInfo) {
                        operation.jobTitle = document.displayName
                        endPreparation { [weak self] in self?.showPrintOperation(operation) }
                    } else {
                        fail(Strings.text("print.prepareFailed", "The Preview could not be prepared for printing."))
                    }
                }
            }
        }
    }

    private func showPrintOperation(_ operation: NSPrintOperation) {
        guard let window, isCurrent else { return stale() }
        guard let preview, preview.omittedLocalAssets > 0 else { return run(operation) }
        let alert = TTAlert()
        alert.messageText = Strings.text("print.omissions", "Some Local Assets Could Not Be Loaded")
        alert.informativeText = Strings.text(
            "print.omissionsDetail", "The printed pages omit the unavailable images or stylesheets.")
        alert.addButton(withTitle: Strings.text("print.continue", "Continue"))
        alert.addButton(withTitle: Strings.text("form.cancel", "Cancel"), role: .cancel)
        alert.beginSheetModal(for: window) { [weak self] result in
            guard let self else { return }
            guard result == .alertFirstButtonReturn else { return finish() }
            guard isCurrent else { return stale() }
            run(operation)
        }
    }

    private func preparePDF(preview: PrintWebPage, document: TextDocument) {
        guard let view = preview.webView, let info = document.printInfo.copy() as? NSPrintInfo,
            let markerBase = URL(string: "https://texttank-print.invalid/" + UUID().uuidString.lowercased())
        else { return fail(Strings.text("pdf.publish.invalidPrint", "The printed pages could not be read as a PDF.")) }
        let title = document.displayName ?? Strings.text("pdf.publish.title", "Publish PDF")
        info.jobDisposition = .save
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 1
        info.dictionary()[NSPrintInfo.AttributeKey.lastPage] = NavigablePDF.maximumPages + 1
        info.dictionary()[NSPrintInfo.AttributeKey.allPages] = false
        publicationTask = Task { [weak self] in
            do {
                let metadata = try await PDFPublicationPage.prepare(view, markerBase: markerBase, printInfo: info)
                try Task.checkCancellation()
                guard let self else { return }
                guard isCurrent else { return stale() }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "TextTank-Publish-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let url = folder.appendingPathComponent("Printed.pdf")
                nativePDF = NativePDF(
                    url: url, markerBase: markerBase, metadata: metadata,
                    omittedAssets: max(metadata.missingImages, preview.omittedLocalAssets), title: title)
                info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
                guard let operation = preview.printOperation(with: info) else {
                    return fail(
                        Strings.text("pdf.publish.invalidPrint", "The printed pages could not be read as a PDF."))
                }
                operation.jobTitle = title
                operation.showsPrintPanel = false
                endPreparation { [weak self] in self?.run(operation) }
            } catch is CancellationError {
                return
            } catch {
                self?.fail(error.localizedDescription)
            }
        }
    }

    private func finishPDF(_ job: NativePDF, window: NSWindow) {
        beginPreparation(in: window, title: Strings.text("pdf.publish.preparing", "Preparing PDF"))
        let worker = Task.detached(priority: .userInitiated) {
            let input = try PrivateFileStore.read(job.url, maximumBytes: NavigablePDF.maximumInputBytes)
            return try NavigablePDF.publish(
                input, headings: job.metadata.headings, markerBase: job.markerBase, title: job.title)
        }
        publicationTask = Task { [weak self] in
            do {
                let data = try await withTaskCancellationHandler(
                    operation: { try await worker.value },
                    onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard let self else { return }
                guard isCurrent else { return stale() }
                endPreparation { [weak self] in
                    guard let self, let tab = self.tab else { return }
                    guard self.sharing else { return self.choosePDFDestination(job, data: data) }
                    guard self.isCurrent else { return self.stale() }
                    self.finish()
                    tab.reviewPDF(
                        data, omitted: job.omittedAssets > 0,
                        current: {
                            self.isCurrent && self.document?.printSession == nil
                        }
                    ) { [weak tab] file in
                        guard let tab else { return file.remove() }
                        ShareSession(item: file.url, temporaryFile: file, tab: tab).present(in: tab.presentationRoot)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                self?.fail(error.localizedDescription)
            }
        }
    }

    private func choosePDFDestination(_ job: NativePDF, data: Data) {
        guard let window, isCurrent else { return stale() }
        let panel = NSSavePanel()
        panel.delegate = self
        panel.title = Strings.text("pdf.publish.title", "Publish PDF")
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = (job.title as NSString).deletingPathExtension + ".pdf"
        if let documentURL { panel.directoryURL = documentURL.deletingLastPathComponent() }
        panel.message = pdfDestinationMessage(
            Strings.text("pdf.publish.newFilename", "Choose a new filename for this PDF."))
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self else { return }
            guard response == .OK, let url = panel?.url else { return finish() }
            writePDF(job, data: data, to: url)
        }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let panel = sender as? NSSavePanel, let directory = panel.directoryURL else { return filename }
        let pdfName = (filename as NSString).pathExtension.lowercased() == "pdf" ? filename : filename + ".pdf"
        var entry = stat()
        guard lstat(directory.appendingPathComponent(pdfName).path, &entry) == 0 else { return filename }
        // This callback runs before AppKit can offer Replace. The final write still checks for races.
        panel.message = pdfDestinationMessage(
            Strings.text("pdf.publish.destinationChanged", "Choose a new PDF filename. Existing files are kept."))
        return nil
    }

    private func pdfDestinationMessage(_ instruction: String) -> String {
        guard nativePDF?.omittedAssets ?? 0 > 0 else { return instruction }
        return instruction + " "
            + Strings.text(
                "pdf.publish.omissions", "Some images or stylesheets could not be loaded. The PDF omits those assets.")
    }

    private func writePDF(_ job: NativePDF, data: Data, to url: URL) {
        guard let window, isCurrent else { return stale() }
        do {
            let directory = try PrivateFileStore.captureMissingOutputDirectory(for: url)
            beginPreparation(in: window, title: Strings.text("pdf.publish.writing", "Saving PDF"))
            let worker = Task.detached(priority: .userInitiated) {
                try PrivateFileStore.prepareOutput(
                    data, to: url, expectedTarget: .missing, expectedDirectory: directory,
                    isCancelled: { Task.isCancelled })
            }
            publicationTask = Task { [weak self] in
                do {
                    let staged = try await withTaskCancellationHandler(
                        operation: { try await worker.value },
                        onCancel: { worker.cancel() })
                    try Task.checkCancellation()
                    guard let self else { return }
                    guard isCurrent else { return stale() }
                    try staged.commit(requireMissing: true)
                    finish()
                    tab?.showTransientStatus(Strings.text("pdf.publish.saved", "PDF published."))
                } catch is CancellationError {
                    return
                } catch {
                    self?.fail(error.localizedDescription)
                }
            }
        } catch {
            let alert = TTAlert()
            alert.messageText = Strings.text(
                "pdf.publish.destinationChanged", "Choose a new PDF filename. Existing files are kept.")
            alert.addButton(withTitle: Strings.text("pdf.publish.chooseAgain", "Choose Another Name"))
            alert.addButton(withTitle: Strings.text("form.cancel", "Cancel"), role: .cancel)
            alert.beginSheetModal(for: window) { [weak self] result in
                guard let self else { return }
                if result == .alertFirstButtonReturn { choosePDFDestination(job, data: data) } else { finish() }
            }
        }
    }

    private func run(_ operation: NSPrintOperation) {
        guard let window, window.attachedSheet == nil else { return finish() }
        operation.runModal(
            for: window, delegate: self, didRun: #selector(didPrint(_:success:context:)), contextInfo: nil)
    }

    @objc private func didPrint(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        guard success, var nativePDF, let window else { return finish() }
        guard isCurrent else { return stale() }
        nativePDF.omittedAssets = max(nativePDF.omittedAssets, preview?.omittedLocalAssets ?? 0)
        self.nativePDF = nativePDF
        finishPDF(nativePDF, window: window)
    }

    private func stale() {
        finish()
        tab?.showTransientStatus(
            sharing
                ? EditorWindowController.changedOutput
                : Strings.text("print.changed", "The document or selection changed. Choose Print again."))
    }

    private func fail(_ message: String) {
        finish()
        document?.presentError(PrintPreparationError.message(message))
    }

    private func beginPreparation(in window: NSWindow, title: String) {
        let alert = TTAlert()
        alert.messageText = title
        alert.addButton(withTitle: Strings.text("form.cancel", "Cancel"), role: .cancel)
        preparation = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] _ in
            guard let self, preparation === alert else { return }
            preparation = nil
            let continuation = afterPreparation
            afterPreparation = nil
            if let continuation { continuation() } else { finish() }
        }
    }

    private func endPreparation(_ continuation: @escaping () -> Void) {
        guard let alert = preparation, let parent = alert.window.sheetParent else { return finish() }
        afterPreparation = continuation
        parent.endSheet(alert.window)
    }

    private func finish() {
        render?.cancel()
        render = nil
        publicationTask?.cancel()
        publicationTask = nil
        preview?.cancel()
        preview = nil
        if let nativePDF { try? FileManager.default.removeItem(at: nativePDF.url.deletingLastPathComponent()) }
        nativePDF = nil
        afterPreparation = nil
        let alert = preparation
        preparation = nil
        if let alert, let parent = alert.window.sheetParent { parent.endSheet(alert.window) }
        document?.printSession = nil
    }
}

/// AppKit queries the view again after changes in the system print panel. Measure at the current
/// paper width instead of scaling a line layout made for the previous paper.
@MainActor final class SourcePrintView: NSTextView {
    private let wraps: Bool
    private let printTextStorage: NSTextStorage
    private var layoutWidth: CGFloat = 0

    init(text: String, wraps: Bool, settings: NSPrintInfo) {
        self.wraps = wraps
        // The designated initializer needs a complete TextKit stack for a detached subclass.
        // Retain the storage for the life of the print view.
        printTextStorage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer()
        layout.addTextContainer(container)
        printTextStorage.addLayoutManager(layout)
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 100), textContainer: container)
        isRichText = false
        isEditable = false
        font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        textColor = .black
        backgroundColor = .white
        textContainerInset = .zero
        isHorizontallyResizable = false
        isVerticallyResizable = true
        textContainer?.widthTracksTextView = false
        string = text
        layOut(for: settings)
    }

    required init?(coder: NSCoder) { nil }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        if let info = NSPrintOperation.current?.printInfo { layOut(for: info) }
        return super.knowsPageRange(range)
    }

    func layOut(for info: NSPrintInfo) {
        guard let container = textContainer, let layout = layoutManager else { return }
        let scale = info.scalingFactor > 0 ? info.scalingFactor : 1
        let margins = NSRect(
            x: info.leftMargin, y: info.bottomMargin, width: info.paperSize.width - info.leftMargin - info.rightMargin,
            height: info.paperSize.height - info.topMargin - info.bottomMargin)
        let imageable = info.imageablePageBounds
        let width = max(72, (imageable.isEmpty ? margins : margins.intersection(imageable)).width / scale)
        guard width != layoutWidth else { return }
        layoutWidth = width
        container.containerSize = NSSize(
            width: wraps ? width : CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        setFrameSize(NSSize(width: wraps ? width : max(width, ceil(used.width)), height: max(1, ceil(used.height))))
    }
}

enum PrintPreparationError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}
