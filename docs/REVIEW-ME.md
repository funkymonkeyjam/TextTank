# TextTank — incomplete review build

Native Swift/AppKit, Scintilla Cocoa and Lexilla editor with Carbon Caret branding. This build adds substantial working functionality; **full standard Notepad++ coverage is not complete or certified**. All required behaviors remain in the ledger. No menu count or assertion count is a capability completion percentage.

Repository: https://github.com/funkymonkeyjam/TextTank

Identify the candidate by its source commit/tree and validation record, rather than by a branch or an older review. A work-branch checkout may include changes not yet merged to `main`.

Interface rules: [DESIGN-STANDARDS.md](DESIGN-STANDARDS.md).

## Run

First create a clean, committed review package with `scripts/build.sh`, `scripts/test.sh` and `scripts/package-review.sh` (the commands below). Then, from the repository root:

```sh
./scripts/launch-review.sh
```

This verifies the archive against `SHA256SUMS`, then launches `output/review/TextTank-review.zip` after extraction to a temporary directory outside synced storage. The launch command waits for the application to exit and removes that temporary copy afterward; if its wait is interrupted, it keeps the potentially running copy and prints its location. The package also contains `Launch-TextTank.command`, the application, source/dependency archives, licenses and hashes. `output/review/manifest.json` identifies the packaged commit/tree and archive; `validation.json` records local acceptance and the independently retrieved successful native Actions run on the packaged Git tree, including the checkout, attempt, runner image, Xcode and suite count. Read those candidate-specific records instead of inferring results from an older run.

From an arm64 source checkout with Xcode and Python 3.9 or newer, build before running native suites:

```sh
./scripts/build.sh
./scripts/test.sh
./scripts/test-performance.sh
```

Launch a development build:

```sh
open build/DerivedData/Build/Products/Debug/TextTank.app
```

To package a committed clean source tree:

```sh
./scripts/package-review.sh
(cd output/review && shasum -a 256 -c SHA256SUMS)
```

Build identity is shared by `scripts/env.sh`, the dependency lock and the generator. `CONFIGURATION=Debug` is the default; set `CONFIGURATION=Release` for **each** build, test, performance and package command to exercise the independent optimized engine/app outputs. Only arm64 is supported by this build workflow. Debug and Release Lexilla sources/objects and Scintilla outputs are isolated under `build/vendor/<configuration>/`; changing the configuration cannot reuse the other configuration's objects.

The minimum deployment target is macOS 27.0. Local testing used an arm64 host running macOS 27.0.1; a separate macOS 27.0 host was not tested, so the deployment target is not macOS 27.0 runtime evidence. Ad-hoc signing is for local review and is not notarized public distribution. Initial pinned dependency downloads need network access; ordinary editing and deterministic automations do not need an account or paid service.

## Low-code automation rules

Open Tools → Automations → Manage Automations… → Edit → Edit Rules & Test. The native builder shows an ordered rule list, plain-language rule choices, editable parameters and isolated sample/result panes. Add, duplicate, move and remove rules; use Test Rules before saving. Load Rules offers saved automations, general templates and portable import/export. Its recipe template loads editable rules for the four supplied samples while preserving earlier browser/Markdown cleanup. It changes only the draft until Use These Rules and Save. See [automation guide](AUTOMATION-RULES.md).

## Review walkthrough

Use synthetic scratch files, not personal documents.

1. **Editing and files:** paste `café · ½ cup · 👩🏽‍💻`, save, clone in split view, edit either pane and Undo from the other. Try line transforms, rectangular/multiple selections, Column Insert / Number, language-specific comments, and EOL conversion. Encoding conversion retains text; Reload As reinterprets disk bytes and confirms discarding dirty text. Read Only prevents mutation. Each tab's own close button (and ⌘W) retains native Save/Discard/Cancel review; the toolbar has no separate Close Tab button.
2. **Find:** use Find → Find and Replace…. Select Normal, Extended or Regular expression; test `([a-z]+)=(\d+)` → `$1:$2`, count/results, selection/current/all-open scopes and Undo. Folder search supports explicit saved workspace roots, include/exclude filters and skipped/partial outcomes. Disk replacement is separately confirmed, skips open documents, makes private recovery copies/reports, and reports each file; it is not atomic across files.
3. **Languages:** choose Python, paste a class with a function, open Function List and double-click the symbol. Try keyword completion, syntax font/color settings and synthetic UDL XML import/edit/export. A real ported LexUser handles tested keyword/comment/delimiter cases; complete language/UDL/API semantics are still open.
4. **Workspace:** open the document/folder/recent browser, save/reopen a session snapshot, and explicitly enable Monitor Current File. Monitoring reports changes without replacing editor text. Reload remains explicit and protects dirty buffers. Printing uses a detached representation rather than a second editable model.
5. **Macros and automations:** record a named editing/search macro, play it and Undo. Test repeat/Stop. Create or rename an automation, edit/reorder its rules, choose runtime parameters, and verify labels follow its saved name. Import/open/restore never executes a shell command or connector output.
6. **Recipe:** no recipe automation is installed. Create an automation, load the Recipe ingredient cleanup template with Load Rules and save it. Paste the complete ingredient section and choose that automation from Tools → Automations or the toolbar dropdown: editor output transforms the same document and one Undo restores the original. The toolbar has one Automations drop-down, without individual automation buttons. Favorites are ordered first in that drop-down and editor context menu; the menu bar uses stored order. Customize the standard toolbar from View; New, Open, Save, Find and Clone use the same actions as their menu commands. Click Clone again to return from the split view to one pane. The separate Add to Reminders action still requires choosing/reviewing a destination and explicit Send. **The user confirmed a successful live ingredient transfer.** Additional tests in this run use injected stores; they do not establish live revocation/deleted-list/partial-write behavior. Do not use a personal list for fault tests.
7. **Utilities and Run:** try Base64/URL/quoted-printable/hex/number conversions and styled HTML/RTF export. Add the sample text extension under Run, invoke it on synthetic text, inspect the preview and explicitly Apply. Argv stays separate unless intentional shell mode is configured. Run cancellation/output limits and stale preview guards have focused tests; see `EXTENSIONS-AND-RUN.md`.
8. **Settings and closing:** change a nonconflicting shortcut or indentation setting in Settings, restart and check persistence. The shortcut picker shows the selected command’s current key, keeps edits when switching commands, and Clear Custom Shortcut removes that override. Clearing Duplicate Line restores Command-D; Reset Defaults resets all settings. Invalid saved shortcut entries are listed separately while other settings remain usable; only an explicit Save repairs them and retains the original settings file beside the repaired one. Per-language font name/size are edited in Language Profiles. Status-bar text size is per-view zoom and is not persisted. Exercise dirty close and Quit Save/Discard/Cancel with scratch documents. Earlier Quit-crash repairs and detached-controller regression tests remain in place; the complete physical dialog matrix is not certified by automated tests alone.

