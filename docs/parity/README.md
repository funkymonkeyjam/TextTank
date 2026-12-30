# Capability requirements and dated implementation map

[capabilities.json](capabilities.json) retains all 1,375 reference source surfaces, all 531 seed expressions/dispositions, the specialized parameters/aliases/acceptance cases and 28 additional automation requirements. `completion_claim` remains **false**. The reference surface count is not a deduplicated feature denominator or a completion percentage.

The matrix is the reference, not an exact-parity contract. By the owner's decision of 23 November 2026, TextTank is a close approximation of Notepad++ for familiar editing tasks: a row may be met by a Mac equivalent that is clearer on a Mac, such as a command listed in a different menu (the nine-menu map is DS-D4 in [DESIGN-STANDARDS](../DESIGN-STANDARDS.md)). A difference is recorded in the row; it never removes a working command and never marks an unassessed row complete.

The matrix stores repeated defaults and acceptance templates once. Each requirement row retains its identifier, behavior, source evidence and differences. `scripts/capability_matrix.py` expands a row losslessly: expected behavior defaults to behavior, owner to family, command identifier to row id, and each acceptance case combines its template with its identifier suffix and optional action text. Expanded legacy command-contract and acceptance defaults describe outstanding reference assessment work, not the runtime command allow-list or an instruction to disable existing behavior. Original research inputs and generators remain available in the dated history described in [research provenance](../research/README.md).

The separate `assessments` map lists only reviewed source/check connections. Unmapped requirements remain unassessed. Mapped entries are **partial**, with a source/check-presence scope and a dated source commit/tree; they do not claim every case, Windows equivalence, current GUI behavior or full command coverage. Actual test outcomes belong to the exact candidate's acceptance log/validation record. Update mappings when owning symbols or paths move.

From a source checkout:

```sh
python3 scripts/capability_matrix.py
python3 scripts/capability_matrix.py --expand
python3 scripts/check-docs.py
```

These commands check metadata, actual mapped paths/symbols and local documentation links. They do not execute editor behavior and are deliberately outside the native acceptance suite. The former constant-only parity inventory gate was removed; no native check was removed with it.

## Current dated examples

The map connects external-save conflict and untitled recovery to document/file checks; empty-line removal, EOL conversion, folder search and macro recording to their native mechanisms/checks; and automation rename/Undo to their controller checks. These examples document existing implementation evidence without marking the remaining catalog complete. Read each entry's limits and the snapshot identity before using it.

## Native additions (8 December 2026)

The Apple catalog is separate from the Windows reference rows. Source and focused checks for 001/002 are Sharing.swift, WindowLayoutChecks and ToolbarChecks. For 024 see WorkspaceQuickLook, WorkspaceBrowserChecks and WorkspaceSidebarChecks. For 023 see DuplicateDocument and TextDocument, and for 071/011 see LocalCopy and DocumentOpening. DocumentOpenSaveChecks covers these three. DocumentPinningChecks and DocumentWindowMenuChecks cover the menu inventory. PreviewNativeChecks and WorkspaceSidebarChecks cover contextual availability and focus. WorkspaceBrowserController routes File → Workspace → Quick Look Saved File to the focused file list. These links add no reference parity or live service claim.

## Native document safety (9 December 2026)

Catalog 021 uses DocumentLocationCommands, DocumentRenameSheet, DocumentRelocation and TextDocument. DocumentOpenSaveChecks covers saved bytes, case-only and Unicode names, stale identity, collision, cancellation, shared Undo, both editor groups and recovery. DocumentPinningChecks and the complete menu fixture retain command coverage. These are native additions, with no change to the reference disposition counts.

Catalog 022 shares 021’s document and menu checks. DocumentRelocation also has a verified-copy path exercised with an injected device boundary in DocumentOpenSaveChecks. The test uses real files and does not claim coverage of every volume.

