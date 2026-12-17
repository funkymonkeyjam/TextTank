# Product contract

Native Swift/AppKit, Objective-C++ bridge, Scintilla Cocoa and Lexilla. macOS 27.0 minimum. Independent application, GPL-3.0-or-later. TextTank is a close approximation of Notepad++ at reference 61246e5741fd7c59352f3feb5ccc7e33e4594d15 for familiar editing tasks, including bundled tools; it is not a behaviour-by-behaviour copy. A difference that makes the Mac experience clearer is acceptable (owner decision, 23 Nov 2026). That is not permission to remove a working command or to call untested behaviour complete. No paid tier. Carbon Caret identity: carbon #15201F, paper #F4F6F0, citrus #C7F45B; light action #3A5B00. Native controls retain system fonts.

Automations have stable UUIDs, editable names, versioned typed steps and parameters, explicit inputs/outputs, shared trigger dispatch, editable preview/cancel and grouped editor Undo. Ordinary paste stays ordinary. Recorded macros are separate required functionality. No recipe automation is preinstalled; the recipe cleanup rules and bundled rule template must preserve quantities, fractions, duplicates and boundaries. EventKit requires explicit list selection and consent; uncertain external writes cannot be silently retried.

## Required behavior and evidence

The [capability matrix](parity/README.md) remains the reference: it retains source requirements, Mac equivalents, aliases/parameters and focused evidence connections. Unassessed behavior stays unassessed, never complete; inventory presence, menu wiring and assertion totals are never completion claims. User-named automations and recorded macros are implemented extensions to the editor, with remaining gaps stated in [REVIEW-ME](REVIEW-ME.md).

Every external action is explicitly invoked and reports its actual outcome; no import, open or restore runs code or sends document text. A text transformation captures then revalidates its document/revision/selection and is one Undo action. Editor Undo does not undo file or Reminders effects. Strict file encodings, atomic private recovery and unrecoverable-error preservation remain product requirements.

The workspace host uses one native window with a compact tab strip and one, two or four editor groups. Captured tab menus, transactional close, pin/reorder/multi-selection and Clone views preserve one Scintilla document and shared Undo. Closed-tab history retains live unsaved state within its bounded session lifetime; session/recovery storage stays separate. Explicit saved-layout restore and immutable DocumentTarget identity/revision/reload guards follow [tab-model](tab-model.md). The owner overflow rule preserves the active tab and announces a moved tab's position. Foundation adds the headless shared immutable snapshot/exact-change/bounded diff and single-use revision-safe apply layer specified in [review-model](review-model.md); D1 adds native read-only comparison for tabs, saved files, explicit clipboard text and selections, with exact captured text, side-by-side/unified views, bounded cancellable computation and explicit stale-source Refresh, as specified in [compare-model](compare-model.md). D2 adds explicit destination-bound selective merging and complete unified patch export through the existing Foundation applier, as specified in [merge-model](merge-model.md). Comparison renderers remain read-only. Patch import, filters, three-way merge and provider interfaces remain later capabilities. The settled workspace-window model, red-close-button behavior, toolbar rules, the nine-menu map (TextTank, File, Edit, Find, View, Compare, Tools, Window, Help) and the open distribution decision are in [DESIGN-STANDARDS](DESIGN-STANDARDS.md), which remains binding. A deployment target, configured CI image or successful local check does not certify an unobserved OS, architecture, GUI or accessibility task.

### XML selections

Tools → Validate XML checks a single selected XML document and reports the line and column of malformed input. Edit → Format Selection → Format XML indents element-only content with two spaces. Mixed text, explicit preserved whitespace, CDATA, comments, attributes and the original declaration are copied from the selection. DTDs and entity declarations are unsupported. Neither command fetches external resources.

Validation also works on read-only text. Formatting checks the captured editor, revision and selection before applying and groups the changes into one Undo. Both operations have the existing 16 MiB utility limit, a 128-element nesting limit and a 250,000-segment bound. Longer operations offer Cancel. The native commands and feedback follow DS-20, DS-21, DS-23, DS-43, DS-70, DS-72, DS-90 and DS-97.

### YAML selections

Tools → Validate YAML checks the selected stream's syntax and alias references with the bundled LibYAML parser. Errors give a line and column. Edit → Format Selection → Format YAML uses two-space block indentation and spaces after flow separators. It retains comments, scalar spelling, anchors, tags and existing line breaks. Before offering an edit, it parses the candidate again and checks node order, styles and scalar values against the original. Validation covers YAML syntax and references; application-specific schemas are outside its scope.

The commands share XML's selection capture, cancellation, read-only validation, output limit and one-step Undo. The parser limits nesting to 128 collections and accepts up to 250,000 events. Formatting additionally bounds token and line counts. The menu, progress and feedback follow DS-20, DS-21, DS-23, DS-43, DS-70, DS-72, DS-90 and DS-97.

Git Change Marks is an explicit per-folder choice in the Workspace Browser. Control-Return opens the selected folder’s actions. Within an enabled folder, TextTank may read local Git data to compare the editor with the last commit, including unsaved and staged changes. Turning the option off or removing the folder ends that permission. TextTank uses local Git reads with project scripts, hooks and remote fetching disabled. The Git margin uses a plus for inserted lines, a solid mark for replacements and a minus for a deletion at the neighbouring line. View → Show → Change Bars remains independent. DS-D11, DS-D13, DS-62, DS-70 and DS-73 apply.