## Where things are

A short inventory of features that the walkthrough above does not name, and of where two commands moved.

- **Status bar.** Each field below the active editor does one thing. The position runs Go to Line…; its tooltip holds the document's statistics (lines, characters, bookmarks, text size, wrapping, and the selection). The language opens the language chooser. Indentation (tabs or spaces and width, for this document), encoding (re-read or convert), line endings and the selection (Clear Selection) each open a menu of their own commands. In a narrow window the fields that do not fit are listed in the More menu at the end of the row. A search that runs for more than a moment (the find bar, Find and Replace in a large document, Find in Folder) shows a small progress indicator and a Cancel button beside the message; a message with a follow-up offers it as a button there (Show Changes after a change to many lines).
- **Focus Mode.** Choose View → Editor Groups → Focus Mode, or type “Focus Mode” in the Command Palette. The text uses your centered-column width. The toolbar, tabs and status row disappear. Choose the command again to restore them. Opening a large file shows a small progress window with Cancel. If TextTank cannot confirm a recovery copy, a warning stays above the text until recovery succeeds.
- **Go to Line.** Find → Go to Line… (⌘L), and the position field of the status bar, show one field above the text in the find bar's place. Type a line, or a line and column as 12:4; the valid range is shown beside the field. A valid line is shown as you type without unfolding anything; only Return (or Go) goes there. Escape, Cancel, or moving the keyboard out of the field puts the caret, selection and scroll position back; a click in the text closes the field and the click stands. A line the document does not have says so beside the field and moves nothing.
- **Closing.** The red close button of the window quits TextTank, reviewing unsaved documents first. One tab closes from its own × button, File → Close or ⌘W.
- **Tabs.** Window → Next Tab (⌃⇥), Previous Tab (⌃⇧⇥) and Open Documents…. Closing a tab shows the tab beside it; closing a background tab from its × returns to the tab that was active. Documents open as tabs in one workspace window. Enter full screen using the green window control, switch tabs, then leave full screen and check that the active tab and its edits are still there.
- **Find bar and Find window.** Find → Find… (⌘F) opens the find bar above the text; typing previews matches and shows a count. The bar is one row; the disclosure control at its leading edge shows the Replace row, and Find opens with that row as it was last left (or shown when a replacement is in use). Match case, Whole word and Regex are one segmented control, in words when the bar is wide and as symbols when it is narrow, each with a tooltip. Escape restores an unaccepted selection. Replace changes the selected match and advances. Replace All changes the current document in one Undo. More… opens the panel with the current query, replacement and options. In the panel, Previous, Next, Replace, Replace All and Cancel Search are on the primary row. Choose More for Find All / Count, Bookmark Matches, Mark Matches and Clear Marks. The scope and matching options stay visible. Tab and Shift-Tab move through the visible, enabled controls in panel order, including the actions under More when expanded. Return finds the next match, ⇧Return the previous one, Escape or Done closes it. Find Next (⌘G), Find Previous (⇧⌘G) and Use Selection for Find (⌘E) share its text with the system find pasteboard, and act on the Find and Replace window instead while that window is open. A failed find says “No matches” in the status line. Find → Find and Replace… (⌥⌘F) is a panel: the document's own commands (Save, Encoding, Close Split View) keep working while it has the keyboard, Return in its Find field is Find Next, Escape closes it, and Return on a selected result opens it. Its Mark Matches, Clear Marks and Bookmark Matches buttons highlight or bookmark matches without editing. The bar and the window show one Find text and one replacement as you type in either. Both offer the last ten searches and replacements: the arrow at the end of each window field, the magnifying glass in the bar, or Down Arrow in any of the fields. A new launch starts in Normal mode with an empty Find field. Replace All is disabled once a search has found nothing. A document longer than about 67 million characters is searched in Normal and Extended mode with progress and Cancel; a regular expression there needs a selection and the Selection scope.
- **Find in Folder and Function List.** Return on a selected row opens it, as a double-click does. Escape closes Find in Folder while it is idle.
- **Command Palette and automations.** Help → Command Palette… (⇧⌘P) searches commands across the app, by their menu path or by the menu they were in before the nine-menu bar (typing “Search Compare” or “Language Markdown” still finds them). The best name match is listed first, each row shows the command’s menu and current shortcut, and the five commands run from the palette last lead an empty palette, across launches. Choose Tools → Automations → Run Automation… to search only saved automations. A right-click in the text shows the edit commands followed by the saved automations. Tools → Automations → Review Reminder Export History… lists earlier exports and offers Request Access and Resume Unsent.
- **Languages.** View → Syntax Highlighting → Choose Language…, or the language field of the status bar, opens a chooser: the detected language first, then the last five chosen, then every language by name; type to filter, Return applies, Escape cancels. Languages are shown by their proper names (JSON, INI, Microsoft SQL) in the status bar, the chooser and the menu. View → Syntax Highlighting also lists Plain Text and the languages in alphabetical ranges, with Syntax Style Settings…, Edit Language Profiles… and User-Defined Languages. Help → Show Keyword Help, Edit → Typing → Complete Word and Find → Function List… use the document's language.
- **Workspace.** File → External Changes → Reload Monitored File… is the explicit reload after a reported change. File → Quick Open… (⇧⌘O) finds open documents, recent files and workspace files by name, and offers Add Folder… while the workspace has no folder. File → Workspace holds the folder, recent-file and session snapshot commands; View → Workspace Browser shows or hides the browser, a sidebar docked at the left of the window.
- **Text utilities.** Edit → Encode and Decode holds the conversions that replace the selection, including SAML Decode; Tools holds Inspect Unicode Selection, Validate JSON, Number Conversion… and Export Styled Text.
- **Settings.** TextTank → Settings… includes the appearance override (system, light or dark). ⌘H, ⌥⌘H and ⌘L are application shortcuts and cannot be assigned to an editor command. In Shortcuts, the instruction or selected command appears on its own line above the recording controls.
- **Menu bar.** Nine menus: TextTank, File, Edit, Find, View, Compare, Tools, Window and Help. Edit groups its commands into Lines, Indentation and Whitespace, Convert Case, Comment, Selection, Delete, Line Endings, Encode and Decode, and Typing. Tools holds Macros, Automations and Run Commands. No menu level lists more than twenty commands.
- **Open Recent and dropped files.** File → Open Recent lists recent documents, with Clear Menu. A file dragged from Finder onto the text opens as a document.
- **Save state.** The status line reads Edited from the moment a document changes, then “Edited — recovery copy kept” once the crash-recovery copy is written. It reads Saved only for an unchanged saved document.
- **Confirmations.** Where the first button deletes or replaces something on disk, Return is Cancel and the action needs a click. Settings → Reset Defaults asks first. Saving Settings leaves indentation or wrapping chosen for one document in the status bar as it was.
- **Standard menus.** TextTank → Services, Hide TextTank, Hide Others and Show All; Window → Bring All to Front; Help, whose search field finds any menu command.
- **Window positions.** The workspace window and each tool window reopen where they were left. A tool window that has never been moved opens centred over the workspace window.
- **Editor groups.** With a single group there is no group heading; the tab strip is the first row. Headings appear when a layout has two or four groups.
- **Text size.** View → Actual Size returns a view to the default zoom set in Settings. The status bar shows the size in use, including zoom. A zoom chosen for a tab, or for one pane of a split, is kept in the saved session and comes back with the tab; View → Show Line Numbers, Show Whitespace and Show Line Endings are stored choices that apply to every tab and view.
- **Help documents.** Help → Welcome to TextTank and TextTank User Guide open with line wrapping on, whatever the Wrap setting is.

