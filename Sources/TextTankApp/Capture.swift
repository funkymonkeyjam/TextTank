// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// DS-D1, DS-D9, DS-20–25, DS-70–74, DS-90–92, DS-107.
/// The inbox consists of normal untitled tabs. This controller owns only the menu and return path.
@MainActor final class CaptureController: NSObject, NSMenuItemValidation {
    typealias Effect = @MainActor () -> Void
    private let settings: SettingsController
    private let available: () -> Bool
    private let install: (NSMenu) -> Effect
    private let activate: () -> Effect?
    private var removeItem: Effect?
    private var returnFocus: Effect?
    private weak var previous: EditorWindowController?
    private weak var capture: EditorWindowController?
    private var initialRevision: UInt = 0
    private var initialEpoch: UInt = 0
    private var stopped = false
    private var switching = false

    init(
        settings: SettingsController, available: @escaping () -> Bool,
        install: ((NSMenu) -> Effect)? = nil, activate: (() -> Effect?)? = nil
    ) {
        self.settings = settings
        self.available = available
        self.install = install ?? Self.installItem
        self.activate = activate ?? Self.activateWorkspace
        super.init()
    }

    private static func installItem(_ menu: NSMenu) -> Effect {
        guard AppStorage.permitsLegacyDefaults else { return {} }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let label = Strings.text("capture.label", "Capture in TextTank")
        item.button?.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: label)
        item.button?.toolTip = label
        item.button?.setAccessibilityLabel(label)
        item.menu = menu
        return { NSStatusBar.system.removeStatusItem(item) }
    }

    /// Take a return address only at the user's explicit request. Never reactivate an app
    /// that has quit or intervene after the user has switched applications independently.
    private static func activateWorkspace() -> Effect? {
        guard AppStorage.permitsLegacyDefaults else { return nil }
        let prior = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        guard let prior, prior != .current, !prior.isTerminated else { return nil }
        return {
            guard NSApp.isActive, !prior.isTerminated else { return }
            NSApp.yieldActivation(to: prior)
            _ = prior.activate(from: .current, options: [])
        }
    }

    var enabled: Bool { !stopped && settings.value.showCapture == true }

    func refresh() {
        guard enabled else {
            stopTracking()
            removeItem?()
            removeItem = nil
            return
        }
        if removeItem == nil { removeItem = install(menu(toggleTarget: nil)) }
    }

    func stop() {
        stopped = true
        refresh()
    }

    func toggle(_ sender: Any?) {
        guard !stopped else { return }
        guard settings.loadError == nil, settings.ignoredShortcutBindings.isEmpty else {
            settings.showSettings(sender)
            return
        }
        var value = settings.value
        value.showCapture = !enabled
        do {
            try settings.save(value, requiringCurrent: true)
            refresh()
        } catch { TTAlert.present(error) }
    }

    func menu(toggleTarget: AppDelegate?) -> NSMenu {
        let menu = NSMenu(title: Strings.text("capture.title", "Capture"))
        if let toggleTarget {
            menu.addItem(
                title: Strings.text("capture.command", "Show Capture in Menu Bar"),
                action: #selector(AppDelegate.toggleCapture(_:)), target: toggleTarget
            ).toolTip = Strings.text("capture.help", "Create untitled TextTank drafts from the Mac menu bar.")
            menu.addItem(.separator())
        }
        menu.addItem(title: Strings.text("capture.new", "New Capture"), action: #selector(newCapture(_:)), target: self)
            .toolTip = Strings.text("capture.newHelp", "Type or paste into a new untitled document.")
        menu.addItem(
            title: Strings.text("capture.finish", "Finish Capture"), action: #selector(finishCapture(_:)), target: self
        )
        .toolTip = Strings.text("capture.finishHelp", "Leave this draft open and return to your previous work.")
        menu.addItem(
            title: Strings.text("capture.cancel", "Cancel Empty Capture"), action: #selector(cancelCapture(_:)),
            target: self
        )
        .toolTip = Strings.text("capture.cancelHelp", "Close an untouched capture and return to your previous work.")
        return menu
    }

    private var ready: Bool { !switching && acceptsCapture }

    private var acceptsCapture: Bool {
        guard enabled, available(), NSApp.modalWindow == nil, NSApp.keyWindow?.attachedSheet == nil,
            !TextDocument.quitIsCertain, EditorServices.current?.reviewingTermination() != true,
            (NSDocumentController.shared as? TextDocumentController)?.isReviewingOpenDocuments != true,
            !CompareCommandScope.blocksWorkspace, EditorServices.current?.macros?.recordingStatus != .recording
        else { return false }
        let host = WorkspaceWindowController.current
        return host.acceptsDocumentCreation && !host.hasAttachedSheet && !host.tabCommands.isBusy
            && !host.tabCommands.isReopening && !host.tabCommands.isTerminating
            && (host.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }

    private var activeDocument: TextDocument? {
        guard let capture, capture.isActiveTab, capture.isPresented, !capture.isRetired,
            let doc = capture.document as? TextDocument, doc.canBeginFileOperation
        else { return nil }
        return doc
    }

    private var untouched: Bool {
        guard let doc = activeDocument, doc.fileURL == nil, doc.loadEpoch == initialEpoch,
            doc.presentations.count == 1, !doc.hasUnsavedState, !doc.isDocumentEdited,
            doc.editor.revision == initialRevision, doc.editor.byteLength == 0
        else { return false }
        return true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard ready else { return false }
        switch item.action {
        case #selector(newCapture(_:)): return true
        case #selector(finishCapture(_:)): return activeDocument != nil && !untouched
        case #selector(cancelCapture(_:)): return untouched
        default: return false
        }
    }

    @objc func newCapture(_ sender: Any?) {
        guard ready else { return }
        switching = true
        defer { switching = false }
        let host = WorkspaceWindowController.current
        let handoff = activate()
        // Foreground activation can synchronously present a review or begin termination.
        guard acceptsCapture, host === WorkspaceWindowController.current else { return }
        if untouched, let capture {
            returnFocus = handoff ?? returnFocus
            capture.hostWindow?.makeKeyAndOrderFront(nil)
            capture.hostWindow?.makeFirstResponder(capture.activeEditor.rotorTextView)
            return
        }
        // Starting another note in the active capture can leave TextTank frontmost.
        // Keep its original return app until deactivation or an unrelated tab takes over.
        let nextHandoff = handoff ?? (activeDocument == nil ? nil : returnFocus)
        stopTracking()
        previous = host.active
        let document = DocumentFactory.makeUntitled()
        guard let pane = document.presentation, pane.isActiveTab, pane.isPresented else { return }
        capture = pane
        initialRevision = document.editor.revision
        initialEpoch = document.loadEpoch
        returnFocus = nextHandoff
        NotificationCenter.default.addObserver(
            self, selector: #selector(didResign(_:)), name: NSApplication.didResignActiveNotification, object: NSApp)
        pane.hostWindow?.makeKeyAndOrderFront(nil)
        pane.hostWindow?.makeFirstResponder(pane.activeEditor.rotorTextView)
        pane.showTransientStatus(
            Strings.text("capture.start", "Type or paste. Choose Finish Capture to keep this draft open and return."))
    }

    @objc func didResign(_ note: Notification) { returnFocus = nil }

    @objc func finishCapture(_ sender: Any?) {
        guard ready, activeDocument != nil, !untouched else { return }
        finish()
    }

    @objc func cancelCapture(_ sender: Any?) {
        guard ready, untouched, let capture, let id = capture.tabID else { return }
        // The standard single-tab path rechecks edits and never closes other selected tabs.
        capture.host.performSingleTabClose(id, sender: sender)
        finish()
    }

    private func finish() {
        let handoff = returnFocus
        let previous = previous
        stopTracking()
        if let previous, !previous.isRetired, (previous.document as? TextDocument)?.isOpen == true,
            !previous.host.hasAttachedSheet
        {
            previous.host.activate(previous)
        }
        handoff?()
    }

    private func stopTracking() {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
        previous = nil
        capture = nil
        returnFocus = nil
    }
}
