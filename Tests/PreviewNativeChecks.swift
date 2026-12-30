// SPDX-License-Identifier: GPL-3.0-or-later
// Source, Preview and Both: the per-tab preview driven through the real tab adapter, coordinator,
// presenters and web view, against the signed frameworks.
//
// These checks do not depend on the window being key or on an unlocked screen. They drive
// `EditorWindowController` and the preview types directly, wait on explicit completion signals
// (coordinator idle and current, navigation settled) with bounded waits, and read the web
// view through the application's own script world.
import AppKit
import CoreText
import Darwin
import EditorBridge
import NativeSearch
@testable import TextTankCore
@testable import TextTankRuntime
import WebKit
import PDFKit

/// A mutable value shared with a completion handler or a background task.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

/// A TCP listener on 127.0.0.1 with a port chosen by the system. It counts every connection it
/// accepts and answers none, so "the preview made no network request" is an observation.
private final class LoopbackListener: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let accepted: Box<Int>

    init() throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        guard listening >= 0 else { throw CheckStop(description: "listener socket") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listening, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listening, 64) == 0 else { throw CheckStop(description: "listener bind") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listening, $0, &length) }
        }
        guard named == 0 else { throw CheckStop(description: "listener port") }
        _ = fcntl(listening, F_SETFL, O_NONBLOCK)
        let counter = Box(0)
        let reader = DispatchSource.makeReadSource(
            fileDescriptor: listening, queue: DispatchQueue(label: "preview-checks.listener"))
        reader.setEventHandler {
            while true {
                let client = accept(listening, nil, nil)
                guard client >= 0 else { break }
                counter.value += 1
                close(client)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        descriptor = listening
        source = reader
        accepted = counter
        reader.resume()
    }

    var connections: Int { accepted.value }
    var base: String { "http://127.0.0.1:\(port)" }

    /// Connects once from this process, to prove that a connection is counted.
    func connectOnce() -> Bool {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else { return false }
        defer { close(client) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }

    func stop() {
        source.cancel()
        close(descriptor)
    }
}

/// Holds a render until the check lets it go, and records what the render saw.
private final class RenderGate: @unchecked Sendable {
    let started = Box(0)
    let open = Box(false)
    let sawCancellation = Box(false)
    let ranOnMainThread = Box(false)
    let seconds = Box(0.0)

    func renderer(holding: Bool) -> @Sendable (PreviewRequest) -> PreviewContent? {
        { [self] request in
            started.value += 1
            if Thread.isMainThread { ranOnMainThread.value = true }
            while holding, !open.value, !Task.isCancelled { usleep(2_000) }
            if Task.isCancelled {
                sawCancellation.value = true
                return nil
            }
            let begin = ProcessInfo.processInfo.systemUptime
            let content = PreviewRenderer.render(request)
            seconds.value = ProcessInfo.processInfo.systemUptime - begin
            return content
        }
    }
}

/// A scheme task that records what the handler answers, so a response can be read without a
/// web view in between. Used on the main thread only.
private final class RecordingSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var response: HTTPURLResponse?
    private(set) var body = Data()
    private(set) var failure: (any Error)?
    private(set) var isDone = false

    init(_ address: String, page: String) {
        var request = URLRequest(url: URL(string: address)!)
        request.mainDocumentURL = URL(string: page)
        self.request = request
    }

    func didReceive(_ response: URLResponse) { self.response = response as? HTTPURLResponse }
    func didReceive(_ data: Data) { body.append(data) }
    func didFinish() { isDone = true }
    func didFailWithError(_ error: any Error) {
        failure = error
        isDone = true
    }
}

@MainActor private final class PreviewCheckContext {
    let isolated: IsolatedSupportDirectory
    init() throws { isolated = try IsolatedSupportDirectory("PreviewNativeProcess") }
}
@MainActor private final class PreviewCheckDelegate: NSObject, NSApplicationDelegate {
    var launched: (() -> Void)?
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ note: Notification) { launched?() }
}

@main @MainActor enum PreviewNativeChecks {
    static func main() {
        do {
            let context = try PreviewCheckContext()
            LanguageController.bundledCatalogURL = TestPaths.resources.appendingPathComponent("LanguageProfiles.json")
            PreviewCoordinator.stylesheetURL = TestPaths.resources.appendingPathComponent("Preview/preview.css")
            NativeFixtureEnvironment.install()
            let documents = TextDocumentController(), app = NSApplication.shared, delegate = PreviewCheckDelegate()
            // An accessory application takes neither the Dock nor the keyboard from the person.
            app.setActivationPolicy(.accessory)
            app.delegate = delegate
            delegate.launched = {
                let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
                    MainActor.assumeIsolated { () -> Void in
                        Checks.run("PreviewNativeChecks") {
                            defer {
                                context.isolated.restore()
                                NativeFixtureEnvironment.restore()
                            }
                            check(NSDocumentController.shared === documents, "owned document controller")
                            try run(root: context.isolated.url)
                            Checks.summary { "PASS PreviewNativeChecks: \(Checks.count) native assertions" }
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .default)
            }
            withExtendedLifetime(delegate) { app.run() }
        } catch { Checks.fail("preview native setup: \(error)", file: #filePath, line: #line) }
        Checks.finish("PreviewNativeChecks")
    }

    // MARK: Support

    private static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    @discardableResult
    private static func wait(
        _ label: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) -> Bool {
        spinUntil(timeout: timeout, label, file: file, line: line) {
            for _ in 0..<32 {
                guard let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) else {
                    break
                }
                NSApp.sendEvent(event)
            }
            return condition()
        }
    }

    /// Lets the run loop turn for a fixed time, for "nothing more happens" observations.
    private static func settle(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private static func write(_ text: String, _ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// Opens a saved document in a new tab of the workspace window.
    private static func open(_ url: URL) throws -> (TextDocument, EditorWindowController) {
        let text = try String(contentsOf: url, encoding: .utf8)
        let document = TextDocument()
        document.fileURL = url
        document.fileType = TextDocument.plainTextType
        NSDocumentController.shared.addDocument(document)
        try document.read(from: Data(text.utf8), ofType: TextDocument.plainTextType)
        document.makeWindowControllers()
        document.showWindows()
        let controller = try requireValue(document.presentation, "fixture: tab adapter for \(url.lastPathComponent)")
        return (document, controller)
    }

    private static func open(_ name: String, _ text: String, in folder: URL) throws -> (
        TextDocument, EditorWindowController
    ) {
        try open(write(text, name, in: folder))
    }

    /// Waits until the tab's preview shows the document as it is now and nothing is in flight.
    @discardableResult
    private static func waitCurrent(
        _ controller: EditorWindowController, _ label: String, timeout: TimeInterval = 30,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Bool {
        wait("preview current: \(label)", timeout: timeout, file: file, line: line) {
            guard let coordinator = controller.previewCoordinator else { return false }
            return coordinator.isIdle && coordinator.isCurrent && (coordinator.pane.webPresenter?.isSettled ?? true)
        }
    }

    /// Runs the application's own script in the web view and returns its value.
    static func script(_ web: WKWebView?, _ source: String) -> Any? {
        guard let web else { return nil }
        let done = Box(false), value = Box<Any?>(nil)
        web.evaluateJavaScript(source, in: nil, in: .defaultClient) { result in
            if case .success(let got) = result { value.value = got }
            done.value = true
        }
        wait("script result") { done.value }
        return value.value
    }

    private static func pageText(_ controller: EditorWindowController) -> String {
        script(controller.previewCoordinator?.pane.webPresenter?.webView, "document.body.innerText") as? String ?? ""
    }

    private static func replace(_ old: String, with new: String, in editor: TTEditor) throws {
        let text = editor.text
        let range = try requireValue(text.range(of: old), "fixture: text to replace '\(old)'")
        let start = text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound)
        let end = text.utf8.distance(from: text.utf8.startIndex, to: range.upperBound)
        _ = editor.setSelectionAnchor(start, caret: end)
        _ = editor.replaceSelection(new)
    }

    /// Replaces text without moving the caret or scrolling, as an edit from another view of the
    /// document does.
    private static func replaceInPlace(_ old: String, with new: String, in editor: TTEditor) throws {
        let text = editor.text
        let range = try requireValue(text.range(of: old), "fixture: text to replace in place '\(old)'")
        let start = text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound)
        let edit = TTTextEdit(range: TTByteRange(location: start, length: old.utf8.count), text: new)
        check(
            editor.applyEdits([edit], expectedRevision: editor.revision, expectedLength: editor.byteLength),
            "fixture: edit in place")
    }

    private static func number(_ web: WKWebView?, _ source: String) -> Double? {
        (script(web, source) as? NSNumber)?.doubleValue
    }

    /// Where the top-level block whose whole text is `text` is, from the top of the window.
    private static func blockTop(_ web: WKWebView, _ text: String) -> Double? {
        number(
            web,
            "(function () { var list = document.body.children; for (var i = 0; i < list.length; i++) {"
                + " if (list[i].textContent === '\(text)') { return list[i].getBoundingClientRect().top; } } return null; })()"
        )
    }

    /// With TEXTTANK_PREVIEW_SNAPSHOTS=1, writes pictures of a tab for a person to look at. They
    /// are not compared with anything.
    private static func picture(_ tab: EditorWindowController, _ name: String) {
        guard ProcessInfo.processInfo.environment["TEXTTANK_PREVIEW_SNAPSHOTS"] == "1" else { return }
        func save(_ image: NSBitmapImageRep?, _ suffix: String) {
            guard let data = image?.representation(using: .png, properties: [:]) else { return }
            try? data.write(to: TestPaths.artifacts.appendingPathComponent("preview-\(name)-\(suffix).png"))
        }
        let root = tab.presentationRoot
        root.layoutSubtreeIfNeeded()
        if let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
            root.cacheDisplay(in: root.bounds, to: bitmap)
            save(bitmap, "tab")
        }
        if let web = tab.previewCoordinator?.pane.webPresenter?.webView {
            let done = Box(false)
            web.takeSnapshot(with: nil) { image, _ in
                if let tiff = image?.tiffRepresentation { save(NSBitmapImageRep(data: tiff), "page") }
                done.value = true
            }
            wait("snapshot \(name)") { done.value }
        }
    }

    private static let undo = TTEditorCommandIdentifier(rawValue: "undo")
    private static let redo = TTEditorCommandIdentifier(rawValue: "redo")

    // MARK: Run

    static func run(root: URL) throws {
        let priorDelegate = NSApp.delegate, priorServices = EditorServices.current
        let app = AppDelegate()
        NSApp.delegate = app
        app.installEditorServices()
        app.buildMenus()
        let host = app.workspaceWindow
        let window = try requireValue(host.window, "owned workspace window")
        let commands = host.tabCommands
        defer {
            commands.isTerminating = true
            NSDocumentController.shared.documents.forEach { $0.close() }
            commands.isTerminating = false
            commands.clearHistory()
            window.orderOut(nil)
            EditorServices.current = priorServices
            NSApp.delegate = priorDelegate
        }
        print("NOTE screen locked: \(screenLocked); these checks do not depend on the window being key")
        let opened = Box<[URL]>([])
        RuntimeEnvironment.dependencies?.openExternalURL = { opened.value.append($0) }
        let listener = try LoopbackListener()
        defer { listener.stop() }

        Checks.section("session record") { try sessionRecord() }
        Checks.section("layout and navigation rules") { layoutAndNavigationRules() }
        Checks.section("listener control") {
            check(listener.connectOnce(), "control: a connection to the listener can be made")
            wait("control connection counted") { listener.connections == 1 }
            check(listener.connections == 1, "control: the listener counts a connection, so zero means none was made")
        }
        // The control connection is the only one any check may cause.
        let allowedConnections = 1

        Checks.section("eligibility and commands") { try eligibility(root: root, app: app, host: host) }
        Checks.section("clipboard menu and untitled spreadsheet preview") { try untitledSpreadsheet() }
        Checks.section("Reading statistics") { try readingStatistics(root: root) }
        Checks.section("Paste Web Link") { try pasteWebLink(root: root) }
        Checks.section("Paste with a Preview") { try pasteWithPreview(root: root, listener: listener) }
        Checks.section("Screenshot recognition") { try ScreenshotRecognitionChecks.run(root: root) }
        Checks.section("Photo table review") { try photoTableReview(root: root) }
        Checks.section("Continuity Camera simulation") { try scanFromPhone(root: root) }
        Checks.section("Screenshot review") { try screenshotReview(root: root) }
        Checks.section("Collect and review excerpts") { try collectExcerpts(root: root) }
        Checks.section("Drop as a Reference") { try dropAsReference(root: root) }
        Checks.section("mode round trip") { try modeRoundTrip(root: root, app: app) }
        Checks.section("preview selection maps to source") { try previewSelection(root: root, listener: listener) }
        Checks.section("Edit Markdown task text in Preview") { try editTaskText(root: root) }
        Checks.section("Toggle Markdown tasks in Preview") { try markdownTasks(root: root) }
        Checks.section("Insert Markdown rows and columns from Preview") { try insertInMarkdownTable(root: root) }
        Checks.section("Keyboard focus in long Markdown tables") { try tableKeyboardViewport(root: root) }
        Checks.section("Edit Markdown table cells in Preview") { try editMarkdownCell(root: root) }
        Checks.section("Markdown section disclosures") { try markdownSections(root: root) }
        Checks.section("unsaved Markdown") { try unsavedMarkdown(root: root, listener: listener) }
        Checks.section("Markdown reader preferences") { try markdownReaderPreferences(root: root, app: app) }
        Checks.section("Find in rendered Preview") { try renderedFind(root: root, app: app) }
        Checks.section("Standalone HTML") { try portablePage(root: root, listener: listener) }
        Checks.section("Copy as Formatted Prose") { try formattedProseCopy(root: root, listener: listener) }
        Checks.section("print captures a separate rendered representation") {
            let input = PreviewRequest(
                kind: .delimited(","), source: Data("first,<literal>\nnext,東京".utf8),
                revision: 1, title: "Print fixture", stylesheet: "")
            guard case .page(let printed)? = PreviewPrintResult.make(input) else {
                check(false, "delimited Preview makes a printable page")
                return
            }
            let html = String(decoding: printed.html, as: UTF8.self)
            check(
                html.contains("<th>Line</th><th>A</th><th>B</th>"),
                "printed data keeps the native Preview column headings")
            check(
                html.contains("<th>1</th><td>first</td><td>&lt;literal&gt;</td>")
                    && html.contains("<th>2</th><td>next</td><td>東京</td>"),
                "printing preserves both data rows and escapes literal markup")
            let invalid = PreviewRequest(
                kind: .markdown, source: Data([0xFF]), revision: 3, title: "Damaged fixture", stylesheet: "")
            let refused = if case .message? = PreviewPrintResult.make(invalid) { true } else { false }
            check(refused, "rendered print refuses damaged UTF-8")

            let referenceHeading = "See [Guide][guide]"
            let overLimit = String(repeating: "!", count: 514)
            let markdown = """
                # \(overLimit)Title

                # Title ###

                # Title

                > Intro
                > Part B
                > ====

                # \(referenceHeading)

                # \(referenceHeading)

                [guide]: https://example.invalid/
                """
            let markdownInput = PreviewRequest(
                kind: .markdown, source: Data(markdown.utf8), revision: 4, title: "Heading links", stylesheet: "")
            guard case .page(let headingPage)? = PreviewPrintResult.make(markdownInput) else {
                check(false, "Markdown with reference-linked headings makes a printable page")
                return
            }
            let headingHTML = String(decoding: headingPage.html, as: UTF8.self)
            check(
                headingHTML.contains("<h1 id=\"title-\">Title</h1>\n<h1 id=\"title\">Title</h1>")
                    && headingHTML.contains("<h1 id=\"intro--part-b\">")
                    && headingHTML.contains("<h1 id=\"see-guideguide\">See <a")
                    && headingHTML.contains("<h1 id=\"see-guideguide-1\">See <a"),
                "printed headings use the editor's link fragments even when the visible title resolves a reference")
        }
        Checks.section("static HTML") { try staticHTML(root: root, listener: listener, opened: opened) }
        Checks.section("scheme handler responses") { try schemeHandlerResponses(root: root) }
        Checks.section("policy header") { try policyHeader(root: root, listener: listener) }
        Checks.section("SVG") { try svg(root: root, listener: listener) }
        Checks.section("delimited text") { try delimited(root: root) }
        Checks.section("JSON") { try json(root: root) }
        Checks.section("staleness and lifetime") { try stalenessAndLifetime(root: root, host: host) }
        Checks.section("close during a render") { try closeMidRender(root: root) }
        Checks.section("delivery guard") { try deliveryGuard(root: root) }
        Checks.section("content process loss") { try contentProcessLoss(root: root) }
        Checks.section("status row of a Preview tab") { try statusRowKeepsPreview(root: root, host: host) }
        Checks.section("narrow pane") { try narrowPane() }
        Checks.section("limits and timing") { try limitsAndTiming(root: root) }
        Checks.section("session capture and restore") { try sessionRestore(root: root, host: host) }
        Checks.section("tab context menu") { try tabContextMenu(root: root, host: host) }
        Checks.section("mark on the tab") { try tabMark(root: root, app: app, host: host) }
        Checks.section("Toggle Preview") { try togglePreview(root: root, app: app, host: host) }
        Checks.section("Open in, per format") { try openInPerFormat(root: root, app: app, host: host) }
        Checks.section("switching without moving the keyboard or the strip") {
            try switchingKeepsFocusAndScroll(root: root, app: app, host: host)
        }
        Checks.section("jumps into a Preview tab") { try jumpsRevealSource(root: root, app: app, host: host) }
        Checks.section("settings routes for the preview") {
            try previewSettingsRoutes(root: root, app: app, host: host)
        }
        Checks.section("Control-Command-V from the preview") { try toggleKeyFromPreview(root: root, host: host) }
        Checks.section("scroll sync: Markdown") {
            try scrollSyncMarkdown(root: root, app: app, host: host, listener: listener)
        }
        Checks.section("scroll sync: a page with scripts") { try scrollSyncScripts(root: root, listener: listener) }
        Checks.section("scroll sync: table and tree") { try scrollSyncRows(root: root) }
        Checks.section("scroll sync: opened in Both by Settings") { try scrollSyncOpenIn(root: root, app: app) }
        Checks.section("fail closed") { try failClosed(root: root) }
        Checks.section("docked Workspace Browser") { try WorkspaceSidebarChecks.run(root: root, app: app, host: host) }
        Checks.section("tab strip: state, mouse and the list of open tabs") {
            try TabStripChecks.run(root: root, app: app, host: host)
        }
        Checks.section("compact find bar and inline Go to Line") {
            try FindBarNativeChecks.run(root: root, app: app, host: host)
        }
        Checks.section("View menu, change bars and centered column") {
            try ViewMenuChecks.run(root: root, app: app, host: host)
        }
        Checks.section("Editor Layout toolbar item") { try WindowLayoutChecks.layoutControl(app: app, host: host) }
        Checks.section("Move Focus between window areas") {
            try WindowLayoutChecks.focusAreas(root: root, app: app, host: host)
        }
        // A native review sheet makes AppKit validate the toolbar toggle against the key
        // window. Exercise it after checking the entire menu in its initial, unvalidated state.
        Checks.section("sharing selection and document copies") {
            try WindowLayoutChecks.sharing(in: root.appendingPathComponent("sharing"))
        }
        Checks.section("sticky function headings") { try WindowLayoutChecks.stickyHeading(root: root) }
        Checks.section("empty-group hint") { try WindowLayoutChecks.emptyGroupHint(root: root, app: app, host: host) }
        settle(0.5)
        check(
            listener.connections == allowedConnections,
            "no preview made any network connection in the whole run (listener saw \(listener.connections - allowedConnections))"
        )
        // Last, because it makes connections on purpose: the same listener does see a web view
        // that has no rule list, so the zero above is an observation and not a blind spot.
        Checks.section("listener sees an unprotected web view") {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let unprotected = WKWebView(frame: NSRect(x: 0, y: 0, width: 50, height: 50), configuration: configuration)
            unprotected.loadHTMLString("<img src=\"\(listener.base)/control.png\">", baseURL: nil)
            wait("unprotected web view reaches the listener", timeout: 20) {
                listener.connections > allowedConnections
            }
            check(
                listener.connections > allowedConnections,
                "control: a web view without the rule list does connect to the listener for the same kind of image (\(listener.connections - allowedConnections) connections)"
            )
            unprotected.stopLoading()
        }
    }

    // MARK: Session record (Core)

    private static func sessionRecord() throws {
        func state(_ change: (inout WorkspaceLayoutState.Tab) -> Void) -> WorkspaceLayoutState {
            var tab = WorkspaceLayoutState.Tab(
                documentID: DocumentID(UUID()), isPinned: false, anchorByte: 3, caretByte: 9, firstVisibleLine: 2)
            change(&tab)
            return WorkspaceLayoutState(
                layout: .single, focusedGroup: .first,
                groups: [.init(slot: .first, activeTabIndex: 0, tabs: [tab])])
        }
        for mode in [DocumentViewMode.preview, .both] {
            let original = state {
                $0.viewMode = mode
                $0.previewSourceFraction = 0.37
            }
            let decoded = try WorkspaceLayoutState.decoded(original.encoded())
            check(decoded == original, "session round trip keeps view mode \(mode.rawValue) and its fraction")
        }
        let source = state { _ in }
        let sourceJSON = String(decoding: try source.encoded(), as: UTF8.self)
        check(
            !sourceJSON.contains("viewMode") && !sourceJSON.contains("previewSourceFraction"),
            "a Source tab is written without the new fields, as before")
        check(
            try WorkspaceLayoutState.decoded(source.encoded()).groups[0].tabs[0].viewMode == nil,
            "a record without the field reads as Source")
        rejects("a fraction outside 0...1 is refused") {
            _ = try state { $0.previewSourceFraction = 1.5 }.encoded()
        }
        rejects("an unknown view mode is refused") {
            var object = try JSONSerialization.jsonObject(with: source.encoded()) as! [String: Any]
            var groups = object["groups"] as! [[String: Any]]
            var tabs = groups[0]["tabs"] as! [[String: Any]]
            tabs[0]["viewMode"] = "sideways"
            groups[0]["tabs"] = tabs
            object["groups"] = groups
            _ = try WorkspaceLayoutState.decoded(JSONSerialization.data(withJSONObject: object))
        }
        // The golden session files were written before the field existed.
        for name in ["Session.texttanksession", "SessionLayout.texttanksession"] {
            let bytes = try Data(contentsOf: TestPaths.fixtures.appendingPathComponent("persistence/" + name))
            let text = String(decoding: bytes, as: UTF8.self)
            check(!text.contains("viewMode"), "golden \(name) has no view mode field")
        }
        let golden = try JSONSerialization.jsonObject(
            with: Data(
                contentsOf: TestPaths.fixtures.appendingPathComponent("persistence/SessionLayout.texttanksession")))
        if let layout = Self.find("layoutState", in: golden) ?? Self.find("layout", in: golden),
            JSONSerialization.isValidJSONObject(layout),
            let decoded = try? WorkspaceLayoutState.decoded(JSONSerialization.data(withJSONObject: layout))
        {
            check(
                decoded.groups.flatMap(\.tabs).allSatisfy { $0.viewMode == nil && $0.previewSourceFraction == nil },
                "the golden session layout decodes unchanged, every tab in Source")
        } else {
            Checks.fail("the golden session layout could not be located and decoded", file: #filePath, line: #line)
        }
        check(
            abs(PreviewRenderer.debounceInterval(byteCount: 0) - 0.2) < 0.001
                && abs(PreviewRenderer.debounceInterval(byteCount: 4 * 1024 * 1024) - 0.6) < 0.001
                && abs(PreviewRenderer.debounceInterval(byteCount: 8 * 1024 * 1024) - 1.0) < 0.001
                && abs(PreviewRenderer.debounceInterval(byteCount: 12 * 1024 * 1024) - 1.0) < 0.001
                && abs(PreviewRenderer.debounceInterval(byteCount: 64 * 1024 * 1024) - 1.0) < 0.001,
            "the debounce grows from 0.2 s to 1 s at 8 MiB and stays there for larger documents")
    }

    /// The first dictionary value stored under `key` anywhere in a JSON object that itself has a
    /// "groups" member.
    private static func find(_ key: String, in object: Any) -> Any? {
        if let dictionary = object as? [String: Any] {
            if let value = dictionary[key] as? [String: Any], value["groups"] != nil { return value }
            for value in dictionary.values { if let found = find(key, in: value) { return found } }
        } else if let array = object as? [Any] {
            for value in array { if let found = find(key, in: value) { return found } }
        }
        return nil
    }

    // MARK: Pure rules

    private static func layoutAndNavigationRules() {
        let minimum = DocumentViewContainer.minimumPaneWidth
        for available in stride(from: CGFloat(0), through: 1200, by: 37) {
            for fraction in [0.0, 0.1, 0.5, 0.9, 1.0] {
                let source = DocumentViewContainer.sourceWidth(available: available, fraction: fraction)
                let preview = available - source
                let roomy = available >= 2 * minimum
                guard source >= 0, preview >= 0, !roomy || (source >= minimum && preview >= minimum) else {
                    Checks.fail(
                        "pane widths at \(available) pt, fraction \(fraction): \(source) + \(preview)",
                        file: #filePath, line: #line)
                    return
                }
            }
        }
        check(true, "DS-67 in Both the two panes never overlap and keep their minimum width when there is room")

        let page = URL(string: "texttank-preview://preview/abc/")!
        func decide(_ address: String, own: Bool = false, click: Bool = false, main: Bool = true)
            -> PreviewNavigationPolicy.Decision
        {
            PreviewNavigationPolicy.decide(
                url: URL(string: address), pageURL: page, isOwnLoad: own, isLinkActivation: click, isMainFrame: main)
        }
        check(
            decide("texttank-preview://preview/abc/", own: true) == .allow,
            "navigation: the presenter's own load is allowed")
        check(
            decide("texttank-preview://preview/abc/") == .cancel,
            "navigation: a reload or meta refresh of the page is cancelled")
        check(
            decide("texttank-preview://preview/abc/#part", click: true) == .allow,
            "navigation: an anchor in the page is allowed")
        check(
            decide("texttank-preview://preview/abc/other.html", click: true) == .cancel,
            "navigation: a relative page link is cancelled")
        check(
            decide("texttank-preview://preview/abc/?q=1") == .cancel,
            "navigation: a form submission to the page is cancelled")
        check(
            decide("file:///etc/passwd") == .cancel && decide("file:///etc/passwd", click: true) == .cancel,
            "navigation: file: is cancelled")
        check(decide("http://example.com/") == .cancel, "navigation: http: that the person did not click is cancelled")
        check(decide("javascript:alert(1)", click: true) == .cancel, "navigation: javascript: is cancelled")
        check(decide("data:text/html,hi", click: true) == .cancel, "navigation: data: is cancelled")
        check(
            decide("texttank-preview://preview/abc/", own: true, main: false) == .cancel,
            "navigation: a frame or new window is cancelled")
        check(
            decide("texttank-preview://another-host/abc/") == .cancel
                && decide("texttank-preview://another-host/abc/", own: true) == .allow
                && decide("texttank-preview://another-host/abc/other.html", click: true) == .cancel,
            "navigation: the host of a preview address is never looked at; only its path decides")
        check(
            decide("https://example.com/a", click: true) == .openExternally(URL(string: "https://example.com/a")!)
                && decide("mailto:a@example.com", click: true, main: false)
                    == .openExternally(URL(string: "mailto:a@example.com")!),
            "navigation: a clicked http, https or mailto link goes to the person's browser or mail application")
    }

    // MARK: Eligibility and commands

    /// View > Preview, the submenu that holds the mode commands since DS-D13.
    static func previewMenu() throws -> NSMenu {
        let view = try requireValue(NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu, "View menu")
        return try requireValue(view.items.first?.submenu, "View > Preview")
    }
    private static func viewModeItems() throws -> [NSMenuItem] {
        try previewMenu().items.filter { $0.action == #selector(EditorWindowController.setDocumentViewMode(_:)) }
    }

    private static func eligibility(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let items = try viewModeItems()
        check(
            items.map(\.title) == ["Source", "Preview", "Both"]
                && items.map { $0.representedObject as? String } == ["source", "preview", "both"]
                && items.allSatisfy { $0.target == nil && $0.keyEquivalent.isEmpty },
            "View > Preview has Source, Preview and Both as first-responder commands with no shortcut")
        let view = try requireValue(NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu, "View menu")
        let preview = try previewMenu()
        check(
            view.items.first?.title == "Preview" && view.items[1].isSeparatorItem
                && preview.items.map(\.title) == [
                    "Source", "Preview", "Both", "Toggle Preview", "", "Sync Scrolling in Both", "Review Table…"
                ]
                && preview.items[4].isSeparatorItem,
            "DS-D13 the Preview submenu opens the View menu with the three commands, Toggle Preview, a separator, Sync Scrolling in Both and Review Table…"
        )

        let document = DocumentFactory.makeUntitled()
        document.editor.text = "# Title\n\nplain so far\n"
        let tab = try requireValue(document.presentation, "untitled tab")
        func states() -> [(Bool, NSControl.StateValue)] { items.map { (host.validateMenuItem($0), $0.state) } }
        var seen = states()
        check(
            seen.map(\.0) == [true, true, true] && seen.map(\.1) == [.on, .off, .off],
            "untitled plain text offers all three modes and starts in Source")
        check(tab.setViewMode(.both), "new text can be previewed before its first Save")
        waitCurrent(tab, "automatic Markdown preview")
        check(pageText(tab).contains("Title") && document.fileURL == nil, "untitled Markdown renders in memory")
        _ = tab.setViewMode(.source)

        check(document.applyLanguage("markdown", using: app.languages), "fixture: Markdown language applied")
        seen = states()
        check(
            seen.map(\.0) == [true, true, true] && seen.map(\.1) == [.on, .off, .off],
            "choosing the Markdown language enables the three commands")
        tab.setDocumentViewMode(items[2])
        seen = states()
        check(
            tab.viewMode == .both && seen.map(\.1) == [.off, .off, .on],
            "DS-22 View > Both shows both panes and moves the checkmark")
        check(
            tab.viewContainer.preview === tab.previewCoordinator?.pane && !tab.split.isHidden
                && tab.previewCoordinator?.pane.isHidden == false,
            "Both shows the source and the preview side by side")
        let frames = (tab.split.frame, try requireValue(tab.previewCoordinator?.pane.frame, "pane frame"))
        check(
            !frames.0.intersects(frames.1) && frames.0.width >= DocumentViewContainer.minimumPaneWidth
                && frames.1.width >= DocumentViewContainer.minimumPaneWidth,
            "DS-67 the two panes do not overlap: \(frames.0.width) and \(frames.1.width) pt")
        waitCurrent(tab, "untitled Markdown")
        check(pageText(tab).contains("Title"), "an untitled Markdown document is previewed from its language alone")
        check(
            tab.previewCoordinator?.pane.accessibilityLabel() == "Preview of \(document.displayName ?? "")"
                && tab.previewCoordinator?.pane.webPresenter?.webView?.accessibilityLabel()
                    == "Preview of \(document.displayName ?? "")",
            "DS-70 the preview is labelled Preview of the document's name")

        document.usePlainTextLanguage()
        check(tab.viewMode == .both, "untitled plain text keeps Both")
        check(document.applyLanguage("python", using: app.languages), "fixture: language without a preview")
        check(
            tab.viewMode == .source && tab.previewCoordinator == nil && tab.viewContainer.preview == nil,
            "choosing a language without a preview returns the tab to Source")
        check(
            tab.statusText == PreviewMessages.noLongerPreviewable,
            "and the status line says so quietly: \(tab.statusText)")
        check(
            NativeFixtureEnvironment.announcements.contains(PreviewMessages.noLongerPreviewable),
            "DS-72 the return to Source is announced")

        // A file's extension decides too: Save As to another type ends the preview.
        let (table, tableTab) = try open("moves.csv", "a,b\n1,2\n", in: root.appendingPathComponent("eligibility"))
        check(tableTab.setViewMode(.preview) && tableTab.viewMode == .preview, "a .csv document can show Preview")
        waitCurrent(tableTab, "CSV zoom")
        let scroll = try requireValue(tableTab.previewCoordinator?.pane.tablePresenter?.scrollView, "CSV zoom view")
        try tableTab.perform(command: "zoomIn")
        check(abs(scroll.magnification - 1.1) < 0.001, "zoom scales the table")
        tableTab.changeZoom(by: 0)
        check(scroll.magnification == 1, "Actual Size restores the table")
        table.fileURL = root.appendingPathComponent("eligibility/moves.txt")
        check(tableTab.viewMode == .source, "a document renamed to a type with no preview returns to Source")
        document.close()
        table.close()
    }

    private static func pasteWebLink(root: URL) throws {
        let (document, tab) = try open("paste-link.md", "A [tea] Z\n", in: root.appendingPathComponent("paste-link"))
        let editor = tab.activeEditor
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
            document.close()
        }
        let window = try requireValue(tab.hostWindow, "workspace window for web link")
        _ = window.makeFirstResponder(editor)
        let menu = try requireValue(
            NSApp.mainMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: "Paste Through")?.submenu,
            "Edit Paste Through group")
        let item = try requireValue(menu.item(withTitle: "Paste Web Link"), "Paste Web Link command")
        try require(editor.setSelectionAnchor(7, caret: 2), "select the label backwards")
        board.setString("https://example.invalid/a(b)?q=1&lang=en", forType: .string)
        let generation = board.changeCount
        check(tab.validateMenuItem(item), "Paste Web Link is available in Markdown Source")
        try require(NSApp.sendAction(item.action!, to: tab, from: item), "dispatch Paste Web Link")
        check(
            editor.text == "A [\\[tea\\]](<https://example.invalid/a(b)?q=1&lang=en>) Z\n",
            "uses the captured label and preserves the URL meaning")
        check(board.changeCount == generation, "converting the URL does not write to the clipboard")
        editor.executeCommand(undo)
        check(
            editor.text == "A [tea] Z\n" && editor.historyName(redo: true) == "Paste Web Link",
            "one named Undo restores the exact text")
        let typed = NSPasteboardItem()
        typed.setString("https://[::1]/\u{301}path:more", forType: .URL)
        typed.setString("Page [one]", forType: .init("public.url-name"))
        board.clearContents()
        board.writeObjects([typed])
        let supplied = MarkdownWebLinkPaste.markup(from: board, label: "")
        check(
            supplied?.hasPrefix("[Page \\[one\\]](https://[::1]/") == true,
            "typed URL title, IPv6 and combining path survive local conversion")
        if let markup = MarkdownWebLinkPaste.markup(
            url: "https://example.invalid/a(b)?x=&amp;", title: nil, label: "Link"),
            case let .rendered(html) = MarkdownRenderer.render(markup)
        {
            check(
                html.contains("href=\"https://example.invalid/a(b)?x=&amp;amp;\""),
                "rendered link preserves raw parentheses and entity-looking query bytes")
        } else {
            check(false, "web link renders")
        }
        board.clearContents()
        board.setString("javascript:alert(1)", forType: .string)
        let beforeInvalid = editor.revision
        tab.pasteWebLink(nil)
        check(editor.revision == beforeInvalid, "unsupported URL schemes leave the selection alone")
        editor.readOnly = true
        check(!tab.validateMenuItem(item), "Paste Web Link is unavailable in a read-only editor")
        editor.readOnly = false
    }

    private static func readingStatistics(root: URL) throws {
        let text = "---\ntitle: Extra\n---\n# Heading\r\nOne [two](https://example.invalid)\n```\nthree four\n```\n"
        let (document, tab) = try open("measure.md", text, in: root.appendingPathComponent("reading"))
        defer { document.close() }
        let editor = tab.activeEditor
        let window = try requireValue(tab.hostWindow, "reading parent")
        let item = try requireValue(
            NSApp.mainMenu?.item(withTitle: "File")?.submenu?.item(withTitle: "Document")?.submenu?.item(
                withTitle: "Reading Statistics…"), "File > Document > Reading Statistics")
        _ = tab.setViewMode(.source)
        _ = window.makeFirstResponder(editor)
        let start = try requireValue(editor.text.range(of: "One "), "reading selection").lowerBound
        let offset = editor.text[..<start].utf8.count
        try require(editor.setSelectionAnchor(offset + 8, caret: offset), "backward selection ending in a label")
        let bytes = editor.utf8Data, revision = editor.revision
        let undo = editor.historyName(redo: false), redo = editor.historyName(redo: true)
        editor.readOnly = true
        try require(tab.validateMenuItem(item), "read-only Source supports reading statistics")
        try require(NSApp.sendAction(item.action!, to: tab, from: item), "dispatch reading statistics")
        let sheet = try requireValue(window.attachedSheet, "reading sheet")
        defer { if window.attachedSheet === sheet { window.endSheet(sheet) } }
        let views = MarkdownDocumentLinkChecks.views(sheet.contentView)
        let scope = try requireValue(views.compactMap { $0 as? NSSegmentedControl }.first, "scope control")
        let result = try requireValue(
            views.first { $0.identifier?.rawValue == "reading.result" } as? NSTextField, "reading result")
        let code = try requireValue(
            views.compactMap { $0 as? NSButton }.first { $0.title == "Exclude code blocks" }, "code exclusion")
        func expect(_ prefix: String) throws {
            try require(
                wait("count \(prefix)", timeout: 4) { !result.stringValue.hasSuffix("…") }
                    && result.stringValue.hasPrefix(prefix), "expected \(prefix), saw \(result.stringValue)")
        }
        try expect("2 words · 0 headings · Under 1 min")
        check(
            !tab.validateMenuItem(item) && scope.selectedSegment == 0,
            "selection is preferred and a second sheet is disabled")
        scope.selectedSegment = 1
        try require(NSApp.sendAction(scope.action!, to: scope.target, from: scope), "switch to document")
        try expect("3 words · 1 heading")
        try inspectReview(
            sheet, name: "reading",
            identifiers: ["reading.scope", "reading.code", "reading.markup", "reading.frontMatter", "reading.close"])
        let tabKey = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48),
            "Tab in Reading Statistics")
        for name in ["reading.code", "reading.markup", "reading.frontMatter", "reading.close", "reading.scope"] {
            sheet.sendEvent(tabKey)
            check((sheet.firstResponder as? NSView)?.identifier?.rawValue == name, "Tab reaches " + name)
        }
        code.performClick(nil)
        try expect("5 words · 1 heading")
        sheet.cancelOperation(nil)
        try require(wait("reading closes") { window.attachedSheet == nil }, "Escape ends the sheet")
        check(
            editor.utf8Data == bytes && editor.revision == revision && editor.selectionAnchor == offset + 8
                && editor.selectionCaret == offset && editor.readOnly && editor.historyName(redo: false) == undo
                && editor.historyName(redo: true) == redo
                && (window.firstResponder as? NSView)?.isDescendant(of: editor) == true,
            "counting preserves source, focus, directional selection, access and history")
        editor.readOnly = false
        _ = editor.setSelectionAnchor(0, caret: 0)
        tab.showReadingStatistics(nil)
        let again = try requireValue(window.attachedSheet, "document scope reading sheet")
        let fields = MarkdownDocumentLinkChecks.views(again.contentView)
        let chooser = try requireValue(fields.compactMap { $0 as? NSSegmentedControl }.first, "document scope")
        check(chooser.selectedSegment == 1 && !chooser.isEnabled(forSegment: 0), "empty selection counts the document")
        _ = editor.setSelectionAnchor(0, caret: 1)
        let stale = try requireValue(
            fields.first { $0.identifier?.rawValue == "reading.result" } as? NSTextField, "stale result")
        wait("stale source refused") { stale.stringValue.contains("source changed") }
        again.cancelOperation(nil)
        wait("close stale sheet") { window.attachedSheet == nil }
    }

    private static func outputTab(_ sheet: NSWindow, backward: Bool = false) throws {
        let event = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: backward ? [.shift] : [], timestamp: 0,
                windowNumber: sheet.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: 48), "output Tab")
        sheet.sendEvent(event)
    }
    private static func approveOutput(_ sheet: NSWindow) throws {
        let event = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: sheet.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36), "output Return")
        check(sheet.performKeyEquivalent(with: event), "Return activates the default review action")
    }

    private static func inspectReview(_ window: NSWindow, name: String, identifiers: Set<String>) throws {
        let content = try requireValue(window.contentView, "review content")
        let oldAppearance = window.appearance
        let oldSize = window.contentRect(forFrameRect: window.frame).size
        defer {
            window.appearance = oldAppearance
            window.setContentSize(oldSize)
        }
        window.setContentSize(window.contentMinSize)
        let directory = ProcessInfo.processInfo.environment["TEXTTANK_REVIEW_CAPTURE_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        for (appearance, suffix) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            window.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            let controls = MarkdownDocumentLinkChecks.views(content).filter {
                identifiers.contains($0.identifier?.rawValue ?? "")
            }
            check(
                controls.count == identifiers.count
                    && controls.allSatisfy {
                        let view = $0
                        // A scrollable inventory can extend past its viewport. Verify the
                        // entire enclosing control fits and the named text is visible.
                        let frameView: NSView
                        if view.identifier?.rawValue == "portable.inventory" {
                            guard let scroll = view.enclosingScrollView, !view.visibleRect.isEmpty else { return false }
                            frameView = scroll
                        } else {
                            frameView = view
                        }
                        return !view.isHiddenOrHasHiddenAncestor
                            && content.bounds.contains(frameView.convert(frameView.bounds, to: content))
                            && view.accessibilityLabel()?.isEmpty == false
                    },
                "review controls are named and inside minimum bounds in \(suffix): \(name)")
            if let directory {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                content.displayIfNeeded()
                let bitmap = try requireValue(
                    content.bitmapImageRepForCachingDisplay(in: content.bounds), "review bitmap")
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "review PNG")
                try png.write(to: directory.appendingPathComponent(name + "-" + suffix + ".png"), options: .atomic)
            }
        }
    }

    private static func pasteWithPreview(root: URL, listener: LoopbackListener) throws {
        let (document, tab) = try open(
            "paste-preview.md", "before after\r\n", in: root.appendingPathComponent("paste-preview"))
        let editor = tab.activeEditor
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
            document.close()
        }
        let attr = NSAttributedString(
            string: "A Bétà 👩‍💻\nSecond", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
        let rtf = try attr.data(
            from: .init(location: 0, length: attr.length),
            documentAttributes: [
                .documentType: NSAttributedString.DocumentType.rtf
            ])
        check(
            PasteRepresentation.richText.convert(rtf, newline: "\n") == attr.string,
            "native RTF conversion preserves composed Unicode and paragraphs")
        let item = NSPasteboardItem()
        item.setString("plain", forType: .string)
        item.setData(rtf, forType: .rtf)
        item.setString("<p>HTML</p><img src=\"http://127.0.0.1:\(listener.port)/paste\">", forType: .html)
        item.setString("https://example.invalid/path", forType: .URL)
        item.setString("Name\tValue\nTea\t001", forType: .tabularText)
        board.writeObjects([item])
        let window = try requireValue(tab.hostWindow, "parent for Paste with a Preview")
        let connectionCount = listener.connections
        func begin() throws -> (sheet: NSWindow, formats: NSPopUpButton, output: NSTextView, paste: NSButton) {
            _ = window.makeFirstResponder(editor)
            tab.pasteWithPreview(nil)
            wait("Paste with a Preview sheet") { window.attachedSheet != nil }
            let sheet = try requireValue(window.attachedSheet, "preview sheet")
            let views = MarkdownDocumentLinkChecks.views(sheet.contentView)
            let formats = try requireValue(views.compactMap { $0 as? NSPopUpButton }.first, "format chooser")
            let output = try requireValue(views.compactMap { $0 as? NSTextView }.first, "paste output")
            let paste = try requireValue(
                views.compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "paste.review.apply"
                }, "Apply control")
            return (sheet, formats, output, paste)
        }
        func choose(_ name: String, in formats: NSPopUpButton) throws {
            try require(formats.item(withTitle: name) != nil, "offered format: \(name)")
            formats.selectItem(withTitle: name)
            try require(NSApp.sendAction(formats.action!, to: formats.target, from: formats), "choose \(name)")
        }
        func ready(_ detail: String, in sheet: NSWindow, paste: NSButton) throws {
            let fields = MarkdownDocumentLinkChecks.views(sheet.contentView).compactMap { $0 as? NSTextField }
            let prepared = wait(detail, timeout: 8) {
                paste.isEnabled || fields.contains { !$0.isHidden && !$0.stringValue.isEmpty }
            }
            let feedback = fields.filter { !$0.isHidden }.map(\.stringValue).joined(separator: " ")
            try require(prepared && paste.isEnabled, "\(detail): \(feedback)")
        }
        try require(editor.setSelectionAnchor(6, caret: 6), "mid-paragraph caret for table paste")
        let review = try begin()
        check(
            !review.paste.isEnabled && review.output.string.isEmpty, "no conversion or Apply before choosing a format")
        defer {
            if let sheet = window.attachedSheet, sheet.identifier?.rawValue == "paste.review" {
                FormPanel.visible.first(where: { $0.window === sheet })?.close()
            }
        }
        try choose("HTML as Plain Text", in: review.formats)
        try ready("inert HTML materialized", in: review.sheet, paste: review.paste)
        check(
            review.output.string.contains("HTML") && listener.connections == connectionCount,
            "HTML preview extracts text without navigating to external resources")
        try choose("Web Link as Markdown", in: review.formats)
        try ready("Markdown web link materialized", in: review.sheet, paste: review.paste)
        check(
            review.output.string == "[https://example.invalid/path](https://example.invalid/path)",
            "the Markdown URL choice previews the actual link markup")
        try choose("Table as Markdown", in: review.formats)
        try ready("Markdown table materialized", in: review.sheet, paste: review.paste)
        let table = review.output.string
        check(
            table.hasPrefix("\r\n\r\n|") && table.hasSuffix("\r\n\r\n"),
            "shown conversion includes the exact Markdown table boundaries")
        try inspectReview(
            review.sheet, name: "paste-review",
            identifiers: ["paste.review.format", "paste.review.cancel", "paste.review.apply"])
        review.paste.performClick(nil)
        try require(wait("shown bytes pasted", timeout: 8) { window.attachedSheet == nil }, "Apply closes the review")
        check(
            editor.text.utf8.elementsEqual(("before" + table + " after\r\n").utf8),
            "Apply inserts exactly the displayed conversion")
        editor.executeCommand(undo)
        check(editor.text == "before after\r\n", "Undo restores the previous state")
        let stale = try begin()
        try choose("Plain Text", in: stale.formats)
        try ready("plain text preview", in: stale.sheet, paste: stale.paste)
        let revision = editor.revision
        board.clearContents()
        board.setString("same format, new text", forType: .string)
        stale.paste.performClick(nil)
        check(editor.revision == revision && !stale.paste.isEnabled, "replaced clipboard cannot apply the old preview")
        let cancel = MarkdownDocumentLinkChecks.views(stale.sheet.contentView).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "paste.review.cancel" }
        try require(cancel?.keyEquivalent == "\u{1b}", "Escape cancels the conversion review")
        cancel?.performClick(nil)
        wait("preview review canceled") { window.attachedSheet == nil }
        check(editor.revision == revision && editor.text == "before after\r\n", "Cancel preserves document bytes")
    }

    private static func photoTableReview(root: URL) throws {
        let original = "ABC old\r\n"
        let (doc, tab) = try open("grid.txt", original, in: root.appendingPathComponent("table-photo"))
        let parent = try requireValue(tab.hostWindow, "078 parent")
        let editor = tab.activeEditor
        defer {
            FormPanel.visible.first { $0.window === parent.attachedSheet }?.close()
            doc.close()
        }
        let bitmap = try requireValue(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 5, pixelsHigh: 5, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)?.cgImage,
            "078 image")
        let titles = ["Code", "Qty", "Price"]
        let grid = try PhotoTable.extract(bitmap, height: 2, width: 3) { r, c in
            if r == 0 { return (titles[c], 1) }
            if c == 1 { return nil }
            return (c == 0 ? "0012" : "19,50", 0.5)
        }
        check(grid.rows[1].allSatisfy(\.uncertain), "078 uncertainty includes blanks, numbers and low confidence")
        check(
            try grid.output(markdown: false, header: false, newline: "\r\n") == "Code\tQty\tPrice\r\n0012\t\t19,50",
            "078 empty middle, decimal comma and leading zeros")
        check(
            try grid.output(markdown: true, header: true, newline: "\n").hasPrefix("| Code | Qty | Price |\n| --- |"),
            "078 Markdown first row")
        check(
            try grid.output(markdown: true, header: false, newline: "\n").hasPrefix("|  |  |  |\n| --- |"),
            "078 data under empty header")
        do {
            _ = try PhotoTable.extract(bitmap, height: 41, width: 2) { _, _ in nil }
            check(false, "078 oversize")
        } catch PhotoTable.Failure.structure { check(true, "078 bounded grid") }
        do {
            try PhotoTable.validate("A\tB")
            check(false, "078 tab")
        } catch PhotoTable.Failure.text { check(true, "078 cannot move columns with tabs") }
        var composed = grid
        try composed.correct(row: 1, column: 0, value: "\"\u{301}A")
        let tsv = try composed.output(markdown: false, header: true, newline: "\n")
        check(
            tsv.utf8.elementsEqual("Code\tQty\tPrice\n\"\"\"\u{301}A\"\t\t19,50".utf8),
            "078 composed quote uses literal TSV bytes")
        let pipes = try composed.output(markdown: true, header: true, newline: "\n")
        check(pipes.hasSuffix("| \"\u{301}A |  | 19,50 |"), "078 composed quote preserves Markdown columns")
        let quoted = try PhotoTable.extract(bitmap, height: 32, width: 2) { _, _ in
            (String(repeating: "\"", count: 1023), 1)
        }
        do {
            _ = try quoted.output(markdown: false, header: false, newline: "\r\n")
            check(false, "078 quote expansion")
        } catch PhotoTable.Failure.text { check(true, "078 rejects expanded output beyond limit") }
        var corrected = grid
        do {
            try corrected.correct(row: 1, column: 0, value: String(repeating: "x", count: 1025))
            check(false, "078 long correction")
        } catch PhotoTable.Failure.text {
            check(corrected.rows[1][0].value == "0012", "078 invalid correction keeps prior value")
        }
        func start(_ delay: Bool = false) throws -> PhotoTableReview {
            _ = parent.makeFirstResponder(editor.rotorTextView)
            try require(editor.setSelectionAnchor(7, caret: 4), "078 reversed selection")
            let target = try requireValue(PasteInsertion(tab, markdown: false), "078 insertion")
            let pane = PhotoTableReview(tab, target)
            pane.show(in: parent) {
                if delay { try? await Task.sleep(nanoseconds: 150_000_000) }
                return grid
            }
            if !delay { try require(wait("078 table") { pane.result != nil }, "078 editable grid") }
            return pane
        }
        func press(_ pane: PhotoTableReview, _ name: String) throws {
            let content = try requireValue(pane.form.window.contentView, "078 content")
            func buttons(_ view: NSView) -> [NSButton] {
                [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(buttons)
            }
            let button = try requireValue(
                buttons(content).first { $0.identifier?.rawValue == "photoTable." + name }, "078 " + name)
            try require(button.isEnabled, "078 enabled " + name)
            button.performClick(nil)
        }
        let stopped = try start(true)
        try press(stopped, "cancel")
        try require(wait("078 Stop") { parent.attachedSheet == nil }, "078 Stop closed")
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        check(stopped.result == nil && editor.utf8Data == Data(original.utf8), "078 late reading discarded")
        let stale = try start()
        _ = editor.setSelectionAnchor(0, caret: 0)
        try press(stale, "insert")
        check(
            editor.utf8Data == Data(original.utf8) && parent.attachedSheet === stale.form.window,
            "078 stale target refused")
        try press(stale, "cancel")
        try require(wait("078 stale") { parent.attachedSheet == nil }, "078 stale canceled")
        let pane = try start()
        let sheet = pane.form.window
        func key(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = []) throws {
            sheet.sendEvent(
                try requireValue(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags,
                        timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: value,
                        charactersIgnoringModifiers: value, isARepeat: false, keyCode: code), "image key"))
        }
        try recordReviewAppearances(sheet, as: "078-table")
        _ = sheet.makeFirstResponder(pane.table)
        try key(48, "\t")
        check(sheet.firstResponder === pane.column, "078 Tab to column")
        try key(48, "\t", .shift)
        check(sheet.firstResponder === pane.table, "078 reverse Tab to grid")
        pane.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try require(pane.form.window.makeFirstResponder(pane.correction), "078 keyboard correction")
        let field = try requireValue(pane.correction.currentEditor() as? NSTextView, "078 editor")
        check(pane.correction.accessibilityLabel()?.contains("Row 2, column 1") == true, "078 spoken coordinate")
        check(
            !field.isAutomaticQuoteSubstitutionEnabled && !field.isAutomaticTextReplacementEnabled,
            "078 literal corrections")
        field.insertText("\"--", replacementRange: NSRange(location: 0, length: 4))
        check(field.string == "\"--" && pane.result?.rows[1][0].value == "\"--", "078 first edit stays literal")
        field.insertText("0012", replacementRange: NSRange(location: 0, length: 3))
        field.insertText(String(repeating: "X", count: 1025), replacementRange: NSRange(location: 0, length: 4))
        check(
            pane.result?.rows[1][0].value == "0012" && field.string == "0012",
            "078 reject oversized field text without losing original")
        field.insertText("0007", replacementRange: NSRange(location: 0, length: 4))
        check(
            pane.result?.rows[1][0].value == "0007" && pane.result?.rows[1][0].original == "0012",
            "078 review separate from original")
        try press(pane, "insert")
        try require(wait("078 insert") { parent.attachedSheet == nil }, "078 insert completed")
        check(editor.utf8Data == Data("ABC Code\tQty\tPrice\r\n0007\t\t19,50\r\n".utf8), "078 edited TSV inserted")
        editor.executeCommand(undo)
        check(editor.utf8Data == Data(original.utf8), "078 one Undo restores selection bytes")
    }

    private static func scanFromPhone(root: URL) throws {
        let original = "Keep e\u{301}\r\nخط"
        let (doc, tab) = try open("phone.txt", original, in: root.appendingPathComponent("phone-scan"))
        let parent = try requireValue(tab.hostWindow, "077 scan parent")
        let editor = tab.activeEditor
        let board = NSPasteboard.withUniqueName()
        let clipboard = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { clipboard }
        RuntimeEnvironment.dependencies = effects
        defer {
            FormPanel.visible.first { $0.window === parent.attachedSheet }?.close()
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
            clipboard.releaseGlobally()
            doc.close()
        }
        clipboard.setString("unchanged", forType: .string)
        let generation = clipboard.changeCount
        let recovery = doc.recoveryID
        let scan = try ScreenshotRecognitionChecks.scanFixture()
        func control<T: NSView>(_ name: String, _ type: T.Type) throws -> T {
            let views = MarkdownDocumentLinkChecks.views(parent.attachedSheet?.contentView)
            return try requireValue(views.first { $0.identifier?.rawValue == name } as? T, name)
        }
        func begin() throws -> ScanReceiver {
            parent.makeFirstResponder(editor.rotorTextView)
            try require(tab.canScanPage, "077 Source accepts scan")
            tab.scanPage(nil)
            return try control("scan.devices", ScanReceiver.self)
        }
        func cancel() throws {
            try control("scan.cancel", NSButton.self).performClick(nil)
            try require(wait("077 dismiss scan") { parent.attachedSheet == nil }, "077 dismissed")
        }
        func request(_ receiver: ScanReceiver) throws -> ScanReceiver.Reply {
            try require(receiver.prepareDeviceMenu() != nil, "077 prepare device selection")
            return try requireValue(
                receiver.validRequestor(forSendType: nil, returnType: .pdf) as? ScanReceiver.Reply, "077 PDF requestor")
        }
        board.setData(scan, forType: .pdf)
        for delivered in [false, true] {
            try require(editor.setSelectionAnchor(0, caret: 0), "077 settle source selection")
            let stale = try begin()
            let reply = delivered ? try request(stale) : nil
            try require(
                editor.replaceSelection("Later ") && editor.setSelectionAnchor(5, caret: 1), "077 external edit")
            let edited = editor.utf8Data
            let count = NativeFixtureEnvironment.announcements.count
            if let reply {
                check(!reply.readSelection(from: board), "077 current reply refused after a source change")
            } else {
                stale.performClick(nil)
            }
            let cancelButton = try control("scan.cancel", NSButton.self)
            let form = try requireValue(
                FormPanel.visible.first { $0.window === parent.attachedSheet }, "077 stale form")
            let message = ScanPage.Failure.stale.localizedDescription
            check(
                !stale.isEnabled && !form.validation.isHidden && form.validation.stringValue == message
                    && NativeFixtureEnvironment.announcements.dropFirst(count).contains(message),
                "077 stale acquisition disables device choice and announces the reason")
            check(form.window.firstResponder === cancelButton, "077 Cancel receives focus on stale acquisition")
            if delivered {
                try inspectReview(form.window, name: "scan-stale", identifiers: ["scan.cancel"])
            }
            try cancel()
            check(
                editor.utf8Data == edited && editor.selectionAnchor == 5 && editor.selectionCaret == 1,
                "077 stale cancellation preserves subsequent edits and selection")
            editor.executeCommand(undo)
            try require(editor.utf8Data == Data(original.utf8), "077 source Undo remains independent")
        }
        let revision = editor.revision
        editor.readOnly = true
        let interrupted = try begin()
        check(
            interrupted.validRequestor(forSendType: nil, returnType: .pdf) as? ScanReceiver.Reply == nil,
            "077 no PDF responder before device selection")
        let late = try request(interrupted)
        check(late.receiver === interrupted, "077 dedicated PDF responder in read-only Source")
        check(
            interrupted.validRequestor(forSendType: .string, returnType: .pdf) as? ScanReceiver.Reply == nil,
            "077 cannot send source text")
        check(
            parent.attachedSheet?.firstResponder === interrupted && interrupted.accessibilityLabel() != nil,
            "077 accessible device chooser focused")
        let capture = try requireValue(parent.attachedSheet, "077 capture")
        try inspectReview(capture, name: "scan-capture", identifiers: ["scan.devices", "scan.cancel"])
        try outputTab(capture)
        check(capture.firstResponder === (try control("scan.cancel", NSButton.self)), "077 Tab reaches Cancel")
        try outputTab(capture, backward: true)
        check(capture.firstResponder === interrupted, "077 Shift-Tab returns to device choice")
        let escape = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: capture.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                keyCode: 53), "077 Escape event")
        check(capture.performKeyEquivalent(with: escape), "077 Escape cancels acquisition")
        try require(wait("077 cancel") { parent.attachedSheet == nil }, "077 acquisition dismissed")
        check(parent.firstResponder === editor.rotorTextView, "077 Cancel restores Source focus")
        check(!late.readSelection(from: board), "077 no late callback after Cancel")
        let invalid = try request(begin())
        board.clearContents()
        board.setString("not a scan", forType: .string)
        check(!invalid.readSelection(from: board), "077 no clipboard text or path accepted")
        try inspectReview(
            try requireValue(parent.attachedSheet, "077 invalid"), name: "scan-invalid",
            identifiers: ["scan.cancel"])
        try cancel()
        let button = try begin()
        let retired = try request(button)
        let receiver = try request(button)
        board.clearContents()
        board.setData(scan, forType: .pdf)
        let start = ProcessInfo.processInfo.systemUptime
        check(!retired.readSelection(from: board), "077 prior chooser cannot deliver to a new request")
        try require(receiver.readSelection(from: board), "077 simulated service PDF accepted")
        check(!receiver.readSelection(from: board), "077 accepts only one reply")
        try require(
            wait("077 scan review", timeout: 45) {
                let views = MarkdownDocumentLinkChecks.views(parent.attachedSheet?.contentView)
                let field = views.first { $0.identifier?.rawValue == "screenshot.text" } as? NSTextView
                return field?.isEditable == true
            },
            "077 Vision scan available for review")
        print("TIMING_MS 077 PDF to review", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        let review = try control("screenshot.text", NSTextView.self)
        check(
            review.string.uppercased().contains("HELLO") && parent.attachedSheet?.firstResponder === review,
            "077 Vision reads synthetic scan and focuses corrections")
        try inspectReview(
            try requireValue(parent.attachedSheet, "077 review"), name: "scan-review",
            identifiers: ["screenshot.text", "screenshot.cancel", "screenshot.insert"])
        let draftAction = try control("screenshot.insert", NSButton.self)
        let recognized = review.string
        let whitespace = " \t\n\u{00a0}"
        review.insertText(whitespace, replacementRange: NSRange(location: 0, length: review.string.utf16.count))
        check(
            !draftAction.isEnabled && review.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "077 whitespace-only correction disables New Draft")
        review.undoManager?.undo()
        check(
            review.string.utf8.elementsEqual(recognized.utf8) && draftAction.isEnabled,
            "077 local Undo restores the reading and draft action")
        review.undoManager?.redo()
        check(
            review.string.utf8.elementsEqual(whitespace.utf8) && !draftAction.isEnabled,
            "077 local Redo restores whitespace and disables New Draft")
        review.undoManager?.undo()
        check(
            review.string.utf8.elementsEqual(recognized.utf8) && draftAction.isEnabled
                && parent.attachedSheet?.firstResponder === review && editor.revision == revision
                && editor.utf8Data == Data(original.utf8),
            "077 second Undo restores the reading and New Draft with review focus and unchanged source")
        let corrected = "Correction 🌿\ne\u{301} שלום"
        review.insertText(corrected, replacementRange: NSRange(location: 0, length: review.string.utf16.count))
        check(tab.isActiveTab && editor.utf8Data == Data(original.utf8), "077 no creation before approval")
        try require(draftAction.title == "New Draft" && draftAction.isEnabled, "077 explicit draft action")
        draftAction.performClick(nil)
        let draft = try requireValue(tab.host.active?.document as? TextDocument, "077 active document")
        try require(draft !== doc, "077 independent draft")
        defer { draft.close() }
        check(
            draft.isEditedUntitled && draft.recoveryID != recovery && draft.editor.utf8Data == Data(corrected.utf8),
            "077 exact corrected text in untitled document")
        check(
            wait("077 automatic recovery", timeout: 10) {
                guard let passive = try? TextDocument.recovery.load(id: draft.recoveryID) else { return false }
                return passive.text.utf8.elementsEqual(corrected.utf8)
            }, "077 automatic recovery before Quit or another edit")
        try require(draft.holdForQuit(), "077 verify private recovery")
        defer { draft.releaseQuitHold() }
        let snapshot = try TextDocument.recovery.load(id: draft.recoveryID)
        check(snapshot.text.utf8.elementsEqual(corrected.utf8), "077 draft recovery round trip")
        check(
            doc.recoveryID == recovery && editor.revision == revision && editor.utf8Data == Data(original.utf8)
                && editor.readOnly && clipboard.changeCount == generation, "077 preserves source and clipboard")
    }

    private static func screenshotReview(root: URL) throws {
        let original = "ABC old\r\n"
        let (doc, tab) = try open("review.txt", original, in: root.appendingPathComponent("image-review"))
        let editor = tab.activeEditor
        let parent = try requireValue(tab.hostWindow, "screenshot parent")
        defer {
            FormPanel.visible.first { $0.window === parent.attachedSheet }?.close()
            doc.close()
        }
        _ = parent.makeFirstResponder(editor.rotorTextView)
        let menu = NSMenu(title: "Typing")
        let command = menu.addItem(
            withTitle: "Extract Screenshot Text…",
            action: #selector(EditorWindowController.extractScreenshotText(_:)), keyEquivalent: "")
        command.target = tab
        editor.readOnly = true
        check(!tab.validateMenuItem(command), "076 read-only Source unavailable")
        editor.readOnly = false
        check(tab.validateMenuItem(command), "076 writable Source command available")
        let palette = CommandDiscovery()
        let captured = try requireValue(palette.commands(in: menu).first, "screenshot palette command")
        try require(editor.setSelectionAnchor(7, caret: 4), "select backwards")
        check(
            captured.row.enabled && !palette.perform(captured, in: menu) && parent.attachedSheet == nil,
            "076 stale palette cannot start recognition")
        let pixels = try requireValue(
            CGContext(
                data: nil, width: 300, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage(),
            "image for deterministic review")
        let reading = ScreenshotReading(
            image: pixels,
            lines: [
                .init(text: "First", bounds: CGRect(x: 0.1, y: 0.75, width: 0.5, height: 0.15), confidence: 1),
                .init(text: "e\u{301} 👩‍💻", bounds: CGRect(x: 0.2, y: 0.3, width: 0.55, height: 0.2), confidence: 0.3)
            ])
        func control<T: NSView>(_ name: String, _ type: T.Type) throws -> T {
            let views = MarkdownDocumentLinkChecks.views(parent.attachedSheet?.contentView)
            return try requireValue(views.first { $0.identifier?.rawValue == "screenshot." + name } as? T, name)
        }
        func click(_ name: String, closes: Bool = false) throws {
            let button = try control(name, NSButton.self)
            try require(button.isEnabled, "screenshot action enabled: " + name)
            button.performClick(nil)
            if closes { try require(wait("close screenshot review") { parent.attachedSheet == nil }, "sheet closed") }
        }
        func start(_ run: @escaping @Sendable () async throws -> ScreenshotReading) throws {
            _ = parent.makeFirstResponder(editor.rotorTextView)
            let target = try requireValue(PasteInsertion(tab, markdown: false), "capture Source")
            ScreenshotReview(tab, target: target).show(in: parent, recognize: run)
        }
        func begin() throws -> NSTextView {
            try start { reading }
            let text = try control("text", NSTextView.self)
            try require(wait("editable review") { text.isEditable }, "screenshot completed")
            return text
        }
        let before = editor.revision
        let bitmap = try requireValue(
            CGContext(
                data: nil, width: 3200, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            "wide screenshot line")
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 3200, height: 32))
        bitmap.textPosition = CGPoint(x: 2780, y: 9)
        let ending = NSAttributedString(
            string: String(repeating: "pair ", count: 7) + "suffix",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: NSColor.black
            ])
        CTLineDraw(CTLineCreateWithAttributedString(ending), bitmap)
        let wide = try requireValue(bitmap.makeImage(), "wide pixels")
        let long = String(repeating: "pair ", count: 65) + "suffix"
        try start {
            ScreenshotReading(
                image: wide,
                lines: [
                    .init(text: long, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), confidence: 1)
                ], usedFastRecognition: true)
        }
        let wideText = try control("text", NSTextView.self)
        try require(wait("wide reading") { wideText.isEditable }, "wide review")
        let viewport = try control("viewport", NSScrollView.self)
        let sheet = try requireValue(parent.attachedSheet, "wide line review")
        sheet.setContentSize(sheet.contentMinSize)
        sheet.layoutIfNeeded()
        let warning = try control("caption", NSTextField.self)
        check(
            warning.stringValue.contains("limited language") && warning.stringValue.contains("missing spaces")
                && (warning.cell?.cellSize(forBounds: warning.bounds).height ?? 0) <= warning.bounds.height + 1,
            "076 quick reading discloses limits at minimum width")
        check(
            try control("location", NSTextField.self).stringValue == "Check line 1 of 1",
            "076 every fast reading needs review even at full confidence")
        let sourceLine = try control("original", NSTextField.self)
        check(sourceLine.isSelectable && sourceLine.stringValue.contains("suffix"), "076 complete original reading")
        check(
            sourceLine.accessibilityValue()?.contains("suffix") == true,
            "076 original accessibility value includes suffix")
        func key(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = []) throws {
            sheet.sendEvent(
                try requireValue(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: flags,
                        timestamp: 0, windowNumber: sheet.windowNumber, context: nil, characters: value,
                        charactersIgnoringModifiers: value, isARepeat: false, keyCode: code), "image key"))
        }
        try key(48, "\t", .shift)
        check(sourceLine.currentEditor() === sheet.firstResponder, "076 Shift-Tab reaches original reading")
        try key(48, "\t", .shift)
        let picture = try control("crop", NSImageView.self)
        print(
            "076 image focus", String(describing: sheet.firstResponder.map { type(of: $0) }), picture.frame,
            viewport.contentSize)
        check(sheet.firstResponder === picture, "076 Shift-Tab reaches image")
        try key(124, "\u{f703}")
        check(viewport.contentView.bounds.minX > 0, "076 keyboard pans a long line")
        try key(119, "\u{f72b}")
        check(viewport.contentView.bounds.maxX == viewport.documentView?.frame.maxX, "076 End reaches last pixels")
        try inspectReview(
            sheet, name: "quick-image-reading",
            identifiers: ["screenshot.text", "screenshot.cancel", "screenshot.insert"])
        try key(115, "\u{f729}")
        check(viewport.contentView.bounds.minX == 0, "076 Home restores initial pixels")
        try key(48, "\t")
        try key(48, "\t")
        check(sheet.firstResponder === wideText, "076 Tab returns to corrections")
        try click("whole")
        sheet.layoutIfNeeded()
        check(
            viewport.contentView.bounds.minX == 0 && viewport.documentView?.frame.width == viewport.contentSize.width,
            "076 Full Image returns to fit")
        try click("cancel", closes: true)
        let pending = Box<CheckedContinuation<ScreenshotReading, Never>?>(nil)
        try start { await withCheckedContinuation { pending.value = $0 } }
        try require(wait("entered recognition") { pending.value != nil }, "waiting for simulated return")
        check(
            (try control("cancel", NSButton.self)).title == "Stop" && !(try control("insert", NSButton.self)).isEnabled,
            "076 Stop before recognition, no insertion")
        try click("cancel", closes: true)
        let first = try begin()
        pending.value?.resume(returning: reading)
        settle(0.05)
        check(
            parent.attachedSheet === first.window && editor.revision == before,
            "076 stopped result cannot affect a newer review")
        let insert = try control("insert", NSButton.self)
        let cancel = try control("cancel", NSButton.self)
        let caption = try control("location", NSTextField.self)
        let crop = try control("crop", NSImageView.self)
        check(
            caption.stringValue == "Check line 2 of 2" && crop.image != nil && first.string == "First\ne\u{301} 👩‍💻",
            "076 uncertain line first with original crop and editable text")
        check(
            insert.title == "Replace Selection" && insert.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}"
                && first.window?.firstResponder === first && first.isEditable && !first.isRichText,
            "076 accessible initial focus, Escape and explicit replacement")
        try click("previous")
        check(
            caption.stringValue == "Image line 1 of 2" && !(try control("previous", NSButton.self)).isEnabled,
            "076 previous image line and first boundary")
        try click("next")
        try click("whole")
        check(
            caption.stringValue == "Full Image" && !(try control("next", NSButton.self)).isEnabled,
            "076 full image suspends navigation")
        first.insertText(String(repeating: "x", count: 65537), replacementRange: NSRange(location: 0, length: 0))
        check(first.string.hasPrefix("First"), "076 oversized correction refused")
        first.insertText("Corrected", replacementRange: NSRange(location: 0, length: 5))
        check(
            first.string.hasPrefix("Corrected") && editor.revision == before,
            "076 staged correction does not edit Source")
        try click("whole")
        let originalLine = try control("original", NSTextField.self)
        check(
            originalLine.stringValue.contains("👩‍💻") && first.string.hasPrefix("Corrected"),
            "076 changing the crop preserves corrections and identifies the original line")
        first.undoManager?.undo()
        check(first.string.hasPrefix("First") && editor.revision == before, "076 independent review Undo")
        try click("cancel", closes: true)
        check(
            editor.selectionAnchor == 7 && editor.selectionCaret == 4 && editor.utf8Data == Data(original.utf8),
            "076 Cancel keeps reversed selection and exact bytes")
        let staleText = try begin()
        try require(editor.setSelectionAnchor(0, caret: 0), "change selection")
        try click("insert")
        check(
            !(try control("insert", NSButton.self)).isEnabled && editor.revision == before,
            "076 stale destination refused")
        staleText.insertText("correct", replacementRange: NSRange(location: 0, length: 5))
        check(
            FormPanel.visible.first { $0.window === parent.attachedSheet }?.validation.stringValue.contains("Source")
                == true
                && staleText.string.hasPrefix("correct"), "076 editing after a stale refusal keeps an explanation")
        staleText.insertText(String(repeating: "x", count: 65537), replacementRange: NSRange(location: 0, length: 0))
        check(
            FormPanel.visible.first { $0.window === parent.attachedSheet }?.validation.stringValue.contains("Source")
                == true && staleText.string.hasPrefix("correct"), "076 rejected input preserves stale explanation")
        try click("cancel", closes: true)
        let over = try begin()
        over.string = String(repeating: "A", count: 65535) + "\n"
        try click("insert")
        check(parent.attachedSheet != nil && editor.revision == before, "076 CRLF expansion checked at commit")
        over.string = String(repeating: "a\r\n", count: 256)
        try click("insert")
        check(parent.attachedSheet != nil && editor.revision == before, "076 excessive corrected lines refused")
        over.string = "a\0b"
        try click("insert")
        check(parent.attachedSheet != nil && editor.revision == before, "076 corrected null refused")
        try click("cancel", closes: true)
        try doc.convertEncoding(to: "latin1")
        let unrepresentable = try begin()
        try click("insert")
        check(
            parent.attachedSheet != nil && unrepresentable.string.contains("👩‍💻") && editor.revision == before,
            "076 encoding refusal preserves corrections and Source")
        try click("cancel", closes: true)
        try doc.convertEncoding(to: "utf8")
        let services = try requireValue(EditorServices.current, "screenshot termination guard")
        _ = try begin()
        EditorServices.current?.reviewingTermination = { true }
        defer { EditorServices.current = services }
        try click("insert")
        check(editor.revision == before && parent.attachedSheet != nil, "076 Quit review prevents insertion")
        EditorServices.current = services
        try click("cancel", closes: true)
        let macros = try requireValue(EditorServices.current?.macros, "screenshot macro tests")
        _ = try begin()
        macros.startRecording()
        try click("insert")
        check(editor.revision == before && macros.recordingStatus == .recording, "076 commit protects a new recording")
        try click("cancel", closes: true)
        _ = parent.makeFirstResponder(editor.rotorTextView)
        check(!tab.canExtractScreenshotText, "076 cannot start during recording")
        rejects("076 no macro step", message: "No supported editing actions were recorded.") {
            _ = try macros.finishRecording()
        }
        try require(editor.setSelectionAnchor(7, caret: 4), "restore reversed selection")
        let review = try begin()
        review.insertText("NEW", replacementRange: NSRange(location: 0, length: 5))
        try click("insert", closes: true)
        let expected = Data("ABC NEW\r\ne\u{301} 👩‍💻\r\n".utf8)
        check(editor.utf8Data == expected, "076 exact corrected selection with destination line endings")
        editor.executeCommand(undo)
        check(editor.utf8Data == Data(original.utf8), "076 one Undo restores exact bytes")
        editor.executeCommand(redo)
        check(editor.utf8Data == expected, "076 Redo reproduces corrected text")
        editor.executeCommand(undo)
        try start { throw ScreenshotRecognition.Failure.noText }
        try require(
            wait("recognition error") { (try? control("cancel", NSButton.self).title) == "Cancel" },
            "error delivered")
        check(
            !(try control("insert", NSButton.self)).isEnabled && editor.utf8Data == Data(original.utf8),
            "076 empty result has no edit")
        try click("cancel", closes: true)
    }

    private static func collectExcerpts(root: URL) throws {
        let folder = root.appendingPathComponent("excerpts")
        let passage = "e\u{301} 👩‍💻\n$1 literal\rالعربية"
        let (source, from) = try open("from.txt", passage, in: folder)
        let window = try requireValue(from.hostWindow, "excerpt workspace")
        let reader = from.activeEditor
        _ = window.makeFirstResponder(reader.rotorTextView)
        reader.readOnly = true
        check(!from.canReviewExcerpts && !from.canCollectExcerpt, "empty collection and caret are ineligible")
        try require(reader.setSelectionAnchor(reader.byteLength, caret: 0), "read-only backward excerpt")
        let revision = reader.revision
        let board = NSPasteboard.withUniqueName()
        board.setString("unchanged", forType: .string)
        let generation = board.changeCount
        let prior = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        var accesses = 0
        effects.generalPasteboard = {
            accesses += 1
            return board
        }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = prior
            board.releaseGlobally()
            if !source.isClosed { source.close() }
        }
        try require(from.canCollectExcerpt, "read-only selection can be collected")
        from.collectExcerpt(nil)
        from.collectExcerpt(nil)
        check(
            reader.revision == revision && reader.selectionAnchor == reader.byteLength && reader.selectionCaret == 0
                && reader.utf8Data == Data(passage.utf8) && reader.readOnly,
            "repeated collection preserves the exact source and selection")

        let original = "ABC old\r\n"
        let (document, tab) = try open("to.txt", original, in: folder)
        defer { document.close() }
        source.close()
        let editor = tab.activeEditor
        _ = window.makeFirstResponder(editor.rotorTextView)
        try require(editor.setSelectionAnchor(0, caret: 3), "select second passage in another tab")
        tab.collectExcerpt(nil)
        let discovery = CommandDiscovery()
        let menu = NSMenu(title: "Copy Options")
        for action in [SourceAction.collect, .excerpts] {
            let item = action.item()
            item.target = tab
            menu.addItem(item)
        }
        let captured = discovery.commands(in: menu)
        try require(captured.count == 2 && captured.allSatisfy { $0.row.enabled }, "enabled excerpt palette commands")
        let context =
            editor.sourceActions?().filter {
                $0.action == #selector(EditorWindowController.collectExcerpt(_:))
                    || $0.action == #selector(EditorWindowController.reviewExcerpts(_:))
            } ?? []
        try require(editor.setSelectionAnchor(7, caret: 4), "select replacement backwards")
        check(context.count == 2 && context.allSatisfy { !tab.validateMenuItem($0) }, "stale excerpt context refused")
        check(
            captured.allSatisfy { !discovery.perform($0, in: menu) } && window.attachedSheet == nil,
            "stale excerpt palette cannot switch passages")
        defer {
            if let sheet = window.attachedSheet, sheet.identifier?.rawValue == "excerpts.review" {
                FormPanel.visible.first { $0.window === sheet }?.close()
            }
        }
        func control<T: NSView>(_ name: String, _ type: T.Type) throws -> T {
            let views = MarkdownDocumentLinkChecks.views(window.attachedSheet?.contentView)
            return try requireValue(views.first { $0.identifier?.rawValue == "excerpts." + name } as? T, name)
        }
        @discardableResult func begin(_ count: Int) throws -> NSWindow {
            _ = window.makeFirstResponder(editor.rotorTextView)
            try require(tab.canReviewExcerpts, "collection available for review")
            tab.reviewExcerpts(nil)
            let sheet = try requireValue(window.attachedSheet, "excerpt sheet")
            try require(sheet.identifier?.rawValue == "excerpts.review", "owned excerpt review")
            try require(try control("table", NSTableView.self).numberOfRows == count, "expected \(count) excerpts")
            return sheet
        }
        func click(_ name: String, closes: Bool = false) throws {
            let button = try control(name, NSButton.self)
            try require(button.isEnabled, "enabled excerpt action " + name)
            button.performClick(nil)
            if closes {
                try require(wait("finish " + name, timeout: 4) { window.attachedSheet == nil }, "review closed")
            }
        }
        func choose(_ index: Int) throws {
            let menu = try control("separator", NSPopUpButton.self)
            let action = try requireValue(menu.action, "separator action")
            menu.selectItem(at: index)
            try require(NSApp.sendAction(action, to: menu.target, from: menu), "change separator")
        }
        func expect(_ text: String) throws {
            let preview = try control("preview", NSTextView.self)
            check(
                !preview.isEditable && preview.string.utf8.elementsEqual(text.utf8), "exact read-only excerpt preview")
        }
        let sheet = try begin(3)
        let table = try control("table", NSTableView.self)
        let insert = try control("insert", NSButton.self)
        let cancel = try control("cancel", NSButton.self)
        let preview = try control("preview", NSTextView.self)
        check(
            table.accessibilityLabel()?.isEmpty == false && preview.accessibilityLabel()?.isEmpty == false
                && cancel.keyEquivalent == "\u{1b}" && insert.keyEquivalent != "\r"
                && insert.title == "Replace Selection",
            "named excerpt controls, Escape and explicit selection replacement")
        check(sheet.firstResponder === table, "excerpt order receives initial keyboard focus")
        try outputTab(sheet, backward: true)
        check(sheet.firstResponder === insert, "Shift-Tab reaches selection replacement")
        try outputTab(sheet)
        check(sheet.firstResponder === table, "Tab returns to excerpt order")
        try expect([passage, passage, "ABC"].joined(separator: "\r\n"))
        try inspectReview(
            sheet, name: "excerpts",
            identifiers: [
                "excerpts.up", "excerpts.down", "excerpts.remove", "excerpts.clear", "excerpts.separator",
                "excerpts.cancel", "excerpts.done", "excerpts.insert"
            ])
        table.selectRowIndexes([2], byExtendingSelection: false)
        try click("up")
        try choose(3)
        try expect([passage, "ABC", passage].joined(separator: "\r\n\r\n"))
        try click("clear")
        check(table.numberOfRows == 0 && !insert.isEnabled, "staged Clear empties the list and disables insertion")
        let done = try control("done", NSButton.self)
        let notice = try control("notice", NSTextField.self)
        check(
            done.hasDestructiveAction && done.keyEquivalent.isEmpty && notice.stringValue.contains("3 excerpts"),
            "Clear is reviewed and Return cannot commit it")
        try click("cancel", closes: true)
        check(
            editor.selectionAnchor == 7 && editor.selectionCaret == 4 && editor.utf8Data == Data(original.utf8),
            "Cancel preserves selection and destination")
        try begin(3)
        try expect([passage, passage, "ABC"].joined(separator: "\r\n"))
        try control("table", NSTableView.self).selectRowIndexes([2], byExtendingSelection: false)
        try click("up")
        try choose(1)
        let joined = [passage, "ABC", passage].joined(separator: " ")
        try expect(joined)
        try click("insert", closes: true)
        check(editor.utf8Data == Data(("ABC " + joined + "\r\n").utf8), "one exact literal replacement across tabs")
        editor.executeCommand(undo)
        check(editor.utf8Data == Data(original.utf8), "one Undo restores the destination")
        try require(editor.setSelectionAnchor(0, caret: 0), "new insertion point")
        try begin(3)
        try choose(0)
        try expect(passage + "ABC" + passage)
        let beforeStale = editor.revision
        try require(editor.setSelectionAnchor(1, caret: 1), "move caret during review")
        try click("insert")
        try choose(1)
        check(!(try control("insert", NSButton.self)).isEnabled, "stale excerpt target disables insertion")
        check(editor.revision == beforeStale && editor.utf8Data == Data(original.utf8), "stale insertion refused")
        try click("cancel", closes: true)
        try document.convertEncoding(to: "latin1")
        try begin(3)
        try click("insert")
        check(
            window.attachedSheet != nil && editor.revision == beforeStale && editor.utf8Data == Data(original.utf8),
            "unrepresentable excerpts leave the document and review intact")
        try click("cancel", closes: true)
        try document.convertEncoding(to: "utf8")
        let macros = try requireValue(EditorServices.current?.macros, "excerpt macro guard")
        _ = window.makeFirstResponder(editor.rotorTextView)
        macros.startRecording()
        try begin(3)
        check(
            !(try control("insert", NSButton.self)).isEnabled && macros.recordingStatus == .recording,
            "excerpt review protects an active macro")
        try click("cancel", closes: true)
        rejects("excerpt review records no macro step", message: "No supported editing actions were recorded.") {
            _ = try macros.finishRecording()
        }
        try begin(3)
        let saved = tab.host.excerpts
        try require(tab.host.excerpts.add("new"), "simulate independent list update")
        try click("insert")
        try choose(1)
        check(!(try control("insert", NSButton.self)).isEnabled, "separator change cannot revive a stale collection")
        let staleDone = try control("done", NSButton.self)
        check(
            editor.revision == beforeStale && tab.host.excerpts.items.last == "new" && !staleDone.isEnabled,
            "stale collection cannot overwrite a newer list")
        try click("cancel", closes: true)
        tab.host.excerpts = saved
        editor.readOnly = true
        try begin(3)
        check(!(try control("insert", NSButton.self)).isEnabled, "read-only review cannot insert")
        try control("table", NSTableView.self).selectRowIndexes([1], byExtendingSelection: false)
        try click("remove")
        let removal = try control("notice", NSTextField.self)
        check(
            removal.stringValue.contains("1 excerpt") && !removal.stringValue.contains("1 excerpts"),
            "single removal notice")
        try click("done", closes: true)
        try begin(2)
        try choose(0)
        try expect(passage + passage)
        try click("clear")
        try click("done", closes: true)
        editor.readOnly = false
        _ = window.makeFirstResponder(editor.rotorTextView)
        check(!tab.canReviewExcerpts && editor.revision == beforeStale, "Done commits only collection changes")

        // Each half is 32 KiB. One more ASCII byte or any separator exceeds the output limit.
        let half = String(repeating: "é\nx", count: 8192)
        try require(editor.setSelectionAnchor(0, caret: 0) && editor.replaceSelection(half), "limit fixture")
        try require(editor.setSelectionAnchor(0, caret: half.utf8.count), "half the UTF-8 capacity")
        tab.collectExcerpt(nil)
        tab.collectExcerpt(nil)
        try require(editor.setSelectionAnchor(half.utf8.count, caret: half.utf8.count + 1), "extra ASCII byte")
        check(!tab.canCollectExcerpt, "one extra byte would exceed the collection limit")
        tab.collectExcerpt(nil)
        try begin(2)
        try choose(1)
        check(!(try control("insert", NSButton.self)).isEnabled, "separators count against the UTF-8 limit")
        try choose(0)
        try expect(half + half)
        check(try control("insert", NSButton.self).isEnabled, "exactly 65,536 bytes fit without a separator")
        try click("clear")
        try click("done", closes: true)
        _ = window.makeFirstResponder(editor.rotorTextView)
        try require(editor.setSelectionAnchor(half.utf8.count, caret: half.utf8.count + 1), "collect ASCII byte")
        for _ in 0..<64 { tab.collectExcerpt(nil) }
        check(!tab.canCollectExcerpt, "a sixty-fifth excerpt is disallowed even when bytes remain")
        tab.collectExcerpt(nil)
        try begin(64)
        try choose(0)
        try expect(String(repeating: "A", count: 64))
        try click("clear")
        try click("done", closes: true)
        check(
            accesses == 0 && board.changeCount == generation && board.string(forType: .string) == "unchanged",
            "collection, review and insertion neither request nor modify the clipboard")
        check(
            try Data(contentsOf: folder.appendingPathComponent("to.txt")) == Data(original.utf8)
                && Data(contentsOf: folder.appendingPathComponent("from.txt")) == Data(passage.utf8),
            "collection and insertion never save either file")
    }

    private static func dropAsReference(root: URL) throws {
        let folder = root.appendingPathComponent("drop-reference", isDirectory: true)
        let (document, tab) = try open("reference.md", "é after\n", in: folder)
        let editor = tab.activeEditor
        defer { document.close() }
        try document.read(
            from: try requireValue(document.fileURL, "saved Markdown base"), ofType: TextDocument.plainTextType)
        try require(document.diskReadIdentity != nil, "disk admission records the reference base identity")
        let file = folder.appendingPathComponent("a [b] #.txt")
        try Data([0, 0xff]).write(to: file, options: .withoutOverwriting)
        let window = try requireValue(tab.hostWindow, "reference sheet parent")
        _ = window.makeFirstResponder(editor)
        try require(editor.setSelectionAnchor(3, caret: 8), "selection separate from drop")
        func begin() throws -> NSWindow {
            try require(tab.canDropFileReference(in: editor), "eligible Markdown source reference target")
            tab.reviewDroppedFileReference(file, at: 2, in: editor)
            wait("owned file reference sheet") { window.attachedSheet != nil }
            return try requireValue(window.attachedSheet, "file reference review")
        }
        func button(_ action: String, in sheet: NSWindow) throws -> NSButton {
            try requireValue(
                MarkdownDocumentLinkChecks.views(sheet.contentView).compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "fileReference." + action
                }, "file reference action " + action)
        }
        let sheet = try begin()
        let cancel = try button("cancel", in: sheet)
        try inspectReview(
            sheet, name: "file-reference",
            identifiers: ["fileReference.cancel", "fileReference.open", "fileReference.path", "fileReference.link"])
        check(cancel.keyEquivalent == "\u{1b}", "reference review can be canceled by Escape")
        let revision = editor.revision
        cancel.performClick(nil)
        wait("reference cancellation") { window.attachedSheet == nil }
        check(
            editor.revision == revision && editor.selectionAnchor == 3 && editor.selectionCaret == 8,
            "cancel leaves the exact selection and editor unchanged")
        let next = try begin()
        let link = try button("link", in: next)
        try require(link.isEnabled, "a verified saved file provides a relative base")
        link.performClick(nil)
        try require(
            wait("relative reference inserted", timeout: 8) { window.attachedSheet == nil }, "insert closes the review")
        check(
            editor.text == "é[a \\[b\\] #.txt](a%20%5Bb%5D%20%23.txt) after\n",
            "insert binds to the captured UTF-8 drop offset rather than the unrelated selection")
        check(
            NSDocumentController.shared.document(for: file) == nil && (try? Data(contentsOf: file)) == Data([0, 0xff]),
            "referencing leaves the binary target unopened and its bytes intact")
        editor.executeCommand(undo)
        check(editor.text == "é after\n", "one Undo restores the original reference source")
        let stale = try begin()
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("original-reference.txt"))
        try Data([0xff, 0]).write(to: file, options: .withoutOverwriting)
        try button("path", in: stale).performClick(nil)
        wait("changed file refused") {
            MarkdownDocumentLinkChecks.views(stale.contentView).compactMap { $0 as? NSTextField }
                .contains { !$0.isHidden && $0.stringValue.contains("file changed") }
        }
        check(editor.text == "é after\n", "a replacement cannot authorize the reviewed path insertion")
        try button("cancel", in: stale).performClick(nil)
        wait("stale review dismissed") { window.attachedSheet == nil }
    }

    private static func untitledSpreadsheet() throws {
        let document = DocumentFactory.makeUntitled()
        let tab = try requireValue(document.presentation, "untitled tab")
        defer { document.close() }
        let editor = tab.activeEditor
        let cells = "Name\tCode\r\nTea\t001"
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        board.setString(cells, forType: .tabularText)
        let window = try requireValue(tab.hostWindow, "workspace window")
        window.contentView?.layoutSubtreeIfNeeded()
        try require(tab.viewMode == .source && editor.byteLength == 0, "new empty document in Source")
        // Dispatch through the window. Asking the text view for its menu directly misses
        // an undersized document view, where blank space actually belongs to the clip view.
        for controlClick in [false, true] {
            let point = editor.convert(NSPoint(x: editor.bounds.width * 0.8, y: editor.bounds.midY), to: nil)
            let down = try requireValue(
                NSEvent.mouseEvent(
                    with: controlClick ? .leftMouseDown : .rightMouseDown, location: point,
                    modifierFlags: controlClick ? [.control] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                "context click in blank source space")
            let menu = try trackedMenu { window.sendEvent(down) }
            let through = try requireValue(menu.item(withTitle: "Paste Through")?.submenu, "blank editor Paste Through")
            check(
                ["Cut", "Copy", "Paste"].allSatisfy { menu.item(withTitle: $0) != nil }
                    && menu.item(withTitle: "Cut")?.isEnabled == false
                    && menu.item(withTitle: "Copy")?.isEnabled == false,
                "the blank source menu offers clipboard commands and disables Cut and Copy without a selection")
            check(
                SourceAction.allCases.allSatisfy { menu.item(withTitle: $0.item().title) == nil },
                "an untitled blank source omits unavailable share and copy options")
            let style: MarkdownTablePasteStyle = controlClick ? .withoutHeaders : .withHeaders
            let index = through.indexOfItem(withTitle: style.rawValue)
            try require(index >= 0, "blank source offers the chosen spreadsheet paste")
            let item = through.items[index]
            let action = try requireValue(item.action, "spreadsheet paste action")
            // This accessory test window may be open while another application owns the keyboard.
            // Use its actual first responder to dispatch the command from the clicked source pane.
            try require(
                tab.validateMenuItem(item) && window.firstResponder?.tryToPerform(action, with: item) == true,
                "the clicked source pane handles the spreadsheet paste")
            try require(
                wait("contextual paste in Source") { editor.text.contains("| --- |") },
                "spreadsheet paste edits the new document before opening Preview")
            let firstRow = controlClick ? "|  |  |" : "| Name | Code |"
            check(
                editor.text.hasPrefix(firstRow) && editor.text.contains("| Tea | 001 |") && document.fileURL == nil,
                "the untitled document contains the chosen header and original cell values")
            _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
            try require(editor.text.isEmpty, "one Undo restores the empty document")
        }
        editor.text = cells
        tab.setViewMode(.both)
        waitCurrent(tab, "raw spreadsheet rows")
        check(
            !tab.currentMarkdownPage && !tab.canSharePreviewPDF, "003 an untitled TSV grid cannot share a Markdown PDF")
        let table = try requireValue(tab.previewCoordinator?.pane.tablePresenter?.table, "untitled TSV table")
        check(
            table.rowCount == 2 && table.row(1) == ["Tea", "001"] && editor.text == cells && document.fileURL == nil,
            "ordinary tab-separated text previews as a grid in memory")
        let content = try requireValue(
            descendants(of: editor, as: NSView.self).first {
                String(describing: type(of: $0)) == "TTContentView"
            }, "source text view")
        let click = try requireValue(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: content.convert(NSPoint(x: 40, y: 8), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1), "right click")
        _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
        window.makeFirstResponder(tab.previewCoordinator?.pane.focusView)
        let menu = try requireValue(content.menu(for: click), "source contextual menu")
        let through = try requireValue(menu.item(withTitle: "Paste Through")?.submenu, "context Paste Through")
        check(
            window.firstResponder === content && editor.selectedText == cells
                && menu.item(withTitle: "Cut")?.isEnabled == true && menu.item(withTitle: "Copy")?.isEnabled == true
                && menu.item(withTitle: "Paste") != nil,
            "right-click targets the source pane, preserves the selection and includes native Cut, Copy and Paste")
        check(
            menu.item(withTitle: "Share Selection…")?.target === tab
                && menu.item(withTitle: "Copy for This Mac Only")?.target === tab
                && !menu.items.contains { $0.action == #selector(EditorWindowController.copyLinkToThisLine(_:)) },
            "an untitled selection offers sharing and local copy without a file link")
        let items = through.items.prefix(2)
        check(
            items.map(\.title) == [
                MarkdownTablePasteStyle.withHeaders.rawValue, MarkdownTablePasteStyle.withoutHeaders.rawValue
            ],
            "both header choices are reachable from the contextual menu")
        for (index, item) in items.enumerated() {
            _ = editor.setSelectionAnchor(0, caret: editor.byteLength)
            let action = try requireValue(item.action, "table paste action")
            try require(
                tab.validateMenuItem(item) && NSApp.sendAction(action, to: tab, from: item), "invoke context paste")
            try require(wait("converted cells") { editor.text.contains("| --- |") }, "table reaches source")
            waitCurrent(tab, "untitled Markdown table")
            let web = tab.previewCoordinator?.pane.webPresenter?.webView
            check(
                script(web, "document.querySelectorAll('thead').length") as? Int == (index == 0 ? 1 : 0)
                    && script(web, "document.querySelector('tbody tr:last-child td:last-child').textContent") as? String
                        == "001"
                    && document.fileURL == nil, "the chosen headers and cell values render without saving")
            _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
            check(editor.text == cells, "one Undo restores the unconverted spreadsheet")
        }
    }

    // MARK: Mode round trip

    private static func modeRoundTrip(root: URL, app: AppDelegate) throws {
        let lines = (1...400).map { "Line \($0) of the round trip document" }.joined(separator: "\n") + "\n"
        let (document, tab) = try open(
            "roundtrip.md", "# Round trip\n\n" + lines, in: root.appendingPathComponent("round"))
        let editor = tab.primaryEditor
        // Three edits make Undo history; one Undo leaves a Redo step as well.
        var states = [editor.text]
        for word in ["first ", "second ", "third "] {
            _ = editor.setSelectionAnchor(0, caret: 0)
            _ = editor.replaceSelection(word)
            states.append(editor.text)
        }
        check(editor.executeCommand(undo) && editor.text == states[2], "fixture: one Undo leaves two edits and a Redo")
        tab.clone(nil)
        let clone = try requireValue(tab.secondary, "fixture: clone split open")
        _ = editor.setSelectionAnchor(40, caret: 95)
        editor.scrollTo(documentLine: 120, subline: 0)
        _ = clone.setSelectionAnchor(300, caret: 310)
        clone.scrollTo(documentLine: 250, subline: 0)
        window(of: tab)?.makeFirstResponder(editor)
        settle(0.1)

        struct Snapshot: Equatable {
            var bytes: Data, revision: UInt, modified: Bool
            var anchor: Int, caret: Int, top: Int, cloneAnchor: Int, cloneCaret: Int, cloneTop: Int
            var url: URL?, documentCount: Int, undoName: String?, redoName: String?
        }
        func snapshot() -> Snapshot {
            Snapshot(
                bytes: editor.utf8Data, revision: editor.revision, modified: editor.modified,
                anchor: editor.selectionAnchor, caret: editor.selectionCaret, top: editor.firstVisibleLine,
                cloneAnchor: clone.selectionAnchor, cloneCaret: clone.selectionCaret, cloneTop: clone.firstVisibleLine,
                url: document.fileURL, documentCount: NSDocumentController.shared.documents.count,
                undoName: editor.historyName(redo: false), redoName: editor.historyName(redo: true))
        }
        let before = snapshot()
        check(
            before.top == 120 && before.cloneTop == 250,
            "fixture: both panes are scrolled (\(before.top), \(before.cloneTop))")
        let items = try viewModeItems()
        var intact = true, sawHiddenSource = true, sawPane = true
        for round in 0..<50 {
            // Alternate the two ways in: the menu command and the direct call.
            if round % 2 == 0 { tab.setDocumentViewMode(items[2]) } else { tab.setViewMode(.both) }
            intact = intact && tab.viewMode == .both && tab.secondary === clone && !tab.split.isHidden
            sawPane = sawPane && tab.viewContainer.preview != nil
            if round % 2 == 0 { tab.setDocumentViewMode(items[1]) } else { tab.setViewMode(.preview) }
            intact = intact && tab.viewMode == .preview && tab.secondary === clone && snapshot() == before
            sawHiddenSource = sawHiddenSource && tab.split.isHidden && tab.split.superview === tab.viewContainer
            if round % 2 == 0 { tab.setDocumentViewMode(items[0]) } else { tab.setViewMode(.source) }
            intact = intact && tab.viewMode == .source && tab.secondary === clone && tab.previewCoordinator == nil
            if round == 10 || round == 30 { settle(0.05) }
        }
        check(
            intact, "50 rounds of Source, Both, Preview, Source keep the clone split and the tab's state at every step")
        check(sawPane && sawHiddenSource, "Preview hides the source without removing it; Both shows a preview pane")
        let after = snapshot()
        check(after.bytes == before.bytes, "the document's bytes are identical after 50 rounds")
        check(
            after.revision == before.revision && after.modified == before.modified,
            "its revision and edited state are unchanged")
        check(
            after.anchor == before.anchor && after.caret == before.caret && after.top == before.top,
            "the selection and first visible line of the source are unchanged")
        check(
            after.cloneAnchor == before.cloneAnchor && after.cloneCaret == before.cloneCaret
                && after.cloneTop == before.cloneTop && tab.secondary === clone && clone.sharesDocument(with: editor),
            "the clone split is intact, with its own selection and scroll position")
        check(
            after.url == before.url && document.presentation === tab && tab.primaryEditor === editor
                && document.editor === editor && after.documentCount == before.documentCount,
            "the file, the document and its editor are the same objects; no other document was made")
        check(
            after.undoName == before.undoName && after.redoName == before.redoName, "Undo and Redo name the same steps")
        check(editor.executeCommand(undo) && editor.text == states[1], "Undo steps back exactly one edit")
        check(editor.executeCommand(undo) && editor.text == states[0], "and exactly one more")
        check(
            editor.executeCommand(redo) && editor.text == states[1] && editor.executeCommand(redo)
                && editor.text == states[2] && editor.executeCommand(redo) && editor.text == states[3],
            "Redo steps forward through all three edits, the one undone before the rounds included")

        // Focus and commands while the source is hidden.
        tab.setViewMode(.preview)
        waitCurrent(tab, "round trip preview")
        let pane = try requireValue(tab.previewCoordinator?.pane, "preview pane")
        let web = try requireValue(pane.webPresenter?.webView, "web view")
        check(
            (window(of: tab)?.firstResponder as? NSView)?.isDescendant(of: pane) == true,
            "Preview moves the keyboard to the preview")
        check(tab.keyboardFocusView === web, "a tab showing Preview takes the keyboard in its preview when activated")
        let sourceZoom = editor.zoomLevel, sourceRevision = editor.revision
        let viewMenu = try requireValue(NSApp.mainMenu?.item(withTitle: "View")?.submenu, "View menu")
        let zoomIn = try requireValue(viewMenu.item(withTitle: "Zoom In"), "Zoom In")
        tab.command(zoomIn)
        check(
            web.pageZoom == 1.1 && editor.zoomLevel == sourceZoom && tab.previewHasFocus,
            "Preview zoom leaves hidden Source alone")
        try tab.perform(command: "zoomOut")
        check(web.pageZoom == 1, "Preview zoom out")
        for _ in 0..<24 { try tab.perform(command: "zoomIn") }
        check(!tab.validateMenuItem(zoomIn) && web.pageZoom == 3, "Zoom In disabled at the upper limit")
        app.actualSize(nil)
        check(
            web.pageZoom == 1 && editor.revision == sourceRevision && tab.validateMenuItem(zoomIn),
            "Actual Size resets the page without editing")
        let beforeCommand = editor.text
        _ = editor.setSelectionAnchor(0, caret: 5)
        try tab.perform(command: "transform.invertCase")
        check(
            editor.text != beforeCommand && editor.text.hasPrefix("THIRD second"),
            "a text-changing command still acts on the document while only the preview shows")
        check(
            web.tryToPerform(NSSelectorFromString("undo:"), with: nil) && editor.text == beforeCommand,
            "Undo from the preview's keyboard focus undoes that command in the document")
        check(
            web.tryToPerform(NSSelectorFromString("redo:"), with: nil) && editor.text != beforeCommand,
            "and Redo applies it again")
        _ = editor.executeCommand(undo)
        tab.showFind(nil)
        check(
            tab.viewMode == .both && tab.findBarVisible && !tab.split.isHidden,
            "Find shows the source beside the preview first")
        tab.hideFind(nil)
        tab.setViewMode(.preview)
        check(!tab.findBarVisible, "Preview closes the find bar, which acts on the hidden source")
        tab.goToLine(nil)
        check(tab.viewMode == .both, "Go to Line shows the source beside the preview first")
        tab.setViewMode(.preview)
        check(!tab.goToLineBarVisible, "Preview closes Go to Line, which acts on the hidden source")
        app.searchController.showSearch(nil)
        check(tab.viewMode == .both, "Find and Replace shows the source beside the preview first")
        app.searchController.window?.orderOut(nil)

        // In Both, choosing Both again moves the keyboard between the two panes (DS-73).
        window(of: tab)?.makeFirstResponder(editor)
        tab.setDocumentViewMode(items[2])
        check(
            tab.previewHasFocus && tab.viewMode == .both, "View > Both while in Both moves the keyboard to the preview")
        try tab.perform(command: "zoomIn")
        check(tab.previewZoomPercent == 110 && editor.zoomLevel == sourceZoom, "Both zooms the focused Preview")
        tab.setDocumentViewMode(items[2])
        check(!tab.previewHasFocus && tab.activeEditor === editor, "and back to the source")
        try tab.perform(command: "zoomIn")
        check(tab.previewZoomPercent == 110 && editor.zoomLevel == sourceZoom + 1, "Both zooms the focused Source")
        document.close()
    }

    private static func window(of tab: EditorWindowController) -> NSWindow? { tab.hostWindow }

    // MARK: Markdown

    private static func click(_ selector: String, in web: WKWebView, right: Bool = false) throws {
        let window = try requireValue(web.window, "owned preview window")
        let js =
            "var r=document.querySelector('\(selector)').getBoundingClientRect(); [r.left+r.width/2,r.top+r.height/2]"
        let coord = try requireValue(script(web, js) as? [Double], "preview control coordinates")
        let point = web.convert(
            NSPoint(x: coord[0], y: web.isFlipped ? coord[1] : web.bounds.height - coord[1]), to: nil)
        let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in types {
            let event = try requireValue(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1), "owned preview click")
            switch type {
            case .rightMouseDown: web.rightMouseDown(with: event)
            case .rightMouseUp: web.rightMouseUp(with: event)
            case .leftMouseDown: web.mouseDown(with: event)
            default: web.mouseUp(with: event)
            }
        }
    }

    private static func press(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], duration: TimeInterval = 0,
        in web: WKWebView
    ) throws {
        let window = try requireValue(web.window, "owned preview window")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try requireValue(
                NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code),
                "owned preview keystroke")
            if type == .keyDown {
                web.keyDown(with: event)
                if duration > 0 { settle(duration) }
            } else {
                web.keyUp(with: event)
            }
        }
    }

    private static func trackedMenu(
        keys: [(String, UInt16)] = [], in window: NSWindow? = nil, _ trigger: () throws -> Void
    ) throws -> NSMenu {
        @MainActor final class MenuObserver: NSObject {
            var menu: NSMenu?
            var keys: [(String, UInt16)] = []
            weak var window: NSWindow?
            @objc func began(_ note: Notification) {
                menu = note.object as? NSMenu
                let timer = Timer(
                    timeInterval: 0.05, target: self, selector: #selector(chooseOrDismiss), userInfo: nil,
                    repeats: false)
                RunLoop.main.add(timer, forMode: .common)
            }
            @objc func chooseOrDismiss() {
                guard !keys.isEmpty, let window else {
                    dismiss()
                    return
                }
                for (characters, code) in keys {
                    for kind in [NSEvent.EventType.keyDown, .keyUp] {
                        guard
                            let event = NSEvent.keyEvent(
                                with: kind, location: .zero, modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime,
                                windowNumber: window.windowNumber, context: nil, characters: characters,
                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
                        else {
                            dismiss()
                            return
                        }
                        NSApp.postEvent(event, atStart: false)
                    }
                }
                // A fixture failure must never leave a native menu tracking in the check client.
                RunLoop.main.add(
                    Timer(timeInterval: 1, target: self, selector: #selector(dismiss), userInfo: nil, repeats: false),
                    forMode: .common)
            }
            @objc func dismiss() { menu?.cancelTrackingWithoutAnimation() }
        }
        let observer = MenuObserver()
        observer.keys = keys
        observer.window = window
        NotificationCenter.default.addObserver(
            observer, selector: #selector(MenuObserver.began(_:)),
            name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { NotificationCenter.default.removeObserver(observer) }
        try trigger()
        wait("native contextual menu", timeout: 4) { observer.menu != nil }
        return try requireValue(observer.menu, "tracked contextual menu")
    }

    private static func checkTableCopy(_ menu: NSMenu, expected: String, editor: TTEditor) throws {
        let board = NSPasteboard.withUniqueName()
        let previous = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previous
            board.releaseGlobally()
        }
        let revision = editor.revision
        let copy = try requireValue(menu.item(withTitle: "Copy Table for Excel"), "table copy command")
        try require(
            copy.isEnabled && NSApp.sendAction(copy.action!, to: copy.target, from: copy), "copy rendered table")
        wait("table on the private clipboard") { board.string(forType: .tabularText) != nil }
        check(
            board.string(forType: .tabularText) == expected && board.string(forType: .string) == expected
                && editor.revision == revision, "copy sends visible cells as Excel and plain text without an edit")
    }

    private static func insertInMarkdownTable(root: URL) throws {
        let original = "|  |  |\r\n| --- | :---: |\r\n| café | 001 |\r\n| next | 002 |"
        let (doc, tab) = try open("Table insertion.md", original, in: root)
        defer { doc.close() }
        try require(tab.setViewMode(.preview), "show a headerless Markdown table")
        waitCurrent(tab, "table ready for insertion")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "table preview")
        let editor = tab.activeEditor
        func menu(for selector: String) throws -> NSMenu {
            try trackedMenu { try click(selector, in: web, right: true) }
        }
        let window = try requireValue(web.window, "owned table window")
        window.makeFirstResponder(web)
        try press("\t", code: 48, in: web)
        try require(
            wait("Tab enters the table") {
                script(web, "document.activeElement === document.querySelector('td')") as? Bool == true
            },
            "Tab reaches the first table cell without a pointer")
        try press("\u{f703}", code: 124, in: web)
        let focusedCell = "document.activeElement === document.querySelector('tbody tr:first-child td:last-child')"
        try require(
            wait("Right Arrow chooses the second cell") { script(web, focusedCell) as? Bool == true },
            "Right Arrow moves across a row")
        try press("\r", code: 36, in: web)
        try require(
            wait("Return opens the cell") { script(web, "document.activeElement.value === '001'") as? Bool == true },
            "Return edits the focused cell")
        let revision = editor.revision
        try press("7", code: 26, in: web)
        try require(
            wait("type into the cell") { script(web, "document.activeElement.value === '7'") as? Bool == true },
            "the draft receives the keystroke")
        try press("\u{1b}", code: 53, in: web)
        try require(
            wait("Escape restores the same cell") { script(web, focusedCell) as? Bool == true },
            "Escape returns to the original table cell")
        check(
            editor.text == original && editor.revision == revision,
            "cancelled keyboard editing preserves source bytes and revision")
        let keyboardMenu = try trackedMenu(keys: [("\u{1b}", 53)], in: window) {
            try press("\r", code: 36, modifiers: [.control], in: web)
        }
        try require(
            keyboardMenu.item(withTitle: "Add Row Below")?.isEnabled == true,
            "Control-Return offers actions on the focused cell")
        check(
            script(web, focusedCell) as? Bool == true && editor.revision == revision,
            "dismissing table actions keeps the cell and source")
        try checkTableCopy(keyboardMenu, expected: "café\t001\nnext\t002", editor: editor)
        try checkMarkdownBlockPaste(keyboardMenu, editor: editor, web: web)
        func item(_ insertion: MarkdownTableSource.Action) throws -> NSMenuItem {
            try requireValue(
                keyboardMenu.item(withTitle: insertion.rawValue), "focused cell command \(insertion.rawValue)")
        }
        let below = try item(.rowBelow)
        let right = try item(.columnRight)
        let above = try item(.rowAbove), left = try item(.columnLeft)
        check([above, below, left, right].allSatisfy(\.isEnabled), "a body cell offers all four insertions")
        let invoke = { (item: NSMenuItem) in NSApp.sendAction(item.action!, to: item.target, from: item) }
        // Type-select Add Row Above, move to Add Row Below and press Return in the real native menu.
        _ = try trackedMenu(keys: [("a", 0), ("\u{f701}", 125), ("\r", 36)], in: window) {
            try press("\r", code: 36, modifiers: [.control], in: web)
        }
        let added = original.replacingOccurrences(of: "\r\n| next", with: "\r\n|  |  |\r\n| next")
        try require(wait("row inserted") { editor.text == added }, "the blank row is below the clicked body row")
        waitCurrent(tab, "preview after row insertion")
        check(
            script(web, "document.querySelectorAll('tbody tr').length") as? Int == 3, "inserted row appears in Preview")
        _ = invoke(right)
        settle(0.1)
        check(editor.text == added, "a menu captured before the row change cannot insert a column")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "one Undo restores the row and original line endings")
        try require(tab.setViewMode(.both), "show the table in Both")
        waitCurrent(tab, "table after Undo")
        let fresh = try menu(for: "tbody tr:last-child td:first-child")
        let column = try requireValue(
            fresh.item(withTitle: MarkdownTableSource.Action.columnRight.rawValue),
            "Add Column to the Right")
        try require(invoke(column), "choose Add Column to the Right")
        let expected = "|  |  |  |\r\n| --- | --- | :---: |\r\n| café |  | 001 |\r\n| next |  | 002 |"
        try require(wait("column inserted") { editor.text == expected }, "one column is inserted in every source row")
        waitCurrent(tab, "preview after column insertion")
        check(
            script(web, "document.querySelector('tbody tr').cells.length") as? Int == 3, "Both displays three columns")
        let url = try requireValue(doc.fileURL, "Markdown URL")
        let before = try Data(contentsOf: url)
        check(before == Data(original.utf8), "insertion stays unsaved until Save")
        let saved = Box(false)
        doc.save(to: url, ofType: TextDocument.plainTextType, for: .saveOperation) { error in
            check(error == nil, "save the inserted column")
            saved.value = true
        }
        wait("column saved") { saved.value }
        let after = try Data(contentsOf: url)
        check(after == Data(expected.utf8), "Save writes exactly the edited Markdown table")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "Undo restores the complete column in one step")

        try require(tab.setViewMode(.preview), "return to Preview for deletion")
        waitCurrent(tab, "table ready for deletion")
        let deleteMenu = try menu(for: "tbody tr:first-child td:last-child")
        let deleteRow = try requireValue(deleteMenu.item(withTitle: "Delete Row"), "Delete Row")
        let staleColumn = try requireValue(deleteMenu.item(withTitle: "Delete Column"), "Delete Column")
        try require(deleteRow.isEnabled && invoke(deleteRow), "choose Delete Row")
        let oneRow = "|  |  |\r\n| --- | :---: |\r\n| next | 002 |"
        try require(wait("source row removed") { editor.text == oneRow }, "remove exactly the clicked row")
        waitCurrent(tab, "remaining row in Preview")
        check(
            script(web, "document.querySelectorAll('tbody tr').length") as? Int == 1, "Preview shows one remaining row")
        _ = invoke(staleColumn)
        settle(0.1)
        check(editor.text == oneRow, "the old menu cannot delete from the changed table")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        try require(editor.text == original, "one Undo restores the deleted row")
        try require(tab.setViewMode(.both), "delete a column in Both")
        waitCurrent(tab, "restored table in Both")
        let bodyMenu = try menu(for: "tbody tr:last-child td:first-child")
        let deleteColumn = try requireValue(bodyMenu.item(withTitle: "Delete Column"), "fresh Delete Column")
        try require(deleteColumn.isEnabled && invoke(deleteColumn), "choose Delete Column")
        let oneColumn = "|  |\r\n| :---: |\r\n| 001 |\r\n| 002 |"
        try require(
            wait("source column removed") { editor.text == oneColumn },
            "remove header, alignment and clicked column from every row")
        waitCurrent(tab, "remaining column in Both")
        check(
            script(web, "document.querySelector('tbody tr').cells.length") as? Int == 1,
            "Both shows one remaining column")
        saved.value = false
        doc.save(to: url, ofType: TextDocument.plainTextType, for: .saveOperation) { error in
            check(error == nil, "save the deleted column")
            saved.value = true
        }
        wait("deletion saved") { saved.value }
        let savedColumn = try Data(contentsOf: url)
        check(savedColumn == Data(oneColumn.utf8), "Save writes the exact remaining Markdown")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "one Undo restores every deleted column cell")
        waitCurrent(tab, "table ready for block paste")
        try checkMarkdownBlockApply(try menu(for: "tbody tr:first-child td:first-child"), editor: editor, web: web)
    }

    private static func tableKeyboardViewport(root: URL) throws {
        let text = "| Header |\n|---|\n" + (1...60).map { "| Row \($0) |" }.joined(separator: "\n")
        let (doc, tab) = try open("Keyboard table.md", text, in: root)
        defer { doc.close() }
        try require(tab.setViewMode(.preview), "show long table")
        waitCurrent(tab, "long Markdown table")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "long table preview")
        let window = try requireValue(web.window, "owned table window")
        window.makeFirstResponder(web)
        try press("\t", code: 48, in: web)
        try require(
            wait("Tab reaches long table") { script(web, "document.activeElement.tagName === 'TH'") as? Bool == true },
            "keyboard reaches long table header")
        let visibleCell = "document.activeElement.getBoundingClientRect()"
        let farCell = "document.querySelectorAll('tbody tr')[49].cells[0]"
        try require(
            script(web, "\(farCell).getBoundingClientRect().top > innerHeight") as? Bool == true,
            "fixture row starts outside the visible preview")
        for _ in 1...50 { try press("\u{f701}", code: 125, in: web) }
        try require(
            wait("Down Arrow reaches row 50") { script(web, "document.activeElement === \(farCell)") as? Bool == true },
            "keyboard reaches the offscreen row")
        check(
            script(web, "\(visibleCell).bottom <= innerHeight + 1 && \(visibleCell).top >= -1") as? Bool == true,
            "the focused row is visible without using a pointer")
        // Change focus before the asynchronous resolution of the requested cell completes.
        _ = script(
            web,
            """
            document.addEventListener('keydown', () => queueMicrotask(() => {
                const next = document.querySelectorAll('tbody tr')[50].cells[0];
                next.tabIndex = -1; next.focus();
            }), {once:true}); 0
            """)
        try press("\r", code: 36, in: web)
        settle(0.25)
        check(
            script(
                web, "document.activeElement.textContent === 'Row 51' && !document.querySelector('.table-cell-editor')")
                as? Bool == true
                && tab.activeEditor.text == text,
            "an edit response arriving after focus moves preserves the new target and source")
    }

    private static func editMarkdownCell(root: URL) throws {
        let text = "| Head | Price |\r\n| --- | ---: |\r\n| ☕ | **001** |\r\n"
        let (doc, tab) = try open("Editable.md", text, in: root)
        defer { doc.close() }
        try require(tab.setViewMode(.preview), "show editable Markdown Preview")
        waitCurrent(tab, "editable table")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "table web view")
        func edit(_ selector: String, spelling: String) throws {
            try click(selector, in: web)
            try require(
                wait("in-place editor") { script(web, "document.activeElement.tagName") as? String == "INPUT" },
                "click opens the cell in Preview")
            check(
                script(web, "document.activeElement.value") as? String == spelling, "field has original cell Markdown")
        }
        let editor = tab.primaryEditor
        try edit("td:last-child", spelling: "**001**")
        check(
            script(
                web,
                "document.activeElement.getAttribute('aria-label') === 'Edit table body, row 1, column 2' && document.getElementById(document.activeElement.getAttribute('aria-labelledby').split(' ')[1])?.textContent === 'Price'"
            ) as? Bool == true,
            "the focused editor identifies its data coordinates and references the actual column heading")
        _ = script(web, "document.activeElement.value='**2|3**'; 0")
        try click("button[title=\"Apply cell edit\"]", in: web)
        let expected = text.replacingOccurrences(of: "**001**", with: "**2\\|3**")
        try require(wait("cell committed") { editor.text == expected }, "apply updates just the chosen cell")
        waitCurrent(tab, "after cell edit")
        check(
            tab.viewMode == .preview
                && script(web, "document.querySelector('td strong').textContent") as? String == "2|3",
            "Preview stays open and renders formatting and the literal pipe")
        let onDisk = try Data(contentsOf: try requireValue(doc.fileURL, "test file URL"))
        check(onDisk == Data(text.utf8), "Preview edit stays unsaved until Save")
        let url = try requireValue(doc.fileURL, "Markdown file URL")
        let saved = Box(false)
        doc.save(to: url, ofType: TextDocument.plainTextType, for: .saveOperation) { error in
            check(error == nil, "Save succeeds after editing in Preview")
            saved.value = true
        }
        wait("cell edit saved") { saved.value }
        let savedBytes = try Data(contentsOf: url)
        check(savedBytes == Data(expected.utf8), "Save writes just the committed cell change")
        let beforeCancel = editor.revision
        try edit("th", spelling: "Head")
        check(
            script(web, "document.activeElement.getAttribute('aria-label')") as? String
                == "Edit table header, column 1",
            "the header editor identifies its own column")
        _ = script(
            web,
            "document.activeElement.value='discard'; document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape', bubbles:true})); 0"
        )
        check(editor.revision == beforeCancel && editor.text == expected, "Escape cancels without an Undo entry")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == text, "one source Undo restores the original Markdown bytes")
        waitCurrent(tab, "after undo")
        editor.readOnly = true
        try click("td", in: web)
        settle(0.15)
        check(
            script(web, "document.querySelector('.table-cell-editor') === null") as? Bool == true,
            "read-only Markdown cannot open a cell editor")
        let readOnlyMenu = try trackedMenu { try click("th", in: web, right: true) }
        check(readOnlyMenu.item(withTitle: "Delete Row") == nil, "read-only table offers copy without edits")
        try checkTableCopy(readOnlyMenu, expected: "Head\tPrice\n☕\t001", editor: editor)
        editor.readOnly = false
        try require(tab.setViewMode(.both), "show editable table in Both")
        waitCurrent(tab, "editable table in Both")
        try edit("td:last-child", spelling: "**001**")
        _ = script(web, "document.activeElement.value='stale'; 0")
        try replaceInPlace("001", with: "fresh", in: editor)
        _ = script(web, "document.querySelector('.table-cell-editor button')?.click(); 0")
        waitCurrent(tab, "stale cell")
        check(
            editor.text.contains("**fresh**") && !editor.text.contains("stale"),
            "a stale draft cannot overwrite a newer source edit")
    }

    private static func editTaskText(root: URL) throws {
        let original = "> 1. [X]  **café**\r\n>    demain\r\n>    - [ ] **café**\r\n"
        let (doc, tab) = try open("Task labels.md", original, in: root)
        defer { doc.close() }
        try require(tab.setViewMode(.preview), "open task label in Preview")
        waitCurrent(tab, "editable task text")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "task text web view")
        let editor = tab.primaryEditor
        func edit(_ selector: String, spelling: String) throws {
            try require(
                wait("label ready") {
                    script(
                        web,
                        "Array.from(document.querySelectorAll('.task-text')).filter(e => e.tabIndex === 0).length === 2"
                    ) as? Bool == true
                }, "both task labels are editable")
            try click(selector, in: web)
            try require(
                wait("focus task editor") {
                    script(web, "document.activeElement.tagName") as? String == "TEXTAREA"
                }, "click the rendered task text to open its editor")
            check(script(web, "document.activeElement.value") as? String == spelling, "edit original task Markdown")
        }

        try edit("ol > li > .task-text strong", spelling: "**café**\ndemain")
        _ = script(web, "document.activeElement.value='**thé**\\naujourd’hui'; 0")
        try click("button[title=\"Apply task edit\"]", in: web)
        let expected = original.replacingOccurrences(of: "**café**\r\n>    demain", with: "**thé**\r\n>    aujourd’hui")
        try require(wait("commit task label") { editor.text == expected }, "only the chosen task text changes")
        waitCurrent(tab, "committed task label")
        check(
            tab.viewMode == .preview
                && script(web, "document.querySelector('ol strong').textContent") as? String == "thé",
            "Preview displays the updated inline formatting")
        let url = try requireValue(doc.fileURL, "editable task file")
        let initial = try Data(contentsOf: url)
        check(initial == Data(original.utf8), "editing task text waits for normal Save")
        let saved = Box(false)
        doc.save(to: url, ofType: TextDocument.plainTextType, for: .saveOperation) { error in
            check(error == nil, "Save succeeds for edited task text")
            saved.value = true
        }
        wait("save edited task text") { saved.value }
        let disk = try Data(contentsOf: url)
        check(disk == Data(expected.utf8), "Save preserves the marker, child task and CRLF bytes")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "one Undo restores all task label bytes")
        try require(tab.setViewMode(.both), "open task label in Both")
        waitCurrent(tab, "task label Undo")
        let revision = editor.revision
        try edit("ul .task-text", spelling: "**café**")
        _ = script(
            web,
            "document.activeElement.value='discard'; document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true})); 0"
        )
        check(editor.revision == revision && editor.text == original, "Escape discards the task draft")
        try edit("ul .task-text", spelling: "**café**")
        _ = script(web, "document.activeElement.value='stale'; 0")
        try replaceInPlace("demain", with: "lundi", in: editor)
        _ = script(web, "document.querySelector('.task-text-editor button')?.click(); 0")
        waitCurrent(tab, "task label source changed")
        check(
            editor.text == original.replacingOccurrences(of: "demain", with: "lundi"),
            "an old task draft cannot overwrite a newer source revision")
        editor.readOnly = true
        try click("ul .task-text", in: web)
        settle(0.1)
        check(
            script(web, "document.querySelector('.task-text-editor') === null") as? Bool == true,
            "read-only task text cannot open an editor")
    }

    private static func markdownTasks(root: URL) throws {
        let original = "# Tasks\r\n\r\n- [ ] café\r\n  - [X] café\r\n\r\n```\r\n- [ ] café\r\n```\r\n"
        let (doc, tab) = try open("Tasks.md", original, in: root)
        defer { doc.close() }
        try require(tab.setViewMode(.preview), "open Markdown task Preview")
        waitCurrent(tab, "task checkboxes")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "task web view")
        let editor = tab.primaryEditor
        let parent = "body > ul > li > input", child = "li li input"
        let childOff = original.replacingOccurrences(of: "[X]", with: "[ ]")
        let bothToggled = childOff.replacingOccurrences(
            of: "\r\n\r\n- [ ] café\r\n  ", with: "\r\n\r\n- [x] café\r\n  ")
        func enabled() -> Bool {
            script(web, "document.querySelectorAll('input:enabled').length === 2") as? Bool == true
        }
        try require(wait("task controls enabled") { enabled() }, "real task controls enable in Preview")
        _ = script(web, "document.querySelector('input').click(); 0")
        check(editor.text == original, "synthetic checkbox activation leaves source untouched")
        try click(child, in: web)
        try require(
            wait("nested task changes") { editor.text == childOff }, "nested checkbox edits just the uppercase marker")
        try click(parent, in: web)
        try require(
            wait("both task edits committed") { editor.text == bothToggled },
            "consecutive task edits preserve source bytes")
        waitCurrent(tab, "updated task preview")
        check(
            tab.viewMode == .preview && script(web, "document.querySelector('input').checked") as? Bool == true,
            "checking a task keeps Preview open and displays its saved state")
        let window = try requireValue(web.window, "owned task window")
        window.makeFirstResponder(web)
        _ = script(web, "document.querySelector('input').focus(); 0")
        try press(" ", code: 49, in: web)
        try require(
            wait("Space toggles the focused task") { editor.text == childOff }, "Space updates the source checkbox")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == bothToggled, "Undo restores the keyboard toggle")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == childOff, "one Undo reverses one checkbox")
        _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(editor.text == original, "Undo restores uppercase X and original CRLF bytes")
        _ = editor.executeCommand(EditorCommand.redo.nativeIdentifier)
        check(editor.text == childOff, "Redo reapplies the checkbox change")
        let url = try requireValue(doc.fileURL, "task document URL")
        let beforeSave = try Data(contentsOf: url)
        check(beforeSave == Data(original.utf8), "checking tasks follows the normal unsaved document lifecycle")
        let saved = Box(false)
        doc.save(to: url, ofType: TextDocument.plainTextType, for: .saveOperation) { error in
            check(error == nil, "Save succeeds after task edits")
            saved.value = true
        }
        wait("save task Markdown") { saved.value }
        let onDisk = try Data(contentsOf: url)
        check(onDisk == Data(childOff.utf8), "Save writes exactly the updated task source")
        try require(tab.setViewMode(.both), "show editable tasks in Both")
        waitCurrent(tab, "tasks in Both")
        editor.readOnly = true
        try require(wait("disable read-only tasks") { !enabled() }, "read-only task controls disable")
        try click(parent, in: web)
        check(editor.text == childOff, "read-only click preserves the source")
        editor.readOnly = false
        try require(wait("reenable tasks") { enabled() }, "unlocking the document makes existing tasks clickable")
        try click(parent, in: web)
        try require(wait("task clicked in Both") { editor.text == bothToggled }, "Both updates the source pane")
        waitCurrent(tab, "tasks current before a source edit")
        try replaceInPlace("# Tasks", with: "# My tasks", in: editor)
        try click(child, in: web)
        check(
            !editor.text.contains("[X]") && !editor.text.contains("  - [x]"),
            "an unrelated source edit invalidates the old task coordinates")
    }

    private static func markdownSections(root: URL) throws {
        let text = "# Manual\n\nIntro\n\nOptions\n-------\n\n| Item |\n| --- |\n| 42 |\n\n# Next\n\nEnd"
        let (doc, tab) = try open("Sections.md", text, in: root)
        defer { doc.close() }
        check(tab.setViewMode(.both), "show Markdown section controls")
        waitCurrent(tab, "section controls")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "section web view")
        func state(_ expression: String) -> Bool { script(web, expression) as? Bool == true }
        let revision = doc.editor.revision
        check(state("document.querySelectorAll('button.section-disclosure').length === 3"), "ATX and Setext controls")
        check(
            state("document.querySelector('h2 button').click(); document.querySelector('table').hidden"),
            "collapsing the nested section hides its table")
        check(
            state(
                "document.querySelector('h1 button').click(); document.querySelector('h2').hidden && !document.querySelectorAll('h1')[1].hidden"
            ),
            "parent folds stop at the next peer")
        check(
            state(
                "document.querySelector('h1 button').click(); !document.querySelector('h2').hidden && document.querySelector('table').hidden"
            ),
            "opening the parent preserves the nested fold")
        check(doc.editor.revision == revision && doc.editor.text == text, "folds change only the view")
        try replaceInPlace("Intro", with: "Introduction", in: tab.primaryEditor)
        waitCurrent(tab, "fold state after editing")
        check(
            state(
                "document.querySelector('table').hidden && document.querySelector('h2 button').getAttribute('aria-expanded') === 'false'"
            ),
            "folds survive a live render")
        _ = script(web, "document.querySelector('h1 button').click(); 0")
        tab.followHeadingLink("#options", from: 0..<8)
        wait("heading link exposes the nested section") {
            state("!document.querySelector('h2').hidden && !document.querySelector('table').hidden")
        }
    }

    private static func unsavedMarkdown(root: URL, listener: LoopbackListener) throws {
        let folder = root.appendingPathComponent("markdown")
        let source =
            "# Alpha heading\n\nBody text.\n\n![remote](\(listener.base)/remote.png)\n\n"
            + (1...200).map { "Paragraph \($0).\n\n" }.joined()
        let url = try write(source, "notes.md", in: folder)
        let onDisk = try Data(contentsOf: url)
        let (document, tab) = try open(url)
        let documentsBefore = NSDocumentController.shared.documents.count
        check(tab.setViewMode(.both), "a Markdown document shows Both")
        waitCurrent(tab, "Markdown first render")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
        check(pageText(tab).contains("Alpha heading"), "the Markdown is rendered: the heading text is on the page")
        check(
            script(coordinator.pane.webPresenter?.webView, "document.querySelector('h1').tagName") as? String == "H1",
            "as a heading element, not as typed text")
        check(
            coordinator.pane.message == "1 external resource was blocked.",
            "the message row says the remote image was blocked: \(coordinator.pane.message ?? "nil")")

        let pageColour =
            script(
                coordinator.pane.webPresenter?.webView,
                """
                getComputedStyle(document.body).backgroundColor === (matchMedia('(prefers-color-scheme: dark)').matches
                  ? 'rgb(34, 35, 35)' : 'rgb(249, 248, 245)')
                """) as? Bool
        check(pageColour == true, "DS-60 the rendered Markdown canvas matches the editor in this appearance")
        picture(tab, "markdown")
        // Scroll the preview, then type: the preview follows without jumping to the top.
        let web = try requireValue(coordinator.pane.webPresenter?.webView, "web view")
        _ = script(web, "window.scrollTo(0, 900); window.scrollY")
        let appliedBefore = coordinator.appliedCount
        // The heading is edited without moving the caret to it, as a second view of the document
        // or a search would. An edit typed at the heading takes the source there, and in Both the
        // preview now follows the source; that is checked after Undo, below.
        try replaceInPlace("Alpha heading", with: "Beta heading", in: tab.primaryEditor)
        check(pageText(tab).contains("Alpha heading"), "the last rendering stays in place until the new one is ready")
        waitCurrent(tab, "Markdown after edit")
        check(
            pageText(tab).contains("Beta heading") && !pageText(tab).contains("Alpha heading"),
            "after typing pauses, the preview shows the unsaved heading")
        check(coordinator.appliedCount == appliedBefore + 1, "one edit caused one new rendering")
        wait("scroll position restored") { (script(web, "window.scrollY") as? Double ?? 0) > 800 }
        check(
            abs((script(web, "window.scrollY") as? Double ?? 0) - 900) < 2,
            "the preview keeps its scroll position across the new rendering")
        let onDiskNow = try Data(contentsOf: url)
        check(
            document.isDocumentEdited && tab.primaryEditor.modified && onDiskNow == onDisk,
            "the document is still unsaved and its file on disk is byte-identical")
        check(NSDocumentController.shared.documents.count == documentsBefore, "no other document was created")
        check(tab.primaryEditor.executeCommand(undo), "fixture: Undo")
        waitCurrent(tab, "Markdown after Undo")
        check(
            pageText(tab).contains("Alpha heading") && !pageText(tab).contains("Beta heading"),
            "Undo returns the rendered heading")
        wait("the preview follows the caret to the top") { (script(web, "window.scrollY") as? Double ?? 900) < 1 }
        check(
            tab.primaryEditor.firstVisibleDocumentLine == 0 && (script(web, "window.scrollY") as? Double ?? 900) < 1,
            "Undo put the caret on the heading, the source scrolled there, and in Both the preview followed it")

        // The scenario this check always had: the preview is scrolled away and the heading is
        // then edited the ordinary way, with the caret. With sync on the preview goes to the
        // edited block with the source; with sync off it keeps its place, as it did before.
        let settings = try requireValue(EditorServices.current?.settings, "settings")
        func pageY() -> Double { script(web, "window.scrollY") as? Double ?? -1 }
        check(settings.value.syncsPreviewScrolling, "fixture: sync is on")
        _ = script(web, "window.scrollTo(0, 900); window.scrollY")
        wait("fixture: the source followed the preview down") { tab.primaryEditor.firstVisibleDocumentLine > 10 }
        try replace("Alpha heading", with: "Gamma heading", in: tab.primaryEditor)
        waitCurrent(tab, "Markdown after a caret edit, sync on")
        wait("the preview follows the edit") { pageText(tab).contains("Gamma heading") && pageY() < 1 }
        check(
            pageText(tab).contains("Gamma heading") && pageY() < 1 && tab.primaryEditor.firstVisibleDocumentLine == 0
                && (blockTop(web, "Gamma heading") ?? -1) >= 0,
            "sync on: an edit typed at the heading takes the source there and the preview shows the edited heading (page at \(pageY()))"
        )
        var switched = settings.value
        switched.syncPreviewScrolling = false
        try settings.save(switched)
        _ = script(web, "window.scrollTo(0, 900); window.scrollY")
        settle(0.3)
        check(
            tab.primaryEditor.firstVisibleDocumentLine == 0 && abs(pageY() - 900) < 2,
            "fixture: with sync off the source stays at the heading while the preview is scrolled away")
        let appliedOff = coordinator.appliedCount
        try replace("Gamma heading", with: "Delta heading", in: tab.primaryEditor)
        waitCurrent(tab, "Markdown after a caret edit, sync off")
        wait("scroll position restored, sync off") { pageText(tab).contains("Delta heading") && pageY() > 800 }
        settle(0.3)
        check(
            pageText(tab).contains("Delta heading") && coordinator.appliedCount == appliedOff + 1
                && abs(pageY() - 900) < 2,
            "sync off: the same edit leaves the preview where it was across the new rendering, as before (page at \(pageY()))"
        )
        switched.syncPreviewScrolling = nil
        try settings.save(switched)
        settle(0.3)
        check(listener.connections == 1, "Markdown with a remote image made no network connection")
        document.close()
    }

    private static func formattedProseCopy(root: URL, listener: LoopbackListener) throws {
        let source = """
            BEFORE

            # Selected heading

            Lead **bold café** and [public](https://example.invalid/show?q=1&lang=en) [local](./Private%20Path.md).

            1. First
               - Nested
            2. Second

            | Item | Value |
            | --- | --- |
            | 👩🏽‍💻 | 007 |

            AFTER
            """
        let folder = root.appendingPathComponent("formatted-prose")
        let (document, tab) = try open("Preview-path-canary.md", source, in: folder)
        let board = NSPasteboard.withUniqueName()
        let previousEffects = RuntimeEnvironment.dependencies
        var effects = RuntimeEnvironment.current
        effects.generalPasteboard = { board }
        RuntimeEnvironment.dependencies = effects
        defer {
            RuntimeEnvironment.dependencies = previousEffects
            board.releaseGlobally()
            document.close()
        }
        try require(tab.setViewMode(.both), "fixture: formatted Markdown in Both")
        waitCurrent(tab, "Markdown for formatted Copy")
        let presenter = try requireValue(tab.previewCoordinator?.pane.webPresenter, "formatted Copy presenter")
        let web = try requireValue(presenter.webView, "formatted Copy web view")
        let window = try requireValue(tab.hostWindow, "formatted Copy workspace window")
        try require(window.makeFirstResponder(web), "formatting fixture focuses Markdown Preview")
        let edit = NSApp.mainMenu?.item(withTitle: "Edit")?.submenu
        let options = edit?.item(withTitle: "Copy Options")?.submenu
        let item = try requireValue(options?.item(withTitle: "Copy as Formatted Prose"), "formatted Copy command")
        check(!tab.validateMenuItem(item), "formatted Copy is unavailable before selecting Preview text")
        func contextMenu() throws -> NSMenu {
            let menu = NSMenu()
            let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
            copy.identifier = .init("WKMenuItemIdentifierCopy")
            menu.addItem(copy)
            let event = try requireValue(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                "formatted Copy context event")
            web.willOpenMenu(menu, with: event)
            return menu
        }
        check(try contextMenu().items.map(\.title) == ["Copy"], "an empty Preview keeps the ordinary context Copy")

        _ = script(
            web,
            """
            (() => {
              const range = document.createRange();
              const heading = document.querySelector('h1').firstChild;
              const value = document.querySelector('tbody tr:last-child td:last-child').firstChild;
              range.setStart(heading, 0);
              range.setEnd(value, value.length);
              getSelection().removeAllRanges();
              getSelection().addRange(range);
            })();
            """)
        try require(
            wait("rendered selection is ready for formatted Copy") { tab.validateMenuItem(item) },
            "the menu recognizes the current visible Markdown selection")
        let copyMenu = try contextMenu()
        let context = try requireValue(copyMenu.item(withTitle: item.title), "formatted context menu item")
        check(
            copyMenu.items.first?.identifier?.rawValue == "WKMenuItemIdentifierCopy"
                && copyMenu.index(of: context) == 1 && context.action == item.action && context.target === tab,
            "the contextual command follows native Copy and uses the same action on the selected tab")
        let editor = tab.activeEditor
        let bytes = editor.utf8Data, revision = editor.revision
        let responder = window.firstResponder
        let selected = script(web, "getSelection().toString()") as? String
        board.setString("sentinel", forType: .string)
        let generation = board.changeCount
        try require(NSApp.sendAction(item.action!, to: tab, from: item), "dispatch formatted Copy")
        try require(wait("formatted Copy published") { board.changeCount != generation }, "writes the private board")
        let html = try requireValue(
            board.data(forType: .html).flatMap { String(data: $0, encoding: .utf8) },
            "private clipboard receives UTF-8 formatted HTML")
        let plain = try requireValue(board.string(forType: .string), "private clipboard provides native plain text")
        let external = board.data(forType: PreviewFormattedProse.externalUTF16).flatMap {
            String(data: $0, encoding: .utf16)
        }
        check(board.pasteboardItems?.count == 1 && external == plain, "one rich item carries both exact plain flavors")
        check(
            plain.contains("1. First\n  • Nested\n2. Second") && plain.contains("👩🏽‍💻\t007"),
            "plain output keeps list markers, Unicode and table text: \(String(reflecting: plain))")
        check(
            html.contains("<h1>Selected heading</h1>") && html.contains("<strong>bold café</strong>")
                && html.contains("<ol>") && html.contains("<ul>") && html.contains("<td>007</td>"),
            "HTML retains selected Markdown structure")
        check(
            html.contains("https://example.invalid/show?q=1&amp;lang=en")
                && html.contains("local") && !html.contains("Private") && !html.contains("texttank-preview")
                && !html.contains("Preview-path-canary") && !html.contains("button") && !html.contains("BEFORE")
                && !html.contains("AFTER"),
            "the board omits controls, local destinations and outside text while retaining the web link")
        check(
            editor.utf8Data == bytes && editor.revision == revision && window.firstResponder === responder
                && script(web, "getSelection().toString()") as? String == selected,
            "formatted Copy keeps Source bytes and revision, Preview selection and keyboard focus")
        check(listener.connections == 1, "formatted Copy makes no external connection")

        let share = NSApp.mainMenu?.item(withTitle: "File")?.submenu?.item(withTitle: "Share")?.submenu
        let excerpt = try requireValue(share?.item(withTitle: "Share Formatted Selection…"), "003 rich command")
        let pdf = try requireValue(share?.item(withTitle: "Share Preview as PDF…"), "003 PDF command")
        check(tab.validateMenuItem(excerpt) && tab.validateMenuItem(pdf), "003 focused Markdown enables both")
        let beforeShare = board.changeCount
        let originSelection = presenter.formattedCopySelection
        var received: NSPasteboardItem?
        func review(_ title: String) throws -> NSWindow {
            try require(
                wait("003 review " + title, timeout: 45) {
                    guard let sheet = window.attachedSheet, sheet.title == title else { return false }
                    return MarkdownDocumentLinkChecks.views(sheet.contentView).contains {
                        $0.identifier?.rawValue == "output.proceed" && ($0 as? NSButton)?.isEnabled == true
                    }
                }, "003 ready for review")
            return try requireValue(window.attachedSheet, "003 sheet")
        }
        tab.beginFormattedShare { received = $0 }
        let richSheet = try review("Review Formatted Selection")
        try inspectReview(richSheet, name: "003-selection", identifiers: ["output.proceed"])
        let richView = try requireValue(
            MarkdownDocumentLinkChecks.views(richSheet.contentView).compactMap { $0 as? WKWebView }.first,
            "003 review view")
        let cancelled = script(
            richView,
            """
            (() => {
              const a = document.querySelector("a");
              a.href = 'http://127.0.0.1:\(listener.port)/blocked';
              const child = a.appendChild(document.createElement('strong'));
              return ['click','auxclick'].every(type => !child.dispatchEvent(
                new MouseEvent(type,{cancelable:true, bubbles:true})));
            })()
            """)
        check(
            cancelled as? Bool == true && listener.connections == 1,
            "003 nested web and auxiliary clicks suppressed before navigation")
        _ = richSheet.makeFirstResponder(richView)
        try outputTab(richSheet)
        check(
            (richSheet.firstResponder as? NSButton)?.keyEquivalent == "\u{1b}",
            "003 Tab from formatted output reaches Cancel")
        try outputTab(richSheet, backward: true)
        try approveOutput(richSheet)
        settle(0.2)
        print(
            "003 after review: selection unchanged \(originSelection == presenter.formattedCopySelection), focus \(tab.previewHasFocus), workspace \(tab.workspaceOwnsCommandFocus), scope \(tab.currentMarkdownPage), sheet \(window.attachedSheet != nil), busy \(tab.preparingShare), rejected \(tab.statusText == EditorWindowController.changedOutput)"
        )
        try require(wait("003 rich item") { received != nil }, "003 receives one reviewed item")
        check(
            received?.data(forType: .html) == Data(html.utf8) && received?.string(forType: .string) == plain
                && board.changeCount == beforeShare, "003 shares exact HTML and text without touching Copy")
        received = nil
        tab.beginFormattedShare { received = $0 }
        let oldSheet = try review("Review Formatted Selection")
        _ = script(web, "getSelection().removeAllRanges()")
        window.endSheet(oldSheet, returnCode: .OK)
        try require(
            wait("003 stale selection") { tab.statusText == EditorWindowController.changedOutput },
            "003 stale selection rejected")
        check(
            received == nil && !tab.validateMenuItem(excerpt) && tab.validateMenuItem(pdf),
            "003 no stale or empty excerpt")
        tab.sharePreviewPDF(pdf)
        let pdfSheet = try review("Review PDF")
        try inspectReview(pdfSheet, name: "003-pdf", identifiers: ["output.proceed"])
        let pdfView = try requireValue(
            MarkdownDocumentLinkChecks.views(pdfSheet.contentView).compactMap { $0 as? PDFView }.first, "003 PDF review"
        )
        let reviewed = try requireValue(pdfView.document, "003 final PDF")
        check(
            reviewed.pageCount > 0 && reviewed.string?.contains("Selected heading") == true
                && reviewed.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
                    == "Preview-path-canary.md",
            "003 PDF includes the visible title and content")
        let urls = (0..<reviewed.pageCount).flatMap { reviewed.page(at: $0)?.annotations ?? [] }.compactMap {
            ($0.action as? PDFActionURL)?.url
        }
        check(
            urls.contains { $0.host == "example.invalid" } && urls.allSatisfy { $0.scheme == "https" },
            "003 shares web links without local paths")
        _ = pdfSheet.makeFirstResponder(pdfView)
        try outputTab(pdfSheet)
        check((pdfSheet.firstResponder as? NSButton)?.keyEquivalent == "\u{1b}", "003 Tab from PDF reaches Cancel")
        pdfSheet.cancelOperation(nil)
        try require(
            wait("003 cancel") { window.attachedSheet == nil && !tab.preparingShare }, "003 cancels before picker")
        let pdfBytes = try requireValue(reviewed.dataRepresentation(), "003 sample PDF")
        var staged: ShareFile?
        tab.reviewPDF(pdfBytes, omitted: true, current: { true }) { staged = $0 }
        window.endSheet(try review("Review PDF"), returnCode: .OK)
        try require(wait("003 byte handoff") { staged != nil }, "003 reaches file handoff")
        let file = try requireValue(staged, "003 private copy")
        let stagedBytes = try Data(contentsOf: file.url)
        check(
            stagedBytes == pdfBytes && file.url.lastPathComponent == "Preview.pdf",
            "003 binary bytes and neutral filename")
        let service = ShareSession(item: file.url, temporaryFile: file, tab: tab)
        service.sharingServicePicker(NSSharingServicePicker(items: [file.url]), didChoose: nil)
        try require(
            wait("003 retires shared copy") { !FileManager.default.fileExists(atPath: file.url.path) },
            "003 removed file")
        var checks = 0
        tab.reviewPDF(
            pdfBytes, omitted: false,
            current: {
                checks += 1
                return checks < 3
            }
        ) { _ in
            check(false, "003 must refuse a target lost while staging")
        }
        try approveOutput(try review("Review PDF"))
        try require(
            wait("003 stale staged target") { checks >= 3 && !tab.preparingShare }, "003 rejects late target loss")
        let mock = NSSharingService(
            title: "Fixture", image: NSImage(size: NSSize(width: 16, height: 16)), alternateImage: nil
        ) {}
        for failed in [true, false] {
            let copy = try ShareFile.prepare(.pdf(pdfBytes), name: "Preview.pdf")
            var failures = 0
            let handoff = ShareSession(
                item: copy.url, temporaryFile: copy, window: nil, isCurrent: { false }, reportFailure: { failures += 1 }
            )
            handoff.sharingServicePicker(NSSharingServicePicker(items: [copy.url]), didChoose: mock)
            settle(0.05)
            check(
                FileManager.default.fileExists(atPath: copy.url.path),
                "003 retained until service callback without a window")
            if failed {
                handoff.sharingService(mock, didFailToShareItems: [copy.url], error: CocoaError(.fileWriteUnknown))
            } else {
                handoff.sharingService(mock, didShareItems: [copy.url])
            }
            try require(
                wait("003 callback cleanup") {
                    !FileManager.default.fileExists(atPath: copy.url.path) && failures == (failed ? 1 : 0)
                }, "003 simulated callback retires file")
        }
        check(
            board.changeCount == beforeShare && editor.utf8Data == bytes && editor.revision == revision
                && listener.connections == 1, "003 preserved bytes, clipboard and network boundary")
        check(tab.previewHasFocus, "003 returns focus to Preview")
        let captured = presenter.formattedCopySelection
        _ = script(
            web,
            """
            const part = document.querySelector('strong').firstChild;
            getSelection().setBaseAndExtent(part, part.length, part, 5);
            """)
        try require(
            wait("new partial formatting selection") {
                tab.validateMenuItem(item) && presenter.formattedCopySelection != captured
            }, "a new selection updates the menu generation")
        check(!tab.validateMenuItem(context), "a context command retains its original selection scope")
        tab.copyAsFormattedProse(context)
        check(board.string(forType: .string) == plain, "a stale context leaves the clipboard untouched")
        let partialMenu = try contextMenu()
        let partialContext = try requireValue(partialMenu.item(withTitle: item.title), "partial formatted context")
        try require(
            NSApp.sendAction(partialContext.action!, to: partialContext.target, from: partialContext),
            "dispatch formatted Copy from its contextual route")
        try require(
            wait("partial formatted prose") { board.string(forType: .string) == "café" },
            "copies precisely the backwards partial selection")

        tab.copyAsFormattedProse(item)
        board.clearContents()
        board.setString("newer copy", forType: .string)
        try require(
            wait("clipboard change rejected") {
                tab.statusText == "The clipboard changed before the selection was copied."
            }, "detects a clipboard replacement during capture")
        check(board.string(forType: .string) == "newer copy", "a newer clipboard write wins")
        _ = script(web, "getSelection().removeAllRanges()")
        try require(
            wait("formatted selection was cleared") { !tab.validateMenuItem(item) },
            "deselection disables formatted Copy")
        check(
            PreviewFormattedProse.Payload(html: "<p>x</p>", text: String(repeating: "x", count: 131_072)) == nil,
            "native publication bounds external UTF-16 including its byte-order mark")
    }

    private static func markdownReaderPreferences(root: URL, app: AppDelegate) throws {
        let stored = app.settings.value
        var settings = stored
        settings.markdownReader = nil
        settings.syncPreviewScrolling = nil
        if settings != stored { try app.settings.save(settings) }
        defer { check(try app.settings.save(stored) == nil, "restore reader check settings") }

        let folder = root.appendingPathComponent("markdown-reader")
        let columns = (1...18).map { "Field \($0)" }
        let table =
            "| " + columns.joined(separator: " | ") + " |\n|"
            + String(repeating: " --- |", count: columns.count) + "\n|"
            + String(repeating: " Column value |", count: columns.count) + "\n"
        let sections = (1...180).map {
            "## Reading section \($0)\n\nReading sample \($0). "
                + String(repeating: "A line of text changes its wrapping as the reading column reflows. ", count: 18)
                + "\n\n"
        }.joined()
        let original =
            "# Reader\n\nReader introduction.\n\n## Collapsed control\n\nHidden sample.\n\n"
            + sections + "## Overflow\n\n```\n" + String(repeating: "0123456789", count: 40)
            + "\n```\n\n```\nshort\n```\n\n" + table
        let url = try write(original, "Reading.md", in: folder)
        let (document, tab) = try open(url)
        defer { document.close() }
        let window = try requireValue(tab.hostWindow, "owned reader window")
        let oldSize = window.contentRect(forFrameRect: window.frame).size
        defer { window.setContentSize(oldSize) }
        window.setContentSize(NSSize(width: 1180, height: max(oldSize.height, 500)))
        try require(tab.setViewMode(.both), "fixture: reader shows Both")
        waitCurrent(tab, "reader in Both")
        let coordinator = try requireValue(tab.previewCoordinator, "reader coordinator")
        let presenter = try requireValue(coordinator.pane.webPresenter, "reader presenter")
        let web = try requireValue(presenter.webView, "reader web view")
        let editor = tab.primaryEditor
        func matchesStyle(_ size: Int, _ lineHeight: Double, _ width: Int?) -> Bool {
            let style =
                script(
                    web,
                    """
                    (() => {
                      const style = getComputedStyle(document.body);
                      return [style.fontSize, style.lineHeight, style.maxInlineSize,
                        style.getPropertyValue('--reader-width').trim()];
                    })()
                    """) as? [String]
            guard let style, style.count == 4, style[0] == "\(size)px",
                let height = Double(style[1].dropLast(2)), abs(height - lineHeight) < 0.2
            else { return false }
            guard let width else { return style[2] == "none" }
            return style[2].hasSuffix("px") && style[3] == "\(width)ch"
        }
        func counts() -> [Int] {
            [coordinator.renderCount, coordinator.appliedCount, presenter.checkRecord.loadCount]
        }
        func saveReader(size: Int, spacing: Int, width: Int) throws {
            var reader = MarkdownReaderPreferences()
            reader.typeSize = size
            reader.lineSpacingPercent = spacing
            reader.readingWidth = width
            settings.markdownReader = reader
            try app.settings.save(settings)
        }
        func isCollapsed() -> Bool {
            script(web, "document.querySelector('h2 button').getAttribute('aria-expanded') === 'false'") as? Bool
                == true
        }
        func disclosureHasFocus() -> Bool {
            script(web, "document.activeElement === document.querySelectorAll('h2')[90]?.querySelector('button')")
                as? Bool == true
        }
        check(matchesStyle(15, 23.25, nil), "legacy settings preserve the default Markdown appearance")
        try replaceInPlace("Reader introduction", with: "Reader preface", in: editor)
        waitCurrent(tab, "reader after seed edit")
        try require(window.makeFirstResponder(web), "fixture: focus the reader")
        let anchor = try requireValue(
            script(
                web,
                """
                (() => {
                  document.querySelector('h2 button').click();
                  const blocks = Array.from(document.body.children);
                  const block = blocks.find(node => node.textContent.startsWith('Reading sample 90.'));
                  block.previousElementSibling.querySelector('button').focus({ preventScroll: true });
                  const range = document.createRange();
                  range.setStart(block.firstChild, 0);
                  range.setEnd(block.firstChild, 17);
                  getSelection().removeAllRanges();
                  getSelection().addRange(range);
                  globalThis.textTankPreviewSync.show(blocks.indexOf(block), 0.35);
                  return globalThis.textTankPreviewSync.place();
                })()
                """) as? [Double], "fixture: midway through the long reader")
        settle(0.1)
        let selected = script(web, "getSelection().toString()") as? String
        try require(
            anchor.count == 2 && anchor[1] > 0.2 && selected == "Reading sample 90"
                && isCollapsed() && disclosureHasFocus() && presenter.followGeneration != 0,
            "fixture: a visible anchor, focused disclosure, selection and a separate collapsed section")
        let firstResponder = window.firstResponder
        let bytes = editor.utf8Data, revision = editor.revision, sourceTop = editor.firstVisibleDocumentLine
        let sourceSelection = [editor.selectionAnchor, editor.selectionCaret]
        let before = counts(), reports = presenter.checkRecord.acceptedScrollReports

        let started = ProcessInfo.processInfo.systemUptime
        try saveReader(size: 24, spacing: 175, width: 75)
        try require(
            wait("reader applies type size, spacing and width") { matchesStyle(24, 42, 75) },
            "reader settings reach the existing page")
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        print(
            String(
                format: "Markdown reader in-place update, 180 sections: %.1f ms (settings save and WebKit probe)",
                elapsed))
        settle(0.15)
        let reflowed = try requireValue(
            script(web, "globalThis.textTankPreviewSync.place()") as? [Double], "reader after reflow")
        check(
            reflowed.count == 2 && reflowed[0] == anchor[0] && abs(reflowed[1] - anchor[1]) < 0.035,
            "reflow preserves the visible block and reading fraction (\(anchor) to \(reflowed))")
        check(
            counts() == before && presenter.checkRecord.acceptedScrollReports == reports,
            "reflow does not render, navigate or report a user scroll in Both")
        check(
            isCollapsed() && script(web, "getSelection().toString()") as? String == selected
                && disclosureHasFocus() && window.firstResponder === firstResponder && tab.previewHasFocus,
            "reflow preserves the fold, DOM selection, disclosure focus and Preview responder")
        let onDisk = try Data(contentsOf: url)
        check(
            editor.utf8Data == bytes && editor.revision == revision && document.isDocumentEdited
                && [editor.selectionAnchor, editor.selectionCaret] == sourceSelection
                && editor.firstVisibleDocumentLine == sourceTop && onDisk == Data(original.utf8),
            "reflow preserves Source bytes, caret, revision, scroll, dirty state and the saved file")

        try replaceInPlace("Reader preface", with: "Reader after editing", in: editor)
        try saveReader(size: 18, spacing: 155, width: 90)
        try saveReader(size: 30, spacing: 200, width: 60)
        waitCurrent(tab, "reader after edit and successive preferences")
        check(
            wait("new page uses the latest reader presets") { matchesStyle(30, 60, 60) }
                && pageText(tab).contains("Reader after editing") && isCollapsed() && counts() == before.map { $0 + 1 },
            "one new render retains the collapse and the latest settings")

        window.setContentSize(window.contentMinSize)
        window.contentView?.layoutSubtreeIfNeeded()
        var widths: [Double] = []
        let overflowFits = wait("WebKit lays out its resized reading column", timeout: 3) {
            widths =
                script(
                    web,
                    """
                    (() => {
                      const [wide, short] = document.querySelectorAll('pre');
                      const table = document.querySelector('table');
                      table.scrollLeft = 10000;
                      return [wide.scrollWidth, wide.clientWidth, short.scrollWidth, short.clientWidth,
                          table.clientWidth, table.scrollWidth, table.scrollLeft,
                          document.documentElement.scrollWidth, window.innerWidth];
                    })()
                    """) as? [Double] ?? []
            return widths.count == 9 && widths[0] > widths[1] && widths[2] == widths[3]
                && widths[4] > 0 && widths[5] > widths[4] && widths[6] > 0 && widths[7] <= widths[8] + 1
                && abs(widths[8] - web.bounds.width) <= 1
        }
        check(
            overflowFits,
            "at minimum Both size, wide code and tables scroll within the reading column (\(widths))")
        try require(
            wait("wide code becomes a named keyboard stop") {
                script(
                    web,
                    """
                    (() => {
                      const [wide, short] = document.querySelectorAll('pre');
                      return wide.tabIndex === 0 && wide.getAttribute('aria-label') === 'Code block'
                        && short.tabIndex < 0;
                    })()
                    """) as? Bool == true
            }, "only the overflowing code block becomes a named keyboard stop")
        try require(window.makeFirstResponder(web), "fixture: focus the narrow reader")
        _ = script(web, "document.querySelector('h2:last-of-type button').focus(); 0")
        try press("\t", code: 48, in: web)
        try require(
            wait("Tab reaches code") { script(web, "document.activeElement.tagName") as? String == "PRE" },
            "Tab reaches the wide code block")
        // Give WebKit's native key handler time to adopt the new DOM focus.
        settle(0.18)
        // One ordinary tap. Delivering key-up in the same run-loop turn as
        // key-down intermittently failed to demonstrate scrolling on hosted Macs.
        // Observe the actual target and event pair without scrolling it ourselves.
        try require(
            script(
                web,
                """
                (() => {
                    const block = document.querySelector('pre');
                    if (block !== document.activeElement || block.scrollLeft !== 0 ||
                        block.scrollWidth <= block.clientWidth) return false;
                    const events = [];
                    for (const name of ['keydown', 'keyup']) {
                        document.addEventListener(name, e => {
                            events.push([e.type, e.key, e.repeat, e.target === block, block.scrollLeft]);
                        }, {capture: true, passive: true, once: true});
                    }
                    globalThis.readerTap = {block, events};
                    return true;
                })()
                """) as? Bool == true, "Reader starts on the overflowing code block at the left edge")
        try press("\u{f703}", code: 124, duration: 0.04, in: web)
        let scrolled = wait("keyboard scrolls code") {
            script(
                web,
                """
                readerTap.block === document.activeElement && readerTap.block.scrollLeft > 0 &&
                readerTap.events.length === 2
                """) as? Bool == true
        }
        let trace = script(web, "JSON.stringify([readerTap.events, readerTap.block.scrollLeft])") as? String
        print("Reader Right Arrow events \(trace ?? "missing"), preview focus \(tab.previewHasFocus)")
        check(
            scrolled
                && script(
                    web,
                    """
                    readerTap.events.every(([type, key, repeat, target], i) =>
                        type === ['keydown', 'keyup'][i] && key === 'ArrowRight' && !repeat && target)
                    """) as? Bool == true,
            "the Right Arrow key scrolls the focused code block")
        try press("\t", code: 48, in: web)
        check(
            wait("Tab leaves code") { script(web, "document.activeElement.tagName !== 'PRE'") as? Bool == true },
            "Tab leaves the wide code block and skips the code block that fits")
        check(editor.executeCommand(undo) && editor.utf8Data == bytes, "one Undo restores the seed edit")
        check(
            editor.executeCommand(undo) && editor.utf8Data == Data(original.utf8),
            "the earlier edit remains next in the same Undo history")
        waitCurrent(tab, "reader after Undo")

        let (html, htmlTab) = try open(
            "Other.html",
            """
            <style>body { font: 19px/26px system-ui; max-width: 420px; }</style>
            <body class="markdown"><p>Static HTML.</p><pre>\(String(repeating: "wide", count: 100))</pre></body>
            """, in: folder)
        defer { html.close() }
        try require(htmlTab.setViewMode(.preview), "fixture: static HTML Preview")
        waitCurrent(htmlTab, "static HTML during reader changes")
        let htmlPresenter = try requireValue(htmlTab.previewCoordinator?.pane.webPresenter, "static HTML presenter")
        let htmlWeb = try requireValue(htmlPresenter.webView, "static HTML web view")
        let htmlStyle =
            "(() => { const s = getComputedStyle(document.body); return [s.fontSize,s.lineHeight,s.maxWidth]; })()"
        let htmlBefore = script(htmlWeb, htmlStyle) as? [String]
        let htmlLoads = htmlPresenter.checkRecord.loadCount
        let hiddenCounts = counts()
        try saveReader(size: 18, spacing: 135, width: 0)
        check(
            htmlBefore == ["19px", "26px", "420px"] && script(htmlWeb, htmlStyle) as? [String] == htmlBefore
                && script(htmlWeb, "document.querySelector('pre').hasAttribute('tabindex')") as? Bool == false
                && htmlPresenter.checkRecord.loadCount == htmlLoads,
            "reader settings leave a visible static HTML page and its styles alone")
        tab.host.activate(tab)
        waitCurrent(tab, "previously hidden reader")
        check(
            wait("reader adopts settings when shown again") { matchesStyle(18, 24.3, nil) }
                && counts() == hiddenCounts, "a previously hidden Markdown page adopts preferences without a new render"
        )
    }

    private static func renderedFind(root: URL, app: AppDelegate) throws {
        let search = app.searchController
        let previous = search.sharedQuery
        defer { search.setSharedQuery(previous, from: nil) }
        let (markdown, tab) = try open(
            "Find in Markdown.md",
            "# Top\n\nMatch **needle** here.\n\n## Collapsed\n\nThe Match needle is here.\n",
            in: root)
        defer { markdown.close() }
        let editor = tab.primaryEditor
        let bytes = editor.utf8Data, revision = editor.revision
        try require(tab.setViewMode(.preview), "fixture: Markdown in Preview alone")
        waitCurrent(tab, "Markdown for Preview Find")
        let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "owned Markdown page")
        let highlight = "Array.from(CSS.highlights.get('texttank-preview-find') || [], r => r.toString()).join('')"
        _ = script(web, "document.querySelector('h2 button').click(); 0")
        let sourceState = [editor.selectionAnchor, editor.selectionCaret, editor.firstVisibleDocumentLine]
        tab.showRenderedFind()
        func query(_ value: String, in tab: EditorWindowController) {
            tab.findField.stringValue = value
            tab.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: tab.findField))
        }
        query("Match needle", in: tab)
        try require(
            wait("rendered Markdown first match") {
                tab.renderedFindSession?.result?.matches == 2 && script(web, highlight) as? String == "Match needle"
            }, "finds across inline markup and marks the first match")
        check(
            tab.viewMode == .preview && script(web, "getSelection().toString()") as? String == "",
            "marking a match neither selects DOM text nor opens Both")
        tab.findFromMenu(backwards: false)
        check(
            wait("second rendered match reveals collapsed section") {
                tab.renderedFindSession?.match == 1
                    && script(web, "document.querySelector('h2 button').getAttribute('aria-expanded')") as? String
                        == "true"
            }, "Find Next reveals the section containing the second match")
        tab.findFromMenu(backwards: false)
        check(tab.renderedFindSession?.match == 0, "Find Next wraps within Preview scope")
        query("missing", in: tab)
        query("needle", in: tab)
        check(
            wait("newest rendered query wins") {
                tab.renderedFindSession?.result?.matches == 2 && script(web, highlight) as? String == "needle"
            }, "a superseded query cannot publish its result")
        check(
            editor.utf8Data == bytes && editor.revision == revision
                && [editor.selectionAnchor, editor.selectionCaret, editor.firstVisibleDocumentLine] == sourceState,
            "Preview Find preserves Source bytes, revision, selection and scroll")
        try replaceInPlace("needle", with: "thread", in: editor)
        check(
            wait("invalidated revision") {
                tab.previewCoordinator?.isCurrent == false && tab.renderedFindSession?.result == nil
            }, "an edit invalidates the result before the replacement page")
        waitCurrent(tab, "edited Markdown for Preview Find")
        check(
            wait("replacement page enters the same query") {
                tab.renderedFindSession?.result?.matches == 1
                    && script(web, highlight) as? String == "needle"
            }, "the same query searches only the new Markdown revision")
        check(editor.executeCommand(undo) && editor.utf8Data == bytes, "the edit remains one Undo")
        waitCurrent(tab, "reader after Undo for Preview Find")
        tab.hideFind(nil)
        check(
            wait("Preview Find closes and returns focus") {
                tab.renderedFindSession == nil && !tab.findBarVisible && tab.previewHasFocus
                    && script(web, highlight) as? String == ""
            }, "Done clears the mark and returns the keyboard to Preview")
        tab.showFind(nil)
        check(
            tab.viewMode == .both && tab.findBarVisible && tab.renderedFindSession == nil,
            "Command-F handler still opens Source Find beside Preview")
        tab.hideFind(nil)
        try require(tab.hostWindow?.makeFirstResponder(editor) == true, "fixture: Source focused in Both")
        tab.showRenderedFind()
        tab.hideFind(nil)
        check(
            (tab.hostWindow?.firstResponder as? NSView)?.isDescendant(of: editor) == true,
            "closing Preview Find returns to the Source responder that opened it in Both")

        let csv = (0..<80).map { row in
            (0..<18).map { column in row == 79 && column == 17 ? "late needle" : "cell" }.joined(separator: ",")
        }.joined(separator: "\n")
        let (tableDocument, tableTab) = try open("Find in Table.csv", csv, in: root)
        defer { tableDocument.close() }
        try require(tableTab.setViewMode(.both), "fixture: CSV in Both")
        waitCurrent(tableTab, "CSV for Preview Find")
        let presenter = try requireValue(tableTab.previewCoordinator?.pane.tablePresenter, "owned CSV table")
        let selected = IndexSet(integer: 1)
        presenter.tableView.selectRowIndexes(selected, byExtendingSelection: false)
        let sourceLine = tableTab.primaryEditor.firstVisibleDocumentLine
        tableTab.showRenderedFind()
        query("needle", in: tableTab)
        try require(
            wait("find the late CSV cell") {
                presenter.tableView.renderedFindMatch?.row == 79 && presenter.tableView.renderedFindMatch?.column == 17
            }, "Find locates a late offscreen CSV cell")
        let clip = presenter.scrollView.contentView.bounds
        check(
            clip.minX > 0 && clip.minY > 0 && presenter.tableView.selectedRowIndexes == selected
                && tableTab.primaryEditor.firstVisibleDocumentLine == sourceLine,
            "Preview Find reveals both axes without selecting a row or scrolling Source")
        tableTab.host.activate(tab)
        check(
            !tableTab.findBarVisible && presenter.tableView.renderedFindMatch == nil,
            "switching tabs ends the old tab's rendered Find")
    }

    // MARK: HTML

    private static let pixel = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    private static func portablePage(root: URL, listener: LoopbackListener) throws {
        let folder = root.appendingPathComponent("portable")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let local = folder.appendingPathComponent("image.png")
        try pixel.write(to: local)
        try pixel.write(to: folder.appendingPathComponent("end.png"))
        let missing = (0..<12).map { "![Missing](absent-\($0).png)" }.joined(separator: "\n\n")
        let long = String(repeating: "example", count: 29)
        let text = """
            # Offline café

            ![Dot](image.png)

            ![Remote](http://127.0.0.1:\(listener.port)/must-not-load.png)

            [Title](https://example.invalid/hidden) and **bold**.

            <script>document.title='changed'</script>

            ![Long](\(long).png)

            \(missing)

            ![Last](end.png)
            """
        let (doc, tab) = try open("page.md", text, in: folder)
        defer { doc.close() }
        let window = try requireValue(tab.hostWindow, "118 workspace")
        defer { window.attachedSheet?.cancelOperation(nil) }
        let item = try requireValue(
            NSApp.mainMenu?.item(withTitle: "File")?.submenu?.item(withTitle: "Document")?.submenu?.item(
                withTitle: "Export Standalone HTML…"), "118 menu")
        check(!tab.validateMenuItem(item), "118 Source export is separate")
        tab.setViewMode(.both)
        waitCurrent(tab, "118 rendered Markdown")
        let revision = doc.editor.revision
        let file = root.appendingPathComponent("moved.html")
        var writes = 0
        func ready(_ title: String) throws -> NSWindow {
            try require(
                wait("118 " + title) {
                    guard let sheet = window.attachedSheet, sheet.title == title else { return false }
                    return MarkdownDocumentLinkChecks.views(sheet.contentView).contains {
                        $0.identifier?.rawValue == "output.proceed" && ($0 as? NSButton)?.isEnabled == true
                    }
                }, "118 review ready")
            return try requireValue(window.attachedSheet, "118 sheet")
        }
        func start() throws -> NSWindow {
            try require(tab.validateMenuItem(item), "118 available for current Markdown")
            tab.beginStandaloneExport { callback in
                writes += 1
                callback(file)
            }
            return try ready("Choose Page Contents")
        }
        let canceled = try start()
        canceled.cancelOperation(nil)
        try require(
            wait("118 cancelled") { tab.standaloneExport == nil && window.attachedSheet == nil },
            "118 Escape exits before writing")
        check(writes == 0 && !FileManager.default.fileExists(atPath: file.path), "118 no destination on Cancel")
        let options = try start()
        try inspectReview(
            options, name: "118-options",
            identifiers: ["portable.style", "portable.image.0", "portable.image.1", "output.proceed"])
        let controls = MarkdownDocumentLinkChecks.views(options.contentView).compactMap { $0 as? NSButton }
        let image = try requireValue(
            controls.first { $0.identifier?.rawValue == "portable.image.0" }, "118 local image")
        let remote = try requireValue(
            MarkdownDocumentLinkChecks.views(options.contentView).first {
                $0.identifier?.rawValue == "portable.image.1"
            } as? NSTextField, "118 remote image")
        check(
            image.isEnabled && image.state == .off && remote.stringValue.contains("Omitted")
                && remote.stringValue.contains("External") && remote.textColor == .labelColor,
            "118 only local asset may be selected, off by default")
        let last = try requireValue(
            controls.first { $0.identifier?.rawValue == "portable.image.15" }, "118 last local image")
        options.setContentSize(options.contentMinSize)
        options.contentView?.layoutSubtreeIfNeeded()
        _ = options.makeFirstResponder(image)
        try outputTab(options)
        settle(0.1)
        check(
            options.firstResponder === last && !last.visibleRect.isEmpty,
            "118 Tab scrolls to the next eligible image past long and unavailable entries")
        try outputTab(options, backward: true)
        check(
            options.firstResponder === image && !image.visibleRect.isEmpty,
            "118 reverse navigation scrolls to the first eligible image")
        image.performClick(nil)
        try approveOutput(options)
        let review = try ready("Review Offline Page")
        try inspectReview(review, name: "118-review", identifiers: ["portable.inventory", "output.proceed"])
        let views = MarkdownDocumentLinkChecks.views(review.contentView)
        let list = try requireValue(
            views.compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == "portable.inventory" },
            "118 review list")
        check(
            list.string.contains("Included") && list.string.contains("image.png") && list.string.contains("Omitted")
                && list.string.contains("Embedded styles"), "118 lists reviewed styles, inclusions and omissions")
        let preview = try requireValue(views.compactMap { $0 as? WKWebView }.first, "118 offline review view")
        check(script(preview, "document.images[0].naturalWidth") as? Int == 1, "118 selected pixels visible")
        _ = review.makeFirstResponder(preview)
        try outputTab(review)
        check(review.firstResponder === list, "118 Tab to inventory")
        try outputTab(review)
        check((review.firstResponder as? NSButton)?.keyEquivalent == "\u{1b}", "118 Tab to Cancel")
        try outputTab(review, backward: true)
        check(review.firstResponder === list, "118 Shift-Tab returns to inventory")
        try approveOutput(review)
        try require(wait("118 save") { tab.standaloneExport == nil }, "118 save ends")
        let data = try Data(contentsOf: file)
        let string = String(decoding: data, as: UTF8.self)
        check(
            writes == 1 && !string.contains("127.0.0.1") && !string.contains("example.invalid")
                && !string.contains("texttank-preview:") && !string.contains("<script>")
                && !string.contains(folder.path) && string.contains("data:image/png;base64,"),
            "118 saved bytes exclude links, scripts and local references")
        // No Preview scheme, extensions, rules, script worlds or app delegate. The only
        // local read grant is for the new file, stored away from its original assets.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let browser = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 500), configuration: configuration)
        _ = browser.loadFileURL(file, allowingReadAccessTo: file)
        try require(
            wait("118 independent browser") {
                !browser.isLoading
                    && script(
                        browser,
                        "document.images.length === 1 && document.images[0].naturalWidth === 1 && document.querySelector('strong')?.textContent === 'bold' && document.title === 'Markdown'"
                    ) as? Bool == true
            }, "118 saved file opens independently with local image")
        settle(0.15)
        check(listener.connections == 1, "118 no new loopback requests after the positive control")
        let collision = try start()
        window.endSheet(collision, returnCode: .OK)
        let plain = try ready("Review Offline Page")
        window.endSheet(plain, returnCode: .OK)
        try require(wait("118 existing target") { tab.standaloneExport == nil }, "118 refuses collision")
        let kept = try Data(contentsOf: file)
        check(kept == data && writes == 2, "118 existing file kept")
        let stale = try start()
        doc.editor.replaceSelection("updated")
        window.endSheet(stale, returnCode: .OK)
        try require(wait("118 stale source") { tab.standaloneExport == nil }, "118 refuses a stale request")
        _ = doc.editor.executeCommand(EditorCommand.undo.nativeIdentifier)
        check(
            doc.editor.revision != revision && doc.editor.utf8Data == Data(text.utf8) && writes == 2,
            "118 leaves source changes undoable and avoids stale Save")
    }

    private static func staticHTML(root: URL, listener: LoopbackListener, opened: Box<[URL]>) throws {
        let folder = root.appendingPathComponent("site/pages")
        let outside = root.appendingPathComponent("site/outside")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("img"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try pixel.write(to: folder.appendingPathComponent("img/ok.png"))
        try pixel.write(to: outside.appendingPathComponent("secret.png"))
        try Data("body { margin-left: 37px; }\n@import url(\"\(listener.base)/imported-by-local.css\");\n".utf8)
            .write(to: folder.appendingPathComponent("style.css"))
        try Data("not an image".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("escape.png"),
            withDestinationURL: outside.appendingPathComponent("secret.png"))
        let base = listener.base
        let html = """
            <!DOCTYPE html>
            <html>
            <head>
            <title>Fixture</title>
            <meta http-equiv="refresh" content="0; url=\(base)/refresh">
            <link rel="stylesheet" href="style.css">
            <link rel="stylesheet" href="\(base)/remote.css">
            <link rel="preconnect" href="\(base)">
            <link rel="prefetch" href="\(base)/prefetch">
            <style>
            @import url("\(base)/import.css");
            @font-face { font-family: Remote; src: url("\(base)/font.woff2"); }
            h1 { font-family: Remote, sans-serif; background: url("\(base)/background.png"); }
            </style>
            <script>document.title = "Script ran"; document.documentElement.setAttribute("data-ran", "inline");</script>
            <script src="\(base)/remote.js"></script>
            </head>
            <body onload="document.title = 'Onload ran'">
            <h1 id="heading">Static page</h1>
            <img id="ok" src="img/ok.png">
            <img id="remote" src="\(base)/remote.png" onerror="document.title = 'Onerror ran'">
            <img id="escape" src="escape.png">
            <img id="parent" src="../outside/secret.png">
            <img id="text" src="notes.txt">
            <img id="missing" src="img/missing.png">
            <iframe src="\(base)/frame.html"></iframe>
            <video src="\(base)/movie.mp4" autoplay></video>
            <a id="external" href="\(base)/clicked">external link</a>
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="40" height="20">
            <a id="drawn" href="\(base)/drawn"><text y="15">a</text></a>
            <a id="drawnOld" xlink:href="\(base)/drawn-old"><text x="20" y="15">b</text></a></svg>
            <a id="pinged" href="#heading" ping="\(base)/ping">anchor with a ping</a>
            <a id="local" href="other.html">local page</a>
            <a id="anchor" href="#heading">anchor</a>
            <form id="form" action="\(base)/form" method="post"><input name="q" value="1"></form>
            </body>
            </html>

            """
        let (document, tab) = try open(write(html, "page.html", in: folder))
        check(tab.setViewMode(.preview), "an HTML document shows Preview")
        waitCurrent(tab, "HTML render")
        settle(0.6)
        let pane = try requireValue(tab.previewCoordinator?.pane, "pane")
        let presenter = try requireValue(pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        let handler = presenter.handler
        check(
            tab.previewCoordinator?.renderCount == 1 && presenter.checkRecord.loadCount == 1
                && presenter.checkRecord.contentLostCount == 0,
            "showing Preview rendered and loaded the page once")

        picture(tab, "html")
        check(
            listener.connections == 1,
            "HTML with external image, script, stylesheet, frame, font, @import, prefetch, ping, video and meta refresh made no network connection"
        )
        check(
            web.configuration.defaultWebpagePreferences.allowsContentJavaScript == false
                && !web.configuration.websiteDataStore.isPersistent && !web.isInspectable,
            "the web view has page JavaScript off, a non-persistent data store and no inspector")
        check(
            web.title == "Fixture" && script(web, "document.documentElement.getAttribute('data-ran')") is NSNull,
            "the inline script, onload and onerror handlers did not run: title is \(web.title ?? "nil")")
        check(
            script(web, "document.getElementById('heading').textContent") as? String == "Static page",
            "the application's own script world can read the page although page scripts are off")
        let served = handler.checkRecord.servedLocalFileNames.sorted()
        check(
            served == ["ok.png", "style.css"],
            "the scheme handler served exactly the local image and stylesheet: \(served)")
        check(
            (script(web, "document.getElementById('ok').naturalWidth") as? Int ?? 0) == 1,
            "the allowed local image loaded (natural width 1)")
        check(
            script(web, "getComputedStyle(document.body).marginLeft") as? String == "37px",
            "the allowed local stylesheet was applied")
        for id in ["remote", "escape", "parent", "text", "missing"] {
            check(
                (script(web, "document.getElementById('\(id)').naturalWidth") as? Int ?? -1) == 0,
                "image '\(id)' did not load")
        }
        check(
            handler.refusedLocalFiles == 3 && handler.missingLocalFiles == 1,
            "the symbolic link out of the folder, the ../ path and the text file were refused (\(handler.refusedLocalFiles)); one file was missing (\(handler.missingLocalFiles))"
        )
        let message = pane.message ?? ""
        check(
            message.contains("external resources were blocked.") && message.contains("scripts were not run.")
                && message.contains("1 local file could not be found.")
                && message.contains("3 local files were not loaded."),
            "the message row counts what was blocked, not run, missing and refused: \(message)")
        check(
            NativeFixtureEnvironment.announcements.contains(message),
            "DS-72 the message row's sentence is announced")
        let decisions = presenter.checkRecord.recentDecisions
        check(
            decisions.contains { $0.url?.absoluteString == "\(base)/refresh" && $0.decision == .cancel },
            "the meta refresh was attempted and cancelled by the navigation rule: \(decisions.map { "\($0.url?.absoluteString ?? "nil") \($0.decision)" })"
        )
        check(
            handler.checkRecord.pageServeCount == 1 && web.url?.scheme == PreviewScheme.name,
            "and the page was neither left nor loaded again (\(handler.checkRecord.recentRequestPaths.count) requests)")

        // Navigation: nothing leaves the page except a clicked external link, through the opener.
        let pageURL = web.url
        opened.value = []
        func unchanged(_ label: String) {
            settle(0.3)
            let trace = presenter.checkRecord.recentDecisions.suffix(3).map {
                "\($0.url?.absoluteString ?? "nil") \($0.decision)"
            }
            check(
                (script(web, "location.href") as? String) == pageURL?.absoluteString && web.title == "Fixture"
                    && opened.value.isEmpty
                    && handler.checkRecord.pageServeCount == 1 && listener.connections == 1,
                "navigation cancelled, nothing loaded, no connection: \(label) \(trace) served \(handler.checkRecord.pageServeCount) connections \(listener.connections - 1) title \(web.title ?? "nil")"
            )
        }
        _ = script(web, "document.getElementById('form').submit(); 1")
        unchanged("a form post")
        _ = script(web, "document.getElementById('local').click(); 1")
        unchanged("a link to a local page")
        web.load(URLRequest(url: URL(fileURLWithPath: "/etc/hosts")))
        unchanged("a file: load")
        web.load(URLRequest(url: URL(string: "javascript:document.title='url ran'")!))
        unchanged("a javascript: load")
        // An external link opens only after a pointer press and release on it. The events below
        // are made by the application's own script; a physical click is not exercised here.
        let press = """
            function pointer(type, id, count) {
              return document.getElementById(id).dispatchEvent(
                new MouseEvent(type, {bubbles: true, cancelable: true, view: window, detail: count}));
            }
            """
        _ = script(web, "document.getElementById('external').click(); 1")
        unchanged("an external link activated with no pointer press, as Return on a focused link does")
        _ = script(web, press + "pointer('click', 'external', 0); 1")
        unchanged("a click event with a click count of zero")
        _ = script(web, press + "pointer('mousedown', 'local', 1); pointer('click', 'external', 1); 1")
        unchanged("a press on one link and a click on another")
        _ = script(web, "document.getElementById('anchor').click(); 1")
        settle(0.2)
        check(
            web.url?.fragment == "heading" && handler.checkRecord.pageServeCount == 1,
            "an anchor inside the page is followed without a reload")
        _ = script(web, "document.getElementById('pinged').click(); 1")
        settle(0.4)
        check(listener.connections == 1, "a link's ping is not sent (\(listener.connections - 1))")
        _ = script(
            web,
            press
                + "pointer('mousedown', 'external', 1); pointer('mouseup', 'external', 1); pointer('click', 'external', 1); 1"
        )
        wait("external link routed") { !opened.value.isEmpty }
        settle(0.5)
        check(
            opened.value == [URL(string: "\(base)/clicked")!],
            "a press and release of the pointer on an http link hands it to the opener, once: \(opened.value)")
        check(
            (script(web, "location.href") as? String)?.hasPrefix("texttank-preview:") == true
                && handler.checkRecord.pageServeCount == 1 && listener.connections == 1,
            "and the web view itself neither navigated nor made a connection for the click or its ping (\(listener.connections - 1))"
        )
        opened.value = []
        _ = script(web, "document.getElementById('external').click(); 1")
        settle(0.3)
        check(opened.value.isEmpty, "the earlier press does not carry over to a later activation without one")
        // A link drawn inside an SVG, with either spelling of its address, behaves the same way.
        for (id, path) in [("drawn", "drawn"), ("drawnOld", "drawn-old")] {
            opened.value = []
            _ = script(web, press + "pointer('click', '\(id)', 1); 1")
            settle(0.3)
            check(
                opened.value.isEmpty && listener.connections == 1 && handler.checkRecord.pageServeCount == 1,
                "an SVG link clicked with no pointer press opens nothing and connects nowhere (\(id))")
            _ = script(web, press + "pointer('mousedown', '\(id)', 1); pointer('click', '\(id)', 1); 1")
            wait("SVG link routed") { !opened.value.isEmpty }
            settle(0.3)
            check(
                opened.value == [URL(string: "\(base)/\(path)")!] && listener.connections == 1,
                "a pressed SVG link is handed to the opener once and the web view makes no connection (\(id)): \(opened.value)"
            )
        }
        opened.value = []
        // An http: load started through the web view's own API is not checked against the
        // listener: WebKit connects ahead of asking the navigation delegate for such a load, and
        // nothing in the application makes one. The rule itself is checked above as a function.
        let menu = NSMenu()
        for identifier in [
            "WKMenuItemIdentifierReload", "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierDownloadLinkedFile"
        ] {
            let item = NSMenuItem(title: identifier, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(item)
        }
        if let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)
        {
            web.willOpenMenu(menu, with: event)
            check(
                menu.items.map { $0.identifier?.rawValue } == ["WKMenuItemIdentifierCopy"],
                "the preview's context menu offers Copy and nothing that loads")
        }

        // An untitled HTML document may load no local file at all.
        let untitled = DocumentFactory.makeUntitled()
        untitled.editor.text =
            "<html><body><p id=p>Untitled page</p><img id=i src=\"\(folder.path)/img/ok.png\"><img src=img/ok.png></body></html>"
        check(untitled.applyLanguage("html", using: EditorServices.current?.languages), "fixture: HTML language")
        let untitledTab = try requireValue(untitled.presentation, "untitled tab")
        untitledTab.setViewMode(.preview)
        waitCurrent(untitledTab, "untitled HTML")
        settle(0.3)
        let untitledHandler = try requireValue(untitledTab.previewCoordinator?.pane.webPresenter?.handler, "handler")
        check(
            untitledHandler.checkRecord.servedLocalFileNames.isEmpty && untitledHandler.refusedLocalFiles == 2
                && pageText(untitledTab).contains("Untitled page"),
            "an untitled HTML document is previewed and is served no local file (refused \(untitledHandler.refusedLocalFiles))"
        )
        untitled.close()
        document.close()
    }

    // MARK: SVG

    private static func svg(root: URL, listener: LoopbackListener) throws {
        let base = listener.base
        let image = """
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="40" height="30">
            <style>@import url("\(base)/svg.css"); rect { stroke: url("\(base)/paint.svg#p"); }</style>
            <script>document.title = "svg script ran"</script>
            <script xlink:href="\(base)/svg.js"/>
            <image href="\(base)/svg-image.png" width="10" height="10"/>
            <use href="\(base)/sprite.svg#a"/>
            <rect id="shape" width="40" height="30" fill="red" onload="alert(1)"/>
            </svg>

            """
        let (document, tab) = try open("art.svg", image, in: root.appendingPathComponent("svg"))
        check(tab.setViewMode(.both), "an SVG document shows Both")
        waitCurrent(tab, "SVG render")
        settle(0.5)
        let pane = try requireValue(tab.previewCoordinator?.pane, "pane")
        let presenter = try requireValue(pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        check(
            listener.connections == 1,
            "SVG with a script, an external image, use and @import made no network connection")
        check(
            presenter.handler.checkRecord.imageServeCount == 1
                && presenter.handler.checkRecord.lastImageLength == image.utf8.count,
            "the image is served once, from memory, at the length of the document's current text")
        check(
            (script(web, "document.querySelector('img').naturalWidth") as? Int ?? 0) == 40 && web.title == "art.svg",
            "it is shown through an img element at its own size, and its script did not run")
        let message = pane.message ?? ""
        check(
            message.contains("external resources were blocked.") && message.contains("scripts were not run."),
            "the message row says what the image cannot do: \(message)")

        try replace("fill=\"red\"", with: "fill=\"blue\" rx=\"4\"", in: tab.primaryEditor)
        waitCurrent(tab, "SVG after edit")
        picture(tab, "svg")
        let edited = tab.primaryEditor.text
        check(
            presenter.handler.checkRecord.imageServeCount == 2 && edited.contains("fill=\"blue\" rx=\"4\"")
                && presenter.handler.checkRecord.lastImageLength == edited.utf8.count
                && edited.utf8.count != image.utf8.count,
            "editing the fill renders again and serves an image of the new text's length")
        // The served bytes themselves are compared in "scheme handler responses".

        tab.primaryEditor.text = "<?xml version=\"1.0\"?>\n<note><to>someone</to></note>\n"
        waitCurrent(tab, "not an SVG")
        check(
            pane.explanation == SVGPolicy.notSVGMessage && presenter.view.isHidden
                && presenter.handler.checkRecord.imageServeCount == 2,
            "XML that is not SVG shows the sentence instead of an image: \(pane.explanation ?? "nil")")
        tab.primaryEditor.text = ""
        waitCurrent(tab, "empty document")
        check(pane.explanation == PreviewMessages.emptyDocument, "DS-85 an empty document says what to do next")
        settle(0.3)
        check(listener.connections == 1, "no SVG state made a network connection")
        document.close()
    }

    // MARK: Delimited text

    private static func previewSelection(root: URL, listener: LoopbackListener) throws {
        let folder = root.appendingPathComponent("preview-selection")
        func checkPage(
            _ name: String, text: String, selector: String, start: Int, end: Int,
            expectedPrefix: String, expected: String, endSelector: String? = nil
        ) throws {
            let (document, tab) = try open(name, text, in: folder)
            defer { document.close() }
            let editor = tab.primaryEditor, revision = editor.revision, undo = editor.historyName(redo: false)
            _ = tab.setViewMode(.preview)
            waitCurrent(tab, "selection fixture " + name)
            let web = try requireValue(tab.previewCoordinator?.pane.webPresenter?.webView, "selection web view")
            tab.hostWindow?.makeFirstResponder(web)
            let focus = tab.hostWindow?.firstResponder
            _ = script(
                web,
                """
                (() => { const node = document.querySelector('\(selector)').firstChild, r = document.createRange();
                  r.setStart(node,\(start)); r.setEnd(document.querySelector('\(endSelector ?? selector)').firstChild,\(end));
                  const s = getSelection(); s.removeAllRanges(); s.addRange(r); return s.toString(); })()
                """)
            let from = expectedPrefix.utf8.count, to = from + expected.utf8.count
            wait("preview selection reaches its exact source bytes: " + name, timeout: 5) {
                editor.selectionStart == from && editor.selectionEnd == to
            }
            check(
                tab.viewMode == .both && tab.hostWindow?.firstResponder === focus,
                "revealing Source alongside Preview preserves its responder: " + name)
            check(
                editor.utf8Data == Data(text.utf8) && editor.revision == revision
                    && editor.historyName(redo: false) == undo && !editor.modified,
                "a preview selection changes only the view: " + name)
        }
        let prefix = "same\r\n\r\n🦊 and **same** then **"
        try checkPage(
            "repeat.md", text: prefix + "same**\r\n", selector: "p:nth-of-type(2) strong:last-child",
            start: 1, end: 3, expectedPrefix: prefix + "s", expected: "am")
        let richPrefix = "Details: **"
        try checkPage(
            "format.md", text: richPrefix + "one** and [two][ref]\n\n[ref]: /local\n",
            selector: "strong", start: 0, end: 3, expectedPrefix: richPrefix, expected: "one** and [two",
            endSelector: "a")
        let initialConnections = listener.connections
        let html = "<html><head><title>copy</title></head><body><p>🌲 &amp; x</p><p title='🌲 &amp; x'>"
        try checkPage(
            "entity.html",
            text: html + "🌲 &amp; x</p><img src='http://127.0.0.1:\(listener.port)/proof'></body></html>",
            selector: "p:nth-of-type(2)", start: 0, end: 4,
            expectedPrefix: html, expected: "🌲 &amp;")

        settle(0.15)
        check(listener.connections == initialConnections, "the detached selection proof never loads remote resources")

        let large = "<!--" + String(repeating: "x", count: 512 * 1024) + "--><p>choose</p>"
        let (largeDocument, largeTab) = try open("large.html", large, in: folder)
        defer { largeDocument.close() }
        largeTab.setViewMode(.preview)
        waitCurrent(largeTab, "bounded selection fixture")
        _ = script(
            largeTab.previewCoordinator?.pane.webPresenter?.webView,
            "getSelection().selectAllChildren(document.querySelector('p')); true")
        wait("an unresolvable selection explains why Source did not move", timeout: 5) {
            largeTab.statusText == "TextTank couldn’t locate this selection in Source."
        }
        check(
            largeTab.viewMode == .preview && largeTab.primaryEditor.selectionCaret == 0,
            "an unresolvable selection preserves the mode and caret")

        let (document, tab) = try open("stale.md", "old text\n", in: folder)
        defer { document.close() }
        tab.setViewMode(.both)
        waitCurrent(tab, "stale selection fixture")
        let coordinator = try requireValue(tab.previewCoordinator, "selection coordinator")
        coordinator.debounceInterval = { _ in 60 }
        let editor = tab.primaryEditor
        _ = editor.setSelectionAnchor(0, caret: 0)
        _ = editor.replaceSelection("added ")
        _ = script(
            coordinator.pane.webPresenter?.webView,
            """
            getSelection().selectAllChildren(document.body.querySelector('p')); true
            """)
        settle(0.3)
        check(
            editor.selectionStart == 6 && editor.selectionEnd == 6,
            "a selection from the page before the edit leaves the source caret alone")
    }

    private static func delimited(root: URL) throws {
        let folder = root.appendingPathComponent("tables")
        let csv =
            "name,value,note\n\"a,b\",00123,=SUM(A1)\n\"line1\nline2\",+1,1e5\n,,\nshort\nx, y ,z,extra\n\"unterminated,1,2"
        let (document, tab) = try open("data.csv", csv, in: folder)
        check(tab.setViewMode(.preview), "a CSV document shows Preview")
        waitCurrent(tab, "CSV")
        let pane = try requireValue(tab.previewCoordinator?.pane, "pane")
        let presenter = try requireValue(pane.tablePresenter, "table presenter")
        let table = try requireValue(presenter.table, "parsed table")
        check(!tab.canReviewTable, "incomplete CSV stays readable but cannot be exported as complete")
        let expected: [[String]] = [
            ["name", "value", "note", ""], ["a,b", "00123", "=SUM(A1)", ""], ["line1\nline2", "+1", "1e5", ""],
            ["", "", "", ""], ["short", "", "", ""], ["x", " y ", "z", "extra"], ["unterminated,1,2", "", "", ""]
        ]
        check(
            table.rowCount == 7 && table.columnCount == 4,
            "CSV has 7 rows and 4 columns: \(table.rowCount) × \(table.columnCount)")
        check((0..<table.rowCount).map(table.row) == expected, "every CSV cell is the text exactly as written")
        check(table.rowLines == [1, 2, 3, 5, 6, 7, 8], "each row knows the source line it starts on: \(table.rowLines)")
        check(
            presenter.tableView.numberOfRows == 7 && presenter.tableView.numberOfColumns == 5
                && presenter.tableView.tableColumns.map(\.title) == ["Line", "A", "B", "C", "D"],
            "the table view has a line column and four lettered columns")
        func shown(_ row: Int, _ column: Int) -> String? {
            presenter.tableView(presenter.tableView, objectValueFor: presenter.tableView.tableColumns[column], row: row)
                as? String
        }
        check(
            shown(1, 2) == "00123" && shown(1, 3) == "=SUM(A1)" && shown(2, 2) == "+1" && shown(2, 3) == "1e5"
                && shown(5, 2) == " y " && shown(1, 1) == "a,b",
            "leading zeros, formula-like text, signs, exponents and spaces are shown as typed, never interpreted")
        check(
            shown(3, 1) == "" && shown(4, 2) == "" && shown(4, 4) == "",
            "empty cells and the cells a short row lacks are empty")
        check(shown(2, 0) == "3" && shown(3, 0) == "5", "the line column shows where each row starts")
        var cellRect = NSRect.zero
        check(
            shown(2, 1) == "line1⏎line2"
                && presenter.tableView(
                    presenter.tableView, toolTipFor: NSCell(), rect: &cellRect,
                    tableColumn: presenter.tableView.tableColumns[1],
                    row: 2, mouseLocation: .zero) == "line1\nline2",
            "a cell with a line break is drawn on one line with a mark; its tooltip is the whole value")
        let message = pane.message ?? ""
        check(
            message
                == "Row 7 opens a quoted value that is never closed. The rest of the document is shown as one value.",
            "the message row reports the quote that is never closed: \(message)")
        picture(tab, "csv")
        check(tab.keyboardFocusView === presenter.tableView, "the table takes the keyboard in Preview")
        presenter.tableView.selectRowIndexes([1, 2], byExtendingSelection: false)
        let start = "name,value,note\n".utf8.count
        let end = start + "\"a,b\",00123,=SUM(A1)\n\"line1\nline2\",+1,1e5".utf8.count
        check(
            tab.viewMode == .both && tab.primaryEditor.selectionStart == start && tab.primaryEditor.selectionEnd == end,
            "selected CSV rows map to the original quoted and multiline records")
        check(
            presenter.selectedRowsText() == "a,b\t00123\t=SUM(A1)\n\"line1\nline2\"\t+1\t1e5",
            "Copy gives the selected rows as tab-separated text")
        check(
            presenter.tableView.responds(to: #selector(NSText.copy(_:)))
                && presenter.tableView.accessibilityLabel() == "Preview of data.csv"
                && presenter.tableView.accessibilityRole() == .table,
            "the table answers Copy, has the table role and is labelled after its document")
        tab.setViewMode(.both)
        tab.hostWindow?.makeFirstResponder(presenter.tableView)
        tab.hostWindow?.selectKeyView(following: presenter.tableView)
        check(
            (tab.hostWindow?.firstResponder as? NSView)?.isDescendant(of: tab.split) == true,
            "DS-73 in Both, the key view after the table is the source editor (Tab leaves the table)")
        tab.setViewMode(.preview)

        // An edit keeps the selection where the rows still exist.
        tab.primaryEditor.text = "a,b\n1,2\n3,\"4\"x\n"
        waitCurrent(tab, "CSV after edit")
        check(
            presenter.table?.rowCount == 3 && presenter.tableView.selectedRowIndexes == IndexSet([1, 2])
                && presenter.tableView.numberOfColumns == 3,
            "a new parse replaces the rows and columns and keeps the selection")
        check(
            pane.message == "Row 3 has a quotation mark in an unexpected place. It is shown as written.",
            "a stray quotation mark is reported: \(pane.message ?? "nil")")
        document.close()

        let tsv = "a\tb\tc\n\"q\tr\"\t007\t\n,\t=1+1\t\"multi\nline\"\n"
        let (tabDocument, tabTab) = try open("data.tsv", tsv, in: folder)
        tabTab.setViewMode(.both)
        waitCurrent(tabTab, "TSV")
        let tsvTable = try requireValue(tabTab.previewCoordinator?.pane.tablePresenter?.table, "TSV table")
        check(
            (0..<tsvTable.rowCount).map(tsvTable.row) == [
                ["a", "b", "c"], ["q\tr", "007", ""], [",", "=1+1", "multi\nline"]
            ],
            "TSV: a quoted tab, a leading zero, an empty cell, a comma and an embedded line break are kept as written")
        check(
            tsvTable.columnCount == 3 && tsvTable.diagnostics.isEmpty && tabTab.previewCoordinator?.pane.message == nil,
            "well-formed TSV has no message row")
        try require(tabTab.canReviewTable, "complete TSV allows Review Table in Both")
        let reviewItem = try requireValue(
            tabTab.previewCoordinator?.pane.tablePresenter?.tableView.menu?.item(withTitle: "Review Table…"),
            "contextual table review")
        let otherPane = NSMenuItem(title: "Review Table…", action: reviewItem.action, keyEquivalent: "")
        otherPane.representedObject = UUID()
        check(
            reviewItem.representedObject is UUID && tabTab.validateMenuItem(reviewItem)
                && !tabTab.validateMenuItem(otherPane),
            "only the originating table can receive a contextual review action")
        let parent = try requireValue(tabTab.hostWindow, "table review window")
        let sheet = TableReviewSheet(tabTab, document: tabDocument, table: tsvTable)
        sheet.begin(in: parent)
        defer { sheet.endReview() }
        try require(wait("initial table review") { sheet.result != nil }, "review loads")
        check(
            sheet.result?.riskCount == 3 && !sheet.apply.isEnabled && !tabTab.canReviewTable,
            "risk count, no initial sort and no second sheet")
        sheet.header.state = .on
        sheet.filter.stringValue = "007"
        sheet.primary.selectItem(at: 2)
        sheet.refresh()
        try require(wait("filter by value") { sheet.result?.rows == [0, 1] }, "header kept alongside one result")
        check(!sheet.apply.isEnabled && sheet.result?.hiddenCount == 1, "filter never enables source sort")
        sheet.literal.performClick(nil)
        let id = sheet.tableView(sheet.grid, objectValueFor: sheet.grid.tableColumns[2], row: 1) as? String
        check(id == "'007", "prefix preview matches the exported identifier")
        try recordReviewAppearances(sheet.sheet, as: "table-review")
        let output = folder.appendingPathComponent("visible.tsv")
        sheet.writeRows(to: output)
        try require(wait("visible TSV") { sheet.filter.isEnabled }, "export completed")
        let bytes = try Data(contentsOf: output)
        check(
            bytes == Data("a\tb\tc\n\"q\tr\"\t'007\t".utf8),
            "export includes header, quoting, literal and no hidden row")
        sheet.writeRows(to: output)
        check(
            try Data(contentsOf: output) == bytes && sheet.message.stringValue.contains("Couldn’t"), "reject overwrite")
        sheet.filter.stringValue = ""
        sheet.primary.selectItem(at: 1)
        sheet.refresh()
        try require(wait("sorted table") { sheet.result?.rows == [0, 2, 1] }, "stable sort preview")
        let source = tabTab.activeEditor
        check(source.text == tsv && sheet.apply.isEnabled, "preview has no source effect")
        sheet.applySort()
        try require(wait("apply table order") { parent.attachedSheet == nil }, "sort applied")
        check(
            source.text == "a\tb\tc\n,\t=1+1\t\"multi\nline\"\n\"q\tr\"\t007\t\n", "original record bytes move together"
        )
        check(source.executeCommand(undo) && source.text == tsv, "single Undo restores exact TSV")
        waitCurrent(tabTab, "undo table sort")
        let stale = TableReviewSheet(tabTab, document: tabDocument, table: tsvTable)
        stale.begin(in: parent)
        stale.header.state = .on
        stale.primary.selectItem(at: 1)
        stale.refresh()
        try require(wait("prepare stale review") { stale.apply.isEnabled }, "ready to exercise stale target")
        source.text = "changed\telsewhere"
        stale.applySort()
        check(source.text == "changed\telsewhere" && !stale.apply.isEnabled, "stale sort refused")
        stale.endReview()
        wait("close table review") { parent.attachedSheet == nil }
        tabDocument.close()
    }

    // MARK: JSON

    private static func json(root: URL) throws {
        // Two alike-shaped objects exchange positions. Selection and disclosure must follow
        // the member's name on that reload, including when the other object has the same keys.
        let probe = PreviewOutlinePresenter()
        let probeOutline = probe.outlineView
        func present(_ source: String) {
            switch JSONTree.parse(source) {
            case .parsed(let tree), .invalid(let tree, _): probe.show(tree)
            default: check(false, "JSON refresh fixture parsed")
            }
        }
        present(#"{"A":{"x":1},"B":{"x":2}}"#)
        probeOutline.expandItem(probeOutline.item(atRow: 1))
        probeOutline.selectRowIndexes([2], byExtendingSelection: false)
        let existingItem = probeOutline.item(atRow: 2) as? NSObject
        present(#"{"A":{"x":"new"},"B":{"x":2}}"#)
        check(
            (probeOutline.item(atRow: 2) as? NSObject) === existingItem && probeOutline.selectedRow == 2
                && probe.value(of: 2) == "new",
            "same-shape edits retain native row identity, selection and the current scalar display")
        present(#"{"B":{"x":2},"A":{"x":"moved"}}"#)
        check(
            probeOutline.selectedRow == 3 && probeOutline.isItemExpanded(probeOutline.item(atRow: 2))
                && !probeOutline.isItemExpanded(probeOutline.item(atRow: 1)) && probe.value(of: 4) == "moved",
            "reordered equal-shape siblings keep the selected child under the originally expanded member")
        present(#"{"B":{"x":2},"C":{"x":0}}"#)
        check(
            probeOutline.selectedRow == -1 && probeOutline.numberOfRows == 3,
            "a renamed member inherits neither disclosure nor selection")
        probeOutline.collapseItem(probeOutline.item(atRow: 0))
        present(#"{"C":{"x":0},"B":{"x":2"#)
        check(
            probeOutline.numberOfRows == 1 && !probeOutline.isItemExpanded(probeOutline.item(atRow: 0)),
            "the manually closed root stays closed on a reordered partial tree")

        let text = """
            {
              "a": 1,
              "a": 2,
              "big": 123456789012345678901234567890,
              "list": [true, null, {"deep": "x\\u00e9"}],
              "f": 1.0
            }

            """
        let (document, tab) = try open("data.json", text, in: root.appendingPathComponent("json"))
        check(tab.setViewMode(.preview), "a JSON document shows Preview")
        waitCurrent(tab, "JSON")
        let pane = try requireValue(tab.previewCoordinator?.pane, "pane")
        let presenter = try requireValue(pane.outlinePresenter, "outline presenter")
        try tab.perform(command: "zoomOut")
        check(abs(presenter.scrollView.magnification - 0.9) < 0.001, "Zoom Out scales the JSON outline")
        tab.changeZoom(by: 0)
        check(presenter.scrollView.magnification == 1, "Actual Size restores the JSON outline")
        let outline = presenter.outlineView
        func rows() -> [[String]] {
            (0..<outline.numberOfRows).map { row in
                outline.tableColumns.map { column in
                    presenter.outlineView(outline, objectValueFor: column, byItem: outline.item(atRow: row)) as? String
                        ?? "?"
                }
            }
        }
        check(
            rows() == [
                ["Document", "5 items"], ["a", "1"], ["a", "2"], ["big", "123456789012345678901234567890"],
                ["list", "3 items"], ["f", "1.0"]
            ],
            "the first level is open; names keep their order, duplicates and numbers exactly as written: \(rows())")
        check(pane.message == nil && pane.goToErrorButton.isHidden, "valid JSON has no message row")
        check(
            presenter.expand(path: [.member("list", occurrence: 0), .element(2)]),
            "fixture: open the list and the object inside it")
        check(
            rows().suffix(5) == [["0", "true"], ["1", "null"], ["2", "1 item"], ["deep", "xé"], ["f", "1.0"]],
            "array items are named by position; a string is shown decoded: \(rows().suffix(5))")
        let deepRow = try requireValue(rows().firstIndex(of: ["deep", "xé"]), "row of deep")
        var cellRect = NSRect.zero
        check(
            presenter.outlineView(
                outline, toolTipFor: NSCell(), rect: &cellRect, tableColumn: outline.tableColumns[1],
                item: outline.item(atRow: deepRow)!, mouseLocation: .zero) == "\"x\\u00e9\"",
            "the tooltip is the literal as written")
        outline.selectRowIndexes([deepRow], byExtendingSelection: false)
        let literal = Data(#""deep": "x\u00e9""#.utf8)
        let expected = try requireValue(Data(text.utf8).range(of: literal), "source spelling of JSON member")
        check(
            tab.viewMode == .both && tab.primaryEditor.selectionStart == expected.lowerBound
                && tab.primaryEditor.selectionEnd == expected.upperBound,
            "the selected JSON member shows its escaped original bytes")
        tab.setViewMode(.preview)
        check(
            outline.accessibilityRole() == .outline && outline.accessibilityLabel() == "Preview of data.json",
            "the tree has the outline role and is labelled after its document")

        // Make it invalid: an unquoted value where "f" had a number.
        try replace("\"f\": 1.0", with: "\"f\": oops", in: tab.primaryEditor)
        waitCurrent(tab, "invalid JSON")
        let broken = tab.primaryEditor.text
        let offset = broken.utf8.distance(from: broken.utf8.startIndex, to: broken.range(of: "oops")!.lowerBound)
        let message = pane.message ?? ""
        check(
            message.contains("line 6, column 8") && !pane.goToErrorButton.isHidden,
            "the message row gives the error with its line and column, and offers Go to Error: \(message)")
        check(
            rows().prefix(5) == [
                ["Document", "4 items"], ["a", "1"], ["a", "2"], ["big", "123456789012345678901234567890"],
                ["list", "3 items"]
            ],
            "everything read before the error is still shown: \(rows().prefix(5))")
        check(
            rows().contains(["deep", "xé"]) && outline.selectedRow == rows().firstIndex(of: ["deep", "xé"]),
            "the open rows and the selection are kept across the new parse")
        picture(tab, "json-invalid")
        check(tab.viewMode == .preview, "fixture: only the preview shows")
        pane.goToErrorButton.performClick(nil)
        check(
            tab.viewMode == .both && tab.primaryEditor.selectionCaret == offset
                && tab.primaryEditor.selectionAnchor == offset,
            "Go to Error shows the source and puts the caret on the byte where the JSON stopped being valid (\(tab.primaryEditor.selectionCaret) of \(offset))"
        )
        check(tab.primaryEditor.executeCommand(undo), "fixture: repair by Undo")
        waitCurrent(tab, "repaired JSON")
        check(
            pane.message == nil && pane.goToErrorButton.isHidden && rows().contains(["f", "1.0"])
                && rows().contains(["deep", "xé"]),
            "repairing the text clears the error and keeps the tree open")

        // Text that is not JSON from its first byte gives a tree with no value at all. The first
        // tree that has one still starts with its outermost row open.
        tab.primaryEditor.text = "x\n"
        waitCurrent(tab, "not JSON at all")
        check(
            presenter.tree != nil && presenter.tree?.root == nil && outline.numberOfRows == 0
                && !pane.goToErrorButton.isHidden,
            "text that is not JSON shows no rows and the error")
        tab.primaryEditor.text = "{\"a\":1,\"b\":[1,2]}\n"
        waitCurrent(tab, "first valid JSON after text that was not")
        check(
            rows() == [["Document", "2 items"], ["a", "1"], ["b", "2 items"]],
            "the first tree with a value opens its outermost row, even after a tree without one: \(rows())")
        // A row the person closed stays closed.
        outline.collapseItem(outline.item(atRow: 0))
        try replace("\"a\":1", with: "\"a\":12", in: tab.primaryEditor)
        waitCurrent(tab, "edit with the outermost row closed")
        check(rows() == [["Document", "2 items"]], "a row the person closed stays closed across a new parse: \(rows())")
        document.close()
    }

    // MARK: Staleness and lifetime

    private static func stalenessAndLifetime(root: URL, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("lifetime")
        let (document, tab) = try open("typing.md", "# Start\n\ntext\n", in: folder)
        tab.setViewMode(.both)
        waitCurrent(tab, "typing start")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")

        // Twenty revisions inside one debounce interval: one render, of the final text.
        coordinator.debounceInterval = { _ in 0.6 }
        let renders = coordinator.renderCount, applied = coordinator.appliedCount
        let firstRevision = tab.primaryEditor.revision
        for index in 1...20 {
            _ = tab.primaryEditor.setSelectionAnchor(tab.primaryEditor.byteLength, caret: tab.primaryEditor.byteLength)
            _ = tab.primaryEditor.replaceSelection("word\(index) ")
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        check(tab.primaryEditor.revision >= firstRevision + 20, "fixture: twenty revisions")
        check(coordinator.renderCount == renders, "no render starts while typing continues")
        waitCurrent(tab, "after rapid edits")
        check(
            coordinator.renderCount == renders + 1 && coordinator.appliedCount == applied + 1
                && pageText(tab).contains("word20"),
            "twenty rapid edits produce exactly one render, of the final text")
        coordinator.debounceInterval = { PreviewRenderer.debounceInterval(byteCount: $0) }

        // A slow render is pending when another tab becomes the group's active tab.
        let gate = RenderGate()
        coordinator.renderer = gate.renderer(holding: true)
        coordinator.debounceInterval = { _ in 0.01 }
        let appliedBeforeSwitch = coordinator.appliedCount
        try replace("# Start", with: "# Hidden change", in: tab.primaryEditor)
        wait("slow render started") { gate.started.value == 1 }
        let (other, otherTab) = try open("other.md", "# Other\n", in: folder)
        check(host.active === otherTab && !tab.isPresented, "fixture: the first tab is hidden behind another")
        wait("hidden tab's render cancelled") { gate.sawCancellation.value }
        check(gate.sawCancellation.value && coordinator.isIdle, "hiding the tab cancels its render; no work continues")
        gate.open.value = true
        try replace("# Hidden change", with: "# Changed while hidden", in: tab.primaryEditor)
        settle(0.4)
        check(
            coordinator.appliedCount == appliedBeforeSwitch && gate.started.value == 1 && coordinator.isIdle,
            "nothing is rendered or applied for a hidden tab, even when its document changes")
        coordinator.renderer = { PreviewRenderer.render($0) }
        coordinator.debounceInterval = { PreviewRenderer.debounceInterval(byteCount: $0) }
        let rendersBeforeReturn = coordinator.renderCount
        host.activate(tab)
        waitCurrent(tab, "tab shown again")
        check(
            coordinator.renderCount == rendersBeforeReturn + 1 && pageText(tab).contains("Changed while hidden"),
            "showing the tab again renders once, with the current text")
        other.close()
        _ = otherTab

        // The same document in a second group: typing there updates this tab's preview.
        check(host.setEditorLayout(.twoColumns), "fixture: two editor groups")
        let tabID = try requireValue(tab.tabID, "tab id")
        let secondID = try requireValue(host.openView(tabID, in: .second), "second view of the document")
        let second = try requireValue(host.presentation(for: secondID), "second adapter")
        check(
            second.viewMode == .source && tab.viewMode == .both,
            "a new view of a document starts in Source; the first keeps Both")
        waitCurrent(tab, "two groups")
        try replace("# Changed while hidden", with: "# Typed in the other group", in: second.primaryEditor)
        waitCurrent(tab, "edit from the other group")
        check(
            pageText(tab).contains("Typed in the other group"),
            "an edit made in another group's view reaches this tab's preview")
        host.closeTab(secondID, sender: nil)

        // Moving the tab to another group keeps its mode and its preview.
        let movedRenders = coordinator.renderCount
        host.moveTabs([tabID], target: tabID, to: .second)
        let movedID = try requireValue(
            host.model.groups.first { $0.slot == .second }?.tabs.first { $0.documentID == document.runtimeID }?.id,
            "moved tab")
        let moved = try requireValue(host.presentation(for: movedID), "moved adapter")
        check(
            moved === tab && moved.viewMode == .both && moved.previewCoordinator === coordinator && moved.isPresented,
            "a tab moved to another editor group keeps its mode, its adapter and its preview")
        waitCurrent(tab, "after move")
        check(
            coordinator.renderCount - movedRenders <= 1 && pageText(tab).contains("Typed in the other group"),
            "and renders at most once more (\(coordinator.renderCount - movedRenders)) with the right content")
        check(host.setEditorLayout(.single), "fixture: back to one group")

        document.close()
    }

    /// Weak references to everything a tab's preview owns.
    private final class Released {
        weak var coordinator: PreviewCoordinator?
        weak var pane: PreviewPane?
        weak var web: WKWebView?
        weak var presenter: PreviewWebPresenter?
        weak var handler: PreviewSchemeHandler?
        weak var document: TextDocument?
    }

    /// Closing the document while a render is running. Nothing in this function holds the tab,
    /// the coordinator or the web view strongly once the inner scope ends.
    private static func closeMidRender(root: URL) throws {
        let released = Released()
        let gate = RenderGate()
        try autoreleasepool {
            let (document, tab) = try open("closing.md", "# Open\n", in: root.appendingPathComponent("closing"))
            tab.setViewMode(.both)
            waitCurrent(tab, "closing start")
            let live = try requireValue(tab.previewCoordinator, "coordinator")
            released.coordinator = live
            released.pane = live.pane
            released.presenter = live.pane.webPresenter
            released.web = live.pane.webPresenter?.webView
            released.handler = live.pane.webPresenter?.handler
            released.document = document
            live.renderer = gate.renderer(holding: true)
            live.debounceInterval = { _ in 0.01 }
            try replace("# Open", with: "# Closing", in: tab.primaryEditor)
        }
        wait("render running at close") { gate.started.value == 1 }
        check(
            released.web != nil && released.coordinator != nil && released.handler != nil,
            "fixture: the web view, coordinator and scheme handler are alive before close")
        autoreleasepool { released.document?.close() }
        wait("running render cancelled by close") { gate.sawCancellation.value }
        check(gate.sawCancellation.value, "closing the document cancels the render that was running")
        gate.open.value = true
        wait("preview objects released", timeout: 15) {
            autoreleasepool { released.coordinator == nil && released.web == nil && released.pane == nil }
        }
        check(
            released.coordinator == nil && released.pane == nil && released.presenter == nil && released.handler == nil,
            "closing the document mid-render releases the coordinator, the pane and the scheme handler")
        check(released.web == nil, "and the web view")
    }

    // MARK: Limits and timing

    private static func limitsAndTiming(root: URL) throws {
        let folder = root.appendingPathComponent("limits")
        let limit = PreviewLimits.standard.maxSourceBytes

        // Over the limit: the sentence, and no render at all.
        let (large, largeTab) = try open("large.md", "# Large\n", in: folder)
        large.editor.text = String(repeating: "0123456789abcde\n", count: limit / 16 + 1)
        check(large.editor.byteLength > limit, "fixture: \(large.editor.byteLength) bytes is over the limit")
        largeTab.setViewMode(.both)
        let largeCoordinator = try requireValue(largeTab.previewCoordinator, "coordinator")
        waitCurrent(largeTab, "over the limit")
        check(!largeTab.canSharePreviewPDF, "003 an oversized document cannot share a PDF")
        check(
            largeCoordinator.pane.explanation == PreviewLimit.sourceTooLarge(maxBytes: limit).message
                && largeCoordinator.renderCount == 0 && largeCoordinator.pane.webPresenter == nil,
            "a document over 12 MiB shows the limit sentence and nothing is rendered: \(largeCoordinator.pane.explanation ?? "nil")"
        )
        large.close()

        // 5 MiB in Both: the parse runs off the main thread; applying the result is short.
        /// `secondEdit` is typed at byte 2 in place of the single space at the start.
        func measure(
            _ name: String, _ text: String, seed: String = "x\n", openRows: Int = 0, secondEdit: String? = nil
        ) throws {
            let (document, tab) = try open(name, seed, in: folder)
            tab.setViewMode(.both)
            waitCurrent(tab, "\(name) small")
            let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
            let gate = RenderGate()
            coordinator.renderer = gate.renderer(holding: false)
            coordinator.debounceInterval = { _ in 0.05 }
            document.editor.text = text
            let bytes = document.editor.byteLength
            // While the render runs, the main thread stays free: count run-loop turns and the longest gap.
            var longestGap = 0.0, last = ProcessInfo.processInfo.systemUptime, turns = 0
            wait("\(name) rendered", timeout: 180) {
                let now = ProcessInfo.processInfo.systemUptime
                if gate.started.value > 0, gate.seconds.value == 0 {
                    longestGap = max(longestGap, now - last)
                    turns += 1
                }
                last = now
                return coordinator.isIdle && coordinator.isCurrent
            }
            let firstApply = coordinator.lastApplySeconds
            // The JSON tree is measured as a person sees it: its outermost row open, with every
            // one of its items a row, and some rows inside open as well.
            let outline = coordinator.pane.outlinePresenter?.outlineView
            if let outline {
                check(
                    outline.numberOfRows > 1 && outline.isItemExpanded(outline.item(atRow: 0)),
                    "\(name): the outermost row is open (\(outline.numberOfRows) rows)")
                // Open the last rows of the first level: the costliest to find again by name.
                for row in (outline.numberOfRows - openRows..<outline.numberOfRows).reversed() where openRows > 0 {
                    outline.expandItem(outline.item(atRow: row))
                }
            }
            let rowsBefore = outline?.numberOfRows ?? 0
            // One more character, which keeps every kind of document well formed, and the
            // rendering it causes: the ordinary case of typing with the preview open.
            let editOffset = secondEdit == nil ? 0 : 2
            _ = tab.primaryEditor.setSelectionAnchor(editOffset, caret: editOffset)
            let typingStart = ProcessInfo.processInfo.systemUptime
            _ = tab.primaryEditor.replaceSelection(secondEdit ?? " ")
            let typing = ProcessInfo.processInfo.systemUptime - typingStart
            wait("\(name) rendered again", timeout: 180) { coordinator.isIdle && coordinator.isCurrent }
            var secondApply = coordinator.lastApplySeconds
            // The time is taken from the wall clock: another process given the processor in the
            // middle of an apply adds to it, and nothing ever takes from it. A time over the
            // allowance is therefore taken again, twice at most, with the same ordinary edit;
            // the shortest is what the apply itself costs. The first apply is never retaken.
            var retakes = 0
            while secondEdit == nil, secondApply >= 0.25, retakes < 2 {
                retakes += 1
                _ = tab.primaryEditor.setSelectionAnchor(editOffset, caret: editOffset)
                _ = tab.primaryEditor.replaceSelection(" ")
                wait("\(name) rendered again, retake \(retakes)", timeout: 180) {
                    coordinator.isIdle && coordinator.isCurrent
                }
                print(
                    "TIMING \(name): apply after an edit retaken (\(retakes)): \(coordinator.lastApplySeconds) s after \(secondApply) s"
                )
                secondApply = min(secondApply, coordinator.lastApplySeconds)
            }
            print(
                String(
                    format:
                        "TIMING %@ %.1f MiB: render %.3f s off the main thread; apply on main %.4f s the first time and %.4f s after an edit; longest main-thread gap while rendering %.3f s over %d turns; one keystroke %.4f s (Debug build)",
                    name, Double(bytes) / 1_048_576, gate.seconds.value, firstApply, secondApply, longestGap,
                    turns, typing))
            check(!gate.ranOnMainThread.value && gate.started.value >= 1, "\(name): the parse ran off the main thread")
            check(
                firstApply < 0.25 && secondApply < 0.25,
                "\(name): applying the result took \(String(format: "%.4f", firstApply)) s, then \(String(format: "%.4f", secondApply)) s after an edit, of main-thread time"
            )
            if let outline, secondEdit == nil {
                check(
                    outline.numberOfRows == rowsBefore && outline.isItemExpanded(outline.item(atRow: 0)),
                    "\(name): the tree is as open after the edit as before it (\(outline.numberOfRows) of \(rowsBefore) rows)"
                )
            } else if let outline {
                // Every member moved down one place, so each open row had to be found by name,
                // until the allowance for that was used up.
                let stillOpen = outline.numberOfRows - 2 - outline.numberOfChildren(ofItem: outline.item(atRow: 0)) + 1
                check(
                    outline.isItemExpanded(outline.item(atRow: 0)) && (1..<openRows).contains(stillOpen),
                    "\(name): after a member is added at the top, the outermost row stays open and as many rows inside as the allowance covers (\(stillOpen) of \(openRows))"
                )
            }
            check(typing < 0.25, "\(name): a keystroke in Both returned in \(String(format: "%.4f", typing)) s")
            if name == "wide.json" {
                let presenter = try requireValue(coordinator.pane.outlinePresenter, "wide JSON presenter")
                let outline = presenter.outlineView
                let last = 200_050
                check(outline.numberOfRows == last + 1, "wide JSON retains every member and 50 expanded arrays")
                let parent = try requireValue(outline.item(atRow: last - 1) as? NSObject, "last wide JSON array")
                let child = try requireValue(outline.item(atRow: last) as? NSObject, "last wide JSON scalar")
                outline.collapseItem(parent)
                check(outline.numberOfRows == last, "collapsing the last array hides exactly its child")
                outline.expandItem(parent)
                outline.selectRowIndexes([last], byExtendingSelection: false)
                check(
                    outline.selectedRow == last && outline.isItemExpanded(parent)
                        && (outline.item(atRow: last) as? NSObject) === child
                        && (outline.parent(forItem: child) as? NSObject) === parent
                        && presenter.sourceLine(ofRow: last) == 200_000,
                    "the last wide JSON child retains its identity, parent, selection and source line")
            }
            document.close()
        }
        let fiveMiB = 5 * 1024 * 1024
        let paragraph = "A paragraph of *representative* Markdown with a [link](https://example.com) and `code`.\n\n"
        try measure("big.md", String(repeating: paragraph, count: fiveMiB / paragraph.utf8.count))
        let row = "1001,Some Name,00123,=SUM(A1),\"quoted, value\",2026-11-23\n"
        try measure("big.csv", String(repeating: row, count: fiveMiB / row.utf8.count))
        let member = "{\"id\": 1001, \"name\": \"Some Name\", \"tags\": [\"a\", \"b\"], \"ok\": true},\n"
        let count = fiveMiB / member.utf8.count
        try measure(
            "big.json", "[\n" + String(repeating: member, count: count - 1) + "{\"last\": null}\n]\n",
            seed: "[true]\n", openRows: 50)
        // One object with 200,000 members, fifty of them open: finding a member again by name is
        // the costly case.
        let members = (0..<200_000).map { "\"k\($0)\": [\($0)]" }.joined(separator: ",\n")
        try measure("wide.json", "{\n" + members + "\n}\n", seed: "{\"seed\": true}\n", openRows: 50)
        // The costliest edit for the tree: a member added at the top of a large object moves every
        // other member, so open rows are found by name until the allowance is spent.
        let fewer = (0..<24_000).map { "\"k\($0)\": [\($0)]" }.joined(separator: ",\n")
        try measure(
            "moved.json", "{\n" + fewer + "\n}\n", seed: "{\"seed\": true}\n", openRows: 50,
            secondEdit: "\"added\": [0],\n")
    }

    // MARK: Session

    private static func sessionRestore(root: URL, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("session")
        let (markdown, markdownTab) = try open("kept.md", "# Kept\n", in: folder)
        let (plain, plainTab) = try open("plain.txt", "plain\n", in: folder)
        func record(_ document: TextDocument) throws -> WorkspaceLayoutState.Tab {
            try requireValue(
                host.captureSessionLayout().groups.flatMap(\.tabs).first {
                    $0.documentID == DocumentID(document.recoveryID)
                },
                "session record for \(document.displayName ?? "")")
        }
        check(try record(markdown).viewMode == nil, "a tab in Source is captured without a view mode")
        markdownTab.setViewMode(.both)
        markdownTab.viewContainer.sourceFraction = 0.3
        var captured = try record(markdown)
        check(
            captured.viewMode == .both && abs((captured.previewSourceFraction ?? 0) - 0.3) < 0.001,
            "Both is captured with the divider's position")
        markdownTab.setViewMode(.preview)
        captured = try record(markdown)
        check(captured.viewMode == .preview, "Preview is captured")
        check(
            (try? host.captureSessionLayout().encoded()).flatMap { try? WorkspaceLayoutState.decoded($0) }
                == host.captureSessionLayout(), "the captured layout round-trips through the session format")

        markdownTab.setViewMode(.source)
        markdownTab.restoreSessionTab(captured)
        check(
            markdownTab.viewMode == .preview && markdownTab.split.isHidden, "restoring the record shows Preview again")
        var both = captured
        both.viewMode = .both
        both.previewSourceFraction = 0.7
        markdownTab.restoreSessionTab(both)
        check(
            markdownTab.viewMode == .both && abs(markdownTab.viewContainer.sourceFraction - 0.7) < 0.001,
            "restoring Both restores the divider's position")
        var older = both
        older.viewMode = nil
        older.previewSourceFraction = nil
        markdownTab.restoreSessionTab(older)
        check(markdownTab.viewMode == .source, "a record from before the field existed restores Source")

        // V4: a tab's own zoom is captured and restored with it; a tab at the default records none.
        check(try record(plain).zoom == nil, "a tab at the default zoom is captured without a zoom")
        plainTab.primaryEditor.zoomLevel = 5
        let zoomedRecord = try record(plain)
        check(
            try zoomedRecord.zoom == 5 && record(markdown).zoom == nil,
            "a zoomed tab is captured with its zoom and the other tab without one")
        plainTab.primaryEditor.resetZoomLevel()
        check(try record(plain).zoom == nil, "after Actual Size the tab is captured without a zoom again")
        plainTab.restoreSessionTab(zoomedRecord)
        check(
            plainTab.primaryEditor.zoomLevel == 5 && !plainTab.primaryEditor.followsDefaultZoom
                && markdownTab.primaryEditor.zoomLevel == 0,
            "restoring the record restores that tab's zoom and no other tab's")
        var unzoomed = zoomedRecord
        unzoomed.zoom = nil
        plainTab.restoreSessionTab(unzoomed)
        check(
            plainTab.primaryEditor.zoomLevel == 0 && plainTab.primaryEditor.followsDefaultZoom,
            "a record without a zoom restores the Settings default zoom")

        // Restoring a whole layout gives the keyboard to the pane the session recorded, here
        // the clone pane, although the keyboard is in the tab's first pane when the restore runs
        // (as it is after documents are reopened).
        host.activate(markdownTab)
        markdownTab.clone(nil)
        let clone = try requireValue(markdownTab.secondary, "fixture: clone pane")
        host.window?.makeFirstResponder(clone)
        _ = clone.setSelectionAnchor(3, caret: 5)
        let saved = host.captureSessionLayout()
        check(
            try record(markdown).split?.secondaryActive == true && markdownTab.activeEditor === clone,
            "fixture: the session records the clone pane as the one in use")
        host.window?.makeFirstResponder(markdownTab.primaryEditor)
        let open = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
        check(
            host.restoreSessionLayout(
                saved, documents: Dictionary(uniqueKeysWithValues: open.map { (DocumentID($0.recoveryID), $0) })),
            "fixture: the layout is restored")
        check(
            host.active === markdownTab && markdownTab.activeEditor === markdownTab.secondary
                && (host.window?.firstResponder as? NSView)?.isDescendant(of: clone) == true,
            "a restored layout puts the keyboard in the saved clone pane, not in the pane that had it")
        check(
            host.captureSessionLayout() == saved,
            "and capturing again gives the same selections and panes as were saved")
        markdownTab.closeSplit(nil)

        var forPlain = try record(plain)
        forPlain.viewMode = .both
        plainTab.restoreSessionTab(forPlain)
        check(
            plainTab.viewMode == .source && plainTab.previewCoordinator == nil,
            "a restored mode is not applied to a document that no longer has a preview")
        markdown.close()
        plain.close()
    }

    // MARK: Switching from the tab

    private static func strip(of host: WorkspaceWindowController) throws -> DocumentTabStrip {
        try requireValue(host.tabStrips.first, "fixture: the focused group's tab strip")
    }
    private static func tabButton(_ tab: EditorWindowController, in strip: DocumentTabStrip) throws -> NSButton {
        let id = try requireValue(tab.tabID, "fixture: tab identity")
        return try requireValue(
            descendants(of: strip, as: NSButton.self).first {
                $0.identifier?.rawValue == "tab." + id.rawValue.uuidString
            },
            "fixture: the tab's own button")
    }
    private static func markButton(_ tab: EditorWindowController, in strip: DocumentTabStrip) throws -> NSButton {
        let id = try requireValue(tab.tabID, "fixture: tab identity")
        return try requireValue(
            descendants(of: strip, as: NSButton.self).first {
                $0.identifier?.rawValue == "tab.viewMode." + id.rawValue.uuidString
            }, "fixture: the tab's mark")
    }
    /// Moves the pointer, as the strip's tracking area reports it, to the middle of a tab's title.
    private static func hover(_ tab: EditorWindowController?, in strip: DocumentTabStrip) throws {
        guard let tab else {
            strip.pointerMoved(to: nil)
            return
        }
        let button = try tabButton(tab, in: strip)
        strip.pointerMoved(to: strip.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button))
    }
    /// True when the keyboard is in `view` or in one of its subviews (an editor's text area is
    /// a subview of the editor).
    private static func keyboard(in view: NSView, of host: WorkspaceWindowController) -> Bool {
        (host.window?.firstResponder as? NSView)?.isDescendant(of: view) == true
    }
    private static func viewModeItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.filter { $0.identifier?.rawValue.hasPrefix("tabs.command.viewMode.") == true }
    }
    private static func choose(_ item: NSMenuItem) {
        if let action = item.action { _ = NSApp.sendAction(action, to: item.target, from: item) }
    }

    private static func tabContextMenu(root: URL, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("tab-menu")
        let (notes, notesTab) = try open("notes.md", "# Notes\n\nfirst\n", in: folder)
        let (plain, plainTab) = try open("plain.txt", "plain text\n", in: folder)
        let commands = host.tabCommands
        let notesID = try requireValue(notesTab.tabID, "fixture: notes tab"),
            plainID = try requireValue(
                plainTab.tabID, "fixture: plain tab")
        check(host.active === plainTab && notesTab.viewMode == .source, "fixture: the plain-text tab is the active one")

        var items = viewModeItems(in: commands.contextMenu(for: notesID))
        check(
            items.map(\.title) == ["Source", "Preview", "Both"]
                && items.map { $0.identifier?.rawValue ?? "" }
                    == ["tabs.command.viewMode.source", "tabs.command.viewMode.preview", "tabs.command.viewMode.both"],
            "DS-20 a previewable tab's menu has Source, Preview and Both, titled as in the View menu, with stable identifiers"
        )
        check(
            items.map(\.state) == [.on, .off, .off] && items.allSatisfy(\.isEnabled),
            "DS-22 the checkmark is on what that tab shows, and all three are enabled")
        let menu = commands.contextMenu(for: notesID)
        let first = try requireValue(menu.items.firstIndex { $0 === viewModeItems(in: menu).first }, "section start")
        check(
            first > 0 && menu.items[first - 1].isSeparatorItem
                && menu.items.filter { !$0.isSeparatorItem }.count <= 20,
            "the three items are a section of their own, and the menu stays within DS-23 (\(menu.items.filter { !$0.isSeparatorItem }.count) items)"
        )
        check(
            viewModeItems(in: commands.contextMenu(for: plainID)).isEmpty,
            "DS-21 a tab whose document has no preview has no such section")

        // Choosing Preview for the tab that is not active changes that tab where it is.
        _ = plainTab.primaryEditor.setSelectionAnchor(2, caret: 5)
        _ = plainTab.primaryEditor.replaceSelection("PLAIN")
        _ = notesTab.primaryEditor.setSelectionAnchor(0, caret: 0)
        _ = notesTab.primaryEditor.replaceSelection("edited ")
        _ = notesTab.primaryEditor.setSelectionAnchor(3, caret: 6)
        host.window?.makeFirstResponder(plainTab.primaryEditor)
        struct State: Equatable {
            var text: String, revision: UInt, anchor: Int, caret: Int, modified: Bool
            @MainActor init(_ editor: TTEditor) {
                text = editor.text
                revision = editor.revision
                anchor = editor.selectionAnchor
                caret = editor.selectionCaret
                modified = editor.modified
            }
        }
        let before = (State(notesTab.primaryEditor), State(plainTab.primaryEditor))
        let responder = host.window?.firstResponder
        let selection = host.tabSelection.selected(in: host.model, group: host.model.focusedGroup)
        let announced = NativeFixtureEnvironment.announcements.count
        choose(items[1])
        check(notesTab.viewMode == .preview, "choosing Preview in a background tab's menu changes that tab")
        check(
            host.active === plainTab && plainTab.viewMode == .source && host.model.activeTab?.id == plainID,
            "the active tab stays active and stays in Source")
        check(host.window?.firstResponder === responder, "the keyboard focus does not move")
        check(
            host.tabSelection.selected(in: host.model, group: host.model.focusedGroup) == selection,
            "the tab selection is unchanged")
        check(
            State(notesTab.primaryEditor) == before.0 && State(plainTab.primaryEditor) == before.1,
            "neither document's text, revision, selection or edited state changes")
        check(
            NativeFixtureEnvironment.announcements.dropFirst(announced).contains("notes.md now shows Preview."),
            "DS-72 the change to a tab that is not showing is announced")
        check(
            plainTab.primaryEditor.executeCommand(undo) && plainTab.primaryEditor.text == "plain text\n"
                && plainTab.primaryEditor.executeCommand(redo) && plainTab.primaryEditor.text == before.1.text,
            "Undo in the active document still reverses its own last edit, and Redo restores it")
        check(
            notesTab.primaryEditor.executeCommand(undo) && notesTab.primaryEditor.text == "# Notes\n\nfirst\n"
                && notesTab.primaryEditor.executeCommand(redo) && notesTab.primaryEditor.text == before.0.text,
            "and the background document's Undo history is intact")
        items = viewModeItems(in: commands.contextMenu(for: notesID))
        check(items.map(\.state) == [.off, .on, .off], "the checkmark follows the tab to Preview")
        check(
            notesTab.previewCoordinator != nil && !notesTab.isPresented,
            "the background tab has its preview ready without having been shown")

        // The active tab's own menu behaves as the View menu does.
        host.activate(notesTab)
        host.window?.makeFirstResponder(notesTab.keyboardFocusView)
        choose(viewModeItems(in: commands.contextMenu(for: notesID))[0])
        check(
            notesTab.viewMode == .source && keyboard(in: notesTab.primaryEditor, of: host),
            "for the active tab Source returns the keyboard to the editor, as View > Source does")
        choose(viewModeItems(in: commands.contextMenu(for: notesID))[2])
        check(
            notesTab.viewMode == .both && keyboard(in: notesTab.primaryEditor, of: host)
                && plainTab.viewMode == .source, "and Both leaves it in the source")

        let stale = viewModeItems(in: commands.contextMenu(for: plainID))
        check(stale.isEmpty, "fixture: the plain tab still offers nothing")
        let captured = viewModeItems(in: commands.contextMenu(for: notesID))
        notes.close()
        choose(captured[0])
        check(
            !commands.setViewMode(.preview, target: notesID) && commands.viewMode(of: notesID) == nil
                && host.active === plainTab && plainTab.viewMode == .source,
            "a menu kept from a tab that has since closed changes nothing")
        plain.close()
    }

    private static func tabMark(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("tab-mark")
        let (notes, notesTab) = try open("notes.md", "# Notes\n", in: folder)
        let (plain, plainTab) = try open("plain.txt", "plain\n", in: folder)
        let (table, tableTab) = try open("table.csv", "a,b\n1,2\n", in: folder)
        let strip = try strip(of: host)
        let notesID = try requireValue(notesTab.tabID, "fixture: notes tab")
        let plainID = try requireValue(plainTab.tabID, "fixture: plain tab")
        let tableID = try requireValue(tableTab.tabID, "fixture: table tab")
        host.activate(plainTab)
        check(tableTab.setViewMode(.preview), "fixture: the table tab shows Preview")
        func layout(_ id: TabID) throws -> (title: NSRect, mark: NSRect, close: NSRect, markShown: Bool) {
            try requireValue(strip.tabLayout(id), "fixture: tab layout")
        }
        func width(_ id: TabID) throws -> CGFloat { try layout(id).close.maxX + 8 - (layout(id).title.minX - 8) }
        check(
            try width(notesID) >= DocumentTabStrip.hoverMarkMinimumTabWidth,
            "fixture: three tabs are wide enough for a mark under the pointer (\(try width(notesID)) pt)")

        // The three cases, with the pointer elsewhere.
        try hover(nil, in: strip)
        check(
            try !layout(notesID).markShown && markButton(notesTab, in: strip).isHidden,
            "a previewable tab in Source shows no mark while the pointer is elsewhere")
        check(
            try !layout(plainID).markShown && layout(plainID).title.width == width(plainID) - 48,
            "a tab with no preview has no mark and its title keeps the full width")
        check(
            try layout(tableID).markShown && !markButton(tableTab, in: strip).isHidden,
            "a tab in Preview always shows its mark")
        try hover(plainTab, in: strip)
        check(try !layout(plainID).markShown, "the pointer over a tab with no preview brings up no mark")
        try hover(notesTab, in: strip)
        var mark = try markButton(notesTab, in: strip)
        check(
            try layout(notesID).markShown && !mark.isHidden,
            "the pointer over a previewable tab in Source shows its mark")
        check(
            mark.accessibilityLabel() == "Show preview beside source for notes.md"
                && mark.toolTip == mark.accessibilityLabel()
                && mark.accessibilityRole() == .button && mark.image != nil,
            "DS-70 the mark is a button that names the document and the result, with the same tooltip")
        var frames = try layout(notesID)
        check(
            frames.mark.width == 28 && frames.mark.height == 28 && frames.close.width == 28
                && frames.close.height == 28,
            "DS-74 the mark and the close button are 28 by 28 points")
        check(
            frames.mark.minX - frames.title.maxX == 4 && frames.close.minX - frames.mark.maxX == 4
                && !frames.title.intersects(frames.mark) && !frames.mark.intersects(frames.close),
            "DS-14 four points separate the title, the mark and the close button")
        let point = strip.convert(NSPoint(x: mark.bounds.midX, y: mark.bounds.midY), from: mark)
        check(
            strip.hitTest(strip.superview?.convert(point, from: strip) ?? point) === mark,
            "a press on the mark reaches the mark, not the tab's own button, so it cannot select or drag the tab")
        var children = (strip.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        let own = try tabButton(notesTab, in: strip)
        let index = try requireValue(children.firstIndex { $0 === own }, "fixture: the tab among the strip's children")
        check(
            children.count > index + 2 && children[index + 1] === mark
                && children[index + 2].accessibilityLabel() == "Close notes.md"
                && (strip.accessibilityChildrenInNavigationOrder() ?? []).compactMap { $0 as? NSView } == children,
            "the mark is one of the strip's accessibility children, between the tab and its close button")

        // A press on a tab that is not active changes that tab without selecting it.
        let selection = host.tabSelection.selected(in: host.model, group: host.model.focusedGroup)
        host.window?.makeFirstResponder(plainTab.primaryEditor)
        mark.performClick(nil)
        check(notesTab.viewMode == .both, "pressing the mark of a tab in Source shows Both")
        check(
            host.active === plainTab && host.model.activeTab?.id == plainID && !strip.isReordering
                && host.tabSelection.selected(in: host.model, group: host.model.focusedGroup) == selection
                && keyboard(in: plainTab.primaryEditor, of: host),
            "the pressed tab is not selected, nothing is dragged, and the keyboard stays where it was")
        try hover(nil, in: strip)
        mark = try markButton(notesTab, in: strip)
        check(
            try layout(notesID).markShown && mark.accessibilityLabel() == "Show source for notes.md"
                && mark.toolTip == "Show source for notes.md",
            "in Both the mark stays without the pointer and offers the way back to Source")
        check(
            try tabButton(notesTab, in: strip).accessibilityLabel() == "notes.md, showing Source and Preview"
                && tabButton(tableTab, in: strip).accessibilityLabel() == "table.csv, showing Preview"
                && tabButton(plainTab, in: strip).accessibilityLabel() == "plain.txt",
            "DS-14 a tab's own label says when it shows Preview or Both")
        mark.performClick(nil)
        check(
            try notesTab.viewMode == .source && !layout(notesID).markShown && host.active === plainTab
                && tabButton(notesTab, in: strip).accessibilityLabel() == "notes.md",
            "pressing the mark of a tab in Both returns it to Source, and the mark goes")
        children = (strip.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        check(!children.contains { $0 === mark }, "a mark that is not shown is not among the accessibility children")

        // Without a pointer: an action on the tab itself.
        var actions = try tabButton(notesTab, in: strip).accessibilityCustomActions() ?? []
        let show = try requireValue(
            actions.first { $0.name == "Show Preview Beside Source" },
            "DS-73 a Source tab offers the preview as an action")
        check(
            show.handler?() == true && notesTab.viewMode == .both && host.active === plainTab,
            "the action shows Both without selecting the tab")
        actions = try tabButton(notesTab, in: strip).accessibilityCustomActions() ?? []
        let plainActions = try tabButton(plainTab, in: strip).accessibilityCustomActions() ?? []
        check(
            actions.contains { $0.name == "Show Source" }
                && !actions.contains { $0.name == "Show Preview Beside Source" }
                && !plainActions.contains { $0.name.hasPrefix("Show ") },
            "the action names what it will do next; a tab with no preview has none")

        // The mark follows a change made by any other route.
        host.activate(notesTab)
        let viewItems = try viewModeItems()
        notesTab.setDocumentViewMode(viewItems[0])
        check(try !layout(notesID).markShown, "View > Source removes the mark")
        notesTab.setDocumentViewMode(viewItems[1])
        check(
            try layout(notesID).markShown
                && tabButton(notesTab, in: strip).accessibilityLabel() == "notes.md, showing Preview",
            "View > Preview brings it back, and the tab's label follows")
        var record = try requireValue(
            host.captureSessionLayout().groups.flatMap(\.tabs).first { $0.documentID == DocumentID(notes.recoveryID) },
            "fixture: session record")
        record.viewMode = nil
        record.previewSourceFraction = nil
        notesTab.restoreSessionTab(record)
        check(try notesTab.viewMode == .source && !layout(notesID).markShown, "a restored Source removes the mark")
        record.viewMode = .both
        notesTab.restoreSessionTab(record)
        check(try notesTab.viewMode == .both && layout(notesID).markShown, "and a restored Both shows it")

        // Language: gaining a preview offers the mark, losing it removes mark and mode.
        let untitled = DocumentFactory.makeUntitled()
        let untitledTab = try requireValue(untitled.presentation, "untitled tab")
        let untitledID = try requireValue(untitledTab.tabID, "untitled tab identity")
        try hover(untitledTab, in: strip)
        check(try layout(untitledID).markShown, "a new untitled tab offers Preview on hover")
        check(untitled.applyLanguage("markdown", using: app.languages), "fixture: Markdown language applied")
        check(
            try layout(untitledID).markShown && untitledTab.viewMode == .source,
            "choosing a previewable language offers the mark at once, and the tab stays in Source")
        try markButton(untitledTab, in: strip).performClick(nil)
        try hover(nil, in: strip)
        check(try untitledTab.viewMode == .both && layout(untitledID).markShown, "fixture: the untitled tab shows Both")
        check(untitled.applyLanguage("python", using: app.languages), "fixture: language with no preview")
        check(
            try untitledTab.viewMode == .source && !layout(untitledID).markShown
                && markButton(untitledTab, in: strip).isHidden,
            "changing the language to one with no preview removes the mark")
        try hover(untitledTab, in: strip)
        check(try !layout(untitledID).markShown, "and the pointer no longer brings one up")
        untitled.close()

        // At the minimum tab width the title keeps its room: no mark under the pointer, but the
        // mark that shows state stays.
        let window = try requireValue(host.window, "workspace window")
        let size = window.contentView?.bounds.size ?? .zero
        window.setContentSize(NSSize(width: 800, height: size.height))
        var fillers: [TextDocument] = []
        for number in 1...4 { fillers.append(try open("filler\(number).md", "# Filler\n", in: folder).0) }
        window.contentView?.layoutSubtreeIfNeeded()
        strip.layout()
        check(
            try width(notesID) < DocumentTabStrip.hoverMarkMinimumTabWidth && width(notesID) >= 130,
            "fixture: seven tabs in an 800-point window are below the width a pointer mark needs (\(try width(notesID)) pt)"
        )
        notesTab.setViewMode(.source)
        try hover(notesTab, in: strip)
        frames = try layout(notesID)
        let narrow = try width(notesID)
        check(
            !frames.markShown && frames.title.width == narrow - 48,
            "at that width the pointer brings up no mark and the title keeps its full width (\(frames.title.width) pt)")
        try hover(nil, in: strip)
        notesTab.setViewMode(.both)
        frames = try layout(notesID)
        check(
            frames.markShown && frames.title.width >= 50 && frames.mark.minX - frames.title.maxX == 4
                && frames.close.minX - frames.mark.maxX == 4,
            "a tab in Both keeps its mark at the minimum width, with \(frames.title.width) pt left for the title")
        check(
            try tabButton(notesTab, in: strip).lineBreakMode == .byTruncatingTail,
            "and the title truncates at its tail")
        window.setContentSize(size)
        fillers.forEach { $0.close() }
        notes.close()
        plain.close()
        table.close()
    }

    // MARK: Toggle Preview

    private static func togglePreview(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let bar = try requireValue(NSApp.mainMenu, "menu bar")
        let view = try requireValue(bar.items.first { $0.title == "View" }?.submenu, "View menu")
        let preview = try previewMenu()
        let toggle = try requireValue(
            preview.items.first { $0.action == #selector(EditorWindowController.toggleDocumentPreview(_:)) },
            "View > Preview > Toggle Preview")
        check(
            preview.items.firstIndex { $0 === toggle } == 3 && preview.items[2].title == "Both"
                && preview.items[4].isSeparatorItem && toggle.title == "Toggle Preview" && toggle.target == nil,
            "Toggle Preview is directly under Source, Preview and Both, and goes to the first responder")
        // Owner decision, 24 November 2026: Control-Command-V. Shift-Command-V, the first default,
        // can be held system-wide by another application and then never reaches TextTank.
        let toggleKey = MenuShortcut("v", [.control, .command]), formerKey = MenuShortcut("V")
        check(
            toggle.keyEquivalent == "v" && toggle.keyEquivalentModifierMask == [.control, .command]
                && toggle is DefaultShortcutItem && DocumentViewCommands.toggleShortcut == toggleKey,
            "its shortcut is V with Control and Command, a default that yields to a shortcut assigned in Settings")
        func holders(_ shortcut: MenuShortcut) -> [String] {
            var found: [String] = []
            func walk(_ menu: NSMenu, _ path: String) {
                for item in menu.items {
                    let here = path + " > " + item.title
                    if MenuShortcut(item)?.identity == shortcut.identity { found.append(here) }
                    if let child = item.submenu { walk(child, here) }
                }
            }
            walk(bar, "")
            return found
        }
        check(
            holders(toggleKey) == [" > View > Preview > Toggle Preview"],
            "no other menu item uses Control-Command-V: \(holders(toggleKey))")
        check(
            holders(formerKey).isEmpty,
            "Shift-Command-V is no longer bound to anything by default: \(holders(formerKey))")
        let context = app.settings.shortcutContext
        let catalogDefaults =
            EditorCommand.allCases.compactMap { $0.extendedMenuShortcut }
            + EditorCommand.defaultShortcuts.values.compactMap(MenuShortcut.init(storedText:))
        check(
            ShortcutPolicy.refusal(for: toggleKey) == nil && context.fixed[toggleKey.identity] == nil
                && context.fixed[formerKey.identity] == nil
                && !catalogDefaults.contains { $0.identity == toggleKey.identity }
                && context.commands.filter { $0.value.standard?.identity == toggleKey.identity }.map(\.key)
                    == ["toggleDocumentPreview:"]
                && context.commands["toggleDocumentPreview:"]?.yields == true
                && !context.commands.values.contains { $0.standard?.identity == formerKey.identity },
            "Control-Command-V is not a system, fixed or editor-command key and is the default of this command alone; nothing has Shift-Command-V by default"
        )
        // The person's own assignments win, for the new key and for the old one.
        let clean = app.settings.value
        var custom = clean
        custom.assignShortcut(toggleKey, to: EditorCommand.upper.rawValue, in: context)
        try app.settings.save(custom)
        check(
            toggle.keyEquivalent.isEmpty && app.settings.ignoredShortcutBindings.isEmpty
                && holders(toggleKey) == [" > Edit > Convert Case > Uppercase"],
            "a person's own Control-Command-V shortcut is kept, and Toggle Preview gives up the key: \(holders(toggleKey))"
        )
        try app.settings.save(clean)
        check(toggle.keyEquivalent == "v" && holders(toggleKey).count == 1, "fixture: the default shortcut returns")
        custom = clean
        custom.setShortcut("V", for: EditorCommand.upper.rawValue)
        try app.settings.save(custom)
        check(
            holders(formerKey) == [" > Edit > Convert Case > Uppercase"] && toggle.keyEquivalent == "v"
                && toggle.keyEquivalentModifierMask == [.control, .command]
                && app.settings.ignoredShortcutBindings.isEmpty,
            "a settings file that gives Shift-Command-V to another command still does, and Toggle Preview keeps its new key"
        )
        // A file written while Shift-Command-V was the default may hold it for Toggle Preview itself.
        let kept = try EditorSettings.load(
            Data(
                #"{"version":2,"tabWidth":4,"useTabs":true,"wrap":false,"appearance":"system","shortcuts":{"toggleDocumentPreview:":"V"}}"#
                    .utf8),
            context: context)
        try app.settings.save(kept.settings)
        check(
            kept.issues.isEmpty && holders(formerKey) == [" > View > Preview > Toggle Preview"]
                && holders(toggleKey).isEmpty,
            "a person who assigned Shift-Command-V to Toggle Preview keeps it there: \(holders(formerKey))")
        try app.settings.save(clean)
        check(
            toggle.keyEquivalent == "v" && toggle.keyEquivalentModifierMask == [.control, .command]
                && holders(formerKey).isEmpty,
            "fixture: the defaults again")
        check(
            view.items.filter { !$0.isSeparatorItem && !$0.isHidden }.count <= 20,
            "DS-23 View lists no more than twenty items (\(view.items.filter { !$0.isSeparatorItem && !$0.isHidden }.count))"
        )

        let untitled = DocumentFactory.makeUntitled()
        let plainTab = try requireValue(untitled.presentation, "untitled tab")
        check(host.validateMenuItem(toggle), "Toggle Preview is enabled for an untitled plain-text document")
        plainTab.toggleDocumentPreview(nil)
        check(plainTab.viewMode == .both, "Toggle Preview opens Both before the document is saved")
        untitled.close()

        let (document, tab) = try open("toggle.md", "# Toggle\n", in: root.appendingPathComponent("toggle"))
        check(host.active === tab && host.validateMenuItem(toggle), "Toggle Preview is enabled for a Markdown document")
        check(app.settings.toggledPreviewMode == .both, "fixture: no rendered mode has been chosen by hand yet")
        tab.toggleDocumentPreview(toggle)
        check(tab.viewMode == .both, "from Source the first Toggle Preview shows Both")
        tab.toggleDocumentPreview(toggle)
        check(tab.viewMode == .source && tab.previewCoordinator == nil, "from Both it returns to Source")
        let items = try viewModeItems()
        tab.setDocumentViewMode(items[1])
        check(
            tab.viewMode == .preview && app.settings.toggledPreviewMode == .preview,
            "choosing View > Preview is remembered")
        tab.toggleDocumentPreview(toggle)
        check(tab.viewMode == .source, "from Preview it returns to Source")
        tab.toggleDocumentPreview(toggle)
        check(tab.viewMode == .preview, "and from Source it now shows Preview, the mode used last")
        let stored = SettingsStore(url: app.settings.url)
        check(
            stored.loadError == nil && stored.value.lastRenderedPreviewMode == "preview"
                && stored.value.toggledPreviewMode == .preview,
            "the remembered mode is in the settings file, so it survives a relaunch")
        // Changes the person did not choose by hand are not remembered.
        tab.setViewMode(.source)
        tab.setViewMode(.both)
        tab.revealSource()
        check(
            app.settings.toggledPreviewMode == .preview,
            "a mode set by the app itself does not change what is remembered")
        tab.setViewMode(.source)
        let id = try requireValue(tab.tabID, "fixture: tab identity")
        check(
            host.tabCommands.setViewMode(.both, target: id) && app.settings.toggledPreviewMode == .both,
            "Both chosen from the tab is remembered like Both chosen from the View menu")

        // Recording a macro: the mode commands are view changes, and Toggle Preview is the same.
        let macros = app.macros
        host.window?.makeFirstResponder(tab.primaryEditor)
        tab.setViewMode(.source)
        macros.startRecording()
        check(macros.recordingStatus == .recording, "fixture: a macro is being recorded")
        tab.setDocumentViewMode(items[2])
        let afterMode = macros.recordingStatus
        tab.toggleDocumentPreview(toggle)
        tab.toggleDocumentPreview(toggle)
        check(
            afterMode == .recording && macros.recordingStatus == .recording && macros.discardReason == nil,
            "Toggle Preview leaves a recording as valid as the three mode commands do")
        // Finished through the non-presenting path: Stop Recording would show an alert for a
        // recording with no steps, and a check never puts a dialog on the desktop.
        rejects(
            "and neither is recorded as a step: the recording ends empty, not discarded",
            message: "No supported editing actions were recorded."
        ) { _ = try macros.finishRecording() }
        check(macros.recordingStatus == .idle, "fixture: the recording has ended")
        document.close()
    }

    // MARK: Open in, per format

    private static func openInPerFormat(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("open-in")
        let samples: [(PreviewFormat, String, String)] = [
            (.markdown, "page.md", "# Page\n"), (.html, "page.html", "<p>Page</p>\n"),
            (.delimited, "rows.csv", "a,b\n1,2\n"),
            (.svg, "shape.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n"),
            (.json, "data.json", "{\"a\": 1}\n")
        ]
        func openFresh(_ url: URL) throws -> (TextDocument, EditorWindowController) {
            let document = try DocumentFactory.openCaptured(
                WorkspaceStore.captureRegularFile(url, maximumBytes: Int.max), from: url)
            return (document, try requireValue(document.presentation, "fixture: tab for \(url.lastPathComponent)"))
        }
        func setOpenMode(_ mode: DocumentViewMode, for format: PreviewFormat) throws {
            var value = app.settings.value
            value.setPreviewOpenMode(mode, for: format)
            try app.settings.save(value)
        }

        // Unchanged until the person changes it.
        for (format, name, text) in samples {
            let (document, tab) = try openFresh(write(text, name, in: folder))
            check(
                tab.viewMode == .source && tab.previewKind?.format == format,
                "with default settings \(name) opens in Source")
            document.close()
        }

        // Each of the five formats, with the other four left at Source.
        for (index, (format, name, _)) in samples.enumerated() {
            let wanted: DocumentViewMode = index.isMultiple(of: 2) ? .preview : .both
            try setOpenMode(wanted, for: format)
            let url = folder.appendingPathComponent(name)
            let (document, tab) = try openFresh(url)
            check(
                tab.viewMode == wanted && tab.previewCoordinator != nil && host.active === tab,
                "\(name) opens in \(wanted.rawValue) when Settings says so")
            check(
                wanted == .preview
                    ? tab.previewCoordinator.map { keyboard(in: $0.pane, of: host) } == true
                    : keyboard(in: tab.primaryEditor, of: host),
                "and the keyboard goes to what that tab shows")
            let other = samples[(index + 1) % samples.count]
            let (otherDocument, otherTab) = try openFresh(folder.appendingPathComponent(other.1))
            check(otherTab.viewMode == .source, "while \(other.1) still opens in Source")
            otherDocument.close()
            document.close()
            try setOpenMode(.source, for: format)
        }

        // The NSDocument route that File > Open, a dropped file and a file named on the command
        // line take: the document reads its file, is registered, and is then shown. This bare
        // check process has no document types, so the three steps are made here directly.
        try setOpenMode(.both, for: .markdown)
        let page = folder.appendingPathComponent("page.md")
        let viaController = try TextDocument(contentsOf: page, ofType: TextDocument.plainTextType)
        NSDocumentController.shared.addDocument(viaController)
        viaController.makeWindowControllers()
        viaController.showWindows()
        let controllerTab = try requireValue(viaController.presentation, "fixture: its tab")
        check(
            controllerTab.viewMode == .both && viaController.languageIdentifier == "markdown",
            "a Markdown file read by NSDocument and then registered shows Both")

        // A setting change leaves open tabs alone, and so does a tab changed by hand.
        try setOpenMode(.preview, for: .markdown)
        check(controllerTab.viewMode == .both, "changing the setting does not change a tab that is already open")
        controllerTab.setDocumentViewMode(try viewModeItems()[0])
        try setOpenMode(.both, for: .markdown)
        check(controllerTab.viewMode == .source, "nor a tab the person has returned to Source by hand")
        viaController.makeWindowControllers()
        viaController.showWindows()
        check(
            controllerTab.viewMode == .source && viaController.presentations.count == 1,
            "showing a document that is already open selects its tab as it is")

        // Untitled documents and Save As: no automatic switch.
        let untitled = DocumentFactory.makeUntitled()
        let untitledTab = try requireValue(untitled.presentation, "untitled tab")
        check(untitled.applyLanguage("markdown", using: app.languages), "fixture: Markdown language applied")
        check(
            untitledTab.viewMode == .source && untitledTab.previewKind == .markdown,
            "an untitled document whose language becomes Markdown stays in Source")
        let (text, textTab) = try openFresh(write("plain\n", "plain.txt", in: folder))
        text.fileURL = folder.appendingPathComponent("renamed.md")
        check(
            textTab.viewMode == .source && textTab.previewKind == .markdown,
            "a document saved under a previewable name stays in Source")
        untitled.close()
        text.close()

        // A reopened session keeps each tab's recorded mode, whatever the setting says.
        let (kept, keptTab) = try openFresh(write("# Kept\n", "kept.md", in: folder))
        keptTab.setViewMode(.preview)
        controllerTab.setViewMode(.source)
        check(
            keptTab.viewMode == .preview && controllerTab.viewMode == .source,
            "fixture: one tab in Preview, one in Source")
        let session = try OpenSessionLayout(host).diskLayout()
        check(
            session.files.count == 2 && session.layout.groups.flatMap(\.tabs).compactMap(\.viewMode) == [.preview],
            "fixture: the session records Preview for one tab and nothing for the other")
        kept.close()
        viaController.close()
        check(host.active == nil, "fixture: the workspace is empty before the session is reopened")
        let reopened = AutomaticSession(url: folder.appendingPathComponent("last-session.json")).reopen(
            session, in: host)
        check(
            reopened.notices.isEmpty && reopened.files.count == 2,
            "fixture: the session reopens both files \(reopened.notices)")
        let restoredKept = try requireValue(
            reopened.files[TextDocument.canonicalDiskURL(folder.appendingPathComponent("kept.md"))]
                ?? reopened.files.first { $0.key.lastPathComponent == "kept.md" }?.value, "fixture: kept.md reopened")
        let restoredPage = try requireValue(
            reopened.files.first { $0.key.lastPathComponent == "page.md" }?.value, "fixture: page.md reopened")
        check(
            restoredKept.presentation?.viewMode == .preview,
            "the tab the session recorded in Preview is restored in Preview, not in the setting's Both")
        check(
            restoredPage.presentation?.viewMode == .source,
            "and the tab the session recorded in Source stays in Source although Markdown now opens in Both")
        check(!PreviewOpenDefault.isSuspended, "the setting applies again once the session has been reopened")
        let (after, afterTab) = try openFresh(write("# After\n", "after.md", in: folder))
        check(afterTab.viewMode == .both, "a file opened after the session is restored opens in Both")
        after.close()
        restoredKept.close()
        restoredPage.close()

        // A settings file from before the choice existed, and one with a value this build does
        // not know, both open everything in Source.
        let older = try Data(contentsOf: TestPaths.fixtures.appendingPathComponent("persistence/Settings.json"))
        for (label, bytes) in [
            ("an earlier settings file", older),
            (
                "a settings file with an unknown value",
                Data(
                    #"{"tabWidth":4,"wrap":false,"useTabs":true,"version":1,"appearance":"system","shortcuts":{},"previewOpenModes":{"markdown":"sideways"}}"#
                        .utf8)
            )
        ] {
            let url = folder.appendingPathComponent("settings-\(UUID().uuidString).json")
            try bytes.write(to: url)
            let loaded = SettingsController(url: url)
            check(
                loaded.loadError == nil
                    && PreviewFormat.allCases.allSatisfy { loaded.value.previewOpenMode(for: $0) == .source }
                    && loaded.toggledPreviewMode == .both, "\(label) loads and reads as Source for every format")
        }
        try setOpenMode(.source, for: .markdown)
        check(app.settings.value.previewOpenModes == nil, "fixture: the settings are back to Source everywhere")
    }

    // MARK: Review follow-ups

    private static func switchingKeepsFocusAndScroll(
        root: URL, app: AppDelegate, host: WorkspaceWindowController
    ) throws {
        let folder = root.appendingPathComponent("keep-focus")
        let commands = host.tabCommands
        let (notes, notesTab) = try open("notes.md", "# Notes\n\nfind me\n", in: folder)
        let (other, otherTab) = try open("other.txt", "other\n", in: folder)
        let notesID = try requireValue(notesTab.tabID, "fixture: notes tab")

        // Same group, the tab hidden behind the active one, its find bar left open.
        host.activate(notesTab)
        notesTab.showFind(nil)
        check(notesTab.findBarVisible, "fixture: the find bar is open in notes.md")
        host.activate(otherTab)
        host.window?.makeFirstResponder(otherTab.primaryEditor)
        var responder = host.window?.firstResponder
        check(
            keyboard(in: otherTab.primaryEditor, of: host) && notesTab.findBarVisible && !notesTab.isPresented,
            "fixture: the keyboard is in the other tab and notes.md is hidden with its find bar open")
        check(commands.setViewMode(.preview, target: notesID), "fixture: Preview chosen from the hidden tab's menu")
        check(
            notesTab.viewMode == .preview && !notesTab.findBarVisible,
            "Preview closes the find bar of the tab it was chosen for")
        check(
            host.window?.firstResponder === responder && host.active === otherTab,
            "and the keyboard stays in the active tab's editor")
        notesTab.setViewMode(.source)

        // Two groups: notes.md visible in the group that does not have the keyboard.
        guard host.setEditorLayout(.twoColumns) else {
            Checks.fail("fixture: this screen cannot fit two editor groups", file: #filePath, line: #line)
            return
        }
        host.moveTabs([notesID], target: notesID, to: .second)
        let moved = try requireValue(
            host.presentations.first { ($0.document as? TextDocument) === notes },
            "fixture: notes.md in the second group")
        let movedID = try requireValue(moved.tabID, "fixture: its tab")
        host.activate(moved)
        moved.showFind(nil)
        let first = try requireValue(
            host.presentations.first { ($0.document as? TextDocument) === other },
            "fixture: other.txt in the first group")
        host.activate(first)
        host.window?.makeFirstResponder(first.primaryEditor)
        responder = host.window?.firstResponder
        check(
            moved.findBarVisible && moved.isPresented && host.active === first
                && keyboard(in: first.primaryEditor, of: host),
            "fixture: notes.md shows in the other group with its find bar open; the keyboard is in the first group")
        let items = viewModeItems(in: commands.contextMenu(for: movedID))
        choose(items[1])
        check(
            moved.viewMode == .preview && !moved.findBarVisible,
            "Preview chosen from the tab's menu in the other group closes its find bar")
        check(
            host.window?.firstResponder === responder && host.active === first
                && !keyboard(in: moved.presentationRoot, of: host),
            "and the keyboard does not jump into the editor that Preview has just hidden")
        // The active tab still gets the keyboard back from its own find bar.
        host.activate(moved)
        moved.setViewMode(.source)
        moved.showFind(nil)
        check(
            moved.findBarVisible && !keyboard(in: moved.primaryEditor, of: host),
            "fixture: the keyboard is in the find field")
        moved.setDocumentViewMode(try viewModeItems()[1])
        check(
            moved.viewMode == .preview && !moved.findBarVisible
                && moved.previewCoordinator.map { keyboard(in: $0.pane, of: host) } == true,
            "for the active tab View > Preview still closes the find bar and gives the keyboard to the preview")
        moved.setViewMode(.source)
        check(host.setEditorLayout(.single), "fixture: back to one group")

        // The guards are the tab commands' own. A bulk close that is waiting for a decision is a
        // tab operation in progress; no dialog is shown, because the decision is injected.
        let survivor = try requireValue(
            host.presentations.first { ($0.document as? TextDocument) === notes }, "fixture: notes.md after the merge")
        let survivorID = try requireValue(survivor.tabID, "fixture: its tab")
        let plainTab = try requireValue(
            host.presentations.first { ($0.document as? TextDocument) === other }, "fixture: other.txt after the merge")
        _ = plainTab.primaryEditor.replaceSelection("unsaved ")
        let pending = Box<(@MainActor (TabCloseDecision) -> Void)?>(nil)
        commands.decisionHandler = { _, reply in pending.value = reply }
        commands.perform(.closeOthers, target: survivorID)
        wait("the bulk close asks for a decision") { pending.value != nil }
        let blocked = viewModeItems(in: commands.contextMenu(for: survivorID))
        check(
            commands.isBusy && blocked.count == 3 && blocked.allSatisfy { !$0.isEnabled }
                && !commands.viewModeState(target: survivorID).enabled
                && commands.viewModeState(target: survivorID).reason == commands.state(.pin, target: survivorID).reason,
            "DS-21 while a tab operation is in progress the three items are disabled, for the tab commands' own reason")
        check(
            !commands.setViewMode(.both, target: survivorID) && survivor.viewMode == .source,
            "and neither the menu nor the mark changes the mode")
        try markButton(survivor, in: strip(of: host)).performClick(nil)
        check(survivor.viewMode == .source, "the mark is refused in the same way")
        pending.value?(.cancel)
        wait("the bulk close ends") { !commands.isBusy }
        commands.decisionHandler = nil
        check(
            commands.viewModeState(target: survivorID).enabled && NSDocumentController.shared.documents.count == 2,
            "fixture: the cancelled close changed nothing, and the items are enabled again")
        _ = plainTab.primaryEditor.executeCommand(undo)

        // An overflowing strip does not scroll when a tab's mode changes.
        let window = try requireValue(host.window, "workspace window")
        let size = window.contentView?.bounds.size ?? .zero
        window.setContentSize(NSSize(width: 800, height: size.height))
        var fillers: [(TextDocument, EditorWindowController)] = []
        for number in 1...7 { fillers.append(try open("filler\(number).md", "# Filler \(number)\n", in: folder)) }
        host.activate(survivor)
        window.contentView?.layoutSubtreeIfNeeded()
        let strip = try strip(of: host)
        strip.layout()
        let clip = try requireValue(descendants(of: strip, as: NSClipView.self).first, "fixture: the strip's clip view")
        let last = fillers[6].1, lastID = try requireValue(fillers[6].1.tabID, "fixture: last tab")
        let rowWidth = clip.documentView?.frame.width ?? 0
        check(rowWidth > clip.bounds.width + 100, "fixture: nine tabs overflow an 800-point strip (\(rowWidth) pt)")
        clip.scroll(to: NSPoint(x: rowWidth - clip.bounds.width, y: 0))
        let scrolled = clip.bounds.origin
        check(
            scrolled.x > 100 && strip.isTabHorizontallyVisible(lastID) && !strip.isTabHorizontallyVisible(survivorID),
            "fixture: the strip is scrolled to its last tab, away from the active one")
        try hover(last, in: strip)
        try markButton(last, in: strip).performClick(nil)
        check(
            last.viewMode == .both && clip.bounds.origin == scrolled && strip.isTabHorizontallyVisible(lastID),
            "pressing the mark of a scrolled-to tab does not scroll the strip back to the active tab")
        choose(viewModeItems(in: commands.contextMenu(for: lastID))[0])
        check(
            last.viewMode == .source && clip.bounds.origin == scrolled,
            "and neither does its menu (\(clip.bounds.origin.x) of \(scrolled.x))")

        // The hovered tab follows the tabs when they move under a pointer that does not.
        func marked(_ tab: EditorWindowController) throws -> Bool {
            try requireValue(strip.tabLayout(try requireValue(tab.tabID, "tab")), "layout").markShown
        }
        // These tabs are too narrow for a pointer mark, so widen the window for this part.
        fillers[0].0.close()
        fillers[1].0.close()
        fillers[2].0.close()
        window.setContentSize(NSSize(width: 1000 + DocumentTabStrip.buttonReserve, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        strip.layout()
        let fifth = fillers[4].1, sixth = fillers[5].1
        clip.scroll(to: .zero)
        try hover(fifth, in: strip)
        let fifthButton = try tabButton(fifth, in: strip)
        let still = strip.convert(NSPoint(x: fifthButton.bounds.midX, y: fifthButton.bounds.midY), from: fifthButton)
        check(try marked(fifth) && !marked(sixth), "fixture: the pointer is over one Source tab, which shows its mark")
        fillers[4].0.close()
        let remaining = host.presentations.filter { $0.previewKind != nil }
        let under = try remaining.filter { tab in
            let frames = try requireValue(strip.tabLayout(try requireValue(tab.tabID, "tab")), "layout")
            return frames.title.minX - 8 <= still.x && still.x < frames.close.maxX + 8
        }
        let shown = try remaining.filter { try marked($0) }
        check(
            under.count == 1 && shown.count == 1 && shown.first === under.first,
            "closing the tab under a still pointer moves the mark to the tab now under the pointer, and only that one")
        let hovered = try requireValue(under.first, "fixture: the tab under the pointer")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        check(try !marked(hovered), "the mark goes when the window stops being the key window")
        try hover(hovered, in: strip)
        check(try marked(hovered), "fixture: hovered again")
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        check(try !marked(hovered), "and when TextTank stops being the active application")
        // A strip only overflows once its tabs are at the minimum width, where a Source tab shows
        // no pointer mark, so a scroll under a still pointer has nothing visible to get wrong.
        // The strip still works the hovered tab out again when it scrolls.
        // Control-click on the mark opens the tab's menu and does not toggle.
        try hover(survivor, in: strip)
        let mark = try markButton(survivor, in: strip)
        let menuShown = Box<NSMenu?>(nil)
        let present = strip.presentContextMenu
        strip.presentContextMenu = { menu, _, _ in menuShown.value = menu }
        defer { strip.presentContextMenu = present }
        let controlClick = try requireValue(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: mark.convert(NSPoint(x: 14, y: 14), to: nil), modifierFlags: .control,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1), "fixture: a Control-click")
        mark.mouseDown(with: controlClick)
        check(
            survivor.viewMode == .source && menuShown.value.map { viewModeItems(in: $0).count } == 3,
            "a Control-click on the mark opens the tab's menu, with Source, Preview and Both, and changes nothing")
        strip.pointerMoved(to: nil)

        window.setContentSize(size)
        commands.isTerminating = true
        NSDocumentController.shared.documents.forEach { $0.close() }
        commands.isTerminating = false
    }

    private static func jumpsRevealSource(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("jumps")
        var value = app.settings.value
        value.setPreviewOpenMode(.preview, for: .markdown)
        try app.settings.save(value)
        defer {
            var value = app.settings.value
            value.setPreviewOpenMode(.source, for: .markdown)
            _ = try? app.settings.save(value)
        }
        let lines = (1...60).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let url = try write("# Jump\n\n" + lines, "jump.md", in: folder)

        // Opened with a line (the command line, or a texttank://open address).
        let document = try TextOpenRequest(path: url.path, line: 40).open()
        let tab = try requireValue(document.presentation, "fixture: tab")
        check(
            tab.viewMode == .both && !tab.split.isHidden,
            "a Markdown file that opens in Preview shows the source as well when a line was asked for")
        check(
            tab.primaryEditor.selectionCaret == tab.primaryEditor.text.utf8.count - lines.utf8.count
                + (1...37).map { "line \($0)\n".utf8.count }.reduce(0, +)
                && keyboard(in: tab.primaryEditor, of: host),
            "the caret is on that line and the editor has the keyboard")
        check(
            try TextOpenRequest(path: url.path, line: nil).open() === document && tab.viewMode == .both,
            "fixture: opening it again without a line selects the same tab")
        document.close()

        let plainOpen = try TextOpenRequest(path: url.path, line: nil).open()
        let plainTab = try requireValue(plainOpen.presentation, "fixture: tab")
        check(
            plainTab.viewMode == .preview
                && plainTab.previewCoordinator.map { keyboard(in: $0.pane, of: host) } == true,
            "without a line the file opens in Preview alone, as Settings says")

        // A search result that activates the editor (Find in Folder, Find and Replace results).
        let (elsewhere, elsewhereTab) = try open("elsewhere.txt", "elsewhere\n", in: folder)
        host.window?.makeFirstResponder(elsewhereTab.primaryEditor)
        check(
            plainTab.viewMode == .preview && host.active === elsewhereTab,
            "fixture: the Preview tab is in the background")
        _ = plainTab.primaryEditor.setSelectionAnchor(10, caret: 14)
        EditorLifetime.activate(plainTab.primaryEditor)
        check(
            host.active === plainTab && plainTab.viewMode == .both && !plainTab.split.isHidden,
            "activating the editor of a Preview tab for a result puts the source beside the preview")
        check(
            keyboard(in: plainTab.primaryEditor, of: host) && plainTab.primaryEditor.selectionAnchor == 10
                && plainTab.primaryEditor.selectionCaret == 14,
            "and the editor has the keyboard, with the result selected")
        elsewhere.close()

        // Find Next from the Find and Replace window selects without activating the editor.
        // The tab shows Preview alone and the keyboard is outside the tab (in the app it is in
        // the Find window, a separate window; here the workspace window itself holds it): the
        // source is shown, the match is selected, the keyboard stays.
        let search = app.searchController
        search.onFailureSignal = {}
        plainTab.setViewMode(.preview)
        host.window?.makeFirstResponder(nil)
        let held = host.window?.firstResponder
        check(
            plainTab.viewMode == .preview && plainTab.split.isHidden && !keyboard(in: plainTab.primaryEditor, of: host),
            "fixture: the tab shows Preview alone and the keyboard is not in its editor")
        _ = plainTab.primaryEditor.setSelectionAnchor(0, caret: 0)
        search.queryField.stringValue = "line 12"
        search.next(nil)
        wait("Find Next finishes") { plainTab.primaryEditor.selectedText == "line 12" || plainTab.viewMode != .preview }
        check(
            plainTab.viewMode == .both && !plainTab.split.isHidden,
            "Find Next from the Find and Replace window puts the source beside a preview that hid it")
        check(plainTab.primaryEditor.selectedText == "line 12", "the match is selected in the source")
        check(
            host.window?.firstResponder === held && !keyboard(in: plainTab.primaryEditor, of: host),
            "and the keyboard stays where it was")
        plainTab.setViewMode(.preview)
        search.previous(nil)
        wait("Find Previous finishes") { plainTab.viewMode != .preview }
        check(
            plainTab.viewMode == .both && plainTab.primaryEditor.selectedText == "line 12"
                && host.window?.firstResponder === held, "Find Previous does the same")
        plainTab.setViewMode(.preview)
        search.replacementField.stringValue = "LINE 12"
        search.replaceAll(nil)
        wait("Replace All finishes") { plainTab.primaryEditor.text.contains("LINE 12") }
        check(
            plainTab.viewMode == .both && plainTab.primaryEditor.text.contains("LINE 12")
                && host.window?.firstResponder === held,
            "Replace All shows the source it changed, without taking the keyboard")
        search.window?.orderOut(nil)
        plainOpen.close()
    }

    private static func previewSettingsRoutes(root: URL, app: AppDelegate, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("settings-routes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // The Settings window's two pop-ups. The window is an ordinary panel, not a dialog.
        app.settings.showSettings(nil)
        let form = try requireValue(
            FormPanel.visible.last { $0.window.identifier?.rawValue == "TextTank.Settings" }, "fixture: Settings window"
        )
        defer { form.close() }
        let content = try requireValue(form.window.contentView, "fixture: Settings content")
        func popup(_ identifier: String) throws -> NSPopUpButton {
            try requireValue(
                descendants(of: content, as: NSPopUpButton.self).first { $0.identifier?.rawValue == identifier },
                "fixture: \(identifier)")
        }
        let format = try popup("settings.preview.format"), openIn = try popup("settings.preview.openIn")
        func pick(_ popup: NSPopUpButton, _ id: String) {
            popup.selectItem(at: popup.indexOfItem(withRepresentedObject: id))
            if let action = popup.action { _ = NSApp.sendAction(action, to: popup.target, from: popup) }
        }
        check(
            format.itemTitles == ["Markdown", "HTML", "CSV and TSV", "SVG", "JSON"]
                && openIn.itemTitles == ["Source", "Preview", "Both"] && format.titleOfSelectedItem == "Markdown"
                && openIn.titleOfSelectedItem == "Source",
            "DS-24 Settings lists the five formats and Source, Preview and Both in words, starting at Markdown in Source"
        )
        check(
            format.accessibilityLabel() == "Preview format"
                && openIn.accessibilityLabel() == "Open Markdown documents in",
            "DS-70 both pop-ups are labelled, the second with the format it is for")
        pick(openIn, "both")
        check(
            app.settings.value.previewOpenMode(for: .markdown) == .both
                && SettingsStore(url: app.settings.url).value.previewOpenModes == ["markdown": "both"],
            "choosing Both for Markdown saves that choice alone")
        pick(format, "json")
        check(
            openIn.titleOfSelectedItem == "Source" && openIn.accessibilityLabel() == "Open JSON documents in",
            "choosing another format shows that format's own choice")
        pick(openIn, "preview")
        pick(format, "markdown")
        check(
            openIn.titleOfSelectedItem == "Both" && app.settings.value.previewOpenMode(for: .json) == .preview,
            "each format keeps its own choice")
        let pageURL = try write("# Page\n", "page.md", in: folder)
        let page = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(pageURL, maximumBytes: Int.max), from: pageURL)
        check(page.presentation?.viewMode == .both, "and a Markdown file opened next shows Both")

        // Reopen Closed Tab is a fresh open of the file: it follows the setting.
        let commands = host.tabCommands
        page.close()
        check(commands.history.latest?.url.lastPathComponent == "page.md", "fixture: the closed tab is in the history")
        commands.perform(.reopen, target: nil)
        wait("the closed tab is reopened") {
            !commands.isReopening
                && NSDocumentController.shared.documents.contains { $0.fileURL?.lastPathComponent == "page.md" }
        }
        let reopened = NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }.first {
            $0.fileURL?.lastPathComponent == "page.md"
        }
        check(
            reopened?.presentation?.viewMode == .both,
            "a reopened closed tab opens in the mode Settings gives its format")

        // A session reopened into a workspace that already has tabs does not apply its layout,
        // so nothing restores a mode; the session's tabs still do not take the setting.
        let (kept, keptTab) = try open("kept.md", "# Kept\n", in: folder)
        keptTab.setViewMode(.source)
        check(keptTab.viewMode == .source, "fixture: a tab the session will record in Source")
        let session = try LastSessionLayout(
            files: [.init(id: DocumentID(kept.recoveryID), url: try requireValue(kept.fileURL, "url"))],
            layout: host.captureSessionLayout())
        kept.close()
        check(host.active != nil, "fixture: the workspace still has a tab, so the session's layout is not applied")
        let restorer = AutomaticSession(url: folder.appendingPathComponent("last-session.json"))
        let activeBeforeSkip = host.active
        let skipped = restorer.reopen(
            session, in: host, requireResident: { _ in throw FileResidency.Failure.onlineOnly })
        check(
            skipped.files.isEmpty && skipped.notices.count == 1 && skipped.notices[0].contains("kept.md")
                && skipped.notices[0].contains("Finder") && host.active === activeBeforeSkip,
            "automatic restore skips a placeholder and names the manual retry without replacing the active tab")
        let result = restorer.reopen(session, in: host)
        let restored = try requireValue(result.files.values.first, "fixture: kept.md reopened")
        check(
            restored.presentation?.viewMode == .source && restored.presentation?.previewCoordinator == nil,
            "a session's tab is not switched by the Markdown setting even when no layout is restored for it")
        restored.close()
        reopened?.close()
        pick(openIn, "source")
        pick(format, "json")
        pick(openIn, "source")
        check(app.settings.value.previewOpenModes?.isEmpty != false, "fixture: every format is back to Source")

        // A one-member write adopts whatever else changed in the file, and applies it.
        let url = folder.appendingPathComponent("adopt.json")
        try Data(#"{"tabWidth":4,"wrap":false,"useTabs":true,"version":1,"appearance":"system","shortcuts":{}}"#.utf8)
            .write(to: url)
        let applied = Box<[(Int, Int?)]>([])
        let controller = SettingsController(
            url: url,
            onApply: { value, previous in
                applied.value.append((value.tabWidth, previous?.tabWidth))
            })
        try Data(#"{"tabWidth":7,"wrap":false,"useTabs":true,"version":1,"appearance":"system","shortcuts":{}}"#.utf8)
            .write(to: url)
        controller.noteRenderedMode(.preview)
        check(
            controller.value.tabWidth == 7 && controller.toggledPreviewMode == .preview
                && applied.value.count == 1 && applied.value.first?.0 == 7 && applied.value.first?.1 == 4,
            "remembering the rendered mode applies a setting it adopted from the changed file")
        controller.noteRenderedMode(.preview)
        check(applied.value.count == 1, "and applies nothing when nothing changed")

        // A settings file that cannot be written: the mode is remembered until quit, silently.
        let broken = folder.appendingPathComponent("broken.json")
        let bytes = Data("{\"version\":2}".utf8)
        try bytes.write(to: broken)
        let unreadable = SettingsController(url: broken)
        check(
            unreadable.loadError != nil && unreadable.toggledPreviewMode == .both,
            "fixture: an unreadable settings file")
        unreadable.noteRenderedMode(.preview)
        let untouched = try Data(contentsOf: broken)
        check(
            unreadable.toggledPreviewMode == .preview && untouched == bytes
                && SettingsController(url: broken).toggledPreviewMode == .both,
            "DS-40 with an unreadable file the choice is kept for this run only, and the file is not touched")
        unreadable.noteRenderedMode(.both)
        check(unreadable.toggledPreviewMode == .both, "and a later choice replaces it")
    }

    private static func toggleKeyFromPreview(root: URL, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("toggle-key")
        let window = try requireValue(host.window, "workspace window")
        let key = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .control], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{16}", charactersIgnoringModifiers: "v",
                isARepeat: false, keyCode: 9), "fixture: Control-Command-V")
        let toggle = #selector(EditorWindowController.toggleDocumentPreview(_:))
        /// Whether the action, sent to the first responder, reaches this tab: the walk AppKit makes.
        func reaches(_ tab: EditorWindowController) -> Bool {
            var responder = window.firstResponder
            while let current = responder {
                if current.responds(to: toggle) { return current === tab }
                responder = current.nextResponder
            }
            return false
        }
        let samples = [("page.md", "# Page\n"), ("rows.csv", "a,b\n1,2\n"), ("data.json", "{\"a\": 1}\n")]
        for (name, text) in samples {
            let (document, tab) = try open(name, text, in: folder)
            check(tab.setViewMode(.both), "fixture: \(name) shows Both")
            waitCurrent(tab, name)
            let focus = try requireValue(tab.previewCoordinator?.pane.focusView, "fixture: preview focus view")
            window.makeFirstResponder(focus)
            check(keyboard(in: focus, of: host), "fixture: the keyboard is in the preview of \(name)")
            let swallowed = window.performKeyEquivalent(with: key)
            print(
                "NOTE \(name): the preview's views \(swallowed ? "answered" : "did not answer") Control-Command-V themselves"
            )
            if !(focus is WKWebView), descendants(of: focus, as: WKWebView.self).isEmpty {
                check(
                    !swallowed,
                    "no view of the \(name) preview takes Control-Command-V for itself, so it reaches the menu")
            }
            check(
                reaches(tab) && tab.validateMenuItem(NSMenuItem(title: "", action: toggle, keyEquivalent: "")),
                "from the preview of \(name) the menu's action reaches this tab, and is enabled")
            settle(0.2)
            check(tab.viewMode == .both, "fixture: nothing toggled by the probe itself")
            document.close()
        }
        let (document, tab) = try open("find.md", "# Find\n", in: folder)
        tab.showFind(nil)
        check(
            tab.findBarVisible && !keyboard(in: tab.primaryEditor, of: host),
            "fixture: the keyboard is in the find field")
        check(
            !window.performKeyEquivalent(with: key),
            "the find field does not take Control-Command-V for itself")
        check(reaches(tab) && host.active === tab, "and the menu's action reaches the active tab from the find field")
        tab.hideFind(nil)
        document.close()
    }

    // MARK: Scheme handler responses

    private static func schemeHandlerResponses(root: URL) throws {
        let folder = root.appendingPathComponent("responses")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try pixel.write(to: folder.appendingPathComponent("ok.png"))
        let handler = PreviewSchemeHandler()
        // The handler never looks at the web view it is called for; this one loads nothing.
        let unused = WKWebView(frame: .zero)
        let image = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"3\" height=\"2\"/>".utf8)
        func site(_ token: String, document: URL) -> PreviewSchemeHandler.Site {
            PreviewSchemeHandler.Site(
                page: PreviewPage(
                    pagePath: "/\(token)/", html: Data("<p>page \(token)</p>".utf8), imagePath: "/\(token).svg",
                    image: image, report: PreviewContentReport()),
                resolver: PreviewResourceResolver(documentURL: document))
        }
        func request(_ path: String, page token: String) -> RecordingSchemeTask {
            let task = RecordingSchemeTask(
                "texttank-preview://preview\(path)", page: "texttank-preview://preview/\(token)/")
            handler.webView(unused, start: task)
            wait("response for \(path)") { task.isDone }
            return task
        }
        let policy = StaticHTMLPolicy.contentSecurityPolicy()
        handler.site = site("first", document: folder.appendingPathComponent("page.html"))

        let page = request("/first/", page: "first")
        let picture = request("/first.svg", page: "first")
        let file = request("/first/ok.png", page: "first")
        for (name, task, type, body) in [
            ("the page", page, "text/html; charset=utf-8", Data("<p>page first</p>".utf8)),
            ("the SVG image", picture, "image/svg+xml", image), ("a local file", file, "image/png", pixel)
        ] {
            let headers = task.response
            check(
                task.failure == nil && headers?.statusCode == 200 && task.body == body
                    && headers?.value(forHTTPHeaderField: "Content-Type") == type,
                "\(name) is served with its bytes and type")
            check(
                headers?.value(forHTTPHeaderField: "Content-Security-Policy") == policy,
                "\(name) carries the content security policy as a response header")
            check(
                headers?.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff"
                    && headers?.value(forHTTPHeaderField: "Cache-Control") == "no-store",
                "\(name) is served no-store and nosniff")
        }
        check(
            handler.checkRecord.servedLocalFileNames == ["ok.png"] && handler.checkRecord.lastImageLength == image.count
                && handler.checkRecord.pageServeCount == 1 && handler.checkRecord.imageServeCount == 1,
            "the handler's record for the checks holds names, counts and a length, not bytes")
        let otherHost = RecordingSchemeTask(
            "texttank-preview://another-host/first/", page: "texttank-preview://another-host/first/")
        handler.webView(unused, start: otherHost)
        check(
            otherHost.body == page.body && otherHost.failure == nil,
            "the handler answers by path alone; the host of the address is not looked at")

        // Counts belong to the page that asked.
        let missing = request("/first/none.png", page: "first")
        check(
            missing.failure != nil && handler.missingLocalFiles == 1,
            "control: a file the current page asks for that is not there is counted")
        let late = RecordingSchemeTask(
            "texttank-preview://preview/first/also-none.png", page: "texttank-preview://preview/first/")
        handler.webView(unused, start: late)
        // The read is still running on its background task when the next page replaces this one.
        handler.site = site("second", document: folder.appendingPathComponent("page.html"))
        check(!late.isDone && handler.missingLocalFiles == 0, "fixture: the page was replaced while the file was read")
        wait("late read answered") { late.isDone }
        settle(0.1)
        check(
            late.failure != nil && handler.missingLocalFiles == 0 && handler.refusedLocalFiles == 0,
            "a file read that finishes after its page was replaced is not counted against the new page")
        _ = request("/second/none.png", page: "second")
        check(handler.missingLocalFiles == 1, "the new page's own missing file is counted")

        // The document itself may be local even when an image beside it is still online.
        let policyProtected = Box(false)
        let normalCheck = handler.requireResident
        handler.requireResident = { url in
            policyProtected.value =
                url.lastPathComponent == "ok.png"
                && getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            throw FileResidency.Failure.onlineOnly
        }
        let online = request("/second/ok.png", page: "second")
        handler.requireResident = normalCheck
        check(
            policyProtected.value && online.failure != nil && online.response == nil && online.body.isEmpty
                && handler.refusedLocalFiles == 1 && handler.checkRecord.servedLocalFileNames.isEmpty,
            "DS-97 the preview worker prevents downloads and refuses an online-only sibling without serving bytes")
        let local = request("/second/ok.png", page: "second")
        check(local.failure == nil && local.body == pixel, "the same image can be served once it is local")

        // A document saved directly in the home folder has no folder of its own.
        let home = FileManager.default.homeDirectoryForCurrentUser
        handler.site = site("third", document: home.appendingPathComponent("texttank-check-page.html"))
        let broad = request("/third/anything.png", page: "third")
        check(
            broad.failure != nil && handler.broadFolderLocalFiles == 1 && handler.refusedLocalFiles == 0
                && handler.missingLocalFiles == 0 && handler.checkRecord.servedLocalFileNames.isEmpty,
            "a document saved directly in the home folder is served no local file, and that is counted on its own")
        check(
            PreviewMessages.broadFolderLocalFiles(1)
                == "1 local file was not loaded because this document is saved directly in your home folder or at the top of the disk. Save the document in a folder of its own to load it."
                && PreviewMessages.broadFolderLocalFiles(2)?.hasPrefix("2 local files were not loaded because") == true
                && PreviewMessages.broadFolderLocalFiles(0) == nil,
            "DS-81 DS-83 its sentence says why and what to do next")
    }

    // MARK: Policy header

    /// Documents whose markup keeps the policy `<meta>` tag from taking effect. The policy must
    /// hold for each of them all the same, because the scheme handler sends it as a header.
    private static func policyHeader(root: URL, listener: LoopbackListener) throws {
        let folder = root.appendingPathComponent("policy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try pixel.write(to: folder.appendingPathComponent("ok.png"))
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"9\" height=\"9\"/>".utf8).write(
            to: folder.appendingPathComponent("local.svg"))
        let (document, tab) = try open("policy.html", "<p id=\"marker\">start</p>\n", in: folder)
        check(tab.setViewMode(.preview), "fixture: Preview")
        waitCurrent(tab, "policy start")
        let presenter = try requireValue(tab.previewCoordinator?.pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        let handler = presenter.handler
        // The checks' own listener for what the policy refuses, in the application's script world.
        web.configuration.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.textTankViolations = [];
                    document.addEventListener('securitypolicyviolation', function (event) {
                      window.textTankViolations.push(event.violatedDirective + ' ' + event.blockedURI);
                    }, true);
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))

        let dataImage = "data:image/png;base64," + pixel.base64EncodedString()
        let tail = """
            <p id="marker">shown</p>
            <img id="probe" src="\(dataImage)">
            <img id="ok" src="ok.png">
            <a id="rel" href="next.html">relative link</a>
            <iframe src="local.svg"></iframe>
            <object data="local.svg" type="image/svg+xml"></object>
            <form id="form" action="next.html"><input name="q" value="1"></form>

            """
        let cases: [(name: String, html: String)] = [
            ("a head tag after the body began", "<html><body><p>hi</p><head>" + tail),
            ("a head tag inside a title", "<title><head></title>" + tail),
            ("a head tag inside a text area", "<textarea><head></textarea>" + tail),
            ("an html tag after content", "<p>x</p><html>" + tail),
            ("a head tag inside a comment in a script", "<script><!--<script></script><head>--></script>" + tail),
            ("a head tag inside a template", "<template><head></template>" + tail),
            ("a head tag inside an svg element", "<svg><head></svg>" + tail),
            ("a head tag that is never finished", tail + "<head"),
            ("a base tag before the head", "<html><base href=\"\(listener.base)/\"><head>" + tail),
            (
                "an ordinary document",
                "<!DOCTYPE html><html><head><title>t</title></head><body>" + tail + "</body></html>"
            )
        ]
        for (name, html) in cases {
            tab.primaryEditor.text = html
            waitCurrent(tab, name)
            settle(0.4)
            func value(_ source: String) -> Any? { script(web, source) }
            let violations = value("window.textTankViolations.join('|')") as? String ?? "none recorded"
            check(
                value("document.getElementById('marker').textContent") as? String == "shown",
                "\(name): the page is shown")
            check(
                violations.contains("img-src") && (value("document.getElementById('probe').naturalWidth") as? Int) == 0,
                "\(name): the policy is in force; it refused an image from a data: address (\(violations))")
            check(
                (value("document.getElementById('ok').naturalWidth") as? Int) == 1,
                "\(name): an image beside the document still loads, so the page is not simply blank")
            check(
                (value("document.getElementById('rel').href") as? String)?.hasPrefix("texttank-preview://") == true,
                "\(name): a relative address resolves inside the preview; no base tag is in effect")
            let paths = handler.checkRecord.recentRequestPaths
            check(
                violations.contains("frame-src") && violations.contains("object-src")
                    && !paths.contains { $0.hasSuffix("local.svg") }
                    && !handler.checkRecord.servedLocalFileNames.contains("local.svg"),
                "\(name): the policy refused the frame and the object, and neither was asked for: \(paths.map { $0.split(separator: "/").last ?? "" })"
            )
            let served = handler.checkRecord.pageServeCount
            _ = value("document.getElementById('form').submit(); 1")
            settle(0.2)
            check(
                handler.checkRecord.pageServeCount == served
                    && (value("document.getElementById('marker').textContent") as? String) == "shown",
                "\(name): submitting the form goes nowhere")
        }
        settle(0.3)
        check(listener.connections == 1, "none of these documents made a network connection")
        document.close()
    }

    // MARK: Delivery guard

    /// A coordinator of its own, told about nothing: its tab's revision, kind and location are
    /// changed behind its back while a render is held, so that only the check made when the
    /// result arrives can notice.
    private static func deliveryGuard(root: URL) throws {
        let folder = root.appendingPathComponent("guard")
        let (document, _) = try open("guard.json", "{\"first\": 1}\n", in: folder)
        let editor: TTEditor = document.editor
        let kind = Box<PreviewKind?>(.json)
        let location = Box<URL?>(document.fileURL)
        let pane = PreviewPane(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let coordinator = PreviewCoordinator(
            pane: pane,
            tab: PreviewCoordinator.Tab(
                editor: { editor }, kind: { kind.value }, isLive: { true }, documentName: { "guard.json" },
                documentURL: { location.value }))
        coordinator.debounceInterval = { _ in 0 }
        func idleAndCurrent(_ label: String) -> Bool {
            wait("delivery guard: \(label)", timeout: 8) { coordinator.isIdle && coordinator.isCurrent }
        }
        /// Starts a render and holds it; `change` then alters the tab without telling the coordinator.
        func renderHeld(_ label: String, change: () -> Void) -> (started: Int, applied: Int) {
            let gate = RenderGate()
            coordinator.renderer = gate.renderer(holding: true)
            let applied = coordinator.appliedCount
            coordinator.tabStateChanged()
            wait("\(label): render started") { gate.started.value == 1 }
            let rendersBefore = coordinator.renderCount
            change()
            check(
                coordinator.renderCount == rendersBefore && !coordinator.isIdle,
                "\(label): fixture: the coordinator was not told, and the first render is still the one in flight")
            gate.open.value = true
            _ = idleAndCurrent(label)
            return (gate.started.value, coordinator.appliedCount - applied)
        }
        coordinator.tabStateChanged()
        _ = idleAndCurrent("first render")
        check(pane.outlinePresenter?.tree?.nodes.count == 2, "fixture: the first tree is shown")

        // Each case starts stale, so that tabStateChanged starts a render.
        editor.text = "{\"second\": [1, 2]}\n"
        var outcome = renderHeld("revision") { editor.text = "[1, 2, 3, 4]\n" }
        check(
            outcome.started == 2 && outcome.applied == 1 && pane.outlinePresenter?.tree?.nodes.count == 5,
            "a result for an older revision is dropped and the current text is rendered instead (\(outcome))")

        editor.text = "a,b\n1,2\n"
        outcome = renderHeld("kind") { kind.value = .delimited(",") }
        check(
            outcome.started == 2 && outcome.applied == 1 && pane.tablePresenter?.table?.rowCount == 2
                && pane.outlinePresenter?.scrollView.isHidden == true,
            "a result for a preview kind the document no longer has is dropped; the table is shown, not a tree (\(outcome))"
        )

        editor.text = "c,d\n3,4\n5,6\n"
        let savedAs = folder.appendingPathComponent("elsewhere/renamed.csv")
        outcome = renderHeld("location") { location.value = savedAs }
        check(
            outcome.started == 2 && outcome.applied == 1 && coordinator.isCurrent
                && pane.tablePresenter?.table?.rowCount == 3,
            "a result started before the document was saved somewhere else is dropped and rendered again for the new location (\(outcome))"
        )
        coordinator.invalidate()
        document.close()
    }

    // MARK: Content process loss

    private static func contentProcessLoss(root: URL) throws {
        let (document, tab) = try open("stops.md", "# Stops\n", in: root.appendingPathComponent("loss"))
        tab.setViewMode(.both)
        waitCurrent(tab, "before any loss")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
        let pane = coordinator.pane
        let presenter = try requireValue(pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        let renders = coordinator.renderCount
        check(PreviewCoordinator.contentLossLimit == 2, "fixture: the preview gives up at the second loss")

        // What WebKit calls when the web content process ends.
        presenter.webViewWebContentProcessDidTerminate(web)
        waitCurrent(tab, "after one loss")
        check(
            coordinator.renderCount == renders + 1 && pane.explanation == nil && pageText(tab).contains("Stops"),
            "after the web content process ends once, the page is rendered and shown again")
        presenter.webViewWebContentProcessDidTerminate(web)
        settle(0.5)
        check(
            coordinator.renderCount == renders + 1 && coordinator.isIdle
                && pane.explanation == PreviewMessages.stoppedRepeatedly,
            "after it ends a second time for the same text, nothing more is rendered and the pane says so: \(pane.explanation ?? "nil")"
        )
        check(
            NativeFixtureEnvironment.announcements.filter { $0 == PreviewMessages.stoppedRepeatedly }.count == 1,
            "DS-72 the sentence is announced, once")
        presenter.webViewWebContentProcessDidTerminate(web)
        tab.previewVisibilityChanged()
        settle(0.5)
        check(
            coordinator.renderCount == renders + 1 && presenter.checkRecord.contentLostCount == 3,
            "a third loss, and showing the tab again, still start no render: there is no loop")
        try replace("# Stops", with: "# Starts again", in: tab.primaryEditor)
        waitCurrent(tab, "edit after the losses")
        check(
            coordinator.renderCount == renders + 2 && pane.explanation == nil && pageText(tab).contains("Starts again"),
            "the next edit renders and shows the preview again")
        presenter.webViewWebContentProcessDidTerminate(web)
        waitCurrent(tab, "one loss of the new text")
        check(
            coordinator.renderCount == renders + 3 && pane.explanation == nil,
            "and a loss while showing the new text counts from one again")
        document.close()
    }

    // MARK: Status row of a Preview tab

    private static func descendants<View: NSView>(of view: NSView, as type: View.Type) -> [View] {
        view.subviews.flatMap { [$0 as? View].compactMap { $0 } + descendants(of: $0, as: type) }
    }

    /// Opening a status-row menu of a tab in the other editor group makes that tab the active
    /// one. A tab that shows Preview alone must take the keyboard in its preview, not in its
    /// hidden source, which would make it show Both.
    private static func statusRowKeepsPreview(root: URL, host: WorkspaceWindowController) throws {
        let folder = root.appendingPathComponent("status")
        let (previewed, previewTab) = try open("previewed.md", "# Previewed\n", in: folder)
        let (other, otherTab) = try open("other.md", "# Other\n", in: folder)
        check(host.setEditorLayout(.twoColumns), "fixture: two editor groups")
        let otherID = try requireValue(otherTab.tabID, "tab id")
        host.moveTabs([otherID], target: otherID, to: .second)
        let moved = try requireValue(
            host.model.groups.first { $0.slot == .second }?.tabs.first { $0.documentID == other.runtimeID }?.id,
            "moved tab")
        let second = try requireValue(host.presentation(for: moved), "tab in the second group")
        host.activate(previewTab)
        check(previewTab.setViewMode(.preview), "fixture: the first group's tab shows Preview")
        waitCurrent(previewTab, "previewed tab")
        host.activate(second)
        host.window?.makeFirstResponder(second.primaryEditor)
        settle(0.1)
        check(
            host.active === second && previewTab.isPresented && previewTab.viewMode == .preview
                && !previewTab.previewHasFocus,
            "fixture: the keyboard is in the other group; the Preview tab is on screen and not active")

        let row = try requireValue(
            descendants(of: previewTab.presentationRoot, as: StatusBadgeRow.self).first, "the tab's status row")
        let menu = row.menuProvider?(.encoding)
        settle(0.1)
        check(menu != nil && host.active === previewTab, "opening a status-row menu makes its tab the active one")
        check(
            previewTab.viewMode == .preview && previewTab.split.isHidden,
            "and a tab that shows Preview keeps showing Preview: \(previewTab.viewMode.rawValue)")
        check(
            previewTab.previewHasFocus,
            "the keyboard goes to the tab's preview, the view its typing would be seen in")
        // A tab that shows its source still takes the keyboard in its editor.
        let menuOfSource = descendants(of: second.presentationRoot, as: StatusBadgeRow.self).first?.menuProvider?(
            .encoding)
        settle(0.1)
        check(
            menuOfSource != nil && host.active === second
                && (host.window?.firstResponder as? NSView)?.isDescendant(of: second.split) == true,
            "a tab that shows Source takes the keyboard in its editor, as before")
        check(host.setEditorLayout(.single), "fixture: back to one group")
        previewed.close()
        other.close()
    }

    // MARK: Narrow pane

    /// At the narrowest pane the Go to Error button must not take the sentence's width (DS-67).
    private static func narrowPane() throws {
        guard case .invalid(let partial, let error) = JSONTree.parse("{\"a\": 1,\n\"b\": oops}", isCancelled: { false })
        else {
            Checks.fail("fixture: invalid JSON with an error", file: #filePath, line: #line)
            return
        }
        let minimum = DocumentViewContainer.minimumPaneWidth
        check(
            PreviewPane.stacksMessage(width: minimum, hasButton: true)
                && !PreviewPane.stacksMessage(width: minimum, hasButton: false)
                && !PreviewPane.stacksMessage(width: PreviewPane.stackedMessageWidth, hasButton: true),
            "the button goes under the sentence only when there is a button and the pane is narrow")
        func frames(width: CGFloat) -> (pane: PreviewPane, label: NSRect, button: NSRect, textHeight: CGFloat) {
            let pane = PreviewPane(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            pane.show(.tree(partial, error: error, limit: nil), documentURL: nil)
            pane.layoutSubtreeIfNeeded()
            let label = pane.messageLabel.convert(pane.messageLabel.bounds, to: pane)
            let button = pane.goToErrorButton.convert(pane.goToErrorButton.bounds, to: pane)
            let needed =
                pane.messageLabel.cell?.cellSize(
                    forBounds: NSRect(x: 0, y: 0, width: label.width, height: 10_000)
                ).height ?? 0
            return (pane, label, button, needed)
        }
        let narrow = frames(width: minimum)
        check(
            narrow.pane.message == error.message && !narrow.pane.goToErrorButton.isHidden,
            "fixture: the pane shows the error sentence and Go to Error")
        check(
            narrow.label.width >= minimum - 21 && narrow.label.height + 0.5 >= narrow.textHeight,
            "DS-67 at \(Int(minimum)) points the sentence keeps the pane's width and shows all its lines: \(narrow.label) for text \(narrow.textHeight) pt tall"
        )
        check(
            !narrow.label.intersects(narrow.button) && narrow.button.maxY <= narrow.label.minY + 0.5
                && narrow.button.minX >= 0 && narrow.button.maxX <= minimum
                && narrow.button.width >= narrow.pane.goToErrorButton.fittingSize.width - 0.5,
            "DS-67 the button is under the sentence, whole and inside the pane: \(narrow.button)")
        let wide = frames(width: 600)
        check(
            wide.button.minX >= wide.label.maxX && wide.button.maxX <= 600
                && wide.label.intersects(
                    NSRect(x: 0, y: wide.button.minY, width: 600, height: wide.button.height)),
            "in a pane with room the button stays beside the sentence: \(wide.label) \(wide.button)")
        // The same pane follows a change of width.
        wide.pane.setFrameSize(NSSize(width: minimum, height: 400))
        wide.pane.layoutSubtreeIfNeeded()
        let relaid = wide.pane.messageLabel.convert(wide.pane.messageLabel.bounds, to: wide.pane)
        check(relaid.width >= minimum - 21, "a pane made narrow lays the row out again: \(relaid)")
    }

    // MARK: Scroll sync in Both

    private static func scrollSyncMarkdown(
        root: URL, app: AppDelegate, host: WorkspaceWindowController, listener: LoopbackListener
    ) throws {
        let folder = root.appendingPathComponent("sync")
        var lines = [
            "# Long document", "", "![remote](\(listener.base)/sync.png)", "",
            "<script>document.documentElement.setAttribute('data-ran', 'markdown')</script>", "",
            "<img src=\"x\" onerror=\"document.title = 'Onerror ran'\">", ""
        ]
        var headingLine: [Int: Int] = [:]
        for section in 1...120 {
            headingLine[section] = lines.count
            lines += ["## Section \(section)", ""]
            lines += [String(repeating: "Paragraph \(section) has words. ", count: 4 + (section % 5) * 12), ""]
            lines += ["- first item of \(section)", "- second item", "- third item", ""]
            lines += ["```", "code of section \(section)", "second code line", "third code line", "```", ""]
        }
        func heading(_ section: Int) throws -> Int { try requireValue(headingLine[section], "fixture: heading line") }
        let (document, tab) = try open(write(lines.joined(separator: "\n") + "\n", "long.md", in: folder))
        check(app.settings.value.syncsPreviewScrolling, "Sync scrolling in Both is on until it is switched off")
        check(tab.setViewMode(.both), "fixture: the long Markdown document shows Both")
        waitCurrent(tab, "long Markdown")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
        let sync = coordinator.scrollSync
        let presenter = try requireValue(coordinator.pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        let editor = tab.primaryEditor
        let map = try requireValue(presenter.scrollMap, "the rendered Markdown page has a scroll map")
        check(
            number(web, "document.body.children.length") == Double(map.count) && map.count == 4 + 120 * 4,
            "the map has one entry for each top-level block of the page: \(map.count)")
        check(
            sync.isWatching && presenter.followGeneration != 0,
            "in Both, with sync on, the source and the page are followed")
        let height = try requireValue(number(web, "window.innerHeight"), "window height")
        func isVisible(_ text: String) -> Bool {
            guard let top = blockTop(web, text) else { return false }
            return top >= -1 && top < height
        }
        let keyboardBefore = host.window?.firstResponder
        let stateBefore = [editor.selectionAnchor, editor.selectionCaret, Int(editor.revision)]

        // Source to preview.
        let line60 = try heading(60)
        check(!isVisible("Section 60"), "fixture: the heading of section 60 starts out of view")
        editor.scrollTo(documentLine: line60, subline: 0)
        check(editor.firstVisibleDocumentLine == line60, "fixture: the source shows the heading's line at its top")
        wait("the preview follows the source") { isVisible("Section 60") }
        check(
            isVisible("Section 60"),
            "scrolling the source to a heading's line brings that heading into the preview's visible area (top \(blockTop(web, "Section 60") ?? -1) of \(height))"
        )
        check(
            (blockTop(web, "Section 60") ?? 99) < 2,
            "at the top of it: \(blockTop(web, "Section 60") ?? -1)")
        var counts = sync.checkRecord
        settle(0.3)
        check(
            editor.firstVisibleDocumentLine == line60 && sync.checkRecord == counts && counts.sourceScrolls == 0,
            "the preview's own scroll is not answered: the source stays on the line and nothing more scrolls")

        // Preview to source.
        let line90 = try heading(90)
        let block90 = try requireValue(map.position(forLine: line90)?.block, "block of heading 90")
        func scrollPage(toBlock block: Int, fraction: Double = 0, nudge: Double = 1) {
            _ = script(
                web,
                "(function () { var box = document.body.children[\(block)].getBoundingClientRect();"
                    + " window.scrollTo(0, box.top + window.scrollY + box.height * \(fraction) + \(nudge)); })()")
        }
        scrollPage(toBlock: block90)
        wait("the source follows the preview") { editor.firstVisibleDocumentLine == line90 }
        check(
            editor.firstVisibleDocumentLine == line90,
            "scrolling the preview to a heading scrolls the source to that heading's line: \(editor.firstVisibleDocumentLine) for \(line90)"
        )
        counts = sync.checkRecord
        let pageY = number(web, "window.scrollY")
        settle(0.3)
        check(
            number(web, "window.scrollY") == pageY && sync.checkRecord == counts && counts.previewScrolls == 1,
            "the source's own scroll is not answered: the page stays where the person put it")
        let codeLine = try heading(30) + 8
        let code = try requireValue(map.position(forLine: codeLine), "block of the code in section 30")
        check(
            map.blocks[code.block].firstLine == codeLine && map.blocks[code.block].lineCount == 5
                && code.fraction == 0,
            "fixture: the fenced code of section 30 is one block of five lines")
        scrollPage(toBlock: code.block, fraction: 0.6, nudge: 0)
        wait("the source follows into a block") { (codeLine..<codeLine + 5).contains(editor.firstVisibleDocumentLine) }
        check(
            (codeLine + 1..<codeLine + 5).contains(editor.firstVisibleDocumentLine),
            "scrolling the preview into a block lands the source inside that block's lines, past its first: \(editor.firstVisibleDocumentLine) in \(codeLine)..<\(codeLine + 5)"
        )
        check(
            [editor.selectionAnchor, editor.selectionCaret, Int(editor.revision)] == stateBefore && !editor.modified
                && !document.isDocumentEdited && host.window?.firstResponder === keyboardBefore
                && document.fileURL?.lastPathComponent == "long.md",
            "sync moved neither the selection nor the caret nor the keyboard, and changed neither the text nor the file"
        )

        // Reports are checked: only three numbers that name this page and a place in its map count.
        let generation = presenter.followGeneration
        let lineBefore = editor.firstVisibleDocumentLine
        let handler = "window.webkit.messageHandlers.textTankPreviewSync.postMessage"
        let refused = [
            "[\(generation), 1e9, 0]", "[\(generation), -1, 0]", "[\(generation), 0.5, 0]", "[\(generation), 0, 1.5]",
            "[\(generation), 0, -0.1]", "[\(generation), 0]", "[\(generation), 0, 0, 0]", "[\(generation + 1), 0, 0]",
            "[0, 0, 0]", "[true, 0, 0]", "['\(generation)', 0, 0]", "'top'", "{ block: 0, fraction: 0 }",
            "[\(generation), null, 0]"
        ]
        let rejectedBefore = presenter.checkRecord.rejectedScrollReports
        let acceptedBefore = presenter.checkRecord.acceptedScrollReports
        for body in refused { _ = script(web, "\(handler)(\(body)); 0") }
        wait("refused reports counted") {
            presenter.checkRecord.rejectedScrollReports == rejectedBefore + refused.count
        }
        check(
            presenter.checkRecord.rejectedScrollReports == rejectedBefore + refused.count
                && presenter.checkRecord.acceptedScrollReports == acceptedBefore
                && editor.firstVisibleDocumentLine == lineBefore,
            "a report that is not exactly this page's number, a block of its map and a fraction from 0 to 1 is dropped (\(presenter.checkRecord.rejectedScrollReports - rejectedBefore) of \(refused.count)) and scrolls nothing"
        )
        _ = script(web, "\(handler)([\(generation), \(block90), 0]); 0")
        wait("a well-formed report scrolls the source") { editor.firstVisibleDocumentLine == line90 }
        check(
            editor.firstVisibleDocumentLine == line90
                && presenter.checkRecord.acceptedScrollReports == acceptedBefore + 1,
            "control: the same call with a place the map has is accepted")

        // Nothing of the page ran, and nothing was fetched, with sync on.
        let world = Box<String?>(nil), worldDone = Box(false)
        web.evaluateJavaScript(
            "typeof globalThis.textTankPreviewSync + ' ' + typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.textTankPreviewSync) + ' ' + typeof globalThis.textTankVerifySelection + ' ' + typeof window.webkit?.messageHandlers?.textTankPreviewSelection + ' ' + typeof globalThis.textTankFormattedCopy",
            in: nil, in: .page
        ) { result in
            if case .success(let value) = result { world.value = value as? String }
            worldDone.value = true
        }
        wait("the page's own world answered or refused") { worldDone.value }
        print("NOTE the page's own script world sees: \(world.value ?? "nothing; no script runs there")")
        check(
            world.value == "undefined undefined undefined undefined undefined",
            "the page’s own world has neither the preview bridges nor formatted Copy: \(world.value ?? "no answer")"
        )
        check(
            PreviewWebPresenter.scriptWorld === WKContentWorld.defaultClient
                && PreviewWebPresenter.scriptWorld !== WKContentWorld.page
                && web.configuration.userContentController.userScripts.count == 7
                && web.configuration.userContentController.userScripts.allSatisfy(\.isForMainFrameOnly),
            "all seven scripts and the message handlers are registered by one function, in the application's own world")
        // Negative control: the same registration made in the page's world of a throwaway web
        // view, also with page JavaScript off, is seen by the same probe.
        let probe =
            "typeof globalThis.textTankPreviewSync + ' ' + typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.textTankPreviewSync) + ' ' + typeof globalThis.textTankVerifySelection + ' ' + typeof window.webkit?.messageHandlers?.textTankPreviewSelection"
        final class Ignoring: NSObject, WKScriptMessageHandler {
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
        }
        let exposedConfiguration = WKWebViewConfiguration()
        exposedConfiguration.websiteDataStore = .nonPersistent()
        exposedConfiguration.defaultWebpagePreferences.allowsContentJavaScript = false
        PreviewWebPresenter.installScripts(
            on: exposedConfiguration.userContentController, linkReceiver: Ignoring(), scrollReceiver: Ignoring(),
            selectionReceiver: Ignoring(), editReceiver: PreviewMarkdownEditor(),
            world: .page)
        let exposed = WKWebView(frame: NSRect(x: 0, y: 0, width: 50, height: 50), configuration: exposedConfiguration)
        exposed.loadHTMLString("<p>control</p>", baseURL: nil)
        wait("control page loaded") { !exposed.isLoading }
        let exposedWorld = Box<String?>(nil), exposedDone = Box(false)
        exposed.evaluateJavaScript(probe, in: nil, in: .page) { result in
            if case .success(let value) = result { exposedWorld.value = value as? String }
            exposedDone.value = true
        }
        wait("control world answered") { exposedDone.value }
        print("NOTE with the registration in the page's world the probe sees: \(exposedWorld.value ?? "no answer")")
        check(
            exposedWorld.value == "object object function object"
                || exposedWorld.value == "undefined object undefined object",
            "control: registered in the page's world instead, the handler is there for the page and the probe says so: \(exposedWorld.value ?? "no answer")"
        )
        check(
            script(web, "typeof globalThis.textTankPreviewSync.show + ' ' + typeof globalThis.textTankFormattedCopy")
                as? String == "function function",
            "control: the application’s own world has the scroll and formatted Copy functions")
        check(
            web.configuration.defaultWebpagePreferences.allowsContentJavaScript == false && web.title == "long.md"
                && script(web, "document.documentElement.getAttribute('data-ran')") is NSNull
                && pageText(tab).contains("<script>document.documentElement"),
            "with sync on, page JavaScript is still off and the script and handler typed in the Markdown are text: title \(web.title ?? "nil")"
        )
        check(
            coordinator.pane.message == "1 external resource was blocked.",
            "the remote image is still blocked: \(coordinator.pane.message ?? "nil")")

        // An edit above what is being read.
        scrollPage(toBlock: code.block, fraction: 0.5, nudge: 0)
        wait("fixture: back in section 30") { (codeLine..<codeLine + 5).contains(editor.firstVisibleDocumentLine) }
        settle(0.2)
        let sourceTopBefore = editor.firstVisibleDocumentLine
        let topBefore = try requireValue(blockTop(web, "Section 31"), "the heading after the place being read")
        let offsetBefore = number(web, "window.scrollY") ?? 0
        counts = sync.checkRecord
        try replaceInPlace(
            "## Section 2\n", with: "Inserted paragraph one.\n\nInserted paragraph two.\n\n## Section 2\n", in: editor)
        check(
            editor.firstVisibleDocumentLine == sourceTopBefore + 4,
            "fixture: the source kept showing the same text, now four lines further down: \(editor.firstVisibleDocumentLine)"
        )
        waitCurrent(tab, "after an edit above")
        wait("the reader's place is restored") { abs((blockTop(web, "Section 31") ?? 1e9) - topBefore) < 2 }
        let offsetAfter = number(web, "window.scrollY") ?? 0
        check(
            pageText(tab).contains("Inserted paragraph two.")
                && abs((blockTop(web, "Section 31") ?? 1e9) - topBefore) < 2,
            "an edit above the visible area does not move what the reader is looking at: the next heading was at \(topBefore) and is at \(blockTop(web, "Section 31") ?? -1)"
        )
        check(
            offsetAfter > offsetBefore + 20,
            "by block, not by offset: the page is \(offsetAfter - offsetBefore) points further down than before the two paragraphs were added"
        )
        check(
            presenter.scrollMap?.count == map.count + 2 && presenter.followGeneration != generation
                && presenter.followGeneration != 0,
            "the new page has its own map and its own number, so a report from the page before it is dropped")
        settle(0.3)
        check(
            sync.checkRecord.sourceScrolls == counts.sourceScrolls
                && sync.checkRecord.previewScrolls == counts.previewScrolls,
            "restoring the place scrolled nothing through sync")
        // Typing where the caret is, in view: neither side moves.
        let sourceTop = editor.firstVisibleDocumentLine
        let typedTop = try requireValue(blockTop(web, "Section 31"), "heading before typing")
        try replace("code of section 31", with: "code of section 31, typed", in: editor)
        waitCurrent(tab, "after typing in view")
        wait("the typed text is shown") { pageText(tab).contains("code of section 31, typed") }
        settle(0.2)
        check(
            abs((blockTop(web, "Section 31") ?? 1e9) - typedTop) < 2 && editor.firstVisibleDocumentLine == sourceTop,
            "typing in view does not make the preview jump: \(typedTop) then \(blockTop(web, "Section 31") ?? -1); source at \(editor.firstVisibleDocumentLine) for \(sourceTop)"
        )
        check(tab.primaryEditor.executeCommand(undo), "fixture: Undo the typing")
        waitCurrent(tab, "after Undo of typing")

        // Preview alone: nothing is followed.
        func reports() -> Int {
            presenter.checkRecord.acceptedScrollReports + presenter.checkRecord.rejectedScrollReports
        }
        check(tab.setViewMode(.preview), "fixture: Preview alone")
        check(
            !sync.isWatching && presenter.followGeneration == 0,
            "in Preview alone no observer is held and the page reports nothing")
        counts = sync.checkRecord
        var reported = reports()
        _ = script(web, "window.scrollBy(0, 400); 0")
        editor.scrollTo(documentLine: 5, subline: 0)
        settle(0.4)
        check(
            sync.checkRecord == counts && reports() == reported && editor.firstVisibleDocumentLine == 5,
            "scrolling either side in Preview alone does no sync work")
        check(tab.setViewMode(.both), "fixture: Both again")
        check(sync.isWatching && presenter.followGeneration != 0, "Both follows again")

        // A hidden tab.
        let (other, otherTab) = try open("other.md", "# Other\n", in: folder)
        check(host.active === otherTab && !tab.isPresented, "fixture: the long document is hidden behind another tab")
        check(
            !sync.isWatching && presenter.followGeneration == 0,
            "a hidden tab holds no observer and its page reports nothing")
        counts = sync.checkRecord
        reported = reports()
        editor.scrollTo(documentLine: 40, subline: 0)
        _ = script(web, "window.scrollBy(0, 300); 0")
        settle(0.4)
        check(sync.checkRecord == counts && reports() == reported, "scrolling a hidden tab does no sync work")
        host.activate(tab)
        wait("shown again") { sync.isWatching }
        other.close()
        _ = otherTab
        editor.scrollTo(documentLine: try heading(60), subline: 0)
        wait("the preview follows again") { isVisible("Section 60") }
        check(isVisible("Section 60"), "shown again, the preview follows the source")

        // The switch.
        var value = app.settings.value
        value.syncPreviewScrolling = false
        try app.settings.save(value)
        counts = sync.checkRecord
        let line100 = try heading(100)
        editor.scrollTo(documentLine: line100, subline: 0)
        _ = script(web, "window.scrollTo(0, 0); 0")
        settle(0.4)
        check(
            sync.checkRecord == counts && editor.firstVisibleDocumentLine == line100
                && number(web, "window.scrollY") == 0,
            "with Sync scrolling in Both switched off, neither side follows the other")
        value.syncPreviewScrolling = nil
        try app.settings.save(value)
        editor.scrollTo(documentLine: try heading(70), subline: 0)
        wait("switched on again") { isVisible("Section 70") }
        check(isVisible("Section 70"), "switched on again, it follows at the next scroll with nothing else to do")

        // Source: everything is released.
        check(tab.setViewMode(.source), "fixture: Source")
        counts = sync.checkRecord
        check(tab.previewCoordinator == nil && !sync.isWatching, "in Source the preview and its sync are gone")
        editor.scrollTo(documentLine: 10, subline: 0)
        settle(0.2)
        check(sync.checkRecord == counts, "scrolling the source in Source does no sync work")
        settle(0.3)
        check(listener.connections == 1, "scroll sync made no network connection")
        document.close()
    }

    /// An HTML page is not followed, and with sync on in Both nothing of the page runs: not a
    /// script, not a scroll listener it registers, not an inline handler.
    private static func scrollSyncScripts(root: URL, listener: LoopbackListener) throws {
        let base = listener.base
        let paragraphs = (1...300).map {
            "<p onmouseover=\"document.title = 'Mouseover ran'\">Paragraph \($0)</p>"
        }.joined(separator: "\n")
        let html = """
            <!DOCTYPE html>
            <html>
            <head>
            <title>Sync fixture</title>
            <script>
            document.documentElement.setAttribute("data-ran", "inline");
            window.addEventListener("scroll", function () { document.title = "Scroll listener ran"; });
            new Image().src = "\(base)/script-beacon.png";
            </script>
            <script src="\(base)/remote-sync.js"></script>
            </head>
            <body onscroll="document.title = 'Onscroll ran'" onload="document.title = 'Onload ran'">
            <img src="\(base)/sync-html.png" onerror="document.title = 'Onerror ran'">
            \(paragraphs)
            </body>
            </html>

            """
        let (document, tab) = try open("scripts.html", html, in: root.appendingPathComponent("sync-html"))
        check(tab.setViewMode(.both), "fixture: the HTML document shows Both")
        waitCurrent(tab, "HTML in Both")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
        let presenter = try requireValue(coordinator.pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        check(
            EditorServices.current?.settings?.value.syncsPreviewScrolling == true && tab.viewMode == .both,
            "fixture: sync is on and the tab shows Both")
        check(
            presenter.scrollMap == nil && presenter.followGeneration == 0 && !coordinator.scrollSync.isWatching,
            "an HTML page has no map and is not followed")
        tab.primaryEditor.scrollTo(documentLine: 150, subline: 0)
        _ = script(web, "window.scrollTo(0, 2000); 0")
        _ = script(
            web, "window.dispatchEvent(new Event('scroll')); document.body.dispatchEvent(new Event('scroll')); 0")
        settle(0.5)
        check(
            web.title == "Sync fixture" && script(web, "document.documentElement.getAttribute('data-ran')") is NSNull,
            "scrolling ran no script, scroll listener or inline handler of the page: title \(web.title ?? "nil")")
        check(
            tab.primaryEditor.firstVisibleDocumentLine == 150 && number(web, "window.scrollY") == 2000
                && presenter.checkRecord.acceptedScrollReports == 0 && presenter.checkRecord.rejectedScrollReports == 0
                && presenter.checkRecord.scrollCommands == 0,
            "neither side of an HTML document moved the other, and the page reported nothing")
        check(
            web.configuration.defaultWebpagePreferences.allowsContentJavaScript == false
                && PreviewSchemeHandler.responseHeaders(mimeType: "text/html", length: 0)["Content-Security-Policy"]
                    == StaticHTMLPolicy.contentSecurityPolicy()
                && StaticHTMLPolicy.contentSecurityPolicy().contains("script-src 'none'"),
            "page JavaScript is off and the response header still carries the same policy")
        check(listener.connections == 1, "the page with scripts made no network connection with sync on")
        check(
            !PreviewWebPresenter.syncScript.contains("smooth") && PreviewWebPresenter.syncScript.contains("'instant'")
                && !PreviewWebPresenter.syncScript.contains("fetch")
                && !PreviewWebPresenter.syncScript.contains("XMLHttp")
                && !PreviewWebPresenter.syncScript.contains("innerHTML"),
            "the sync script scrolls at once, never animated, and neither loads nor writes anything")
        document.close()
    }

    /// Delimited text (a row for the line it starts on, also from a line inside a quoted value)
    /// and JSON (the row of the value that starts on or before the line).
    private static func scrollSyncRows(root: URL) throws {
        let folder = root.appendingPathComponent("sync-rows")
        func top(_ table: NSTableView) -> Int {
            guard let clip = table.enclosingScrollView?.contentView else { return -1 }
            return table.row(at: NSPoint(x: 1, y: clip.bounds.minY + clip.contentInsets.top + 1))
        }
        func scroll(_ table: NSTableView, toRow row: Int) throws {
            let scrollView = try requireValue(table.enclosingScrollView, "scroll view")
            let clip = scrollView.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: table.rect(ofRow: row).minY - clip.contentInsets.top))
            scrollView.reflectScrolledClipView(clip)
        }

        // Row 10, 20, ... hold a value with a line break inside its quotation marks.
        let csv =
            (1...400).map { row in
                row % 10 == 0 ? "\"first \(row)\nsecond line\",b\(row),c\(row)" : "a\(row),b\(row),c\(row)"
            }.joined(separator: "\n") + "\n"
        let (csvDocument, csvTab) = try open("rows.csv", csv, in: folder)
        check(csvTab.setViewMode(.both), "fixture: the CSV document shows Both")
        waitCurrent(csvTab, "CSV in Both")
        let csvSync = try requireValue(csvTab.previewCoordinator?.scrollSync, "sync")
        let tablePresenter = try requireValue(csvTab.previewCoordinator?.pane.tablePresenter, "table presenter")
        let table = try requireValue(tablePresenter.table, "table")
        let tableView = tablePresenter.tableView
        check(
            table.rowCount == 400 && table.rowLines[10] == 12 && table.rowLines[399] == 400 + 39,
            "fixture: 400 rows over 440 lines; a quoted line break makes a row two lines: \(table.rowLines[10])")
        check(csvSync.isWatching, "a CSV document in Both is followed")
        let csvEditor = csvTab.primaryEditor
        csvEditor.scrollTo(documentLine: table.rowLines[300] - 1, subline: 0)
        wait("the table follows the source") { top(tableView) == 300 }
        check(top(tableView) == 300, "scrolling the source to a row's line puts that row at the top: \(top(tableView))")
        // Row 209 (the 210th) starts on a line and continues on the next; the next line is still that row.
        check(table.rowLines[210] - table.rowLines[209] == 2, "fixture: row 209 is two lines")
        csvEditor.scrollTo(documentLine: table.rowLines[209], subline: 0)
        wait("the table follows into a quoted value") { top(tableView) == 209 }
        check(
            top(tableView) == 209,
            "a line inside a quoted value belongs to the row that value is in: \(top(tableView))")
        var counts = csvSync.checkRecord
        settle(0.3)
        check(
            csvEditor.firstVisibleDocumentLine == table.rowLines[209] && csvSync.checkRecord == counts,
            "the table's own scroll is not answered")
        try scroll(tableView, toRow: 120)
        wait("the source follows the table") { csvEditor.firstVisibleDocumentLine == table.rowLines[120] - 1 }
        check(
            csvEditor.firstVisibleDocumentLine == table.rowLines[120] - 1,
            "scrolling the table to a row scrolls the source to the line it starts on: \(csvEditor.firstVisibleDocumentLine) for \(table.rowLines[120] - 1)"
        )
        counts = csvSync.checkRecord
        settle(0.3)
        check(top(tableView) == 120 && csvSync.checkRecord == counts, "the source's own scroll is not answered")
        check(csvTab.setViewMode(.preview), "fixture: Preview alone")
        check(!csvSync.isWatching, "a table in Preview alone is not followed")
        try scroll(tableView, toRow: 30)
        settle(0.3)
        check(
            csvSync.checkRecord == counts && csvEditor.firstVisibleDocumentLine == table.rowLines[120] - 1,
            "and scrolling it does no sync work")
        csvDocument.close()

        // 300 objects of four lines each; the object with id N starts on zero-based line 4N - 3.
        let objects = (1...300).map { "  {\n    \"id\": \($0),\n    \"tags\": [\"a\", \"b\"]\n  }" }
        let json = "[\n" + objects.joined(separator: ",\n") + "\n]\n"
        let (jsonDocument, jsonTab) = try open("rows.json", json, in: folder)
        check(jsonTab.setViewMode(.both), "fixture: the JSON document shows Both")
        waitCurrent(jsonTab, "JSON in Both")
        let jsonSync = try requireValue(jsonTab.previewCoordinator?.scrollSync, "sync")
        let outlinePresenter = try requireValue(jsonTab.previewCoordinator?.pane.outlinePresenter, "outline presenter")
        let outline = outlinePresenter.outlineView
        check(outline.numberOfRows == 301 && jsonSync.isWatching, "fixture: Document and 300 closed rows, followed")
        let jsonEditor = jsonTab.primaryEditor
        // The "tags" line of the object with id 200: its row is closed, so the object's row leads.
        jsonEditor.scrollTo(documentLine: 4 * 200 - 3 + 2, subline: 0)
        wait("the tree follows the source") { top(outline) == 200 }
        check(
            top(outline) == 200 && outlinePresenter.sourceLine(ofRow: 200) == 4 * 200 - 3,
            "scrolling the source into a value puts the row of the value that holds it at the top: \(top(outline))")
        try scroll(outline, toRow: 120)
        wait("the source follows the tree") { jsonEditor.firstVisibleDocumentLine == 4 * 120 - 3 }
        check(
            jsonEditor.firstVisibleDocumentLine == 4 * 120 - 3,
            "scrolling the tree to a row scrolls the source to the line its value starts on: \(jsonEditor.firstVisibleDocumentLine)"
        )
        counts = jsonSync.checkRecord
        settle(0.3)
        check(top(outline) == 120 && jsonSync.checkRecord == counts, "neither scroll is answered")

        // A new parse keeps the tree's offset in points. Three values added on the first line
        // move no source line, so nothing scrolls the source, but every row moves down three.
        func shownAtTop() -> Int { outlinePresenter.sourceLine(ofRow: top(outline)) ?? -1 }
        let lineAtTop = shownAtTop()
        try replaceInPlace("[\n", with: "[ 0, 0, 0,\n", in: jsonEditor)
        waitCurrent(jsonTab, "JSON after values were added above")
        wait("the tree shows the same value at its top") { top(outline) == 123 }
        check(
            outline.numberOfRows == 304 && top(outline) == 123 && shownAtTop() == lineAtTop
                && lineAtTop == 4 * 120 - 3 && jsonEditor.firstVisibleDocumentLine == 4 * 120 - 3,
            "with sync on, rows added above without moving a line do not slide the tree: row \(top(outline)) of \(outline.numberOfRows), value from line \(shownAtTop()) as before (\(lineAtTop))"
        )
        jsonDocument.close()

        // The same for the table when rows are added above: the lines move, the source keeps
        // showing the same text, and the table keeps showing the same row.
        let (againDocument, againTab) = try open("again.csv", csv, in: folder)
        check(againTab.setViewMode(.both), "fixture: a CSV document shows Both")
        waitCurrent(againTab, "CSV again")
        let againPresenter = try requireValue(againTab.previewCoordinator?.pane.tablePresenter, "table presenter")
        let againView = againPresenter.tableView
        againTab.primaryEditor.scrollTo(documentLine: table.rowLines[150] - 1, subline: 0)
        wait("fixture: the table follows") { top(againView) == 150 }
        let cellBefore = againPresenter.displayText(row: top(againView), column: 1)
        try replaceInPlace("a1,b1,c1\n", with: "a1,b1,c1\nnew1,x,y\nnew2,x,y\n", in: againTab.primaryEditor)
        waitCurrent(againTab, "CSV after rows were added above")
        wait("the table shows the same row at its top") { top(againView) == 152 }
        check(
            cellBefore == "b151" && top(againView) == 152
                && againPresenter.displayText(row: top(againView), column: 1) == cellBefore,
            "with sync on, rows added above do not slide the table: row \(top(againView)) shows \(againPresenter.displayText(row: top(againView), column: 1))"
        )
        againDocument.close()
    }

    /// A document that Settings opens in Both is followed exactly as one switched by hand: the
    /// rule goes through `setViewMode`, which makes the same coordinator.
    private static func scrollSyncOpenIn(root: URL, app: AppDelegate) throws {
        let folder = root.appendingPathComponent("sync-open-in")
        let text = (1...200).map { "## Heading \($0)\n\nParagraph \($0).\n" }.joined(separator: "\n")
        let url = try write(text, "opened.md", in: folder)
        var value = app.settings.value
        value.setPreviewOpenMode(.both, for: .markdown)
        try app.settings.save(value)
        defer {
            var restored = app.settings.value
            restored.setPreviewOpenMode(.source, for: .markdown)
            _ = try? app.settings.save(restored)
        }
        let document = try DocumentFactory.openCaptured(
            WorkspaceStore.captureRegularFile(url, maximumBytes: Int.max), from: url)
        let tab = try requireValue(document.presentation, "fixture: tab for opened.md")
        check(tab.viewMode == .both, "fixture: Settings opened the Markdown document in Both")
        waitCurrent(tab, "opened in Both")
        let coordinator = try requireValue(tab.previewCoordinator, "coordinator")
        let presenter = try requireValue(coordinator.pane.webPresenter, "web presenter")
        let web = try requireValue(presenter.webView, "web view")
        wait("armed") { coordinator.scrollSync.isWatching && presenter.followGeneration != 0 }
        check(
            coordinator.scrollSync.isWatching && presenter.followGeneration != 0 && presenter.scrollMap?.count == 400,
            "a tab opened in Both by Settings holds the observers and its page is armed, with no mode chosen by hand")
        let height = number(web, "window.innerHeight") ?? 0
        tab.primaryEditor.scrollTo(documentLine: 4 * 119, subline: 0)
        wait("the preview follows the source") { (blockTop(web, "Heading 120") ?? -9) >= -1 }
        check(
            (blockTop(web, "Heading 120").map { $0 >= -1 && $0 < height }) == true,
            "and scrolling its source brings the matching heading into the preview")
        _ = script(
            web,
            "window.scrollTo(0, document.body.children[100].getBoundingClientRect().top + window.scrollY + 1); 0")
        wait("the source follows the preview") { tab.primaryEditor.firstVisibleDocumentLine == 4 * 50 }
        check(
            tab.primaryEditor.firstVisibleDocumentLine == 4 * 50,
            "and scrolling its preview scrolls the source: \(tab.primaryEditor.firstVisibleDocumentLine)")
        document.close()
    }

    // MARK: Fail closed

    private static func failClosed(root: URL) throws {
        let rules = PreviewContentRules.shared
        guard case .ready(let compiled) = rules.state else {
            Checks.fail("the rule list was compiled by the earlier checks", file: #filePath, line: #line)
            return
        }
        check(
            PreviewContentRules.source.contains("\"url-filter\": \".*\"")
                && PreviewContentRules.source.contains("block")
                && PreviewContentRules.source.contains("^texttank-preview:"),
            "the rule list blocks every load and exempts only the preview scheme")
        defer { rules.replaceStateForChecks(.ready(compiled)) }
        check(
            PreviewMessages.unavailable.contains("Nothing was loaded.")
                && PreviewMessages.unavailable.hasSuffix("Quit TextTank and open it again to try once more."),
            "DS-81 the sentence for rules that could not be prepared says what to do next")
        for (state, sentence) in [
            (PreviewContentRules.State.failed, PreviewMessages.unavailable),
            (PreviewContentRules.State.compiling, PreviewMessages.notReady)
        ] {
            rules.replaceStateForChecks(state)
            let announcedBefore = NativeFixtureEnvironment.announcements.filter { $0 == sentence }.count
            let (document, tab) = try open(
                "closed-\(sentence.count).md", "# Must not load\n", in: root.appendingPathComponent("closed"))
            tab.setViewMode(.both)
            wait("render handed to the presenter") {
                tab.previewCoordinator?.isIdle == true && tab.previewCoordinator?.isCurrent == true
            }
            settle(0.3)
            let pane = try requireValue(tab.previewCoordinator?.pane, "pane")
            check(
                pane.webPresenter?.webView == nil && pane.webPresenter?.handler.checkRecord.pageServeCount == 0
                    && pane.explanation == sentence,
                "without the rule list no web view is made and nothing is loaded: \(pane.explanation ?? "nil")")
            check(
                NativeFixtureEnvironment.announcements.filter { $0 == sentence }.count == announcedBefore + 1,
                "DS-72 the sentence shown in place of the page is announced, once")
            if case .compiling = state {
                rules.replaceStateForChecks(.ready(compiled))
                wait("page loads once the rules are ready") {
                    pane.webPresenter?.isSettled == true && pane.webPresenter?.webView != nil
                }
                check(
                    pageText(tab).contains("Must not load") && pane.explanation == nil,
                    "the page that waited is shown once the rule list is ready")
            }
            document.close()
        }
    }
}