## Sharing and file shortcuts

Use a synthetic file with unsaved edits. Check File → Share → Share Selection… and Share Document… and cancel before sending. Compare Duplicate Document with Split Tab View by editing and undoing in the new tab. Check that moving focus into the sidebar disables source copy actions. Try File → Workspace → Quick Look Saved File, Space, arrows and Escape from a Workspace Browser file and a Quick Open result. Both preview the saved version. The source context menu and Edit → Copy Options offer Copy for This Mac Only and Copy Link to This Line. The first still permits local readers. The second copies an absolute path. Physical destination delivery, provider residency changes, cross-device clipboard behavior and VoiceOver need separate observation.

## Evidence and repaired findings

Use the exact candidate's `validation.json` and `Evidence/full-acceptance.log` when reviewing a package. In a source checkout the current local records are ignored under `harness/logs/`. Clean start/end source trees and the acceptance-log SHA-256 bind the record; native exit-zero runs without their completion summary are failures. Exported diagnostics normalize known local paths while retaining original/public log hashes. Packaging refuses dirty, mismatched or unrooted source evidence and invalid signed artifacts. A successful build's signature check is immediate; later file-provider metadata or analysis tools can change the on-disk bundle, so package-time verification is required.

The [compact requirement matrix and dated source/check mappings](parity/README.md) replace the stale incremental evidence ledger. [Historical provenance](research/README.md) distinguishes source observations, earlier user-reported runtime observations and current candidate acceptance. Earlier walkthroughs do not certify this candidate's GUI behavior.

Independent reviews found and repaired default shortcut collisions, canonical-Unicode duplicate-line loss, invalid-surrogate regex replacement, shared AppKit field-editor confusion, detached/stale extension application, an old preview applying a newer result, leading-FEFF output loss, corrupt workspace settings overwrite, and discarded folder-replacement outcomes. Additional scope/indicator changes require their own final results rather than inheriting those passes.

Synthetic native performance checks covered 1/10/100 MiB loading, literal find, a replacement and Undo, a 10 MiB long line, and creation of 100 independent buffers. They do not establish physical scroll responsiveness, 100 actual tabs, every search mode, disk/recovery budgets or sustained memory behavior. The observed peak memory includes fixture construction and text verification copies.

## Required gaps and external validation limits

- Reference normalization retains every seed plus discovered dialog/language surfaces, but is not a fully verified behavioral denominator. Official release metadata/hash is recorded; downloaded binary bytes and source/release differences remain unresolved. The same version label covers different source commits.
- Complete encoding/code-page choices, coordinated save fault/race coverage, metadata/recovery/dirty-clone lifetime combinations, monitoring/tail-follow and every tab/window/session variant remain open.
- Search still needs full Windows reference differential tests, uncommon wildcard/locale/word-boundary behavior, true project-file membership, every history/mark/dialog option and broad pathological/performance coverage. A noncooperating external writer can race a final per-file compare/rename; recovery reports do not constitute an automatic recovery UI.
- Advanced editor command variants, full macro command coverage, document-map behavior, all preference/shortcut/context customization, reference toolbar variants and localization remain incomplete. Native toolbar arrangement customization is implemented; running-app customization and VoiceOver tasks remain unverified.
- Imported language configurations are not full semantic tests. Objective-C and internal SearchResult-specific patched lexer factories are not supplied by stock Lexilla. Complex embedded/substyle/UDL nesting/folding/number/lifetime behavior, API-signature completion/call tips and upstream function-list XML semantics remain incomplete or unverified.
- The version 1 text-extension interface is a tested Mac equivalent for explicit text transforms, not the entire Notepad++ plugin event/message ecosystem. Utility reference malformed/binary/options semantics have documented differences in [the utility notes](research/utility-audit.md).
- Live connector failure/retry verification needs a designated scratch Reminders list. User-confirmed success closes only that observed happy path. IME/dead keys, VoiceOver, complete keyboard/light/dark/high-contrast checks and an actual macOS 27.0 host remain unverified; earlier systems and Intel are not supported.

This walkthrough and local checks do not imply a merge, tagged release, public-release certification or full-parity claim. Running-app GUI, VoiceOver and real connector failure scenarios still need explicitly authorized observation.

## Saved document location

With two views of a synthetic edited file, choose File → Document → Rename…. Try Escape, an invalid name, an existing name and a changed extension. Check the path bar, both views, Undo and the original saved bytes. A file opened via a symbolic link or a known online-only placeholder needs a direct local file first. Earlier links still contain the old path.

Choose Move To… on the same file. Cancel, then choose a synthetic folder with a conflicting name. Confirm both files survive. Retry in an empty local folder and verify both views, subsequent Save and recovery. Live cloud transitions, failing hardware and every filesystem’s metadata behavior need separate testing.

