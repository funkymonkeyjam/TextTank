// SPDX-License-Identifier: GPL-3.0-or-later
#import <AppKit/AppKit.h>
NS_ASSUME_NONNULL_BEGIN
/// Posted by -retireInFavorOf: on the main thread. The object is the view about to leave its
/// window; userInfo[TTEditorSuccessorKey] is the remaining view of the same document.
/// Dynamic color providers may resolve off the main thread.
FOUNDATION_EXPORT BOOL TTUsesWhiteCharcoalTheme(void);
extern NSNotificationName const TTEditorWillRetireNotification;
extern NSString *const TTEditorSuccessorKey;

/// Immutable syntax tree. Parsing may run on a worker. No editor view or document bytes are retained.
NS_SWIFT_SENDABLE __attribute__((objc_subclassing_restricted))
@interface TTStructureSnapshot : NSObject
@property(nonatomic, readonly) NSUInteger byteLength;
/// Zero-based physical line ranges, each including the visible header and all its folded lines.
@property(nonatomic, readonly, copy) NSArray<NSValue *> *foldLineRanges;
/// Exact UTF-8 comment spans from a complete, bounded syntax tree.
- (nullable NSArray<NSValue *> *)proofreadingCommentsWithProgress:(NSProgress *)progress
    NS_SWIFT_NAME(proofreadingComments(progress:));
+ (BOOL)supportsGrammar:(NSString *)grammar;
+ (BOOL)supportsDefinitionNamesForGrammar:(NSString *)grammar NS_SWIFT_NAME(supportsDefinitionNames(grammar:));
/// Ordered UTF-8 declaration-name ranges; nil means cancelled, unavailable, or too many results.
- (nullable NSArray<NSValue *> *)definitionNameRangesWithProgress:(NSProgress *)progress
    NS_SWIFT_NAME(definitionNameRanges(progress:));
/// Document bytes supply the text for query predicates. They must match this snapshot.
- (nullable NSArray<NSValue *> *)definitionNameRangesInBytes:(nullable NSData *)bytes progress:(NSProgress *)progress
    NS_SWIFT_NAME(definitionNameRanges(in:progress:));
/// Alternating declaration-name and enclosing syntax-node byte ranges in source order.
- (nullable NSArray<NSValue *> *)definitionLocationsInBytes:(NSData *)bytes progress:(NSProgress *)progress
    NS_SWIFT_NAME(definitionLocations(in:progress:));
+ (nullable instancetype)parseGrammar:(NSString *)grammar bytes:(NSData *)bytes
                             previous:(nullable TTStructureSnapshot *)previous prefix:(NSUInteger)prefix
                               suffix:(NSUInteger)suffix progress:(NSProgress *)progress
    NS_SWIFT_NAME(parse(grammar:bytes:previous:prefix:suffix:progress:));
- (nullable NSString *)nodeKindAtByte:(NSUInteger)position NS_SWIFT_NAME(nodeKind(atByte:));
- (instancetype)init NS_UNAVAILABLE;
@end

extern NSErrorDomain const TTEditorErrorDomain;
typedef NS_ERROR_ENUM(TTEditorErrorDomain, TTEditorError) {
    /// The document is read-only; see -requireWritable:.
    TTEditorErrorReadOnly = 1,
};
/// Posted on the main thread, at most once per turn of the run loop and never from inside a
/// Scintilla callback, after the text, save point, selection, zoom, focus or a bridge-set view
/// property of the editor (the notification's object) may have changed. Any number of observers
/// may listen. It says "look again", not what changed; Scintilla reports selection changes when
/// it paints, so a periodic refresh is still needed for state no event covers.
extern NSNotificationName const TTEditorStateDidChangeNotification;
/// Stable symbolic identifiers remain raw strings on disk; Swift callers carry a distinct type.
/// Foreign/unknown identifiers are still validated before engine dispatch.
typedef NSString *TTEditorCommandIdentifier NS_TYPED_EXTENSIBLE_ENUM;
/// Values match Scintilla's insertion-ending codes; they are not file-format strings.
typedef NS_ENUM(NSInteger, TTLineEndingMode) {
    TTLineEndingModeCRLF NS_SWIFT_NAME(TTLineEndingMode.crlf) = 0,
    TTLineEndingModeCR NS_SWIFT_NAME(TTLineEndingMode.cr) = 1,
    TTLineEndingModeLF NS_SWIFT_NAME(TTLineEndingMode.lf) = 2,
};
typedef NS_ENUM(NSInteger, TTMacroActionKind) {
    TTMacroActionKindInsertText NS_SWIFT_NAME(TTMacroActionKind.insertText),
    TTMacroActionKindCommand NS_SWIFT_NAME(TTMacroActionKind.command),
    TTMacroActionKindUnsupported NS_SWIFT_NAME(TTMacroActionKind.unsupported),
};
/// A native recording/playback value. Unsupported messages are diagnostics, never dispatch inputs.
__attribute__((objc_subclassing_restricted))
@interface TTMacroAction : NSObject <NSCopying>
@property(nonatomic, readonly) TTMacroActionKind kind;
@property(nonatomic, readonly, copy, nullable) NSString *text;
@property(nonatomic, readonly, copy, nullable) TTEditorCommandIdentifier command;
@property(nonatomic, readonly, copy, nullable) NSString *name;
@property(nonatomic, readonly) NSUInteger message;
+ (instancetype)insertText:(NSString *)text NS_SWIFT_NAME(insertText(_:));
+ (instancetype)command:(TTEditorCommandIdentifier)command NS_SWIFT_NAME(command(_:));
+ (instancetype)unsupported:(NSString *)name message:(NSUInteger)message NS_SWIFT_NAME(unsupported(_:message:));
- (instancetype)init NS_UNAVAILABLE;
@end
/// One observed Unicode scalar, without a copy of the surrounding source.
__attribute__((objc_subclassing_restricted))
@interface TTInvisibleCharacter : NSObject
@property(nonatomic, readonly) uint32_t scalarValue;
@property(nonatomic, readonly) NSInteger byteOffset; // UTF-8, zero-based
@property(nonatomic, readonly) NSInteger lineNumber; // physical, one-based
@property(nonatomic, readonly) NSInteger kind; // 1 direction, 2 space, 3 zero width
- (instancetype)init NS_UNAVAILABLE;
@end

