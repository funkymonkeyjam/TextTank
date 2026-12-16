import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import UniformTypeIdentifiers

extension AutomationDefinition.Step.Kind {
    /// One line shown in the Configure Rule dialog for the selected kind.
    var guidance: String {
        switch self {
        case .reuseRules:
            return Strings.text(
                "rules.reuse.help",
                "Only the linked rules process this text. This automation controls input and output. Later changes to those rules apply here too."
            )
        case .removeListMarkers:
            return
                "Removes a leading -, * or • and the spaces after it. Leading numbers stay, because “2 eggs” is a quantity."
        case .removeBlankLines:
            return
                "Drops lines that are empty or hold only spaces and tabs. The text must use one kind of line ending; mixed endings are refused."
        case .sortLines:
            return
                "Sorts by character code: capitals come before lowercase and accented letters after z. Use Sort lines in locale order for dictionary order. Mixed line endings are refused."
        case .sortLinesLocalized:
            return
                "Sorts as Finder does in your language: case and accents are secondary, and numbers inside a line sort by value. Mixed line endings are refused."
        case .deduplicateLines:
            return
                "Keeps the first of each identical line and drops later repeats. Leave this rule out when repeated rows should stay. Mixed line endings are refused."
        case .replaceRegex:
            return
                "Uses the Find bar’s Boost regular expressions. Use $1, $2 and so on for captured groups. Leave Replace with empty to delete matches."
        case .replaceLiteral:
            return
                "Replaces exact, case-sensitive text. Leave Replace with empty to remove it. Special characters are ordinary text."
        case .clearLinesEqualTo, .clearLinesContaining, .clearLinesStartingWith:
            return
                "Matches literal, case-sensitive text. A matching line becomes empty and stays in place; add Remove empty lines afterward to drop it."
        case .trimWhitespace:
            return
                "Removes spaces and tabs, including no-break spaces, from both ends of every line. Spacing inside a line is kept."
        case .clearLinesMatching:
            return
                "A regular expression. Only a match covering the entire line empties it; the line stays in place. Add Remove empty lines afterward to drop it."
        case .clearMarkdownHeadings:
            return
                "Empties lines that start with one to six # marks and a space. The emptied line stays in place; add Remove empty lines afterward to drop it."
        case .removeMarkdownFormatting:
            return
                "Removes emphasis marks and code ticks and replaces a link with its label. A mark that has no partner is left as typed."
        case .removeCheckboxMarkers:
            return "Removes a leading checkbox such as ☐, ☑, [ ] or [x]. The rest of the line is kept."
        case .removeNoteReferences:
            return
                "Removes references such as “(Note 2)” or “see Notes 1 and 3”. Other text in parentheses is kept."
        case .keepMarkedListRows:
            return
                "Keeps only rows that start with a bullet or checkbox. Any other non-blank row must be a # heading or a label ending in a colon, or the run stops with nothing changed. A list with no marked rows is left as it is."
        }
    }
}

extension AutomationDefinition {
    /// Manager position disambiguates identical names for this working copy. Links store the identity.
    func ruleSourceName(in workflows: [AutomationDefinition]) -> String {
        let position = workflows.firstIndex { $0.id == id } ?? workflows.count
        let visible = name.unicodeScalars.prefix(160).map { scalar in
            scalar.escaped(
                asASCII: scalar.properties.isBidiControl || scalar.properties.generalCategory == .control
                    || scalar.properties.generalCategory == .lineSeparator
                    || scalar.properties.generalCategory == .paragraphSeparator)
        }.joined()
        return "\(position + 1). " + visible + (name.unicodeScalars.count > 160 ? "…" : "")
    }
}