## Competing versions and online-only items

Edit a saved scratch file and change it outside the editor. Choose Save, then Keep Both. Check the Disk Copy tab, independent Undo, original edits and unchanged external bytes. Repeat from the external Reload notice. The action uses the 16 MiB comparison and duplication bounds and requires strict decoding. An unreadable or stale version must leave the original intact.

In Find in Folder, check that an unreadable file produces partial results. For an online-only item, use Show in Finder, choose the provider’s download action, then Retry Search. Explicit retry uses the current fields and never repeats a replacement. Verify provider-specific behavior separately. Native automated checks simulate offline state and do not certify a live sync service.

## Apple productivity actions (9 December 2026)

Use the bundled user guide sections Reminders and Finder and Apple Shortcuts. Try a synthetic list with a checked item, a code fence and a nested unchecked item. Edit the proposed reminder and cancel before choosing a list. In Finder, review two saved text files with equal names in different folders and swap the order. In Shortcuts, select a text-only transformation, rename it in Manage Automations and run the saved action again. Test live services only with explicit authorization. Native fixtures exercise the internal paths without creating reminders or configuring a system Quick Action.

## Spelling (DS-20–25, 41–44, 52–53, 67, 70–74, 90, 97, 100, 106–107)

Check one reversed multiline selection with emoji and combining marks from Edit → Spelling. Try Escape, Find Next, a longer replacement, Undo and Redo. Try a read-only tab, a cloned tab, a stale result and Stop while checking. Verify an existing Command-semicolon binding wins. Use an injected dictionary for Learn and Ignore. The live dictionary, language coverage, physical VoiceOver and third-party checker behavior require separate validation.

083 and 082 (DS-60–62, DS-72–73, DS-97, DS-100–101, DS-107). Choose Proofreading Language in Source. Try Mac Setting, Automatic, two installed languages and a reversed passage. Verify Apply, Cancel, expiry on edit, unchanged syntax and shared choices in a clone. Turn on Check Prose While Typing. Compare eligible prose, a Swift comment, a quoted string, Markdown fences, links and identifiers. Check Next Underlined Word with the keyboard, Escape from spelling review, composition and rapid typing. Turn checking off from the other view and verify Find and diagnostics remain.

084. With live checking off, review a repeated word in a complete English sentence. Check the sentence and explanation with the keyboard. Try an explanation without a correction. Try stale selections, unsupported language, Stop, Escape, read-only review, one accepted replacement, Undo and Redo. Grammar results vary by language and Mac. Use synthetic inputs for repeatability.

## Named Workspaces (DS-20–25, 41–45, 52, 67, 70–74, 90–92, 97, 100, 107)

Open File → Workspace → Named Workspaces… by menu and command search. Check Tab and Shift-Tab, Escape, readable names and small frames in both appearances. Save a pinned split, two groups, a search and an untitled edit. Confirm no document text is stored. Check rename, duplicate names, stale definitions, Locate and cancelled and confirmed deletion. Reopen with missing, linked and unavailable files, first into an empty host, then beside edited tabs. Verify Undo, selections and focus. Scroll long results by keyboard. Check that Git marks pause, preview assets stay local, and workspace searches load only by explicit request. Verify current folder scope before Search.

## File workflows (DS-107)

With disposable files, inspect a saved tab, an edited tab and an untitled tab. Check saved size against current encoding and line endings. Try a Finder-locked file, a file without write permission and an editable duplicate. Verify hover and accessibility help on the title-bar icon, then drag it to a private local drop target. For a moved file, use File Options to keep editing, save a separate copy or locate matching saved bytes. Check Escape, keyboard focus, both appearances, a narrow window, shared views and Undo. Ordinary Save should recreate a deleted original. Physical drag, live providers, Finder service routing, screen readers and other volumes need their own observations.

For 122, compare Local save with Availability, Provider upload and Checked. Edit and undo with the panel open, then Refresh. Switch to a draft during a delayed check. Confirm a new tab never inherits the previous report. Check Tab in both directions, Escape, a keyboard Refresh announcement and light and dark minimum sizes. Use simulated provider values for an unreported upload, cloud copy, pending upload, placeholder, offline transfer and denied access. Confirm no Finder handoff after a change or failed check. Avoid personal files and changing any provider settings.

## Accessibility, windows and locale (DS-107)

In disposable Source and Markdown cell fixtures, enter punctuation and a multi-scalar symbol, cancel a cell draft, apply another and undo. Open Character Viewer from Edit → Typing, choose a symbol, then repeat with Escape. Check a wrapped Hebrew, Arabic and Latin paragraph with numbers. Move and extend the selection with arrows, delete and undo, and change Source Display Direction in one cloned view.

Inspect table header and body field names, checkbox state, change line ranges and merge destination using keyboard navigation and accessibility. Test caret geometry at a newline, across a wrapped selection and after moving the window. Check light, dark and increased-contrast appearances. Test a tiled two-group workspace, right-to-left tab movement and long pseudolocalized command names. Record system Dictation, physical VoiceOver or braille, visible Zoom, Hover Text, Stage Manager, external displays and Sidecar separately when exercised.

## Collection and sharing review

With two disposable local files, pin an append destination, append again, then repeat with unsaved edits in its tab. Check the saved-versus-pending status and Undo. From a Unicode selection open Drag Excerpt… and cancel. Open Review Selection Before Sharing…, edit the draft and cancel. Inspect a patch containing unchanged context and a summary with unchecked changes. In Tools → Run Commands use an owned local text extension, inspect its input and cancel. Check focus, accessible names, byte limits and unchanged source after each cancellation. Real destinations, service behavior and physical assistive technology require separate observation.

## Links and locations

With disposable files, select a backward multiline range and use Edit → Copy Options → Copy Link to Selection. Reopen it, edit the file and try the old link again. Use Copy Link to Symbol… on a repeated heading and choose either occurrence by location. In a saved Markdown source, use Edit → Typing → Insert Document Link…, inspect the relative path and Undo the insertion. Use a tab’s Copy Path As… menu for the four representations. In Shortcuts, Open at Location in TextTank accepts a file, line and column. See the bundled guide for units and size limits.

