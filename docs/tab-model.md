# Workspace and tab ownership - Stage 0

Stage 0 replaces the temporary hidden-window tabs with one native workspace window and one rendered editor group. DS-D1, DS-D2, DS-D3, DS-D6, DS-D7 and DS-10 through DS-15 govern the host. Native window tabbing stays disabled. The tab core is Foundation-only in TextTankCore; AppKit ownership stays in TextTankRuntime.

## Identities and invariants

DocumentID identifies one runtime TextDocument, independently of its path or recovery identity. Reopening a path creates a new identity. TabID identifies a view in a group. GroupSlot is 1 through 4. A Clone is a second pane inside the same tab, never a tab or group.

- I1: Scintilla retains the only authoritative text and Undo history per document.
- I2: A group contains at most one tab for each document.
- I3: Future views in different groups share text, dirty/read-only state and Undo, with independent view state. Stage 0 renders only Single.
- I4: Pinned tabs form a contiguous prefix. There is no pin UI in Stage 0.
- I5: A nonempty group has one active member; an empty group has none.
- I6: Layout determines group count; slots are ordered and unique; focused group exists.
- I7: TabIDs are unique across the workspace. Every registered open workspace document has a tab.
- I8: Final-view removal requires successful document close review. Non-final-view removal does not close the document. Clone keeps its separate retirement path.

Core operations validate a proposed copy before committing it. Rejection leaves the original value unchanged. Opening an existing document in the focused group activates it; a new tab appends. Cycling wraps in visible model order. Closing an active tab selects its right neighbor, otherwise its left. Runtime background close captures the old active identity, activates the reviewed tab and returns only after successful close. Cancel leaves the reviewed tab showing. Explicit selection or subsequent document interaction clears the temporary return target.

## Native ownership and presentation

WorkspaceWindowController alone owns the NSWindow, shared toolbar, stable tab strip and mounted presentation. It never becomes an NSDocument's registered window controller and its document is never switched. Each TextDocument retains its own EditorWindowController adapter, registered only to that document. The adapter's native window is nil: it owns the retained editor/Clone/Find/status view tree, not an NSWindow. Its explicit hostWindow accessor is for presentation, never lifetime. Its showWindow selects its tab; its close detaches only that presentation. NSDocument closes no shared window.

TextDocument remains responsible for file identity, byte-faithful encoding, save payload capture, disk conflict checks, recovery and monitoring. Its windowForSheet is a pure host lookup. Explicit native Save, close-review, Print and Revert entry points reveal their captured document before invoking AppKit. NSDocument's native canClose review completes before document.close removes its final tab. Native Save/Save As selectors reach the active document through the host's active adapter, which explicitly forwards document selectors and keeps NSDocument validation. Direct captured-document saves use that document's sheet adapter. A sheet prevents selecting another tab until review completes. Quit retains the existing review-all-before-close policy: Cancel closes no documents. The red close button invokes an injected terminate effect; Command-W, File Close and tab close capture only one document.

The host explicitly mounts/unmounts retained presentation roots and updates title, represented URL, edited marker, responder routing and toolbar validation. Getters do not change focus. The toolbar is created once per host, retains customization and one UUID-dispatched Automations drop-down. Per-tab Find, Clone, caret, scroll and last-focused pane remain in the same editor objects. No document state is reapplied on switches. One workspace frame uses the existing isolated frame policy. There is no New/Open/Close movement or animation; native full-screen transitions remain system behavior.

## Lifetime and routing

Open document, live editor, active tab and visible presentation are separate facts. The runtime registry resolves an editor to a still-open DocumentID and presentation, including detached inactive tabs. Closing unregisters it before late callbacks can apply, even when the editor is retained. Auxiliary panels do not change current document. Search, Run, Function List, automations, utilities, macros, settings, session capture and monitoring use explicit facts; revision, selection and captured identity guards remain required. Standalone owned editor checks may use their actual native window only when no document registry owns that editor; a retired document editor never falls back to that route.

