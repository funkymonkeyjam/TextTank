// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

extension EditorWindowController {
    var canScanPage: Bool {
        screenshotSourceAvailable && isPresented && isActiveTab && viewMode != .preview
            && !host.isMutatingGroups && !CompareCommandScope.blocksWorkspace && NSApp.modalWindow == nil
            && hostWindow?.attachedSheet == nil && hostWindow?.firstResponder === activeEditor.rotorTextView
    }

    @objc func scanPage(_ sender: Any?) {
        guard matchesSourceContext(sender), canScanPage, let parent = hostWindow,
            let source = ScanSource(self), source.current
        else { return }
        ScanReceiver(source: source).show(in: parent)
    }
}

/// No selection or document bytes are read. The originating view must still own the workspace.
@MainActor final class ScanSource {
    private(set) weak var owner: EditorWindowController?
    private weak var document: TextDocument?
    private weak var editor: TTEditor?
    private let epoch, revision: UInt

    init?(_ tab: EditorWindowController) {
        guard let document = tab.document as? TextDocument else { return nil }
        self.document = document
        owner = tab
        editor = tab.activeEditor
        epoch = document.loadEpoch
        revision = tab.activeEditor.revision
    }

    var current: Bool {
        guard let owner, let editor, let document else { return false }
        return owner.isActiveTab && owner.isPresented && owner.viewMode != .preview
            && owner.document === document && owner.activeEditor === editor && editor.revision == revision
            && document.isOpen && document.loadEpoch == epoch && !document.isHeldForQuit
            && !document.hasPendingRelocation && !owner.host.isMutatingGroups
            && !CompareCommandScope.blocksWorkspace && owner.screenshotSourceAvailable
    }
}

/// A single-use responder in the scan sheet only. AppKit supplies the device choices in
/// the contextual menu and delivers the PDF through a Services pasteboard.
@MainActor final class ScanReceiver: NSButton {
    @MainActor final class Reply: NSObject, @MainActor NSServicesMenuRequestor {
        weak var receiver: ScanReceiver?

        func readSelection(from board: NSPasteboard) -> Bool {
            guard let receiver, receiver.pending === self else { return false }
            return receiver.receive(board)
        }
    }

    private var pending: Reply?
    private let source: ScanSource
    private weak var form: FormPanel?
    private weak var cancelButton: NSButton?
    private var consumed = false