032 uses SavedVersionDecision, ExternalFileObservation, DuplicateDocument and RecoveryStore. SavedVersionChecks and FileChecks cover the native conflict choices, encoding, stale captures and recovery metadata. 121 uses FileResidency, FolderSearch, FolderReplacement, WorkspaceFileIndex and ReviewSnapshotCapture. FolderSearchChecks and FolderSearchControllerChecks exercise omission reporting and explicit retry. Native provider transitions remain outside the fixture coverage.

## Apple productivity actions (9 December 2026)

Apple catalog 061 maps to MarkdownBlocks, ReminderReview, AutomationController and PreviewCoreChecks. 062 adds RemindersConnector, ReminderChecks and AutomationControllerChecks. 052 maps to TextTankMain, ApplicationBootstrap, CompareService, MergeController and CompareControllerChecks. 051 maps to TextTankMain, AutomationCore, AutomationController, AutomationChecks and AutomationControllerChecks. The Tools menu fixture, Audit29IntentChecks and DocumentPinningChecks retain command identities. DS-107 requires separate review of each native workflow. These native additions leave reference dispositions unchanged.

## Native writing tools (9 December 2026)

Apple 081 maps to TextTankApp/SpellingService.swift, SpellingReview.swift, SpellingPanel.swift, MainMenu.swift and CommandDiscovery.swift. DocumentPinningChecks covers ranges, actions, sheet review, cancellation, Undo, macros and menu identities. WorkspaceSidebarChecks covers source context. 081 covers explicit checks.

Apple 083 and 082 (12 December 2026, DS-107) extend these paths through Proofreading.swift, LiveSpelling.swift, TextDocument.swift, DocumentStructure.swift, ReadingStatistics.swift, MarkdownBlocks.swift, MarkdownInline.swift, TTStructureSnapshot.mm and TTEditor.h/mm. ProofreadingChecks, ProseRangeChecks, LiveSpellingChecks and DocumentPinningChecks cover ephemeral language choices, safe spans, keyboard commands, composition, delayed responses, independent highlights and menu identities. Reference dispositions are unchanged.

Apple 084 (12 December 2026) uses GrammarService.swift, GrammarReview.swift and the shared spelling and prose paths above. GrammarChecks covers sentence offsets, invalid and overlapping results, read-only, cancellation, Undo and Redo. DS-107 includes both appearances and keyboard review.

Apple 041 maps to NamedWorkspace, NamedWorkspaceOpen, NamedWorkspacePanel, NamedWorkspaceCommands, WorkspaceBrowserCore, WorkspaceBrowserController, FolderSearchController and PreviewWebSecurity. See AutomaticSessionChecks, DocumentPinningChecks, TabIntegrationNativeChecks, FolderSearchControllerChecks, PreviewNativeChecks and WorkspaceBrowserChecks for the reference-only storage, native interaction, safe merge, inert search and residency checks.

## Apple editing and keyboard access

Apple 091 and 092 map to the pinned Cocoa accessibility and text-input patches and native BridgeChecks. Apple 095 maps to PreviewMarkdownEditor, PreviewNativeChecks and the existing tab-group and Compare native checks. Apple 053 maps to TextServices, EditorWindowController and DocumentOpenSaveChecks. Physical assistive technology, third-party input methods and the behavior of individual external service providers require separate verification.

## Apple file workflows

125 maps to the existing native safe Save and DocumentRelocation. The metadata fixture in DocumentOpenSaveChecks covers Finder tags, binary extended attributes, POSIX mode and Finder alias resolution. 026 and 029 map to FileInformation, FileWriteRestriction, TextDocument, DocumentWindowMenuChecks and DocumentOpenSaveChecks. 027 maps to WorkspaceWindowController and the private proxy pasteboard checks. 038 maps to MissingDocument, ExternalFileObservation, DocumentLocationCommands and DocumentOpenSaveChecks. ExternalFileObservationChecks and ExternalFileWatchChecks exercise the missing-path status action.

122 extends the File Information command shared with 026 and 029. FileAvailability and FileInformationMetadata in FileInformation.swift use FileResidency.swift and the probe pool in WorkspaceQuickOpen.swift. DocumentWindowMenuChecks.swift covers the provider states, denial, unknowns, stale responses, actions, announcements, unchanged bytes and Undo. The original Windows matrix is unchanged.