014 · Copy a selection link, rename the file in TextTank and follow the link. Check the original direction and Undo history. For a line or symbol link, inspect both paths, cancel and retry. Try Locate… after an external move. An identical copy must fail range validation. After restart, expect no remembered relocation. Use only local disposable files. Live panel and external sender behavior require separate checks.

016 · Open a saved Markdown file under a workspace folder. Link to the second of two identical headings from another tab and leave that edit unsaved. Use Find → Find Backlinks… from the second section. Inspect the sentence, cancel, retry and open the exact use. Check the result is refused after a change.

017 · Rename a Markdown file in place. Choose Find → Repair Markdown Links… and Search. Inspect both path spellings before including any file. Try Escape and a reused old name. Include a file with two links, highlight a different file and apply. Verify per-file outcomes, unchanged disk bytes, one Undo per changed document and ordinary recovery. Check Tab, Shift-Tab, Return, Stop and Done in both appearances and with VoiceOver.

## Workspace navigation (DS-107)

Use disposable files and an isolated support directory. Save a named workspace, move its folder and inspect the proposed paths before Apply. Check Cancel, changed identities and old definitions. In Workspace Browser, favorite two files, reorder them with the keyboard, close the tabs and reopen a favorite. Replace one on disk and verify that opening it requires a fresh choice. Invoke New File or Folder Here from a saved tab and a sidebar folder. Check the parent, cancel once and try an existing name before creating a new item.

In View > Editor Groups > Tab Overview…, filter for edited and pinned views, then move a selection to a second editor group. A duplicate view of the same document must get a conflict message. In Named Bookmark Sets, add a labeled bookmark and note, revisit the file and test Locate Here after changing its contents. Clear the note, cancel an edit and remove a set. Verify ordinary bookmarks, bytes, Undo and focus throughout.

## Changed files, versions and recovery review (Batch 11, DS-107)

With two disposable saved files open, change one on disk. Choose File → External Changes → Review Changed Files… by menu and by command search. Check that one row appears, that an unchanged tab does not, and that Escape and Tab move as expected. Leave edits in the changed tab and use Keep Both…: the disk bytes open as a separate unsaved document, the original edits and the disk file stay as they were. Choose Compare… and Reload… from the queue with and without edits, cancel each sheet, and confirm the queue updates when the file returns to its saved bytes. Check both appearances and a narrow window. The automated check uses owned synthetic files.

Open Compare with Saved Version and Compare with Earlier Version. Check source type and merge role in both visible headings and editor accessibility names. Edit the opposite source after choosing a destination, then Refresh. Verify the destination role and fixed provenance. In Earlier Versions, select two consecutive retained saves and use Review Changes… to visit the first difference. Verify the summary describes the same capture, including explicit encodings, and check an expired or unverified predecessor. Name one retained save, remove its label and Save Copy… to a new owned file. Cancel a pending copy, then try an existing destination, a late destination replacement and the document’s own path. Pairs over 2 MiB per side report the short-summary limit. The full comparison has its own size limit.

Create a recovery draft from a synthetic crash or a disposable copy, then launch TextTank. Choose Review… in the recovery prompt: check the draft, its saved file and its state, cancel the comparison, then use Recover Selected. Confirm the recovery copy is still present after Cancel and that comparing never wrote either side. Provider-backed originals and physical VoiceOver need separate observation.

## Reviewed paste and file references (Batch 12, DS-107)

Use private clipboard fixtures and disposable files. Run Paste Web Link with a selected label and with a typed URL title. Check rendered link meaning, Undo, and a rejected URL. In Paste with a Preview, change formats while conversion is pending, check minimum size, light and dark and Tab/Escape, then replace the clipboard and confirm Apply refuses the old preview. Verify ordinary Paste and Paste Through. In a saved Markdown document, Option-drop one file into the middle of a line. Inspect the path and link text, cancel and retry, insert at the drop point and undo. Use the keyboard picker, test a changed file, a clone and an unsaved document. Record physical Finder, assistive technology and provider cases separately.

## Markdown Reader preferences (103, DS-107)

Open Settings → Previews. Change the Markdown type size, line spacing and reading width by keyboard, use Changed from default and reset one row. Try 30 px and a narrow Both split with a long code line and wide table. Tab to the overflowing code block and use the arrow keys. Check the focus outline, selection, collapsed sections and reading location in light and dark. Confirm choices on a new Markdown render and a previously hidden tab. Check that a Source edit is still one Undo and that static HTML, SVG, native tables and JSON retain their display behavior.

### Find in rendered text (106)

In Markdown Preview and Both, use Find → Find in Preview… to find a phrase across emphasis and inside a collapsed section. Use Return and Shift-Return to advance and wrap. Press Escape and confirm that the keyboard returns to the invoking pane. Use Command-F and Option-Command-F to exercise the established Source and Find and Replace routes. In CSV and TSV, search for a value beyond both viewport edges and verify the cell mark and existing row selection. Try a rapid query change, editing the document under an active query, switching tabs and a partial scan. Inspect light and dark at the minimum Both size. Recheck the wide JSON apply measurement.

### Copy as Formatted Prose (115, DS-107)

Select a full Markdown passage and a backward partial emphasis run. Use Copy as Formatted Prose from Edit → Copy Options, the contextual menu and command search. Inspect the single private pasteboard item. Check selected headings, nested numbering, table cells, leading zeroes and the accessible plain fallback. Try a local link, a collapsed section and a clipboard replacement during capture. Check the original Source bytes and Undo, Preview focus and the ordinary Command-C and context Copy routes. Paste into a blank Pages document and, when available, a disconnected Mail composer. Record receiver conversions separately from the outgoing payload.

## Table tools (DS-20, DS-43, DS-70–73, DS-90, DS-97, DS-107)

In Both, review a CSV with a header, leading zeros, dates, multiline fields and equal numbers. Filter, check counts, preview two sort keys and export to a new TSV. Compare raw and prefixed cells. Cancel without edits. Clear the filter, apply a sort, then undo. In Markdown Preview, focus a cell and use Control-Return → Paste Table Range…. Check row growth and overwritten values. Change the clipboard before applying and verify refusal. Repeat with a fresh block and undo once.

## Reading and navigation (DS-107)