__attribute__((objc_subclassing_restricted))
@interface TTInvisibleReport : NSObject
@property(nonatomic, readonly, copy) NSArray<TTInvisibleCharacter *> *items;
@property(nonatomic, readonly) BOOL partial;
- (instancetype)init NS_UNAVAILABLE;
@end

/// A UTF-8 byte span, distinct from Foundation NSRange values used for UTF-16 search.
/// Construction does not assert document bounds; the editor validates the complete batch.
__attribute__((objc_subclassing_restricted))
@interface TTByteRange : NSObject <NSCopying>
@property(nonatomic, readonly) NSInteger location;
@property(nonatomic, readonly) NSInteger length;
- (instancetype)initWithLocation:(NSInteger)location length:(NSInteger)length;
- (instancetype)init NS_UNAVAILABLE;
@end
/// One immutable replacement of a byte span; the entire edit list is validated before mutation.
__attribute__((objc_subclassing_restricted))
@interface TTTextEdit : NSObject <NSCopying>
@property(nonatomic, readonly, strong) TTByteRange *range;
@property(nonatomic, readonly, copy) NSString *text;
- (instancetype)initWithRange:(TTByteRange *)range text:(NSString *)text;
- (instancetype)init NS_UNAVAILABLE;
@end
/// Immutable UTF-8 byte positions. Bounds and scalar alignment are checked by TTEditor,
/// before any selection is changed; negative/out-of-document values remain rejectable inputs.
__attribute__((objc_subclassing_restricted))
@interface TTSelectionRange : NSObject <NSCopying>
@property(nonatomic, readonly) NSInteger anchor;
@property(nonatomic, readonly) NSInteger caret;
- (instancetype)initWithAnchor:(NSInteger)anchor caret:(NSInteger)caret;
- (instancetype)init NS_UNAVAILABLE;
@end
/// Immutable metadata copied from one main-thread engine observation. No view is retained.
__attribute__((objc_subclassing_restricted))
@interface TTEditorStatus : NSObject <NSCopying>
@property(nonatomic, readonly) NSInteger line;
@property(nonatomic, readonly) NSInteger column;
@property(nonatomic, readonly) NSInteger lines;
@property(nonatomic, readonly) NSInteger tabWidth;
@property(nonatomic, readonly) BOOL useTabs;
@property(nonatomic, readonly) double fontSize;
@property(nonatomic, readonly) TTLineEndingMode eol;
- (instancetype)init NS_UNAVAILABLE;
@end
/// Immutable, strictly validated UTF-8 content. A leading U+FEFF and embedded NUL remain data.
__attribute__((objc_subclassing_restricted))
@interface TTDocumentUTF8 : NSObject
@property(nonatomic, readonly, copy) NSData *data;
- (nullable instancetype)initWithData:(NSData *)data NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// An unmounted Scintilla document, discarded on any failed or cancelled initial read.
__attribute__((objc_subclassing_restricted))
@interface TTInitialUTF8Load : NSObject
- (nullable instancetype)initWithByteCount:(NSUInteger)bytes;
- (instancetype)init NS_UNAVAILABLE;
- (BOOL)appendContent:(TTDocumentUTF8 *)bytes;
@end
/// Main-thread-only view. All positions remain inside the UTF-8 Scintilla model.
///
/// A split view is two TTEditor views on one Scintilla document (shareDocumentWith:). State
/// lives at one of two levels, and setting document state through either view sets it for both:
/// - Document: text, readOnly, tab width and tabs-or-spaces (configureTabWidth:useTabs:), the
///   line-ending mode, the lexer with its keyword lists and properties (setLanguage:),
///   bookmarks, search highlights, the undo history and the save point (modified).
/// - View: automatic indentation on Return, live brace feedback, current-line framing, indentation guides, wrap, zoom, selection and scroll position, syntax styles and fonts (setSyntaxStyle:,
///   setSyntaxFont:), margins, whitespace and line-ending visibility, and overtype.
///   The horizontal scroll range is view state too: it tracks the widest line laid out.
/// revision is counted per view, but views of one document always report the same value.
@interface TTEditor : NSView
/// Reading makes one copy, decoded straight from the engine's buffer. Do not read it only for
/// its size (byteLength) or for a background scan of the bytes (utf8Data).
@property(nonatomic, copy) NSString *text;
/// Reads the source coordinates of a navigation anchor without moving the caret.
- (NSInteger)historyLineAtByte:(NSInteger)position NS_SWIFT_NAME(historyLine(at:));
- (BOOL)isInIndentationAtByte:(NSInteger)position NS_SWIFT_NAME(isInIndentation(at:));
- (NSInteger)historyColumnAtByte:(NSInteger)position NS_SWIFT_NAME(historyColumn(at:));
- (NSRange)physicalLineRangeAtByte:(NSInteger)position NS_SWIFT_NAME(physicalLineRange(at:));
- (nullable NSData *)historyLineSampleAtByte:(NSInteger)position NS_SWIFT_NAME(historyLineSample(at:));
/// Nonempty physical line for checking prose at a typed token, limited to 4096 bytes without EOL.
- (nullable NSData *)replacementLineAtByte:(NSInteger)position NS_SWIFT_NAME(replacementLine(at:));
/// Tests physical line content in bytes, excluding CR and LF, without copying the text.
- (BOOL)hasLineLongerThan:(NSUInteger)limit;
/// Length of the document in UTF-8 bytes, without copying it.
@property(nonatomic, readonly) NSInteger byteLength;
/// Checks for embedded NUL in the decoded document before appending text to a chosen file.
@property(nonatomic, readonly) BOOL containsNULByte;
@property(nonatomic, readonly) NSInteger lineCount;
/// The document's exact UTF-8 bytes as one immutable copy, safe to hand to a background queue.
@property(nonatomic, readonly) NSData *utf8Data;
/// Immutable editor bytes for persistence and printing. Nil means the full range could not be copied.
/// An empty document succeeds with zero bytes. Callers validate the UTF-8 content separately.
@property(nonatomic, readonly, nullable) NSData *checkedUTF8Data;
@property(nonatomic, readonly) NSString *selectedText;
/// Includes the LF separators that selectedText inserts between multiple ranges.
/// Refuses oversized text before allocating or reading its contents.
- (nullable NSString *)selectedTextUpToBytes:(NSUInteger)limit NS_SWIFT_NAME(selectedText(upToBytes:));
@property(nonatomic, readonly) BOOL modified;
@property(nonatomic, readonly) NSUInteger revision;
/// Byte positions of the primary selection; selectionCount includes additional selections.
@property(nonatomic, readonly) NSInteger selectionCount;
@property(nonatomic, readonly) NSArray<TTSelectionRange *> *selectionRanges;
/// Changes whenever any selection of this view may have changed: on every text modification, on
/// every bridge call that can move a selection, and when Scintilla reports a selection update.
/// A cache key only; it can change without the selection having changed.
@property(nonatomic, readonly) NSUInteger selectionGeneration;
- (BOOL)setSelectionRanges:(NSArray<TTSelectionRange *> *)ranges;
- (BOOL)replaceSelections:(NSArray<NSString *> *)texts expectedRevision:(NSUInteger)revision;
/// Applies typed byte-range replacements (ascending, each start at or after the
/// previous end) as one undo step without touching the rest of the document, so markers, folds
/// and the viewport outside the ranges survive. Everything is validated first: revision,
/// writability, document length, bounds, UTF-8 boundaries, order and encodability. Returns NO
/// with nothing changed otherwise. Does not move the selection explicitly or scroll.
- (BOOL)applyEdits:(NSArray<TTTextEdit *> *)edits expectedRevision:(NSUInteger)revision expectedLength:(NSInteger)length NS_SWIFT_NAME(applyEdits(_:expectedRevision:expectedLength:));
/// Replaces the content of a live document with one minimal-span edit (common prefix and suffix
/// are kept), preserving bookmarks, the caret line and the first visible line. Identical text
/// changes nothing, including revision. NO when read-only or unencodable. setText: remains the
/// unconditional replace for fresh loads.
- (BOOL)replaceDocumentText:(NSString *)text;
/// Reject stale results before even a no-op replacement. Main-thread atomic guard.
- (BOOL)replaceDocumentText:(NSString *)text expectedRevision:(NSUInteger)revision;
/// replaceDocumentText: for open, reload and restore: nothing is recorded for Undo, the undo
/// history is emptied and the result is the save point. NO, changing nothing, when read-only
/// or unencodable.
- (BOOL)loadDocumentText:(NSString *)text;
/// The checked bytes are borrowed only for the synchronous native load.
- (BOOL)loadDocumentUTF8:(TTDocumentUTF8 *)content NS_SWIFT_NAME(loadDocumentUTF8(_:));
/// Adopt a completed load only into the original pristine editor. No existing buffer is replaced.
- (BOOL)adoptInitialUTF8Load:(TTInitialUTF8Load *)load;
/// Replaces ascending, non-overlapping byte ranges (TTByteRange values) under one undo action,
/// without driving the selection per range. Revision, read-only state, bounds, UTF-8
/// lead-byte alignment and encodability are all checked before the first edit; NO changes
/// nothing. Afterwards there is one caret, just after the first replacement, scrolled into view.
- (BOOL)replaceRanges:(NSArray<TTByteRange *> *)ranges withTexts:(NSArray<NSString *> *)texts expectedRevision:(NSUInteger)revision NS_SWIFT_NAME(replaceRanges(_:withTexts:expectedRevision:));
/// Search publishes its semantic macro step after the validated native edit returns. A Stop or a
/// second search before confirmation discards the unfinished recording.
- (BOOL)replaceSearchRanges:(NSArray<TTByteRange *> *)ranges withTexts:(NSArray<NSString *> *)texts expectedRevision:(NSUInteger)revision NS_SWIFT_NAME(replaceSearchRanges(_:withTexts:expectedRevision:));
- (BOOL)confirmRecordedSearchReplacement;
@property(nonatomic) BOOL readOnly;
/// The one read-only guard: every command that edits text calls it before anything else,
/// including before any dialog, so the reason is always the same and always stated first.
/// NO with a TTEditorErrorReadOnly error when the document is read-only.
- (BOOL)requireWritable:(NSError **)error;
/// Called when Scintilla refuses an edit because the document is read-only (typing, a key
/// command, Undo). Bridge methods that return NO for a read-only document do not call it.
@property(nonatomic, copy, nullable) void (^onReadOnlyAttempt)(void);
/// NO, changing nothing, when the document is read-only or the mode is not a supported TTLineEndingMode.
- (BOOL)convertLineEndings:(TTLineEndingMode)mode;
/// Sets only the ending inserted by later edits (LF, CRLF or CR). Never rewrites existing
/// bytes and creates no undo step; convertLineEndings: is the only converting operation.
- (BOOL)setLineEndingMode:(TTLineEndingMode)mode;
/// NO for an unsupported width; a valid request keeps the existing document-scope policy.
- (BOOL)configureTabWidth:(NSInteger)width useTabs:(BOOL)useTabs;
/// Indentation columns may differ from a displayed tab's width. Zero follows tab width.
- (void)setIndentationColumns:(NSInteger)columns;

