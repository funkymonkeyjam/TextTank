// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

extension CompareController {
    var canCopyComparisonLink: Bool {
        guard comparisonLinkSheet == nil, window?.attachedSheet == nil, summarySheet == nil, readyForMerge,
            !merge.isBusy, merge.sheet == nil, merge.rawComparison,
            projection?.changes.completeness == .complete,
            let original, let modified, let a = ComparisonLink.Input(original), let b = ComparisonLink.Input(modified)
        else { return false }
        return ComparisonLink.distinct(a.identity, b.identity) && !a.path.utf8.elementsEqual(b.path.utf8)
    }

    func showComparisonLink() {
        guard canCopyComparisonLink, let window, let original, let modified,
            let a = ComparisonLink.Input(original), let b = ComparisonLink.Input(modified)
        else { return }
        let sheet = ComparisonLinkSheet(.copy(self, comparisonStamp, a, b, comparisonLinkView))
        comparisonLinkSheet = sheet
        sheet.show(parent: window)
    }
}

extension ComparisonLink {
    @MainActor func review(in app: AppDelegate) throws {
        guard NSApp.modalWindow == nil, NSApp.keyWindow?.attachedSheet == nil,
            NSApp.keyWindow?.sheetParent == nil, ComparisonLinkSheet.incoming == nil,
            EditorServices.current?.reviewingTermination() != true, !TextDocument.quitIsCertain
        else { throw FormFailure.busy }
        let review = ComparisonLinkSheet(.incoming(app.compare, self))
        ComparisonLinkSheet.incoming = review
        review.show(parent: nil)
    }
}

/// DS-20–24, 41–45, 51–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101, 107.
/// Incoming links may arrive without a workspace. Use a separate review window
/// and require both a file check and explicit acceptance of the checked versions.
@MainActor final class ComparisonLinkSheet {
    enum Mode {
        case copy(CompareController, UUID, ComparisonLink.Input, ComparisonLink.Input, ComparisonLink.View)
        case incoming(CompareService, ComparisonLink)
    }
    static weak var incoming: ComparisonLinkSheet?
    private let mode: Mode
    let form: FormPanel
    private weak var cancelButton: NSButton?
    private let status = AnnouncingLabel(wrappingLabelWithString: "")
    private var work: Task<Void, Never>?
    private var checked: ComparisonLink.Versions?

    init(_ mode: Mode) {
        self.mode = mode
        let title: String
        switch mode {
        case .copy: title = Strings.text("comparisonLink.copyTitle", "Copy Comparison Link")
        case .incoming: title = Strings.text("comparisonLink.openTitle", "Review Comparison Link")
        }
        form = FormPanel(title: title, identifier: "comparisonLink.review", size: NSSize(width: 670, height: 500))
    }

