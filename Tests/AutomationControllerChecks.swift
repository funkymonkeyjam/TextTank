@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch

final class AutomationToolbarHost: NSObject, NSToolbarDelegate {
    let controller: AutomationController
    init(_ controller: AutomationController) { self.controller = controller }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("TextTank.Automations")]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("TextTank.Automations")]
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        identifier.rawValue == "TextTank.Automations" ? controller.makeToolbarItem() : nil
    }
}

final class Audit24RecoverySpy: NSObject {
    var attempts: [Int] = []
    override func attemptRecovery(fromError error: Error, optionIndex: Int) -> Bool {
        attempts.append(optionIndex)
        return true
    }
}

@main @MainActor struct AutomationControllerChecks {
    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    static func typeKeys(_ text: String, in window: NSWindow) {
        for character in text {
            let value = String(character)
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: value, charactersIgnoringModifiers: value,
                isARepeat: false, keyCode: 0)!
            window.sendEvent(event)
        }
    }
    static func ruleKeyboardCheck() -> (Bool, Bool, AutomationDefinition.Step?) {
        var actionSent = false, fieldsEnabled = false, acted = false
        let deadline = Date().addingTimeInterval(5)
        let timerAction0: @MainActor @Sendable () -> Void = {
            guard let modal = presentedFormWindow, let content = modal.contentView else { return }
            if Date() > deadline {
                NSApp.abortModal()
                return
            }
            guard !acted else { return }
            let views = descendants(content)
            guard let popup = views.compactMap({ $0 as? NSPopUpButton }).first,
                let save = views.compactMap({ $0 as? NSButton }).first(where: { $0.identifier?.rawValue == "rule.save" }
                )
            else { return }
            acted = true
            popup.selectItem(at: AutomationDefinition.Step.Kind.allCases.firstIndex(of: .replaceLiteral)!)
            if let action = popup.action { actionSent = NSApp.sendAction(action, to: popup.target, from: popup) }
            let fields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
            guard fields.count == 2 else {
                NSApp.abortModal()
                return
            }
            fieldsEnabled = fields.allSatisfy { $0.isEnabled }
            guard fieldsEnabled else {
                NSApp.abortModal()
                return
            }
            fields[0].selectText(nil)
            typeKeys("[salt]", in: modal)
            fields[1].selectText(nil)
            typeKeys("2 eggs", in: modal)
            save.performClick(nil)
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { timerAction0() }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let result = capturedStep(.init(kind: .removeBlankLines), timeout: 5)
        timer.invalidate()
        return (actionSent, fieldsEnabled, result)
    }
    static func modalKeyboardChecks(_ controller: AutomationController) throws {
        var stage = 0, nameAccepted = false, sampleAccepted = false, reentryBlocked = false, timedOut = false
        var nestedRule: (Bool, Bool, AutomationDefinition.Step?) = (false, false, nil)
        let deadline = Date().addingTimeInterval(8)
        let timerAction1: @MainActor @Sendable () -> Void = {
            guard let window = presentedFormWindow, let content = window.contentView else { return }
            let views = descendants(content)
            if Date() > deadline {
                timedOut = true
                window.performClose(nil)
                return
            }
            switch stage {
            case 0:
                guard let create = button("automation.create", in: views) else { return }
                stage = 1
                create.performClick(nil)
            case 1:
                guard let name = field("automation.settings.name", in: views),
                    let use = button("automation.settings.save", in: views)
                else { return }
                name.selectText(nil)
                typeKeys("Keyboard Recipe", in: window)
                window.makeFirstResponder(nil)
                nameAccepted = name.stringValue == "Keyboard Recipe" && name.isEditable
                let manager = FormPanel.visible.first { $0.window.identifier?.rawValue == "automation.manager" }
                controller.manage()
                reentryBlocked =
                    FormPanel.visible.filter { $0.window.identifier?.rawValue == "automation.manager" }.count == 1
                    && FormPanel.visible.first { $0.window.identifier?.rawValue == "automation.manager" } === manager
                stage = 2
                use.performClick(nil)
            case 2:
                guard let rules = button("automation.rules", in: views), rules.isEnabled else { return }
                stage = 3
                rules.performClick(nil)
            case 3:
                guard let sample = textView("Sample input", in: views), let cancel = button("rules.cancel", in: views)
                else { return }
                window.makeFirstResponder(sample)
                typeKeys("2 eggs", in: window)
                sampleAccepted = sample.string == "2 eggs" && window.firstResponder === sample
                nestedRule = ruleKeyboardCheck()
                stage = 4
                cancel.performClick(nil)
            case 4:
                guard let cancel = button("automation.manager.cancel", in: views) else { return }
                stage = 5
                cancel.performClick(nil)
            default: break
            }
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { timerAction1() }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        controller.manage()
        waitForModelessForms(timeout: 8)
        timer.invalidate()
        check(!timedOut && stage == 5, "native Create Automation and Rules modeless chain completed")
        check(nameAccepted, "Create Automation name accepts dispatched keyboard events")
        check(sampleAccepted, "Sample Input accepts dispatched keyboard events")
        check(reentryBlocked, "management reentry keeps the same single owned manager")
        check(nestedRule.0, "nested rule popup dispatch reaches retained controller target")
        check(nestedRule.1, "changing rule kind enables find and replacement fields")
        check(
            nestedRule.2?.kind == .replaceLiteral && nestedRule.2?.find == "[salt]"
                && nestedRule.2?.replacement == "2 eggs",
            "nested Save Rule commits keyboard-entered find and replacement")
    }
    /// Runs `body`, which presents a modal, with a timer in modal mode. `act` is called on every tick
    /// until it returns true; a modal still open at the deadline is aborted and reported.
    static func drivingModal<T>(
        timeout: TimeInterval, _ act: @escaping (NSWindow, [NSView]) -> Bool, _ body: () throws -> T
    ) rethrows -> (value: T, acted: Bool, timedOut: Bool) {
        var acted = false, timedOut = false
        let deadline = Date().addingTimeInterval(timeout)
        let timerAction2: @MainActor @Sendable () -> Void = {
            guard let modal = presentedFormWindow, let content = modal.contentView else { return }
            if Date() > deadline {
                timedOut = true
                NSApp.abortModal()
                return
            }
            if !acted { acted = act(modal, descendants(content)) }
        }
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { timerAction2() }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let priorForms = Set(FormPanel.visible.map(ObjectIdentifier.init))
        let value = try body()
        waitForModelessForms(timeout: timeout, excluding: priorForms)
        return (value, acted, timedOut)
    }
    static func drivingAdvanced(
        timeout: TimeInterval, controller: AutomationController, commit: Bool,
        _ act: @escaping (NSWindow, [NSView]) -> Bool
    ) -> (value: Void, acted: Bool, timedOut: Bool) {
        MainActor.assumeIsolated {
            let route = ManagerChildRoute(
                managerID: "automation.manager", openerID: "automation.json", childID: "automation.json", commit: commit
            )
            return drivingModal(
                timeout: timeout,
                { window, views in
                    MainActor.assumeIsolated { route.step(window, views: views) { _ = act(window, views) } }
                }
            ) { controller.manageAdvanced() }
        }
    }
    static func capturedRules(_ original: AutomationDefinition, timeout: TimeInterval) -> AutomationDefinition? {
        var result: AutomationDefinition?
        let before = Set(FormPanel.visible.map(ObjectIdentifier.init))
        AutomationStepEditor.present(original) { result = $0 }
        waitForModelessForms(timeout: timeout, excluding: before)
        return result
    }
    static func capturedStep(_ original: AutomationDefinition.Step, timeout: TimeInterval) -> AutomationDefinition.Step?
    {
        var result: AutomationDefinition.Step?
        let before = Set(FormPanel.visible.map(ObjectIdentifier.init))
        AutomationStepEditor.presentStep(original, parent: presentedFormWindow) { result = $0 }
        waitForModelessForms(timeout: timeout, excluding: before)
        return result
    }
    static func button(_ identifier: String, in views: [NSView]) -> NSButton? {
        views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == identifier }
    }
    struct RuleListState: Equatable { var rows: Int, selected: Int, up: Bool, down: Bool }
    /// F253: the rule list of the rule builder, driven through its real buttons.
    static func ruleListChecks() {
        func literal(_ find: String) -> AutomationDefinition.Step {
            .init(kind: .replaceLiteral, find: find, replacement: find.uppercased())
        }
        var definition = AutomationDefinition.recipeFixture
        definition.steps = [literal("a"), literal("b"), literal("c")]
        var trail: [RuleListState] = [], nestedSaved = false
        var keyLoopClosed = false, keyLoopReaches = false, defaultAndCancel = false
        let edited = drivingModal(
            timeout: 10,
            { modal, views in
                guard let table = views.compactMap({ $0 as? NSTableView }).first,
                    let use = button("rules.use", in: views),
                    let add = button("rules.add", in: views), let duplicate = button("rules.duplicate", in: views),
                    let up = button("rules.up", in: views),
                    let down = button("rules.down", in: views), let remove = button("rules.remove", in: views)
                else { return false }
                @MainActor func note() {
                    trail.append(
                        RuleListState(
                            rows: table.numberOfRows, selected: table.selectedRow, up: up.isEnabled,
                            down: down.isEnabled))
                }
                note()
                duplicate.performClick(nil)
                note()
                down.performClick(nil)
                note()
                down.performClick(nil)
                note()
                down.performClick(nil)
                note() // already last: the disabled button does nothing
                up.performClick(nil)
                note()
                table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                note()
                remove.performClick(nil)
                note()
                // Add Rule opens the nested Configure Rule dialog; accept its default rule.
                nestedSaved = nestedModal({ _, fields in
                    button("rule.save", in: fields)?.performClick(nil)
                }) { add.performClick(nil) }
                note()
                up.performClick(nil)
                note()
                // G400: Tab reaches every control of this hand-framed window and comes back round.
                var view = modal.initialFirstResponder, reached: [NSView] = []
                while let current = view, reached.count < 200, !reached.contains(where: { $0 === current }) {
                    reached.append(current)
                    view = current.nextKeyView
                }
                keyLoopClosed = view != nil && view === modal.initialFirstResponder
                keyLoopReaches = [use, add, remove, up].allSatisfy { control in reached.contains { $0 === control } }
                defaultAndCancel =
                    use.keyEquivalent == "\r" && button("rules.cancel", in: views)?.keyEquivalent == "\u{1b}"
                use.performClick(nil)
                return true
            }
        ) { capturedRules(definition, timeout: 10) }
        check(
            keyLoopClosed && keyLoopReaches,
            "the rule editor's Tab order starts at its first field, reaches its buttons and closes into a loop")
        check(defaultAndCancel, "the rule editor has Return and Escape buttons")
        check(
            edited.acted && !edited.timedOut && nestedSaved,
            "rule builder buttons were driven and Add Rule accepted the nested default rule")
        let expectedTrail = [
            RuleListState(rows: 3, selected: 0, up: false, down: true),
            RuleListState(rows: 4, selected: 1, up: true, down: true),
            RuleListState(rows: 4, selected: 2, up: true, down: true),
            RuleListState(rows: 4, selected: 3, up: true, down: false),
            RuleListState(rows: 4, selected: 3, up: true, down: false),
            RuleListState(rows: 4, selected: 2, up: true, down: true),
            RuleListState(rows: 4, selected: 1, up: true, down: true),
            RuleListState(rows: 3, selected: 1, up: true, down: true),
            RuleListState(rows: 4, selected: 3, up: true, down: false),
            RuleListState(rows: 4, selected: 2, up: true, down: true)
        ]
        check(
            trail == expectedTrail,
            "duplicate, move, remove and add keep the row count, the selection and the Move buttons in step")
        // G387: a prompt flag that is off is left out of the rule the Configure Rule dialog returns.
        check(
            edited.value?.steps == [literal("a"), literal("a"), .init(kind: .removeBlankLines), literal("c")],
            "Use These Rules returns the rules in the edited order")
        check(
            edited.value?.id == definition.id && edited.value?.name == definition.name
                && edited.value?.input == definition.input && edited.value?.output == definition.output,
            "rule-list editing leaves identity, name, input and output alone")
        let cancelled = drivingModal(
            timeout: 10,
            { _, views in
                guard let remove = button("rules.remove", in: views), let cancel = button("rules.cancel", in: views)
                else { return false }
                remove.performClick(nil)
                cancel.performClick(nil)
                return true
            }
        ) { capturedRules(definition, timeout: 10) }
        check(
            cancelled.acted && !cancelled.timedOut && cancelled.value == nil,
            "Cancel after removing a rule returns no draft")
    }
    /// Runs `trigger`, which opens a modal from inside a modal timer callback, and calls `act` once
    /// with that nested modal. A repeating timer cannot fire again while its own callback is still
    /// running, so the nested modal needs a timer of its own. Returns whether `act` ran.
    @discardableResult
    static func nestedModal(_ act: @escaping (NSWindow, [NSView]) -> Void, _ trigger: () -> Void) -> Bool {
        let outer = presentedFormWindow, deadline = Date().addingTimeInterval(8)
        var acted = false
        let timerAction3: @MainActor @Sendable () -> Void = {
            guard let nested = presentedFormWindow, nested !== outer, let content = nested.contentView else { return }
            if acted || Date() > deadline { return }
            acted = true
            act(nested, descendants(content))
        }
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { timerAction3() }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        trigger()
        while let current = presentedFormWindow, current !== outer, Date() < deadline {
            _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        if let current = presentedFormWindow, current !== outer {
            check(false, "the nested native editor closes through its controls")
            current.performClose(nil)
        }
        timer.invalidate()
        return acted
    }
    static func field(_ identifier: String, in views: [NSView]) -> NSTextField? {
        views.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == identifier }
    }
    static func shows(_ text: String, in views: [NSView]) -> Bool {
        views.contains { ($0 as? NSTextField)?.stringValue == text }
    }
    static func textView(_ label: String, in views: [NSView]) -> NSTextView? {
        views.compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == label }
    }
    /// The OK button of a plain error alert, which has none of the app's own button identifiers.
    static func errorAlertButton(in views: [NSView]) -> NSButton? {
        let buttons = views.compactMap { $0 as? NSButton }
        let ours = buttons.contains {
            guard let identifier = $0.identifier?.rawValue else { return false }
            return identifier.hasPrefix("automation") || identifier.hasPrefix("rule")
        }
        return ours ? nil : buttons.first { $0.title == "OK" && !$0.isHidden }
    }
    static func errorAlertText(in views: [NSView]) -> String {
        views.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
    }
    /// Audit package 15: the automation editor and library dialogs, on their own support directory.
    static func package15Checks(root: URL) throws {
        typealias Step = AutomationDefinition.Step
        let support = root.appendingPathComponent("package15", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("TEXTTANK_SUPPORT_DIRECTORY", support.path, 1)
        defer { setenv("TEXTTANK_SUPPORT_DIRECTORY", root.path, 1) }
        let path = support.appendingPathComponent("Automations.json")
        func stored() throws -> AutomationLibrary { try AutomationLibrary.decode(Data(contentsOf: path)) }
        let controller = AutomationController(editorProvider: { nil }, newDocument: { _ in })
        check(
            (try? stored())?.workflows == [AutomationDefinition.remindersExample],
            "a new installation saves only Add to Reminders")

        Checks.section("G375 pickers keep automations that share a name") {
            var first = AutomationDefinition.recipeFixture, second = AutomationDefinition.recipeFixture
            first.id = UUID()
            second.id = UUID()
            second.steps = [Step(kind: .trimWhitespace)]
            var third = AutomationDefinition.remindersExample
            let initialBytes = try Data(contentsOf: path)
            first.shortcut = nil
            second.shortcut = nil
            third.shortcut = nil
            try controller.persistLibrary(AutomationLibrary(workflows: [first, second, third]))
            controller.manage()
            let managerWindow = try requireValue(FormPanel.frontWindow, "fixture: actual automation manager")
            let table = try requireValue(
                descendants(managerWindow.contentView!).compactMap { $0 as? NSTableView }.first,
                "fixture: actual automation list")
            check(table.numberOfRows == 3, "G375 Manage Automations lists both automations that share a name")
            let identities = (0..<table.numberOfRows).compactMap {
                table.view(atColumn: 0, row: $0, makeIfNecessary: true)?.identifier?.rawValue
            }
            check(
                identities == [first.id.uuidString, second.id.uuidString, third.id.uuidString],
                "G375 each actual manager row carries its own automation identifier, in order")
            button("automation.manager.cancel", in: descendants(managerWindow.contentView!))?.performClick(nil)
            try controller.persistLibrary(AutomationLibrary.decode(initialBytes))
            let saved = [first, second, third].map { AutomationRuleSet(name: $0.name, steps: $0.steps) }
            let templates = AutomationTemplates.loadAll().sets
            try require(templates.count == 3, "fixture: the three bundled templates load")
            let sets = saved + templates
            let choices = AutomationStepEditor.ruleSetPopup(saved: saved, templates: templates)
            check(choices.numberOfItems == sets.count, "G375 Load Rules lists every saved automation and template")
            var mapped = true
            for index in sets.indices {
                choices.selectItem(at: index)
                let chosen = AutomationStepEditor.selectedRuleSet(in: choices, from: sets)
                if chosen?.steps != sets[index].steps || chosen?.name != sets[index].name { mapped = false }
            }
            check(mapped, "G375 every Load Rules item resolves to its own rule set")
            choices.selectItem(withTitle: "Template: Recipe ingredient cleanup")
            check(
                AutomationStepEditor.selectedRuleSet(in: choices, from: sets)?.steps
                    == (try AutomationTemplates.load("recipe-ingredient-cleanup")).steps,
                "G375 the last template is reachable when two saved automations share a name")
            check(
                choices.itemArray.prefix(3).allSatisfy { $0.title.hasPrefix("Saved: ") }
                    && choices.itemArray.dropFirst(3).allSatisfy { $0.title.hasPrefix("Template: ") },
                "G375 saved automations and templates keep their prefixes")
        }

        Checks.section("G386 rule guidance") {
            let kinds = Step.Kind.allCases
            check(
                kinds.allSatisfy { !$0.guidance.isEmpty && !$0.guidance.contains("below") },
                "G386 every rule kind has guidance and none points below the dialog")
            check(
                Set(kinds.map(\.guidance)).count == kinds.count - 2,
                "G386 guidance is specific to the kind (the three literal line rules share one)")
            check(
                [Step.Kind.removeBlankLines, .sortLines, .sortLinesLocalized, .deduplicateLines].allSatisfy {
                    $0.guidance.contains("line ending")
                }, "G386 the rules that refuse mixed line endings say so")
            check(
                Step.Kind.clearMarkdownHeadings.guidance.contains("stays in place"),
                "G386 the heading rule says the emptied line stays")
            var patternTitle = false, literalTitle = false, patternGuidance = false
            let configured = drivingModal(
                timeout: 8,
                { _, views in
                    guard let popup = views.compactMap({ $0 as? NSPopUpButton }).first,
                        let cancel = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Cancel" })
                    else { return false }
                    literalTitle = shows("Text to match", in: views) && !shows("Pattern", in: views)
                    popup.selectItem(at: kinds.firstIndex(of: .clearLinesMatching)!)
                    if let action = popup.action { NSApp.sendAction(action, to: popup.target, from: popup) }
                    patternTitle = shows("Pattern", in: views) && !shows("Text to match", in: views)
                    patternGuidance = shows(Step.Kind.clearLinesMatching.guidance, in: views)
                    cancel.performClick(nil)
                    return true
                }
            ) { capturedStep(Step(kind: .clearLinesEqualTo, find: "x"), timeout: 8) }
            check(
                configured.acted && !configured.timedOut && configured.value == nil,
                "the Configure Rule dialog was driven and cancelled")
            check(
                literalTitle && patternTitle, "G386 the text field is titled Pattern only for the pattern rule")
            check(patternGuidance, "G386 the dialog shows the selected kind's own guidance")
        }

        Checks.section("rule builder: opening, layout, test and accept") {
            var definition = AutomationDefinition.recipeFixture
            definition.name = ""
            definition.steps = [
                Step(kind: .replaceLiteral, find: "x", replacement: "y", askForReplacement: true),
                Step(kind: .trimWhitespace)
            ]
            var stage = 0, openingStatus = "", openingResult = "x", title = "", rowText = ""
            var resizable = false, grew = false, unambiguous = false, clear = false
            var testedStatus = "", testedResult = "", staleStatus = "", staleResult = "x", untouchedStatus = ""
            var nameError = "", addedNested = false, rowCountAfterAdd = 0
            let edited = drivingModal(
                timeout: 20,
                { modal, views in
                    guard let table = views.compactMap({ $0 as? NSTableView }).first,
                        let status = field("rules.status", in: views), let sample = textView("Sample input", in: views),
                        let result = textView("Test result", in: views), let test = button("rules.test", in: views),
                        let use = button("rules.use", in: views), let add = button("rules.add", in: views),
                        let remove = button("rules.remove", in: views), let load = button("rules.load", in: views),
                        let name = views.compactMap({ $0 as? NSTextField }).first(where: {
                            $0.accessibilityLabel() == "Automation name" && $0.isEditable
                        })
                    else { return false }
                    switch stage {
                    case 0:
                        openingStatus = status.stringValue
                        openingResult = result.string
                        title = modal.title
                        rowText =
                            (table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField)?.stringValue ?? ""
                        resizable = modal.styleMask.contains(.resizable)
                        let rules = table.enclosingScrollView!, pane = sample.enclosingScrollView!
                        modal.layoutIfNeeded()
                        let before = (rules.frame.size, pane.frame.size, result.enclosingScrollView!.frame.size)
                        clear =
                            !remove.convert(remove.bounds, to: nil).intersects(load.convert(load.bounds, to: nil))
                            && before.1.width == before.2.width
                        modal.setContentSize(NSSize(width: 1300, height: 980))
                        modal.layoutIfNeeded()
                        // The window manager clamps a window to its screen (1024×768 in CI),
                        // or to its minimum height without a screen. Drive the same root layout
                        // at the requested content size so the growth assertions do not depend
                        // on the display attached to the machine running this layout check.
                        let root = modal.contentView!, actualFrame = root.frame
                        root.setFrameSize(NSSize(width: 1300, height: 980))
                        root.layoutSubtreeIfNeeded()
                        grew =
                            rules.frame.width > before.0.width + 200 && rules.frame.height > before.0.height + 50
                            && pane.frame.width > before.1.width + 100 && pane.frame.height > before.1.height + 50
                            && sample.frame.width > before.1.width
                        unambiguous = !(modal.contentView?.hasAmbiguousLayout ?? true)
                        root.frame = actualFrame
                        root.layoutSubtreeIfNeeded()
                        // A rule edit with nothing tested yet leaves the opening instruction alone.
                        remove.performClick(nil)
                        untouchedStatus = status.stringValue
                        sample.insertText("  xx  \n", replacementRange: NSRange(location: 0, length: 0))
                        test.performClick(nil)
                        stage = 1
                    case 1:
                        guard !result.string.isEmpty else { return false }
                        testedStatus = status.stringValue
                        testedResult = result.string
                        sample.insertText("more", replacementRange: NSRange(location: 0, length: 0))
                        staleStatus = status.stringValue
                        staleResult = result.string
                        addedNested = nestedModal({ _, nested in button("rule.save", in: nested)?.performClick(nil) }) {
                            add.performClick(nil)
                        }
                        rowCountAfterAdd = table.numberOfRows
                        // The name is still blank: Use These Rules reports it and the builder stays.
                        use.performClick(nil)
                        nameError = status.stringValue
                        check(
                            modal.isVisible && name.accessibilityHelp() == nameError,
                            "DG invalid Rules name stays in the same builder and marks the name")
                        stage = 2
                    case 2:
                        name.selectText(nil)
                        typeKeys("Named in the builder", in: modal)
                        use.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            ) { capturedRules(definition, timeout: 20) }
            check(
                edited.acted && !edited.timedOut && stage == 2, "the rule builder was driven through to Use These Rules"
            )
            check(
                openingStatus == AutomationStepEditor.openingInstruction && openingResult.isEmpty,
                "G385 a freshly opened builder shows the opening instruction, not a stale-result message")
            check(
                untouchedStatus == AutomationStepEditor.openingInstruction,
                "G385 editing rules before any test leaves the opening instruction in place")
            check(title == "Edit Rules", "G383 the builder's title does not repeat a name that may be stale")
            check(
                rowText == "1. Find and replace text  ·  “x” → “y”  ·  asks for the replacement when run",
                "G386 a rule row shows the replacement and the prompt flag")
            check(resizable, "F313 the rule builder window is resizable")
            check(clear, "F313 the rule buttons do not overlap Load Rules and the two text panes are equally wide")
            check(grew, "F313 the rule list and the text panes grow with the window")
            check(unambiguous, "F313 the rule builder layout is not ambiguous")
            check(
                testedResult == "xx\n" && testedStatus.hasPrefix("Test passed"),
                "G383 Test Rules runs the rules although the automation name is blank")
            check(
                staleStatus == AutomationStepEditor.staleInstruction && staleResult.isEmpty,
                "G385 editing the sample after a test clears the result and says it is stale")
            check(addedNested && rowCountAfterAdd == 2, "G379 Add Rule appended the nested default rule")
            check(nameError.contains("needs a name"), "Use These Rules still refuses a blank name")
            check(
                edited.value?.name == "Named in the builder"
                    && edited.value?.steps == [Step(kind: .trimWhitespace), Step(kind: .removeBlankLines)]
                    && edited.value?.id == definition.id && edited.value?.input == definition.input
                    && edited.value?.output == definition.output,
                "G379 Use These Rules returns the edited name and rules and nothing else changed")
        }

        Checks.section("F203 and F70: a failed Save keeps the edit dialog and its work") {
            var library = AutomationLibrary(workflows: [.recipeFixture, .remindersExample])
            library.workflows[0].steps = [Step(kind: .trimWhitespace), Step(kind: .removeBlankLines)]
            // An older file may hold an empty string for "no shortcut".
            library.workflows[1].shortcut = ""
            try controller.persistLibrary(library)
            let seeded = try Data(contentsOf: path)
            let previousMenu = NSApp.mainMenu
            defer { NSApp.mainMenu = previousMenu }
            let menu = NSMenu(title: "Main"), host = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "Edit")
            let taken = NSMenuItem(title: "Taken", action: nil, keyEquivalent: "j")
            taken.keyEquivalentModifierMask = [.command, .option]
            // F70: a Command-Option item with no key must not collide with "no shortcut".
            let keyless = NSMenuItem(title: "Keyless", action: nil, keyEquivalent: "")
            keyless.keyEquivalentModifierMask = [.command, .option]
            submenu.addItem(taken)
            submenu.addItem(keyless)
            host.submenu = submenu
            menu.addItem(host)
            NSApp.mainMenu = menu
            var stage = 0, errorText = "", reopened = false, keptName = "", keptShortcut = "",
                unchangedOnFailure = false
            var settingsWindow: NSWindow?
            let managed = drivingModal(
                timeout: 20,
                { modal, views in
                    switch stage {
                    case 0:
                        guard let rules = button("automation.rules", in: views) else { return false }
                        stage = 1
                        rules.performClick(nil)
                    case 1:
                        guard let remove = button("rules.remove", in: views), let use = button("rules.use", in: views)
                        else { return false }
                        stage = 2
                        remove.performClick(nil)
                        use.performClick(nil)
                    case 2:
                        guard let edit = button("automation.edit", in: views), edit.isEnabled else { return false }
                        stage = 3
                        edit.performClick(nil)
                    case 3:
                        guard let save = button("automation.settings.save", in: views),
                            let name = field("automation.settings.name", in: views),
                            let shortcut = field("automation.settings.shortcut", in: views)
                        else { return false }
                        settingsWindow = modal
                        name.selectText(nil)
                        typeKeys("Renamed after rule edits", in: modal)
                        shortcut.selectText(nil)
                        typeKeys("j", in: modal)
                        stage = 4
                        save.performClick(nil)
                    case 4:
                        guard let save = button("automation.settings.save", in: views),
                            let name = field("automation.settings.name", in: views),
                            let shortcut = field("automation.settings.shortcut", in: views),
                            shortcut.accessibilityHelp() != nil
                        else { return false }
                        errorText = shortcut.accessibilityHelp() ?? ""
                        reopened =
                            modal === settingsWindow && modal.title == "Edit Automation" && NSApp.modalWindow == nil
                        keptName = name.stringValue
                        keptShortcut = shortcut.stringValue
                        unchangedOnFailure = (try? Data(contentsOf: path)) == seeded
                        modal.makeFirstResponder(nil)
                        shortcut.stringValue = ""
                        stage = 5
                        save.performClick(nil)
                    case 5:
                        guard let save = button("automation.manager.save", in: views), save.isEnabled else {
                            return false
                        }
                        stage = 6
                        save.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            ) { controller.manage() }
            check(
                managed.acted && !managed.timedOut && stage == 6,
                "the Edit Automation chain was driven to its second Save")
            check(
                errorText.contains("Command-Option-J is already assigned"),
                "a shortcut taken by an application command is refused on Save")
            check(reopened, "F203 after the error the same modeless Edit Automation form stays open")
            check(
                keptName == "Renamed after rule edits" && keptShortcut == "j",
                "F203 the typed name and shortcut are still in the fields")
            check(unchangedOnFailure, "F203 the failed Save left the stored library untouched")
            let after = try stored()
            check(
                after.workflows[0].name == "Renamed after rule edits"
                    && after.workflows[0].steps == [Step(kind: .removeBlankLines)]
                    && after.workflows[0].id == library.workflows[0].id,
                "F203 the second Save stores the new name together with the rule edits made before the error")
            check(after.workflows[0].shortcut == nil, "F70 a blank shortcut field is stored as no shortcut")
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
            let first = (object?["workflows"] as? [[String: Any]])?.first
            check(
                first?["name"] as? String == "Renamed after rule edits" && first?["shortcut"] == nil,
                "F70 the stored automation has no shortcut key at all")
            check(
                after.workflows[1] == library.workflows[1],
                "F70 an empty-string shortcut on another automation does not collide with a keyless menu command")
            check(NSApp.modalWindow == nil, "no modal session is left open after Edit Automation")
        }

        Checks.section("G384 Create Automation goes through the settings step") {
            let before = try Data(contentsOf: path), countBefore = try stored().workflows.count
            var stage = 0, settingsShown = false, unsavedAtSettings = false, unsavedAfterDeclining = false
            let created = drivingModal(
                timeout: 20,
                { modal, views in
                    switch stage {
                    case 0:
                        guard let create = button("automation.create", in: views) else { return false }
                        stage = 1
                        create.performClick(nil)
                    case 1:
                        guard let use = button("automation.settings.save", in: views),
                            let name = field("automation.settings.name", in: views),
                            let shortcut = field("automation.settings.shortcut", in: views)
                        else { return false }
                        name.selectText(nil)
                        typeKeys("Created through settings", in: modal)
                        shortcut.selectText(nil)
                        typeKeys("q", in: modal)
                        modal.makeFirstResponder(nil)
                        settingsShown =
                            modal.title == "New Automation" && name.stringValue == "Created through settings"
                        unsavedAtSettings = (try? Data(contentsOf: path)) == before
                        stage = 2
                        use.performClick(nil)
                    case 2:
                        guard let save = button("automation.manager.save", in: views), save.isEnabled else {
                            return false
                        }
                        stage = 3
                        save.performClick(nil)
                    case 3:
                        guard button("automation.settings.saveEmpty", in: views) != nil,
                            let cancel = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Cancel" })
                        else { return false }
                        stage = 4
                        cancel.performClick(nil)
                    case 4:
                        guard let save = button("automation.manager.save", in: views), save.isEnabled else {
                            return false
                        }
                        unsavedAfterDeclining = (try? Data(contentsOf: path)) == before
                        stage = 5
                        save.performClick(nil)
                    case 5:
                        guard let confirm = button("automation.settings.saveEmpty", in: views) else { return false }
                        stage = 6
                        confirm.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            ) { controller.manage() }
            check(created.acted && !created.timedOut && stage == 6, "the Create Automation chain was driven to Save")
            check(
                settingsShown,
                "G384 Add opens editable automation settings before any saved-library change")
            check(unsavedAtSettings, "G384 using new settings changes only the manager working copy")
            check(unsavedAfterDeclining, "G384 declining to save an automation with no rules saves nothing")
            let after = try stored()
            check(
                after.workflows.count == countBefore + 1 && after.workflows.last?.name == "Created through settings"
                    && after.workflows.last?.shortcut == "q" && after.workflows.last?.steps == []
                    && after.workflows.last?.input == .document && after.workflows.last?.output == .editor,
                "G384 explicit manager Save stores the new automation with its chosen settings")
            let saved = try Data(contentsOf: path)
            stage = 0
            let abandoned = drivingModal(
                timeout: 20,
                { _, views in
                    switch stage {
                    case 0:
                        guard let create = button("automation.create", in: views) else { return false }
                        stage = 1
                        create.performClick(nil)
                    case 1:
                        guard let cancel = button("automation.settings.cancel", in: views) else { return false }
                        stage = 2
                        cancel.performClick(nil)
                    case 2:
                        guard let cancel = button("automation.manager.cancel", in: views), cancel.isEnabled else {
                            return false
                        }
                        stage = 3
                        cancel.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            ) { controller.manage() }
            check(
                try abandoned.acted && !abandoned.timedOut && Data(contentsOf: path) == saved,
                "G384 Cancel in the settings dialog of a new automation saves nothing")
        }

        Checks.section("G364 and G381: Advanced JSON, Insert Example and Restore Default Automations") {
            try controller.persistLibrary(AutomationLibrary(workflows: []))
            let empty = try Data(contentsOf: path)
            var stage = 0, initialJSON = "", referenceText = "", helpShown = false
            var afterFirst: AutomationLibrary?, afterSecond: AutomationLibrary?
            let advanced = drivingAdvanced(
                timeout: 20, controller: controller, commit: false,
                { _, views in
                    guard let json = textView("Automation library JSON", in: views),
                        let example = button("automation.json.example", in: views),
                        let cancel = button("automation.json.cancel", in: views)
                    else { return false }
                    switch stage {
                    case 0:
                        stage = 1
                        initialJSON = json.string
                        referenceText = textView("Rule kinds reference", in: views)?.string ?? ""
                        helpShown = shows(AutomationDefinition.advancedHelp, in: views)
                        example.performClick(nil)
                    case 1:
                        stage = 2
                        afterFirst = try? AutomationLibrary.decode(Data(json.string.utf8))
                        example.performClick(nil)
                    case 2:
                        stage = 3
                        afterSecond = try? AutomationLibrary.decode(Data(json.string.utf8))
                        cancel.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            )
            check(advanced.acted && !advanced.timedOut && stage == 3, "the Advanced JSON dialog was driven")
            check(
                (try? AutomationLibrary.decode(Data(initialJSON.utf8)))?.workflows.isEmpty == true,
                "G364 an empty library is shown as an empty library, not pre-filled with the example")
            check(
                afterFirst?.workflows.count == 1
                    && afterFirst?.workflows[0].name == AutomationDefinition.insertableExample().name
                    && afterFirst?.workflows[0].steps == AutomationDefinition.insertableExample().steps
                    && afterFirst?.workflows[0].id != RetiredFactoryAutomation.id,
                "G364 Insert Example adds a general example automation, not the retired recipe, to the JSON")
            check(
                afterSecond?.workflows.count == 2 && afterSecond?.workflows[0] == afterFirst?.workflows[0]
                    && afterSecond?.workflows[1].id != afterFirst?.workflows[0].id
                    && afterSecond?.workflows[1].steps == afterFirst?.workflows[0].steps,
                "G364 a second Insert Example gets its own identifier")
            check(
                (try Data(contentsOf: path)) == empty, "G364 Insert Example followed by Cancel saves nothing")
            check(
                helpShown && referenceText == AutomationDefinition.ruleKindReference
                    && Step.Kind.allCases.allSatisfy { referenceText.contains($0.rawValue) },
                "G381 the Advanced JSON dialog shows the generated help and every rule kind")
            var correctedDefinition = AutomationDefinition.recipeFixture
            correctedDefinition.name = "Library JSON retry"
            let correctedLibrary = AutomationLibrary(workflows: [correctedDefinition])
            let correctedJSON = String(decoding: try correctedLibrary.encoded(), as: UTF8.self)
            let invalidJSON = "{ keep this invalid JSON draft"
            var jsonStage = 0, nestedJSONError = false, retryKeptDraft = false
            var retryKeptStorage = false, inlineJSONError = false
            var jsonWindow: NSWindow?
            let retryJSON = drivingAdvanced(
                timeout: 20, controller: controller, commit: true,
                { window, views in
                    if jsonStage == 1, window !== jsonWindow {
                        nestedJSONError = true
                        NSApp.abortModal()
                        return false
                    }
                    guard let json = textView("Automation library JSON", in: views),
                        let save = button("automation.json.save", in: views)
                    else { return false }
                    switch jsonStage {
                    case 0:
                        jsonWindow = window
                        json.string = invalidJSON
                        jsonStage = 1
                        save.performClick(nil)
                    case 1:
                        retryKeptDraft = json.string == invalidJSON
                        retryKeptStorage = (try? Data(contentsOf: path)) == empty
                        inlineJSONError = json.accessibilityHelp()?.isEmpty == false
                        json.string = correctedJSON
                        jsonStage = 2
                        save.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            )
            check(
                retryJSON.acted && !retryJSON.timedOut && jsonStage == 2, "F155 JSON retry completes after correction")
            check(retryKeptDraft && retryKeptStorage, "F155 rejected JSON keeps the draft and saved library unchanged")
            check(
                !nestedJSONError && inlineJSONError,
                "F155 invalid library JSON is marked in its editor without a nested error modal")
            check(try stored() == correctedLibrary, "F155 corrected JSON saves only on the explicit second Save")
            var importedDefinition = correctedDefinition
            importedDefinition.id = UUID()
            importedDefinition.name = "Imported library draft"
            let importedLibrary = AutomationLibrary(workflows: [importedDefinition])
            let importURL = path.deletingLastPathComponent().appendingPathComponent("library-import.json")
            let exportURL = path.deletingLastPathComponent().appendingPathComponent("library-export.json")
            try importedLibrary.encoded().write(to: importURL)
            let beforeImport = try Data(contentsOf: path)
            let originalPanels = controller.jsonFilePanels
            defer { controller.jsonFilePanels = originalPanels }
            var chosenImport: URL? = importURL, exportNames: [String] = []
            controller.jsonFilePanels = .init(
                importURL: { chosenImport },
                exportURL: { name in
                    exportNames.append(name)
                    return exportURL
                })
            var fileStage = 0, importedOnlyDraft = false, exportedOnlyDraft = false
            let files = drivingAdvanced(
                timeout: 20, controller: controller, commit: false,
                { _, views in
                    guard let json = textView("Automation library JSON", in: views),
                        let load = button("automation.json.import", in: views),
                        let export = button("automation.json.export", in: views),
                        let cancel = button("automation.json.cancel", in: views)
                    else { return false }
                    switch fileStage {
                    case 0:
                        fileStage = 1
                        load.performClick(nil)
                    case 1:
                        importedOnlyDraft =
                            (try? AutomationLibrary.decode(Data(json.string.utf8))) == importedLibrary
                            && (try? Data(contentsOf: path)) == beforeImport
                        fileStage = 2
                        export.performClick(nil)
                    case 2:
                        exportedOnlyDraft =
                            (try? AutomationLibrary.decode(Data(contentsOf: exportURL))) == importedLibrary
                            && (try? Data(contentsOf: path)) == beforeImport
                        fileStage = 3
                        cancel.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            )
            check(
                files.acted && !files.timedOut && fileStage == 3,
                "F155 Automation Import and Export run through isolated file choices")
            check(
                importedOnlyDraft && exportedOnlyDraft,
                "F155 import and export only change or copy the Automation draft")
            check(
                try Data(contentsOf: path) == beforeImport && stored() == correctedLibrary,
                "F155 Cancel after import and export leaves the saved Automation library untouched")
            check(exportNames == ["TextTank-Automations.json"], "F155 Automation export keeps its documented filename")
            let refusedURL = path.deletingLastPathComponent().appendingPathComponent("library-import-link.json")
            try FileManager.default.createSymbolicLink(at: refusedURL, withDestinationURL: importURL)
            chosenImport = refusedURL
            fileStage = 0
            var refusedDraft = false, clearedImportError = false
            let refusedImport = drivingAdvanced(
                timeout: 20, controller: controller, commit: true,
                { _, views in
                    guard let json = textView("Automation library JSON", in: views),
                        let load = button("automation.json.import", in: views),
                        let save = button("automation.json.save", in: views)
                    else { return false }
                    switch fileStage {
                    case 0:
                        json.string = correctedJSON + "\n "
                        fileStage = 1
                        load.performClick(nil)
                    case 1:
                        refusedDraft =
                            json.string == correctedJSON + "\n "
                            && json.accessibilityHelp()?.isEmpty == false
                            && (try? Data(contentsOf: path)) == beforeImport
                        chosenImport = importURL
                        fileStage = 2
                        load.performClick(nil)
                    case 2:
                        clearedImportError =
                            json.accessibilityHelp() == nil
                            && (try? AutomationLibrary.decode(Data(json.string.utf8))) == importedLibrary
                        fileStage = 3
                        save.performClick(nil)
                        return true
                    default: break
                    }
                    return false
                }
            )
            check(
                refusedImport.acted && !refusedImport.timedOut && refusedDraft,
                "F155 refused symlink import keeps the Automation draft and saved bytes")
            check(clearedImportError, "F155 a corrected import clears the previous inline error")
            check(
                try stored() == importedLibrary
                    && controller.menu().items.contains {
                        $0.representedObject as? String == importedDefinition.id.uuidString
                    }, "F155 explicit imported Save persists and rebuilds the Automation menu")
            check(
                try Data(contentsOf: importURL) == importedLibrary.encoded()
                    && FileManager.default.destinationOfSymbolicLink(atPath: refusedURL.path) == importURL.path,
                "F155 a refused import preserves the link and its target")
            let suggestedRecovery = "Keep this isolated JSON draft and choose Cancel."
            let suggestedError = NSError(
                domain: "Fixture.JSONRecovery", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Fixture JSON operation failed",
                    NSLocalizedRecoverySuggestionErrorKey: suggestedRecovery
                ])
            var suggestionStage = 0, sawNativeSuggestion = false, suggestionSaves = 0
            var suggestionWindow: NSWindow?
            let suggestionDraft = AutomationLibrary(workflows: [])
            let suggestionRun = try drivingModal(
                timeout: 10,
                { window, views in
                    if suggestionStage == 1, window !== suggestionWindow {
                        sawNativeSuggestion = shows(suggestedRecovery, in: views)
                        if let accept = views.compactMap({ $0 as? NSButton }).first(where: { $0.keyEquivalent == "\r" })
                        {
                            accept.performClick(nil)
                        } else {
                            NSApp.abortModal()
                        }
                        return false
                    }
                    guard let save = button("fixture.json.save", in: views),
                        let cancel = button("fixture.json.cancel", in: views)
                    else { return false }
                    if suggestionStage == 0 {
                        suggestionWindow = window
                        suggestionStage = 1
                        MainRunLoop.perform { save.performClick(nil) }
                    } else if suggestionStage == 1 {
                        suggestionStage = 2
                        cancel.performClick(nil)
                        return true
                    }
                    return false
                }
            ) {
                try JSONLibraryEditor.edit(
                    suggestionDraft,
                    configuration: .init(
                        title: "Fixture JSON recovery", information: "Isolated error recovery check.",
                        accessibilityLabel: "Fixture library JSON", exportName: "fixture.json",
                        identifier: "fixture.json", size: NSSize(width: 420, height: 160)),
                    read: { _ in Data() },
                    save: { _ in
                        suggestionSaves += 1
                        throw suggestedError
                    })
            }
            check(
                suggestionRun.acted && !suggestionRun.timedOut && suggestionStage == 2 && suggestionSaves == 1,
                "F155 a shared JSON operation failure returns to its unchanged draft")
            check(
                sawNativeSuggestion,
                "F155 shared JSON errors retain native recovery suggestions even without a recovery attempter")
            let restoreItem = controller.menu().items.first { $0.title == "Restore Default Automations…" }
            check(
                restoreItem != nil && restoreItem?.target === controller
                    && restoreItem.map(controller.validateMenuItem) == true,
                "G364 the Automations menu has an enabled Restore Default Automations command")
            // Keep one edited automation, then restore twice.
            var mine = AutomationDefinition.recipeFixture
            mine.name = "My edited cleanup"
            mine.steps = [Step(kind: .trimWhitespace)]
            try controller.persistLibrary(AutomationLibrary(workflows: [mine]))
            var restoreText = "", restoreButton = ""
            @MainActor func restore(confirming: Bool) -> Bool {
                let run = drivingModal(
                    timeout: 10,
                    { _, views in
                        guard let confirm = button("automation.restore.confirm", in: views),
                            let cancel = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Cancel" })
                        else { return false }
                        restoreText = errorAlertText(in: views)
                        restoreButton = confirm.title
                        (confirming ? confirm : cancel).performClick(nil)
                        return true
                    }
                ) { controller.restoreDefaultAutomations() }
                return run.acted && !run.timedOut
            }
            check(
                try restore(confirming: false) && stored().workflows == [mine],
                "G364 cancelling Restore Default Automations changes nothing")
            check(
                restoreText.contains("Add the default automation?")
                    && restoreText.contains("This adds a new copy of ‘Add to Reminders’ as it ships with this version.")
                    && !restoreText.contains("recipe") && restoreButton == "Add Default",
                "Restore Default Automations names its one automation in whole singular sentences (DS-83, DS-84)")
            check(restore(confirming: true), "Restore Default Automations was confirmed")
            let restored = try stored()
            let presets = AutomationDefinition.firstRunPresets
            check(
                restored.workflows.count == 2 && restored.workflows[0] == mine
                    && restored.workflows[1].name == "Add to Reminders"
                    && restored.workflows.dropFirst().map(\.name) == presets.map(\.name)
                    && restored.workflows.dropFirst().map(\.steps) == presets.map(\.steps)
                    && restored.workflows.dropFirst().map(\.output) == presets.map(\.output),
                "G364 restoring appends the current presets and keeps the edited automation as it was")
            check(
                Set(restored.workflows.map(\.id)).count == 2
                    && restored.workflows.dropFirst().allSatisfy { copy in !presets.contains { $0.id == copy.id } },
                "G364 restored presets get new identifiers")
            check(
                try restore(confirming: true) && stored().workflows.count == 3
                    && Array(stored().workflows.prefix(2)) == restored.workflows,
                "G364 restoring again appends again and overwrites nothing")
        }

        Checks.section("F75 a failed first write does not block the session") {
            let locked = root.appendingPathComponent("package15-locked", isDirectory: true)
            let lockedSupport = locked.appendingPathComponent("support", isDirectory: true)
            let lockedPath = lockedSupport.appendingPathComponent("Automations.json")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
            setenv("TEXTTANK_SUPPORT_DIRECTORY", lockedSupport.path, 1)
            let blocked = AutomationController(editorProvider: { nil }, newDocument: { _ in })
            setenv("TEXTTANK_SUPPORT_DIRECTORY", support.path, 1)
            try require(
                !FileManager.default.fileExists(atPath: lockedPath.path),
                "fixture: the first write of the presets failed")
            check(
                blocked.contextMenu().items.filter { $0.representedObject is String }.count == 1
                    && blocked.menu().items.contains { $0.title == AutomationDefinition.remindersExample.name },
                "F75 the presets are available in memory after a failed first write")
            // Manage reports the failure once, then opens as usual.
            var reports: [String] = [], manageOpened = 0
            @MainActor func manageAndCancel() -> Bool {
                var stage = 0
                let run = drivingModal(
                    timeout: 10,
                    { _, views in
                        if stage == 0, let ok = errorAlertButton(in: views) {
                            stage = 1
                            reports.append(errorAlertText(in: views))
                            ok.performClick(nil)
                            return false
                        }
                        guard let cancel = button("automation.manager.cancel", in: views) else { return false }
                        manageOpened += 1
                        cancel.performClick(nil)
                        return true
                    }
                ) { blocked.manage() }
                return run.acted && !run.timedOut
            }
            check(manageAndCancel() && manageAndCancel(), "Manage Automations opened twice while the folder was locked")
            check(
                reports.count == 1 && reports[0].contains("could not be saved yet") && manageOpened == 2,
                "F75 the failed first write is reported once and Manage Automations still opens")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            var renamed = AutomationLibrary(workflows: AutomationDefinition.firstRunPresets)
            renamed.workflows[0].name = "Saved after the folder was unlocked"
            try blocked.persistLibrary(renamed)
            check(
                (try AutomationLibrary.decode(Data(contentsOf: lockedPath))) == renamed,
                "F75 once the folder is writable the next save succeeds")
            // The other branch: an existing library that cannot be read still blocks every write.
            let unreadable = root.appendingPathComponent("package15-unreadable", isDirectory: true)
            try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
            let unreadablePath = unreadable.appendingPathComponent("Automations.json")
            let damaged = Data("{ not a library".utf8)
            try damaged.write(to: unreadablePath)
            setenv("TEXTTANK_SUPPORT_DIRECTORY", unreadable.path, 1)
            let refusing = AutomationController(editorProvider: { nil }, newDocument: { _ in })
            setenv("TEXTTANK_SUPPORT_DIRECTORY", support.path, 1)
            rejects("F75 an existing unreadable library still refuses every save") {
                try refusing.persistLibrary(renamed)
            }
            check(
                (try Data(contentsOf: unreadablePath)) == damaged
                    && !refusing.contextMenu().items.contains { $0.representedObject is String },
                "F75 an existing unreadable library is never overwritten and no presets are substituted")
        }
        Checks.section("retiring the untouched factory recipe at launch") {
            try retiredFactoryLaunchChecks(root: root, restoring: support)
        }
    }
    /// The launch-time retirement of the recipe automation that earlier builds installed: what is
    /// removed, what is kept, and what a failed or impossible write leaves behind.
    static func retiredFactoryLaunchChecks(root: URL, restoring support: URL) throws {
        defer { setenv("TEXTTANK_SUPPORT_DIRECTORY", support.path, 1) }
        let installed = RetiredFactoryAutomation.definitions
        try require(installed.count == 2, "fixture: the two installed definitions")
        var mine = AutomationDefinition.recipeFixture
        mine.name = installed[1].name
        var counter = 0
        /// A new private support folder holding `bytes` as Automations.json, when given.
        func folder(_ bytes: Data?) throws -> (directory: URL, file: URL) {
            counter += 1
            let directory = root.appendingPathComponent("retired-\(counter)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent("Automations.json")
            if let bytes {
                try bytes.write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            return (directory, file)
        }
        @MainActor func launch(_ directory: URL) -> AutomationController {
            setenv("TEXTTANK_SUPPORT_DIRECTORY", directory.path, 1)
            return AutomationController(editorProvider: { nil }, newDocument: { _ in })
        }
        func listed(_ controller: AutomationController) -> [String] {
            controller.contextMenu().items.compactMap { $0.representedObject as? String }
        }
        /// Identifies the file itself: an atomic replacement changes it even when the bytes match.
        func fileNumber(_ url: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int) ?? -1
        }

        /// The user-immutable flag makes every write in the folder fail, including the save path's
        /// own repair of the folder permissions, which a read-only mode would not survive.
        func setImmutable(_ on: Bool, _ directory: URL) throws {
            guard chflags(directory.path, on ? UInt32(UF_IMMUTABLE) : 0) == 0 else {
                throw CheckStop(description: "fixture: could not change the immutable flag")
            }
        }

        // A new installation.
        let fresh = try folder(nil)
        check(
            try listed(launch(fresh.directory)) == [AutomationDefinition.remindersExample.id.uuidString]
                && AutomationLibrary.decode(Data(contentsOf: fresh.file)).workflows
                    == [AutomationDefinition.remindersExample],
            "a new installation starts with Add to Reminders only")

        // Both installed definitions are retired; the others keep their content and order.
        for factory in installed {
            let before = AutomationLibrary(workflows: [mine, factory, .remindersExample])
            let place = try folder(before.encoded())
            let controller = launch(place.directory)
            let after = try AutomationLibrary.decode(Data(contentsOf: place.file))
            check(
                after.workflows == [mine, .remindersExample]
                    && listed(controller) == after.workflows.map(\.id.uuidString)
                    && !controller.menu().items.contains {
                        ($0.representedObject as? String) == factory.id.uuidString
                    },
                "the untouched ‘\(factory.name)’ is retired at launch and the file rewritten without it")
            check(
                try FileManager.default.contentsOfDirectory(atPath: place.directory.path) == ["Automations.json"]
                    && (FileManager.default.attributesOfItem(atPath: place.file.path)[.posixPermissions] as? Int)
                        == 0o600,
                "the rewritten file is private and no temporary file is left beside it")
            let bytes = try Data(contentsOf: place.file), number = try fileNumber(place.file)
            let again = launch(place.directory)
            check(
                try Data(contentsOf: place.file) == bytes && fileNumber(place.file) == number
                    && listed(again) == after.workflows.map(\.id.uuidString),
                "the next launch finds nothing to retire and does not write the file")
        }
        var legacyShortcut = installed[1]
        legacyShortcut.shortcut = ""
        let legacy = try folder(AutomationLibrary(workflows: [legacyShortcut, .remindersExample]).encoded())
        check(
            try listed(launch(legacy.directory)) == [AutomationDefinition.remindersExample.id.uuidString]
                && AutomationLibrary.decode(Data(contentsOf: legacy.file)).workflows
                    == [AutomationDefinition.remindersExample],
            "an empty stored shortcut is no shortcut, so that item is retired too")

        // Whatever the user changed keeps the automation, and the file is not written.
        var cases: [(String, AutomationDefinition)] = []
        func keeping(_ what: String, _ change: (inout AutomationDefinition) -> Void) {
            var changed = installed[1]
            change(&changed)
            cases.append((what, changed))
        }
        keeping("renamed") { $0.name = "My recipe tidy" }
        keeping("a rule removed") { $0.steps.removeLast() }
        keeping("rules reordered") { $0.steps.swapAt(1, 2) }
        keeping("a shortcut assigned") { $0.shortcut = "k" }
        keeping("removed from the favorites") { $0.pinToToolbar = false }
        keeping("preview turned on") { $0.previewBeforeApply = true }
        keeping("a destination set") { $0.destinationID = "list-identifier" }
        keeping("an independent copy") { $0.id = UUID() }
        let otherContent = AutomationDefinition(
            id: RetiredFactoryAutomation.id, name: "Old name", input: .selection, steps: [], output: .editor)
        cases.append(("other content under the factory identifier", otherContent))
        for (what, definition) in cases {
            let place = try folder(AutomationLibrary(workflows: [definition, .remindersExample]).encoded())
            let bytes = try Data(contentsOf: place.file), number = try fileNumber(place.file)
            let controller = launch(place.directory)
            check(
                try listed(controller).contains(definition.id.uuidString) && Data(contentsOf: place.file) == bytes
                    && fileNumber(place.file) == number,
                "kept at launch, file untouched: \(what)")
        }

        // An empty library stays empty, and a library holding only the item becomes empty: the
        // presets are installed only when no file exists.
        let empty = try folder(AutomationLibrary(workflows: []).encoded())
        let emptyBytes = try Data(contentsOf: empty.file), emptyNumber = try fileNumber(empty.file)
        check(
            try listed(launch(empty.directory)).isEmpty && Data(contentsOf: empty.file) == emptyBytes
                && fileNumber(empty.file) == emptyNumber,
            "an empty library is left as it is")
        let only = try folder(AutomationLibrary(workflows: [installed[0]]).encoded())
        check(
            try listed(launch(only.directory)).isEmpty
                && AutomationLibrary.decode(Data(contentsOf: only.file)).workflows.isEmpty
                && listed(launch(only.directory)).isEmpty
                && AutomationLibrary.decode(Data(contentsOf: only.file)).workflows.isEmpty,
            "a library holding only the retired item becomes an empty library and the presets are not installed again")

        // A file that cannot be read is never touched, even when the item is visible in it.
        var unsupported =
            try JSONSerialization.jsonObject(
                with: AutomationLibrary(workflows: [installed[1], .remindersExample]).encoded()) as! [String: Any]
        unsupported["version"] = 2
        for (what, bytes) in [
            ("a library from a newer version", try JSONSerialization.data(withJSONObject: unsupported)),
            ("damaged JSON", Data(#"{"version":1,"workflows":[{"id":"A931733F-310A-4EBF-9C48-38C59202D586""#.utf8))
        ] {
            let place = try folder(bytes)
            let number = try fileNumber(place.file)
            let controller = launch(place.directory)
            rejects("an unreadable library still refuses a save: \(what)") {
                try controller.persistLibrary(AutomationLibrary(workflows: []))
            }
            check(
                try listed(controller).isEmpty && Data(contentsOf: place.file) == bytes
                    && fileNumber(place.file) == number,
                "an unreadable library is left byte-identical: \(what)")
        }

        // A write that fails leaves the file as it was. The item is gone for the session, nothing
        // is reported, and the next launch that can write finishes the job.
        let locked = try folder(AutomationLibrary(workflows: [mine, installed[1], .remindersExample]).encoded())
        let lockedBytes = try Data(contentsOf: locked.file), lockedNumber = try fileNumber(locked.file)
        try setImmutable(true, locked.directory)
        defer { try? setImmutable(false, locked.directory) }
        let blocked = launch(locked.directory)
        check(
            try Data(contentsOf: locked.file) == lockedBytes && fileNumber(locked.file) == lockedNumber
                && FileManager.default.contentsOfDirectory(atPath: locked.directory.path) == ["Automations.json"],
            "a failed write at launch leaves the file byte-identical")
        check(
            listed(blocked) == [mine.id.uuidString, AutomationDefinition.remindersExample.id.uuidString],
            "after a failed write the retired item is still not offered in this session")
        var alerts = 0, managerOpened = false
        let managed = drivingModal(
            timeout: 10,
            { _, views in
                if let ok = errorAlertButton(in: views) {
                    alerts += 1
                    ok.performClick(nil)
                    return false
                }
                guard let cancel = button("automation.manager.cancel", in: views) else { return false }
                managerOpened = true
                cancel.performClick(nil)
                return true
            }
        ) { blocked.manage() }
        check(
            try managed.acted && !managed.timedOut && managerOpened && alerts == 0
                && Data(contentsOf: locked.file) == lockedBytes,
            "Manage Automations opens without an alert while the file cannot be rewritten")
        let stillBlocked = launch(locked.directory)
        check(
            try listed(stillBlocked) == listed(blocked) && Data(contentsOf: locked.file) == lockedBytes,
            "a second launch that cannot write behaves the same")
        try setImmutable(false, locked.directory)
        let unblocked = launch(locked.directory)
        check(
            try AutomationLibrary.decode(Data(contentsOf: locked.file)).workflows == [mine, .remindersExample]
                && listed(unblocked) == listed(blocked),
            "the next launch that can write retires the item in the file")

        // The same session finishes the job from Manage Automations once writing works.
        let retried = try folder(AutomationLibrary(workflows: [installed[0], .remindersExample]).encoded())
        try setImmutable(true, retried.directory)
        defer { try? setImmutable(false, retried.directory) }
        let waiting = launch(retried.directory)
        try setImmutable(false, retried.directory)
        let reopened = drivingModal(
            timeout: 10,
            { _, views in
                guard let cancel = button("automation.manager.cancel", in: views) else { return false }
                cancel.performClick(nil)
                return true
            }
        ) { waiting.manage() }
        check(
            try reopened.acted && !reopened.timedOut
                && AutomationLibrary.decode(Data(contentsOf: retried.file)).workflows
                    == [AutomationDefinition.remindersExample],
            "opening Manage Automations in the same session writes the file once the folder is writable")

        // A remembered Paste Through choice that named the retired item checks nothing.
        let paste = try folder(AutomationLibrary(workflows: [installed[1], .remindersExample]).encoded())
        let choice = paste.directory.appendingPathComponent("PasteThroughChoice.json")
        let choiceBytes = try JSONEncoder().encode(RetiredFactoryAutomation.id)
        try choiceBytes.write(to: choice)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: choice.path)
        let pasteItems = launch(paste.directory).pasteThroughMenu().items
        check(
            try pasteItems.compactMap { $0.representedObject as? String }
                == [AutomationDefinition.remindersExample.id.uuidString]
                && pasteItems.allSatisfy { $0.state == .off } && Data(contentsOf: choice) == choiceBytes,
            "a Paste Through choice naming the retired item shows no check mark and is left as it is")
        var keptChoice = installed[1]
        keptChoice.name = "My recipe tidy"
        try AutomationLibrary(workflows: [keptChoice, .remindersExample]).encoded().write(to: paste.file)
        check(
            launch(paste.directory).pasteThroughMenu().items.first {
                ($0.representedObject as? String) == RetiredFactoryAutomation.id.uuidString
            }?.state == .on,
            "a Paste Through choice naming a kept, renamed item is still checked")
    }
    @MainActor static func horizontalDialogChecks() throws {
        let ownership = TTAlert()
        let alertObject: AnyObject = ownership
        check(!(alertObject is NSAlert), "F304 the horizontal dialog owns its panel instead of subclassing NSAlert")
        ownership.addButton(withTitle: "OK")
        let acknowledgmentRoles = ownership.keyRoles()
        check(
            acknowledgmentRoles.returnIndex == 0 && acknowledgmentRoles.escapeIndex == 0,
            "F16 a single acknowledgment has both Return and Escape as a way out")
        let localizedCancel = TTAlert()
        localizedCancel.addButton(withTitle: "Proceed")
        localizedCancel.addButton(withTitle: "Annuler", role: .cancel)
        check(localizedCancel.keyRoles().escapeIndex == 1, "F16 an explicit cancel role is independent of its title")
        check(
            TTAlert.Result(.abort) == .dismissed && TTAlert.Result(.stop) == .dismissed,
            "F16 unexpected modal termination is a typed dismissal, never a Save choice")
        let recoveryError = NSError(
            domain: "Fixture.Error", code: 7,
            userInfo: [
                NSLocalizedDescriptionKey: "Fixture failure",
                NSLocalizedRecoverySuggestionErrorKey: "Try the fixture again.",
                NSLocalizedRecoveryOptionsErrorKey: ["Retry Fixture", "Cancel Fixture"],
                NSRecoveryAttempterErrorKey: NSObject()
            ])
        let nativeError = TTAlert.errorAlert(recoveryError)
        check(
            nativeError.messageText == "Fixture failure"
                && nativeError.informativeText.contains("Try the fixture again.")
                && nativeError.buttons.map(\.title) == ["Retry Fixture", "Cancel Fixture"],
            "F325 shared error presentation preserves native recovery suggestion and choices")
        let recoverySpy = Audit24RecoverySpy()
        let recoverable = NSError(
            domain: "Fixture.NativeRecovery", code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Fixture recoverable error",
                NSLocalizedRecoverySuggestionErrorKey: "Retry this isolated fixture.",
                NSLocalizedRecoveryOptionsErrorKey: ["Retry Fixture", "Cancel Fixture"],
                NSRecoveryAttempterErrorKey: recoverySpy
            ])
        let recoveryDeadline = Date().addingTimeInterval(10)
        var recoveryPressed = false
        func recoveryButtons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(recoveryButtons)
        }
        let timerAction4: @MainActor @Sendable () -> Void = {
            MainActor.assumeIsolated {
                guard let content = presentedFormWindow?.contentView else { return }
                if Date() > recoveryDeadline {
                    NSApp.abortModal()
                    return
                }
                guard !recoveryPressed,
                    let retry = recoveryButtons(content).first(where: { $0.title == "Retry Fixture" })
                else { return }
                recoveryPressed = true
                retry.performClick(nil)
            }
        }
        let recoveryAnswer = Timer(timeInterval: 0.02, repeats: true) { _ in
            precondition(Thread.isMainThread)
            MainActor.assumeIsolated { timerAction4() }
        }
        RunLoop.main.add(recoveryAnswer, forMode: .modalPanel)
        TTAlert.present(recoverable)
        recoveryAnswer.invalidate()
        check(
            recoveryPressed && recoverySpy.attempts == [0],
            "F325 shared native error presentation invokes the original recovery attempter with the chosen option")
        let sheetParent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled],
            backing: .buffered, defer: false)
        sheetParent.isReleasedWhenClosed = false
        defer { sheetParent.close() }
        let sheet = TTAlert()
        sheet.messageText = "Fixture recovery notice"
        sheet.addButton(withTitle: "Close")
        var sheetResponse: NSApplication.ModalResponse?
        sheet.beginSheetModal(for: sheetParent) { sheetResponse = $0 }
        check(sheet.window.sheetParent === sheetParent, "F304 the owned dialog presents as a native sheet")
        sheet.buttons[0].performClick(nil)
        spinUntil("the fixture sheet ends after its button") { sheetResponse != nil }
        check(
            sheetResponse == .alertFirstButtonReturn && sheetParent.attachedSheet == nil,
            "F304 a native sheet ends with its original button response")
        weak var releasedSheet: TTAlert?
        var ephemeralResponse: NSApplication.ModalResponse?
        autoreleasepool {
            let ephemeral = TTAlert()
            ephemeral.addButton(withTitle: "Close")
            releasedSheet = ephemeral
            ephemeral.beginSheetModal(for: sheetParent) { ephemeralResponse = $0 }
        }
        check(releasedSheet != nil, "F304 a native sheet survives the caller's local alert scope")
        autoreleasepool { releasedSheet?.buttons[0].performClick(nil) }
        spinUntil("the locally scoped sheet completes and releases its owner") { releasedSheet == nil }
        check(
            ephemeralResponse == .alertFirstButtonReturn && releasedSheet == nil,
            "F304 a locally scoped sheet still responds and releases its owner on completion")
        // A negative lifetime probe can leave an ownerless sheet: clean only this fixture
        // after observing its failure so later modal checks still report their own results.
        if let orphan = sheetParent.attachedSheet { sheetParent.endSheet(orphan, returnCode: .abort) }
        let alert = TTAlert()
        alert.messageText = "Horizontal action regression"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 28))
        field.stringValue = "Draft survives reopening"
        alert.accessoryView = field
        for title in ["Save", "Cancel", "Reset Defaults"] { alert.addButton(withTitle: title) }
        for index in [2, 1, 0] {
            var aligned = false
            // The fixture and action are main-actor isolated. Timer transports only this
            // Sendable actor-bound function, not the non-Sendable dialog object itself.
            let chooseButton: @MainActor @Sendable () -> Void = {
                let frames = alert.buttons.map { $0.convert($0.bounds, to: alert.window.contentView) }
                print("ACTION_GEOMETRY", index, frames)
                fflush(stdout)
                aligned =
                    frames.allSatisfy { abs($0.midY - frames[0].midY) < 1 } && frames[2].maxX < frames[1].minX
                    && frames[1].maxX < frames[0].minX
                alert.buttons[index].performClick(nil)
            }
            let timerAction5: @MainActor @Sendable () -> Void = {
                MainActor.assumeIsolated { chooseButton() }
            }
            let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated { timerAction5() }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            let response = alert.runModal()
            timer.invalidate()
            check(
                response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index,
                "horizontal dialog preserves response index \(index)")
            check(aligned, "horizontal dialog actions remain side by side on presentation \(index)")
            check(
                field.stringValue == "Draft survives reopening",
                "horizontal dialog preserves accessory on presentation \(index)")
        }
    }
    static func legacyManagerCloseChecks() throws {
        let support = try IsolatedSupportDirectory("LegacyAutomationCloseChecks")
        defer { support.restore() }
        let url = support.url.appendingPathComponent("Automations.json")
        // Produced by the actual pre-flag encoder at 24edd12, including its legal empty shortcut.
        let legacy = try Data(
            contentsOf: TestPaths.fixtures.appendingPathComponent("persistence/Automations-before-flags.json"))
        try legacy.write(to: url)
        let controller = AutomationController(editorProvider: { nil }, newDocument: { _ in })
        func manager() throws -> NSWindow {
            controller.manage()
            return try requireValue(FormPanel.frontWindow, "automation manager")
        }
        func action(_ id: String, _ window: NSWindow) throws -> NSButton {
            let views = descendants(try requireValue(window.contentView, "form content"))
            return try requireValue(button(id, in: views), id)
        }
        func inode() throws -> UInt64 {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return try requireValue(attrs[.systemFileNumber] as? NSNumber, "file number").uint64Value
        }
        func changePreview(in manager: NSWindow) throws {
            try action("automation.edit", manager).performClick(nil)
            let sheet = try requireValue(manager.attachedSheet, "workflow settings")
            let views = descendants(try requireValue(sheet.contentView, "workflow settings fields"))
            let preview = try requireValue(
                views.compactMap { $0 as? NSButton }.first {
                    $0.accessibilityLabel() == "Preview this automation before applying"
                }, "preview checkbox")
            preview.performClick(nil)
            try action("automation.settings.save", sheet).performClick(nil)
            spinUntil("preview edit accepted") { manager.attachedSheet == nil }
        }
        func advanced(in manager: NSWindow, change: (inout AutomationLibrary) -> Void) throws {
            try action("automation.json", manager).performClick(nil)
            let sheet = try requireValue(manager.attachedSheet, "structured JSON editor")
            let views = descendants(try requireValue(sheet.contentView, "JSON editor controls"))
            let editor = try requireValue(textView("Automation library JSON", in: views), "editable JSON")
            var working = try AutomationLibrary.decode(Data(editor.string.utf8))
            change(&working)
            editor.string = String(decoding: try working.encoded(), as: UTF8.self)
            try action("automation.json.save", sheet).performClick(nil)
            spinUntil("advanced edit accepted") { manager.attachedSheet == nil }
        }
        let originalInode = try inode()
        let clean = try manager()
        try action("automation.edit", clean).performClick(nil)
        let settings = try requireValue(clean.attachedSheet, "legacy automation settings")
        try action("automation.settings.save", settings).performClick(nil)
        spinUntil("unchanged settings accepted") { clean.attachedSheet == nil }
        check(!clean.isDocumentEdited, "unchanged settings retain omitted flags and an empty shortcut")
        let favorite = try action("automation.favorite", clean)
        favorite.performClick(nil)
        check(clean.isDocumentEdited, "favoriting an older automation marks the edit")
        favorite.performClick(nil)
        check(!clean.isDocumentEdited, "restoring Favorite restores the original omitted key")
        clean.performClose(nil)
        check(!clean.isVisible && clean.attachedSheet == nil, "restored legacy settings close without review")
        let reopened = try manager()
        try action("automation.manager.save", reopened).performClick(nil)
        check(
            try !reopened.isVisible && Data(contentsOf: url) == legacy && inode() == originalInode,
            "a clean legacy Save preserves original stored bytes and file identity")

        let preview = try manager()
        try changePreview(in: preview)
        check(preview.isDocumentEdited, "first preview checkbox edit enters the working copy")
        try changePreview(in: preview)
        preview.performClose(nil)
        check(
            try !preview.isVisible && preview.attachedSheet == nil && Data(contentsOf: url) == legacy
                && inode() == originalInode,
            "restoring Preview in a second settings sheet closes cleanly with original bytes")

        let edited = try manager()
        try action("automation.favorite", edited).performClick(nil)
        edited.performClose(nil)
        let review = try requireValue(edited.attachedSheet, "dirty automation review")
        let buttons = descendants(try requireValue(review.contentView, "review controls")).compactMap {
            $0 as? NSButton
        }
        let save = try requireValue(buttons.first { $0.title == "Save" }, "review Save")
        check(save.isEnabled, "review Save starts enabled for an editable manager")
        controller.exportInProgress = true
        check(
            try !save.isEnabled && edited.isDocumentEdited && Data(contentsOf: url) == legacy,
            "review Save disables when a running export takes ownership")
        controller.exportInProgress = false
        check(save.isEnabled, "review Save re-enables when the export ends")
        save.performClick(nil)
        spinUntil("review Save committed") { !edited.isVisible }
        let stored = try AutomationLibrary.decode(Data(contentsOf: url)).workflows[0]
        check(
            stored.pinToToolbar == true && stored.previewBeforeApply == nil && stored.shortcut == "",
            "saving a changed legacy workflow preserves unrelated optional fields")

        let restored = try AutomationLibrary.decode(legacy)
        try controller.persistLibrary(restored)
        let mixed = try manager()
        try advanced(in: mixed) { $0.workflows[0].pinToToolbar = false }
        let nativeFavorite = try action("automation.favorite", mixed)
        nativeFavorite.performClick(nil)
        nativeFavorite.performClick(nil)
        check(mixed.isDocumentEdited, "two Favorite edits retain an explicit false accepted in Advanced JSON")
        try changePreview(in: mixed)
        try advanced(in: mixed) { $0.workflows[0].name = "Unrelated accepted JSON edit" }
        try changePreview(in: mixed)
        mixed.performClose(nil)
        let mixedReview = try requireValue(mixed.attachedSheet, "review accepted Advanced JSON")
        let mixedControls = descendants(try requireValue(mixedReview.contentView, "mixed review controls"))
        try requireValue(mixedControls.compactMap { $0 as? NSButton }.first { $0.title == "Save" }, "review Save")
            .performClick(nil)
        spinUntil("mixed changes saved") { !mixed.isVisible }
        let committed = try AutomationLibrary.decode(Data(contentsOf: url)).workflows[0]
        check(
            committed.pinToToolbar == false && committed.previewBeforeApply == nil
                && committed.name == "Unrelated accepted JSON edit" && committed.shortcut == "",
            "Save preserves explicit false and unrelated JSON while restoring the omitted preview field")

        var explicit = stored
        explicit.pinToToolbar = false
        explicit.previewBeforeApply = false
        try controller.persistLibrary(AutomationLibrary(workflows: [explicit]))
        let explicitBytes = try Data(contentsOf: url)
        let current = try manager()
        try action("automation.edit", current).performClick(nil)
        let currentSettings = try requireValue(current.attachedSheet, "explicit false settings")
        try action("automation.settings.save", currentSettings).performClick(nil)
        spinUntil("explicit false settings accepted") { current.attachedSheet == nil }
        let currentFavorite = try action("automation.favorite", current)
        currentFavorite.performClick(nil)
        currentFavorite.performClick(nil)
        current.performClose(nil)
        check(
            try !current.isVisible && current.attachedSheet == nil && Data(contentsOf: url) == explicitBytes,
            "an explicit false remains explicit through settings and two Favorite changes")
    }

    static func staleModelessJSONCheck() throws {
        let isolated = try IsolatedSupportDirectory("ModelessUnicodeConfiguration")
        defer { isolated.restore() }
        let controller = AutomationController(editorProvider: { nil }, newDocument: { _ in })
        var definition = AutomationDefinition.recipeFixture
        definition.name = "Caf\u{e9}"
        let original = AutomationLibrary(workflows: [definition])
        try controller.persistLibrary(original)
        controller.manageAdvanced()
        let window = try requireValue(FormPanel.frontWindow, "fixture: native advanced configuration window")
        let views = descendants(try requireValue(window.contentView, "fixture: advanced content"))
        let text = try requireValue(textView("Automation library JSON", in: views), "fixture: advanced JSON text")
        check(NSApp.modalWindow == nil && window.isVisible, "DG advanced JSON is a real modeless editor")
        var pending = original
        pending.workflows[0].name = "Pending name"
        let pendingText = String(decoding: try pending.encoded(), as: UTF8.self)
        text.string = pendingText
        var intervening = original
        intervening.workflows[0].name = "Cafe\u{301}"
        try controller.persistLibrary(intervening)
        let path = isolated.url.appendingPathComponent("Automations.json")
        let saved = try Data(contentsOf: path)
        button("automation.json.save", in: views)?.performClick(nil)
        check(
            window.isVisible && text.string == pendingText,
            "DG an intervening native controller write preserves pending JSON and its window")
        let after = try Data(contentsOf: path)
        let held = try AutomationLibrary.decode(saved)
        check(
            after == saved && Data(held.workflows[0].name.utf8) == Data("Cafe\u{301}".utf8),
            "DG byte-distinct NFC/NFD controller saves cannot be overwritten by an older modeless form")
        check(
            text.accessibilityHelp()?.contains("changed while this window was open") == true,
            "DG the stale JSON field is marked with the conflict and how to recover")
        button("automation.json.cancel", in: views)?.performClick(nil)
        if let manager = FormPanel.frontWindow, manager.identifier?.rawValue == "automation.manager" {
            button("automation.manager.cancel", in: descendants(manager.contentView!))?.performClick(nil)
        }
    }

    static func reminderReviewChecks() {
        for dark in [false, true] {
            let review = ReminderReview(
                [.init(title: "Tea", line: 3), .init(title: "Coffee", line: 7)],
                file: URL(fileURLWithPath: "/tmp/Fixture ü.md"))
            let window = review.form.window
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            var result: [ReminderReview.Draft]?
            var finished = false
            Task { @MainActor in
                result = await review.present(parent: nil, scope: "Fixture — Entire Document")
                finished = true
            }
            guard spinUntil("review opens", { window.isVisible }) else { return }
            defer { review.form.close() }
            window.setContentSize(window.contentMinSize)
            window.contentView?.layoutSubtreeIfNeeded()
            let views = descendants(window.contentView!)
            let buttons = views.compactMap { $0 as? NSButton }
            guard let table = views.compactMap({ $0 as? NSTableView }).first,
                let title = field("reminders.title", in: views), let notes = field("reminders.notes", in: views),
                let next = button("reminders.next", in: views), let cancel = button("reminders.cancel", in: views),
                let due = buttons.first(where: { $0.title == "Due" }),
                let timed = buttons.first(where: { $0.title == "Include time" }),
                let link = buttons.first(where: { $0.title.hasPrefix("Include the full path") }),
                let priority = views.compactMap({ $0 as? NSPopUpButton }).first
            else {
                check(false, "review controls available")
                return
            }
            check(
                table.numberOfRows == 2 && table.selectedRow == 0 && link.state == .off
                    && table.accessibilityLabel() == "Reminders to send" && !timed.isEnabled
                    && cancel.keyEquivalent == "\u{1b}",
                "review starts with no date, time or path disclosure and names the checklist")
            check(
                [title, notes, due, timed, link, priority, next, cancel].allSatisfy {
                    !$0.isHiddenOrHasHiddenAncestor && $0.frame.height >= 20 && $0.frame.width > 0
                }, "review controls have usable frames at minimum size")
            if dark {
                cancel.performClick(nil)
                spinUntil("cancel returns") { finished }
                check(result == nil, "cancel produces no export")
                continue
            }
            title.stringValue = ""
            next.performClick(nil)
            check(!review.form.validation.isHidden && window.isVisible, "invalid title stays editable")
            window.makeFirstResponder(nil)
            title.stringValue = "Green tea 🍵"
            notes.stringValue = "No sugar"
            due.performClick(nil)
            timed.performClick(nil)
            link.performClick(nil)
            priority.selectItem(at: 1)
            table.selectRowIndexes([1], byExtendingSelection: false)
            check(
                title.stringValue == "Coffee" && notes.stringValue.isEmpty && link.state == .off,
                "fields belong to one row")
            window.makeFirstResponder(table)
            typeKeys(" ", in: window)
            table.selectRowIndexes([0], byExtendingSelection: false)
            check(title.stringValue == "Green tea 🍵" && notes.stringValue == "No sugar", "row edits survive navigation")
            next.performClick(nil)
            spinUntil("review completes") { finished }
            let details = result?.first?.details
            check(
                result?.count == 1 && result?.first?.title == "Green tea 🍵" && details?.notes == "No sugar"
                    && details?.due?.hour != nil && details?.priority == 1 && details?.link != nil,
                "Space excludes a row and reviewed fields leave the form together")
            let row = ReminderRow(id: UUID(), title: "Tea", details: details, status: .failed)
            let summary = AutomationController.reminderDescription(row)
            check(
                summary.contains("No sugar") && summary.contains("texttank:") && summary.contains("High"),
                "retry describes notes, priority and actual file link")
        }
    }

    private static func reviewKey(_ chars: String, _ code: UInt16, in window: NSWindow, reverse: Bool = false) throws
        -> NSEvent
    {
        try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: reverse ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code),
            "150 review keyboard event")
    }

    /// Real controller, native picker and both sheets. No default store or user journal.
    static func previousExportRoute(
        _ controller: AutomationController, _ editor: TTEditor, _ window: NSWindow,
        path: URL, saved: AutomationLibrary
    ) throws {
        let folder = path.deletingLastPathComponent().appendingPathComponent("isolated-export-review")
        let store = ClearCheckStore()
        let connector = RemindersConnector(storageURL: folder, store: store)
        let original = controller.makeReminderConnector
        controller.makeReminderConnector = { _ in connector }
        let before = try Data(contentsOf: path)
        let text = "Tea\nCoffee\nTea\n"
        editor.text = text
        editor.resetUndoHistory()
        editor.setSavePoint()
        let revision = editor.revision
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        defer {
            controller.makeReminderConnector = original
            window.attachedSheet?.cancelOperation(nil)
            window.orderOut(nil)
        }
        let list = ReminderDestination(id: "é", title: "Home", source: "Local", writable: true)
        let picker = AutomationController.reminderDestinationAlert(
            writable: [list], count: 1, saved: "e\u{301}", suggestions: false)
        check(
            picker.choice.selectedItem == nil && picker.alert.informativeText.contains("unavailable"),
            "063 saved list requires byte-exact identifier")
        check(
            picker.alert.informativeText.contains(
                "saves the selected titles and details in Export History on this Mac"),
            "063 list picker discloses local retention")
        let panel = NSPanel()
        panel.orderFront(nil)
        var stops = 0
        let remove = AutomationController.monitorHistoryEscape(panel: panel, source: window) { stops += 1 }
        defer {
            remove()
            panel.orderOut(nil)
        }
        NSApp.sendEvent(try reviewKey("\u{1b}", 53, in: window))
        check(stops == 1, "063 Escape from editor stops a non-key history check")
        remove()
        panel.orderOut(nil)
        NSApp.sendEvent(try reviewKey("\u{1b}", 53, in: window))
        check(stops == 1, "063 history monitor releases Escape after checking")
        for attempt in 0..<5 {
            let markdown = attempt == 3, prose = attempt == 4
            let prior = store.saves
            if markdown || prose {
                editor.text = markdown ? "- [ ] Take a walk" : "Please send the café notes by Friday."
                try require(editor.setSelectionAnchor(0, caret: editor.byteLength), "063 choose task source")
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(editor)
                let selector = NSSelectorFromString(markdown ? "sendMarkdownTasks" : "suggestTasks")
                let command = try requireValue(
                    controller.menu().items.first { $0.action == selector }, "063 source command")
                let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
                    MainActor.assumeIsolated {
                        guard let content = NSApp.modalWindow?.contentView else { return }
                        guard
                            let scope = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                                $0.title == "Selection"
                            })
                        else {
                            NSApp.abortModal()
                            return
                        }
                        scope.performClick(nil)
                    }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                defer { timer.invalidate() }
                try require(
                    controller.validateMenuItem(command) && NSApp.sendAction(selector, to: controller, from: command),
                    "063 invoke source command")
            } else {
                try controller.runSavedAutomation(id: AutomationDefinition.remindersExample.id)
            }
            let originalRevision = editor.revision, selection = editor.selectionSnapshot
            guard
                spinUntil(
                    "063 initial editing sheet",
                    {
                        window.attachedSheet?.identifier?.rawValue == "reminders.review"
                    })
            else { return }
            let form = try requireValue(window.attachedSheet?.contentView, "063 edit content")
            let next = try requireValue(button("reminders.next", in: descendants(form)), "063 list action")
            if prose {
                let table = try requireValue(
                    descendants(form).compactMap { $0 as? NSTableView }.first, "063 proposed task")
                let include = try requireValue(
                    table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSButton, "063 task inclusion")
                try require(!next.isEnabled, "063 proposed task requires inclusion")
                include.performClick(nil)
            }
            var picked = false
            let choose: @MainActor @Sendable () -> Void = {
                guard let modal = NSApp.modalWindow, let content = modal.contentView else { return }
                let views = descendants(content)
                guard let review = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Review Export…" }),
                    let picker = views.compactMap({ $0 as? NSPopUpButton }).first
                else {
                    check(false, "063 unexpected dialog in the isolated export route")
                    NSApp.abortModal()
                    return
                }
                if prose {
                    check(picker.selectedItem == nil, "063 suggested task starts with no destination")
                }
                if picker.selectedItem == nil { picker.selectItem(at: 0) }
                picked = picker.selectedItem?.representedObject as? String == "list-a"
                review.performClick(nil)
            }
            let timer = Timer(timeInterval: 0.02, repeats: true) { _ in MainActor.assumeIsolated { choose() } }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            next.performClick(nil)
            guard
                spinUntil(
                    "063 previous exports after list choice",
                    {
                        window.attachedSheet?.identifier?.rawValue == "reminders.previous"
                            || !controller.exportInProgress
                    })
            else { return }
            let review = try requireValue(window.attachedSheet?.contentView, "063 final review")
            let controls = descendants(review)
            let choices = try requireValue(controls.compactMap { $0 as? NSTableView }.first, "063 choices")
            let send = try requireValue(button("reminders.previous.send", in: controls), "063 explicit send")
            let cancel = try requireValue(button("reminders.previous.cancel", in: controls), "063 cancel")
            check(
                picked && choices.numberOfRows == (attempt >= 3 ? 1 : 3) && store.saves == prior,
                "063 list choice leads to review before any additional save")
            if attempt == 0 || attempt >= 3 {
                cancel.performClick(nil)
            } else {
                if attempt == 2 {
                    check(!send.isEnabled, "063 previously sent occurrences initially skipped on repeat")
                    let repeatOne = try requireValue(
                        choices.view(atColumn: 0, row: 2, makeIfNecessary: true) as? NSButton,
                        "063 last repeat")
                    repeatOne.performClick(nil)
                }
                try require(send.isEnabled, "063 explicit selection ready")
                send.performClick(nil)
            }
            guard spinUntil("063 release export lock", { !controller.exportInProgress }) else { return }
            if markdown || prose {
                check(
                    store.saves == prior && editor.revision == originalRevision
                        && editor.selectionSnapshot == selection,
                    markdown
                        ? "063 Markdown reaches final review and cancels with the source intact"
                        : "063 suggested task reaches final review and cancels with the source intact")
            }
            if attempt == 2 {
                check(
                    editor.revision == revision && editor.text.utf8.elementsEqual(text.utf8) && !editor.modified,
                    "063 sending and skipping preserve the source revision and savepoint")
            }
            if attempt == 0 {
                check(
                    try Data(contentsOf: path) == before && !FileManager.default.fileExists(atPath: folder.path)
                        && store.saves == 0, "063 final Cancel leaves workflow, history and store unchanged")
            }
        }
        let journals = try connector.storedBatches()
        let library = try AutomationLibrary.decode(Data(contentsOf: path))
        check(
            store.saves == 4 && journals.count == 2 && journals.contains { $0.rows.map(\.title) == ["Tea"] }
                && journals.contains { $0.rows.map(\.title) == ["Tea", "Coffee", "Tea"] }
                && library.workflows.first { $0.id == AutomationDefinition.remindersExample.id }?.destinationID
                    == "list-a",
            "063 only the chosen repeat reaches a new journal and the injected store")
        try controller.persistLibrary(saved)
    }

    static func previousExportReviewChecks() throws {
        let title = "Send the cafe\u{301} notes to שלום 🌿"
        let notes = "First line\r\nSecond line"
        let link = try requireValue(
            TextOpenRequest.link(to: URL(fileURLWithPath: "/tmp/Review File.md"), line: 12, column: 1),
            "063 fixture disclosure link")
        let detail = ReminderDetails(
            due: DateComponents(calendar: Calendar(identifier: .gregorian), year: 2028, month: 5, day: 20),
            priority: 1, notes: notes, link: URL(string: link))
        let match = ReminderExportHistory.Match(
            exact: .init(confirmed: 2, failed: 1, uncertain: 3), similar: .init(pending: 4))
        let other = ReminderExportHistory.Match(similar: .init(uncertain: 1))
        for incomplete in [true, false] {
            let rows =
                incomplete ? [title, title, "Call Nina", "Reserve the room"] : (1...10000).map { "Reminder \($0)" }
            let history = ReminderExportHistory(
                matches: incomplete ? [match, match, other, .init()] : Array(repeating: .init(), count: rows.count),
                incomplete: incomplete)
            let details: [ReminderDetails?] =
                incomplete ? [detail, detail, nil, nil] : Array(repeating: nil, count: rows.count)
            let destination = "Work — Local (2 of 2 with this name)"
            let start = ProcessInfo.processInfo.systemUptime
            let review = PreviousExportReview(rows: rows, details: details, history: history, destination: destination)
            defer { review.form.close() }
            let window = review.form.window
            var result: IndexSet?, finished = false
            Task { @MainActor in
                result = await review.present(parent: nil)
                finished = true
            }
            guard spinUntil("063 previous exports opens", { window.isVisible }) else { return }
            window.layoutIfNeeded()
            print(
                "063 review \(rows.count) rows to visible layout (ms)",
                (ProcessInfo.processInfo.systemUptime - start) * 1000)
            window.setContentSize(window.contentMinSize)
            window.layoutIfNeeded()
            let content = try requireValue(window.contentView, "063 previous exports content")
            let views = descendants(content)
            let table = try requireValue(views.compactMap { $0 as? NSTableView }.first, "063 export choices")
            let summary = try requireValue(textView("Previous exports and reminder details", in: views), "063 details")
            let list = try requireValue(field("reminders.previous.list", in: views), "063 destination")
            let count = try requireValue(field("reminders.previous.count", in: views), "063 included count")
            let send = try requireValue(button("reminders.previous.send", in: views), "063 Send")
            let cancel = try requireValue(button("reminders.previous.cancel", in: views), "063 Cancel")
            let ack = button("reminders.previous.acknowledge", in: views)
            let tableBox = try requireValue(table.enclosingScrollView, "063 choices viewport")
            let detailBox = try requireValue(summary.enclosingScrollView, "063 detail viewport")
            var controls: [NSView] = [list, count, tableBox, detailBox, send, cancel]
            if let ack { controls.append(ack) }
            func fits() -> Bool {
                window.layoutIfNeeded()
                content.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                return content.bounds.size == window.contentMinSize
                    && controls.allSatisfy {
                        !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty && $0.visibleRect.contains($0.bounds)
                            && content.bounds.contains($0.convert($0.bounds, to: content))
                    } && [table, summary].allSatisfy { !$0.visibleRect.intersection($0.bounds).isEmpty }
            }
            guard spinUntil(timeout: 2, "063 previous exports fits the minimum", { fits() }) else { return }
            check(
                window.initialFirstResponder === table && table.selectedRow == 0 && table.numberOfRows == rows.count
                    && table.accessibilityLabel() == "Reminders and previous exports"
                    && summary.isSelectable && !summary.isEditable && list.stringValue.contains(destination)
                    && cancel.keyEquivalent == "\u{1b}" && send.keyEquivalent.isEmpty,
                "063 list label, accessible choices, safe focus and explicit Send at minimum size")
            func choice(_ index: Int) throws -> NSButton {
                try requireValue(
                    table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSButton,
                    "063 inclusion checkbox for \(index)")
            }
            try require(window.makeFirstResponder(table), "063 focus table")
            if !incomplete {
                check(
                    try ack == nil && send.isEnabled && choice(0).state == .on
                        && count.stringValue.hasPrefix(
                            "\(Strings.number(rows.count)) of \(Strings.number(rows.count)) selected.")
                        && summary.string.contains("No match found"),
                    "063 no matches selects every occurrence without an acknowledgment")
                try recordReviewAppearances(window, as: "063-new")
                table.selectRowIndexes([9999], byExtendingSelection: false)
                table.scrollRowToVisible(9999)
                typeKeys(" ", in: window)
                check(
                    try summary.string.contains("Reminder 10000") && choice(9999).state == .off
                        && count.stringValue.hasPrefix(Strings.number(9999)), "063 last row independently skipped")
                try require(window.performKeyEquivalent(with: reviewKey("\u{1b}", 53, in: window)), "063 Escape")
                guard spinUntil("063 Escape returns", { finished }) else { return }
                check(result == nil, "063 cancellation returns no approvals")
                continue
            }
            let acknowledge = try requireValue(ack, "063 incomplete history acknowledgment")
            check(
                try !send.isEnabled && acknowledge.state == .off && count.stringValue.hasPrefix("1 of 4 selected.")
                    && choice(0).title == "Send Again" && choice(0).state == .off && choice(1).state == .off
                    && choice(2).state == .off && choice(3).state == .on,
                "063 exact and title-only matches default to Skip even next to an unreadable record")
            check(
                [
                    "Exact match — 3 uncertain, 2 confirmed, 1 failed", "Title only — 4 pending", "Due ",
                    "High priority", link
                ]
                .allSatisfy { summary.string.contains($0) }
                    && summary.string.range(of: title, options: .literal) != nil
                    && summary.string.range(of: notes, options: .literal) != nil,
                "063 all outcomes and intact selected title, due date, priority, link and notes")
            try recordReviewAppearances(window, as: "063-incomplete")
            try choice(3).performClick(nil)
            check(
                table.selectedRow == 3 && count.stringValue.hasPrefix("0 of 4 selected.")
                    && summary.string.contains("Reserve the room") && !summary.string.contains(link),
                "063 changing a checkbox follows its row and clears the previous details")
            acknowledge.performClick(nil)
            check(!send.isEnabled, "063 acknowledgment alone cannot approve an empty selection")
            acknowledge.performClick(nil)
            table.selectRowIndexes([2], byExtendingSelection: false)
            check(
                summary.string.contains("Title only — 1 uncertain") && !summary.string.contains("Exact match"),
                "063 similar titles do not claim exact history")
            table.selectRowIndexes([1], byExtendingSelection: false)
            try require(window.makeFirstResponder(table), "063 focus second occurrence")
            typeKeys(" ", in: window)
            check(
                try !send.isEnabled && choice(1).state == .on && choice(0).state == .off
                    && count.stringValue.hasPrefix("1 of 4 selected.")
                    && NativeFixtureEnvironment.announcements.last == count.stringValue,
                "063 Space selects one duplicate, announces the count and still needs acknowledgment")
            func tab(reverse: Bool = false) throws {
                window.sendEvent(try reviewKey("\t", 48, in: window, reverse: reverse))
            }
            try tab()
            check(window.firstResponder === summary, "063 Tab reaches the read-only details")
            try tab()
            check(window.firstResponder === acknowledge, "063 Tab reaches incomplete history acknowledgment")
            window.sendEvent(try reviewKey(" ", 49, in: window))
            check(acknowledge.state == .on && send.isEnabled, "063 deliberate acknowledgment enables Send")
            try tab()
            check(window.firstResponder === cancel, "063 Tab reaches Cancel")
            try tab()
            try require(window.firstResponder === send, "063 Tab reaches Send")
            _ = window.performKeyEquivalent(with: try reviewKey("\r", 36, in: window))
            window.sendEvent(try reviewKey("\r", 36, in: window))
            window.sendEvent(try reviewKey("\u{3}", 76, in: window))
            try require(!finished && window.isVisible, "063 Return and keypad Enter cannot send")
            try tab()
            check(window.firstResponder === table, "063 forward Tab wraps to choices")
            try tab(reverse: true)
            try require(window.firstResponder === send, "063 reverse Tab returns to Send")
            try recordReviewAppearances(window, as: "063-selected")
            window.sendEvent(try reviewKey(" ", 49, in: window))
            guard spinUntil("063 explicit Send returns", { finished }) else { return }
            check(result == IndexSet(integer: 1), "063 only the chosen duplicate occurrence is approved")
        }
    }

    /// Drive the private form directly. Its return value is inspected without opening any store.
    static func suggestedReminderChecks() throws {
        let original = "Please send the cafe\u{301} notes to שלום 🌿 before Friday."
        let second = "Could you send the memo for " + String(repeating: "the team ", count: 60) + "tomorrow?"
        var drafts: [ReminderReview.Draft] = [
            .init(title: "send the memo", line: 3, sourceSentence: original),
            .init(title: "send the memo", line: 4, sourceSentence: second)
        ]
        for index in 5...102 {
            drafts.append(.init(title: "book room \(index)", line: index, sourceSentence: "Please book room \(index)."))
        }
        try require(drafts.allSatisfy { !$0.included && $0.details == nil }, "150 every suggestion starts excluded")
        let review = ReminderReview(drafts, file: URL(fileURLWithPath: "/tmp/Meeting.md"))
        defer { review.form.close() }
        let window = review.form.window
        var accepted: [ReminderReview.Draft]?, finished = false
        let start = ProcessInfo.processInfo.systemUptime
        Task { @MainActor in
            accepted = await review.present(parent: nil, scope: "Meeting.md — Selection • Suggested Tasks")
            finished = true
        }
        guard spinUntil("150 local review opens", { window.isVisible }) else { return }
        window.layoutIfNeeded()
        print(
            "150 review 100 suggestions to visible layout (ms)", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        let content = try requireValue(window.contentView, "150 review content")
        let views = descendants(content)
        let table = try requireValue(views.compactMap { $0 as? NSTableView }.first, "150 suggestions table")
        let source = try requireValue(textView("Source sentence", in: views), "150 source sentence")
        let title = try requireValue(field("reminders.title", in: views), "150 editable title")
        let notes = try requireValue(field("reminders.notes", in: views), "150 optional notes")
        let count = try requireValue(field("reminders.count", in: views), "150 inclusion count")
        let next = try requireValue(button("reminders.next", in: views), "150 Choose List")
        let cancel = try requireValue(button("reminders.cancel", in: views), "150 Cancel")
        let link = try requireValue(
            views.compactMap { $0 as? NSButton }.first {
                $0.title.hasPrefix("Include the full path")
            }, "150 path disclosure")
        check(
            table.selectedRow == 0 && table.numberOfRows == 100 && table.accessibilityLabel() == "Suggested reminders"
                && window.initialFirstResponder === table && !next.isEnabled && next.keyEquivalent.isEmpty
                && cancel.keyEquivalent == "\u{1b}" && count.stringValue.hasPrefix("0 of 100 included.")
                && link.state == .off && notes.stringValue.isEmpty, "150 highlighted suggestion gives no consent")
        check(
            source.identifier?.rawValue == "reminders.source" && source.isSelectable && !source.isEditable
                && source.string.utf8.elementsEqual(original.utf8) && shows("Source sentence • Line 3", in: views),
            "150 intact read-only source with line, punctuation, RTL and combining marks")
        window.setContentSize(window.contentMinSize)
        let rows = try requireValue(table.enclosingScrollView, "150 suggestions viewport")
        let originalBox = try requireValue(source.enclosingScrollView, "150 source viewport")
        let controls: [NSView] = [rows, originalBox, title, notes, count, link, next, cancel]
        func fitsMinimum() -> Bool {
            // Scroll clients can still be tiling their content immediately after a resize.
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            // Non-clipping views can report the entire window, including its title bar, as visible.
            // Check their actual extents, plus the clipped part of each scroll client.
            return content.bounds.size == window.contentMinSize
                && controls.allSatisfy {
                    !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty && $0.visibleRect.contains($0.bounds)
                        && content.bounds.contains($0.convert($0.bounds, to: content))
                }
                && [table, source].allSatisfy { view in
                    let visible = view.visibleRect.intersection(view.bounds)
                    guard let box = view.enclosingScrollView, !view.isHiddenOrHasHiddenAncestor, !visible.isEmpty
                    else { return false }
                    return box.bounds.contains(view.convert(visible, to: box))
                        && content.bounds.contains(view.convert(visible, to: content))
                }
        }
        if !spinUntil(timeout: 2, "150 suggestion viewports finish tiling", { fitsMinimum() }) {
            print("150 root geometry", content.bounds, window.contentMinSize)
            for view in controls + [table, source] {
                print(
                    "150 view geometry", type(of: view), view.identifier?.rawValue ?? "-",
                    view.isHiddenOrHasHiddenAncestor,
                    view.convert(view.bounds, to: content), view.convert(view.visibleRect, to: content))
            }
        }
        check(fitsMinimum(), "150 suggestion controls fit at minimum size")
        try require(window.makeFirstResponder(table), "150 focus suggestion table")
        window.sendEvent(try reviewKey("\t", 48, in: window))
        check(window.firstResponder === source, "150 Tab reaches source sentence")
        window.sendEvent(try reviewKey("\t", 48, in: window, reverse: true))
        check(window.firstResponder === table, "150 reverse Tab returns to suggestions")
        title.stringValue = "Email notes"
        notes.stringValue = "For review"
        table.selectRowIndexes([1], byExtendingSelection: false)
        check(
            source.string.utf8.elementsEqual(second.utf8) && shows("Source sentence • Line 4", in: views)
                && title.stringValue == "send the memo" && notes.stringValue.isEmpty && !next.isEnabled,
            "150 complete long sentence follows the row even with duplicate titles")
        try recordReviewAppearances(window, as: "150-suggestions")
        typeKeys(" ", in: window)
        check(
            next.isEnabled && count.stringValue.hasPrefix("1 of 100 included.")
                && NativeFixtureEnvironment.announcements.last == count.stringValue,
            "150 Space enables review and announces the included count")
        _ = window.performKeyEquivalent(with: try reviewKey("\r", 36, in: window))
        try require(window.isVisible && !finished, "150 Return cannot advance to list access")
        let include = try requireValue(
            table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSButton, "150 include checkbox")
        include.performClick(nil)
        check(
            !next.isEnabled && count.stringValue.hasPrefix("0 of 100 included."),
            "150 removing the last check disables list access")
        title.stringValue = ""
        let first = try requireValue(
            table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSButton, "150 first checkbox")
        first.performClick(nil)
        check(
            table.selectedRow == 0 && next.isEnabled && source.string.utf8.elementsEqual(original.utf8)
                && title.stringValue == "Email notes" && notes.stringValue == "For review",
            "150 checkbox reveals the correct source and keeps row edits")
        title.stringValue = " "
        next.performClick(nil)
        check(
            window.isVisible && !review.form.validation.isHidden && source.string.utf8.elementsEqual(original.utf8)
                && review.form.validation.stringValue == "Enter a title for this reminder.",
            "150 invalid included title stays editable beside the source")
        try recordReviewAppearances(window, as: "150-validation")
        window.makeFirstResponder(nil)
        title.stringValue = "Email notes"
        next.performClick(nil)
        guard spinUntil("150 reviewed draft returned", { finished }) else { return }
        let chosen = try requireValue(accepted?.first, "150 accepted suggestion")
        check(
            accepted?.count == 1 && chosen.title == "Email notes" && chosen.sourceSentence == nil && chosen.line == nil
                && chosen.details == ReminderDetails(notes: "For review"),
            "150 only checked reviewed fields leave the form without source metadata")
    }

    static func suggestedTaskCommandChecks(_ controller: AutomationController, _ editor: TTEditor, _ window: NSWindow)
        throws
    {
        let lists = ["one", "two"].map { ReminderDestination(id: $0, title: "Work", source: "Local", writable: true) }
        let fresh = AutomationController.reminderDestinationAlert(
            writable: lists, count: 1, saved: "two", suggestions: true)
        let keys = fresh.alert.keyRoles()
        check(
            fresh.choice.selectedItem == nil && fresh.choice.numberOfItems == 2 && keys.returnIndex == nil
                && keys.escapeIndex == 0
                && fresh.send == .alertSecondButtonReturn && fresh.alert.buttons.first?.title == "Cancel",
            "150 no automatic destination or Return send even with a prior list")
        fresh.choice.selectItem(at: 1)
        check(
            fresh.choice.selectedItem?.representedObject as? String == "two"
                && fresh.alert.keyRoles().returnIndex == nil,
            "150 equal list names resolve by identity and Send remains explicit")
        let collisions = [
            ReminderDestination(id: "left", title: "A — B", source: "C", writable: true),
            ReminderDestination(id: "right", title: "A", source: "B — C", writable: true)
        ]
        let review = AutomationController.reminderDestinationAlert(
            writable: collisions, count: 2, saved: "left", suggestions: true)
        check(
            Set(review.choice.itemTitles).count == 2
                && review.choice.itemArray.compactMap { $0.representedObject as? String } == ["left", "right"],
            "150 colliding list labels preserve both destination identities")
        let driven = drivingModal(
            timeout: 5,
            { modal, _ in
                guard modal === review.alert.window else { return false }
                // NSPanel is deferred. Bind each event after the panel has a live window number.
                guard let tab = try? reviewKey("\t", 48, in: modal),
                    let backTab = try? reviewKey("\t", 48, in: modal, reverse: true),
                    let enter = try? reviewKey("\r", 36, in: modal),
                    let space = try? reviewKey(" ", 49, in: modal),
                    [tab, backTab, enter, space].allSatisfy({ $0.window === modal })
                else {
                    check(false, "150 keyboard events address the presented destination")
                    review.alert.buttons[0].performClick(nil)
                    return true
                }
                let send = review.alert.buttons[1], cancel = review.alert.buttons[0]
                check(
                    modal.firstResponder === review.choice && review.choice.selectedItem == nil
                        && send.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}",
                    "150 destination opens at an unselected picker without a default Send")
                review.choice.selectItem(at: 1)
                check(
                    review.alert.routeReviewKey(tab) && modal.firstResponder === send,
                    "150 destination Tab reaches Review Export")
                check(
                    !modal.performKeyEquivalent(with: enter)
                        && modal.firstResponder === send && NSApp.modalWindow === modal,
                    "150 Return cannot send from the focused confirmation button")
                check(
                    review.alert.routeReviewKey(tab) && modal.firstResponder === cancel
                        && review.alert.routeReviewKey(backTab)
                        && modal.firstResponder === send,
                    "150 Tab reaches Cancel and reverse Tab returns to Review Export")
                let invoked = review.alert.routeReviewKey(space)
                check(invoked, "150 Space activates focused Review Export in the isolated dialog")
                if !invoked { cancel.performClick(nil) }
                return true
            }
        ) { review.alert.runModal() }
        check(
            driven.acted && !driven.timedOut && driven.value == review.send
                && review.choice.selectedItem?.representedObject as? String == "right",
            "150 deliberate keyboard confirmation returns the chosen list without a connector")
        let saved = AutomationController.reminderDestinationAlert(
            writable: lists, count: 2, saved: "two", suggestions: false)
        check(
            saved.choice.selectedItem?.representedObject as? String == "two" && saved.send == .alertFirstButtonReturn,
            "150 ordinary automation keeps its chosen destination")

        let before = "Sam will book the room.\r\n"
        let request = "Please send the café notes by Friday."
        let original = before + request + "\nSam will book the room."
        editor.text = original
        editor.resetUndoHistory()
        editor.setSavePoint()
        try require(
            editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength) && editor.replaceSelection("\n"),
            "150 pre-existing editor change")
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        let board = NSPasteboard.withUniqueName()
        let previous = controller.pasteboard
        controller.pasteboard = board
        board.setString("Unrelated text", forType: .string)
        let generation = board.changeCount
        defer {
            window.attachedSheet?.cancelOperation(nil)
            window.orderOut(nil)
            controller.pasteboard = previous
            board.releaseGlobally()
        }
        let command = try requireValue(
            controller.menu().items.first { $0.action == NSSelectorFromString("suggestTasks") },
            "150 Suggest Tasks from Selection command")
        check(
            command.keyEquivalent.isEmpty && !controller.validateMenuItem(command), "150 no shortcut or caret fallback")
        try require(
            editor.setSelectionRanges([TTSelectionRange(anchor: 0, caret: 3), TTSelectionRange(anchor: 5, caret: 8)]),
            "150 multiple selections")
        check(!controller.validateMenuItem(command), "150 multiple selections disabled")
        try require(
            editor.setSelectionAnchor(before.utf8.count + request.utf8.count, caret: before.utf8.count),
            "150 reversed selection")
        controller.taskSourceFocused = { false }
        check(!controller.validateMenuItem(command), "150 non-source focus disabled")
        controller.taskSourceFocused = { true }
        let other = NSTextField()
        editor.addSubview(other)
        try require(window.makeFirstResponder(other), "150 focus another responder in the same window")
        check(!controller.validateMenuItem(command), "150 a different responder cannot use a retained selection")
        other.removeFromSuperview()
        try require(window.makeFirstResponder(editor), "150 restore editor focus")
        let revision = editor.revision, selection = editor.selectionSnapshot
        let action = try requireValue(command.action, "150 command selector")
        try require(
            controller.validateMenuItem(command) && NSApp.sendAction(action, to: controller, from: command),
            "150 schedule before stopping")
        // Stay on the main actor until Stop has been dispatched, even for a tiny selection.
        let stop = try requireValue(
            controller.menu().items.first { $0.action == NSSelectorFromString("stopSuggestingTasks") },
            "150 Stop Suggesting Tasks command")
        let stopAction = try requireValue(stop.action, "150 stop selector")
        check(
            controller.exportInProgress && stop.title == "Stop Suggesting Tasks" && controller.validateMenuItem(stop)
                && NSApp.sendAction(stopAction, to: controller, from: stop),
            "150 Stop Suggesting Tasks is available during preparation")
        guard spinUntil("150 stop clears preparation lock", { !controller.exportInProgress }) else { return }
        check(
            window.attachedSheet == nil && NSApp.modalWindow == nil && editor.revision == revision
                && editor.selectionSnapshot == selection && board.changeCount == generation,
            "150 stopping before review releases the lock silently with unchanged source")
        let restored = try requireValue(
            controller.menu().items.first { $0.action == action }, "150 restored Suggest Tasks command")
        let start = ProcessInfo.processInfo.systemUptime
        try require(
            controller.validateMenuItem(restored) && NSApp.sendAction(action, to: controller, from: restored),
            "150 invoke selected text")
        guard spinUntil("150 attached review", { window.attachedSheet != nil }) else { return }
        let sheet = try requireValue(window.attachedSheet, "150 review sheet")
        sheet.layoutIfNeeded()
        print("150 menu selection to visible review (ms)", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        let controls = descendants(try requireValue(sheet.contentView, "150 sheet controls"))
        check(
            controls.compactMap { $0 as? NSTableView }.first?.numberOfRows == 1
                && textView("Source sentence", in: controls)?.string == request
                && field("reminders.title", in: controls)?.stringValue == "send the café notes by Friday"
                && shows("Source sentence • Line 2", in: controls)
                && button("reminders.next", in: controls)?.isEnabled == false
                && !controller.validateMenuItem(restored)
                && !controls.contains { ($0 as? NSButton)?.title.hasPrefix("Include the full path") == true },
            "150 selection alone contributes and untitled review has no path or reentry")
        try recordReviewAppearances(sheet, as: "150-selection")
        try require(
            sheet.performKeyEquivalent(with: reviewKey("\u{1b}", 53, in: sheet)), "150 Escape closes attached review")
        guard spinUntil("150 release review lock", { !controller.exportInProgress }) else { return }
        check(
            editor.text.utf8.elementsEqual((original + "\n").utf8) && editor.selectionSnapshot == selection
                && editor.revision == revision && editor.modified && window.attachedSheet == nil
                && board.changeCount == generation
                && !FileManager.default.fileExists(atPath: AppStorage.url(.reminders).path),
            "150 Escape preserves the exact document, selection, clipboard and empty export history")
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            editor.text.utf8.elementsEqual(original.utf8) && !editor.modified,
            "150 the earlier edit remains the next Undo")
    }

    static func reuseRuleChecks() throws {
        let support = try IsolatedSupportDirectory("ReusableRules")
        defer { support.restore() }
        let path = support.url.appendingPathComponent("Automations.json")
        let priorForms = Set(FormPanel.visible.map(ObjectIdentifier.init))
        defer {
            for form in FormPanel.visible.reversed() where !priorForms.contains(ObjectIdentifier(form)) {
                form.close()
            }
        }
        let editor = TTEditor(frame: NSRect(x: 0, y: 0, width: 680, height: 480))
        let host = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: false)
        host.contentView = editor
        host.makeKeyAndOrderFront(nil)
        defer { host.orderOut(nil) }
        let input = "  Snow  \r\n  Ice\r\n"
        let output = "Snow\r\nIce\r\n"
        let controller = AutomationController(
            editorProvider: { editor },
            newDocument: { _ in
                check(false, "142 nested destination must never run")
            }, linkedOutputLimit: output.utf8.count)
        let base = AutomationDefinition(
            id: UUID(), name: "Clean", input: .file, steps: [.init(kind: .trimWhitespace)], output: .newDocument)
        let duplicate = AutomationDefinition(
            id: UUID(), name: "Clean", input: .document, steps: [.init(kind: .sortLines)], output: .editor)
        let root = AutomationDefinition(id: UUID(), name: "Notes", input: .document, steps: [], output: .editor)
        var library = AutomationLibrary(workflows: [base, duplicate, root])
        library.ruleTests[root.id.uuidString] = [.init(input: input, expected: output)]
        try controller.persistLibrary(library)
        let before = try Data(contentsOf: path)
        func get<T: NSView>(_ window: NSWindow, _ id: String, _ type: T.Type) throws -> T {
            let views = descendants(try requireValue(window.contentView, "142 form content"))
            return try requireValue(
                views.first { $0.identifier?.rawValue == id && !$0.isHiddenOrHasHiddenAncestor } as? T, "142 " + id)
        }
        func press(_ window: NSWindow, _ id: String) throws {
            let b = try get(window, id, NSButton.self)
            try require(b.isEnabled, "142 enabled " + id)
            b.performClick(nil)
        }
        controller.manage()
        let manager = try requireValue(FormPanel.frontWindow, "142 manager")
        let table = try get(manager, "automation.manager.list", NSTableView.self)
        table.selectRowIndexes([2], byExtendingSelection: false)
        try press(manager, "automation.rules")
        let rules = try requireValue(manager.attachedSheet, "142 rules")
        try press(rules, "rules.add")
        let config = try requireValue(rules.attachedSheet, "142 configure")
        let picker = try get(config, "rule.kind", NSPopUpButton.self)
        picker.selectItem(withTitle: AutomationDefinition.Step.Kind.reuseRules.label)
        try require(
            NSApp.sendAction(try requireValue(picker.action, "142 picker action"), to: picker.target, from: picker),
            "142 choose reuse")
        let sources = try get(config, "rule.source", NSPopUpButton.self)
        check(
            sources.numberOfItems == 3 && sources.item(at: 1)?.title != sources.item(at: 2)?.title
                && sources.accessibilityLabel()?.isEmpty == false, "142 picker distinguishes duplicates and omits self")
        try require(config.makeFirstResponder(picker), "142 keyboard starts at rule type")
        func tab(_ window: NSWindow, reverse: Bool) throws {
            let key = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: reverse ? [.shift] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48), "142 Tab event"
            )
            window.sendEvent(key)
        }
        try tab(config, reverse: false)
        check(config.firstResponder === sources, "142 Tab reaches source picker")
        try tab(config, reverse: true)
        check(config.firstResponder === picker, "142 reverse Tab returns to rule type")
        check(try get(config, "rule.cancel", NSButton.self).keyEquivalent == "\u{1b}", "142 Escape cancels rule choice")
        try press(config, "rule.save")
        check(config.isVisible && sources.accessibilityHelp() != nil, "142 missing source stays editable")
        sources.selectItem(at: 1)
        try require(
            NSApp.sendAction(try requireValue(sources.action, "142 source action"), to: sources.target, from: sources),
            "142 send source change")
        check(
            sources.accessibilityHelp() == nil && sources.toolTip == nil,
            "142 valid source clears missing choice feedback")
        try recordReviewAppearances(config, as: "142-configure")
        try press(config, "rule.save")
        spinUntil("142 configure dismisses") { rules.attachedSheet == nil }
        try press(rules, "rules.cases")
        try press(rules, "rules.runCases")
        let status = try get(rules, "rules.caseStatus", NSTextField.self)
        spinUntil("142 nested draft test passes") { status.stringValue.contains("1 of 1 passed") }
        try press(rules, "rules.back")
        try press(rules, "rules.use")
        spinUntil("142 stage rules") { manager.attachedSheet == nil }
        table.selectRowIndexes([0], byExtendingSelection: false)
        let review = try get(manager, "automation.dependencies", NSTextView.self)
        check(
            review.string.contains("Notes") && review.isSelectable && !review.isEditable
                && review.accessibilityLabel()?.isEmpty == false, "142 affected callers before changing a source")
        try recordReviewAppearances(manager, as: "142-manager")
        try press(manager, "automation.delete")
        check(
            try table.numberOfRows == 3 && manager.attachedSheet == nil && Data(contentsOf: path) == before,
            "142 delete blocked and staged tests leave storage intact")
        try require(
            review.toolTip != nil && manager.makeFirstResponder(table), "142 return to table after blocked deletion")
        table.selectRowIndexes([1], byExtendingSelection: false)
        check(
            review.toolTip == nil && review.accessibilityHelp() == nil && review.isHiddenOrHasHiddenAncestor,
            "142 changing rows clears blocked deletion feedback")
        try press(manager, "automation.manager.save")
        let saved = try requireValue(AutomationLibrary.readIfPresent(at: path), "142 read linked library")
        check(
            saved.workflows.last?.steps.first?.sourceAutomation == base.id && saved.ruleTests == library.ruleTests,
            "142 saved reference and private tests round trip")
        editor.text = input
        editor.resetUndoHistory()
        try controller.runSavedAutomation(id: root.id)
        check(editor.text == output, "142 caller replaces editor text")
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(editor.utf8Data == Data(input.utf8), "142 one Undo restores bytes")
        var nested = saved
        for i in 1...16 {
            nested.workflows.append(
                AutomationDefinition(
                    id: UUID(), name: "Caller \(i)", input: .file,
                    steps: [.init(kind: .reuseRules, sourceAutomation: root.id)], output: .newDocument))
        }
        try controller.persistLibrary(nested)
        controller.manage()
        let renameManager = try requireValue(FormPanel.frontWindow, "142 rename manager")
        let list = try get(renameManager, "automation.manager.list", NSTableView.self)
        list.selectRowIndexes([1], byExtendingSelection: false)
        let name = try requireValue(
            list.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField,
            "142 field outside selection")
        name.selectText(nil)
        typeKeys("Renamed", in: renameManager)
        let long = try get(renameManager, "automation.dependencies", NSTextView.self)
        check(
            list.selectedRow == 0 && name.stringValue == "Renamed" && long.string.contains("Caller 16"),
            "142 inline editing follows field identity and shows indirect callers")
        try require(renameManager.makeFirstResponder(list), "142 focus manager table")
        try tab(renameManager, reverse: false)
        check(renameManager.firstResponder === long, "142 Tab reaches dependency list")
        let event = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: renameManager.windowNumber, context: nil,
                characters: "\u{F72B}", charactersIgnoringModifiers: "\u{F72B}", isARepeat: false, keyCode: 121),
            "142 Page Down")
        renameManager.sendEvent(event)
        try require(
            spinUntil("142 scroll to indirect callers") { long.visibleRect.minY > 0 },
            "142 keyboard scrolls affected workflows")
        try tab(renameManager, reverse: true)
        check(renameManager.firstResponder === list, "142 reverse Tab returns to manager table")
        try press(renameManager, "automation.manager.cancel")
        check(
            try AutomationLibrary.readIfPresent(at: path)?.workflows.first?.name == "Clean",
            "142 cancelled inline rename preserves library")
        var runs = 0
        controller.onInvocation = { runs += 1 }
        for accept in [false, true] {
            controller.showPalette()
            let palette = try requireValue(FormPanel.frontWindow, "142 palette")
            let choices = try get(palette, "automation.palette.list", NSTableView.self)
            choices.selectRowIndexes([2], byExtendingSelection: false)
            try press(palette, accept ? "automation.palette.choose" : "automation.palette.cancel")
            check(
                !palette.isVisible && runs == (accept ? 1 : 0) && editor.text == (accept ? output : input),
                accept ? "142 palette uses linked rules and caller destination" : "142 cancelled palette never invokes")
        }
        editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(editor.utf8Data == Data(input.utf8), "142 palette applies one Undo")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("untouched", forType: .string)
        controller.pasteboard = board
        let version = board.changeCount
        nested.workflows[2].previewBeforeApply = true
        for destination in [AutomationDefinition.Output.clipboard, .editor] {
            nested.workflows[2].output = destination
            try controller.persistLibrary(nested)
            var failure: Error?
            let driven = drivingModal(
                timeout: 12,
                { _, views in
                    guard
                        let preview = views.compactMap({ $0 as? NSTextView }).first(where: {
                            $0.isEditable && $0.string == output
                        }),
                        let apply = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Apply" })
                    else { return false }
                    preview.string = output + "x"
                    apply.performClick(nil)
                    return true
                }
            ) {
                do { try controller.runSavedAutomation(id: root.id) } catch { failure = error }
            }
            check(
                driven.acted && !driven.timedOut && failure?.localizedDescription.contains("output limit") == true
                    && board.changeCount == version && editor.utf8Data == Data(input.utf8),
                "142 oversized edited preview preserves \(destination) and original document")
        }
    }

    /// 143 exercises both draft boundaries through the native manager, including the real Compare service.
    static func ruleCaseChecks() throws {
        let support = try IsolatedSupportDirectory("RuleCaseChecks")
        defer { support.restore() }
        let path = support.url.appendingPathComponent("Automations.json")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Unrelated clipboard", forType: .string)
        let generation = board.changeCount
        let service = CompareService()
        let priorForms = Set(FormPanel.visible.map(ObjectIdentifier.init))
        defer {
            service.windows.forEach { $0.window?.close() }
            for form in FormPanel.visible.reversed() where !priorForms.contains(ObjectIdentifier(form)) {
                form.close()
            }
        }
        func controller() -> AutomationController {
            let value = AutomationController(
                editorProvider: { nil },
                newDocument: { _ in
                    check(false, "143 tests must never dispatch to New Document")
                })
            value.comparisonService = { service }
            value.pasteboard = board
            return value
        }
        func controls(_ window: NSWindow) throws -> [NSView] {
            descendants(try requireValue(window.contentView, "143 form content"))
        }
        func action(_ name: String, _ window: NSWindow) throws -> NSButton {
            let shown = try controls(window).filter { !$0.isHiddenOrHasHiddenAncestor }
            let item = try requireValue(button(name, in: shown), name)
            try require(item.isEnabled, "143 available " + name)
            return item
        }
        func dispatch(_ button: NSButton) throws {
            let selector = try requireValue(button.action, "143 test action")
            try require(NSApp.sendAction(selector, to: button.target, from: button), "143 dispatch " + button.title)
        }
        func manager(_ owner: AutomationController) throws -> NSWindow {
            owner.manage()
            return try requireValue(FormPanel.frontWindow, "143 Manage Automations")
        }
        func rules(_ parent: NSWindow) throws -> NSWindow {
            try action("automation.rules", parent).performClick(nil)
            return try requireValue(parent.attachedSheet, "143 Edit Rules sheet")
        }
        func picker(_ window: NSWindow) throws -> NSPopUpButton {
            try requireValue(
                controls(window).compactMap { $0 as? NSPopUpButton }.first {
                    $0.identifier?.rawValue == "rules.casePicker"
                },
                "143 test picker")
        }
        func replace(_ text: NSTextView, _ value: String) {
            text.insertText(value, replacementRange: NSRange(location: 0, length: text.string.utf16.count))
        }
        func use(_ sheet: NSWindow, in parent: NSWindow) throws {
            try action("rules.back", sheet).performClick(nil)
            try action("rules.use", sheet).performClick(nil)
            spinUntil("143 Use These Rules updates only the working copy") { parent.attachedSheet == nil }
        }

        let owner = controller()
        let rule = AutomationDefinition.Step(
            kind: .replaceLiteral, find: "Tea", replacement: "Coffee", askForReplacement: true)
        let definition = AutomationDefinition(
            id: UUID(), name: "Drink names", input: .clipboard, steps: [rule], output: .newDocument)
        try owner.persistLibrary(AutomationLibrary(workflows: [definition]))
        let original = try Data(contentsOf: path)
        let parent = try manager(owner)
        let sheet = try rules(parent)
        let sample = try requireValue(textView("Sample input", in: controls(sheet)), "143 ordinary sample")
        replace(sample, "Independent sample")
        try recordReviewAppearances(sheet, as: "143-rules")
        let start = ProcessInfo.processInfo.systemUptime
        try action("rules.cases", sheet).performClick(nil)
        sheet.layoutIfNeeded()
        print(
            "143 open test cases including native click and layout (ms)",
            (ProcessInfo.processInfo.systemUptime - start) * 1000)
        func press(_ key: UInt16, _ chars: String, in window: NSWindow, reverse: Bool = false) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: reverse ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: key)!
            window.sendEvent(event)
        }
        let choices = try picker(sheet)
        let views = try controls(sheet)
        let run = try requireValue(button("rules.runCases", in: views), "143 Run All Tests")
        let compare = try requireValue(button("rules.compareCase", in: views), "143 Compare")
        let status = try requireValue(field("rules.caseStatus", in: views), "143 test status")
        let add = try action("rules.addCase", sheet)
        let input = try requireValue(textView("Test input", in: views), "143 test input")
        let expected = try requireValue(textView("Expected output", in: views), "143 expected output")
        check(choices.numberOfItems == 0 && !run.isEnabled && !compare.isEnabled, "143 no implicit sample or test")
        press(48, "\t", in: sheet)
        check(try sheet.firstResponder === action("rules.caseCancel", sheet), "143 Tab skips empty fields")
        press(48, "\t", in: sheet, reverse: true)
        check(sheet.firstResponder === add, "143 reverse Tab returns to Add Test")
        add.performClick(nil)
        press(48, "\t", in: sheet)
        check(sheet.firstResponder === expected, "143 Tab from input to expectation")
        press(48, "\t", in: sheet, reverse: true)
        check(sheet.firstResponder === input, "143 reverse Tab to input")
        let source = "Tea 🍵\r\nשלום\nCafe\u{301}"
        let actual = "Coffee 🍵\r\nשלום\nCafe\u{301}"
        let wrong = "Coffee 🍵\r\nשלום\nCafé"
        check(
            input.isEditable && expected.isEditable && !input.isRichText && !expected.isRichText,
            "143 editable plain text panes")
        replace(input, String(repeating: "a", count: 65537))
        check(
            input.string.isEmpty && status.stringValue.contains("64 KiB"), "143 oversized edit leaves input unchanged")
        replace(input, source)
        replace(expected, wrong)
        sheet.setContentSize(sheet.contentMinSize)
        sheet.layoutIfNeeded()
        let visible: [NSView] = [choices, input, expected, run, compare, status]
        check(
            visible.allSatisfy {
                !$0.isHiddenOrHasHiddenAncestor && $0.frame.width > 0 && $0.frame.height > 0
            } && choices.accessibilityLabel() != nil && run.accessibilityLabel() != nil,
            "143 visible and labelled test controls at minimum size")
        try require(run.isEnabled && !compare.isEnabled, "143 authoring does not run a test")
        // Stop in the same turn, before a tiny test can deliver its queued completion.
        try dispatch(run)
        let stop = try action("rules.stopCases", sheet)
        try dispatch(stop)
        check(
            run.isEnabled && !stop.isEnabled && !compare.isEnabled && status.stringValue.contains("stopped"),
            "143 Stop immediately retires the pending result")
        let started = ProcessInfo.processInfo.systemUptime
        run.performClick(nil)
        guard
            spinUntil(
                "143 exact mismatch despite equivalent Unicode",
                {
                    compare.isEnabled && status.stringValue.contains("differs at byte")
                })
        else { return }
        check(
            status.stringValue.contains("differs at byte 26."),
            "143 one-based UTF-8 offset includes emoji, mixed endings and Hebrew")
        print(
            "143 single test including click and UI result (ms)",
            (ProcessInfo.processInfo.systemUptime - started) * 1000)
        try recordReviewAppearances(sheet, as: "143-mismatch")
        compare.performClick(nil)
        guard spinUntil("143 Compare presents both sides", { service.windows.first?.projection != nil }) else { return }
        let result = try requireValue(service.windows.first, "143 comparison")
        check(
            result.original?.snapshot.bytes == Data(wrong.utf8) && result.modified?.snapshot.bytes == Data(actual.utf8)
                && result.original?.canRefresh == false && result.modified?.canRefresh == false
                && !result.merge.canPerform(.chooseDestination) && !result.merge.canPerform(.applySelected),
            "143 exact expected and actual bytes in a fixed comparison with no apply destination")
        result.window?.close()
        let mismatch = status.stringValue
        replace(expected, actual)
        check(
            !compare.isEnabled && status.stringValue != mismatch,
            "143 byte-only change invalidates the verdict and Compare")
        add.performClick(nil)
        check(
            choices.numberOfItems == 2 && choices.indexOfSelectedItem == 1 && input.string.isEmpty
                && expected.string.isEmpty,
            "143 Add selects an independent blank pair")
        try require(sheet.makeFirstResponder(input), "143 keyboard entry in test input")
        typeKeys("Tea", in: sheet)
        replace(expected, "Coffee")
        choices.selectItem(at: 0)
        let select = try requireValue(choices.action, "143 test selection action")
        try require(NSApp.sendAction(select, to: choices.target, from: choices), "143 select first test")
        check(
            input.string.utf8.elementsEqual(source.utf8) && expected.string.utf8.elementsEqual(actual.utf8),
            "143 switching restores exact mixed endings, combining characters and RTL text")
        run.performClick(nil)
        guard
            spinUntil(
                "143 rerun after correcting the expected bytes",
                {
                    run.isEnabled && status.stringValue.contains("2 of 2 passed") && !compare.isEnabled
                })
        else { return }
        try recordReviewAppearances(sheet, as: "143-passed")
        try use(sheet, in: parent)
        check(
            try parent.isDocumentEdited && Data(contentsOf: path) == original && sample.string == "Independent sample",
            "143 Use stages the cases without writing or replacing the ordinary sample")
        try action("automation.manager.save", parent).performClick(nil)
        let saved = try Data(contentsOf: path)
        let local = try requireValue(AutomationLibrary.readIfPresent(at: path), "143 saved library")
        let pairs = [RuleTestCase(input: source, expected: actual), RuleTestCase(input: "Tea", expected: "Coffee")]
        check(
            !parent.isVisible && saved != original && local.workflows == [definition]
                && local.ruleTests == [definition.id.uuidString: pairs],
            "143 Save persists both exact pairs under the workflow ID without changing its rules")

        let fresh = controller()
        let reopened = try manager(fresh)
        let restored = try rules(reopened)
        try action("rules.cases", restored).performClick(nil)
        let list = try picker(restored)
        let fields = try controls(restored)
        let left = try requireValue(textView("Test input", in: fields), "143 reopened input")
        let right = try requireValue(textView("Expected output", in: fields), "143 reopened expectation")
        check(
            list.numberOfItems == 2 && left.string.utf8.elementsEqual(source.utf8)
                && right.string.utf8.elementsEqual(actual.utf8)
                && button("rules.compareCase", in: fields)?.isEnabled == false,
            "143 fresh manager reopens the exact cases without a live test result")
        try action("rules.removeCase", restored).performClick(nil)
        check(
            list.numberOfItems == 1 && left.string == "Tea" && right.string == "Coffee",
            "143 removing the first pair keeps the keyboard-entered second pair")
        let cancel = try action("rules.caseCancel", restored)
        check(cancel.keyEquivalent == "\u{1b}", "143 Escape remains Cancel in test mode")
        press(53, "\u{1b}", in: restored)
        spinUntil("143 cancel rules") { reopened.attachedSheet == nil }
        check(!reopened.isDocumentEdited, "143 editor Cancel discards the staged removal")
        let again = try rules(reopened)
        try action("rules.cases", again).performClick(nil)
        check(try picker(again).numberOfItems == 2, "143 cancelled removal leaves both pairs")
        try action("rules.removeCase", again).performClick(nil)
        try use(again, in: reopened)
        try action("automation.manager.cancel", reopened).performClick(nil)
        check(
            try !reopened.isVisible && Data(contentsOf: path) == saved && board.changeCount == generation,
            "143 manager Cancel leaves the private library and isolated clipboard unchanged")

        let managerAgain = try manager(fresh)
        try action("automation.json", managerAgain).performClick(nil)
        let json = try requireValue(managerAgain.attachedSheet, "143 advanced editor")
        let field = try requireValue(textView("Automation library JSON", in: controls(json)), "143 advanced text")
        check(
            !field.string.contains("ruleTests") && !field.string.contains("🍵"),
            "143 local cases stay out of Advanced JSON")
        var proposed = local
        proposed.workflows[0].id = UUID()
        proposed.ruleTests = [:]
        field.string = String(decoding: try proposed.encoded(), as: UTF8.self)
        try action("automation.json.save", json).performClick(nil)
        check(
            json.isVisible && field.accessibilityHelp()?.contains("local tests") == true,
            "143 same name with new identity cannot orphan hidden cases")
        proposed.workflows[0].id = definition.id
        proposed.workflows[0].name = "Morning drinks"
        field.string = String(decoding: try proposed.encoded(), as: UTF8.self)
        try action("automation.json.save", json).performClick(nil)
        spinUntil("143 revised JSON accepted") { managerAgain.attachedSheet == nil }
        try action("automation.duplicate", managerAgain).performClick(nil)
        try action("automation.manager.save", managerAgain).performClick(nil)
        let renamed = try requireValue(AutomationLibrary.readIfPresent(at: path), "143 renamed library")
        check(
            renamed.workflows.count == 2 && renamed.workflows.first?.name == "Morning drinks"
                && renamed.ruleTests == local.ruleTests,
            "143 rename retains tests and Duplicate leaves them with the original")

        var staged: [RuleTestCase]?
        AutomationStepEditor.present(definition, cases: [], comparisonService: service, availableBytes: 1) { _, tests in
            staged = tests
        }
        let bounded = try requireValue(FormPanel.frontWindow, "143 bounded draft")
        try action("rules.cases", bounded).performClick(nil)
        try action("rules.addCase", bounded).performClick(nil)
        let boundedInput = try requireValue(textView("Test input", in: controls(bounded)), "143 last byte")
        replace(boundedInput, "ab")
        try action("rules.back", bounded).performClick(nil)
        check(
            boundedInput.string == "ab" && !boundedInput.isHiddenOrHasHiddenAncestor && staged == nil,
            "143 over-budget draft stays editable")
        replace(boundedInput, "a")
        try action("rules.back", bounded).performClick(nil)
        try action("rules.use", bounded).performClick(nil)
        check(staged == [.init(input: "a", expected: "")], "143 corrected pair fits the remaining byte")

    }

    static func transferProgressChecks() throws {
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        parent.isReleasedWhenClosed = false
        parent.makeKeyAndOrderFront(nil)
        defer { parent.close() }
        var finished = false
        let job = Task.detached { () throws -> PortableToolStore in
            try await Task.sleep(for: .seconds(5))
            throw FormFailure.changed
        }
        defer { job.cancel() }
        Task { @MainActor in
            defer { finished = true }
            do {
                _ = try await PortableToolPanels.prepare(job, parent: parent)
                check(false, "128 stop returned a snapshot")
            } catch is CancellationError { check(true, "128 Stop cancels preparation before review") } catch {
                check(false, "128 wrong preparation failure")
            }
        }
        guard spinUntil("128 delayed progress", { parent.attachedSheet?.identifier?.rawValue == "portable.progress" })
        else { return }
        let panel = try requireValue(parent.attachedSheet, "128 progress")
        let stop = try requireValue(button("portable.stop", in: descendants(panel.contentView!)), "128 Stop button")
        check(stop.keyEquivalent == "\u{1b}", "128 preparation offers Escape")
        let progress = try requireValue(
            descendants(panel.contentView!).compactMap { $0 as? NSProgressIndicator }.first, "128 progress indicator")
        check(
            progress.accessibilityLabel() == "Checking snippets and automations…",
            "128 preparation names its progress indicator")
        try recordReviewAppearances(panel, as: "128-progress")
        stop.performClick(nil)
        spinUntil("128 no lingering busy sheet") { finished && parent.attachedSheet == nil }
    }

    static func transferChecks() throws {
        let support = try IsolatedSupportDirectory("PortableToolsChecks")
        defer { support.restore() }
        let path = AppStorage.url(.automations), snippets = AppStorage.url(.snippets)
        let file = support.url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 810, height: 634), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let editor = TTEditor(frame: window.contentView!.bounds)
        window.contentView = editor
        editor.text = "Unrelated text\r\n"
        editor.resetUndoHistory()
        editor.setSavePoint()
        let revision = editor.revision
        editor.readOnly = true
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        var runs = 0
        let controller = AutomationController(editorProvider: { editor }, newDocument: { _ in runs += 1 })
        controller.onInvocation = { runs += 1 }
        var source = AutomationDefinition.remindersExample
        source.destinationID = "private-test-list"
        source.shortcut = "k"
        var library = AutomationLibrary(workflows: [source])
        library.ruleTests = [source.id.uuidString: [.init(input: "local-only", expected: "private")]]
        try controller.persistLibrary(library)
        let original = try Data(contentsOf: path)
        var saved = SnippetLibrary()
        saved.snippets = [.init(name: "Hello", body: "Hello $1\r\n"), .init(name: "Skip", body: "leave behind")]
        let originalSnippets = try saved.encoded()
        try originalSnippets.write(to: snippets)
        var ready = false
        let fingerprint = WorkspaceStore.fingerprint(original)
        let delayed = Task.detached {
            try await Task.sleep(for: .milliseconds(650))
            return try PortableToolStore(storage: path, fingerprint: fingerprint, source: nil)
        }
        Task { @MainActor in
            defer { ready = true }
            do {
                _ = try await PortableToolPanels.prepare(delayed, parent: window)
                check(window.attachedSheet == nil, "128 delayed success releases parent for review")
            } catch { check(false, "128 delayed preparation failed") }
        }
        spinUntil("128 progress before successful preparation") {
            window.attachedSheet?.identifier?.rawValue == "portable.progress"
        }
        spinUntil("128 preparation finished") { ready }
        let staleController = AutomationController(editorProvider: { editor }, newDocument: { _ in runs += 1 })
        let commands = controller.menu().items
        let output = try requireValue(
            commands.first { $0.action == NSSelectorFromString("exportTools") }, "128 export command")
        let input = try requireValue(
            commands.first { $0.action == NSSelectorFromString("importTools") }, "128 import command")
        controller.snippetManagerOpen = { true }
        check(
            !controller.validateMenuItem(output) && !controller.validateMenuItem(input),
            "128 respects open library edits")
        controller.snippetManagerOpen = { false }
        controller.canStartTransfer = { false }
        check(!controller.validateMenuItem(input), "128 refuses to start during a quit review")
        controller.canStartTransfer = { true }
        controller.exportInProgress = true
        check(!controller.validateMenuItem(input), "128 respects running Reminders exports")
        controller.exportInProgress = false
        var completed = 0, panels = 0
        controller.transferStatus = { _ in
            check(controller.publishingTools, "128 normal Quit is guarded through the publication result")
            completed += 1
        }
        controller.transferPanel.choose = { parent, importing in
            check(parent === window && importing == (panels > 0), "128 requests the file choice at the correct stage")
            panels += 1
            return file
        }
        func run(_ item: NSMenuItem, cancel: Bool = false) throws {
            let action = try requireValue(item.action, "128 transfer selector")
            try require(
                controller.validateMenuItem(item) && NSApp.sendAction(action, to: controller, from: item),
                "128 invoke command")
            check(!controller.validateMenuItem(item), "128 refuses a competing transfer")
            guard
                spinUntil(
                    "128 transfer sheet opens", { window.attachedSheet?.identifier?.rawValue == "portable.review" })
            else { return }
            let content = try requireValue(window.attachedSheet?.contentView, "128 review content")
            let views = descendants(content)
            let table = try requireValue(views.compactMap { $0 as? NSTableView }.first, "128 table")
            let accept = try requireValue(button("portable.review.accept", in: views), "128 add")
            try require(!accept.isEnabled, "128 starts with nothing included")
            for index in [0, table.numberOfRows - 1] {
                let option = try requireValue(
                    table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSButton, "128 include")
                option.performClick(nil)
            }
            try require(accept.isEnabled, "128 explicit choice enables action")
            if cancel {
                try requireValue(button("portable.review.cancel", in: views), "128 cancel").performClick(nil)
            } else {
                accept.performClick(nil)
            }
            spinUntil("128 release of transfer state") {
                window.attachedSheet == nil && controller.validateMenuItem(item)
            }
        }
        try run(output, cancel: true)
        check(
            panels == 0 && completed == 0 && !FileManager.default.fileExists(atPath: file.path),
            "128 export cancellation precedes the save panel")
        try run(output)
        let bytes = try Data(contentsOf: file)
        let json = String(decoding: bytes, as: UTF8.self)
        check(
            completed == 1 && !json.contains("private") && !json.contains("local-only")
                && !json.contains("leave behind"), "128 writes only reviewed public fields")
        try run(input, cancel: true)
        check(
            try Data(contentsOf: path) == original && Data(contentsOf: snippets) == originalSnippets && completed == 1,
            "128 import Cancel preserves both stores")
        let exporter = try PortableToolStore(storage: path, fingerprint: fingerprint, source: nil)
        rejects("128 refuses to replace an existing export") { try exporter.export([0], to: file) }
        rejects("128 refuses the settings directory") {
            try exporter.export([0], to: support.url.appendingPathComponent("new.json"))
        }
        let importer = try PortableToolStore(storage: path, fingerprint: fingerprint, source: file)
        try PortableToolStore.withLock(at: path) {
            rejects("128 competing lock prevents either publication") { _ = try importer.add([0, 1]) }
        }
        try (originalSnippets + Data(" ".utf8)).write(to: snippets)
        rejects("128 changed snippet bytes block an automation import") { _ = try importer.add([1]) }
        try originalSnippets.write(to: snippets)
        try (original + Data(" ".utf8)).write(to: path)
        rejects("128 changed automation bytes block a snippet import") { _ = try importer.add([0]) }
        try original.write(to: path)
        try withIsolatedSupportDirectory("PartialTransfer") { folder in
            let automationURL = AppStorage.url(.automations, under: folder)
            try original.write(to: automationURL)
            let plan = try PortableToolStore(storage: automationURL, fingerprint: fingerprint, source: file)
            rejects("128 partial failure names the committed library", message: "Snippets were added") {
                _ = try plan.add([0, 1], beforeAutomationWrite: { throw FormFailure.changed })
            }
            let partial = try SnippetLibrary.decode(Data(contentsOf: AppStorage.url(.snippets, under: folder)))
            check(
                try partial.snippets.count == 1 && Data(contentsOf: automationURL) == original,
                "128 partial failure retains the previous automation bytes")
            let retry = try PortableToolStore(storage: automationURL, fingerprint: fingerprint, source: file)
            let result = try retry.add([1])
            check(
                try result?.0.workflows.count == 2
                    && SnippetLibrary.decode(Data(contentsOf: AppStorage.url(.snippets, under: folder))).snippets
                        == partial.snippets,
                "128 retry adds only the missing automation")
        }
        try run(input)
        let after = try requireValue(AutomationLibrary.readIfPresent(at: path), "128 reloaded library")
        let copies = try SnippetLibrary.decode(Data(contentsOf: snippets))
        check(
            completed == 2 && !controller.publishingTools && runs == 0 && editor.revision == revision
                && !editor.modified && editor.readOnly,
            "128 transfer preserves the read-only document and never runs an automation")
        check(
            after.workflows.count == 2 && after.workflows[0] == source && after.ruleTests == library.ruleTests
                && after.workflows[1].destinationID == nil && after.workflows[1].shortcut == nil
                && after.workflows[1].id != source.id,
            "128 original tests and list persist and the imported workflow is unbound after reload")
        check(
            copies.snippets.count == 3 && copies.snippets.prefix(2).elementsEqual(saved.snippets)
                && copies.snippets.last?.name == "Hello Copy", "128 adds a snippet without replacing either original")
        check(
            controller.menu().items.contains { $0.title == "Add to Reminders Copy" },
            "128 immediately refreshes saved automation commands")
        rejects("128 a stale writer cannot undo the import") { try staleController.persistLibrary(library) }
        let list = ReminderDestination(id: "only", title: "Local", source: "Local", writable: true)
        let picker = AutomationController.reminderDestinationAlert(
            writable: [list], count: 1, saved: after.workflows.last?.destinationID, suggestions: false)
        check(picker.choice.selectedItem == nil, "128 even one writable list requires a local choice")
    }

    static func main() {
        Checks.run("AutomationControllerChecks") {
            let isolatedSupport = try IsolatedSupportDirectory("TextTankAutomationControllerChecks"),
                root = isolatedSupport.url
            defer { isolatedSupport.restore() }
            NativeFixtureEnvironment.install()
            defer { NativeFixtureEnvironment.restore() }
            _ = NSApplication.shared
            Checks.section("069 reminder import") { try reminderImportChecks() }
            Checks.section("144 file review") { try fileReviewChecks() }
            Checks.section("128 preparation") { try transferProgressChecks() }
            Checks.section("128 transfer commands") { try transferChecks() }
            Checks.section("128 transfer review") { try portableToolsReviewChecks() }
            Checks.section("142 linked rules") { try reuseRuleChecks() }
            Checks.section("143 local rule test cases") { try ruleCaseChecks() }
            Checks.section("editable reminder review") { reminderReviewChecks() }
            Checks.section("063 previous exports") { try previousExportReviewChecks() }
            Checks.section("150 suggested reminder review") { try suggestedReminderChecks() }
            Checks.section("horizontal dialog actions") { try horizontalDialogChecks() }
            Checks.section("legacy automation close review") { try legacyManagerCloseChecks() }
            Checks.section("modeless Unicode controller conflict") { try staleModelessJSONCheck() }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered,
                defer: false)
            let editor = TTEditor(frame: window.contentView!.bounds)
            window.contentView = editor
            var newDocumentCalls = 0
            let controller = AutomationController(
                editorProvider: { editor }, newDocument: { _ in newDocumentCalls += 1 })
            let path = root.appendingPathComponent("Automations.json")
            var saved = try AutomationLibrary.decode(Data(contentsOf: path))
            // The native drop-down host outlives the section that installs it.
            let toolbarHost = AutomationToolbarHost(controller)
            check(
                saved.workflows == [AutomationDefinition.remindersExample],
                "a new configuration seeds only Add to Reminders")
            // The app ships no recipe automation; the checks below run a user's own strict cleanup.
            saved = AutomationLibrary(workflows: [.recipeFixture, .remindersExample])
            try controller.persistLibrary(saved)
            Checks.section("150 suggested task command") { try suggestedTaskCommandChecks(controller, editor, window) }
            Checks.section("063 previous exports through the controller") {
                try previousExportRoute(controller, editor, window, path: path, saved: saved)
            }
            Checks.section("Markdown review command") {
                let original = "- [ ] Tea 🍵\r\n- [x] Done\r\n"
                editor.text = original
                let revision = editor.revision
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(editor)
                defer { window.orderOut(nil) }
                guard
                    let command = controller.menu().items.first(where: { $0.title.hasPrefix("Send Unchecked Markdown") }
                    ),
                    let action = command.action
                else {
                    check(false, "Markdown command installed")
                    return
                }
                controller.taskSourceFocused = { false }
                check(!controller.validateMenuItem(command), "other fields cannot send editor tasks")
                controller.taskSourceFocused = { true }
                check(controller.validateMenuItem(command), "source command enabled")
                let response = drivingModal(
                    timeout: 4,
                    { _, views in
                        guard
                            let entire = views.compactMap({ $0 as? NSButton }).first(where: {
                                $0.title == "Entire Document"
                            })
                        else { return false }
                        entire.performClick(nil)
                        return true
                    }
                ) { NSApp.sendAction(action, to: controller, from: command) }
                check(response.value && response.acted && !response.timedOut, "choose scope from the actual menu")
                guard spinUntil("a task review is attached", { window.attachedSheet != nil }),
                    let sheet = window.attachedSheet, let content = sheet.contentView
                else { return }
                let controls = descendants(content)
                check(
                    field("reminders.title", in: controls)?.stringValue == "Tea 🍵"
                        && controls.compactMap { $0 as? NSTableView }.first?.numberOfRows == 1
                        && !controller.validateMenuItem(command), "only open tasks, no reentry")
                sheet.cancelOperation(nil)
                spinUntil("Escape ends review without requesting access") { !controller.exportInProgress }
                check(
                    editor.text == original && editor.revision == revision && window.attachedSheet == nil,
                    "cancelling a task export preserves the exact source revision")
            }
            Checks.section("local Shortcut migration") {
                var sample = AutomationDefinition(
                    id: UUID(), name: "Old name", input: .selection, steps: [.init(kind: .removeBlankLines)],
                    output: .editor)
                try controller.persistLibrary(.init(workflows: saved.workflows + [sample]))
                sample.name = "New name"
                try controller.persistLibrary(.init(workflows: saved.workflows + [sample]))
                let before = try Data(contentsOf: path)
                let reopened = try AutomationLibrary.forSuppliedText(at: path)
                check(
                    try reopened.legacyShortcut("Old name").id == sample.id
                        && reopened.suppliedTextAutomation(id: sample.id).name == "New name"
                        && Data(contentsOf: path) == before,
                    "manager save preserves old names and stable identities on disk")
                try controller.persistLibrary(saved)
            }
            Checks.section("direct cleanup, toolbar and recipe safety") {
                check(
                    saved.workflows[0].output == .editor && saved.workflows[1].output == .reminders,
                    "separate cleanup and send definitions")
                check(
                    controller.makeToolbarItem().menu.items.filter { $0.representedObject is String }.count == 2,
                    "the Automations drop-down lists both saved definitions")
                let source = "# Ingredients\n- **2 eggs**\n- ½ cup flour\n"
                editor.text = source
                editor.resetUndoHistory()
                editor.setSavePoint()
                // F278, F302: a macro recording is discarded when an automation runs, not when
                // the palette asks which editor is current and is then cancelled.
                var invocations = 0
                controller.onInvocation = { invocations += 1 }
                let palette = drivingModal(
                    timeout: 20,
                    { paletteWindow, views in
                        guard let cancel = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Cancel" })
                        else { return false }
                        if let filter = field("automation.palette.filter", in: views),
                            let table = views.compactMap({ $0 as? NSTableView }).first
                        {
                            filter.selectText(nil)
                            typeKeys(AutomationDefinition.recipeFixture.name, in: paletteWindow)
                            paletteWindow.makeFirstResponder(table)
                            check(
                                invocations == 0 && table.numberOfRows == 1,
                                "DG typing and leaving the actual automation filter never invokes it")
                        }
                        cancel.performClick(nil)
                        return true
                    }
                ) { controller.showPalette() }
                check(
                    palette.acted && !palette.timedOut && invocations == 0 && editor.text == source,
                    "opening and cancelling the automation palette is not an invocation")
                try controller.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                check(invocations == 1, "running a saved automation reports one invocation")
                check(
                    editor.text == "2 eggs\n½ cup flour\n",
                    "cleanup applies directly to actual editor without preview dialog")
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(editor.text == source, "direct cleanup is one Undo action")
                saved.workflows[0].name = "My recipe tidy"
                saved.workflows[0].shortcut = "k"
                saved.workflows[0].previewBeforeApply = nil
                try controller.persistLibrary(saved)
                let toolbar = NSToolbar(identifier: "TextTank.AutomationControllerChecks")
                toolbar.delegate = toolbarHost
                window.toolbar = toolbar
                let launcher = try requireValue(
                    toolbar.items.first as? NSMenuToolbarItem, "fixture: native Automations drop-down")
                let button = try requireValue(
                    launcher.menu.items.first {
                        $0.representedObject as? String == AutomationDefinition.recipeFixture.id.uuidString
                    }, "fixture: saved automation in drop-down")
                check(
                    launcher.toolbar === toolbar && launcher.view == nil && toolbar.items.count == 1,
                    "automations use one standard native drop-down without individual toolbar buttons")
                check(button.title == "★ My recipe tidy", "renaming updates the drop-down action label")
                editor.text = source
                editor.resetUndoHistory()
                check(
                    NSApp.sendAction(button.action!, to: button.target, from: button),
                    "drop-down action reaches shared stable-ID dispatcher")
                check(
                    editor.text == "2 eggs\n½ cup flour\n", "absent preview flag applies same saved definition directly"
                )
                let browserInput = try String(
                    contentsOf: TestPaths.fixtures.appendingPathComponent("recipe-browser-plain-input.txt"),
                    encoding: .utf8)
                let browserExpected = try String(
                    contentsOf: TestPaths.fixtures.appendingPathComponent("recipe-browser-cleaned-expected.txt"),
                    encoding: .utf8)
                let windowCount = NSApp.windows.count
                editor.text = browserInput
                editor.resetUndoHistory()
                editor.setSavePoint()
                check(
                    NSApp.sendAction(button.action!, to: button.target, from: button),
                    "observed browser recipe runs through actual named drop-down action")
                let cleanedRows = editor.text.components(separatedBy: .newlines).filter { !$0.isEmpty }
                check(cleanedRows.count == 28, "observed full browser recipe produces all 28 ingredient rows")
                check(
                    editor.text == browserExpected,
                    "native recipe output exactly preserves quantities options duplicates and copied spacing")
                check(
                    editor.window === window && window.contentView === editor && NSApp.windows.count == windowCount,
                    "recipe cleanup stays in same editor and window")
                check(newDocumentCalls == 0, "recipe cleanup never invokes new-document output")
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(editor.text == browserInput, "one native Undo restores exact original browser clipboard text")
                let ambiguous = browserInput + "\nunmarked ingredient continuation\n"
                editor.text = ambiguous
                editor.resetUndoHistory()
                editor.setSavePoint()
                let unchangedRevision = editor.revision
                var rejectedAmbiguous = false
                do { try controller.runSavedAutomation(id: AutomationDefinition.recipeFixture.id) } catch {
                    rejectedAmbiguous = true
                }
                check(rejectedAmbiguous, "unknown unmarked recipe row rejects cleanup")
                check(
                    editor.text == ambiguous && editor.revision == unchangedRevision && !editor.modified,
                    "ambiguous recipe rejection leaves original bytes undo and dirty state untouched")
                var slowPattern = saved
                slowPattern.workflows[0].steps = [.init(kind: .clearLinesMatching, find: "(a+)+$")]
                try controller.persistLibrary(slowPattern)
                let slowInput = String(repeating: "a", count: 32) + "!"
                editor.text = slowInput
                editor.resetUndoHistory()
                editor.setSavePoint()
                let slowRevision = editor.revision, started = ProcessInfo.processInfo.systemUptime
                var rejectedSlow = false
                do { try controller.runSavedAutomation(id: AutomationDefinition.recipeFixture.id) } catch {
                    rejectedSlow = true
                }
                check(
                    rejectedSlow && ProcessInfo.processInfo.systemUptime - started < 2,
                    "pathological user regex stops promptly before native apply")
                check(
                    editor.text == slowInput && editor.revision == slowRevision && !editor.modified,
                    "regex timeout leaves exact native document and dirty state untouched")
            }
            try controller.persistLibrary(saved)
            let beforeReload = try Data(contentsOf: path)
            var restarted = AutomationController(
                editorProvider: { editor }, newDocument: { _ in fatalError("unexpected output") })
            Checks.section("restart, menu, selections and output targets") {
                check(
                    try Data(contentsOf: path) == beforeReload,
                    "existing named configuration is not replaced or rewritten by presets")
                check(
                    restarted.makeToolbarItem().menu.items.contains {
                        $0.representedObject as? String == AutomationDefinition.recipeFixture.id.uuidString
                            && $0.title == "★ My recipe tidy"
                    } == true, "drop-down stable identity survives configuration reload")
                let menuItem = try requireValue(
                    restarted.menu().items.first(where: {
                        ($0.representedObject as? String) == AutomationDefinition.recipeFixture.id.uuidString
                    }), "fixture: the automation has a menu item")
                check(
                    menuItem.title == "My recipe tidy" && menuItem.keyEquivalent == "k",
                    "menu and shortcut use renamed saved definition")
                saved.workflows[0].input = .selection
                try restarted.persistLibrary(saved)
                let selectionSource = "before\n- 2 eggs\n- ½ cup flour\nafter"
                editor.text = selectionSource
                editor.resetUndoHistory()
                check(
                    editor.setSelectionAnchor(
                        "before\n".utf8.count, caret: "before\n- 2 eggs\n- ½ cup flour\n".utf8.count),
                    "selection test captures exact ingredient range")
                try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                check(
                    editor.text == "before\n2 eggs\n½ cup flour\nafter",
                    "configured selection cleanup preserves surrounding document")
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(editor.text == selectionSource, "selection cleanup undoes together")
                let multiSource = "- 2 eggs | - ½ cup flour"
                editor.text = multiSource
                editor.resetUndoHistory()
                editor.setSavePoint()
                check(
                    editor.setSelectionRanges([
                        TTSelectionRange(anchor: 0, caret: 8),
                        TTSelectionRange(anchor: multiSource.utf8.count, caret: 11)
                    ]), "set separate reversed Unicode selections")
                try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                check(
                    editor.text == "2 eggs | ½ cup flour", "automation transforms each captured selection independently"
                )
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(editor.text == multiSource, "multiple automation selections undo together")
                saved.workflows[0].steps = [.init(kind: .clearLinesMatching, find: "(a+)+$")]
                try restarted.persistLibrary(saved)
                let multiFailure = "safe | " + String(repeating: "a", count: 32) + "!"
                editor.text = multiFailure
                editor.resetUndoHistory()
                editor.setSavePoint()
                _ = editor.setSelectionRanges([
                    TTSelectionRange(anchor: 0, caret: 4),
                    TTSelectionRange(anchor: 7, caret: multiFailure.utf8.count)
                ])
                rejects("a later selection that times out rejects the whole run") {
                    try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                }
                check(
                    editor.text == multiFailure && !editor.modified,
                    "later selection failure preserves all earlier selections")
                saved.workflows[0].steps = AutomationDefinition.recipeFixture.steps
                _ = editor.setSelectionAnchor(0, caret: 0)
                saved.workflows[0].input = .document
                saved.workflows[0].output = .newDocument
                var capturedNewDocument: String?
                let outputController = AutomationController(
                    editorProvider: { editor }, newDocument: { capturedNewDocument = $0 })
                try outputController.persistLibrary(saved)
                editor.text = "- eggs\n- flour"
                editor.resetUndoHistory()
                editor.setSavePoint()
                _ = editor.setSelectionRanges([
                    TTSelectionRange(anchor: 0, caret: 6),
                    TTSelectionRange(anchor: 7, caret: 14)
                ])
                try outputController.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                check(
                    editor.text == "- eggs\n- flour" && !editor.modified && capturedNewDocument == "eggs\nflour",
                    "document input external output never mutates multi-selection editor")
                // The separate output controller has just published a newer library.
                rejects("128 stale controller cannot overwrite the output controller") {
                    try restarted.persistLibrary(saved)
                }
                restarted = AutomationController(
                    editorProvider: { editor }, newDocument: { _ in fatalError("unexpected output") })
                saved.workflows[0].output = .editor
                try restarted.persistLibrary(saved)
                _ = editor.setSelectionAnchor(0, caret: 0)
                editor.readOnly = true
                rejects("read-only editor rejects the automation as read-only", message: "This document is read-only") {
                    try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id)
                }
                check(
                    editor.text == "- eggs\n- flour" && !editor.modified,
                    "read-only automation explicitly rejects without changes")
                // G369: the read-only reason comes before any parameter prompt or preview.
                let unprompted = saved
                saved.workflows[0].steps = [
                    .init(kind: .replaceLiteral, find: "eggs", replacement: "milk", askForFind: true)
                ]
                saved.workflows[0].previewBeforeApply = true
                try restarted.persistLibrary(saved)
                var prompted = false, refusal = ""
                let lockedRun = drivingModal(
                    timeout: 10,
                    { _, _ in
                        prompted = true
                        NSApp.abortModal()
                        return true
                    }
                ) {
                    do { try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id) } catch {
                        refusal = error.localizedDescription
                    }
                }
                check(
                    !prompted && !lockedRun.timedOut && refusal.contains("This document is read-only"),
                    "a read-only document refuses an automation before its prompts and preview")
                check(
                    editor.text == "- eggs\n- flour" && !editor.modified,
                    "an automation refused before its prompts changes nothing")
                saved = unprompted
                try restarted.persistLibrary(saved)
                editor.readOnly = false
                // F207: while a Reminders export runs, automation commands say so instead of doing nothing.
                restarted.exportInProgress = true
                rejects(
                    "running an automation during a Reminders export says an export is in progress",
                    message: "A Reminders export is in progress"
                ) { try restarted.runSavedAutomation(id: AutomationDefinition.recipeFixture.id) }
                var explained = ""
                let managing = drivingModal(
                    timeout: 10,
                    { modal, views in
                        explained = views.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                        NSApp.abortModal()
                        return true
                    }
                ) { restarted.manage() }
                check(
                    managing.acted && !managing.timedOut && explained.contains("A Reminders export is in progress"),
                    "Manage Automations during a Reminders export explains why it does not open")
                check(
                    editor.text == "- eggs\n- flour" && !editor.modified,
                    "commands refused during a Reminders export change nothing")
                restarted.exportInProgress = false
                saved.workflows[0].pinToToolbar = false
                try restarted.persistLibrary(saved)
                check(
                    restarted.contextMenu().items.filter { $0.representedObject is String }.count == 2
                        && saved.workflows[0].pinToToolbar == false,
                    "unmarking a favorite keeps both saved automations available")
            }
            Checks.section("user recipe samples") {
                // Four literal user examples run through a persisted named automation.
                // No connector or new-document output is invoked by recipe cleanup.
                let preservedWorkflow = saved.workflows[0]
                saved.workflows[0].name = "My ingredient cleanup"
                saved.workflows[0].input = .document
                saved.workflows[0].output = .editor
                saved.workflows[0].previewBeforeApply = false
                saved.workflows[0].steps =
                    try AutomationRuleSet.decode(
                        Data(contentsOf: TestPaths.fixtures.appendingPathComponent("recipe-user-samples.rules.json"))
                    ).steps
                try restarted.persistLibrary(saved)
                let sampleWindows = NSApp.windows.count
                for sample in 1...4 {
                    let input = try String(
                        contentsOf: TestPaths.fixtures.appendingPathComponent("recipe-user-sample\(sample)-input.txt"),
                        encoding: .utf8)
                    let expected = try String(
                        contentsOf: TestPaths.fixtures.appendingPathComponent(
                            "recipe-user-sample\(sample)-expected.txt"), encoding: .utf8)
                    editor.text = input
                    editor.resetUndoHistory()
                    editor.setSavePoint()
                    _ = editor.setSelectionAnchor(0, caret: 0)
                    try require(editor.setBookmarks([0]), "fixture: sample \(sample) bookmark")
                    try restarted.runSavedAutomation(id: preservedWorkflow.id)
                    check(
                        editor.text.utf8.elementsEqual(expected.utf8),
                        "sample \(sample) native exact literal expected bytes")
                    check(editor.bookmarkLines == [0], "sample \(sample) document automation keeps the bookmark")
                    check(
                        editor.window === window && window.contentView === editor
                            && NSApp.windows.count == sampleWindows, "sample \(sample) uses same editor and window")
                    editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                    check(
                        editor.text.utf8.elementsEqual(input.utf8) && !editor.modified,
                        "sample \(sample) one Undo restores original bytes and savepoint")
                }
                check(newDocumentCalls == 0, "all four samples avoid new-document output")
                saved.workflows[0] = preservedWorkflow
                try restarted.persistLibrary(saved)
            }
            Checks.section("reminder export matching") {
                let now = Date()
                let confirmed = ReminderBatch(
                    id: UUID(), destinationID: "list-a", destinationTitle: "Shopping", destinationSource: "Local",
                    rows: [ReminderRow(id: UUID(), title: "2 eggs", status: .confirmed, reminderID: "fake-1")],
                    createdAt: now)
                let uncertain = ReminderBatch(
                    id: UUID(), destinationID: "list-a", destinationTitle: "Shopping", destinationSource: "Local",
                    rows: [ReminderRow(id: UUID(), title: "2 eggs", status: .uncertain)],
                    createdAt: now.addingTimeInterval(1))
                // Exercise the same journal reader as the final export review. No live store.
                @MainActor func scan(_ connector: RemindersConnector, _ rows: [String], _ list: String = "list-a")
                    throws
                    -> ReminderExportHistory
                {
                    var result: ReminderExportHistory?, failure: Error?
                    Task { @MainActor in
                        do {
                            result = try await connector.reviewHistory(
                                rows: rows, details: Array(repeating: nil, count: rows.count), destinationID: list)
                        } catch { failure = error }
                    }
                    spinUntil("063 read fixture export history") { result != nil || failure != nil }
                    if let failure { throw failure }
                    return try requireValue(result, "063 completed journal review")
                }
                let issue = ReminderJournalIssue(url: URL(fileURLWithPath: "/tmp/notes.json"), message: "unreadable")
                @MainActor func precheck(
                    _ rows: [String], _ batches: [ReminderBatch], _ issues: [ReminderJournalIssue],
                    list: String = "list-a"
                ) throws -> ReminderExportHistory {
                    let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    for batch in batches {
                        try RemindersConnector.encodedJournal(batch).write(
                            to: directory.appendingPathComponent(batch.id.uuidString + ".json"))
                    }
                    for unreadable in issues {
                        try Data("invalid".utf8).write(
                            to: directory.appendingPathComponent(unreadable.url.lastPathComponent))
                    }
                    return try scan(RemindersConnector(storageURL: directory, store: ClearCheckStore()), rows, list)
                }
                let repeats = try precheck(["2 eggs"], [confirmed, uncertain], [])
                check(
                    !repeats.incomplete && repeats.matches == [.init(exact: .init(confirmed: 1, uncertain: 1))],
                    "repeated identical export resolves existing durable uncertain batch")
                check(
                    try precheck(["3 eggs"], [confirmed], []).matches == [.init()], "changed content is distinct export"
                )
                check(
                    try precheck(["2 eggs"], [confirmed], [], list: "list-b").matches == [.init()],
                    "different destination is distinct export")
                let twice = ReminderExportHistory.Match(exact: .init(confirmed: 1))
                check(
                    try precheck(["2 eggs", "2 eggs"], [confirmed], []).matches == [twice, twice],
                    "intentional duplicate rows retain identity")
                let unrelated = try precheck(["3 eggs"], [confirmed], [issue])
                check(
                    unrelated.incomplete && unrelated.matches == [.init()],
                    "an unreadable journal and no matching export needs confirmation before sending")
                let partial = try precheck(["2 eggs"], [confirmed, uncertain], [issue])
                check(
                    partial.incomplete && partial.matches == repeats.matches,
                    "a readable matching export is offered for review even beside an unreadable journal")
                check(
                    try !precheck(["3 eggs"], [confirmed], []).incomplete && !precheck(["3 eggs"], [], []).incomplete,
                    "a readable history without a match lets the export proceed")
                check(try precheck(["2 eggs"], [], [issue]).incomplete, "only unreadable history asks")
                check(
                    AutomationController.overlapsExport(
                        rows: ["tea", "2 eggs"], destinationID: "list-a", batches: [uncertain])
                        && !AutomationController.overlapsExport(
                            rows: ["2 eggs"], destinationID: "list-b", batches: [confirmed]),
                    "subsets and reordered items still warn on the same list")
                var priorFailure = uncertain
                priorFailure.rows[0].status = .failed
                check(
                    AutomationController.resumeWarning(priorFailure, batches: [priorFailure, confirmed], issues: [])
                        != nil
                        && AutomationController.resumeWarning(priorFailure, batches: [priorFailure], issues: [issue])
                            != nil
                        && AutomationController.resumeWarning(priorFailure, batches: [priorFailure], issues: []) == nil,
                    "retry warns about another send or unreadable records")
                let older = ReminderBatch(
                    id: UUID(), destinationID: "list-a", destinationTitle: "Shopping", destinationSource: "Local",
                    rows: [
                        ReminderRow(id: UUID(), title: "tea", status: .confirmed, reminderID: "fake-2"),
                        ReminderRow(id: UUID(), title: "jam", status: .failed)
                    ], createdAt: now.addingTimeInterval(-60))
                check(
                    AutomationController.clearableBatches([confirmed, uncertain, older]).map(\.id) == [confirmed.id],
                    "only batches whose every row is confirmed are offered for clearing")
                check(
                    AutomationController.historyOrder([older, uncertain, confirmed]).map(\.id)
                        == [uncertain.id, confirmed.id, older.id], "export history lists the newest batch first")
                let manyIssues = (0..<12).map {
                    ReminderJournalIssue(url: URL(fileURLWithPath: "/tmp/bad-\($0).json"), message: "unreadable")
                }
                let summary = AutomationController.issueSummary(manyIssues)
                check(
                    summary.contains("bad-0.json: unreadable") && summary.contains("bad-9.json")
                        && !summary.contains("bad-10.json") && summary.hasSuffix("and 2 more"),
                    "unreadable journals are named, ten at most, with a count of the rest")
                check(
                    AutomationController.journalFailureHeader(CocoaError(.fileWriteNoPermission)).contains("uncertain")
                        && AutomationController.journalFailureHeader(CocoaError(.fileWriteNoPermission)).contains(
                            CocoaError(.fileWriteNoPermission).localizedDescription),
                    "the journal failure header names the cause and the uncertain item in Export History")

                let unconfirmed = PublishedFileSyncFailure(
                    failure: FileOperationFailure(
                        EIO, operation: "synchronize export record", path: "/owned/export.json"))
                let unconfirmedHeader = AutomationController.journalFailureHeader(unconfirmed)
                check(
                    unconfirmedHeader.contains(unconfirmed.localizedDescription)
                        && unconfirmedHeader.contains("may already show the updated result")
                        && unconfirmedHeader.contains("Check Reminders"),
                    "a visible but unconfirmed acknowledgement explains the retained result and how to reconcile it")

                // Clearing through the connector, with an injected store: no EventKit access.
                let exportsFolder = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "TextTankReminderClear-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: exportsFolder) }
                let store = ClearCheckStore()
                let connector = RemindersConnector(storageURL: exportsFolder, store: store)
                var exported: ReminderBatch?, retained: ReminderBatch?, failure: Error?
                let work = Task { @MainActor in
                    do {
                        exported = try await connector.export(
                            rows: ["2 eggs"], destinationID: "list-a", batchID: UUID())
                        store.uncertain = true
                        retained = try await connector.export(
                            rows: ["2 eggs"], destinationID: "list-a", batchID: UUID())
                    } catch { failure = error }
                }
                spinUntil("reminder fixture exports finish") { exported != nil && retained != nil || failure != nil }
                _ = work
                let first = try requireValue(exported, "fixture: confirmed export \(String(describing: failure))")
                let kept = try requireValue(retained, "fixture: uncertain export")
                let removed = try connector.deleteConfirmedBatches(ids: [first.id, kept.id])
                check(removed == [first.id] && store.saves == 2, "clear removes the confirmed batch and sends nothing")
                let remaining = try scan(connector, ["2 eggs"])
                check(
                    try !remaining.incomplete && remaining.matches == [.init(exact: .init(uncertain: 1))]
                        && connector.scanBatches().batches.map(\.id) == [kept.id],
                    "after a clear the retained uncertain batch with the same rows is still matched")
                check(
                    try connector.deleteConfirmedBatches(ids: [kept.id]).isEmpty
                        && scan(connector, ["2 eggs"]).matches == remaining.matches
                        && precheck(["2 eggs"], connector.scanBatches().batches.filter { $0.id != kept.id }, []).matches
                            == [.init()],
                    "an uncertain batch cannot be cleared; without it the cleared rows no longer match")
            }
            Checks.section("modal keyboard chain") {
                let beforeModal = try Data(contentsOf: path)
                try modalKeyboardChecks(restarted)
                check(
                    try Data(contentsOf: path) == beforeModal,
                    "Cancel from keyboard-edited rule draft preserves saved definitions")
            }
            Checks.section("rule list editing") { ruleListChecks() }
            Checks.section("audit package 15") { try package15Checks(root: root) }
            Checks.section("large-input worker path") {
                // F124 and G409: every run is on a worker; one that outlasts the short wait gets the
                // modal progress panel, whatever the size of its input.
                let slowRules =
                    Array(repeating: AutomationDefinition.Step(kind: .trimWhitespace), count: 25)
                    + [.init(kind: .removeBlankLines)]
                let workflowID = saved.workflows[0].id
                var large = saved
                large.workflows[0].input = .document
                large.workflows[0].output = .editor
                large.workflows[0].previewBeforeApply = false
                large.workflows[0].steps = slowRules
                try restarted.persistLibrary(large)
                let rows = (0..<100000).map { "row \($0)" }
                let largeInput = rows.map { "  \($0)  " }.joined(separator: "\n\n") + "\n",
                    largeExpected = rows.joined(separator: "\n") + "\n"
                try require(
                    largeInput.utf8.count > 4 * 262144, "fixture: the input is well over the 256 KiB worker threshold")
                @MainActor func load(_ text: String) -> UInt {
                    editor.text = text
                    editor.resetUndoHistory()
                    editor.setSavePoint()
                    _ = editor.setSelectionAnchor(0, caret: 0)
                    return editor.revision
                }
                _ = load(largeInput)
                var progressCancelKey: String?
                let applied = try drivingModal(
                    timeout: 60,
                    { _, views in
                        guard let cancel = button("automation.transform.cancel", in: views) else { return false }
                        progressCancelKey = cancel.keyEquivalent
                        return true
                    }
                ) { try restarted.runSavedAutomation(id: workflowID) }
                check(
                    applied.acted && !applied.timedOut,
                    "a run that outlasts the short wait runs behind the modal progress panel, which closes itself")
                check(progressCancelKey == "\u{1b}", "Escape presses Cancel in the automation progress panel")
                check(editor.text == largeExpected, "the worker result replaces the large document exactly")
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(
                    editor.text == largeInput && !editor.modified,
                    "a large-input automation is one Undo back to the save point")
                // Cancel while a step that checks for cancellation is running.
                large.workflows[0].steps = Array(repeating: .init(kind: .trimWhitespace), count: 100)
                try restarted.persistLibrary(large)
                var revision = load(largeInput)
                var clickedAt: TimeInterval?, cancelError: Error?
                var cancelled = drivingModal(
                    timeout: 60,
                    { _, views in
                        guard let cancel = button("automation.transform.cancel", in: views) else { return false }
                        clickedAt = ProcessInfo.processInfo.systemUptime
                        cancel.performClick(nil)
                        return true
                    }
                ) { do { try restarted.runSavedAutomation(id: workflowID) } catch { cancelError = error } }
                var afterCancel = ProcessInfo.processInfo.systemUptime - (clickedAt ?? 0)
                check(
                    cancelled.acted && !cancelled.timedOut && cancelError != nil,
                    "Cancel in the progress panel ends a large run with an error")
                check(afterCancel < 1, "Cancel during a line-by-line step returns within a second")
                check(
                    editor.text == largeInput && editor.revision == revision && !editor.modified,
                    "a cancelled large run leaves text, revision and save point untouched")
                // F110: Cancel ends the modal itself. One Markdown pass over this single line takes
                // seconds and cannot be interrupted, so before the repair the panel stayed up until the
                // pass had finished. Should that pass ever become fast, no panel appears and the first
                // check below fails: pick another long uninterruptible step then.
                let stubbornInput = String(repeating: "*a ", count: 6000)
                large.workflows[0].steps = [.init(kind: .removeMarkdownFormatting)]
                try restarted.persistLibrary(large)
                revision = load(stubbornInput)
                clickedAt = nil
                cancelError = nil
                cancelled = drivingModal(
                    timeout: 120,
                    { _, views in
                        guard let cancel = button("automation.transform.cancel", in: views) else { return false }
                        clickedAt = ProcessInfo.processInfo.systemUptime
                        cancel.performClick(nil)
                        return true
                    }
                ) { do { try restarted.runSavedAutomation(id: workflowID) } catch { cancelError = error } }
                afterCancel = ProcessInfo.processInfo.systemUptime - (clickedAt ?? 0)
                check(
                    cancelled.acted && !cancelled.timedOut
                        && cancelError?.localizedDescription == "Automation cancelled. Nothing was changed.",
                    "Cancel during an uninterruptible step ends the run with the cancellation error")
                check(
                    editor.text == stubbornInput && editor.revision == revision && !editor.modified,
                    "a run cancelled during an uninterruptible step leaves text, revision and save point untouched")
                check(
                    afterCancel < 1,
                    "F110 Cancel during an uninterruptible step closes the progress panel within a second")
                check(NSApp.modalWindow == nil, "no modal session is left open after Cancel")
                // F118: the panel is ended through the run loop, so a run started from a main-queue
                // block still completes. The main queue is not drained while that block is in a modal.
                large.workflows[0].steps = slowRules
                try restarted.persistLibrary(large)
                _ = load(largeInput)
                var nestedFinished = false, nestedActed = false, nestedTimedOut = false, nestedError: Error?
                DispatchQueue.main.async {
                    let nested = drivingModal(
                        timeout: 60, { _, views in button("automation.transform.cancel", in: views) != nil }
                    ) { do { try restarted.runSavedAutomation(id: workflowID) } catch { nestedError = error } }
                    nestedActed = nested.acted
                    nestedTimedOut = nested.timedOut
                    nestedFinished = true
                }
                spinUntil(timeout: 120, "the run started from a main-queue block") { nestedFinished }
                check(
                    nestedActed && !nestedTimedOut && nestedError == nil,
                    "F118 a run started from a main-queue block closes its own progress panel")
                check(editor.text == largeExpected, "F118 the run started from a main-queue block applies its result")
                // G409: a small input also runs on the worker. This one grows and shrinks for a long
                // time; before the repair it ran on the main thread with no panel and no Cancel.
                let grow: [AutomationDefinition.Step] = (0..<12).map {
                    .init(
                        kind: .replaceLiteral, find: $0 % 2 == 0 ? "a" : "b", replacement: $0 % 2 == 0 ? "bb" : "aa")
                }
                let shrink = AutomationDefinition.Step(
                    kind: .replaceLiteral, find: String(repeating: "a", count: 4096), replacement: "a")
                large.workflows[0].steps = Array((0..<7).map { _ in grow + [shrink] }.joined())
                try restarted.persistLibrary(large)
                let smallInput = String(repeating: "a", count: 1024)
                revision = load(smallInput)
                clickedAt = nil
                cancelError = nil
                cancelled = drivingModal(
                    timeout: 300,
                    { _, views in
                        guard let cancel = button("automation.transform.cancel", in: views) else { return false }
                        clickedAt = ProcessInfo.processInfo.systemUptime
                        cancel.performClick(nil)
                        return true
                    }
                ) { do { try restarted.runSavedAutomation(id: workflowID) } catch { cancelError = error } }
                afterCancel = ProcessInfo.processInfo.systemUptime - (clickedAt ?? 0)
                check(
                    cancelled.acted && !cancelled.timedOut,
                    "G409 a long run on a 1 KiB input shows the progress panel with a Cancel button")
                check(
                    cancelError?.localizedDescription == "Automation cancelled. Nothing was changed.",
                    "G409 Cancel on a small-input run reports the cancellation")
                check(afterCancel < 10, "G409 the cancelled small-input run returns well inside the hang guard")
                check(
                    editor.text == smallInput && editor.revision == revision && !editor.modified
                        && NSApp.modalWindow == nil,
                    "G409 the cancelled small-input run leaves text, revision and save point untouched")
                editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(editor.text == smallInput, "G409 the cancelled small-input run left nothing to undo")
                try restarted.persistLibrary(saved)
            }
            Checks.section("clipboard input flavours") {
                // F141: a private pasteboard; the person's general pasteboard is never touched.
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                board.clearContents()
                board.setString("plain ½ cup", forType: .string)
                check(
                    AutomationController.plainText(from: board) == "plain ½ cup",
                    "a plain-text clipboard is read exactly")
                let attributed = NSAttributedString(string: "2 eggs\n½ cup flour")
                let rtf = try attributed.data(
                    from: NSRange(location: 0, length: attributed.length),
                    documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
                board.clearContents()
                board.setData(rtf, forType: .rtf)
                // The system offers plain text for an RTF-only pasteboard, so RTF arrives through the
                // plain-text flavour; the local RTF reader is the fallback and gives the same text.
                check(
                    AutomationController.plainText(from: board)
                        == (try NSAttributedString(
                            data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
                            documentAttributes: nil
                        ).string) && AutomationController.plainText(from: board) == "2 eggs\n½ cup flour",
                    "an RTF-only clipboard still gives the text the local RTF reader gives")
                let markup =
                    #"<ul><li>2 eggs</li><li>½ cup flour</li></ul><img src="http://127.0.0.1:1/x.png"><script>document.title="x"</script>"#
                board.clearContents()
                board.setData(Data(markup.utf8), forType: .html)
                try require(
                    board.string(forType: .string) == nil, "fixture: the HTML-only pasteboard has no plain text")
                let fromHTML = AutomationController.plainText(from: board)
                check(
                    fromHTML == "2 eggs\n½ cup flour\n",
                    "an HTML-only clipboard gives its rows with no object character and no script text")
                // The same clipboard through a saved clipboard-input automation.
                var clipboardLibrary = saved
                clipboardLibrary.workflows[0].input = .clipboard
                clipboardLibrary.workflows[0].output = .editor
                clipboardLibrary.workflows[0].previewBeforeApply = false
                clipboardLibrary.workflows[0].steps = [.init(kind: .removeBlankLines)]
                try restarted.persistLibrary(clipboardLibrary)
                restarted.pasteboard = board
                defer { restarted.pasteboard = nil }
                editor.text = "before"
                editor.resetUndoHistory()
                _ = editor.setSelectionAnchor(0, caret: 6)
                try restarted.runSavedAutomation(id: clipboardLibrary.workflows[0].id)
                check(
                    editor.text == "2 eggs\n½ cup flour\n",
                    "a clipboard-input automation runs on the text of an HTML-only clipboard")
                board.clearContents()
                check(AutomationController.plainText(from: board) == nil, "an empty clipboard has no text")
                board.setData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), forType: .png)
                check(AutomationController.plainText(from: board) == nil, "an image-only clipboard has no text")
                board.clearContents()
                board.setData(Data(#"<img src="http://127.0.0.1:1/x.png">"#.utf8), forType: .html)
                editor.text = "kept"
                let keptRevision = editor.revision
                rejects(
                    "a clipboard with no text is reported and nothing is changed",
                    message: "The clipboard does not contain supported text."
                ) { try restarted.runSavedAutomation(id: clipboardLibrary.workflows[0].id) }
                check(
                    editor.text == "kept" && editor.revision == keptRevision,
                    "the refused clipboard run left the editor alone")
                try restarted.persistLibrary(saved)
            }
            Checks.section("oversized transform") {
                var growingLibrary = saved
                growingLibrary.workflows[0].steps = [
                    .init(kind: .replaceLiteral, find: "x", replacement: String(repeating: "y", count: 7 * 1024 * 1024))
                ]
                growingLibrary.workflows[0].previewBeforeApply = false
                try restarted.persistLibrary(growingLibrary)
                editor.text = "xxxxx"
                editor.resetUndoHistory()
                editor.setSavePoint()
                let growthRevision = editor.revision
                var growthRejected = false
                do { try restarted.runSavedAutomation(id: growingLibrary.workflows[0].id) } catch {
                    growthRejected = true
                }
                check(
                    growthRejected && editor.text == "xxxxx" && editor.revision == growthRevision && !editor.modified,
                    "production oversized transform leaves native text revision Undo and savepoint unchanged")
                try restarted.persistLibrary(saved)
            }
            Checks.section("unsafe configuration files") {
                let unsafeConfigRoot = root.appendingPathComponent("unsafe-config")
                try FileManager.default.createDirectory(at: unsafeConfigRoot, withIntermediateDirectories: true)
                let unsafeConfig = unsafeConfigRoot.appendingPathComponent("Automations.json")
                setenv("TEXTTANK_SUPPORT_DIRECTORY", unsafeConfigRoot.path, 1)
                defer { setenv("TEXTTANK_SUPPORT_DIRECTORY", root.path, 1) }
                try require(mkfifo(unsafeConfig.path, 0o600) == 0, "fixture: configuration FIFO created")
                let fifoStart = ProcessInfo.processInfo.systemUptime
                let fifoController = AutomationController(editorProvider: { nil }, newDocument: { _ in })
                var rejectedFIFO = false
                do { try fifoController.persistLibrary(saved) } catch { rejectedFIFO = true }
                check(
                    rejectedFIFO && ProcessInfo.processInfo.systemUptime - fifoStart < 1,
                    "FIFO configuration startup rejects promptly and prevents overwrite")
                try FileManager.default.removeItem(at: unsafeConfig)
                let externalConfig = unsafeConfigRoot.appendingPathComponent("external.json")
                let validConfiguration = try saved.encoded()
                try validConfiguration.write(to: externalConfig)
                try FileManager.default.createSymbolicLink(at: unsafeConfig, withDestinationURL: externalConfig)
                let symlinkController = AutomationController(editorProvider: { nil }, newDocument: { _ in })
                var rejectedSymlink = false
                do { try symlinkController.persistLibrary(saved) } catch { rejectedSymlink = true }
                check(
                    try rejectedSymlink && (try Data(contentsOf: externalConfig)) == validConfiguration,
                    "configuration startup does not follow symlink or overwrite target")
                try FileManager.default.removeItem(at: unsafeConfig)
                let oversizedFD = open(unsafeConfig.path, O_CREAT | O_WRONLY, mode_t(0o600))
                try require(oversizedFD >= 0, "fixture: oversized configuration file opened")
                let grown = ftruncate(oversizedFD, off_t(AutomationLibrary.maximumBytes + 1)) == 0
                close(oversizedFD)
                try require(grown, "fixture: oversized configuration file sized")
                let oversizedController = AutomationController(editorProvider: { nil }, newDocument: { _ in })
                var rejectedOversized = false
                do { try oversizedController.persistLibrary(saved) } catch { rejectedOversized = true }
                check(rejectedOversized, "oversized existing configuration is rejected and preserved")
            }
            withExtendedLifetime(toolbarHost) {}
            Checks.summary { "PASS AutomationControllerChecks: \(Checks.count) native assertions; no Reminders access" }
        }
    }
}

