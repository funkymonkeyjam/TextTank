@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
// Audit package 21: window, menu and keyboard conventions. These sections run inside
// document-checks after the split-view sections and share its support directory and delegate.
// The check process holds no key or main window, so menu validation is asked of the object the
// responder chain would reach, and tab windows are told to come forward directly. The main menu
// is the one the "menu and command wiring" section built: its submenus belong to that menu bar,
// so the delegate cannot build a second one.
import AppKit
@testable import TextTankRuntime
import EditorBridge
import NativeSearch
import UniformTypeIdentifiers

/// Lets the real application dispatcher observe an open Find window without putting it on screen.
private final class OffscreenFindRoutingWindow: NSWindow {
    override var isVisible: Bool { true }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
}

@MainActor private final class WindowQuitObservation { var shown = 0 }
@MainActor private final class WindowSettingsObservation {
    var returned = false, observedModeless = false, inspected = false, usable = false
}

@MainActor private final class PaletteActionFixture: NSObject, NSMenuItemValidation {
    var enabled = true, count = 0
    @objc func selected(_ item: NSMenuItem) { count += 1 }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { enabled }
}
extension DocumentChecks {
    @MainActor static func item(_ action: Selector, _ object: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        item.representedObject = object
        return item
    }

    @MainActor static func windowMenuAndKeyboard(
        root: URL, app: NSApplication, sessionDelegate: AppDelegate, section: SectionRunner
    ) {
        /// An untitled document with a window, named so that its tab and close button can be found.
        @MainActor func tab(_ name: String) throws -> (TextDocument, EditorWindowController, NSWindow) {
            let document = TextDocument()
            document.displayName = name
            NSDocumentController.shared.addDocument(document)
            document.makeWindowControllers()
            document.showWindows()
            let controller = try requireValue(
                document.windowControllers.first as? EditorWindowController, "fixture: editor window controller")
            return (document, controller, try requireValue(controller.hostWindow, "fixture: window"))
        }
        /// The close button for `target` in the tab strip of the window that is showing.
        @MainActor func closeButton(for target: TextDocument, in shown: EditorWindowController) throws -> NSButton {
            shown.refreshStatusDetails()
            let content = try requireValue(shown.hostWindow?.contentView, "fixture: content view")
            return try requireValue(
                descendants(content).compactMap { $0 as? NSButton }.first {
                    $0.toolTip == "Close \(target.displayName ?? "Untitled")"
                },
                "fixture: the close button for \(target.displayName ?? "Untitled")")
        }
        @MainActor func isOpen(_ document: NSDocument) -> Bool {
            NSDocumentController.shared.documents.contains { $0 === document }
        }
        func walk(_ menu: NSMenu, _ path: String = "") -> [(path: String, item: NSMenuItem)] {
            menu.items.flatMap { item -> [(path: String, item: NSMenuItem)] in
                let here = path.isEmpty ? item.title : path + " > " + item.title
                return [(here, item)] + (item.submenu.map { walk($0, here) } ?? [])
            }
        }

        section("DG-R1 Settings leaves the document usable", #line) {
            let settings = SettingsController(url: root.appendingPathComponent("modeless-settings-red.json"))
            let (document, documentController, documentWindow) = try tab("settings-document-stays-usable")
            defer { document.close() }
            let observation = WindowSettingsObservation()
            let timerAction: @MainActor @Sendable () -> Void = {
                guard
                    let window = NSApp.windows.first(where: {
                        $0.isVisible && ($0.title == "Settings" || $0.title == "Editor Settings")
                    }), let content = window.contentView
                else { return }
                observation.observedModeless = observation.returned && NSApp.modalWindow == nil
                observation.usable =
                    documentWindow.canBecomeKey
                    && documentController.validateMenuItem(
                        item(#selector(EditorWindowController.perform(_:)), "upper"))
                observation.inspected = true
                DesignSettingsChecks.checkNativeButtons(window)
                descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "Close" }?.performClick(
                    nil)
            }
            let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
                MainActor.assumeIsolated { timerAction() }
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            settings.showSettings(nil)
            observation.returned = true
            _ = spinUntil("Settings presentation is inspected") { observation.inspected }
            timer.invalidate()
            check(
                observation.observedModeless,
                "DG-R1 opening Settings returns without entering an application modal loop")
            check(
                observation.usable,
                "DG-R1 the document stays key-capable and its commands validate while Settings is open")
        }

        section("DG Settings keyboard, restoration and minimum layout", #line) {
            try DesignSettingsChecks.settingsFrameChecks(root: root)
        }

        section("DG Settings refuses an intervening controller save", #line) {
            let settings = SettingsController(url: root.appendingPathComponent("modeless-settings-stale.json"))
            try settings.save(EditorSettings())
            settings.showSettings(nil)
            let window = try requireValue(FormPanel.frontWindow, "fixture: Settings modeless window")
            let views = descendants(try requireValue(window.contentView, "fixture: Settings content"))
            let field = try requireValue(
                views.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "settings.width" },
                "fixture: tab width")
            window.makeFirstResponder(nil)
            field.stringValue = "7"
            var intervening = settings.value
            intervening.wrap = true
            intervening.tabWidth = 6
            try settings.save(intervening)
            let bytes = try Data(contentsOf: settings.url)
            _ = NSApp.sendAction(field.action!, to: field.target, from: field)
            check(
                window.isVisible && field.stringValue == "7" && field.window != nil,
                "DG stale Settings keeps the pending native fields open")
            let after = try Data(contentsOf: settings.url)
            check(
                settings.value.wrap && settings.value.tabWidth == 6 && after == bytes,
                "DG stale Settings never overwrites an intervening real controller save")
            check(
                views.compactMap { $0 as? NSTextField }.contains {
                    $0.stringValue.contains("changed while this window was open")
                },
                "DG stale Settings explains the conflict beside the retained fields")
            views.compactMap { $0 as? NSButton }.first { $0.title == "Close" }?.performClick(nil)
        }

        section("DG Go to Line owns its captured document lifetime", #line) {
            let (document, controller, _) = try tab("goto-owner-close")
            document.editor.text = "one\ntwo"
            document.editor.setSavePoint()
            controller.goToLine(nil)
            try require(controller.goToLineBarVisible, "fixture: Go to Line is open in the document's tab")
            let caret = document.editor.selectionCaret
            document.close()
            check(!controller.goToLineBarVisible, "DG closing the captured document closes its Go to Line field")
            check(
                document.editor.selectionCaret == caret,
                "DG closing a Go to Line target never navigates a retired editor")
        }

        section("offline guide and editable welcome", #line) {
            let profile = root.appendingPathComponent("owned-help-profile")
            check(TextTankApplication.isNewProfile(at: profile), "an absent private profile is new")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            check(TextTankApplication.isNewProfile(at: profile), "an empty private profile is new")
            try Data("prior".utf8).write(to: profile.appendingPathComponent("owned-entry"))
            check(!TextTankApplication.isNewProfile(at: profile), "an existing profile is preserved")
            let original = sessionDelegate.helpResourceDirectory
            sessionDelegate.helpResourceDirectory = TestPaths.resources
            defer { sessionDelegate.helpResourceDirectory = original }
            let menu = try requireValue(NSApp.helpMenu, "actual Help menu")
            for (action, name) in [
                (#selector(AppDelegate.openUserGuide(_:)), "TextTank-User-Guide"),
                (#selector(AppDelegate.openWelcome(_:)), "TextTank-Welcome")
            ] {
                let item = try requireValue(menu.items.first { $0.action == action }, "offline Help item")
                let source = TestPaths.resources.appendingPathComponent(name + ".txt")
                let bytes = try Data(contentsOf: source)
                let previous = Set(NSDocumentController.shared.documents.map(ObjectIdentifier.init))
                check(NSApp.sendAction(action, to: sessionDelegate, from: item), "normal Help action dispatches")
                let doc = try requireValue(
                    NSDocumentController.shared.documents.compactMap { $0 as? TextDocument }
                        .first { !previous.contains(ObjectIdentifier($0)) }, "owned untitled help")
                defer { doc.close() }
                check(
                    doc.fileURL == nil && doc.displayName == item.title && !doc.isDocumentEdited
                        && !doc.editor.modified && !doc.editor.readOnly && doc.editor.checkedUTF8Data == bytes,
                    "offline help has exact bundled text and a clean editable untitled identity")
                check(doc.editor.wrap, "offline help opens wrapped so that its paragraphs are readable")
                doc.editor.replaceSelection("sample edit")
                check(doc.isDocumentEdited && doc.editor.checkedUTF8Data != bytes, "typing marks the help draft edited")
                doc.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
                check(
                    try doc.editor.checkedUTF8Data == bytes && Data(contentsOf: source) == bytes,
                    "one Undo restores the original text and bundled help remains untouched")
            }
            let sample = "- green tea\n- milk"
            let bulletRule = AutomationDefinition.Step(kind: .removeListMarkers)
            check(
                try AutomationDefinition.testRules([bulletRule], sample: sample) == "green tea\nmilk",
                "the welcome's worked example yields the documented result with the one rule it names")
            let welcome = try String(
                contentsOf: TestPaths.resources.appendingPathComponent("TextTank-Welcome.txt"), encoding: .utf8)
            let exercises = ["Edit, undo and find", "Find any command", "Make your first automation"].compactMap {
                welcome.range(of: $0)?.lowerBound
            }
            check(
                exercises.count == 3 && exercises == exercises.sorted()
                    && welcome.contains("pick " + bulletRule.kind.label + " and")
                    && !welcome.localizedCaseInsensitiveContains("recipe"),
                "the welcome starts with editing and finding, and builds a first automation from a real rule")
            let guide = try String(
                contentsOf: TestPaths.resources.appendingPathComponent("TextTank-User-Guide.txt"), encoding: .utf8)
            check(
                guide.contains(
                    "A new installation includes one automation, " + AutomationDefinition.remindersExample.name + ",")
                    && !guide.localizedCaseInsensitiveContains("recipe"),
                "the user guide names the one automation a new installation has")
            // DS-D4: the help text names commands where the nine-menu bar lists them.
            let helpPaths = [
                "Find → Find…", "Help → Command Palette…", "Compare → Compare with Saved Version",
                "View → Editor Groups → Editor Group Layout → Two Columns",
                "View → Editor Groups → Show Tab in Another Group", "Tools → Automations → Manage Automations…",
                "File → Quick Open…", "Find → Find and Replace…", "Tools → Macros", "Tools → Run Commands",
                "View → Syntax Highlighting", "Help → TextTank User Guide", "Help → Welcome to TextTank",
                "Edit → Undo", "File → New", "File → Save", "View → Split Tab View", "View → Show → Change Bars",
                "View → Centered Text Column", "View → Preview → Toggle Preview",
                "View → Preview → Sync Scrolling in Both"
            ]
            let listed = Set(walk(try requireValue(NSApp.mainMenu, "actual menu bar")).map(\.path))
            let unlisted = helpPaths.filter { !listed.contains($0.replacingOccurrences(of: " → ", with: " > ")) }
            let unmentioned = helpPaths.filter { !(welcome + guide).contains($0) }
            let help = (welcome + guide).replacingOccurrences(of: "Tools → Automations → ", with: "")
            let former = [
                "Search → ", "Automations → ", "The Automations menu", "The Run menu", "Language → ", "Encoding → "
            ].filter { help.contains($0) }
            check(
                unlisted.isEmpty && unmentioned.isEmpty && former.isEmpty,
                "the welcome and user guide name menu paths that exist (unlisted: \(unlisted); unmentioned: \(unmentioned); former: \(former))"
            )
        }

        section("command discovery uses ordinary menu validation", #line) {
            let bar = try requireValue(NSApp.mainMenu, "actual menu bar")
            let palette = sessionDelegate.commandDiscovery
            let entries = palette.commands(in: bar)
            // A row shows the command's name, with its menu as secondary text; `path` is both.
            let titles = entries.map(\.path)
            check(Set(entries.map { $0.row.id }).count == entries.count, "palette row identities are unique")
            check(
                titles.contains("Edit › Undo") && titles.contains("Tools › Automations › Run Automation…")
                    && titles.contains(where: {
                        $0.hasPrefix("View › Syntax Highlighting › ") && $0.hasSuffix(" › Markdown")
                    })
                    && titles.contains("Tools › Macros › Start Recording")
                    && titles.contains("View › Editor Groups › Editor Group Layout › Two Columns")
                    && titles.contains(where: { $0.hasPrefix("Tools › Run Commands › ") }),
                "actual editor, language, saved automation chooser, macro, group and Run routes are discoverable at any depth"
            )
            // DS-D4: a person who types where a command used to be, or its old name, still finds it.
            @MainActor func found(_ query: String) -> [String] {
                CommandDiscovery.matches(entries, query: query).map(\.path)
            }
            let formerPlaces = [
                ("Search Compare", "Compare › Compare Text…"),
                ("Encoding Reload", "File › Reload with Encoding › UTF-8…"),
                ("Reload as Windows-1252", "File › Reload with Encoding › Windows-1252…"),
                ("Encoding Convert to UTF-16", "File › Convert to Encoding › UTF-16 LE with BOM"),
                ("Macros Start Recording", "Tools › Macros › Start Recording"),
                ("Selection Copy for This Mac", "Edit › Copy Options › Copy for This Mac Only"),
                ("Selection Copy Link to This Line", "Edit › Copy Options › Copy Link to This Line"),
                ("Quick Look Saved File", "File › Workspace › Quick Look Saved File"),
                ("Workspace Quick Open", "File › Quick Open…"),
                ("Show Workspace Browser", "View › Workspace Browser"),
                ("Text Utilities Base64", "Edit › Encode and Decode › Base64 › Base64 Encode"),
                ("Text Utilities Validate JSON", "Tools › Validate JSON"),
                ("Run Configure", "Tools › Run Commands › Configure Command…"),
                ("Import Snippets", "Tools › Automations › Import Snippets and Automations…"),
                ("Import a Reminders List", "Tools › Automations › Import a Reminders List…"),
                ("Review Many Files", "Tools › Automations › Review Many Files…"),
                ("Export Snippets", "Tools › Automations › Export Snippets and Automations…"),
                ("Automations Manage", "Tools › Automations › Manage Automations…"),
                ("Language Function List", "Find › Function List…"),
                ("Search Bookmarked Lines Invert", "Find › Bookmarks › Invert Bookmarks"),
                ("File Compare with Saved", "Compare › Compare with Saved Version"),
                ("View Auto-Pair", "Edit › Typing › Auto-Pair Brackets and Quotes"),
                // DS-D13: the View menu before it was regrouped on 23 November 2026.
                ("View › Source", "View › Preview › Source"), ("View › Both", "View › Preview › Both"),
                ("View › Toggle Preview", "View › Preview › Toggle Preview"),
                ("Close Split View", "View › Split Tab View"),
                ("View › Show Line Numbers", "View › Show › Line Numbers"),
                ("View › Show Whitespace", "View › Show › Whitespace"),
                ("View › Show Line Endings", "View › Show › Line Endings"),
                ("Guides and Highlights Show Indentation Guides", "View › Show › Indentation Guides"),
                ("Guides and Highlights › Highlight Current Line", "View › Show › Current Line Highlight"),
                ("Highlight Matching Braces", "View › Show › Matching Braces")
            ]
            let unfound = formerPlaces.filter { !found($0.0).contains($0.1) }.map(\.0)
            check(unfound.isEmpty, "palette finds each command by its former menu or name: \(unfound)")
            check(
                found("Language Markdown").count == 1
                    && found("Language Markdown").first?.hasSuffix(" › Markdown") == true,
                "a language is found by the former Language menu, and only that one row")
            check(
                found("lines sort").contains("Edit › Lines › Sort Lines Ascending")
                    && found("ascending  SORT") == [
                        "Edit › Lines › Sort Lines Ascending", "Edit › Lines › Sort Lines Numerically Ascending"
                    ]
                    && found("Edit › Undo") == ["Edit › Undo"],
                "palette matching ignores word order and case, and a typed path still matches")
            check(
                found("").count == entries.count && found("   ").count == entries.count
                    && found("no-such-command-anywhere").isEmpty
                    && !titles.contains(where: { $0.contains("Text Utilities") || $0.hasPrefix("Search › ") }),
                "an empty filter lists every command; a former menu name is matched but never shown")
            @MainActor func detail(_ title: String) -> String? { entries.first { $0.path == title }?.scope }
            check(
                detail("File › Quick Open…") == "Reads workspace state • Changes windows or tabs"
                    && detail("Find › Function List…")
                        == "Reads language profiles • Changes editor assistance or settings"
                    && detail("Edit › Typing › Auto-Indent on Return")
                        == "Reads typing settings • Changes them for every editor"
                    && detail("Tools › Run Commands › Configure Command…")
                        == "Reads or manages saved commands and process output"
                    && detail("Tools › Inspect Invisible Characters…")
                        == "Lists invisible characters in visible Source rows"
                    && detail("Tools › Validate JSON") == "Active text, utility results or export"
                    && detail("Compare › Compare Text…") == "Reads open documents or chosen text • Opens a comparison"
                    && detail("Find › Matching Brace") == "Search, bookmarks or editor selection"
                    && detail("File › Reload with Encoding › UTF-8…")
                        == "Reads saved file • Reloads document contents after the normal review"
                    && detail("View › Show › Current Line Highlight")
                        == "Reads active view • Changes display or view settings",
                "DS-20 a palette entry records what its command works on, wherever the menu bar lists it")
            check(
                !entries.contains { $0.row.detail == $0.scope || $0.row.title.contains(" › ") }
                    && entries.allSatisfy {
                        $0.path == ($0.row.detail.isEmpty ? "" : $0.row.detail + " › ") + $0.item.title
                            && $0.row.title == $0.name
                            // DS-D13: an item of View › Show is titled by what it shows, and the
                            // palette names the command in full.
                            && ($0.name == $0.item.title
                                || ($0.row.detail == "View › Show" && $0.name == "Show " + $0.item.title))
                    }
                    && entries.filter { $0.row.detail == "View › Show" }.map(\.row.title) == [
                        "Show Line Numbers", "Show Whitespace", "Show Line Endings", "Show Invisible Characters",
                        "Show Indentation Guides",
                        "Show Current Line Highlight", "Show Paragraph Focus", "Show Matching Braces",
                        "Show Change Bars",
                        "Show Document Outline"
                    ],
                "a palette row shows the command's name and the menu that holds it, never the internal description")
            // Toggle Preview is an ordinary menu item, so the palette lists and validates it
            // exactly as it does Source, Preview and Both.
            let toggleRow = try requireValue(
                entries.first { $0.path == "View › Preview › Toggle Preview" },
                "palette row for View › Preview › Toggle Preview")
            let previewRow = try requireValue(
                entries.first { $0.path == "View › Preview › Preview" }, "palette row for View › Preview › Preview")
            let previewable = sessionDelegate.currentDocumentController?.previewKind != nil
            check(
                found("toggle preview") == ["View › Preview › Toggle Preview"]
                    && toggleRow.scope == "Reads active view • Changes display or view settings"
                    && toggleRow.scope == previewRow.scope && toggleRow.row.detail == "View › Preview"
                    && toggleRow.row.detail == previewRow.row.detail,
                "DS-20 the palette finds Toggle Preview and describes it as it does the three mode commands")
            check(
                toggleRow.row.enabled == previewRow.row.enabled && toggleRow.row.enabled == previewable
                    && (previewable || !palette.perform(toggleRow, in: bar)),
                "DS-21 Toggle Preview is enabled in the palette exactly when Preview is (\(previewable))")
            let aliased = try requireValue(
                entries.first { $0.row.id == CommandDiscovery.rows(entries, matching: "view auto-indent").first?.id },
                "fixture: Auto-Indent on Return found by its former View menu")
            let autoIndent = sessionDelegate.settings.value.autoIndentEnabled
            check(
                aliased.path == "Edit › Typing › Auto-Indent on Return" && aliased.row.enabled
                    && palette.perform(aliased, in: bar)
                    && sessionDelegate.settings.value.autoIndentEnabled == !autoIndent,
                "a command found by its former menu runs through the same validated menu item")
            check(
                palette.perform(aliased, in: bar) && sessionDelegate.settings.value.autoIndentEnabled == autoIndent,
                "fixture: Auto-Indent on Return is put back")
            check(
                !titles.contains(where: {
                    $0.contains(" › Services › ") || $0.contains(" › Reopen Recent File › ")
                        || $0.hasSuffix(" › Command Palette…")
                }),
                "system services and recursive palette invocation are omitted")
            check(
                entries.contains {
                    $0.item.action == NSSelectorFromString("runAction:") && $0.scope.hasPrefix("Reads ")
                        && $0.scope.contains("Writes ")
                },
                "saved workflows identify their actual input and output")
            check(
                entries.contains {
                    $0.item.action == #selector(MacroController.playAgain)
                        && $0.scope == "Reads recorded commands • Changes active editor"
                }, "Play Again declares its recorded input and current editor destination")
            let menu = NSMenu(), target = PaletteActionFixture(), other = PaletteActionFixture()
            let item = NSMenuItem(
                title: "Owned action", action: #selector(PaletteActionFixture.selected(_:)), keyEquivalent: "")
            item.target = target
            menu.addItem(item)
            let row = try requireValue(palette.commands(in: menu).first, "private menu action")
            target.enabled = false
            check(!palette.perform(row, in: menu) && target.count == 0, "a command disabled after discovery cannot run")
            target.enabled = true
            item.target = other
            check(
                !palette.perform(row, in: menu) && other.count == 0,
                "changed responder cannot receive an earlier selection")
            item.target = target
            check(
                palette.perform(row, in: menu) && target.count == 1,
                "deliberate choice dispatches the actual menu action once")
            menu.removeItem(item)
            check(!palette.perform(row, in: menu) && target.count == 1, "a removed command remains unavailable")
        }
        section("command palette ranking, recent commands and shortcuts", #line) {
            let bar = try requireValue(NSApp.mainMenu, "actual menu bar")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "TextTankPalette-" + UUID().uuidString)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let storage = folder.appendingPathComponent("CommandPaletteRecents.json")
            let palette = CommandDiscovery(recentsURL: storage)
            let entries = palette.commands(in: bar)
            @MainActor func paths(_ query: String, recent: [String] = []) -> [String] {
                CommandDiscovery.matches(entries, query: query, recent: recent).map(\.path)
            }
            check(
                paths("sort").first == "Edit › Lines › Sort Lines Ascending"
                    && CommandDiscovery.rows(entries, matching: "sort").first?.title == "Sort Lines Ascending"
                    && CommandDiscovery.rows(entries, matching: "sort").first?.detail == "Edit › Lines",
                "typing sort lists Sort Lines Ascending first, with its menu as secondary text: \(paths("sort").prefix(3))"
            )
            check(
                CommandDiscovery.rank(name: "Quick Open…", query: " quick  OPEN ") == 0
                    && CommandDiscovery.rank(name: "Sort Lines Ascending", query: "sort") == 1
                    && CommandDiscovery.rank(name: "Sort Lines Ascending", query: "asc lines") == 2
                    && CommandDiscovery.rank(name: "Sort Lines Ascending", query: "ort") == 3
                    && CommandDiscovery.rank(name: "Undo", query: "edit") == 4,
                "a name ranks exact, then prefix, then word prefix, then inside the name, then path only")
            let sorted = CommandDiscovery.matches(entries, query: "sort")
            let sortedRanks = sorted.map { CommandDiscovery.rank(name: $0.name, query: "sort") }
            let positions = sorted.map { found in entries.firstIndex { $0.row.id == found.row.id } ?? -1 }
            check(
                sorted.count > 3 && sortedRanks == sortedRanks.sorted()
                    && zip(zip(sortedRanks, positions), zip(sortedRanks.dropFirst(), positions.dropFirst()))
                        .allSatisfy { $0.0 != $1.0 || $0.1 < $1.1 },
                "the real commands are listed best name match first, in menu order within a rank")

            // An owned menu bar pins the whole order, the recent commands and what is left out.
            let target = PaletteActionFixture()
            let owned = NSMenu()
            @MainActor func submenu(_ title: String, _ names: [String]) -> NSMenu {
                let menu = NSMenu(title: title)
                for name in names {
                    let item = NSMenuItem(
                        title: name, action: #selector(PaletteActionFixture.selected(_:)), keyEquivalent: "")
                    item.target = target
                    menu.addItem(item)
                }
                let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parent.submenu = menu
                owned.addItem(parent)
                return menu
            }
            _ = submenu("Sort", ["Apply"])
            let fix = submenu("Fix", ["Resort", "Quick Sort Now", "Sort Later", "Sort…", "Sort Again", "Unrelated"])
            var fixture = palette.commands(in: owned)
            @MainActor func names(_ query: String, recent: [String] = []) -> [String] {
                CommandDiscovery.rows(fixture, matching: query, recent: recent).map(\.title)
            }
            @MainActor func identity(_ name: String) throws -> String {
                try requireValue(fixture.first { $0.name == name }?.row.id, "fixture: command \(name)")
            }
            check(
                names("sort") == ["Sort…", "Sort Later", "Sort Again", "Quick Sort Now", "Resort", "Apply"],
                "exact, prefix in menu order, word prefix, inside the name, then the menu path alone: \(names("sort"))")
            let againID = try identity("Sort Again"), applyID = try identity("Apply"),
                laterID = try identity("Sort Later")
            check(
                names("sort", recent: [againID, applyID])
                    == ["Sort…", "Sort Again", "Sort Later", "Quick Sort Now", "Resort", "Apply"],
                "a recent command leads its own rank and never leaves it")
            check(
                names("") == ["Apply", "Resort", "Quick Sort Now", "Sort Later", "Sort…", "Sort Again", "Unrelated"]
                    && names("", recent: [laterID, "no-such-command", applyID])
                        == ["Sort Later", "Apply", "Resort", "Quick Sort Now", "Sort…", "Sort Again", "Unrelated"],
                "an empty palette lists recent commands first, newest first, then the rest in menu order")
            check(names("no-such-command-anywhere").isEmpty, "nonsense matches no command")

            // Six commands run from the palette: the newest five are kept, newest first.
            let ran = ["Apply", "Resort", "Quick Sort Now", "Sort Later", "Sort…", "Sort Again"]
            for name in ran {
                let entry = try requireValue(fixture.first { $0.name == name }, "fixture: \(name)")
                try require(palette.perform(entry, in: owned), "fixture: \(name) runs from the palette")
            }
            let expected = try ran.dropFirst().reversed().map(identity)
            check(
                target.count == 6 && palette.recentCommands == expected,
                "the palette remembers the last five commands run from it, newest first")
            target.enabled = false
            let refused = try requireValue(fixture.first { $0.name == "Unrelated" }, "fixture: Unrelated")
            check(
                !palette.perform(refused, in: owned) && palette.recentCommands == expected,
                "a command that did not run is not remembered")
            target.enabled = true
            // The storage round trip a relaunch makes: a new palette reads the same private file.
            let relaunched = CommandDiscovery(recentsURL: storage)
            var info = stat()
            check(
                relaunched.recentCommands == expected && lstat(storage.path, &info) == 0
                    && info.st_mode & 0o777 == 0o600 && info.st_mode & S_IFMT == S_IFREG,
                "recent commands survive a relaunch in a private file")
            check(
                CommandDiscovery.rows(
                    relaunched.commands(in: owned), matching: "", recent: relaunched.recentCommands
                ).prefix(5).map(\.title) == ["Sort Again", "Sort…", "Sort Later", "Quick Sort Now", "Resort"],
                "after a relaunch the command just run is at the top of an empty palette")
            fix.items.first { $0.title == "Sort Again" }?.isHidden = true
            fix.removeItem(try requireValue(fix.items.first { $0.title == "Sort Later" }, "fixture: Sort Later"))
            fixture = relaunched.commands(in: owned)
            check(
                names("", recent: relaunched.recentCommands)
                    == ["Sort…", "Quick Sort Now", "Resort", "Apply", "Unrelated"]
                    && relaunched.recentCommands == expected,
                "a hidden or removed command is not listed, and is still remembered if it returns")
            // A file a later version wrote is left alone; one that is not a list at all is replaced.
            let later = folder.appendingPathComponent("later.json")
            let laterBytes = Data(#"{"commands":["kept"],"later":true,"version":2}"#.utf8)
            try laterBytes.write(to: later)
            let laterStore = CommandRecentsStore(url: later)
            laterStore.note("new")
            check(
                laterStore.recents.ids == ["new"] && (try? Data(contentsOf: later)) == laterBytes,
                "a recent-commands file from a later version is not rewritten")
            let damaged = folder.appendingPathComponent("damaged.json")
            try Data("not json".utf8).write(to: damaged)
            let damagedStore = CommandRecentsStore(url: damaged)
            damagedStore.note("fresh")
            check(
                damagedStore.recents.ids == ["fresh"] && CommandRecentsStore(url: damaged).recents.ids == ["fresh"]
                    && CommandRecentsStore(url: folder.appendingPathComponent("missing.json")).recents.ids.isEmpty,
                "a damaged recent-commands file is replaced and a missing one means no recent commands")

            // DS-20: each row shows the key its menu item has now.
            @MainActor func key(_ path: String) -> String? { entries.first { $0.path == path }?.row.accessory }
            let keyed = entries.filter { !$0.item.keyEquivalent.isEmpty }
            // Command with the second function key. Spelled in two parts because the finding
            // register reads an F followed by digits in a check as an audit finding's number.
            let functionKeyTwo = "⌘F" + "2"
            check(
                keyed.count > 20 && keyed.allSatisfy { !$0.row.accessory.isEmpty && !$0.row.accessoryLabel.isEmpty }
                    && entries.allSatisfy { $0.row.accessory == (ControlPresentation.shortcut(of: $0.item) ?? "") },
                "every palette row whose command has a key shows it, and no other row shows one")
            check(
                key("File › Save") == "⌘S" && key("File › Save All") == "⌥⌘S"
                    && key("View › Preview › Toggle Preview") == "⌃⌘V"
                    && key("File › Quick Open…") == "⇧⌘O" && key("Window › Next Tab") == "⌃⇥"
                    && key("Edit › Undo") == "⌘Z" && key("Edit › Redo") == "⇧⌘Z"
                    && key("Find › Bookmarks › Toggle Bookmark") == functionKeyTwo
                    && entries.first { $0.path == "View › Preview › Toggle Preview" }?.row.accessoryLabel
                        == "Shortcut Control-Command-V",
                "keys read as the menu bar draws them: \(["File › Save All", "Window › Next Tab", "Find › Bookmarks › Toggle Bookmark"].map { key($0) ?? "none" })"
            )
            let upper = EditorCommand.upper.rawValue
            let before = sessionDelegate.settings.value
            var custom = before
            custom.setShortcut("J", for: upper)
            try sessionDelegate.settings.save(custom)
            check(
                palette.commands(in: bar).first { ($0.item.representedObject as? String) == upper }?.row.accessory
                    == "⇧⌘J",
                "a shortcut assigned in Settings is the one the palette shows")
            try sessionDelegate.settings.save(before)
            // A default that yields: a person's own Shift-Command-O takes the key from Quick Open,
            // and each row shows the key its command has at that moment.
            let quickOpenPath = "File › Quick Open…"
            var taken = before
            taken.setShortcut("O", for: upper)
            try sessionDelegate.settings.save(taken)
            let yielded = palette.commands(in: bar)
            check(
                yielded.first { $0.path == quickOpenPath }?.row.accessory == ""
                    && yielded.first { ($0.item.representedObject as? String) == upper }?.row.accessory == "⇧⌘O"
                    && yielded.filter { $0.row.accessory == "⇧⌘O" }.count == 1,
                "a default that gave way shows no key, and the command that took the key shows it")
            try sessionDelegate.settings.save(before)
            let restored = palette.commands(in: bar)
            check(
                restored.first { $0.path == quickOpenPath }?.row.accessory == "⇧⌘O"
                    && restored.first { ($0.item.representedObject as? String) == upper }?.row.accessory == "",
                "when the assignment is removed the default's key is shown again")

            // A remembered command the menu bar no longer has: Close Split View became one toggle.
            let real = try requireValue(
                entries.first { $0.path == "View › Split Tab View" }?.row.id, "palette row for View › Split Tab View")
            let gone = ["View", "Close Split View", "closeSplitView:", "", "0"].map { "\($0.utf8.count):\($0)" }
                .joined()
            let stale = folder.appendingPathComponent("stale.json")
            try JSONSerialization.data(withJSONObject: ["version": 1, "commands": [gone, real]]).write(to: stale)
            let stalePalette = CommandDiscovery(recentsURL: stale)
            let current = stalePalette.commands(in: bar)
            let listed = CommandDiscovery.matches(current, query: "", recent: stalePalette.recentCommands)
            check(
                stalePalette.recentCommands == [gone, real] && listed.first?.row.id == real
                    && listed.count == current.count && Set(listed.map(\.row.id)).count == listed.count
                    && !listed.contains { $0.row.id == gone || $0.name == "Close Split View" },
                "a recent command that no longer exists is not listed, and the next recent one leads")
            check(
                CommandDiscovery.matches(current, query: "close split view", recent: stalePalette.recentCommands)
                    .map(\.path).contains("View › Split Tab View"),
                "its old name finds the command that replaced it")
            // The same commands and the same recent list always give the same order.
            let rebuilt = palette.commands(in: bar)
            let remembered = stalePalette.recentCommands
            let unstable = ["", "s", "sort", "view", "open", "split", "show line", "tab", "e"].filter { query in
                let once = CommandDiscovery.matches(entries, query: query, recent: remembered).map(\.row.id)
                return once != CommandDiscovery.matches(entries, query: query, recent: remembered).map(\.row.id)
                    || once != CommandDiscovery.matches(rebuilt, query: query, recent: remembered).map(\.row.id)
                    || once
                        != CommandDiscovery.matches(entries.reversed().reversed(), query: query, recent: remembered)
                        .map(\.row.id)
                    || Set(once).count != once.count
            }
            check(
                unstable.isEmpty,
                "ranking is deterministic: the same commands give the same order every time: \(unstable)")

            // The palette itself: the row that says nothing matched, and a retained query.
            FormPanel.visible.filter { $0.window.identifier?.rawValue == "command.palette" }.forEach { $0.close() }
            palette.show(editor: { nil })
            let chooser = try requireValue(palette.panel, "fixture: the Command Palette is showing")
            defer { chooser.form.close() }
            let choose = try DesignSettingsChecks.button("command.palette.choose", chooser.form.window)
            chooser.filter.stringValue = "save"
            chooser.refresh()
            let first = try requireValue(chooser.displayedRows.first, "fixture: a row for save")
            let cell = try requireValue(
                chooser.table.view(atColumn: 0, row: 0, makeIfNecessary: true), "fixture: the first row's view")
            let texts = DesignSettingsChecks.descendants(cell).compactMap { ($0 as? NSTextField)?.stringValue }
            check(
                first.title == "Save" && texts == ["Save", "File", "⌘S"] && chooser.table.selectedRow == 0
                    && choose.isEnabled == first.enabled,
                "a palette row draws the name, the menu and the key: \(texts)")
            chooser.filter.stringValue = "zz-no-such-command-qq"
            chooser.refresh()
            let placeholder =
                chooser.table.numberOfRows > 0
                ? chooser.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTextField : nil
            check(
                chooser.displayedRows.isEmpty && chooser.table.numberOfRows == 1
                    && placeholder?.stringValue == "No matching commands"
                    && !chooser.tableView(chooser.table, shouldSelectRow: 0) && chooser.table.selectedRow == -1
                    && chooser.selectedID == nil && !choose.isEnabled,
                "DS-36 nonsense shows one No matching commands row that cannot be selected or run")
            // The caret is put at the start first, so that the selection checked is the one
            // opening the palette again makes, not one left from setting the text.
            chooser.form.window.makeFirstResponder(chooser.filter)
            chooser.filter.currentEditor()?.selectedRange = NSRange(location: 0, length: 0)
            try require(
                chooser.filter.currentEditor()?.selectedRange == NSRange(location: 0, length: 0),
                "fixture: nothing of the retained query is selected before the palette is opened again")
            palette.show(editor: { nil })
            let editing = chooser.filter.currentEditor()
            check(
                palette.panel === chooser && chooser.filter.stringValue == "zz-no-such-command-qq"
                    && editing?.selectedRange == NSRange(location: 0, length: chooser.filter.stringValue.utf16.count),
                "opening the palette again selects the retained query, so typing replaces it")
        }
        section("108 Task Help", #line) { try taskHelpChecks(sessionDelegate) }
        section("DG explicit filtered choice activation", #line) { try DesignSettingsChecks.choicePanelChecks() }
        section("DG Open Documents Cancel never switches documents", #line) {
            let (first, _, firstWindow) = try tab("docs-cancel-first")
            let (second, _, secondWindow) = try tab("docs-cancel-second")
            first.showWindows()
            let shown = first.presentation!.host.model.activeTab?.id
            sessionDelegate.showDocumentTabs(nil)
            let form = try requireValue(FormPanel.visible.last, "fixture: actual Open Documents panel")
            let filter = try DesignSettingsChecks.field("TextTank.OpenDocuments.filter", form.window)
            filter.selectText(nil)
            DesignSettingsChecks.type("docs-cancel-second", in: form.window)
            try DesignSettingsChecks.button("TextTank.OpenDocuments.cancel", form.window).performClick(nil)
            check(
                first.presentation!.host.model.activeTab?.id == shown && firstWindow === secondWindow,
                "DG filtering and cancelling Open Documents never switches the captured tab")
            sessionDelegate.showDocumentTabs(nil)
            let switching = try requireValue(FormPanel.visible.last, "fixture: reopened Open Documents panel")
            let secondFilter = try DesignSettingsChecks.field("TextTank.OpenDocuments.filter", switching.window)
            secondFilter.selectText(nil)
            DesignSettingsChecks.type("docs-cancel-second", in: switching.window)
            try DesignSettingsChecks.button("TextTank.OpenDocuments.choose", switching.window).performClick(nil)
            check(
                second.presentation!.isActiveTab && !first.presentation!.isActiveTab,
                "DG explicit Switch opens the filtered document by its live identity")
            first.close()
            second.close()
        }

        section("DG native managers and lifetimes", #line) { try DesignSettingsChecks.managerChecks() }

        section("standard customizable toolbar", #line) { try ToolbarChecks.run(composition: sessionDelegate) }

        // F294
        section("menu validation follows the document and the view", #line) {
            let (first, controller, window) = try tab("p21-validate-1")
            let (second, _, _) = try tab("p21-validate-2")
            let readOnly = item(#selector(TextDocument.toggleReadOnly(_:)))
            check(
                first.validateMenuItem(readOnly) && readOnly.state == .off,
                "Read Only validates enabled and unchecked for a writable document")
            first.toggleReadOnly(readOnly)
            check(
                first.editor.readOnly && first.validateMenuItem(readOnly) && readOnly.state == .on,
                "after Read Only is chosen the item validates checked for that document")
            check(
                second.validateMenuItem(readOnly) && readOnly.state == .off,
                "the same Read Only item validates unchecked for another, writable document")
            // The status bar's menu sends the action with an item of its own.
            second.toggleReadOnly(item(#selector(TextDocument.toggleReadOnly(_:))))
            check(
                second.editor.readOnly && second.validateMenuItem(readOnly) && readOnly.state == .on,
                "Read Only set from the status bar shows in the File menu item at its next validation")
            let fileItem = try requireValue(
                NSApp.mainMenu.map { walk($0) }?.first { $0.path == "File > Read Only" }?.item,
                "fixture: File > Read Only")
            first.toggleReadOnly(fileItem)
            check(
                !first.editor.readOnly && first.validateMenuItem(fileItem) && fileItem.state == .off
                    && second.validateMenuItem(fileItem) && fileItem.state == .on,
                "the File > Read Only checkmark follows whichever document validates it")
            // Everything else is left to NSDocument, whose answers a plain document gives.
            let plain = NSDocument()
            for (name, action) in [
                ("Revert to Saved", #selector(NSDocument.revertToSaved(_:))), ("Save", #selector(NSDocument.save(_:))),
                ("Save As", #selector(NSDocument.saveAs(_:))), ("Print", #selector(NSDocument.printDocument(_:)))
            ] {
                let entry = item(action)
                check(
                    first.validateMenuItem(entry) == plain.validateMenuItem(entry),
                    "\(name) is validated by NSDocument, as for a plain document")
            }
            check(
                !first.validateMenuItem(item(#selector(NSDocument.revertToSaved(_:)))),
                "Revert to Saved stays disabled for an untitled document")
            let convert = item(#selector(TextDocument.convertEncoding(_:)), "utf16LE")
            let reload = item(#selector(TextDocument.reloadEncoding(_:)), "utf8")
            check(
                second.editor.readOnly && second.validateMenuItem(convert) && second.validateMenuItem(reload),
                "Convert and Reload As keep their enabling: neither is disabled by this package")

            first.showWindows()
            let wrap = item(#selector(EditorWindowController.toggleWrap(_:)))
            first.editor.wrap = false
            check(
                controller.validateMenuItem(wrap) && wrap.state == .off,
                "Wrap Lines validates unchecked while the view does not wrap")
            controller.toggleWrap(wrap)
            check(
                first.editor.wrap && controller.validateMenuItem(wrap) && wrap.state == .on,
                "Wrap Lines validates checked after it is chosen")
            controller.clone(nil)
            let clone = try requireValue(controller.secondary, "fixture: clone view")
            clone.wrap = false
            _ = window.makeFirstResponder(clone)
            check(
                controller.validateMenuItem(wrap) && wrap.state == .off,
                "Wrap Lines shows the focused pane's own setting")
            _ = window.makeFirstResponder(first.editor)
            check(
                controller.validateMenuItem(wrap) && wrap.state == .on,
                "Wrap Lines follows focus back to the other pane")
            controller.closeSplit(nil)
            check(
                controller.validateMenuItem(item(#selector(EditorWindowController.command(_:)), "duplicateLine"))
                    && controller.validateMenuItem(item(#selector(EditorWindowController.convertEOL(_:)), "LF"))
                    && controller.validateMenuItem(item(#selector(EditorWindowController.goToLine(_:)))),
                "every other editor command still validates enabled")
            first.close()
            second.close()
        }

        // F306, G418
        section("standard menu items and command placement", #line) {
            let bar = try requireValue(NSApp.mainMenu, "fixture: the main menu built by the menu wiring section")
            let all = walk(bar)
            func entry(_ path: String) -> NSMenuItem? { all.first { $0.path == path }?.item }
            let hide = entry("TextTank > Hide TextTank"), others = entry("TextTank > Hide Others")
            check(
                hide?.action == #selector(NSApplication.hide(_:)) && hide?.keyEquivalent == "h"
                    && hide?.keyEquivalentModifierMask == [.command] && hide?.target == nil,
                "Hide TextTank is Command-H and goes to the application")
            check(
                others?.action == #selector(NSApplication.hideOtherApplications(_:)) && others?.keyEquivalent == "h"
                    && others?.keyEquivalentModifierMask == [.command, .option]
                    && entry("TextTank > Show All")?.action == #selector(NSApplication.unhideAllApplications(_:)),
                "Hide Others is Option-Command-H and Show All is present")
            check(
                entry("TextTank > Services")?.submenu != nil
                    && entry("TextTank > Services")?.submenu === NSApp.servicesMenu,
                "the Services submenu is the application's services menu")
            check(
                app.responds(to: #selector(NSApplication.hide(_:)))
                    && app.responds(to: #selector(NSApplication.hideOtherApplications(_:)))
                    && app.responds(to: #selector(NSApplication.unhideAllApplications(_:)))
                    && app.responds(to: #selector(NSApplication.arrangeInFront(_:))),
                "the application implements the standard items' actions")
            check(
                bar.items.first?.submenu?.items.map(\.title) == [
                    "About TextTank", "Settings…", "Capture", "Install tt Command-Line Tool…", "", "Services", "",
                    "Hide TextTank",
                    "Hide Others", "Show All", "",
                    "Quit TextTank"
                ], "the application menu is in the standard order")
            check(
                entry("Window > Bring All to Front")?.action == #selector(NSApplication.arrangeInFront(_:))
                    && NSApp.windowsMenu?.title == "Window",
                "the Window menu has Bring All to Front and is the application's windows menu")
            check(
                bar.items.last?.title == "Help" && bar.items.last?.submenu === NSApp.helpMenu,
                "the last menu is Help and is the application's help menu, which carries the command search")
            check(
                EditorSettings.reserved.isSuperset(of: ["h", "l", "P", "q", "w"]),
                "Command-H and Command-L are reserved, so a user shortcut cannot take them")
            var colliding = EditorSettings()
            colliding.shortcuts = ["joinLines": "h"]
            rejects("a saved shortcut on Command-H is rejected", expecting: SettingsError.conflict) {
                try colliding.validate()
            }
            colliding.shortcuts = ["joinLines": "l"]
            rejects("a saved shortcut on Command-L is rejected", expecting: SettingsError.conflict) {
                try colliding.validate()
            }

            let goTo = entry("Find > Go to Line…")
            check(
                goTo?.action == #selector(EditorWindowController.goToLine(_:)) && goTo?.keyEquivalent == "l"
                    && goTo?.keyEquivalentModifierMask == [.command] && goTo?.target == nil,
                "Find > Go to Line… is Command-L and goes to the document window")
            let palettes = all.filter { $0.item.title == "Command Palette…" }
            check(
                palettes.map(\.path) == ["Help > Command Palette…"]
                    && palettes.first?.item.keyEquivalent == "P"
                    && palettes.first?.item.keyEquivalentModifierMask == [.command]
                    && palettes.first?.item.target === sessionDelegate.automations,
                "Command Palette… is one item, in the Help menu, with Shift-Command-P")
            check(
                !all.contains { $0.item.title == "Choose Automation…" },
                "the duplicate Choose Automation… item is gone")

            // DS-D4 findability: each command is at the path a person would look in first, with its
            // shortcut, and is enabled exactly when it can run. AppKit's own rules are followed here:
            // a menu that does not auto-enable shows its items' own state; otherwise the target (or,
            // for a responder-chain command, the first responder that implements it) validates.
            @MainActor func available(_ path: String, responders: [AnyObject]) -> Bool? {
                // A menu its controller rebuilds holds a new item at the same path, so look twice.
                guard let menu = walk(bar).first(where: { $0.path == path })?.item.menu else { return nil }
                menu.delegate?.menuNeedsUpdate?(menu)
                guard let item = walk(bar).first(where: { $0.path == path })?.item, let action = item.action
                else { return nil }
                if !menu.autoenablesItems { return item.isEnabled }
                guard let target = item.target ?? responders.first(where: { $0.responds(to: action) }) else {
                    return false
                }
                if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(item) }
                if let validator = target as? NSUserInterfaceValidations {
                    return validator.validateUserInterfaceItem(item)
                }
                return true
            }
            let markdown = all.first {
                $0.path.hasPrefix("View > Syntax Highlighting > ") && $0.path.hasSuffix(" > Markdown")
                    && $0.path.components(separatedBy: " > ").count == 4
            }?.path
            // Path, key, modifiers, enabled without a document, enabled with one untitled document.
            let expected: [(String, String, NSEvent.ModifierFlags, Bool, Bool)] = [
                ("Compare > Compare Two Visible Tabs", "", [.command], false, false),
                ("File > Quick Open…", "O", [.command], true, true),
                ("Edit > Lines > Sort Lines Ascending", "", [.command], false, true),
                ("File > Reload with Encoding > UTF-8…", "", [.command], false, true),
                ("File > Convert to Encoding > UTF-8", "", [.command], false, true),
                ("Tools > Macros > Start Recording", MenuShortcut.recordMacro.key, [], false, true),
                ("Help > Command Palette…", "P", [.command], true, true),
                ("Find > Go to Line…", "l", [.command], false, true),
                (markdown ?? "View > Syntax Highlighting > (no range) > Markdown", "", [.command], true, true)
            ]
            let placed = expected.filter { row in
                guard let item = entry(row.0) else { return true }
                return item.keyEquivalent != row.1 || item.keyEquivalentModifierMask != row.2
            }.map(\.0)
            check(placed.isEmpty, "DS-D4 each command is at its stated path with its shortcut: \(placed)")
            sessionDelegate.noteActive(nil)
            try require(
                sessionDelegate.currentEditor == nil && NSDocumentController.shared.documents.isEmpty,
                "fixture: no document is open")
            let withoutDocument = expected.filter { available($0.0, responders: [sessionDelegate]) != $0.3 }.map(\.0)
            check(
                withoutDocument.isEmpty,
                "DS-21 with no document open, each command is enabled only if it can run: \(withoutDocument)")
            do {
                let (document, controller, _) = try tab("findability")
                defer { document.close() }
                sessionDelegate.noteActive(controller)
                try require(sessionDelegate.currentEditor === document.editor, "fixture: the tab is current")
                let withDocument = expected.filter {
                    available($0.0, responders: [controller, document, sessionDelegate]) != $0.4
                }.map(\.0)
                check(
                    withDocument.isEmpty,
                    "DS-21 with one untitled document, each command is enabled only if it can run: \(withDocument)")
            }
            let shifted = all.filter {
                $0.item.keyEquivalent == "P" && $0.item.keyEquivalentModifierMask == [.command]
            }
            check(shifted.count == 1, "Shift-Command-P is assigned once in the menus")

            let (document, controller, window) = try tab("p21-goto")
            // The position field is a button whose one command is Go to Line; it has no menu.
            let positionField = descendants(try requireValue(window.contentView, "fixture: window content"))
                .compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "status.position.0" }
            check(
                controller.responds(to: #selector(EditorWindowController.goToLine(_:)))
                    && controller.statusOptionsMenu("position") == nil && positionField != nil
                    && !(positionField is NSPopUpButton) && positionField?.action != nil
                    && positionField?.accessibilityLabel()?.hasSuffix("Go to line.") == true,
                "the document window implements Go to Line and the status bar keeps its own entry")
            let text = "één\r\ntwo 😀\rthree\nfour"
            document.editor.text = text
            _ = document.editor.setSelectionAnchor(1, caret: 1)
            let revision = document.editor.revision
            check(
                EditorWindowController.goToLine(3, in: document.editor)
                    && document.editor.selectionCaret == "één\r\ntwo 😀\r".utf8.count
                    && document.editor.selectionAnchor == document.editor.selectionCaret
                    && document.editor.statusInfo.line == 3,
                "Go to Line puts the caret at the start of the line, after CRLF, CR and multi-byte text")
            check(
                EditorWindowController.goToLine(1, in: document.editor) && document.editor.selectionCaret == 0
                    && EditorWindowController.goToLine(4, in: document.editor)
                    && document.editor.selectionCaret == text.utf8.count - 4,
                "Go to Line reaches the first and the last line")
            let held = document.editor.selectionCaret
            check(
                !EditorWindowController.goToLine(0, in: document.editor)
                    && !EditorWindowController.goToLine(5, in: document.editor)
                    && !EditorWindowController.goToLine(-3, in: document.editor)
                    && document.editor.selectionCaret == held && document.editor.revision == revision
                    && document.editor.text == text,
                "a line the document does not have moves nothing and edits nothing")
            // The inline field itself, answered as a person would.
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            controller.goToLine(nil)
            let lineField = controller.goToLineBar.field
            let answered = controller.goToLineBarVisible && presentedFormWindow == nil
            lineField.stringValue = "2"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: lineField))
            controller.goToLineBar.goButton.performClick(nil)
            check(
                answered && !controller.goToLineBarVisible && document.editor.statusInfo.line == 2
                    && (window.firstResponder as? NSView)?.isDescendant(of: document.editor) == true,
                "the Go to Line field moves the caret to the line entered and returns to the editor")
            document.close()
        }

        section("audit25 shortcut settings keep unrelated values", #line) {
            var stored = EditorSettings()
            stored.tabWidth = 9
            stored.wrap = true
            stored.shortcuts = ["upper": "u", "lower": "s", "removedCommand": "k"]
            let bytes = try JSONEncoder().encode(stored)
            let url = root.appendingPathComponent("audit25-shortcuts-load.json")
            try bytes.write(to: url)
            let settings = SettingsController(url: url)
            check(
                settings.value.tabWidth == 9 && settings.value.wrap && settings.value.shortcuts == ["upper": "u"],
                "G362 invalid shortcut entries leave valid shortcuts and unrelated settings usable")
            check(try Data(contentsOf: url) == bytes, "G362 loading ignored shortcuts does not rewrite original bytes")
            check(
                settings.loadError == nil
                    && settings.ignoredShortcutBindings.map(\.command) == ["lower", "removedCommand"]
                    && settings.shortcutLoadNotice?.contains("Lowercase") == true,
                "G362 ignored bindings are reported individually without pretending the entire file failed")
            var invalid = settings.value
            invalid.shortcuts["upper"] = ","
            rejects("G362 tolerant loading does not weaken strict validation on save") { try settings.save(invalid) }
            check(
                try Data(contentsOf: url) == bytes,
                "G362 rejected repair save leaves original bytes in place before backup")
            let repairedBackup = try requireValue(
                try settings.save(settings.value), "fixture: explicit shortcut repair retains backup")
            check(
                try Data(contentsOf: repairedBackup) == bytes && SettingsController(url: url).value == settings.value
                    && settings.ignoredShortcutBindings.isEmpty,
                "G362 only explicit Save writes repaired settings and keeps the exact original in a backup")
            var edited = EditorSettings()
            edited.setShortcut("k", for: "deleteLine")
            let model = SettingsController(url: root.appendingPathComponent("audit25-shortcut-model.json"))
            try model.save(edited)
            check(
                SettingsController(url: model.url).value.shortcuts["deleteLine"] == "k",
                "G396 shortcut assignment survives a controller restart")
            edited.setShortcut("", for: "deleteLine")
            try model.save(edited)
            check(
                SettingsController(url: model.url).value == EditorSettings(),
                "G396 clearing one custom shortcut restores the original settings without an empty wire value")
            edited.setShortcut("d", for: "duplicateLine")
            check(
                edited.shortcuts["duplicateLine"] == nil,
                "G396 assigning the built-in default never pollutes persisted overrides")
            // V8: the pop-up and its drafts are gone; each assignment is saved when it is recorded.
            var several = EditorSettings()
            several.setShortcut("u", for: "upper")
            several.setShortcut("k", for: "deleteLine")
            several.setShortcut("u", for: "upper")
            check(
                several.shortcuts == ["upper": "u", "deleteLine": "k"] && several.shortcut(for: "upper") == "u",
                "G396 a later assignment keeps every earlier one")
            var collision = EditorSettings()
            collision.setShortcut("j", for: "duplicateLine")
            collision.setShortcut("d", for: "upper")
            collision.setShortcut("", for: "duplicateLine")
            rejects("G396 restoring the default reports the other command holding its key", message: "Uppercase") {
                try model.save(collision)
            }
            check(
                SettingsController(url: model.url).value == EditorSettings(),
                "G396 conflicting default restoration leaves the previous settings file intact")
            var explicitDefault = EditorSettings()
            explicitDefault.shortcuts = ["duplicateLine": "d"]
            check(
                try EditorSettings.decode(JSONEncoder().encode(explicitDefault)) == explicitDefault,
                "G396 legacy explicit default entries remain readable")
            let frozen = try requireValue(
                JSONSerialization.jsonObject(
                    with: Data(contentsOf: TestPaths.fixtures.appendingPathComponent("editor-commands-wave-3.json")))
                    as? [String: Any], "fixture: reserved key baseline")
            check(
                EditorSettings.reserved
                    == Set(try requireValue(frozen["reserved"] as? [String], "fixture: historical reserved fallback")),
                "F281 the historical pre-menu reserved fallback remains unchanged")
            let temporary = NSMenu()
            let protected = temporary.addItem(title: "New Fixed Action", action: nil, keyEquivalent: "k")
            protected.keyEquivalentModifierMask = [.command, .shift]
            let own = temporary.addItem(title: "Duplicate Line", action: nil, keyEquivalent: "d")
            own.representedObject = EditorCommand.duplicateLine.rawValue
            let option = temporary.addItem(title: "Option Action", action: nil, keyEquivalent: "b")
            option.keyEquivalentModifierMask = [.command, .option]
            let reserved = SettingsController.reservedShortcuts(in: temporary)
            check(
                !reserved.contains("b") && SettingsController.reservedShortcuts(in: nil).isSuperset(of: ["e", "`"]),
                "G362 unrelated Command-Option keys stay available while headless validation protects system shortcuts")
            check(
                reserved.contains("K") && !reserved.contains("d") && reserved.isSuperset(of: ["e", "`"]),
                "G362 reserved keys follow actual menu modifiers and protect system Find/window shortcuts before menus exist"
            )
            var changedMenuSettings = EditorSettings()
            changedMenuSettings.tabWidth = 7
            changedMenuSettings.shortcuts = ["upper": "K", "lower": "u"]
            let changedURL = root.appendingPathComponent("audit25-menu-upgrade.json")
            let changedBytes = try JSONEncoder().encode(changedMenuSettings)
            try changedBytes.write(to: changedURL)
            let upgraded = SettingsController(url: changedURL)
            upgraded.reconcileShortcuts(with: temporary)
            let unchangedMenuBytes = try Data(contentsOf: changedURL)
            check(
                upgraded.value.tabWidth == 7 && upgraded.value.shortcuts == ["lower": "u"]
                    && upgraded.ignoredShortcutBindings.map(\.command) == ["upper"]
                    && unchangedMenuBytes == changedBytes,
                "G362 a newly reserved menu key drops only its conflicting binding after startup and preserves original bytes"
            )
            // V8: the pop-up that listed twelve commands is now the Shortcuts list. That it shows
            // readable command names and the selected command's current shortcut, and that reading
            // one saves nothing, is checked through the real window as "G396 Settings shows readable
            // command names…" in DesignSettingsChecks.shortcutPaneChecks, in the
            // design-settings-input-checks process of this suite. The five DS45 scenarios drive the
            // same window there too: SettingsShortcutValidationChecks.paneScenarios.
        }

        section("audit25 actual shortcut drafts and menu updates", #line) {
            let settings = SettingsController(
                url: root.appendingPathComponent("audit25-live-shortcuts.json"),
                onApply: EditorSettingsApplication.apply)
            do {
                let previousMenu = NSApp.mainMenu
                defer { NSApp.mainMenu = previousMenu }
                let menu = NSMenu()
                let delete = menu.addItem(title: EditorCommand.deleteLine.title, action: nil)
                delete.representedObject = EditorCommand.deleteLine.rawValue
                let duplicate = menu.addItem(title: EditorCommand.duplicateLine.title, action: nil)
                duplicate.representedObject = EditorCommand.duplicateLine.rawValue
                NSApp.mainMenu = menu
                var value = EditorSettings()
                value.setShortcut("k", for: "deleteLine")
                try settings.save(value)
                check(
                    delete.keyEquivalent == "k" && duplicate.keyEquivalent == "d",
                    "G396 saving a custom shortcut updates its actual menu item and the built-in default")
                value.setShortcut("", for: "deleteLine")
                try settings.save(value)
                check(
                    delete.keyEquivalent.isEmpty && duplicate.keyEquivalent == "d",
                    "G396 clearing a custom shortcut removes its menu key and keeps Command-D")
            }
            // V8: the pop-up's drafts and Apply Shortcuts are gone; an assignment is saved when it is
            // recorded. Several assignments through the real list, Use Default and the saved file are
            // checked as "G396 the real Settings list keeps several assignments…" and "G396 Use Default
            // restores…" in DesignSettingsChecks.shortcutPaneChecks (design-settings-input-checks).
            try settings.save(EditorSettings())
        }

        SettingsShortcutValidationChecks.run(root: root)

        section("audit25 command refusal and menu validation", #line) {
            let (doc, controller, _) = try tab("audit25-commands")
            doc.editor.text = "safe"
            // The status row lists no catalogue command any more (each field lists only its
            // own), so these two are read where they now live: the menu bar.
            @MainActor func barItem(_ command: String) -> NSMenuItem? {
                func find(_ menu: NSMenu) -> NSMenuItem? {
                    for item in menu.items where !item.isHidden {
                        if item.representedObject as? String == command { return item }
                        if let found = item.submenu.flatMap(find) { return found }
                    }
                    return nil
                }
                return NSApp.mainMenu.flatMap(find)
            }
            let zoom = try requireValue(barItem("zoomIn"), "fixture: View > Zoom In")
            check(
                zoom.title == EditorCommand.zoomIn.title
                    && zoom.keyEquivalent == EditorCommand.zoomIn.defaultMenuShortcut
                    && controller.statusOptionsMenu("font") == nil && controller.statusOptionsMenu("bookmarks") == nil,
                "DS20 the commands the status row used to list share catalog titles and fixed menu shortcuts in the menu bar"
            )
            let priorSettings = sessionDelegate.settings.value
            var shortcutSettings = priorSettings
            shortcutSettings.setShortcut("k", for: "bookmarkNext")
            try sessionDelegate.settings.save(shortcutSettings)
            let next = try requireValue(barItem("bookmarkNext"), "fixture: Find > Bookmarks > Next Bookmark")
            check(
                next.title == EditorCommand.bookmarkNext.title && next.keyEquivalent == "k",
                "DS20 the menu-bar command shows the user's current shortcut")
            try sessionDelegate.settings.save(priorSettings)
            let before = doc.editor.revision, generation = doc.editor.selectionGeneration
            rejects("F281 the shared dispatcher rejects an unknown command") {
                try controller.perform(command: "noSuchCommand")
            }
            check(
                doc.editor.text == "safe" && doc.editor.revision == before
                    && doc.editor.selectionGeneration == generation, "F281 refused dispatch never changes editor state")
            controller.hostWindow?.makeFirstResponder(doc.editor)
            controller.command(item(#selector(EditorWindowController.command(_:)), "noSuchCommand"))
            check(
                controller.status.stringValue == EditorCommandFailure.unsupported.localizedDescription
                    && doc.editor.revision == before,
                "F281 an unknown UI command reports visible words without an alert or edit")
            check(
                !doc.validateUserInterfaceItem(item(#selector(TextDocument.checkExternalChanges(_:)))),
                "F18 Check for External Changes is disabled for an untitled document")
            let unavailable = item(#selector(EditorWindowController.command(_:)), "noSuchCommand")
            check(
                !controller.validateMenuItem(unavailable),
                "DS21 an unknown routed command is disabled before invocation")
            let duplicate = item(#selector(EditorWindowController.command(_:)), "duplicateLine")
            doc.editor.readOnly = true
            check(
                !controller.validateMenuItem(duplicate),
                "DS21 a text-changing catalog command is disabled for a read-only document")
            check(
                controller.validateMenuItem(item(#selector(EditorWindowController.command(_:)), "charLeft"))
                    && controller.validateMenuItem(item(#selector(EditorWindowController.command(_:)), "toggleEOL")),
                "DS21 navigation and view toggles remain enabled in a read-only document")
            doc.editor.readOnly = false
            let endings = item(#selector(EditorWindowController.command(_:)), "toggleEOL")
            try controller.perform(command: "toggleEOL")
            check(
                controller.validateMenuItem(endings) && endings.state == .on,
                "DS22 a catalog toggle validates with its actual checked state")
            try controller.perform(command: "toggleEOL")
            controller.clone(nil)
            let clone = try requireValue(controller.secondary, "fixture: catalog toggle clone")
            _ = controller.hostWindow?.makeFirstResponder(clone)
            // V4: Show Line Endings is one stored choice, so its checkmark is the same in both panes;
            // Overtype stays a choice of the view that has the keyboard.
            try controller.perform(command: "toggleEOL")
            check(
                controller.validateMenuItem(endings) && endings.state == .on && clone.lineEndingsVisible
                    && doc.editor.lineEndingsVisible,
                "DS22 a stored view choice made with the clone focused checks its item and reaches both panes")
            let overtype = item(#selector(EditorWindowController.command(_:)), "toggleOvertype")
            clone.executeCommand(TTEditorCommandIdentifier(rawValue: "toggleOvertype"))
            check(
                controller.validateMenuItem(overtype) && overtype.state == .on,
                "DS22 catalog toggle checkmarks follow the focused clone's own view state")
            _ = controller.hostWindow?.makeFirstResponder(doc.editor)
            check(
                controller.validateMenuItem(endings) && endings.state == .on
                    && controller.validateMenuItem(overtype) && overtype.state == .off,
                "DS22 returning to the source pane restores that view's toggle checkmark and keeps the stored choice")
            try controller.perform(command: "toggleEOL")
            check(
                controller.validateMenuItem(endings) && endings.state == .off && !clone.lineEndingsVisible
                    && !doc.editor.lineEndingsVisible,
                "DS22 turning the stored view choice off clears its checkmark and both panes")
            controller.closeSplit(nil)
            doc.close()
        }

        section("audit24 settings invalid drafts and unexpected termination", #line) {
            let settings = SettingsController(url: root.appendingPathComponent("audit24-settings.json"))
            let original = settings.value
            var aborted = false
            let abortAction: @MainActor @Sendable () -> Void = {
                guard let window = presentedFormWindow else { return }
                aborted = true
                window.performClose(nil)
            }
            let abort = Timer(timeInterval: 0.02, repeats: true) { _ in
                precondition(Thread.isMainThread)
                MainActor.assumeIsolated { abortAction() }
            }
            RunLoop.main.add(abort, forMode: .modalPanel)
            settings.showSettings(nil)
            waitForModelessForms()
            abort.invalidate()
            check(
                aborted && settings.value == original && !FileManager.default.fileExists(atPath: settings.url.path),
                "F16 closing modeless Settings never saves defaults or creates its file")
            var stage = 0, keptDraft = false
            let deadline = Date().addingTimeInterval(10)
            let retryAction: @MainActor @Sendable () -> Void = {
                guard let content = presentedFormWindow?.contentView else { return }
                let views = descendants(content)
                if Date() > deadline {
                    NSApp.abortModal()
                    return
                }
                guard
                    let field = views.compactMap({ $0 as? NSTextField }).first(where: {
                        $0.identifier?.rawValue == "settings.width"
                    }), let action = field.action
                else {
                    views.compactMap { $0 as? NSButton }.first?.performClick(nil)
                    return
                }
                if stage == 0 {
                    field.stringValue = "invalid width"
                    stage = 1
                    _ = NSApp.sendAction(action, to: field.target, from: field)
                } else if stage == 1 {
                    keptDraft =
                        field.stringValue == "invalid width"
                        && views.compactMap({ $0 as? NSTextField }).contains(where: {
                            !$0.isEditable && $0.stringValue.contains("Tab width must")
                                && $0.stringValue.contains("32")
                        })
                    field.stringValue = "8 "
                    stage = 2
                    _ = NSApp.sendAction(action, to: field.target, from: field)
                    views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings.close" }?
                        .performClick(nil)
                }
            }
            let retry = Timer(timeInterval: 0.02, repeats: true) { _ in
                MainActor.assumeIsolated { retryAction() }
            }
            RunLoop.main.add(retry, forMode: .modalPanel)
            settings.showSettings(nil)
            waitForModelessForms()
            retry.invalidate()
            check(stage == 2 && keptDraft, "F214 Settings preserves invalid input and identifies its tab-width field")
            check(
                settings.value.tabWidth == 8,
                "F214 corrected Settings input saves after retry, accepting surrounding whitespace")
        }

        // F295
        section("the automation context menu is reachable", #line) {
            let (document, _, window) = try tab("p21-context")
            let content = try requireValue(
                descendants(document.editor).first { String(describing: type(of: $0)) == "TTContentView" },
                "fixture: the engine's text view")
            let click = try requireValue(
                NSEvent.mouseEvent(
                    with: .rightMouseDown, location: NSPoint(x: 300, y: 300), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0),
                "fixture: a right-click")
            let shown = try requireValue(content.menu(for: click), "a right-click in the text shows a menu")
            let manage = shown.items.first { $0.title == "Manage Automations…" }
            check(
                Array(shown.items.map(\.title).prefix(10)) == [
                    "Undo", "Redo", "", "Cut", "Copy", "Paste", "Paste Through", "Delete", "", "Select All"
                ] && manage?.target === sessionDelegate.automations && manage?.action != nil
                    && manage?.isEnabled == true,
                "a right-click in a document shows the edit commands followed by the automation items")
            let own = sessionDelegate.automations.contextMenu().items
            check(
                shown.items.count == 12 + own.count
                    && shown.items[10].title == Strings.text("source.direction.title", "Source Display Direction")
                    && shown.items[10].submenu?.numberOfItems == 3 && shown.items[11].isSeparatorItem
                    && shown.items.suffix(own.count).map(\.title) == own.map(\.title)
                    && shown.items.suffix(own.count).map { $0.representedObject as? String }
                        == own.map { $0.representedObject as? String },
                "the items added are the automation context menu's own, with their stable identifiers")
            document.close()
        }

        // F297, F298
        section("closing a tab shows the adjacent or the previous tab", #line) {
            let (a, controlA, winA) = try tab("p21-A")
            let (b, _, winB) = try tab("p21-B")
            let (c, _, winC) = try tab("p21-C")
            let (d, controlD, winD) = try tab("p21-D")
            check(
                [winA, winB, winC, winD].allSatisfy { !$0.collectionBehavior.contains(.fullScreenNone) },
                "the shared workspace supports native full screen")
            check(
                d.presentation!.isActiveTab && [a, b, c].allSatisfy { !$0.presentation!.isActiveTab } && winA === winD,
                "fixture: the last of four tabs is showing")
            winD.setFrame(NSRect(x: 160, y: 140, width: 900, height: 640), display: true)
            let frame = winD.frame
            // B first, while C is still open between it and D: only the return-to target, not
            // adjacency, brings D back (B's neighbour is C).
            try closeButton(for: b, in: controlD).performClick(nil)
            check(
                (d.presentation?.isActiveTab == true) && !isOpen(b) && isOpen(c) && isOpen(d)
                    && (c.presentation?.isActiveTab != true) && (a.presentation?.isActiveTab != true),
                "closing a background tab that is not next to the active one returns to the active tab, not its neighbour"
            )
            if !NSScreen.screens.isEmpty {
                check(winD.frame == frame, "closing a background tab leaves the window's frame as it was")
            }
            try closeButton(for: c, in: controlD).performClick(nil)
            check(
                (d.presentation?.isActiveTab == true) && !isOpen(c) && isOpen(d)
                    && (a.presentation?.isActiveTab != true),
                "closing a clean background tab from its close button returns to the tab that was active")
            let (e, controlE, winE) = try tab("p21-E")
            let (f, _, _) = try tab("p21-F")
            try require((f.presentation?.isActiveTab == true), "fixture: the new last tab is showing")
            f.close()
            check(
                (e.presentation?.isActiveTab == true) && (a.presentation?.isActiveTab != true)
                    && (d.presentation?.isActiveTab != true),
                "closing the active last tab shows the previous tab, not the first")
            d.showWindows()
            let middleFrame = winD.frame
            d.close()
            check(
                (e.presentation?.isActiveTab == true) && (a.presentation?.isActiveTab != true),
                "closing an active middle tab shows the next tab")
            if !NSScreen.screens.isEmpty {
                check(winE.frame == middleFrame, "the tab shown after a close takes the closed tab's frame")
            }
            // A background tab with unsaved changes is brought forward for its review. Each time
            // the tab that was active is not the closed tab's neighbour, so the two can be told apart.
            let leftArrow = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123),
                "fixture: a Left Arrow key event")
            @MainActor func cancelledClose(
                _ document: TextDocument, _ window: NSWindow, from control: EditorWindowController,
                keyDuringReview: Bool = false
            ) throws {
                document.updateChangeCount(.changeDone)
                try closeButton(for: document, in: control).performClick(nil)
                check(
                    window.isVisible && document.presentation?.isActiveTab == true && !control.isActiveTab
                        && isOpen(document),
                    "closing a background tab with unsaved changes shows that tab and keeps its document open")
                spinUntil("the unsaved-changes review to attach to the tab now showing") { window.attachedSheet != nil }
                let sheet = window.attachedSheet
                check(sheet != nil, "the unsaved-changes review is presented on the tab that is now showing")
                if keyDuringReview { window.sendEvent(leftArrow) }
                if let sheet {
                    let cancel = (sheet.contentView.map { descendants($0) } ?? []).compactMap { $0 as? NSButton }
                        .first { $0.title == "Cancel" }
                    if let cancel { cancel.performClick(nil) } else { window.endSheet(sheet, returnCode: .cancel) }
                    spinUntil("the cancelled review to leave") { window.attachedSheet == nil }
                }
                check(isOpen(document) && window.isVisible, "cancelling the review keeps the tab open and showing")
                document.updateChangeCount(.changeCleared)
            }
            // The cancelled close must not decide where a later close goes: after a tab switch.
            let (g, controlG, winG) = try tab("p21-G")
            try cancelledClose(a, winA, from: controlG)
            e.showWindows()
            a.showWindows()
            a.close()
            check(
                (e.presentation?.isActiveTab == true) && (g.presentation?.isActiveTab != true),
                "after a cancelled close and a tab switch, closing the tab shows its neighbour again")
            // And after the person has gone on working in the tab without switching.
            let (h, controlH, winH) = try tab("p21-H")
            try cancelledClose(e, winE, from: controlH)
            winE.sendEvent(leftArrow)
            e.close()
            check(
                (g.presentation?.isActiveTab == true) && (h.presentation?.isActiveTab != true),
                "after a cancelled close and a key typed in the tab, closing the tab shows its neighbour again")
            // Closed straight after the cancel, it still returns to the tab that was active; a key
            // pressed while the review was up is not work in the tab.
            let (i, controlI, winI) = try tab("p21-I")
            try cancelledClose(g, winG, from: controlI, keyDuringReview: true)
            g.close()
            check(
                (i.presentation?.isActiveTab == true) && (h.presentation?.isActiveTab != true),
                "closed straight after a cancelled review, the tab returns to the tab that was active")
            // Quit: nothing is shown or laid out while the documents close.
            h.showWindows()
            let controllers = [controlH, controlI]
            let before = controllers.map(\.statusRefreshCount)
            let quitObservation = WindowQuitObservation()
            let observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil
            ) { note in
                precondition(Thread.isMainThread)
                let isClosingWindow = note.object as AnyObject? === winH || note.object as AnyObject? === winI
                MainActor.assumeIsolated {
                    if isClosingWindow { quitObservation.shown += 1 }
                }
            }
            sessionDelegate.closeAllForTermination()
            NotificationCenter.default.removeObserver(observer)
            check(
                controllers.map(\.statusRefreshCount) == before && quitObservation.shown == 0
                    && (h.presentation?.isActiveTab != true)
                    && (i.presentation?.isActiveTab != true) && NSDocumentController.shared.documents.isEmpty,
                "closing every document for quit shows and refreshes no remaining tab")
            withExtendedLifetime((controlA, controlE, h, i)) {}
        }
        section("a cancelled quit leaves the windows alone", #line) {
            let (document, _, window) = try tab("p21-quit-cancel")
            let (other, _, otherWindow) = try tab("p21-quit-cancel-2")
            document.updateChangeCount(.changeDone)
            let quitting = AppDelegate()
            var replies: [Bool] = []
            quitting.replyToTerminate = { replies.append($0) }
            quitting.reviewed(NSDocumentController.shared, didReviewAll: false, contextInfo: nil)
            check(
                replies == [false] && other.presentation!.isActiveTab && !document.presentation!.isActiveTab
                    && window === otherWindow
                    && NSDocumentController.shared.documents.count == 2,
                "a cancelled quit review closes nothing and leaves the showing tab on screen")
            document.updateChangeCount(.changeCleared)
            document.close()
            other.close()
        }

        // G391, G400
        section("Find in Folder results open from the keyboard", #line) {
            let suite = "TextTankFolderKeyboardChecks-" + UUID().uuidString
            let defaults = try requireValue(UserDefaults(suiteName: suite), "fixture: isolated defaults suite")
            defer { defaults.removePersistentDomain(forName: suite) }
            let area = root.appendingPathComponent("package-21-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
            let listed = area.appendingPathComponent("listed.txt")
            try Data("a pin here\n".utf8).write(to: listed)
            let document = TextDocument()
            document.fileURL = listed
            try document.read(from: Data("a pin here\n".utf8), ofType: "Plain Text")
            NSDocumentController.shared.addDocument(document)
            document.makeWindowControllers()
            let folder = FolderSearchController(defaults: defaults)
            folder.workspaceRoots = { [area] }
            folder.scope.selectItem(at: 1)
            folder.mode.selectItem(at: 0)
            folder.filterField.stringValue = "*.txt"
            folder.queryField.stringValue = "pin"
            let start = try requireValue(folder.queryField.action, "fixture: the query field's action")
            _ = NSApp.sendAction(start, to: folder.queryField.target, from: folder.queryField)
            spinUntil("the folder search to finish") { !folder.isSearching }
            try require(folder.numberOfRows(in: folder.table) == 1, "fixture: one result listed")
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            folder.table.selectRowIndexes([0], byExtendingSelection: false)
            let statusBefore = folder.status.stringValue
            check(
                folder.table.clickedRow == -1
                    && NSApp.sendAction(NSSelectorFromString("openResult:"), to: folder, from: folder.table),
                "fixture: a double-click away from the rows dispatched")
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            check(
                document.editor.selectionCaret == 0 && folder.status.stringValue == statusBefore,
                "a double-click away from the rows opens nothing, even with a row selected")
            let returnKey = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
                "fixture: a Return key event")
            folder.table.keyDown(with: returnKey)
            spinUntil("the result to open") {
                document.editor.selectedText == "pin" || folder.status.stringValue != statusBefore
            }
            if !check(
                document.editor.selectedText == "pin" && document.editor.selectionStart == 2,
                "Return on a selected result opens its document at the match")
            {
                print("NOTE folder status: \(folder.status.stringValue)")
            }
            // Closing saves the settings, which shows that Escape went through the close path.
            func savedSettings() -> String? {
                (try? Data(contentsOf: AppStorage.url(.folderSearch))).flatMap { String(data: $0, encoding: .utf8) }
            }
            let panel = try requireValue(folder.window, "fixture: the Find in Folder panel")
            folder.queryField.stringValue = "escape-marker-one"
            _ = NSApp.sendAction(start, to: folder.queryField.target, from: folder.queryField)
            try require(folder.isSearching, "fixture: a folder search is running before Escape")
            panel.cancelOperation(nil)
            check(
                folder.isSearching, "Escape does not close Find in Folder, and so does not stop it, while it is working"
            )
            spinUntil("the search Escape left alone to finish") { !folder.isSearching }
            folder.queryField.stringValue = "escape-marker-two"
            panel.cancelOperation(nil)
            check(savedSettings()?.contains("escape-marker-two") == true, "Escape closes the idle Find in Folder panel")
            // A chooser shown as a sheet, as the Command Palette is, has no close button.
            let host = NSWindow(
                contentRect: NSRect(x: 200, y: 200, width: 700, height: 500), styleMask: [.titled, .closable],
                backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.makeKeyAndOrderFront(nil)
            defer { host.close() }
            let chooser = ChoicePanel(
                title: "Escape fixture", identifier: "escape.fixture", action: "Choose", filterLabel: "Filter")
            chooser.rows = { [] }
            var chooserClosed = false
            chooser.onClose = { chooserClosed = true }
            chooser.show(parent: host)
            try require(host.attachedSheet === chooser.form.window, "fixture: the chooser is the document's sheet")
            chooser.form.window.cancelOperation(nil)
            check(
                host.attachedSheet == nil && chooserClosed && !chooser.form.window.isVisible,
                "Escape closes a chooser shown as a sheet and tells its owner")
            document.close()
        }

        // F310
        section("window frames are remembered", #line) {
            check(
                sessionDelegate.applicationSupportsSecureRestorableState(app),
                "the application opts in to secure restorable state")
            check(WindowFrames.defaults == nil, "a check run keeps no window frames unless it supplies defaults")
            let suite = "TextTankWindowFrameChecks-" + UUID().uuidString
            let defaults = try requireValue(UserDefaults(suiteName: suite), "fixture: isolated defaults suite")
            WindowFrames.defaults = defaults
            defer {
                WindowFrames.defaults = nil
                defaults.removePersistentDomain(forName: suite)
            }
            guard !NSScreen.screens.isEmpty else {
                print("SKIP window frames: no screen in native test process")
                return
            }
            let priorEffects = RuntimeEnvironment.dependencies
            var effects = RuntimeEnvironment.current
            effects.windowAnimation = nil
            RuntimeEnvironment.dependencies = effects
            defer { RuntimeEnvironment.dependencies = priorEffects }
            let priorServices = EditorServices.current
            let frameComposition = AppDelegate()
            frameComposition.installEditorServices()
            defer { EditorServices.current = priorServices }
            let key = WindowFrames.defaultsKey("TextTank.Document")
            let (first, _, firstWindow) = try tab("p21-frame-1")
            check(
                firstWindow.animationBehavior == .none,
                "document windows disable transition animation without a test-only override")
            // A restored title bar must fit a connected screen. The former fixed rectangle
            // reached y=770, outside the 768-point CI screen, and was correctly rejected.
            let screen = NSScreen.screens[0].visibleFrame
            let placed = NSRect(
                x: screen.minX + 20, y: screen.minY + 20,
                width: min(880, screen.width - 40), height: min(610, screen.height - 40))
            check(WindowFrames.isUsable(placed), "fixture: the saved frame fits the connected screen")
            firstWindow.setFrame(placed, display: true)
            let left = firstWindow.frame
            check(
                defaults.string(forKey: key) == WindowFrames.description(of: firstWindow),
                "moving or resizing the showing document window saves its frame")
            first.close()
            let (second, _, secondWindow) = try tab("p21-frame-2")
            check(
                secondWindow.frame == left, "the first document window of a later launch opens where the last was left")
            let moved = NSRect(
                x: screen.minX + 30, y: screen.minY + 30,
                width: min(940, screen.width - 60), height: min(660, screen.height - 60))
            secondWindow.setFrame(moved, display: true)
            let shared = secondWindow.frame
            defaults.set(WindowFrames.description(of: firstWindow), forKey: key)
            let (third, _, thirdWindow) = try tab("p21-frame-3")
            check(
                secondWindow.animationBehavior == .none && thirdWindow.animationBehavior == .none,
                "opening and switching document tabs keeps both native windows unanimated")
            check(
                thirdWindow.isVisible && thirdWindow.frame == shared,
                "a further tab takes the showing tab's frame, not the saved one")
            check(
                defaults.string(forKey: key) == WindowFrames.description(of: thirdWindow),
                "the frame saved is the one the showing tab has")
            second.close()
            third.close()
            // A tool window restores the frame saved under its own name.
            let searchSuite = "TextTankWindowFrameSearch-" + UUID().uuidString
            let searchDefaults = try requireValue(UserDefaults(suiteName: searchSuite), "fixture: search defaults")
            defer { searchDefaults.removePersistentDomain(forName: searchSuite) }
            let sample = try requireValue(SearchController(defaults: searchDefaults).window, "fixture: Find window")
            sample.setFrame(NSRect(x: 240, y: 200, width: 800, height: 480), display: false)
            defaults.set(
                WindowFrames.description(of: sample), forKey: WindowFrames.defaultsKey("TextTank.FindAndReplace"))
            let reopened = SearchController(defaults: searchDefaults)
            check(
                reopened.window?.frame == sample.frame && reopened.shouldCascadeWindows == false,
                "the Find window opens at its saved frame and is not offset from it")
            check(
                !WindowFrames.isUsable(NSRect(x: -5000, y: -5000, width: 800, height: 600))
                    && !WindowFrames.isUsable(NSRect(x: 100, y: 100, width: 10, height: 10))
                    && !WindowFrames.isUsable(NSRectFromString("not a frame")),
                "a saved frame that is off every screen, tiny or unreadable is not applied")
            check(
                defaults.string(forKey: WindowFrames.defaultsKey("TextTank.FindInFolder")) == nil
                    && FolderSearchController(defaults: searchDefaults).shouldCascadeWindows,
                "a tool window without a saved frame opens as before")
            // A tool window that has never been placed opens over the document window.
            let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
            let host = NSRect(x: 200, y: 100, width: 1000, height: 700)
            check(
                WindowFrames.centredOrigin(for: NSSize(width: 600, height: 400), over: host, within: visible)
                    == NSPoint(x: 400, y: 250),
                "an unplaced tool window is centred over the document window")
            check(
                WindowFrames.centredOrigin(
                    for: NSSize(width: 600, height: 400), over: NSRect(x: 1200, y: 700, width: 400, height: 300),
                    within: visible) == NSPoint(x: 840, y: 500)
                    && WindowFrames.centredOrigin(for: NSSize(width: 600, height: 1000), over: host, within: visible).y
                        == -100,
                "centring keeps the tool window on screen, and its title bar when it is taller than the screen")
            let unplaced = try requireValue(
                FolderSearchController(defaults: searchDefaults).window as? ToolPanel, "fixture: unplaced tool window")
            check(
                unplaced.awaitsFirstPlacement && (reopened.window as? ToolPanel)?.awaitsFirstPlacement == false,
                "only a tool window without a saved frame waits to be placed")
            unplaced.orderFront(nil)
            let placedOnce = unplaced.frame
            unplaced.orderOut(nil)
            // Sideways only: on showing a window AppKit keeps it between the top and bottom of the screen.
            let movedTo = NSPoint(x: placedOnce.minX + 40, y: placedOnce.minY)
            unplaced.setFrameOrigin(movedTo)
            unplaced.orderFront(nil)
            check(
                !unplaced.awaitsFirstPlacement && unplaced.frame.origin == movedTo,
                "a tool window is placed once; showing it again keeps where it was moved to")
            unplaced.close()
        }

        // G402, G403
        section("About panel and bundle metadata", #line) {
            let plistURL = TestPaths.repoRoot.appendingPathComponent("Resources/Info.plist")
            let info = try requireValue(
                NSDictionary(contentsOf: plistURL) as? [String: Any], "fixture: Resources/Info.plist is readable")
            let version = try requireValue(info["CFBundleShortVersionString"] as? String, "fixture: bundle version")
            let creditsURL = TestPaths.repoRoot.appendingPathComponent("Resources/Credits.rtf")
            let options = AppDelegate.aboutOptions(info: info, credits: creditsURL)
            check(
                options[.applicationVersion] as? String == version + " — INCOMPLETE PREVIEW"
                    && options[.applicationName] == nil && options[.version] == nil,
                "the About panel takes its name, version and build from the bundle and adds only the preview notice")
            check(
                AppDelegate.aboutOptions(info: ["CFBundleShortVersionString": "9.8.7"], credits: nil)[
                    .applicationVersion] as? String == "9.8.7 — INCOMPLETE PREVIEW",
                "a version bump in Info.plist reaches the About panel")
            let credits = (options[.credits] as? NSAttributedString)?.string ?? ""
            check(
                ["GPL-3.0-or-later", "Scintilla", "Lexilla", "Boost"].allSatisfy(credits.contains)
                    && ["TextTank-License.txt", "scintilla-License.txt", "lexilla-License.txt", "boost-License.txt"]
                        .allSatisfy {
                            credits.contains($0)
                                && FileManager.default.fileExists(
                                    atPath: TestPaths.repoRoot.appendingPathComponent("Resources/" + $0).path)
                        },
                "the bundled credits name all four licences and the files that hold them")
            // Every listed content type is a writable type, and all but one are named "Plain Text":
            // the Save panel's File Format pop-up would offer seven entries, three of which add an
            // extension (.txt, .xml, .json) to the name. The document keeps its own type instead.
            check(
                !TextDocument().shouldRunSavePanelWithAccessoryView,
                "the Save panel has no File Format pop-up, so saving never switches the type or adds its extension")
            check(
                AppDelegate.aboutOptions(info: nil, credits: nil).isEmpty,
                "without bundle information the About panel falls back to its standard contents")
            check(
                [
                    "CFBundleDevelopmentRegion", "CFBundleInfoDictionaryVersion", "NSHumanReadableCopyright",
                    "LSApplicationCategoryType", "CFBundleDisplayName"
                ].allSatisfy { (info[$0] as? String)?.isEmpty == false },
                "Info.plist carries the standard bundle keys")
            let types = try requireValue(info["CFBundleDocumentTypes"] as? [[String: Any]], "fixture: document types")
            check(
                types.allSatisfy {
                    ($0["NSDocumentClass"] as? String).flatMap(NSClassFromString) === TextDocument.self
                }, "every document type's class name resolves to TextDocument whatever the module is called")
            func contentTypes(_ type: [String: Any]) -> [String] { type["LSItemContentTypes"] as? [String] ?? [] }
            let anyFile = types.filter { contentTypes($0).contains("public.data") }
            check(
                anyFile.count == 1 && contentTypes(anyFile[0]) == ["public.data"]
                    && anyFile[0]["LSHandlerRank"] as? String == "None"
                    && anyFile[0]["CFBundleTypeRole"] as? String == "Editor",
                "any file can still be opened and saved, but TextTank is not offered as a handler for every file")
            let textType = types.first { contentTypes($0).contains("public.plain-text") }
            check(
                textType?["CFBundleTypeRole"] as? String == "Editor"
                    && textType?["LSHandlerRank"] as? String == "Alternate"
                    && Set(contentTypes(textType ?? [:])).isSuperset(of: [
                        "public.text", "public.plain-text", "public.source-code", "public.script", "public.xml",
                        "public.json"
                    ]), "text, source, script, XML and JSON files are claimed as an alternate editor")
            let exported = (info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []).first {
                $0["UTTypeIdentifier"] as? String == "app.texttank.session"
            }
            let tags = exported?["UTTypeTagSpecification"] as? [String: Any]
            check(
                (tags?["public.filename-extension"] as? [String]) == [WorkspaceStore.sessionFileExtension]
                    && (exported?["UTTypeConformsTo"] as? [String]) == ["public.json"]
                    && types.contains { contentTypes($0) == ["app.texttank.session"] },
                "the session snapshot type is exported with its extension and has its own document type")
            check(
                TextDocument.plainTextType == "public.plain-text"
                    && contentTypes(textType ?? [:]).contains(TextDocument.plainTextType),
                "the type name used in code is one the bundle declares")
            // Files with no extension or an unknown one stay openable: their type conforms to a
            // declared editor type, and they read as text.
            let area = root.appendingPathComponent("package-21", isDirectory: true)
            try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
            let declared = types.filter { $0["CFBundleTypeRole"] as? String == "Editor" }.flatMap(contentTypes)
                .compactMap { UTType($0) }
            for (name, bytes) in [
                ("Makefile", Data("all:\n\techo hi\n".utf8)), (".env", Data("KEY=value\n".utf8)),
                ("server.log", Data("line one\nline two\n".utf8)), ("app.conf", Data("[section]\n".utf8)),
                ("utf16.txt", try FileCodec.encode("héllo\n", format: FileFormat(encoding: .utf16LE, bom: true)))
            ] {
                let url = area.appendingPathComponent(name)
                try bytes.write(to: url)
                let typeName = try NSDocumentController.shared.typeForContents(of: url)
                let type = try requireValue(UTType(typeName), "fixture: \(name) has a uniform type")
                check(
                    declared.contains { type.conforms(to: $0) },
                    "\(name) (\(typeName)) conforms to a document type TextTank declares as editable")
                let document = try TextDocument(contentsOf: url, ofType: typeName)
                check(
                    try FileCodec.encode(document.editor.text, format: document.format) == bytes,
                    "\(name) opens as text and encodes back to the same bytes")
                document.close()
            }
        }

        // Apple design review of 15 November 2026, actions N2 and N4 to N8.
        section("design review: one Find, grouped menus, safe defaults, kept document choices", #line) {
            let (document, controller, _) = try tab("n-fixes")
            let (plain, _, _) = try tab("n-fixes-default")
            defer {
                document.close()
                plain.close()
            }
            // The red close button quits the app; closing one tab stays with performClose.
            let red = controller.hostWindow?.standardWindowButton(.closeButton)
            check(
                red?.target === controller.hostWindow
                    && red?.action.map { NSStringFromSelector($0) } == "closeButtonPressed:"
                    && red?.toolTip?.hasPrefix("Quit TextTank") == true,
                "the window's red close button is routed to Quit, not to closing one tab")
            let (spare, _, spareWindow) = try tab("n-fixes-spare")
            spareWindow.performClose(nil)
            check(
                !isOpen(spare) && isOpen(document) && isOpen(plain),
                "File > Close still closes only the current tab and leaves the others open")
            controller.findField.stringValue = "alpha"
            controller.replaceField.stringValue = "changed"
            document.editor.text = "alpha beta"
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            let caretRevision = document.editor.revision
            let barButtons = descendants(try requireValue(controller.findBar, "fixture: find bar")).compactMap {
                $0 as? NSButton
            }
            let replaceMatchButton = try requireValue(
                barButtons.first { $0.title == "Replace" }, "fixture: Replace button")
            let nextMatchButton = try requireValue(
                descendants(try requireValue(controller.findBar, "fixture: Find bar"))
                    .compactMap { $0 as? NSSegmentedControl }.first {
                        $0.segmentCount == 2 && $0.label(forSegment: 1) == "Next"
                    },
                "fixture: Previous and Next segmented control")
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            check(
                !replaceMatchButton.isEnabled && nextMatchButton.isEnabled,
                "DS21 caret disables Replace Selection while Find Next remains available")
            try controller.replaceSelectionFromBar()
            check(
                document.editor.text == "alpha beta" && document.editor.revision == caretRevision,
                "F17 Replace Selection with only a caret never inserts text")
            _ = document.editor.setSelectionAnchor(6, caret: 10)
            try controller.replaceSelectionFromBar()
            spinUntil("a nonmatching selected replacement to finish") { !controller.inlineSearchPending }
            check(
                document.editor.text == "alpha beta" && document.editor.revision == caretRevision,
                "F17 Replace Selection refuses selected text that is not the query")
            _ = document.editor.setSelectionRanges([
                TTSelectionRange(anchor: 0, caret: 5), TTSelectionRange(anchor: 6, caret: 10)
            ])
            try controller.replaceSelectionFromBar()
            check(
                document.editor.text == "alpha beta" && document.editor.revision == caretRevision
                    && document.editor.selectionCount == 2,
                "F17 Replace Selection refuses multiple selections before any edit")
            _ = document.editor.setSelectionAnchor(5, caret: 0)
            spinUntil("the single selection to enable Replace") { replaceMatchButton.isEnabled }
            document.editor.readOnly = true
            spinUntil("read-only metadata to disable Replace") { !replaceMatchButton.isEnabled }
            check(nextMatchButton.isEnabled, "DS21 read-only keeps Find Next available")
            document.editor.readOnly = false
            spinUntil("writable metadata to re-enable Replace") { replaceMatchButton.isEnabled }
            controller.findField.stringValue = ""
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            check(
                !replaceMatchButton.isEnabled && !nextMatchButton.isEnabled,
                "DS21 an empty query disables both inline buttons")
            controller.findField.stringValue = String(repeating: "q", count: 65_537)
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            check(
                !replaceMatchButton.isEnabled && !nextMatchButton.isEnabled,
                "DS21 a known oversized query disables both inline buttons")
            controller.findField.stringValue = "alpha"
            controller.replaceField.stringValue = String(repeating: "x", count: 1_048_577)
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.replaceField))
            check(
                !replaceMatchButton.isEnabled && nextMatchButton.isEnabled,
                "DS21 an oversized replacement disables Replace without blocking Find")
            controller.replaceField.stringValue = "changed"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.replaceField))
            check(
                replaceMatchButton.isEnabled && nextMatchButton.isEnabled,
                "DS21 valid query, replacement and writable selection enable both buttons")
            document.editor.resetUndoHistory()
            try controller.replaceSelectionFromBar()
            check(
                !replaceMatchButton.isEnabled && !nextMatchButton.isEnabled,
                "DS21 pending inline work disables both buttons until completion")
            spinUntil("a selected-match replacement to finish") { !controller.inlineSearchPending }

            check(
                document.editor.text == "changed beta" && document.editor.selectionAnchor == 7
                    && document.editor.selectionCaret == 0,
                "F17 strict replacement carries the reversed selection through the replacement")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                document.editor.text == "alpha beta" && document.editor.selectionAnchor == 5
                    && document.editor.selectionCaret == 0,
                "one Undo restores the inline replacement and its reversed selection")
            document.editor.text = "aaa"
            controller.findField.stringValue = "aa"
            controller.replaceField.stringValue = "X"
            _ = document.editor.setSelectionAnchor(1, caret: 1)
            controller.findFromMenu(backwards: false)
            spinUntil("inline overlapping navigation to finish") { !controller.inlineSearchPending }
            check(
                document.editor.selectionStart == 1 && document.editor.selectionEnd == 3,
                "inline navigation selects the overlapping literal from an interior caret")
            try controller.replaceSelectionFromBar()
            spinUntil("inline overlapping strict replacement to finish") { !controller.inlineSearchPending }
            check(document.editor.text == "aX", "inline strict replacement accepts the overlapping selected match")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                document.editor.text == "aaa" && document.editor.selectionStart == 1
                    && document.editor.selectionEnd == 3,
                "one Undo restores the inline overlapping match")
            controller.findField.stringValue = ""
            // N6: the find bar is out of the way until asked for, and works from the keyboard path.
            check(!controller.findBarVisible, "the find bar is hidden until Find is chosen")
            document.editor.text = "alpha beta alpha\n"
            EditorWindowController.findPasteboardText = ""
            controller.findFromMenu(backwards: false)
            spinUntil("inline Find to finish") { !controller.inlineSearchPending }
            check(controller.findBarVisible, "Find Next with nothing to find opens the find bar")
            controller.findField.stringValue = "alpha"
            controller.findFromMenu(backwards: false)
            spinUntil("inline Find to finish") { !controller.inlineSearchPending }
            check(
                (controller.hostWindow?.firstResponder as? NSView)?.isDescendant(of: document.editor) == true,
                "DS35 menu Find Next leaves keyboard focus in the document")
            let firstMatch = document.editor.selectionStart
            check(document.editor.selectedText == "alpha", "Find Next selects a match of the find bar's text")
            controller.findFromMenu(backwards: false)
            spinUntil("inline Find to finish") { !controller.inlineSearchPending }
            check(
                document.editor.selectedText == "alpha" && document.editor.selectionStart != firstMatch,
                "Find Next again moves to the following match")
            check(
                EditorWindowController.findPasteboardText == "alpha",
                "the text searched for is shared through the find pasteboard")
            controller.showFind(nil)
            let field = controller.findField
            let fieldEditor = controller.hostWindow?.firstResponder
            check(
                controller.control(
                    field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))),
                "Return in the find field is handled as Find Next")
            spinUntil("Return Find to finish") { !controller.inlineSearchPending }
            check(
                controller.hostWindow?.firstResponder === fieldEditor && field.currentEditor() === fieldEditor,
                "DS35 Return retains the Find field editor for repeated navigation")
            let afterReturn = document.editor.selectionStart
            controller.performFind(backwards: true, focusEditor: false)
            spinUntil("backwards field Find to finish") { !controller.inlineSearchPending }
            check(
                document.editor.selectedText == "alpha" && document.editor.selectionStart != afterReturn
                    && controller.hostWindow?.firstResponder === fieldEditor,
                "DS35 backwards field navigation retains the field editor")
            // A real bar action records shared search only after the asynchronous result applies.
            sessionDelegate.noteActive(controller)
            // Passive typing may select a result. Escape restores the exact opening direction.
            let priorQuery = controller.findField.stringValue
            controller.showFind(nil)
            // Fix round 1, item 7: each option once through the control itself: a real mouse
            // click tracked by the native segmented control (or, failing that, its own keyboard
            // click on the key segment), never a call into our code. AppKit publishes no segment
            // rectangles, so the click moves along the control until the wanted segment answers;
            // a click that lands on another segment is clicked again to undo it.
            var pressedBy = ""
            @MainActor func press(_ option: FindOptionsControl.Option) -> Bool {
                let control = controller.findOptions
                controller.findBar?.layoutSubtreeIfNeeded()
                func states() -> [Bool] { FindOptionsControl.Option.allCases.map { control.isOn($0) } }
                func changed(_ before: [Bool]) -> [Int] {
                    zip(before, states()).enumerated().filter { $0.1.0 != $0.1.1 }.map(\.offset)
                }
                if let window = control.window, !control.isHiddenOrHasHiddenAncestor {
                    func click(_ x: CGFloat) {
                        let point = control.convert(NSPoint(x: x, y: control.bounds.midY), to: nil)
                        func event(_ type: NSEvent.EventType, _ number: Int) -> NSEvent? {
                            NSEvent.mouseEvent(
                                with: type, location: point, modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                context: nil, eventNumber: number, clickCount: 1,
                                pressure: type == .leftMouseDown ? 1 : 0)
                        }
                        guard let down = event(.leftMouseDown, 71), let up = event(.leftMouseUp, 72) else { return }
                        // The control tracks the mouse until the button comes up: the release is queued first.
                        NSApp.postEvent(up, atStart: false)
                        control.mouseDown(with: down)
                    }
                    for x in stride(from: CGFloat(4), to: control.bounds.width, by: 8) {
                        let before = states()
                        click(x)
                        let moved = changed(before)
                        if moved == [option.rawValue] {
                            pressedBy = "mouse"
                            return true
                        }
                        if !moved.isEmpty { click(x) }
                    }
                }
                for _ in 0..<control.segmentCount {
                    let before = states()
                    control.performClick(nil)
                    let moved = changed(before)
                    if moved == [option.rawValue] {
                        pressedBy = "keyboard"
                        return true
                    }
                    if !moved.isEmpty { control.performClick(nil) }
                    (control.cell as? NSSegmentedCell)?.makeNextSegmentKey()
                }
                return false
            }
            let windowFlags = sessionDelegate.searchController
            for option in FindOptionsControl.Option.allCases {
                @MainActor func shared() -> Bool {
                    switch option {
                    case .matchCase: return windowFlags.caseButton.state == .on
                    case .wholeWord: return windowFlags.wordButton.state == .on
                    case .regex: return windowFlags.sharedOptions(query: "", replacement: "").mode == .regularExpression
                    }
                }
                let before = controller.findOptions.isOn(option)
                check(
                    shared() == before && press(option) && controller.findOptions.isOn(option) != before
                        && shared() == !before,
                    "pressing the \(option.name) segment of the real control changes the shared option")
                check(
                    press(option) && controller.findOptions.isOn(option) == before && shared() == before,
                    "pressing the \(option.name) segment again changes it back (\(pressedBy))")
            }
            let previousWord = controller.findOptions.isOn(.wholeWord)
            controller.findOptions.toggle(.wholeWord)
            check(
                (sessionDelegate.searchController.wordButton.state == .on) == controller.findOptions.isOn(.wholeWord)
                    && controller.findOptions.isOn(.wholeWord) != previousWord,
                "a whole-word change uses the same option in the bar and Find window")
            controller.findOptions.toggle(.wholeWord)
            let priorMode = sessionDelegate.searchController.mode.indexOfSelectedItem
            if !controller.findOptions.isOn(.regex) { controller.findOptions.toggle(.regex) }
            controller.findField.stringValue = "["
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            spinUntil("inline regex error") { !controller.findCount.stringValue.isEmpty }
            check(
                controller.findOptions.isOn(.regex) && controller.findCount.stringValue != "No matches"
                    && !controller.findCount.stringValue.contains(" of ") && NSApp.modalWindow == nil,
                "a malformed bar regex reports its error in the Find bar")
            // DS-45: the field is marked and the whole message is shown, not a clipped count label.
            let malformed = try requireValue(controller.findField.toolTip, "the Find field carries the message")
            check(
                controller.findFieldIsMarked && controller.findCount.stringValue == "Expression not valid"
                    && malformed.count > 20 && controller.findField.accessibilityHelp() == malformed
                    && controller.statusText == malformed && controller.findField.stringValue == "[",
                "an invalid pattern marks the Find field and shows the full message in the status line")
            // Fix round 1, item 5: a search that fails is not remembered.
            controller.findFromMenu(backwards: false)
            spinUntil("the invalid bar Find to fail") { !controller.inlineSearchPending }
            check(
                !sessionDelegate.searchController.findHistory.queries.contains("["),
                "a bar search whose expression did not compile is not put in the history")
            controller.findField.stringValue = "[a]"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            spinUntil("the corrected regex to publish") { !controller.findCount.stringValue.isEmpty }
            check(
                !controller.findFieldIsMarked && controller.findField.accessibilityHelp() == nil,
                "correcting the expression removes the mark")
            sessionDelegate.searchController.mode.selectItem(at: priorMode)
            _ = NSApp.sendAction(
                sessionDelegate.searchController.mode.action!, to: sessionDelegate.searchController,
                from: sessionDelegate.searchController.mode)
            controller.hideFind(nil)
            _ = document.editor.setSelectionAnchor(3, caret: 1)
            controller.showFind(nil)
            controller.findField.stringValue = "alpha"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            spinUntil("inline count publication") { !controller.findCount.stringValue.isEmpty }
            check(
                document.editor.selectedText.lowercased() == "alpha" && !controller.findCount.stringValue.isEmpty,
                "live Find publishes a native selection and its count")
            check(
                NativeFixtureEnvironment.announcements.contains(controller.findCount.stringValue),
                "the live Find count is announced, not only shown (DS-36)")
            controller.hideFind(nil)
            check(
                document.editor.selectionAnchor == 3 && document.editor.selectionCaret == 1,
                "closing an uncommitted live Find restores the reversed opening selection")
            // V3, DS-35: one Find text and one replacement, live in the bar and the Find window.
            let oneFind = sessionDelegate.searchController
            let peerBar = try requireValue(plain.presentation, "fixture: another tab's find bar")
            controller.showFind(nil)
            let barEditor = try requireValue(
                controller.findField.currentEditor() as? NSTextView,
                "fixture: the Find field editor")
            barEditor.string = "alp"
            barEditor.setSelectedRange(NSRange(location: 1, length: 1))
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            check(
                oneFind.queryField.stringValue == "alp" && oneFind.sharedQuery == "alp"
                    && peerBar.findField.stringValue == "alp",
                "text typed in the find bar is in the Find and Replace window, and in other tabs' bars, as it is typed")
            check(
                barEditor.selectedRange() == NSRange(location: 1, length: 1)
                    && controller.hostWindow?.firstResponder === barEditor && barEditor.string == "alp",
                "sharing the typed text leaves the caret and selection in the find bar where they were")
            controller.replaceField.stringValue = "swap"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.replaceField))
            check(
                oneFind.replacementField.stringValue == "swap", "the replacement typed in the bar is in the window too")
            oneFind.queryField.stringValue = "beta"
            oneFind.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: oneFind.queryField))
            oneFind.replacementField.stringValue = "BETA"
            oneFind.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: oneFind.replacementField))
            check(
                controller.findField.stringValue == "beta" && controller.replaceField.stringValue == "BETA"
                    && peerBar.findField.stringValue == "beta" && !controller.inlineSearchPending
                    && !oneFind.isSearching,
                "text typed in the Find and Replace window is in the find bar as it is typed, and runs no search")
            // History: reachable from the bar by pointer (the magnifying glass) and keyboard (Down Arrow).
            for word in ["alpha", "beta"] {
                controller.findField.stringValue = word
                controller.findFromMenu(backwards: false)
                spinUntil("a remembered bar Find to finish") { !controller.inlineSearchPending }
            }
            let recentFinds = controller.findHistoryMenu(replacements: false)
            check(
                recentFinds.items.prefix(2).map(\.title) == ["beta", "alpha"]
                    && oneFind.findHistory.queries.prefix(2) == ["beta", "alpha"]
                    && (oneFind.queryField.objectValues as? [String])?.prefix(2) == ["beta", "alpha"],
                "a search made from the bar is in the history both surfaces offer, newest first")
            check(
                controller.findField.searchMenuTemplate?.items.prefix(2).map(\.title) == ["beta", "alpha"]
                    && controller.findField.searchMenuTemplate?.items.contains {
                        $0.submenu?.title == "Recent Replacements"
                    } == true,
                "the Find field's magnifying glass opens the recent searches, with the recent replacements beneath")
            var shownHistory: (menu: NSMenu, anchor: NSView)?
            let nativeHistoryPresenter = controller.presentFindHistory
            controller.presentFindHistory = { shownHistory = ($0, $1) }
            check(
                controller.control(
                    controller.findField, textView: NSTextView(),
                    doCommandBy: #selector(NSResponder.moveDown(_:)))
                    && shownHistory?.menu.items.first?.title == "beta" && shownHistory?.anchor === controller.findField,
                "Down Arrow in the Find field opens its history")
            check(
                controller.control(
                    controller.replaceField, textView: NSTextView(),
                    doCommandBy: #selector(NSResponder.moveDown(_:)))
                    && shownHistory?.menu.title == "Recent Replacements"
                    && shownHistory?.anchor === controller.replaceField,
                "Down Arrow in the Replace field opens the replacement history")
            controller.presentFindHistory = nativeHistoryPresenter
            let earlier = recentFinds.items[1]
            check(
                NSApp.sendAction(
                    try requireValue(earlier.action, "a history entry has an action"), to: earlier.target, from: earlier
                )
                    && controller.findField.stringValue == "alpha" && oneFind.queryField.stringValue == "alpha",
                "an entry chosen from the history is the Find text in the bar and in the window")
            // DS-21: Replace All is not offered once the live count has found nothing.
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            controller.findField.stringValue = "no such text here"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            spinUntil("the live count to find nothing") { controller.findCount.stringValue == "No matches" }
            check(
                !controller.replaceAllButton.isEnabled && controller.replaceAllButton.toolTip?.isEmpty == false
                    && controller.findNavigation.isEnabled,
                "the bar's Replace All is disabled, with the reason, when the live count found nothing")
            controller.findField.stringValue = "alpha"
            controller.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: controller.findField))
            check(
                controller.replaceAllButton.isEnabled && controller.replaceAllButton.toolTip == nil,
                "changing the Find text offers Replace All again at once")
            spinUntil("the live count for the new text") { !controller.findCount.stringValue.isEmpty }
            check(controller.replaceAllButton.isEnabled, "a live count with matches leaves Replace All enabled")
            controller.hideFind(nil)
            _ = document.editor.setSelectionAnchor(3, caret: 1)
            controller.findField.stringValue = priorQuery
            controller.showFind(nil)
            // Fix round 1, item 1: a recorded search could not be replayed in a large document
            // (playback is synchronous and refuses), so the bar does not record one there.
            let usualLargeLimit = sessionDelegate.searchController.largeDocumentUnits
            sessionDelegate.searchController.largeDocumentUnits = 4
            controller.findField.stringValue = "alpha"
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            sessionDelegate.macros.startRecording()
            controller.findFromMenu(backwards: false)
            spinUntil("a bar Find in a large document to finish") { !controller.inlineSearchPending }
            check(
                document.editor.selectedText.lowercased() == "alpha",
                "fixture: the bar search in the large document selected a match")
            rejects(
                "a bar search in a large document discards the recording and says why",
                message: "document this large"
            ) { _ = try sessionDelegate.macros.finishRecording() }
            sessionDelegate.searchController.largeDocumentUnits = usualLargeLimit
            _ = document.editor.setSelectionAnchor(3, caret: 1)
            controller.findField.stringValue = priorQuery
            let beforeBarRecording = document.editor.text
            let recordingAnchor = document.editor.selectionAnchor, recordingCaret = document.editor.selectionCaret
            sessionDelegate.macros.startRecording()
            controller.findFromMenu(backwards: false)
            spinUntil("recorded bar Find to finish") { !controller.inlineSearchPending }
            controller.replaceField.stringValue = "ALPHA"
            try controller.replaceSelectionFromBar()
            spinUntil("recorded bar replacement to finish") { !controller.inlineSearchPending }
            let capturedBar = try sessionDelegate.macros.finishRecording()
            check(
                capturedBar?.steps.map(\.kind) == [.search, .search, .search]
                    && capturedBar?.steps.compactMap(\.search).map(\.action) == ["next", "replaceOne", "next"],
                "the actual bar captures search steps for navigation and strict replacement")
            let replayedText = document.editor.text
            let replayedAnchor = document.editor.selectionAnchor, replayedCaret = document.editor.selectionCaret
            // Native control: the original literal primitive plus its first edit. Scintilla Undo
            // remembers the first edit's selection; the preceding pure navigation is not an edit.
            document.editor.text = beforeBarRecording
            _ = document.editor.setSelectionAnchor(recordingAnchor, caret: recordingCaret)
            document.editor.resetUndoHistory()
            var firstEditAnchor = 0, firstEditCaret = 0
            do {
                document.editor.beginUndoGroup()
                defer { document.editor.endUndoGroup() }
                try require(
                    document.editor.find("alpha", matchCase: false, backwards: false),
                    "fixture: native primitive control finds the same match")
                firstEditAnchor = document.editor.selectionAnchor
                firstEditCaret = document.editor.selectionCaret
                try require(
                    document.editor.replaceSelection("ALPHA"),
                    "fixture: native primitive control replaces its first match")
            }
            check(
                document.editor.text.utf8.elementsEqual(replayedText.utf8),
                "native primitive control reaches the same text as the captured bar flow")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                document.editor.text == beforeBarRecording && document.editor.selectionAnchor == firstEditAnchor
                    && document.editor.selectionCaret == firstEditCaret,
                "native control Undo restores the first edit selection rather than pre-navigation selection")
            document.editor.text = beforeBarRecording
            _ = document.editor.setSelectionAnchor(recordingAnchor, caret: recordingCaret)
            document.editor.resetUndoHistory()
            let priorPlayback = sessionDelegate.macros.searchPlayback
            sessionDelegate.macros.searchPlayback = { search, target in
                var options = SearchOptions()
                options.query = search.query
                options.replacement = search.replacement
                options.matchCase = search.matchCase
                try sessionDelegate.searchController.playRecorded(options: options, action: search.action, on: target)
            }
            defer { sessionDelegate.macros.searchPlayback = priorPlayback }
            try sessionDelegate.macros.play(
                try requireValue(capturedBar, "fixture: captured inline macro"), on: document.editor)
            check(
                document.editor.text.utf8.elementsEqual(replayedText.utf8)
                    && document.editor.selectionAnchor == replayedAnchor
                    && document.editor.selectionCaret == replayedCaret,
                "captured bar search steps replay the exact document bytes and final selection")
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(
                document.editor.text == beforeBarRecording && document.editor.selectionAnchor == firstEditAnchor
                    && document.editor.selectionCaret == firstEditCaret,
                "one Undo of the replay restores the same text and first-edit selection as the native control")
            let allDocument = DocumentFactory.makeUntitled(display: false)
            let allController = try requireValue(allDocument.presentation, "fixture: current-document Replace All")
            _ = allDocument.editor.loadDocumentText("x x x")
            allController.showFind(nil)
            allController.setReplaceRow(shown: true)
            allController.findField.stringValue = "x"
            allController.replaceField.stringValue = "yy"
            allController.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: allController.findField))
            allController.replaceAllButton.performClick(nil)
            spinUntil("bar Replace All to finish") { !allController.inlineSearchPending }
            check(
                allDocument.editor.text == "yy yy yy" && allController.statusText.contains("Replaced 3 matches")
                    && document.editor.text == beforeBarRecording,
                "bar Replace All counts changed matches and leaves the other open document alone")
            allDocument.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
            check(allDocument.editor.text == "x x x", "one Undo restores every inline Replace All edit")
            allDocument.close()
            controller.host.activate(controller, focus: false)
            sessionDelegate.noteActive(controller)
            // The previously accepted oversized query is explicitly refused by the bounded shared path.
            sessionDelegate.macros.startRecording()
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "charRight"))
            let beforeLimitRevision = document.editor.revision, beforeLimitAnchor = document.editor.selectionAnchor,
                beforeLimitCaret = document.editor.selectionCaret, beforeLimitText = document.editor.text
            controller.findField.stringValue = String(repeating: "q", count: 65_537)
            controller.findFromMenu(backwards: false)
            spinUntil("the bounded inline query refusal to finish") { !controller.inlineSearchPending }
            check(
                controller.status.stringValue.contains("64 Ki") && document.editor.revision == beforeLimitRevision
                    && document.editor.selectionAnchor == beforeLimitAnchor
                    && document.editor.selectionCaret == beforeLimitCaret
                    && document.editor.text.utf8.elementsEqual(beforeLimitText.utf8),
                "an oversized inline query reports the limit and preserves bytes, revision and selection")
            check(
                try sessionDelegate.macros.finishRecording()?.steps == [.command("charRight")],
                "an inline query refused by the shared limit adds no recording step")
            controller.findField.stringValue = "alpha"
            // Query changes invalidate captured requests before selection, editing or recording.
            let beforePending = document.editor.revision
            _ = document.editor.setSelectionAnchor(0, caret: 0)
            controller.findFromMenu(backwards: false)
            controller.findField.stringValue = "other"
            spinUntil("a query-stale bar Find to finish") { !controller.inlineSearchPending }
            check(
                document.editor.revision == beforePending && document.editor.selectionCaret == 0,
                "a changed Find query drops its pending selection")
            controller.findField.stringValue = "alpha"
            controller.findFromMenu(backwards: false)
            controller.hideFind(nil)
            // FIFO main-actor completion is observed by issuing and finishing a fresh request.
            controller.findFromMenu(backwards: false)
            spinUntil("a new bar Find after Escape to finish") { !controller.inlineSearchPending }
            let advanced = sessionDelegate.searchController
            let originalFindWindow = advanced.window
            let routingWindow = OffscreenFindRoutingWindow(
                contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
            advanced.window = routingWindow
            defer { advanced.window = originalFindWindow }
            EditorWindowController.findPasteboardText = "beta"
            advanced.showSearch(nil)
            check(advanced.queryField.stringValue == "beta", "the advanced Find window imports the shared Find text")
            advanced.mode.selectItem(at: 0)
            advanced.scope.selectItem(at: 0)
            sessionDelegate.noteActive(controller)
            sessionDelegate.findNextShared(nil)
            spinUntil("menu navigation through the open advanced window") { !advanced.isSearching }
            check(
                document.editor.selectedText == "beta" && !controller.inlineSearchPending
                    && controller.findField.stringValue == "beta"
                    && EditorWindowController.findPasteboardText == "beta",
                "DS35 menu navigation uses the open advanced window and shares its query back to the bar")
            advanced.queryField.stringValue = "alpha"
            sessionDelegate.findPreviousShared(nil)
            spinUntil("previous navigation through the open advanced window") { !advanced.isSearching }
            check(
                document.editor.selectedText == "alpha" && controller.findField.stringValue == "alpha",
                "DS35 Find Previous also routes to the open advanced window")
            advanced.window = originalFindWindow
            // A preceding Undo can leave this fixture at its save point. Make the
            // recovery boundary below a real write of a dirty document.
            try require(document.editor.replaceSelection("owned recovery edit"), "Find fixture accepts an edit")
            try require(document.isDocumentEdited, "Find fixture has unsaved text")
            // N4: a failed find is put into words and announced, not only beeped.
            NativeFixtureEnvironment.announcements.removeAll()
            controller.findField.stringValue = "zebra"
            controller.findFromMenu(backwards: false)
            spinUntil("inline Find to finish") { !controller.inlineSearchPending }
            // A successful recovery may publish in the same run-loop turn as the no-match result.
            // Force that ordering before observing the real status label and announcement.
            document.flushRecovery()
            let savedFindSnapshot = try TextDocument.recovery.load(id: document.recoveryID)
            check(
                document.lastRecoveryError == nil && document.currentSaveStateStatus == "Edited — recovery copy kept"
                    && savedFindSnapshot.text.utf8.elementsEqual(document.editor.text.utf8),
                "the edited Find fixture has a confirmed recovery copy containing its exact bytes")
            check(
                controller.status.stringValue == "No matches for “zebra”."
                    && controller.status.accessibilityLabel() == "No matches for “zebra”."
                    && NativeFixtureEnvironment.announcements.contains("No matches for “zebra”."),
                "a failed find says No matches in the status line and to assistive technology")
            // An intervening edit ends the first display. Its queued expiry must not dismiss
            // another display of the same words. A second presentation witnesses expiry delivery.
            let repeated = "Repeated Find feedback"
            controller.showTransientStatus(repeated, seconds: 0, announce: false)
            try require(document.editor.replaceSelection("edit"), "a real edit interrupts the first display")
            check(controller.statusText != repeated, "editing clears the first transient before the next one")
            controller.showTransientStatus(repeated, seconds: 60, announce: false)
            let peer = try requireValue(plain.presentation, "fixture: independent status presentation")
            peer.showTransientStatus("Queued expiry control", seconds: 0, announce: false)
            spinUntil("a later queued transient expiry to run") { peer.statusText == plain.currentSaveStateStatus }
            check(
                controller.status.stringValue == repeated && controller.status.accessibilityLabel() == repeated,
                "an earlier expiry cannot retire a newer display with identical text")
            check(
                controller.control(
                    field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                    && !controller.findBarVisible, "Escape in the find field closes the find bar")
            document.editor.text = "pick me\n"
            document.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "selectAll"))
            controller.useSelectionForFind(nil)
            check(
                controller.findField.stringValue == "zebra" && controller.status.stringValue.contains("one line"),
                "Use Selection for Find refuses a selection that spans lines, in words")
            NativeFixtureEnvironment.announcements.removeAll()
            document.editor.readOnly = true
            document.noteReadOnlyAttempt()
            check(
                NativeFixtureEnvironment.announcements.contains { $0.hasPrefix("Read Only is on") },
                "typing in a read-only document is explained, not only beeped")
            document.editor.readOnly = false
            controller.refreshStatusDetails()
            check(
                document.editor.accessibilityDocumentName == "n-fixes",
                "VoiceOver's name for the text area is the document's name")
            // N7 and N5: grouped Edit menu, readable encoding names, Open Recent, one Find entry.
            let bar = try requireValue(NSApp.mainMenu, "fixture: the main menu")
            let all = walk(bar)
            func has(_ path: String) -> Bool { all.contains { $0.path == path } }
            let edit = try requireValue(bar.items.first { $0.title == "Edit" }?.submenu, "fixture: the Edit menu")
            check(
                edit.items.contains { $0.isSeparatorItem } && menuLevelsOverTwenty(bar).isEmpty,
                "DS-23 every menu is grouped: no level lists more than twenty items \(menuLevelsOverTwenty(bar))")
            check(
                has("Edit > Lines > Sort Lines Ascending") && has("Edit > Convert Case > Title Case")
                    && has("Edit > Line Endings > Convert to CRLF") && has("Edit > Comment > Toggle Line Comment"),
                "Edit commands sit in named groups")
            check(
                EditorTransform.allCases.allSatisfy { transform in
                    all.contains { ($0.item.representedObject as? String) == "transform." + transform.rawValue }
                }, "every text transform still has a menu item")
            check(
                has("File > Reload with Encoding > UTF-8…") && has("File > Convert to Encoding > UTF-8 with BOM")
                    && !all.contains { $0.path.contains("utf8") },
                "Reload and Convert items use encoding names, not stored identifiers")
            check(has("File > Open Recent"), "File has Open Recent")
            let recent = NSMenu(title: "Open Recent")
            sessionDelegate.recentDocumentsMenu.menuNeedsUpdate(recent)
            check(recent.items.last?.title == "Clear Menu", "Open Recent ends with Clear Menu")
            let find = all.first { $0.path == "Find > Find…" }?.item
            let panel = all.first { $0.path == "Find > Find and Replace…" }?.item
            check(
                find?.keyEquivalent == "f" && find?.keyEquivalentModifierMask == [.command]
                    && panel?.keyEquivalentModifierMask == [.command, .option]
                    && has("Find > Use Selection for Find"),
                "Command-F is the find bar; Find and Replace has its own shortcut")
            check(all.contains { $0.path.hasPrefix("Help > ") }, "the Help menu has an item of its own")
            // N2: Return never destroys; Escape always has a button.
            @MainActor func roles(_ titles: [String], destructive: Int? = nil) -> [Int?] {
                let alert = TTAlert()
                for (index, title) in titles.enumerated() {
                    alert.addButton(withTitle: title).hasDestructiveAction = index == destructive
                }
                let keys = alert.keyRoles()
                return [keys.returnIndex, keys.escapeIndex]
            }
            check(roles(["Save", "Cancel"]) == [0, 1], "an ordinary alert: Return confirms, Escape cancels")
            check(
                roles(["Delete", "Cancel"], destructive: 0) == [1, 1],
                "a destructive first button: Return and Escape both cancel")
            check(roles(["Cancel", "Discard"], destructive: 1) == [nil, 0], "Cancel first: Return presses nothing")
            let explanation = FolderSearchController.replacementExplanation(
                query: "colour", replacement: "", matches: 3, files: 2, folders: 1)
            check(
                explanation.hasPrefix("Delete every match of “colour”: 3 matches in 2 files.")
                    && explanation.contains("private recovery batch in TextTank Application Support")
                    && explanation.contains("Undo in the editor does not")
                    && !explanation.contains("root"),
                "the disk-replace prompt states the change, its size and that editor Undo does not reverse it")
            // N8: saving Settings carries a changed default only to views that still had the old one.
            let settings = sessionDelegate.settings
            let original = settings.value
            defer { _ = try? settings.save(original) }
            var base = original
            base.tabWidth = 4
            base.useTabs = true
            base.wrap = false
            try settings.save(base)
            for editor in [document.editor, plain.editor] {
                editor.configureTabWidth(4, useTabs: true)
                editor.wrap = false
            }
            document.editor.configureTabWidth(2, useTabs: false)
            document.editor.wrap = true
            var changed = base
            changed.tabWidth = 8
            changed.wrap = false
            try settings.save(changed)
            check(
                document.editor.statusInfo.tabWidth == 2
                    && document.editor.statusInfo.useTabs == false && document.editor.wrap,
                "a document's own indentation and wrapping survive a Settings save")
            check(
                plain.editor.statusInfo.tabWidth == 8,
                "a document still on the old default takes the new one")
        }
        section("009 delayed file copies", #line) { try checkPromisedCopies(root: root, app: sessionDelegate) }

        section("122 Availability separates residency, transfer and access evidence", #line) {
            let missing = FileAvailability()
            check(
                missing.uploadText == "Not reported"
                    && missing.residency(dataless: false, localVolume: true) == "On this Mac",
                "122 local volume without provider data makes no upload claim")
            check(
                missing.residency(dataless: false, localVolume: false) == "Unknown",
                "122 network mount without reports makes no local or offline claim")
            let current = FileAvailability(ubiquitous: true, download: .current, uploaded: false, uploading: true)
            check(
                current.residency(dataless: false, localVolume: true) == "On this Mac"
                    && current.uploadText == "Uploading",
                "122 a current download can still be uploading")
            check(
                current.residency(dataless: true, localVolume: true) == "Not downloaded",
                "122 dataless flag overrides stale current download")
            check(
                FileAvailability(ubiquitous: true).residency(dataless: false, localVolume: true) == "Unknown",
                "122 absent ubiquitous download report stays unknown")
            check(
                FileAvailability(download: .downloaded).residency(dataless: false, localVolume: true).contains(
                    "out of date"),
                "122 downloaded alone does not imply latest")
            check(
                FileAvailability(download: .notDownloaded, downloading: true).residency(
                    dataless: true, localVolume: true) == "Downloading",
                "122 explicit download progress requires no transfer request")
            check(
                FileAvailability(uploaded: true).uploadText == "Cloud copy reported"
                    && FileAvailability(uploaded: false).uploadText == "Not uploaded",
                "122 positive and negative upload reports stay distinct")
            check(
                FileAvailability(uploaded: true, uploading: true).uploadText != "Cloud copy reported"
                    && FileAvailability(uploading: true, paused: true).uploadText == "Sync paused",
                "122 active and paused reports cannot masquerade as success")
            let offline = FileAvailability.Issue(URLError(.notConnectedToInternet))
            let denied = FileAvailability.Issue(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)))
            let timeout = FileAvailability.Issue(URLError(.timedOut))
            check(
                offline.message == "Offline" && denied.message == "Access denied"
                    && timeout.message == "Status unavailable",
                "122 offline, access denial and timeout remain distinct")
            let failure = FileAvailability(uploaded: true, uploadIssue: offline)
            check(
                failure.uploadText == "Upload offline"
                    && failure.residency(dataless: false, localVolume: true) == "On this Mac",
                "122 upload failure leaves local presence independent")
            check(
                FileAvailability(uploadIssue: .other).uploadText == "Upload failed"
                    && FileAvailability(download: .downloaded, downloadIssue: .denied).residency(
                        dataless: false, localVolume: true) == "On this Mac (Download access denied)",
                "122 failed transfers retain the affected direction and known presence")
            check(
                FileAvailability(queryIssue: .denied).uploadText == "—",
                "122 query denial cannot imply a failed upload")
            let file = root.appendingPathComponent("availability-fixture.txt")
            try Data("local".utf8).write(to: file)
            let prior = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            var protected = false
            let placeholder = try FileInformationMetadata.inspect(file) { _ in
                protected =
                    getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF
                return FileAvailability(ubiquitous: true, download: .notDownloaded)
            }
            check(
                protected && prior == getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    && placeholder.residency == "Not downloaded" && !placeholder.allowsFinder,
                "122 placeholder metadata disables Finder and restores thread policy")
            let failed = try FileInformationMetadata.inspect(file) { _ in FileAvailability(queryIssue: denied) }
            check(
                failed.identity.size == 5 && !failed.allowsFinder && failed.residency == "Access denied",
                "122 provider lookup denial preserves disk metadata without enabling Finder")
            check(
                failed.changeNotice(from: nil) != nil
                    && failed.changeNotice(from: failed.identity, confirmedChange: true) != nil,
                "122 missing baseline and a changed digest both block matching metadata")
            let future = try FileInformationMetadata.inspect(file) { _ in
                FileAvailability(download: URLUbiquitousItemDownloadingStatus(rawValue: "UnknownFutureStatus"))
            }
            check(
                future.residency == "Unknown" && !future.allowsFinder,
                "122 an unknown download value cannot authorize Finder")
            var baseline = failed.identity
            baseline.changedSeconds += 1
            check(
                failed.changeNotice(from: baseline) == nil,
                "122 permission-only metadata changes do not imply a new version")
            baseline.modifiedNanoseconds += 1
            check(
                failed.changeNotice(from: baseline) != nil,
                "122 changed modification timestamp withdraws saved-file claims")
            baseline = failed.identity
            baseline.inode &+= 1
            check(
                failed.changeNotice(from: baseline) != nil,
                "122 a different file at the same path cannot inherit a report")
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<20 { _ = try FileInformationMetadata.inspect(file) }
            print("122 TIMING_MS twenty metadata checks", (ProcessInfo.processInfo.systemUptime - start) * 1000)
            let other = root.appendingPathComponent("availability-other.txt")
            try Data("changed".utf8).write(to: other)
            var replaced = false
            let race = try? FileInformationMetadata.inspect(file) { _ in
                replaced = rename(other.path, file.path) == 0
                return current
            }
            check(replaced && race == nil, "122 replacing the file during provider lookup invalidates the report")
            let link = root.appendingPathComponent("availability-link.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            var queried = false
            let throughLink = try? FileInformationMetadata.inspect(link) { _ in
                queried = true
                return current
            }
            check(throughLink == nil && !queried, "122 symbolic links are refused before querying a provider")
            var removed = false
            do {
                _ = try FileInformationMetadata.inspect(file) { _ in
                    removed = unlink(file.path) == 0
                    return current
                }
                check(false, "122 missing file must not return provider data")
            } catch {
                let failure = error as NSError
                check(
                    removed && failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT),
                    "122 final metadata recheck preserves the missing-file error")
            }
        }
        section("File Information follows the active document without reading editor contents", #line) {
            let url = root.appendingPathComponent("document-information-note.txt")
            let bytes = Data("saved\r\n".utf8)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
            let (doc, pane, _) = try tab("file-information")
            defer { doc.close() }
            doc.fileURL = url
            try doc.read(from: url, ofType: "Plain Text")
            let editor = pane.activeEditor
            _ = editor.setSelectionAnchor(editor.byteLength, caret: editor.byteLength)
            _ = editor.replaceSelection("unsaved\n")
            pane.host.activate(pane)
            pane.showFileInformation(nil)
            let inspector = try requireValue(pane.host.fileInformation, "File Information opens for the saved tab")
            defer { inspector.form.close() }
            // Metadata remains available when permissions deny file-content reads.
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path) }
            let inaccessible = try FileInformationMetadata.read(url)
            check(
                inaccessible.mode == 0 && inaccessible.restriction == .permissions,
                "file information explains permission denial even when the file cannot be opened for reading")
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
            inspector.update(force: true)
            let panel = inspector.form.window
            let content = try requireValue(panel.contentView, "File Information panel content")
            let views = descendants(content)
            @MainActor func value(_ name: String) -> String? {
                (views.first { $0.identifier?.rawValue == "document.information." + name } as? NSTextField)?.stringValue
            }
            let finder = try requireValue(
                views.compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "document.information.finder"
                }, "explicit scoped Finder action")
            try require(
                spinUntil("metadata for the saved file and mixed editor line endings") {
                    finder.isEnabled && value("Line endings") == "Mixed EOL"
                }, "disk metadata and editor status arrived")
            let path = try requireValue(
                views.compactMap { $0 as? NSTextField }.first {
                    $0.identifier?.rawValue == "document.information.Path"
                },
                "the saved path field")
            let close = try requireValue(
                views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "document.information.close" },
                "the close button")
            let tabEvent = try requireValue(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: "\t",
                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48), "an owned Tab event")
            try require(panel.makeFirstResponder(close), "focus Close")
            panel.sendEvent(tabEvent)
            let selection = try requireValue(path.currentEditor() as? NSTextView, "Tab reaches the full saved path")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            check(
                panel.firstResponder === selection
                    && selection.writeSelection(to: board, types: selection.writablePasteboardTypes)
                    && board.string(forType: .string) == doc.diskURL?.path && !path.isEditable,
                "the full saved path including visually truncated parts can be copied by keyboard")
            panel.sendEvent(tabEvent)
            check(panel.firstResponder === finder, "Tab exits the selected path and reaches Finder")
            let expectedSize = Int64(bytes.count).formatted(.byteCount(style: .file, allowedUnits: .bytes))
            check(
                value("Size") == expectedSize && value("POSIX permissions") == "0640 (rw-r-----)"
                    && value("Path") == doc.diskURL?.path && value("Modified") != "—",
                "the saved path, size, modification time and POSIX permissions come from disk")
            check(
                value("Encoding") == "UTF-8" && value("Editing") == "Editable"
                    && editor.checkedUTF8Data == bytes + Data("unsaved\n".utf8)
                    && (try? Data(contentsOf: url)) == bytes,
                "the editor format and dirty text remain independent of the saved bytes")
            check(
                value("save") == "Unsaved changes" && value("checked")?.contains(where: { $0.isNumber }) == true,
                "122 dirty editor and dated saved-file report are independent")
            let previous = RuntimeEnvironment.dependencies
            var announcements: [String] = []
            var environment = RuntimeEnvironment.current
            environment.announce = { text, sender in
                if let window = sender as? NSWindow, window === panel { announcements.append(text) }
            }
            RuntimeEnvironment.dependencies = environment
            defer { RuntimeEnvironment.dependencies = previous }
            var finderRequests = 0
            inspector.openInfo = { _ in
                finderRequests += 1
                return true
            }
            inspector.read = { source in
                try FileInformationMetadata.inspect(source) { _ in
                    FileAvailability(ubiquitous: true, download: .notDownloaded)
                }
            }
            finder.performClick(nil)
            try require(
                spinUntil("Finder revalidates an evicted file") { value("residency") == "Not downloaded" },
                "122 changed residency reaches the inspector")
            check(
                finderRequests == 0 && !finder.isEnabled,
                "122 Finder rechecks availability and refuses a newly evicted file")
            announcements.removeAll()
            inspector.read = { source in
                try FileInformationMetadata.inspect(source) { _ in
                    FileAvailability(ubiquitous: true, download: .notDownloaded, uploaded: true)
                }
            }
            inspector.update(force: true, announce: true)
            try require(
                spinUntil("placeholder report") { value("residency") == "Not downloaded" },
                "122 placeholder report completes")
            check(
                !finder.isEnabled && value("upload") == "Cloud copy reported" && value("save") == "Unsaved changes",
                "122 reported upload cannot clear editor changes or authorize Finder")
            check(
                announcements.count == 1 && announcements[0].contains("Provider upload, Cloud copy reported")
                    && announcements[0].contains("Local save, Unsaved changes"),
                "122 manual refresh announces labeled results once")
            let replacement = root.appendingPathComponent("other-information.txt")
            try bytes.write(to: replacement)
            inspector.read = { _ in
                try FileInformationMetadata.inspect(replacement) { _ in FileAvailability(uploaded: true) }
            }
            inspector.update(force: true)
            try require(
                spinUntil("replacement report") { value("Size") == expectedSize }, "122 different file report completes"
            )
            check(
                !finder.isEnabled && value("upload") == "—" && value("residency") == "—"
                    && views.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("different file") },
                "122 external replacement suppresses provider data and Finder")
            inspector.read = { _ in throw URLError(.notConnectedToInternet) }
            inspector.update(force: true)
            try require(spinUntil("offline report") { value("residency") == "Offline" }, "122 offline report completes")
            check(
                value("upload") == "—" && value("checked") == "—" && value("Size") == "—" && !finder.isEnabled,
                "122 a failed refresh clears prior upload and disk status")
            inspector.read = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
            inspector.update(force: true)
            try require(
                spinUntil("missing report") {
                    views.compactMap { $0 as? NSTextField }.contains {
                        $0.stringValue.contains("missing from this location")
                    }
                }, "122 missing path has its own explanation")
            check(
                value("save") == "Unsaved changes" && value("upload") == "—" && !finder.isEnabled,
                "122 a missing file preserves current edits and clears the transfer result")
            inspector.read = { _ in throw FormFailure.documentChanged }
            inspector.update(force: true, announce: true)
            try require(
                spinUntil("file changed during inspection") {
                    announcements.last?.contains("Choose Refresh to check again.") == true
                }, "122 actionable changed file feedback")
            check(
                !finder.isEnabled && value("upload") == "—" && value("checked") == "—"
                    && views.compactMap { $0 as? NSTextField }.contains {
                        $0.stringValue == "The file changed during the check. Choose Refresh to check again."
                    }, "122 in-flight file changes show Refresh guidance and suppress stale details")
            let staged = DispatchSemaphore(value: 0), releaseFirst = DispatchSemaphore(value: 0)
            inspector.read = { source in
                let result = try FileInformationMetadata.inspect(source) { _ in FileAvailability(uploaded: true) }
                staged.signal()
                _ = releaseFirst.wait(timeout: .now() + 5)
                return result
            }
            announcements.removeAll()
            inspector.update(force: true, announce: true)
            try require(
                spinUntil("superseded lookup started") { staged.wait(timeout: .now()) == .success },
                "122 first refresh starts")
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<100 { inspector.update() }
            print(
                "122 TIMING_MS one hundred unchanged inspector updates",
                (ProcessInfo.processInfo.systemUptime - start) * 1000)
            inspector.read = { source in
                try FileInformationMetadata.inspect(source) { _ in FileAvailability(uploading: true) }
            }
            inspector.update(force: true, announce: true)
            releaseFirst.signal()
            try require(
                spinUntil("last refresh delivered") { value("upload") == "Uploading" },
                "122 new refresh supersedes delayed provider response")
            check(
                announcements.count == 1 && announcements[0].contains("Provider upload, Uploading"),
                "122 only the latest refresh can announce a provider report")
            let monitor = doc.externalFile
            let originalInspect = monitor.inspect
            let identity = try requireValue(doc.diskReadIdentity, "saved file identity for conflict")
            monitor.inspect = { _, _, _ in
                .init(status: .changed, sample: nil, readFile: true, digest: "different", identity: identity)
            }
            monitor.setPolicy(.ask)
            monitor.check()
            try require(
                spinUntil("matching metadata conflict") { monitor.hasConfirmedChange },
                "122 synthetic competing content observed")
            inspector.update(force: true)
            try require(
                spinUntil("confirmed conflict report") { value("Size") == expectedSize },
                "122 new inspection after external conflict")
            check(
                !finder.isEnabled && value("upload") == "—" && value("residency") == "—",
                "122 a confirmed disk change overrides matching file metadata")
            monitor.inspect = originalInspect
            monitor.invalidate()
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            inspector.read = { source in
                let sample = try FileInformationMetadata.read(source)
                entered.signal()
                _ = resume.wait(timeout: .now() + 5)
                finished.signal()
                return sample
            }
            inspector.update(force: true)
            try require(
                spinUntil("file metadata worker started") { entered.wait(timeout: .now()) == .success },
                "metadata check is independent of the main thread")
            let (draft, draftPane, _) = try tab("inspector-draft")
            defer { draft.close() }
            draftPane.host.activate(draftPane)
            resume.signal()
            try require(
                spinUntil("delayed result released") { finished.wait(timeout: .now()) == .success },
                "stale file worker returned")
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            check(
                value("Path") == "Unsaved document" && value("Size") == "—" && !finder.isEnabled,
                "switching to an untitled tab removes all saved file actions and rejects the previous result")
            check(
                value("save") == "Not saved" && value("upload") == "—" && value("residency") == "—"
                    && value("checked") == "—",
                "122 draft rejects the previous tab’s delayed provider report")
            announcements.removeAll()
            inspector.update(force: true, announce: true)
            check(announcements == ["Not saved"], "122 draft refresh announces local state only")
            panel.cancelOperation(nil)
            check(pane.host.fileInformation == nil && !panel.isVisible, "Escape dismisses the inspector")
            _ = editor.executeCommand(EditorCommand.undo.nativeIdentifier)
            check(editor.checkedUTF8Data == bytes, "one Undo still reverses the edit made before inspection")
        }

    }
}

extension DocumentChecks {
    @MainActor private static func taskHelpChecks(_ owner: AppDelegate) throws {
        let help = TaskHelp.shared
        let bar = try requireValue(NSApp.mainMenu, "108 main menu")
        let before = owner.commandDiscovery.recentCommands, saved = owner.settings.value
        let documents = NSDocumentController.shared.documents.count
        let expected = ["compareWithEarlierVersion:", "crash", "checkExternalChanges:"]
        check(
            HelpTask.matching("FILE, récover a").map(\.id) == expected
                && HelpTask.matching(String(repeating: "a", count: 513)).isEmpty
                && HelpTask.matching("🙀").isEmpty && help.localizedTitles(forItem: "unknown").isEmpty,
            "108 local search tolerates case, accents and reordered words, and bounds unsupported input")
        let found = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            help.searchForItems(withSearch: "recover a file", resultLimit: 2) { items in
                if items as? [String] == Array(expected.prefix(2)), !Thread.isMainThread,
                    help.localizedTitles(forItem: expected[0]) == [HelpTask.topics[0].title]
                {
                    found.signal()
                }
            }
        }
        check(found.wait(timeout: .now() + 5) == .success, "108 AppKit search respects the limit off the main thread")
        var empty = false
        help.searchForItems(withSearch: "recover", resultLimit: 0) { empty = $0.isEmpty }
        check(empty, "108 zero limit")
        let action = #selector(AppDelegate.showTaskHelp(_:))
        let menuItem = try requireValue(NSApp.helpMenu?.items.first { $0.action == action }, "108 Help menu")
        try require(NSApp.sendAction(action, to: menuItem.target, from: menuItem), "108 Find a Task opens from Help")
        defer { help.panel?.form.close() }
        let chooser = try requireValue(help.panel, "108 task chooser")
        let window = chooser.form.window
        let reveal = try DesignSettingsChecks.button("task.help.reveal", window)
        let route = try DesignSettingsChecks.field("task.help.route", window)
        let steps = try DesignSettingsChecks.field("task.help.steps", window)
        func filter(_ text: String) {
            chooser.filter.stringValue = text
            chooser.refresh()
        }
        check(chooser.displayedRows.count == HelpTask.topics.count, "108 all tasks are discoverable")
        // Paste Through belongs to the automation menu delegate. Its reviewed-paste
        // command is listed with a fixed assignment even though it targets the responder.
        let paste = try requireValue(
            ShortcutCatalog.catalog(in: bar).entries.first {
                $0.item.action == #selector(EditorWindowController.pasteWithPreview(_:))
            }, "108 reviewed paste command")
        if case .fixed = paste.kind {} else { check(false, "108 Paste Through is fixed in the shortcut catalog") }
        let informational = ["crash", "showFind:", "pasteWithPreview:"]
        for topic in HelpTask.topics {
            filter(topic.title)
            check(
                chooser.selectedID == topic.id && steps.stringValue == topic.steps
                    && route.stringValue != "Command unavailable"
                    && reveal.isHidden == informational.contains(topic.id),
                "108 current command and reveal eligibility for " + topic.title + " — " + route.stringValue)
        }
        filter("find text")
        check(route.stringValue.contains("⌘F") && reveal.isHidden, "108 fixed Find key is visible without Reveal")
        filter("unmatchedtest")
        check(
            chooser.showsEmptyMessage && route.stringValue.isEmpty && steps.stringValue.isEmpty && reveal.isHidden,
            "108 no stale instructions or navigation on an empty list")
        filter("recover a file")
        try require(chooser.displayedRows.map(\.id) == expected && !reveal.isHidden, "108 three recovery paths")
        try require(
            route.stringValue.contains("Compare with Earlier Version") && route.stringValue.contains("No shortcut"),
            "108 earlier versions name their menu and lack of assignment")
        window.setContentSize(window.contentMinSize)
        let content = try requireValue(window.contentView, "108 native content")
        window.makeFirstResponder(chooser.table)
        chooser.table.scrollRowToVisible(0)
        for (appearance, suffix) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            window.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            check(
                [route, steps, reveal].allSatisfy { view in
                    !view.bounds.isEmpty && content.bounds.contains(view.convert(view.bounds, to: content))
                } && !(reveal.accessibilityLabel() ?? "").isEmpty && !(chooser.table.accessibilityHelp() ?? "").isEmpty,
                "108 named controls and instructions fit at minimum size in " + suffix)
            check(
                chooser.table.selectedRow == 0 && chooser.table.visibleRect.intersects(chooser.table.rect(ofRow: 0)),
                "108 selected recovery topic stays visible in " + suffix)
        }
        try recordReviewAppearances(window, as: "108-help")
        window.appearance = nil
        let command = try requireValue(
            ShortcutCatalog.catalog(in: bar).entries.first { $0.id == expected[0] }, "108 command"
        ).item
        let original = command.title, key = command.keyEquivalent, enabled = command.isEnabled
        defer {
            command.title = original
            command.keyEquivalent = key
            command.isEnabled = enabled
            command.isHidden = false
        }
        command.title = "Renamed"
        command.keyEquivalent = "j"
        command.isEnabled = false
        help.refresh()
        check(
            route.stringValue.contains("Renamed") && route.stringValue.contains("⌘J"),
            "108 help remains informational for a disabled command and reflects renamed and reassigned items")
        command.isHidden = true
        help.refresh()
        check(route.stringValue == "Command unavailable" && reveal.isHidden, "108 missing command has no destination")
        command.isHidden = false
        command.title = original
        command.keyEquivalent = key
        command.isEnabled = enabled
        help.refresh()
        chooser.filter.selectText(nil)
        let enter = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36), "108 Return")
        window.sendEvent(enter)
        check(
            window.firstResponder === chooser.table && help.panel === chooser,
            "108 Return moves to the task list without dispatch")
        let backTab = try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{19}",
                charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: 48), "108 Shift-Tab")
        chooser.filter.selectText(nil)
        window.sendEvent(backTab)
        try require(
            window.firstResponder === reveal && window.performKeyEquivalent(with: enter) && help.panel == nil,
            "108 Shift-Tab and Return reveal the selected shortcut")
        let form = try requireValue(
            FormPanel.visible.last { $0.window.identifier?.rawValue == "TextTank.Settings" }, "108 Settings")
        defer { form.close() }
        let pane = try DesignSettingsChecks.ShortcutPaneDriver(form.window)
        check(
            pane.selectedTitle == "Compare › " + original && form.window.firstResponder === pane.table,
            "108 reveal focuses the exact assignment")
        pane.recorder.performClick(nil)
        defer { pane.recorder.endRecording() }
        help.show(query: "word count")
        let reader = try requireValue(help.panel, "108 reopened")
        let blocked = try DesignSettingsChecks.button("task.help.reveal", reader.form.window)
        check(blocked.isHidden && pane.recorder.isRecording, "108 Help cannot interrupt shortcut recording")
        reader.form.window.cancelOperation(nil)
        check(
            help.panel == nil && saved == owner.settings.value && before == owner.commandDiscovery.recentCommands
                && NSDocumentController.shared.documents.count == documents,
            "108 Escape closes without writing preferences, dispatching commands or changing documents or recents")
    }
}

extension DocumentChecks {
    @MainActor private static func checkPromisedCopies(root: URL, app: AppDelegate) throws {
        let original = DocumentFactory.makeUntitled()
        defer { original.close() }
        let pane = try requireValue(original.presentation, "009 original tab")
        let host = pane.host
        let parent = try requireValue(host.window, "009 workspace")
        let count = NSDocumentController.shared.documents.count
        let recent = NSDocumentController.shared.recentDocumentURLs
        _ = original.editor.replaceSelection("Keep my edits")
        let revision = original.editor.revision
        defer { PromisedFiles.cancelPending() }
        let text = "👩‍💻 שלום e\u{301}\r\n東京\rline\n"
        let format = FileFormat(encoding: .utf16LE, bom: true)
        let bytes = try FileCodec.encode(text, format: format)
        let local = root.appendingPathComponent("original-009.txt")
        try bytes.write(to: local)
        let start = Date()
        _ = try PromisedCopy(Data(repeating: 65, count: PromisedCopy.limit), name: "long.txt")
        print("PERF 009 1 MiB decode and exact re-encode ms=\(Date().timeIntervalSince(start)*1000)")
        check(try PromisedCopy(Data(), name: "blank").text.isEmpty, "009 empty file preserved")
        check(
            try PromisedCopy(bytes, name: "unsafe\u{202e}exe").name == "Attachment",
            "009 suppress direction controls in names")
        rejects("009 invalid bytes refused") { _ = try PromisedCopy(Data([0xfe]), name: "file") }
        rejects("009 binary NUL refused") { _ = try PromisedCopy(Data([0]), name: "file") }
        rejects("009 oversized copy refused") {
            _ = try PromisedCopy(Data(repeating: 65, count: PromisedCopy.limit + 1), name: "file")
        }
        let alias = root.appendingPathComponent("009-link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: alias) }
        rejects("009 file picker route refuses linked ancestor") {
            _ = try PromisedCopy.read(alias.appendingPathComponent(local.lastPathComponent))
        }
        let staging = try PromisedFolder()
        defer { staging.retire() }
        let first = staging.url.appendingPathComponent("a.txt")
        rejects("009 outside URL refused") { _ = try staging.receive(local) }
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: local)
        rejects("009 symbolic link refused") { _ = try staging.receive(first) }
        let second = staging.url.appendingPathComponent("b.txt")
        try FileManager.default.linkItem(at: local, to: second)
        rejects("009 multiple links refused") { _ = try staging.receive(second) }
        staging.retire()
        check(
            try Data(contentsOf: local) == bytes && FileManager.default.fileExists(atPath: first.path)
                && FileManager.default.fileExists(atPath: second.path),
            "009 cleanup keeps original")
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let provider = SelectionFile(data: Data("ordinary".utf8), stem: "Sample", markdown: false) {}
        try require(board.writeObjects([provider.provider()]), "009 private drag board")
        let receivers = try requireValue(
            board.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
            "009 real AppKit receiver")
        check(
            receivers.count == 1 && receivers.first?.fileTypes == [provider.type.identifier]
                && receivers.first?.fileNames.isEmpty == true, "009 receiver names unavailable until called in")
        let registered = original.editor.rotorTextView.registeredDraggedTypes
        check(
            registered.contains(.string) && registered.contains(.fileURL)
                && PromisedFiles.types.allSatisfy(registered.contains),
            "009 source accepts promises alongside ordinary text and URLs")
        check(
            PromisedFiles.types.allSatisfy(parent.contentView!.registeredDraggedTypes.contains)
                && board.availableType(from: PromisedFiles.types) != nil
                && PromisedFiles.accepts(board, in: host), "009 private provider negotiates workspace promise")
        board.clearContents()
        _ = board.writeObjects([provider.provider(), provider.provider()])
        check(!PromisedFiles.accepts(board, in: host), "009 several promises rejected as one operation")
        check(app.canOpenAsCopy, "009 keyboard alternative available")

        func controls() throws -> (NSButton, NSButton, PromisedFiles) {
            let owner = try requireValue(PromisedFiles.active, "009 pending operation")
            try require(
                spinUntil("009 receive sheet") { owner.form.window.sheetParent === parent }, "009 review sheet shown")
            let buttons = descendants(owner.form.window.contentView!).compactMap { $0 as? NSButton }
            let cancel = try requireValue(buttons.first { $0.identifier?.rawValue == "receive.cancel" }, "009 cancel")
            let open = try requireValue(buttons.first { $0.identifier?.rawValue == "receive.open" }, "009 open")
            return (cancel, open, owner)
        }
        var pending: (@Sendable (URL, Error?) -> Void)?
        var folder: URL?
        try require(
            PromisedFiles.start(in: host, group: host.model.focusedGroup, names: { ["sample.txt"] }) {
                destination, _, result in
                pending = result
                folder = destination
            }, "009 synthetic sender accepted")
        let (cancel, open, owner) = try controls()
        check(
            !open.isEnabled && !app.canOpenAsCopy && cancel.keyEquivalent == "\u{1b}"
                && cancel.accessibilityLabel()?.contains("Cancel") == true,
            "009 waiting permits only cancellation with accessible Escape")
        try recordReviewAppearances(owner.form.window, as: "009-wait")
        let destination = try requireValue(folder, "009 private destination")
        let file = destination.appendingPathComponent("sample.txt")
        try bytes.write(to: file)
        let reply = try requireValue(pending, "009 provider callback")
        DispatchQueue.global().async {
            reply(file, nil)
            reply(file, nil)
        }
        try require(
            spinUntil("009 completed receipt") { open.isEnabled || owner.progress.isHidden }, "009 receive completed")
        try require(
            open.isEnabled && owner.status.stringValue.contains("sample.txt"), "009 reviews completed attachment once")
        try recordReviewAppearances(owner.form.window, as: "009-ready")
        check(
            NSDocumentController.shared.documents.count == count
                && !FileManager.default.fileExists(atPath: destination.path), "009 stage retired before publication")
        open.performClick(nil)
        try require(
            spinUntil("009 approved copy") { NSDocumentController.shared.documents.count == count + 1 },
            "009 one new tab")
        let copy = try requireValue(host.active?.document as? TextDocument, "009 independent copy")
        try require(copy !== original, "009 leaves prior tab alone")
        defer { copy.close() }
        check(
            copy.isEditedUntitled && copy.fileURL == nil && copy.diskURL == nil
                && copy.recoveryID != original.recoveryID
                && NSDocumentController.shared.recentDocumentURLs == recent,
            "009 independent unsaved copy without Recent or disk path")
        check(
            copy.editor.text.utf8.elementsEqual(text.utf8) && copy.format == format
                && parent.firstResponder === copy.editor.rotorTextView, "009 multilingual mixed endings and focus")
        check(
            spinUntil("009 automatic recovery before Quit") {
                guard let automatic = try? TextDocument.recovery.load(id: copy.recoveryID) else { return false }
                return automatic.text.utf8.elementsEqual(text.utf8) && automatic.format == format
                    && automatic.originalURL == nil
            }, "009 automatic recovery before any edit or Quit")
        check(copy.holdForQuit(), "009 Quit verifies independent recovery")
        defer { copy.releaseQuitHold() }
        let snapshot = try TextDocument.recovery.load(id: copy.recoveryID)
        check(
            snapshot.text.utf8.elementsEqual(text.utf8) && snapshot.format == format && snapshot.originalURL == nil,
            "009 recovery retains exact copy without staging path")
        copy.releaseQuitHold()
        _ = copy.editor.replaceSelection("edit")
        copy.editor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(
            copy.editor.text.utf8.elementsEqual(text.utf8) && copy.isEditedUntitled,
            "009 one Undo restores unsaved copy")
        let saved = root.appendingPathComponent("saved-009.txt")
        var finished = false, failure: Error?
        copy.save(to: saved, ofType: TextDocument.plainTextType, for: .saveAsOperation) {
            failure = $0
            finished = true
        }
        try require(spinUntil("009 Save As") { finished }, "009 save finishes")
        if let failure { throw failure }
        check(
            try Data(contentsOf: saved) == bytes && Data(contentsOf: local) == bytes,
            "009 Save As preserves exact encoding BOM and original")
        let reopened = try PromisedCopy.read(saved)
        check(
            reopened.text.utf8.elementsEqual(text.utf8) && reopened.format == format,
            "009 reopen saved bytes without touching sender")
        _ = parent.makeFirstResponder(copy.editor.rotorTextView)
        PromisedFiles.open(local, in: host)
        let (back, review, _) = try controls()
        try require(spinUntil("009 File menu copy") { review.isEnabled }, "009 keyboard route shares validation")
        back.performClick(nil)
        check(
            PromisedFiles.active == nil && NSDocumentController.shared.documents.count == count + 1,
            "009 keyboard cancel creates no document")
        check(parent.firstResponder === copy.editor.rotorTextView, "009 cancellation restores prior keyboard focus")
        try require(
            PromisedFiles.start(in: host, group: host.model.focusedGroup, names: { ["sample.txt", "second.txt"] }) {
                destination, _, result in
                pending = result
                folder = destination
            }, "009 legacy sender with several names")
        let (stop, blocked, legacy) = try controls()
        let legacyURL = try requireValue(folder, "009 legacy destination").appendingPathComponent("sample.txt")
        try bytes.write(to: legacyURL)
        pending?(legacyURL, nil)
        try require(
            spinUntil("009 rejects ambiguous delivery") { legacy.progress.isHidden }, "009 completes legacy review")
        check(
            !blocked.isEnabled && NSDocumentController.shared.documents.count == count + 1,
            "009 legacy same-type batch never opens first callback")
        stop.performClick(nil)
        try require(
            PromisedFiles.start(in: host, group: host.model.focusedGroup, names: { ["sample.txt"] }) {
                destination, _, result in
                pending = result
                folder = destination
            }, "009 second sender accepted")
        let (_, _, late) = try controls()
        PromisedFiles.cancelPending()
        pending?(local, nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        check(
            !late.form.window.isVisible && PromisedFiles.active == nil
                && NSDocumentController.shared.documents.count == count + 1,
            "009 Quit cancellation prevents late delivery")
        try require(
            PromisedFiles.start(in: host, group: host.model.focusedGroup, names: { ["sample.txt"] }) { _, _, result in
                result(local, CocoaError(.fileReadUnknown))
            }, "009 failed sender accepted")
        let (dismiss, retry, errorOwner) = try controls()
        try require(spinUntil("009 error visible") { errorOwner.progress.isHidden }, "009 error reported")
        check(
            !retry.isEnabled && errorOwner.status.stringValue.contains("Finder"),
            "009 provider failure refuses callback URL and offers fallback")
        try recordReviewAppearances(errorOwner.form.window, as: "009-error")
        dismiss.performClick(nil)
        check(
            try Data(contentsOf: local) == bytes && original.editor.revision == revision
                && original.editor.text == "Keep my edits", "009 all outcomes preserve source and original editor")
    }
}