## Apple input, accessibility and windows

Apple catalog items 093, 094, 096, 100, 109 and 110 concern native Mac workflows. The relevant product paths include the Edit → Typing command, the Source display-direction menu, the patched Scintilla layout, editable Preview fields, Compare navigation, workspace tiling and localized presentation. The corresponding checks include BridgeChecks, PreviewNativeChecks, CompareControllerChecks, WorkspaceSidebarChecks, WindowLayoutChecks and the packaged string-catalog checks. Microphone input, assistive hardware and multi-display arrangements require separate observations.

## Apple collection and outgoing text

007 maps to AppendFavorites, AppendSelection and TextDocument. 008 maps to DragExcerpt and TTEditor. 004 and 010 map to MergeController, ShareReview and Sharing. 136 maps to RunController and the bounded selection reader in TTEditor. The native regression checks are WindowLayoutChecks, BridgeChecks, MergeControllerChecks and RunControllerChecks. The menu inventory is recorded in DocumentPinningChecks and menu-tree.json.

## Apple links and locations

012 and 055 map to RangeLink, DocumentOpening, TTEditor and the Open at Location App Intent. 013 maps to SymbolLink and the native definition index. DocumentOpenSaveChecks covers strict coordinates and file-local definition resolution. 015 maps to MarkdownDocumentLink, MarkdownHeadingLink and MarkdownDocumentLinkChecks. 046 maps to CopyPathFormat, TabCommands and TabCommandNativeChecks. The native menu fixture retains the existing line link, heading link and Copy File Path.

014 maps to MovedLinks, TextDocument.changeLocation, AppDelegate, RangeLink, SymbolLink and DocumentOpening. MovedLinkChecks and DocumentOpenSaveChecks exercise relocation and existing URL behavior.

016 and 017 share MarkdownLinkIndex, ReferenceSearch and LinkReview. RepairPlan and LinkRepair handle the reviewed edits. Coverage includes PreviewCoreChecks, ReferenceSearchChecks, BacklinkPanelChecks, RepairPlanChecks, LinkRepairChecks and RepairPanelChecks. Test with a local folder, renamed target, edited tab and unopened source.

## Workspace navigation

042 maps to NamedWorkspace, NamedWorkspacePanel and AutomaticSessionChecks. 044 maps to WorkspaceBrowserCore, WorkspaceBrowserController, WorkspaceBrowserChecks and WorkspaceSidebarChecks. 045 maps to CreateBeside and WorkspaceSidebarChecks. 048 maps to TabOverview, TabGroupCore, TabGroupCoreChecks and TabGroupNativeChecks. 018 maps to NamedBookmarkSets, NamedBookmarkPanel, RangeLink and DocumentOpenSaveChecks. These Mac additions retain the existing per-capability parity requirements.

## Recovery, versions and changed files (Batch 11)

031 maps to TextTankApp/ConflictQueue.swift, ExternalFileObservation and AppDelegate. ConflictQueueChecks opens the queue and covers clones, stale disk and editor state, background Keep Both, reload cancellation, focus and dismissal during a check. 036 maps to CompareService/CompareProvenance, CompareController.sourceHeading and MergeController; CompareProvenanceChecks reads native headings and editor accessibility names, checks the destination while a pair becomes stale, and uses Refresh with a fixed history side. 033 maps to TextTankApp/RecoveryReview.swift and AppDelegate's launch prompt; RecoveryReviewChecks drives the panel and covers strict legacy decoding, timestamps, source identity, changed generations, cancellation, read-only comparison and ordinary recovery. 034 and 035 map to EarlierVersionsPanel, CompareService and LocalHistoryStore’s reviewed list, read and naming paths in PrivateFileStore. VersionHistoryNamingChecks drives native controls for the retention boundary, mixed historical encodings, first-change navigation, busy-store responsiveness, stale rows, naming, exact copy, an existing destination, concurrent creation, source relocation and cancellation. LocalHistoryChecks retains the live comparison and selective-restore checks. Physical assistive technology, provider-backed files and real crash states remain outside these checks.

