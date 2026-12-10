// SPDX-License-Identifier: GPL-3.0-or-later
#include <string>

// Exercise AppKit's actual accessibility responder without activating VoiceOver.
static void TTCheckAccessibleRanges() {
    TTEditor *editor = [[TTEditor alloc] initWithFrame:NSMakeRect(0, 0, 270, 91)];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:editor.bounds styleMask:NSWindowStyleMaskTitled
                                                     backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.contentView = editor;
    ScintillaView *native = (ScintillaView *)editor.subviews.firstObject;
    id ax = native.content;
    NSString *text = @"A😀e\u0301\r\n\uFEFF\0B";
    [editor loadDocumentText:text];
    [native message:SCI_SETSELECTION wParam:1 lParam:5];
    [native message:SCI_ADDSELECTION wParam:8 lParam:5];
    [native message:SCI_ADDSELECTION wParam:10 lParam:10];
    [native message:SCI_SETMAINSELECTION wParam:1];
    NSArray *expected = @[[NSValue valueWithRange:NSMakeRange(1, 2)],
                          [NSValue valueWithRange:NSMakeRange(3, 2)],
                          [NSValue valueWithRange:NSMakeRange(7, 0)]];
    auto bytes = editor.checkedUTF8Data;
    auto revision = editor.revision;
    auto responder = window.firstResponder;
    check([[ax accessibilitySelectedTextRanges] isEqual:expected] &&
          NSEqualRanges([ax accessibilitySelectedTextRange], NSMakeRange(3, 2)),
          "091 AX returns all Unicode selections including a reversed range and caret, with the designated main range");
    check(NSEqualRanges([ax accessibilityRangeForIndex:1], NSMakeRange(1, 2)) &&
          NSEqualRanges([ax accessibilityRangeForIndex:2], NSMakeRange(1, 2)) &&
          NSEqualRanges([ax accessibilityRangeForIndex:text.length], NSMakeRange(text.length, 0)),
          "091 both UTF-16 units identify the emoji, and the end offset is an empty range");
    const CGFloat left = [native message:SCI_POINTXFROMPOSITION wParam:0 lParam:1];
    const CGFloat right = [native message:SCI_POINTXFROMPOSITION wParam:0 lParam:5];
    const CGFloat y = [native message:SCI_TEXTHEIGHT wParam:0] / 2.0;
    const NSRect local = NSMakeRect((left + right) / 2, y, 0, 0);
    const NSPoint point = [window convertRectToScreen:[native.content.enclosingScrollView convertRect:local toView:nil]].origin;
    check(right > left && NSEqualRanges([ax accessibilityRangeForPosition:point], NSMakeRange(1, 2)),
          "091 a screen point on the emoji reports its whole UTF-16 scalar range");
    check([[ax accessibilityStringForRange:NSMakeRange(7, 3)] isEqual:@"\uFEFF\0B"],
          "091 reading a source range preserves a leading content BOM and embedded NUL");
    check(editor.revision == revision && [bytes isEqual:editor.checkedUTF8Data] &&
          [native message:SCI_CANUNDO] == 0 && window.firstResponder == responder,
          "091 accessibility reads preserve bytes, revision, Undo and focus");

    NSString *wrapped = [@"a " stringByPaddingToLength:3200 withString:@"wrap " startingAtIndex:0];
    NSString *visual = [NSString stringWithFormat:@"start\nfolded\n%@\nlast", wrapped];
    [editor loadDocumentText:visual];
    [native message:SCI_SETWRAPMODE wParam:SC_WRAP_WORD];
    [native message:SCI_HIDELINES wParam:1 lParam:1];
    [editor displayRectIgnoringOpacity:editor.bounds inContext:
        [NSGraphicsContext graphicsContextWithBitmapImageRep:[editor bitmapImageRepForCachingDisplayInRect:editor.bounds]]];
    [native message:SCI_SETFIRSTVISIBLELINE wParam:3];
    const NSInteger top = [native message:SCI_GETFIRSTVISIBLELINE];
    NSRange viewport = [ax accessibilityVisibleCharacterRange];
    NSRange first = [ax accessibilityRangeForLine:top];
    const NSRect clip = native.content.enclosingScrollView.contentView.bounds;
    const CGFloat rowHeight = [native message:SCI_TEXTHEIGHT wParam:0];
    const NSInteger bottomRow = static_cast<NSInteger>(ceil(NSMaxY(clip) / rowHeight)) - 1;
    const NSRange bottom = [ax accessibilityRangeForLine:bottomRow];
    check(fmod(NSMaxY(clip), rowHeight) > 0 && NSMaxRange(viewport) == NSMaxRange(bottom),
          "091 a partially visible last row belongs to the AX viewport");
    check(top > 1 && first.location > [visual rangeOfString:wrapped].location &&
          viewport.location == first.location && NSMaxRange(viewport) < [visual rangeOfString:@"last"].location &&
          [ax accessibilityLineForIndex:static_cast<NSInteger>(first.location + 1)] == top,
          "091 scrolled AX viewport starts on the displayed wrapped row and skips folded lines");

    // Exercise exact block seams, including byte sequences Scintilla treats as
    // individual bytes. Use its own code-unit counter as the independent oracle.
    const unsigned char probes[][4] = {
        {0xf0, 0x9f, 0x98, 0x80}, {0xed, 0xa0, 0x80, 0}, {0xef, 0xb7, 0x95, 0},
        {0xc0, 0x80, 0xfe, 0}, {0x80, 0xf4, 0x90, 0x80}, {0xf0, 0x8f, 0x80, 0x80},
        {0xef, 0xbf, 0xbf, 0}, {0xf4, 0x8f, 0xbf, 0xbf}, {0xe0, 0x80, 0x80, 0},
    };
    BOOL sameCounts = YES;
    for (const auto &probe : probes) {
        for (NSUInteger seam = 4093; seam <= 4097; ++seam) {
            std::string sample(8300, 'a');
            sample.replace(seam, sizeof probe, reinterpret_cast<const char *>(probe), sizeof probe);
            [native message:SCI_CLEARALL];
            [native message:SCI_ADDTEXT wParam:sample.size() lParam:reinterpret_cast<sptr_t>(sample.data())];
            sameCounts &= [ax accessibilityNumberOfCharacters] ==
                [native message:SCI_COUNTCODEUNITS wParam:0 lParam:sample.size()];
        }
    }
    check(sameCounts, "091 UTF-16 checkpoints match Scintilla at valid, malformed and non-character block seams");

    NSString *unit = @"0123456789abcdefghijk😀\n";
    NSMutableString *large = [NSMutableString stringWithCapacity:1024 * 1024];
    while (large.length < 1024 * 1024) [large appendString:unit];
    [editor loadDocumentText:large];
    [native message:SCI_SETWRAPMODE wParam:SC_WRAP_NONE];
    [editor setSelectionAnchor:editor.byteLength caret:editor.byteLength];
    const CFAbsoluteTime begin = CFAbsoluteTimeGetCurrent();
    auto endRanges = [ax accessibilitySelectedTextRanges];
    const CFAbsoluteTime cold = CFAbsoluteTimeGetCurrent() - begin;
    const CFAbsoluteTime repeated = CFAbsoluteTimeGetCurrent();
    BOOL mapped = [endRanges count] == 1;
    for (NSUInteger i = 0; i < 32; ++i) {
        mapped &= NSEqualRanges([[[ax accessibilitySelectedTextRanges] firstObject] rangeValue], NSMakeRange(large.length, 0));
    }
    printf("091 AX %lu UTF-8 bytes, first query %.2f ms, 32 repeated queries %.2f ms\n",
           (unsigned long)editor.byteLength, cold * 1000, (CFAbsoluteTimeGetCurrent() - repeated) * 1000);
    TTEditor *clone = [[TTEditor alloc] initWithFrame:editor.bounds];
    id detached = ((ScintillaView *)clone.subviews.firstObject).content;
    [clone loadDocumentText:@"detached"];
    check([detached accessibilityRangeForPosition:NSZeroPoint].location == NSNotFound &&
          [detached accessibilityVisibleCharacterRange].length == 0,
          "091 a detached view has no visible text or glyph at a screen point");
    [clone shareDocumentWith:editor];
    [clone setSelectionAnchor:0 caret:0];
    [clone replaceSelection:@"😺"];
    check(mapped && NSEqualRanges([ax accessibilitySelectedTextRange], NSMakeRange(large.length + 2, 0)),
          "091 large-document selected ranges remain accurate after a prefix edit through a clone");
    [clone executeCommand:@"undo"];
    check(NSEqualRanges([ax accessibilitySelectedTextRange], NSMakeRange(large.length, 0)) &&
          [editor.checkedUTF8Data isEqual:[large dataUsingEncoding:NSUTF8StringEncoding]],
          "091 Undo invalidates shared position data and restores exact bytes");
}
