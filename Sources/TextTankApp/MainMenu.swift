// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// The menu bar: TextTank, File, Edit, Find, View, Compare, Tools, Window, Help (DS-D4).
///
/// One function per top-level menu. Each command is listed where a person would look for it
/// first, and no level lists more than about twenty items (DS-23). A command keeps its action,
/// target and represented object wherever it is listed, so shortcuts, macros, validation and
/// the Command Palette find it by identity, never by position.
extension AppDelegate {
    @MainActor func buildMenus() {
        let bar = NSMenu()
        NSApp.mainMenu = bar
        for menu in [
            applicationMenu(), fileMenu(), editMenu(), findMenu(), viewMenu(), compareMenu(), toolsMenu(),
            windowMenu(), helpMenu()
        ] { bar.addSubmenu(menu) }
        settings.reconcileShortcuts(with: bar)
        EditorSettingsApplication.applyShortcuts(settings.value, to: bar)
    }

    private func applicationMenu() -> NSMenu {
        let app = NSMenu(title: "TextTank")
        app.addItem(title: "About TextTank", action: #selector(about))
        app.addItem(
            title: "Settings…", action: #selector(SettingsController.showSettings(_:)), keyEquivalent: ",",
            target: settings)
        app.addSubmenu(capture.menu(toggleTarget: self))
        app.addItem(
            title: "Install tt Command-Line Tool…", action: #selector(installCommandLine(_:)), keyEquivalent: "",
            target: self)
        app.addItem(.separator())
        // The standard application items. AppKit fills the Services menu.
        let services = NSMenu(title: "Services")
        NSApp.servicesMenu = services
        app.addSubmenu(services)
        app.addItem(.separator())
        app.addItem(title: "Hide TextTank", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(
            title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h",
            modifiers: [.command, .option])
        app.addItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        app.addItem(title: "Quit TextTank", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return app
    }

    /// Opening, saving, encodings and the files of the workspace (DS-26).
    private func fileMenu() -> NSMenu {
        let file = NSMenu(title: "File")
        file.addItem(title: EditorToolbarCommand.new.title, action: EditorToolbarCommand.new.action, keyEquivalent: "n")
        file.addItem(
            title: EditorToolbarCommand.open.title, action: EditorToolbarCommand.open.action, keyEquivalent: "o")
        file.addItem(workspaceBrowser.menuItem(.quickOpen))
        let recent = NSMenu(title: "Open Recent")
        recent.delegate = recentDocumentsMenu
        file.addSubmenu(recent)
        file.addItem(.separator())
        file.addItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(
            title: EditorToolbarCommand.save.title, action: EditorToolbarCommand.save.action, keyEquivalent: "s")
        file.addItem(title: "Save As…", action: #selector(NSDocument.saveAs(_:)), keyEquivalent: "S")
        let document = file.addSubmenu(titled: "Document")
        document.addItem(title: "Rename…", action: #selector(EditorWindowController.renameOpenDocument(_:)))
        document.addItem(
            title: Strings.text("title.command", "Suggest a Title…"),
            action: #selector(EditorWindowController.suggestTitle(_:)))
        document.addItem(title: "Move To…", action: #selector(EditorWindowController.moveOpenDocument(_:)))
        document.addItem(title: "Duplicate Document", action: #selector(EditorWindowController.duplicateAsUntitled(_:)))
        document.addItem(
            title: Strings.text("openCopy.command", "Open as Copy…"), action: #selector(openAsCopy(_:)), target: self)
        document.addItem(
            title: Strings.text("openWith.command", "Open With…"),
            action: #selector(EditorWindowController.openWith(_:)))
        document.addItem(title: "File Information", action: #selector(EditorWindowController.showFileInformation(_:)))
        document.addItem(
            title: Strings.text("tags.command", "Finder Tags…"),
            action: #selector(EditorWindowController.editFinderTags(_:)))
        document.addItem(
            title: Strings.text("reading.command", "Reading Statistics…"),
            action: #selector(EditorWindowController.showReadingStatistics(_:))
        ).toolTip = Strings.text("reading.help", "Count words in a selection or document up to 2 MiB.")
        document.addItem(
            title: Strings.text("pdf.publish.command", "Publish PDF…"), action: #selector(TextDocument.publishPDF(_:)))
        document.addItem(
            title: Strings.text("portable.command", "Export Standalone HTML…"),
            action: #selector(EditorWindowController.exportStandaloneHTML(_:)))
        document.addItem(
            title: Strings.text("scan.command", "Scan from iPhone…"),
            action: #selector(EditorWindowController.scanPage(_:)))
        file.addItem(title: "Save Copy…", action: #selector(TextDocument.saveCopy(_:)))
        file.addItem(
            title: "Append Selection to File…", action: #selector(EditorWindowController.appendSelectionToFile(_:)))
        automations.saveAllShortcutItem = file.addItem(
            title: "Save All", action: #selector(NSDocumentController.saveAllDocuments(_:)), fallback: .saveAll)
        file.addItem(title: "Revert to Saved…", action: #selector(NSDocument.revertToSaved(_:)))
        file.addItem(.separator())
        // The encoding names the status bar shows, never the stored identifier (DS-24).
        let reload = file.addSubmenu(titled: "Reload with Encoding")
        for value in FileEncoding.allCases {
            reload.addItem(
                title: "\(value.displayName)…", action: #selector(TextDocument.reloadEncoding(_:)),
                representedObject: value.rawValue)
        }
        let convert = file.addSubmenu(titled: "Convert to Encoding")
        for target in FileFormat.convertTargets {
            convert.addItem(
                title: target.title, action: #selector(TextDocument.convertEncoding(_:)),
                representedObject: target.code)
        }
        file.addItem(.separator())
        file.addItem(title: "Read Only", action: #selector(TextDocument.toggleReadOnly(_:)))
        let external = file.addSubmenu(titled: "External Changes")
        external.addItem(title: "Check for External Changes", action: #selector(TextDocument.checkExternalChanges(_:)))
        external.addItem(title: "Review Changed Files…", action: #selector(AppDelegate.reviewConflicts(_:)))
        external.addItem(workspaceBrowser.menuItem(.monitor))
        external.addItem(workspaceBrowser.menuItem(.reloadMonitored))
        let share = file.addSubmenu(titled: "Share")
        share.addItem(SourceAction.share.item())
        let review = share.addItem(
            title: Strings.text("share.review.command", "Review Selection Before Sharing…"),
            action: #selector(EditorWindowController.reviewSelectionForSharing(_:)))
        review.toolTip = "Review and redact a local copy of up to 256 KiB before sharing."
        share.addItem(
            title: Strings.text("draftMessage.command", "Draft Email from Selection…"),
            action: #selector(EditorWindowController.draftMessage(_:)))
        share.addItem(SourceAction.dragExcerpt.item())
        share.addItem(title: EditorToolbarCommand.share.title, action: EditorToolbarCommand.share.action)
        share.addItem(
            title: Strings.text("output.share.pdf", "Share Preview as PDF…"),
            action: #selector(EditorWindowController.sharePreviewPDF(_:)))
        share.addItem(
            title: Strings.text("output.share.rich", "Share Formatted Selection…"),
            action: #selector(EditorWindowController.shareFormattedSelection(_:)))
        share.addItem(
            title: Strings.text("promise.command", "Drag Selection as File…"),
            action: #selector(EditorWindowController.dragSelectionFile(_:)))
        file.addItem(.separator())
        let workspaceFiles = file.addSubmenu(titled: "Workspace")
        workspaceFiles.addItem(workspaceBrowser.menuItem(.quickLook))
        workspaceFiles.addItem(workspaceBrowser.createItem())
        workspaceFiles.addItem(workspaceBrowser.menuItem(.addFolder))
        workspaceFiles.addItem(workspaceBrowser.recentFilesMenuItem())
        workspaceFiles.addItem(.separator())
        workspaceFiles.addItem(
            title: "Save Session Snapshot…", action: #selector(WorkspaceController.saveSession(_:)), target: workspace)
        workspaceFiles.addItem(
            title: "Open Session Snapshot…", action: #selector(WorkspaceController.openSession(_:)), target: workspace)
        workspaceFiles.addItem(title: "Named Workspaces…", action: #selector(manageNamedWorkspaces(_:)), target: self)
        workspaceFiles.addItem(
            title: Strings.text("collection.command", "Smart Collections…"),
            action: #selector(showSmartCollections(_:)), target: self)
        file.addItem(.separator())
        file.addItem(title: "Page Setup…", action: #selector(NSDocument.runPageLayout(_:)))
        file.addItem(title: "Print…", action: #selector(NSDocument.printDocument(_:)), keyEquivalent: "p")
        return file
    }

    /// Everything that changes the text or the selection, grouped by what the command acts on.
    private func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        // This delegate names the action in Undo and Redo, which stay direct children of Edit.
        edit.delegate = self
        for (command, action) in [
            (EditorCommand.undo, NSSelectorFromString("undo:")), (.redo, NSSelectorFromString("redo:"))
        ] {
            edit.addItem(
                title: command.title, action: action, keyEquivalent: command.defaultMenuShortcut,
                representedObject: command.rawValue)
        }
        edit.addItem(.separator())
        for (command, action) in [
            (EditorCommand.cut, #selector(NSText.cut(_:))), (.copy, #selector(NSText.copy(_:))),
            (.paste, #selector(NSText.paste(_:)))
        ] {
            edit.addItem(
                title: command.title, action: action, keyEquivalent: command.defaultMenuShortcut,
                representedObject: command.rawValue)
        }
        let copyOptions = edit.addSubmenu(titled: "Copy Options")
        copyOptions.addItem(SourceAction.localCopy.item())
        copyOptions.addItem(PreviewFormattedProse.menuItem())
        copyOptions.addItem(.separator())
        copyOptions.addItem(SourceAction.collect.item())
        copyOptions.addItem(SourceAction.excerpts.item())
        copyOptions.addItem(.separator())
        copyOptions.addItem(SourceAction.lineLink.item())
        copyOptions.addItem(SourceAction.rangeLink.item())
        copyOptions.addItem(SourceAction.symbolLink.item())
        copyOptions.addItem(
            title: "Copy Link to Heading", action: #selector(EditorWindowController.copyLinkToHeading(_:)))
        copyOptions.addItem(.separator())
        let pathItem = copyOptions.addItem(
            title: TabCommand.copyPathAs.title, action: #selector(performTabCommand(_:)),
            target: self, representedObject: TabCommand.copyPathAs.rawValue)
        pathItem.identifier = NSUserInterfaceItemIdentifier("tabs.command.copyPathAs")
        edit.addSubmenu(automations.pasteThroughMenu())
        edit.addItem(
            title: EditorCommand.selectAll.title, action: #selector(NSText.selectAll(_:)),
            keyEquivalent: EditorCommand.selectAll.defaultMenuShortcut,
            representedObject: EditorCommand.selectAll.rawValue)
        edit.addItem(.separator())
        let lines = edit.addSubmenu(titled: "Lines")
        for value: EditorCommand in [
            .duplicateLine, .deleteLine, .transposeLine, .moveLineUp, .moveLineDown, .joinLines
        ] { lines.addCommand(value) }
        lines.addItem(.separator())
        for value: EditorTransform in [
            .sortAscending, .sortDescending, .sortCaseInsensitive, .sortLocalized, .sortLength
        ] { lines.addTransform(value) }
        lines.addTransform(.numericAscending)
        lines.addTransform(.numericDescending)
        lines.addItem(.separator())
        for value: EditorTransform in [.reverseLines, .uniqueLines, .removeEmptyLines] { lines.addTransform(value) }
        lines.addTransform(.unwrapParagraphs)
        let whitespace = edit.addSubmenu(titled: "Indentation and Whitespace")
        whitespace.addCommand(.indent)
        whitespace.addCommand(.unindent)
        whitespace.addItem(.separator())
        whitespace.addTransform(.trimLeading)
        whitespace.addCommand(.trimTrailing)
        whitespace.addTransform(.trimBoth)
        whitespace.addItem(.separator())
        whitespace.addTransform(.tabsToSpaces)
        whitespace.addTransform(.indentationToTabs)
        whitespace.addTransform(.spacesToTabs)
        whitespace.addItem(.separator())
        whitespace.addTransform(.cleanPDFText)
        let letterCase = edit.addSubmenu(titled: "Convert Case")
        letterCase.addCommand(.upper)
        letterCase.addCommand(.lower)
        letterCase.addTransform(.titleCase)
        letterCase.addTransform(.sentenceCase)
        letterCase.addTransform(.capitalizeLines)
        letterCase.addTransform(.invertCase)
        let comments = edit.addSubmenu(titled: "Comment")
        for comment in CommentCommand.allCases {
            comments.addItem(
                title: comment.title, action: #selector(EditorWindowController.comment(_:)),
                fallback: comment.defaultMenuShortcut, representedObject: comment.rawValue)
        }
        let selection = edit.addSubmenu(titled: "Selection")
        for value: EditorCommand in [
            .rectangularSelection, .streamSelection, .addNextOccurrence, .selectAllOccurrences,
            .clearAdditionalSelections, .duplicateSelection
        ] { selection.addCommand(value) }
        for command in StructureSelectionCommand.allCases {
            selection.addItem(
                title: command.title, action: #selector(EditorWindowController.changeStructureSelection(_:)),
                keyEquivalent: "", representedObject: command.rawValue)
        }
        selection.addItem(.separator())
        selection.addItem(title: "Column Insert / Number…", action: #selector(EditorWindowController.columnInsert(_:)))
        selection.addItem(.separator())
        let speech = selection.addSubmenu(titled: Strings.text("speech.title", "Speech"))
        speech.addItem(
            title: Strings.text("speech.start", "Speak Selection"),
            action: #selector(EditorWindowController.speakSelection(_:)))
        speech.addItem(
            title: Strings.text("speech.pause", "Pause Speaking"),
            action: #selector(EditorWindowController.pauseSelectionSpeech(_:)))
        speech.addItem(
            title: Strings.text("speech.resume", "Resume Speaking"),
            action: #selector(EditorWindowController.resumeSelectionSpeech(_:)))
        speech.addItem(
            title: Strings.text("speech.stop", "Stop Speaking"),
            action: #selector(EditorWindowController.stopSelectionSpeech(_:)))
        speech.addItem(.separator())
        speech.addItem(
            title: Strings.text("speech.follow", "Highlight Spoken Sentence"),
            action: #selector(EditorWindowController.toggleSpeechHighlight(_:)))
        selection.addItem(
            title: EditorWindowController.lookupTitle, action: #selector(EditorWindowController.lookUpSource(_:))
        ).toolTip = EditorWindowController.lookupHelp
        selection.addItem(SourceAction.detection.item())
        selection.addItem(SourceAction.mapAddress.item())
        selection.addItem(SourceAction.translation.item())
        let deletion = edit.addSubmenu(titled: "Delete")
        for value: EditorCommand in [.deleteWordLeft, .deleteWordRight, .deleteLineLeft, .deleteLineRight] {
            deletion.addCommand(value)
        }
        let endings = edit.addSubmenu(titled: "Line Endings")
        for mode in ["LF", "CRLF", "CR"] {
            endings.addItem(
                title: "Convert to \(mode)", action: #selector(EditorWindowController.convertEOL(_:)),
                representedObject: mode)
        }
        edit.addItem(.separator())
        let encodings = utilities.encodeAndDecodeMenu()
        encodings.addItem(.separator())
        encodings.addTransform(.htmlEncode)
        encodings.addTransform(.htmlDecode)
        encodings.addItem(title: "Normalize Unicode…", action: #selector(EditorWindowController.normalizeUnicode(_:)))
        edit.addSubmenu(encodings)
        let format = edit.addSubmenu(titled: "Format Selection")
        format.addItem(utilities.menuItem(.formatJSON))
        format.addItem(utilities.menuItem(.formatXML))
        format.addItem(utilities.menuItem(.formatYAML))
        edit.addItem(title: "Format Document", action: #selector(RunController.formatDocument(_:)), target: runner)
        edit.addItem(.separator())
        let spelling = edit.addSubmenu(titled: "Spelling")
        spelling.addItem(SourceAction.spellSelection.item())
        spelling.addItem(SourceAction.spellDocument.item())
        spelling.addItem(
            title: "Next Spelling Issue…", action: #selector(EditorWindowController.nextSpellingIssue(_:)),
            fallback: MenuShortcut(";", [.command]))
        spelling.addItem(title: "Stop Checking Spelling", action: #selector(EditorWindowController.stopSpelling(_:)))
        spelling.addItem(
            title: Strings.text("proof.command", "Proofreading Language…"),
            action: #selector(EditorWindowController.chooseProofreadingLanguage(_:)))
        spelling.addItem(
            title: Strings.text("live.toggle", "Check Prose While Typing"),
            action: #selector(EditorWindowController.toggleLiveSpelling(_:)))
        spelling.addItem(
            title: Strings.text("live.next", "Next Underlined Word"),
            action: #selector(EditorWindowController.nextLiveSpellingIssue(_:)))
        spelling.addItem(
            title: Strings.text("grammar.command", "Review Grammar…"),
            action: #selector(EditorWindowController.checkGrammar(_:)))
        spelling.addItem(
            title: Strings.text("grammar.stop", "Stop Checking Grammar"),
            action: #selector(EditorWindowController.stopGrammar(_:)))
        let typing = edit.addSubmenu(titled: "Typing")
        typing.addItem(languages.completeWordMenuItem())
        typing.addCommand(.toggleOvertype)
        typing.addItem(
            title: "Auto-Indent on Return", action: #selector(SettingsController.toggleAutoIndent(_:)), target: settings
        )
        typing.addItem(
            title: "Auto-Pair Brackets and Quotes", action: #selector(SettingsController.toggleAutoPair(_:)),
            target: settings)
        typing.addItem(
            title: "Insert Snippet…", action: #selector(SnippetController.insertSnippet(_:)), target: snippets)
        typing.addItem(
            title: Strings.text("links.insert", "Insert Document Link…"),
            action: #selector(EditorWindowController.insertDocumentLink(_:)))
        typing.addItem(
            title: Strings.text("reference.insert.command", "Insert File Reference…"),
            action: #selector(EditorWindowController.chooseFileReference(_:)))
        typing.addItem(
            title: Strings.text("screenshot.command", "Extract Screenshot Text…"),
            action: #selector(EditorWindowController.extractScreenshotText(_:)))
        typing.addItem(
            title: Strings.text("photoTable.command", "Recognize Table…"),
            action: #selector(EditorWindowController.recognizePhotoTable(_:)))
        typing.addItem(
            title: "Manage Snippets…", action: #selector(SnippetController.manageSnippets(_:)), target: snippets)
        typing.addItem(
            title: Strings.text("typing.symbols", "Emoji & Symbols"),
            action: #selector(NSApplication.orderFrontCharacterPalette(_:)),
            target: NSApp)
        // Every transform has a place above; a new case must be given one.
        assert(
            Set(EditorTransform.allCases).isSubset(of: [
                .sortAscending, .sortDescending, .sortCaseInsensitive, .sortLocalized, .sortLength, .reverseLines,
                .uniqueLines, .removeEmptyLines, .trimLeading, .trimBoth, .titleCase, .sentenceCase, .invertCase,
                .numericAscending, .numericDescending, .unwrapParagraphs, .capitalizeLines, .cleanPDFText,
                .tabsToSpaces, .spacesToTabs, .indentationToTabs, .htmlEncode, .htmlDecode
            ]), "an EditorTransform has no Edit menu item")
        return edit
    }

    /// Finding text and moving to a place in the document.
    private func findMenu() -> NSMenu {
        let find = NSMenu(title: "Find")
        // One Find. Command-F opens the find bar in the document window; Find Next, Find Previous
        // and Use Selection for Find share its text with the system find pasteboard. Find and
        // Replace is the window with scopes, regular expressions and results.
        find.addItem(
            title: EditorToolbarCommand.find.title, action: EditorToolbarCommand.find.action, keyEquivalent: "f")
        find.addItem(
            title: Strings.text("preview.find.command", "Find in Preview…"),
            action: #selector(findInRenderedPreview(_:)), keyEquivalent: "", target: self)
        find.addItem(
            title: "Find and Replace…", action: #selector(SearchController.showSearch(_:)), keyEquivalent: "f",
            modifiers: [.command, .option], target: searchController)
        find.addItem(title: "Find Next", action: #selector(findNextShared(_:)), keyEquivalent: "g", target: self)
        find.addItem(
            title: "Find Previous", action: #selector(findPreviousShared(_:)), keyEquivalent: "G", target: self)
        find.addItem(
            title: "Use Selection for Find", action: #selector(EditorWindowController.useSelectionForFind(_:)),
            keyEquivalent: "e")
        find.addItem(
            title: "Find in Folder…", action: #selector(FolderSearchController.showSearch(_:)), keyEquivalent: "F",
            target: folderSearch)
        find.addItem(
            title: Strings.text("annotations.command", "Review Annotations…"),
            action: #selector(manageReviewAnnotations(_:)), target: self)
        find.addItem(
            title: Strings.text("links.find", "Find Backlinks…"),
            action: #selector(EditorWindowController.findBacklinks(_:)))
        find.addItem(
            title: Strings.text("dailyTasks.command", "Daily Tasks…"),
            action: #selector(EditorWindowController.showDailyTasks(_:)))
        find.addItem(
            title: Strings.text("repair.command", "Repair Markdown Links…"),
            action: #selector(EditorWindowController.repairMarkdownLinks(_:)))
        find.addItem(.separator())
        find.addItem(title: "Go to Line…", action: #selector(EditorWindowController.goToLine(_:)), keyEquivalent: "l")
        find.addCommand(.gotoMatchingBrace)
        find.addCommand(.selectMatchingBrace)
        find.addItem(.separator())
        let bookmarks = find.addSubmenu(titled: "Bookmarks")
        for value: EditorCommand in [.bookmarkToggle, .bookmarkNext, .bookmarkPrevious] { bookmarks.addCommand(value) }
        bookmarks.addItem(.separator())
        for value: EditorCommand in [
            .bookmarkCutLines, .bookmarkCopyLines, .bookmarkDeleteLines, .bookmarkInvert, .bookmarkClearAll
        ] { bookmarks.addCommand(value) }
        bookmarks.addItem(.separator())
        bookmarks.addItem(
            title: Strings.text("bookmarks.sets.command", "Named Bookmark Sets…"),
            action: #selector(manageNamedBookmarkSets(_:)), target: self)
        find.addItem(.separator())
        find.addItem(languages.functionListMenuItem())
        find.addItem(
            title: "Workspace Symbols…", action: #selector(showWorkspaceSymbols(_:)), keyEquivalent: "", target: self)
        return find
    }

    /// How the document is shown (DS-D4, DS-D13). Fourteen items at the top level: what a tab
    /// shows, its split, how the text is laid out, zoom, folding and highlighting, the workspace
    /// and the toolbar. A toggle that applies to every editor view is in Show; the next addition
    /// belongs in a submenu too (DS-23).
    private func viewMenu() -> NSMenu {
        let view = NSMenu(title: "View")
        view.addSubmenu(DocumentViewCommands.makeMenu())
        view.addItem(.separator())
        // One toggle with a checkmark: it splits the tab, and closes the split when there is one
        // (DS-22). `closeSplit:` is still an action, with no row of its own.
        view.addItem(title: EditorToolbarCommand.split.title, action: EditorToolbarCommand.split.action)
        view.addItem(.separator())
        view.addItem(title: "Wrap Lines", action: #selector(EditorWindowController.toggleWrap(_:)))
        // Each title completes "Show" (DS-24). The command is the same one, with the same
        // identity, wherever it is named in full: the palette and Settings say "Show Line Numbers".
        let show = view.addSubmenu(titled: ViewMenuTitles.show)
        for value: EditorCommand in [.toggleLineNumbers, .showWhitespace, .toggleEOL] {
            show.addCommand(value, title: ViewMenuTitles.inShow(value))
        }
        show.addItem(
            title: Strings.text("invisible.title", "Invisible Characters"),
            action: #selector(EditorWindowController.toggleInvisibleCharacters(_:))
        ).toolTip = Strings.text(
            "invisible.toggleHelp",
            "Mark direction controls, nonbreaking spaces and zero-width characters in visible rows. Some marks may be omitted."
        )
        show.addItem(.separator())
        show.addItem(
            title: "Indentation Guides", action: #selector(SettingsController.toggleIndentGuides(_:)),
            target: settings)
        show.addItem(
            title: "Current Line Highlight", action: #selector(SettingsController.toggleCurrentLineHighlight(_:)),
            target: settings)
        show.addItem(
            title: Strings.text("paragraph.focus.menu", "Paragraph Focus"),
            action: #selector(SettingsController.toggleParagraphFocus(_:)), target: settings
        ).toolTip = Strings.text("paragraph.focus.help", "A bracket marks the paragraph at the insertion point.")
        show.addItem(
            title: "Matching Braces", action: #selector(SettingsController.toggleBraceHighlight(_:)),
            target: settings)
        show.addItem(.separator())
        show.addItem(title: "Change Bars", action: #selector(SettingsController.toggleChangeBars(_:)), target: settings)
            .toolTip = EditorSettingsApplication.changeBarsHelp
        show.addItem(.separator())
        show.addItem(workspaceBrowser.menuItem(.documentOutline))
        view.addItem(
            title: "Centered Text Column", action: #selector(SettingsController.toggleCenteredColumn(_:)),
            target: settings)
        view.addItem(.separator())
        view.addCommand(.zoomIn)
        view.addCommand(.zoomOut)
        view.addItem(title: "Actual Size", action: #selector(actualSize(_:)), fallback: .actualSize, target: self)
        view.addItem(.separator())
        let folding = view.addSubmenu(titled: "Folding")
        for value: EditorCommand in [
            .foldCurrent, .foldAll, .unfoldAll, .foldLevel1, .foldLevel2, .foldLevel3, .foldLevel4,
            .foldLevel5, .foldLevel6, .foldLevel7, .foldLevel8
        ] { folding.addCommand(value) }
        view.addSubmenu(languages.menu())
        view.addItem(.separator())
        view.addItem(workspaceBrowser.menuItem(.show))
        view.addSubmenu(workspaceWindow.groupCommands.menu(overviewTarget: self))
        view.addItem(.separator())
        view.addItem(
            title: Strings.text("toolbar.show", "Show Toolbar"), action: #selector(NSWindow.toggleToolbarShown(_:)))
        view.addItem(
            title: Strings.text("toolbar.customize", "Customize Toolbar…"),
            action: #selector(NSWindow.runToolbarCustomizationPalette(_:)))
        view.addHiddenAlias(
            title: EditorCommand.zoomIn.title, action: #selector(EditorWindowController.command(_:)),
            key: .zoomInAlternate, target: nil, object: EditorCommand.zoomIn.rawValue)
        return view
    }

    /// Starting a comparison, then reading, merging and exporting it.
    private func compareMenu() -> NSMenu {
        let menu = NSMenu(title: "Compare")
        menu.addItem(
            title: "Compare Two Visible Tabs", action: #selector(CompareService.compareVisibleTabs(_:)),
            target: compare)
        menu.addItem(title: "Compare with Saved Version", action: #selector(TextDocument.compareWithSavedVersion(_:)))
        // DS-D10: the earlier versions kept at each save, and the one command that deletes them.
        menu.addItem(
            title: "Compare with Earlier Version…", action: #selector(TextDocument.compareWithEarlierVersion(_:)))
        compare.addMainItems(to: menu)
        menu.addItem(title: "Clear Local History…", action: #selector(clearLocalHistory(_:)), target: self)
        // DS-23. Keep review beside navigation and the seven display commands together.
        for (group, commands) in [
            (nil as String?, [CompareCommand.previous, .next, .summarizeChanges, .copyComparisonLink]),
            (
                Strings.text("comparison.summary.view", "Comparison View"),
                CompareCommand.viewCommands
            ),
            (nil, [.refresh, .cancel])
        ] {
            menu.addItem(.separator())
            let destination = group.map { menu.addSubmenu(titled: $0) } ?? menu
            for command in commands {
                destination.addItem(
                    title: command.title, action: #selector(CompareController.performCompareCommand(_:)),
                    fallback: command.defaultMenuShortcut, target: command.defaultMenuShortcut == nil ? nil : self,
                    representedObject: command.rawValue)
            }
        }
        menu.addItem(.separator())
        for (title, commands) in [
            ("Merge Changes", CompareCommand.mergeCommands), ("Patch", CompareCommand.patchCommands)
        ] {
            let submenu = menu.addSubmenu(titled: title)
            for command in commands {
                submenu.addItem(
                    title: command.title, action: #selector(CompareController.performCompareCommand(_:)), target: nil,
                    representedObject: command.rawValue)
            }
        }
        return menu
    }

    /// Macros, automations and Run commands, then the utilities that leave the text as it is.
    private func toolsMenu() -> NSMenu {
        let tools = NSMenu(title: "Tools")
        tools.addSubmenu(macros.menu())
        tools.addSubmenu(automations.menu())
        tools.addSubmenu(runner.makeMenu())
        tools.addItem(.separator())
        for utility in UtilityController.inspections {
            tools.addItem(utilities.menuItem(utility))
            if utility == .inspectUnicode {
                tools.addItem(
                    title: Strings.text("invisible.inspect", "Inspect Invisible Characters…"),
                    action: #selector(EditorWindowController.inspectInvisibleCharacters(_:))
                ).toolTip = Strings.text(
                    "invisible.inspectHelp",
                    "List names and UTF-8 byte offsets for invisible characters in visible Source rows.")
            }
        }
        tools.addItem(utilities.numberConversionMenuItem())
        tools.addItem(.separator())
        tools.addSubmenu(utilities.styledTextMenu())
        return tools
    }

    private func windowMenu() -> NSMenu {
        let window = NSMenu(title: "Window")
        NSApp.windowsMenu = window
        window.addItem(
            title: "Next Tab", action: #selector(nextDocumentTab(_:)), keyEquivalent: "\t", modifiers: [.control],
            target: self)
        window.addItem(
            title: "Previous Tab", action: #selector(previousDocumentTab(_:)), keyEquivalent: "\t",
            modifiers: [.control, .shift], target: self)
        window.addItem(title: "Open Documents…", action: #selector(showDocumentTabs(_:)))
        // DS-73: the keyboard route between the window's areas, in one submenu.
        workspaceWindow.areaFocus.addMenuItems(to: window.addSubmenu(titled: WindowAreaFocusController.menuTitle))
        // DS-23: AppKit lists the open windows at the end of this menu, so its own commands must
        // leave room for them. The five commands that close several tabs at once share a
        // submenu; every tab's own menu lists them too. Close Tab stays at this level.
        let several: Set<TabCommand> = [.closeOthers, .closeLeft, .closeRight, .closeGroup, .closeSaved]
        var closeSeveral: NSMenu?
        for section in TabCommandController.sections {
            window.addItem(.separator())
            for command in section where command != .copyPathAs {
                var window = window
                if several.contains(command) {
                    let submenu = closeSeveral ?? window.addSubmenu(titled: "Close Multiple Tabs")
                    closeSeveral = submenu
                    window = submenu
                }
                let item = window.addItem(
                    title: command.title, action: #selector(performTabCommand(_:)),
                    fallback: command.defaultMenuShortcut, target: self,
                    representedObject: command.rawValue)
                item.identifier = NSUserInterfaceItemIdentifier("tabs.command." + command.rawValue)
            }
        }
        window.addItem(.separator())
        window.addItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        window.addItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)))
        window.addHiddenAlias(
            title: "Next Tab", action: #selector(nextDocumentTab(_:)), key: .nextTabAlternate, target: self)
        window.addHiddenAlias(
            title: "Previous Tab", action: #selector(previousDocumentTab(_:)), key: .previousTabAlternate,
            target: self)
        // AppKit can translate Control-Shift-Tab to backtab on the active keyboard layout.
        window.addHiddenAlias(
            title: "Previous Tab", action: #selector(previousDocumentTab(_:)), key: .previousTabBacktab,
            target: self)
        return window
    }

    /// AppKit puts its search field here; it and the Command Palette find any command above.
    private func helpMenu() -> NSMenu {
        let help = NSMenu(title: "Help")
        NSApp.helpMenu = help
        NSApp.registerUserInterfaceItemSearchHandler(TaskHelp.shared)
        help.addItem(title: "TextTank User Guide", action: #selector(openUserGuide(_:)), keyEquivalent: "?")
        help.addItem(title: TaskHelp.command, action: #selector(showTaskHelp(_:)), target: self)
        help.addItem(title: "Welcome to TextTank", action: #selector(openWelcome(_:)))
        help.addItem(title: "TextTank Help (Online)", action: #selector(openOnlineHelp(_:)))
        help.addItem(.separator())
        help.addItem(automations.paletteMenuItem())
        help.addItem(languages.keywordHelpMenuItem())
        return help
    }
}

/// The wording of View > Show (DS-D13). An item there is titled by what is shown, because the
/// submenu already says "Show"; anywhere the command is named on its own it keeps the verb.
enum ViewMenuTitles {
    static let show = "Show"
    /// "Show Line Numbers" is "Line Numbers" under Show.
    static func inShow(_ command: EditorCommand) -> String {
        let title = command.title
        return title.hasPrefix(show + " ") ? String(title.dropFirst(show.count + 1)) : title
    }
    /// The name a command of View > Show has outside that submenu, in the Command Palette for
    /// one: "Show Change Bars". Nil for a command anywhere else.
    static func spokenName(route: [String]) -> String? {
        guard route.count == 3, route[0] == "View", route[1] == show else { return nil }
        return show + " " + route[2]
    }
}

extension NSMenu {
    /// Lists `menu` under its own title.
    fileprivate func addSubmenu(_ menu: NSMenu) {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        addItem(item)
    }
    fileprivate func addSubmenu(titled title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        addSubmenu(menu)
        return menu
    }
    /// An editor command keeps its identifier as its represented object, so shortcuts, macros
    /// and validation find it wherever it is listed.
    fileprivate func addCommand(_ value: EditorCommand, title: String? = nil) {
        let action = #selector(EditorWindowController.command(_:))
        let title = title ?? value.title
        if let fallback = value.extendedMenuShortcut {
            addItem(title: title, action: action, fallback: fallback, representedObject: value.rawValue)
        } else {
            addItem(
                title: title, action: action, keyEquivalent: value.defaultMenuShortcut,
                representedObject: value.rawValue)
        }
    }
    fileprivate func addTransform(_ value: EditorTransform) {
        addItem(
            title: value.title, action: #selector(EditorWindowController.command(_:)),
            representedObject: "transform." + value.rawValue)
    }
    /// A second shortcut for a command that is already listed: hidden, but still answering its key.
    fileprivate func addHiddenAlias(
        title: String, action: Selector, key: MenuShortcut, target: AnyObject?, object: String? = nil
    ) {
        let item = addItem(title: title, action: action, fallback: key, target: target, representedObject: object)
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
    }
}

@MainActor enum SourceAction: CaseIterable {
    case share, dragExcerpt, localCopy, collect, excerpts, lineLink, rangeLink, symbolLink, spellSelection,
        spellDocument

    case detection

    case mapAddress

    case translation

    func item() -> NSMenuItem {
        let title: String, action: Selector, help: String
        switch self {
        case .share:
            title = "Share Selection…"
            action = #selector(EditorWindowController.shareSelection(_:))
            help = "Choose where to share only the selected text."
        case .dragExcerpt:
            title = Strings.text("share.excerpt.command", "Drag Excerpt…")
            action = #selector(EditorWindowController.dragExcerpt(_:))
            help = "Drag a copy of up to 32 KiB of selected text with its formatting."
        case .collect:
            title = Strings.text("excerpts.add", "Add to Excerpts")
            action = #selector(EditorWindowController.collectExcerpt(_:))
            help = Strings.text(
                "excerpts.addHelp", "Keep one selection until removed or you quit. Up to 64 excerpts and 64 KiB total.")
        case .excerpts:
            title = Strings.text("excerpts.review", "Collected Excerpts…")
            action = #selector(EditorWindowController.reviewExcerpts(_:))
            help = Strings.text("excerpts.reviewHelp", "Arrange, clear or insert excerpts without using the clipboard.")
        case .localCopy:
            title = "Copy for This Mac Only"
            action = #selector(EditorWindowController.copyForThisMacOnly(_:))
            help = "Other apps on this Mac can still read the clipboard."
        case .detection:
            title = Strings.text("detection.command", "Detect Useful Information…")
            action = #selector(EditorWindowController.detectInformation(_:))
            help = Strings.text(
                "detection.scope", "Review dates, phone numbers, addresses and links in selected prose.")
        case .mapAddress:
            title = Strings.text("mapAddress.command", "Map an Address…")
            action = #selector(EditorWindowController.mapAddress(_:))
            help = Strings.text("mapAddress.scope", "Check the selected address before sending it to Apple Maps.")
        case .translation:
            title = Strings.text("translation.command", "Translate Selection…")
            action = #selector(EditorWindowController.translateSelection(_:))
            help = Strings.text(
                "translation.scope", "Review a translation before copying, creating a draft or replacing selected text."
            )
        case .spellSelection:
            title = "Check Spelling in Selection…"
            action = #selector(EditorWindowController.checkSelectionSpelling(_:))
            help = "Review spelling in the selected text with the Mac spelling checker, up to 1 MB."
        case .spellDocument:
            title = "Check Spelling in Document…"
            action = #selector(EditorWindowController.checkDocumentSpelling(_:))
            help = "Review spelling from the start of this document with the Mac spelling checker, up to 1 MB."
        case .rangeLink:
            title = Strings.text("links.copyRange", "Copy Link to Selection")
            action = #selector(EditorWindowController.copyLinkToRange(_:))
            help = "The link includes the selection’s location and the full local file path."
        case .symbolLink:
            title = Strings.text("links.copySymbol", "Copy Link to Symbol…")
            action = #selector(EditorWindowController.copyLinkToSymbol(_:))
            help = "Choose a heading or declaration. The link includes its name and the full local file path."
        case .lineLink:
            title = "Copy Link to This Line"
            action = #selector(EditorWindowController.copyLinkToThisLine(_:))
            help = "The link includes this Mac’s full file path. Moving the file breaks the link."
        }
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.toolTip = help
        return item
    }
}