## Reviewed paste and file references (Batch 12)

073 maps to MarkdownWebLinkPaste and ReviewedPaste. 072 maps to PasteRepresentation, MarkdownTablePaste and ReviewedPaste. 074 maps to TTEditor, EditorWindowController and MarkdownFileReference. PreviewNativeChecks exercises private pasteboards and a disposable file, and DocumentPinningChecks retains menu identities. These native additions do not change the reference dispositions.

## Markdown Reader preferences (103)

103 maps to the Previews section in SettingsController, MarkdownReaderPreferences in SettingsCore, PreviewCoordinator, PreviewWebPresenter and the bundled Preview stylesheet. DesignSettingsChecks covers controls, persisted choices and resets. PreviewCoreChecks covers legacy and unknown defaults. PreviewNativeChecks drives in-place reflow, scroll, focus, collapsed sections, keyboard code scrolling and the Source and non-Markdown boundaries. These Mac additions retain the reference dispositions.

106 maps to the Preview scope of EditorFindBar, PreviewCoordinator, the isolated Markdown find script and PreviewTableFind. PreviewNativeChecks covers the shared menu and Source Find route, view and keyboard restoration, revision and query changes, and selected-row and Source-scroll preservation when a table match is revealed.


116 and 117 map to DocumentPrinting, PrintWebPage, PDFPublicationPage, NavigablePDF and the File menu. DocumentChecks covers the Source layout, paper width, line numbers and compatibility path. PreviewNativeChecks covers the detached print snapshot and table presentation. The exact-candidate record covers the system panels, paginated output and PDF destinations.

## Table tools (12 December 2026)

Apple 111, 114 and 113 map to TableReview, TableReviewSheet, TableReviewChecks and PreviewNativeChecks. Apple 112 maps to MarkdownTableSource, PreviewMarkdownEditor and MarkdownBlockPasteChecks. ViewMenuChecks verifies the Review Table command. These are Mac additions. Destination-specific interpretation requires a separate receiver check.

## Reading and navigation (12 December 2026)

| Apple ID | Behavior and source | Checks |
| --- | --- | --- |
| 105 | ReadingStatistics, MarkdownBlocks, MarkdownInline and ReadingStatisticsSheet count bounded source prose on demand. | PreviewCoreChecks and PreviewNativeChecks cover context, exclusions, selection direction, keyboard scope, cancellation and unchanged history. |
| 101 | DocumentOutline, DocumentStructure and WorkspaceBrowserController show indexed headings and symbols with revision-checked jumps. | WorkspaceSidebarChecks and ViewMenuChecks cover disclosure, groups, caret, keyboard, size limits and menu placement. |
| 107 | CommandDiscovery, ChoicePanel, EditorToolbar, SettingsController and SettingsShortcutsPane reveal a shortcut by stable identifier. | DesignSettingsChecks and ToolbarChecks cover filters, keyboard navigation, overflow, pending changes and preference integrity. |

The dated additions use DS-D11, DS-D13, DS-20–25, DS-30, DS-42, DS-67, DS-70–73, DS-90, DS-97, DS-100–101 and DS-107. The reference matrix keeps its original scope.

## Writing and Help (12 December 2026)

- 108 · Local task guidance and current assignments. `Sources/TextTankApp/TaskHelp.swift`, `Sources/UI/ChoicePanel.swift`, `Sources/TextTankApp/MainMenu.swift` and the document menu checks. DS-20–25, 67, 70–73, 84, 97, 107.
- 104 · Source paragraph focus. `Sources/EditorBridge/TTEditor.mm`, `Sources/TextTankApp/EditorSettingsApplication.swift`, `Tests/BridgeChecks.mm` and `Tests/ViewMenuChecks.swift`. DS-D13, 20–25, 60–63, 70–73, 90, 100–101, 107.
- 102 · Reviewed section moves. `Sources/Preview/MarkdownSectionMove.swift`, `Sources/Workspace/DocumentOutline.swift`, `Sources/Workspace/SectionMoveReview.swift`, `Tests/PreviewCoreChecks.swift` and `Tests/WorkspaceSidebarChecks.swift`. DS-21–24, 43, 67, 70–73, 90–92, 97, 100–101, 107.

