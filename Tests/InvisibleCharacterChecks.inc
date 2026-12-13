// SPDX-License-Identifier: GPL-3.0-or-later
@interface SCIContentView (TTInvisibleScrollFixture)
- (BOOL)invisibleRowsMayTruncate;
- (BOOL)updateInvisibleScrollCoverage;
@end

// Use attached views without presenting a window or changing system preferences.
static void invisibleCharacterChecks() {
    NSRect pane = NSMakeRect(0, 0, 460, 220);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 920, 220)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    TTEditor *editor = [[TTEditor alloc] initWithFrame:pane];
    TTEditor *clone = [[TTEditor alloc] initWithFrame:NSOffsetRect(pane, NSWidth(pane), 0)];
    [window.contentView addSubview:editor];
    [window.contentView addSubview:clone];
    ScintillaView *engine = (ScintillaView *)editor.subviews.firstObject;
    SCIContentView *view = engine.content;
    auto paint = [&] {
        [editor layoutSubtreeIfNeeded];
        NSBitmapImageRep *image = [editor bitmapImageRepForCachingDisplayInRect:editor.bounds];
        [editor cacheDisplayInRect:editor.bounds toBitmapImageRep:image];
        return image;
    };
    auto load = [&](NSString *text) {
        require([editor loadDocumentText:text], "137 load synthetic UTF-8 document");
        [editor setSelectionAnchor:0 caret:0];
        [engine message:SCI_SETFIRSTVISIBLELINE wParam:0];
    };
    auto bytes = [](NSString *s) { return (NSInteger)[s lengthOfBytesUsingEncoding:NSUTF8StringEncoding]; };
    check(!editor.showsInvisibleCharacters && !clone.showsInvisibleCharacters, "137 defaults off in both panes");
    NSString *text = @"orchid\t42\u00a0kg\r\n"
                      @"Direction: \u2067שלום\u2069 end\n"
                      @"Zero\u200bwidth and joined 👩🏽\u200d💻\r"
                      @"e\u0301\u200c\u2060\ufeff end";
    load(text);
    [clone shareDocumentWith:editor];
    [window makeFirstResponder:editor];
    [engine message:SCI_SETCARETSTYLE wParam:CARETSTYLE_INVISIBLE];
    [editor setSelectionRanges:@[S(6, 0), S(7, 9)]];
    [editor setSearchHighlights:@[R(NSMakeRange(0, 6))]];
    const auto revision = editor.revision;
    const auto marks = [engine message:SCI_INDICATORALLONFOR wParam:0];
    NSData *original = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *snapshot = editor.selectionSnapshot;
    NSArray *other = clone.selectionSnapshot;
    NSString *selected = editor.selectedText;
    editor.readOnly = YES;
    const NSRange spoken = NSMakeRange(0, 12);
    require([editor setSpokenRange:spoken], "137 establish simultaneous sentence cue");
    auto box = [&](NSString *word) {
        return [window convertRectFromScreen:[(id)view accessibilityFrameForRange:[text rangeOfString:word]]];
    };
    for (NSString *name in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
        editor.appearance = [NSAppearance appearanceNamed:name];
        [editor viewDidChangeEffectiveAppearance];
        editor.showsInvisibleCharacters = NO;
        paint();
        NSBitmapImageRep *before = paint();
        const NSRect latin = box(@"o"), rtl = box(@"ש"), emoji = box(@"👩🏽\u200d💻");
        const NSPoint point = NSMakePoint(NSMidX(latin), NSMidY(latin));
        const NSInteger hit = [editor characterByteAtWindowPoint:point inTextView:view];
        editor.showsInvisibleCharacters = YES;
        NSBitmapImageRep *after = paint();
        check(hit == 0 && [editor characterByteAtWindowPoint:point inTextView:view] == hit &&
              !NSIsEmptyRect(rtl) && !NSIsEmptyRect(emoji) && NSEqualRects(latin, box(@"o")) &&
              NSEqualRects(rtl, box(@"ש")) && NSEqualRects(emoji, box(@"👩🏽\u200d💻")),
              "137 DS-107 unchanged Look Up target and Latin, RTL and joined emoji accessibility frames");
        // Require changed ink on each affected row, away from the margins and scrollers.
        auto changed = [&](NSString *word) {
            const NSRect frame = [editor convertRect:box(word) fromView:nil];
            const double scale = after.pixelsWide / NSWidth(editor.bounds);
            const double y = editor.flipped ? NSMinY(frame) : NSHeight(editor.bounds) - NSMaxY(frame);
            const NSInteger pixel = after.bitsPerPixel / 8;
            if (!pixel || before.bitsPerPixel != after.bitsPerPixel || before.pixelsWide != after.pixelsWide ||
                before.pixelsHigh != after.pixelsHigh) return false;
            const NSInteger start = (NSInteger)(80 * scale) * pixel;
            const NSInteger count = (NSInteger)((NSWidth(editor.bounds) - 110) * scale) * pixel;
            for (NSInteger row = MAX(0, (NSInteger)floor(y * scale));
                 row < MIN(after.pixelsHigh, (NSInteger)ceil((y + NSHeight(frame)) * scale)); ++row) {
                if (memcmp(before.bitmapData + row * before.bytesPerRow + start,
                           after.bitmapData + row * after.bytesPerRow + start, count)) return true;
            }
            return false;
        };
        check(changed(@"orchid") && changed(@"Direction") && changed(@"Zero"),
              "137 DS-61 inline pixels for spaces, direction controls and zero-width characters");
        NSString *directory = NSProcessInfo.processInfo.environment[@"TEXTTANK_REVIEW_CAPTURE_DIR"];
        if (directory.length) {
            NSString *file = [name isEqual:NSAppearanceNameAqua] ? @"invisibles-light.png" : @"invisibles-dark.png";
            NSData *png = [after representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            check([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES
                  attributes:nil error:nil] && [png writeToFile:[directory stringByAppendingPathComponent:file] atomically:YES],
                  "137 appearance capture saved");
        }
    }
    TTInvisibleReport *report = [editor visibleInvisibleCharacters];
    require(report.items.count == 8 && !report.partial, "137 mixed endings, adjacent controls and joined emoji");
    const NSInteger lines[] = {1, 2, 2, 3, 3, 4, 4, 4};
    const NSInteger kinds[] = {2, 1, 1, 3, 3, 3, 3, 3};
    NSString *ordered = @"\u00a0\u2067\u2069\u200b\u200d\u200c\u2060\ufeff";
    for (NSUInteger i = 0; i < ordered.length; ++i) {
        TTInvisibleCharacter *item = report.items[i];
        NSString *scalar = [ordered substringWithRange:NSMakeRange(i, 1)];
        const auto pos = [text rangeOfString:scalar options:NSLiteralSearch].location;
        check(item.scalarValue == [ordered characterAtIndex:i] && item.kind == kinds[i] && item.lineNumber == lines[i]
              && item.byteOffset == bytes([text substringToIndex:pos]), "137 literal scalar, class, line and absolute UTF-8 byte");
    }
    check(!clone.showsInvisibleCharacters && editor.showsInvisibleCharacters && [editor sharesDocumentWith:clone] &&
          [snapshot isEqual:editor.selectionSnapshot] && [other isEqual:clone.selectionSnapshot] &&
          editor.selectionCount == 2 && editor.selectionAnchor == 6 && editor.selectionCaret == 0 &&
          [selected isEqual:editor.selectedText] && window.firstResponder == view && editor.firstVisibleLine == 0 &&
          NSEqualRanges([[view valueForKey:@"spokenBytes"] rangeValue], spoken) &&
          marks && marks == [engine message:SCI_INDICATORALLONFOR wParam:0] && editor.revision == revision &&
          !editor.modified && ![engine message:SCI_CANUNDO] && [original isEqual:editor.checkedUTF8Data],
          "137 read-only display preserves split view, selection direction, speech, marks, focus, bytes and Undo");
    editor.readOnly = NO;
    [clone setSelectionAnchor:0 caret:0];
    [clone replaceSelection:@"雪"];
    check([editor visibleInvisibleCharacters].items.firstObject.byteOffset == 12 && report.items.firstObject.byteOffset == 9,
          "137 shared edit updates the new result while the prior snapshot stays immutable");
    editor.showsInvisibleCharacters = NO;
    editor.showsInvisibleCharacters = YES;
    [editor executeCommand:@"undo"];
    check([original isEqual:clone.checkedUTF8Data] && !editor.modified && ![engine message:SCI_CANUNDO] &&
          [engine message:SCI_CANREDO] && [editor visibleInvisibleCharacters].items.firstObject.byteOffset == 9,
          "137 one shared Undo restores exact mixed bytes and the original save point");
    [editor setSelectionAnchor:6 caret:0];
    const NSRange implicit = NSMakeRange(NSNotFound, 0);
    [view setMarkedText:@"仮" selectedRange:NSMakeRange(1, 0) replacementRange:implicit];
    paint();
    report = [editor visibleInvisibleCharacters];
    check(view.hasMarkedText && report.partial && !report.items.count, "137 withhold results during marked text");
    [view setMarkedText:@"" selectedRange:NSMakeRange(0, 0) replacementRange:implicit];
    check(!view.hasMarkedText && [editor visibleInvisibleCharacters].items.count == 8 &&
          [original isEqual:editor.checkedUTF8Data], "137 cancelling composition restores bytes and report");

    load(@"");
    report = [editor visibleInvisibleCharacters];
    check(report && !report.partial && !report.items.count, "137 empty document yields a complete empty report");
    NSString *direction = @"\u061c\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069";
    NSString *spaces = @"\u00a0\u2007\u202f";
    NSString *zero = @"\u200b\u200c\u200d\u2060\ufeff";
    NSString *all = [NSString stringWithFormat:@"%@%@%@", direction, spaces, zero];
    load([@"مرحبا " stringByAppendingString:all]);
    paint();
    report = [editor visibleInvisibleCharacters];
    require(!report.partial && report.items.count == all.length, "137 supported scalar coverage including adjacent controls");
    BOOL exact = YES;
    NSInteger position = bytes(@"مرحبا ");
    for (NSUInteger i = 0; i < all.length; ++i) {
        TTInvisibleCharacter *item = report.items[i];
        NSInteger kind = i < direction.length ? 1 : (i < direction.length + spaces.length ? 2 : 3);
        exact &= item.scalarValue == [all characterAtIndex:i] && item.kind == kind &&
                 item.lineNumber == 1 && item.byteOffset == position;
        position += bytes([all substringWithRange:NSMakeRange(i, 1)]);
    }
    check(exact, "137 every supported scalar keeps its class and absolute offset in RTL source");
    load(@"one\nfolded\u200b\nthree\u00a0four");
    [engine message:SCI_HIDELINES wParam:1 lParam:1];
    paint();
    report = [editor visibleInvisibleCharacters];
    check(report.items.count == 1 && report.items.firstObject.lineNumber == 3 &&
          ![engine message:SCI_GETLINEVISIBLE wParam:1], "137 folded rows stay hidden and out of the report");
    [engine message:SCI_SHOWLINES wParam:1 lParam:1];
    NSString *wrap = [[@"top\u00a0" stringByPaddingToLength:1400 withString:@"word " startingAtIndex:0]
                      stringByAppendingString:@" bottom\u200b"];
    load(wrap);
    editor.wrap = YES;
    editor.zoomLevel = 3;
    paint(); paint();
    report = [editor visibleInvisibleCharacters];
    check([engine message:SCI_WRAPCOUNT wParam:0] > 1 && report.items.count == 1 &&
          report.items.firstObject.scalarValue == 0xa0, "137 zoomed wraps omit later rows of the same logical line");
    [editor setSelectionAnchor:editor.byteLength caret:editor.byteLength];
    [editor scrollCaretIntoView];
    paint(); paint();
    report = [editor visibleInvisibleCharacters];
    check(editor.firstVisibleLine > 0 && report.items.count == 1 && report.items.firstObject.lineNumber == 1 &&
          report.items.firstObject.byteOffset == bytes(wrap) - 3, "137 scrolling a soft wrap drops the old row");
    editor.wrap = NO;
    [editor resetZoomLevel];
    NSString *line = [[@"" stringByPaddingToLength:16381 withString:@"x" startingAtIndex:0]
                      stringByAppendingString:@"\u200b"];
    load(line);
    paint();
    report = [editor visibleInvisibleCharacters];
    check(!report.partial && report.items.count == 1 && report.items.firstObject.byteOffset == 16381,
          "137 exact 16 KiB row includes horizontally clipped characters");
    load([line stringByAppendingString:@"x"]);
    paint();
    report = [editor visibleInvisibleCharacters];
    check(report.partial && !report.items.count, "137 over-budget row reports incomplete inspection");
    load([[@"" stringByPaddingToLength:131073 withString:@"x" startingAtIndex:0]
          stringByAppendingString:@"\na\u200bb"]);
    paint();
    report = [editor visibleInvisibleCharacters];
    check(report.partial && report.items.count == 1 && report.items.firstObject.lineNumber == 2,
          "137 skipping an overlong line leaves the next visible row eligible");
    NSString *block = [@"" stringByPaddingToLength:2 * 1024 * 1024 withString:@"0123456789abcde\n" startingAtIndex:0];
    load([block stringByAppendingString:@"end\u200b"]);
    [editor setSelectionAnchor:editor.byteLength caret:editor.byteLength];
    [editor scrollCaretIntoView];
    paint(); paint();
    report = [editor visibleInvisibleCharacters];
    check(editor.firstVisibleDocumentByte > 0 && report.partial && !report.items.count,
          "137 a marker beyond the first 2 MiB stays outside the report");

    // A single long, crowded row can exhaust the cumulative geometry budget
    // well before reaching the count cap. Its prefix must not imply completion.
    load([@"" stringByPaddingToLength:8192 withString:@"a\u200b" startingAtIndex:0]);
    paint();
    report = [editor visibleInvisibleCharacters];
    check(report.partial && report.items.count > 0 && report.items.count < 256,
          "137 repeated layout of a dense 16 KiB line stops early and discloses skipped results");

    // Editing one row changes which marks qualify on an untouched later row.
    NSMutableString *crowded = [NSMutableString string];
    for (int i = 0; i < 4; ++i)
        [crowded appendFormat:@"%@\n", [@"" stringByPaddingToLength:64 withString:@"\u200b" startingAtIndex:0]];
    [crowded appendString:@"fifth\u00a0"];
    load(crowded);
    paint();
    check([editor visibleInvisibleCharacters].items.lastObject.lineNumber == 4, "137 fifth row initially over budget");
    view.needsDisplay = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:NSViewBoundsDidChangeNotification
                                                     object:engine.scrollView.contentView];
    check(view.needsDisplay && [view updateInvisibleScrollCoverage], "137 retained scrolling invalidates visible marks");
    [editor setSelectionAnchor:0 caret:3];
    view.needsDisplay = NO;
    [editor replaceSelection:@""];
    check(view.needsDisplay && [editor visibleInvisibleCharacters].items.lastObject.lineNumber == 5,
          "137 deleting a prior mark invalidates the view and admits a later row");
    [view updateInvisibleScrollCoverage]; // Consume any pending transition to the smaller set.
    check(![view invisibleRowsMayTruncate] && ![view updateInvisibleScrollCoverage] && ![editor visibleInvisibleCharacters].partial,
          "137 exactly 256 marks fit after the earlier edit no longer consumes the final slot");
    editor.showsInvisibleCharacters = NO;
    check(!editor.showsInvisibleCharacters && NSContainsRect(view.visibleRect, view.preparedContentRect),
          "137 hiding marks discards their offscreen drawing area");
    editor.showsInvisibleCharacters = YES;
    NSString *overlong = [@"" stringByPaddingToLength:17000 withString:@"x" startingAtIndex:0];
    load([overlong stringByAppendingString:@"\nshort\u00a0"]);
    paint();
    check(![view invisibleRowsMayTruncate] && [editor visibleInvisibleCharacters].items.count == 1,
          "137 short and skipped rows do not force a second scroll paint");
    NSString *ordinary = [@"a\u00a0b" stringByPaddingToLength:300 withString:@"abc" startingAtIndex:0];
    load([NSString stringWithFormat:@"%@\n%@\n%@", ordinary, overlong, ordinary]);
    paint();
    report = [editor visibleInvisibleCharacters];
    check(![view invisibleRowsMayTruncate] && ![view updateInvisibleScrollCoverage] &&
          report.partial && report.items.count == 2 && report.items.lastObject.lineNumber == 3,
          "137 mixed rows use actual mark costs and skip overlong text without a second scroll paint");
    // Compare both display settings with the same editor, dimensions and work. Keep timings
    // observational. Separate the first paint after loading from steady-state operations.
    NSString *dense = [@"" stringByPaddingToLength:128 withString:@"a\u200b" startingAtIndex:0];
    NSString *large = [@"" stringByPaddingToLength:32768 withString:@"a\u00a0" startingAtIndex:0];
    for (NSString *row in @[dense, large]) {
        NSMutableString *sample = [NSMutableString string];
        for (int i = 0; i < 30; ++i) [sample appendFormat:@"%@\n", row];
        NSData *expected = [sample dataUsingEncoding:NSUTF8StringEncoding];
        for (BOOL enabled : {NO, YES}) {
            editor.showsInvisibleCharacters = enabled;
            load(sample);
            if (enabled && row == large) {
                paint();
                // Native painting can already be pending in an offscreen
                // window. Verify the additional invalidation decision itself.
                check(![view invisibleRowsMayTruncate] && ![view updateInvisibleScrollCoverage],
                      "137 all-overlong viewport avoids extra scroll invalidation");
                load(sample);
            }
            const auto now = [] { return NSProcessInfo.processInfo.systemUptime; };
            constexpr int repeats = 8;
            const double began = now();
            @autoreleasepool { paint(); }
            const double cold = now();
            for (int i = 0; i < repeats; ++i) @autoreleasepool { paint(); }
            BOOL inserted = YES;
            const double warm = now();
            for (int i = 0; i < repeats; ++i) @autoreleasepool {
                [engine insertText:@"x"];
                inserted &= editor.byteLength == (NSInteger)expected.length + 1 && editor.modified;
                paint();
                [editor executeCommand:@"undo"];
            }
            const double typed = now();
            for (int i = 0; i < repeats; ++i) @autoreleasepool {
                [engine message:SCI_SETFIRSTVISIBLELINE wParam:i+1];
                paint();
            }
            const double scrolled = now();
            printf("137 %s enabled=%d firstPaintMs=%.3f meanMs(n=%d) paint=%.3f typePaintUndo=%.3f scrollPaint=%.3f\n",
                   row == dense ? "dense" : "overlong", enabled, (cold-began)*1000, repeats,
                   (warm-cold)*1000/repeats, (typed-warm)*1000/repeats, (scrolled-typed)*1000/repeats);
            check(inserted && editor.firstVisibleLine == repeats && [expected isEqual:editor.checkedUTF8Data] &&
                  !editor.modified && ![engine message:SCI_CANUNDO], "137 scrolling and typing trials preserve exact saved bytes");
            if (enabled && row == dense) {
                report = [editor visibleInvisibleCharacters];
                check(report.partial && report.items.count == 256 && report.items.firstObject.lineNumber == repeats + 1 &&
                      report.items.firstObject.byteOffset == (bytes(row) + 1) * repeats + 1,
                      "137 dense input caps results at 256 and begins at the current visible row");
            }
        }
    }
    [window close];
}