    init(source: ScanSource) {
        self.source = source
        super.init(frame: .zero)
        title = Strings.text("scan.devices", "Choose Device…")
        identifier = .init("scan.devices")
        setAccessibilityLabel(title)
        bezelStyle = .rounded
        target = self
        action = #selector(choose)
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    func show(in parent: NSWindow) {
        let panel = FormPanel(
            title: Strings.text("scan.title", "Scan from iPhone"), identifier: "scan.capture",
            size: NSSize(width: 520, height: 270), layoutContent: false)
        form = panel
        panel.window.isRestorable = false
        panel.window.contentMinSize = NSSize(width: 460, height: 260)
        panel.note(
            Strings.text(
                "scan.instructions",
                "Choose Scan Documents on a nearby iPhone. Scan one page and tap Save. Review the text on this Mac before creating a draft. TextTank won’t save the image."
            ))
        panel.add(self)
        panel.note(
            Strings.text(
                "scan.requirements",
                "No device or lost connection? Check Wi-Fi and Bluetooth. Use the same Apple Account on both devices."
            ))
        let cancel = panel.button(Strings.text("form.cancel", "Cancel"), identifier: "scan.cancel", cancel: true) {
            [weak panel] in panel?.close()
        }
        // Keep Cancel at the bottom even as the device notes rewrap on resize.
        guard let content = panel.window.contentView else { return }
        let body = panel.body
        let feedback = panel.validation
        for view in [body, feedback, cancel] as [NSView] {
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            feedback.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 12),
            feedback.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            feedback.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            cancel.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            cancel.topAnchor.constraint(greaterThanOrEqualTo: feedback.bottomAnchor, constant: 12),
            cancel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        cancelButton = cancel
        panel.window.initialFirstResponder = self
        panel.cycleTab(through: [self, cancel])
        panel.onClose = { [weak self, weak parent] in
            guard let self, let parent, let tab = self.source.owner, tab.isActiveTab, tab.isPresented,
                tab.hostWindow === parent, parent.attachedSheet == nil, tab.screenshotSourceAvailable
            else { return }
            parent.makeFirstResponder(tab.activeEditor.rotorTextView)
        }
        panel.show(parent: parent)
    }

    private var active: Bool {
        guard let form, let parent = source.owner?.hostWindow else { return false }
        return form.acceptsActions && form.window.sheetParent === parent
            && parent.attachedSheet === form.window && source.current
    }

    /// Only the still-attached acquisition gets feedback. A closed sheet or
    /// a superseded reply must not affect a later attempt or steal its focus.
    private func validateSource() -> Bool {
        guard let form, form.acceptsActions, let parent = form.window.sheetParent,
            parent.attachedSheet === form.window
        else { return false }
        guard active else {
            pending = nil
            consumed = true
            isEnabled = false
            form.showValidation(ScanPage.Failure.stale)
            form.window.makeFirstResponder(cancelButton)
            return false
        }
        return true
    }

    @objc private func choose() {
        guard !consumed, validateSource(), let window, window.makeFirstResponder(self),
            let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        else { return }
        guard let menu = prepareDeviceMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    func prepareDeviceMenu() -> NSMenu? {
        guard !consumed, validateSource() else { return nil }
        let reply = Reply()
        reply.receiver = self
        pending = reply
        let menu = NSMenu()
        menu.addItem(
            withTitle: Strings.text("scan.menu", "Select Scan Documents below"), action: nil, keyEquivalent: "")
        return menu
    }

    override func validRequestor(
        forSendType send: NSPasteboard.PasteboardType?, returnType type: NSPasteboard.PasteboardType?
    ) -> Any? {
        if send == nil, type == .pdf, active, !consumed, let pending { return pending }
        return super.validRequestor(forSendType: send, returnType: type)
    }

    private func receive(_ board: NSPasteboard) -> Bool {
        guard !consumed, board.name != .general, validateSource(), let form, let parent = form.window.sheetParent,
            let tab = source.owner
        else { return false }
        pending = nil
        consumed = true
        isEnabled = false
        let generation = board.changeCount
        guard let items = board.pasteboardItems, items.count == 1, let data = items[0].data(forType: .pdf),
            data.count <= ScreenshotRecognition.maximumBytes, generation == board.changeCount, active
        else {
            if validateSource() { form.showValidation(ScanPage.Failure.invalid) }
            return false
        }
        // Return from AppKit's Services callback before changing the sheet hierarchy.
        Task { @MainActor [weak self] in
            guard let self, self.validateSource() else { return }
            guard form.window.attachedSheet == nil else {
                form.showValidation(ScanPage.Failure.invalid)
                return
            }
            form.close()
            guard self.source.current, parent.attachedSheet == nil, NSApp.modalWindow == nil else {
                tab.showTransientStatus(FormFailure.documentChanged.localizedDescription)
                return
            }
            ScreenshotReview(tab, scan: self.source).show(in: parent) {
                try await ScreenshotRecognition.readScan(data)
            }
        }
        return true
    }
}

enum ScanPage {
    enum Failure: LocalizedError, Equatable {
        case invalid, stale
        var errorDescription: String? {
            if self == .stale {
                return Strings.text("scan.stale", "The original document changed or closed. Cancel and scan again.")
            }
            return Strings.text("scan.invalid", "Couldn’t read this scan. Cancel and scan one PDF page up to 16 MiB.")
        }
    }

    /// A scan must have directly declared image resources. Refuse nested forms, masks
    /// and extreme source dimensions before asking Core Graphics to draw the page.
    private static func checkImages(_ page: CGPDFPage) throws {
        var resources, objects: CGPDFDictionaryRef?
        guard let pageDict = page.dictionary, CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources),
            let resources,
            CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects,
            CGPDFDictionaryGetCount(objects) == 1
        else { throw Failure.invalid }
        var remaining = ScreenshotRecognition.maximumPixels
        CGPDFDictionaryApplyBlock(
            objects,
            { _, object, _ in
                var stream: CGPDFStreamRef?
                var kind: UnsafePointer<CChar>?
                var width = 0, height = 0
                guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                    let dict = CGPDFStreamGetDictionary(stream),
                    CGPDFDictionaryGetName(dict, "Subtype", &kind), let kind, strcmp(kind, "Image") == 0,
                    !CGPDFDictionaryGetObject(dict, "SMask", nil), !CGPDFDictionaryGetObject(dict, "Mask", nil),
                    CGPDFDictionaryGetInteger(dict, "Width", &width),
                    CGPDFDictionaryGetInteger(dict, "Height", &height),
                    (1...ScreenshotRecognition.maximumDimension).contains(width),
                    (1...ScreenshotRecognition.maximumDimension).contains(height), width * height <= remaining
                else {
                    remaining = -1
                    return false
                }
                remaining -= width * height
                return true
            }, nil)
        guard remaining >= 0 else { throw Failure.invalid }
    }

    // A resource limit alone doesn't bound page rendering. A PDF could repeat one
    // object many times or bypass the XObject table entirely using inline images.
    private struct PaintBudget {
        var operations = 128
        var images = 0
        var invalid = false
    }

    private static func checkDrawing(_ page: CGPDFPage) throws {
        guard let table = CGPDFOperatorTableCreate() else { throw Failure.invalid }
        defer { CGPDFOperatorTableRelease(table) }
        for name in ["q", "Q", "cm", "re", "W", "W*", "n", "ri"] {
            CGPDFOperatorTableSetCallback(table, name) { scanner, info in
                guard let info else { return }
                let state = info.assumingMemoryBound(to: PaintBudget.self)
                state.pointee.operations -= 1
                if state.pointee.operations < 0 || Task.isCancelled {
                    state.pointee.invalid = true
                    CGPDFScannerStop(scanner)
                }
            }
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info else { return }
            let state = info.assumingMemoryBound(to: PaintBudget.self)
            state.pointee.images += 1
            var key: UnsafePointer<CChar>?
            guard state.pointee.images == 1, CGPDFScannerPopName(scanner, &key), let key,
                CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "XObject", key) != nil
            else {
                state.pointee.invalid = true
                CGPDFScannerStop(scanner)
                return
            }
        }
        let unsupported = """
            BI ID EI sh gs cs CS sc SC scn SCN g G rg RG k K w J j M d i m l c v y h S s f F f* B B* b b*
            BT ET Tc Tw Tz TL Tf Tr Ts Td TD Tm T* Tj TJ ' " d0 d1 MP DP BMC BDC EMC BX EX
            """
        for name in unsupported.split(whereSeparator: { $0.isWhitespace }) {
            CGPDFOperatorTableSetCallback(table, String(name)) { scanner, info in
                info?.assumingMemoryBound(to: PaintBudget.self).pointee.invalid = true
                CGPDFScannerStop(scanner)
            }
        }
        let content = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(content) }
        var budget = PaintBudget()
        let complete = withUnsafeMutablePointer(to: &budget) { state in
            let scanner = CGPDFScannerCreate(content, table, state)
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner)
        }
        guard complete, !budget.invalid, budget.images == 1 else { throw Failure.invalid }
    }

    /// Draw just one page without opening a document, invoking actions or keeping PDF metadata.
    static func render(_ data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard data.count <= ScreenshotRecognition.maximumBytes, data.starts(with: "%PDF-".utf8),
            let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
            !pdf.isEncrypted, pdf.numberOfPages == 1, let page = pdf.page(at: 1),
            page.rotationAngle.isMultiple(of: 90)
        else { throw Failure.invalid }
        try checkImages(page)
        try checkDrawing(page)
        let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        guard (1...8192).contains(box.width), (1...8192).contains(box.height),
            abs(box.minX) <= 8192, abs(box.minY) <= 8192
        else { throw Failure.invalid }
        let scale = min(3, 3072 / max(box.width, box.height))
        let swapped = !page.rotationAngle.isMultiple(of: 180)
        let width = Int(ceil((swapped ? box.height : box.width) * scale))
        let height = Int(ceil((swapped ? box.width : box.height) * scale))
        try ScreenshotRecognition.validateDimensions(width: width, height: height)
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.invalid }
        let pageRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(pageRect)
        // CGPDFPage scales down to fit but does not enlarge smaller pages.
        context.scaleBy(x: scale, y: scale)
        let natural = CGRect(
            x: 0, y: 0, width: swapped ? box.height : box.width,
            height: swapped ? box.width : box.height)
        let transform = page.getDrawingTransform(.cropBox, rect: natural, rotate: 0, preserveAspectRatio: true)
        guard [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
        else { throw Failure.invalid }
        context.concatenate(transform)
        try Task.checkCancellation()
        context.drawPDFPage(page)
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw Failure.invalid }
        return image
    }
}