The native window subtitle shows the closest workspace folder for the active tab. In a folder enabled for Git it also shows the current branch, or a short commit identifier for a detached checkout. Switching tabs updates the subtitle. The window title, file proxy and edited dot continue to represent the active document. DS-11 and DS-31 apply.

In the path bar's File path menu, the current filename offers Git Blame for Current Line and Git Blame for File. The result lists the author, date, commit and subject. Changed lines appear as uncommitted. Search the list or choose Go to Line to return to its location. Escape closes the window and cancels a pending read. These explicit local actions work independently of automatic Git change marks. DS-11, DS-24, DS-36 and DS-73 apply.

### Append a selection to a file

File → Append Selection to File… collects one source selection in an existing text file, including a file outside the workspace. The picker starts in the source file’s folder. The destination keeps its encoding and existing whitespace. A separator uses its line ending when the selection would otherwise join the last line. A clean destination is saved through the document’s conflict-checked save path. A dirty destination stays edited until explicitly saved. The source keeps its selection and focus. The destination has one Undo step. The command and status follow DS-D4, DS-20, DS-21, DS-50, DS-73 and DS-90.

### Sharing, copies and file navigation

File → Share opens the system picker for a single nonrectangular selection or a document copy. Only edited documents with a saved version need a choice first. Current Copy uses strict encoding without save-time transformations. Last Saved File requires the saved fingerprint. File → Document → Duplicate Document creates an edited, independent untitled document with its own recovery and Undo. The Share Document toolbar item is optional. File → External Changes groups existing monitoring commands.

Edit → Copy Options and the source menu offer a host-only copy and a local path link with one-based line and column. Ordinary Copy and Markdown heading links keep their behavior. File → Workspace → Quick Look Saved File or Space in Workspace Browser or Quick Open results requests a saved-file Quick Look preview. Arrow navigation changes the selected row without opening a tab. Space and Escape dismiss. These actions follow DS-D1, DS-D4, DS-D9, DS-D11, DS-15, DS-20–24, DS-30, DS-42, DS-52, DS-70, DS-72, DS-73, DS-90, DS-97, DS-100 and DS-106.

### Saved file location

File → Document → Rename… and the filename menu in the path bar act on one saved document. A changed extension requires explicit review. The file keeps its saved bytes and all views keep their edits, selections and shared Undo. Existing destinations and externally changed originals are refused. DS-D1, DS-D9, DS-15, DS-20–24, DS-42–45, DS-50–53, DS-70–73, DS-90–92, DS-97, DS-100, DS-105 and DS-107 apply.

Move To… in the same menus chooses a folder. It never silently replaces a destination or saves unsaved edits. Moving to a synced folder may upload the saved file through its provider. A failed transfer leaves the original in place. The same location and privacy rules apply.

### Keep Both and offline files

In a supported save conflict or a dirty external reload, Keep Both opens the offered disk version as an independent, edited untitled document. The original remains edited and protected against overwriting a changed file. Compare, Cancel and destructive Reload remain distinct. Find in Folder reports incomplete coverage and counts known online-only items. Show in Finder and Retry Search require explicit actions. Retrying never replaces files. DS-36, DS-41–43, DS-50–53, DS-70–73, DS-90–92, DS-97, DS-100 and DS-107 apply.

## Apple productivity actions (9 December 2026)

Reviewed external actions follow DS-20–25, DS-42–45, DS-52, DS-70–74 and DS-106–107. Unchecked Markdown tasks and configured Reminders outputs share an editable review, explicit writable list choice and durable retry receipts. A Finder Quick Action reviews two saved inputs in order before Compare. Shortcuts resolve a saved text transformation by identity and refuse missing or ambiguous legacy references. No input document is modified by these routes.

## On-demand spelling (081)

Edit → Spelling, command search and the source context menu review a single contiguous selection or the document. Command-semicolon advances without wrapping and yields to existing assignments. Only a chosen suggestion changes text, in one Undo step. Ignore belongs to the open document and Learn explicitly requests a system dictionary change. Continuous checking starts off. Leave substitutions and autocorrection off. Complete Word is under Edit → Typing.

## Proofreading (083, 082)

Choose a human language independently of the syntax profile. Keep the Mac setting until the user chooses Automatic or an installed language. Share choices across views of the open document. Clear passage exceptions on edits or reloads. Support independent opt-in spelling underlines and keyboard navigation in eligible prose and comments. Keep literal content out of live requests. No automatic replacement, document metadata, account or network fallback.

084. Review grammar on demand independently of live checking. Show the original sentence, the flagged text and the explanation. Reject stale or overlapping edits. Only an explicit replacement changes text, with one Undo and no save.

## Named Workspaces

File → Workspace → Named Workspaces… saves a private, named set of file and folder references, global saved searches and file-backed view state. It excludes document text, untitled tabs, recovery and tool configuration. Save Current creates a new name. Locate updates references, including descendants of a moved folder. Rename and confirmed Delete affect only the definition. Existing folders and tabs survive Open. Empty workspaces accept a fitting layout. Otherwise use the first saved view of each new file and disclose the fallback. Pause automatic Git for this session. Find in Folder can load a saved definition for review without executing it. Search must be requested separately.