/// Injected store for the reminder clearing check; nothing here reaches EventKit.
@MainActor final class ClearCheckStore: ReminderStore {
    var permission: ReminderPermission = .authorized
    var saves = 0
    var uncertain = false
    func requestAccess() async throws {}
    func destinations() throws -> [ReminderDestination] {
        [ReminderDestination(id: "list-a", title: "Shopping", source: "Local", writable: true)]
    }
    func save(title: String, destinationID: String) throws -> String {
        saves += 1
        if uncertain { throw ReminderConnectorError.uncertain("outcome unknown") }
        return "fake-\(saves)"
    }
}

/// Uses a fixture parent and the production sheet. No file panel, library write or automation execution.
@MainActor func portableToolsReviewChecks() throws {
    let parent = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 820, height: 630), styleMask: [.titled], backing: .buffered, defer: false
    )
    parent.isReleasedWhenClosed = false
    parent.animationBehavior = .none
    parent.center()
    parent.makeKeyAndOrderFront(nil)
    defer { parent.close() }
    var snippets = SnippetLibrary()
    let name = "Cafe\u{301} Notes"
    snippets.snippets = [
        SavedSnippet(name: name, body: "Hello $1 🌿\r\nשלום"),
        SavedSnippet(name: "Long passage", body: String(repeating: "🌿", count: 16_384)),
        SavedSnippet(name: "Hidden\u{202e}direction", body: "Omit this")
    ]
    let automation = AutomationDefinition(
        id: UUID(), name: "Rename labels", input: .selection,
        steps: [.init(kind: .replaceLiteral, find: "Match", replacement: "Changed")], output: .newDocument)
    let source = PortableTools(snippets: snippets, automations: .init(workflows: [automation]))
    var local = SnippetLibrary()
    local.snippets = [SavedSnippet(name: "Café Notes", body: "Keep local text")]
    let receiver = PortableTools(snippets: local, automations: .init(workflows: []))
    let imported = try PortableTools.decode(source.encoded(including: [0, 1, 3]))
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    for (importing, cancelled) in [(true, false), (false, true), (false, false), (true, true)] {
        let rows = try importing ? imported.review(against: receiver) : source.review(against: nil)
        let start = ProcessInfo.processInfo.systemUptime
        let review = PortableToolsReview(rows: rows, importing: importing)
        let window = review.form.window
        window.animationBehavior = .none
        var result: Set<Int>?, finished = false
        let task = Task { @MainActor in
            result = await review.present(parent: parent)
            finished = true
        }
        defer {
            task.cancel()
            review.form.close()
        }
        guard spinUntil("128 attaches the review sheet", { parent.attachedSheet === window && window.isVisible }) else {
            return
        }
        window.setContentSize(window.contentMinSize)
        window.layoutIfNeeded()
        print(
            "128 \(importing ? "import" : "export") sheet to minimum layout (ms)",
            (ProcessInfo.processInfo.systemUptime - start) * 1000)
        let content = try requireValue(window.contentView, "128 sheet content")
        let controls = descendants(content)
        func control<T: NSView>(_ key: String) throws -> T {
            try requireValue(
                controls.first { $0.identifier?.rawValue == "portable.review." + key } as? T, "128 control \(key)")
        }
        let table: NSTableView = try control("table")
        let details: NSTextView = try control("details")
        let count: NSTextField = try control("count")
        let accept: NSButton = try control("accept")
        let cancel: NSButton = try control("cancel")
        func choice(_ row: Int) throws -> NSButton {
            try requireValue(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSButton, "128 choice \(row)")
        }
        func key(_ text: String, _ code: UInt16, shift: Bool = false) throws -> NSEvent {
            try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code),
                "128 sheet key")
        }
        func press(_ text: String, _ code: UInt16, shift: Bool = false) throws {
            window.sendEvent(try key(text, code, shift: shift))
        }
        let listBox = try requireValue(table.enclosingScrollView, "128 list viewport")
        let textBox = try requireValue(details.enclosingScrollView, "128 details viewport")
        func fits() -> Bool {
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return content.bounds.size == window.contentMinSize
                && ([listBox, textBox, count, accept, cancel] as [NSView]).allSatisfy {
                    !$0.bounds.isEmpty && $0.visibleRect.contains($0.bounds)
                        && content.bounds.contains($0.convert($0.bounds, to: content))
                }
        }
        guard spinUntil(timeout: 2, "128 minimum layout", { fits() }) else { return }
        check(
            try table.numberOfRows == rows.count && table.selectedRow == 0 && window.initialFirstResponder === table
                && table.accessibilityLabel() == window.title && details.isSelectable && !details.isEditable
                && details.string.utf8.elementsEqual(rows[0].detail.utf8) && choice(0).state == .off
                && !accept.isEnabled && accept.keyEquivalent.isEmpty && cancel.keyEquivalent == "\u{1b}"
                && accept.title == (importing ? "Add Copies" : "Export…"),
            "128 starts with all choices off and an exact selectable preview")
        try require(window.makeFirstResponder(table), "128 focus choices")
        if importing {
            let copyName = try requireValue(
                (table.view(atColumn: 3, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField,
                "128 proposed copy name")
            check(
                copyName.stringValue.utf8.elementsEqual(rows[0].proposedName.utf8)
                    && copyName.fittingSize.width <= copyName.bounds.width + 1,
                "128 short copy name fits the minimum column")
            check(
                rows[0].conflict && details.string.contains("Keep local text")
                    && details.string.contains(#"Cafe\u{0301} Notes Copy"#)
                    && rows[0].proposedName.utf8.elementsEqual((name + " Copy").utf8),
                "128 preview distinguishes existing text and the proposed copy name")
        } else {
            table.selectRowIndexes([2], byExtendingSelection: false)
            try press(" ", 49)
            check(
                try !choice(2).isEnabled && !accept.isEnabled && rows[2].issue != nil
                    && NativeFixtureEnvironment.announcements.last == rows[2].issue,
                "128 Space cannot include an unavailable item and explains why")
        }
        if cancelled && importing {
            task.cancel()
            guard spinUntil("128 cancelled task detaches the sheet", { finished && parent.attachedSheet == nil }) else {
                return
            }
            check(result == nil, "128 task cancellation returns no approvals")
            continue
        }
        let paging = ProcessInfo.processInfo.systemUptime
        table.selectRowIndexes([1], byExtendingSelection: false)
        guard spinUntil(timeout: 2, "128 long item minimum layout", { fits() }) else { return }
        print("128 long preview to first page (ms)", (ProcessInfo.processInfo.systemUptime - paging) * 1000)
        let next = try requireValue(
            descendants(content).first { $0.identifier?.rawValue == "portable.review.next" } as? NSButton,
            "128 next page")
        if importing {
            let previous = try requireValue(
                descendants(content).first { $0.identifier?.rawValue == "portable.review.previous" } as? NSButton,
                "128 previous page")
            try recordReviewAppearances(window, as: "128-paging")
            let first = details.string
            try require(window.makeFirstResponder(table), "128 focus long item")
            try press("\t", 48)
            try press("\t", 48)
            try require(
                window.firstResponder === next && !previous.isEnabled, "128 Tab skips unavailable Previous Page")
            try press(" ", 49)
            try require(
                window.firstResponder === details && previous.isEnabled && details.string != first,
                "128 Space opens the next page and returns to its contents")
            try press("\t", 48)
            try require(window.firstResponder === previous, "128 Tab reaches Previous Page")
            try press(" ", 49)
            check(
                details.string.utf8.elementsEqual(first.utf8) && !previous.isEnabled && !accept.isEnabled,
                "128 keyboard paging restores the first preview without including anything")
        }
        var assembled = details.string
        while next.isEnabled && assembled.utf8.count <= rows[1].detail.utf8.count && !details.string.isEmpty {
            next.performClick(nil)
            assembled += details.string
        }
        check(
            assembled.utf8.elementsEqual(rows[1].detail.utf8) && !accept.isEnabled,
            "128 paging preserves supplementary scalars and never selects a row for transfer")
        let last = rows.count - 1
        try choice(last).performClick(nil)
        check(
            try table.selectedRow == last && choice(last).state == .on && accept.isEnabled
                && details.string.contains("Changed")
                && NativeFixtureEnvironment.announcements.last == count.stringValue,
            "128 click selects one automation, announces count and shows rule parameters")
        if cancelled {
            try require(window.performKeyEquivalent(with: key("\u{1b}", 53)), "128 Escape dismisses review")
            guard spinUntil("128 Escape detaches sheet", { finished && parent.attachedSheet == nil }) else { return }
            check(result == nil, "128 Escape drops selection")
            continue
        }
        table.selectRowIndexes([0], byExtendingSelection: false)
        try require(window.makeFirstResponder(table), "128 refocus choices")
        try press(" ", 49)
        check(
            try choice(0).state == .on && choice(last).state == .on && choice(1).state == .off
                && count.stringValue.hasPrefix("2 of "), "128 Space toggles only the focused item")
        try recordReviewAppearances(window, as: importing ? "128-import" : "128-export")
        try press("\t", 48)
        check(window.firstResponder === details, "128 Tab reaches the selectable preview")
        try press("\t", 48)
        check(window.firstResponder === cancel, "128 Tab skips hidden paging controls")
        try press("\t", 48)
        try require(window.firstResponder === accept, "128 Tab reaches explicit confirmation")
        _ = window.performKeyEquivalent(with: try key("\r", 36))
        try press("\r", 36)
        try press("\u{3}", 76)
        try require(!finished && window.isVisible, "128 neither Return nor keypad Enter confirms the transfer")
        try press("\t", 48)
        check(window.firstResponder === table, "128 Tab wraps to choices")
        try press("\t", 48, shift: true)
        try require(window.firstResponder === accept, "128 reverse Tab reaches confirmation")
        try press(" ", 49)
        guard spinUntil("128 confirmation detaches sheet", { finished && parent.attachedSheet == nil }) else { return }
        check(result == Set([0, last]), "128 confirmation returns only the two deliberately included rows")
    }
}

extension AutomationControllerChecks {
    /// Drive the native review and its actual worker on separate synthetic disk files.
    static func fileReviewChecks() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FileReview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720), styleMask: [.titled], backing: .buffered,
            defer: false)
        parent.isReleasedWhenClosed = false
        parent.animationBehavior = .none
        let editor = NSTextView(frame: parent.contentView!.bounds)
        parent.contentView = editor
        editor.string = "Untouched"
        parent.center()
        parent.makeKeyAndOrderFront(nil)
        parent.makeFirstResponder(editor)
        defer { parent.close() }
        func control<T: NSView>(_ window: NSWindow, _ key: String) throws -> T {
            try requireValue(
                descendants(window.contentView!).first { $0.identifier?.rawValue == "fileAutomation." + key } as? T,
                "144 control " + key)
        }
        let empty = FileAutomationReview(
            rules: [.remindersExample], openFiles: { [] }, stillCurrent: { _ in true }, onClose: {})
        empty.form.window.animationBehavior = .none
        empty.show(from: parent)
        let noFiles: NSButton = try control(empty.form.window, "choose")
        let noRule: NSPopUpButton = try control(empty.form.window, "rule")
        check(
            !noFiles.isEnabled && !noRule.isEnabled,
            "144 no external rule or chooser without eligible editor automation")
        try recordReviewAppearances(empty.form.window, as: "144-empty")
        check(empty.cancelForQuit(), "144 Quit closes an idle review")
        guard spinUntil("144 empty closes", { parent.attachedSheet == nil }) else { return }

        let rule = AutomationDefinition(
            id: UUID(), name: "Update label", input: .document,
            steps: [.init(kind: .replaceLiteral, find: "Old", replacement: "New")], output: .editor)
        let paths = ["First.txt", "Long.txt", "Open.txt", "Changed.txt"].map { folder.appendingPathComponent($0) }
        let source = "Café 🌿 שלום\r\nOld\r\n"
        let firstPage = String(repeating: "A line of text\n", count: 546) + "X"
        let secondPage = "e\u{301}" + String(repeating: "B", count: 8187)
        let thirdPage = "👩‍💻" + String(repeating: "C", count: 8186)
        let long = firstPage + secondPage + thirdPage + "\r\nOld\n"
        var duplicate = rule
        duplicate.id = UUID()
        for (i, url) in paths.enumerated() {
            try Data((i == 1 ? long : source).utf8).write(to: url, options: .withoutOverwriting)
        }
        var current = true, closed = false
        var protected: Set<URL> = [paths[2]]
        let review = FileAutomationReview(
            rules: [.remindersExample, rule, duplicate], openFiles: { protected },
            stillCurrent: { current && $0.id == rule.id },
            onClose: { closed = true })
        let window = review.form.window
        window.animationBehavior = .none
        review.show(from: parent)
        defer { review.form.close() }
        guard spinUntil("144 opens review", { parent.attachedSheet === window && window.isVisible }) else { return }
        let picker: NSPopUpButton = try control(window, "rule")
        let table: NSTableView = try control(window, "files")
        let include: NSButton = try control(window, "include")
        let approve: NSButton = try control(window, "review")
        let cancel: NSButton = try control(window, "cancel")
        let stop: NSButton = try control(window, "stop")
        let status: NSTextField = try control(window, "status")
        let detail: NSTextView = try control(window, "detail")
        let left: NSTextView = try control(window, "before")
        let right: NSTextView = try control(window, "after")
        let patch: NSTextView = try control(window, "patch")
        check(
            picker.numberOfItems == 2 && picker.title == rule.ruleSourceName(in: [.remindersExample, rule, duplicate])
                && picker.itemTitle(at: 1) != picker.title
                && window.initialFirstResponder === picker,
            "144 eligible rule and initial keyboard focus")
        review.preview(Array(repeating: paths[0], count: FolderReplacement.reviewFileLimit + 1))
        check(
            table.numberOfRows == 0 && !approve.isEnabled && status.stringValue.contains("Nothing changed"),
            "144 refuses an oversized selection")
        review.preview(paths)
        check(
            stop.isEnabled && !cancel.isEnabled && !review.cancelForQuit() && !closed,
            "144 active Quit requests Stop and blocks closing")
        guard spinUntil("144 cancellation completes", { cancel.isEnabled && status.stringValue.contains("stopped") })
        else { return }
        check(
            table.numberOfRows == 0 && !approve.isEnabled && !stop.isEnabled,
            "144 stopped preview leaves no write authority")
        let start = ProcessInfo.processInfo.systemUptime
        review.preview(paths)
        guard spinUntil("144 actual file previews", { table.numberOfRows == paths.count && cancel.isEnabled }) else {
            return
        }
        window.setContentSize(window.contentMinSize)
        let content = try requireValue(window.contentView, "144 sheet content")
        func fits() -> Bool {
            window.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            return content.bounds.size == window.contentMinSize
                && ([
                    table.enclosingScrollView, detail.enclosingScrollView, left.enclosingScrollView,
                    right.enclosingScrollView, patch.enclosingScrollView, approve, cancel, stop, include, status
                ] as [NSView?]).allSatisfy { view in
                    guard let view else { return false }
                    return !view.bounds.isEmpty && content.bounds.contains(view.convert(view.bounds, to: content))
                        && view.visibleRect.contains(view.bounds)
                }
        }
        guard spinUntil(timeout: 2, "144 minimum review layout", { fits() }) else { return }
        print("TIMING 144 four files through minimum layout ms", (ProcessInfo.processInfo.systemUptime - start) * 1000)
        check(
            table.selectedRow == 0 && window.firstResponder === table && include.state == .off && include.isEnabled
                && !approve.isEnabled && cancel.keyEquivalent == "\u{1b}",
            "144 starts with no included files and focus on list")
        check(
            left.string.utf8.elementsEqual(source.utf8)
                && right.string == source.replacingOccurrences(of: "Old", with: "New") && patch.string.contains("Old")
                && patch.string.contains("New"), "144 exact Unicode original, proposed text and complete patch")
        check(
            [left, right, patch, detail].allSatisfy {
                $0.isSelectable && !$0.isEditable && $0.accessibilityLabel() != nil
            } && table.accessibilityLabel() != nil && detail.string.contains(paths[0].path),
            "144 labeled selectable review and full path")
        try window.sendEvent(reviewKey("\t", 48, in: window))
        check(window.firstResponder === detail, "144 Tab reaches selectable path")
        try window.sendEvent(reviewKey("\t", 48, in: window, reverse: true))
        try window.sendEvent(reviewKey(" ", 49, in: window))
        check(
            window.firstResponder === table && include.state == .on && approve.isEnabled,
            "144 Shift Tab and Space include the reviewed file")
        try recordReviewAppearances(window, as: "144-review")
        table.selectRowIndexes([1], byExtendingSelection: false)
        let next: NSButton = try control(window, "before.next")
        let first = left.string
        check(
            next.isEnabled && first.hasSuffix("X") && include.state == .off && fits(),
            "144 long file has independent review pages")
        try recordReviewAppearances(window, as: "144-paging")
        next.performClick(nil)
        let second = left.string
        check(
            second.utf8.elementsEqual(secondPage.utf8), "144 page keeps combining mark and ends before a joined emoji")
        next.performClick(nil)
        let third = left.string
        check(third.utf8.elementsEqual(thirdPage.utf8), "144 page keeps joined emoji and ends before CRLF")
        next.performClick(nil)
        check(
            (first + second + third + left.string).utf8.elementsEqual(long.utf8) && !next.isEnabled
                && window.firstResponder === left,
            "144 pages reconstruct text and return focus to the pane")
        table.selectRowIndexes([2], byExtendingSelection: false)
        check(
            !include.isEnabled && left.string.isEmpty && right.string.isEmpty && patch.string.isEmpty
                && detail.string.contains("open"), "144 open file skipped with no stale preview")
        table.selectRowIndexes([3], byExtendingSelection: false)
        include.performClick(nil)
        approve.performClick(nil)
        let confirm = try requireValue(window.attachedSheet, "144 confirmation")
        let back: NSButton = try control(confirm, "back")
        let write: NSButton = try control(confirm, "write")
        let targets: NSTextView = try control(confirm, "destinations")
        check(
            confirm.initialFirstResponder === back && back.keyEquivalent == "\u{1b}" && write.hasDestructiveAction
                && write.keyEquivalent.isEmpty
                && targets.string == [paths[0].path, paths[3].path].joined(separator: "\n"),
            "144 approval lists only included files and defaults to safety")
        try recordReviewAppearances(confirm, as: "144-confirm")
        confirm.makeFirstResponder(write)
        try confirm.sendEvent(reviewKey("\r", 36, in: confirm))
        check(
            try window.attachedSheet === confirm && Data(contentsOf: paths[0]) == Data(source.utf8),
            "144 Return never writes")
        confirm.cancelOperation(nil)
        guard spinUntil("144 Escape backs out", { window.attachedSheet == nil }) else { return }
        check(
            try window.firstResponder === table && include.state == .on
                && Data(contentsOf: paths[3]) == Data(source.utf8),
            "144 cancellation keeps checks and restores list focus")
        approve.performClick(nil)
        let checkAgain: NSButton = try control(requireValue(window.attachedSheet, "144 stale confirmation"), "write")
        current = false
        checkAgain.performClick(nil)
        check(
            try table.numberOfRows == 0 && !approve.isEnabled && status.stringValue.contains("Automation changed")
                && Data(contentsOf: paths[0]) == Data(source.utf8), "144 stale automation refuses final write")
        current = true
        guard spinUntil("144 stale confirmation closes", { window.attachedSheet == nil }) else { return }
        review.preview(paths)
        guard spinUntil("144 refreshed files", { table.numberOfRows == paths.count && cancel.isEnabled }) else {
            return
        }
        for row in [0, 1, 3] {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            include.performClick(nil)
        }
        approve.performClick(nil)
        let commit: NSButton = try control(requireValue(window.attachedSheet, "144 final confirmation"), "write")
        try Data("External edit".utf8).write(to: paths[3])
        protected.insert(paths[1])
        commit.performClick(nil)
        guard spinUntil("144 per-file results", { cancel.isEnabled && status.stringValue.contains("Replaced") }) else {
            return
        }
        check(
            try Data(contentsOf: paths[0]) == Data(source.replacingOccurrences(of: "Old", with: "New").utf8)
                && Data(contentsOf: paths[1]) == Data(long.utf8) && Data(contentsOf: paths[2]) == Data(source.utf8)
                && Data(contentsOf: paths[3]) == Data("External edit".utf8),
            "144 explicit write leaves newly open, excluded and changed files intact")
        check(
            status.stringValue.contains("1 of 3") && status.stringValue.contains("Review Backups") && !approve.isEnabled
                && !include.isEnabled && !picker.isEnabled, "144 mixed results identify recovery and prevent replay")
        try recordReviewAppearances(window, as: "144-results")
        table.selectRowIndexes([1], byExtendingSelection: false)
        check(
            detail.string.contains("open") && detail.string.contains(paths[1].path),
            "144 live open-file result shown separately")
        cancel.performClick(nil)
        guard spinUntil("144 done", { parent.attachedSheet == nil && closed }) else { return }
        check(
            parent.firstResponder === editor && editor.string == "Untouched",
            "144 Done restores parent focus without editor mutation")
    }
}

