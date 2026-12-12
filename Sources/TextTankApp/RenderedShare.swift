// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import PDFKit
import TextTankCore
import WebKit

/// DS-42, DS-70, DS-97. Show only final generated output. Never load the source URL or
/// give the review a base URL, an editor, persistent website data or a script bridge.
@MainActor final class OutputReview: NSObject, WKNavigationDelegate, PDFViewDelegate, NSWindowDelegate {
    let panel = ToolPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 460), styleMask: [.titled, .resizable])
    let proceed: NSButton
    private let caption: NSTextField
    private var initialLoad: WKNavigation?
    private var failed = false

    init(
        title: String, detail: String, action: String, content: NSView, controls: [NSView]? = nil,
        inventory: String? = nil
    ) {
        proceed = NSButton(title: action, target: nil, action: nil)
        caption = NSTextField(wrappingLabelWithString: detail)
        super.init()
        panel.title = title
        panel.delegate = self
        panel.isRestorable = false
        panel.contentMinSize = NSSize(width: 460, height: 340)
        let cancel = NSButton(
            title: Strings.text("form.cancel", "Cancel"), target: self, action: #selector(cancelReview))
        cancel.keyEquivalent = "\u{1b}"
        proceed.identifier = NSUserInterfaceItemIdentifier("output.proceed")
        proceed.setAccessibilityLabel(action)
        proceed.target = self
        proceed.action = #selector(acceptReview)
        proceed.keyEquivalent = "\r"
        let buttons = NSStackView(views: [NSView(), cancel, proceed])
        var rows = [caption, content]
        var order = controls ?? [content]
        var inventoryView: NSScrollView?
        if let inventory {
            let list = NSTextView.scrollableTextView()
            if let text = list.documentView as? NSTextView {
                text.isEditable = false
                text.isRichText = false
                text.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
                text.string = inventory
                text.setAccessibilityLabel(Strings.text("portable.inventory", "Included and omitted resources"))
                text.identifier = NSUserInterfaceItemIdentifier("portable.inventory")
                text.textContainerInset = NSSize(width: 4, height: 4)
                order.append(text)
            }
            list.borderType = .bezelBorder
            rows.append(list)
            list.heightAnchor.constraint(equalToConstant: 84).isActive = true
            inventoryView = list
        }
        rows.append(buttons)
        let stack = NSStackView(views: rows)
        inventoryView?.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        let root = panel.contentView!
        root.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            caption.widthAnchor.constraint(equalTo: stack.widthAnchor),
            content.widthAnchor.constraint(equalTo: stack.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        content.setAccessibilityLabel(title)
        FormPanel.cycleTab(in: panel, through: order + [cancel, proceed], includeDescendants: true)
        panel.initialFirstResponder = order.first
        // Read-only content can consume Return. Keep the focused Cancel button
        // authoritative and never accept while the page is unavailable.
        panel.localKeyEquivalent = { [weak self, weak cancel] event in
            guard let self, let cancel, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            else { return false }
            switch event.keyCode {
            case 53: cancel.performClick(nil)
            case 36, 76:
                let button = self.panel.firstResponder === cancel ? cancel : self.proceed
                if button.isEnabled { button.performClick(nil) }
            default: return false
            }
            return true
        }
    }

    convenience init(title: String, detail: String, action: String, html: Data, inventory: String? = nil) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // WebKit may preconnect before a delegate can cancel a navigation. Intercept
        // link activation in the isolated client world, including auxiliary clicks.
        let inert = """
            for (const name of ['click', 'auxclick']) {
              document.addEventListener(name, event => {
                if (event.target.closest?.('a')) event.preventDefault();
              }, true);
            }
            """
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: inert, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        let web = PreviewWebView(frame: .zero, configuration: configuration)
        self.init(title: title, detail: detail, action: action, content: web, inventory: inventory)
        proceed.isEnabled = false
        web.navigationDelegate = self
        web.allowsLinkPreview = false
        initialLoad = web.load(
            html, mimeType: "text/html", characterEncodingName: "utf-8", baseURL: URL(string: "about:blank")!)
        if initialLoad == nil { unavailable() }
    }

    convenience init?(title: String, detail: String, action: String, pdf: Data) {
        guard let document = PDFDocument(data: pdf), document.pageCount > 0 else { return nil }
        let view = PDFView()
        self.init(title: title, detail: detail, action: action, content: view)
        view.delegate = self
        view.document = document
        view.autoScales = true
    }

    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        // Keep external links inactive during review.
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let opening =
            navigationAction.navigationType == .other && navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.request.url?.absoluteString == "about:blank" && initialLoad != nil
        decisionHandler(opening ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let initialLoad, navigation === initialLoad, !failed else { return }
        self.initialLoad = nil
        proceed.isEnabled = true
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { unavailable() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        unavailable()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { unavailable() }
    private func unavailable() {
        failed = true
        proceed.isEnabled = false
        caption.stringValue = Strings.text("output.review.failed", "Couldn’t display the result. Cancel and try again.")
        Announce.say(caption.stringValue)
    }

    func present(in parent: NSWindow, completion: @escaping (Bool) -> Void) {
        guard parent.attachedSheet == nil else { return completion(false) }
        parent.beginSheet(panel) { [self] response in
            panel.orderOut(nil)
            completion(response == .OK && proceed.isEnabled && !failed)
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelReview()
        return false
    }
    @objc func cancelReview() { panel.sheetParent?.endSheet(panel, returnCode: .cancel) }
    @objc func acceptReview() {
        guard proceed.isEnabled else { return }
        panel.sheetParent?.endSheet(panel, returnCode: .OK)
    }
}

extension EditorWindowController {
    var currentMarkdownPage: Bool {
        guard previewKind?.format == .markdown, viewMode != .source, let coordinator = previewCoordinator,
            coordinator.isCurrent, let presenter = coordinator.pane.webPresenter
        else { return false }
        return !presenter.view.isHidden && presenter.settledScrollMap != nil
    }

    var canSharePreviewPDF: Bool {
        guard let source = document as? TextDocument else { return false }
        return canShareDocument && source.printSession == nil && currentMarkdownPage
            && source.editor.byteLength <= PreviewLimits.standard.maxSourceBytes && hostWindow?.attachedSheet == nil
    }

    @objc func sharePreviewPDF(_ sender: Any?) {
        guard canSharePreviewPDF, let window = hostWindow, let source = document as? TextDocument else { return }
        let session = DocumentPrintSession(document: source, tab: self, window: window)
        source.printSession = session
        session.beginPublishing(forSharing: true)
    }

    static var chooseServiceTitle: String { Strings.text("output.share.choose", "Choose Destination…") }
    static var changedOutput: String {
        Strings.text("output.share.changed", "The document or selection changed. Review it again before sharing.")
    }
    static var failedOutput: String {
        Strings.text("output.share.failed", "Couldn’t prepare this content for sharing. Try again.")
    }

    func renderedSummary(_ source: TextDocument) -> String {
        let format =
            source.isDocumentEdited || source.fileURL == nil
            ? Strings.text("output.share.edited", "%@ includes unsaved content.")
            : Strings.text("output.share.saved", "From %@.")
        return String(format: format, source.displayName ?? Strings.text("output.untitled", "Untitled"))
    }

    func reviewPDF(
        _ data: Data, omitted: Bool, current: @escaping () -> Bool,
        send: @escaping (ShareFile) -> Void
    ) {
        guard let source = document as? TextDocument, let window = hostWindow, current() else { return }
        let summary =
            renderedSummary(source) + " "
            + Strings.text(
                "output.share.pdfInfo", "Preview.pdf includes the document title and may contain web and email links.")
        let detail =
            omitted
            ? summary + " " + Strings.text("output.share.omitted", "Some images or styles are missing.") : summary
        guard
            let review = OutputReview(
                title: Strings.text("output.share.pdfTitle", "Review PDF"), detail: detail,
                action: Self.chooseServiceTitle, pdf: data)
        else { return showTransientStatus(Self.failedOutput) }
        review.present(in: window) { [weak self] accepted in
            guard let self, accepted else { return }
            guard current(), !self.preparingShare else { return self.showTransientStatus(Self.changedOutput) }
            self.preparingShare = true
            let worker = Task.detached(priority: .userInitiated) {
                try ShareFile.prepare(.pdf(data), name: "Preview.pdf")
            }
            let status = StatusOperationCenter.shared.begin(
                Strings.text("output.share.progress", "Preparing PDF to share"), in: source.editor,
                cancelLabel: Strings.text("output.share.stop", "Cancel sharing")
            ) { worker.cancel() }
            Task {
                let result = await worker.result
                StatusOperationCenter.shared.end(status)
                self.preparingShare = false
                guard !worker.isCancelled, current(), window.attachedSheet == nil else {
                    if case .success(let file) = result { file.remove() }
                    if !worker.isCancelled { self.showTransientStatus(Self.changedOutput) }
                    return
                }
                switch result {
                case .success(let file): send(file)
                case .failure: self.showTransientStatus(Self.failedOutput)
                }
            }
        }
    }
}