## Accessible selections and composed input (091, 092)

The source text area exposes each selection and insertion point to accessibility clients using the UTF-16 offsets AppKit expects. Scrolled and wrapped rows determine the visible range. A detached view has no screen position. The main selection remains available separately.

The source editor accepts provisional and committed text through NSTextInputClient. A committed phrase or accent replacement is one Undo step, including the source selection it replaced. Plain typing retains the editor’s normal Undo grouping. The editor keeps one primary marked range during composition.

## Source selection and macOS Services (053)

TextTank → Services offers installed plain-text services for one focused source selection. A send-only service may receive read-only text. Replacing a passage requires a writable source, the original pane, document revision and selection, and a result that fits the document encoding. One Undo restores the passage. DS-42, DS-52, DS-70, DS-73, DS-106 and DS-107 apply.

## File information and missing documents

File → Document → File Information shows the active tab’s saved path, byte size, modification date and POSIX permissions alongside its current encoding, line endings and editing mode. Refresh checks the disk again. Get Info in Finder is explicit. An untitled buffer has editor information only. A restricted file can be duplicated as an independent editable draft within the existing duplication limit.

122 Availability status separates unsaved editor changes from a dated check of the saved file’s presence and the provider’s upload report. File Information never requests a download. A cloud copy can predate the latest save. An absent report, denied access, a write restriction and a timeout have different meanings. Refresh checks again on demand. A changed disk version withholds transfer information and Finder access. DS-44, DS-50–52, DS-70–73, DS-84, DS-97, DS-100–101 and DS-107.

Dragging the title-bar file icon offers the saved file URL. Save first to include newer edits. A missing-file notice offers File Options. Locate verifies a selected file against the last saved bytes and reconnects the open document. Save Copy writes the current editor contents separately. Keep Editing dismisses the review. Ordinary Save can recreate the original path. DS-D1, DS-42, DS-52, DS-70–73, DS-90, DS-97, DS-100 and DS-107 apply.

## Text input, accessibility and window layout

The native Character Viewer is available from Edit → Typing, including while a Markdown cell draft has focus. System text commits use the owning text client. Source offers automatic paragraph direction and explicit LTR/RTL per editor view. A direction change preserves file bytes, selection and Undo. Arrow-key movement follows the displayed text inside bidirectional runs. Markdown draft fields expose their coordinates and column header. Compare navigation identifies line ranges on each side, including insertion boundaries.

The custom Source view reports its focused visible insertion point to macOS Zoom. AX insertion bounds follow the correct display row at a line boundary. The workspace retains its editor groups when tiled. Right-to-left navigation mirrors leading sidebar and tab placement, keeping document direction independent. The English interface uses localized count rules and command-palette strings.

## Collection files, excerpts and outgoing text

File → Append Selection to File… can remember eight user-chosen collection files. Show the destination before appending. Retain the existing encoding, Undo and saved-versus-pending behavior, including for open dirty targets. Refuse a favorite replaced by a different file and any link back to the source. An identity change from TextTank’s own verified safe save can renew the favorite.

File → Share → Drag Excerpt… offers a copy-only drag with plain text and RTF for one bounded selection. Keep the ordinary source drag available. Review Selection Before Sharing… opens a local editable draft with optional suggested redactions before the system picker. Keep ordinary Share Selection direct. Compare → Patch offers a preview of the complete unified patch or a change summary, independent of merge checkboxes. Disclose unchanged context. All handoffs require a current source and an explicit action.

Tools → Run Commands reviews expanded selection arguments and extension standard input on each invocation, including remembered commands. Show the executable, arguments, working directory, input scope and effect of applying output. Bind consent to the captured bytes, command and source. Cancel preserves the editor and earlier results. DS-D1, DS-D9, DS-20–25, DS-41–45, DS-52, DS-70–74, DS-90, DS-97, DS-100 and DS-107 apply.

## Local links and exact locations

A saved Source selection can produce a version-checked link with directional anchor and caret. A named definition link resolves within one file and asks the user to distinguish repeated names. The Markdown authoring sheet inserts a reviewed relative link as a single source edit. Copy Path As offers four clipboard formats from the captured tab. Shortcuts accepts a local text file and strict one-based line and column. All five flows preserve ordinary editing, clipboard and existing point-link behavior. DS-20–24, DS-42, DS-52, DS-70–74, DS-90, DS-97 and DS-107 apply.

014 recovers local return links after a verified move. A versioned range must still match the file and both coordinates. Uncertain locations require explicit review. Relocation history stays in memory and never rewrites a link. DS-42, DS-52, DS-70–73, DS-90, DS-97, DS-100 and DS-107 apply.

016 · Find → Find Backlinks… checks other visible Markdown files in a chosen workspace folder against the current saved file’s section anchor. Search uses unsaved text from open tabs. Inspect a sentence without opening its file. Open Reference verifies and selects the original use.