@property(nonatomic, readonly) NSInteger selectionStart;
@property(nonatomic, readonly) NSInteger selectionEnd;
@property(nonatomic, readonly) NSInteger selectionAnchor;
@property(nonatomic, readonly) NSInteger selectionCaret;
/// View metadata; line/column are one-based, column expands tabs.
@property(nonatomic, readonly) TTEditorStatus *statusInfo;
/// Insertion mode without walking the current line to calculate the caret column.
@property(nonatomic, readonly) TTLineEndingMode currentLineEndingMode;
/// Unicode scalar count across actual selections, without clipboard separators.
@property(nonatomic, readonly) NSInteger selectedCharacterCount;
/// Restores one ordinary selection. Rejects out-of-bounds or split UTF-8 code points.
- (BOOL)setSelectionAnchor:(NSInteger)anchor caret:(NSInteger)caret;
/// Moves the caret to the start of a one-based line in the engine's own line model, unfolding
/// it if hidden, and scrolls it into view. NO, changing nothing, when the line does not exist.
/// The selector is not `goToLine:`: that is the Find > Go to Line… menu action, and this view is
/// ahead of the tab in the responder chain, so it would take the menu command and do nothing.
- (BOOL)moveCaretToLine:(NSInteger)line NS_SWIFT_NAME(goToLine(_:));
/// One-based display coordinates, with tab stops matching the status bar. Coordinates beyond the text
/// resolve to the last line or its end. Navigation does not change text, Undo, or the saved selection of another view.
- (void)showLine:(NSInteger)line column:(NSInteger)column NS_SWIFT_NAME(show(line:column:));
/// Strict one-based logical source coordinates. Tabs use the supplied width; each Unicode
/// scalar advances one column. Returns NSNotFound for a missing boundary or a prefix over 64 KiB.
- (NSInteger)exactByteAtLine:(NSInteger)line column:(NSInteger)column tabWidth:(NSInteger)tabWidth NS_SWIFT_NAME(exactByte(line:column:tabWidth:));
@property(nonatomic, readonly) NSInteger locationTabWidth;
@property(nonatomic, readonly) BOOL hasLinkableSelection;
/// Selects known byte boundaries, unfolding both endpoints and scrolling the caret into view.
- (void)revealLocationAnchor:(NSInteger)anchor caret:(NSInteger)caret NS_SWIFT_NAME(revealLocation(anchor:caret:));
/// Shows a one-based line (and column) without making the jump final: the caret goes there and
/// is scrolled into view, and folding is left exactly as it is. A line hidden in a fold is shown
/// by the nearest visible fold header that holds it. Returns the one-based line the caret is
/// on, or 0, changing nothing, when the line does not exist.
- (NSInteger)previewLine:(NSInteger)line column:(NSInteger)column NS_SWIFT_NAME(preview(line:column:));
/// NO for a one-based line that is hidden in a fold or does not exist.
- (BOOL)lineIsVisible:(NSInteger)line NS_SWIFT_NAME(lineIsVisible(_:));
/// Structural selections are view-local. Shrink retraces only successful expansions.
- (BOOL)canExpandSelectionUsingStructure:(TTStructureSnapshot *)structure NS_SWIFT_NAME(canExpandSelection(using:));
- (BOOL)expandSelectionUsingStructure:(TTStructureSnapshot *)structure NS_SWIFT_NAME(expandSelection(using:));
@property(nonatomic, readonly) BOOL canShrinkStructureSelection;
- (BOOL)shrinkStructureSelection;
/// Every selection of this view exactly as it is: each range with its virtual space, which one
/// is the main selection, and stream, line or rectangular mode. Opaque; only
/// restoreSelectionSnapshot: reads it.
@property(nonatomic, readonly) NSArray<NSNumber *> *selectionSnapshot;
/// Puts a snapshot of this view's selections back. NO, changing nothing, when it is not a
/// snapshot or the text is no longer the length it was taken from.
- (BOOL)restoreSelectionSnapshot:(NSArray<NSNumber *> *)snapshot;
/// Keeps this view's selections and the line at its top as they are now, and from then on moves
/// them with every insertion and deletion in the document, by the rule Scintilla applies to its
/// own selections. One place is held at a time; holding again replaces it.
- (void)holdPlace;
- (void)releaseHeldPlace;
/// The held selections where they are in the text now, for restoreSelectionSnapshot:. Nil when
/// nothing is held or the view shows another document than the one the place was held in.
@property(nonatomic, readonly, nullable) NSArray<NSNumber *> *heldSelectionSnapshot;
/// The zero-based document line that was at the top when the place was held, as it is numbered
/// now; -1 when nothing is held.
@property(nonatomic, readonly) NSInteger heldTopDocumentLine;
/// YES once text that held one of the positions was deleted: that position is now where the
/// deleted text began, the nearest place left.
@property(nonatomic, readonly) BOOL heldPlaceDisplaced;
/// YES for a window point over this view's text, not its line-number, bookmark or fold margins.
- (BOOL)textAreaContainsWindowPoint:(NSPoint)point NS_SWIFT_NAME(textAreaContains(windowPoint:));
- (void)scrollCaretIntoView;
/// Zero-based display line at the top of this view.
@property(nonatomic, readonly) NSInteger firstVisibleLine;
/// Native logical line and its wrapped display-row offset at the top of this view.
@property(nonatomic, readonly) NSInteger firstVisibleDocumentLine;
@property(nonatomic, readonly) NSInteger firstVisibleDocumentByte;
/// Pins one declaration line above this pane. Pass NSNotFound to clear it.
- (void)pinDeclarationAtByte:(NSInteger)position NS_SWIFT_NAME(pinDeclaration(atByte:));
@property(nonatomic, readonly) NSInteger firstVisibleSubline;
/// Session anchors also cover a mounted view awaiting its first native wrap paint.
@property(nonatomic, readonly) NSInteger sessionTopDocumentLine;
@property(nonatomic, readonly) NSInteger sessionTopSubline;
- (void)scrollToDocumentLine:(NSInteger)line subline:(NSInteger)subline NS_SWIFT_NAME(scrollTo(documentLine:subline:));
/// Horizontal scroll in pixels, bounded by this view’s scroll extent when restoring.
@property(nonatomic) NSInteger horizontalScrollOffset;
/// Byte position of the displayed character under a window point, or NSNotFound for blank space or another control.
- (NSInteger)characterByteAtWindowPoint:(NSPoint)point inTextView:(NSView *)view
    NS_SWIFT_NAME(characterByte(atWindowPoint:inTextView:));
