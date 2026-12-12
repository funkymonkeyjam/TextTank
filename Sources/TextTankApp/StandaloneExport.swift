// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore
import UniformTypeIdentifiers

/// DS-42, DS-52, DS-97. Choose resources before loading their bytes. Review the exact
/// self-contained page, then publish that immutable result to a new file only.
@MainActor final class StandaloneExport: NSObject, NSOpenSavePanelDelegate {
    typealias Destination = @MainActor (@escaping @MainActor (URL?) -> Void) -> Void
    private weak var tab: EditorWindowController?
    private weak var document: TextDocument?
    private weak var window: NSWindow?
    private let revision: UInt
    private let epoch: UInt
    private let location: URL?
    private let edited: Bool
    private let choose: Destination?

    init(tab: EditorWindowController, document: TextDocument, choose: Destination?) {
        self.tab = tab
        self.document = document
        self.window = tab.hostWindow
        revision = document.editor.revision
        epoch = document.loadEpoch
        location = document.fileURL
        edited = document.isDocumentEdited
        self.choose = choose
        super.init()
    }

    private var current: Bool {
        guard let tab, let document, let window else { return false }
        return tab.standaloneExport === self && tab.isActiveTab && tab.isPresented && !tab.isRetired
            && tab.hostWindow === window && tab.document === document && document.isOpen && !document.isHeldForQuit
            && document.editor.revision == revision && document.loadEpoch == epoch && document.fileURL == location
            && document.isDocumentEdited == edited && tab.currentMarkdownPage && !CompareCommandScope.blocksWorkspace
    }

    private func finish(_ message: String? = nil) {
        guard let tab, tab.standaloneExport === self else { return }
        tab.standaloneExport = nil
        if let message { tab.showTransientStatus(message) }
    }

    private func stale() {
        finish(Strings.text("portable.stale", "The document or an image changed. Review the page again."))
    }

    private func perform<T: Sendable>(
        _ title: String, work: @escaping @Sendable () throws -> T,
        complete: @escaping (T) throws -> Void
    ) {
        guard let document, current else { return stale() }
        let worker = Task.detached(priority: .userInitiated, operation: work)
        let status = StatusOperationCenter.shared.begin(
            title, in: document.editor,
            cancelLabel: Strings.text("portable.cancel", "Cancel HTML export")
        ) { worker.cancel() }
        Task {
            let result = await worker.result
            StatusOperationCenter.shared.end(status)
            guard !worker.isCancelled else { return finish() }
            guard current, window?.attachedSheet == nil else { return stale() }
            do {
                try complete(result.get())
            } catch is CancellationError { finish() } catch StandaloneHTML.Failure.changed {
                stale()
            } catch StandaloneHTML.Failure.limit {
                finish(
                    Strings.text(
                        "portable.limit", "The page exceeds the export limit. Try a shorter document or fewer images."))
            } catch StandaloneHTML.Failure.asset {
                finish(
                    Strings.text("portable.asset", "Couldn’t read a selected image. Check the file or leave it out."))
            } catch StandaloneHTML.Failure.invalid {
                finish(Strings.text("portable.invalid", "Couldn’t prepare this Markdown page for offline reading."))
            } catch {
                finish(
                    Strings.text(
                        "portable.writeError", "Couldn’t create the page. Choose a new name in a writable folder."))
            }
        }
    }

    func begin() {
        guard let data = document?.editor.checkedUTF8Data else { return stale() }
        perform(
            Strings.text("portable.reading", "Checking page resources"),
            work: { [location] in
                try StandaloneHTML.prepare(source: data, documentURL: location)
            }
        ) { [self] plan in
            selectResources(plan)
        }
    }

