# Read-only comparison model (D1)

D1 consumes Foundation TextSnapshot and ReviewChangeSet. Scintilla remains the one mutable authority for every real document. A comparison has two immutable captured texts, never a second editable version of an open document. No apply handle, merge, patch, filter, provider, network or persisted comparison is introduced.

In **Compare → Compare Text…**, choose **Last Commit and Tab**, select a saved tab, then choose Compare. The original side shows the file at the local Git HEAD. The modified side shows the tab, including unsaved edits. The original encoding defaults to a Unicode BOM or strict UTF-8. Choose an explicit encoding for other text. Refresh keeps the captured commit fixed. Start another comparison to read a newer commit.

Only Compare starts the system Git, with one bounded read in the file’s folder, a 30-second timeout and a 4 MiB output allowance. Network fetching, replacement objects and optional locks are disabled. Closing the picker cancels the child process. Missing commits, untracked files and failed reads leave the document as it was. DS-21, DS-23, DS-44, DS-70, DS-73, DS-97 and DS-100 apply.

## Capture and lifetime

One MainActor CompareService entry accepts immutable snapshots or explicit source inputs. Resolve document identity before prompts, capture synchronously, then use only Sendable values off-thread. Revalidate identity/revision/reload epoch after awaits and before delivery. Completed stale views remain labelled Out of date; in-flight stale results are dropped. Refresh is explicit and replaces both inputs as one generation; no menu validation, polling or view toggle reads disk/clipboard.

Whole-document capture may resolve a surviving representative after nonfinal view retirement. Selection capture also holds a weak exact originating editor and refuses empty, multiple, rectangular or split-grapheme ranges. The selected slice is freeText plus a parent binding, not a mis-sized DocumentTarget. It inherits the 16 MiB whole-parent admission. Selection Refresh only uses that same still-live view; retirement disables Refresh until an explicit new source choice. Same-path reopen never retargets a binding. Caret/focus/group/pin operations do not invalidate whole-document bytes.

Select for Compare freezes the clicked document's capture/stamp, with a non-color/accessible tab cue. Compare with Selected uses the marked Original and clicked Modified even when focus differs. Reject missing/closed/stale marks or the same live DocumentID (including clones), including direct service entry. Unbound historical value snapshots may compare versions of one document without Refresh/live-current claims.

File capture uses strict FileCodec and the bounded no-follow regular-file reader, up to 16 MiB per source both raw and decoded. Clipboard reads occur only on explicit clipboard Start/Refresh and use the injected runtime capability. AppKit can allocate an offered clipboard representation before admission; input limits are not process-memory bounds. File encoding/BOM metadata is distinct from exact decoded UTF8 text. Only a complete empty change list reports **Byte-identical text**, with decoded-text qualification and visible encoding/BOM metadata.

## Pure projection and resource limits

CompareCore is Foundation-only in TextTankCore; Runtime owns UI, source binding and scheduling. One validated ReviewChangeSet supplies both views. Validate snapshot IDs, bounds, monotonic line-aligned blocks and byte/grapheme highlight boundaries before presentation. Equal logical side slots pair unchanged/changed source lines, with nil for absent-side geometry. Unified rows retain unchanged once and changed original then modified lines. Every content segment names its source range; synthetic gaps, EOF placeholders and collapse summaries contribute no bytes. Reconstruct both inputs exactly, including mixed EOL and missing final newline. Empty input has zero source lines.

Read-only Compare admits up to 16 MiB per side. Edit proposals, merge and patch export retain their 8 MiB ceilings. A bounded line-index overload may reuse F0's scanner with explicit caller policy/token/hooks; never silently select the correctness30s profile for UI. D1 projection starts at32m work/2s/128MiB explicit workspace/64MiB output/500000rows. Charge indexing, equality/range checks, grapheme boundaries, construction, collapse and navigation; cancellation polls within1024 charged operations plus documented bounded opaque calls. No huge unmetered line token arrays or quadratic work. Default large inputs may stop explicitly; incomplete never means identical. Inline exhaustion retains complete line results with a separate warning.

