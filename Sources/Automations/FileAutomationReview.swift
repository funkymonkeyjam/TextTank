// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-41–45, 51–53, 67, 70–74, 90–97, 100, 107. Selection only browses.
/// An approval refers to one immutable projection of a particular set of files.
@MainActor final class FileAutomationReview: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let form = FormPanel(
        title: Strings.text("fileAutomation.title", "Review Many Files"), identifier: "fileAutomation",
        size: NSSize(width: 860, height: 680))
    private let rules: [AutomationDefinition]
    private let titles: [String]
    private let openFiles: @MainActor () -> Set<URL>
    private let stillCurrent: @MainActor (AutomationDefinition) -> Bool
    private let rule = NSPopUpButton()
    private let choose = NSButton(
        title: Strings.text("fileAutomation.choose", "Choose Files…"), target: nil, action: nil)
    private let table = NSTableView()
    private let include = NSButton(
        checkboxWithTitle: Strings.text("fileAutomation.include", "Include This File"), target: nil, action: nil)
    private let status = AnnouncingLabel(labelWithString: "")
    private let detail = NSTextView()
    private let before = Page("before", Strings.text("fileAutomation.before", "Original"))
    private let after = Page("after", Strings.text("fileAutomation.after", "Proposed"))
    private let patch = Page("patch", Strings.text("fileAutomation.patch", "Changes"))
    private var files: [FolderReplacement.ReviewedFile] = []
    private var included = Set<Int>()
    private var results: [Int: FolderReplacementOutcome] = [:]
    private var cancellation: FolderSearchCancellation?
    private var finished = false
    private weak var stopControl: NSButton?
    private weak var cancelControl: NSButton?
    private var selectedRule: AutomationDefinition? {
        let index = rule.indexOfSelectedItem
        return rules.indices.contains(index) ? rules[index] : nil
    }

    init(
        rules: [AutomationDefinition], openFiles: @escaping @MainActor () -> Set<URL>,
        stillCurrent: @escaping @MainActor (AutomationDefinition) -> Bool, onClose: @escaping @MainActor () -> Void
    ) {
        let eligible = rules.filter { FolderReplacement.eligible($0) }
        self.rules = eligible
        self.titles = eligible.map { $0.ruleSourceName(in: rules) }
        self.openFiles = openFiles
        self.stillCurrent = stillCurrent
        super.init()
        form.onClose = onClose
    }

    func show(from parent: NSWindow) {
        guard form.acceptsActions, !form.window.isVisible, parent.attachedSheet == nil else { return }
        let focus = parent.firstResponder
        let close = form.onClose
        form.onClose = { [weak self, weak parent, weak focus] in
            self?.cancellation?.cancel()
            if let parent, let focus = focus as? NSView, focus.window === parent { parent.makeFirstResponder(focus) }
            close?()
        }
        form.shouldCloseWindow = { [weak self] in
            guard let self, self.cancellation != nil else { return true }
            self.stop()
            return false
        }
        form.window.contentMinSize = NSSize(width: 710, height: 634)
        form.body.spacing = 8
        let caption = NSTextField(labelWithString: Strings.text("fileAutomation.rule", "Automation"))
        ControlPresentation.label(caption.stringValue, control: rule, caption: caption)
        rule.identifier = .init("fileAutomation.rule")
        rule.addItems(withTitles: titles)
        if !rules.isEmpty { rule.selectItem(at: 0) }
        rule.target = self
        rule.action = #selector(reset)
        rule.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rule.setContentHuggingPriority(.defaultLow, for: .horizontal)
        (rule.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        choose.identifier = .init("fileAutomation.choose")
        choose.setAccessibilityLabel(choose.title)
        choose.target = self
        choose.action = #selector(pick)
        for control in [rule, choose, include] {
            control.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        }
        form.add(NSStackView(views: [caption, rule, choose]))
        form.note(
            rules.isEmpty
                ? Strings.text(
                    "fileAutomation.none",
                    "In Manage Automations, choose Document and Captured document. Add a fixed rule such as Trim spaces at line edges. Turn off prompts and preview."
                )
                : String(
                    format: Strings.text(
                        "fileAutomation.help",
                        "Choose up to %@ closed local files. Only the rules run. Check the changes and press Space in the list to include each file."
                    ), Strings.number(FolderReplacement.reviewFileLimit)))
        let list = configureTable()
        form.add(list)
        let information = Self.scroll(
            detail, key: "detail", label: Strings.text("fileAutomation.detail", "Selected file path and result"))
        information.heightAnchor.constraint(equalToConstant: 62).isActive = true
        form.add(information)
        include.identifier = .init("fileAutomation.include")
        include.target = self
        include.action = #selector(toggle)
        status.identifier = .init("fileAutomation.status")
        status.setAccessibilityLabel(Strings.text("fileAutomation.status", "File review status"))
        form.add(NSStackView(views: [include, status]))
        let pair = NSStackView(views: [before.stack, after.stack])
        pair.distribution = .fillEqually
        pair.alignment = .top
        before.stack.heightAnchor.constraint(equalTo: pair.heightAnchor).isActive = true
        after.stack.heightAnchor.constraint(equalTo: pair.heightAnchor).isActive = true
        form.add(pair)
        form.add(patch.stack)
        NSLayoutConstraint.activate([
            list.heightAnchor.constraint(greaterThanOrEqualToConstant: 85),
            pair.heightAnchor.constraint(equalTo: patch.stack.heightAnchor),
            pair.heightAnchor.constraint(equalTo: list.heightAnchor, constant: 30)
        ])
        let cancel = form.button(
            Strings.text("fileAutomation.cancel", "Cancel"), identifier: "fileAutomation.cancel", cancel: true
        ) { [weak self] in
            guard let self else { return }
            if self.cancellation != nil { self.stop() } else { self.form.close() }
        }
        let stopButton = form.button(Strings.text("fileAutomation.stop", "Stop"), identifier: "fileAutomation.stop") {
            [weak self] in self?.stop()
        }
        let review = form.button(
            Strings.text("fileAutomation.review", "Review Writes…"), identifier: "fileAutomation.review"
        ) { [weak self] in self?.confirm() }
        stopControl = stopButton
        cancelControl = cancel
        let order: [NSView] = [rule, choose, table, detail, include]
        form.cycleTab(through: order + before.controls + after.controls + patch.controls + [cancel, stopButton, review])
        let cycle = form.window.localKeyDown
        form.window.localKeyDown = { [weak self] event in
            if cycle?(event) == true { return true }
            guard let self, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                return false
            }
            if event.keyCode == 53, self.cancellation != nil {
                self.stop()
                return true
            }
            if event.keyCode == 49, self.form.window.firstResponder === self.table {
                if !event.isARepeat { self.toggle() }
                return true
            }
            return false
        }
        reset()
        form.window.initialFirstResponder = rules.isEmpty ? cancel : rule
        form.show(parent: parent)
    }

    private func configureTable() -> NSScrollView {
        table.identifier = .init("fileAutomation.files")
        table.setAccessibilityLabel(Strings.text("fileAutomation.files", "Files and review decisions"))
        table.setAccessibilityHelp(
            Strings.text("fileAutomation.toggle", "Press Space to include or exclude the selected file."))
        table.rowHeight = 28
        table.allowsEmptySelection = false
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for (key, title) in [
            ("path", Strings.text("fileAutomation.path", "File")),
            ("state", Strings.text("fileAutomation.state", "Status"))
        ] {
            let column = NSTableColumn(identifier: .init(key))
            column.title = title
            column.width = key == "path" ? 410 : 196
            column.resizingMask = key == "path" ? .autoresizingMask : []
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        return scroll
    }

    private static func scroll(_ view: NSTextView, key: String, label: String) -> NSScrollView {
        view.identifier = .init("fileAutomation." + key)
        view.setAccessibilityLabel(label)
        view.isRichText = false
        view.isEditable = false
        view.isSelectable = true
        view.writingToolsBehavior = .none
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textContainerInset = NSSize(width: 6, height: 5)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = view
        return scroll
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let value =
            column?.identifier.rawValue == "path"
            ? WorkspaceReferencePresentation.singleLine(files[row].url.path) : state(row)
        let field = NSTextField(labelWithString: value)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = value
        return field
    }

    private func state(_ row: Int) -> String {
        if let result = results[row] {
            return result.status == .conflict
                ? Strings.text("fileAutomation.changed", "Changed since review") : result.status.displayName
        }
        guard files[row].canApply else { return Strings.text("fileAutomation.skipped", "Skipped") }
        if finished { return Strings.text("fileAutomation.excluded", "Excluded") }
        return included.contains(row)
            ? Strings.text("fileAutomation.included", "Included") : Strings.text("fileAutomation.off", "Not included")
    }

    func tableViewSelectionDidChange(_ notification: Notification) { displaySelection() }

    private func displaySelection() {
        let row = table.selectedRow
        let file = files.indices.contains(row) ? files[row] : nil
        if let file {
            let path = WorkspaceReferencePresentation.singleLine(file.url.path)
            detail.string = [path, results[row]?.message ?? file.message].joined(separator: "\n")
        } else {
            detail.string = ""
        }
        detail.scrollToBeginningOfDocument(nil)
        before.show(file?.before ?? "")
        after.show(file?.after ?? "")
        patch.show(file?.patch ?? "")
        update()
    }

    private func update() {
        let idle = cancellation == nil
        let row = table.selectedRow
        rule.isEnabled = idle && !rules.isEmpty && !finished
        choose.isEnabled = rule.isEnabled
        include.isEnabled = idle && !finished && files.indices.contains(row) && files[row].canApply
        include.state = included.contains(row) ? .on : .off
        include.setAccessibilityLabel(
            Strings.formAction(
                include.title, scope: files.indices.contains(row) ? files[row].url.lastPathComponent : form.window.title
            ))
        form.setActionEnabled("fileAutomation.stop", cancellation?.isCancelled == false)
        form.setActionEnabled("fileAutomation.cancel", idle)
        form.setActionEnabled("fileAutomation.review", idle && !included.isEmpty && !finished)
        if idle && !files.isEmpty && !finished {
            status.stringValue = String(
                format: Strings.text("fileAutomation.count", "%@ included out of %@. No files written."),
                Strings.count(included.count, .file), Strings.number(files.count))
        }
    }

    @objc private func toggle() {
        let row = table.selectedRow
        guard include.isEnabled, files.indices.contains(row), files[row].canApply, form.window.attachedSheet == nil
        else {
            update()
            return
        }
        if !included.insert(row).inserted { included.remove(row) }
        table.reloadData(forRowIndexes: [row], columnIndexes: [1])
        update()
    }

    @objc private func reset() {
        guard cancellation == nil, !finished else { return }
        files.removeAll()
        included.removeAll()
        table.reloadData()
        rule.toolTip = rule.title
        status.stringValue =
            rules.isEmpty
            ? Strings.text("fileAutomation.noRules", "No eligible automation.")
            : Strings.text("fileAutomation.empty", "Choose files to preview changes.")
        displaySelection()
    }

    @objc private func pick() {
        guard choose.isEnabled, form.window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.prompt = Strings.text("fileAutomation.pick", "Review")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.resolvesAliases = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: form.window) { [weak self] response in
            guard let self, self.form.acceptsActions else { return }
            if response == .OK { self.preview(panel.urls) } else { self.form.window.makeFirstResponder(self.choose) }
        }
    }

    func preview(_ urls: [URL]) {
        guard form.acceptsActions, choose.isEnabled, let selectedRule else { return }
        reset()
        guard !urls.isEmpty, urls.count <= FolderReplacement.reviewFileLimit else {
            status.stringValue = String(
                format: Strings.text("fileAutomation.limit", "Choose between 1 and %@ files. Nothing changed."),
                Strings.number(FolderReplacement.reviewFileLimit))
            return
        }
        guard stillCurrent(selectedRule) else {
            stale()
            return
        }
        let flag = begin(Strings.text("fileAutomation.loading", "Checking files…"))
        let excluded = openFiles()
        Task {
            let rows = await Task.detached(priority: .userInitiated) {
                await FolderReplacement.reviewFiles(urls, rule: selectedRule, excluding: excluded, cancellation: flag)
            }.value
            guard form.acceptsActions else { return }
            cancellation = nil
            if flag.isCancelled || rows.isEmpty {
                reset()
                status.stringValue = Strings.text(
                    "fileAutomation.stopped", "Review stopped. Choose files to try again. No files written.")
                form.window.makeFirstResponder(choose)
                return
            }
            guard stillCurrent(selectedRule) else {
                stale()
                return
            }
            files = rows
            table.reloadData()
            table.selectRowIndexes([0], byExtendingSelection: false)
            displaySelection()
            form.window.makeFirstResponder(table)
        }
    }

    private func stale() {
        reset()
        status.stringValue = Strings.text(
            "fileAutomation.stale", "Automation changed. Close and reopen this review. No files written.")
        form.window.makeFirstResponder(rule)
    }

    private func begin(_ message: String) -> FolderSearchCancellation {
        let flag = FolderSearchCancellation()
        cancellation = flag
        status.stringValue = message
        update()
        form.window.makeFirstResponder(stopControl)
        return flag
    }

    private func stop() {
        guard let cancellation else { return }
        cancellation.cancel()
        status.stringValue = Strings.text("fileAutomation.stopping", "Stopping… Wait for results before quitting.")
        update()
    }

    func cancelForQuit() -> Bool {
        guard cancellation == nil else {
            stop()
            return false
        }
        form.close()
        return true
    }

    private func confirm() {
        guard form.window.attachedSheet == nil, let selectedRule, cancellation == nil, !finished, !included.isEmpty
        else { return }
        guard stillCurrent(selectedRule) else {
            stale()
            return
        }
        let indices = included.sorted()
        let action =
            indices.count == 1
            ? Strings.text("fileAutomation.single", "Replace File")
            : Strings.text("fileAutomation.write", "Replace Files")
        let review = FormPanel(
            title: action, identifier: "fileAutomation.confirm",
            size: NSSize(width: 580, height: 365))
        review.window.contentMinSize = NSSize(width: 530, height: 310)
        let prompt = NSTextField(
            wrappingLabelWithString: String(
                format: Strings.text("fileAutomation.check", "Replace %@ on disk with the reviewed changes?"),
                Strings.count(indices.count, .file)))
        prompt.font = .preferredFont(forTextStyle: .headline)
        review.add(prompt)
        let destinations = NSTextView()
        review.add(
            Self.scroll(
                destinations, key: "destinations",
                label: Strings.text("fileAutomation.destinations", "Files to replace on disk")))
        destinations.string = indices.map { WorkspaceReferencePresentation.singleLine(files[$0].url.path) }.joined(
            separator: "\n")
        review.note(
            Strings.text(
                "fileAutomation.warning",
                "Each file is written separately. Stop keeps completed writes. Editor Undo can’t reverse them. Find → Find in Folder → Review Backups lets you restore the original bytes of one file while keeping its current metadata."
            ))
        let back = review.button(
            Strings.text("fileAutomation.back", "Go Back"), identifier: "fileAutomation.back", cancel: true
        ) { [weak review] in review?.close() }
        let write = review.button(
            action, identifier: "fileAutomation.write"
        ) { [weak self, weak review] in
            guard let self, let review, review.acceptsActions, self.form.acceptsActions else { return }
            review.close()
            guard self.stillCurrent(selectedRule) else {
                self.stale()
                return
            }
            self.apply(indices)
        }
        write.hasDestructiveAction = true
        review.cycleTab(through: [destinations, back, write])
        review.window.localKeyEquivalent = { $0.keyCode == 36 || $0.keyCode == 76 }
        let cycle = review.window.localKeyDown
        review.window.localKeyDown = { $0.keyCode == 36 || $0.keyCode == 76 || cycle?($0) == true }
        review.window.initialFirstResponder = back
        review.onClose = { [weak self] in self?.form.window.makeFirstResponder(self?.table) }
        review.show(parent: form.window)
    }

    private func apply(_ indices: [Int]) {
        let targets = indices.map { files[$0] }
        let flag = begin(Strings.text("fileAutomation.writing", "Writing files… Stop keeps completed writes."))
        let check = liveFileExclusions(openFiles)
        Task {
            let outcomes = await Task.detached(priority: .userInitiated) {
                FolderReplacement.applyReviewed(targets, cancellation: flag, openFiles: check)
            }.value
            guard form.acceptsActions else { return }
            cancellation = nil
            finished = true
            if let cancelControl {
                let done = Strings.text("fileAutomation.done", "Done")
                cancelControl.title = done
                cancelControl.setAccessibilityLabel(Strings.formAction(done, scope: form.window.title))
                cancelControl.cell?.setAccessibilityLabel(Strings.formAction(done, scope: form.window.title))
            }
            for (index, outcome) in zip(indices, outcomes) { results[index] = outcome }
            let count = outcomes.filter { $0.status == .replaced }.count
            status.stringValue =
                count == 0
                ? Strings.text(
                    "fileAutomation.noConfirmedWrites", "No replacements confirmed. Check each file’s result.")
                : String(
                    format: Strings.text(
                        "fileAutomation.results", "Replaced %@ of %@. See Find → Find in Folder → Review Backups."),
                    Strings.number(count), Strings.count(targets.count, .file))
            table.reloadData()
            table.selectRowIndexes([indices[0]], byExtendingSelection: false)
            displaySelection()
            form.window.makeFirstResponder(table)
        }
    }

    /// Bound each layout, including files with one extremely long line. Paging
    /// changes only the visible section. The worker retains all reviewed bytes.
    @MainActor private final class Page: NSObject {
        let stack = NSStackView()
        private let title: String
        private let caption = NSTextField(labelWithString: "")
        private let text = NSTextView()
        private let prev = NSButton(
            title: Strings.text("fileAutomation.previous", "Previous"), target: nil, action: nil)
        private let next = NSButton(title: Strings.text("fileAutomation.next", "Next"), target: nil, action: nil)
        private var pages = [NSRange]()
        private var source: NSString = ""
        private var index = 0
        var controls: [NSView] { [text, prev, next] }

        init(_ key: String, _ name: String) {
            title = name
            super.init()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            caption.font = .preferredFont(forTextStyle: .headline)
            for (button, suffix) in [(prev, "previous"), (next, "next")] {
                button.identifier = .init("fileAutomation." + key + "." + suffix)
                button.target = self
                button.action = #selector(turn(_:))
                button.setAccessibilityLabel(Strings.formAction(button.title, scope: name))
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
            }
            let header = NSStackView(views: [caption, NSView(), prev, next])
            let scroll = FileAutomationReview.scroll(text, key: key, label: name)
            for view in [header, scroll] as [NSView] {
                stack.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        func show(_ value: String) {
            source = value as NSString
            pages.removeAll(keepingCapacity: true)
            var start = 0
            while start < source.length {
                var end = min(start + 8192, source.length)
                if end < source.length {
                    if (0xd800...0xdbff).contains(source.character(at: end - 1)) { end -= 1 }
                    // Bound lookaround even for a malicious run of combining marks.
                    // For a cluster longer than the window, fall back to a scalar boundary.
                    var offset = end - 256
                    var stop = min(source.length, end + 256)
                    if (0xdc00...0xdfff).contains(source.character(at: offset)) { offset -= 1 }
                    if (0xd800...0xdbff).contains(source.character(at: stop - 1)) { stop += 1 }
                    let sample = source.substring(with: NSRange(location: offset, length: stop - offset)) as NSString
                    let cluster = sample.rangeOfComposedCharacterSequence(at: end - offset)
                    if cluster.location > 0 { end = offset + cluster.location }
                    if source.character(at: end - 1) == 13 && source.character(at: end) == 10 { end -= 1 }
                }
                pages.append(NSRange(location: start, length: end - start))
                start = end
            }
            index = 0
            refresh()
        }

        @objc private func turn(_ button: NSButton) {
            let target = index + (button === next ? 1 : -1)
            guard pages.indices.contains(target) else { return }
            index = target
            refresh()
            text.window?.makeFirstResponder(text)
            Announce.say(caption.stringValue, from: text.window)
        }

        private func refresh() {
            prev.isEnabled = index > 0
            next.isEnabled = index + 1 < pages.count
            prev.isHidden = pages.count <= 1
            next.isHidden = pages.count <= 1
            caption.stringValue =
                pages.count <= 1
                ? title
                : String(
                    format: Strings.text("fileAutomation.page", "%@ · %@ of %@"), title, Strings.number(index + 1),
                    Strings.number(pages.count))
            text.string = pages.isEmpty ? "" : source.substring(with: pages[index])
            text.setSelectedRange(NSRange(location: 0, length: 0))
            text.scrollToBeginningOfDocument(nil)
        }
    }
}