    private func selectResources(_ plan: StandaloneHTML) {
        guard let window, let tab, let document else { return finish() }
        let style = PreviewCoordinator.stylesheet
        let choices = HTMLChoices(assets: plan.assets, stylesheet: style, removedLinks: plan.removedLinks)
        let review = OutputReview(
            title: Strings.text("portable.options", "Choose Page Contents"),
            detail: tab.renderedSummary(document) + " "
                + Strings.text(
                    "portable.info",
                    "Include only images you want to share. Links become text. No external resources load."),
            action: Strings.text("portable.review", "Review Page…"), content: choices.scroll,
            controls: choices.controls)
        review.present(in: window) { [self] confirmed in
            guard confirmed else { return finish() }
            let selected = choices.selection
            let css = choices.styled.state == .on ? style : ""
            perform(
                Strings.text("portable.preparing", "Preparing offline page"),
                work: {
                    try plan.render(including: selected, stylesheet: css)
                }
            ) { [self] page in
                self.review(page, choices: choices)
            }
        }
    }

    private func review(_ page: StandaloneHTML.Page, choices: HTMLChoices) {
        guard let window else { return finish() }
        let inventory = choices.inventory(bytes: page.imageBytes, styles: page.stylesheetBytes)
        let summary = String(
            format: Strings.text(
                "portable.summary", "One HTML file, %@. Only the listed contents will be saved."),
            HTMLChoices.size(page.html.count))
        let result = OutputReview(
            title: Strings.text("portable.page", "Review Offline Page"), detail: summary,
            action: Strings.text("portable.save", "Save As…"), html: page.html, inventory: inventory)
        result.present(in: window) { [self] accepted in
            guard accepted else { return finish() }
            guard current else { return stale() }
            let destination: Destination = choose ?? requestURL
            destination { [self] url in
                save(page, to: url)
            }
        }
    }

    private func save(_ page: StandaloneHTML.Page, to url: URL?) {
        guard let url else { return finish() }
        guard current else { return stale() }
        do {
            let directory = try PrivateFileStore.captureMissingOutputDirectory(for: url)
            perform(
                Strings.text("portable.saving", "Saving HTML"),
                work: {
                    let output = try PrivateFileStore.prepareOutput(
                        page.html, to: url, expectedTarget: .missing,
                        expectedDirectory: directory, isCancelled: { Task.isCancelled })
                    try page.revalidate()
                    return output
                }
            ) { [self] output in
                try output.commit(requireMissing: true)
                finish(Strings.text("portable.saved", "Saved the offline HTML page."))
            }
        } catch {
            finish(
                Strings.text(
                    "portable.new",
                    "Choose a new filename in a writable folder. Existing files are kept."))
        }
    }

    private func requestURL(_ completion: @escaping @MainActor (URL?) -> Void) {
        guard let window else { return finish() }
        let panel = NSSavePanel()
        panel.delegate = self
        panel.allowedContentTypes = [.html]
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = (location?.deletingPathExtension().lastPathComponent ?? "Page") + ".html"
        panel.message = Strings.text(
            "portable.new", "Choose a new filename in a writable folder. Existing files are kept.")
        panel.beginSheetModal(for: window) { [weak panel] result in completion(result == .OK ? panel?.url : nil) }
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let panel = sender as? NSSavePanel, let directory = panel.directoryURL else { return filename }
        let name = filename.lowercased().hasSuffix(".html") ? filename : filename + ".html"
        var info = stat()
        guard [filename, name].contains(where: { lstat(directory.appendingPathComponent($0).path, &info) == 0 }) else {
            return filename
        }
        panel.message = Strings.text("portable.collision", "That name is in use. Choose a new filename.")
        Announce.say(panel.message, from: panel)
        return nil
    }
}

private final class ResourceListView: NSView { override var isFlipped: Bool { true } }

@MainActor private final class HTMLChoices {
    let scroll = NSScrollView()
    let styled: NSButton
    private var images: [NSButton] = []
    private var labels: [(id: Int, title: String)] = []
    private let links: String
    var controls: [NSView] { [styled] + images.filter { $0.isEnabled } }
    var selection: Set<Int> { Set(images.filter { $0.state == .on && $0.isEnabled }.map(\.tag)) }

    static func size(_ count: Int) -> String {
        if count == 1 { return Strings.text("portable.byte", "1 byte") }
        return String(format: Strings.text("portable.bytes", "%@ bytes"), count.formatted())
    }