Three context lines are shown around changes. The first logical row remains visible, matching Scintilla's unhideable source line zero; fold counts exclude that retained row. Fold only unchanged runs outside their union; accessible summaries expand individually/all. Next/Previous do not wrap (initial Next first/Previous last). Mode switching preserves change ordinal, expansion/whitespace and independent positions without recomputation or I/O.

## Native presentation and commands

DS-10-15,20-25,30-31,40-45,50-53,60-63,65-67,70-74,80-85,90-92,95-97,100-101 apply. Comparison is a nonmain ToolPanel, native title/toolbar, keyboard/Window-menu reachable, Escape/Command-W closes it, remembered frame. Source picker is modeless with owned async file sheets, retained invalid choices and inline refusal. System Find shortcuts remain unchanged (DS-25). Compare commands have their own top-level Compare menu, including Compare with Saved Version (DS-D4, 23 Nov 2026); tab context routes share definitions and validation.

Side renderers are independent snapshot-only TTEditors, never shared with a source or registered as documents; text is exact, Undo reset, readOnly locked. Unified is a virtualized native table over source rows. Neither enters session/recovery. Key comparison/picker routes must not dispatch editing/Save/Undo/macros to the workspace left main by ToolPanel. Both source/view controls and change cues have scoped AX labels; announce status/navigation, not progress ticks. Text>=4.5:1 and marks>=3:1 in light/dark with words/symbols, never color alone. Layout minimum720x420, native toolbar overflow, no essential truncation. Wrap off by default, explicit toggle.

## Provisional integrator bridge agreement

The integrator authorizes an owned geometry prototype before final API commitment. Existing firstVisibleLine is a display-line getter; do not use selection-changing restoreClosedTabView for scrolling. Reserve indicators21/22 and markers2/3/4, preserving search20/bookmark1/history-marker21-24/folds25-31. Add typed decoration, stream/rectangle query, visible/document-line+subline/wrap mapping, selection-free viewport setters, nontext annotation/gap/collapse helpers and coalesced scroll notification. No raw-message escape hatch. Header/helper additions stay grouped; separately required notification/appearance callback hunks are explicit and do not reformat neighbors.

Logical absent rows require virtual space, including external leading/empty spacers where no preceding line exists; never insert padding newlines in side text/snapshots. Wrapped row heights and hidden runs require engine display/source mapping plus actual geometry evidence. Reentrancy/generation guards prevent peer-scroll loops. Resize/zoom/wrap rebuilds geometry without diff. Prototype unequal leading/trailing/middle, empty and wrapped cases, then commit final typed API semantics before full D1b. If required geometry fails, revise/review the plan rather than cut behavior.

At most two result windows/one active pipeline; queued/running work has indeterminate progress and Cancel. Virtualize native cells and batch at most512row operations with an8ms target main-loop slice; measure opaque capture/line shaping separately. Closing releases snapshots/tasks/observers and drops late generations. Guards are provisional, not measured speed or RSS promises.

## Evidence and stop

Retain all54 accepted suites/seven document-native processes and add pure layering/projection plus native controller checks using actual signed modules (Tests sources only, no product TESTING). Author and different verifier build/run full canonical checks/default100MiB/static/provenance, inspect optimized Release, retain failures/identities. Maximum two formal product repair rounds. Physical wrapped reading/keyboard/VoiceOver are partial until observed by a person; native geometry/tree evidence still required. After acceptance update report preserving all44previous pages, safely deliver exact verified Release/latest-only installation, then stop after D1.

## Final typed bridge agreement after owned prototype

The owned canonical signed e7748201be2b3c1e9ab9162f768c35026ff320c4 prototype passes17 native assertions: virtual annotations align unequal internal changes, external leading height aligns source line zero, empty engine placeholders add no source bytes, measured wrap-count compensation aligns a subsequent unchanged line, and decoration/fold clear preserves text/revision/savepoint/selections/bookmarks. This is geometry evidence, not physical VoiceOver or a complete D1 window check.

