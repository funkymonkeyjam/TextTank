import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

extension MenuShortcut {
    var appKitModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        return flags
    }
}

/// A menu item whose shortcut is a default that gives way: when the person assigns the same
/// key to another command in Settings, this item gives it up without a question, and takes it
/// back when that assignment goes. `ShortcutCatalog.apply` is what sets the key.
final class DefaultShortcutItem: NSMenuItem {
    let shortcut: MenuShortcut
    init(_ title: String, action: Selector?, shortcut: MenuShortcut) {
        self.shortcut = shortcut
        super.init(title: title, action: action, keyEquivalent: shortcut.key)
        keyEquivalentModifierMask = shortcut.appKitModifiers
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// Sets this one item's key from the settings, by the rule `ShortcutCatalog.apply` uses for
    /// the whole menu bar: its own assigned shortcut, or its default unless another command was
    /// assigned that key.
    @MainActor func applyEditorOverrides(_ settings: EditorSettings) {
        var current: MenuShortcut? = shortcut
        if let id = ShortcutCatalog.identifier(for: self), settings.hasShortcutOverride(for: id) {
            current = settings.assignedShortcut(for: id)
        } else if settings.isAssigned(shortcut) {
            current = nil
        }
        keyEquivalent = current?.key ?? ""
        keyEquivalentModifierMask = current?.appKitModifiers ?? shortcut.appKitModifiers
    }
}
extension NSMenu {
    /// Adds one item without hiding its dispatch, shortcut or validation metadata in positional
    /// arguments. Defaults match NSMenuItem; explicit targets stay explicit and nil uses the responder chain.
    @discardableResult func addItem(
        title: String, action: Selector?, keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [.command], fallback: MenuShortcut? = nil, target: AnyObject? = nil,
        representedObject: Any? = nil, isEnabled: Bool = true, state: NSControl.StateValue = .off
    ) -> NSMenuItem {
        let item: NSMenuItem
        if let fallback {
            item = DefaultShortcutItem(title, action: action, shortcut: fallback)
        } else {
            item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = target
        item.representedObject = representedObject
        item.isEnabled = isEnabled
        item.state = state
        addItem(item)
        return item
    }
}

/// An auxiliary tool window: Find and Replace, Find in Folder, the Function List, a Run result.
///
/// A panel cannot become main, so the document window stays main while the tool window is key
/// and the document's menu commands (Save, Convert Encoding, Close Split View) keep working.
/// It does not float and it stays on screen when the application is deactivated: a long folder
/// search or a command's output must not vanish when the person switches to another app.
final class ToolPanel: NSPanel {
    var localKeyDown: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, localKeyDown?(event) == true { return }
        super.sendEvent(event)
    }
    var localKeyEquivalent: ((NSEvent) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if localKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    /// Asked when Escape is pressed. Returning false keeps the panel open, for a window whose
    /// closing would stop running work or discard a result that has not been applied.
    var allowsEscapeToClose: () -> Bool = { true }
    /// AppKit leaves panels out of the Window menu. A panel with no command that shows it again
    /// (the Function List, a Run result) sets this, so that it can still be reached when the
    /// document window covers it. AppKit removes the item when the panel is hidden or closed.
    var listedInWindowMenu = false
    /// True until the panel is first shown or a saved frame is applied. A panel that has never
    /// been placed opens over the document window, not at the screen origin it was created at.
    var awaitsFirstPlacement = true
    init(contentRect: NSRect, styleMask: NSWindow.StyleMask) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: .buffered, defer: false)
        hidesOnDeactivate = false
        isFloatingPanel = false
    }
    override func orderFront(_ sender: Any?) {
        placeOverDocumentWindow()
        super.orderFront(sender)
        listInWindowMenu()
    }
    override func makeKeyAndOrderFront(_ sender: Any?) {
        placeOverDocumentWindow()
        super.makeKeyAndOrderFront(sender)
        listInWindowMenu()
    }
    private func placeOverDocumentWindow() {
        guard awaitsFirstPlacement else { return }
        awaitsFirstPlacement = false
        guard let host = NSApp.mainWindow, host !== self, let screen = host.screen ?? NSScreen.main else { return }
        setFrameOrigin(WindowFrames.centredOrigin(for: frame.size, over: host.frame, within: screen.visibleFrame))
        // The position is chosen; a cascade would move it off centre.
        windowController?.shouldCascadeWindows = false
    }
    private func listInWindowMenu() {
        // Adds the item, or only renames it when the panel already has one.
        if listedInWindowMenu, isVisible { NSApp.changeWindowsItem(self, title: title, filename: false) }
    }
    override func cancelOperation(_ sender: Any?) {
        guard allowsEscapeToClose() else {
            NSSound.beep()
            return
        }
        // A panel shown as a sheet has no close button for `performClose` to press, so its
        // delegate is asked directly; it closes the sheet itself.
        if sheetParent != nil {
            if delegate?.windowShouldClose?(self) ?? true { close() }
            return
        }
        // The same path as the close button and File > Close, so the delegate is told.
        performClose(sender)
    }
}