## Sharing and portable output (12 December 2026)

- 003 · Review a Markdown PDF or selected formatted prose before choosing a service. `Sources/TextTankApp/RenderedShare.swift`, `Sources/TextTankApp/DocumentPrinting.swift`, `Sources/TextTankApp/Sharing.swift`, `Sources/Preview/PreviewFormattedProse.swift` and `Tests/PreviewNativeChecks.swift`. DS-20–25, 42–45, 52, 67, 70–74, 97, 100–101, 106–107.
- 075 · Drag or save a new UTF-8 file from a Source selection. `Sources/TextTankApp/SelectionFile.swift`, `Sources/TextTankApp/DragExcerpt.swift` and `Tests/WindowLayoutChecks.swift`. DS-20–25, 42–45, 52, 67, 70–74, 90, 97, 107.
- 118 · Review and save an offline Markdown page. `Sources/TextTankApp/StandaloneExport.swift`, `Sources/Preview/StandaloneHTML.swift`, `Sources/Preview/MarkdownRenderer.swift`, `Sources/Preview/MarkdownInline.swift`, `Tests/PreviewCoreChecks.swift` and `Tests/PreviewNativeChecks.swift`. DS-20–25, 42–45, 52, 67, 70–74, 84, 97, 100–101, 107.
- Shared command coverage · `Sources/TextTankApp/MainMenu.swift`, `Sources/TextTankApp/CommandDiscovery.swift` and `Tests/DocumentPinningChecks.swift`.
- JSON preview maintenance · `Sources/Preview/PreviewCoordinator.swift`, `Sources/Preview/PreviewPane.swift`, `Sources/Preview/PreviewOutlinePresenter.swift` and the wide tree fixture in `Tests/PreviewNativeChecks.swift`. DS-70–74, 100–101, 107.

## File discovery (12 December 2026)

025 maps to FinderTags, FinderTagSheet, FileInformation, WorkspaceBrowserController and FolderReplacement. FinderTagChecks, DocumentPinningChecks, WorkspaceBrowserChecks and SearchReplacementChecks cover tag changes, menu identity, sidebar scope and the replacement Undo guard. Retain the 125 safe Save and rename fixture.

047 maps to FileFilters, FileFilterSheet, FolderSearch, FolderSearchFilters, FolderSearchController and FolderReplacement. FolderSearchChecks, FolderSearchControllerChecks and SearchReplacementChecks exercise filter intersections, saved definitions, keyboard use, result invalidation and changed metadata.

043 maps to SmartCollection, CollectionMonitor, SmartCollectionsPanel, CollectionEditor and WorkspaceBrowserController. CollectionInventoryChecks, CollectionMonitorChecks and CollectionPanelChecks cover scoped inventory, external changes, event coalescing, inactivity, stale identity, live selection and saved definitions.

## Local storage and privacy (13 December 2026)

134 maps to Documents/PrivateFileStore.swift (StorageUsage) and Documents/SettingsController.swift. LocalHistoryChecks covers metadata boundaries, logical size, cancellation and preservation. DesignSettingsChecks covers discovery, partial results, announcements, keyboard dismissal and focus. This Files pane action adds no editor command or shortcut.

135 maps to Connectors/RemindersConnector.swift and Documents/SettingsController.swift. ReminderChecks covers status mapping and explicit first consent. DesignSettingsChecks covers discovery, refresh, alternative routes, keyboard use and isolated failures. No new editor command, grant or entitlement.

133 maps to WorkspaceBrowserCore, WorkspaceBrowserController, SettingsController, DocumentOpening, TextDocument, EditorServices, EditorGroupSurface and RecentDocumentsMenu. WorkspaceBrowserChecks covers saved exclusions, stale choices, local recents and Quick Open. DesignSettingsChecks covers the searchable Files action. WindowLayoutChecks exercises the menu and empty-group generations. DocumentOpenSaveChecks verifies Move, recovery and Undo across a private boundary. These controls add no editor command, shortcut, indexing service or entitlement.