1. In a small Markdown file, select words across a link. Choose File → Document → Reading Statistics…. Compare Selection with Document, toggle each exclusion and close with Escape. Check the original selection and Undo. The estimate uses 200 words per minute and macOS word segmentation. The whole source must fit in 2 MiB.
2. Choose View → Show → Document Outline. Collapse a heading, edit its body, switch tabs and jump to a repeated title with Return. Check the line number and active group. Only supported native indexes are included. Custom patterns and CSV headers remain in Function List.
3. Search for Reading Statistics in Help → Command Palette…. Shift-Tab to Reveal in Settings and press Return. Verify the selected assignment and unchanged preferences. Check ordinary activation and overflow as well as the arrow menu on optional New, Open, Save and Share Document toolbar items. Physical VoiceOver traversal and every keyboard configuration require separate verification.

## Writing and Help (DS-107)

1. In Help → Find a Task… search for “recover a file”. Use the keyboard to distinguish earlier saves, crash recovery and a missing file. Check a topic against its menu shortcut, change the assignment, then reopen Help. Try Reveal in Settings and Escape. Confirm there was no recovery action, new document or text edit. Also search from the Mac Help menu and open a task topic.
2. Enable View → Show → Paragraph Focus. Try wrapped lines, right-to-left text, blank lines and folded sections. Split the tab, move each caret independently and check selections, change bars and spelling marks. Try Focus Mode, zoom and Increase Contrast. Turn the bracket off and verify typing and Undo.
3. In Source or Both, use Document Outline on Markdown with sibling headings and a child. Use Control-Return on a heading or drag it between siblings. Check the projected order and affected lines. Cancel, then try again and choose Move Section. Confirm Undo and Redo, mixed line endings, an unchanged disk file, and no action from a stale review. Try read-only text, duplicate titles and an affected bookmark.

## Sharing and portable output (DS-107)

Use synthetic documents and a fresh local folder. Cancel at the system share picker unless using a controlled test receiver. Check the original saved bytes, unsaved edits, selection, Undo and clipboard before and after each workflow.

1. In Both, edit Markdown with a heading, a web link with a query, a relative link, an image and a missing image. Wait for Preview. Under File → Share, review Share Preview as PDF…. Inspect the whole page, document title, unsaved warning and missing asset notice. Try a link in review. Cancel once, then press Choose Destination… and dismiss the picker.
2. Select part of a formatted paragraph in Preview and review Share Formatted Selection…. Check the exact passage, web link, omitted image and absent local destination. Try normal and auxiliary clicks. Verify that Tab reaches Cancel and Escape returns to Preview. With a test receiver, compare the offered HTML and plain text. Check command availability with a Source selection, a stale preview and a CSV table.
3. Select one Source range with a Markdown heading, emoji and mixed line endings. Put another heading outside it. Choose File → Share → Drag Selection as File…. Inspect the suggested name, drag the icon to Finder and compare the new file byte for byte with the selected UTF-8. Try both formats, a cancelled drag, keyboard Save…, an existing filename and a selection over 32 KiB. With a delayed test receiver, edit after the drop and confirm it receives the original selection. Check ordinary dragging and Drag Excerpt… separately.
4. For saved Markdown, include a repeated local image, a remote image, a symbolic link, raw HTML and a link. Choose File → Document → Export Standalone HTML…. Check the initial image choices and unavailable items. Review with and without styles and one eligible image. Compare the inventory and saved size. Move the HTML alone and open it offline. Check the picture, omitted image text and inactive links. Repeat with an untitled document, a changed image during review, an occupied destination and cancellation at each step.
5. Check labels, reading order, keyboard access and focus return with VoiceOver and Full Keyboard Access. Try long filenames, larger text, a narrow window, light and dark appearances and Increase Contrast. Verify that the inventory scrolls and the actions remain reachable.
6. In the native wide JSON fixture, retain the first timing sample. Compare initial display and a same-width edit. With 200,000 members and 50 one-element arrays expanded, expect 200,051 rows including Document. Collapse and reopen the final array, select its child and verify its parent and source line. Collapse Document during a refresh and confirm it stays closed.

### Organize by Finder tags

Open a disposable saved file in two groups and make an unsaved edit. In File → Document → Finder Tags… add a name containing a comma and a second name without a color. Cancel, reopen, then Apply. Check both groups and Undo. Verify the saved bytes in Finder and the tags after a later Save. Try a locked file and a competing tag change. In the Workspace Browser, Shift-Tab to the filter, enter one complete name, Tab back to the list, preview with Space and clear the filter. Check the partial count for omitted entries. Use separate synthetic files to verify that folder replacement Undo skips an item tagged after replacement.

### Refine a saved folder search

Use a disposable folder containing similarly named siblings and two Markdown files with matching saved text. Open one and change its text without saving. Apply folder, language, Finder tag, open state and modification date filters. Check the exact path and saved match. Try a comma in the tag and remove filters with the keyboard. Cancel a filter change with a patch prepared, then Apply one. Only Apply should retire the results and patch. Edit a saved search’s filters and check its name, UUID and replacement exclusion. Remove a matching tag in Finder before a replacement or export. Confirm the affected file stays intact. Repeat in dark appearance at minimum size.

### Check live collection membership

Add a disposable local folder to the workspace. Save a Smart Collection for one extension, a tag and a date. Add matching and nonmatching files in a subfolder. Retag one from another process, rename and remove it. Watch the list change without pressing Refresh. Insert a row before the selection and press Return. Verify the same file opens. Replace a selected file or the root and check for stale actions. Hide and reopen, remove a workspace folder, and compare saved definitions after Edit, Cancel and Delete. Verify original bytes and Finder tags. Check partial feedback, focus and labels at minimum size in both appearances.

## Storage and retention (134)

With disposable data, open Settings → Files → View Storage and Retention…. Compare the three counts with the files in each store, including supporting files. Verify the empty state and that an unavailable entry makes its category incomplete. Use Escape during inspection and reopen the sheet. Check focus and labels in both appearances. Confirm the recovery copy, unconfirmed export and earlier versions remain byte-identical.

## Permissions (135)

Search Settings for Reminders. Check that inspecting access leaves documents and the clipboard intact and never displays a permission prompt. Read the steps for Privacy & Security and the alternatives for protected locations. With a synthetic status provider, change full access to denied while away and return. Confirm the status refreshes. A failed System Settings launch should leave manual directions visible. Press Escape to return to Settings.

## Private folders (133)

