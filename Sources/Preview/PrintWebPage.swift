// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore
import WebKit

/// A separate load with the live Preview's offline resource policy and no editor scripts.
@MainActor final class PrintWebPage: NSObject, WKNavigationDelegate {
    private let handler = PreviewSchemeHandler()
    private let address: URL
    private(set) var webView: WKWebView?
    private var renderWindow: NSWindow?
    var omittedLocalAssets: Int {
        handler.missingLocalFiles + handler.refusedLocalFiles + handler.broadFolderLocalFiles
    }
    private var navigation: WKNavigation?
    private var ready: ((Bool) -> Void)?
    private var timeout: Task<Void, Never>?
    private var loadingFirstPage = true

    init(page: PreviewPage, documentURL: URL?) {
        address = URL(string: "\(PreviewScheme.name)://preview\(page.pagePath)")!
        super.init()
        handler.site = .init(page: page, resolver: PreviewResourceResolver(documentURL: documentURL))
    }

    func load(ready: @escaping (Bool) -> Void) {
        self.ready = ready
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.settle(false)
        }
        PreviewContentRules.shared.whenSettled { [weak self] in
            guard let self, self.ready != nil else { return }
            guard case .ready(let rules) = PreviewContentRules.shared.state else { return settle(false) }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.userContentController.add(rules)
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: Self.paperDefaults, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                    in: .defaultClient))
            configuration.setURLSchemeHandler(handler, forURLScheme: PreviewScheme.name)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 612, height: 792), configuration: configuration)
            view.appearance = NSAppearance(named: .aqua)
            view.navigationDelegate = self
            view.allowsLinkPreview = false
            let container = NSWindow(
                contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            container.contentView = view
            renderWindow = container
            webView = view
            navigation = view.load(URLRequest(url: address))
        }
    }

    func printOperation(with info: NSPrintInfo) -> NSPrintOperation? {
        guard let webView, let settings = info.copy() as? NSPrintInfo else { return nil }
        let operation = webView.printOperation(with: settings)
        // WebKit needs to finish page computation on the main run loop during printing.
        operation.canSpawnSeparateThread = true
        operation.showsProgressPanel = true
        return operation
    }

    func cancel() {
        settle(false, notify: false)
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        renderWindow?.contentView = nil
        renderWindow = nil
        handler.site = nil
    }

    private func settle(_ result: Bool, notify: Bool = true) {
        timeout?.cancel()
        timeout = nil
        let callback = ready
        ready = nil
        if notify { callback?(result) }
    }

    private static let paperDefaults = """
        const style = document.createElement('style');
        style.textContent = `
            @media print {
                :root { color-scheme: light; background: white; }
                :where(body) { background: white; color: black; overflow-wrap: anywhere; }
                :where(pre) { white-space: pre-wrap; overflow-wrap: anywhere; }
                :where(img, svg) { max-width: 100%; max-height: 7in; object-fit: contain; }
            }
        `;
        document.head.prepend(style);
        """

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = loadingFirstPage && action.targetFrame?.isMainFrame == true && action.request.url == address
        if allowed { loadingFirstPage = false }
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if self.navigation === navigation { settle(true) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if self.navigation === navigation { settle(false) }
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error
    ) {
        if self.navigation === navigation { settle(false) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { settle(false) }
}

enum PreviewPrintResult: Sendable {
    case page(PreviewPage)
    case message(String)

    static func make(_ request: PreviewRequest) -> Self? {
        guard request.source.withUnsafeBytes(FileCodec.decodeUTF8Content) != nil else {
            return .message(EditorCaptureError.invalidUTF8.localizedDescription)
        }
        var printRequest = request
        printRequest.stylesheet += css
        switch PreviewRenderer.render(printRequest, headingFragmentsByByte: headingFragments(for: request)) {
        case .message(let message): return .message(message)
        case .page(let page): return .page(page)
        case .table(let table):
            if table.isTruncated { return .message(tooLarge) }
            return generatedPage(delimitedHTML(table), request: request)
        case .tree(let tree, let error, let limit):
            if let limit { return .message(limit.message) }
            if let error { return .message(error.message) }
            return generatedPage(treeHTML(tree), request: request)
        case nil: return nil
        }
    }

    private static func headingFragments(for request: PreviewRequest) -> [Int: String] {
        switch request.kind {
        case .markdown, .untitledText: break
        default: return [:]
        }
        guard !Task.isCancelled, request.source.count <= SizePolicy.standard.functionNavigation else { return [:] }
        let progress = Progress(totalUnitCount: 1)
        let tree = TTStructureSnapshot.parse(
            grammar: "markdown", bytes: request.source, previous: nil, prefix: 0, suffix: 0, progress: progress)
        return Dictionary(
            MarkdownHeading.read(tree, bytes: request.source, progress: progress).map { ($0.byte, $0.fragment) },
            uniquingKeysWith: { first, _ in first })
    }

    private static var tooLarge: String {
        Strings.text("print.previewTooLarge", "The Preview is too large to print. Try Source or Selection.")
    }

    private static func generatedPage(_ html: String?, request: PreviewRequest) -> Self? {
        guard !Task.isCancelled else { return nil }
        guard let html else { return .message(tooLarge) }
        let wrapped = StaticHTMLPolicy.wrapFragment(
            html, title: request.title, stylesheet: css, bodyClass: "print-data")
        return .page(
            PreviewPage(
                pagePath: "/\(UUID().uuidString.lowercased())/", html: Data(wrapped.utf8),
                report: PreviewContentReport()))
    }

    private static func delimitedHTML(_ table: DelimitedTable) -> String? {
        guard table.columnCount > 0, table.rowCount > 0,
            table.rowCount <= PreviewLimits.standard.markdownMaxTableCells / table.columnCount
        else { return nil }
        // Fit readable groups of columns across the paper. Keep Source line labels in every group.
        let columnsPerGroup = 8
        let line = HTMLText.escaped(Strings.text("preview.table.lineColumn", "Line"))
        var html = ""
        for start in stride(from: 0, to: table.columnCount, by: columnsPerGroup) {
            let columns = start..<min(start + columnsPerGroup, table.columnCount)
            let headings = columns.map(PreviewTablePresenter.columnTitle)
            let rows = headings.joined(separator: "</th><th>")
            html += "<table><thead><tr><th>\(line)</th><th>\(rows)</th></tr></thead><tbody>"
            for row in 0..<table.rowCount {
                guard !Task.isCancelled else { return nil }
                html += "<tr><th>\(table.rowLines[row])</th>"
                for column in columns {
                    html += "<td>" + HTMLText.escaped(table.cell(row: row, column: column)) + "</td>"
                }
                html += "</tr>"
                if html.utf8.count > PreviewLimits.standard.maxOutputBytes { return nil }
            }
            html += "</tbody></table>"
        }
        return html
    }

    private static func treeHTML(_ tree: JSONTree) -> String? {
        guard let root = tree.root else { return nil }
        var html = "<table><tbody>"
        var pending = [(root, 0)]
        while let (index, depth) = pending.popLast() {
            guard !Task.isCancelled else { return nil }
            let node = tree.nodes[index]
            let name = tree.key(of: index) ?? (node.parent == nil ? "" : "[\(node.indexInParent)]")
            let value = tree.displayValue(of: index)
            let indent = min(depth, 16) * 10
            let level = depth > 16 ? "\(depth) · " : ""
            let kind = node.isContainer ? (node.kind == .object ? "{ } " : "[ ] ") : ""
            html += "<tr><th style=\"padding-left:\(indent + 4)pt\">\(level)\(HTMLText.escaped(name))</th>"
            html += "<td>\(kind)\(HTMLText.escaped(value))</td></tr>"
            if html.utf8.count > PreviewLimits.standard.maxOutputBytes { return nil }
            pending.append(contentsOf: tree.children(of: index).reversed().map { ($0, depth + 1) })
        }
        return html + "</tbody></table>"
    }

    private static let css = """
        @media print {
            :root { color-scheme: light; }
            body.markdown, body.print-data, body.image-preview { margin: 0; background: white; color: black; }
            body.image-preview { display: block; min-height: 0; padding: 0; }
            body.image-preview img { max-height: 7in; object-fit: contain; }
            body.markdown { max-width: none; padding: 0; font-size: 11pt; }
            .markdown img, .print-data img { max-width: 100%; max-height: 7in; object-fit: contain; }
            .markdown pre, .markdown code, .print-data td { white-space: pre-wrap; overflow-wrap: anywhere; }
            .markdown pre { max-width: 100%; overflow: visible; }
            .markdown h1, .markdown h2, .markdown h3, .markdown h4, .markdown h5, .markdown h6 {
                break-after: avoid;
            }
            .markdown table, .print-data table {
                display: table; width: 100%; table-layout: fixed; border-collapse: collapse;
            }
            .print-data table { font: 10pt system-ui; }
            .markdown :is(th, td), .print-data :is(th, td) {
                border: 1px solid #bbb; padding: 3pt; text-align: left; vertical-align: top; overflow-wrap: anywhere;
            }
            .print-data table + table { break-before: page; }
            .markdown tr, .print-data tr { break-inside: avoid; }
        }
        """
}