/// The application validates a fresh Look Up action for a hit byte, or -1 for the keyboard.
@property(nonatomic, copy, nullable) NSMenuItem * _Nullable (^lookupAction)(NSInteger byte);
/// The exact selection or a single macOS word. No extraction from an invalid pointer hit.
- (nullable NSString *)lookupTextAtByte:(NSInteger)byte NS_SWIFT_NAME(lookupText(at:));
/// Recheck the term and ask AppKit to show it only at a visible location in this pane.
- (BOOL)showLookup:(NSString *)term atByte:(NSInteger)byte NS_SWIFT_NAME(showLookup(_:at:));
/// Complete only the phases of a verified stationary frame click that the text view still needs.
- (void)completeFrameClickWithDown:(NSEvent *)down up:(NSEvent *)up inTextView:(NSView *)view
    NS_SWIFT_NAME(completeFrameClick(down:up:in:));
/// Restores view metadata only, clamping offsets to UTF-8 boundaries and visible lines.
- (void)restoreClosedTabViewWithAnchor:(NSInteger)anchor caret:(NSInteger)caret firstVisibleLine:(NSInteger)firstVisibleLine NS_SWIFT_NAME(restoreClosedTabView(anchor:caret:firstVisibleLine:));
/// Read-only accessibility navigation. The native text element owns its rotors per view.
@property(nonatomic, readonly) NSView *rotorTextView;
@property(nonatomic, strong, nullable) id<NSAccessibilityCustomRotorItemSearchDelegate> sourceRotorDelegate;
- (NSRange)rotorTextRange:(NSRange)bytes NS_SWIFT_NAME(rotorTextRange(_:));
/// Physical lines with active local change bars, or nil when unavailable or over budget.
- (nullable NSArray<NSNumber *> *)rotorChangeLines;
@property(nonatomic, readonly) NSArray<NSNumber *> *bookmarkLines;
- (NSArray<NSNumber *> *)firstBookmarkLines:(NSInteger)maximum NS_SWIFT_NAME(firstBookmarkLines(_:));
/// bookmarkLines.count without building the array.
@property(nonatomic, readonly) NSInteger bookmarkCount;
@property(nonatomic, readonly) BOOL hasBookmarks;
/// Validates all line numbers before replacing marker-1 bookmarks; never changes text.
- (BOOL)setBookmarks:(NSArray<NSNumber *> *)lines;
/// Called after the text or the save-point state changed. `revision` advances with every
/// modification step, but this is called once per outermost undo group (beginUndoGroup, and every
/// grouped bridge operation, on any view of the document) and once per multi-step Undo or Redo.
/// Outside a group it is called before the edit returns.
@property(nonatomic, copy, nullable) void (^onChange)(void);
/// One actual Scintilla byte edit, after revision advances, also inside grouped edits or Undo.
@property(nonatomic, copy, nullable) void (^onTextEdit)(NSInteger position, NSInteger removed, NSInteger inserted);
@property(nonatomic, copy, nullable) void (^onFocus)(void);
+ (NSArray<NSString *> *)availableLanguages;
/// Called while recording with one typed action per recordable insertion or command.
/// Anything that changed the text or the selection and cannot be replayed arrives with
/// TTMacroActionKindUnsupported and a diagnostic name (a mouse click or drop, typing in Overtype, a
/// completion list, native Undo, an unmapped Scintilla message); the recording must be discarded.
@property(nonatomic, copy, nullable) void (^onMacroStep)(TTMacroAction *step);
/// The symbolic command names a recorded step may carry; the only names playback dispatches.
+ (NSArray<TTEditorCommandIdentifier> *)macroCommandNames;
/// Immutable canonical recording map; playback-only aliases are deliberately excluded.
+ (NSDictionary<TTEditorCommandIdentifier, NSNumber *> *)macroCommandMessages;
- (void)startRecording;
- (void)stopRecording;
- (BOOL)executeMacroStep:(TTMacroAction *)step;
- (void)beginUndoGroup;
/// The outermost named group appends a native container token only after a real edit.
- (void)beginUndoGroupNamed:(NSString *)name NS_SWIFT_NAME(beginUndoGroup(named:));
/// Overrides the next group actually opened by a validated synchronous bridge operation.
/// Returns the previous override so callers can restore a nesting scope.
- (nullable NSString *)exchangeNextUndoName:(nullable NSString *)name;
- (nullable NSString *)historyNameForRedo:(BOOL)redo NS_SWIFT_NAME(historyName(redo:));
- (void)endUndoGroup;
/// Inherit the current line’s leading tabs and spaces on interactive Return. Defaults to YES.
@property(nonatomic) BOOL autoIndentEnabled;
/// Pair a typed delimiter beside whitespace or end of line. Defaults off.
@property(nonatomic) BOOL autoPairEnabled;
/// Show native brace feedback at the primary caret of this view. Defaults to YES.
@property(nonatomic) BOOL braceHighlightEnabled;
/// Frame the caret line in the focused editing view. Read-only documents can also show the frame.
@property(class, nonatomic) BOOL whiteCharcoalTheme;
@property(class, nonatomic, readonly) NSColor *editorInkColor;
@property(class, nonatomic, readonly) NSColor *editorCanvasColor;
@property(class, nonatomic, readonly) NSColor *editorMarginColor;
@property(nonatomic) BOOL currentLineHighlightEnabled;
@property(nonatomic) BOOL focusLineInGutter;
/// Mark the paragraph at this view's primary caret in its own gutter. Defaults off.
@property(nonatomic) BOOL paragraphFocusEnabled;
/// Optional, pane-local marks. Inspection also works with drawing turned off.
/// Includes horizontal overflow on visible rows. Check partial before reporting no results.
@property(nonatomic) BOOL showsInvisibleCharacters;
- (TTInvisibleReport *)visibleInvisibleCharacters NS_SWIFT_NAME(visibleInvisibleCharacters());
/// Underline a sentence in this view only. Input is UTF-8 bytes. Zero length clears.
/// Invalid or over-budget spans clear the cue and return NO. Text edits also clear it.
- (BOOL)setSpokenRange:(NSRange)range NS_SWIFT_NAME(setSpokenRange(_:));
/// Show Scintilla's indentation guides, including continuation across a blank line.
@property(nonatomic) BOOL indentGuidesEnabled;
@property(nonatomic) BOOL wrap;
/// The bookmark dot's colour for the current appearance, as 0xBBGGRR. The engine has no query for it.
@property(nonatomic, readonly) NSInteger bookmarkColour;
/// What VoiceOver calls this text area: the document's name (and pane, in a split view) instead
/// of the engine's own name. Nil restores a generic "Document".
@property(nonatomic, copy, nullable) NSString *accessibilityDocumentName;
- (void)shareDocumentWith:(TTEditor *)other;
/// YES when both views show the same Scintilla document. A view shares with itself.
- (BOOL)sharesDocumentWith:(nullable TTEditor *)other;
/// View scope only: replaces this view's syntax styles and fonts with the other view's and
/// redraws. Never touches the lexer, keyword lists, properties, text, undo or the revision.
- (void)adoptSyntaxStylesFrom:(TTEditor *)other;
/// View scope only: adoptSyntaxStylesFrom: plus automatic indentation, live brace feedback, current-line framing, indentation guides, zoom, wrap, whitespace and line-ending
/// visibility, margin widths, change bars and the centred text column. Selection and scroll position are not copied.
- (void)adoptViewStateFrom:(TTEditor *)other;
/// Announces that this view is leaving its window while `successor` keeps showing the same
/// document, so holders of results that do not depend on this view's selection can retarget
/// them. Posts nothing unless the two views share a document.
- (void)retireInFavorOf:(TTEditor *)successor;
/// NO for an unknown identifier, without changing text, selection or notifications.
- (BOOL)executeCommand:(TTEditorCommandIdentifier)identifier;
/// Cut/Copy Bookmarked Lines publish to the caller's clipboard; an unavailable board must never cut text.
- (BOOL)executeCommand:(TTEditorCommandIdentifier)identifier usingPasteboard:(nullable NSPasteboard *)pasteboard;
+ (NSArray<TTEditorCommandIdentifier> *)supportedCommandIdentifiers;
/// YES for executeCommand: identifiers that edit text, which callers guard with requireWritable:.
+ (BOOL)commandModifiesText:(TTEditorCommandIdentifier)identifier;
/// The actual focused-view state of a known toggle; NO for non-toggle/unknown identifiers.
- (BOOL)commandIsChecked:(TTEditorCommandIdentifier)identifier;
/// Returns NO, changing nothing (selection included), when the text cannot be encoded as
/// UTF-8 (an unpaired surrogate) or the document is read-only.
- (BOOL)replaceSelection:(NSString *)text;
- (void)setSavePoint;
- (void)resetUndoHistory;
/// Adopt the current revision's structure for shared native folding. Nil returns folding to the lexer.
- (void)applyStructureFolds:(nullable TTStructureSnapshot *)snapshot NS_SWIFT_NAME(applyStructureFolds(_:));
- (void)setStructureColors:(NSDictionary<NSString *,NSNumber *> *)colors
          nativeCategories:(NSDictionary<NSNumber *,NSString *> *)categories
           protectedStyles:(NSIndexSet *)protectedStyles;