In an isolated profile, add two disposable folders to the workspace. Open a file from each and open Quick Open. Use Settings → Files → Private Folders… to review one path. Cancel, reopen and choose Make Private. Check Open Recent, Reopen Recent File, the recent section of Quick Open and an empty editor group. The public file stays eligible. An isolated support directory disables system recents. Use the injected lists in WorkspaceBrowserChecks and WindowLayoutChecks for mixed public and private system entries. Explicitly select the private file in the workspace or a Smart Collection. Change text without saving, move between folders and verify both selections in a cloned view, Undo and recovery.

Remove the workspace folder and restart. Its private setting should remain listed. Remove Private Setting to resume suggestions. Verify nested exclusions still apply. Old macOS records may reappear. Independent system indexing, backups and provider histories are outside this control.

## Source reading and navigation (DS-107)

099 · Select a reversed passage with two language runs, a combining accent, emoji and mixed endings. In Edit → Selection → Speech, toggle highlighting and speak, pause, resume and stop. Check independent Find marks, paragraph focus and a clone. Try read-only text, no selection, a reload, same-range edit, a closed tab and an unavailable language. Ensure the view never scrolls to follow speech.

085 · Compare Control-click inside and outside a selection with keyboard Look Up and the configured trackpad gesture. Verify the actual word at a wrapped row, over right-to-left text, in blank space and with uncommitted input. Use only synthetic terms with system sources. Verify the insertion point and Undo before and after dismissal.

097 · Use VoiceOver in a focused source view. Traverse each available category in both directions and try filtering. Change a bookmark without editing, save with Change Bars on, repeat heading names, change syntax, replace a diagnostic and move into another group. Check that the selected range matches the intended entry and the original pane retains its selection during search. Record live assistive and hardware observations separately from protocol tests.

## Invisible characters (137, DS-107)

In Source, paste the text produced by a synthetic fixture with a nonbreaking space, a direction isolate and a joined emoji. Choose View → Show → Invisible Characters, then Tools → Inspect Invisible Characters…. Check the triangle, rectangle and diamond against the list. Use Tab, Shift-Tab and Escape. Repeat with the display off, a read-only file, an empty document and a dense line. Scroll, zoom, wrap, fold and compare a split pane. Check vertical row scope and the partial-results label. Verify that controls can be intentional, that the names and positions remain available without relying on color, and that Undo still acts on the edit. Check light, dark, Increase Contrast, VoiceOver and marked input separately.

## Collected excerpts (080)

In Source, add repeated passages from different tabs with Edit → Copy Options → Add to Excerpts, then close a source tab. Open Collected Excerpts… in another tab. Check a read-only source, Unicode, mixed endings, move and remove, Clear All and Cancel, separator preview, the 64-item and 64 KiB limits, accessibility labels, Tab and Shift-Tab, Escape, focus and small windows in both appearances. Check a caret and a reversed selection. Confirm one Undo, unchanged clipboard and normal document recovery. Check that Done keeps only list changes and that quitting discards the collection. Apply DS-107.

## Automation test cases (143)

Use synthetic examples only. In Tools → Automations → Manage Automations, select an automation, choose Edit Rules and open Test Cases. Check empty, matching and different pairs, a composed accent versus its decomposed equivalent, an extra newline, an empty expected result and a missing parameter default. Check Tab, Shift-Tab, Escape, Stop, removal, changing cases and another run. Confirm Compare offers no apply destination. Check both appearances and small sizes, VoiceOver, larger text and increased contrast.

Check Cancel at both draft levels, then save and reopen. Change the rules and rerun. Verify that renaming keeps the examples, duplication and exports omit them and no input source or destination runs. Verify ordinary Test Rules, the active document, Undo and the clipboard remain independent. Keep tests local and use disposable data. DS-107 applies.

## Suggest tasks from prose (150)

Select “Please send the notes.” and “Sam will reserve a room.” in Source. Use Tools → Automations → Suggest Tasks from Selection…. Check that the source sentence follows the highlighted row and remains unchanged after editing the title. Both suggestions begin unchecked. Press Space to include one, Tab through the details and confirm that Return does not advance. Cancel and verify unchanged bytes, selection and Undo. Review a saved and an unsaved draft at minimum size in both appearances. A link is optional and discloses the full path. Use isolated fixtures for access denial, destination selection and confirmation. Avoid personal lists and live reminders.

## Review previous exports (063)

Use the isolated fixtures and check both appearances at minimum size. Choose a list and review two reminders with the same title but different notes. Select each row to see all exact and title-only outcomes, including prior failures alongside confirmations. Check Send Again on just one. Verify that the count follows Space and that Tab and reverse Tab reach details and actions. An incomplete scan also needs explicit acknowledgment. Return must never send from this sheet. Escape leaves the saved list, source, clipboard and receipts untouched. Check that an intervening export blocks stale approval. Resume must continue to exclude uncertain and confirmed rows. A real service test requires separate authorization.

## Portable snippets and rules (128)

Use only synthetic data in an isolated test profile. Open a read-only document, save a snippet with a combining accent and an automation with a private example. From Tools → Automations export both into a new file. Confirm no test data, list IDs or shortcut keys in the file. Import twice. Browse without checking anything, use Space, Tab, Shift-Tab, Escape and confirm that Return does not save. Check the proposed names at minimum size, comparison and paging in both appearances. Add only the desired copies. Verify the old examples and shortcuts still belong to the originals after reopening. Confirm the first list picker starts empty using an injected store. Do not send real reminders. DS-20–26, DS-41–45, DS-70–74, DS-90–97 and DS-107.

## Extract screenshot text (076)

With a synthetic error message in a local PNG, focus a writable Source editor and choose Edit → Typing → Extract Screenshot Text…. Try Stop during first use. Check orientation, the full image and previous and next crops. Review uncertain lines, then edit the text and verify that changing crops preserves the edit. Try Tab and Shift-Tab, Escape, local Undo, resizing, both appearances, contrast and spoken feedback. Verify Cancel preserves the original selection. With a reversed selection confirm Replace Selection, Undo, Redo and save and reopen. Check stale edits from a clone, a read-only tab, unsupported encoding, an active macro and a malformed image. Verify ordinary Paste is unaffected. Use only isolated synthetic fixtures. DS-D4, DS-20–26, DS-41–45, DS-50–52, DS-60–74, DS-80–84, DS-90–92, DS-95–97, DS-100–101 and DS-107 apply.

### Review selected changes (149)