## Source reading and navigation · 13 December 2026

099 maps to SelectionSpeech, SelectionVoice, Proofreading, TextDocument and TTEditor, with SelectionSpeechChecks, SelectionVoiceChecks and BridgeChecks. 085 maps to SourceLookup, TTEditor and SourceLookupChecks plus intercepted bridge presentation. Both use EditorWindowController, MainMenu, CommandDiscovery, DocumentPinningChecks and the nine-menu fixture. 097 maps to SourceRotors, RotorIndex, LanguageServerDocument and TTEditor with SourceRotorChecks and WorkspaceSidebarChecks. DS-107. Native delegate and injected checks do not certify physical gestures, voice quality, provider availability or live VoiceOver.

## Invisible character inspection · 13 December 2026

Apple 137 maps to TTEditor.h/mm, InvisibleCharacters.swift, EditorWindowController.swift, MainMenu.swift and CommandDiscovery.swift. BridgeChecks.mm includes InvisibleCharacterChecks.inc. SourceLookupChecks.swift, DocumentPinningChecks.swift, ViewMenuChecks.swift and the menu fixture exercise command scope, keyboard access, the report and presentation. DS-D13 and DS-107 apply. This native addition leaves reference dispositions unchanged.

## Collected excerpts (080)

Native addition. Sources/TextTankApp/CollectedExcerpts.swift, WorkspaceWindowController, MainMenu, CommandDiscovery and EditorWindowController provide temporary collection and reviewed insertion through Sources/Preview/ReviewedPaste.swift. Tests/PreviewNativeChecks.swift exercises cross-tab ordering, cancellation, exact insertion, stale targets, clipboard isolation and limits. WorkspaceSidebarChecks, DocumentPinningChecks and Fixtures/menu-tree.json cover command access. Clipboard history and saved snippets remain separate requirements.

## Automation test cases (143)

Apple 143 uses RuleTestCase and AutomationLibrary in Sources/Automations/AutomationCore.swift, AutomationController.swift and AutomationStepEditor.swift with CompareService. Tests/AutomationChecks.swift covers local storage and execution. Tests/AutomationControllerChecks.swift drives Edit Rules through manager Save, cancellation and read-only comparison. This native addition leaves the reference matrix unchanged. DS-107 applies.

## Suggest tasks from prose (150)

TextTank can suggest reminders from one selected passage of English meeting notes. It recognizes a limited set of single-line requests, commitments and labels. The editable Reminders review shows the original sentence and requires explicit inclusion, list choice and Send. The local rules can miss tasks or produce incorrect suggestions. No background extraction, automatic scheduling or live service verification is implied.

## Review previous exports (063)

This native addition shares the existing Markdown (061), details (062), prose (150) and automation paths. Sources/Automations/AutomationController.swift routes the list choice and final consent. Sources/Automations/ReminderReview.swift presents PreviousExportReview. Sources/Connectors/RemindersConnector.swift indexes prior attempts and validates a new send under the export lock. Tests/ReminderChecks.swift and Tests/AutomationControllerChecks.swift cover the journal, per-row interaction and isolated delivery. The command catalog and reference matrix are unchanged.

## Portable snippets and rules (128)

Native addition. Sources/Automations/PortableTools.swift owns the format and copy plan. PortableToolStore.swift, PortableToolsReview.swift and AutomationController.swift own guarded storage, review and menu routing. Sources/TextTankApp/AppDelegate.swift protects publication. Sources/Languages/SnippetController.swift preserves manager ownership. Tests/AutomationChecks.swift, Tests/AutomationControllerChecks.swift, Tests/DocumentWindowMenuChecks.swift, Tests/DocumentPinningChecks.swift and Tests/Audit29IntentChecks.swift cover the model, native workflows and command inventory. No change to reference capability dispositions.

## Extract screenshot text (076)