- (void)setLanguage:(NSString *)language;
/// Installs the lexer, replaces all 32 keyword lists and sets the properties, then lexes the
/// document once. Lists outside 0...31 and values containing NUL are skipped.
- (void)setLanguage:(NSString *)language keywordLists:(NSDictionary<NSNumber *, NSString *> *)keywordLists properties:(NSDictionary<NSString *, NSString *> *)properties;
/// Styled text of the whole document, or of the main selection only when `selection` is YES;
/// additional selections are not included.
- (NSAttributedString *)attributedTextForSelection:(BOOL)selection;
/// Copy one ordinary selection using its current displayed styles without running the lexer.
/// Returns nil if empty, rectangular, multiple, or beyond the caller's input or style-run budget.
- (nullable NSAttributedString *)displayedExcerptWithMaximumBytes:(NSInteger)maximumBytes
                                                maximumStyleRuns:(NSUInteger)maximumStyleRuns
    NS_SWIFT_NAME(displayedExcerpt(maximumBytes:maximumStyleRuns:));
/// Filters invalid words as before. YES when a nonempty filtered list was requested.
- (BOOL)showCompletions:(NSArray<NSString *> *)words;
@property(nonatomic, readonly, nullable) NSString *completionPrefix;
@property(nonatomic, readonly) NSUInteger completionInputGeneration;
@property(nonatomic, readonly) BOOL completionListOpen;
@property(nonatomic) BOOL automaticWordSuggestions;
@property(nonatomic, copy, nullable) NSString * _Nullable (^headingLinkForPaste)(void);
/// Creates a single-use plain-text Services request for the focused source selection.
@property(nonatomic, copy, nullable) id<NSServicesMenuRequestor> _Nullable (^selectionServiceRequest)(BOOL receivesText);
/// Fresh, validated source actions for the clicked pane. The native menu does not auto-validate.
@property(nonatomic, copy, nullable) NSArray<NSMenuItem *> * _Nonnull (^sourceActions)(void);
/// The application builds a fresh Paste Through submenu for the focused source pane.
@property(nonatomic, copy, nullable) NSMenu * _Nullable (^pasteThroughMenu)(void);
/// Deliberate file referencing is offered only for an eligible mounted Markdown source view.
@property(nonatomic, copy, nullable) BOOL (^allowsFileReferenceDrop)(void);
@property(nonatomic, copy, nullable) void (^reviewFileReferenceDrop)(NSURL *file, NSInteger byte);
@property(nonatomic, copy, nullable) void (^onWordTyped)(void);
/// Nil disables Mac text replacements. Called before any system lookup for a directly
/// typed token terminated by Space. Check prose and snippet priority without editing.
/// The range is in UTF-8 bytes in this editor, not AppKit's UTF-16 coordinates.
@property(nonatomic, copy, nullable) BOOL (^allowsSystemReplacement)(NSString *shortcut, NSRange utf8Range);
/// Active snippet only: +1 Tab, -1 Backtab, 0 Escape. NO keeps ordinary editor routing.
@property(nonatomic, copy, nullable) BOOL (^onSnippetKey)(NSInteger direction);
@property(nonatomic, copy, nullable) void (^onSnippetEdit)(NSInteger start, NSInteger removed, NSInteger inserted, BOOL undoOrRedo);
/// NO for an invalid index/foreign colour; valid non-RGB colours retain the existing fallback.
- (BOOL)setSyntaxStyle:(NSInteger)index foreground:(NSColor *)foreground background:(nullable NSColor *)background bold:(BOOL)bold italic:(BOOL)italic;
/// NO for NUL-containing or unencodable text.
- (BOOL)showCallTip:(NSString *)text;
/// NO for invalid bounds, an unavailable font or an invalid name; existing state is kept.
- (BOOL)setSyntaxFont:(NSInteger)index name:(NSString *)name size:(double)size;
/// Global base metrics are per-view. Explicit profile face and size override each dimension separately.
- (BOOL)setBaseFontName:(NSString *)name size:(double)size;
@property(nonatomic) NSInteger zoomLevel;
/// Inherit subsequent default changes until the user zooms this view independently.
- (void)applyDefaultZoomLevel:(NSInteger)level;
/// Actual Size: returns this view to the default zoom level, which it then follows again.
- (void)resetZoomLevel;
/// NO once this view was zoomed away from the default level; a saved session records only such a zoom.
@property(nonatomic, readonly) BOOL followsDefaultZoom;
/// The line-number gutter, whitespace marks and line-ending marks of this view. The View menu's
/// three commands store one choice in Editor Settings and set it on every document view here;
/// the catalog toggles of the same names flip the same per-view state.
@property(nonatomic) BOOL lineNumbersVisible;
@property(nonatomic) BOOL whitespaceVisible;
@property(nonatomic) BOOL lineEndingsVisible;
- (BOOL)setSyntaxFont:(NSInteger)index faceOverride:(nullable NSString *)name sizeOverride:(nullable NSNumber *)size;
/// View > Show > Change Bars. A narrow margin beside the text marks the lines changed since the
/// document was opened, with Scintilla's own change history: a wide solid bar for a change that is
/// not saved, a narrow bar at the left for a saved one, a hollow bar in the middle for a line undone to
/// its original text after a save. Scintilla starts recording only while the document's Undo history is empty, so
/// turning this on for a document that already has edits shows the margin and no bars; see
/// `changeTrackingActive`. Turning it off hides the margin and keeps recording, so the bars are
/// complete when it is turned on again. Always off in a comparison pane. Defaults to NO.
@property(nonatomic) BOOL changeBarsVisible;
@property(nonatomic) BOOL gitMarginVisible;
/// Byte spans from the current revision. Empty deletions mark their neighbouring line.
- (BOOL)showGitAdditions:(NSArray<NSValue *> *)added modifications:(NSArray<NSValue *> *)modified deletions:(NSArray<NSValue *> *)deleted NS_SWIFT_NAME(showGitChanges(added:modified:deleted:));
/// Complete a pending native ruler repaint after AppKit has laid out its new width.
- (void)finishGitMarginLayout;
- (NSInteger)gitMarkAtLine:(NSInteger)line NS_SWIFT_NAME(gitMark(atLine:));
/// YES while this view's document records its changes. A load, reload or revert through this view
/// starts the record again from the loaded text.
@property(nonatomic, readonly) BOOL changeTrackingActive;
/// Hides the bars and discards the document's change record: for a large-file document, which
/// never records changes. Undo history is not touched.
- (void)stopChangeTracking;
/// The bar colours for the current appearance, as 0xBBGGRR. The engine has no query for them.
@property(nonatomic, readonly) NSInteger unsavedChangeColour;
@property(nonatomic, readonly) NSInteger savedChangeColour;
/// View > Centered Text Column: the text is laid out as a centred column this many characters
/// wide in the default style's font at the current zoom, with equal blank margins either side,
/// recomputed whenever the text area's width, the font or the zoom changes. Zero, the default,
/// is the ordinary layout. A text area narrower than the column, and a comparison pane, use the
/// ordinary layout. With Wrap Lines off only the left margin is applied: the text starts at the
/// column's left edge and a long line runs to the pane's edge, scrolling sideways as usual. The margins are view state: text, selection, wrapping mode and the line-number
/// gutter are not changed, and a click in either margin acts as a click at the line's start or end.
@property(nonatomic) NSInteger centeredColumnCharacters;
/// The blank margins left and right of the text now, in points.
@property(nonatomic, readonly) NSInteger textMarginLeft;
@property(nonatomic, readonly) NSInteger textMarginRight;
/// The width of the text area, beside the gutter, that the margins and the column share.
@property(nonatomic, readonly) NSInteger textAreaWidth;
/// The width of that many zeros in the default style at the current zoom: the column's measure.
- (NSInteger)textWidthOfColumns:(NSInteger)columns NS_SWIFT_NAME(textWidth(ofColumns:));
/// Comparison-only presentation primitives; callers use independent snapshot renderers.
/// No method below edits text, Undo, savepoint or selections. Indicator21/22 and marker2/3/4
/// are distinct from search20/bookmark1. Main-thread only; all batches prevalidate.
@property(nonatomic) BOOL comparisonPresentation;
@property(nonatomic, readonly) BOOL selectionIsRectangular;
@property(nonatomic, copy, nullable) void (^onComparisonViewportChange)(void);
@property(nonatomic) NSInteger comparisonTopDisplayLine;
@property(nonatomic) NSInteger comparisonHorizontalOffset;
@property(nonatomic, readonly) NSInteger comparisonDisplayRows;
@property(nonatomic, readonly) NSInteger comparisonLineHeight;
/// Read the view's actual font including zoom; setting is allowed only in comparison mode
/// and keeps both renderers on one scale without touching their text or selections.
@property(nonatomic, strong) NSFont *comparisonFont;
- (NSInteger)comparisonDocumentLineForDisplayLine:(NSInteger)line;
- (NSInteger)comparisonDisplayLineForDocumentLine:(NSInteger)line;
- (NSInteger)comparisonWrapCountForLine:(NSInteger)line;
- (NSInteger)comparisonYForByte:(NSInteger)position;
/// kind0 inserted(+),1 deleted(-),2 modified(~). Each batch <=512ranges per layer.
- (BOOL)addComparisonHighlights:(NSArray<TTByteRange *> *)lines inlineRanges:(NSArray<TTByteRange *> *)spans kind:(NSInteger)kind;
- (void)clearComparisonPresentation;
/// Annotation rows are virtual space only. Zero clears, maximum32760 (native signed-short count).
- (BOOL)setComparisonGapAfterLine:(NSInteger)line rows:(NSInteger)rows;
/// Source line zero stays visible (native engine rule). Empty clears all hiding.
- (BOOL)setComparisonHiddenLines:(NSIndexSet *)lines;
- (void)setComparisonWhitespaceVisible:(BOOL)visible;