Compare two files with one added line, a removal and a replacement. Switch to Compare → Comparison View → Unified. Open Compare → Summarize Changes…, select several rows and press Return. Move among the results with the arrow keys. Check the two sides of a replacement in separate passes. An insertion offers only Show Modified, and a deletion offers only Show Original. Try Back and Escape. Confirm earlier merge choices are intact. A summary can show only an excerpt. Check the actual lines before deciding what to apply.

### Daily Tasks (070)

Use [the examples](DailyTasks.md) twice in a local file. Edit one occurrence without saving. Choose Find → Daily Tasks… and include another saved file. Check dates and origins, move with arrows, press Return on the second occurrence and verify exact selection and unchanged Undo. Repeat after replacement and confirm a stale row cannot open the replacement. Check Stop, Refresh, Escape and the narrowest sheet in both appearances.

### Review Annotations (119)

Use Find → Review Annotations… to save local private comments on exact Source ranges, resolve them and explicitly relocate detached notes. Follow [the walkthrough](ReviewAnnotations.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Open With (028)

Use File → Document → Open With… to choose a compatible recipient for the saved file or a separate copy of current edits. Check the path before handing it off. Follow [the walkthrough](OpenWith.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Recognize Table (078)

Use Edit → Typing → Recognize Table… to review a local photo, correct identified cells and insert Markdown or TSV in one Undo step. Follow [the walkthrough](PhotoTable.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Copy Comparison Link (019)

Use Compare → Copy Comparison Link… to reopen two accessible saved files in order. Review full path exposure, changed versions and display options. Follow [the walkthrough](ComparisonLink.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Detect Useful Information (066)

Use Edit → Selection → Detect Useful Information… on selected prose. Follow [the walkthrough](Detection.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Map an Address (067)

Use Edit → Selection → Map an Address… and review the exact address before opening Apple Maps. Follow [the walkthrough](MapAddress.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Translate Selection (086)

Use Edit → Selection → Translate Selection… to compare and act on a translation. Follow [the walkthrough](Translation.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Menu Bar Capture (079)

Enable TextTank → Capture → Show Capture in Menu Bar to start notes while another app is active. Follow [the walkthrough](Capture.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

### Reusable Automation Steps (142)

Reuse a named automation’s rules and review dependent automations before changes. Follow [the walkthrough](ReusableSteps.md) on synthetic files. Check both appearances, minimum width, keyboard access, cancellation, stale sources and unchanged disk bytes.

## Quotations, email drafts and received copies (006, 068, 009)

Use synthetic text. Inspect the three reviews at minimum size in light and dark. Tab through the fields and cancel with Escape. Confirm quotation capture with and without attribution. Try a repeated query key and a fragment. Select one Markdown section between private lines. Verify the subject and body exclude both neighbors, then cancel before handoff. With a synthetic attachment, verify arrival, cancellation, Save As, Undo and recovery without a temporary Recent entry. Check File → Document → Open as Copy… by keyboard. Live Services registration, sender behavior, mail dispatch and physical assistive input require separate validation.

## Review many files (144)

Save a Document → Captured document automation that replaces a literal. Choose Tools → Automations → Review Many Files… and select two disposable files with matches and a third open file. Inspect the original, proposed text and patch. Check keyboard navigation, paging, focus, minimum size and contrast in both appearances. Check that the open file stays protected. Include two matches with Space. Go back from Review Writes and verify unchanged disk bytes. Change one file independently and confirm again. Check each outcome and the untouched editor. Repeat with Stop.

After reopening TextTank, choose Find → Find in Folder → Review Backups. Select the successful automation entry. Verify the complete path, cancel Restore File and then explicitly restore it. Inspect the original bytes and retained current metadata. Verify a subsequent edit or open tab prevents overwrite. Confirm Quit cannot abandon a running write or restore. Verify existing folder search Undo still finds its own history.

## Suggest a Title (148)

In an untitled plain text or Markdown draft of up to 128 KiB, select up to 4,096 UTF-8 bytes in Source. Choose **File → Document → Suggest a Title…**. Choose **First Heading** for the first complete Markdown heading in the selection, or **Generate** to ask Apple Intelligence on this Mac. If generation is unavailable or the language isn’t supported, you can still type a name. Check generated names for mistakes and private details. Filenames may sync or appear in Finder.

Edit the name without its extension. Use up to 200 UTF-8 bytes, fewer for some accented characters. Avoid hidden names, controls, path separators and names in use. **Use Name** puts the suggestion in the next Save panel. Press Command-S separately to choose a location and check for existing files. Cancelling Save consumes the suggestion. The draft, its recovery copy and Undo stay unchanged by the suggestion.

## Scan from iPhone (077)

Use an isolated workspace and a synthetic printed page with large text. In Source, choose File → Document → Scan from iPhone… and choose a device. Verify Scan Documents appears and the iPhone starts scanning. Keep one scan and tap Save. Compare the oriented image with the text, correct a number, undo locally and create a new draft. Reopen after Quit and compare exact text. Check unchanged Source bytes, selection, Undo and clipboard. Repeat with no phone, an interrupted transfer, two pages, Stop and Cancel. Inspect both sheets at minimum size in light and dark appearances. Check Tab, Shift-Tab, Space, Escape, announcements, contrast and focus restoration. Recheck ordinary Paste and Extract Screenshot Text. DS-107 requires actual hardware receipt independently of the synthetic callback.

For 077, change the source through a second view while acquiring a scan. Verify that choosing a device or receiving the current reply disables acquisition and announces why. Check Cancel focus and confirm that the later selection, changes and Undo survive. A correction that contains only whitespace must disable New Draft. Undo the correction and retry with reviewed text. DS-70–74, DS-90–92 and DS-107 apply.

## Import a Reminders list (069)

Use isolated injected data only. Inspect Settings → Files permission wording, then Tools → Automations → Import a Reminders List…. Cancel before Show Lists and verify restored focus. Choose a read-only list and check no item starts included. Use Space to include duplicates separately. Check a completed item, a title containing Markdown and @due, and a skipped multiline title. Confirm the preview matches the separate recoverable draft. Denial, revocation, changed lists and late replies must leave the source, clipboard and export history intact.

## Mac text replacements (087)

In an isolated test account, find text replacements in Settings. Verify the default and keyboard focus in both appearances. Enable the option. In a plain untitled draft type a synthetic shortcut and Space. Check the exact result, Undo, Redo and recovery. Paste the same string, use marked text, select multiple carets and try a code document. All must stay literal. Disable the option and verify ordinary typing. Do not inspect personal shortcuts.
