import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

/// File > Open Recent, filtered before building titles and checked again on use (DS-21, DS-105, DS-107).
@MainActor final class RecentDocumentsMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private weak var listedMenu: NSMenu?
    private let recentFiles: @MainActor () -> [URL]

    init(
        recentFiles: @escaping @MainActor () -> [URL] = {
            AppStorage.permitsLegacyDefaults ? NSDocumentController.shared.recentDocumentURLs : []
        }
    ) {
        self.recentFiles = recentFiles
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(privateFoldersChanged(_:)), name: .textTankPrivateFoldersDidChange, object: nil)
    }

    // Retire paths and tooltips immediately. The next opening builds a fresh, filtered list.
    @objc private func privateFoldersChanged(_ notification: Notification) {
        listedMenu?.cancelTracking()
        listedMenu?.removeAllItems()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // The list was filtered as a batch. Avoid a second series of disk checks during
        // automatic AppKit validation. Recheck the chosen URL at activation.
        guard !CompareCommandScope.blocksWorkspace, let listedMenu, item.menu === listedMenu else { return false }
        return item.representedObject is URL
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        listedMenu = menu
        menu.removeAllItems()
        let browser = EditorServices.current?.workspaceBrowser
        let urls = browser?.store.visibleRecents(recentFiles()) ?? []
        // Two files with the same name are told apart by their folder.
        let names = Dictionary(grouping: urls, by: \.lastPathComponent)
        for url in urls {
            let duplicate = (names[url.lastPathComponent]?.count ?? 0) > 1
            let item = NSMenuItem(
                title: url.lastPathComponent
                    + (duplicate ? " — \(url.deletingLastPathComponent().lastPathComponent)" : ""),
                action: #selector(open(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            menu.addItem(item)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        let clear = NSMenuItem(title: "Clear Menu", action: nil, keyEquivalent: "")
        // AppKit can validate the command again. An isolated profile never targets the person's system list.
        if AppStorage.permitsLegacyDefaults {
            clear.action = #selector(NSDocumentController.clearRecentDocuments(_:))
            clear.target = NSDocumentController.shared
        }
        clear.isEnabled = clear.action != nil && !urls.isEmpty
        menu.addItem(clear)
    }
    /// No item here has a key equivalent, so a key press never needs the list rebuilt.
    func menuHasKeyEquivalent(
        _ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
        action: UnsafeMutablePointer<Selector?>
    ) -> Bool { false }
    @objc func open(_ sender: NSMenuItem) {
        guard validateMenuItem(sender), let url = sender.representedObject as? URL,
            EditorServices.current?.workspaceBrowser?.allowsRecent(url) == true
        else { return }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error, (error as NSError).code != NSUserCancelledError { NSApp.presentError(error) }
        }
    }
}