017 · Find → Repair Markdown Links… reviews relative links to the previous name after a same-directory TextTank rename. Choose up to 16 files explicitly. Apply Edits opens selected sources when needed and preserves titles and fragments. Stop leaves completed edits open. Each changed document has one Undo step and remains unsaved. Reused names, ambiguous definitions and stale sources fail closed. Both commands show limits and skips and keep no persistent index.

A saved tab or browser folder can create an empty file or folder in its reviewed destination. Creation revalidates the captured source and parent and refuses an existing name. File → Workspace and both context menus use the same action. DS-20, DS-21, DS-42, DS-70, DS-73 and DS-107 apply.

Workspace Browser Favorites keeps ordered file and folder references independently of open tabs and recent files. Control-Return exposes navigation, membership and ordering actions. A folder opens a file chooser at its location. DS-D11, DS-20–24, DS-42, DS-67, DS-70–73, DS-90 and DS-107 apply.

## Workspace navigation and bookmark sets

042 reviews named-workspace path changes before Apply. 045 creates a new file or subfolder at a reviewed parent with exclusive creation. 048 arranges selected open views across existing groups and refuses clone collisions. 018 stores named sets of local line references and optional notes, checks the file version before navigation and requires explicit Locate for uncertainty. Each command preserves document bytes, recovery and shared Scintilla Undo. DS-20–24, DS-41–45, DS-52, DS-67, DS-70–74, DS-90, DS-97 and DS-107 apply.

## Changed files, versions and recovery review (Batch 11, 10 December 2026)

031 File → External Changes → Review Changed Files… lists every open document whose saved file changed outside TextTank, once per document however many views of it are open. A row shows the document, its path and its current notice. Compare…, Keep Both… and Reload… are that document's own reviewed actions; each runs only after a fresh check of that file, and the clicked editor revision and observed disk identity must still match. If either changed, the list asks for a new review even when the action is still available. Review one file at a time. Show Document returns focus to the tab. DS-20–24, DS-36, DS-41–43, DS-50–53, DS-70–74, DS-90, DS-97, DS-100 and DS-107 apply.

036 Every comparison side is named by what it is: an open document, a saved file on disk, a local history copy, a Git revision, a recovered draft, captured text or clipboard text. The heading identifies the merge destination, other eligible sources, and read-only sources. A stale pair asks for Refresh before editing, and a closed source asks for a new selection. The visible headings and both editor accessibility names carry the same roles. Refresh preserves the source type of a fixed capture. Provider provenance requires a source that establishes it. Patch headers keep their existing text. DS-42, DS-52, DS-70, DS-73, DS-97 and DS-107 apply.

033 The launch prompt's Review… button shows when the recovery copy was saved, the saved file's modification time when readable, and whether the text matches, differs or is missing or unreadable. Compare with Saved File… presents the exact reviewed pair read-only. A changed file or recovery generation requires a new review. Closing during Compare preserves both copies. Recover Selected follows the ordinary recovery path. Patch file export is unavailable in the review. DS-20–24, DS-41–43, DS-52, DS-70–73, DS-90, DS-97, DS-100 and DS-107 apply.

034 Compare → Compare with Earlier Version… lists retained versions by date and size. Select one to see how it changed from the previous retained copy. The list marks where retention removed earlier copies when that evidence is available. Older histories do not prove a continuous sequence of saves. Short previews explain size and computation limits. Review Changes… opens a read-only comparison of the same retained copies at the first changed lines. Compare… still compares the selected version with the live editor for selective restoration. DS-D10, DS-36, DS-67, DS-70, DS-72, DS-97, DS-100 and DS-107 apply.

035 Save the document to record a new version, then use Name… to label those exact retained bytes. Clear the name to remove the label. A named version can be removed at cleanup once it reaches the age limit, or sooner under the per-file count or total-capacity limit. Save Copy… writes the selected version’s bytes to a new file. If the source changes during the operation or the destination appears before publication, ask for a fresh action. Cancelling before publication leaves the document, history and destination unchanged. DS-D10, DS-20–24, DS-41–43, DS-52, DS-70–73, DS-90, DS-97 and DS-107 apply.

### Reviewed paste and file references (Batch 12)

073 Edit → Paste Through → Paste Web Link uses one web URL with the current Markdown selection or a supplied title. URL validation and generation are local. 072 Paste with a Preview… shows one explicitly chosen clipboard representation and the exact converted text. Conversions use bounded local readers for plain text, RTF, HTML, web URLs and tables. Rich text and HTML produce plain text. Apply requires the reviewed clipboard generation and editor target. 074 Option-drop of one file onto a Markdown editor opens a review of the relative link, literal path and Open File choices. Edit → Typing → Insert File Reference… provides a keyboard route. Path insertion binds to the actual drop byte or keyboard caret. Relative links need a verified saved base. Insert Relative Link writes Markdown source. To open the selected file from this review, choose Open File. DS-20–24, DS-41–43, DS-52, DS-70–74, DS-90, DS-97, DS-100 and DS-107 apply.

### Markdown Reader preferences (103)

TextTank → Settings → Previews includes Markdown type size, line spacing and reading width. Each choice applies to rendered Markdown in Preview and Both. Defaults are 15 px, Standard spacing and Fit Window. A reading column centers when the window has room. Wide code blocks and tables retain horizontal scrolling. Changes preserve the visible reading position as far as the new layout allows, along with collapsed sections, selection and focus. These preferences are stored with editor settings and apply only to rendered Markdown. DS-20, DS-67, DS-70, DS-73, DS-83, DS-84, DS-100, DS-101 and DS-107 apply.