    private func path(_ name: String, _ path: String, _ encoding: FileEncoding) -> NSTextView {
        let caption = String(format: Strings.text("comparisonLink.side", "%@ · %@"), name, encoding.displayName)
        form.add(NSTextField(labelWithString: caption))
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        text.writingToolsBehavior = .none
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textContainerInset = NSSize(width: 6, height: 5)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel(caption)
        text.string = path
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        form.add(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
        return text
    }

    func show(parent: NSWindow?) {
        form.retainPresentationOwner(self)
        form.window.contentMinSize = NSSize(width: 570, height: 460)
        form.window.listedInWindowMenu = parent == nil
        let left: String, right: String, a: FileEncoding, b: FileEncoding, view: ComparisonLink.View
        let action: String
        switch mode {
        case .copy(_, _, let original, let modified, let settings):
            (left, right, a, b, view) = (
                original.path, modified.path, original.format.encoding, modified.format.encoding, settings
            )
            form.note(
                Strings.text(
                    "comparisonLink.disclosure",
                    "The link reveals both full paths, version fingerprints and view settings. Other apps on this Mac can read the clipboard. The link includes no file text or access permissions."
                ))
            action = Strings.text("comparisonLink.copy", "Copy Link")
        case .incoming(_, let link):
            (left, right, a, b, view) = (
                link.original.path, link.modified.path, link.original.encoding, link.modified.encoding, link.view
            )
            form.note(
                Strings.text(
                    "comparisonLink.warning",
                    "Check both paths before reading. Only continue if you trust them. TextTank compares saved files, including any replacements, without opening editable tabs."
                ))
            action = Strings.text("comparisonLink.check", "Check Files")
        }
        let first = path(Strings.text("comparisonLink.original", "Original"), left, a)
        first.identifier = .init("comparisonLink.original")
        let second = path(Strings.text("comparisonLink.modified", "Modified"), right, b)
        second.identifier = .init("comparisonLink.modified")
        if let firstScroll = first.enclosingScrollView, let secondScroll = second.enclosingScrollView {
            secondScroll.heightAnchor.constraint(equalTo: firstScroll.heightAnchor).isActive = true
        }
        let options = [
            view.unified ? CompareCommand.unified.title : CompareCommand.sideBySide.title,
            view.linked ? CompareCommand.linked.title : nil, view.collapsed ? CompareCommand.collapse.title : nil,
            view.whitespace ? CompareCommand.whitespace.title : nil, view.wrapped ? CompareCommand.wrap.title : nil
        ].compactMap { $0 }.joined(separator: " · ")
        form.note(options)
        status.identifier = .init("comparisonLink.status")
        status.setAccessibilityLabel(Strings.text("comparisonLink.status", "Comparison link status"))
        status.stringValue = Strings.text(
            "comparisonLink.info", "Links reopen read-only comparisons. They can’t apply changes.")
        form.add(status)
        let run = form.button(action, identifier: "comparisonLink.run") { [weak self] in self?.start() }
        var order: [NSView] = [first, second, run]
        if case .incoming = mode {
            let open = form.button(
                Strings.text("comparisonLink.open", "Compare Files"), identifier: "comparisonLink.open"
            ) {
                [weak self] in self?.start(open: true)
            }
            open.isEnabled = false
            order.append(open)
        }
        let cancel = form.button(
            Strings.text("comparisonLink.cancel", "Cancel"), identifier: "comparisonLink.cancel", cancel: true
        ) {
            [weak self] in self?.close()
        }
        cancelButton = cancel
        form.cycleTab(through: order + [cancel])
        form.window.initialFirstResponder = first
        form.onClose = { [weak self] in
            guard let self else { return }
            self.work?.cancel()
            switch self.mode {
            case .copy(let owner, _, _, _, _): owner.comparisonLinkSheet = nil
            case .incoming: if Self.incoming === self { Self.incoming = nil }
            }
        }
        form.show(parent: parent)
    }

    func close() { form.close() }

    private var active: Bool {
        form.acceptsActions && form.window.isVisible && !Task.isCancelled
            && !TextDocument.quitIsCertain && EditorServices.current?.reviewingTermination() != true
    }

    private func start(open: Bool = false) {
        guard active, work == nil, !open || checked != nil else { return }
        if form.window.firstResponder is NSButton, let cancelButton {
            form.window.makeFirstResponder(cancelButton)
        }
        form.setActionEnabled("comparisonLink.run", false)
        form.setActionEnabled("comparisonLink.open", false)
        status.stringValue = Strings.text("comparisonLink.checking", "Checking both saved files…")
        work = Task { @MainActor in
            defer {
                self.work = nil
                form.setActionEnabled("comparisonLink.run", true)
                form.setActionEnabled("comparisonLink.open", checked != nil)
            }
            do {
                switch mode {
                case .copy(let owner, let stamp, let a, let b, let view):
                    @MainActor func valid() -> Bool {
                        active && owner.comparisonLinkSheet === self && owner.readyForMerge
                            && owner.comparisonStamp == stamp && owner.comparisonLinkView == view
                            && a.matches(owner.original) && b.matches(owner.modified)
                    }
                    guard valid() else { throw ReviewRejection.bytesChanged }
                    let link = try await ComparisonLink.make(a, b, view: view)
                    guard valid() else { throw ReviewRejection.bytesChanged }
                    let item = NSPasteboardItem()
                    guard item.setString(link.string, forType: .string), item.setString(link.string, forType: .URL),
                        let board = RuntimeEnvironment.current.generalPasteboard()
                    else { throw CompareOpenFailure.clipboard }
                    board.prepareForNewContents(with: .currentHostOnly)
                    guard board.writeObjects([item]) else { throw CompareOpenFailure.clipboard }
                    close()
                    owner.showStatus(
                        Strings.text("comparisonLink.copied", "Copied a link with both full file paths for this Mac."))
                case .incoming(let service, let link):
                    if open, let checked {
                        _ = try await link.open(in: service, confirmed: checked) { self.active }
                        close()
                    } else {
                        let result = try await link.checkedVersions()
                        guard active else { return }
                        checked = result
                        let originalChanged = result.original != link.original.version
                        let modifiedChanged = result.modified != link.modified.version
                        switch (originalChanged, modifiedChanged) {
                        case (true, true):
                            status.stringValue = Strings.text(
                                "comparisonLink.both", "Both versions changed. Compare the current files?")
                        case (true, false):
                            status.stringValue = Strings.text(
                                "comparisonLink.left",
                                "Original changed. Modified matches the link. Compare the current files?")
                        case (false, true):
                            status.stringValue = Strings.text(
                                "comparisonLink.right",
                                "Modified changed. Original matches the link. Compare the current files?")
                        case (false, false):
                            status.stringValue = Strings.text(
                                "comparisonLink.match",
                                "Both versions match the link. Choose Compare Files to continue.")
                        }
                    }
                }
            } catch {
                guard active else { return }
                checked = nil
                switch error {
                case CompareOpenFailure.clipboard:
                    status.stringValue = Strings.text("comparisonLink.clipboard", "Couldn’t copy the link. Try again.")
                case CompareOpenFailure.limit:
                    status.stringValue = CompareService.message(error)
                default:
                    status.stringValue = Strings.text(
                        "comparisonLink.failure",
                        "Check for changes and choose two different, readable local text files without aliases. Try again."
                    )
                }
            }
        }
    }
}