/// A draft-only native rule builder. Testing never invokes inputs, outputs or connectors.
@MainActor
final class AutomationStepEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate,
    NSTextViewDelegate
{
    static let openingInstruction =
        "Paste sample text, then Test Rules. Testing never changes a document or sends reminders."
    static let staleInstruction = "Sample or rules changed. Test again to see the current result."
    private var draft: AutomationDefinition
    private var list: RuleListDraft
    private let savedWorkflows: [AutomationDefinition]
    private let nameField = NSTextField()
    private var preview = RulePreviewState()
    private var previewControl: AutomationRunControl?
    private let form = FormPanel(
        title: "Edit Rules", identifier: "TextTank.Rules", size: NSSize(width: 940, height: 700), layoutContent: false)
    private var window: NSWindow { form.window }
    private static var active: [AutomationStepEditor] = []
    private var completion: ((AutomationDefinition?, [RuleTestCase]) -> Void)?
    private var finished = false
    private var editGeneration = 0
    private let table = NSTableView()
    private let sample = NSTextView(), result = NSTextView()
    private let status = AnnouncingLabel(wrappingLabelWithString: AutomationStepEditor.openingInstruction)
    private lazy var addButton = button("Add Rule…", #selector(addRule), "add")
    private lazy var editButton = button("Edit…", #selector(editRule), "edit")
    private lazy var duplicateButton = button("Duplicate", #selector(duplicateRule), "duplicate")
    private lazy var upButton = button("Move Up", #selector(moveUp), "up")
    private lazy var downButton = button("Move Down", #selector(moveDown), "down")
    private lazy var removeButton = button("Remove", #selector(removeRule), "remove")
    /// Set while the table is brought in line with `list`, so the table's own selection
    /// notifications during a reload do not write back.
    private var syncingSelection = false
    private init(_ definition: AutomationDefinition, savedWorkflows: [AutomationDefinition]) {
        draft = definition
        list = RuleListDraft(definition.steps)
        self.savedWorkflows = savedWorkflows
        super.init()
    }
    @discardableResult static func present(
        _ original: AutomationDefinition, savedWorkflows: [AutomationDefinition] = [], parent: NSWindow? = nil,
        completion: @escaping (AutomationDefinition?) -> Void
    ) -> AutomationStepEditor {
        present(original, savedWorkflows: savedWorkflows, parent: parent, cases: [], comparisonService: nil) {
            revised, _ in completion(revised)
        }
    }
    @discardableResult static func present(
        _ original: AutomationDefinition, savedWorkflows: [AutomationDefinition] = [], parent: NSWindow? = nil,
        cases: [RuleTestCase], comparisonService: CompareService?, availableBytes: Int = RuleTestCase.libraryLimit,
        completion: @escaping (AutomationDefinition?, [RuleTestCase]) -> Void
    ) -> AutomationStepEditor {
        let editor = AutomationStepEditor(original, savedWorkflows: savedWorkflows)
        editor.cases = cases
        editor.availableBytes = availableBytes
        editor.comparisonService = comparisonService
        editor.completion = completion
        editor.form.onClose = { [weak editor] in editor?.finish(nil) }
        active.append(editor)
        editor.build()
        editor.form.show(parent: parent)
        return editor
    }
    private func finish(_ value: AutomationDefinition?) {
        guard !finished else { return }
        finished = true
        cancelPreview()
        form.close()
        let callback = completion
        completion = nil
        Self.active.removeAll { $0 === self }
        invalidateTests()
        callback?(value, value == nil ? [] : cases)
    }
    private func button(_ title: String, _ action: Selector, _ name: String) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.setAccessibilityLabel(Strings.formAction(title, scope: "Edit Rules"))
        b.cell?.setAccessibilityLabel(Strings.formAction(title, scope: "Edit Rules"))
        b.identifier = NSUserInterfaceItemIdentifier("rules." + name)
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }
    private func row(_ views: [NSView], alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = alignment
        stack.distribution = .fill
        stack.spacing = 8
        return stack
    }
    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }
    private func scroll(_ document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = document
        scroll.setContentHuggingPriority(.init(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .vertical)
        scroll.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return scroll
    }
    private func build() {
        // The name is edited in this window, so the title does not repeat a name that may be stale.
        window.title = "Edit Rules"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 860, height: 540)
        guard let content = window.contentView else { return }
        let heading = NSTextField(labelWithString: "Automation name")
        heading.font = .boldSystemFont(ofSize: 16)
        heading.setContentHuggingPriority(.required, for: .horizontal)
        nameField.stringValue = draft.name
        nameField.isEditable = true
        nameField.isSelectable = true
        nameField.isBezeled = true
        ControlPresentation.label("Automation name", control: nameField)
        nameField.setContentHuggingPriority(.init(1), for: .horizontal)
        let note = NSTextField(
            labelWithString:
                "Choose a rule, fill in its fields, then test the result. Changes stay in this draft until you save.")
        note.lineBreakMode = .byTruncatingTail
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rule"))
        column.title = "Processing rules"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = 30
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(editRule)
        table.setAccessibilityLabel("Ordered processing rules")
        let rules = scroll(table)
        let load = button("Load Rules…", #selector(loadRules), "load")
        let export = button("Export Rules…", #selector(exportRules), "export")
        let actions = row([
            addButton, editButton, duplicateButton, upButton, downButton, removeButton, spacer(), load, export
        ])
        var panes: [NSView] = [], paneScrolls: [NSScrollView] = []
        for (text, title, editable) in [
            (sample, "Sample input — paste text to test", true), (result, "Test result — read only", false)
        ] {
            text.isRichText = false
            text.isEditable = editable
            text.isSelectable = true
            text.allowsUndo = editable
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.isAutomaticQuoteSubstitutionEnabled = false
            text.isAutomaticDashSubstitutionEnabled = false
            text.minSize = .zero
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.isVerticallyResizable = true
            text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            text.setAccessibilityLabel(editable ? "Sample input" : "Test result")
            let label = NSTextField(labelWithString: title)
            let textScroll = scroll(text)
            let pane = NSStackView(views: [label, textScroll])
            pane.orientation = .vertical
            pane.alignment = .leading
            pane.distribution = .fill
            pane.spacing = 6
            textScroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor).isActive = true
            textScroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor).isActive = true
            panes.append(pane)
            paneScrolls.append(textScroll)
        }
        sample.delegate = self
        let paneRow = row(panes, alignment: .top)
        paneRow.distribution = .fillEqually
        paneRow.spacing = 20
        let test = button("Test Rules", #selector(testRules), "test")
        status.identifier = NSUserInterfaceItemIdentifier("rules.status")
        status.setAccessibilityLabel("Test status")
        status.setContentHuggingPriority(.init(1), for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let testRow = row([test, casesButton, status])
        let cancel = button("Cancel", #selector(cancel), "cancel")
        cancel.keyEquivalent = "\u{1b}"
        let save = button("Use These Rules", #selector(save), "use")
        save.keyEquivalent = "\r"
        let body = NSStackView(views: [
            row([heading, nameField]), note, rules, actions, paneRow, testRow, row([spacer(), cancel, save])
        ])
        body.orientation = .vertical
        body.alignment = .leading
        body.distribution = .fill
        body.spacing = 10
        body.translatesAutoresizingMaskIntoConstraints = false
        rulesBody = body
        content.addSubview(body)
        var constraints = [
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            rules.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            paneScrolls[0].heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            // The rule list and the two text panes share whatever height the window has.
            paneScrolls[0].heightAnchor.constraint(equalTo: rules.heightAnchor),
            paneScrolls[1].heightAnchor.constraint(equalTo: paneScrolls[0].heightAnchor),
            status.heightAnchor.constraint(greaterThanOrEqualToConstant: 34)
        ]
        // Every row spans the width of the window.
        for view in body.arrangedSubviews {
            constraints.append(view.leadingAnchor.constraint(equalTo: body.leadingAnchor))
            constraints.append(view.trailingAnchor.constraint(equalTo: body.trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        // Opening shows the rules and the opening instruction; nothing is stale yet.
        cancelPreview()
        syncTable()
        window.layoutIfNeeded()
        for text in [sample, result] {
            if let clip = text.enclosingScrollView?.contentView { text.frame = clip.bounds }
        }
        table.sizeLastColumnToFit()
        // The controls are placed by frame. With an initial first responder set, AppKit does not
        // work out the Tab order by itself, so ask for it: every control is then reachable.
        window.recalculateKeyViewLoop()
        window.initialFirstResponder = nameField
        window.makeFirstResponder(nameField)
        nameField.selectText(nil)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { list.steps.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("rule.cell")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField {
            label = reused
        } else {
            label = NSTextField(labelWithString: "")
            label.identifier = identifier
            label.lineBreakMode = .byTruncatingTail
        }
        let step = list.steps[row]
        label.stringValue = "\(row + 1). \(step.summary)"
        if let source = step.sourceAutomation {
            let item = savedWorkflows.first { $0.id == source }
            label.stringValue += " · " + (item?.ruleSourceName(in: savedWorkflows) ?? "Missing automation")
        }
        label.toolTip = label.stringValue
        return label
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection else { return }
        list.select(table.selectedRow)
        updateButtons()
    }
    private func updateButtons() {
        let selected = list.selected != nil
        editButton.isEnabled = selected
        removeButton.isEnabled = selected
        duplicateButton.isEnabled = list.canDuplicate
        upButton.isEnabled = list.canMoveUp
        downButton.isEnabled = list.canMoveDown
        addButton.isEnabled = list.canAdd
    }
    /// Stops a running test and refuses its late result. Says nothing to the user.
    private func cancelPreview() {
        _ = preview.invalidate()
        previewControl?.cancel()
        previewControl = nil
    }
    /// An edit to the sample or the rules: a result on show, or on its way, no longer describes
    /// them. With nothing shown and nothing running there is nothing to call stale.
    private func markStale() {
        let hadSomething = preview.invalidate()
        previewControl?.cancel()
        previewControl = nil
        guard hadSomething else { return }
        result.string = ""
        status.stringValue = Self.staleInstruction
    }
    func textDidChange(_ notification: Notification) {
        guard let text = notification.object as? NSTextView, text === testInput || text === expected else {
            markStale()
            return
        }
        guard showingCases, cases.indices.contains(selectedCase) else { return }
        let refresh = caseControl != nil || !outputs.isEmpty || caseStatus.stringValue != testHint
        invalidateTests()
        cases[selectedCase] = .init(input: testInput.string, expected: expected.string)
        if refresh { updateTests() }
    }
    /// Brings the table, its selection and the buttons in line with `list`.
    private func syncTable() {
        syncingSelection = true
        table.reloadData()
        if let selected = list.selected {
            table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
            table.scrollRowToVisible(selected)
        } else {
            table.deselectAll(nil)
        }
        syncingSelection = false
        updateButtons()
    }
    private func rulesChanged() {
        editGeneration += 1
        syncTable()
        markStale()
    }
    @objc private func addRule() {
        guard list.canAdd, window.attachedSheet == nil else { return }
        let generation = editGeneration
        Self.presentStep(.init(kind: .removeBlankLines), parent: window, workflows: savedWorkflows, current: draft.id) {
            [weak self] step in
            guard let self, !self.finished, self.editGeneration == generation, let step else { return }
            if self.list.add(step) { self.rulesChanged() }
        }
    }
    @objc private func editRule() {
        guard let selected = list.selected, window.attachedSheet == nil else { return }
        let generation = editGeneration
        Self.presentStep(list.steps[selected], parent: window, workflows: savedWorkflows, current: draft.id) {
            [weak self] step in
            guard let self, !self.finished, self.editGeneration == generation, self.list.selected == selected, let step
            else { return }
            if self.list.replaceSelected(with: step) { self.rulesChanged() }
        }
    }
    @objc private func duplicateRule() { if list.duplicateSelected() { rulesChanged() } }
    @objc private func removeRule() { if list.removeSelected() { rulesChanged() } }
    @objc private func moveUp() { if list.moveSelectedUp() { rulesChanged() } }
    @objc private func moveDown() { if list.moveSelectedDown() { rulesChanged() } }
    /// A picker with one item for every rule set, in order. Items are built as menu items, because
    /// `addItem(withTitle:)` removes an earlier item with the same title and two saved automations
    /// may share a name. The item's tag is the rule set's index.
    static func ruleSetPopup(
        saved: [AutomationRuleSet], templates: [AutomationRuleSet], savedPrefix: String = "Saved: "
    )
        -> NSPopUpButton
    {
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 540, height: 28), pullsDown: false)
        for (index, set) in (saved + templates).enumerated() {
            let item = NSMenuItem(
                title: (index < saved.count ? savedPrefix : "Template: ") + set.name, action: nil, keyEquivalent: "")
            item.tag = index
            choices.menu?.addItem(item)
        }
        ControlPresentation.label("Rules to load", control: choices)
        return choices
    }
    /// The rule set the picker's selected item stands for.
    static func selectedRuleSet(in choices: NSPopUpButton, from sets: [AutomationRuleSet]) -> AutomationRuleSet? {
        guard let item = choices.selectedItem, sets.indices.contains(item.tag) else { return nil }
        return sets[item.tag]
    }
    @objc private func loadRules() {
        window.makeFirstResponder(nil)
        let saved: [AutomationRuleSet]
        do {
            saved = try savedWorkflows.map {
                AutomationRuleSet(name: $0.name, steps: try $0.expanded(in: savedWorkflows).steps)
            }
        } catch {
            form.showValidation(error)
            return
        }
        // Templates are bundled rule files, read like an imported one.
        let templates = AutomationTemplates.loadAll()
        let picker = TTAlert()
        picker.messageText = "Load Rules"
        picker.informativeText =
            "Copy rules from any saved automation or template, or import a rule file. Only this draft’s rules are replaced; its name, input, output and shortcuts stay unchanged."
        if !templates.problems.isEmpty {
            picker.informativeText +=
                " Some built-in templates could not be read and are not listed: "
                + templates.problems.joined(separator: "; ")
        }
        picker.addButton(withTitle: "Load Selected").identifier = NSUserInterfaceItemIdentifier("rules.load.selected")
        picker.addButton(withTitle: "Cancel", role: .cancel)
        picker.addButton(withTitle: "Import File…")
        let choices = Self.ruleSetPopup(saved: saved, templates: templates.sets)
        picker.accessoryView = choices
        enum LoadChoice { case load, cancel, importFile }
        guard let response = picker.choice([LoadChoice.load, .cancel, .importFile]), response != .cancel else { return }
        do {
            let selected: AutomationRuleSet
            if response == .importFile {
                let panel = NSOpenPanel()
                panel.title = "Import Processing Rules"
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let imported = try AutomationRuleImport.ruleSets(
                    from: AutomationFileInput.readData(url, limit: SizePolicy.standard.automationRule))
                guard let chosen = imported.fromLibrary ? Self.chooseFromLibrary(imported.sets) : imported.sets.first
                else { return }
                selected = chosen
            } else if response == .load,
                let chosen = Self.selectedRuleSet(in: choices, from: saved + templates.sets)
            {
                selected = chosen
                try selected.validate()
            } else {
                return
            }
            let confirm = TTAlert()
            confirm.messageText = "Replace this draft’s rules?"
            confirm.informativeText =
                String(
                    format: selected.steps.count == 1
                        ? Strings.text(
                            "rules.load.one",
                            "Load %@ rule from ‘%@’. Canceling the builder will still preserve the saved automation.")
                        : Strings.text(
                            "rules.load.other",
                            "Load %@ rules from ‘%@’. Canceling the builder will still preserve the saved automation."),
                    Strings.number(selected.steps.count), selected.name)
            confirm.addButton(withTitle: "Replace Rules").identifier = NSUserInterfaceItemIdentifier(
                "rules.load.replace")
            confirm.addButton(withTitle: "Cancel", role: .cancel)
            if confirm.runModal() == .alertFirstButtonReturn {
                list.replaceAll(with: selected.steps)
                rulesChanged()
            }
        } catch { TTAlert.present(error) }
    }
    /// The chosen file is a whole automation library, not a rule file. Its automations are offered
    /// by name; only the chosen one's rules are taken.
    private static func chooseFromLibrary(_ sets: [AutomationRuleSet]) -> AutomationRuleSet? {
        let picker = TTAlert()
        picker.messageText = "This file is an automation library"
        picker.informativeText =
            "It holds \(sets.count == 1 ? "one automation" : "\(sets.count) automations") rather than a single rule set. Choose the automation whose rules to copy. Its name, input, output, shortcut and destination are not imported."
        picker.addButton(withTitle: "Use Its Rules")
        picker.addButton(withTitle: "Cancel", role: .cancel)
        let choices = ruleSetPopup(saved: sets, templates: [], savedPrefix: "Automation: ")
        picker.accessoryView = choices
        guard picker.runModal() == .alertFirstButtonReturn else { return nil }
        return selectedRuleSet(in: choices, from: sets)
    }
    @objc private func exportRules() {
        window.makeFirstResponder(nil)
        do {
            let data = try AutomationRuleSet(name: nameField.stringValue, steps: expandedRules()).encoded()
            let panel = NSSavePanel()
            panel.title = "Export Processing Rules"
            panel.nameFieldStringValue = "Automation-Rules.json"
            panel.allowedContentTypes = [.json]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
        } catch { TTAlert.present(error) }
    }
    // Test cases are part of this working copy. No test has a document target.
    private var cases: [RuleTestCase] = []
    private var availableBytes = RuleTestCase.libraryLimit
    private lazy var caseCancel = button("Cancel", #selector(cancel), "caseCancel")
    private let caseUndo = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? {
        view === testInput || view === expected ? caseUndo : window.undoManager
    }
    func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString replacement: String?) -> Bool
    {
        guard view === testInput || view === expected, let replacement else { return true }
        let limit = SizePolicy.standard.automationStepPreviewSample
        let value = view.string as NSString
        guard range.location <= value.length, range.length <= value.length - range.location else { return false }
        guard replacement.utf8.count <= limit,
            value.replacingCharacters(in: range, with: replacement).utf8.count <= limit
        else {
            caseStatus.stringValue =
                view === testInput
                ? "The input would exceed 64 KiB. Use a shorter sample."
                : "The expected output would exceed 64 KiB. Use a shorter example."
            return false
        }
        return true
    }
    private var comparisonService: CompareService?
    private var caseControl: AutomationRunControl?
    private var comparison: Task<Void, Never>?
    private var outputs: [String] = []
    private var selectedCase = 0
    private var rulesBody: NSStackView?
    private var casesBody: NSStackView?
    private lazy var casesButton = button("Test Cases", #selector(showCases), "cases")
    private lazy var back = button("Back to Rules", #selector(backToRules), "back")
    private lazy var addCase = button("Add Test", #selector(appendCase), "addCase")
    private lazy var removeCase = button("Remove Test", #selector(deleteCase), "removeCase")
    private lazy var runCases = button("Run All Tests", #selector(runAll), "runCases")
    private lazy var stopCases = button("Stop", #selector(stopTests), "stopCases")
    private lazy var compareCase = button("Compare", #selector(compareOutput), "compareCase")
    private let casePicker = NSPopUpButton()
    private let caseStatus = AnnouncingLabel(wrappingLabelWithString: "")
    private lazy var testInput = NSTextView()
    private lazy var expected = NSTextView()
    private var showingCases: Bool { casesBody?.isHidden == false }
    private var composing: Bool { testInput.hasMarkedText() || expected.hasMarkedText() }

    @objc private func showCases() {
        guard !finished, !showingCases, window.makeFirstResponder(nil), let content = window.contentView else { return }
        if casesBody == nil {
            casePicker.identifier = .init("rules.casePicker")
            casePicker.target = self
            casePicker.action = #selector(pickCase)
            ControlPresentation.label("Test case", control: casePicker)
            casePicker.widthAnchor.constraint(equalToConstant: 210).isActive = true
            removeCase.hasDestructiveAction = true
            let title = NSTextField(labelWithString: "Test Cases")
            title.font = .preferredFont(forTextStyle: .title2)
            let note = NSTextField(
                wrappingLabelWithString:
                    "Use sample text only. Tests use the rules and parameter defaults in this draft. Nothing is sent or applied to a document."
            )
            let privacy = NSTextField(
                wrappingLabelWithString:
                    "To keep changes on this Mac, choose Back to Rules, Use These Rules, then Save. Tests stay out of exports. Cancel discards the entire rule draft."
            )
            privacy.textColor = .secondaryLabelColor
            caseStatus.identifier = .init("rules.caseStatus")
            caseStatus.setAccessibilityLabel("Test case results")
            caseStatus.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
            var panes: [NSView] = []
            for (text, label) in [(testInput, "Test input"), (expected, "Expected output")] {
                text.isRichText = false
                text.isAutomaticQuoteSubstitutionEnabled = false
                text.isAutomaticDashSubstitutionEnabled = false
                text.isAutomaticTextReplacementEnabled = false
                text.isAutomaticSpellingCorrectionEnabled = false
                text.isAutomaticTextCompletionEnabled = false
                text.allowsUndo = true
                text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                text.autoresizingMask = [.width]
                text.isVerticallyResizable = true
                text.textContainer?.widthTracksTextView = true
                text.textContainerInset = NSSize(width: 6, height: 6)
                text.setAccessibilityLabel(label)
                text.delegate = self
                let box = scroll(text)
                let pane = NSStackView(views: [NSTextField(labelWithString: label), box])
                pane.orientation = .vertical
                pane.alignment = .leading
                box.widthAnchor.constraint(equalTo: pane.widthAnchor).isActive = true
                box.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
                panes.append(pane)
            }
            let fields = row(panes, alignment: .top)
            fields.distribution = .fillEqually
            fields.spacing = 16
            panes[0].heightAnchor.constraint(equalTo: panes[1].heightAnchor).isActive = true
            caseCancel.keyEquivalent = "\u{1b}"
            let body = NSStackView(views: [
                row([title, spacer(), back]), note, row([casePicker, addCase, removeCase, spacer()]),
                fields, row([runCases, stopCases, compareCase, spacer()]), caseStatus, privacy,
                row([spacer(), caseCancel])
            ])
            body.orientation = .vertical
            body.alignment = .leading
            body.spacing = 12
            body.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(body)
            for view in body.arrangedSubviews {
                view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
            }
            NSLayoutConstraint.activate([
                body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                body.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
                body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
            ])
            casesBody = body
        }
        rulesBody?.isHidden = true
        casesBody?.isHidden = false
        window.title = "Test Cases"
        loadCase()
        window.layoutIfNeeded()
        for text in [testInput, expected] {
            if let clip = text.enclosingScrollView?.contentView { text.frame = clip.bounds }
        }
        if cases.isEmpty { window.makeFirstResponder(addCase) } else { window.makeFirstResponder(testInput) }
    }

    @objc private func backToRules() {
        guard showingCases, !composing, window.makeFirstResponder(nil) else { return }
        do {
            if !cases.isEmpty { try RuleTestCase.validate(cases) }
            guard cases.reduce(0, { $0 + $1.byteCount }) <= availableBytes else {
                throw AutomationError.invalid(
                    "Tests across all automations exceed 4 MiB. Shorten or remove some examples.")
            }
        } catch {
            caseStatus.stringValue = error.localizedDescription
            return
        }
        invalidateTests()
        casesBody?.isHidden = true
        rulesBody?.isHidden = false
        window.title = "Edit Rules"
        form.window.localKeyDown = nil
        window.recalculateKeyViewLoop()
        window.makeFirstResponder(casesButton)
    }

    private func invalidateTests() {
        caseControl?.cancel()
        caseControl = nil
        comparison?.cancel()
        comparison = nil
        outputs = []
    }

    @objc private func stopTests() {
        invalidateTests()
        updateTests(message: "Testing stopped. Run again to check the results.")
    }

    private func loadCase() {
        caseUndo.removeAllActions()
        let fields: [NSView] = cases.isEmpty ? [] : [testInput, expected]
        form.cycleTab(
            through: [back, casePicker, addCase, removeCase] + fields + [runCases, stopCases, compareCase, caseCancel])
        let value = cases.indices.contains(selectedCase) ? cases[selectedCase] : nil
        testInput.string = value?.input ?? ""
        expected.string = value?.expected ?? ""
        for text in [testInput, expected] {
            text.isEditable = value != nil
            text.isSelectable = value != nil
            text.scrollToBeginningOfDocument(nil)
        }
        updateTests()
    }

    @objc private func pickCase() {
        guard !composing, cases.indices.contains(casePicker.indexOfSelectedItem) else {
            casePicker.selectItem(at: selectedCase)
            return
        }
        comparison?.cancel()
        selectedCase = casePicker.indexOfSelectedItem
        loadCase()
    }

    @objc private func appendCase() {
        guard !composing, cases.count < RuleTestCase.maximumCount else { return }
        invalidateTests()
        selectedCase = cases.count
        cases.append(.init(input: "", expected: ""))
        loadCase()
        window.makeFirstResponder(testInput)
    }

    @objc private func deleteCase() {
        guard !composing, cases.indices.contains(selectedCase) else { return }
        invalidateTests()
        cases.remove(at: selectedCase)
        selectedCase = max(0, min(selectedCase, cases.count - 1))
        loadCase()
        window.makeFirstResponder(addCase)
    }

    private let testHint =
        "Choose Run All Tests to check exact text, including spaces and line endings. Each field can hold up to 64 KiB."
    private func updateTests(message: String? = nil) {
        let ready = !outputs.isEmpty && outputs.count == cases.count
        let differences = ready ? cases.indices.filter { !cases[$0].expected.utf8.elementsEqual(outputs[$0].utf8) } : []
        casePicker.removeAllItems()
        for i in cases.indices {
            let label = differences.contains(i) ? "Test \(i + 1) — Different" : "Test \(i + 1) — Passed"
            casePicker.addItem(withTitle: ready ? label : "Test \(i + 1)")
        }
        if !cases.isEmpty { casePicker.selectItem(at: selectedCase) }
        casePicker.isEnabled = !cases.isEmpty
        addCase.isEnabled = cases.count < RuleTestCase.maximumCount
        removeCase.isEnabled = !cases.isEmpty
        runCases.isEnabled = !cases.isEmpty && caseControl == nil
        stopCases.isEnabled = caseControl != nil
        compareCase.isEnabled = differences.contains(selectedCase) && comparisonService != nil
        if let message {
            caseStatus.stringValue = message
        } else if cases.isEmpty {
            caseStatus.stringValue = "Choose Add Test to enter an example and its expected output."
        } else if caseControl != nil {
            caseStatus.stringValue = "Testing rules…"
        } else if !ready {
            caseStatus.stringValue = testHint
        } else if differences.contains(selectedCase) {
            let a = cases[selectedCase].expected.utf8, b = outputs[selectedCase].utf8
            let byte = zip(a, b).prefix(while: { $0 == $1 }).count + 1
            caseStatus.stringValue =
                "\(cases.count - differences.count) of \(cases.count) passed. Test \(selectedCase + 1) differs at byte \(byte). Choose Compare to review the result."
        } else {
            caseStatus.stringValue =
                "\(cases.count - differences.count) of \(cases.count) passed. Test \(selectedCase + 1) matches exactly."
        }
    }

    private func expandedRules() throws -> [AutomationDefinition.Step] {
        var value = draft
        value.steps = list.steps
        return try value.expanded(in: savedWorkflows).steps
    }

    @objc private func runAll() {
        guard showingCases, !composing, !cases.isEmpty, caseControl == nil else { return }
        invalidateTests()
        let steps: [AutomationDefinition.Step]
        do { steps = try expandedRules() } catch {
            updateTests(message: error.localizedDescription)
            return
        }
        let control = AutomationRunControl(), examples = cases
        caseControl = control
        updateTests()
        let deliver: @MainActor @Sendable (Result<[String], Error>) -> Void = { [weak self] outcome in
            guard let self, self.caseControl === control, !self.finished else { return }
            self.caseControl = nil
            do {
                self.outputs = try outcome.get()
                guard !self.composing else {
                    self.invalidateTests()
                    self.updateTests()
                    return
                }
                self.updateTests()
            } catch {
                self.updateTests(message: error.localizedDescription)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result { try RuleTestCase.run(examples, steps: steps, control: control) }
            MainRunLoop.perform { deliver(outcome) }
        }
    }

    @objc private func compareOutput() {
        guard !composing, compareCase.isEnabled, let service = comparisonService,
            outputs.indices.contains(selectedCase)
        else { return }
        comparison?.cancel()
        let index = selectedCase, wanted = cases[index].expected, actual = outputs[index]
        comparison = Task { [weak self] in
            do {
                let left = try TextSnapshot(
                    bytes: Data(wanted.utf8), source: .freeText(UUID()), label: "Test \(index + 1) — Expected")
                let right = try TextSnapshot(
                    bytes: Data(actual.utf8), source: .freeText(UUID()), label: "Test \(index + 1) — Actual")
                _ = try await service.open(
                    original: .snapshot(left), modified: .snapshot(right), allowsPatchFileExport: false)
            } catch {
                if !Task.isCancelled { self?.caseStatus.stringValue = CompareService.message(error) }
            }
        }
    }

    @objc private func testRules() {
        window.makeFirstResponder(nil)
        previewControl?.cancel()
        previewControl = nil
        result.string = ""
        let token = preview.begin()
        // The rules alone are tested; the name field plays no part until Use These Rules.
        let input = sample.string
        let steps: [AutomationDefinition.Step]
        do { steps = try expandedRules() } catch {
            _ = preview.finish(token)
            status.stringValue = error.localizedDescription
            return
        }
        guard input.utf8.count <= SizePolicy.standard.automationStepPreviewSample else {
            _ = preview.finish(token)
            status.stringValue =
                "Use a sample of at most \(SizePolicy.describe(SizePolicy.standard.automationStepPreviewSample))."
            return
        }
        let control = AutomationRunControl()
        previewControl = control
        status.stringValue = "Testing rules using saved parameter defaults…"
        let deliver: @MainActor @Sendable (Result<String, Error>) -> Void = { [weak self] outcome in
            guard let self, self.preview.finish(token) else { return }
            self.previewControl = nil
            switch outcome {
            case .success(let text):
                self.result.string = text
                self.status.stringValue =
                    "Test passed using saved parameter defaults. No document or external output was changed."
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<String, Error> = Result {
                try AutomationDefinition.testRules(steps, sample: input, control: control)
            }
            // Delivered through the run loop, so the result also arrives while a modal started from a
            // main-queue block is open.
            MainRunLoop.perform { deliver(outcome) }
        }
    }
    @objc private func save() {
        guard !showingCases else { return }
        window.makeFirstResponder(nil)
        var candidate = draft
        candidate.name = nameField.stringValue
        candidate.steps = list.steps
        do {
            try candidate.validate()
            _ = try expandedRules()
            draft = candidate
            cancelPreview()
            finish(candidate)
        } catch {
            status.stringValue = error.localizedDescription
            nameField.setAccessibilityHelp(error.localizedDescription)
            window.makeFirstResponder(nameField)
        }
    }
    @objc private func cancel() {
        finish(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }
    static func presentStep(
        _ initial: AutomationDefinition.Step, parent: NSWindow? = nil,
        workflows: [AutomationDefinition] = [], current: UUID? = nil,
        completion: @escaping (AutomationDefinition.Step?) -> Void
    ) {
        let fields = RuleFields(initial, workflows: workflows, current: current)
        fields.present(parent: parent, completion: completion)
    }

}

@MainActor private final class RuleFields: NSObject {
    private let initial: AutomationDefinition.Step
    private let form = FormPanel(title: "Configure Rule", identifier: "rule", size: NSSize(width: 650, height: 460))
    private let kind = NSPopUpButton(), find = NSTextField(), replacement = NSTextField()
    private var accepted = false
    private let findTitle = NSTextField(labelWithString: "Text to match")
    private let guidance = NSTextField(wrappingLabelWithString: "")
    private let askFind = NSButton(checkboxWithTitle: "Ask for this text when running", target: nil, action: nil)
    private let askReplacement = NSButton(
        checkboxWithTitle: "Ask for replacement when running", target: nil, action: nil)
    private let source = NSPopUpButton()
    private let sourceRow = NSStackView()
    init(_ initial: AutomationDefinition.Step, workflows: [AutomationDefinition], current: UUID?) {
        self.initial = initial
        super.init()
        source.identifier = .init("rule.source")
        source.target = self
        source.action = #selector(changed)
        source.addItem(withTitle: Strings.text("rules.reuse.choose", "Choose an automation"))
        for workflow in workflows where workflow.id != current {
            let item = NSMenuItem(title: workflow.ruleSourceName(in: workflows), action: nil, keyEquivalent: "")
            item.representedObject = workflow.id
            source.menu?.addItem(item)
            if workflow.id == initial.sourceAutomation { source.select(item) }
        }
    }
    private var selected: AutomationDefinition.Step.Kind {
        AutomationDefinition.Step.Kind.allCases[kind.indexOfSelectedItem]
    }
    func present(parent: NSWindow?, completion: @escaping (AutomationDefinition.Step?) -> Void) {
        form.retainPresentationOwner(self)
        // One menu item for every kind, in `allCases` order, so the selected index is the kind.
        for value in AutomationDefinition.Step.Kind.allCases {
            kind.menu?.addItem(NSMenuItem(title: value.label, action: nil, keyEquivalent: ""))
        }
        kind.selectItem(at: AutomationDefinition.Step.Kind.allCases.firstIndex(of: initial.kind)!)
        kind.identifier = .init("rule.kind")
        kind.target = self
        kind.action = #selector(changed)
        ControlPresentation.label("Rule", control: kind)
        find.stringValue = initial.find ?? ""
        replacement.stringValue = initial.replacement ?? ""
        ControlPresentation.label(AutomationDefinition.Step.Kind.replacementTitle, control: replacement)
        ControlPresentation.label("Ask for match text when running this rule", control: askFind)
        ControlPresentation.label("Ask for replacement when running this rule", control: askReplacement)
        askFind.state = initial.askForFind == true ? .on : .off
        askReplacement.state = initial.askForReplacement == true ? .on : .off
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for (title, control) in [
            (NSTextField(labelWithString: "Rule"), kind as NSView), (findTitle, find),
            (NSTextField(labelWithString: AutomationDefinition.Step.Kind.replacementTitle), replacement)
        ] {
            ControlPresentation.label(
                control.accessibilityLabel() ?? title.stringValue, control: control, caption: title)
            title.widthAnchor.constraint(equalToConstant: 100).isActive = true
            control.widthAnchor.constraint(equalToConstant: 420).isActive = true
            stack.addArrangedSubview(NSStackView(views: [title, control]))
        }
        let caption = NSTextField(labelWithString: Strings.text("rules.reuse.source", "Rules from"))
        ControlPresentation.label(
            Strings.text("rules.reuse.sourceLabel", "Automation that supplies the rules"), control: source,
            caption: caption)
        caption.widthAnchor.constraint(equalToConstant: 100).isActive = true
        source.widthAnchor.constraint(equalToConstant: 420).isActive = true
        sourceRow.addArrangedSubview(caption)
        sourceRow.addArrangedSubview(source)
        stack.addArrangedSubview(sourceRow)
        guidance.widthAnchor.constraint(equalToConstant: 530).isActive = true
        stack.addArrangedSubview(askFind)
        stack.addArrangedSubview(askReplacement)
        stack.addArrangedSubview(guidance)
        stack.frame = NSRect(x: 0, y: 0, width: 550, height: 260)
        form.add(stack)
        changed()
        form.onClose = { [weak self] in if self?.accepted == false { completion(nil) } }
        let save = form.button("Save Rule", identifier: "rule.save") {
            guard self.form.commitEditing() else { return }
            var step = AutomationDefinition.Step.configured(
                kind: self.selected, find: self.find.stringValue,
                replacement: self.replacement.stringValue, askForFind: self.askFind.state == .on,
                askForReplacement: self.askReplacement.state == .on, from: self.initial)
            if self.selected == .reuseRules {
                step.sourceAutomation = self.source.selectedItem?.representedObject as? UUID
            }
            do {
                try step.validate()
                self.accepted = true
                self.form.close()
                completion(step)
            } catch { self.form.showValidation(error, field: self.selected == .reuseRules ? self.source : self.find) }
        }
        save.keyEquivalent = "\r"
        let cancel = form.button("Cancel", identifier: "rule.cancel", cancel: true) { self.form.close() }
        form.window.contentMinSize = NSSize(width: 600, height: 420)
        form.cycleTab(through: [kind, source, find, replacement, askFind, askReplacement, save, cancel])
        form.window.initialFirstResponder = kind
        form.show(parent: parent)
    }
    @objc private func changed() {
        form.clearValidation()
        let selected = selected
        sourceRow.isHidden = selected != .reuseRules
        source.isEnabled = selected == .reuseRules
        find.isEnabled = selected.acceptsFind
        askFind.isEnabled = selected.acceptsFind
        replacement.isEnabled = selected.acceptsReplacement
        askReplacement.isEnabled = selected.acceptsReplacement
        findTitle.stringValue = selected.findTitle
        ControlPresentation.label(selected.findTitle, control: find)
        guidance.stringValue =
            selected == .reuseRules && source.numberOfItems <= 1
            ? Strings.text(
                "rules.reuse.empty",
                "Add another automation in Manage Automations first. Then choose it here to reuse its rules.")
            : selected.guidance
        kind.setAccessibilityHelp(guidance.stringValue)
    }
}