Only the mounted active tab in a visible, non-minimized host runs recurring status work. Recovery and disk monitoring remain document services. Existing event/tick ordering, bounded immutable metrics capture, one worker and stale-revision rejection remain intact. Document metadata events reconcile tabs by TabID; status polling does not rebuild or drive tabs. Metadata changes reuse native controls and preserve focus. Tabs expose selected radio/tab semantics; the strip is Documents. Close targets are at least 28 points with a gap. Tabs shrink before horizontal overflow. A tab whose document has a preview can carry a third control, the eye that switches it between Source and its preview without selecting it, and a Source, Preview and Both section in its context menu; both are specified in [preview-model](preview-model.md#switching-the-mode).

## Empty state and persistence boundary

Closing the final tab keeps the host open and TextTank running, without creating an untitled document. The empty host offers New/Open in the toolbar and menu; document commands are disabled. A group with no tabs shows more than its sentence and its New and Open buttons: see “Empty group” below. Its red close button still invokes Quit. Stage 1 adds the context commands, bulk close and reopen history described below. Stage 2 adds pin/reorder/multiselection UI below; additional visible groups and a layout choice remain excluded from that stage.

WorkspaceLayoutState requires version 1, layout, focused slot and ordered group states. Each group has its slot, active-tab index and ordered tab records containing DocumentID, pinned flag, UTF-8 anchor/caret and first visible line. Validation rejects unknown or missing version, wrong counts/order/slots, duplicate documents per group, broken pin prefix, invalid active/focused references and negative offsets. No text or bytes are stored. A tab record may also carry `viewMode` (`preview` or `both`) and `previewSourceFraction` (the source's share of the width in Both, 0 to 1). Both are optional and are left out for a tab that shows Source, so records written before the fields existed read as Source and a Source tab is written exactly as before. An unknown mode or a fraction outside 0 to 1 is rejected. A tab record may carry `zoom`, the active pane's zoom level, and its split record `otherZoom` for the other pane, each −10 through 60. Both are optional and written only for a pane zoomed away from the Editor Settings default; a pane without one is restored at that default and follows it, so earlier records and unzoomed tabs are unchanged. A level outside the range is rejected. The mode is applied on restore only if the document still has a preview (see [preview-model](preview-model.md#presentation)). All four layout shapes round-trip in codec tests. Nothing writes this value to disk, and existing session/recovery schema and golden fixture bytes stay unchanged.

## Evidence boundary

Acceptance must import actual canonical signed Core/Runtime modules, retain all existing suites and add isolated tab/layering checks. Native controls and owned full-screen transitions are checked separately from physical keyboard, VoiceOver and physical full-screen observation. The latter remain unverified unless observed. Exact candidate manifests, failures and requirement results are retained outside the product checkout. This note specifies behavior; it is not an acceptance claim.

## Stage 1 commands, close review and session-only reopen

DS-12, DS-20 through DS-26, DS-40 through DS-43, DS-52/53, DS-62/70/72/73,
DS-91/92/97/100 apply. Context commands capture TabID without selecting a tab;
Window-menu equivalents use the active tab. Every route, including File Close
and tab close controls, reaches the same command owner and revalidates identity.
New Tab to Right respects the pinned prefix; ordinary New still appends. Pin UI,
reordering and multi-selection are added in Stage 2 below; group UI and saved layouts remain later stages.

Core close plans contain one immutable model snapshot, ordered eligible tabs,
deduplicated final-view documents and their modified subset. Pinned tabs are
excluded from bulk plans; Close Saved keeps untitled, modified and missing files.
Runtime captures document identity/revision/format/file state. It collects all
Save/Discard/Cancel decisions before any save, stops without saves/removals on
Cancel, then performs requested saves. No views are removed unless every save
succeeds and the model/document captures still validate. Completed saves are not
rolled back. Abort restores the original active presentation and responder.
Successful removal updates the shared host once and preserves the nearest
surviving tab and the existing background single-close rules.

Closed-tab history holds at most 20 value records in memory, with file URL,
original group/index/pin and UTF-8 view offsets, plus a disk fingerprint. It holds
no editor, document or text and is never connected to session/recovery storage.
Actual close captures view state before retirement; untitled discard/clean close
records nothing. Descriptor-anchored, cancellable disk work stays off the editor
thread, with bounded history jobs and record/model revalidation. Reopen consumes
only the expected record, reads current disk bytes through the existing captured
file factory, never revives discarded text, preserves an already open document,
and restores clamped position/UTF-8 view state. Missing paths are consumed and
reported; changed disk contents are reported quietly and announced.

The conditional Locate in Workspace item is deferred: the browser has no
select-by-URL contract and needs bounded ancestor loading/selection behavior.
Reveal in Finder and Copy File Path remain explicit captured-file actions.
Native menus retain real disabled items with reasons and standard accessibility
Show Menu; new tab commands have no new key equivalents. Physical keyboard and
VoiceOver observation remain separate from owned automated native checks.

## Stage 2 organisation and transient selection

Pinning and reorder are delivered before multiple selection. Pin/unpin and in-group
reorder mutate only tab values, keep the pinned prefix, and preserve active/focused
identities and the editor responder. Batch pin/unpin retains visible relative order.
New tabs remain unpinned; close and reopen retain the Stage 1 transaction and history.

Selection is a transient Foundation value per group, separate from the version-1
layout codec. Live active membership is mandatory. Plain navigation collapses it;
modifier clicks toggle or form the range from active. Temporary document review and
registration do not silently erase it; a cancelled bulk operation restores its capture.
Context menus capture clicked identity and selected identities once. Missing members
are dropped, a missing clicked identity is a no-op, and newly selected tabs never join.
Close/Pin use the captured set only when the clicked tab belongs to it. Close Other
keeps the captured selection plus clicked tab, so an outside click cannot close chosen
work. Directional, location, New Right and Move commands retain clicked-only scope.
File Close, Command-W and each tab's X remain single-tab actions (DS-D2).

Pointer reorder uses a local mouse gesture with a drop indicator, no system dragging
session or pasteboard. Nothing changes until a valid in-strip drop; Escape, outside
drop, stale membership/order or disappearance cancels. Keyboard Move uses the same
core path. Native checks use synthetic strip positions; physical dragging is unverified.
Stable controls are retained while visual and accessibility child order agree.

Owner clarification, 18 November 2026: "Show the active tab; announce the moved tab’s
position." When active and moved tabs cannot both fit, active visibility takes priority
without changing editor focus. Both are revealed when space permits, and every move
announces the tab's position. This resolves the Stage 2 brief's competing visibility
sentences. Pin is a visible symbol; selected-inactive tabs have an outline distinct
from the active tab's weight/underline. Semantic colors, labels, disabled reasons and
announcements meet DS-14/20-23/40-43/60-63/65/70-74/80-85. Native accessibility Actions offer Add/Remove from Selection and Select Range from Active Tab through the same guarded Core gestures, without default shortcuts. Ordinary Press remains plain selection; stale Add/Remove intents and retired targets are refused. No new shortcuts,
toolbar controls, budgets, saved schema, group UI or Stage 3 commands are introduced.

## Stage 3 groups and shared-view contract

DS-D1/D2/D3/D4/D6/D7/D8 and DS-10-15/20-26/30-31/35/40-43/50/52-53/60-63/65/67/70-74/80-85/90-92/97/100 apply.
The one native host renders Single, Two Columns, Two Rows or Grid (ascending slots,
left-to-right then top-to-bottom). Each group has its own stable strip, active tab,
selection and focusable empty placeholder. Several group-active presentations may be
visible; exactly one focused group supplies global commands. A known empty focused
group returns nil, never the last occupied group's document. New/Open stay available.
Native Focus Group menus (View > Editor Groups > Focus Group) and AX actions provide a keyboard route without unverified keys.

View → Editor Groups → Focus Mode toggles the workspace presentation. The same tabs, editor views, selections and Undo histories stay active. The workspace temporarily detaches its toolbar, collapses each tab strip and status row, and applies the saved column width to the text. Exiting restores the toolbar and uses the current centered-column preference. A large Open and a slow Save each show a small modeless progress window while the bottom row is hidden. Escape cancels the displayed operation. Cancelling Save preparation keeps the edits in the editor and preserves the previous file (DS-44, DS-51, DS-70, DS-100). If writing a recovery copy fails, each view of that document shows the warning above its text until a later recovery write succeeds.


Runtime document registration is by DocumentID, presentation ownership by TabID.
Every tab owns a distinct primary TTEditor, optional in-tab Clone, Find/status tree
and independent view state. Scintilla document references share authoritative bytes,
Undo, dirty/read-only/language; no text is copied into another buffer. A replaceable
live primary is the document service representative. Before it retires, transfer the
single document change/recovery observer to a surviving primary without resetting
revision, savepoint or Undo. Non-final close retires primary plus Clone, callbacks,
observers, timers, forms and NSDocument adapter ownership; no document close, shared
read-only change or recovery cleanup occurs. Cold weak release is required; no hidden
first editor or warmed-up release exception. Final-tab close retains native review;
Clones are not extra tabs. Whole-document results follow same-document successors,
selection-bound results cancel, and retirement chains/stale bindings remain guarded.

Group operations validate a copy and publish model, registry and native tree together
under a main-thread reentrancy guard. Move retains exact view/pin/state; an existing
destination view wins and the source retires. Open in Another Group creates an unpinned
ordinary view without a Clone, copying only initial pane view state; a destination
view already present is focused unchanged. Selected Move captures source identities
in order (clicked outside selection is single), validates all before one commit, and
focuses the resolved clicked/prior-active target. Source selection reconciles after
final active resolution; destination selects the resolved moved set. No cross-group drag.

Layouts add empty groups without moving tabs. Reduction preserves Group 1, appends
removed groups' pins then ordinary tabs in source slot/tab order, and deduplicates
without closing a document. Single collapse designates the focused active TabID as a
global winner: every other view of that document is skipped/retired before it can win
an earlier merge. The exact winner joins at its own source group's turn with its pin,
caret/scroll/Find/Clone state. Other documents retain destination/first encountered
views. If a removed group had focus in a non-Single reduction, focus Group 1 and the
resolved old active document there; empty removed focus retains a valid destination
active or nil. Surviving focus is unchanged. Orientation-only changes preserve groups.

Owner-confirmed Grid Close Group transfers to the lowest-numbered other group and
leaves its pane empty; empty Grid/Single disable it. In two panes, the other group
survives and normalizes to slot 1. A focused closed group resolves its old active
document in the destination; a background close preserves focused group/active.
Organization dedup retires views without adding explicit-close history or prompts.

Menu captures carry a transient live group token, not only reusable GroupSlot.
Remove/recreate invalidates old menus, while orientation-only continuity retains
tokens. History intentionally stores only a slot. Explicit file-view closes record
that TabID's offsets/pin/index even when another view survives. Live-document Reopen
creates/focuses a shared view without disk I/O: new views restore recorded pin,
region-clamped index and UTF-8-clamped viewport; an existing destination stays unchanged.
Session/recovery/all-document search stay one per document; capture selection from
focused or per-document MRU live editor. Chooser rows use TabID plus group identity.

Owner decision DS-D12 (23 November 2026): the layout is chosen from the toolbar's Editor Layout
item, a standard menu toolbar item in the default, customisable toolbar, and from View > Editor
Groups > Editor Group Layout, which stays when the item is removed from the toolbar. Both menus are
built by the group command owner and show one checkmark. Group commands are off while a sheet is
attached; the toolbar is validated again when a sheet begins and when it ends, so the item is never
left disabled after the sheet has gone. No row sits between the toolbar and the
tab strips: the group container starts at the top of the editor area. The earlier trailing layout
picker and its 36-point row are gone, and `TabGroupGeometry.minimumContent` no longer reserves them:
the bare minimum of a two-row or grid layout is 401 points high (two 200-point panes and a divider),
where it was 437. The window's minimum is still 800 by 500, the larger normal size. Native dividers enforce
320 x 200 total group bounds with responsive Find/status, shared chrome counted once,
and screen-aware content/frame fit. Unfittable layout refuses atomically with status
and announcement. Single retains its normal minimum; no gratuitous shrink. Same layout
preserves divider ratios; layout changes reset equal shares, with aligned Grid columns. When the
window is resized the Grid's two rows are aligned again after both have their new width, at the first
row's divider, held between the 320-point minimums: a position is never copied from a row already
resized to one still at its old width (that left the columns out of line and one under 320 points).
The alignment runs when the container is resized, when it is laid out and when a row reports that it
laid out its panes, so it does not depend on which of those AppKit does first. The row that was
dragged leads. A share of the width given up to the other column's minimum is not taken back when
the window widens: the divider keeps the share it then has, as the two-column divider does.
Visible group-active status work is bounded (no per-Clone job); hidden/retired work stops,
while recovery/monitoring remain per document. Reference shortcuts remain unassigned
until conflict verification. Stage 4 extends explicit session persistence below; extra
windows, tear-off, comparison/AI engines, named collections and automatic restore remain outside this contract.


## Stage 4: document targets and explicit session layouts

`DocumentTarget` is a Foundation value: runtime DocumentID, shared editor revision,
load epoch, byte length and oriented UTF-8 selection ranges captured on the main actor
when work starts. It contains no tab, group, pane, path or focused-editor reference.
Runtime resolution retains the same open TextDocument identity through switches, moves,
layout changes, collapse and non-final view closes. Final close invalidates it; reopening
the same path cannot revive it. A successful reload advances the document load epoch,
even for identical bytes; failed reads that change nothing do not. Results require both
the captured epoch and the expected-revision bridge guard. Read-only rejection names
the document. Future comparison and AI consumers must use this contract.

An automation chooses the focused group's active view at workflow invocation. For the
modeless palette, this is Run, not opening/Cancel; after Run starts the target is frozen
before parameter prompts, progress or preview. Selection drift of a still-live origin
view remains a rejection. If that view retires while the document survives, apply to the
same document's representative using captured byte ranges, without substituting a
survivor's selection or moving it to fake a match. One result remains one grouped Undo.
Every source-bound output revalidates identity, revision and reload epoch after preview;
file output revalidates again after its Save panel. Closed or stale sources cannot create a
result document, export or update the clipboard. Selection input also checks live-origin
selection drift; whole-document external output ignores caret-only changes and may export
from a read-only source. Independent clipboard/file inputs do not bind unrelated documents.
Direct deterministic automations gain no required preview or confirmation. UUIDs route
workflows; names remain editable data. Existing standalone native editor clients retain
their explicit view/window-lifetime behavior, separate from real document targets.

`WorkspaceSession` version 1 gains Optional `layoutState`; absent remains the old wire
format and golden bytes. Session documents/text occur once per NSDocument. Layout tabs
store SessionDocument IDs (not live runtime IDs), ordered groups, focused group, active
indices, pins and per-view selection/first visible line. Restore allocates fresh runtime
and recovery identities, maps saved IDs explicitly and creates shared views of each
single restored Scintilla document/Undo history. View offsets clamp to UTF-8 boundaries.
A split tab also records its other pane's selection and first visible line, the two horizontal
scroll positions, the focused side and the vertical divider's proportion. This optional v1
metadata restores the Clone inside the same tab on automatic or explicit layout restoration.
The tab's existing range and first visible line still refer to its active pane for older readers.
Tabs without split metadata restore one pane. Split panes also retain their individual Wrap
settings. A wrapped viewport records the physical document line and wrapped subrow at the top.
An inactive tab retains these positions until its divider and pane widths are available. The
native view completes the scroll as it paints the visible rows. An original that now opens in
deferred large-file mode stays unwrapped until the user chooses otherwise. Older split fields
without Wrap metadata use the current wrapping policy and their saved display rows.
The original strict SessionDocument selection/format/text/envelope validation remains.

All documents and the layout policy are validated before any document opens. Invalid,
unknown/missing-document, unsupported or malformed optional layouts are recoverable:
valid document snapshots still restore. Empty workspaces use the valid saved layout if
it fits, otherwise Single Group in session order with one view per document and a visible
announcement. Nonempty-workspace safety takes precedence over this fallback: preserve
existing layout, tabs and focus group, append restored documents to the captured focused
group and announce that the saved layout was not applied. Determine the policy before
creating documents and revalidate it at actual Restore after any modal/inspection wait.
Confirmation describes whether the saved layout will be applied. Original files stay
untouched; every snapshot opens as a new unsaved document. Existing session original-file
inspection remains explicit, off-main and once per document.

Recovery keeps its existing format and one snapshot/document; relaunch recovery yields
one document/view and never restores a layout. A later explicit session restore creates
new independent unsaved documents, intentionally not content-deduplicated with recovery.
Closed-tab history stays transient and is never serialized. No automatic last-session
reopen, second workspace window, collections, comparison engine or AI provider is added.
DS-14/20-23/35/40-43/62/70-73/84/90-92/100-101 govern these additions.

## Docked Workspace Browser

Owner decision DS-D11 (23 November 2026); DS-10/11/13/15/20-23/60/62/63/67/70-74 apply. The Workspace
Browser is a sidebar inside the one workspace window. There is no browser panel: View > Workspace
Browser, the Command Palette, Add Folder to Workspace and Monitor Current File all reach the same
docked view. The browser's store, lists, open route and encoding offer are unchanged; only the view moved.

The window's content is one root split, `WorkspaceSidebarSplit`. Its last pane is the editor area (the
editor group container), which is never removed or rebuilt. The sidebar is
inserted before it when shown and removed when hidden, so 1, 2 or 4 groups, their dividers, Clone
panes and each tab's Source, Preview or Both share whatever width remains, exactly as they shared the
whole window before. The sidebar draws on the window's background: no `NSVisualEffectView`, no
source-list material, no change to the custom-materials budget.

Widths come from `WorkspaceSidebarGeometry` in the Foundation-only core. The sidebar is at least 260
points, at most 480 and 280 by default; its divider is 1 point and can be dragged between those
bounds, never past the point where the editor area would lose the minimum of its layout
(`TabGroupGeometry.minimumContent`). Only a drag changes the remembered width. The collapse rule at
small sizes is explicit (DS-67):

1. While the sidebar is shown the window's content minimum is the editor layout's minimum plus the
   divider plus 260 points. The editor minimum is 800 by 500 for every layout: two columns need
   2 x 320 + 1 = 641 points and two rows 2 x 200 + 1 = 401, both under the normal 800 by 500, and
   the groups' strips and 28-point status rows are inside each group's 200. So the minimum with the
   sidebar is 800 + 1 + 260 = 1061 by 500 for one, two and four groups. At that size a group is
   800, 399 or 399 by 249 points and its source and preview in Both at least 199 each. It is never
   lower than the minimum without the sidebar, and hiding the sidebar restores that minimum.
2. Showing the sidebar in a narrower window grows the window to the new minimum and keeps it on
   screen. A full-screen window, a split-view tile included, is never resized: its room is the
   content it has. If the screen, or the full-screen content, cannot fit the minimum, the request
   is deferred: a status message says the sidebar will appear when there is room.
   The same test runs whenever the window is resized, changes screen, enters or leaves full screen
   or changes its editor layout: a shown sidebar that no longer fits is hidden with a status
   message, so the editor groups never fall below their minimum. A sidebar deferred or hidden for
   want of room is waiting: View > Workspace Browser carries a mixed mark and a tooltip that says
   so, and choosing it withdraws the request with a status message. While it waits it is shown,
   without taking the keyboard, as soon as it fits. The saved layout records waiting as
   `sidebarShown` false with `sidebarAwaitsRoom` true, so a build without that key reads hidden.
   Restoring a waiting layout tries again and says nothing, whether or not it fits.
3. A narrowing window takes width from the sidebar first, down to 260 points. The editor groups keep
   at least 320 points each.
4. Inside a group, Both keeps its own rule: source and preview keep 120 points each while there is
   room and otherwise share the width equally.

Nothing collapses to zero and no pane overlaps another; the sidebar's own controls fit at 260 points.

View > Workspace Browser keeps its command identity and has no shortcut. It is a toggle with a
checkmark (DS-22). Choosing it while hidden shows the sidebar and moves the keyboard to its list;
choosing it while shown hides the sidebar. Escape in the sidebar returns the keyboard to the text and
leaves the sidebar showing. Hiding returns the keyboard, if the sidebar held it, to the view that had
it before, or to the active tab's editor when that view is gone. Showing for another reason (a
restored layout, Add Folder, Monitor Current File) never moves the keyboard. None of these changes a
document, its selection, scroll position, Undo history or the active tab. In the list the arrow keys
move, typing selects by name, and Return opens the selected file or selects its tab, expands a folder,
or shows an open document. The sidebar is an accessibility group named "Workspace Browser" holding an
outline labelled "Workspace files". Open Files appears above Folders. Both groups have disclosure
triangles and can be collapsed independently. A context click on a row opens its menu. Control-Return
or the accessibility Show Menu action opens the same menu for the selected row. It offers Open,
Refresh, Add Folder and Remove Folder. Only saved roots can be removed. File → Reopen Recent File
and Quick Open provide access to recent files. Tab and Shift-Tab return to the active editor or
preview. With no document open the outline keeps keyboard focus.

`WorkspaceLayoutState` version 1 gains optional keys: `sidebarAwaitsRoom`, above, and `sidebarShown` and `sidebarWidth` (points,
greater than 0 and at most 10,000; clamped to the bounds when applied). A workspace whose sidebar was
never shown writes neither, so its files and the golden fixtures are byte-for-byte unchanged. Once it
has been used both are written, `sidebarShown` as true or false. A layout without the keys changes
nothing when it is applied, which at launch means hidden: an older file opens as it always did. The
automatic launch file carries the layout, so the sidebar's state returns at the next launch. It is
applied at launch even when last session's documents are not reopened, because it describes the
window, as its frame does. Restoring an explicit session applies the keys its layout has.

Physical keyboard, VoiceOver, pointer dragging of the divider and full screen with the sidebar shown
have not been observed; the native checks drive the same views and commands in an owned window.

## What a tab shows, the mouse and the list of open tabs

A tab's title is the document's name and nothing else. State is drawn beside it, as shapes with
words behind them, never as a character in the title and never by colour alone (DS-62):

- **Edited.** The close button shows a filled dot instead of its cross. Under the pointer, or while
  the close button has the keyboard, it shows the cross. It is the same 28 by 28 button with the
  same action, so a click on the dot closes through the same Save / Don't Save / Cancel review as a
  click on the cross (DS-12), and an edited tab never looks as if it cannot be closed.
- **Changed outside TextTank.** A warning triangle between the title and the close button. Its
  tooltip gives the document, the notice and what to do next (DS-85).
- **Selected for comparison.** A pair of opposed arrows in the same place, with its own tooltip.
- **Pinned** remains the pin in place of the document icon; Source, Preview and Both remain the eye.

A press on a state symbol is a press on its tab's title: a click selects the tab, a drag reorders
it, and a Control-click or secondary click opens the tab's menu. The symbols are not accessibility
elements. The tab's own label says the same thing in words, so it is said once, and the strip's
published children (each tab, its eye while shown, its close button, then the list of open tabs) are
the whole of what is offered. The symbols are 16 points wide with four points on either side, so the title, each symbol, the
eye and the close button never abut (DS-14, DS-74).

The tab's own accessibility label is one whole string for each combination of what the tab shows,
pinned and edited ("notes.md, pinned, edited, showing Preview"), and one whole sentence form around it
for an outside change, for comparison and for the two together ("notes.md, edited. Changed on disk.
Selected for comparison."), so each can be translated as a whole (DS-84).

**What gives way when a tab is narrow.** Tabs shrink from 220 to 130 points before the strip scrolls.
From the trailing edge, in order of who keeps their place:

1. the close button, which is also the edited dot: always;
2. the eye of a tab in Preview or Both: always, because it is state;
3. the outside-change symbol: always, because it warns that a save may overwrite other work;
4. the comparison symbol: only while the title keeps 50 points, the width a title has beside the eye
   at the minimum;
5. the eye a Source tab shows under the pointer: only while the title keeps 82 points.

So a 130-point tab shows close, and at most one of the two symbols, the outside change first; a
130-point tab in Preview or Both shows close, the eye and the outside change, and its title keeps 30
points. Whatever is not drawn is still in the tab's tooltip, its accessibility label and the list of
open tabs.

**Tooltip.** A tab's tooltip is the file's full path with the home folder written as `~`; a document
with no file shows its name. When the file changed outside TextTank the notice follows on a second
line. Only the home folder itself is abbreviated, not a sibling whose name starts the same.

**Mouse.** A click with the other (middle) mouse button closes the tab it is pressed and released
on, anywhere on the tab, without selecting it first. It goes through the close button's route
(`WorkspaceWindowController.closeTab`), so unsaved changes get the same review and Cancel leaves
everything as it was (DS-12). Pressed on one tab and released on another, or on the empty strip, it
does nothing. A double-click on the empty part of the strip focuses that group and runs the same
action as File > New. Both presses of the pair must land on the empty strip, within the double-click
interval, with the same tabs in between: a first click that closed the last tab, ended a reorder or
otherwise changed the tabs leaves the second with nothing to pair with. A double-click on a tab is two clicks on that tab and nothing more. A tab's
controls take their own clicks, so the end of a reorder never counts as a click on the strip. The
window's frame has first refusal over its inside edge (`FrameTextClick`): a point the frame claims is
never treated as empty strip, so AppKit's own handling of a double-click there is untouched.

The strip has no scroll bar. With the system set to always show scroll bars, or on a Mac with no
trackpad, a scroll bar is not an overlay and would take its height from the 32-point strip, cutting
the tabs off. The strip scrolls with the wheel or trackpad, selecting a tab reveals it, and the list
below reaches every tab.

The New Document (+) button follows the last tab in each group and uses the same semantic label color as the tab text (DS-60). When tabs overflow, it stays visible beside the open-tabs list. It uses File → New in the clicked group and participates in keyboard and accessibility navigation (DS-14, DS-20, DS-70, DS-73, DS-74).

**The list of open tabs.** When a group's tabs are at the 130-point minimum and still do not fit, so
that its strip scrolls, a chevron pull-down appears at the trailing end of that strip, outside the
scrolling area beside New Document. Both controls have 28 by 28 targets; the tabs keep their own separated close
targets (DS-14, DS-74). It is hidden whenever the tabs fit (DS-10). It lists that group's tabs in
strip order, with a checkmark on the active one; each row's title says in words when the tab is
pinned or edited ("notes.md, pinned, edited"), a pinned row carries the pin, and a row's tooltip is
the tab's tooltip (DS-62). Choosing a row selects the tab exactly as a plain click on it does and
scrolls it into view. Each group has its own list. It is an ordinary system pull-down (DS-11): it
takes the keyboard with Full Keyboard Access, is the strip's last accessibility child and is labelled
"Open tabs in this group" (DS-70, DS-73). It is filled when it opens and holds no state of its own.

The native checks for this section are `Tests/TabStripChecks.swift`, run by
`scripts/test-preview-ui.sh`, which does not need the key window. They press the real controls with
synthetic events in an owned window. Not observed: a physical pointer, middle button and tooltip
display, VoiceOver, Full Keyboard Access, and the review sheet of an edited tab closed by the dot or
the other mouse button (a check may not present a sheet; the route is the close button's own).
## Keyboard areas of the window

DS-73 (23 November 2026); DS-20/23/70-72/84 apply. Window > Move Focus holds two commands, Move Focus
to Next Area and Move Focus to Previous Area. Their default keys are F6 and Shift-F6; each also
answers Option-Command-` and Shift-Option-Command-`, for keyboards whose function keys need the Fn
key. All four are yielding defaults (`DefaultShortcutItem`), and no menu command, editor key binding
or reserved system shortcut uses them. AppKit lists the open windows at the end of the Window menu,
and they count towards its twenty items (DS-23), so the menu keeps sixteen of its own: Move Focus is
one submenu, and the five commands that close several tabs at once (Close Other Tabs, Close Tabs to
the Left, Close Tabs to the Right, Close All in Group, Close Saved Tabs) are in Window > Close
Multiple Tabs. They keep their identities, validation and titles, and every tab's own menu still
lists them at its top level. Close Tab stays at the top level of Window.

The areas form one ring, visited in this order and back:

1. the Workspace Browser, while it is shown (its list takes the keyboard);
2. for each editor group in its usual order: the tab strip (the active tab's title), the find bar
   or Go to Line, whichever is shown (its field), the text, and the status row (its first item);
3. a group with no tabs is one area: its New button.

The text is each pane of a split view in turn. A tab that shows Both offers its source and then its
preview. A tab that shows Preview alone offers only the preview: its hidden source is never given the
keyboard, because that would change the tab to Both. With the keyboard in no area, the first move
reaches the focused group's text.

Moving the keyboard changes no selection, no scroll position and no group's active tab. The group
that receives the keyboard becomes the focused group, as it does when it is clicked, so commands act
where the focus ring is. Each move is announced by the area's name, with the group's name when there
is more than one ("Tabs in Group 2, Right."), and the control that has the keyboard draws the
standard focus ring (DS-71, DS-72).

Inside an area the group surface handles the keys its controls pass up:

- Tab strip: Left and Right Arrow move from tab to tab without selecting; Tab and Shift-Tab step
  through every control, so a tab's mark and close button are reached, and after the last tab the
  list of open tabs while the tabs overflow; Space or Return presses the control (a title selects
  its tab and puts the keyboard in its text); the strip scrolls only to show the control that has
  the keyboard.
- Status row: Left and Right Arrow, or Tab and Shift-Tab, move between the items, including More,
  an operation's Cancel and a follow-up button while they are shown. Space or Return presses a
  button (position opens Go to Line, language opens the chooser).
- A pull-down (a status field, More, the list of open tabs) opens with Space only.
- Empty group: the arrow keys or Tab move between its buttons; Space or Return presses one.
- Tab past the last control of an area, or Shift-Tab before the first, moves to the next or previous
  area.
- Escape returns the keyboard to the group's text. In a group with no tabs it returns to the text of
  a group that has some. The two bars keep their own Escape on every control: the find bar closes
  (DS-35), and Go to Line puts the caret, selection and scroll position back and closes.
- Moving out of Go to Line with Move Focus is the same as Escape there: the bar closes and nothing of
  the line that was previewed is kept. Only Return goes to the line.

## Empty group

DS-10/20/67/70/73/84/85/100 apply. With one empty group, the workspace centers a start area
with a Finder drop invitation, New Document and Open File… buttons, and recent files. Keyboard shortcuts
expand on request. In a split layout each empty group keeps its compact arrangement, with the
shortcut hints directly below the buttons and any status message. Finder file drops open
through the normal document controller, including on an empty group, the tab strip, the
sidebar and a rendered web preview. Dragged text in the source editor keeps its editing behavior.

The hint names up to four commands in secondary label style, one whole sentence each: New, Open,
Quick Open and the Command Palette. Each sentence carries the key its menu item has at that moment,
read from the menu bar, so a shortcut assigned in Settings, or a default that gave way to one, is
what is shown; a command with no key is named by its menu instead ("Choose File > Quick Open… to
find a file by name."). VoiceOver hears the key in words. The rows are brought up to date when the
group becomes empty, when tabs change and when the window becomes key again.

The list contains up to five recent files, newest first, under the heading "Recent files". Each
is a button named for the file, with the path as its tooltip; two files with one name also show
their folders. Activating one focuses that group and opens the file there by the Workspace Browser's
route, the one File > Workspace > Reopen Recent File uses. The list is the one File > Open Recent
shows. Files that no longer exist, and folders, are left out: at most twenty entries are checked,
on a utility queue, and an answer that arrives after a newer question is dropped. A host whose
support directory is isolated reads no list of the person's and shows none unless it supplies one.

In a compact group nothing is clipped. The sentence, the buttons and a message always stay. Hint rows, then recent
files, are added while they fit the group's height; the first that does not fit, and everything
after it, is hidden, and so is a sentence wider than the group. A hidden row takes neither the
keyboard nor VoiceOver. At the least group size, 320 by 200 points, the four commands fit and no
recent file does. The buttons are keyboard stops of the group's area (see “Keyboard areas of the
window”): the arrow keys or Tab move between them and Space or Return presses one.

The strip remembers where the pointer is in its own coordinates. When it is laid out again or moved
without the pointer moving (the sidebar or the group layout changed from the keyboard), it asks the
window for the pointer again, so the cross and the eye are on the tab that is now under it. Every
tab menu, from a secondary click, a Control-click or the accessibility Show Menu action, is shown
through one of the strip's two presenters, which checks replace so that no menu is tracked on the
desktop. A check likewise injects the close decision (`TabCommandController.decisionHandler`), which
a single edited tab's close now honours in place of its review sheet, as a bulk close already did.

### Path bar

Each tab has a path bar below its tab strip. View > Editor Groups > Path Bar toggles it across tabs. Focus Mode temporarily hides it. Back and Forward share the window’s bounded history of deliberate jumps. The file menu offers enclosing folders. The definition menu follows the current syntax tree and rechecks its revision before selecting text. History keeps a live UTF-8 position through edits and Undo. On reopening or reloading a file it can recover a unique short source line. Ambiguous lines use the saved coordinates. Menu labels use the function, Markdown section or CSV heading, with source text or coordinates as a fallback. The CSV headings preference applies here too.

When you scroll past a function’s declaration, its heading stays above the source until you leave the function. Each split follows its own position. Focus Mode hides the heading.

Edit > Typing > Complete Word offers words from the current document alongside the language’s built-in suggestions. Press Return or Tab to accept a suggestion, or Escape to dismiss it. In Settings > Editing, enable “Suggest words as I type” to see matches after typing two characters. Document suggestions cover files up to 2 MiB.

Choose Edit > Typing > Manage Snippets to save a reusable piece of text. In the snippet, write ${1:name} to make “name” the first field, $2 for the second field, and $0 for the final position. A repeated number selects all its copies together. Insert Snippet lets you choose by name. Tab moves forward, Shift-Tab moves back, and Escape ends field navigation. Inserting a snippet is one Undo. Text in a snippet is always inserted literally apart from its numbered fields and backslash escapes.

A clean tab shows its close cross when active, under the pointer or when its close button has keyboard focus. An edited tab retains its dot until the pointer or keyboard reaches it. Each Close action still has a 28-point target and a document-specific accessibility name.