Native addition. Sources/TextTankApp/ScreenshotRecognition.swift and ScreenshotReview.swift handle a chosen image and its review. MainMenu.swift, CommandDiscovery.swift and EditorWindowController.swift expose the command. Sources/Preview/ReviewedPaste.swift owns guarded insertion. Tests/ScreenshotRecognitionChecks.swift, Tests/PreviewNativeChecks.swift, Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json cover synthetic recognition, review, data safety and placement. This addition leaves reference parity claims unchanged. DS-D4, DS-20–26, DS-41–45, DS-70–74, DS-90–92, DS-97 and DS-107 apply.

Apple 149 (14 December 2026) maps to Sources/Compare/ComparisonSummary.swift, ComparisonSummarySheet.swift, CompareController.swift and MergeController.swift, plus Sources/TextTankApp/MainMenu.swift and CommandDiscovery.swift. Tests/CompareControllerChecks.swift covers local selection and navigation, Tests/LocalHistoryChecks.swift checks menu length, Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json pin discoverability, and Tests/MergeControllerChecks.swift preserves separate full-summary sharing. DS-23, DS-44, DS-70–74, DS-90, DS-100 and DS-107 apply.

Apple 070 (15 December 2026) maps Find → Daily Tasks… to Sources/Workspace/DailyTasks.swift, DailyTasksDate.swift, DailyTasksSheet.swift, ReferenceSearch.swift and Sources/Preview/MarkdownBlocks.swift. Tests/DailyTasksChecks.swift covers grouping and navigation, Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json cover command discovery. DS-20–26, 44, 70–74, 90, 97, 100–101, 107.

Apple 119 (15 December 2026) · Review Annotations · ReviewAnnotationsPanel and ReviewAnnotationStore share the range-link validator and private atomic storage. A draft or pending publication prevents termination. The editor’s text and Undo remain independent. Check Tests/ReviewAnnotationsChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 028 (15 December 2026) · Open With · OpenWithFiles validates document bytes and installed app identity. OpenWithReview revalidates the capture. No automatic deletion after launch or Quit. Show Copies in Finder allows manual management after outside editing ends. Check Tests/OpenWithChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 078 (15 December 2026) · Recognize Table · PhotoTable uses Vision document cells with structured coordinates and the bounded screenshot decoder. PhotoTableReview keeps corrections local. PasteInsertion validates the original editor revision, selection, format and encoding before a single replacement. Check Tests/PreviewNativeChecks.swift via scripts/test-preview-ui.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 019 (15 December 2026) · Copy Comparison Link · ComparisonLink and ComparisonLinkSheet separate parsing, consent, version checks and read-only comparison. Links specify the five global display choices. No excerpt, access grant or merge destination is transferred. Check Tests/ComparisonLinkChecks.swift via scripts/test-compare.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 066 (15 December 2026) · Detect Useful Information · DetectionSelection guards local results and checks the selected range again before acting. Check Tests/DetectionChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 067 (15 December 2026) · Map an Address · Reuse DetectionSelection with a user-editable query and an explicit system Maps handoff. Check Tests/MapAddressChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 086 (15 December 2026) · Translate Selection · Apple Translation resources are user-controlled. Revalidate before Copy, New Draft or an approved source edit. Check Tests/TranslationChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 079 (15 December 2026) · Menu Bar Capture · An optional status item uses ordinary untitled drafts and existing recovery. Check Tests/CaptureChecks.swift via scripts/test-documents.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

Apple 142 (15 December 2026) · Reusable Automation Steps · Stable references expand within bounds. Only the outer automation chooses the destination. Check Tests/AutomationChecks.swift and Tests/AutomationControllerChecks.swift via scripts/test.sh. Menu coverage includes Tests/DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json. DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Quotations, email drafts and received copies (006, 068, 009)

16 December 2026 · Native additions. DS-20–26, 41–45, 52, 70–74, 90–97 and 107. No change to reference command identities.