- (BOOL)setSearchHighlights:(NSArray<TTByteRange *> *)ranges;
- (void)clearSearchHighlights;
/// Selects one current Find hit and outlines its bytes without disturbing persistent marks.
- (BOOL)selectFindResultFrom:(NSInteger)start to:(NSInteger)end NS_SWIFT_NAME(selectFindResult(from:to:));
- (void)clearCurrentFindResult;
/// Physical line length, without layout or text copying.
- (NSUInteger)findPreviewLineLengthAtByte:(NSUInteger)position;
/// Maximum physical line length currently intersecting this viewport, using line metadata only.
@property(nonatomic, readonly) NSUInteger findPreviewLongestVisibleLine;
/// Temporary Find-bar marks are separate from the advanced Find window's persistent highlights.
/// LSP uses zero-based lines and UTF-16 columns. Invalid boundaries return NSNotFound.
- (NSRange)languagePositionAtByte:(NSInteger)position NS_SWIFT_NAME(languagePosition(at:));
- (NSInteger)languageByteAtLine:(NSInteger)line character:(NSInteger)character NS_SWIFT_NAME(languageByte(line:character:));
- (BOOL)setProofreadingHighlights:(NSArray<TTByteRange *> *)ranges;
- (BOOL)setLanguageDiagnostics:(NSArray<TTByteRange *> *)ranges;
- (BOOL)setFindPreviewHighlights:(NSArray<TTByteRange *> *)ranges;

/// Native Scintilla primitive retained for native control/performance checks. Product Find uses SearchController.
- (BOOL)find:(NSString *)text matchCase:(BOOL)matchCase backwards:(BOOL)backwards;
@end
NS_ASSUME_NONNULL_END
