// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// Spotlight for Help can search off the main thread. Only local, immutable topics
/// participate. No menu, file name, automation or editor content enters the index.
struct HelpTask: Sendable {
    let id: String
    let title: String
    let keywords: String
    let steps: String

    // Stable ShortcutCatalog identities. A launch prompt has no menu command.
    static let topics = [
        HelpTask(
            id: "compareWithEarlierVersion:", title: Strings.text("task.saved", "Recover an earlier version of a file"),
            keywords: "restore lost deleted saved previous revision history undo",
            steps: Strings.text(
                "task.saved.steps",
                "Open the saved file and select a retained version. Use Save Copy to keep it separately.")),
        HelpTask(
            id: "crash", title: Strings.text("task.crash", "Recover unsaved work after a crash"),
            keywords: "restore lost file draft document launch recovery",
            steps: Strings.text(
                "task.crash.steps",
                "At launch, choose Review… if TextTank offers recovery copies. Use Recover Selected to open a copy as an unsaved document."
            )),
        HelpTask(
            id: "checkExternalChanges:", title: Strings.text("task.missing", "Locate a missing file"),
            keywords: "recover moved renamed lost reconnect find",
            steps: Strings.text(
                "task.missing.steps",
                "In the open tab, check for external changes. Choose Locate and select the file with the same saved contents."
            )),
        HelpTask(
            id: "showFind:", title: Strings.text("task.find", "Find text in a document"),
            keywords: "search words phrase file source",
            steps: Strings.text(
                "task.find.steps", "Click in the source editor, open Find and enter the words to search for.")),
        HelpTask(
            id: "showReadingStatistics:", title: Strings.text("task.words", "Count words and estimate reading time"),
            keywords: "word count statistics selected text file",
            steps: Strings.text(
                "task.words.steps", "Select a passage in Source or use Document to count the whole file.")),
        HelpTask(
            id: "WorkspaceBrowserController.toggleDocumentOutline:",
            title: Strings.text("task.outline", "Jump to a heading or symbol"),
            keywords: "show outline navigate markdown function list",
            steps: Strings.text("task.outline.steps", "Show the outline, select a heading or symbol and press Return.")),
        HelpTask(
            id: "pasteWithPreview:", title: Strings.text("task.paste", "Review text before pasting"),
            keywords: "clipboard preview paste format",
            steps: Strings.text(
                "task.paste.steps",
                "Place the caret in Source. Choose a clipboard format and review it before inserting.")),
        HelpTask(
            id: "copyLinkToThisLine:", title: Strings.text("task.link", "Copy a link to a line"),
            keywords: "location caret return file path",
            steps: Strings.text(
                "task.link.steps", "Place the caret in a saved file. The link includes the full path on this Mac.")),
        HelpTask(
            id: "duplicateAsUntitled:", title: Strings.text("task.duplicate", "Make a copy with unsaved edits"),
            keywords: "duplicate clone document draft tab",
            steps: Strings.text(
                "task.duplicate.steps",
                "Duplicate the document to create an independent untitled copy. Save the copy separately.")),
        HelpTask(
            id: "editFinderTags:", title: Strings.text("tags.task", "Organize files with Finder tags"),
            keywords: "workspace filter sidebar search label",
            steps: Strings.text(
                "tags.task.steps",
                "Open a saved file and enter one tag per line. Apply changes its Finder tags. Type a full tag name in the Workspace Browser to filter files."
            )),
        HelpTask(
            id: "FolderSearchController.showSearch:", title: Strings.text("tokens.task", "Filter a folder search"),
            keywords: "find in folder tokens syntax language tags date saved searches open closed",
            steps: Strings.text(
                "tokens.steps",
                "In Find in Folder, choose Filters to narrow results on disk. To change a saved search, choose Saved Searches → Edit Filters. Review the folder before searching."
            )),
        HelpTask(
            id: "AppDelegate.showSmartCollections:",
            title: Strings.text("collection.task", "Keep a live list of files"),
            keywords: "smart collections workspace folder tags extension type modified date",
            steps: Strings.text(
                "collection.steps",
                "Add a folder to the workspace. In Smart Collections, choose New, select that folder and save your criteria. The list updates while visible. Select a file and press Return to open it."
            )),
        HelpTask(
            id: "publishPDF:", title: Strings.text("task.pdf", "Export Markdown as a PDF"),
            keywords: "publish print preview save",
            steps: Strings.text(
                "task.pdf.steps",
                "Show the Markdown preview, review the page settings and choose where to save the PDF."))
    ]

    static func matching(_ query: String) -> [Self] {
        guard query.utf8.prefix(513).count <= 512 else { return [] }
        let words = query.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return query.allSatisfy(\.isWhitespace) ? topics : [] }
        return topics.filter { topic in
            let text = topic.title + " " + topic.keywords
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }
}

extension AppDelegate {
    @objc func showTaskHelp(_ sender: Any?) { TaskHelp.shared.show() }
}

/// DS-20, DS-70–73, DS-97. Browsing never enters the palette dispatch path.
/// The only navigation action uses the same checked shortcut destination as 107.
@MainActor final class TaskHelp: NSObject, NSUserInterfaceItemSearching {
    static let shared = TaskHelp()
    static let command = Strings.text("task.command", "Find a Task…")
    private(set) var panel: ChoicePanel?
    private var commands: [String: ShortcutCatalog.Entry] = [:]
    private var destinations: [String: ShortcutDestination] = [:]

