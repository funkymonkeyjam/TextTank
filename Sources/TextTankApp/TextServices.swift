import AppKit
import EditorBridge
import TextTankCore

/// Services supplies an invocation pasteboard. The general clipboard is independent of this exchange.
@MainActor final class TextServices: NSObject {
    private let newDocument: @MainActor (String) -> Void
    private let permitsQuotation: @MainActor () -> Bool
    private var readingQuotation = false
    private(set) weak var quotation: QuotationReview?
    private let choose: @MainActor ([AutomationDefinition]) -> AutomationDefinition?

    init(
        newDocument: @escaping @MainActor (String) -> Void,
        permitsQuotation: @escaping @MainActor () -> Bool = { true },
        choose: (@MainActor ([AutomationDefinition]) -> AutomationDefinition?)? = nil
    ) {
        self.newDocument = newDocument
        self.permitsQuotation = permitsQuotation
        self.choose = choose ?? Self.chooseAutomation
    }

    private final class Choice: NSObject {
        var selectedID: UUID?

        @objc func selectItem(_ sender: NSMenuItem) {
            selectedID = sender.representedObject as? UUID
        }
    }

    private static func chooseAutomation(_ choices: [AutomationDefinition]) -> AutomationDefinition? {
        let selection = Choice()
        let menu = NSMenu(title: "Run TextTank Automation")
        menu.addItem(.sectionHeader(title: "Run on Selected Text"))
        for workflow in choices {
            let item = menu.addItem(
                withTitle: "Run “\(workflow.name)”", action: #selector(Choice.selectItem(_:)), keyEquivalent: "")
            item.target = selection
            item.representedObject = workflow.id
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cancel", action: #selector(Choice.selectItem(_:)), keyEquivalent: "").target =
            selection
        // Services needs its pasteboard reply before returning. Native menu tracking waits for
        // this invocation's explicit choice while allowing Escape or a click outside to cancel.
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return choices.first { $0.id == selection.selectedID }
    }

    private func selection(_ board: NSPasteboard) throws -> String {
        guard let text = board.string(forType: .string) else {
            throw AutomationError.invalid("The service requires selected plain text.")
        }
        return text
    }

    @objc(newTextTankDocument:userData:error:)
    func newTextTankDocument(
        _ board: NSPasteboard, userData: String?, error failure: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        do { newDocument(try selection(board)) } catch { failure.pointee = error.localizedDescription as NSString }
    }

    @objc(captureTextTankQuotation:userData:error:)
    func captureTextTankQuotation(
        _ board: NSPasteboard, userData: String?, error failure: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        do {
            guard !readingQuotation, quotation?.form.acceptsActions != true, permitsQuotation(),
                QuotationReview.available()
            else { throw QuotationReview.busy }
            readingQuotation = true
            defer { readingQuotation = false }
            // Copy the invocation now. A send-only Service has no claim on the board after it returns.
            let selection = try Quotation(board)
            if AppStorage.permitsLegacyDefaults { NSApp.activate() }
            guard permitsQuotation(), QuotationReview.available() else { throw QuotationReview.busy }
            let review = QuotationReview(selection, permits: permitsQuotation, create: newDocument)
            quotation = review
            review.show()
        } catch { failure.pointee = error.localizedDescription as NSString }
    }

    @objc(runTextTankAutomation:userData:error:)
    func runTextTankAutomation(
        _ board: NSPasteboard, userData: String?, error failure: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        do {
            let generation = board.changeCount
            let input = try selection(board)
            let library = try AutomationLibrary.forSuppliedText()
            let options = library.workflows.filter { (try? $0.requireSuppliedText()) != nil }
            guard !options.isEmpty else {
                throw AutomationError.invalid(
                    "No saved automation accepts supplied text without a prompt or external output.")
            }
            guard let chosen = choose(options) else { return }
            let latest = try AutomationLibrary.forSuppliedText()
            guard let workflow = latest.workflows.first(where: { $0.id == chosen.id }),
                try AutomationLibrary(workflows: [workflow]).encoded()
                    == AutomationLibrary(workflows: [chosen]).encoded()
            else {
                throw AutomationError.invalid(
                    "The saved automation changed while you were choosing it. Try the service again.")
            }
            try workflow.requireSuppliedText()
            let result = try workflow.transform(input)
            func requireCurrentSelection() throws {
                guard board.changeCount == generation, let current = board.string(forType: .string),
                    current.utf8.elementsEqual(input.utf8), board.changeCount == generation
                else {
                    throw AutomationError.invalid("The calling app changed its selection during the service.")
                }
            }
            try requireCurrentSelection()
            if board.setString(result, forType: .string) { return }

            // A different process owns the incoming item. Only replace the single plain-text
            // selection negotiated by this Service. Other items or promised formats belong to the caller.
            let plainText: Set<NSPasteboard.PasteboardType> = [.string, .init("NSStringPboardType")]
            guard let items = board.pasteboardItems, items.count == 1,
                items[0].types.contains(.string), items[0].types.allSatisfy(plainText.contains),
                let types = board.types, types.allSatisfy(plainText.contains)
            else {
                throw AutomationError.invalid("The calling app must supply a single plain-text selection.")
            }
            let reply = NSPasteboardItem()
            guard reply.setString(result, forType: .string) else {
                throw AutomationError.invalid("The transformed text could not be prepared.")
            }
            try requireCurrentSelection()
            board.clearContents()
            guard board.writeObjects([reply]) else {
                throw AutomationError.invalid("The calling app could not receive the transformed text.")
            }
        } catch { failure.pointee = error.localizedDescription as NSString }
    }
}

/// AppKit calls the same requestor to export a selection and to receive its reply.
/// Each negotiation owns its target, so overlapping invocations cannot share a receipt.
@MainActor final class SourceServiceRequest: NSObject, @MainActor NSServicesMenuRequestor {
    private weak var tab: EditorWindowController?
    private weak var editor: TTEditor?
    private weak var document: TextDocument?
    private let epoch: UInt
    private let revision: UInt
    private let anchor: Int
    private let caret: Int
    private let receivesText: Bool
    private var replyBoard: NSPasteboard.Name?
    private var wroteSelection = false

    init?(_ tab: EditorWindowController, receivesText: Bool) {
        guard let document = tab.document as? TextDocument else { return nil }
        let editor = tab.activeEditor
        self.tab = tab
        self.document = document
        self.editor = editor
        epoch = document.loadEpoch
        revision = editor.revision
        anchor = editor.selectionAnchor
        caret = editor.selectionCaret
        self.receivesText = receivesText
        super.init()
        guard isCurrent else { return nil }
    }

    private var isCurrent: Bool {
        guard let tab, let editor, let document, document.isOpen, tab.document === document,
            document.loadEpoch == epoch, tab.isPresented, !tab.host.isMutatingGroups, tab.canShareSelection,
            tab.activeEditor === editor, editor.revision == revision,
            editor.selectionAnchor == anchor, editor.selectionCaret == caret,
            let responder = tab.hostWindow?.firstResponder as? NSView, responder.isDescendant(of: editor),
            (responder as? NSTextInputClient)?.hasMarkedText() != true
        else { return false }
        return !receivesText || !editor.readOnly
    }

    func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard !wroteSelection, isCurrent, types.contains(.string), let text = tab?.selectionForSharing() else {
            return false
        }
        wroteSelection = true
        board.declareTypes([.string], owner: nil)
        guard isCurrent, board.setString(text, forType: .string) else { return false }
        if receivesText { replyBoard = board.name }
        return true
    }

    func readSelection(from board: NSPasteboard) -> Bool {
        guard replyBoard == board.name else { return false }
        replyBoard = nil
        let generation = board.changeCount
        guard isCurrent, let items = board.pasteboardItems, items.count == 1,
            let data = items[0].data(forType: .string), data.count <= SizePolicy.standard.editorTransform,
            let text = String(validating: data, as: UTF8.self),
            generation == board.changeCount, isCurrent, let editor, let document,
            (try? FileCodec.encode(text, format: document.format)) != nil
        else { return false }
        if editor.selectedText.utf8.elementsEqual(text.utf8) { return true }
        let finish = EditorServices.current?.macros?.prepareUnrecordedChange(
            in: editor, reason: "Service replacements are not recorded in macros.")
        let prior = editor.exchangeNextUndoName("Service")
        defer { _ = editor.exchangeNextUndoName(prior) }
        let changed = editor.replaceSelections([text], expectedRevision: revision)
        finish?(changed)
        return changed
    }
}