### Find in rendered text (106)

Find → Find in Preview… searches Markdown and delimited text in Preview and Both. It shares the query and recent searches with Source Find and uses exact case-sensitive text. Results are tied to the current render. Revealing a Markdown match opens its collapsed ancestors, and revealing a delimited-text match scrolls to its row and column. The result uses a separate highlight and preserves the document, Undo history and ordinary selection. Escape and Done close the scope. Command-F remains Source Find. DS-35, DS-67, DS-70–73, DS-100–101 and DS-107 apply.

### Copy as Formatted Prose (115)

Select text in the focused Markdown preview, then choose Edit → Copy Options → Copy as Formatted Prose or the command beside Copy in the contextual menu. The output includes HTML and Unicode plain text. HTML retains selected headings, emphasis, lists, table cells and valid absolute web links. Relative and local link labels are copied as text. The export excludes Preview controls, image resources and render locations. The command verifies the active render, selection and clipboard generation before writing. DS-20–25, DS-70–74, DS-83–85, DS-90, DS-97, DS-100–101 and DS-107 apply.

### Print and publish the rendered page (116, 117)

File → Print… opens Print Options. Choose Source, Preview, or a single contiguous selection in the focused Source pane. Source and Selection offer line numbers and control over wrapping. The system print panel handles paper, page ranges, and the printer. File → Document → Publish PDF… creates a rendered copy at a new destination. It uses the document's paper setup, adds heading bookmarks and portable links, and keeps table headings with their rows across pages. The Save panel discloses omitted assets. Both workflows capture the current document without changing it. DS-20–24, DS-42, DS-67, DS-70–74, DS-83–85, DS-90, DS-97, DS-100–101 and DS-107 apply.

## Table tools (12 December 2026)