| ID | Workflow | Implementation | Synthetic checks |
|---|---|---|---|
| 006 | Services → Capture Quotation in TextTank… | TextServices.swift, Quotation.swift | DocumentOpenSaveChecks.swift |
| 068 | File → Share → Draft Email from Selection… | MessageDraft.swift | WindowLayoutChecks.swift |
| 009 | Promised attachment or File → Document → Open as Copy… | PromisedFiles.swift, DocumentTabs.swift, TTEditor.mm, PreviewWebPresenter.swift, TextDocument.swift | DocumentWindowMenuChecks.swift, WindowLayoutChecks.swift |

DocumentPinningChecks.swift and Tests/Fixtures/menu-tree.json retain 457 prior actions and account for both File commands. Live third-party behavior requires separate evidence.

## Review many files (144)

Tools → Automations → Review Many Files… maps to AutomationController.swift, AutomationCore.swift, FileAutomationReview.swift, FolderReplacement.swift and FolderReplacementBatch.swift. Recovery uses FolderReplacementHistoryPanel.swift and live document exclusions shared with FolderSearchController.swift. SearchReplacementChecks.swift, FolderSearchControllerChecks.swift and AutomationControllerChecks.swift exercise file safety, recovery and keyboard review. DocumentWindowMenuChecks.swift, DocumentPinningChecks.swift, Audit29IntentChecks.swift and Tests/Fixtures/menu-tree.json cover discovery and ownership of the added action alongside 459 existing actions.

## Suggest a Title (148)

| ID | Command | Implementation | Checks |
| --- | --- | --- | --- |
| 148 | File → Document → Suggest a Title… | TitleSuggestion.swift, TextDocument.swift | WindowLayoutChecks.swift, DocumentPinningChecks.swift |

Mac addition. DS-20–26, 42, 52, 70–74, 90–97, 107. Review the transient name before the ordinary Save command. Model availability and output vary.

## Scan from iPhone (077)

Native addition. Sources/TextTankApp/PhoneScan.swift owns the dedicated receipt and PDF raster. ScreenshotRecognition.swift and ScreenshotReview.swift share 076 recognition and correction. DocumentFactory.swift creates an approved text draft. See Tests/ScreenshotRecognitionChecks.swift, Tests/PreviewNativeChecks.swift, Tests/Fixtures/menu-tree.json and Tests/DocumentPinningChecks.swift. DS-D1–5, DS-D9, DS-20–26, DS-41–45, DS-50–53, DS-60–67, DS-70–74, DS-80–85, DS-90–97 and DS-100–107 apply. No change to reference parity.

## Import a Reminders list (069)

Native addition in Sources/Automations/ReminderImport.swift, AutomationController.swift, Sources/Connectors/RemindersConnector.swift and AppDelegate.swift. Tests/ReminderChecks.swift covers permission and scoped reads. Tests/AutomationControllerChecks.swift covers review, input and cancellation. Tests/DocumentWindowMenuChecks.swift covers discovery. Keep all 462 prior menu actions plus import.

## Mac text replacements (087)

The native Source opt-in maps to TTEditor.mm, SettingsController.swift and EditorSettingsApplication.swift. BridgeChecks.mm exercises input provenance and Undo. LiveSpellingChecks.swift covers context and snippet precedence. DesignSettingsChecks.swift covers discovery and defaults. This adds no menu action.

## Zoom and default apps (29 December 2026)

The Mac equivalents of command.view.zoomin, command.view.zoomout and the keyboard zoom commands use the existing View menu in MainMenu.swift. EditorWindowController+Preview.swift and PreviewPane.swift route these to the active view. TabCommandNativeChecks.swift and PreviewNativeChecks.swift exercise the menu equivalents and pane selection. FileAssociations.swift and DesignSettingsChecks.swift cover system default apps in Settings → Files. This is separate from languages.associations, which selects syntax highlighting. The system may group several extensions or decline a request.

## File association checklist (30 December 2026, DS-107)

Settings → Files → File Associations… uses FileAssociations.swift to group extension aliases, review current handlers and request one verified change per selected content type. DesignSettingsChecks.swift exercises keyboard selection, adding and deduplicating extensions, readback, stale data, a partial result, cancellation, Stop, switching back and focus return.