/// A result list whose selected row can be opened from the keyboard. A double-click keeps using
/// the table's own `doubleAction` and `clickedRow`; this adds only Return and Enter, and only
/// while the table itself has keyboard focus.
final class ActivatingTableView: NSTableView {
    var onActivate: ((Int) -> Void)?
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.isEmpty, selectedRow >= 0, let onActivate {
            onActivate(selectedRow)
            return
        }
        super.keyDown(with: event)
    }
}

/// Remembers window positions across launches under a name per kind of window.
///
/// AppKit's own frame autosave allows one window per name at a time. Document tabs are separate
/// windows that share one frame, and a Function List or Run result window is created anew each
/// time, so the frame is saved here whenever a visible window with the name moves or is resized.
@MainActor enum WindowFrames {
    /// Where frames are kept. Only the bundled application keeps them: a check executable has no
    /// bundle identifier, so a check run neither reads nor leaves window positions unless it
    /// supplies defaults of its own.
    private static var injectedDefaults: UserDefaults?
    private static var usesInjectedDefaults = false
    static var defaults: UserDefaults? {
        get {
            if usesInjectedDefaults { return injectedDefaults }
            guard Bundle.main.bundleIdentifier != nil else { return nil }
            return RuntimeEnvironment.legacyDefaults
        }
        set {
            usesInjectedDefaults = true
            injectedDefaults = newValue
        }
    }
    private static var trackerKey = 0

    nonisolated static func defaultsKey(_ name: String) -> String { "TextTank Window Frame " + name }
    static func description(of window: NSWindow) -> String { NSStringFromRect(window.frame) }
    /// A saved frame is used only if enough of it is on a screen that is connected now to see
    /// the window and take hold of its title bar.
    static func isUsable(_ frame: NSRect) -> Bool {
        guard frame.width >= 100, frame.height >= 100 else { return false }
        return NSScreen.screens.contains { screen in
            let visible = screen.visibleFrame.intersection(frame)
            return visible.width >= 100 && visible.height >= 100 && frame.maxY <= screen.visibleFrame.maxY + 1
        }
    }
    /// The origin that centres a window of `size` over `host`, moved only as far as needed to keep
    /// it inside `visible`. A window larger than `visible` keeps its title bar on screen.
    nonisolated static func centredOrigin(for size: NSSize, over host: NSRect, within visible: NSRect) -> NSPoint {
        let right = max(visible.minX, visible.maxX - size.width), top = visible.maxY - size.height
        let x = min(max(host.midX - size.width / 2, visible.minX), right)
        let y = max(min(host.midY - size.height / 2, top), min(visible.minY, top))
        return NSPoint(x: x.rounded(), y: y.rounded())
    }
    /// Applies the frame saved under `name`, if there is one, and keeps it saved from now on.
    static func track(_ window: NSWindow, as name: String) {
        guard let defaults else { return }
        if let saved = defaults.string(forKey: defaultsKey(name)).map(NSRectFromString), isUsable(saved) {
            window.setFrame(saved, display: false)
            // A restored position is where the person left the window; do not offset it.
            window.windowController?.shouldCascadeWindows = false
            (window as? ToolPanel)?.awaitsFirstPlacement = false
        }
        objc_setAssociatedObject(
            window, &trackerKey, FrameTracker(window: window, name: name, defaults: defaults),
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    /// A tab can inherit the visible frame before ordering, so no geometry notification
    /// follows presentation. Save through its existing tracker once it is visible.
    static func didPresent(_ window: NSWindow) {
        (objc_getAssociatedObject(window, &trackerKey) as? FrameTracker)?.save()
    }

}

@MainActor private final class FrameTracker: NSObject {
    private weak var window: NSWindow?
    private let name: String, defaults: UserDefaults
    init(window: NSWindow, name: String, defaults: UserDefaults) {
        self.window = window
        self.name = name
        self.defaults = defaults
        super.init()
        for notification in [
            NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(save), name: notification, object: window)
        }
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc fileprivate func save() {
        // A hidden document tab keeps whatever frame it had when it was last shown.
        guard let window, window.isVisible, !window.inLiveResize else { return }
        defaults.set(WindowFrames.description(of: window), forKey: WindowFrames.defaultsKey(name))
    }
}

/// Speaks a result to assistive technology. A status label that only changes its text is silent
/// to VoiceOver unless the person moves to it; a finished search, a failed find or a refused
/// edit is announced so that they keep their place.
@MainActor enum Announce {
    static func say(_ text: String, from element: Any? = nil) {
        guard !text.isEmpty else { return }
        if let announce = RuntimeEnvironment.current.announce {
            announce(text, element)
            return
        }
        guard let source = element ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        NSAccessibility.post(
            element: source, notification: .announcementRequested,
            userInfo: [
                .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
    }
}

/// A status label for a tool window. Each new message is announced, except a progress message
/// (one that ends with an ellipsis): the outcome that follows it is what matters.
final class AnnouncingLabel: NSTextField {
    override var stringValue: String {
        didSet {
            guard stringValue != oldValue, !stringValue.hasSuffix("…"), window != nil else { return }
            Announce.say(stringValue, from: window)
        }
    }
}