    init(assets: [StandaloneHTML.Asset], stylesheet: String, removedLinks: Int) {
        let style = String(
            format: Strings.text("portable.style", "Use TextTank styles (%@)"), Self.size(stylesheet.utf8.count))
        styled = NSButton(checkboxWithTitle: style, target: nil, action: nil)
        styled.identifier = NSUserInterfaceItemIdentifier("portable.style")
        styled.setAccessibilityLabel(style)
        styled.state = stylesheet.isEmpty ? .off : .on
        styled.isEnabled = !stylesheet.isEmpty
        links = String(format: Strings.text("portable.links", "Link destinations omitted: %ld"), removedLinks)
        let stack = NSStackView(views: [styled, NSTextField(labelWithString: links)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        if assets.isEmpty {
            stack.addArrangedSubview(
                NSTextField(labelWithString: Strings.text("portable.none", "No images in this page.")))
        }
        for asset in assets {
            let name =
                asset.name.isEmpty
                ? String(format: Strings.text("portable.image", "Image %ld"), asset.id + 1) : asset.name
            let detail: String
            switch asset.omission {
            case .unsafe: detail = Strings.text("portable.unsafe", "External or unsafe location")
            case .untitled: detail = Strings.text("portable.unsaved", "No document folder")
            case .unsupported: detail = Strings.text("portable.unsupported", "Only PNG and JPEG are supported")
            case .unavailable: detail = Strings.text("portable.unavailable", "Unavailable locally")
            case .tooLarge: detail = Strings.text("portable.large", "Too large")
            case nil:
                detail = String(format: Strings.text("portable.original", "Original file %@"), Self.size(asset.bytes))
            }
            let label = String(
                format: Strings.text("portable.row", "%@ — %@ · Uses: %ld"), name, detail, asset.occurrences)
            labels.append((asset.id, label))
            let identifier = NSUserInterfaceItemIdentifier("portable.image.\(asset.id)")
            if asset.omission != nil {
                // Reasons are content. Keep them legible at full contrast, outside the Tab loop.
                let text = String(format: Strings.text("portable.excluded", "Omitted · %@"), label)
                let reason = NSTextField(wrappingLabelWithString: text)
                reason.identifier = identifier
                reason.setAccessibilityLabel(text)
                reason.textColor = .labelColor
                stack.addArrangedSubview(reason)
                reason.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                continue
            }
            let button = NSButton(checkboxWithTitle: label, target: nil, action: nil)
            button.tag = asset.id
            button.identifier = identifier
            button.setAccessibilityLabel(label)
            button.toolTip = label
            button.cell?.wraps = true
            images.append(button)
            stack.addArrangedSubview(button)
        }
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let body = ResourceListView()
        scroll.documentView = body
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            body.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            body.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: body.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12)
        ])
        for button in images { button.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }

    func inventory(bytes: [Int: Int], styles: Int) -> String {
        var lines = [String(format: Strings.text("portable.css", "Embedded styles: %@"), Self.size(styles)), links]
        for image in labels {
            if let length = bytes[image.id] {
                lines.append(
                    String(
                        format: Strings.text("portable.included", "Included (PNG %@ per use) · %@"), Self.size(length),
                        image.title))
            } else {
                lines.append(String(format: Strings.text("portable.excluded", "Omitted · %@"), image.title))
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension EditorWindowController {
    var canExportStandaloneHTML: Bool {
        guard let source = document as? TextDocument else { return false }
        return standaloneExport == nil && currentMarkdownPage && canShareDocument
            && source.editor.byteLength <= StandaloneHTML.maximumSourceBytes && hostWindow?.attachedSheet == nil
    }

    @objc func exportStandaloneHTML(_ sender: Any?) { beginStandaloneExport() }

    func beginStandaloneExport(choose: StandaloneExport.Destination? = nil) {
        guard canExportStandaloneHTML, let source = document as? TextDocument else { return }
        standaloneExport = StandaloneExport(tab: self, document: source, choose: choose)
        standaloneExport?.begin()
    }
}