111 and 114 review spreadsheet conversions, filter and export complete CSV and TSV previews to new files. 113 previews stable two-key order with optional header protection. Only an explicit unfiltered Apply Sort to Source changes the document. 112 reviews rectangular paste into existing Markdown tables with exact overwrite and growth disclosure. Preserve normal Copy and Paste and one Undo per applied edit. See [table tools](preview-model.md#table-tools).

## Reading and navigation (105, 101, 107)

- Reading Statistics is an explicit Source operation, including read-only documents. A single selection or the whole document gets a local word count and time estimate. Markdown adds heading counts and independent exclusions for code blocks, syntax and front matter. Preserve the selection, bytes, history and keyboard focus.
- Document Outline is optional within the leading sidebar. Follow the active document and caret, keep disclosure state, and reject navigation from an outdated index. Keep Function List and workspace files available independently.
- Reveal in Settings takes a command selected in the palette or an eligible File toolbar item to its shortcut assignment. Highlight and announce the row without running the command, recording a recent command, saving preferences or interrupting a pending shortcut change.

DS-D1, DS-D11, DS-D13, DS-20–25, DS-30, DS-42–45, DS-52, DS-60–67, DS-70–74, DS-80–85, DS-90, DS-97, DS-100–101 and DS-107 apply.

## Writing and Help

**108 Task-based Help.** Help → Find a Task… and native Help topic search expose local instructions for common goals. “Recover a file” distinguishes saved versions, launch recovery and missing files. Where available, a topic shows the matching menu path and current shortcut. Reveal in Settings follows the assignment safeguards of 107. Selecting a topic never runs its command or changes recent commands.

**104 Paragraph focus.** View → Show → Paragraph Focus adds a local, optional bracket beside the current paragraph in Source. The setting starts off. Each view follows its own insertion point without changing the selection, spelling or error indicators, source bytes, Undo or comparison display.

**102 Reorder Markdown sections.** In Source or Both, Document Outline offers keyboard and local drag routes to move a Markdown heading and its descendants among same-level siblings. A sheet previews the source lines, destination line and resulting hierarchy. Only Move Section edits the document. A single Undo restores the previous bytes. Unclear boundaries, read-only or changed targets, multiple selections and affected bookmarks prevent a move. No file is saved implicitly.

## Sharing and portable output

**003 Share rendered content.** In Preview or Both, wait for the current Markdown page. File → Share → Share Preview as PDF… reviews the whole page, including unsaved edits, the document title and eligible links. For a passage, select text in the focused Markdown preview and use Share Formatted Selection… in the same menu. This offers HTML and plain text, up to 256 KiB each. Web addresses can include query strings. Images and local link destinations are omitted. Choose Destination… opens the system picker. The service determines which formats it accepts and how they appear. Cancel to keep the review local.

**075 Drag text to Finder.** Select one continuous range of up to 32 KiB in Source. File → Share → Drag Selection as File… suggests a filename from the first Markdown heading in the selection, falling back to Selection. Choose plain text (.txt) or Markdown (.md). Drag the file icon to Finder or use Save… with the keyboard. Both copy the selected UTF-8 bytes, including their line endings. An existing file keeps its contents. Ordinary text dragging and Drag Excerpt… remain available.

**118 Standalone HTML.** For a current Markdown page up to 2 MiB of source, choose File → Document → Export Standalone HTML…. Choose whether to include TextTank styles and which eligible local PNG or JPEG images to embed. Images start off. Untitled documents can export without images. Review Page… shows the page, omissions and sizes before Save As… creates a new HTML file of up to 32 MiB. Link labels remain without their destinations. Check the visible text and pictures for sensitive details before distributing the file.

These actions leave the open document, its saved file, recovery and Undo history intact. DS-D1, DS-20–25, DS-42–45, DS-52, DS-67, DS-70–74, DS-84, DS-90, DS-97, DS-100–101 and DS-106–107 apply.

## Finder tags (025)

Choose File → Document → Finder Tags… for a saved file. Enter one name per line. Apply adds or removes those names on disk, independently of unsaved text. Cancel keeps the existing tags. Editor Undo acts on text. Use Finder to manage tag colors. Read Only in TextTank protects the editor. File permissions, Finder locks and multiple hard links can prevent tag changes. A failed verification calls for checking Finder before trying again.

In the Workspace Browser, Shift-Tab from the file list reaches the tag filter. Type a complete tag name, including any accent or punctuation. Matching ignores case and color. The Folders section lists matching local files across workspace folders. Clear the field to return to the tree. Open Files and Favorites stay available. Check the partial count when a file is unavailable or a scan reaches its limit. An external change can require Refresh. Undo Last Folder Replace skips a file when its current Finder tags differ from the backup and retains the recovery entry.

DS-D4, DS-D11, DS-20–25, DS-41–45, DS-50–53, DS-62, DS-67, DS-70–74, DS-90, DS-97, DS-100 and DS-107 apply.

## File filters in Find in Folder (047)

Choose Find → Find in Folder… → Filters…. Combine a relative subfolder such as Notes/2026, a syntax language, one full Finder tag, open or closed state and a modification date. All active filters must match, along with your filename patterns and text query. The subfolder is relative to each search root. Use its exact spelling and enable Include subfolders. A comma belongs to the name. Tags ignore case. Language follows filename associations, independent of manual editor choices and spelling language. The date includes the selected day from local midnight.

Search uses saved contents on disk. Open state is taken when Search starts. A modified tab can contain different text. Remove one filter or clear all, then Apply and choose Search. Applying filters clears the old results and patch. Cancel keeps them. To change a named search in place, choose Saved Searches → Edit Filters and select the search. Apply saves its filters and loads the search for review. It keeps your replacement field private. A workspace copy is a separate snapshot. If a saved syntax language is unavailable, select another language or remove that filter.

Check skipped files and partial results. Open files are excluded from disk changes. Search again if a matching file or its metadata changes before replacement or patch export.

## Smart Collections (043)

Choose File → Workspace → Smart Collections… and choose New. Select a folder you’ve added to this workspace. Give the list a name. Optionally enter a single file extension without the dot, a full Finder tag and a modification date. A file must match every choice. Extensions and tags ignore case. The date starts at local midnight when chosen. Files stay in place. TextTank stores the definition privately on this Mac.

The selected list updates automatically while the panel is visible. Press Return on a selected file to open it. An already open document keeps its edits. If the folder moves or is replaced, review it in the workspace and choose the location again in Edit. Delete removes only the collection. Closing, minimizing or hiding pauses observation. Reopening checks the folder again.

The list includes regular local files in subfolders. Hidden items, packages, symbolic links and replacement backups are excluded. Unavailable items can cause partial results. A pass checks up to 20,000 entries, 512 folders and 5,000 matches with a five-second scan budget. Changes during a pass require a fresh pass. On a busy folder, the list can remain unavailable until changes settle. Use Refresh to retry or choose a smaller workspace folder.

## Storage and retention (134)

TextTank → Settings → Files → View Storage and Retention… shows separate file counts and sizes for local history, recovery copies and Reminder export receipts. This read-only view explains retention even when a count is incomplete. It never removes a draft, saved version or receipt. The existing Clear Local History action is separate. DS-D9, DS-D10, DS-44, DS-70–73, DS-80–85, DS-90–92, DS-97, DS-100–101 and DS-107 apply.

## Permissions (135)

Settings → Files explains which operations use Reminders and file access. Checking permission does not request it, enumerate lists, open a file or inspect Calendar events. An explicit action opens System Settings. Local editing remains available after denial. DS-44, DS-70–73, DS-80–85, DS-95–97 and DS-107 apply.

## Private folders (133)

TextTank → Settings → Files → Private Folders… lets a person exclude a workspace folder and its subfolders from recent files. Review the path and choose Make Private. Removing a workspace folder does not remove its privacy setting. Choose the saved entry and Remove Private Setting to end that exclusion.

The setting withholds matching registrations from macOS and filters earlier suggestions inside TextTank. It does not erase macOS or provider records. TextTank publishes no project search index or project activity suggestions. Explicit workspace choices, open tabs, local searches, session restoration, recovery and earlier versions stay available. DS-D1, DS-D9–11, DS-41–45, DS-67, DS-70–74, DS-80–85, DS-90–92, DS-95–97, DS-100–101 and DS-105–107 apply.

## Reading and accessible navigation (099, 085, 097)

DS-D1, DS-D4, DS-20–25, DS-61–63, DS-70–73, DS-84, DS-90, DS-97, DS-100–101 and DS-106–107 apply. Edit → Selection exposes Speech and Look Up within the existing menu limit. Start only on one deliberate focused Source selection. Pause, resume and stop without editing, scrolling or changing focus. A change of passage, language, document, view or application invalidates speech. Highlighting is optional and view-local. Keep system shortcuts available.

Offer dictionary lookup for a visible word or a single-line selection via keyboard, context menu and configured AppKit gesture. Submit only the explicit term. The system controls available sources and results. Preserve keyboard focus, selection direction and Undo. A blank point never implicitly requests the current selection.

The focused Source text area provides native VoiceOver rotors for Markdown headings, supported symbols, confirmed language diagnostics, current editor bookmarks and local Change Bars. Searching returns the target element and exact UTF-16 range. No edit, implicit language tool, scroll, open or file read. See the user guide for bounds and the walkthrough for manual limits.

## Inspect invisible characters (137)

View → Show → Invisible Characters switches on temporary marks in the focused Source pane. A triangle marks a direction control, a rectangle a nonbreaking space and a diamond a zero-width character. They can be intentional. Tools → Inspect Invisible Characters… lists matching characters in the visible rows even with marks off. It shows the Unicode name, code point, line and zero-based UTF-8 byte position in the editor. Press Escape to return to Source. Marks can coincide. The list includes horizontal overflow. Scroll vertically and inspect again for other rows.

Only the first 2 MiB and lines up to 16 KiB are eligible. Dense text can stop inspection before 256 entries. Partial results cannot rule out additional characters. Tools → Inspect Unicode Selection remains available for a specific passage. Nothing changes the document, Undo, layout, clipboard or output. DS-D13, DS-20–24, DS-60–63, DS-70–73, DS-90, DS-100–101 and DS-107.

## Collected excerpts (080)

Collect single, deliberate Source selections across tabs into a temporary ordered list. Preserve repeats and exact UTF-8 text, independent of the clipboard, saved snippets and Append Selection. Allow read-only collection and management. Require a single writable destination for an insertion or selection replacement. Preview the chosen separator and allow keyboard rearrangement, removal, clearing and cancellation. Keep the list until removed or quit. One document Undo reverses an insertion. DS-20–25, DS-27, DS-41–45, DS-65–74, DS-90–92, DS-97, DS-100–101 and DS-107 apply.

## Automation test cases (143)

In Manage Automations → Edit Rules, let the author keep local examples of input and expected output. Run the draft rules with their parameter defaults only on request. Match exact UTF-8 including line endings. Offer a read-only comparison of mismatches. Keep sample text out of exports and external outputs. Preserve ordinary Test Rules, document state, Undo and the clipboard. DS-41–45, DS-70–74, DS-80–85, DS-90–92, DS-97, DS-100–101 and DS-107 apply.

## Suggest tasks from prose (150)

Tools → Automations → Suggest Tasks from Selection… reviews complete selected English requests, commitments and labeled actions in the existing Review Reminders sheet. DS-20–26, DS-42–45, DS-52, DS-70–74, DS-95–97, DS-100–101 and DS-107 apply. Require one nonempty linear selection in focused Source. Work locally with at most 64 KiB of selected UTF-8, 12 MiB of source, 100,000 lines and 100 suggestions. Reject overflow. Never infer a date, priority, file link or recipient. Keep the original sentence visible as the title changes. Inclusion, list choice and sending each require a deliberate action. Preserve document bytes, Undo, recovery and the clipboard.

## Review previous exports (063)

For a new Reminders export from an automation, Markdown or suggested prose, choose the list before reviewing local outcomes. Show each occurrence separately, even for identical titles. Distinguish exact reviewed content from a title-only match in that list. Show confirmed, failed, uncertain and pending attempts. A possible repeat starts unchecked. Keep unmatched rows selected and allow independent changes. Require acknowledgment of incomplete coverage, a nonempty selection and explicit Send. Preserve the source, clipboard and Undo. Canceling the final review must leave the saved list and journal unchanged. This workflow needs no new permission or menu command. DS-42–45, DS-52, DS-70–74, DS-90–92, DS-95–97, DS-100–101 and DS-107 apply.

## Portable snippets and rules (128)

Tools → Automations → Export Snippets and Automations… transfers selected saved snippets and declarative workflows to a new plain JSON file. Import Snippets and Automations… offers a comparison and adds only deliberately included copies. All choices begin off. Never replace a local item, run a tool, infer a Reminders destination, carry over a key assignment, send data, synchronize or include local examples. Preserve byte-exact text, prompts, input and output. New workflows use preview and fresh IDs. Even one writable list requires a deliberate first choice. DS-20–26, DS-41–45, DS-52, DS-70–74, DS-90–97, DS-100–101 and DS-107 apply.

## Extract screenshot text (076)

Edit → Typing → Extract Screenshot Text… accepts one explicitly chosen local still PNG or JPEG. Review the recognized text beside the image, compare individual lines, correct it and explicitly insert or replace one selection. The command palette uses the captured Source scope. One Undo reverses the edit. Stop and Cancel preserve the original. No capture, automatic sharing, clipboard monitoring, camera or table reconstruction. Ordinary Paste stays unchanged.

## Summarize Changes (149)

Compare → Summarize Changes… lets people select 1–100 differences in a complete, current comparison and inspect each change locally. Both inputs may be read-only. Show Original and Show Modified navigate to the captured lines in Compare. Each action requires lines on that side. Changes to a live source, its selection view lifetime or the presentation invalidate navigation. Keep merge selection, approval and external sharing separate. The seven display commands are grouped under Comparison View. DS-20–26, DS-30, DS-41–45, DS-60–67, DS-70–74, DS-80–85, DS-90–92, DS-97, DS-100–101 and DS-107 apply.

## Daily Tasks (070)

Find → Daily Tasks… reads only explicitly selected local Markdown paths, using open edits when present. Group unchecked first lines by civil day, with unclear and undated groups, visible skips, Stop and verified occurrence navigation. See [syntax and limits](DailyTasks.md). Preserve Reminders, source bytes, Undo and recovery. DS-20–26, 41–45, 51, 60–67, 70–74, 80–85, 90–92, 97, 100–101, 107.

## Review Annotations (119)

Use Find → Review Annotations… to save local private comments on exact Source ranges, resolve them and explicitly relocate detached notes. [Workflow and limits](ReviewAnnotations.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Open With (028)

Use File → Document → Open With… to choose a compatible recipient for the saved file or a separate copy of current edits. Check the path before handing it off. [Workflow and limits](OpenWith.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Recognize Table (078)

Use Edit → Typing → Recognize Table… to review a local photo, correct identified cells and insert Markdown or TSV in one Undo step. [Workflow and limits](PhotoTable.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Copy Comparison Link (019)

Use Compare → Copy Comparison Link… to reopen two accessible saved files in order. Review full path exposure, changed versions and display options. [Workflow and limits](ComparisonLink.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Detect Useful Information (066)

Use Edit → Selection → Detect Useful Information… on selected prose. [Workflow and limits](Detection.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Map an Address (067)

Use Edit → Selection → Map an Address… and review the exact address before opening Apple Maps. [Workflow and limits](MapAddress.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Translate Selection (086)

Use Edit → Selection → Translate Selection… to compare and act on a translation. [Workflow and limits](Translation.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Menu Bar Capture (079)

Enable TextTank → Capture → Show Capture in Menu Bar to start notes while another app is active. [Workflow and limits](Capture.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Reusable Automation Steps (142)

Reuse a named automation’s rules and review dependent automations before changes. [Workflow and limits](ReusableSteps.md). DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107.

## Quotations, email drafts and received copies (006, 068, 009)

A separate Service captures one supplied quotation. Show optional editable source fields and the exact effect of tracking removal before creating an independent draft. Never infer the active webpage. File → Share → Draft Email from Selection… reviews the selected body and a separate optional subject. Only explicit approval may request an unaddressed draft from the system composer. Never send. Receive one promised attachment or choose File → Document → Open as Copy… for a local file. After review create a recoverable edited untitled copy. Never adopt a transfer path as a save target. Preserve ordinary file and text drops, clipboard behavior and editor Undo.

## Review many files (144)

Tools → Automations → Review Many Files… applies only saved, fixed editor-text rules to chosen closed local files. Nothing is included by default. Offer keyboard inclusion, complete before/after content and patch, individual reasons for skips and a second confirmation of selected paths. Explicit replacement and Stop preserve all individual outcomes. Keep each original independently recoverable through Find in Folder → Review Backups → Restore File…. Never redirect editor Undo or Undo Last Folder Replace. DS-D1, DS-D6, DS-D9, DS-20–26, 41–45, 50–53, 60–67, 70–74, 80–85, 90–97 and 100–107.

## Suggest a Title (148)

An untitled plain text or Markdown draft offers an editable suggestion from one selected Source passage. Generation is optional and uses only the on-device Apple model. First Heading works independently. Use Name proposes a file name once, when the user next opens Save. It never saves, renames, modifies text or changes recovery.

## Scan from iPhone (077)

From focused Source choose File → Document → Scan from iPhone… and use the system Scan Documents command. A scan supplies one PDF page for local, editable review. New Draft alone creates an independent, edited untitled document with normal recovery. Never replace the selection or save the image. Cancel, interruption, unsupported replies and stale targets must leave the workspace and clipboard intact. Device compatibility needs live verification.

## Import a Reminders list (069)

Tools → Automations → Import a Reminders List… explains full access before listing accounts or reading one selected list. Read-only lists are eligible. Each occurrence starts omitted, including completed tasks. Review exact escaped Markdown before Create Draft rechecks the snapshot and opens a separate unsaved tab subject to local recovery. Import excludes notes, ignores export history and never writes to Reminders. DS-20–26, DS-42–45, DS-52, DS-70–74, DS-95–97, DS-107.

## Mac text replacements (087)

Settings → Editing → Use Mac text replacements in prose is off by default. Source can expand one directly typed shortcut on Space, leaving saved snippet names available. Preserve selections, multiple carets, composition, completion, active fields, Paste, programmatic changes, code and macro recording. The normal document owns the result, Undo, Redo and recovery. DS-60–62, DS-70–74, DS-95–97, DS-100–101, DS-107.