@MainActor private final class ImportFixture: ReminderStore {
    var permission: ReminderPermission = .authorized
    var reads = 0
    var fetches = 0
    var hold: ReminderImportReply?
    var delayed = false
    var values = [
        ImportedReminder(id: "a", title: "Café **tea** @due(2026-01-01)", completed: false),
        ImportedReminder(id: "b", title: "Private", completed: false),
        ImportedReminder(id: "c", title: "Done 🌱", completed: true),
        ImportedReminder(id: "d", title: "Extra\n- [ ] task", completed: false)
    ]
    func requestAccess() async throws { check(false, "Unexpected permission request") }
    func destinations() throws -> [ReminderDestination] {
        reads += 1
        return [
            .init(id: "1", title: "Shared", source: "Local", writable: false),
            .init(id: "2", title: "Other", source: "Local", writable: true)
        ]
    }
    func beginImport(from list: ReminderDestination, completion: @escaping ReminderImportReply) throws
        -> @MainActor () -> Void
    {
        guard list.id == "1" else { throw ReminderImportError.changed }
        fetches += 1
        if delayed { hold = completion } else { completion(.success(values)) }
        return {}
    }
    func save(title: String, destinationID: String) throws -> String { throw ReminderImportError.unavailable }
}

extension AutomationControllerChecks {
    static func reminderImportChecks() throws {
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 700), styleMask: [.titled], backing: .buffered,
            defer: false)
        parent.isReleasedWhenClosed = false
        parent.animationBehavior = .none
        let editor = TTEditor(frame: parent.contentView?.bounds ?? .zero)
        parent.contentView = editor
        parent.makeKeyAndOrderFront(nil)
        editor.replaceSelection("Keep\r\ne\u{301}")
        let revision = editor.revision
        let store = ImportFixture()
        var outputs: [String] = []
        var starts = 0
        let controller = AutomationController(editorProvider: { editor }, newDocument: { outputs.append($0) })
        controller.openChecklist = { outputs.append($0) }
        controller.makeReminderConnector = {
            starts += 1
            return RemindersConnector(storageURL: $0, store: store)
        }
        defer {
            controller.reminderImport?.form.close()
            parent.close()
        }
        let cmd = try requireValue(
            controller.menu().items.first { $0.action == NSSelectorFromString("importReminders") }, "import menu")
        let action = try requireValue(cmd.action, "import selector")
        func open() throws -> NSWindow {
            parent.makeFirstResponder(editor.rotorTextView)
            try require(
                controller.validateMenuItem(cmd) && NSApp.sendAction(action, to: cmd.target, from: cmd),
                "069 import menu dispatch")
            let window = try requireValue(controller.reminderImport?.form.window, "sheet")
            window.animationBehavior = .none
            window.setContentSize(window.contentMinSize)
            return window
        }
        func control<T: NSView>(_ window: NSWindow, _ key: String) throws -> T {
            let root = try requireValue(window.contentView, "import content")
            return try requireValue(
                descendants(root).first { $0.identifier?.rawValue == "reminderImport." + key } as? T, "import " + key)
        }
        func click(_ window: NSWindow, _ key: String) throws {
            let button: NSButton = try control(window, key)
            try require(button.isEnabled, "069 enabled " + key)
            button.performClick(nil)
        }
        let first = try open()
        let show: NSButton = try control(first, "show")
        check(
            starts == 0 && store.reads == 0 && first.firstResponder === show && !controller.validateMenuItem(cmd),
            "069 disclosure before connector and no stacked import")
        try recordReviewAppearances(first, as: "069-consent")
        try first.sendEvent(reviewKey("\u{1b}", 53, in: first))
        guard spinUntil("069 escape before consent", { parent.attachedSheet == nil }) else { return }
        check(starts == 0 && parent.firstResponder === editor.rotorTextView, "069 cancel restores original focus")
        func browse() throws -> (NSWindow, NSTableView) {
            let sheet = try open()
            let table: NSTableView = try control(sheet, "rows")
            let read: NSButton = try control(sheet, "read")
            try click(sheet, "show")
            try require(spinUntil("069 lists arrived", { table.numberOfRows == 2 }), "069 two lists")
            check(
                table.selectedRow == -1 && !read.isEnabled && table.accessibilityLabel() != nil, "069 no automatic list"
            )
            table.selectRowIndexes([0], byExtendingSelection: false)
            try click(sheet, "read")
            return (sheet, table)
        }
        let (sheet, table) = try browse()
        guard spinUntil("069 read only rows", { table.numberOfRows == 4 }) else { return }
        let preview: NSTextView = try control(sheet, "preview")
        let include: NSButton = try control(sheet, "include")
        let create: NSButton = try control(sheet, "create")
        let status: NSTextField = try control(sheet, "status")
        check(
            preview.string.isEmpty && !create.isEnabled && !preview.isEditable && preview.accessibilityLabel() != nil
                && status.stringValue.contains("invalid 1"), "069 all omitted and invalid counted")
        sheet.makeFirstResponder(table)
        try sheet.sendEvent(reviewKey("\t", 48, in: sheet))
        let detail: NSTextView = try control(sheet, "detail")
        check(sheet.firstResponder === detail, "069 Tab to selected title")
        try sheet.sendEvent(reviewKey("\t", 48, in: sheet, reverse: true))
        try sheet.sendEvent(reviewKey(" ", 49, in: sheet))
        let expected = #"- [ ] Café \*\*tea\*\* \@due\(2026\-01\-01\)"#
        check(
            include.state == .on && preview.string == expected && DailyTasksDate.parse(preview.string) == .undated,
            "069 Space toggles literal Markdown and protects date")
        table.selectRowIndexes([2], byExtendingSelection: false)
        try click(sheet, "include")
        check(preview.string == expected + "\n- [x] Done 🌱", "069 completed opt in without private title")
        try recordReviewAppearances(sheet, as: "069-review")
        try click(sheet, "include")
        table.selectRowIndexes([3], byExtendingSelection: false)
        check(!include.isEnabled && preview.string == expected, "069 cannot inject a new checklist row")
        try click(sheet, "create")
        guard spinUntil("069 draft created", { outputs.count == 1 }) else { return }
        check(
            outputs == [expected] && store.fetches == 2 && editor.revision == revision,
            "069 exact draft after recheck and untouched source")
        let (changed, rows) = try browse()
        guard spinUntil("069 new read", { rows.numberOfRows == 4 }) else { return }
        try click(changed, "include")
        store.values.removeLast()
        try click(changed, "create")
        guard spinUntil("069 changed list rejected", { rows.numberOfRows == 0 }) else { return }
        try recordReviewAppearances(changed, as: "069-changed")
        try click(changed, "cancel")
        store.delayed = true
        let (late, _) = try browse()
        guard spinUntil("069 delayed", { store.hold != nil }) else { return }
        try click(late, "cancel")
        store.hold?(.success(store.values))
        store.permission = .denied
        let denied = try open()
        try click(denied, "show")
        let error: NSTextField = try control(denied, "status")
        guard spinUntil("069 denial guidance", { error.stringValue.contains("Privacy") }) else { return }
        try recordReviewAppearances(denied, as: "069-denied")
        try click(denied, "cancel")
        check(
            outputs == [expected] && editor.revision == revision && controller.reminderImport == nil,
            "069 denied cancelled stale and late results cannot create drafts")
    }
}