    nonisolated func searchForItems(
        withSearch query: String, resultLimit: Int, matchedItemHandler handleMatchedItems: @escaping ([Any]) -> Void
    ) {
        handleMatchedItems(HelpTask.matching(query).prefix(max(0, resultLimit)).map(\.id))
    }

    nonisolated func localizedTitles(forItem item: Any) -> [String] {
        guard let id = item as? String, let topic = HelpTask.topics.first(where: { $0.id == id }) else { return [] }
        return [topic.title]
    }

    nonisolated func performAction(forItem item: Any) {
        guard let title = localizedTitles(forItem: item).first else { return }
        showAllHelpTopics(forSearch: title)
    }

    nonisolated func showAllHelpTopics(forSearch query: String) {
        Task { @MainActor in self.show(query: query) }
    }

    /// Rebuild only on presentation, activation or a shortcut change, never per keystroke.
    @objc private func becameKey(_ notification: Notification) { refresh() }

    func refresh() {
        guard let panel else { return }
        commands.removeAll()
        destinations.removeAll()
        if let bar = NSApp.mainMenu {
            let entries = ShortcutCatalog.catalog(in: bar).entries
            let available = ShortcutDestination.available(entries: entries)
            let ids = Set(HelpTask.topics.map(\.id))
            var seen: Set<String> = []
            for entry in entries {
                guard let id = ShortcutCatalog.identifier(for: entry.item), ids.contains(id) else { continue }
                // Ambiguous listings are not a route. Fixed keys still have useful instructions.
                guard seen.insert(id).inserted else {
                    commands[id] = nil
                    destinations[id] = nil
                    continue
                }
                commands[id] = entry
                destinations[id] = available[ObjectIdentifier(entry.item)]
            }
        }
        panel.refresh()
    }

    func show(query: String = "") {
        if let panel {
            panel.filter.stringValue = query
            refresh()
            panel.showAgain()
            return
        }
        let close = Strings.text("task.close", "Close")
        let chooser = ChoicePanel(
            title: Strings.text("task.title", "Find a Task"), identifier: "task.help", action: close,
            filterLabel: Strings.text("task.search", "Search tasks, such as “recover a file”"))
        panel = chooser
        let window = chooser.form.window
        window.contentMinSize = NSSize(width: 480, height: 408)
        chooser.filter.stringValue = query
        chooser.emptyMessage = Strings.text("task.empty", "No matching tasks. Try another word.")
        chooser.filteredRows = { HelpTask.matching($0).map { .init(id: $0.id, title: $0.title) } }
        let steps = NSTextField(wrappingLabelWithString: "")
        steps.identifier = .init("task.help.steps")
        let route = NSTextField(wrappingLabelWithString: "")
        route.identifier = .init("task.help.route")
        route.font = .preferredFont(forTextStyle: .headline)
        for field in [route, steps] {
            field.setContentCompressionResistancePriority(.required, for: .vertical)
            chooser.form.add(field)
        }
        chooser.browse(closeTitle: close) { [weak self] id in
            let topic = HelpTask.topics.first { $0.id == id }
            steps.stringValue = topic?.steps ?? ""
            let text = Self.description(of: id.flatMap { self?.commands[$0] }, topic: topic)
            route.stringValue = text.display
            ControlPresentation.label(text.spoken, control: route)
            let detail = [text.spoken, steps.stringValue].filter { !$0.isEmpty }.joined(separator: ". ")
            if let panel = self?.panel {
                panel.table.setAccessibilityHelp(detail)
                if panel.form.window.firstResponder === panel.table, !detail.isEmpty {
                    Announce.say(detail, from: panel.table)
                }
            }
        }
        chooser.addSecondaryAction(
            ShortcutDestination.title, identifier: "task.help.reveal",
            label: Strings.text("task.reveal", "Reveal the task’s keyboard shortcut in Settings"),
            offered: { [weak self] id in
                self?.destinations[id] != nil && EditorServices.current?.settings?.canRevealShortcut == true
            }
        ) { [weak self] id in
            guard let self, let destination = self.destinations[id], let settings = EditorServices.current?.settings
            else { return }
            if settings.revealShortcut(destination) { self.panel?.form.close() } else { self.refresh() }
        }
        let notifications = NotificationCenter.default
        notifications.addObserver(
            self, selector: #selector(becameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
        chooser.onClose = { [weak self, weak window] in
            guard let self else { return }
            notifications.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
            self.commands.removeAll()
            self.destinations.removeAll()
            self.panel = nil
        }
        refresh()
        chooser.show()
    }

    private static func description(of command: ShortcutCatalog.Entry?, topic: HelpTask?) -> (
        display: String, spoken: String
    ) {
        guard let topic else { return ("", "") }
        guard let command else {
            let text =
                topic.id == "crash"
                ? Strings.text("task.launch", "When TextTank opens")
                : Strings.text("task.unavailable", "Command unavailable")
            return (text, text)
        }
        let path = command.title, item = command.item
        let none = Strings.text("task.unassigned", "No shortcut")
        return (
            path + "   " + (ControlPresentation.shortcut(of: item) ?? none),
            path + ". " + (ControlPresentation.spokenShortcut(of: item) ?? none)
        )
    }
}