The integrator agrees to the grouped header/implementation helpers now present: comparisonPresentation; selectionIsRectangular; onComparisonViewportChange; comparisonTopDisplayLine, comparisonHorizontalOffset, comparisonDisplayRows and comparisonLineHeight; source/display line, wrap-count and byte-y queries; batched addComparisonHighlights (512ranges/layer), clearComparisonPresentation, virtual gap, hidden-line and whitespace helpers. The independent snapshot owner supplies external leading space and a native scroller; annotations are limited to32760rows per owning source line to avoid the engine's signed-short count overflow. A larger required gap stops presentation explicitly, never inserts bytes. Source line zero remains visible; pure folds omit its logical row. Marker/indicator styles refresh in the existing palette hunk; scroll/zoom callbacks coalesce in the existing notification hunk. No selection-changing scroll API, generic native-message escape hatch, source sharing, Vendor change or application path is approved.

Native geometry integration also uses the typed `comparisonFont` property: its getter reads the source view's style-zero font/zoom without copying text, while its setter works only on independent comparison renderers, synchronizes both pane scales and resets only their view zoom. It uses existing checked font setters. Unified cells retain that same font. This small additive bridge amendment supports the planned zoom/resize geometry and typography obligations; final native checks must verify it together with the existing17-assertion prototype. No real-document font, text, selection or history is set by this property in D1.

Long unified lines use grapheme-safe source segments (normally4KiB, a single cluster at most64KiB), with explicit continuation rows and exact byte reconstruction. This keeps native table cells bounded and their complete content horizontally reachable. Source line numbers and final-newline/EOL labels remain original coordinates. Oversized single clusters stop presentation explicitly; they are never split or repaired. Frame/zoom/collapse changes restore a logical row/subline anchor, not an obsolete display-line index. A failed or cancelled native refresh restores the prior completed captured pair and labels it out of date.

Explicit standalone file encodings are available in the picker; Automatic accepts a Unicode BOM or strict UTF-8 without guessing legacy text. Tab and Saved File uses the document’s last saved encoding by default, pins its saved location and invalidates the captured pair if that location or save state changes during a read. Explicit Refresh resolves the current saved location. Validation and polling perform no file reads.

Native split-view delegates clamp both actual pane frames to240points when the comparison is resized or its divider dragged; the root remains Auto Layout. This is verified after resizing a wider window to the720point minimum. Target-Mac observations include a roughly half-second opaque Scintilla load/shape pause on a2MiB single line; the8ms target applies to explicit row batches, not those opaque operations or process RSS.

Final native boundary amendment: the existing TTContentView incoming drag handlers refuse immediately for comparisonPresentation renderers, before pasteboard reads or asynchronous document-open dispatch. Ordinary editor drag behavior is unchanged. The existing blank-row gutter filler is hidden only for comparisonPresentation so synthetic non-source rows receive no invented source line number; real Scintilla source numbers remain. Both use the existing typed mode flag, with native assertions and no public message API.


## D2 consumer extension

D1's captured read-only presentation and bridge agreement remain intact. [merge-model](merge-model.md)
owns explicit source-document application through Foundation and complete UTF8 patch export. Destination
selection never means editing these independent scratch renderers. Comparison capture additionally
records shared insertion-EOL/readOnly metadata; saved-file association also binds the saved digest.
Metadata-only changes invalidate application/export until explicit Refresh. A known own merge derives
fresh parent/slice coordinates (including empty), retains the opposite captured value without I/O and
queues normal bounded recomputation. Pending own commit suppresses only its synchronous stale callback;
other windows and final post-await guards still invalidate. Interrupted postcommit work stays visibly
stale and says applied changes remain. Native auxiliary jobs share the one service computation slot.

While the Compare Text… source picker is open, Option-Command-L selects Last Commit and Tab. This shortcut only changes the source selection. Return starts the comparison.

## Reviewing selected changes

Compare → Summarize Changes… uses the exact captured changes, even with two read-only inputs. Choose up to 100 changes and press Return. Browse the results with the arrow keys. Show Original or Show Modified closes the sheet and reveals the first line on that side. For a selection, line numbers start at the beginning of the captured text. Reopen the sheet to start at the current change. Escape cancels. Merge choices and the full Share Change Summary remain separate. Side by Side, Unified, Linked Scrolling, Collapse Unchanged, Expand All Unchanged Lines, Show Whitespace and Wrap Lines are in Compare → Comparison View.
